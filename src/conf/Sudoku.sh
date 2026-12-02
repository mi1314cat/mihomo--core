#!/bin/bash
# =============================================================
# Sudoku 节点管理（独立版）
#
# 服务端用 mihomo 原生 sudoku listener，**不装 sudoku 外部程序**。
# 依据（v1.19.32 源码 + 真机 loopback 实测）：
#   listener/inbound/sudoku.go —— key / aead-method / padding-* / table-type /
#       custom-table(s) / enable-pure-downlink / httpmask / handshake-timeout
#   adapter/outbound/sudoku.go —— 同名字段 + multiplex / http-mask-*
#   transport/sudoku/init.go   —— ED25519 私钥/公钥都会规范化成同一个
#                                 public point seed
#
# ★ 密钥两种模式，**不能混**：
#   1) UUID 共享密钥：server.key == client.key
#   2) ED25519 密钥对：server.key = 公钥, client.key = 私钥
#      （用 `mihomo generate sudoku-keypair` 生成，两边值不同但能互通）
#
# 产物约定：
#   conf/config.d/sudoku-NN.yaml      服务端 listener
#   conf/config.d/.sudoku-key-NN      ED25519 模式的客户端私钥 (600, 不参与合并)
#   out/sudoku_client-NN.yaml         客户端 proxy（订阅来源）
#   out/sudoku_share-NN.txt           单节点分享（可导入 YAML；sudoku 无 URI scheme）
# =============================================================

PROTO="sudoku"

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

