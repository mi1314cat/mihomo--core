#!/bin/bash
# =============================================================
# Mieru 节点管理（独立版）
#
# 服务端用 mihomo 原生 mieru listener，**不装 mita / 不起第二个守护进程**。
# 依据（v1.19.32 源码 + 真机 loopback 实测）：
#   listener/inbound/mieru.go  —— transport / users / traffic-pattern
#   adapter/outbound/mieru.go  —— username / password / transport /
#                                 port|port-range / multiplexing /
#                                 handshake-mode / traffic-pattern
#   实测：TCP、UDP 传输、端口区间、UDP 中继、IPv6 全部可用。
#
# 产物约定：
#   conf/config.d/mieru-NN.yaml      服务端 listener
#   out/mieru_client-NN.yaml         客户端 proxy（订阅来源）
#   out/mieru_share-NN.txt           mierus:// 单节点分享（mihomo 原生可解析）
# =============================================================

PROTO="mieru"

if [[ -z "${BASE_DIR:-}" ]]; then
    if [[ -n "${SRV_ROOT:-}" ]]; then
        BASE_DIR="$SRV_ROOT"
    else
        _bd="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." 2>/dev/null && pwd)"
        if [[ -n "$_bd" && -d "$_bd/src/lib" ]]; then BASE_DIR="$_bd"; else BASE_DIR="/root/catmi/mihomo"; fi
        unset _bd
    fi
fi
CONF_DIR="$BASE_DIR/conf/config.d"
OUT_DIR="$BASE_DIR/out"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRV_ROOT="$BASE_DIR"
MIHOMO_BIN="$BASE_DIR/mihomo"
source "$SELF_DIR/../lib/env.sh"
mkdir -p "$CONF_DIR" "$OUT_DIR"

clean_input() { printf '%s' "$1" | tr -d '\000-\037'; }

get_next_index() {
    local used=() i=1 f base n
    shopt -s nullglob
    for f in "$CONF_DIR"/$PROTO-*.yaml; do
        base=$(basename "$f")
        [[ "$base" =~ ^$PROTO-([0-9]{2})\.yaml$ ]] && used+=("${BASH_REMATCH[1]}")
    done
    shopt -u nullglob
    IFS=$'\n' used=($(printf '%s\n' "${used[@]}" | sort -n))
    for n in "${used[@]}"; do
        [[ "$n" -ne "$i" ]] && break
        i=$((i + 1))
    done
    printf "%02d\n" "$i"
}

random_port() { shuf -i 20000-29999 -n 1; }

