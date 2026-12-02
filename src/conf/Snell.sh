#!/bin/bash
# =============================================================
# Snell 节点管理（独立版）
#
# 服务端用 mihomo 原生 snell listener，**不装 snell-server**。
# 依据（v1.19.32 源码 + 真机 loopback 实测）：
#   listener/inbound/snell.go  —— psk / version / udp / mode / obfs-opts
#   adapter/outbound/snell.go  —— psk / version / udp / reuse / mode / obfs-opts
#   实测：v3 / v4 / v5、obfs http / tls、reuse、UDP、IPv6 全部可用；
#   v6 (mode default/unshaped/unsafe-raw) 需要内核 >= v1.19.34。
#
# 端口/片段/产物/分享全部沿用项目现有约定：
#   conf/config.d/snell-NN.yaml      服务端 listener
#   out/snell_client-NN.yaml         客户端 proxy（订阅来源）
#   out/snell_share-NN.txt           单节点分享（可直接导入的 YAML）
# =============================================================

PROTO="snell"

# 根目录解析 —— 与 server.sh / AnyTLS.sh 同一套语义。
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
safe_read_port() { m_safe_read_port "$1"; }

gen_psk() {
    local p
    p=$(openssl rand -base64 32 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24)
    [[ -n "$p" ]] || p=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
    printf '%s' "$p"
}