custom_table_ok() {
    local s; s=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    [[ ${#s} -eq 8 && $(printf '%s' "$s" | tr -cd 'x' | wc -c) -eq 2 \
       && $(printf '%s' "$s" | tr -cd 'p' | wc -c) -eq 2 \
       && $(printf '%s' "$s" | tr -cd 'v' | wc -c) -eq 4 \
       && -z "$(printf '%s' "$s" | tr -d 'xpv')" ]]
}

# httpmask 渲染：服务端与客户端共用同一份选择（模式/路径必须一致）
render_httpmask_server() {
    local mode="$1" root="$2"
    if [[ "$mode" == "disable" ]]; then
        echo "    httpmask:"
        echo "      disable: true"
        return
    fi
    echo "    httpmask:"
    echo "      disable: false"
    echo "      mode: $mode"
    [[ -n "$root" ]] && echo "      path-root: $root"
}

render_httpmask_client() {
    local mode="$1" root="$2"
    if [[ "$mode" == "disable" ]]; then
        echo "    httpmask:"
        echo "      disable: true"
        return
    fi
    echo "    httpmask:"
    echo "      disable: false"
    echo "      mode: $mode"
    [[ -n "$root" ]] && echo "      path-root: $root"
}

_render_client() { # <idx> <out_file>
    local idx="$1" out="$2" f="$CONF_DIR/$PROTO-$1.yaml"
    local server_ip; server_ip=$(m_server_ip)
    SUDOKU_SERVER="$server_ip" \
    SUDOKU_CLIENT_KEY="$(sudoku_client_key "$idx" "$f")" \
    python3 - "$f" "$out" <<'PY'
import os, sys, yaml
src, out = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(src, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
p = {
    "name": l.get("name"),
    "type": "sudoku",
    "server": os.environ.get("SUDOKU_SERVER", ""),
    "port": l.get("port"),
    "key": os.environ.get("SUDOKU_CLIENT_KEY", ""),
}
for k in ("aead-method", "padding-min", "padding-max", "table-type",
          "custom-table", "custom-tables", "enable-pure-downlink"):
    if l.get(k) is not None:
        p[k] = l[k]
hm = l.get("httpmask")
if isinstance(hm, dict) and hm:
    p["httpmask"] = dict(hm)
else:
    p["httpmask"] = {"disable": bool(l.get("disable-http-mask", False))}
    mode = l.get("http-mask-mode")
    if mode:
        p["httpmask"]["mode"] = mode
    if l.get("path-root"):
        p["httpmask"]["path-root"] = l["path-root"]
# 客户端专属：multiplex 存在注释里（服务端没有这个字段）
for line in open(src, encoding="utf-8"):
    line = line.strip()
    if line.startswith("# multiplex:"):
        mode = line.split(":", 1)[1].strip()
        if mode and mode != "off":
            p["multiplex"] = mode
with open(out, "w", encoding="utf-8") as fh:
    yaml.safe_dump({"proxies": [p]}, fh, sort_keys=False,
                   allow_unicode=True, default_flow_style=False)
PY
}

# 客户端 key：UUID 模式 = 服务端 key；ED25519 模式 = 私钥 sidecar。
sudoku_client_key() {
    local idx="$1" f="$2" mode
    mode=$(grep -m1 '^# keymode:' "$f" | awk '{print $3}')
    if [[ "$mode" == "ed25519" ]]; then
        local side="$CONF_DIR/.sudoku-key-$idx"
        if [[ -s "$side" ]]; then
            tr -d '[:space:]' < "$side"
            return 0
        fi
        # sidecar 丢了就退回现有客户端产物里的 key（如果还在）
        local old="$OUT_DIR/${PROTO}_client-$idx.yaml"
        if [[ -f "$old" ]]; then
            python3 - "$old" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
p = (d.get("proxies") or [{}])[0]
print(p.get("key", ""))
PY
            return 0
        fi
        print_error "ED25519 客户端私钥丢失 (conf/config.d/.sudoku-key-$idx), 无法重建" >&2
        return 1
    fi
    python3 - "$f" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
print((d.get("listeners") or [{}])[0].get("key", ""))
PY
}

# ================================
# 新增
# ================================
add_config() {
    print_title "新增 Sudoku 配置（独立版）"

    preset_ask sudoku "Sudoku 推荐配置"
    local preset_id="${M_PRESET_ID:-}"

    local listen_addr; listen_addr=$(m_ask_listen_addr "::") || listen_addr="::"
    [[ -n "$listen_addr" ]] || listen_addr="::"
    local port; port=$(safe_read_port "$(random_port)") || { print_error "未指定端口, 已取消"; return 1; }
    [[ -n "$port" ]] || { print_error "端口为空, 已取消"; return 1; }

    local keymode="uuid"
    case "$preset_id" in
        sudoku-ed25519) keymode="ed25519" ;;
        sudoku-uuid|sudoku-mask) keymode="uuid" ;;
    esac
    if [[ -z "$preset_id" ]]; then
        echo "  密钥模式:" >&2
        echo "    1) UUID 共享密钥 (推荐; 服务端和客户端填同一个值)" >&2
        echo "    2) ED25519 密钥对 (服务端填公钥, 客户端填私钥)" >&2
        printf "  选择 (默认1): " >&2
        local k=""; read -r k || k=""
        [[ "$(clean_input "$k")" == "2" ]] && keymode="ed25519"
    fi

    local server_key="" client_key=""
    if [[ "$keymode" == "ed25519" ]]; then
        local pair
        pair=$("$MIHOMO_BIN" generate sudoku-keypair 2>/dev/null)
        server_key=$(printf '%s\n' "$pair" | sed -n 's/^PublicKey: //p' | head -1 | tr -d '[:space:]')
        client_key=$(printf '%s\n' "$pair" | sed -n 's/^PrivateKey: //p' | head -1 | tr -d '[:space:]')
        if [[ ${#server_key} -ne 64 || ${#client_key} -ne 128 ]]; then
            print_warn "内核未能生成 ED25519 密钥对, 已退回 UUID 共享密钥"
            keymode="uuid"; server_key=""; client_key=""
        else
            print_ok "ED25519 密钥对已生成 (服务端公钥 / 客户端私钥)"
        fi
    fi
    if [[ "$keymode" == "uuid" ]]; then
        server_key=$(cat /proc/sys/kernel/random/uuid)
        client_key="$server_key"
    fi

    local aead="chacha20-poly1305"
    local pmin=10 pmax=30
    local table="prefer_ascii" custom="" custom_list=""
    local pure=true
    local maskmode="legacy" pathroot=""
    local mux="off" hs_timeout=5

    case "$preset_id" in
        sudoku-mask)
            maskmode="stream"; mux="on" ;;
        sudoku-uuid|sudoku-ed25519)
            maskmode="legacy"; mux="off" ;;
    esac

    if [[ -z "$preset_id" ]]; then
        echo "  AEAD 加密:" >&2
        echo "    1) chacha20-poly1305 (默认)" >&2
        echo "    2) aes-128-gcm" >&2
        echo "    3) none (不建议, 无 AEAD 保护)" >&2
        printf "  选择 (默认1): " >&2
        local a=""; read -r a || a=""
        case "$(clean_input "$a")" in
            2) aead="aes-128-gcm" ;;
            3) aead="none" ;;
        esac

        printf "  填充率 padding-min (0-100, 默认 10): " >&2
        local pmn=""; read -r pmn || pmn=""
        pmn=$(clean_input "${pmn:-10}"); [[ "$pmn" =~ ^[0-9]+$ ]] && pmin="$pmn"
        printf "  填充率 padding-max (0-100, 默认 30): " >&2
        local pmx=""; read -r pmx || pmx=""
        pmx=$(clean_input "${pmx:-30}"); [[ "$pmx" =~ ^[0-9]+$ ]] && pmax="$pmx"
        (( pmax < pmin )) && { print_warn "padding-max < padding-min, 已交换"; local t=$pmin; pmin=$pmax; pmax=$t; }

        echo "  乱序表 table-type:" >&2
        echo "    1) prefer_ascii (默认)" >&2
        echo "    2) prefer_entropy" >&2
        echo "    3) up_ascii_down_entropy" >&2
        echo "    4) up_entropy_down_ascii" >&2
        printf "  选择 (默认1): " >&2
        local t=""; read -r t || t=""
        case "$(clean_input "$t")" in
            2) table="prefer_entropy" ;;
            3) table="up_ascii_down_entropy" ;;
            4) table="up_entropy_down_ascii" ;;
        esac

        printf "  自定义表 custom-table(s) (8字符, 2x/2p/4v; 多个用逗号分隔; 回车跳过): " >&2
        local ct=""; read -r ct || ct=""
        ct=$(clean_input "$ct")
        if [[ -n "$ct" ]]; then
            local -a ct_arr=()
            IFS=',' read -r -a ct_arr <<< "$ct"
            local ct_ok=1 ct_one
            for ct_one in "${ct_arr[@]}"; do
                ct_one=$(printf '%s' "$ct_one" | tr -d '[:space:]')
                custom_table_ok "$ct_one" || { ct_ok=0; break; }
            done
            if (( ct_ok == 1 )); then
                if (( ${#ct_arr[@]} == 1 )); then
                    custom=$(printf '%s' "${ct_arr[0]}" | tr -d '[:space:]')
                else
                    custom_list="$ct"
                fi
            else
                print_warn "custom-table(s) 格式不对 (每项必须 2x/2p/4v), 已忽略"
            fi
        fi

        echo "  HTTPMask 伪装:" >&2
        echo "    1) legacy (默认, 假 HTTP 头后转裸流)" >&2
        echo "    2) stream (真 HTTP 隧道, 可过 CDN)" >&2
        echo "    3) poll   (纯 HTTP 轮询)" >&2
        echo "    4) auto" >&2
        echo "    5) ws     (WebSocket 隧道)" >&2
        echo "    6) 关闭 HTTPMask" >&2
        printf "  选择 (默认1): " >&2
        local hm=""; read -r hm || hm=""
        case "$(clean_input "$hm")" in
            2) maskmode="stream" ;;
            3) maskmode="poll" ;;
            4) maskmode="auto" ;;
            5) maskmode="ws" ;;
            6) maskmode="disable" ;;
            *) maskmode="legacy" ;;
        esac
        if [[ "$maskmode" != "legacy" && "$maskmode" != "disable" ]]; then
            printf "  HTTP 路径前缀 path-root (单段字母/数字/_-; 回车跳过): " >&2
            local pr=""; read -r pr || pr=""
            pathroot=$(clean_input "$pr")
            if [[ -n "$pathroot" ]] && ! [[ "$pathroot" =~ ^[A-Za-z0-9_-]+$ ]]; then
                print_warn "path-root 只能是单段字母/数字/_- , 已忽略"; pathroot=""
            fi
        fi

        printf "  客户端 multiplex (off/auto/on, 默认 off): " >&2
        local mx=""; read -r mx || mx=""
        case "$(clean_input "$mx")" in
            auto) mux="auto" ;;
            on) mux="on" ;;
            *) mux="off" ;;
        esac

        printf "  启用纯 Sudoku 下行 enable-pure-downlink? [Y/n]: " >&2
        local pd=""; read -r pd || pd=""
        case "$(clean_input "${pd:-y}")" in n|N|no|NO) pure=false ;; esac
    fi

    local index; index=$(get_next_index)
    local in_file="$CONF_DIR/$PROTO-$index.yaml"
    local out_file="$OUT_DIR/${PROTO}_client-$index.yaml"
    local share_file="$OUT_DIR/${PROTO}_share-$index.txt"
    local sidecar="$CONF_DIR/.sudoku-key-$index"
    local server_ip; server_ip=$(m_server_ip)
    local node_tag; node_tag="$(m_node_tag Sudoku "$index" plain)${M_PRESET_TAG_SUFFIX:-}"

    {
        echo "# keymode: $keymode"
        echo "# multiplex: $mux"
        echo "listeners:"
        echo "  - name: $node_tag"
        echo "    type: sudoku"
        echo "    listen: \"$listen_addr\""
        echo "    port: $port"
        echo "    key: \"$server_key\""
        echo "    aead-method: $aead"
        echo "    padding-min: $pmin"
        echo "    padding-max: $pmax"
        echo "    table-type: $table"
        if [[ -n "$custom_list" ]]; then
            local ct_one ct_first=1
            printf '    custom-tables: ['
            IFS=',' read -r -a ct_arr <<< "$custom_list"
            for ct_one in "${ct_arr[@]}"; do
                ct_one=$(printf '%s' "$ct_one" | tr -d '[:space:]')
                (( ct_first == 1 )) || printf ', '
                printf '"%s"' "$ct_one"
                ct_first=0
            done
            printf ']\n'
        elif [[ -n "$custom" ]]; then
            echo "    custom-table: $custom"
        fi
        echo "    handshake-timeout: $hs_timeout"
        echo "    enable-pure-downlink: $pure"
        render_httpmask_server "$maskmode" "$pathroot"
    } > "$in_file"

    if [[ "$keymode" == "ed25519" ]]; then
        umask 077
        printf '%s\n' "$client_key" > "$sidecar"
        chmod 600 "$sidecar"
    else
        rm -f "$sidecar"
    fi

    _render_client "$index" "$out_file"
    cp -f "$out_file" "$share_file"
    # 独立入口直接跑脚本时也放行防火墙（面板路径重复调用是幂等的）。
    declare -F fw_open_node_file >/dev/null 2>&1 && fw_open_node_file "$in_file" || true

    print_ok "Sudoku 配置生成成功"
    echo "编号: $index" >&2
    echo "端口: $port | 密钥模式: $keymode" >&2
    echo "AEAD: $aead | padding: $pmin-$pmax | table: $table${custom:+ | custom-table: $custom}${custom_list:+ | custom-tables: $custom_list}" >&2
    echo "HTTPMask: $maskmode${pathroot:+ (path-root: $pathroot)} | multiplex: $mux | pure-downlink: $pure" >&2
    if [[ "$keymode" == "ed25519" ]]; then
        echo "服务端公钥: $server_key" >&2
        echo "客户端私钥: $client_key (另存 $sidecar, 600)" >&2
    else
        echo "共享密钥: $server_key (服务端/客户端相同)" >&2
    fi
    echo "客户端配置: $out_file" >&2
    echo "分享文件: $share_file (YAML, 可直接导入)" >&2
}

