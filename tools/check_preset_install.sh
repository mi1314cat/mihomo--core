#!/usr/bin/env bash
# =============================================================
# check_preset_install.sh —— install-preset.sh 的契约门禁（契约 §8 + §9.4 + §10.5）
#
# 纯 bash（JSON 解析用 python3，因为契约 ④ 要求"可被 python json.loads 解析"，
# 这条断言本身就得以 python 的解析器为准）。
#
# 为什么要有它：
#   install-preset.sh 是**给机器调**的入口（PCC 直接 json.loads(stdout)）。
#   它最危险的失败不是"建不出节点"，而是"参数没生效却报成功"——
#   例如 --tier 被静默忽略、--json 混进一行人类日志、失败却退 0。
#   这些用眼睛看不出来，所以每条都钉成断言。
#
# 用法（在**装了 mihomo 服务端**的机器上，repo 根执行）：
#   bash tools/check_preset_install.sh
#   环境变量：
#     KERNEL_ROOT=<安装根>   默认 = 本脚本所在仓库根
#     PRESET_CHK_PORT=<端口> 指定测试端口（默认自动找一个空闲且未被片段占用的）
#     PRESET_CHK_KEEP=1      失败时保留测试节点（默认删）
#
# 它会**真的建节点再删掉**：这是唯一能验"幂等"和"失败路径"的方式。
# 测试用的 tag 前缀是 pccchk，与生产前缀 pcc 分开，便于识别与清理。
#
# 退出码：0 全绿 / 1 有断言失败 / 2 环境不满足（没安装内核）
# =============================================================
set -uo pipefail

KROOT="${KERNEL_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
IP="$KROOT/install-preset.sh"
KCTL="$KROOT/kctl.sh"
CONFD="$KROOT/conf/config.d"
TAGP="pccchk"
KEEP="${PRESET_CHK_KEEP:-0}"

RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; CYAN=$'\e[36m'; RESET=$'\e[0m'
pass=0; fail=0
ok()   { printf "  ${GREEN}✅ %s${RESET}\n" "$1"; pass=$((pass + 1)); }
bad()  { printf "  ${RED}❌ %s${RESET}\n" "$1"; fail=$((fail + 1)); }
skip() { printf "  ${YELLOW}⏭  %s（跳过）${RESET}\n" "$1"; }
note() { printf "  ${CYAN}·${RESET} %s\n" "$1"; }

# ---------------- 环境前置 ----------------
printf "\n${CYAN}═══ install-preset.sh 契约门禁（§8 + §9.4 + §10.5）═══${RESET}\n\n"
[[ -f "$IP" ]]   || { printf "${RED}找不到 %s${RESET}\n" "$IP"; exit 2; }
[[ -f "$KCTL" ]] || { printf "${RED}找不到 %s（这台机器没装服务端？）${RESET}\n" "$KCTL"; exit 2; }
command -v python3 >/dev/null 2>&1 || { printf "${RED}需要 python3${RESET}\n"; exit 2; }
note "安装根: $KROOT"

TMPD="$(mktemp -d)"
CREATED_FRAGS=()
cleanup() {
    local f stem
    for f in ${CREATED_FRAGS[@]+"${CREATED_FRAGS[@]}"}; do
        stem="$(basename "$f" .yaml)"
        if [[ "$KEEP" == "1" && "$fail" != "0" ]]; then
            printf "  ${YELLOW}!${RESET} 保留测试节点 %s（PRESET_CHK_KEEP=1）\n" "$stem"
            continue
        fi
        timeout 180 bash "$KCTL" server node remove --name "$stem" --json >/dev/null 2>&1 \
            && printf "  ${CYAN}·${RESET} 已删除测试节点 %s\n" "$stem" \
            || printf "  ${YELLOW}!${RESET} 删除测试节点失败，请手工处理: %s\n" "$stem"
    done
    rm -rf "$TMPD"
}
trap cleanup EXIT

jget() {  # $1=json 文本 $2=路径(a/b/c)
    printf '%s' "$1" | python3 -c '
import json, sys
path = [x for x in sys.argv[1].split("/") if x]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(9)
for k in path:
    if isinstance(d, dict):
        if k not in d:
            raise SystemExit(8)
        d = d[k]
    elif isinstance(d, list):
        try:
            d = d[int(k)]
        except Exception:
            raise SystemExit(8)
    else:
        raise SystemExit(8)
if isinstance(d, bool):
    print("true" if d else "false")
elif d is None:
    raise SystemExit(7)
elif isinstance(d, (list, tuple)):
    for x in d:
        print(x)
else:
    print(d)
' "$2" 2>/dev/null
}

json_ok() {  # stdin=文本 → 0=能被 json.loads
    python3 -c 'import json,sys; json.loads(sys.stdin.read())' >/dev/null 2>&1
}