# ================================
# 新增
# ================================
add_config() {
    print_title "新增 Snell 配置（独立版）"

    local index port ver udp reuse obfs_mode obfs_host listen_addr v6mode
    local preset_id=""

    preset_ask snell "Snell 推荐配置"
    preset_id="${M_PRESET_ID:-}"

    listen_addr=$(m_ask_listen_addr "::") || listen_addr="::"
    [[ -n "$listen_addr" ]] || listen_addr="::"

    port=$(safe_read_port "$(random_port)") || { print_error "未指定端口, 已取消"; return 1; }
    [[ -n "$port" ]] || { print_error "端口为空, 已取消"; return 1; }

    v6mode=""
    case "$preset_id" in
        snell-v6)           ver=6; v6mode="default" ;;
        snell-v6-unshaped)  ver=6; v6mode="unshaped" ;;
        snell-v5)           ver=5 ;;
        *)                  ver=4 ;;
    esac
    case "$preset_id" in
        snell-obfs) obfs_mode="http"; obfs_host="www.bing.com" ;;
        *)          obfs_mode=""; obfs_host="" ;;
    esac

    if [[ -z "$preset_id" ]]; then
        echo "  Snell 版本:" >&2
        echo "    1) v6 default (最新; 完整流量整形, 抗主动探测最强; 需内核 >= v1.19.34)" >&2
        echo "       └ 代价: CPU/带宽开销最高; 不支持 http/tls 简单混淆" >&2
        echo "    2) v4 (稳定默认; v4 record 层; UDP + reuse + 可选 http/tls obfs)" >&2
        echo "       └ 兼容性最好, 现有部署/旧客户端都能用" >&2
        echo "    3) v6 unshaped (v6 低开销; 保留加密, 去掉整形层; 伪装弱于 default)" >&2
        echo "    4) v5 (Mihomo 按 v4 兼容处理, 没有独立 v5 线协议; 仅保留兼容)" >&2
        echo "    5) v3 (仅 UDP 能力加入, 不使用 v4 record 层; 老内核/老客户端)" >&2
        printf "  选择 (默认2=v4): " >&2
        local c=""; read -r c || c=""
        case "$(clean_input "$c")" in
            1) ver=6; v6mode="" ;;          # 进入 mode 子菜单
            3) ver=6; v6mode="unshaped" ;;
            4) ver=5 ;;
            5) ver=3 ;;
            *) ver=4 ;;
        esac
    fi

    if (( ver == 6 )) && ! m_kernel_at_least 1.19.34; then
        local kv; kv=$(core_current_version "$MIHOMO_BIN" 2>/dev/null)
        print_error "当前内核 ${kv:-未知} 不支持 Snell v6 (需要 >= v1.19.34), 已退回 v4"
        ver=4; v6mode=""
    fi

    if (( ver == 6 )) && [[ -z "$v6mode" ]]; then
        echo "  v6 mode (必须与服务端一致):" >&2
        echo "    1) default  (推荐; 完整 PSK 派生整形 + 分帧调度; 抗探测最强, 开销最高)" >&2
        echo "    2) unshaped (去掉整形层; 开销更低, 伪装更弱)" >&2
        echo "    3) unsafe-raw (连加密也去掉; 仅调试, 禁止用于真实出网)" >&2
        printf "  选择 (默认1): " >&2
        local vm=""; read -r vm || vm=""
        case "$(clean_input "$vm")" in
            2) v6mode="unshaped" ;;
            3) v6mode="unsafe-raw" ;;
            *) v6mode="default" ;;
        esac
    fi
    if (( ver == 6 )); then
        v6mode="${v6mode:-default}"
        obfs_mode=""; obfs_host=""
        print_info "v6 用 PSK 派生整形替代 simple-obfs, 不支持 http/tls; 已关闭 obfs"
        [[ "$v6mode" == "unsafe-raw" ]] && print_warn "unsafe-raw 不加密, 仅用于调试"
    fi

    udp=true
    if (( ver < 3 )); then
        udp=false
        print_info "Snell v$ver 不支持 UDP, 已自动关闭"
    else
        printf "  启用 UDP? [Y/n]: " >&2
        local a=""; read -r a || a=""
        case "$(clean_input "${a:-y}")" in n|N|no|NO) udp=false ;; esac
    fi

    if [[ -z "$preset_id" ]] && (( ver != 6 )); then
        echo "  obfs 混淆:" >&2
        echo "    1) 不开 (推荐)" >&2
        echo "    2) http (像普通 HTTP 请求)" >&2
        echo "    3) tls  (像普通 TLS 握手)" >&2
        printf "  选择 (默认1): " >&2
        local o=""; read -r o || o=""
        case "$(clean_input "$o")" in
            2) obfs_mode="http" ;;
            3) obfs_mode="tls" ;;
            *) obfs_mode="" ;;
        esac
        if [[ -n "$obfs_mode" ]]; then
            printf "  obfs host (默认 www.bing.com): " >&2
            local h=""; read -r h || h=""
            obfs_host=$(clean_input "${h:-www.bing.com}")
        fi
    fi

    reuse=true
    printf "  客户端连接复用 reuse? [Y/n]: " >&2
    local r=""; read -r r || r=""
    case "$(clean_input "${r:-y}")" in n|N|no|NO) reuse=false ;; esac

    index=$(get_next_index)
    local in_file="$CONF_DIR/$PROTO-$index.yaml"
    local out_file="$OUT_DIR/${PROTO}_client-$index.yaml"
    local share_file="$OUT_DIR/${PROTO}_share-$index.txt"
    local psk; psk=$(gen_psk)
    local server_ip; server_ip=$(m_server_ip)
    local node_tag
    if (( ver == 6 )); then
        node_tag="$(m_node_tag Snell "$index" plain v6)${M_PRESET_TAG_SUFFIX:-}"
    else
        node_tag="$(m_node_tag Snell "$index" plain)${M_PRESET_TAG_SUFFIX:-}"
    fi

    {
        echo "# reuse: $reuse"
        echo "listeners:"
        echo "  - name: $node_tag"
        echo "    type: snell"
        echo "    listen: \"$listen_addr\""
        echo "    port: $port"
        echo "    psk: \"$psk\""
        echo "    version: $ver"
        [[ "$ver" == 6 ]] && echo "    mode: $v6mode"
        echo "    udp: $udp"
        if [[ -n "$obfs_mode" ]]; then
            echo "    obfs-opts:"
            echo "      mode: $obfs_mode"
            echo "      host: $obfs_host"
        fi
    } > "$in_file"

    {
        echo "proxies:"
        echo "  - name: $node_tag"
        echo "    type: snell"
        echo "    server: $server_ip"
        echo "    port: $port"
        echo "    psk: \"$psk\""
        echo "    version: $ver"
        [[ "$ver" == 6 ]] && echo "    mode: $v6mode"
        echo "    udp: $udp"
        echo "    reuse: $reuse"
        if [[ -n "$obfs_mode" ]]; then
            echo "    obfs-opts:"
            echo "      mode: $obfs_mode"
            echo "      host: $obfs_host"
        fi
    } > "$out_file"

    # 单节点分享：snell 没有 mihomo 可解析的 URI scheme，直接给可导入的
    # YAML。客户端「添加节点 → 本地文件」原样接受。
    cp -f "$out_file" "$share_file"
    # 独立入口直接跑 `bash Snell.sh add` 时没有 server.sh 的收口，
    # 这里自己放行防火墙（面板路径重复调用是幂等的）。
    declare -F fw_open_node_file >/dev/null 2>&1 && fw_open_node_file "$in_file" || true

    print_ok "Snell 配置生成成功"
    echo "编号: $index" >&2
    echo "端口: $port" >&2
    echo "版本: v$ver${v6mode:+ (mode: $v6mode)} | UDP: $udp | reuse: $reuse" >&2
    [[ -n "$obfs_mode" ]] && echo "obfs: $obfs_mode (host: $obfs_host)" >&2
    echo "PSK: $psk" >&2
    echo "客户端配置: $out_file" >&2
    echo "分享文件: $share_file (YAML, 可直接导入)" >&2
}