# ================================
# 查看 / 删除
# ================================
list_configs() {
    print_title "Sudoku 配置列表"
    local files=() f
    shopt -s nullglob
    files=("$CONF_DIR"/$PROTO-*.yaml)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        print_info "还没有任何 Sudoku 配置"
        return 0
    fi
    for f in "${files[@]}"; do
        python3 - "$f" <<'PY'
import sys, yaml
f = sys.argv[1]
d = yaml.safe_load(open(f, encoding="utf-8")) or {}
if not isinstance(d, dict): d = {}
l = (d.get("listeners") or [{}])[0]
hm = l.get("httpmask") or {}
print("  %-10s 端口:%-6s aead:%-18s pad:%-6s table:%-14s mask:%-8s key:%s..." % (
    f.rsplit("/", 1)[-1].replace(".yaml", ""), l.get("port", "?"),
    l.get("aead-method", "?"), "%s-%s" % (l.get("padding-min", "?"), l.get("padding-max", "?")),
    l.get("table-type", "?"), hm.get("mode", "disable" if hm.get("disable") else "legacy"),
    str(l.get("key", ""))[:12]))
PY
    done
}

delete_config() {
    print_title "删除 Sudoku 配置"
    list_configs
    printf "\n请输入要删除的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    local in_file="$CONF_DIR/$PROTO-$num2.yaml"
    [[ -f "$in_file" ]] || { print_error "编号不存在: $num"; return 1; }
    fw_close_node_file "$in_file" "$(basename "$in_file" .yaml)" 2>/dev/null || true
    rm -f "$in_file" "$CONF_DIR/.sudoku-key-$num2"
    m_out_rm_artifacts "$PROTO" "$num2" >/dev/null
    _DELETED_PROTO_TAG="$PROTO"
    print_ok "已删除 Sudoku 配置 $num"
}

