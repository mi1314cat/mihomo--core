"""统一 TLS 证书预检（PCC 4 内核 + 面板共用，单一实现）。

定位
----
- 只读：不写、不复制、不删除、不续期任何证书/配置，不发网络请求。
- 唯一的证书判定规则来源：目录清单、域名匹配（完整 SAN / 单层通配符）、
  SPKI SHA256 配对、有效期、信任等级、服务用户可读性、Nginx 容器可见性。
- 内核使用的副本由 ``scripts/sync_cert_preflight.sh`` 生成；本文件是规范源。
  内核环境离线可用：只依赖 Python 3 + openssl 命令行，不 import pcc。

CLI::

    python3 cert_preflight.py --cert C --key K --domain D \
        --profile direct|nginx|argo [--service-user U] \
        [--nginx-container NAME --container-cert P --container-key P] [--json]

退出码：0 = 通过（可有 warning），1 = 阻断（block），2 = 参数错误。
输出 JSON 只含路径/指纹/主题/日期，不包含证书或私钥的 PEM 正文。
"""
from __future__ import annotations

import argparse
import calendar
import hashlib
import ipaddress
import json
import os
import re
import socket
import stat
import subprocess
import sys
import time
from datetime import datetime, timezone

#: 统一扫描目录（certs.py / readers.py / 四内核共用；不再各写一份）。
#: 不含 /etc/ssl/certs —— 那是系统 CA 库，不是用户的站点证书。
CERT_SCAN_DIRS = [
    "/home/web/certs",
    "/etc/nginx/certs",
    "/root/catmi/certs",
    "/root/catmi/xray/certs",
    "/root/catmi/mihomo/certs",
    "/root/catmi/mihomo/conf/certs",
    "/root/catmi/sing-box/cert",
    "/root/catmi/sing-box/certs",
    "/root/catmi/hy2/certmeta",
    "/root/catmi/hy2/certs",
    "/root/catmi/cloudflare/certs",
    "/etc/letsencrypt/live/*",
    "/root/.acme.sh/*",
    "/etc/hysteria",
    "/etc/v2ray-agent/tls",
]
CERT_SKIP_NAMES = ("ca-certificates.crt", "ca-bundle.crt", "tls-ca-bundle.pem")
CERT_EXT = (".crt", ".pem", ".cer")
MAX_CERT_BYTES = 512 * 1024
WARN_DAYS = 30
PROFILES = ("direct", "nginx", "argo")

_HOST_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$")
_LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")


# ---------------------------------------------------------------------------
# 基础工具
def _run(argv, input_bytes=None, timeout=8):
    try:
        p = subprocess.run(argv, input=input_bytes, capture_output=True,
                           timeout=timeout)
        return p.returncode, p.stdout or b""
    except FileNotFoundError:
        return 127, b""
    except subprocess.TimeoutExpired:
        return 124, b""
    except Exception:  # noqa: BLE001
        return 1, b""


def _text(b) -> str:
    return (b or b"").decode("utf-8", "replace").strip()


def _parse_cert_ts(raw: str):
    raw = re.sub(r"\s+", " ", (raw or "").strip())
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b %d %H:%M:%S %Y GMT"):
        try:
            return calendar.timegm(datetime.strptime(raw, fmt).timetuple())
        except ValueError:
            continue
    # OpenSSL 3 可能输出 ISO8601
    for fmt in ("%Y-%m-%d %H:%M:%S %Z", "%Y-%m-%dT%H:%M:%SZ"):
        try:
            dt = datetime.strptime(raw.replace("+00:00", "Z"), fmt)
            return calendar.timegm(dt.timetuple())
        except ValueError:
            continue
    return None