# 端口规格：单端口 20001 或区间 20001-20010。
# 区间上限 20 个 —— 每个端口都要进防火墙/状态统计，太多会把面板拖慢。
port_spec_ok() {
    local spec="$1" lo hi p
    if [[ "$spec" =~ ^([0-9]{1,5})$ ]]; then
        lo="${BASH_REMATCH[1]}"; hi="$lo"
    elif [[ "$spec" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
        lo="${BASH_REMATCH[1]}"; hi="${BASH_REMATCH[2]}"
    else
        print_error "端口格式: 20001 或 20001-20010" >&2
        return 1
    fi
    (( lo >= 20000 && hi <= 29999 && lo <= hi )) || {
        print_error "端口/区间必须落在 20000-29999, 且起点 <= 终点" >&2
        return 1
    }
    (( hi - lo <= 19 )) || {
        print_error "区间最多 20 个端口 (当前 $((hi - lo + 1)) 个)" >&2
        return 1
    }
    for (( p = lo; p <= hi; p++ )); do
        if m_port_in_use "$p"; then
            print_error "端口 $p 已被占用" >&2
            return 1
        fi
    done
    return 0
}

ask_port_spec() {
    local def; def=$(random_port)
    while true; do
        printf "端口或区间 (默认 %s, 区间如 20001-20010): " "$def" >&2
        local v; read -r v || { print_info "非交互环境, 已取消"; return 1; }
        v=$(clean_input "${v:-$def}")
        v="${v// /}"
        port_spec_ok "$v" && { printf '%s' "$v"; return 0; }
    done
}

# mierus:// —— mihomo 内置 URI 转换器支持这个 scheme
# （common/convert/converter.go: case "mierus"），port/protocol 是必填 query。
render_share_uri() {
    local user="$1" pass="$2" host="$3" spec="$4" tr="$5" mux="$6" hs="$7" tp="$8" name="$9"
    MIERU_U="$user" MIERU_P="$pass" MIERU_H="$(_uri_h "$host")" MIERU_SPEC="$spec" \
    MIERU_TR="$tr" MIERU_MUX="$mux" MIERU_HS="$hs" MIERU_TP="$tp" MIERU_NAME="$name" \
    python3 - <<'PY'
import os, urllib.parse
q = [("port", os.environ["MIERU_SPEC"]), ("protocol", os.environ["MIERU_TR"])]
for k, env in (("multiplexing", "MIERU_MUX"), ("handshake-mode", "MIERU_HS"),
               ("traffic-pattern", "MIERU_TP")):
    v = os.environ.get(env, "")
    if v:
        q.append((k, v))
qs = urllib.parse.urlencode(q, quote_via=urllib.parse.quote)
host = os.environ["MIERU_H"]
print("mierus://%s:%s@%s:%s?%s#%s" % (
    urllib.parse.quote(os.environ["MIERU_U"], safe=""),
    urllib.parse.quote(os.environ["MIERU_P"], safe=""),
    host, os.environ["MIERU_SPEC"].split("-")[0], qs,
    urllib.parse.quote(os.environ["MIERU_NAME"], safe="")))
PY
}

_uri_h() { m_uri_host "$1"; }

_render_client() { # <idx> <out_file> ; 字段从 listener + 注释读
    local idx="$1" out="$2" f="$CONF_DIR/$PROTO-$1.yaml"
    local server_ip; server_ip=$(m_server_ip)
    MIERU_SERVER="$server_ip" python3 - "$f" "$out" <<'PY'
import os, sys, yaml
src, out = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(src, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
users = l.get("users") or {}
u = next(iter(users)) if users else ""
p = {
    "name": l.get("name"),
    "type": "mieru",
    "server": os.environ.get("MIERU_SERVER", ""),
}
spec = str(l.get("port", ""))
if "-" in spec:
    p["port-range"] = spec
else:
    p["port"] = int(spec) if spec.isdigit() else spec
p["transport"] = l.get("transport", "TCP")
p["username"] = u
p["password"] = users.get(u, "")
p["udp"] = True
if l.get("traffic-pattern"):
    p["traffic-pattern"] = l["traffic-pattern"]
# 注释里存客户端专属字段
meta = {}
for line in open(src, encoding="utf-8"):
    line = line.strip()
    for key, tag in (("mux", "# mux:"), ("hs", "# hs:")):
        if line.startswith(tag):
            meta[key] = line[len(tag):].strip()
if meta.get("mux"):
    p["multiplexing"] = meta["mux"]
if meta.get("hs"):
    p["handshake-mode"] = meta["hs"]
with open(out, "w", encoding="utf-8") as fh:
    yaml.safe_dump({"proxies": [p]}, fh, sort_keys=False,
                   allow_unicode=True, default_flow_style=False)
PY
}

# ================================
# 新增
# ================================
add_config() {
    print_title "新增 Mieru 配置（独立版）"

    preset_ask mieru "Mieru 推荐配置"
    local preset_id="${M_PRESET_ID:-}"

    local listen_addr; listen_addr=$(m_ask_listen_addr "::") || listen_addr="::"
    [[ -n "$listen_addr" ]] || listen_addr="::"

    local spec; spec=$(ask_port_spec) || { print_error "未指定端口, 已取消"; return 1; }
    [[ -n "$spec" ]] || { print_error "端口为空, 已取消"; return 1; }

    local transport="TCP"
    case "$preset_id" in
        mieru-udp) transport="UDP" ;;
        mieru-tcp|mieru-nomux) transport="TCP" ;;
    esac
    if [[ -z "$preset_id" ]]; then
        echo "  传输协议 transport:" >&2
        echo "    1) TCP (推荐)" >&2
        echo "    2) UDP" >&2
        printf "  选择 (默认1): " >&2
        local c=""; read -r c || c=""
        [[ "$(clean_input "$c")" == "2" ]] && transport="UDP"
    fi

    local mux="MULTIPLEXING_LOW"
    case "$preset_id" in
        mieru-nomux) mux="MULTIPLEXING_OFF" ;;
        mieru-tcp|mieru-udp) mux="MULTIPLEXING_LOW" ;;
    esac
    if [[ -z "$preset_id" ]]; then
        echo "  多路复用 multiplexing:" >&2
        echo "    1) LOW (默认, 推荐)" >&2
        echo "    2) MIDDLE" >&2
        echo "    3) HIGH" >&2
        echo "    4) OFF (关闭)" >&2
        printf "  选择 (默认1): " >&2
        local m=""; read -r m || m=""
        case "$(clean_input "$m")" in
            2) mux="MULTIPLEXING_MIDDLE" ;;
            3) mux="MULTIPLEXING_HIGH" ;;
            4) mux="MULTIPLEXING_OFF" ;;
            *) mux="MULTIPLEXING_LOW" ;;
        esac
    fi

    local hs="HANDSHAKE_STANDARD"
    echo "  握手模式 handshake-mode:" >&2
    echo "    1) STANDARD (默认, 等服务端握手完成)" >&2
    echo "    2) NO_WAIT  (0-RTT, 更快但首次可能被丢弃)" >&2
    printf "  选择 (默认1): " >&2
    local h=""; read -r h || h=""
    [[ "$(clean_input "$h")" == "2" ]] && hs="HANDSHAKE_NO_WAIT"

    echo "  traffic-pattern (可选, mieru 导出的 base64; 回车跳过):" >&2
    printf "  > " >&2
    local tp=""; read -r tp || tp=""
    tp=$(clean_input "$tp")

    local index; index=$(get_next_index)
    local user="mieru-$index"
    local pass; pass=$(openssl rand -hex 12)
    [[ -n "$pass" ]] || pass=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
    local in_file="$CONF_DIR/$PROTO-$index.yaml"
    local out_file="$OUT_DIR/${PROTO}_client-$index.yaml"
    local share_file="$OUT_DIR/${PROTO}_share-$index.txt"
    local server_ip; server_ip=$(m_server_ip)
    local node_tag; node_tag="$(m_node_tag Mieru "$index" plain)${M_PRESET_TAG_SUFFIX:-}"

    {
        echo "# mux: $mux"
        echo "# hs: $hs"
        echo "listeners:"
        echo "  - name: $node_tag"
        echo "    type: mieru"
        echo "    listen: \"$listen_addr\""
        if [[ "$spec" == *-* ]]; then
            echo "    port: \"$spec\""
        else
            echo "    port: $spec"
        fi
        echo "    transport: $transport"
        echo "    users:"
        echo "      $user: \"$pass\""
        [[ -n "$tp" ]] && echo "    traffic-pattern: \"$tp\""
    } > "$in_file"

    _render_client "$index" "$out_file"
    render_share_uri "$user" "$pass" "$server_ip" "$spec" "$transport" "$mux" "$hs" "$tp" "$node_tag" > "$share_file"
    # 独立入口直接跑脚本时也放行防火墙（区间逐端口展开，幂等）。
    declare -F fw_open_node_file >/dev/null 2>&1 && fw_open_node_file "$in_file" || true

    print_ok "Mieru 配置生成成功"
    echo "编号: $index" >&2
    echo "端口: $spec | transport: $transport" >&2
    echo "用户: $user | 密码: $pass" >&2
    echo "multiplexing: $mux | handshake-mode: $hs" >&2
    [[ -n "$tp" ]] && echo "traffic-pattern: 已写入 (两侧必须一致)" >&2
    echo "客户端配置: $out_file" >&2
    echo "分享链接: $share_file (mierus://, 可直接导入)" >&2
}