# ================================
# 重建
# ================================
modify_port() {
    print_title "修改 Sudoku 监听端口"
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
    _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$num2.yaml" "$OUT_DIR/${PROTO}_share-$num2.txt"
    print_ok "端口已改为 $np, 客户端产物与分享已同步"
}

rebuild_client() {
    print_title "重建 Sudoku 客户端文件"
    list_configs
    printf "\n请输入要重建的编号: " >&2
    local num num2
    read -r num || return 0
    num=$(clean_input "$num"); num2=$(printf "%02d" "$num" 2>/dev/null) || return 0
    [[ -f "$CONF_DIR/$PROTO-$num2.yaml" ]] || { print_error "编号不存在: $num2"; return 1; }
    _render_client "$num2" "$OUT_DIR/${PROTO}_client-$num2.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$num2.yaml" "$OUT_DIR/${PROTO}_share-$num2.txt"
    print_ok "客户端文件已重建: $num2"
    cat "$OUT_DIR/${PROTO}_client-$num2.yaml"
}

rebuild_client_silent() {
    local idx="${1:-}"
    [[ -f "$CONF_DIR/$PROTO-$idx.yaml" ]] || return 1
    _render_client "$idx" "$OUT_DIR/${PROTO}_client-$idx.yaml"
    cp -f "$OUT_DIR/${PROTO}_client-$idx.yaml" "$OUT_DIR/${PROTO}_share-$idx.txt"
}

# ================================
# 导出订阅
# ================================
export_subscription() {
    print_title "导出所有 Sudoku 节点订阅"
    local sub="$OUT_DIR/sudoku_subscribe.yaml"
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
        if isinstance(p, dict) and str(p.get("type", "")).lower() == "sudoku":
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
        print_title "Mihomo Sudoku 管理面板（独立版）"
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