def _parse_fields(cert_path: str) -> dict:
    """openssl x509 只读解析；失败返回空 dict。"""
    code, out = _run(["openssl", "x509", "-in", cert_path, "-noout",
                      "-subject", "-issuer", "-startdate", "-enddate",
                      "-ext", "subjectAltName"], timeout=8)
    if code != 0 or not out:
        return {}
    text = _text(out)
    subject = ""
    issuer = ""
    m = re.search(r"(?im)^subject\s*=\s*(.+)$", text)
    if m:
        subject = m.group(1).strip()
    m = re.search(r"(?im)^issuer\s*=\s*(.+)$", text)
    if m:
        issuer = m.group(1).strip()
    m = re.search(r"(?im)^notBefore\s*=\s*(.+)$", text)
    not_before_raw = m.group(1).strip() if m else ""
    m = re.search(r"(?im)^notAfter\s*=\s*(.+)$", text)
    not_after_raw = m.group(1).strip() if m else ""
    cn = ""
    m = re.search(r"CN\s*=\s*([^,/\n]+)", subject)
    if m:
        cn = m.group(1).strip().strip('"')
    sans = list(dict.fromkeys(
        x.strip().lower().rstrip(".") for x in re.findall(r"DNS:([^,\s]+)", text)))
    ips = list(dict.fromkeys(
        x.strip() for x in re.findall(r"IP Address:([^,\s]+)", text)))
    return {
        "subject": subject, "issuer": issuer, "cn": cn, "sans": sans,
        "ip_sans": ips,
        "not_before": _parse_cert_ts(not_before_raw),
        "not_after": _parse_cert_ts(not_after_raw),
        "not_before_raw": not_before_raw,
        "not_after_raw": not_after_raw,
        "self_signed": bool(subject and issuer and subject == issuer),
    }


def _cert_der(cert_path: str):
    code, out = _run(["openssl", "x509", "-in", cert_path, "-outform", "DER"])
    return out if code == 0 and out else None


def _cert_spki(cert_path: str):
    """返回证书 SPKI DER 的 SHA256（hex）。用管道避免临时文件。"""
    code, pub = _run(["openssl", "x509", "-in", cert_path, "-noout", "-pubkey"])
    if code != 0 or not pub:
        return ""
    code, der = _run(["openssl", "pkey", "-pubin", "-outform", "DER"],
                     input_bytes=pub)
    if code != 0 or not der:
        return ""
    return hashlib.sha256(der).hexdigest()


def _key_spki(key_path: str):
    code, der = _run(["openssl", "pkey", "-in", key_path, "-pubout",
                      "-outform", "DER"])
    return hashlib.sha256(der).hexdigest() if code == 0 and der else ""


def spki_match(cert_path: str, key_path: str) -> bool:
    """证书/私钥 SPKI SHA256 是否一致（两个方向都解析得出来才算匹配）。"""
    if not cert_path or not key_path:
        return False
    a = _cert_spki(cert_path)
    b = _key_spki(key_path)
    return bool(a and b and a == b)


def key_candidates(cert_path: str) -> list[str]:
    """常见私钥命名（顺序 = 优先级）。只返回同目录候选，不跨目录猜。"""
    d = os.path.dirname(cert_path) or "."
    base = os.path.basename(cert_path)
    stem, ext = os.path.splitext(base)
    names = [
        stem + ".key",
        base + ".key",
        stem + "_key.pem",
    ]
    if stem.endswith("_cert"):
        names.append(stem[:-5] + "_key.pem")
    if stem.startswith("cert-"):
        names.append("key-" + stem[5:] + ext)
    if stem:
        names.append("key-" + stem + ".key")
    out = []
    for n in names:
        p = os.path.join(d, n)
        if p != cert_path and p not in out:
            out.append(p)
    return out


# ---------------------------------------------------------------------------
# 域名匹配（RFC 6125：完整 SAN；通配符只允许最左一层且只匹配一层）
def _norm_host(value: str) -> str:
    return (value or "").strip().strip("[]").lower().rstrip(".")


def _is_ip(value: str) -> bool:
    try:
        ipaddress.ip_address(value)
        return True
    except ValueError:
        return False


def valid_hostname(value: str) -> bool:
    v = _norm_host(value)
    if not v or len(v) > 253:
        return False
    return bool(_HOST_RE.match(v))