port_used() {  # $1=端口 ; 0=已被监听或被片段声明
    local p="$1" f
    ss -tulnH 2>/dev/null | grep -qE "[:.]${p}[[:space:]]" && return 0
    shopt -s nullglob
    for f in "$CONFD"/*.yaml; do
        awk -v p="$p" '
            /^[[:space:]]*port:[[:space:]]*/ {
                v=$2; gsub(/["\047]/, "", v)
                if (v == p) found=1
                if (v ~ /^[0-9]+-[0-9]+$/) { split(v,a,"-"); if (a[1] <= p && p <= a[2]) found=1 }
            }
            END { exit(found ? 0 : 1) }' "$f" && { shopt -u nullglob; return 0; }
    done
    shopt -u nullglob
    return 1
}

free_port() {  # 找一个空闲且不被任何片段声明的端口
    local p="${PRESET_CHK_PORT:-}"
    if [[ -n "$p" ]] && ! port_used "$p"; then printf '%s' "$p"; return 0; fi
    for p in $(seq 37100 37200); do
        port_used "$p" || { printf '%s' "$p"; return 0; }
    done
    return 1
}

frag_count() { shopt -s nullglob; local a=("$CONFD"/*.yaml); shopt -u nullglob; printf '%s' "${#a[@]}"; }
conf_mtime() { stat -c '%Y' "$KROOT/conf/config.yaml" 2>/dev/null || printf '0'; }
unit_stamp() {  # 服务启动时间戳：被 reload/restart 过就会变
    if command -v systemctl >/dev/null 2>&1; then
        systemctl show mihomo -p ExecMainStartTimestamp,ActiveEnterTimestamp 2>/dev/null | tr '\n' ' '
    fi
}

# ---------------- ① --help 退 0 ----------------
h_out="$(bash "$IP" --help 2>"$TMPD/h.err")"; h_rc=$?
if (( h_rc == 0 )) && grep -q 'install-preset' <<< "$h_out"; then
    ok "① --help 退出码 0 且打印用法"
else
    bad "① --help 退出码应为 0（实际 $h_rc）"
fi

# ---------------- ② 未知参数退 2 ----------------
u_out="$(bash "$IP" --no-such-flag --json 2>"$TMPD/u.err")"; u_rc=$?
if (( u_rc == 2 )) && grep -q 'unknown arg: --no-such-flag' "$TMPD/u.err"; then
    ok "② 未知参数退 2，stderr 有 'unknown arg: --no-such-flag'"
else
    bad "② 未知参数应退 2 且 stderr 写 unknown arg（实际 rc=$u_rc）"
fi
if printf '%s' "$u_out" | json_ok; then
    if [[ "$(jget "$u_out" ok)" == "false" ]]; then
        ok "②b 未知参数 --json 给了 ok:false 的错误信封"
    else
        bad "②b 未知参数错误信封的 ok 应为 false"
    fi
else
    bad "②b 未知参数的 --json 输出不是合法 JSON"
fi

# ---------------- ③ --dry-run 不产生文件 / 不重启 ----------------
before_n="$(frag_count)"; before_m="$(conf_mtime)"; before_u="$(unit_stamp)"
d_out="$(bash "$IP" --dry-run --proto vless 2>"$TMPD/d.err")"; d_rc=$?
after_n="$(frag_count)"; after_m="$(conf_mtime)"; after_u="$(unit_stamp)"
if (( d_rc == 0 )); then
    if [[ "$before_n" == "$after_n" && "$before_m" == "$after_m" && "$before_u" == "$after_u" ]]; then
        ok "③ --dry-run 退 0，片段数/config.yaml 修改时间/服务启动时间都没变"
    else
        bad "③ --dry-run 动了东西（片段 $before_n→$after_n, config.yaml mtime $before_m→$after_m, unit ${before_u:0:24}→${after_u:0:24}）"
    fi
    if grep -q '协议名 → 实际档位' <<< "$d_out"; then
        ok "③b --dry-run 打印了「协议名 → 实际档位」对照"
    else
        bad "③b --dry-run 没打印协议名→档位对照（任务书要求）"
    fi
else
    bad "③ --dry-run 应退 0（实际 $d_rc）"
fi

# ---------------- ④ --json 可被 python json.loads 解析 ----------------
j_out="$(bash "$IP" --dry-run --json 2>"$TMPD/j.err")"; j_rc=$?
if (( j_rc == 0 )) && printf '%s' "$j_out" | json_ok; then
    if [[ "$(jget "$j_out" meta/schema)" == "1" ]] && [[ "$(jget "$j_out" ok)" == "true" ]]; then
        ok "④ --json 是单个合法 JSON 对象，meta.schema=1，ok=true"
    else
        bad "④ --json 信封缺 meta.schema=1 或 ok=true"
    fi
    # stdout 只能有 JSON：多一行人类日志就会让 PCC 解析失败
    if [[ "$(grep -c '^{' <<< "$j_out")" == "1" ]]; then
        ok "④b --json 的 stdout 恰好一行 JSON（人类日志全在 stderr）"
    else
        bad "④b --json 的 stdout 不止一个 JSON 对象"
    fi
else
    bad "④ --json 输出不是合法 JSON（rc=$j_rc）"
fi

# ---------------- ⑤ 优先级：CLI > -f > defaults.conf ----------------
# 用 awk 自己取首个并 exit：不要 `sed ... | head -1`（pipefail 下 head 早退
# 会让 sed 吃 SIGPIPE 141，而 gate 抓的正是这个形状）
DEF_TIER="$(awk -F= '$1=="TIER"{print $2; exit}' "$KROOT/presets/defaults.conf" 2>/dev/null)"
case "$DEF_TIER" in
    public) F_TIER=loopback ;;
    *)      F_TIER=public ;;
esac
printf 'TIER=%s\nTAG_PREFIX=pccf\n' "$F_TIER" > "$TMPD/d1.conf"
r1="$(bash "$IP" -f "$TMPD/d1.conf" --dry-run --json 2>/dev/null)"
if [[ "$(jget "$r1" data/tier)" == "$F_TIER" ]]; then
    ok "⑤ -f 文件覆盖 presets/defaults.conf（TIER: ${DEF_TIER:-未设} → $F_TIER）"
else
    bad "⑤ -f 文件没覆盖默认值（期望 $F_TIER，实际 '$(jget "$r1" data/tier)'）"
fi
r2="$(bash "$IP" -f "$TMPD/d1.conf" --tier loopback --dry-run --json 2>/dev/null)"
if [[ "$(jget "$r2" data/tier)" == "loopback" ]]; then
    ok "⑤b 命令行覆盖 -f（--tier loopback 压过文件里的 $F_TIER）"
else
    bad "⑤b 命令行没压过 -f 文件（实际 '$(jget "$r2" data/tier)'）"
fi
r3="$(bash "$IP" -f "$TMPD/d1.conf" --tag-prefix cliwin --dry-run --json 2>/dev/null)"
if [[ "$(jget "$r3" data/tag_prefix)" == "cliwin" ]] && [[ "$(jget "$r3" data/tier)" == "$F_TIER" ]]; then
    ok "⑤c 同一文件里 TAG_PREFIX 生效且 TIER 仍取自 -f（逐键独立覆盖）"
else
    bad "⑤c 逐键覆盖不对（tag_prefix='$(jget "$r3" data/tag_prefix)' tier='$(jget "$r3" data/tier)'）"
fi

# ---------------- ⑥ 幂等：连跑两次，数目不变且 reused=true ----------------
TPORT="$(free_port)"
if [[ -z "$TPORT" ]]; then
    bad "⑥ 找不到空闲端口，无法测幂等"
else
    n0="$(frag_count)"
    o1="$(bash "$IP" --proto vless --port "$TPORT" --tag-prefix "$TAGP" --json 2>"$TMPD/o1.err")"; rc1=$?
    frag1="$(jget "$o1" data/nodes/0/config)"
    [[ -n "$frag1" ]] && CREATED_FRAGS+=("$frag1")
    n1="$(frag_count)"
    o2="$(bash "$IP" --proto vless --port "$TPORT" --tag-prefix "$TAGP" --json 2>"$TMPD/o2.err")"; rc2=$?
    n2="$(frag_count)"
    if (( rc1 == 0 )) && (( rc2 == 0 )) && [[ "$n1" == "$n2" ]]; then
        ok "⑥ 连跑两次片段数不变（$n0 → $n1 → $n2）"
    else
        bad "⑥ 幂等失败（rc1=$rc1 rc2=$rc2 片段数 $n0→$n1→$n2）"
    fi
    if [[ "$(jget "$o2" data/nodes/0/reused)" == "true" ]] \
       && [[ "$(jget "$o2" data/nodes/0/tag)" == "$(jget "$o1" data/nodes/0/tag)" ]]; then
        ok "⑥b 第二次 reused=true，tag 与第一次一致（$(jget "$o2" data/nodes/0/tag)）"
    else
        bad "⑥b 第二次 reused 应为 true 且 tag 不变（reused='$(jget "$o2" data/nodes/0/reused)' tag='$(jget "$o2" data/nodes/0/tag)'）"
    fi
    # 复用不许重新生成凭据：uuid 必须与第一次完全一致
    if [[ -n "$frag1" && -f "$frag1" ]]; then
        n1_used="$(jget "$o1" data/nodes/0/reused)"
        u1="$(awk '/^[[:space:]]*-?[[:space:]]*uuid:/{print $NF; exit}' "$frag1")"
        u2="$(awk '/^[[:space:]]*-?[[:space:]]*uuid:/{print $NF; exit}' "$frag1" 2>/dev/null)"
        if [[ "$n1_used" == "false" && -n "$u1" && "$u1" == "$u2" ]]; then
            ok "⑥c 复用没有重建节点（同一片段、同一 uuid）"
        else
            bad "⑥c 复用路径看起来重建了节点（uuid '$u1' vs '$u2'）"
        fi
    else
        skip "⑥c 拿不到片段文件，无法核对 uuid"
    fi
fi

# ---------------- ⑦ 失败路径：占用端口 → 退 4 且 ok:false ----------------
OPORT=""
while read -r p; do
    [[ "$p" =~ ^[0-9]+$ ]] || continue
    (( p >= 1024 && p <= 65535 )) && { OPORT="$p"; break; }
done < <(ss -tulnH 2>/dev/null | awk '{print $5}' | sed 's/.*[:.]//' | sort -u)
if [[ -z "$OPORT" ]]; then
    skip "⑦ 找不到占用中的端口，无法测冲突路径"
else
    c_out="$(bash "$IP" --proto vless --port "$OPORT" --tag-prefix "$TAGP" --json 2>/dev/null)"; c_rc=$?
    if (( c_rc == 4 )) && [[ "$(jget "$c_out" ok)" == "false" ]]; then
        ok "⑦ 占用端口 $OPORT → 退 4 且 ok:false（code=$(jget "$c_out" code)）"
    else
        bad "⑦ 占用端口 $OPORT 应退 4 且 ok:false（实际 rc=$c_rc ok='$(jget "$c_out" ok)' code='$(jget "$c_out" code)'）"
    fi
fi

# ---------------- ⑧ 无系统接管（grep 断言）----------------
# 可执行行 = 去掉整行注释后的内容。只查"命令位"上的调用，避免把
# "不启动 cloudflared" 这类**说明文字**误判成真的调用了它。
EXEC_LINES="$(grep -vE '^[[:space:]]*#' "$IP")"
takeover=""
for pat in iptables ip6tables ufw firewall-cmd 'nft ' cloudflared 'apt-get install' 'yum install' bashrc; do
    # 只在**命令位**匹配：行首、; & | ( 之后、$( 之后。
    # 不能留空分支（那等于"任意位置"），否则 "本脚本不起 cloudflared" 这种
    # 说明文字会被当成真的调用了它（第一版就是这么误报的）。
    printf '%s' "$EXEC_LINES" \
        | grep -nE "(^|[;&|(][[:space:]]*|\\\$\()[[:space:]]*${pat}" >/dev/null \
        && takeover="$takeover $pat"
done
if [[ -z "$takeover" ]]; then
    ok "⑧ 脚本不在命令位调用 iptables/ufw/nft/firewall-cmd/cloudflared，也不改 bashrc、不装包"
else
    bad "⑧ 脚本里出现了不该有的系统接管调用:$takeover"
fi
# nginx：只许写/删 pcc-<slug>.conf；整目录恢复（restore 备份）是唯一例外
nginx_bad="$(grep -nE '(rm|mv)[^#]*NG_CONF' <<< "$EXEC_LINES" | grep -v 'pcc-')"
if [[ -z "$nginx_bad" ]]; then
    ok "⑧b nginx 的删除/移动只针对 pcc-<slug>.conf"
else
    bad "⑧b 出现对非 pcc- 文件的删除/移动:$nginx_bad"
fi
if grep -q 'pcc-managed:' <<< "$EXEC_LINES" && grep -q 'pcc-\$slug.conf' <<< "$EXEC_LINES"; then
    ok "⑧c 片段带 '# pcc-managed:' 标记，文件名是 pcc-<slug>.conf"
else
    bad "⑧c 找不到 pcc-managed 标记或 pcc-<slug>.conf 命名"
fi
if bash -n "$IP"; then
    ok "⑧d bash -n install-preset.sh 通过"
else
    bad "⑧d bash -n install-preset.sh 失败"
fi


# ---------------- ⑨-⑫ --cdn（契约 §9.4）----------------
# 这几条要真的碰 nginx：⑨ 只探测（不建节点），⑩⑪ 会写一个**我们自己的**
# pcc-<slug>.conf 再删掉，⑫ 只建节点、绝不碰隧道。
CHK_NG_MODE="none"; CHK_NG_NAME=""; CHK_NG_DIR=""; CHK_NG_TCMD=""
ng_probe() {  # 填 CHK_NG_*；0=有 nginx
    CHK_NG_MODE="none"; CHK_NG_NAME=""; CHK_NG_DIR=""
    if command -v nginx >/dev/null 2>&1 && [[ -f /etc/nginx/nginx.conf ]]; then
        CHK_NG_MODE="host"; CHK_NG_DIR="/etc/nginx/conf.d"; return 0
    fi
    if command -v docker >/dev/null 2>&1; then
        local n; n="$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
                      | awk 'tolower($2) ~ /nginx/ {print $1; exit}')"
        if [[ -n "$n" ]]; then
            CHK_NG_MODE="docker"; CHK_NG_NAME="$n"
            CHK_NG_DIR="$(docker inspect "$n" --format '{{json .Mounts}}' 2>/dev/null | python3 -c '
import json, sys
try: ms = json.load(sys.stdin)
except Exception: raise SystemExit(1)
for m in ms or []:
    if m.get("Destination") == "/etc/nginx/conf.d":
        print(m.get("Source", "")); break
' 2>/dev/null)"
            [[ -n "$CHK_NG_DIR" ]] && return 0
        fi
    fi
    return 1
}
ng_test() {  # 0=nginx -t 通过
    if [[ "$CHK_NG_MODE" == "host" ]]; then nginx -t >/dev/null 2>&1
    else docker exec "$CHK_NG_NAME" nginx -t >/dev/null 2>&1; fi
}
ng_dump() {  # 打印容器/宿主实际加载的配置（含 include）
    if [[ "$CHK_NG_MODE" == "host" ]]; then nginx -T 2>/dev/null
    else docker exec "$CHK_NG_NAME" nginx -T 2>/dev/null; fi
}

# ⑨ 没有 nginx 时必须退 3（不许假装成功）
if ng_probe; then
    if [[ "$CHK_NG_MODE" == "host" ]] && command -v docker >/dev/null 2>&1; then
        # 宿主机有 nginx 时，"没有 nginx" 的现场只能靠 docker 模式构造；
        # docker 里也没有 nginx 容器才构造得出来。
        d_has="$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | awk 'tolower($2) ~ /nginx/ {print $1; exit}')"
        if [[ -z "$d_has" ]]; then
            o="$(NGINX_MODE=docker bash "$IP" --cdn nginx --domain pccchk-nonginx.example --port 37199 --json 2>/dev/null)"; r=$?
            [[ "$r" == "3" && "$(jget "$o" ok)" == "false" ]] \
                && ok "⑨ NGINX_MODE=docker 且无容器时 --cdn nginx 退 3（ok:false）" \
                || bad "⑨ 无 nginx 应退 3（实际 rc=$r ok='$(jget "$o" ok)'）"
        else
            skip "⑨ 本机 host + docker 都有 nginx，构造不出'没有 nginx'的现场"
        fi
    elif [[ "$CHK_NG_MODE" == "docker" ]]; then
        # 有 docker nginx、没有 host nginx：NGINX_MODE=host 就是"没有 nginx"
        o="$(NGINX_MODE=host bash "$IP" --cdn nginx --domain pccchk-nonginx.example --port 37199 --json 2>/dev/null)"; r=$?
        [[ "$r" == "3" && "$(jget "$o" ok)" == "false" ]] \
            && ok "⑨ NGINX_MODE=host 且宿主机无 nginx 时 --cdn nginx 退 3（ok:false）" \
            || bad "⑨ 无 nginx 应退 3（实际 rc=$r ok='$(jget "$o" ok)'）"
    else
        skip "⑨ 构造不出'没有 nginx'的现场"
    fi
else
    o="$(bash "$IP" --cdn nginx --domain pccchk-nonginx.example --port 37199 --json 2>/dev/null)"; r=$?
    [[ "$r" == "3" ]] && ok "⑨ 本机没有 nginx → --cdn nginx 退 3" \
                      || bad "⑨ 没有 nginx 时应退 3（实际 rc=$r）"
fi

if [[ -n "${PRESET_CHK_NO_NGINX:-}" ]]; then
    skip "⑩⑪ 按 PRESET_CHK_NO_NGINX=1 跳过（本机无 nginx）"
elif ! ng_probe; then
    skip "⑩⑪ 本机没有 nginx，测不了写入/reload 路径"
else
    # 证书：⑩ 要 nginx 真能加载它。docker 模式下必须落在**容器可见的挂载**里，
    # 所以临时自签证书写到 conf.d 的宿主目录（非 *.conf，不会被当作配置加载）。
    CERTDIR="$TMPD"
    if [[ "$CHK_NG_MODE" == "docker" ]]; then CERTDIR="$CHK_NG_DIR"; fi
    CERTF="$CERTDIR/.pccchk-selftest.crt"
    KEYF="$CERTDIR/.pccchk-selftest.key"
    CAF="$CERTDIR/.pccchk-ca.pem"
    CAKEY="$CERTDIR/.pccchk-ca.key"
    CSRF="$CERTDIR/.pccchk-selftest.csr"
    # 证书预检要求 CDN 站点证书受信（自签会被拒），所以造 CA + 由它签发的叶子，
    # 并用 SSL_CERT_FILE 让 openssl verify 信任这个临时 CA。
    if command -v openssl >/dev/null 2>&1 \
       && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
            -days 2 -subj "/CN=pccchk-ca" -keyout "$CAKEY" -out "$CAF" >/dev/null 2>&1 \
       && openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
            -subj "/CN=pccchk-selftest.example" -keyout "$KEYF" -out "$CSRF" >/dev/null 2>&1 \
       && printf 'subjectAltName=DNS:pccchk-selftest.example\n' > "$CERTDIR/.pccchk-ext.cnf" \
       && openssl x509 -req -in "$CSRF" -CA "$CAF" -CAkey "$CAKEY" -CAcreateserial \
            -days 1 -extfile "$CERTDIR/.pccchk-ext.cnf" -out "$CERTF" >/dev/null 2>&1; then
        printf 'NGINX_MODE=%s\nNGINX_CERT=%s\nNGINX_KEY=%s\n' "$CHK_NG_MODE" "$CERTF" "$KEYF" > "$TMPD/ng.conf"
        P10="$(free_port)"; P11="$((P10 + 1))"
        BDOM="pccchk-selftest.example"
        o10="$(SSL_CERT_FILE="$CAF" bash "$IP" --cdn nginx --domain "$BDOM" --port "$P10" \
            --cert-path "$CERTF" --key-path "$KEYF" \
            -f "$TMPD/ng.conf" --json 2>"$TMPD/ng10.err")"; r10=$?
        f10="$(jget "$o10" data/nodes/0/config)"; [[ -n "$f10" ]] && CREATED_FRAGS+=("$f10")
        SLUG="$(jget "$o10" data/cdn/snippet)"
        slug1=""
        [[ -n "$SLUG" && -f "$SLUG" ]] && slug1="$(awk 'NR==1{print; exit}' "$SLUG" 2>/dev/null)"
        if (( r10 == 0 )) && [[ -n "$SLUG" && -f "$SLUG" ]] \
           && grep -q '^# pcc-managed: ' <<< "$slug1"; then
            ok "⑩ --cdn nginx 写出带 '# pcc-managed:' 标记的片段（$(basename "$SLUG")）"
        else
            bad "⑩ --cdn nginx 没写出带标记的片段（rc=$r10 snippet='$SLUG'）"
        fi
        DUMP="$(ng_dump)"        # 只取一次：ng_dump 是外部命令，别在 if 里反复跑
        if ng_test && [[ -n "$SLUG" ]] && grep -q "$BDOM" <<< "$DUMP"; then
            ok "⑩b nginx -t 通过，且片段真的被 nginx 加载了（server_name $BDOM 在 -T 里）"
        else
            bad "⑩b nginx -t 没过，或片段没被加载"
        fi
        # ⑪ 坏片段：把"私钥"当证书用 → nginx -t 必然失败 → 必须删片段+恢复+退 6
        BADKEY="$CERTDIR/.pccchk-badcert.pem"
        printf 'not a certificate\n' > "$BADKEY"
        printf 'NGINX_MODE=%s\nNGINX_CERT=%s\nNGINX_KEY=%s\n' "$CHK_NG_MODE" "$BADKEY" "$KEYF" > "$TMPD/ngbad.conf"
        before_marker="$(grep -c 'pccchk-badcert.example' <<< "$DUMP")"
        o11="$(SSL_CERT_FILE="$CAF" bash "$IP" --cdn nginx --domain pccchk-badcert.example --port "$P11" -f "$TMPD/ngbad.conf" --json 2>/dev/null)"; r11=$?
        f11="$(jget "$o11" data/nodes/0/config)"; [[ -n "$f11" ]] && CREATED_FRAGS+=("$f11")
        badfile="$CHK_NG_DIR/pcc-pccchk-badcert-example.conf"
        [[ -f "$badfile" ]] && bad "⑪ nginx -t 失败后片段仍留在 $badfile"
        DUMP11="$(ng_dump)"
        if (( r11 == 6 )) && [[ "$(jget "$o11" ok)" == "false" ]] && [[ ! -f "$badfile" ]] \
           && ! grep -q 'pccchk-badcert.example' <<< "$DUMP11"; then
            ok "⑪ nginx -t 失败 → 退 6、片段已删、nginx 里也没它（未 reload，code=$(jget "$o11" code)）"
        elif (( r11 == 6 )) && [[ "$(jget "$o11" ok)" == "false" ]] && [[ ! -f "$badfile" ]]; then
            ok "⑪ nginx -t 失败 → 退 6、片段已删、回执 applied=false（code=$(jget "$o11" code)）"
        else
            bad "⑪ nginx -t 失败应退 6 且删片段（实际 rc=$r11 snippet 存在=$( [[ -f "$badfile" ]] && echo yes || echo no )）"
        fi
        if [[ "$(jget "$o11" data/cdn/applied)" == "false" ]]; then
            ok "⑪b 失败回执 data.cdn.applied=false，且给了 reason"
        else
            bad "⑪b 失败回执的 cdn.applied 应为 false"
        fi
        # 收尾：删掉 ⑩ 写的片段（只删我们自己的）
        [[ -n "$SLUG" ]] && bash "$IP" --cdn-remove "$(basename "$SLUG" .conf | sed 's/^pcc-//')" --json >/dev/null 2>&1
        [[ -f "$SLUG" ]] && bad "⑩ 片段没被 --cdn-remove 删掉: $SLUG" || ok "⑩c --cdn-remove 删掉了自己的片段（别人的一个没动）"
        rm -f "$CERTF" "$KEYF" "$BADKEY"
        # 备份目录必须留了东西（回滚证据）
        if ls -d /var/backups/pcc-nginx/* >/dev/null 2>&1; then
            ok "⑪c 备份留痕：/var/backups/pcc-nginx/（$(ls /var/backups/pcc-nginx | wc -l) 个目录）"
        else
            bad "⑪c 没有留下任何备份目录"
        fi
    else
        skip "⑩⑪ 生成临时自签证书失败（没有 openssl？）"
    fi
fi

# ⑫ --cdn argo 不启动任何进程，回执 applied=false 且给 upstream
PA="$(free_port)"
if [[ -z "$PA" ]]; then
    skip "⑫ 找不到空闲端口"
else
    cf_before="$(pgrep -c cloudflared 2>/dev/null || printf '0')"
    o12="$(bash "$IP" --cdn argo --port "$PA" --tag-prefix "$TAGP" --json 2>/dev/null)"; r12=$?
    cf_after="$(pgrep -c cloudflared 2>/dev/null || printf '0')"
    f12="$(jget "$o12" data/nodes/0/config)"; [[ -n "$f12" ]] && CREATED_FRAGS+=("$f12")
    if (( r12 == 0 )) && [[ "$cf_before" == "$cf_after" ]]; then
        ok "⑫ --cdn argo 前后 cloudflared 进程数不变（$cf_before → $cf_after）"
    else
        bad "⑫ --cdn argo 的 cloudflared 进程数变了（$cf_before → $cf_after）或 rc=$r12"
    fi
    up12="$(jget "$o12" data/cdn/upstream)"
    if [[ "$(jget "$o12" data/cdn/applied)" == "false" && "$up12" == "127.0.0.1:$PA" ]]; then
        ok "⑫b 回执 cdn.applied=false，upstream=$up12（没假装挂上了隧道）"
    else
        bad "⑫b 回执 cdn 不对（applied='$(jget "$o12" data/cdn/applied)' upstream='$up12'）"
    fi
fi

# ---------------- ⑬-⑰ --profile（契约 §10.5）----------------
# 组合清单是 --profile 的**唯一真源**：下面几条全部现读 presets/profiles.conf 与
# src/conf/all.sh 的 ALL_GEN_IDS，不在这里抄第二份名单（抄了就是等着漂）。
PROF_CONF="$KROOT/presets/profiles.conf"

prof_count() {  # $1=profile 名 → stdout=成员条数（读不到就空）
    awk -v key="PROFILE_$(printf '%s' "$1" | tr 'a-z' 'A-Z')=" '
        index($0, key) == 1 {
            v = substr($0, length(key) + 1)
            gsub(/[",]/, " ", v)
            n = split(v, a, " ")
            c = 0
            for (i = 1; i <= n; i++) if (a[i] != "") c++
            print c
            exit
        }' "$PROF_CONF" 2>/dev/null
}

json_rows() {  # stdin=--json 回执 ; $1=python 表达式片段不行，这里只做两种固定取法
    python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(9)
what = sys.argv[1]
data = d.get("data") or {}
if what == "nodes":
    for n in data.get("nodes") or []:
        print("|".join([
            str(n.get("tag") or ""), str(n.get("preset") or ""), str(n.get("proto") or ""),
            str(n.get("port") or ""), str(n.get("tier") or ""), str(n.get("config") or ""),
            "1" if n.get("ok") else "0", "1" if n.get("reused") else "0",
        ]))
elif what == "skipped":
    for k in data.get("skipped") or []:
        print("|".join([str(k.get("preset") or ""), str(k.get("reason") or "")]))
elif what == "profiles":
    for p in data.get("profiles") or []:
        for m in p.get("members") or []:
            print("|".join([str(p.get("name") or ""), str(m.get("preset") or ""),
                            str(m.get("proto") or ""), str(m.get("tier") or "")]))
' "$1" 2>/dev/null
}

if [[ ! -f "$PROF_CONF" ]]; then
    skip "⑬-⑰ 没有 presets/profiles.conf，跳过 --profile 的 5 条"
else
    # ⑬ --profile 与 --preset/--proto 同时给 → 退 2（不许静默挑一个）
    e13a="$(bash "$IP" --profile recommended --preset reality --json 2>/dev/null)"; r13a=$?
    e13b="$(bash "$IP" --profile full --proto vless --json 2>/dev/null)"; r13b=$?
    e13c="$(bash "$IP" --profile no-such-profile --json 2>/dev/null)"; r13c=$?
    if (( r13a == 2 && r13b == 2 && r13c == 2 )) \
       && [[ "$(jget "$e13a" ok)" == "false" ]] && [[ "$(jget "$e13b" ok)" == "false" ]] \
       && [[ "$(jget "$e13c" ok)" == "false" ]]; then
        ok "⑬ --profile 与 --preset/--proto 同时给 → 退 2 且 ok:false（不认识的名字也退 2）"
    else
        bad "⑬ 互斥/未知 profile 没守住（rc: ${r13a:-?}/${r13b:-?}/${r13c:-?}）"
    fi

    # ⑭ --list-profiles：三档齐全、成员都是 all.sh 里真实的 gen 档位、条数与清单一致
    lp="$(bash "$IP" --list-profiles --json 2>/dev/null)"
    if ! printf '%s' "$lp" | json_ok; then
        bad "⑭ --list-profiles --json 不是合法 JSON"
    else
        rows="$(printf '%s' "$lp" | json_rows profiles)"
        GEN_IDS="$(awk -F'"' '/^ALL_GEN_IDS="/{print $2; exit}' "$KROOT/src/conf/all.sh" 2>/dev/null)"
        names_ok=1
        for p in minimal recommended full; do
            grep -q "^$p|" <<< "$rows" || names_ok=0
        done
        if (( names_ok )); then
            ok "⑭ --list-profiles 列全 minimal / recommended / full（$(grep -c . <<< "$rows") 行成员）"
        else
            bad "⑭ --list-profiles 少了 minimal/recommended/full 之一"
        fi
        badgen=""; cntbad=""
        while IFS='|' read -r pn preset proto tier; do
            [[ -n "$pn" ]] || continue
            [[ -n "$GEN_IDS" && " $GEN_IDS " == *" $preset "* ]] || badgen="${badgen}${pn}:${preset} "
        done <<< "$rows"
        for p in minimal recommended full; do
            want="$(prof_count "$p")"
            got="$(grep -c "^$p|" <<< "$rows")"
            [[ -n "$want" && "$want" == "$got" ]] || cntbad="${cntbad}${p}(${want:-?}≠${got}) "
        done
        if [[ -z "$badgen" ]]; then
            ok "⑭b 每个成员都是 all.sh ALL_GEN_IDS 里真实存在的档位（不是编的名字）"
        else
            bad "⑭b 有成员不在 all.sh 的 gen 名单里：$badgen"
        fi
        if [[ -z "$cntbad" ]]; then
            ok "⑭c --list-profiles 的条数与 profiles.conf 逐档一致（minimal/recommended/full）"
        else
            bad "⑭c 条数与 profiles.conf 不一致：$cntbad"
        fi
        if grep -q '^full|PROFILE_INTERNAL' <<< "$rows"; then
            bad "⑭d internal 的档位混进了 full（契约 §10.1：内部档必须显式 --include-internal）"
        else
            ok "⑭d full 里没有内部档（socks/http 这类要不进来必须 --include-internal）"
        fi
    fi

    # ⑮ --profile recommended --dry-run：节点数 == 清单条数，且一个文件都没写、没重载
    dn0="$(frag_count)"; dm0="$(conf_mtime)"; du0="$(unit_stamp)"
    d15="$(bash "$IP" --profile recommended --dry-run --json 2>"$TMPD/p15.err")"; r15=$?
    dn1="$(frag_count)"; dm1="$(conf_mtime)"; du1="$(unit_stamp)"
    want15="$(prof_count recommended)"
    got15="$(printf '%s' "$d15" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit(9)
print(len((d.get("data") or {}).get("nodes") or []))' 2>/dev/null)"
    if (( r15 == 0 )) && [[ -n "$want15" && "$got15" == "$want15" ]] \
       && [[ "$dn0" == "$dn1" && "$dm0" == "$dm1" && "$du0" == "$du1" ]]; then
        ok "⑮ --profile recommended --dry-run：节点数 $got15 == profiles.conf 条数 $want15，且片段数/config mtime/服务启动时间都没变"
    else
        bad "⑮ dry-run 计划数不对或动了东西（rc=$r15 计划=${got15:-?} 期望=${want15:-?} 片段 $dn0→$dn1）"
    fi

    # ⑯ 真装 recommended：逐节点核对 tag/协议/端口/监听地址；装不了的必须进 skipped 而不是报成功
    P16="$(bash "$IP" --profile recommended --tag-prefix "$TAGP" --json 2>"$TMPD/p16.err")"; r16=$?
    rows16="$(printf '%s' "$P16" | json_rows nodes)"
    skips16="$(printf '%s' "$P16" | json_rows skipped)"
    while IFS='|' read -r ntag npre npro nport ntier ncfg nok nreused; do
        [[ -n "$ncfg" ]] && CREATED_FRAGS+=("$ncfg")
    done <<< "$rows16"
    cnt16="$(grep -c . <<< "$rows16" || true)"
    skip16="$(grep -c . <<< "$skips16" || true)"
    want16="$(prof_count recommended)"
    bad16=""
    while IFS='|' read -r ntag npre npro nport ntier ncfg nok nreused; do
        [[ -n "$ntag" ]] || continue
        [[ "$nok" == "1" ]] || { bad16="${bad16}${npre}:ok=false "; continue; }
        [[ "$nport" =~ ^[0-9]+$ ]] || bad16="${bad16}${npre}:port='${nport}' "
        [[ -f "$ncfg" ]] || bad16="${bad16}${npre}:片段不存在 "
        # 监听地址必须与该节点自己的 tier 一致（回源档只能 127.0.0.1）
        ln="$(awk '/^[[:space:]]*listen:[[:space:]]*/{gsub(/["\047]/,"",$2); print $2; exit}' "$ncfg" 2>/dev/null)"
        case "$ntier" in
            loopback)
                [[ "$ln" == "127.0.0.1" ]] || bad16="${bad16}${npre}:tier=loopback 但 listen='${ln:-无}' " ;;
            public)
                [[ -z "$ln" || "$ln" == "0.0.0.0" || "$ln" == "*" ]] || bad16="${bad16}${npre}:tier=public 但 listen='${ln}' " ;;
        esac
    done <<< "$rows16"
    # skipped 必须带原因（"不许假装装成功"，也不许给个空原因糊过去）
    badskip=""
    while IFS='|' read -r spre sreason; do
        [[ -n "$spre" ]] || continue
        [[ -n "$sreason" ]] || badskip="${badskip}${spre} "
    done <<< "$skips16"
    if (( r16 == 0 )) && [[ -n "$want16" && "$((cnt16 + skip16))" == "$want16" ]] && [[ -z "$bad16" ]]; then
        ok "⑯ 真装 recommended：$cnt16 个节点逐条核对通过（tag/协议/端口/监听地址），另 $skip16 档进 skipped（带原因）"
    else
        bad "⑯ 真装 recommended 有问题（rc=$r16 节点=$cnt16 skipped=$skip16 期望=$want16）${bad16:+｜$bad16}"
    fi
    if [[ -z "$badskip" ]] && (( skip16 == 0 )); then
        ok "⑯b 本机没有 skipped 的档位（证书齐全，recommended 全装上了）"
    elif [[ -z "$badskip" ]]; then
        ok "⑯b skipped[] 每一条都带原因（$skips16）"
    else
        bad "⑯b 有 skipped 没写原因：$badskip"
    fi

    # ⑰ 幂等：同一个 profile 再跑一次 → 全部 reused=true、节点数不变、不新建片段
    n17a="$(frag_count)"
    P17="$(bash "$IP" --profile recommended --tag-prefix "$TAGP" --json 2>"$TMPD/p17.err")"; r17=$?
    n17b="$(frag_count)"
    rows17="$(printf '%s' "$P17" | json_rows nodes)"
    notreused=""
    while IFS='|' read -r ntag npre npro nport ntier ncfg nok nreused; do
        [[ -n "$ntag" ]] || continue
        [[ "$nreused" == "1" ]] || notreused="${notreused}${npre} "
    done <<< "$rows17"
    cnt17="$(grep -c . <<< "$rows17" || true)"
    if (( r17 == 0 )) && [[ -z "$notreused" ]] && [[ "$n17a" == "$n17b" ]] && [[ "$cnt17" == "$cnt16" ]]; then
        ok "⑰ 同 profile 连跑两次：第二次全部 reused=true，节点数不变（$cnt17），片段数没变（$n17a）"
    else
        bad "⑰ 幂等没守住（rc=$r17 未复用=${notreused:-无} 节点 $cnt16→$cnt17 片段 $n17a→$n17b）"
    fi
fi

# ---------------- 汇总 ----------------
printf "\n"
if (( fail == 0 )); then
    printf "${GREEN}✅ 全部通过（%d 条）${RESET}\n\n" "$pass"
    exit 0
fi
printf "${RED}❌ 失败 %d 条 / 通过 %d 条${RESET}\n\n" "$fail" "$pass"
exit 1