# ================================
# 查看 / 删除
# ================================
list_configs() {
    print_title "Mieru 配置列表"
    local files=() f
    shopt -s nullglob
    files=("$CONF_DIR"/$PROTO-*.yaml)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        print_info "还没有任何 Mieru 配置"
        return 0
    fi
    for f in "${files[@]}"; do
        python3 - "$f" <<'PY'
import sys, yaml
f = sys.argv[1]
d = yaml.safe_load(open(f, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
users = l.get("users") or {}
u = next(iter(users)) if users else "?"
print("  %-10s 端口:%-14s %-4s 用户:%-10s 密码:%s" % (
    f.rsplit("/", 1)[-1].replace(".yaml", ""), l.get("port", "?"),
    l.get("transport", "?"), u, users.get(u, "")))
PY
    done
}

delete_config() {
    print_title "删除 Mieru 配置"
    list_configs
    printf "\n请输入要删除的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num"; return 1; }
    fw_close_node_file "$in_file" "$(basename "$in_file" .yaml)" 2>/dev/null || true
    rm -f "$in_file"
    m_out_rm_artifacts "$PROTO" "$num2" >/dev/null
    _DELETED_PROTO_TAG="$PROTO"
    print_ok "已删除 Mieru 配置 $num"
}

# ================================
# 重建
# ================================
modify_port() {
    print_title "修改 Mieru 监听端口"
    list_configs
    printf "\n请输入要修改的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num2"; return 1; }
    local old; old=$(grep -m1 -E "^[[:space:]]*port:" "$in_file" | sed -E 's/^[^:]*:[[:space:]]*//; s/[" ]//g')
    local np
    while true; do
        printf "新端口或区间 (当前 %s): " "$old" >&2
        read -r np || return 0
        np=$(clean_input "$np"); np="${np// /}"
        port_spec_ok "$np" && break
    done
    if [[ "$np" == *-* ]]; then
        sed -i -E "0,/^([[:space:]]*)port:.*/s//\1port: \"$np\"/" "$in_file"
    else
        sed -i -E "0,/^([[:space:]]*)port:.*/s//\1port: $np/" "$in_file"
    fi
    local server_ip; server_ip=$(m_server_ip)
    _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    MIERU_SERVER_IP="$server_ip" _rewrite_share "$num2"
    print_ok "端口已改为 $np, 客户端产物与分享已同步"
}