def host_matches(pattern: str, host: str) -> bool:
    """DNS 名或 IP 是否被 pattern（SAN/CN）覆盖。通配符只匹配一层。"""
    p = _norm_host(pattern)
    h = _norm_host(host)
    if not p or not h:
        return False
    if _is_ip(h):
        return p == h
    if _is_ip(p):
        return False
    if p.startswith("*."):
        suffix = p[2:]
        if "*" in suffix or not suffix:
            return False
        if not h.endswith("." + suffix):
            return False
        label = h[: -(len(suffix) + 1)]
        return bool(label) and "." not in label and bool(_LABEL_RE.match(label))
    if "*" in p:
        return False
    return p == h


def covered_by(cert: dict, domain: str) -> tuple[bool, str]:
    """完整 SAN 覆盖判断；没有 DNS SAN 时才回退 CN。返回 (ok, 原因)。"""
    h = _norm_host(domain)
    if not h:
        return True, ""
    if _is_ip(h):
        if h in {_norm_host(x) for x in cert.get("ip_sans") or []}:
            return True, ""
        return False, f"证书没有 IP SAN {h}"
    sans = cert.get("sans") or []
    if sans:
        for s in sans:
            if host_matches(s, h):
                return True, ""
        return False, f"证书 SAN 不包含 {h}（SAN: {', '.join(sans)}）"
    cn = _norm_host(cert.get("cn") or "")
    if cn and host_matches(cn, h):
        return True, ""
    reason = f"证书 CN={cn or '空'} 不包含 {h}"
    if cn in ("", "common name", "localhost") or not valid_hostname(cn):
        reason += "（CN 不是可用于公网 SNI 的域名）"
    return False, reason


# ---------------------------------------------------------------------------
# 信任 / 可读性
def _trust(cert_path: str, cert: dict) -> dict:
    code, out = _run(["openssl", "verify", cert_path], timeout=10)
    verified = code == 0
    issuer_l = (cert.get("issuer") or "").lower()
    origin_ca = "cloudflare origin" in issuer_l
    trusted = verified or origin_ca
    reason = ""
    if not trusted:
        detail = _text(out).splitlines()
        reason = "证书链不被系统 CA 信任" + (f"（{detail[-1]}）" if detail else "")
        if cert.get("self_signed"):
            reason = "自签证书（不在系统信任库；CDN 回源默认不接受）"
    return {
        "trusted": trusted,
        "system_store_verified": verified,
        "origin_ca": origin_ca,
        "anchor": ("system" if verified else
                   ("cloudflare-origin" if origin_ca else "")),
        "reason": reason,
    }


def _service_readable(path: str, user: str) -> dict:
    """按目标服务用户真实探测可读性（root 时用 runuser/setpriv；否则退模式位）。"""
    out = {"user": user, "cert": None, "key": None, "method": "",
           "error": ""}
    if not user:
        return out
    try:
        import pwd
        ent = pwd.getpwnam(user)
    except (KeyError, ImportError):
        out["error"] = f"用户不存在: {user}"
        out["cert"] = out["key"] = False
        return out
    is_root = (os.geteuid() == 0)
    runner = None
    if is_root:
        for cand in (["runuser", "-u", user, "--"],
                     ["setpriv", "--reuid", str(ent.pw_uid),
                      "--regid", str(ent.pw_gid), "--clear-groups", "--"]):
            if os.path.exists("/usr/bin/" + cand[0]) or os.path.exists("/bin/" + cand[0]):
                runner = cand
                break
    out["method"] = "runuser" if runner else "mode-bits"
    for key in ("cert", "key"):
        p = path.get(key) if isinstance(path, dict) else ""
        if not p:
            continue
        if runner:
            rc, _ = _run(runner + ["test", "-r", p], timeout=5)
            out[key] = rc == 0
        else:
            st = os.stat(p)
            mode = stat.S_IMODE(st.st_mode)
            if st.st_uid == ent.pw_uid:
                out[key] = bool(mode & stat.S_IRUSR)
            elif st.st_gid == ent.pw_gid:
                out[key] = bool(mode & stat.S_IRGRP)
            else:
                out[key] = bool(mode & stat.S_IROTH)
    return out