# ================================
# 查看
# ================================
list_configs() {
    print_title "Snell 配置列表"
    local files=() f found=0
    shopt -s nullglob
    files=("$CONF_DIR"/$PROTO-*.yaml)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        print_info "还没有任何 Snell 配置"
        return 0
    fi
    for f in "${files[@]}"; do
        python3 - "$f" <<'PY'
import sys, yaml
f = sys.argv[1]
d = yaml.safe_load(open(f, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
obfs = l.get("obfs-opts") or {}
print("  %-10s 端口:%-6s v%s  UDP:%-5s mode:%-10s obfs:%-5s psk:%s" % (
    f.rsplit("/", 1)[-1].replace(".yaml", ""),
    l.get("port", "?"), l.get("version", 4),
    str(l.get("udp", False)).lower(),
    (l.get("mode") or "-"),
    (obfs.get("mode") or "off"), l.get("psk", "")))
PY
        found=1
    done
    return 0
}

# ================================
# 删除
# ================================
delete_config() {
    print_title "删除 Snell 配置"
    list_configs
    printf "\n请输入要删除的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num")
    num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num"; return 1; }
    fw_close_node_file "$in_file" "$(basename "$in_file" .yaml)" 2>/dev/null || true
    rm -f "$in_file"
    m_out_rm_artifacts "$PROTO" "$num2" >/dev/null
    _DELETED_PROTO_TAG="$PROTO"
    print_ok "已删除 Snell 配置 $num"
}

# ================================
# 重建客户端
# ================================
_render_client() { # <index> <out_file>
    local idx="$1" out="$2" f="$CONF_DIR/$PROTO-$1.yaml"
    python3 - "$f" "$out" <<'PY'
import sys, yaml
src, out = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(src, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
p = {
    "name": l.get("name"),
    "type": "snell",
    "server": __import__("os").environ.get("SNELL_SERVER", ""),
    "port": l.get("port"),
    "psk": l.get("psk"),
    "version": l.get("version", 4),
    "udp": bool(l.get("udp", False)),
    "reuse": __import__("os").environ.get("SNELL_REUSE", "true") == "true",
}
if l.get("mode"):
    p["mode"] = l["mode"]
if l.get("obfs-opts"):
    p["obfs-opts"] = l["obfs-opts"]
with open(out, "w", encoding="utf-8") as fh:
    yaml.safe_dump({"proxies": [p]}, fh, sort_keys=False,
                   allow_unicode=True, default_flow_style=False)
PY
}

modify_port() {
    print_title "修改 Snell 监听端口"
    list_configs
    printf "\n请输入要修改的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num2"; return 1; }
    local old; old=$(grep -m1 -E "^[[:space:]]*port:" "$in_file" | grep -oE "[0-9]+")
    local np
    while true; do
        printf "新端口 (当前 %s, 20000-29999): " "$old" >&2
        read -r np || return 0
        np=$(clean_input "$np"); np="${np// /}"
        [[ "$np" =~ ^[0-9]{5}$ ]] && (( np >= 20000 && np <= 29999 )) || { print_error "端口必须 20000-29999"; continue; }
        m_port_in_use "$np" && (( np != old )) && { print_error "端口 $np 已被占用"; continue; }
        break
    done
    sed -i -E "0,/^([[:space:]]*)port:[[:space:]]*[0-9]+/s//\1port: $np/" "$in_file"
    local server_ip; server_ip=$(m_server_ip)
    local reuse_meta; reuse_meta=$(grep -m1 '^# reuse:' "$in_file" | awk '{print $3}')
    SNELL_SERVER="$server_ip" SNELL_REUSE="${reuse_meta:-true}" \
        _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$num2.yaml" "$OUT_DIR/${PROTO}_share-$num2.txt"
    print_ok "端口已改为 $np, 客户端产物与分享已同步"
}

rebuild_client() {
    print_title "重建 Snell 客户端文件"
    list_configs
    printf "\n请输入要重建的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num")
    num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num2"; return 1; }
    local server_ip; server_ip=$(m_server_ip)
    local reuse_meta; reuse_meta=$(grep -m1 '^# reuse:' "$in_file" | awk '{print $3}')
    SNELL_SERVER="$server_ip" SNELL_REUSE="${reuse_meta:-true}" \
        _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$num2.yaml" "$OUT_DIR/${PROTO}_share-$num2.txt"
    print_ok "客户端文件已重建: $num2"
    cat "$OUT_DIR/${PROTO}_client-$num2.yaml"
}

rebuild_client_silent() { # <两位编号>
    local idx="${1:-}" f="$CONF_DIR/$PROTO-$1.yaml"
    [[ -f "$f" ]] || return 1
    local server_ip; server_ip=$(m_server_ip)
    local reuse_meta; reuse_meta=$(grep -m1 '^# reuse:' "$f" | awk '{print $3}')
    SNELL_SERVER="$server_ip" SNELL_REUSE="${reuse_meta:-true}" \
        _render_client "$idx" "$OUT_DIR/${PROTO}_client-$idx.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$idx.yaml" "$OUT_DIR/${PROTO}_share-$idx.txt"
}

# ================================
# 导出订阅
# ================================
export_subscription() {
    print_title "导出所有 Snell 节点订阅"
    local sub="$OUT_DIR/snell_subscribe.yaml"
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
        if isinstance(p, dict) and str(p.get("type", "")).lower() == "snell":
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
        print_title "Mihomo Snell 管理面板（独立版）"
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