rebuild_client() {
    print_title "重建 Mieru 客户端文件"
    list_configs
    printf "\n请输入要重建的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num2"; return 1; }
    local server_ip; server_ip=$(m_server_ip)
    _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    MIERU_SERVER_IP="$server_ip" _rewrite_share "$num2"
    print_ok "客户端文件已重建: $num2"
    cat "$OUT_DIR/${PROTO}_client-$num2.yaml"
}

# 从 listener/客户端产物反推 mierus://（重建分享时用）
_rewrite_share() {
    local idx="$1"
    python3 - "$CONF_DIR/$PROTO-$idx.yaml" "$OUT_DIR/${PROTO}_share-$idx.txt" "${MIERU_SERVER_IP:-}" <<'PY'
import os, sys, urllib.parse, yaml
src, dst, server = sys.argv[1], sys.argv[2], sys.argv[3]
d = yaml.safe_load(open(src, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
users = l.get("users") or {}
u = next(iter(users)) if users else ""
pw = users.get(u, "")
spec = str(l.get("port", ""))
tr = l.get("transport", "TCP")
meta = {}
for line in open(src, encoding="utf-8"):
    line = line.strip()
    for key, tag in (("mux", "# mux:"), ("hs", "# hs:")):
        if line.startswith(tag):
            meta[key] = line[len(tag):].strip()
q = [("port", spec), ("protocol", tr)]
if meta.get("mux"): q.append(("multiplexing", meta["mux"]))
if meta.get("hs"): q.append(("handshake-mode", meta["hs"]))
if l.get("traffic-pattern"): q.append(("traffic-pattern", l["traffic-pattern"]))
host = server
if ":" in host and not host.startswith("["): host = "[" + host + "]"
qs = urllib.parse.urlencode(q, quote_via=urllib.parse.quote)
uri = "mierus://%s:%s@%s:%s?%s#%s" % (
    urllib.parse.quote(u, safe=""), urllib.parse.quote(pw, safe=""),
    host, spec.split("-")[0], qs, urllib.parse.quote(l.get("name", ""), safe=""))
open(dst, "w", encoding="utf-8").write(uri + "\n")
PY
}

rebuild_client_silent() {
    local idx="${1:-}"
    [[ -f "$CONF_DIR/$PROTO-$idx.yaml" ]] || return 1
    local server_ip; server_ip=$(m_server_ip)
    _render_client "$idx" "$OUT_DIR/${PROTO}_client-$idx.yaml"
    MIERU_SERVER_IP="$server_ip" _rewrite_share "$idx"
}

# ================================
# 导出订阅
# ================================
export_subscription() {
    print_title "导出所有 Mieru 节点订阅"
    local sub="$OUT_DIR/mieru_subscribe.yaml"
    python3 - "$OUT_DIR" "$sub" <<'PY'
import glob, os, sys, yaml
out_dir, dst = sys.argv[1], sys.argv[2]
proxies = []
for f in sorted(glob.glob(os.path.join(out_dir, "*_client-*.yaml"))):
    try:
        d = yaml.safe_load(open(f, encoding="utf-8")) or {}
        if not isinstance(d, dict): d = {}
    except Exception:
        continue
    for p in d.get("proxies") or []:
        if isinstance(p, dict) and str(p.get("type", "")).lower() == "mieru":
            proxies.append(p)
seen = set(); uniq = []
for p in proxies:
    if p.get("name") in seen:
        continue
    seen.add(p.get("name")); uniq.append(p)
yaml.safe_dump({"proxies": uniq}, open(dst, "w", encoding="utf-8"),
               sort_keys=False, allow_unicode=True, default_flow_style=False)
print("[OK] %s (%d 个节点)" % (dst, len(uniq)))
PY
    echo "订阅文件: $sub" >&2
}

# ================================
# 菜单
# ================================
main_menu() {
    while true; do
        print_title "Mihomo Mieru 管理面板（独立版）"
        ui_menu 1 "查看配置"
        ui_menu 2 "新增配置"
        ui_menu 3 "删除配置"
        ui_menu 4 "修改监听端口"
        ui_menu 5 "重建客户端文件"
        ui_menu 6 "导出所有节点订阅（Clash/Mihomo）"
        ui_menu 0 "退出"
        printf "请选择: " >&2
        local c
        read -r c || { printf "\n[信息] 非交互环境 (stdin 已关闭), 已退出\n" >&2; break; }
        c=$(clean_input "$c")
        case "$c" in
            1) list_configs ;;
            2) add_config; m_sync_reload ;;
            3) _DELETED_PROTO_TAG=""; delete_config; m_sync_reload && share_revoke_on_delete "${_DELETED_PROTO_TAG:-}" ;;
            4) modify_port; m_sync_reload ;;
            5) rebuild_client ;;
            6) export_subscription ;;
            0) exit 0 ;;
            *) ui_invalid "$c" ;;
        esac
        printf "按回车继续..." >&2
        read -r || break
    done
}

case "${1:-}" in
    add)
        add_config; m_sync_reload
        exit 0
        ;;
esac
main_menu