def _container_visible(container: str, host_path: str, container_path: str = "") -> dict:
    """校验 Nginx 容器能看到证书：宿主路径必须落在某个挂载里，容器内路径可读。

    docker 不可用/容器不存在时返回 known=False（由调用方决定 warn 还是 block）。
    """
    res = {"container": container, "known": False, "visible": False,
           "host_path": host_path, "container_path": container_path,
           "reason": ""}
    if not container:
        res["known"] = True
        res["visible"] = False
        return res
    rc, out = _run(["docker", "inspect", container, "--format",
                    "{{range .Mounts}}{{.Source}}\t{{.Destination}}{{println}}{{end}}"])
    if rc != 0:
        res["reason"] = "docker inspect 失败（docker 不可用或容器不存在）"
        return res
    real = os.path.realpath(host_path)
    mapped = ""
    for line in _text(out).splitlines():
        if "\t" not in line:
            continue
        src, dst = line.split("\t", 1)
        src_real = os.path.realpath(src)
        if real == src_real or real.startswith(src_real.rstrip("/") + "/"):
            rel = real[len(src_real):].lstrip("/")
            mapped = dst.rstrip("/") + ("/" + rel if rel else "")
            break
    res["known"] = True
    if not mapped:
        res["reason"] = f"宿主路径 {host_path} 不在容器 {container} 的任何挂载里"
        return res
    res["container_path"] = container_path or mapped
    rc, out = _run(["docker", "exec", container, "test", "-r", res["container_path"]])
    res["visible"] = rc == 0
    if not res["visible"]:
        res["reason"] = f"容器内读不到 {res['container_path']}"
    return res


# ---------------------------------------------------------------------------
# 主检查
def _result(code, reason, severity="block", **extra) -> dict:
    out = {
        "ok": severity != "block", "code": code, "severity": severity,
        "reason": reason, "warnings": [], "notes": [],
        "cert_path": "", "key_path": "", "profile": "", "domain": "",
        "cert_sha256": "", "subject": "", "issuer": "", "cn": "",
        "sans": [], "not_before": "", "not_after": "", "days_left": None,
        "self_signed": False, "trusted": False, "origin_ca": False,
        "key_match": False, "key_source": "",
        "readable": {"current": {}, "service": None},
    }
    out.update(extra)
    return out


def _iso(ts) -> str:
    if ts is None:
        return ""
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def inspect_pair(cert_path: str, key_path: str = "", domain: str = "",
                 profile: str = "direct", service_user: str = "",
                 nginx_container: str = "", container_cert: str = "",
                 container_key: str = "") -> dict:
    """检查一对证书/私钥（或 Argo 的无证书形态）。纯只读。"""
    profile = (profile or "direct").lower()
    if profile not in PROFILES:
        return _result("CERT_UNKNOWN_PROFILE", f"未知 profile: {profile}",
                       profile=profile)

    # Argo：TLS 在 Cloudflare 边缘终结；默认 HTTP 源站不需要本地证书。
    if profile == "argo" and not cert_path:
        r = _result("OK", "Argo 默认 HTTP 回源，不需要本地源站证书", "ok",
                    profile=profile, domain=domain)
        r["notes"].append(
            "Cloudflare Tunnel 在边缘终结 TLS；仅当 --origin-proto=https 时才需要"
            "受 cloudflared 信任的源站证书。")
        return r
    if not cert_path:
        return _result("CERT_MISSING", "缺少证书路径（--cert-path/--cert）",
                       profile=profile, domain=domain)

    cert_path = os.path.abspath(cert_path)
    base = dict(profile=profile, domain=domain, cert_path=cert_path)
    if not os.path.exists(cert_path):
        return _result("CERT_MISSING", f"证书不存在: {cert_path}", **base)
    if not os.path.isfile(cert_path):
        return _result("CERT_INVALID", f"证书不是普通文件: {cert_path}", **base)
    try:
        if os.path.getsize(cert_path) > MAX_CERT_BYTES:
            return _result("CERT_INVALID", "证书文件过大（>512KiB），不像单张站点证书", **base)
        if os.path.getsize(cert_path) == 0:
            return _result("CERT_INVALID", f"证书文件为空: {cert_path}", **base)
        os.stat(cert_path)
        with open(cert_path, "rb") as fh:
            if b"BEGIN CERTIFICATE" not in fh.read(8192):
                return _result("CERT_INVALID",
                               f"文件不像 PEM 证书（没有 BEGIN CERTIFICATE）: {cert_path}", **base)
    except OSError as e:
        return _result("CERT_UNREADABLE", f"证书不可读: {cert_path}（{e.strerror or e}）", **base)
    if not os.access(cert_path, os.R_OK):
        return _result("CERT_UNREADABLE", f"证书不可读: {cert_path}", **base)

    fields = _parse_fields(cert_path)
    if not fields:
        return _result("CERT_INVALID", f"证书无法解析（openssl x509 失败）: {cert_path}", **base)
    der = _cert_der(cert_path)
    cert_sha = hashlib.sha256(der).hexdigest() if der else ""
    now = time.time()
    nb, na = fields.get("not_before"), fields.get("not_after")
    days_left = int((na - now) // 86400) if na is not None else None
    info = dict(base,
                cert_sha256=cert_sha,
                subject=fields["subject"], issuer=fields["issuer"],
                cn=fields["cn"], sans=fields["sans"],
                not_before=_iso(nb), not_after=_iso(na),
                days_left=days_left, self_signed=fields["self_signed"],
                warnings=[], notes=[])

    # ---- 证书本身 ----
    if nb is not None and nb > now + 300:
        return _result("CERT_NOT_YET_VALID",
                       f"证书尚未生效（notBefore {_iso(nb)}）", **info)
    if na is None:
        return _result("CERT_INVALID", "读不到证书 notAfter", **info)
    if na <= now:
        return _result("CERT_EXPIRED",
                       f"证书已过期（notAfter {_iso(na)}）", **info)

    # ---- 私钥 ----
    key_source = "given" if key_path else ""
    if not key_path:
        for cand in key_candidates(cert_path):
            if os.path.isfile(cand):
                key_path, key_source = cand, "derived"
                break
    info["key_source"] = key_source
    if not key_path:
        return _result("KEY_MISSING",
                       "缺少私钥路径（未给 --key-path 且同目录未找到约定命名的私钥）", **info)
    key_path = os.path.abspath(key_path)
    info["key_path"] = key_path
    if not os.path.exists(key_path):
        return _result("KEY_MISSING", f"私钥不存在: {key_path}", **info)
    if not os.path.isfile(key_path) or os.path.getsize(key_path) == 0:
        return _result("KEY_INVALID", f"私钥不是非空普通文件: {key_path}", **info)
    try:
        with open(key_path, "rb") as fh:
            if b"PRIVATE KEY" not in fh.read(8192):
                return _result("KEY_INVALID",
                               f"文件不像 PEM 私钥（没有 PRIVATE KEY）: {key_path}", **info)
    except OSError as e:
        return _result("KEY_UNREADABLE", f"私钥不可读: {key_path}（{e.strerror or e}）", **info)
    rc, _ = _run(["openssl", "pkey", "-in", key_path, "-noout"], timeout=8)
    if rc != 0:
        return _result("KEY_INVALID", f"私钥无法解析（openssl pkey 失败）: {key_path}", **info)
    cert_spki = _cert_spki(cert_path)
    key_spki = _key_spki(key_path)
    if not cert_spki or not key_spki:
        return _result("KEY_INVALID", "无法计算 SPKI SHA256（证书或私钥）", **info)
    info["key_match"] = (cert_spki == key_spki)
    info["spki_sha256"] = cert_spki
    if not info["key_match"]:
        return _result("KEY_MISMATCH",
                       f"证书与私钥不配对（SPKI SHA256 不同）: {cert_path} <-> {key_path}",
                       **info)
    mode = stat.S_IMODE(os.stat(key_path).st_mode)
    if mode & (stat.S_IRWXG | stat.S_IRWXO):
        info.setdefault("warnings", []).append(
            f"私钥权限过宽 {mode:04o}: {key_path}（建议 0600/0640）")

    # ---- 域名覆盖 ----
    if domain:
        ok, why = covered_by(fields, domain)
        if not ok:
            return _result("CERT_DOMAIN_MISMATCH", why, **info)

    # ---- 信任等级 ----
    trust = _trust(cert_path, fields)
    info.update(trusted=trust["trusted"], origin_ca=trust["origin_ca"],
                trust=trust)
    if profile == "nginx" and not trust["trusted"]:
        return _result("CERT_UNTRUSTED",
                       trust["reason"] + "；--cdn nginx 需要公网受信 CA 或 Cloudflare Origin CA 证书",
                       **info)
    if profile == "direct" and fields["self_signed"]:
        info.setdefault("warnings", []).append(
            "自签证书：直连客户端必须按指纹 pin 校验，不能关闭 TLS 校验")
    if profile == "argo":
        info.setdefault("notes", []).append(
            "Argo 在 Cloudflare 边缘终结 TLS；若 --origin-proto=https，源站证书仍须"
            "被 cloudflared 信任或 pin，不能关闭校验")
    if na < now + WARN_DAYS * 86400:
        info.setdefault("warnings", []).append(
            f"证书将在 {max(0, days_left)} 天内过期（{_iso(na)}）")

    # ---- 权限 / 服务用户 / 容器 ----
    current = {
        "cert": os.access(cert_path, os.R_OK),
        "key": os.access(key_path, os.R_OK),
    }
    info["readable"] = {"current": current, "service": None}
    if service_user:
        svc = _service_readable({"cert": cert_path, "key": key_path},
                                service_user)
        info["readable"]["service"] = svc
        if svc.get("error"):
            return _result("CERT_UNREADABLE",
                           f"无法以服务用户 {service_user} 探测可读性: {svc['error']}",
                           **info)
        if not svc.get("cert") or not svc.get("key"):
            return _result("CERT_UNREADABLE",
                           f"服务用户 {service_user} 读不到证书/私钥（cert={svc.get('cert')} key={svc.get('key')}）",
                           **info)
    if profile == "nginx" and nginx_container:
        c1 = _container_visible(nginx_container, cert_path, container_cert)
        c2 = _container_visible(nginx_container, key_path, container_key)
        info["container"] = {"cert": c1, "key": c2}
        if not c1["known"] or not c2["known"]:
            return _result("CERT_CONTAINER_UNKNOWN",
                           c1["reason"] or c2["reason"] or "无法探测 Nginx 容器",
                           **info)
        if not c1["visible"] or not c2["visible"]:
            return _result("CERT_NOT_VISIBLE",
                           c1["reason"] or c2["reason"], **info)

    return _result("OK", "证书预检通过", "ok", **info)


# ---------------------------------------------------------------------------
# CLI
def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="统一 TLS 证书预检（只读）")
    p.add_argument("--cert", default="", help="证书路径")
    p.add_argument("--key", default="", help="私钥路径（省略时按约定命名推导）")
    p.add_argument("--domain", default="", help="期望 SNI/域名")
    p.add_argument("--profile", default="direct",
                   choices=list(PROFILES),
                   help="direct=直连；nginx=CDN 回源；argo=Cloudflare Tunnel")
    p.add_argument("--service-user", default="",
                   help="按目标服务用户探测可读性（如 hysteria/nginx）")
    p.add_argument("--nginx-container", default="",
                   help="Nginx 容器名：校验证书在容器挂载内且可读")
    p.add_argument("--container-cert", default="", help="容器内证书路径")
    p.add_argument("--container-key", default="", help="容器内私钥路径")
    p.add_argument("--json", action="store_true", help="输出 JSON（默认）")
    return p


def main(argv=None) -> int:
    args = _parser().parse_args(argv)
    try:
        res = inspect_pair(
            args.cert, key_path=args.key, domain=args.domain,
            profile=args.profile, service_user=args.service_user,
            nginx_container=args.nginx_container,
            container_cert=args.container_cert,
            container_key=args.container_key)
    except Exception as e:  # noqa: BLE001
        res = _result("CERT_CHECK_ERROR", f"{type(e).__name__}: {e}")
    print(json.dumps(res, ensure_ascii=False, sort_keys=True))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
