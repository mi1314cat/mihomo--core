#!/usr/bin/env bash
# kctl.sh —— mihomo--core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束（严格遵守）：
#   * 本文件**不实现**任何协议生成 / 配置合并 / 证书逻辑；
#   * 只做三件事：参数校验 → 调用本项目已有脚本/读本项目已有产物 → 输出 JSON；
#   * 原有面板与脚本保持原样，本文件可随时删除而不影响项目。
#
# 用法：
#   kctl.sh version            [--json]
#   kctl.sh capabilities       [--json]
#   kctl.sh status             [--json] [--role server|client]
#   kctl.sh client list        [--json]
#   kctl.sh client import      --url <URL> | --file <PATH> [--prefix P] [--source-id ID] [--name NAME] [--dry-run] [--json]
#   kctl.sh client remove      --source-id <ID> [--json]
#   kctl.sh client check|apply [--json]
#   kctl.sh server nodes       [--json]
#   kctl.sh server node schema --proto <vless|reality|hysteria2|tuic|gen-id> [--json]
#   kctl.sh server node create --proto <gen-id|协议名> [--port N|"a-b"] [--domain D]
#                              [--params '<json>'] [--timeout S] [--json]
#     --params 认的键（**按档位**分，见 server node schema 的 field_keys）：
#        port / enc / dest / fp / self_sign + domain（流程键）
#      不适用本档位的键 → INVALID_ARGUMENT(2) + data.field（不静默忽略）
#   kctl.sh server node remove --name <片段名|tag> [--timeout S] [--json]
#   kctl.sh server node export [--name <片段名|listener 名>] [--json]
#   kctl.sh server node set-endpoint --name <片段名|listener 名> --server <域名> [--sni <域名>] [--port N] [--json]
#   kctl.sh server config validate [--json]
#   kctl.sh server upgrade [--to <ver>] [--dry-run] [--status] [--json]
#   kctl.sh service status|start|stop|restart [--json]
#
# --json 语义（V-35 修：此前这里解析了 flag 却**什么都不做**，属空操作）：
#   不加 --json  → 给人读的摘要（stdout 每行 key: value，复杂结构原样 JSON）
#   加了 --json  → 给机器读的单行 JSON（schema 见 cmd_capabilities）
#   **要解析 JSON 的调用方必须显式传 --json。** 两种模式退出码完全一致，
#   只判退出码的调用方无需改动。
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部
#   ★ server node create/remove 按 PCC 契约走：CONFLICT=4、TIMEOUT=6
#     （与上表的 4/6 语义不同，按命令区分；remove 找不到节点报 NOT_FOUND=4）。

set -u
set -o pipefail

SCHEMA=1
PROJECT="mihomo"

# ★ --json 必须在任何可能失败的逻辑**之前**解析
JSON=0
_args=()
for _a in "$@"; do
  if [[ "$_a" == "--json" ]]; then JSON=1; else _args+=("$_a"); fi
done
set -- ${_args[@]+"${_args[@]}"}

# ------------------------------------------------------------------ 输出
_json_fail() {  # $1=code $2=message $3=data(json 或 null) $4=exit
  local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
  # 非 --json 模式：错误走 stderr 的人话，stdout 保持空（避免调用方
  # 把半截 JSON 当成正常结果）。退出码两种模式一致。
  if [[ "$JSON" != "1" ]]; then
    printf 'ERROR[%s] %s\n' "$code" "$msg" >&2
    if [[ -n "$data" && "$data" != "null" ]]; then printf 'detail: %s\n' "$data" >&2; fi
    exit "$rc"
  fi
  python3 - "$code" "$msg" "$data" "$PROJECT" "$SCHEMA" "${VER:-unknown}" "${ROLE:-unknown}" <<'PY'
import json, sys
code, msg, data, project, schema, ver, role = sys.argv[1:8]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": False, "code": code, "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project, "project_version": ver, "role": role},
}, ensure_ascii=False) + "\n")
PY
  exit "$rc"
}

# "键后必须有值"的参数统一守卫。缺值（含值为空）一律 INVALID_ARGUMENT(2)，立即返回。
# 旧写法 `--url) url="${2:-}"; shift 2 ;;` 的坑：当 `--url` 是**最后一个**参数时
# `$#` 只剩 1，`shift 2` 越界（本脚本没有 set -e，越界只返回非 0）→ `$1` 仍是
# `--url`、`$#` 仍是 1 → while 条件永远成立 → **死循环**（实测 timeout 8 打到 124）。
# 所有"键+值"分支必须先过这道闸门（sing-box 侧批次 1 修过同款，这里是漏网）。
_need_value() {  # $1=选项名 $2=$#（当前剩余参数个数） $3=值
  if [[ ${2:-0} -lt 2 || -z "${3:-}" ]]; then
    _json_fail INVALID_ARGUMENT "参数 $1 缺少值（用法: $1 <VALUE>）" "null" 2
  fi
}

# 域名校验（server node set-endpoint 用）：只收**域名形态**。
# 拒绝 scheme / 路径 / 端口 / 空白 / 下划线 / IPv4 字面量 —— Argo 传的是隧道域名，
# 把 IP 也放进来会让"过 CDN"和"直连"两种意图混在一起，事后无从分辨。
# 正则只允许字母数字、连字符与点，且首尾标签必须是字母数字。
_kctl_domain_ok() {  # <域名>
  local d="${1:-}" lbl
  [[ -n "$d" && ${#d} -le 253 ]] || return 1
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
  [[ "$d" =~ ^[0-9.]+$ ]] && return 1        # IPv4 字面量
  local IFS=.
  for lbl in $d; do
    [[ -n "$lbl" && ${#lbl} -le 63 ]] || return 1
  done
  return 0
}

_json_ok() {  # $1=data(json) $2=message
  python3 - "$1" "${2:-}" "$PROJECT" "$SCHEMA" "${VER:-unknown}" "${ROLE:-unknown}" <<'PY'
import json, sys
data, msg, project, schema, ver, role = sys.argv[1:7]
try:
    d = json.loads(data)
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": True, "code": "OK", "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project, "project_version": ver, "role": role},
}, ensure_ascii=False) + "\n")
PY
}

# 人读摘要（默认模式）。
# 只把同一份 JSON 摊平成 key: value —— 不另写一套格式化逻辑，避免
# "JSON 说得对、人话说得不对"这种第二个真源。
_human_ok() {  # $1=json-string $2=message
  python3 - "$1" "${2:-}" <<'PY'
import json, sys
raw, msg = sys.argv[1], sys.argv[2]
try:
    d = json.loads(raw)
except Exception:
    d = raw
if msg and msg != "ok":          # "ok" 是默认成功语，不必再占一行
    print("ok: %s" % msg)
if isinstance(d, dict):
    for k, v in d.items():
        print("%s: %s" % (k, v if isinstance(v, str)
                          else json.dumps(v, ensure_ascii=False)))
elif d is not None:
    print(d)
PY
}

emit() {  # $1=json-string $2=message
  # V-35：这里原来是
  #     if [[ "$JSON" == "1" ]]; then _json_ok …; else _json_ok …; fi
  # 两个分支**字面相同**，于是 --json 从头到尾是个空操作 —— flag 解析了、
  # 文档里每个命令都写着它、调用方以为能切格式，实际永远只有一种输出。
  # 现在两种模式真的不同：默认人读，--json 机器读。
  if [[ "$JSON" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human_ok "$1" "${2:-}"; fi
}

# ------------------------------------------------------------------ 路径发现
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_is_root() {  # $1=dir
  [[ -n "$1" && -d "$1" ]] || return 1
  [[ -f "$1/src/client.sh" || -f "$1/client.sh" || -d "$1/conf" || -f "$1/VERSION" || -f "$1/src/VERSION" || -f "$1/mihomo" ]]
}

# ★ 真实客户端布局判据（V-30 的修复核心；V-36 收紧）。
#
# 必须是"装过客户端"才会出现的东西：conf/ 目录 + conf/providers、nodes/、
# subscriptions.json 三者之一。服务端 ensure_dirs 只建 conf、conf/config.d、
# certs、out（见 src/server.sh:50），providers/nodes/subscriptions.json 一个
# 都不建，所以纯服务端根天然判不出来。
#
# 两个**必要条件**，缺一不可（V-36 收紧，原来只判后一半，判据过宽）：
#   1) ! _is_server_layout —— 服务端硬标记 conf/config.d 一票否决。
#      服务端根上完全可能残留 nodes/、subscriptions.json（旧版本 client.* 误写
#      到这个根留下的），只按"有客户端特征"判会把**服务端根**判成客户端根，
#      进而让 import 的 gen_config 去重写服务端的 conf/config.yaml。
#      "存在 config.d 时即便也有 nodes/ 也返回 false" 就是这个意思。
#   2) 有 conf/ —— 客户端根一定带 conf/（client.sh ensure_dirs + gen_config），
#      而 _client_available 本来就要求 CLI_CONF 存在，所以这条不会误杀任何
#      "真能用"的客户端根，只是把"只有一个 nodes/ 的空壳目录"排除掉。
#
# 反面判据是 src/client.sh 存在 —— 它**不能**用：客户端与服务端在同一个仓库里，
# 服务端根的 src/ 下当然也有 client.sh，只能证明"这是本项目的检出"，不能证明
# "这台机器装了客户端"。
_is_client_layout() {  # $1=dir
  [[ -n "${1:-}" && -d "$1" ]] || return 1
  # 与 _is_server_layout 互斥：服务端布局一票否决（注释见上 1)）。
  _is_server_layout "$1" && return 1
  # 必要条件：客户端配置根目录
  [[ -d "$1/conf" ]] || return 1
  [[ -d "$1/conf/providers" || -d "$1/nodes" || -f "$1/subscriptions.json" ]]
}

# 服务端布局的唯一硬标记：conf/config.d 由服务端 ensure_dirs 独占创建，
# 客户端从不建（客户端建的是 conf/providers）。
# 刻意**不看** src/server.sh：manifest 把 server.sh 也装进客户端目录，
# 拿它判会把合法的纯客户端安装误判成服务端。
_is_server_layout() {  # $1=dir
  [[ -n "${1:-}" && -d "$1" ]] || return 1
  [[ -d "$1/conf/config.d" ]]
}

if [[ -n "${MIHOMO_ROOT:-}" ]]; then
  ROOT="$MIHOMO_ROOT"
elif [[ -n "${SRV_ROOT:-}" ]]; then
  ROOT="$SRV_ROOT"
else
  ROOT=""
  # 只保留通用路径：脚本所在目录（安装后即 $ROOT）+ 标准安装位置。
  # 严禁把开发机/审计机路径写进这里（会泄漏环境，也让别的机器行为不可预期）。
  for c in "$_script_dir" /root/catmi/mihomo /opt/mihomo /usr/local/mihomo; do
    if _is_root "$c"; then ROOT="$c"; break; fi
  done
  [[ -z "$ROOT" ]] && ROOT="$_script_dir"
fi

if [[ -n "${CLIENT_ROOT:-}" ]]; then
  :
elif [[ -n "${MIHOMO_CLIENT_ROOT:-}" ]]; then
  CLIENT_ROOT="$MIHOMO_CLIENT_ROOT"
elif _is_client_layout "$_script_dir"; then
  # 本脚本就**装在客户端根里**（manifest 把它铺到安装根，服务端/客户端各一份），
  # 此时客户端根就是它自己所在目录 —— 不该再去猜默认路径。实测影响：自定义
  # CLI_ROOT（或非 /root/catmi/mihomo-client 的客户端目录）里 `kctl.sh
  # capabilities` 会因为默认路径不存在而把角色报成 server，进而去 systemctl
  # 一台上并不存在的 mihomo-client.service。
  #
  # ★ 这条**不是** V-30 的回退：判据仍是真实客户端布局（conf/ + providers /
  #   nodes / subscriptions.json，且不能被 conf/config.d 一票否决），装在服务端
  #   根时这里恒为假；"客户端根绝不回落到服务端根" 的 P0 保护原样保留。
  CLIENT_ROOT="$_script_dir"
else
  CLIENT_ROOT="${CLIENT_ROOT:-/root/catmi/mihomo-client}"
fi
# ===================================================================
# ★★ V-30 (P0) —— 客户端根**绝不允许**回落到服务端根 ★★
#
# 事故背景（这条注释是留给下一个改这里的人的，别删）：
#   这里原本写的是
#       if [[ ! -d "$CLIENT_ROOT" && -f "$ROOT/src/client.sh" ]]; then
#           CLIENT_ROOT="$ROOT"
#       fi
#   "服务端根的 src/ 里有 client.sh" 这个条件几乎**恒真**（同一仓库），
#   于是只要客户端根不存在，服务端目录就被当成客户端根：
#       CLIENT_ROOT=$ROOT  →  CLI_CONF=$ROOT/conf
#   接着 `kctl.sh client import` 会执行 `bash $ROOT/src/client.sh sub <url>`，
#   而 src/client.sh 的 gen_config() 对配置是**全量重写**：
#       open("$CLI_CONF/config.yaml", "w")     # client.sh:479 传参, :753 写入
#   也就是直接在**服务端目录上覆盖 conf/config.yaml**（入站、证书路径、
#   规则全在里面）。更糟的是 apply_change 会先 cp 一份备份，成功后再
#   rm -f 掉备份 —— 事后没有可回滚的东西。
#   而且这段还会在服务端目录里建出 conf/providers、nodes/、settings.env、
#   .secret：一旦建过，服务端目录看起来就"像"客户端了，第二次连布局判据
#   都会被骗过（所以下面还有一道 _client_available 的冲突校验兜底）。
#
# 现在的规则：
#   1) 只有**真实客户端布局**（_is_client_layout）才允许回落；
#   2) 回落的目标只能是"脚本自己所在的那个已装好的客户端目录"；
#   3) 任何情况下 client.* 都要再过一遍 _client_available：CLI_CONF 必须
#      真实存在，且不能与服务端 conf/ 重合。做不到就 UNSUPPORTED / 退出码 3
#      —— 宁可报告"没有客户端"，也不猜。
if [[ ! -d "$CLIENT_ROOT" ]] && _is_client_layout "$ROOT"; then
  # 注意：这里 ROOT 必须是"装过客户端"的目录，不能再是"有 client.sh"的目录。
  CLIENT_ROOT="$ROOT"
fi

# 客户端各目录的默认值（与 src/client.sh 的约定保持一致）
: "${CLI_CONF:=$CLIENT_ROOT/conf}"
: "${CLI_PROVIDERS:=$CLI_CONF/providers}"
: "${CLI_NODES:=$CLIENT_ROOT/nodes}"
: "${CLI_SUBS:=$CLIENT_ROOT/subscriptions.json}"
: "${CLI_BIN:=$CLIENT_ROOT/mihomo}"

# 定位 client.sh —— **只在客户端根里找**。
# 原来这个循环里还有 "$ROOT/src/client.sh" / "$ROOT/client.sh" / "$_script_dir/…"：
# 这就是 V-30 的第二条通路 —— 就算 CLIENT_ROOT 没被回落，服务端根的 client.sh
# 也会被当成"客户端组件已安装"，于是 _json_fail UNSUPPORTED 那道检查形同虚设。
# 客户端目录是安装时用 manifest 铺的，src/client.sh 一定在里面，所以不需要
# 从服务端根借。
CLIENT_SH=""
for c in "$CLIENT_ROOT/src/client.sh" "$CLIENT_ROOT/client.sh"; do
  [[ -f "$c" ]] && { CLIENT_SH="$c"; break; }
done

# ★ 客户端能力是否真的可用（capabilities 与所有 client.* 命令共用这一条判据）。
#
# 三件事全过才算可用，缺一不可：
#   1) 找到 client.sh（只在客户端根里找，见上）；
#   2) CLI_CONF 目录**真实存在** —— gen_config 会往这里写 config.yaml，
#      目录不存在说明客户端根本没装过；只看 client.sh 存在会把未安装的
#      环境误报为可用（capabilities 早就这么修了，但 import/remove 没跟上，
#      于是"能力探测说没有、import 却真的往下走"）。
#   3) 不构成"同根双角色"冲突（见 _client_root_conflicts）。
_client_root_conflicts() {
  # 情况 A（V-36 新增，覆盖审核实测的绕过）：CLIENT_ROOT 自身就是**服务端布局**。
  #   判据是 conf/config.d —— 服务端 ensure_dirs 独占创建的硬标记，客户端从不建
  #   （客户端建的是 conf/providers）。只要它存在，无论 CLIENT_ROOT 与 ROOT 是否
  #   同一个目录、里面有没有 nodes/、subscriptions.json 这类客户端特征残留，
  #   这个根都不能当客户端用：gen_config 全量重写的路径是 $CLI_CONF/config.yaml，
  #   而 $CLI_CONF 就落在服务端的 conf/ 里。
  #   审核实测的绕过形态：
  #       MIHOMO_ROOT=/tmp/mh-other MIHOMO_CLIENT_ROOT=/tmp/mh-srv-nodes
  #   （后者是服务端根，但被旧版本 client.* 写过 nodes/）→ 修前
  #   capabilities 报 client.list supported=true、client list exit 0。
  if _is_server_layout "${CLIENT_ROOT:-}"; then
    return 0
  fi
  # 情况 B：客户端根与服务端根是同一个目录，且该目录有服务端硬标记。
  #         这就是 V-30 的现场：CLIENT_CONF 会变成服务端 conf/。
  #         情况 A 已经能覆盖它（服务端根必然有 config.d），这里显式保留，
  #         让"同根即冲突"这条规则不依赖情况 A 的写法被谁改掉。
  if [[ "${CLIENT_ROOT:-}" == "${ROOT:-}" ]] && _is_server_layout "${ROOT:-}"; then
    return 0
  fi
  # 情况 C：调用方显式导出了 CLI_CONF，而它正指着服务端的 conf/。
  #         变量是从环境继承的，可能上次跑留下的脏值。
  if _is_server_layout "${ROOT:-}" && [[ "${CLI_CONF:-}" == "${ROOT:-}/conf" ]]; then
    return 0
  fi
  return 1
}

_client_available() {
  [[ -n "${CLIENT_SH:-}" && -d "${CLI_CONF:-}" ]] || return 1
  _client_root_conflicts && return 1
  return 0
}

# 统一的"客户端不可用"出口：能力探测与每个 client.* 命令必须报同一个
# 结论，否则又是第二套真源。REASON 里带上判据，别让运维猜。
#
# V-36：冲突类原因排在**最前**。以前这里先报"未安装客户端组件"，而审核那种
# "CLIENT_ROOT 是个服务端根"的现场 client.sh 是找得到的，于是报出来的原因
# 和真实拦住它的判据完全对不上（capabilities 的 reason 更是硬编码了一句话）。
# 顺序 = 判据的优先级：先说是"服务端根"这种硬冲突，再说缺组件。
_client_unavailable_reason() {
  if [[ "${CLIENT_ROOT:-}" == "${ROOT:-}" ]] && _is_server_layout "${ROOT:-}"; then
    printf '拒绝执行: 客户端根与服务端根重合 (%s 含 conf/config.d), 导入会覆盖服务端配置' "${ROOT:-?}"
  elif _is_server_layout "${CLIENT_ROOT:-}"; then
    printf '拒绝执行: 客户端根是服务端布局 (%s 含 conf/config.d), 导入会覆盖服务端配置' "${CLIENT_ROOT:-?}"
  elif _is_server_layout "${ROOT:-}" && [[ "${CLI_CONF:-}" == "${ROOT:-}/conf" ]]; then
    printf '拒绝执行: CLI_CONF 指向服务端配置目录 (%s), 导入会覆盖服务端 config.yaml' "${CLI_CONF:-?}"
  elif [[ -z "${CLIENT_SH:-}" ]]; then
    printf '未安装客户端组件 (在 %s 下找不到 client.sh)' "${CLIENT_ROOT:-?}"
  elif [[ ! -d "${CLI_CONF:-}" ]]; then
    printf '未安装客户端组件 (客户端配置目录 %s 不存在)' "${CLI_CONF:-?}"
  else
    printf '未安装客户端组件'
  fi
}

bin_path() {
  local c
  for c in "$ROOT/mihomo" "$CLIENT_ROOT/mihomo" "$ROOT/bin/mihomo" "$CLIENT_ROOT/bin/mihomo"; do
    [[ -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  if command -v mihomo >/dev/null 2>&1; then command -v mihomo; return 0; fi
  return 1
}

# 版本号
VER="unknown"
for v in "$ROOT/VERSION" "$ROOT/src/VERSION" "$CLIENT_ROOT/VERSION" "$CLIENT_ROOT/src/VERSION" "$_script_dir/VERSION" "$_script_dir/src/VERSION"; do
  if [[ -f "$v" ]]; then VER="$(head -1 "$v" 2>/dev/null | tr -d '\r\n')"; break; fi
done
[[ -z "$VER" ]] && VER="unknown"

ROLE="${KCTL_ROLE:-unknown}"

detect_role() {
  if [[ -n "${KCTL_ROLE:-}" ]]; then printf '%s' "$KCTL_ROLE"; return; fi
  if [[ -n "${1:-}" ]]; then printf '%s' "$1"; return; fi
  # 客户端角色同样按**布局**判，不再按 "src/client.sh 是否存在" ——
  # 服务端根的 src/ 里也有 client.sh（同仓库），拿它判会把服务端报成客户端，
  # 进而让 service 去 systemctl 一台上并不存在的 mihomo-client.service。
  if _is_client_layout "$CLIENT_ROOT"; then
    printf 'client'; return
  fi
  if [[ -d "$ROOT/conf/config.d" || -f "$ROOT/src/server.sh" ]]; then
    printf 'server'; return
  fi
  # V-36：最后一道兜底也要求"不是服务端根冲突" —— 否则 CLIENT_ROOT 是服务端根、
  # ROOT 又是个空目录时，这里会报 role=client，而同一份 capabilities 里
  # client.* 全是 unsupported，等于自己打自己脸。
  if [[ -n "$CLIENT_SH" ]] && ! _client_root_conflicts; then printf 'client'; return; fi
  printf 'unknown'
}

# 目录
SRV_CONF_DIR="$ROOT/conf"
CONFIGD_DIR="$SRV_CONF_DIR/config.d"
CLIENT_CONF_DIR="$CLIENT_ROOT/conf"
CLI_PROVIDERS_DIR="$CLIENT_CONF_DIR/providers"
CLI_NODES_DIR="$CLIENT_ROOT/nodes"
CLI_SUBS_FILE="$CLIENT_ROOT/subscriptions.json"

# ------------------------------------------------------------------ version
cmd_version() {
  ROLE="$(detect_role)"
  local core="unknown"
  if b="$(bin_path)"; then core="$("$b" -v 2>/dev/null | awk 'NR==1')"; fi
  emit "$(python3 - "$PROJECT" "$VER" "$core" "$SCHEMA" <<'PY'
import json, sys
p, v, c, s = sys.argv[1:5]
print(json.dumps({"project": p, "project_version": v, "core_version": c, "schema": int(s)}))
PY
)" "ok"
}

# ------------------------------------------------------------------ capabilities
cmd_capabilities() {
  local role; role="$(detect_role)"
  local has_client="false" has_server="false"
  # 只有当**客户端配置目录真实存在**、且不与服务端根冲突时才算具备客户端能力。
  # 只看"仓库里有 client.sh"会把未安装的环境误报为可用，
  # 调用方据此走 CLI 会直接失败。
  # 与 cmd_client_import / cmd_client_remove / cmd_client_apply 共用
  # _client_available —— 探测结论和实际执行必须一致（V-35 的另一半：
  # 之前探测要求 CLI_CONF 存在，import 却只查 client.sh，两边不同源）。
  if _client_available; then has_client="true"; fi
  # 服务端组件 = conf/config.d 真实存在（安装器独占创建）。只看 src/server.sh
  # 会把源码树/残留半装目录误报成已安装（能力表撒谎，PCC 会点一个必然 3 的命令）。
  [[ -d "$CONFIGD_DIR" ]] && has_server="true"
  # ★ config.validate / node.export 的 supported 必须与"真的能跑"同源。
  #   两者的硬前置都是 conf/config.d（服务端安装器独占创建），validate 还要
  #   mihomo 二进制，export 还要 PyYAML。缺哪项就 false + reason —— 不允许
  #   "能力表 true、命令却回 UNSUPPORTED(3)"这种自相矛盾（xray 那批踩过）。
  local has_configd="false" has_bin="false" has_pyyaml="false"
  [[ -d "$CONFIGD_DIR" ]] && has_configd="true"
  bin_path >/dev/null 2>&1 && has_bin="true"
  python3 -c 'import yaml' >/dev/null 2>&1 && has_pyyaml="true"
  ROLE="$role"
  # V-36：reason 不再硬编码"未安装客户端组件"。审核指出：client.* 被拒的真实
  # 原因可能是"客户端根是服务端布局"，而调用方拿到的 reason 却是"没装客户端"，
  # 于是在错的方向上排查。这里复用 _client_unavailable_reason —— 与真正拦住
  # client.* 的是同一句话（同源）。可用时该参数不会被输出。
  local client_reason; client_reason="$(_client_unavailable_reason)"
  # 升级能力的前置：安装器 + 配置 + 单元 + systemctl。缺一项就如实报 false + 原因，
  # 免得 PCC 显示一个"点了必然失败"的按钮（RN 实战：功能已实现但能力表漏声明，
  # 面板就一直藏着这个功能）。
  local u_ok="false" u_reason=""
  if [[ ! -f "$ROOT/src/core_install.sh" ]]; then
    u_reason="缺少 src/core_install.sh（升级入口）"
  elif [[ ! -f "$CONFIGD_DIR/config.yaml" && ! -f "$SRV_CONF_DIR/config.yaml" ]]; then
    u_reason="缺少 conf/config.yaml"
  elif ! command -v systemctl >/dev/null 2>&1; then
    u_reason="本机没有 systemctl，无法重启/验证"
  elif ! systemctl cat mihomo.service >/dev/null 2>&1; then
    u_reason="没有 mihomo.service 单元"
  else
    u_ok="true"
  fi
  # schema / create --params 的前置：src/conf/all.sh（档位名单与 gen 行的真源）。
  # 缺它就既导不出字段表、也调用不了生成器 —— 两个命令一律如实报 false。
  local al_ok="false" al_reason=""
  if [[ -f "$ROOT/src/conf/all.sh" ]]; then al_ok="true"; else al_reason="缺少 src/conf/all.sh（服务端组件未安装？）"; fi
  # create 的完整前置（命令实现里的闸门 + 生成器依赖）：
  #   conf/config.d（安装根）+ src/conf/all.sh（生成器）+ 它 source/调用的
  #   env.sh / merge.py / validate.py。缺任何一项 create 都会在真跑时失败，
  #   能力表必须如实 false（不许无条件 true）。
  local create_ok="false" create_reason="" remove_ok="false" remove_reason=""
  if [[ "$has_configd" != "true" ]]; then
    create_reason="未安装服务端组件（无 conf/config.d）"
  elif [[ "$al_ok" != "true" ]]; then
    create_reason="$al_reason"
  elif [[ ! -f "$ROOT/src/lib/env.sh" || ! -f "$ROOT/src/lib/merge.py" \
          || ! -f "$ROOT/src/lib/validate.py" ]]; then
    create_reason="生成器依赖缺失（src/lib/env.sh / merge.py / validate.py）"
  else
    create_ok="true"
  fi
  if [[ "$has_configd" != "true" ]]; then
    remove_reason="未安装服务端组件（无 conf/config.d）"
  else
    local _ds _have_del=0
    for _ds in Reality.sh Trojan.sh VLESS.sh hysteria2.sh TUIC.sh AnyTLS.sh \
               Snell.sh Mieru.sh Sudoku.sh; do
      [[ -f "$ROOT/src/conf/$_ds" ]] && { _have_del=1; break; }
    done
    if [[ $_have_del -eq 1 ]]; then remove_ok="true"
    else remove_reason="缺少单协议删除脚本（src/conf/*.sh）"; fi
  fi
  # 每个协议的字段表**现算**（_m_node_field_keys 是唯一真源，schema 命令用的是
  # 同一个函数）。能力表里也不许手抄第二份 —— 抄了就会和 schema 漂。
  local cap_fields cap_protos=""
  cap_protos="$(_m_node_schema_protos)"
  cap_fields="$(
    for _p in $cap_protos; do
      printf '%s:%s\n' "$_p" "$(_m_node_schema_field_keys "$_p" | tr '\n' ',' | sed 's/,$//')"
    done
  )"
  # hy2 带宽默认值也现读（env.sh + 状态文件），能力表的 default 不许写死
  # 60/200 而与 schema 的 default 漂移。读不到时 helper 自己回落到 60/200。
  local cap_hy2_up cap_hy2_down
  read -r cap_hy2_up cap_hy2_down <<<"$(_m_node_hy2_bw_defaults)"
  emit "$(python3 - "$role" "$has_client" "$has_server" "$SCHEMA" "$CLIENT_ROOT" "$CONFIGD_DIR" "$client_reason" \
                          "$has_configd" "$has_bin" "$has_pyyaml" "$u_ok" "$u_reason" \
                          "$al_ok" "$al_reason" "$create_ok" "$create_reason" \
                          "$remove_ok" "$remove_reason" "$cap_protos" "$cap_fields" \
                          "$cap_hy2_up" "$cap_hy2_down" <<'PY'
import json, sys
role, hc, hs, schema, croot, cdir, reason, hcd, hbin, hyaml, uok, ureason, \
    alok, alreason, createok, createreason, removeok, removereason, \
    cap_protos, cap_fields, hy2_up, hy2_down = sys.argv[1:23]
b = lambda s: s == "true"
al_ok = b(alok)
al_reason = alreason or None
create_ok = b(createok)
create_reason = createreason or None
remove_ok = b(removeok)
remove_reason = removereason or None
PROTOS = [p for p in cap_protos.split() if p]
FIELDS = {}
for line in cap_fields.splitlines():
    if ":" in line:
        _p, _f = line.split(":", 1)
        FIELDS[_p] = [x for x in _f.split(",") if x]
# 两条新命令的门控逐项对齐实现里的真实闸门（cmd_server_config_validate /
# cmd_server_node_export），不另写一套判据。
v_ok = b(hcd) and b(hbin)
e_ok = b(hcd) and b(hyaml)
v_reason = None if v_ok else (
    "未安装服务端组件（无 conf/config.d）" if not b(hcd) else "找不到 mihomo 二进制")
e_reason = None if e_ok else (
    "未安装服务端组件（无 conf/config.d）" if not b(hcd) else "缺少 PyYAML（python3 -c 'import yaml' 失败）")
print(json.dumps({
  "schema": int(schema),
  "role": role,
  "commands": {
    "version":            {"supported": True, "since": 1},
    "status":             {"supported": True, "since": 1},
    "capabilities":       {"supported": True, "since": 1},
    "client.list":        {"supported": b(hc), "since": 1 if b(hc) else None,
                           "reason": None if b(hc) else reason},
    # isolated：每次导入落成独立 provider 文件（providers/<prefix>.yaml）
    # + 独立台账记录，多来源按前缀天然隔离。已在真实客户端目录副本上验证：
    # 两个来源各生成一个 provider、删除其一不影响另一个、配置校验通过。
    "client.import":      {"supported": b(hc), "since": 1 if b(hc) else None,
                           "isolated": True if b(hc) else False,
                           "isolation": "per-provider-file" if b(hc) else None,
                           "modes": ["url", "file"] if b(hc) else [],
                           "reason": None if b(hc) else reason},
    "client.remove":      {"supported": b(hc), "since": 1 if b(hc) else None,
                           "reason": None if b(hc) else reason},
    "client.check":       {"supported": b(hc), "since": 1 if b(hc) else None,
                           "reason": None if b(hc) else reason},
    "client.apply":       {"supported": b(hc), "since": 1 if b(hc) else None,
                           "reason": None if b(hc) else reason},
    "server.nodes":       {"supported": b(hs), "since": 1 if b(hs) else None,
                           "reason": None if b(hs) else
                           "未安装服务端组件（无 conf/config.d）"},
    # create：编排 all.sh --only <proto> --quick [--self-sign] [--dest] [--fp]，上游零改动。
    # 协议名单直接读 all.sh 的 ALL_GEN_IDS，不维护第二份。
    "server.node.create": {"supported": create_ok,
                           "since": 1 if create_ok else None,
                           "reason": create_reason,
                           "fields_source": "server node schema",
                           "protocols": PROTOS,
                           "note": "kctl 编排 all.sh --only --quick；--proto 必填（gen 档位名或 schema 协议名）"},
    # create --params：R2-2 新增，R5-M 扩字段（dest/fp/self_sign）。
    # PCC 的 node_schema.create_supported() 认的是**这一条**（不是上面那条）——
    # 只声明 server.node.create 而漏了这条，面板会认为内核不收 --params 并直接拒绝建节点。
    #   fields = 每个协议**现算**的字段表（与 server node schema 的 field_keys 同源）
    #   receipt = 回执里一定会出现的键；read_back_verify = 每个新字段都回读落盘
    #   YAML 复核（mihomo 对未知键静默忽略，`mihomo -t` 照样通过）。
    "server.node.create.params": (
        {"supported": create_ok, "since": 2 if create_ok else None, "json": True,
         "protocols": PROTOS,
         "fields": FIELDS,
         "params_only_keys": ["domain"],
         "flags_override_params": ["port", "domain"],
         "port_range": {"min": 1024, "max": 65535, "max_span": 200,
                        "native": True,
                        "iptables": False},
         # enc 的适用面是**listener 类型 vless**（reality 也是 vless listener）
         "enc": {"protocols": ["vless", "reality"],
                 "default": False,
                 "keygen": ["mihomo generate vless-mlkem768",
                            "mihomo generate vless-x25519"],
                 "writes": ["listener.decryption", "client.encryption"]},
         # 字段的真源与落点（都是表驱动 / 现读, 不手抄取值；协议面按 gen 表
         # 的 listener 类型现算，capabilities 与 schema 同源）
         "dest": {"protocols": ["reality", "trojan", "vmess"],
                  "source": "all.sh --dest / ALL_REALITY_DEST + resolve_batch_dest",
                  "writes": ["listener.reality-config.dest",
                             "listener.reality-config.server-names",
                             "client.sni"],
                  "default": None},
         "fp": {"protocols": ["vless", "reality", "trojan", "anytls", "vmess"],
                "source": "all.sh M_FP_VALUES（现读）+ CLIENT_FP=${CLIENT_FP:-chrome}",
                "values_from": "src/conf/all.sh:188 M_FP_VALUES",
                "writes": ["client.client-fingerprint"],
                "default": "chrome"},
         "self_sign": {"protocols": ["vless", "trojan", "hysteria2", "tuic",
                                     "anytls"],
                       "source": "all.sh --self-sign → CERT_MODE=self / "
                                 "ALL_CERT_MODE=real|self",
                       "writes": ["listener.certificate", "listener.private-key",
                                  "client.skip-cert-verify"],
                       "default": True,
                       "forced_real_when": "gen 表的 tls 列 != 1（REALITY 系根本没有"
                                           "证书段；CDN 系只认真证书）"},
         "up_down": {"protocols": ["hysteria2"],
                     "source": "src/lib/env.sh M_HY2_*_DEFAULT + <root>/.hy2-bandwidth；"
                               "ALL_HY2_UP/DOWN 注入",
                     "writes": ["client.up", "client.down"],
                     "default": [hy2_up, hy2_down]},
         "obfs": {"protocols": ["hysteria2"],
                  "source": "src/conf/hysteria2.sh ask_obfs（salamander/gecko）",
                  "writes": ["listener.obfs", "listener.obfs-password",
                             "client.obfs", "client.obfs-password"],
                  "pair": ["obfs", "obfs_password"]},
         "ports_hop": {"protocols": ["hysteria2"],
                       "source": "src/conf/hysteria2.sh ask_native_hopping",
                       "writes": ["client.ports", "client.hop-interval"],
                       "client_only": True},
         "masquerade": {"protocols": ["hysteria2"],
                        "source": "all.sh g_hysteria2 masquerade + "
                                  "src/conf/hysteria2.sh ask_masquerade",
                        "writes": ["listener.masquerade"]},
         "fingerprint": {"protocols": ["hysteria2"],
                         "source": "src/lib/cert.sh:363 cert_pin（DER SHA256）+ "
                                   "src/conf/hysteria2.sh render_client_yaml",
                         "writes": ["client.fingerprint",
                                    "client.skip-cert-verify=false"],
                         "read_back": "比对落盘证书 DER 的 SHA256"},
         "domain": {"protocols": ["vless", "reality", "trojan", "vmess",
                                   "hysteria2"],
                    "source": "all.sh CDN_DOMAIN（CDN 档位）/ ALL_HY2_SNI（hy2 客户端）"
                              " / REALITY 的 --domain 是 dest 的别名",
                    "writes": ["client.sni / CDN_DOMAIN / "
                               "listener.reality-config.dest"]},
         "excluded_fields": [
             {"name": "tls", "reason": "--no-tls 是「跳过所有需要证书的协议」的"
                                       "流程开关，不是 listener 的 tls: false；"
                                       "已接通协议的 gen 行 require-tls 列全为 1/2，"
                                       "false 只会让该档位被跳过 → 不导出"},
             {"name": "cert", "reason": "mihomo 用 conf/certs + find_cert()/scan_certs() "
                                        "自动挑证书，没有 --cert/--key"},
             {"name": "key", "reason": "同上"}],
         "receipt": ["used_defaults", "effective", "overridden_by_flags",
                     "verified", "client_config"],
         "read_back_verify": True,
         "read_back_targets": ["fragment", "client", "merged"],
          "reason": create_reason}),
    # schema：字段表真源（只读）。没有 src/conf/all.sh 就连 gen 名单都读不出，
    # 所以前置就是它 —— 与 cmd_server_node_schema 里的闸门同一个判据。
    "server.node.schema": ({"supported": True, "since": 2, "json": True,
                            "protocols": PROTOS,
                            "fields_by_proto": FIELDS,
                            "note": "字段名与 create --params 的键同源；port 带 range:true（允许 a-b 区间）；"
                                    "字段适用性来自 all.sh 的 gen 表（reality/tls 两列）+ listener 类型",
                            "argv": ["--proto", "--json"]}
                           if al_ok else
                           {"supported": False, "reason": al_reason}),
    # remove：走单协议面板菜单 3（delete_config）+ m_sync_reload，仓库里只有
    # 这一条删除路径。vmess-*/ss 片段没有对应面板脚本 → 该节点返回 UNSUPPORTED(3)。
    "server.node.remove": {"supported": remove_ok,
                           "since": 1 if remove_ok else None,
                           "reason": remove_reason,
                           "note": "编排 src/conf/<管理协议>.sh 面板菜单 3；vmess-*/ss 片段无面板脚本，返回 UNSUPPORTED"},
    # export：只读汇总 config.d/*.yaml（片段是唯一真源）+ config.yaml 里手工添加的
    # listener。只输出 name/protocol/port/config 四个字段，凭据永不进 JSON ——
    # 实现里还有一道密钥守卫（输出里一旦出现片段中的 uuid/psk/密码就整体失败）。
    "server.node.export": {"supported": e_ok, "since": 1 if e_ok else None,
                           "reason": e_reason,
                           "secrets_included": False,
                           "fields": ["name", "protocol", "port", "config"],
                           "note": "只读；secrets_included=false（不含 uuid/密码/私钥/证书私钥）；--name 按片段名或 listener 名筛选"},
    # set-endpoint：把节点"客户端可见地址"改到给定域名/端口（Argo 挂隧道用）。
    # 只写 out/ 下的客户端产物与分享链接，**绝不写 conf/config.d 片段**
    # （listener / 监听端口 / 证书 / 私钥 / REALITY 目标）。前置 = config.d 存在。
    "server.node.set-endpoint": ({"supported": b(hcd), "since": 2, "json": True,
                                  "writes": ["share_link", "client_config"],
                                  "never_writes": ["conf/config.d/<tag>.yaml（listener/端口/证书/私钥/REALITY 目标）"],
                                  "backup": "<file>.bak-<ts>", "read_back_verify": True,
                                  "idempotent": "changed:false"}
                                 if b(hcd) else
                                 {"supported": False,
                                  "reason": "未安装服务端组件（无 conf/config.d）"}),
    # validate：直接跑 mihomo -t -d <conf>（与面板/share 走的同一条内核校验路径），
    # 不自己解析 YAML 判合法性。配置坏 → INVALID_CONFIG(1) + 内核原文 tail。
    "server.upgrade":      {"supported": b(uok), "since": 1 if b(uok) else None,
                            "reason": ureason or None,
                            "auto_rollback": True if b(uok) else False,
                            "journal": "upgrade-history.jsonl" if b(uok) else None,
                            "verify": ["unit_active", "config_valid", "port_listening"] if b(uok) else [],
                            "note": "复用 src/core_install.sh；失败自动还原二进制/配置/单元并写 upgrade-history.jsonl"},
    "server.config.validate": {"supported": v_ok, "since": 1 if v_ok else None,
                               "reason": v_reason,
                               "note": "mihomo -t -d conf；坏配置返回 INVALID_CONFIG 与 output_tail"},
    "server.firewall.status": {"supported": True, "since": 1, "read_only": True,
                               "probes": ["catSafety","ufw","nft","iptables","firewalld"],
                               "fields": ["backend","writable","reason","notes"],
                               "note": "只读探测：不写防火墙规则；apply 未实现"},
    "server.firewall.plan": {"supported": True, "since": 1, "read_only": True,
                             "probes": ["catSafety","ufw","nft","iptables","firewalld"],
                             "fields": ["op","port","proto","backend","writable","reason","planned_actions","risks","notes"],
                             "note": "只读计划：计算 backend/将执行动作/风险，不写规则；apply 未实现"},
    "server.firewall.apply": {"supported": False, "since": None,
                              "reason": "未实现（只读 plan/status 已提供；不写规则）"},
    "service.control":    {"supported": True, "since": 1},
    "share.list":         {"supported": False, "reason": "未实现"},
  },
  "prefix": {"client": "M_TAG_PREFIX", "server": "M_TAG_PREFIX",
             "default": "M-", "source": "src/lib/env.sh:592"},
  "client_root": croot,
  "server_root": cdir.replace("/config.d", "") if cdir.endswith("config.d") else cdir,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ status
cmd_status() {
  local role="${1:-}"; [[ -z "$role" ]] && role="$(detect_role)"
  ROLE="$role"
  local installed="false" nodes=0 providers=0 units='{}'
  if [[ "$role" == "client" ]]; then
    [[ -d "$CLI_PROVIDERS_DIR" ]] && installed="true"
    if [[ -d "$CLI_PROVIDERS_DIR" ]]; then
      providers="$(ls "$CLI_PROVIDERS_DIR"/*.yaml 2>/dev/null | wc -l)"
      nodes="$(python3 - "$CLI_PROVIDERS_DIR" <<'PY'
import glob, re, sys
n=0
for p in glob.glob(sys.argv[1]+"/*.yaml"):
    for line in open(p, encoding="utf-8", errors="replace"):
        if re.search(r'^\s*-\s*name\s*:', line):
            n+=1
print(n)
PY
)"
    fi
  elif [[ "$role" == "server" ]]; then
    [[ -d "$CONFIGD_DIR" ]] && installed="true"
    if [[ -d "$CONFIGD_DIR" ]]; then
      nodes="$(python3 - "$CONFIGD_DIR" <<'PY'
import glob, re, sys
n=0
for p in glob.glob(sys.argv[1]+"/*.yaml"):
    txt=open(p, encoding="utf-8", errors="replace").read()
    n += len(re.findall(r'^\s*-\s*name\s*:', txt, re.M))
print(n)
PY
)"
    fi
  fi
  units="$(python3 - "$role" <<'PY'
import json, subprocess, sys
role = sys.argv[1]
names = {"client": ["mihomo-client.service"], "server": ["mihomo.service"]}.get(role, [])
out = {}
for n in names:
    def q(args):
        try:
            return subprocess.run(args, capture_output=True, text=True, timeout=5).stdout.strip()
        except Exception:
            return "unknown"
    out[n] = {"active": q(["systemctl","is-active",n]), "enabled": q(["systemctl","is-enabled",n])}
print(json.dumps(out))
PY
)"
  local core=""; if b="$(bin_path)"; then core="$("$b" -v 2>/dev/null | awk 'NR==1')"; fi
  emit "$(python3 - "$role" "$installed" "$nodes" "$providers" "$units" "$core" "$CLIENT_ROOT" "$ROOT" <<'PY'
import json, sys
role, installed, nodes, providers, units, core, croot, root = sys.argv[1:9]
print(json.dumps({
  "role": role, "installed": installed == "true",
  "node_count": int(nodes or 0), "provider_count": int(providers or 0),
  "units": json.loads(units), "core_version": core,
  "client_root": croot, "root": root,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ client list
cmd_client_list() {
  # 只读命令，但能力探测说不支持时这里也必须说不支持 —— 否则调用方看到的
  # 是"capabilities 不支持 / list 却成功返回空列表"，两种真源。
  _client_available || _json_fail UNSUPPORTED "$(_client_unavailable_reason)" \
    "$(printf '{"client_root":"%s","cli_conf":"%s"}' "$CLIENT_ROOT" "$CLI_CONF")" 3
  ROLE=client
  python3 - "$CLIENT_ROOT" "$CLI_SUBS_FILE" "$CLI_PROVIDERS_DIR" <<'PY' > /tmp/.kctl-cl.$$
import json, os, sys, glob, re
croot, subs_file, prov_dir = sys.argv[1:4]
subs = []
if os.path.isfile(subs_file):
    try:
        doc = json.load(open(subs_file, encoding="utf-8"))
        subs = doc.get("subscriptions") or doc.get("subs") or []
    except Exception:
        subs = []
def count_names(path):
    n = 0
    try:
        for line in open(path, encoding="utf-8", errors="replace"):
            if re.search(r'^\s*-\s*name\s*:', line):
                n += 1
    except Exception:
        pass
    return n
# providers map
prov_files = {}
if os.path.isdir(prov_dir):
    for p in glob.glob(os.path.join(prov_dir, "*.yaml")):
        prov_files[os.path.basename(p)[:-5]] = {"file": os.path.basename(p), "node_count": count_names(p), "path": p}
by_prefix = {}
for pf, info in prov_files.items():
    by_prefix[pf] = info["node_count"]
subs_out = []
for s in subs:
    pre = (s.get("prefix") or s.get("id") or "").strip()
    subs_out.append({
        "source_id": pre,
        "name": s.get("name") or pre,
        "prefix": pre,
        "kind": s.get("kind", ""),
        "url_set": bool(s.get("url")),
        "url_host": (lambda u: (u.split("//",1)[-1].split("/",1)[0] if "//" in u else u.split("/",1)[0]) if u else "")(s.get("url") or ""),
        "nodes_declared": s.get("nodes"),
        "nodes_found": by_prefix.get(pre, 0),
        "added_at": s.get("added_at", ""),
    })
# providers not in subs
sub_prefixes = { (s.get("prefix") or s.get("id") or "").strip() for s in subs }
extra = []
for pre, info in prov_files.items():
    if pre not in sub_prefixes:
        extra.append({"prefix": pre, "file": info["file"], "node_count": info["node_count"]})
total_nodes = sum(v["node_count"] for v in prov_files.values())
print(json.dumps({
    "client_root": croot,
    "subscription_count": len(subs),
    "provider_count": len(prov_files),
    "node_count": total_nodes,
    "subscriptions": subs_out,
    "extra_providers": extra,
}, ensure_ascii=False))
PY
  local out; out="$(cat /tmp/.kctl-cl.$$ 2>/dev/null)"; rm -f /tmp/.kctl-cl.$$
  [[ -z "$out" ]] && out='{"client_root":"'"$CLIENT_ROOT"'","subscription_count":0,"provider_count":0,"node_count":0,"subscriptions":[],"extra_providers":[]}'
  emit "$out" "ok"
}

# ------------------------------------------------------------------ client import
cmd_client_import() {
  # V-35：这里原来只查 [[ -n "$CLIENT_SH" ]]，而 capabilities 那时已经要求
  # CLI_CONF 真实存在 —— 探测说"不支持"，import 却照样往下跑（并且真的会
  # 让 client.sh 去重写 $CLI_CONF/config.yaml）。现在两边同源。
  _client_available || _json_fail UNSUPPORTED "$(_client_unavailable_reason)" \
    "$(printf '{"client_root":"%s","cli_conf":"%s"}' "$CLIENT_ROOT" "$CLI_CONF")" 3
  local url="" file="" prefix="" sid="" name="" dry=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # V-36：所有"键+值"参数统一过 _need_value。原来的 `shift 2` 在键是
      # 最后一个参数时越界不前进 → while 死循环（timeout 8 → 124）。
      --url)       _need_value --url       "$#" "${2:-}"; url="$2";    shift 2 ;;
      --file)      _need_value --file      "$#" "${2:-}"; file="$2";   shift 2 ;;
      --prefix)    _need_value --prefix    "$#" "${2:-}"; prefix="$2"; shift 2 ;;
      --source-id) _need_value --source-id "$#" "${2:-}"; sid="$2";    shift 2 ;;
      --name)      _need_value --name      "$#" "${2:-}"; name="$2";   shift 2 ;;
      --dry-run) dry=1; shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$url" || -n "$file" ]] || _json_fail INVALID_ARGUMENT "必须给 --url 或 --file" "null" 2
  local src="${url:-$file}"
  # 推导 CLIENT_SUB_NAME
  local csub="${name:-${prefix:-${sid:-}}}"
  if [[ -z "$csub" ]]; then
    csub="$(printf '%s' "$src" | sed -E 's#^https?://##; s#[/:?&=].*$##; s#[^A-Za-z0-9._-]#-#g' | cut -c1-24)"
  fi
  [[ -n "$csub" ]] || _json_fail INVALID_ARGUMENT "无法推导名称，请用 --prefix/--name 指定" "null" 2

  local before after
  before="$(ls "$CLI_PROVIDERS_DIR"/*.yaml 2>/dev/null | wc -l)"
  if [[ "$dry" == "1" ]]; then
    emit "$(python3 - "$src" "$csub" "$before" <<'PY'
import json, sys
src, csub, before = sys.argv[1:4]
print(json.dumps({"dry_run": True, "source": src, "client_sub_name": csub,
                  "provider_count_before": int(before),
                  "would_call": "bash client.sh sub <source> (CLIENT_SUB_NAME=%s)" % csub}))
PY
)" "dry-run"
    return 0
  fi

  # 记录导入前 provider 列表
  local before_list after_list new_provider=""
  before_list="$(ls "$CLI_PROVIDERS_DIR"/*.yaml 2>/dev/null | sed 's#.*/##' | sort)"
  local out rc
  out="$(CLIENT_ROOT="$CLIENT_ROOT" CLI_ROOT="$CLIENT_ROOT" CLI_BIN="$(bin_path 2>/dev/null || echo "$CLIENT_ROOT/mihomo")" \
        CLIENT_SUB_NAME="$csub" bash "$CLIENT_SH" sub "$src" 2>&1 </dev/null)"
  rc=$?
  after="$(ls "$CLI_PROVIDERS_DIR"/*.yaml 2>/dev/null | wc -l)"
  after_list="$(ls "$CLI_PROVIDERS_DIR"/*.yaml 2>/dev/null | sed 's#.*/##' | sort)"
  # 找新增或变更的 provider
  new_provider="$(comm -13 <(printf '%s\n' "$before_list") <(printf '%s\n' "$after_list") | awk 'NR==1' | sed 's/\.yaml$//')"
  if [[ -z "$new_provider" ]]; then
    # 可能原地更新：取 url 匹配的 subscription
    new_provider="$csub"
  fi
  # 尝试从 subscriptions.json 取真实 prefix（http 导入）
  local real_sid=""
  if [[ -f "$CLI_SUBS_FILE" ]]; then
    real_sid="$(python3 - "$CLI_SUBS_FILE" "$src" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
url = sys.argv[2].strip()
for s in (d.get("subscriptions") or d.get("subs") or []):
    if (s.get("url") or "").strip() == url:
        print(s.get("prefix") or s.get("id") or "")
        break
PY
)"
  fi
  [[ -n "$real_sid" ]] && new_provider="$real_sid"
  # 如果用户指定了 source-id，且真实 prefix 不同，仍报告真实 prefix（remove 要用真实）
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "导入失败: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')" \
      "$(python3 - "$new_provider" "$before" "$after" <<'PY'
import json, sys
print(json.dumps({"source_id": sys.argv[1], "provider_count_before": int(sys.argv[2]), "provider_count_after": int(sys.argv[3])}))
PY
)" 1
  fi
  emit "$(python3 - "$new_provider" "$before" "$after" "$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)" <<'PY'
import json, sys
sid, b, a, log = sys.argv[1:5]
print(json.dumps({"source_id": sid, "provider_count_before": int(b),
                  "provider_count_after": int(a), "log_tail": log}, ensure_ascii=False))
PY
)" "imported"
}

# ------------------------------------------------------------------ client remove
cmd_client_remove() {
  _client_available || _json_fail UNSUPPORTED "$(_client_unavailable_reason)" \
    "$(printf '{"client_root":"%s","cli_conf":"%s"}' "$CLIENT_ROOT" "$CLI_CONF")" 3
  local sid=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source-id) _need_value --source-id "$#" "${2:-}"; sid="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$sid" ]] || _json_fail INVALID_ARGUMENT "必须给 --source-id" "null" 2

  # source client.sh 以复用 subs_get/subs_del/apply_change
  export CLI_ROOT="$CLIENT_ROOT" CLIENT_ROOT="$CLIENT_ROOT"
  export CLI_BIN="$(bin_path 2>/dev/null || echo "$CLIENT_ROOT/mihomo")"
  # shellcheck source=/dev/null
  source "$CLIENT_SH"

  # 解析来源：--source-id 允许是 prefix / id / name 三者之一。
  # 三者不是一回事：provider 文件名由导入时的 prefix 决定，
  # 而调用方通常只知道它自己传的 source-id。若只按 prefix 精确匹配，
  # 传入不匹配的值时会静默什么都不删（实测踩过）。
  local rec="" prefix="$sid" matched=""
  matched="$(python3 - "$CLI_SUBS" "$sid" <<'PY'
import json, sys
path, want = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(path, encoding="utf-8"))
except Exception:
    d = {}
subs = d.get("subscriptions") or d.get("subs") or []
for s in subs:
    if want in (s.get("prefix"), s.get("id"), s.get("name")):
        print(json.dumps({"prefix": s.get("prefix") or "", "id": s.get("id") or "",
                          "name": s.get("name") or ""}, ensure_ascii=False))
        break
PY
)"
  if [[ -n "$matched" ]]; then
    rec="$matched"
    prefix="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("prefix") or "")' "$matched")"
    [[ -n "$prefix" ]] || prefix="$sid"
  fi

  # 幂等：不存在
  if [[ -z "$rec" && ! -f "$CLI_PROVIDERS/$prefix.yaml" && ! -f "$CLI_PROVIDERS/$sid.yaml" \
        && ! -f "$CLI_NODES/$prefix.txt" ]]; then
    emit "$(python3 - "$sid" <<'PY'
import json, sys
print(json.dumps({"source_id": sys.argv[1], "removed": False, "reason": "source not found (idempotent)"}))
PY
)" "ok"
    return 0
  fi

  # 删除 provider 文件与该前缀的节点记录。
  # V-36：这里原是 `rm ... || true` / `subs_del ... || true` —— 删除失败（只读
  # 挂载、权限、台账 JSON 损坏）被**静默吞掉**，命令照样报 removed，用户以为
  # 删干净了，实际 provider 还在、下次 apply 又把节点写回配置。现在失败一律
  # 记进 warnings（stderr 也打一条 WARN），并在结果里如实字段化；删完再复核
  # 一遍文件是否真的消失，绝不假装成功。
  local -a warns=()
  local f
  rm -f "$CLI_PROVIDERS/$prefix.yaml" "$CLI_PROVIDERS/$sid.yaml" 2>/dev/null \
    || warns+=("provider 文件删除失败: $CLI_PROVIDERS/$prefix.yaml")
  rm -f "$CLI_NODES/$prefix.txt" "$CLI_NODES/$prefix.meta" 2>/dev/null \
    || warns+=("节点记录删除失败: $CLI_NODES/$prefix.txt")
  rm -f "$CLI_NODES/$prefix"* 2>/dev/null \
    || warns+=("节点文件删除失败: $CLI_NODES/$prefix*")
  for f in "$CLI_PROVIDERS/$prefix.yaml" "$CLI_PROVIDERS/$sid.yaml" \
           "$CLI_NODES/$prefix.txt" "$CLI_NODES/$prefix.meta"; do
    [[ -e "$f" ]] && warns+=("删除后文件仍存在: $f")
  done
  # 复用 subs_del；台账不存在且本来就没有记录时不算失败（本地文件导入无台账）。
  if [[ -f "$CLI_SUBS" ]]; then
    if ! subs_del "$prefix" >/dev/null 2>&1; then
      warns+=("订阅台账删除失败 (subs_del $prefix): $CLI_SUBS")
    elif [[ -n "$rec" ]] && [[ -n "$(subs_get "$prefix" 2>/dev/null || true)" ]]; then
      warns+=("订阅台账仍保留记录: $prefix ($CLI_SUBS)")
    fi
  elif [[ -n "$rec" ]]; then
    warns+=("订阅台账缺失, 记录未删除: $CLI_SUBS")
  fi
  for f in "${warns[@]+"${warns[@]}"}"; do printf 'WARN: %s\n' "$f" >&2; done

  # apply_change 全量重建 + 重启
  local apply_out rc
  apply_out="$(apply_change 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "apply_change 失败: $(printf '%s' "$apply_out" | tail -3 | tr '\n' ' ')" \
      "$(python3 - "$prefix" <<'PY'
import json, sys
print(json.dumps({"source_id": sys.argv[1], "removed": True, "apply_ok": False}))
PY
)" 1
  fi
  # 结果里如实带上 warnings；有 warning 时 message 也改，别让调用方把
  # "部分删除失败"当成 "removed"（退出码仍是 0：节点确实已从配置里移除，
  # 但残留文件需要人处理 —— 这属于"半成功"，不是内部错误）。
  local warn_json="[]" msg="removed"
  if [[ ${#warns[@]} -gt 0 ]]; then
    warn_json="$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1:],ensure_ascii=False))' "${warns[@]}")"
    msg="removed_with_warnings"
  fi
  emit "$(python3 - "$prefix" "$warn_json" <<'PY'
import json, sys
print(json.dumps({"source_id": sys.argv[1], "removed": True, "apply_ok": True,
                  "warnings": json.loads(sys.argv[2])}, ensure_ascii=False))
PY
)" "$msg"
}

# ------------------------------------------------------------------ client check
cmd_client_check() {
  _client_available || _json_fail UNSUPPORTED "$(_client_unavailable_reason)" \
    "$(printf '{"client_root":"%s","cli_conf":"%s"}' "$CLIENT_ROOT" "$CLI_CONF")" 3
  ROLE=client
  local bin
  if ! bin="$(bin_path)"; then _json_fail DEPENDENCY_MISSING "找不到 mihomo 二进制" "null" 7; fi
  local out rc
  out="$("$bin" -t -d "$CLIENT_CONF_DIR" 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "配置检查失败: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')" \
      "$(python3 - "$CLIENT_CONF_DIR" "$rc" <<'PY'
import json, sys
print(json.dumps({"conf": sys.argv[1], "exit_code": int(sys.argv[2])}))
PY
)" 1
  fi
  emit "$(python3 - "$CLIENT_CONF_DIR" "$out" <<'PY'
import json, sys
print(json.dumps({"conf": sys.argv[1], "ok": True, "log_tail": sys.argv[2][-400:]}))
PY
)" "ok"
}

# ------------------------------------------------------------------ client apply
cmd_client_apply() {
  _client_available || _json_fail UNSUPPORTED "$(_client_unavailable_reason)" \
    "$(printf '{"client_root":"%s","cli_conf":"%s"}' "$CLIENT_ROOT" "$CLI_CONF")" 3
  export CLI_ROOT="$CLIENT_ROOT" CLIENT_ROOT="$CLIENT_ROOT"
  export CLI_BIN="$(bin_path 2>/dev/null || echo "$CLIENT_ROOT/mihomo")"
  # shellcheck source=/dev/null
  source "$CLIENT_SH"
  local out rc
  out="$(apply_change 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "apply 失败: $(printf '%s' "$out" | tail -3 | tr '\n' ' ')" "null" 1
  fi
  emit "$(python3 - "$(printf '%s' "$out" | tail -2 | tr '\n' ' ' | cut -c1-300)" <<'PY'
import json, sys
print(json.dumps({"action": "apply", "ok": True, "log_tail": sys.argv[1]}))
PY
)" "ok"
}

# ------------------------------------------------------------------ server node create/remove
# 协议名单的唯一真源是 src/conf/all.sh 的 ALL_GEN_IDS（gen 名单）。这里保留一份
# 同样的副本，只在 all.sh 读不出来时兜底；能读出时**一律以 all.sh 为准** ——
# 上游零改动是这层适配的底线，两份名单漂移时以真源为准而不是以副本为准。
M_NODE_PROTOS="reality reality-grpc reality-xhttp vmess-mkcp vmess-mekya cdn-v-ws cdn-v-grpc cdn-m-ws cdn-m-grpc cdn-t-ws cdn-t-grpc trojan trojan-grpc vmess-reality vmess-grpc trojan-tls vless-ws xhttp-tls xhttp-split xhttp-cdn hysteria2 tuicv5 anytls ss snell snell-v6 mieru sudoku"

# 片段前缀（管理协议）→ 单协议面板脚本。删除**只能**走它们的「删除配置」菜单：
# 这些脚本只接受 `add` 一个参数，delete_config 是纯交互函数（只读 stdin），
# 仓库里没有 `del <编号>` 这种非交互入口。菜单 3 是删除（9 个面板已逐一核对），
# 且删除后会调用 m_sync_reload + share_revoke_on_delete —— 证书回收、防火墙规则、
# CDN 回源、客户端产物、分享链接都在那条路径里，kctl 不另写一套。
_m_node_del_script() {  # $1=管理协议 → 脚本名（stdout）
  case "$1" in
    reality)   printf 'Reality.sh' ;;
    trojan)    printf 'Trojan.sh' ;;
    vless)     printf 'VLESS.sh' ;;
    hysteria2) printf 'hysteria2.sh' ;;
    tuicv5)    printf 'TUIC.sh' ;;
    anytls)    printf 'AnyTLS.sh' ;;
    snell)     printf 'Snell.sh' ;;
    mieru)     printf 'Mieru.sh' ;;
    sudoku)    printf 'Sudoku.sh' ;;
    *)         printf '' ;;
  esac
}

_m_node_gen_ids() {  # stdout: all.sh 的 ALL_GEN_IDS（空格分隔）
  local allsh="$ROOT/src/conf/all.sh" ids=""
  if [[ -f "$allsh" ]]; then
    # 原来这里是 `sed -n '.../p' "$allsh" | head -1`。head 拿到第一行就退出,
    # sed 若还在写就被 SIGPIPE 杀掉（141）; 本文件开着 `set -o pipefail`,
    # 于是整条管道非零 → ids 可能拿到空串 → 静默回落到下面硬编码的副本。
    # 那样"以 all.sh 为唯一真源"就名存实亡, 用户会看到"all.sh 里明明有这个
    # 档位, kctl 却说不支持"。
    # 改法: 用 awk 自己取首个并 exit —— 没有管道, 也就不存在上游吃 SIGPIPE。
    ids="$(awk -F'"' '/^ALL_GEN_IDS="/ { print $2; exit }' "$allsh")"
  fi
  printf '%s' "${ids:-$M_NODE_PROTOS}"
}

_m_node_frags() {  # stdout: config.d 里的片段名（不含目录），每行一个
  local f
  shopt -s nullglob
  for f in "$CONFIGD_DIR"/*.yaml; do printf '%s\n' "${f##*/}"; done
  shopt -u nullglob
}

# 端口是否已被占用 —— 监听中，或已被现有片段声明。
# 必须两边都看：all.sh 的 next_port 也会把 config.d 里的旧端口算进 used，
# 只查 ss 会漏掉"片段在、服务没起"这种现场，于是 all.sh 悄悄换到别的端口。
_m_node_port_used() {  # $1=端口
  local p="$1" f
  ss -tulnH 2>/dev/null | grep -qE "[:.]${p}[[:space:]]" && return 0
  shopt -s nullglob
  for f in "$CONFIGD_DIR"/*.yaml; do
    if awk -v p="$p" '
        /^[[:space:]]*port:[[:space:]]*/ {
          v=$2; gsub(/["\047]/, "", v)
          if (v == p) { found=1; exit }
          if (v ~ /^[0-9]+-[0-9]+$/) { split(v, a, "-"); if (a[1] <= p && p <= a[2]) { found=1; exit } }
        }
        END { exit(found ? 0 : 1) }' "$f"; then
      shopt -u nullglob; return 0
    fi
  done
  shopt -u nullglob
  return 1
}

# 失败时 data 里的细节。全部交给 python 生成，避免手拼 JSON 被引号/换行打破。
_m_node_errdata() {  # $1=proto $2=port $3=rc $4=node
  python3 - "$@" <<'PY'
import json, sys
proto, port, rc, node = (sys.argv[1:5] + ["", "", "1", ""])[:4]
print(json.dumps({
    "protocol": proto or None,
    "port": int(port) if port.isdigit() else None,
    "exit_code": int(rc) if rc.lstrip("-").isdigit() else None,
    "node": node or None,
}, ensure_ascii=False))
PY
}

# fragments → conf/config.yaml 的同步校验（删除/创建共用同一条判据）。
# 输出 {"checked":bool,"missing":[{name,file}],"extra":[name]}：
#   missing = 片段里有、config.yaml 里没有（创建后同步失败 / 删除后遗留）；
#   extra   = config.yaml 里有、已无片段来源（删除后没同步下去）。
_m_node_sync_check() {
  python3 - "$CONFIGD_DIR" "$ROOT/conf/config.yaml" <<'PY'
import glob, json, os, sys
cdir, mainf = sys.argv[1:3]
try:
    import yaml
except Exception:
    print(json.dumps({"checked": False, "missing": [], "extra": []})); raise SystemExit
def listeners(path):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for doc in yaml.safe_load_all(fh):
                if isinstance(doc, dict):
                    for l in (doc.get("listeners") or []):
                        if isinstance(l, dict) and l.get("name") is not None:
                            out.append(str(l["name"]))
    except Exception:
        pass
    return out
have = set(listeners(mainf))
want = {}
for f in sorted(glob.glob(os.path.join(cdir, "*.yaml"))):
    for n in listeners(f):
        want.setdefault(n, os.path.basename(f))
print(json.dumps({
    "checked": True,
    "missing": [{"name": n, "file": want[n]} for n in want if n not in have],
    "extra": sorted(n for n in have if n not in want),
}, ensure_ascii=False))
PY
}

# ------------------------------------------------------------------ 字段表 / 参数层
# 契约: handoff/design-2026-12-12/R2-CONTRACT.md §2
#
# 已接通的协议集 = 终端 add_node 菜单的 9 个单协议脚本 + 2 个 all.sh 批量档
# （vmess / shadowsocks）。真源：src/server.sh 的 PROTO_SCRIPTS / BATCH_PROTO_ONLY
# 与 src/conf/all.sh 的 ALL_GEN_IDS；这里只列**有 gen 档位、create 走 all.sh 真能
# 落盘**的那些，不列 shadowtls/naive 这类内核只能做出站的协议。
#   vless/trojan/reality/vmess 的默认档见 _m_node_proto_alias；其它同名。
_m_node_schema_protos() {
  printf 'vless reality trojan hysteria2 tuic anytls vmess shadowsocks snell mieru sudoku'
}

# all.sh 的 gen 表整表读取（唯一解析点）。每行输出：
#   id \t 标签 \t reality \t tls \t 管理协议 \t 生成函数
# 标签里没有 TAB（all.sh 的写法），按 TAB 切安全。
_M_NODE_GEN_TABLE_CACHE=""
_m_node_gen_table() {
  # 主流程启动时读一次整表（见文件末尾的 cache 初始化）。这里用全局缓存，
  # 否则每个 helper 的 $(...) 子 shell 都要重新起一次 python —— schema
  # 一次调用里有几十个 helper，实测会慢到不可接受。
  if [[ -n "${_M_NODE_GEN_TABLE_CACHE:-}" ]]; then
    printf '%s\n' "$_M_NODE_GEN_TABLE_CACHE"
    return 0
  fi
  local allsh="$ROOT/src/conf/all.sh"
  [[ -f "$allsh" ]] || return 1
  python3 - "$allsh" <<'PY'
import re, sys
path = sys.argv[1]
pat = re.compile(r'^\s*gen\s+(\S+)\s+"([^"]*)"\s+(\d+)\s+(\d+)\s+(\S+)\s+(\S+)')
with open(path, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        m = pat.match(line)
        if m:
            print("\t".join(m.groups()))
PY
}

# 档位（gen id）→ 整行（TSV，字段顺序同 _m_node_gen_table）。
_m_node_gen_row() {  # $1=gen id
  local id="${1:-}"
  local row="${_M_NODE_GEN_ROWS["$id"]:-}"
  if [[ -n "$row" ]]; then printf '%s\n' "$row"; return 0; fi
  _m_node_gen_table | awk -F'\t' -v g="$id" '$1==g{print; exit}'
}

# 档位（gen id）→ 管理协议名。真源是 all.sh 的
#   gen <id> "标签" <reality> <tls> <管理协议> <生成函数>
_m_node_gen_mproto() {  # $1=gen id → 管理协议名（空=不认识）
  local out
  out="$(_m_node_gen_row "${1:-}" | awk -F'\t' '{print $5; exit}')"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# 档位（gen id）→ 标签（给人看）
_m_node_gen_label() {  # $1=gen id → 标签（空=不认识）
  local out
  out="$(_m_node_gen_row "${1:-}" | awk -F'\t' '{print $2; exit}')"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# 管理协议 → mihomo listener 的 `type`（内核自己的类型名）。
# 注意 reality 系的管理协议叫 reality，但 listener 的 type 就是 vless ——
# enc/decryption 只认 vless，写成 reality 就永远开不了。
_m_node_listener_type() {  # $1=管理协议 → 空=不认识
  case "$1" in
    reality|vless) printf 'vless' ;;
    trojan)        printf 'trojan' ;;
    vmess)         printf 'vmess' ;;
    hysteria2)     printf 'hysteria2' ;;
    tuicv5)        printf 'tuic' ;;
    anytls)        printf 'anytls' ;;
    ss)            printf 'shadowsocks' ;;
    snell)         printf 'snell' ;;
    mieru)         printf 'mieru' ;;
    sudoku)        printf 'sudoku' ;;
    *)             printf '' ;;
  esac
}

# schema 的协议名 → 默认档位。PCC 调 create 时传的是**协议名**（它按 schema
# 的字段表索引），而 all.sh 只认档位；不给这个映射，面板建节点会直接
# "不支持的协议: vless"。回执里用 proto_alias 如实写出实际档位。
_m_node_proto_alias() {  # $1=schema 协议名 → 默认 gen 档位
  case "$1" in
    vless)       printf 'vless-ws' ;;   # TLS+WS：不需要 Reality 密钥，自签即可用
    reality)     printf 'reality' ;;    # 同名档位（VLESS+Reality），映射是恒等
    trojan)      printf 'trojan' ;;     # Trojan+Reality（终端菜单默认档）
    hysteria2)   printf 'hysteria2' ;;
    tuic)        printf 'tuicv5' ;;
    anytls)      printf 'anytls' ;;
    vmess)       printf 'vmess-reality' ;;  # 终端批量档之一
    shadowsocks|ss) printf 'ss' ;;
    snell)       printf 'snell' ;;
    mieru)       printf 'mieru' ;;
    sudoku)      printf 'sudoku' ;;
    *)           printf '' ;;
  esac
}

# 管理协议 → schema 协议族。多个 gen 共用一个协议名（trojan / vmess …）。
_m_node_family_of_mproto() {
  case "${1:-}" in
    vless)      printf 'vless' ;;
    reality)    printf 'reality' ;;
    trojan)     printf 'trojan' ;;
    hysteria2)  printf 'hysteria2' ;;
    tuicv5)     printf 'tuic' ;;
    anytls)     printf 'anytls' ;;
    vmess)      printf 'vmess' ;;
    ss)         printf 'shadowsocks' ;;
    snell)      printf 'snell' ;;
    mieru)      printf 'mieru' ;;
    sudoku)     printf 'sudoku' ;;
    *)          printf '' ;;
  esac
}

# schema 协议名 / gen 档位 → 协议族（用于取 presets 与字段并集）。
_m_node_family_of_proto() {
  case "${1:-}" in
    vless|reality|trojan|hysteria2|tuic|anytls|vmess|snell|mieru|sudoku)
      printf '%s' "$1" ;;
    shadowsocks|ss) printf 'shadowsocks' ;;
    tuicv5)         printf 'tuic' ;;
    *)              printf '' ;;
  esac
}

_m_node_family_of_gen() {  # $1=gen id → 协议族（空=不认识）
  local g="${1:-}" row reality tls mproto fam
  [[ -n "$g" ]] || return 1
  row="${_M_NODE_GEN_ROWS["$g"]:-}"
  [[ -n "$row" ]] || row="$(_m_node_gen_row "$g")" || return 1
  [[ -n "$row" ]] || return 1
  IFS=$'\t' read -r _ _ reality _ mproto _ <<<"$row"
  fam="$(_m_node_family_of_mproto "$mproto")"
  # vless 的管理协议同时被 REALITY 档位复用；reality 列 == 1 时归 reality 族。
  [[ "$fam" == "vless" && "$reality" == "1" ]] && fam="reality"
  [[ -n "$fam" ]] || return 1
  printf '%s\n' "$fam"
}

# 协议族 → 其下所有 gen 行（TSV，格式同 _m_node_gen_table）。
_m_node_family_rows() {
  local want="${1:-}" id label reality tls mproto fn fam
  local rows="${_M_NODE_GEN_TABLE_CACHE:-$(_m_node_gen_table)}"
  while IFS=$'\t' read -r id label reality tls mproto fn; do
    [[ -n "$id" ]] || continue
    fam="$(_m_node_family_of_mproto "$mproto")"
    [[ "$fam" == "vless" && "$reality" == "1" ]] && fam="reality"
    [[ "$fam" == "$want" ]] && printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$id" "$label" "$reality" "$tls" "$mproto" "$fn"
  done <<< "$rows"
  # while 的退出码取最后一条命令（可能是未命中时 `[[ ]] && printf` 的 1），
  # 本文件开着 pipefail，调用方会把"没匹配"误判成函数失败。
  return 0
}

_m_node_family_gen_ids() {
  local fam="${1:-}"
  if [[ -n "${_M_NODE_FAMILY_IDS["$fam"]:-}" ]]; then
    printf '%s\n' "${_M_NODE_FAMILY_IDS[$fam]}"
    return 0
  fi
  _m_node_family_rows "$fam" | awk -F'\t' 'NF{print $1}'
}

# all.sh 里默认关着的档位需要显式环境开关。create 与 schema 的 presets 共用
# 这一份映射（不各写一份；值来自 all.sh 文件头文档化的开关）。
_m_node_gate_env() {  # $1=gen id → 形如 ALL_MKCP=1（空=不需要开关）
  case "${1:-}" in
    vmess-mkcp|vmess-mekya)                      printf 'ALL_MKCP=1' ;;
    vmess-reality|vmess-grpc|cdn-m-ws|cdn-m-grpc) printf 'ALL_VMESS=1' ;;
    cdn-v-grpc|cdn-t-grpc)                       printf 'ALL_CDN_GRPC=1' ;;
    ss)                                          printf 'ALL_PLAIN=1' ;;
    *)                                           printf '' ;;
  esac
}

# 协议族的字段并集（顺序 = 各 gen 的字段渲染顺序；schema / capabilities 共用）。
# 注意：这是**schema 的字段表**；create 的白名单要按最终选中的 gen 收窄
# （preset 会把 gen 换掉），两处调用同一个 _m_node_field_keys，不会各写一份。
_m_node_schema_field_keys() {
  local id fam="${1:-}" ids="${_M_NODE_FAMILY_IDS["${1:-}"]:-}"
  [[ -n "$ids" ]] || ids="$(_m_node_family_gen_ids "$fam")"
  {
    for id in $ids; do
      _m_node_field_keys "$id"
    done
    # preset 是 create --params 的字段（选 gen 档位），不是生成器字段；
    # 追加在最后，占位符字段的索引不变。
    printf 'preset\n'
  } | awk 'NF && !seen[$0]++'
}

# gen 行的 **reality / tls 两列**（真源：src/conf/all.sh 的 gen 表，现读现算）。
#   gen <id> "<标签>" <需要reality> <需要tls> <管理协议> <生成函数> [参数...]
# 返回: "reality tls"（每列一个数字；tls: 0=不用证书 1=可用自签 2=必须真证书/CDN）
# 认不出来的档位返回非 0 —— 不许猜。
_m_node_gen_flags() {  # $1=gen id
  local out
  out="$(_m_node_gen_row "${1:-}" | awk -F'\t' '{print $3, $4; exit}')"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# hysteria2 带宽的**默认值**（真源 src/lib/env.sh:793-794；状态文件可覆盖，
# 与 m_hy2_bw_get 同一读取顺序）。schema 的 default 必须等于 create 不传时
# all.sh 实际写进客户端的值 —— 不能手抄 60/200 了事。
_m_node_hy2_bw_defaults() {
  local envsh="$ROOT/src/lib/env.sh" up="" down="" st
  st="$ROOT/.hy2-bandwidth"
  if [[ -f "$st" ]]; then
    read -r up down < "$st" 2>/dev/null || true
  fi
  if [[ ! "$up" =~ ^[0-9]+$ ]] && [[ -f "$envsh" ]]; then
    up="$(sed -n 's/^M_HY2_UP_DEFAULT=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$envsh" | head -1)"
  fi
  if [[ ! "$down" =~ ^[0-9]+$ ]] && [[ -f "$envsh" ]]; then
    down="$(sed -n 's/^M_HY2_DOWN_DEFAULT=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$envsh" | head -1)"
  fi
  [[ "$up" =~ ^[0-9]+$ ]] || up=60
  [[ "$down" =~ ^[0-9]+$ ]] || down=200
  printf '%s %s\n' "$up" "$down"
}

# hysteria2 带宽的**合法区间**（真源 src/lib/env.sh:796-797 的 M_HY2_*_RANGE）。
_m_node_hy2_bw_ranges() {
  local envsh="$ROOT/src/lib/env.sh" up="" down=""
  if [[ -f "$envsh" ]]; then
    up="$(sed -n 's/^M_HY2_UP_RANGE="\(.*\)"[[:space:]]*$/\1/p' "$envsh" | head -1)"
    down="$(sed -n 's/^M_HY2_DOWN_RANGE="\(.*\)"[[:space:]]*$/\1/p' "$envsh" | head -1)"
  fi
  [[ -n "$up" ]] || up="30 100"
  [[ -n "$down" ]] || down="150 200"
  printf '%s\t%s\n' "$up" "$down"
}

# client-fingerprint 的**合法取值**：只认 all.sh 里的 M_FP_VALUES 那一行
# （all.sh:188 `M_FP_VALUES="chrome firefox safari edge ios android random"`）。
# 不在这里抄第二份 —— all.sh 增删指纹时 schema 与参数校验自动跟上。
_m_node_fp_values() {  # stdout: 空格分隔的取值；读不到返回非 0
  local allsh="$ROOT/src/conf/all.sh" v=""
  [[ -f "$allsh" ]] || return 1
  v="$(sed -n 's/^M_FP_VALUES="\(.*\)"[[:space:]]*$/\1/p' "$allsh")"
  [[ -n "$v" ]] || return 1
  printf '%s\n' "$v"
}

# hysteria2 masquerade 的默认值（真源 all.sh 的 g_hysteria2；现读，不手抄）。
_m_node_hy2_masquerade_default() {
  local allsh="$ROOT/src/conf/all.sh" v=""
  [[ -f "$allsh" ]] || { printf 'https://www.bing.com\n'; return 0; }
  v="$(awk '/^g_hysteria2\(\) \{/,/^\}/' "$allsh" \
       | sed -n 's/^[[:space:]]*masquerade:[[:space:]]*\(.*\)$/\1/p' | head -1)"
  [[ -n "$v" ]] || v="https://www.bing.com"
  printf '%s\n' "$v"
}

# 某档位（gen）**适用**的字段名，每行一个，顺序 = 渲染顺序。
#
# 这是唯一一份适用性判据：schema 的字段表（按协议族取并集后再用 show_if 收窄）、
# create 的 --params 白名单、测试里的对照表全部调这个函数，不许各写一份。
#
# 每条判据的真源（不是拍脑袋）：
#   port       全部档位 —— 片段里总有独占一行的 `port:`
#   enc        listener 类型 vless —— decryption 只认 vless（R2-2）
#   dest       gen 表 reality 列 == 1 —— 生成器写 reality-config.dest/server-names
#   fp         listener 类型 vless/trojan/vmess/anytls —— 客户端产物写
#              client-fingerprint（all.sh 的 CLIENT_FP；hy2/tuic/ss/snell/mieru/
#              sudoku 的客户端没有这个字段，写了会被内核静默丢弃）
#   self_sign  gen 表 tls 列 == 1 —— 档位真用证书且自签可用
#              （tls==2 是 CDN 档位：CF 回源不认自签，写自签必然被跳过 → 不导出）
#   up/down    listener 类型 hysteria2 —— 只有 hy2 客户端产物写 up/down（all.sh
#              g_hysteria2 的 `up: "$(m_hy2_up)"`）；默认值来自 src/lib/env.sh
#              （状态文件可覆盖），注入点见 ALL_HY2_UP/ALL_HY2_DOWN。
#   domain     CDN 档位（cdn-* / xhttp-cdn）—— 只有它们把 --domain 喂给
#              CDN_DOMAIN；REALITY 用 dest 钉 SNI，所以这里不重复导出一个 domain。
#
# 关于 **tls 字段不导出**（与契约 §1.3 表格的差异，报告里已列证据）：
#   `--no-tls` 的真实语义是"跳过所有需要证书的协议"（all.sh:836、2354-2356），
#   不是 listener 的 `tls: false`；已接通协议的 require-tls 列全是 1/2，
#   所以 tls=false 只会让 all.sh **跳过该档位**（create 必失败），
#   仓库里也没有"明文档位"（all.sh:2893 的 `# 明文档 (无 TLS)` 是空注释）。
#   导出一个永远只能用默认值的开关 = 撒谎，故不导出。
_m_node_field_keys() {  # $1=gen id → 每行一个字段名；认不出的档位返回 1
  local gen="${1:-}" row _id _label reality tls mproto _fn ltype
  [[ -n "$gen" ]] || return 1
  row="${_M_NODE_GEN_ROWS["$gen"]:-}"
  [[ -n "$row" ]] || row="$(_m_node_gen_row "$gen")" || return 1
  [[ -n "$row" ]] || return 1
  IFS=$'\t' read -r _id _label reality tls mproto _fn <<<"$row"
  ltype="$(_m_node_listener_type "$mproto")"
  printf 'port\n'
  if [[ "$ltype" == "vless" ]]; then printf 'enc\n'; fi
  if [[ "$reality" == "1" ]]; then printf 'dest\n'; fi
  case "$ltype" in
    vless|vmess|anytls) printf 'fp\n' ;;
    trojan)
      # all.sh 的 g_trojan_tls 客户端产物**没有** client-fingerprint
      #（standalone Trojan.sh 才有）；schema 以实际落盘为准，不能跟着协议
      # 类型一刀切。其它 trojan 档位（reality/grpc/CDN）都写。
      [[ "$gen" == "trojan-tls" ]] || printf 'fp\n' ;;
  esac
  if [[ "$tls" == "1" ]]; then printf 'self_sign\n'; fi
  if [[ "$ltype" == "hysteria2" ]]; then
    printf 'up\ndown\ndomain\nobfs\nobfs_password\nports\nhop_interval\nmasquerade\nfingerprint\n'
  fi
  case "$gen" in
    cdn-*|xhttp-cdn) printf 'domain\n' ;;
  esac
  # 自定义节点名 / 监听地址：所有档位通用（all.sh 的生成器模板统一带
  # listener `name:` 与 `listen:` 行，由 M_NODE_TAG_OVERRIDE / ALL_LISTEN_ADDR
  # 注入；默认不设，生成器原生行为不变）。
  printf 'tag\nlisten_addr\n'
  return 0
}

# 端口：单个 `1024-65535`，或区间 `a-b`（1024<=a<=b<=65535 且 b-a<=200）。
# 跨度上限的理由与 hy2 面板 hop_validate_range 同源：mihomo 的 BaseOption.Port
# 会**逐端口真切 socket**（listener/inbound/base.go），200 个端口就是 200 个
# socket/fd。区间**不碰 iptables** —— 内核自己监听，不是 DNAT。
_m_node_port_check() {  # $1=值 → 0=通过；失败时 stdout 是原因
  local v="$1"
  if [[ "$v" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
    (( a >= 1024 && a <= 65535 )) || { printf '区间左端 %s 必须在 1024-65535' "$a"; return 1; }
    (( b >= 1024 && b <= 65535 )) || { printf '区间右端 %s 必须在 1024-65535' "$b"; return 1; }
    (( a <= b )) || { printf '区间倒置：左端 %s > 右端 %s' "$a" "$b"; return 1; }
    (( b - a <= 200 )) || {
      printf '区间跨度过大：%s-%s 跨 %s 个端口，上限 200（每个端口一个 socket）' \
        "$a" "$b" "$(( b - a ))"; return 1; }
    return 0
  fi
  if [[ "$v" =~ ^[0-9]+$ ]]; then
    (( v >= 1024 && v <= 65535 )) || { printf '端口必须在 1024-65535: %s' "$v"; return 1; }
    return 0
  fi
  printf '端口必须是数字或 a-b 区间: %s' "$v"
  return 1
}

_m_node_port_members() {  # $1=端口或区间 → 每行一个端口
  local v="$1"
  if [[ "$v" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    seq "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    printf '%s\n' "$v"
  fi
}

_m_node_is_range() { [[ "$1" == *-* ]]; }

# --params（JSON 对象）→ 逐字段 TSV。**所有校验都在调内核之前**（契约 §2.3）:
#   未知键 / 类型错 / 该协议不认这个键 → INVALID_ARGUMENT(2) + data.field。
# 输出:  FIELD<TAB>name<TAB>value（bool 已规范化成 1/0）
#        ERR<TAB>field<TAB>message  + 退出码 2
#
# $3 = 本档位**适用**的字段名（空格分隔，来自 _m_node_field_keys —— 唯一真源）。
# 白名单由调用方传进来，而不是这个函数里再写一份 "字段→协议" 表：那样又有
# 两处必须一致（schema 一处、校验一处），迟早漂。
_m_node_params_parse() {  # $1=json $2=listener type $3=allowed fields $4=fp 取值表 $5=up区间 $6=down区间
  python3 - "$1" "$2" "${3:-}" "${4:-}" "${5:-}" "${6:-}" <<'PY'
import ipaddress, json, re, sys
raw, ltype, allowed_s, fp_s, up_range_s, down_range_s = sys.argv[1:7]
ALLOWED = [k for k in allowed_s.split() if k]
FP_VALUES = [v for v in fp_s.split() if v]
UP_RANGE = [int(x) for x in up_range_s.split() if x.isdigit()]
DOWN_RANGE = [int(x) for x in down_range_s.split() if x.isdigit()]

# 字段"为什么不属于这个档位"的说明（只是解释文案，不是策略 —— 策略在上面
# 那份白名单里，来自 kctl 的 _m_node_field_keys 与调用方按 gen 拼的白名单）。
WHY = {
    "enc": "只适用于 vless 系 listener（decryption 只认 vless）",
    "dest": "只适用于 REALITY 档位（生成器写 reality-config.dest / server-names）",
    "fp": "只适用于客户端产物会写 client-fingerprint 的档位（vless/trojan/vmess/anytls）",
    "self_sign": "只适用于需要证书的档位（本档位不用证书，或 CDN 档位不认自签）",
    "up": "只适用于 hysteria2（只有它的客户端产物写 up/down）",
    "down": "只适用于 hysteria2（只有它的客户端产物写 up/down）",
    "domain": "只适用于 REALITY（= dest）、CDN 档位（= CDN_DOMAIN）与 hysteria2（= sni）",
    "obfs": "只适用于 hysteria2（只有它的 listener/客户端有 obfs；TUIC 的 obfs 未生成）",
    "obfs_password": "只适用于 hysteria2（与 obfs 成对写两侧的 obfs-password）",
    "ports": "只适用于 hysteria2 客户端（listener 没有 ports 字段）",
    "hop_interval": "只适用于 hysteria2 客户端（与 ports 成对）",
    "masquerade": "只适用于 hysteria2 listener（伪装站）",
    "fingerprint": "只适用于 hysteria2 客户端（证书 DER SHA256 pin；"
                   "client-fingerprint(uTLS) 是另一个字段 fp）",
}
DOMAIN_RE = re.compile(r'^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?'
                       r'(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$')


def fail(field, msg):
    print("ERR\t%s\t%s" % (field or "", msg))
    raise SystemExit(2)


def as_bool(v, field):
    if isinstance(v, bool):
        return "1" if v else "0"
    if isinstance(v, str) and v.strip().lower() in ("true", "false", "1", "0"):
        return "1" if v.strip().lower() in ("true", "1") else "0"
    fail(field, "%s 必须是布尔值 true/false，收到 %r" % (field, v))


try:
    d = json.loads(raw)
except Exception as e:                                      # noqa: BLE001
    fail("params", "--params 不是合法 JSON: %s" % e)
if not isinstance(d, dict):
    fail("params", "--params 必须是 JSON 对象（{字段: 值}）")

out = []
for k, v in d.items():
    key = str(k)
    if key not in ALLOWED:
        # 全局认识的字段但不属于本档位 → 说清为什么；完全不认识的键 → 列可用清单。
        if key in WHY:
            fail(key, "字段 `%s` %s（当前 listener 类型: %s）"
                 % (key, WHY[key], ltype or "?"))
        fail(key, "未知字段 `%s`（本档位可用: %s）"
             % (key, ", ".join(ALLOWED)))
    if key == "enc" or key == "self_sign":
        out.append((key, as_bool(v, key)))
    elif key == "port":
        if isinstance(v, bool) or not isinstance(v, (int, str)):
            fail("port", 'port 必须是数字或 "a-b" 区间字符串，收到 %r' % (v,))
        s = str(v).strip()
        if not s:
            fail("port", "port 不能为空（要么给数字/区间，要么整项不传＝内核自挑）")
        out.append(("port", s))
    elif key == "dest":
        if v is None:
            fail("dest", "dest 不能为空（要么给域名，要么整项不传＝每次从域名池现取+实测）")
        s = str(v).strip().lower()
        if not s:
            fail("dest", "dest 不能为空（要么给域名，要么整项不传＝每次从域名池现取+实测）")
        if len(s) > 253 or not DOMAIN_RE.match(s) or re.match(r'^[0-9.]+$', s):
            fail("dest", "dest 必须是域名（不是 IP，也不是空串），收到 %r" % (v,))
        out.append(("dest", s))
    elif key == "fp":
        s = "" if v is None else str(v).strip()
        if s not in FP_VALUES:
            fail("fp", "fp 取值必须是 %s 之一（真源: all.sh 的 M_FP_VALUES），收到 %r"
                 % ("/".join(FP_VALUES) or "?", v))
        out.append(("fp", s))
    elif key == "preset":
        if isinstance(v, bool) or not isinstance(v, (int, str)):
            fail("preset", "preset 必须是 gen 档位名（字符串），收到 %r" % (v,))
        s = "" if v is None else str(v).strip()
        if not s:
            fail("preset", "preset 不能为空（不给就整项不传）")
        out.append(("preset", s))
    elif key == "obfs":
        s = "" if v is None else str(v).strip().lower()
        if s not in ("salamander", "gecko"):
            fail("obfs", "obfs 只能是 salamander / gecko（内核遇到未知 type 会直接硬报错），收到 %r" % (v,))
        out.append(("obfs", s))
    elif key == "obfs_password":
        s = "" if v is None else str(v).strip()
        if not s or re.search(r'[\r\n]', s):
            fail("obfs_password", "obfs_password 不能为空，也不能含换行（与 obfs 成对；缺 password 内核硬报 missing obfs password）")
        out.append(("obfs_password", s))
    elif key == "ports":
        s = "" if v is None else str(v).strip()
        if not s:
            fail("ports", "ports 不能为空（不给就整项不传＝不做端口跳跃）")
        segs = s.split(",")
        if len(segs) > 28:
            fail("ports", "ports 最多 28 段（内核 utils.NewUnsignedRanges 硬限制）")
        for seg in segs:
            if not re.match(r'^[0-9]+(-[0-9]+)?$', seg):
                fail("ports", "ports 格式应为 30000-31000 或 1000-2000,3000，收到 %r" % (v,))
            lo_s, _, hi_s = seg.partition("-")
            lo = int(lo_s); hi = int(hi_s) if hi_s else lo
            if lo < 1024 or lo > 65535 or hi < lo or hi > 65535:
                fail("ports", "ports 段 %s 非法（需 1024-65535，且左<=右）" % seg)
        out.append(("ports", s))
    elif key == "hop_interval":
        s = "" if v is None else str(v).strip()
        if not re.match(r'^[0-9]+(-[0-9]+)?$', s):
            fail("hop_interval", "hop_interval 只接受 \"30\" 或 \"15-30\"（内核只认单区间，写 15,30 会报 invalid range），收到 %r" % (v,))
        lo_s, _, hi_s = s.partition("-")
        lo = int(lo_s); hi = int(hi_s) if hi_s else lo
        if lo <= 0 or hi < lo:
            fail("hop_interval", "hop_interval 必须 >0 且左<=右，收到 %r" % (v,))
        out.append(("hop_interval", s))
    elif key == "masquerade":
        s = "" if v is None else str(v).strip()
        if not re.match(r'^(https?|file)://\S+$', s):
            fail("masquerade", "masquerade 必须以 http:// / https:// / file:// 开头（内核报 unknown masquerade URL scheme），收到 %r" % (v,))
        out.append(("masquerade", s))
    elif key == "fingerprint":
        s = "" if v is None else str(v).strip().lower()
        if not re.match(r'^[0-9a-f]{64}$', s):
            fail("fingerprint", "fingerprint 必须是证书 DER 的 SHA256（64 位小写 hex；"
                 "与 standalone hysteria2.sh 的 cert_pin 同格式），收到 %r" % (v,))
        out.append(("fingerprint", s))
    elif key == "tag":
        s = "" if v is None else str(v).strip()
        # listener 名会原样写进 YAML 的 `name:`（不加引号），因此只接受
        # 安全字符，避免引号/换行/冒号破坏结构或让回读对不上。
        if not re.match(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$', s):
            fail("tag", "tag 只允许字母/数字/._-，且以字母或数字开头（1-128 字符），收到 %r" % (v,))
        out.append(("tag", s))
    elif key == "listen_addr":
        s = "" if v is None else str(v).strip()
        try:
            ipaddress.ip_address(s)
        except ValueError:
            fail("listen_addr", "listen_addr 必须是 IP 地址（0.0.0.0 / 127.0.0.1 / :: 等），不能是域名或主机名，收到 %r" % (v,))
        out.append(("listen_addr", s))
    elif key in ("up", "down"):
        # 与 src/lib/env.sh 的 m_hy2_bw_set 同一判据：裸数字 + 落在区间内。
        # 单位 Mbps；写成 "60 mbps" / 小数会被内核静默变 0（见 env.sh:786-790）。
        if isinstance(v, bool) or not isinstance(v, (int, str)):
            fail(key, "%s 必须是整数（Mbps），收到 %r" % (key, v))
        s = str(v).strip()
        if not re.match(r'^[0-9]+$', s):
            fail(key, "%s 必须是整数（Mbps，裸数字），收到 %r" % (key, v))
        lo_hi = UP_RANGE if key == "up" else DOWN_RANGE
        if len(lo_hi) == 2 and not (lo_hi[0] <= int(s) <= lo_hi[1]):
            fail(key, "%s=%s 超出允许区间 %d-%d Mbps（真源: src/lib/env.sh 的 "
                 "M_HY2_%s_RANGE）" % (key, s, lo_hi[0], lo_hi[1], key.upper()))
        out.append((key, str(int(s))))
    else:                                                   # preset / domain
        out.append((key, "" if v is None else str(v).strip()))

for k, v in out:
    print("FIELD\t%s\t%s" % (k, v))
PY
}

# 从 --params JSON 里**只读**一个键（不做白名单校验；用于先拿到 preset 再
# 决定字段表）。JSON 不合法 / 键不存在 → 空输出；真正的错误由后面的
# _m_node_params_parse 报（不在"先看一眼"这一步吃掉错误码）。
_m_node_params_peek() {  # $1=json $2=key
  python3 - "$1" "$2" <<'PY'
import json, sys
raw, key = sys.argv[1:3]
try:
    d = json.loads(raw)
except Exception:                                        # noqa: BLE001
    raise SystemExit(0)
if isinstance(d, dict) and key in d:
    v = d[key]
    if isinstance(v, bool) or isinstance(v, (dict, list)):
        raise SystemExit(0)
    print("" if v is None else str(v).strip())
PY
}

# enc=true 的密钥材料：**只认内核自己的命令**（契约 §2.2）。
#   `mihomo generate vless-mlkem768` / `vless-x25519` 会打印一段
#     ----------------------- Lazy-Config -----------------------
#     [Server] decryption: "mlkem768x25519plus.native.600s.<...>"
#     [Client] encryption: "mlkem768x25519plus.native.0rtt.<...>"
#   ★ 实测（RN 2026-12-12）: `mihomo generate <不存在的子命令>` 的**退出码是 0
#     且没有输出** —— 所以别看 rc，必须解析出两半才算成功。拿不到就
#     UNSUPPORTED(3)+reason，绝不自己编串、绝不静默降级成明文。
# 输出: DEC<TAB>值 / ENC<TAB>值 / METHOD<TAB>vless-mlkem768|vless-x25519
_m_node_enc_material() {  # 0=成功；失败时 stdout 是 reason
  local b out method dec enc
  if ! b="$(bin_path)"; then
    printf '找不到 mihomo 二进制（generate 子命令不可用）'
    return 1
  fi
  for method in vless-mlkem768 vless-x25519; do
    out="$("$b" generate "$method" 2>/dev/null)" || out=""
    [[ -n "$out" ]] || continue
    # ★ 取第一行不用 `| head -1`：本文件开着 pipefail，head 拿到第一行就退出,
    #   上游 sed 还在写就吃 SIGPIPE(141)，整条管道变成失败 —— 表现是"偶尔拿不到
    #   密钥", 极难复现。awk 'NR==1' 会读完输入，不会让上游吃信号。
    dec="$(printf '%s\n' "$out" | sed -n 's/^\[Server\][[:space:]]*decryption:[[:space:]]*//p' \
           | awk 'NR==1' | sed 's/^"//; s/"$//')"
    enc="$(printf '%s\n' "$out" | sed -n 's/^\[Client\][[:space:]]*encryption:[[:space:]]*//p' \
           | awk 'NR==1' | sed 's/^"//; s/"$//')"
    # 两半都必须像真的（内核自己拼的串一律以 mlkem768x25519plus. 开头）。
    if [[ "$dec" == mlkem768x25519plus.* && "$enc" == mlkem768x25519plus.* ]]; then
      printf 'METHOD\t%s\nDEC\t%s\nENC\t%s\n' "$method" "$dec" "$enc"
      return 0
    fi
  done
  printf '内核 `%s generate vless-mlkem768|vless-x25519` 没有输出可用的密钥对（内核版本可能太老）' \
    "$b"
  return 1
}

# ------------------------------------------------------------------ server node schema
# `kctl.sh server node schema --proto <p> [--json]`
# 只读、无副作用。字段形状对齐 xray/sing-box：
#   {name,label,type,default,required,group,help,values?,show_if?,advanced?}
# 另外这里是 mihomo 自己的两个附加键：
#   port.range = true  —— PCC 据此放开 `a-b`（PCC §4.1 is_range_port 认的就是它）
#   enc 只有 vless 有；type=bool
cmd_server_node_schema() {
  local proto="" all_flag=0
  while (( $# )); do
    case "$1" in
      --proto) _need_value --proto "$#" "${2:-}"; proto="$2"; shift ;;
      --all)   all_flag=1 ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server node schema --proto <p> | --all [--json]）" \
           '{"field":"proto"}' 2 ;;
    esac
    shift
  done
  if [[ $all_flag -eq 0 ]]; then
    [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT \
      "缺少 --proto（可用: $(_m_node_schema_protos)）" '{"field":"proto"}' 2
  elif [[ -n "$proto" ]]; then
    _json_fail INVALID_ARGUMENT "--proto 与 --all 不能同时用" '{"field":"proto"}' 2
  fi

  local allsh="$ROOT/src/conf/all.sh"
  [[ -f "$allsh" ]] || _json_fail UNSUPPORTED \
    "找不到 $allsh（服务端组件未安装？）" '{"reason":"no_all_sh"}' 3

  # --all：一次返回全部 gen 档位的元数据（proto / listener_type / require）。
  # PCC 的 --list-profiles 需要 28 个档位的协议名与证书要求；每档单独调一次
  # schema 在慢机上要 60 秒以上（每次都要启动一遍 bash+kctl）。这里用**同一个
  # 进程内的同一套 helper**（_m_node_gen_table / _m_node_proto_alias /
  # _m_node_listener_type）批量算出来，不新增第二份映射。
  if [[ $all_flag -eq 1 ]]; then
    local _protos _aliases _gens _p _g _id _label _reality _tls _mproto _fn _ltype _proto
    _protos="$(_m_node_schema_protos)"
    _aliases=""
    for _p in $_protos; do
      _g="$(_m_node_proto_alias "$_p")"
      _aliases+="$_p"$'\t'"$_g"$'\n'
    done
    _gens=""
    while IFS=$'\t' read -r _id _label _reality _tls _mproto _fn; do
      [[ -n "$_id" ]] || continue
      _ltype="$(_m_node_listener_type "$_mproto")"
      _proto="$_ltype"
      for _p in $_protos; do
        if [[ "$(_m_node_proto_alias "$_p")" == "$_id" ]]; then _proto="$_p"; break; fi
      done
      _gens+="$_id"$'\t'"$_proto"$'\t'"$_ltype"$'\t'"$_reality"$'\t'"$_tls"$'\n'
    done <<< "$(_m_node_gen_table)"
    emit "$(python3 - "$_protos" "$_aliases" "$_gens" <<'PY'
import json, sys
protos = [p for p in sys.argv[1].split() if p]
aliases = {}
for line in sys.argv[2].splitlines():
    if "\t" in line:
        p, g = line.split("\t", 1)
        aliases[p] = g
gens = {}
for line in sys.argv[3].splitlines():
    if not line.strip():
        continue
    cols = line.split("\t")
    while len(cols) < 5:
        cols.append("")
    gid, proto, ltype, reality, tls = cols[:5]
    gens[gid] = {
        "proto": proto or None,
        "listener_type": ltype or None,
        "require": {"reality": reality == "1", "tls": int(tls or "0")},
    }
print(json.dumps({"protocols": protos, "aliases": aliases, "gens": gens},
                 ensure_ascii=False))
PY
)" "schemas"
    return 0
  fi

  # 入参既可以是协议名（vless/trojan/anytls/…，PCC 用这个），也可以是档位
  # （vless-ws/reality/tuicv5 …，命令行用这个）—— 两者都能解析到协议族与 listener。
  local protos; protos="$(_m_node_schema_protos)"
  local fam="" gen="" proto_alias="false" mproto="" ltype=""
  if [[ " $protos " == *" $proto "* ]]; then
    fam="$(_m_node_family_of_proto "$proto")"
    gen="$(_m_node_proto_alias "$proto")"
    [[ -n "$gen" ]] || _json_fail INTERNAL \
      "协议名 $proto 的默认档位映射为空（_m_node_proto_alias 与 _m_node_schema_protos 漂移了？）" \
      '{"field":"proto"}' 1
    proto_alias="true"
  else
    gen="$proto"
    mproto="$(_m_node_gen_mproto "$gen" 2>/dev/null)" || mproto=""
    if [[ -n "$mproto" ]]; then
      fam="$(_m_node_family_of_gen "$gen" 2>/dev/null)" || fam=""
    fi
  fi
  if [[ -z "$fam" ]]; then
    local genids; genids="$(_m_node_gen_ids)"
    _json_fail UNSUPPORTED \
      "协议 $proto 的字段表尚未接通（已接通: $protos）；create 仍可用 gen 档位名: $genids" \
      "$(python3 -c 'import json,sys; print(json.dumps({"field":"proto","value":sys.argv[1],"protocols":sys.argv[2].split()}, ensure_ascii=False))' \
          "$proto" "$protos")" 3
  fi

  # gen 必须是它自己协议族里的档位（默认映射与 gen 表不能漂）。
  # 注意不能用 `... | grep -q`：grep 提前退出会让上游吃 SIGPIPE(141)，
  # 本文件开着 pipefail，整条管道会被误判成失败（踩过，见 enc 注入注释）。
  local _fam_ids _fid _have=0
  _fam_ids="$(_m_node_family_gen_ids "$fam")"
  for _fid in $_fam_ids; do
    [[ "$_fid" == "$gen" ]] && { _have=1; break; }
  done
  if [[ $_have -ne 1 ]]; then
    _json_fail INTERNAL \
      "档位 $gen 不在协议族 $fam 的 gen 表里（ALL_GEN_IDS 与 gen 行漂移了？）" \
      '{"field":"proto"}' 1
  fi
  mproto="$(_m_node_gen_mproto "$gen" 2>/dev/null)" || mproto=""
  ltype="$(_m_node_listener_type "$mproto")"
  [[ -n "$ltype" ]] || _json_fail INTERNAL \
    "档位 $gen 的 listener 类型算不出来（管理协议: ${mproto:-?}）" '{"field":"proto"}' 1

  # ---- 字段适用性：唯一真源是 all.sh 的 gen 表（reality/tls 两列）+ listener 类型 ----
  local gen_flags reality tls_field field_keys
  gen_flags="$(_m_node_gen_flags "$gen")" || _json_fail INTERNAL \
    "档位 $gen 不在 all.sh 的 gen 表里（ALL_GEN_IDS 与 gen 行漂移了？）" \
    '{"field":"proto"}' 1
  read -r reality tls_field <<<"$gen_flags"
  field_keys="$(_m_node_schema_field_keys "$fam")" || _json_fail INTERNAL \
    "算不出协议族 $fam 的字段表（_m_node_field_keys 失败）" '{"field":"proto"}' 1
  local fpvals fpdef
  fpvals="$(_m_node_fp_values 2>/dev/null)" || fpvals=""
  fpdef="$(sed -n 's/^CLIENT_FP="${CLIENT_FP:-\([^}]*\)}"$/\1/p' "$allsh" | head -1)"
  [[ -n "$fpdef" ]] || fpdef="chrome"
  if [[ " $field_keys " == *" fp "* && -z "$fpvals" ]]; then
    _json_fail INTERNAL \
      "读不到 all.sh 的 M_FP_VALUES（fp 字段的取值真源），不能导出 fp 字段" \
      '{"field":"fp"}' 1
  fi

  # ---- presets：协议族下所有 gen 档位（id/label/params），逐个带自己的字段表 ----
  local preset_rows preset_keys preset_gates _id _label _r _t _m _fn _fk _gate
  preset_rows="$(_m_node_family_rows "$fam")" || _json_fail INTERNAL \
    "算不出协议族 $fam 的 gen 档位表" '{"field":"proto"}' 1
  while IFS=$'\t' read -r _id _label _r _t _m _fn; do
    [[ -n "$_id" ]] || continue
    _fk="$(_m_node_field_keys "$_id" | tr '\n' ',' | sed 's/,$//')"
    _gate="$(_m_node_gate_env "$_id")"
    preset_keys+="${_id}=${_fk}"$'\n'
    preset_gates+="${_id}=${_gate}"$'\n'
  done <<< "$preset_rows"

  # ---- hysteria2 带宽：默认值与区间全部现读（src/lib/env.sh），不手抄 ----
  local hy2_up hy2_down ranges hy2_up_range hy2_down_range
  read -r hy2_up hy2_down <<<"$(_m_node_hy2_bw_defaults)"
  ranges="$(_m_node_hy2_bw_ranges)"
  hy2_up_range="${ranges%%$'\t'*}"
  hy2_down_range="${ranges##*$'\t'}"
  local gen_label hy2_masq_default
  gen_label="$(_m_node_gen_label "$gen" 2>/dev/null)" || gen_label=""
  hy2_masq_default="$(_m_node_hy2_masquerade_default 2>/dev/null)" || hy2_masq_default=""
  [[ -n "$hy2_masq_default" ]] || hy2_masq_default="https://www.bing.com"

  emit "$(python3 - "$fam" "$proto" "$ltype" "$gen" "$proto_alias" \
                       "$reality" "$tls_field" "$field_keys" "$fpvals" "$fpdef" \
                       "$preset_rows" "$preset_keys" "$preset_gates" \
                       "$hy2_up" "$hy2_down" "$hy2_up_range" "$hy2_down_range" \
                       "$gen_label" "$protos" "$hy2_masq_default" <<'PY'
import json, sys
(fam, requested, ltype, gen, proto_alias, reality, tls_field, field_keys,
 fpvals, fpdef, preset_rows, preset_keys, preset_gates, hy2_up, hy2_down,
 hy2_up_range, hy2_down_range, gen_label, protos,
 hy2_masq_default) = sys.argv[1:21]
proto_alias = proto_alias == "true"
reality = reality == "1"
tls_field = int(tls_field or "0")
keys = [k for k in field_keys.split() if k]
fp_values = [v for v in fpvals.split() if v]
protos = protos.split()

gen_fields = {}
for line in preset_keys.splitlines():
    if "=" in line:
        gid, rest = line.split("=", 1)
        gen_fields[gid] = [x for x in rest.split(",") if x]
gates = {}
for line in preset_gates.splitlines():
    if "=" in line:
        gid, env = line.split("=", 1)
        gates[gid] = env

rows = []
for line in preset_rows.splitlines():
    if not line.strip():
        continue
    cols = line.split("\t")
    while len(cols) < 6:
        cols.append("")
    rows.append({"id": cols[0], "label": cols[1],
                 "reality": cols[2] == "1", "tls": int(cols[3] or "0"),
                 "mproto": cols[4], "fn": cols[5]})
family_ids = [r["id"] for r in rows]


def show_for(key):
    """字段在哪些 preset 下适用。全部适用 → 不写 show_if（与旧 schema 兼容）。"""
    ids = [gid for gid in family_ids if key in gen_fields.get(gid, [])]
    if ids and len(ids) < len(family_ids):
        return {"preset": ids}
    return None


FIELDS = []


def fld(name, label, typ, default=None, required=False, group="basic",
        help="", values=None, show_if=None, advanced=False, **extra):
    f = {"name": name, "label": label, "type": typ,
         "default": default, "required": required, "group": group,
         "help": help}
    if values is not None:
        f["values"] = values
    if show_if:
        f["show_if"] = show_if
    if advanced:
        f["advanced"] = True
    f.update(extra)
    FIELDS.append(f)


# ---- 字段按 keys 的顺序渲染（keys = 协议族并集，来自 _m_node_schema_field_keys）----
for key in keys:
    if key == "port":
        fld("port", "监听端口", "port",
            help="单个端口（1024-65535）或区间 \"a-b\"（1024<=a<=b<=65535、跨度<=200）。"
                 "留空 = 内核自己从空闲端口里挑一个（回执 effective.port 会写真值）。"
                 "区间是 mihomo **内核原生**的多端口监听（BaseOption.Port → "
                 "NewUnsignedRanges，逐端口真 listening），不写 iptables/DNAT。",
            range=True)
    elif key == "enc":
        fld("enc", "后量子会话加密 (ENC)", "bool", default=False,
            group="advanced", advanced=True,
            help="true = 用内核自己的命令（mihomo generate vless-mlkem768，退而 "
                 "vless-x25519）现场生成一对密钥：服务端 listener 写 decryption、"
                 "客户端产物写 encryption。两半必须成对，拧反会整份配置不加载。"
                     "只适用于 vless 系 listener（含 reality）。")
    elif key == "tag":
        fld("tag", "节点名 (tag)", "text", default=None, group="basic",
            help="自定义 listener 名与客户端产物节点名（同一节点三处同名）。"
                 "只允许字母/数字/._-，以字母或数字开头（1-128 字符），且不能与"
                 "现有 listener 重名；留空 = 沿用 all.sh 自动命名 "
                 "（M-<协议><序号>-<形态>）。")
    elif key == "listen_addr":
        fld("listen_addr", "监听地址", "text", default=None, group="advanced",
            advanced=True,
            help="服务端 listener 的 listen（IP 地址，如 0.0.0.0 / 127.0.0.1 / ::）。"
                 "留空 = 沿用生成器默认（多数档位 0.0.0.0，snell/mieru/sudoku 为 ::）。"
                 "填入后会回读片段与 merge 产物确认落盘。")
    elif key == "dest":
        fld("dest", "REALITY 握手目标 (dest)", "text", default=None,
            group="reality", show_if=show_for("dest"),
            help="写进片段 reality-config.dest（值 = 域名:443）与 server-names，"
                 "客户端产物写 servername/sni。真源 = all.sh 的 --dest / "
                 "ALL_REALITY_DEST。留空 = 每次从域名池现取并实测握手。"
                 "只适用于 REALITY 档位。")
    elif key == "fp":
        fld("fp", "客户端 uTLS 指纹 (client-fingerprint)", "enum",
            default=fpdef or "chrome", group="advanced", advanced=True,
            values=fp_values, show_if=show_for("fp"),
            help="写客户端产物的 client-fingerprint。取值来自 all.sh 的 "
                 "M_FP_VALUES（现读）；默认值来自 CLIENT_FP=${CLIENT_FP:-"
                 + (fpdef or "chrome") + "}。hy2/tuic/ss/snell/mieru/sudoku 的"
                 "客户端没有这个字段，内核会静默丢弃，所以不导出。")
    elif key == "self_sign":
        fld("self_sign", "使用自签证书", "bool", default=True, group="cert",
            show_if=show_for("self_sign"),
            help="true = 给 all.sh 传 --self-sign（ALL_CERT_MODE=self）：没有真证书"
                 "时现生成自签，客户端产物写 skip-cert-verify: true。"
                 "false = ALL_CERT_MODE=real：只用本机真证书；本机没有真证书时该"
                 "协议会被 all.sh 跳过 → create 返回 UNSUPPORTED(3)。"
                 "CDN 档位（tls=2）不认自签，本字段不导出。")
    elif key in ("up", "down"):
        lo_hi = [int(x) for x in (hy2_up_range if key == "up"
                                  else hy2_down_range).split() if x.isdigit()]
        default = int(hy2_up if key == "up" else hy2_down)
        label = "上行带宽 (Mbps)" if key == "up" else "下行带宽 (Mbps)"
        fld(key, label, "int", default=default, group="basic",
            show_if=show_for(key),
            min=lo_hi[0] if len(lo_hi) == 2 else None,
            max=lo_hi[1] if len(lo_hi) == 2 else None,
            help="hysteria2 客户端产物里的 up/down（裸数字，单位 Mbps；写成 "
                 "\"60 mbps\" 会被内核静默变 0）。默认值现读 src/lib/env.sh 的 "
                 "M_HY2_%s_DEFAULT，且尊重 <root>/.hy2-bandwidth 状态文件；"
                 "不传 = all.sh 用当前有效值。合法区间来自 M_HY2_%s_RANGE。"
                 % (key.upper(), key.upper()))
    elif key == "domain":
        if ltype == "hysteria2":
            fld("domain", "域名 / SNI", "domain", default=None, group="basic",
                show_if=show_for("domain"),
                help="hysteria2 客户端产物的 sni（留空 = 本机证书自动决定的域名）。"
                     "本机自签时客户端还会 skip-cert-verify；不等于把证书域名变了。")
        else:
            fld("domain", "CDN 回源域名", "domain", default=None, group="basic",
                show_if=show_for("domain"),
                help="写进 all.sh 的 CDN_DOMAIN（CDN 档位回源用）。只适用于 CDN 档位；"
                     "REALITY 的域名用 dest 钉死，不重复导出。")
    elif key == "obfs":
        fld("obfs", "Hysteria2 混淆 (obfs)", "enum", default=None, group="security",
            show_if=show_for("obfs"), values=["salamander", "gecko"],
            help="写 listener 与客户端的 obfs（两侧必须一致）。salamander 是官方标准，"
                 "gecko 实验性。必须同时给 obfs_password，否则内核硬报 missing obfs password。")
    elif key == "obfs_password":
        fld("obfs_password", "obfs 密码", "secret", default=None, group="security",
            show_if=show_for("obfs_password"), secret=True,
            required_if={"obfs": ["salamander", "gecko"]},
            help="与 obfs 成对，写两侧的 obfs-password。只有 obfs 没密码 → 内核硬报错；"
                 "只有密码没 obfs → 静默忽略，所以 create 直接拒后一种。")
    elif key == "ports":
        fld("ports", "端口跳跃 ports", "text", default=None, group="transport",
            show_if=show_for("ports"),
            help="hysteria2 客户端 ports（仅客户端，listener 没有这个字段）。语法 "
                 "\"30000-31000\" 或 \"1000-2000,3000\"；最多 28 段，端口 1024-65535。"
                 "不给 = 不做端口跳跃。")
    elif key == "hop_interval":
        fld("hop_interval", "跳跃间隔 hop-interval", "text", default=None,
            group="transport", show_if=show_for("hop_interval"),
            help="客户端 hop-interval（秒，字符串）。只接受单区间 \"30\" 或 \"15-30\"；"
                 "必须先给 ports，否则无处可写。")
    elif key == "masquerade":
        fld("masquerade", "伪装站 masquerade", "text", default=hy2_masq_default,
            group="security", show_if=show_for("masquerade"),
            help="服务端 listener 的 masquerade（被探测时返回的假站点）。只认 "
                 "http:// / https:// / file://，否则内核报 unknown masquerade URL scheme。"
                 "默认值现读 all.sh 的 g_hysteria2。")
    elif key == "fingerprint":
        fld("fingerprint", "证书指纹 (cert pin)", "text", default=None, group="cert",
            show_if=show_for("fingerprint"),
            help="hysteria2 客户端的证书 pin（fingerprint，standalone hysteria2.sh 对自签"
                 "用 cert_pin 计算；64 位 hex）。给了它 create 会把客户端的 "
                 "skip-cert-verify 改成 false，并回读比对落盘证书的 SHA256；与证书不匹配"
                 "会失败。不给 = all.sh 原有 skip-cert-verify 行为。")
    elif key == "preset":
        fld("preset", "档位 / 预置", "enum", default=gen, group="preset",
            values=family_ids,
            value_labels={r["id"]: r["label"] for r in rows},
            recommended=[gen],
            help="点一下预置 = 把 --proto 换成该 gen 档位（vless-ws / reality-xhttp / "
                 "tuicv5 …）。不同档位的字段表不同，show_if 会按本字段收窄；"
                 "默认档 = 协议名映射的档位。params 里提交的是 gen id。")

# ---- 未接通的字段：如实列出，不假装支持 ----
def why(name, reason):
    return {"name": name, "reason": reason}


UNSUPPORTED = [
    why("tls", "all.sh 的 --no-tls 语义是「跳过所有需要证书的协议」"
               "（all.sh:836、2354-2356），不是 listener 的 tls: false；导出"
               "一个只能用默认值的开关＝撒谎"),
    why("cert", "mihomo 的证书不是参数：all.sh 用 CERTS_DIR=<root>/conf/certs + "
                "find_cert()/scan_certs() 自动挑，没有 --cert/--key 旗标；只能"
                "整体选 self_sign"),
    why("key", "同上（与 cert 成对，私钥由 find_cert 配对选出，不是参数）"),
    why("uuid", "all.sh 用环境文件里的全局 UUID（ensure_env → SRV_ENV），"
                "create 不能按节点改；改它会影响同一次生成的所有节点"),
    why("password", "vless/vmess 用 UUID，trojan/tuic/anytls/hy2 用 UUID 派生密码；"
                    "all.sh 没有单节点密码参数"),
    why("cipher", "Shadowsocks 固定 aes-128-gcm、VMess 固定 auto（all.sh 生成器"
                  "硬编码），没有 cipher 参数"),
    why("sni", "没有独立 sni 字段：hysteria2 用 domain 写客户端 sni；REALITY 用 "
               "dest；TLS/CDN 由证书链与 CDN_DOMAIN 决定"),
    why("reality_pubkey", "REALITY 公私钥/短 ID 来自环境文件（ensure_reality 写入 "
                          "PRIVATE_KEY/PUBLIC_KEY/SHORT_ID），不是单节点参数"),
    why("reality_short_id", "同上（all.sh 用环境文件里的 SHORT_ID）"),
    why("mux", "all.sh 不生成 mux/smux 段（standalone 脚本才问），没有参数入口"),
    why("smux", "同上"),
    why("obfs_tuic", "TUIC 的 obfs 在 all.sh 里没有生成；hysteria2 的 obfs 走独立字段 obfs/obfs_password"),
    why("obfs_min_packet_size", "gecko 的 obfs-min-packet-size 尚未接（obfs/obfs_password 已接）"),
    why("obfs_max_packet_size", "gecko 的 obfs-max-packet-size 尚未接（obfs/obfs_password 已接）"),
    why("congestion", "TUIC 的 congestion-controller 在 all.sh 里硬编码 bbr"
                      "（all.sh:g_tuicv5），没有参数入口"),
    why("padding", "AnyTLS 的 padding-scheme 只有 standalone AnyTLS.sh 会问，"
                   "all.sh 的 g_anytls 没有这个字段"),
    why("idle", "AnyTLS 的 idle-session-* 只有 standalone 脚本会问，all.sh 未生成"),
    why("alpn", "hy2/TUIC 的 ALPN 在 all.sh 里写死或不写，没有参数入口"),
    why("transport", "不是 listener 参数：由 preset/gen 档位决定（vless-ws、"
                     "xhttp-tls、cdn-v-ws …）；面板用 presets 选，不另造字段"),
]
if "up" not in keys:
    UNSUPPORTED.append(why("up", "只适用于 hysteria2（本协议族没有 hy2 档位）"))
if "down" not in keys:
    UNSUPPORTED.append(why("down", "只适用于 hysteria2（本协议族没有 hy2 档位）"))
if "domain" not in keys and not reality:
    UNSUPPORTED.append(why("domain", "本协议族没有 CDN/REALITY 档位，"
                                     "domain 无处可落"))
if "fingerprint" not in keys:
    UNSUPPORTED.append(why("fingerprint", "证书 pin（与 standalone hysteria2.sh 的 "
                                          "cert_pin 同格式）只有 hysteria2 客户端有；"
                                          "client-fingerprint(uTLS) 是另一个字段，"
                                          "已作为 fp 支持于 vless/trojan/vmess/anytls"))
for _k, _why in (
        ("obfs", "hysteria2 的 listener/客户端混淆，本协议族没有落点；TUIC 的 obfs 未接"),
        ("obfs_password", "与 hysteria2 的 obfs 成对，本协议族没有 obfs"),
        ("ports", "hysteria2 客户端的原生端口跳跃，本协议族没有落点"),
        ("hop_interval", "hysteria2 客户端的端口跳跃间隔，本协议族没有 ports"),
        ("masquerade", "hysteria2 listener 的伪装站，本协议族没有落点")):
    if _k not in keys:
        UNSUPPORTED.append(why(_k, _why))

def _m_gen_transport(gid):
    s = str(gid or "").lower()
    if "xhttp" in s:
        return "xhttp"
    if "grpc" in s:
        return "grpc"
    if "ws" in s:
        return "ws"
    return "tcp"


def _m_gen_security(r):
    if r.get("reality"):
        return "reality"
    if r.get("tls"):
        return "tls"
    return "none"


presets = []
for r in rows:
    presets.append({
        "id": r["id"], "label": r["label"],
        # 点预置 = 把 params.preset 设为这个 gen id；PCC 的 applyPreset 只填
        # 字段表里存在的键，preset 字段下面确实有。transport/security 是
        # 给 Argo 资格判定的派生提示（不是可写字段）；由 gen id/tls 表现算，
        # 让 expected() 能判断 ws/xhttp/Reality 是否可挂，不另写白名单。
        "params": {"preset": r["id"],
                   "transport": _m_gen_transport(r["id"]),
                   "security": _m_gen_security(r)},
        "gen": r["id"],
        "listener_type": None,
        "require": {"reality": r["reality"], "tls": r["tls"]},
        "field_keys": gen_fields.get(r["id"], []),
        "requires_env": gates.get(r["id"], ""),
        "default": r["id"] == gen,
        "recommended": r["id"] == gen,
    })

# listener_type 按每个 preset 的 mproto 现算（vless/reality 共用 vless）。
LTYPE = {"reality": "vless", "vless": "vless", "trojan": "trojan",
         "hysteria2": "hysteria2", "tuicv5": "tuic", "anytls": "anytls",
         "vmess": "vmess", "ss": "shadowsocks", "snell": "snell",
         "mieru": "mieru", "sudoku": "sudoku"}
for p, r in zip(presets, rows):
    p["listener_type"] = LTYPE.get(r["mproto"], "")

data = {
    "kernel": "mihomo",
    "proto": fam,
    "requested_proto": requested,
    "protocol_label": gen_label or fam,
    "listener_type": ltype,
    "gen": gen,
    "proto_alias": proto_alias,
    "protocols": protos,
    "fields": FIELDS,
    "field_keys": keys,
    "presets": presets,
    "params_only_keys": ["domain"],
    "generated": ["decryption", "encryption"] if ltype == "vless" else
                 (["up", "down"] if ltype == "hysteria2" else []),
    "require": {"reality": reality, "tls": tls_field},
    "excluded": UNSUPPORTED,
    "unsupported": UNSUPPORTED,
    "meta": {
        "schema": 1,
        "source": {
            "gen_ids": "src/conf/all.sh 的 ALL_GEN_IDS 与 gen 行（现读，不手抄）",
            "protocols": "src/server.sh:156 PROTO_SCRIPTS + BATCH_PROTO_ONLY；"
                         "all.sh 的 gen 表",
            "field_applicability": "src/conf/all.sh 的 gen 行第 3/4 列"
                                   "（需要reality / 需要tls）+ _m_node_listener_type；"
                                   "kctl 的 _m_node_field_keys 是唯一判据",
            "fp": "src/conf/all.sh:188 M_FP_VALUES + CLIENT_FP=${CLIENT_FP:-chrome}；"
                  "客户端产物写 client-fingerprint",
            "up_down": "src/lib/env.sh:793-818（M_HY2_*_DEFAULT 与状态文件）"
                       " + all.sh 的 g_hysteria2 客户端模板（up/down）；"
                       "ALL_HY2_UP/DOWN 注入点只在本次运行生效",
            "domain": "all.sh 的 CDN_DOMAIN（cdn-* / xhttp-cdn）"
                      " + ALL_HY2_SNI（hy2 客户端）/ --domain 别名（REALITY→dest）",
            "presets": "all.sh 的 gen 表（每个 id/label 现读）",
        },
        "range": {"min": 1024, "max": 65535, "max_span": 200},
        "presets_count": len(presets),
        "preset_default": gen,
        "family": fam,
        "verified": ["read_back_fragment", "read_back_client", "read_back_merged"],
        "gen": gen,
        "proto_alias": proto_alias,
        "field_keys": keys,
        "protocols": protos,
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

cmd_server_node_create() {
  local proto="" port="" domain="" timeout=240 params_raw="" has_params=0
  local cert_file="" key_file=""
  local h_port=0 h_domain=0
  while (( $# )); do
    case "$1" in
      --proto)   _need_value --proto "$#" "${2:-}";   proto="$2";   shift ;;
      --port)    _need_value --port "$#" "${2:-}";    port="$2"; h_port=1; shift ;;
      --domain)  _need_value --domain "$#" "${2:-}";  domain="$2"; h_domain=1; shift ;;
      --params)  _need_value --params "$#" "${2:-}";  params_raw="$2"; has_params=1; shift ;;
      --cert-file) _need_value --cert-file "$#" "${2:-}"; cert_file="$2"; shift ;;
      --key-file)  _need_value --key-file "$#" "${2:-}";  key_file="$2"; shift ;;
      --timeout) _need_value --timeout "$#" "${2:-}"; timeout="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（create 支持 --proto/--port/--domain/--params/--cert-file/--key-file/--timeout）" "null" 2 ;;
    esac
    shift
  done

  # 显式证书必须成对；只给一个就失败（绝不悄悄回退扫描/自签）。
  if [[ -n "$cert_file" || -n "$key_file" ]]; then
    if [[ -z "$cert_file" || -z "$key_file" ]]; then
      _json_fail INVALID_ARGUMENT "--cert-file 与 --key-file 必须成对给出" \
        '{"field":"key_file","pair_with":"cert_file"}' 2
    fi
    [[ -f "$cert_file" ]] || _json_fail INVALID_ARGUMENT "证书不存在: $cert_file" '{"field":"cert_file"}' 2
    [[ -f "$key_file" ]] || _json_fail INVALID_ARGUMENT "私钥不存在: $key_file" '{"field":"key_file"}' 2
  fi

  local ids; ids="$(_m_node_gen_ids)"
  [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT "缺少 --proto（可用: $ids）" '{"field":"proto"}' 2

  # --proto 接受两种写法：
  #   ① gen 档位名（vless-ws / hysteria2 / tuicv5 …）—— 历史形态，不变；
  #   ② schema 的协议名（vless / reality / hysteria2 / tuic）—— PCC 按字段表
  #      索引传的是这个。映射到默认档位，回执里 proto_alias 如实写实际用了哪个档位。
  local gen_ok=0 p
  for p in $ids; do [[ "$p" == "$proto" ]] && { gen_ok=1; break; }; done
  local proto_gen="$proto" proto_alias=""
  if [[ $gen_ok -eq 0 ]]; then
    proto_alias="$(_m_node_proto_alias "$proto")"
    [[ -n "$proto_alias" ]] || _json_fail INVALID_ARGUMENT \
      "不支持的协议: $proto（可用协议名: $(_m_node_schema_protos)；或 gen 档位: $ids）" \
      '{"field":"proto"}' 2
    gen_ok=0
    for p in $ids; do [[ "$p" == "$proto_alias" ]] && { gen_ok=1; break; }; done
    [[ $gen_ok -eq 1 ]] || _json_fail UNSUPPORTED \
      "协议名 $proto 对应的默认档位 $proto_alias 不在 all.sh 的 gen 名单里（内核档位被裁剪？）" \
      '{"field":"proto"}' 3
    proto_gen="$proto_alias"
  fi

  # ---- preset：schema fields[] 里的 preset = all.sh 的 gen 档位 ----
  # schema 给的是协议族的字段并集（每个字段带 show_if）；真正建节点时必须
  # 先按 preset 选定 gen，再按该 gen 的字段表收窄白名单 —— 不然会出现
  # "schema 说行、create 却拒"或反过来的漂移。
  local preset_sel=""
  if [[ $has_params -eq 1 ]]; then
    preset_sel="$(_m_node_params_peek "$params_raw" preset)"
  fi
  if [[ -n "$preset_sel" ]]; then
    local _gok=0 _g
    for _g in $ids; do [[ "$_g" == "$preset_sel" ]] && { _gok=1; break; }; done
    [[ $_gok -eq 1 ]] || _json_fail INVALID_ARGUMENT \
      "preset 不是 all.sh 的 gen 档位: $preset_sel（可用: $ids）" '{"field":"preset"}' 2
    local _base_fam _preset_fam
    _base_fam="$(_m_node_family_of_gen "$proto_gen" 2>/dev/null)" || _base_fam=""
    _preset_fam="$(_m_node_family_of_gen "$preset_sel" 2>/dev/null)" || _preset_fam=""
    [[ -n "$_base_fam" && "$_base_fam" == "$_preset_fam" ]] || _json_fail INVALID_ARGUMENT \
      "preset $preset_sel 不属于协议 $proto 的档位族（$(_m_node_family_gen_ids "$_base_fam" 2>/dev/null | tr '\n' ' ')）" \
      '{"field":"preset"}' 2
    [[ "$preset_sel" == "$proto_gen" ]] || proto_alias=""
    proto_gen="$preset_sel"
  fi

  # listener 类型：enc 只对 vless 有意义，端口区间对全部 listener 都合法，
  # 但档位认不出来就不敢往下走（否则 enc 会被写到一个没有 vless 的片段里）。
  local mproto ltype
  mproto="$(_m_node_gen_mproto "$proto_gen" 2>/dev/null)" || mproto=""
  ltype="$(_m_node_listener_type "${mproto:-}")"

  # ---- 字段适用性：唯一真源是 _m_node_field_keys（gen 表 + listener 类型）----
  # schema 导出的字段表、下面 --params 的白名单、回读校验的期望值全部挂在
  # 这一个字符串上 —— 三处不可能各自漂。
  local field_keys=""
  field_keys="$(_m_node_field_keys "$proto_gen" | tr '\n' ' ')" || field_keys=""
  field_keys="${field_keys% }"
  [[ -n "$field_keys" ]] || _json_fail UNSUPPORTED \
    "档位 $proto_gen 的字段适用性算不出来（all.sh 的 gen 表里没有它？）" \
    '{"field":"proto"}' 3
  local gen_flags reality tls_field
  gen_flags="$(_m_node_gen_flags "$proto_gen")" || _json_fail INTERNAL \
    "档位 $proto_gen 不在 all.sh 的 gen 表里（ALL_GEN_IDS 与 gen 行漂移了？）" \
    '{"field":"proto"}' 1
  read -r reality tls_field <<<"$gen_flags"

  # ---- --params：全部校验在调内核之前 ----
  local -a given=()  # 本次**显式**给的字段名（含 flag）
  local p_port p_enc p_domain p_dest p_fp p_self_sign p_up p_down p_preset
  local p_tag="" p_listen_addr=""
  local p_obfs p_obfs_password p_ports p_hop_interval p_masquerade p_fingerprint
  local fpvals="" allowed_fields
  fpvals="$(_m_node_fp_values 2>/dev/null)" || fpvals=""
  # 白名单 = 选中 gen 的字段表 + preset；domain 只对 REALITY（=dest）与
  # CDN 档位开放（其余档位给了 --domain 也没落点，以前会静默忽略）。
  allowed_fields="$field_keys preset"
  if [[ " $field_keys " == *" domain "* || "$reality" == "1" ]]; then
    allowed_fields+=" domain"
  fi
  local hy2_ranges hy2_up_range hy2_down_range
  hy2_ranges="$(_m_node_hy2_bw_ranges)"
  hy2_up_range="${hy2_ranges%%$'\t'*}"
  hy2_down_range="${hy2_ranges##*$'\t'}"
  if [[ $has_params -eq 1 ]]; then
    local pv rc_p=0
    pv="$(_m_node_params_parse "$params_raw" "$ltype" "$allowed_fields" "$fpvals" \
         "$hy2_up_range" "$hy2_down_range")"; rc_p=$?
    if [[ $rc_p -ne 0 ]]; then
      local efield emsg
      efield="$(printf '%s\n' "$pv" | awk -F'\t' '$1=="ERR"{print $2; exit}')"
      emsg="$(printf '%s\n' "$pv" | awk -F'\t' '$1=="ERR"{print $3; exit}')"
      _json_fail INVALID_ARGUMENT "${emsg:---params 不合法}" \
        "$(python3 -c 'import json,sys; print(json.dumps({"field":sys.argv[1] or None,"source":"params"}, ensure_ascii=False))' "$efield")" 2
    fi
    local _k _name _val
    # python 输出三列：FIELD<TAB>name<TAB>value（值里不会有 TAB —— 这些字段
    # 都不含空白：port/dest/fp 都是单个 token，bool 归一成 1/0）。
    while IFS=$'\t' read -r _k _name _val; do
      [[ "$_k" == "FIELD" ]] || continue
      case "$_name" in
        port)      p_port="$_val";      given+=(port) ;;
        enc)       p_enc="$_val";       given+=(enc) ;;
        domain)    p_domain="$_val";    given+=(domain) ;;
        dest)      p_dest="$_val";      given+=(dest) ;;
        fp)        p_fp="$_val";        given+=(fp) ;;
        self_sign) p_self_sign="$_val"; given+=(self_sign) ;;
        preset)    p_preset="$_val";    given+=(preset) ;;
        up)        p_up="$_val";        given+=(up) ;;
        down)      p_down="$_val";      given+=(down) ;;
        obfs)      p_obfs="$_val";      given+=(obfs) ;;
        obfs_password) p_obfs_password="$_val"; given+=(obfs_password) ;;
        ports)     p_ports="$_val";     given+=(ports) ;;
        hop_interval) p_hop_interval="$_val"; given+=(hop_interval) ;;
        masquerade) p_masquerade="$_val"; given+=(masquerade) ;;
        fingerprint) p_fingerprint="$_val"; given+=(fingerprint) ;;
        tag)        p_tag="$_val";      given+=(tag) ;;
        listen_addr) p_listen_addr="$_val"; given+=(listen_addr) ;;
      esac
    done < <(printf '%s\n' "$pv")
  fi

  # ---- 简写旗标覆盖 params 同名字段（契约 §2.3）----
  # 旗标优先：--port/--domain 给了就以旗标为准，params 里的同名字段被记进
  # overridden_by_flags 如实回执（不静默丢弃，也不偷偷取 params 的值）。
  local -a overridden=()
  if [[ $h_port -eq 1 ]]; then
    [[ " ${given[*]:-} " == *" port "* ]] && overridden+=(port)
  elif [[ -n "${p_port:-}" ]]; then
    port="$p_port"
  fi
  if [[ $h_domain -eq 1 ]]; then
    [[ " ${given[*]:-} " == *" domain "* ]] && overridden+=(domain)
  elif [[ -n "${p_domain:-}" ]]; then
    domain="$p_domain"
  fi
  # enc 没有简写旗标，所以只可能来自 params
  local enc_want=0 enc_set=0
  if [[ " ${given[*]:-} " == *" enc "* ]]; then
    enc_set=1
    [[ "${p_enc:-0}" == "1" ]] && enc_want=1
  fi

  # ---- 新字段（R5-M）的取值与默认 -------------------------------------
  # 铁律：**默认值必须等于"不传这项时 create 实际会用的值"**，否则 schema
  # 就是在撒谎。三个默认都能在 all.sh 里找到出处：
  #   dest       没给 → 不传 --dest      → all.sh 每次从域名池现取 + 实测握手
  #   fp         没给 → 不传 --fp        → all.sh 用 CLIENT_FP 的默认值 chrome
  #                                       （all.sh:64 `CLIENT_FP="${CLIENT_FP:-chrome}"`）
  #   self_sign  没给 → true            → 这条命令从 R2-2 起一直传 --self-sign +
  #                                       ALL_CERT_MODE=self（有真证书也走自签那档）
  # 例外：gen 表 tls 列 **不是 1** 的档位一律不走自签 ——
  #   0（REALITY 系）：根本没有证书段，传 --self-sign 只会平白生成一张没人用的
  #                    自签证书（写盘副作用）；
  #   2（CDN 系）  ：CF 回源不认自签，写自签必被 all.sh 跳过，只有真证书一条路。
  local dest_eff="" fp_eff=""
  if [[ -n "${p_dest:-}" ]]; then
    if [[ $h_domain -eq 1 && -n "$domain" ]]; then
      # 旗标优先（契约 §2.3 同一条规矩）：--domain 已把 dest 钉死，params 的
      # dest 被覆盖 —— 如实记进 overridden_by_flags，不静默丢弃。
      overridden+=(dest)
      dest_eff="$domain"
    else
      dest_eff="$p_dest"
    fi
  else
    dest_eff="$domain"
  fi
  if [[ " ${given[*]:-} " == *" fp "* ]]; then fp_eff="${p_fp:-}"; fi
  local self_sign_set=0 self_sign_eff=1
  if [[ " ${given[*]:-} " == *" self_sign "* ]]; then
    self_sign_set=1
    [[ "${p_self_sign:-1}" == "0" ]] && self_sign_eff=0
  fi
  if [[ "$tls_field" != "1" ]]; then self_sign_eff=0; fi

  # hysteria2 带宽：默认值必须等于"不传时 all.sh 实际会写进客户端的值"
  # （src/lib/env.sh 的状态文件优先，其次 M_HY2_*_DEFAULT）。只在 hy2 档位
  # 设；其它档位字段表里没有 up/down。
  local up_eff="" down_eff="" hy2_up_default hy2_down_default
  local obfs_eff="" obfs_password_eff="" ports_eff="" hop_interval_eff=""
  local masquerade_eff="" sni_eff="" hy2_masq_default="" fingerprint_eff=""
  if [[ "$ltype" == "hysteria2" ]]; then
    read -r hy2_up_default hy2_down_default <<<"$(_m_node_hy2_bw_defaults)"
    up_eff="${p_up:-$hy2_up_default}"
    down_eff="${p_down:-$hy2_down_default}"
    hy2_masq_default="$(_m_node_hy2_masquerade_default 2>/dev/null)" || hy2_masq_default=""
    [[ -n "$hy2_masq_default" ]] || hy2_masq_default="https://www.bing.com"
    obfs_eff="${p_obfs:-}"
    obfs_password_eff="${p_obfs_password:-}"
    ports_eff="${p_ports:-}"
    hop_interval_eff="${p_hop_interval:-}"
    masquerade_eff="${p_masquerade:-$hy2_masq_default}"
    sni_eff="${domain:-}"
    fingerprint_eff="${p_fingerprint:-}"

    # 成对约束（内核行为：缺 password 硬报错；只有 password 会被静默忽略）
    if [[ -n "$obfs_eff" && -z "$obfs_password_eff" ]]; then
      _json_fail INVALID_ARGUMENT "obfs=$obfs_eff 必须同时给 obfs_password（缺了内核硬报 missing obfs password）" \
        '{"field":"obfs_password"}' 2
    fi
    if [[ -z "$obfs_eff" && -n "$obfs_password_eff" ]]; then
      _json_fail INVALID_ARGUMENT "只给 obfs_password 没有 obfs 会被内核静默忽略，故直接拒绝" \
        '{"field":"obfs_password"}' 2
    fi
    if [[ -n "$hop_interval_eff" && -z "$ports_eff" ]]; then
      _json_fail INVALID_ARGUMENT "hop_interval 必须先给 ports（listener/客户端都只认 ports 下的 hop-interval）" \
        '{"field":"ports"}' 2
    fi
  fi

  if [[ -n "$port" ]]; then
    local pwhy
    if ! pwhy="$(_m_node_port_check "$port")"; then
      _json_fail INVALID_ARGUMENT "$pwhy" \
        "$(python3 -c 'import json,sys; print(json.dumps({"field":"port","reason":sys.argv[1],"value":sys.argv[2]}, ensure_ascii=False))' \
            "$pwhy" "$port")" 2
    fi
  fi
  if [[ -n "$domain" ]]; then
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || \
      _json_fail INVALID_ARGUMENT "--domain 不是合法域名: $domain" '{"field":"domain"}' 2
    # 落点判据与 schema 同源：reality==1（--dest）或 CDN 档位（CDN_DOMAIN）。
    # 其余档位给 domain 无处可写 —— 以前 silently ignored，现在直接拒。
    if [[ "$reality" != "1" && " $field_keys " != *" domain "* ]]; then
      _json_fail INVALID_ARGUMENT \
        "domain 只适用于 REALITY（=dest）与 CDN 档位；档位 $proto_gen 没有落点" \
        '{"field":"domain"}' 2
    fi
  fi
  [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || \
    _json_fail INVALID_ARGUMENT "--timeout 必须是正整数: $timeout" "null" 2

  local allsh="$ROOT/src/conf/all.sh"
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3
  [[ -f "$allsh" ]] || _json_fail UNSUPPORTED "找不到 $allsh（服务端组件未安装？）" "null" 3

  # ---- enc：密钥只能用内核自己的命令现生成（契约 §2.2）----
  local enc_method="" enc_dec="" enc_enc=""
  if [[ $enc_want -eq 1 ]]; then
    if [[ "$ltype" != "vless" ]]; then
      _json_fail INVALID_ARGUMENT \
        "enc 只适用于 vless（档位 $proto_gen 的 listener 类型是 ${ltype:-未知}）" \
        '{"field":"enc"}' 2
    fi
    local em rc_e=0
    em="$(_m_node_enc_material)"; rc_e=$?
    if [[ $rc_e -ne 0 ]]; then
      _json_fail UNSUPPORTED "无法生成 VLESS 会话加密密钥: $em" \
        "$(python3 -c 'import json,sys; print(json.dumps({"field":"enc","reason":sys.argv[1],"kernel":"mihomo"}, ensure_ascii=False))' "$em")" 3
    fi
    enc_method="$(printf '%s\n' "$em" | awk -F'\t' '$1=="METHOD"{print $2}')"
    enc_dec="$(printf '%s\n' "$em" | awk -F'\t' '$1=="DEC"{sub(/^DEC\t/,""); print}')"
    enc_enc="$(printf '%s\n' "$em" | awk -F'\t' '$1=="ENC"{sub(/^ENC\t/,""); print}')"
    [[ -n "$enc_method" && -n "$enc_dec" && -n "$enc_enc" ]] || _json_fail UNSUPPORTED \
      "内核 generate 命令的输出解析不出密钥对（decryption/encryption 至少一侧为空）" \
      '{"field":"enc","reason":"parse_failed"}' 3
  fi

  # 显式端口先自己判冲突：all.sh 的 next_port 在端口被占时**静默换端口**，
  # 不拦的话会"成功"创建一个不在调用方指定端口上的节点。区间要逐端口查
  # （少查一个就可能撞上已在听的端口，而内核会静默挪一格）。
  if [[ -n "$port" ]]; then
    local one
    while read -r one; do
      [[ -n "$one" ]] || continue
      if _m_node_port_used "$one"; then
        _json_fail CONFLICT "端口 $one 已被占用（监听中或已有片段声明）" \
          "$(_m_node_errdata "$proto_gen" "$port" 0 "")" 4
      fi
    done < <(_m_node_port_members "$port")
  fi

  # 自定义节点名不能与已有节点重名：mihomo 的 listener/客户端都靠 name，
  # 重名会让 merge 后出现两个同名 listener（或客户端只认到其中一个）。
  # 只查**当前已存在**的 listener/片段，不查即将新建的这个。
  if [[ -n "$p_tag" ]]; then
    if python3 - "$p_tag" "$CONFIGD_DIR" "$SRV_CONF_DIR/config.yaml" <<'PY'
import glob, os, re, sys
want = sys.argv[1]
paths = sorted(glob.glob(os.path.join(sys.argv[2], "*.yaml")))
if os.path.isfile(sys.argv[3]):
    paths.append(sys.argv[3])
pat = re.compile(r'^\s*(?:-\s*)?name:\s*["\']?([^"\'\s#]+)')
for p in paths:
    try:
        with open(p, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                m = pat.match(line)
                if m and m.group(1) == want:
                    raise SystemExit(0)
    except OSError:
        continue
raise SystemExit(1)
PY
    then
      _json_fail CONFLICT "tag 已存在: $p_tag（与现有 listener 重名，拒绝覆盖）" \
        '{"field":"tag"}' 4
    fi
  fi

  # 记录创建前的片段清单 + 客户端产物清单（纯内存，不用临时文件 ——
  # 也就没有 trap RETURN 的坑）。客户端产物用差集找，不猜文件名。
  local -a before after before_out after_out
  mapfile -t before < <(_m_node_frags)
  mapfile -t before_out < <(cd "$ROOT/out" 2>/dev/null && ls -1 *.yaml 2>/dev/null)

  # ALL_PORT_RANGE = 分配窗口（next_port 从这里起步）。all.sh 只认 `a-b` 形式
  # （`^[0-9]+-[0-9]+$`），所以**单个端口也要写成 `N-N`** —— 写成裸 `N` 会让它
  # 静默回落到默认区间 20000 起，节点就建到别的端口上了（RN 实测踩到：
  # 要 20503，实际 20017，回读校验当场判 CONFLICT）。
  # 区间时窗口就是区间本身，于是第一个分配到的端口 = 区间左端，
  # m_apply_listen_range 才肯写。
  local env_range=""
  if [[ -n "$port" ]]; then
    if _m_node_is_range "$port"; then env_range="$port"; else env_range="$port-$port"; fi
  fi
  # ALL_LISTEN_PORT 只在**区间**时设：单个端口走原来的整条路径（一行不改）。
  local listen_range=""
  if [[ -n "$port" ]] && _m_node_is_range "$port"; then listen_range="$port"; fi
  # --domain 的落点：Reality 系钉死 dest/SNI（--dest）；CDN 档位额外喂 CDN_DOMAIN。
  # 自签证书链路的 SNI 由 all.sh 自己生成，--domain 不参与（见报告"已知限制"）。
  local cdn_dom=""
  case "$proto_gen" in cdn-*|xhttp-cdn) cdn_dom="$domain" ;; esac
  # --self-sign / --dest / --fp 只在这几项**真的要用**时才出现在命令行上：
  # 不传时 all.sh 的行为与改动前逐字一致（默认 chrome、dest 现取+实测、自签）。
  local -a args=(bash "$allsh" --only "$proto_gen" --quick)
  [[ $self_sign_eff -eq 1 ]] && args+=(--self-sign)
  [[ -n "$dest_eff" ]] && args+=(--dest "$dest_eff")
  [[ -n "$fp_eff" ]] && args+=(--fp "$fp_eff")
  local cert_mode="real"
  [[ $self_sign_eff -eq 1 ]] && cert_mode="self"

  local gate; gate="$(_m_node_gate_env "$proto_gen")"
  # ALL_CERT_MODE 必须与 --self-sign 说同一件事（all.sh:73 / :80-81）：
  #   self = 允许自签（有真证书也仍生成自签，客户端 skip-cert-verify: true）
  #   real = 只用本机真证书，没有就跳过该协议
  # 两个值都给，不只给旗标 —— 以前两条都写死成 self，现在按 self_sign 字段走。
  local -a genv=( SRV_ROOT="$ROOT" CONF_DIR="$CONFIGD_DIR" OUT_DIR="$ROOT/out"
                  ALL_PORT_RANGE="$env_range" ALL_CERT_MODE="$cert_mode"
                  NO_SHARE="${NO_SHARE:-1}" CDN_DOMAIN="$cdn_dom" )
  [[ -n "$cert_file" ]] && genv+=(ALL_CERT_FILE="$cert_file" ALL_CERT_KEY="$key_file")
  [[ -n "$gate" ]] && genv+=("$gate")
  # 两个注入点（all.sh 里同名变量的说明是关键: 区间不碰 iptables、enc 的两半
  # 必须成对）。**只在需要时出现**在 env 里 → 不设时 all.sh 的行为一字不变。
  [[ -n "$listen_range" ]] && genv+=(ALL_LISTEN_PORT="$listen_range")
  # 自定义节点名 / 监听地址：只在显式给出时注入，不设时生成器行为逐字不变。
  [[ -n "$p_tag" ]] && genv+=(M_NODE_TAG_OVERRIDE="$p_tag")
  [[ -n "$p_listen_addr" ]] && genv+=(ALL_LISTEN_ADDR="$p_listen_addr")
  [[ -n "$enc_dec" ]] && genv+=(ALL_ENC_DECRYPTION="$enc_dec" ALL_ENC_ENCRYPTION="$enc_enc")
  # hysteria2 带宽注入点：只在用户显式给了 up/down 时出现（不设 → all.sh
  # 仍读状态文件/默认值，行为不变）。不写状态文件，只影响本次生成。
  [[ -n "${p_up:-}" ]] && genv+=(ALL_HY2_UP="$p_up")
  [[ -n "${p_down:-}" ]] && genv+=(ALL_HY2_DOWN="$p_down")
  [[ -n "${p_obfs:-}" ]] && genv+=(ALL_HY2_OBFS="$p_obfs")
  [[ -n "${p_obfs_password:-}" ]] && genv+=(ALL_HY2_OBFS_PASSWORD="$p_obfs_password")
  [[ -n "${p_ports:-}" ]] && genv+=(ALL_HY2_PORTS="$p_ports")
  [[ -n "${p_hop_interval:-}" ]] && genv+=(ALL_HY2_HOP_INTERVAL="$p_hop_interval")
  [[ -n "${p_masquerade:-}" ]] && genv+=(ALL_HY2_MASQUERADE="$p_masquerade")
  # domain 已经过合法性校验；hysteria2 只写客户端 sni（listener 没有 sni 字段）
  [[ "$ltype" == "hysteria2" && -n "$sni_eff" ]] && genv+=(ALL_HY2_SNI="$sni_eff")
  [[ -n "${p_fingerprint:-}" ]] && genv+=(ALL_HY2_FINGERPRINT="$p_fingerprint")

  local out rc
  out="$( cd "$ROOT" && env "${genv[@]}" timeout "$timeout" "${args[@]}" 2>&1 )"; rc=$?

  mapfile -t after < <(_m_node_frags)
  mapfile -t after_out < <(cd "$ROOT/out" 2>/dev/null && ls -1 *.yaml 2>/dev/null)

  # 差集 = 本次新建的片段。两边都来自同一个 glob（已按文件名排序），
  # 用纯 bash 比对，不依赖 comm 的排序/本地化行为。
  local created="" a b seen
  for a in ${after[@]+"${after[@]}"}; do
    seen=0
    for b in ${before[@]+"${before[@]}"}; do
      [[ "$a" == "$b" ]] && { seen=1; break; }
    done
    [[ $seen -eq 0 ]] && { created="$a"; break; }
  done

  if [[ -z "$created" ]]; then
    # 没产出片段 = 没建成。把 all.sh 的结论行（跳过/失败/待回源）带回，别让
    # 调用方猜；能分类的按契约分类（UNSUPPORTED/CONFLICT/TIMEOUT），分不了
    # 才 INTERNAL。ANSI 颜色码先剥掉，否则 JSON 里全是 \u001b[…m。
    local tail3 code=INTERNAL exitc=1
    tail3="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' \
             | grep -E '跳过|失败|待回源|未找到|不支持|Error' | tail -3 \
             | tr '\n' ' ' | cut -c1-400)"
    [[ -z "$tail3" ]] && tail3="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' \
             | grep -v '^[[:space:]]*$' | tail -4 | tr '\n' ' ' | cut -c1-400)"
    if [[ $rc -eq 124 ]]; then
      code=TIMEOUT; exitc=6
    elif printf '%s' "$out" | grep -qE '端口区间.*未写入|decryption 未写入|encryption 未写入'; then
      # kctl 注入点自己拒绝写入（例如该档位的 port 是 "a,b" 逗号列表，
      # 放不下区间）。这是**参数/档位不匹配**，不是内部错。
      code=INVALID_ARGUMENT; exitc=2
    elif printf '%s' "$out" | grep -qE '跳过.*(不支持|证书|无密钥|Reality|内核)'; then
      code=UNSUPPORTED; exitc=3
    elif printf '%s' "$out" | grep -qE '端口.*(占用|被占|in use)|address already in use'; then
      code=CONFLICT; exitc=4
    elif [[ $rc -eq 2 ]]; then
      code=INVALID_ARGUMENT; exitc=2
    fi
    local why="all.sh 退出码 $rc"
    [[ $rc -eq 0 ]] && why="all.sh 退出码 0 但没产出片段（该协议在本机被跳过，常见于缺真证书/内核不支持/未启用开关）"
    _json_fail "$code" "创建失败：$why ${tail3:+| $tail3}" \
      "$(_m_node_errdata "$proto_gen" "$port" "$rc" "")" "$exitc"
  fi

  local frag="$CONFIGD_DIR/$created"
  [[ -f "$frag" ]] || _json_fail INTERNAL "片段 $created 未落盘" \
    "$(_m_node_errdata "$proto_gen" "$port" "$rc" "$created")" 1

  # 本次新建的客户端产物（out/*.yaml 差集）。不猜文件名 —— 生成器的命名规则
  # 是 <管理协议>_<档位>_client-NN.yaml，管理器里再抄一遍就是等着漂移。
  local -a newouts=()
  local o so
  for o in ${after_out[@]+"${after_out[@]}"}; do
    so=0
    for b in ${before_out[@]+"${before_out[@]}"}; do
      [[ "$o" == "$b" ]] && { so=1; break; }
    done
    [[ $so -eq 0 ]] && newouts+=("$ROOT/out/$o")
  done

  # ------------------------------------------------------------------
  # 回读落盘 YAML 复核（契约 §2.4 —— 本项最容易被踩的一条）
  #
  # mihomo 对**未知键静默忽略**，`mihomo -t` 照样通过。所以"写成功"不算证据:
  #   ① 片段里必须真有 decryption:；port 区间必须是**字符串** "a-b"
  #   ② 客户端产物里必须真有 encryption:（与 ① 成对）
  #   ③ merge 的产物 conf/config.yaml 里该 listener 也必须是同一组值
  # 任何一条对不上 → INTERNAL(1) 并说清是哪一条，绝不报成功。
  # 回执里不回密钥原文（decryption 是服务端私钥材料）：只回 *_present 布尔。
  # ------------------------------------------------------------------
  local vf; vf="$(mktemp)"
  printf '%s\n' ${newouts[@]+"${newouts[@]}"} > "$vf"

  local usedf; usedf="$(mktemp)"
  # used_defaults 的判据与本函数实际替用户做的决定同源，不另立默认值表：
  #   port      没给 → all.sh 从空闲端口里挑
  #   enc       没给（且协议是 vless 才有这个字段）
  #   domain    没给 → SNI 由 all.sh 自签链路自己生成
  #   dest      没给（也没被 --domain 顶上）→ all.sh 每次从域名池现取 + 实测
  #   fp        没给 → all.sh 用 CLIENT_FP 默认 chrome
  #   self_sign 没给 → true（tls==2 的 CDN 档位恒 real，不算"用户默认"）
  {
    [[ -z "$port" ]] && printf 'port\n'
    [[ "$ltype" == "vless" && $enc_set -eq 0 ]] && printf 'enc\n'
    if [[ "$reality" == "1" || " $field_keys " == *" domain "* ]]; then
      [[ -z "$domain" ]] && printf 'domain\n'
    fi
    [[ " $field_keys " == *" dest "* && -z "$dest_eff" ]] && printf 'dest\n'
    [[ " $field_keys " == *" fp "* && -z "$fp_eff" ]] && printf 'fp\n'
    [[ " $field_keys " == *" self_sign "* && $self_sign_set -eq 0 ]] && printf 'self_sign\n'
    [[ " $field_keys " == *" up "* && -z "${p_up:-}" ]] && printf 'up\n'
    [[ " $field_keys " == *" down "* && -z "${p_down:-}" ]] && printf 'down\n'
    [[ " $field_keys " == *" obfs "* && -z "${p_obfs:-}" ]] && printf 'obfs\n'
    [[ " $field_keys " == *" ports "* && -z "${p_ports:-}" ]] && printf 'ports\n'
    [[ " $field_keys " == *" hop_interval "* && -z "${p_hop_interval:-}" ]] && printf 'hop_interval\n'
    [[ " $field_keys " == *" masquerade "* && -z "${p_masquerade:-}" ]] && printf 'masquerade\n'
    [[ " $field_keys " == *" fingerprint "* && -z "${p_fingerprint:-}" ]] && printf 'fingerprint\n'
  } > "$usedf"

  local overf; overf="$(mktemp)"
  printf '%s\n' ${overridden[@]+"${overridden[@]}"} > "$overf"

  local verify_out vrc=0
  verify_out="$(python3 - "$frag" "$created" "$proto_gen" "$ltype" \
                       "${port:-}" "$listen_range" "${enc_want}" "$enc_method" \
                       "$enc_dec" "$enc_enc" "$SRV_CONF_DIR/config.yaml" \
                       "$vf" "$usedf" "$overf" "${proto_alias:-}" \
                       "${p_enc:-}" "${dest_eff:-}" "${fp_eff:-}" \
                       "$self_sign_eff" "$ROOT/conf/certs" "$field_keys" \
                       "${up_eff:-}" "${down_eff:-}" "${obfs_eff:-}" \
                       "${obfs_password_eff:-}" "${ports_eff:-}" \
                       "${hop_interval_eff:-}" "${masquerade_eff:-}" \
                       "${sni_eff:-}" "${fingerprint_eff:-}" \
                       "${p_tag:-}" "${p_listen_addr:-}" <<'PY'
import json, os, sys

_argv = list(sys.argv[1:])
# 向后兼容：旧单测/外部调用只传前 21 个参数（新字段都当"未要求"）。
if len(_argv) < 30:
    _argv += [""] * (30 - len(_argv))
if len(_argv) < 32:
    _argv += [""] * (32 - len(_argv))
(frag, created, proto_gen, ltype, req_port, listen_range, enc_want, enc_method,
 dec_expected, enc_expected, merged_path, client_list, usedf, overf,
 proto_alias, p_enc, dest_expected, fp_expected, self_sign_expected,
 certs_dir, field_keys, up_expected, down_expected, obfs_expected,
 obfs_pw_expected, ports_expected, hop_expected, masquerade_expected,
 sni_expected, fingerprint_expected, tag_expected,
 listen_expected) = _argv[:32]

enc_want = enc_want == "1"
self_sign_expected = self_sign_expected == "1"
# 字段适用性（唯一真源 = kctl 的 _m_node_field_keys，schema/参数层用的是同一份）：
# 不在 keys 里的字段一律**不校验**（不做假检查），在 keys 里的必须逐条验到。
keys = [k for k in field_keys.split() if k]
if "dest" not in keys:
    dest_expected = ""
if "fp" not in keys:
    fp_expected = ""
if "self_sign" not in keys:
    self_sign_expected = None
if "up" not in keys:
    up_expected = ""
if "down" not in keys:
    down_expected = ""
if "obfs" not in keys:
    obfs_expected = ""
    obfs_pw_expected = ""
if "ports" not in keys:
    ports_expected = ""
if "hop_interval" not in keys:
    hop_expected = ""
if "masquerade" not in keys:
    masquerade_expected = ""
if "domain" not in keys:
    sni_expected = ""
if "fingerprint" not in keys:
    fingerprint_expected = ""
if "tag" not in keys:
    tag_expected = ""
if "listen_addr" not in keys:
    listen_expected = ""


def read_lines(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return [l.rstrip("\n") for l in fh if l.strip()]
    except OSError:
        return []


def scalar(raw):
    """YAML 标量 → python：去掉包裹引号；纯数字转 int。"""
    s = str(raw).strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ("'", '"'):
        s = s[1:-1]
    if s.isdigit():
        return int(s)
    return s


def load_yaml(path):
    """能读 YAML 就用 YAML（结构可靠）；读不了返回 None 交回退路径。"""
    try:
        import yaml  # noqa: F401
    except Exception:                                        # noqa: BLE001
        return None
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return yaml.safe_load(fh)
    except Exception:                                        # noqa: BLE001
        return None


def listener_from_fragment(path):
    """从片段里取第一个 listener 的 (name, port, decryption, extra)。

    extra 是 R5-M 新字段的落点：reality_dest / reality_server_names /
    certificate（自签判据用）。优先用 YAML 解析；PyYAML 缺失/解析失败时退回
    逐行提取。**两条路径读的都是落盘文件本身**，不是生成器的入参。
    """
    doc = load_yaml(path)
    if isinstance(doc, dict):
        ls = doc.get("listeners") or []
        if ls and isinstance(ls, list) and isinstance(ls[0], dict):
            one = ls[0]
            rc = one.get("reality-config")
            if not isinstance(rc, dict):
                rc = one.get("reality-opts")
            if not isinstance(rc, dict):
                rc = {}
            names = rc.get("server-names")
            if not isinstance(names, list):
                names = []
            extra = {
                "reality_dest": rc.get("dest"),
                "reality_server_names": names,
                "certificate": one.get("certificate"),
                "private_key_present": bool(one.get("private-key")),
                "masquerade": one.get("masquerade"),
                "obfs": one.get("obfs"),
                "obfs_password": one.get("obfs-password"),
                "obfs_pw_present": bool(one.get("obfs-password")),
                "listen": one.get("listen"),
            }
            return (one.get("name"), one.get("port"), one.get("decryption"),
                    extra)
    import re
    name = port = dec = None
    cert = rdest = listen = None
    masq = obfs = None
    obfs_pw = None
    hop = ports = None
    dash = []
    in_names = False
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if name is None:
                m = re.match(r'^\s*-\s*name:\s*(\S+)\s*$', line)
                if m:
                    name = m.group(1)
            if port is None:
                m = re.match(r'^\s*port:\s*(.+?)\s*$', line)
                if m:
                    port = scalar(m.group(1))
            if dec is None:
                m = re.match(r'^\s*decryption:\s*(.+?)\s*$', line)
                if m:
                    dec = scalar(m.group(1))
            if cert is None:
                m = re.match(r'^\s*certificate:\s*(.+?)\s*$', line)
                if m:
                    cert = scalar(m.group(1))
            if listen is None:
                m = re.match(r'^\s*listen:\s*(.+?)\s*$', line)
                if m:
                    listen = scalar(m.group(1))
            if rdest is None:
                m = re.match(r'^\s*dest:\s*(.+?)\s*$', line)
                if m:
                    rdest = scalar(m.group(1))
            if masq is None:
                m = re.match(r'^\s*masquerade:\s*(.+?)\s*$', line)
                if m:
                    masq = scalar(m.group(1))
            if obfs is None:
                m = re.match(r'^\s*obfs:\s*(.+?)\s*$', line)
                if m:
                    obfs = scalar(m.group(1))
            if obfs_pw is None:
                m = re.match(r'^\s*obfs-password:\s*(.+?)\s*$', line)
                if m:
                    obfs_pw = scalar(m.group(1))
            if ports is None:
                m = re.match(r'^\s*ports:\s*(.+?)\s*$', line)
                if m:
                    ports = scalar(m.group(1))
            if hop is None:
                m = re.match(r'^\s*hop-interval:\s*(.+?)\s*$', line)
                if m:
                    hop = scalar(m.group(1))
            if re.match(r'^\s*server-names:\s*$', line):
                in_names = True
                continue
            if in_names:
                m = re.match(r'^\s*-\s+([^\s:#]+)\s*$', line)
                if m:
                    dash.append(m.group(1))
                elif line.strip():
                    in_names = False
    return (name, port, dec,
            {"reality_dest": rdest, "reality_server_names": dash,
             "certificate": cert, "private_key_present": False,
             "masquerade": masq, "obfs": obfs,
             "obfs_password": obfs_pw,
            "obfs_pw_present": bool(obfs_pw),
            "ports": ports, "hop_interval": hop, "listen": listen})


def proxies_from(path):
    """客户端产物里的 proxies（name/port/encryption/sni/client-fingerprint/…）。"""
    doc = load_yaml(path)
    if isinstance(doc, dict) and isinstance(doc.get("proxies"), list):
        return [p for p in doc["proxies"] if isinstance(p, dict)]
    import re
    out, cur = [], None
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = re.match(r'^\s*-\s*name:\s*(\S+)\s*$', line)
            if m:
                if cur:
                    out.append(cur)
                cur = {"name": scalar(m.group(1))}
                continue
            if cur is None:
                continue
            m = re.match(r'^\s*(port|encryption|sni|client-fingerprint|'
                         r'skip-cert-verify|tls|up|down|obfs|obfs-password|'
                         r'ports|hop-interval|masquerade|fingerprint):\s*(.+?)\s*$', line)
            if m:
                cur[m.group(1)] = scalar(m.group(2))
    if cur:
        out.append(cur)
    return out


def cert_is_self_signed(crt):
    """真判据：自签 ⇔ 证书的 issuer DN == subject DN。

    现场用 openssl 读**落盘的那张证书**（本项目每一处证书校验都调 openssl，
    装了服务端就一定有它）。读不到返回 None —— 此时**不假装验过**，
    由调用方把降级事实写进回执。
    """
    import shutil, subprocess
    if not crt or not os.path.isfile(crt):
        return None
    if not shutil.which("openssl"):
        return None
    try:
        out = subprocess.run(["openssl", "x509", "-noout", "-issuer", "-subject",
                              "-in", crt],
                             capture_output=True, text=True, timeout=20)
    except Exception:                                        # noqa: BLE001
        return None
    if out.returncode != 0:
        return None
    iss = [l.strip() for l in out.stdout.splitlines() if l.strip().startswith("issuer=")]
    sub = [l.strip() for l in out.stdout.splitlines() if l.strip().startswith("subject=")]
    if not iss or not sub:
        return None
    return iss[0].split("=", 1)[1].strip() == sub[0].split("=", 1)[1].strip()


def cert_sha256_pin(crt):
    """落盘证书 DER 的 SHA256 hex（与 src/lib/cert.sh:363 cert_pin 同算法）。"""
    import hashlib, shutil, subprocess
    if not crt or not os.path.isfile(crt) or not shutil.which("openssl"):
        return None
    try:
        out = subprocess.run(["openssl", "x509", "-in", crt, "-outform", "der"],
                             capture_output=True, timeout=20)
    except Exception:                                        # noqa: BLE001
        return None
    if out.returncode != 0 or not out.stdout:
        return None
    return hashlib.sha256(out.stdout).hexdigest()


def merged_listener(name):
    doc = load_yaml(merged_path)
    if not isinstance(doc, dict):
        return None
    for one in doc.get("listeners") or []:
        if isinstance(one, dict) and str(one.get("name")) == str(name):
            return one
    return None


errors = []
ver = {}

# ---- ① 片段 ----
try:
    fname, fport, fdec, fextra = listener_from_fragment(frag)
except OSError as e:
    print(json.dumps({"ok": False, "why": "片段读不到: %s" % e}, ensure_ascii=False))
    raise SystemExit(1)

ver["fragment"] = {"name": fname, "port": fport,
                   "decryption_present": bool(fdec)}

# 自定义 tag：片段 listener 名、客户端产物名、merge 后 listener 名三处必须
# 都是请求的那个（mihomo 对未知字段静默忽略，但名字不对是用户一眼可见的假成功）。
if tag_expected:
    ver["fragment"]["tag"] = fname
    if str(fname or "") != tag_expected:
        errors.append("片段里的 listener 名是 %r，期望 %r（tag 没落盘）"
                      % (fname, tag_expected))

# 监听地址：片段与 merge 产物里的 listen 必须等于请求值（不能只信模板/注入
# 命令返回 0；错误地址会让内核 bind 失败，而 -t 未必拦）。
if listen_expected:
    flisten = fextra.get("listen")
    ver["listen_addr"] = {"expected": listen_expected, "fragment": flisten}
    if str(flisten or "").strip() != listen_expected:
        errors.append("片段里的 listen 是 %r，期望 %r（监听地址没落盘）"
                      % (flisten, listen_expected))

# port：区间必须是**字符串** a-b（int 会掉进某种"好像也对"的错觉）
port_mismatch = False
if listen_range:
    if not isinstance(fport, str) or fport != listen_range:
        errors.append("片段里的 port 是 %r，不是字符串区间 %r —— 端口区间没落盘"
                      "（内核不认识这个写法时会静默忽略）"
                      % (fport, listen_range))
elif req_port:
    if str(fport) != str(req_port):
        port_mismatch = True
        errors.append("片段里的 port 是 %r，与请求的 %r 不一致"
                      % (fport, req_port))

# decryption：enc=true 时片段里必须真有这一行，且与内核生成的那半逐字相同
if enc_want:
    if not fdec:
        errors.append("enc=true 但片段里没有 `decryption:` —— 会话加密没落盘"
                      "（mihomo 对未知键是静默忽略的）")
    elif str(fdec) != dec_expected:
        errors.append("片段里的 decryption 与内核 generate 出来的那半不一致"
                      "（长度 %d vs %d）" % (len(str(fdec)), len(dec_expected)))
    else:
        # 两半必须成对：客户端那半开头的 rtt 段与服务端必须对应（0rtt vs 600s
        # 是官方给的一对；这里只校验前缀族，逐字相等是错的）
        if not str(fdec).startswith("mlkem768x25519plus."):
            errors.append("片段里的 decryption 不是 mlkem768x25519plus.* 形态")
elif fdec:
    errors.append("没要 enc，但片段里出现了 `decryption:`（不该写的东西写进去了）")

# ---- dest：REALITY 握手目标（片段侧）--------------------------------
# 生成器写的是 `reality-config: dest: <域名>:443` + `server-names: [<域名>]`
# （all.sh 的 g_reality / g_vless_grpc_reality / g_vless_xhttp_reality 与
# render_reality_config 都是这个形状）。--dest 被忽略时这里必炸。
if dest_expected:
    want_dest = dest_expected + ":443"
    fdest = fextra.get("reality_dest")
    if not fdest:
        errors.append("dest=%s 但片段里没有 reality-config.dest —— REALITY 目标"
                      "没落盘（档位没有 reality 段，或 --dest 被忽略）"
                      % dest_expected)
    elif str(fdest).rstrip() != want_dest:
        errors.append("片段里的 reality-config.dest 是 %r，期望 %r"
                      % (fdest, want_dest))
    sn = [str(x) for x in (fextra.get("reality_server_names") or [])]
    if dest_expected not in sn:
        errors.append("片段里的 reality-config.server-names 不含 %r（实际: %s）"
                      % (dest_expected, ", ".join(sn) or "空"))
    ver["dest"] = {"expected": dest_expected, "fragment_dest": fdest,
                   "server_names": sn}

# ---- self_sign：片段里的 certificate 必须与要求的那档一致 -----------
# 自签 ⇔ issuer == subject（cert_is_self_signed 现场 openssl 读落盘证书）。
# 这一条是 mihomo 最容易假成功的地方：证书路径写错、写了别人家的证书、
# 或者 self_sign=false 却偷偷用了自签，`mihomo -t` 全都照过。
fcert = fextra.get("certificate")
ss_actual = None
ss_how = None
if self_sign_expected is True:
    if not fcert:
        errors.append("self_sign=true 但片段里没有 certificate: —— 证书没落盘")
    else:
        ss_actual = cert_is_self_signed(str(fcert))
        ss_how = "openssl issuer==subject"
        if ss_actual is None:
            # openssl 不可用/证书读不了：既不当成"验过"，也不判失败，
            # 但必须在回执里留下"这条没验成"的痕迹。
            ss_how = "未验成（openssl 不可用或证书读不了）"
        elif not ss_actual:
            errors.append("self_sign=true 但片段用的证书 %r 不是自签"
                          "（issuer != subject）—— 请求的那档没生效" % fcert)
elif self_sign_expected is False:
    if not fcert:
        errors.append("self_sign=false 但片段里没有 certificate: —— 该档位必须"
                      "靠真证书（没写等于没生效）")
    else:
        ss_actual = cert_is_self_signed(str(fcert))
        ss_how = "openssl issuer==subject"
        if ss_actual is None:
            ss_how = "未验成（openssl 不可用或证书读不了）"
        elif ss_actual:
            errors.append("self_sign=false 但片段用的证书 %r 是自签 —— 明确要求"
                          "只用真证书却写进了自签" % fcert)
if self_sign_expected is not None:
    ver["self_sign"] = {"expected": self_sign_expected, "certificate": fcert,
                        "is_self_signed": ss_actual, "how": ss_how}

# ---- hy2 服务端：masquerade / obfs（两侧必须一致；缺失/写错都要抓）----
if masquerade_expected:
    fm = fextra.get("masquerade")
    ver["masquerade"] = {"expected": masquerade_expected, "fragment": fm}
    if str(fm or "") != str(masquerade_expected):
        errors.append("片段里的 masquerade 是 %r，期望 %r" % (fm, masquerade_expected))
if obfs_expected:
    fo = fextra.get("obfs")
    ver["obfs"] = {"expected": obfs_expected, "fragment": fo}
    if str(fo or "") != str(obfs_expected):
        errors.append("片段里的 obfs 是 %r，期望 %r" % (fo, obfs_expected))
    if not fextra.get("obfs_pw_present"):
        errors.append("片段里有 obfs 但没有 obfs-password —— 内核会硬报 "
                      "missing obfs password")
    elif str(fextra.get("obfs_password") or "") != str(obfs_pw_expected):
        errors.append("片段里的 obfs-password 与请求不一致（两侧必须逐字相同）")

# ---- hy2 证书 pin（fingerprint）：必须与片段落盘证书一致 ----
if fingerprint_expected:
    _pin = cert_sha256_pin(fcert)
    ver["fingerprint"] = {"expected": fingerprint_expected,
                          "cert_sha256": _pin}
    if _pin is None:
        errors.append("找不到可读的片段证书，无法比对 fingerprint（%r）" % fcert)
    elif _pin != fingerprint_expected:
        errors.append("fingerprint 与片段证书的 SHA256 不一致（证书 %r 实际 %s）"
                      % (fcert, _pin))

# ---- ② 客户端产物 ----
# ★ 这里只挑**非敏感**的几个键放进回执（verified.client 会出现在 JSON 里）：
#   uuid / password / 私钥一律不进 —— 那正是 node export 的凭据守卫在防的事。
SAFE_KEYS = ("sni", "client-fingerprint", "skip-cert-verify", "tls",
             "servername", "network", "up", "down", "obfs", "ports",
             "hop-interval", "masquerade", "fingerprint")
clients = read_lines(client_list)
cl = []
for path in clients:
    try:
        for p in proxies_from(path):
            one = {"config": path, "name": p.get("name"), "port": p.get("port"),
                   "obfs_pw_present": bool(p.get("obfs-password")),
                   "obfs_pw_ok": bool(obfs_pw_expected
                                            and p.get("obfs-password") == obfs_pw_expected)}
            for k in SAFE_KEYS:
                if k in p:
                    one[k] = p.get(k)
            if ltype == "vless" and enc_want:
                got = p.get("encryption")
                one["encryption_present"] = bool(got)
                cl.append(one)
                if not got:
                    errors.append("客户端产物 %s 里没有 `encryption:` —— 两半不成对"
                                  % path)
                elif str(got) != enc_expected:
                    errors.append("客户端产物 %s 的 encryption 与内核 generate 出来的"
                                  "那半不一致" % path)
            else:
                cl.append(one)
    except OSError as e:
        errors.append("客户端产物读不到 %s: %s" % (path, e))
if enc_want and not cl:
    errors.append("没找到本次新建的客户端产物 —— 无法证明 encryption 成对落盘")
if tag_expected and cl:
    for c in cl:
        if str(c.get("name") or "") != tag_expected:
            errors.append("客户端产物 %s 里的节点名是 %r，期望 %r（tag 没同步到客户端）"
                          % (c.get("config"), c.get("name"), tag_expected))

# ---- fp / dest / self_sign 在客户端产物里的落点 ---------------------
# 客户端产物是**独立文件**，服务端片段对了不代表它对了（生成器是两次 cat）。
# 每个新字段都要单独验：fp → client-fingerprint；dest → sni；
# self_sign → skip-cert-verify（all.sh:2627-2629 按 CERT_IS_SELF 写 true/false）。
if fp_expected or dest_expected or self_sign_expected is not None:
    if not cl:
        for what in [w for w in
                     ("fp" if fp_expected else None,
                      "dest" if dest_expected else None,
                      "self_sign" if self_sign_expected is not None else None)
                     if w]:
            errors.append("没找到本次新建的客户端产物 —— 无法证明 %s 落盘" % what)
    for c in cl:
        path = c.get("config")
        # fp：客户端 hello 的 uTLS 指纹
        if fp_expected:
            got_fp = c.get("client-fingerprint")
            c["client_fingerprint"] = got_fp
            if not got_fp:
                errors.append("客户端产物 %s 里没有 client-fingerprint —— fp 没落盘"
                              "（内核遇到不认识的指纹只会静默降级）" % path)
            elif str(got_fp) != fp_expected:
                errors.append("客户端产物 %s 的 client-fingerprint 是 %r，期望 %r"
                              % (path, got_fp, fp_expected))
        # dest：客户端侧 REALITY 目标落在 **servername**（vless 系）或 sni。
        # mihomo 的 vless outbound 只认 servername（adapter/outbound/vless.go:89），
        # 写 sni 会被**静默丢弃** —— 所以不能只认 sni，也不能只认 servername：
        # 两个都看，取实际写了的那个，再逐字比对。（all.sh 的 reality 系客户端
        # 产物写的就是 servername；hysteria2/tuic 才写 sni。）
        if dest_expected:
            key_used = "servername" if c.get("servername") is not None else "sni"
            got_sni = c.get(key_used)
            c["client_servername_key"] = key_used
            c["client_servername"] = got_sni
            if str(got_sni or "") != dest_expected:
                errors.append("客户端产物 %s 的 %s 是 %r，期望 %r（dest 没同步到"
                              "客户端）" % (path, key_used, got_sni, dest_expected))
        # self_sign：自签时必须 skip-cert-verify: true
        if self_sign_expected is not None:
            skip = c.get("skip-cert-verify")
            c["skip_cert_verify"] = skip
            skip_true = str(skip).strip().lower() in ("true", "1", "yes")
            if fingerprint_expected:
                # 指定 cert pin 时客户端必须改为不跳过校验（用指纹钉住），
                # 否则 skip-cert-verify: true 会让 pin 形同虚设。
                if skip_true:
                    errors.append("客户端产物 %s 指定了 fingerprint 但 "
                                  "skip-cert-verify 仍是 true" % path)
            elif self_sign_expected and not skip_true:
                errors.append("客户端产物 %s 的 skip-cert-verify 是 %r，但请求的是"
                              "self_sign=true（自签必须让客户端跳过校验；片段证书 %r）"
                              % (path, skip, fcert))
            if (self_sign_expected is False) and skip_true:
                errors.append("客户端产物 %s 的 skip-cert-verify 是 true，但要求"
                              "只用真证书 —— all.sh 挑到的证书（%r）没被当成可信证书"
                              % (path, fcert))
# ---- hy2 客户端：up/down / obfs / ports / hop / sni ----
if (up_expected or down_expected or obfs_expected or ports_expected
        or hop_expected or sni_expected or masquerade_expected
        or fingerprint_expected):
    if not cl:
        errors.append("没找到本次新建的客户端产物 —— 无法证明 hy2 参数落盘")
    for c in cl:
        path = c.get("config")
        for key, want in (("up", up_expected), ("down", down_expected),
                          ("obfs", obfs_expected), ("ports", ports_expected),
                          ("hop-interval", hop_expected), ("sni", sni_expected),
                          ("fingerprint", fingerprint_expected)):
            if not want:
                continue
            got = c.get(key)
            if str(got or "") != str(want):
                errors.append("客户端产物 %s 的 %s 是 %r，期望 %r"
                              % (path, key, got, want))
        if obfs_expected:
            if not c.get("obfs_pw_present"):
                errors.append("客户端产物 %s 有 obfs 但没有 obfs-password" % path)
            elif obfs_pw_expected and not c.get("obfs_pw_ok"):
                errors.append("客户端产物 %s 的 obfs-password 与请求不一致"
                              "（两侧必须逐字相同）" % path)
        if ports_expected and hop_expected:
            # 两个都已单独比对；这里只做一次成对落盘的可读留痕
            pass
ver["client"] = cl

# ---- ③ merge 的产物 ----
ml = merged_listener(fname) if fname else None
if ml is None:
    errors.append("conf/config.yaml 里找不到 listener %r（片段没合并进去？）" % (fname,))
    ver["merged"] = {"found": False}
else:
    mport = ml.get("port")
    mdec = ml.get("decryption")
    ver["merged"] = {"found": True, "port": mport,
                     "decryption_present": bool(mdec)}
    if str(mport) != str(fport):
        errors.append("合并后的 port 是 %r，片段里是 %r" % (mport, fport))
    if enc_want and str(mdec or "") != dec_expected:
        errors.append("合并后的 decryption 与片段/内核产物不一致")
    if listen_expected and str(ml.get("listen") or "").strip() != listen_expected:
        errors.append("合并后的 listener listen 是 %r，期望 %r（监听地址没合并/落盘）"
                      % (ml.get("listen"), listen_expected))
    # dest / certificate：merge.py 是**按键深合并**的，字段漏合并时片段有、
    # config.yaml 没有 —— 这种"半合并"只有回读合并产物才看得见。
    if dest_expected:
        mrc = ml.get("reality-config") if isinstance(ml, dict) else None
        mdest = (mrc or {}).get("dest") if isinstance(mrc, dict) else None
        ver["merged"]["reality_dest"] = mdest
        if str(mdest or "").rstrip() != dest_expected + ":443":
            errors.append("合并后的 reality-config.dest 是 %r，期望 %r"
                          % (mdest, dest_expected + ":443"))
    if self_sign_expected is not None:
        mcert = ml.get("certificate") if isinstance(ml, dict) else None
        ver["merged"]["certificate"] = mcert
        # 路径可能被 merge/落位改写成另一种写法（绝对/相对），所以先比原文，
        # 原文不同但**同一张证书**（basename 相同）只记一条 note，不算失败；
        # 连 basename 都对不上才是"证书没合并进去 / 合并错了"。
        if str(mcert or "") != str(fcert or ""):
            same_file = (os.path.basename(str(mcert or "")) ==
                         os.path.basename(str(fcert or "")) and
                         os.path.basename(str(fcert or "")) != "")
            if same_file:
                ver["merged"]["certificate_path_differs"] = True
            else:
                errors.append("合并后的 certificate 是 %r，片段里是 %r"
                              "（证书没合并进去）" % (mcert, fcert))

ver["errors"] = errors
ver["ok"] = not errors
# 唯一的"该报冲突而不是内部错"的情形: 调用方点名要某个单端口, 片段里却是
# 另一个 —— 这正对应契约里的 CONFLICT(4)（内核挪了端口）。其余一律 INTERNAL(1)。
conflict = bool(port_mismatch)
ver["conflict"] = conflict

eff = {"port": fport, "port_range": bool(isinstance(fport, str) and "-" in str(fport))}
if ltype == "vless":
    eff["enc"] = bool(enc_want)
    if enc_want:
        eff["enc_method"] = enc_method
        eff["decryption_present"] = bool(fdec)
        eff["encryption_present"] = bool(cl) and all(c.get("encryption_present") for c in cl)
# 新字段的**真值**（不是入参）：调用方要看到"到底写进去的是什么"。
if "dest" in keys:
    eff["dest"] = fextra.get("reality_dest") or None
if "fp" in keys:
    eff["fp"] = (cl[0].get("client-fingerprint") if cl else None)
if "self_sign" in keys:
    eff["self_sign"] = ss_actual if self_sign_expected is not None else None
    eff["self_sign_verified"] = ss_how
if "up" in keys:
    eff["up"] = (cl[0].get("up") if cl else None)
if "down" in keys:
    eff["down"] = (cl[0].get("down") if cl else None)
if "obfs" in keys:
    eff["obfs"] = (cl[0].get("obfs") if cl else fextra.get("obfs"))
    eff["obfs_pw_present"] = bool(cl and cl[0].get("obfs_pw_present"))
if "ports" in keys:
    eff["ports"] = (cl[0].get("ports") if cl else None)
if "hop_interval" in keys:
    eff["hop_interval"] = (cl[0].get("hop-interval") if cl else None)
if "masquerade" in keys:
    eff["masquerade"] = fextra.get("masquerade")
if "domain" in keys:
    eff["domain"] = (cl[0].get("sni") if cl else None)
if "fingerprint" in keys:
    eff["fingerprint"] = (cl[0].get("fingerprint") if cl else None)
if "tag" in keys:
    eff["tag"] = fname
if "listen_addr" in keys:
    eff["listen_addr"] = fextra.get("listen")

data = {
    "kernel": "mihomo",
    "node": created[:-5] if created.endswith(".yaml") else created,
    "protocol": proto_gen,
    "protocol_family": ltype or None,
    "port": fport,
    "config": frag,
    "used_defaults": read_lines(usedf),
    "effective": eff,
    "verified": ver,
}
if proto_alias:
    data["proto_alias"] = proto_alias
over = read_lines(overf)
if over:
    data["overridden_by_flags"] = over
if cl:
    data["client_config"] = cl[0]["config"]
print(json.dumps(data, ensure_ascii=False))
raise SystemExit(0 if not errors else 1)
PY
)"; vrc=$?
  rm -f "$vf" "$usedf" "$overf"

  if [[ $vrc -ne 0 ]]; then
    # 回读失败：节点片段/客户端产物都留在盘上（删不删是调用方的决定，
    # 但**必须**说清楚是哪一条没验上），并且绝不报成功。
    local vmsg vconf vcode=INTERNAL vexit=1
    vmsg="$(printf '%s' "$verify_out" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: print("回读校验输出无法解析"); raise SystemExit
print("；".join(d.get("verified",{}).get("errors") or []))' 2>/dev/null)"
    vconf="$(printf '%s' "$verify_out" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: print("false"); raise SystemExit
print("true" if (d.get("verified") or {}).get("conflict") else "false")' 2>/dev/null)"
    if [[ "$vconf" == "true" ]]; then vcode=CONFLICT; vexit=4; fi
    _json_fail "$vcode" "节点已写入但回读校验未通过：${vmsg:-未知原因}" \
      "${verify_out:-null}" "$vexit"
  fi

  # 起来了没有：片段经 merge + validate + `mihomo -t` 才是"真生效"。
  # （all.sh 末尾的 m_sync_reload 负责合并+严格校验+重载；失败会回滚并退出 1。）
  local chk
  chk="$(_m_node_sync_check)"
  local missing
  missing="$(printf '%s' "$chk" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d.get("missing") or []))' 2>/dev/null)"
  if [[ "${missing:-0}" != "0" ]]; then
    _json_fail INTERNAL "节点片段已写入但未合并进 conf/config.yaml（m_sync_reload 未生效）" \
      "$(printf '{"node":"%s","port":%s,"missing":%s}' "${created%.yaml}" "$port" \
          "$(printf '%s' "$chk" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("missing") or [], ensure_ascii=False))' 2>/dev/null || printf '[]')"
        )" 1
  fi

  emit "$verify_out" "created"
}

cmd_server_node_remove() {
  local name="" timeout=240
  while (( $# )); do
    case "$1" in
      --name)    _need_value --name "$#" "${2:-}";    name="$2";    shift ;;
      --timeout) _need_value --timeout "$#" "${2:-}"; timeout="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（remove 支持 --name/--timeout）" "null" 2 ;;
    esac
    shift
  done
  [[ -n "$name" ]] || _json_fail INVALID_ARGUMENT "缺少 --name（片段名或 listener tag）" "null" 2
  [[ "$name" != */* ]] || _json_fail INVALID_ARGUMENT "--name 不接受路径: $name" "null" 2
  [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || \
    _json_fail INVALID_ARGUMENT "--timeout 必须是正整数: $timeout" "null" 2
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3

  # --name 可以是片段名（trojan-01[.yaml]）也可以是 listener tag（面板里显示的
  # 节点名，可能和文件名不同 —— 例如 all.sh 的 vless-ws-01.yaml 里 listener 叫
  # vless-wss-01）。tag 只能反查片段，删除仍以片段为最小单位。
  local base="${name%.yaml}" frag=""
  if [[ -f "$CONFIGD_DIR/$base.yaml" ]]; then
    frag="$base.yaml"
  else
    local f
    shopt -s nullglob
    for f in "$CONFIGD_DIR"/*.yaml; do
      if awk -v n="$base" '
          { line=$0
            sub(/^[[:space:]]*(-[[:space:]]*)?name:[[:space:]]*/, "", line)
            gsub(/["\047[:space:]]/, "", line)
            key=n; gsub(/["\047[:space:]]/, "", key)
            if (line == key) found=1 }
          END { exit(found ? 0 : 1) }' "$f"; then
        frag="${f##*/}"; break
      fi
    done
    shopt -u nullglob
  fi
  [[ -n "$frag" ]] || _json_fail NOT_FOUND \
    "找不到节点: $name（既不是 config.d 里的片段名，也不是任何片段的 listener tag）" "null" 4

  local stem="${frag%.yaml}" mproto="" idx=""
  if [[ "$stem" =~ ^(.+)-([0-9]{2})$ ]]; then
    mproto="${BASH_REMATCH[1]}"; idx="${BASH_REMATCH[2]}"
  fi
  local script=""
  [[ -n "$mproto" ]] && script="$(_m_node_del_script "$mproto")"
  if [[ -z "$script" || ! -f "$ROOT/src/conf/$script" ]]; then
    # vmess-* / ss 就是这一类：片段前缀是 vmess/ss，但仓库里没有对应单协议
    # 面板脚本，也没有 del 参数 —— 没有可靠的非交互删除入口，不猜、不假删。
    _json_fail UNSUPPORTED \
      "没有可用的非交互删除入口: 片段 $frag 的管理协议是 ${mproto:-<无法解析>}，仓库只提供单协议面板的交互式删除（无 del <编号> 参数）" \
      "$(printf '{"node":"%s","protocol":null}' "$stem")" 3
  fi

  # 记下这个片段里的 listener 名 —— 删完要在 conf/config.yaml 里确认它们真的没了
  local names_before
  names_before="$(python3 - "$CONFIGD_DIR/$frag" <<'PY'
import sys
try:
    import yaml
    with open(sys.argv[1], encoding="utf-8", errors="replace") as fh:
        for doc in yaml.safe_load_all(fh):
            if isinstance(doc, dict):
                for l in (doc.get("listeners") or []):
                    if isinstance(l, dict) and l.get("name") is not None:
                        print(l["name"])
except Exception:
    pass
PY
)"

  # 走仓库既有的删除路径：面板菜单 3 → delete_config → m_sync_reload →
  # share_revoke_on_delete。TUIC / hysteria2 的 delete_config 额外要一次 y/N。
  #
  # ★ 喂给面板的编号必须是**十进制字面量**（去掉前导零）。
  #   各协议 delete_config 里是 `num2=$(printf "%02d" "$num")`，而 bash 的
  #   printf 把以 0 开头的串当**八进制**：`printf "%02d" 08` →
  #   "08: invalid octal number"，num2 为空 → IN_FILE 拼成 "vless-.yaml"
  #   → 报"编号不存在" → **什么都没删**，而面板退出码仍是 0，kctl 只能报
  #   "删除未生效"。
  #   实测：vless-08 / vless-09（以及任何 18/19/28…）在非交互删除下永远删不掉，
  #   01-07 却正常 —— 所以这个 bug 藏了很久。
  #   面板自己用 %02d 把 "8" 补回 "08"，所以去零是安全且正确的。
  local idx_in="$idx"
  if [[ "$idx" =~ ^0+([0-9]+)$ ]]; then idx_in="${BASH_REMATCH[1]}"; fi
  local payload="3\n$idx_in\n"
  case "$mproto" in tuicv5|hysteria2) payload+="y\n" ;; esac
  payload+="\n0\n"

  local out rc
  out="$( printf '%b' "$payload" \
      | ( cd "$ROOT" && SRV_ROOT="$ROOT" timeout "$timeout" bash "$ROOT/src/conf/$script" 2>&1 ) )"; rc=$?

  if [[ -f "$CONFIGD_DIR/$frag" ]]; then
    local tail3; tail3="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -4 | tr '\n' ' ' | cut -c1-400)"
    _json_fail INTERNAL "删除未生效: $frag 仍在（面板退出码 $rc）：${tail3:-无输出}" \
      "$(_m_node_errdata "" "" "$rc" "$stem")" 1
  fi

  # 同步校验：① 删掉的 listener 不许还留在 conf/config.yaml；
  #            ② 其余片段必须都还在 config.yaml 里（回滚/半同步都能抓出来）。
  # ★ $chk 走 argv 不走 stdin：heredoc 本身占着 stdin 当脚本源，再从 stdin
  #   读 JSON 只会拿到 EOF（第一版就踩了，抛 JSONDecodeError 还把校验吞掉）。
  local chk stale="" missing=""
  chk="$(_m_node_sync_check)"
  stale="$(python3 - "$names_before" "$chk" <<'PY'
import json, sys
names = [n for n in sys.argv[1].splitlines() if n]
try:
    d = json.loads(sys.argv[2] or "{}")
except Exception:
    d = {}
extra = set(d.get("extra") or [])
print(json.dumps([n for n in names if n in extra], ensure_ascii=False))
PY
)"
  missing="$(printf '%s' "$chk" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("missing") or [], ensure_ascii=False))' 2>/dev/null || printf '[]')"
  if [[ "$stale" != "[]" && "$stale" != "" ]] || [[ "$missing" != "[]" && "$missing" != "" ]]; then
    _json_fail INTERNAL "节点片段已删除但配置未同步（m_sync_reload 未生效）" \
      "$(printf '{"node":"%s","removed":true,"synced":false,"stale_listeners":%s,"missing":%s}' \
          "$stem" "${stale:-[]}" "${missing:-[]}")" 1
  fi

  emit "$(printf '{"kernel":"mihomo","node":"%s","removed":true}' "$stem")" "removed"
}

# ------------------------------------------------------------------ server nodes
# 两种片段形态都必须数：服务端生成器（src/conf/*.sh）产的是 `listeners:`，
# 客户端形态才用 `proxies:`。原来只读 proxies，于是真实服务端安装上
# node_count 恒为 0（status / node export 都对，只有这里错），PCC 界面
# 会显示"0 个节点"。见 docs/MAINTAINER.md 坑 3。
#
# 输出形状保持兼容：每个节点仍有 name / type / file 三个键（老调用方不受影响），
# 另加 port / protocol（同一份 `type:` 值）便于调用方做端口与协议展示。
# 去重键 = (name, type, port)：同一节点被 listeners/proxies 两侧重复声明时只算一次，
# 不同端口/不同协议仍各算一个。
cmd_server_nodes() {
  ROLE=server
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件 (无 config.d)" "null" 3
  python3 - "$CONFIGD_DIR" <<'PY' > /tmp/.kctl-sn.$$
import json, os, sys, glob, re
cdir = sys.argv[1]
nodes = []
seen = set()

def _port(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        s = v.strip()
        return int(s) if s.isdigit() else (s or None)
    return str(v)

def add(name, typ, port, fname):
    key = (str(name), None if typ is None else str(typ), None if port is None else str(port))
    if key in seen:
        return
    seen.add(key)
    nodes.append({
        "name": name,
        "type": None if typ is None else str(typ),
        "file": fname,
        "port": port,
        "protocol": None if typ is None else str(typ),
    })

try:
    import yaml
    has_yaml = True
except Exception:
    has_yaml = False
for p in sorted(glob.glob(os.path.join(cdir, "*.yaml"))):
    name = os.path.basename(p)
    if name.startswith("00-"):
        continue
    if has_yaml:
        try:
            docs = list(yaml.safe_load_all(open(p, encoding="utf-8")))
        except Exception:
            docs = []
        for doc in docs:
            if not isinstance(doc, dict):
                continue
            # 服务端形态在前，客户端形态在后；两边字段都叫 type:。
            for key in ("listeners", "proxies"):
                for item in (doc.get(key) or []):
                    if isinstance(item, dict) and item.get("name") is not None:
                        add(item.get("name"), item.get("type"), _port(item.get("port")), name)
    else:
        txt = open(p, encoding="utf-8", errors="replace").read()
        # 无 PyYAML 时按 `- name:` 行提取（listeners/proxies 两种形态都是这个形状）
        for m in re.finditer(r'^\s*-\s*name\s*:\s*(.+)$', txt, re.M):
            add(m.group(1).strip().strip('"\''), "", None, name)
print(json.dumps({"node_count": len(nodes), "nodes": nodes}, ensure_ascii=False))
PY
  local out; out="$(cat /tmp/.kctl-sn.$$ 2>/dev/null)"; rm -f /tmp/.kctl-sn.$$
  [[ -z "$out" ]] && out='{"node_count":0,"nodes":[]}'
  emit "$out" "ok"
}

# ------------------------------------------------------------------ server config validate
# 契约：server config validate --json
#   成功 {"ok":true,"code":"OK","message":"valid",
#         "data":{kernel,config,valid:true,cmd,output_tail}}
#   配置坏 {"ok":false,"code":"INVALID_CONFIG","data":{...,"valid":false,...}} 退出码 1
#   未安装 → UNSUPPORTED(3)
#
# 判据只有一条：**真的跑内核** `mihomo -t -d <abs conf>`（面板/share/merge 走的
# 是同一条路）。kctl 不自己读 YAML 判"合法" —— 那会成为第二个真源；而且
# mihomo 的 `-t` 与结构白名单（src/lib/validate.py）不是一回事，这里只承诺
# "内核自己能不能加载"，原文一并回给调用方。
_m_conf_abs() {  # stdout: conf 的绝对路径（-P：与内核看到的是同一路径）
  ( cd "$SRV_CONF_DIR" 2>/dev/null && pwd -P )
}

cmd_server_config_validate() {
  while (( $# )); do
    case "$1" in
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（config validate 不接受参数，直接校验 $SRV_CONF_DIR）" "null" 2 ;;
    esac
    shift
  done
  ROLE=server
  # 与 capabilities 的 v_ok 同一判据：config.d 存在（服务端安装器独占创建）+ 二进制在。
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3
  local bin; bin="$(bin_path)" || _json_fail UNSUPPORTED "找不到 mihomo 二进制（core 未安装？）" "null" 3
  local abs; abs="$(_m_conf_abs)"
  [[ -n "$abs" ]] || _json_fail UNSUPPORTED "服务端配置目录不可用: $SRV_CONF_DIR" "null" 3

  local timeout="${KCTL_VALIDATE_TIMEOUT:-60}"
  [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || timeout=60
  local out rc
  out="$(timeout "$timeout" "$bin" -t -d "$abs" 2>&1)"; rc=$?

  # 内核原文 tail：最后 30 行，总长截到 1600 字符。换行交给 python 转义 ——
  # 内核错误信息里带引号/多行是常态，手拼 JSON 必坏。
  local tail; tail="$(printf '%s' "$out" | tail -n 30)"
  local data
  data="$(KCTL_VAL_OUT="$tail" python3 - "$abs" "$rc" <<'PY'
import json, os, sys
conf, rc = sys.argv[1], sys.argv[2]
out = os.environ.get("KCTL_VAL_OUT", "")
if len(out) > 1600:
    out = out[-1600:]
print(json.dumps({"kernel": "mihomo", "config": conf, "valid": rc == "0",
                  "cmd": "mihomo -t -d conf", "output_tail": out}, ensure_ascii=False))
PY
)"

  if [[ "$rc" -eq 0 ]]; then
    emit "$data" "valid"
    return 0
  fi
  # 124=超时、126/127=二进制不可执行：这不是"配置坏"，别让调用方去改配置。
  [[ "$rc" -eq 124 ]] && _json_fail INTERNAL "配置校验超时（${timeout}s，内核无响应）" "$data" 1
  [[ "$rc" -eq 126 || "$rc" -eq 127 ]] && _json_fail INTERNAL "无法执行 $bin（rc=$rc）" "$data" 1
  _json_fail INVALID_CONFIG "配置校验失败（mihomo -t 退出码 $rc）：见 data.output_tail" "$data" 1
}

# ------------------------------------------------------------------ server firewall status
# 只读探测：不写防火墙规则，不修改系统状态。
# 探测 catSafety / ufw / nft / iptables / firewalld。
cmd_server_firewall_status() {
  local name=""
  while (( $# )); do
    case "$1" in
      --name) _need_value --name "$#" "${2:-}"; name="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（server firewall status 支持 --name <N>）" "null" 2 ;;
    esac
    shift
  done
  ROLE=server
  emit "$(python3 - "$name" <<'PY'
import json, os, shutil, subprocess, sys

name = sys.argv[1]

def has(cmd):
    return shutil.which(cmd) is not None

def run(args, timeout=5):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as e:
        return 127, str(e)

notes = []
cat_present = has("catSafety") or os.path.isfile("/opt/catSafety/api.sh")
ufw_present = has("ufw")
nft_present = has("nft")
iptables_present = has("iptables")
firewalld_present = has("firewall-cmd")

# active backend detection (read-only; same order as fw_detect_backend)
backend = "none"
if nft_present:
    rc, _ = run(["nft", "list", "table", "inet", "filter"])
    if rc == 0:
        backend = "nft"
if backend == "none" and ufw_present:
    rc, out = run(["ufw", "status"])
    if rc == 0 and "Status: active" in out:
        backend = "ufw"
if backend == "none" and firewalld_present:
    rc, out = run(["firewall-cmd", "--state"])
    if rc == 0 and "running" in out:
        backend = "firewalld"
if backend == "none" and iptables_present:
    backend = "iptables"

writable = False
reason = ""
if cat_present:
    effective = "catSafety"
    if os.geteuid() == 0:
        if has("catSafety"):
            writable = True
            reason = "catSafety detected; root can invoke catSafety"
        elif os.path.isfile("/opt/catSafety/api.sh"):
            writable = True
            reason = "catSafety api.sh detected; root present (source-mode API)"
        else:
            writable = False
            reason = "catSafety detected but no callable entrypoint"
    else:
        writable = False
        reason = "catSafety detected but not running as root"
    notes.append("catSafety present: preferred firewall manager (owner=mihomo)")
    if backend != "none":
        notes.append("underlying backend detected: " + backend)
    else:
        notes.append("no underlying nft/ufw/firewalld/iptables backend detected")
    backend = effective
else:
    notes.append("catSafety not detected; using built-in backend detection")
    if backend == "none":
        writable = False
        reason = "no supported firewall backend detected"
    else:
        if os.geteuid() == 0:
            writable = True
            reason = "backend detected and running as root"
        else:
            writable = False
            reason = "backend detected but not running as root"
        if backend == "nft":
            notes.append("nft inet filter table present")
        elif backend == "ufw":
            notes.append("ufw is active")
        elif backend == "firewalld":
            notes.append("firewalld is running")
        elif backend == "iptables":
            notes.append("iptables command present (rule writability not fully verified by read-only probe)")

data = {
    "backend": backend,
    "writable": writable,
    "reason": reason,
    "notes": notes,
    "detected": {
        "catSafety": cat_present,
        "ufw": ufw_present,
        "nft": nft_present,
        "iptables": iptables_present,
        "firewalld": firewalld_present,
    },
}
if name:
    data["name"] = name
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ server firewall plan
# 只读计划：不写防火墙规则，不修改系统状态，不调用 catSafety/iptables/nft/ufw/firewalld 写操作。
# 复用 status 同款后端探测语义（catSafety 优先；否则 nft/ufw/firewalld/iptables）。
cmd_server_firewall_plan() {
  local op="" port="" proto="both" name=""
  while (( $# )); do
    case "$1" in
      --op)    _need_value --op "$#" "${2:-}"; op="$2"; shift ;;
      --port)  _need_value --port "$#" "${2:-}"; port="$2"; shift ;;
      --proto) _need_value --proto "$#" "${2:-}"; proto="$2"; shift ;;
      --name)  _need_value --name "$#" "${2:-}"; name="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（server firewall plan 支持 --op allow|deny --port P [--proto tcp|udp|both] [--name N]）" "null" 2 ;;
    esac
    shift
  done
  [[ -n "$op" ]] || _json_fail INVALID_ARGUMENT "缺少 --op（allow|deny）" "null" 2
  [[ "$op" == "allow" || "$op" == "deny" ]] || _json_fail INVALID_ARGUMENT "--op 仅支持 allow|deny: $op" "null" 2
  [[ -n "$port" ]] || _json_fail INVALID_ARGUMENT "缺少 --port" "null" 2
  [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "--port 必须是数字: $port" "null" 2
  if (( port < 1 || port > 65535 )); then
    _json_fail INVALID_ARGUMENT "--port 超出范围 1-65535: $port" "null" 2
  fi
  case "$proto" in
    tcp|udp|both) ;;
    *) _json_fail INVALID_ARGUMENT "--proto 仅支持 tcp|udp|both: $proto" "null" 2 ;;
  esac
  ROLE=server
  emit "$(python3 - "$op" "$port" "$proto" "$name" <<'PY'
import json, os, shutil, subprocess, sys, re

op, port_s, proto, name = sys.argv[1:5]
port = int(port_s)

def has(cmd):
    return shutil.which(cmd) is not None

def run(args, timeout=5):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as e:
        return 127, str(e)

notes = []
risks = []
planned = []

cat_present = has("catSafety") or os.path.isfile("/opt/catSafety/api.sh")
ufw_present = has("ufw")
nft_present = has("nft")
iptables_present = has("iptables")
firewalld_present = has("firewall-cmd")

# backend detection (read-only; same semantics as fw_detect_backend / status)
backend = "none"
if nft_present:
    rc, _ = run(["nft", "list", "table", "inet", "filter"])
    if rc == 0:
        backend = "nft"
if backend == "none" and ufw_present:
    rc, out = run(["ufw", "status"])
    if rc == 0 and "Status: active" in out:
        backend = "ufw"
if backend == "none" and firewalld_present:
    rc, out = run(["firewall-cmd", "--state"])
    if rc == 0 and "running" in out:
        backend = "firewalld"
if backend == "none" and iptables_present:
    backend = "iptables"

writable = False
reason = ""
if cat_present:
    effective = "catSafety"
    if os.geteuid() == 0:
        if has("catSafety"):
            writable = True
            reason = "catSafety detected; root can invoke catSafety"
        elif os.path.isfile("/opt/catSafety/api.sh"):
            writable = True
            reason = "catSafety api.sh detected; root present (source-mode API)"
        else:
            reason = "catSafety detected but no callable entrypoint"
    else:
        reason = "catSafety detected but not running as root"
    notes.append("catSafety present: preferred firewall manager (owner=mihomo)")
    if backend != "none":
        notes.append("underlying backend detected: " + backend)
    else:
        notes.append("no underlying nft/ufw/firewalld/iptables backend detected")
    backend = effective
else:
    notes.append("catSafety not detected; using built-in backend detection")
    if backend == "none":
        reason = "no supported firewall backend detected"
    else:
        if os.geteuid() == 0:
            writable = True
            reason = "backend detected and running as root"
        else:
            reason = "backend detected but not running as root"
        if backend == "nft":
            notes.append("nft inet filter table present")
        elif backend == "ufw":
            notes.append("ufw is active")
        elif backend == "firewalld":
            notes.append("firewalld is running")
        elif backend == "iptables":
            notes.append("iptables command present (rule writability not fully verified by read-only probe)")

# risk checks (read-only)
NEVER_TOUCH = {22, 2222, 8022, 80, 443, 8443, 3306, 5432, 6379, 27017}
if port in NEVER_TOUCH:
    risks.append("port %d is in fw.sh NEVER_TOUCH list; fw.sh would skip close/open-side safety gates may apply" % port)

# ssh detection (read-only; mirrors fw.sh semantics)
ssh_hit = False
if has("ss"):
    rc, out = run(["ss", "-Hltnp"])
    for line in out.splitlines():
        if re.search(r'[:.]%d\s' % port, line) and "sshd" in line:
            ssh_hit = True
            break
if not ssh_hit and os.path.isfile("/etc/ssh/sshd_config"):
    try:
        for line in open("/etc/ssh/sshd_config", encoding="utf-8", errors="replace"):
            if re.match(r'^\s*Port\s+%d(\s|$)' % port, line, re.I):
                ssh_hit = True
                break
    except Exception:
        pass
if ssh_hit:
    risks.append("port %d appears to be used by sshd; fw.sh would refuse to close it (anti-lockout)" % port)

protos = ["tcp", "udp"] if proto == "both" else [proto]

# fw.sh open/close currently operate on tcp+udp (catSafety loop / iptables loop),
# so a single-proto request is a semantic mismatch with real fw.sh behavior.
if proto != "both":
    risks.append("requested proto=%s but fw.sh open/close currently apply tcp+udp; plan shows requested proto actions while noting this mismatch" % proto)

deny_blocked_by_guard = False
deny_guard_reasons = []
if op == "deny":
    if ssh_hit:
        deny_blocked_by_guard = True
        deny_guard_reasons.append("sshd safety guard")
    if port in NEVER_TOUCH:
        deny_blocked_by_guard = True
        deny_guard_reasons.append("NEVER_TOUCH safety guard")
    # fw.sh also skips unregistered ports; plan cannot verify registration (read-only, no port-list path in kctl context)
    risks.append("deny: fw.sh only closes ports present in panel registration list; unregistered ports are skipped (no registration check performed by this read-only plan)")

if cat_present:
    # mirrors fw.sh _fw_catsafety_port: loops tcp/udp, owner=mihomo, --family both
    if op == "deny" and deny_blocked_by_guard:
        planned.append({
            "action": "blocked_by_fw_guard",
            "guards": deny_guard_reasons,
            "note": "fw.sh would refuse to close this port before calling catSafety (plan only; no write)",
        })
    else:
        for p in protos:
            if op == "allow":
                planned.append({
                    "action": "catSafety.port.open",
                    "argv": ["catSafety", "port", "open", "mihomo", "%d/%s" % (port, p), "--family", "both"],
                    "note": "delegate to catSafety; fallback without --family if unsupported (fw.sh behavior)",
                })
            else:
                planned.append({
                    "action": "catSafety.port.close",
                    "argv": ["catSafety", "port", "close", "mihomo", "%d/%s" % (port, p), "--family", "both"],
                    "note": "delegate to catSafety; fallback without --family if unsupported (fw.sh behavior)",
                })
        if op == "allow":
            planned.append({"action": "fw_register_port", "target": str(port), "note": "fw.sh would register port in panel port list before/around open (plan only; no write)"})
        else:
            planned.append({"action": "fw_unregister_port", "target": str(port), "note": "fw.sh would unregister/mark-closed after successful close (plan only; no write)"})
    if op == "deny" and ssh_hit:
        risks.append("deny would be blocked by sshd safety guard in fw.sh")
    if op == "deny" and port in NEVER_TOUCH:
        risks.append("deny would be blocked by NEVER_TOUCH safety guard in fw.sh")
else:
    # builtin path: fw.sh open/close uses iptables for actual writes
    if backend == "none":
        risks.append("no supported firewall backend detected; fw.sh would skip/fail to apply rules")
    if backend in ("nft", "ufw", "firewalld"):
        notes.append("detected backend is %s, but fw.sh builtin write path is iptables-based; plan shows iptables actions fw.sh would attempt" % backend)
        risks.append("backend mismatch: detection reports %s but fw.sh non-catSafety path writes iptables rules" % backend)
    if op == "allow":
        planned.append({"action": "fw_register_port", "target": str(port), "note": "fw.sh would register port in panel port list before iptables write (plan only; no write)"})
        for p in protos:
            planned.append({
                "action": "iptables.insert_accept",
                "proto": p,
                "port": port,
                "note": "fw.sh checks existing rule (-C) then inserts (-I INPUT -p %s --dport %d ... -j ACCEPT) with MIHOMO-Panel comment when available" % (p, port),
            })
    else:
        if deny_blocked_by_guard:
            planned.append({
                "action": "blocked_by_fw_guard",
                "guards": deny_guard_reasons,
                "note": "fw.sh would refuse to close this port before iptables changes (plan only; no write)",
            })
        else:
            for p in protos:
                planned.append({
                    "action": "iptables.delete_matching_rules",
                    "proto": p,
                    "port": port,
                    "note": "fw.sh deletes all matching INPUT rules for this proto/port (-S/-D loop), not only commented ones",
                })
            planned.append({"action": "fw_unregister_port", "target": str(port), "note": "fw.sh would unregister/mark-closed after close attempt (plan only; no write)"})
        if ssh_hit:
            risks.append("deny would be blocked by sshd safety guard in fw.sh")
        if port in NEVER_TOUCH:
            risks.append("deny would be blocked by NEVER_TOUCH safety guard in fw.sh")

data = {
    "op": op,
    "port": port,
    "proto": proto,
    "backend": backend,
    "writable": writable,
    "reason": reason,
    "planned_actions": planned,
    "risks": risks,
    "notes": notes,
    "detected": {
        "catSafety": cat_present,
        "ufw": ufw_present,
        "nft": nft_present,
        "iptables": iptables_present,
        "firewalld": firewalld_present,
    },
    "read_only": True,
}
if name:
    data["name"] = name
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ server node export
# 契约：server node export [--name <片段名|listener 名>] --json
#   {"ok":true,"code":"OK","message":"exported",
#    "data":{"kernel":"mihomo","secrets_included":false,
#            "nodes":[{"name","protocol","port","config"}]}}
#
# 三条硬约束（是实现在保证，不是口号）：
#   1) **只读**：不写 config.d、不碰 config.yaml、不重载服务；
#   2) **片段是唯一真源**：config.d/*.yaml 按文件名排序（与 merge.py 同口径），
#      config.yaml 只贡献"片段里没有的手工 listener"，同名以片段为准 —— 否则
#      合并后的 config.yaml 会让每个节点被数两遍；
#   3) **凭据绝不出圈**：只构造 name/protocol/port/config 四个键，输出前还有
#      两道守卫 —— ① 字段白名单（多一个键就失败）；② 把片段/主配置里所有疑似
#      凭据（uuid/password/psk/private-key/short-id/auth/users…）的值收集起来，
#      任一出现在待输出 JSON 里就整体拒绝（fail closed）。白名单之外的意外
#      泄露也会被拦住，而不是靠"记得别加字段"。
cmd_server_node_export() {
  local name=""
  while (( $# )); do
    case "$1" in
      --name) _need_value --name "$#" "${2:-}"; name="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（export 支持 --name）" "null" 2 ;;
    esac
    shift
  done
  if [[ -n "$name" && "$name" == */* ]]; then
    _json_fail INVALID_ARGUMENT "--name 不接受路径: $name" "null" 2
  fi
  if [[ -n "$name" && "$name" == .* ]]; then
    _json_fail INVALID_ARGUMENT "--name 不接受隐藏文件: $name" "null" 2
  fi
  ROLE=server
  # 与 capabilities 的 e_ok 同一判据：config.d（真安装标记）。
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3

  local errf; errf="$(mktemp 2>/dev/null)" || errf="/tmp/.kctl-export.$$"
  local out rc
  out="$(python3 - "$CONFIGD_DIR" "$SRV_CONF_DIR/config.yaml" "$name" 2>"$errf" <<'PY'
import glob, json, os, re, sys

cdir, mainf, want = sys.argv[1:4]

try:
    import yaml
except Exception:
    sys.stderr.write("需要 PyYAML（python3 -c 'import yaml' 失败）\n")
    raise SystemExit(4)

# 疑似凭据的键：命中即把整棵子树的标量都当密钥（uuid 在 users[].uuid 这种嵌套里）。
SECRET_KEY = re.compile(
    r'(uuid|passw|pwd|psk|private|priv[-_]?key|secret|token|auth|users?|'
    r'short[-_]?id|obfs|sid|cert|key)', re.I)


def load_docs(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return list(yaml.safe_load_all(fh))
    except Exception as e:
        # 片段本身坏了不是本命令的职责（config validate 会用内核原文报），只跳过。
        sys.stderr.write("skip %s: %s\n" % (path, e))
        return []


def listeners_of(docs):
    out = []
    for d in docs:
        if not isinstance(d, dict):
            continue
        ls = d.get("listeners")
        if isinstance(ls, list):
            for ln in ls:
                if isinstance(ln, dict):
                    out.append(ln)
    return out


def norm_port(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        s = v.strip()
        if s.isdigit():
            return int(s)
        return s or None          # 端口区间 "25002-25004" 原样保留
    if isinstance(v, list):
        return [norm_port(x) for x in v]
    return str(v)


def scavenge(obj, acc):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(k, str) and SECRET_KEY.search(k):
                collect(v, acc)
            else:
                scavenge(v, acc)
    elif isinstance(obj, list):
        for v in obj:
            scavenge(v, acc)


def collect(v, acc):
    if isinstance(v, dict):
        for vv in v.values():
            collect(vv, acc)
    elif isinstance(v, list):
        for vv in v:
            collect(vv, acc)
    elif isinstance(v, str):
        s = v.strip()
        if len(s) >= 8:            # 太短的值（true/v4/端口）没有区分度
            acc.add(s)


frag_paths = sorted(glob.glob(os.path.join(cdir, "*.yaml"))
                    + glob.glob(os.path.join(cdir, "*.yml")))
frags = []        # [(path, listeners)]
secrets = set()
for p in frag_paths:
    if os.path.basename(p).startswith("."):
        continue
    docs = load_docs(p)
    if not docs:
        continue
    frags.append((p, listeners_of(docs)))
    scavenge(docs, secrets)

main_docs = load_docs(mainf) if os.path.isfile(mainf) else []
if main_docs:
    scavenge(main_docs, secrets)
main_listeners = listeners_of(main_docs)


def node_of(path, ln):
    nm = ln.get("name")
    proto = ln.get("type")
    return {"name": None if nm is None else str(nm),
            "protocol": None if proto is None else str(proto),
            "port": norm_port(ln.get("port")),
            "config": os.path.abspath(path)}


# 选择：--name 依次按「片段文件名 / 片段 stem / listener 名」匹配。
if want:
    hit = [(p, lns) for p, lns in frags
           if want in (os.path.basename(p), os.path.splitext(os.path.basename(p))[0])]
    if hit:
        picked = [(p, ln) for p, lns in hit for ln in lns]   # 该片段里**全部** listener
    else:
        allrec = ([(p, ln) for p, lns in frags for ln in lns]
                  + [(mainf, ln) for ln in main_listeners])
        picked = [(p, ln) for p, ln in allrec if str(ln.get("name")) == want]
        if not picked:
            sys.stderr.write("找不到片段或 listener: %r（%s）\n" % (want, cdir))
            raise SystemExit(2)
else:
    # 全量：片段优先（config.d 排序），config.yaml 只补片段里没有的 listener。
    picked, seen = [], set()
    for p, lns in frags:
        for ln in lns:
            nm = ln.get("name")
            if nm is None or str(nm) in seen:
                continue
            seen.add(str(nm))
            picked.append((p, ln))
    for ln in main_listeners:
        nm = ln.get("name")
        if nm is None or str(nm) in seen:
            continue
        seen.add(str(nm))
        picked.append((mainf, ln))

nodes = [node_of(p, ln) for p, ln in picked if ln.get("name") is not None]

# 守卫 1：字段白名单（多/少一个键就失败，不靠"记得别加"）
ALLOW = {"name", "protocol", "port", "config"}
for n in nodes:
    if set(n) != ALLOW:
        sys.stderr.write("字段白名单校验失败: %r\n" % sorted(set(n)))
        raise SystemExit(3)

payload = json.dumps({"kernel": "mihomo", "secrets_included": False,
                      "nodes": nodes}, ensure_ascii=False)

# 守卫 2：密钥值扫描（fail closed：命中就不输出任何节点）
leaked = [s for s in secrets if s in payload]
if leaked:
    sys.stderr.write("密钥守卫: 输出里出现 %d 个疑似凭据值，已整体拒绝\n" % len(leaked))
    raise SystemExit(3)

sys.stdout.write(payload + "\n")
PY
)"; rc=$?
  local err; err="$(cat "$errf" 2>/dev/null)"; rm -f "$errf"

  case "$rc" in
    0) emit "$out" "exported" ;;
    2) _json_fail NOT_FOUND "找不到片段或 listener: ${name:-（config.d 为空）}（$CONFIGD_DIR）" "null" 4 ;;
    3) _json_fail INTERNAL "导出被密钥/字段守卫拦下，已拒绝输出（内核侧 bug，不是调用方问题）：$(printf '%s' "$err" | tail -2 | tr '\n' ' ')" "null" 1 ;;
    4) _json_fail UNSUPPORTED "缺少 PyYAML（python3 -c 'import yaml' 失败），无法解析片段" "null" 3 ;;
    *) _json_fail INTERNAL "导出失败（rc=$rc）：$(printf '%s' "$err" | tail -3 | tr '\n' ' ')" "null" 1 ;;
  esac
}

# ------------------------------------------------------------------ service
# ------------------------------------------------- server node set-endpoint
# `kctl.sh server node set-endpoint --name <片段名|listener 名> --server <域名>
#                                  [--sni <域名>] [--port <1024-65535|443>] --json`
#
# 调用方是 Argo（handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md §3）：它把节点的
# 对外地址改到自己的隧道域名上，但**不碰内核配置** —— 本命令改的是"客户端看到的东西"：
#   ① 客户端产物 out/<mproto>_client-<idx>.yaml、out/<mproto>_<proto>_client-<idx>.yaml、
#      out/<tag>.yaml、out/cdn/<tag>.cdn.yaml
#   ② 分享链接   out/<mproto>_share-<idx>.txt、out/<mproto>_<proto>_share-<idx>.txt
#
# ★ 绝不写 conf/config.d/<tag>.yaml：那里是 listener、监听端口、证书、私钥与
#   REALITY 目标。改它 = 把正在跑的入站改坏。自测用 sha256 前后比对钉住这一条。
# ★ 每个被改的文件先落 <file>.bak-<ts>；写后**读回校验**（再跑一次改写必须 no-op
#   且能读出目标值），校验不过按备份整体还原并回 INTERNAL。
# ★ 幂等：新值与产物里的旧值一致 → 一个字节都不写，changed=false。
#
# 退出码：0 OK / 2 参数 / 3 不支持（UDP-QUIC、REALITY、无客户端产物）/
#         4 节点不存在（data.available 列出可用节点名）/ 1 内部
cmd_server_node_set_endpoint() {
  ROLE=server          # 参数错误也要在 meta.role 里说清这是服务端命令
  local name="" server="" sni="" port=""
  while (( $# )); do
    case "$1" in
      --name|--tag) _need_value --name   "$#" "${2:-}"; name="$2";   shift ;;
      --server)     _need_value --server "$#" "${2:-}"; server="$2"; shift ;;
      --sni)        _need_value --sni    "$#" "${2:-}"; sni="$2";    shift ;;
      --port)       _need_value --port   "$#" "${2:-}"; port="$2";   shift ;;
      --json)       shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（set-endpoint 支持 --name/--server/--sni/--port）" "null" 2 ;;
    esac
    shift
  done
  [[ -n "$name" ]] || _json_fail INVALID_ARGUMENT "必须给 --name" "null" 2
  case "$name" in
    */*|.*) _json_fail INVALID_ARGUMENT "--name 不接受路径或隐藏文件: $name" "null" 2 ;;
  esac
  [[ -n "$server" ]] || _json_fail INVALID_ARGUMENT "必须给 --server" "null" 2
  _kctl_domain_ok "$server" || _json_fail INVALID_ARGUMENT \
    "--server 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $server" "null" 2
  server="$(printf '%s' "$server" | tr 'A-Z' 'a-z')"
  if [[ -n "$sni" ]]; then
    _kctl_domain_ok "$sni" || _json_fail INVALID_ARGUMENT \
      "--sni 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $sni" "null" 2
    sni="$(printf '%s' "$sni" | tr 'A-Z' 'a-z')"
  else
    sni="$server"      # 走 CDN 时 SNI 就是隧道域名；Argo 两个都传，缺省按 server 走
  fi
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "--port 必须是数字: $port" "null" 2
    port=$(( 10#$port ))
    # 端口范围 1024-65535；**443 是唯一例外** —— Argo 契约里的默认值就是
    # --port 443（ARGO-KERNEL-ATTACH.md §3），过 CDN 的客户端只连 HTTPS。
    if [[ "$port" -ne 443 ]] && (( port < 1024 || port > 65535 )); then
      _json_fail INVALID_ARGUMENT "--port 范围 1024-65535（CDN 例外 443）: $port" "null" 2
    fi
  fi
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3

  local st="" msg="" data=""
  # 引擎放在 heredoc 里：kctl.sh 是**单文件适配层**，不引入新的分发文件
  # （src/lib 由 install.sh 按 manifest 铺，新增文件漏同步就是"装好的机器上没有"）。
  IFS=$'\t' read -r st msg data < <(python3 - "$ROOT" "$CONFIGD_DIR" "$ROOT/out" "$ROOT/out" \
      "$name" "$server" "$sni" "${port:-0}" <<'PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""内核侧 set-endpoint 引擎（内嵌在 kctl.sh 的 heredoc 里执行）。

契约（Argo 调用方，见 handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md）：

    kctl.sh server node set-endpoint --name <节点> --server <域名> \
             [--sni <域名>] [--port 443] --json

本引擎只做**客户端可见地址**的一处变更：
  · 分享链接 out/*_share-*.txt / out/sb_share-*.txt 等；
  · 客户端配置产物 out/*_client* / out/<tag>.yaml / out/sb_client-*.json 等；
  · 节点元数据里的 host/sni/port（如 xray 的 out/share/<tag>.json）。
**绝不写服务端片段**：listener / 监听端口 / 证书 / 私钥 / reality 目标一个字都不碰。

安全与可验证性（不是口号，是下面代码在做的事）：
  1. 每个被改的文件先落 <file>.bak-<ts>；
  2. 写前先"演练"一遍（解析不了就一个字节都不写）；
  3. 写后**读回校验**：再跑一次同样的改写必须是 no-op，且能读出目标 server/port/sni；
  4. 校验失败按备份整体还原并回 INTERNAL —— 绝不让调用方以为改成功了。
  5. 幂等：新值与产物里的旧值一致 → 不写任何文件，changed=false。
"""

import base64
import binascii
import glob
import json
import os
import re
import shutil
import sys
import time

KERNEL = "mihomo"
ROOT, CONF, OUT, SHARE = sys.argv[1:5]
NAME, SERVER, SNI = sys.argv[5:8]
WANT_PORT = int(sys.argv[8] or 0)
TS = time.strftime("%Y%m%d-%H%M%S")

PORT = WANT_PORT              # 0 = 沿用产物里的旧端口（读不到才退 443）
OLD = {"host": None, "port": None, "sni": None}
FOLLOW = set()                # "跟随端点"的 Host 头白名单：旧 server / 旧 sni / 新 server
NOTES = []                    # 明确没动的东西（如上下行分离的下行腿）

# ================================================================== mihomo 适配层
def _frags():
    out = []
    for pat in ("*.yaml", "*.yml"):
        out.extend(glob.glob(os.path.join(CONF, pat)))
    out = [p for p in out if not os.path.basename(p).startswith(("00-", "."))]
    return sorted(out)


def list_nodes():
    return [os.path.splitext(os.path.basename(p))[0] for p in _frags()]


def _listener_name(text):
    """片段里第一个 listener 的 name（= 节点 tag，可能带旗帜 emoji）。"""
    for line in text.splitlines():
        m = re.match(r"^\s*-\s*name:\s*(.+?)\s*$", line)
        if m:
            return _unquote(m.group(1))[0]
    return None


def _listener_type(text):
    for line in text.splitlines():
        m = re.match(r"^\s*type:\s*(\S+)\s*$", line)
        if m:
            return _unquote(m.group(1))[0].lower()
    return ""


def fragment_path(name):
    for ext in (".yaml", ".yml"):
        p = os.path.join(CONF, name + ext)
        if os.path.isfile(p):
            return p
    # 也接受 listener 名（= 节点 tag）：片段文件名才是节点名，listener 名是别名
    for p in _frags():
        try:
            if _listener_name(read(p)) == name:
                return p
        except OSError:
            continue
    return None


def fragment_info(path, name):
    cfg = os.path.abspath(path)
    try:
        text = read(path)
    except OSError as e:
        done("internal", "节点片段读不出来: %s" % e,
             {"kernel": KERNEL, "node": name, "config": cfg})
    proto = _listener_type(text)
    data = {"protocol": proto, "config": cfg}
    if proto in ("tuic", "hysteria", "hysteria2", "wireguard"):
        data["reason"] = "UDP/QUIC 不能走 CDN（Argo 层已拒 hysteria2）"
        done("unsupported", "节点 %s 是 %s（UDP/QUIC），不能走 CDN —— 本命令不处理"
             % (name, proto), data)
    if "reality-config" in text or "reality-opts" in text:
        data["reason"] = "REALITY 的 sni 是伪装站握手目标，改成 CDN 域名会让连接必坏"
        done("unsupported", "节点 %s 是 REALITY：那里的 sni 是握手目标，不能改成 CDN 域名" % name,
             data)
    return data


def artifacts(name):
    """节点 → [(kind, path, tag)]。片段在 conf/config.d/，产物在 out/。"""
    found = []
    seen = set()

    def add(kind, path, tag=None):
        p = os.path.abspath(path)
        if p in seen or not os.path.isfile(p):
            return
        seen.add(p)
        found.append((kind, p, tag))

    frag = fragment_path(name)
    stem = os.path.splitext(os.path.basename(frag))[0] if frag else name
    mproto, idx = (stem.rsplit("-", 1) if "-" in stem else (stem, ""))
    if mproto and idx:
        # 单协议菜单:  out/<mproto>_client-01.yaml / out/<mproto>_share-01.txt
        # 批量 all.sh: out/<mproto>_<proto>_client-01.yaml / _share-01.txt
        add("client_yaml", os.path.join(OUT, "%s_client-%s.yaml" % (mproto, idx)))
        add("link", os.path.join(OUT, "%s_share-%s.txt" % (mproto, idx)))
        for p in sorted(glob.glob(os.path.join(OUT, "%s_*_client-%s.yaml" % (mproto, idx)))):
            add("client_yaml", p)
        for p in sorted(glob.glob(os.path.join(OUT, "%s_*_share-%s.txt" % (mproto, idx)))):
            add("link", p)
    # 预置/部署路径可能直接按 tag 命名
    add("client_yaml", os.path.join(OUT, stem + ".yaml"))
    # CDN 导出版: out/cdn/<tag>.cdn.yaml（tag 带旗帜，只能按 listener 名精确匹配）
    try:
        lname = _listener_name(read(frag)) if frag else None
    except OSError:
        lname = None
    if lname:
        add("client_yaml", os.path.join(OUT, "cdn", lname + ".cdn.yaml"))
        # CDN 导出版的 tag 可能去掉了旗帜前缀，用"互相包含"匹配（长度兜底防误伤）
        for p in sorted(glob.glob(os.path.join(OUT, "cdn", "*.cdn.yaml"))):
            stem2 = os.path.basename(p)[:-len(".cdn.yaml")]
            if len(stem2) >= 4 and (stem2 in lname or lname in stem2):
                add("client_yaml", p)
    return found


# ================================================================== 通用工具
def done(status, message, data):
    """一行 TAB 分隔结果，交给 kctl.sh 翻译成 schema 1 信封与退出码。"""
    msg = re.sub(r"[\t\r\n]+", " ", str(message or ""))[:400]
    sys.stdout.write("\t".join([status, msg, json.dumps(data, ensure_ascii=False)]) + "\n")
    raise SystemExit(0)


def read(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
        return fh.read()


def port_val(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    s = str(v).strip()
    return int(s) if s.isdigit() else None


def indent_of(text, default=2):
    for line in text.splitlines():
        m = re.match(r"^(\s+)\S", line)
        if m:
            return len(m.group(1))
    return default


def b64_decode_tolerant(s):
    s = re.sub(r"\s+", "", s or "")
    s = s.replace("-", "+").replace("_", "/")
    s += "=" * (-len(s) % 4)
    try:
        return base64.b64decode(s)
    except (binascii.Error, ValueError):
        return b""


# ------------------------------------------------------------------ 地址/链接解析
def split_hostport(hp):
    """host:port → (host, port|None)；IPv6 带方括号与裸 IPv6 都认。"""
    hp = hp or ""
    if hp.startswith("["):
        j = hp.find("]")
        if j < 0:
            return hp, None
        h, rest = hp[1:j], hp[j + 1:]
        p = rest[1:] if rest.startswith(":") and rest[1:].isdigit() else ""
        return h, (int(p) if p else None)
    if hp.count(":") > 1:                      # 裸 IPv6（无端口）
        return hp, None
    h, sep, p = hp.rpartition(":")
    if sep and p.isdigit():
        return h, int(p)
    return hp, None


SCHEME_RE = re.compile(r"^([A-Za-z][A-Za-z0-9+.\-]*)://(.*)$", re.S)


def parse_link(line):
    s = (line or "").strip()
    m = SCHEME_RE.match(s)
    if not m:
        return None
    scheme, rest = m.group(1), m.group(2)
    body = rest.split("#", 1)[0]
    frag = rest[len(body):]
    if scheme.lower() == "vmess":
        try:
            obj = json.loads(b64_decode_tolerant(body))
        except (ValueError, UnicodeDecodeError):
            return None
        if not isinstance(obj, dict):
            return None
        return {"kind": "vmess", "scheme": scheme, "obj": obj, "frag": frag}
    base, qsep, query = body.partition("?")
    at = base.rfind("@")
    if at < 0:
        return None
    return {"kind": "uri", "scheme": scheme, "userinfo": base[:at + 1],
            "hostport": base[at + 1:], "query": query, "qsep": qsep, "frag": frag}


def link_parts(line):
    """→ (host, port, sni)，供旧值嗅探与读回校验。"""
    info = parse_link(line)
    if not info:
        return None, None, None
    if info["kind"] == "vmess":
        obj = info["obj"]
        return (obj.get("add") or None, port_val(obj.get("port")),
                obj.get("sni") or None)
    host, port = split_hostport(info["hostport"])
    sni = None
    for part in (info["query"] or "").split("&"):
        k, _, v = part.partition("=")
        if k.lower() in ("sni", "peer", "servername", "server_name") and v:
            sni = v
            break
    return host or None, port, sni


# ------------------------------------------------------------------ 读旧端点
Y_SERVER = re.compile(r"^(\s*)(server):\s*(\S+)\s*$")
Y_PORT = re.compile(r"^(\s*)port:\s*(\d+)\s*$")
Y_SNI = re.compile(r"^(\s*)(servername|sni):\s*(\S*)\s*$")
Y_HOST = re.compile(r"^(\s*)([Hh]ost):\s*(\S+)\s*$")


def _unquote(v):
    v = (v or "").strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1], v[0]
    return v, ""


def sniff_share_meta(text):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, None, None
    host = doc.get("host") if isinstance(doc.get("host"), str) else None
    return host or None, port_val(doc.get("port")), (doc.get("sni") or None)


def sniff_client_json(text, tag=None):
    doc = json.loads(text)
    host = port = sni = None
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if host is None and isinstance(v.get("address"), str):
                        host = v["address"]
                    if port is None:
                        port = port_val(v.get("port"))
        if host is None and isinstance(ob.get("server"), str):
            host = ob["server"]
        if port is None and "server_port" in ob:
            port = port_val(ob.get("server_port"))
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if sni is None and isinstance(tl, dict) and isinstance(tl.get("serverName"), str):
                sni = tl["serverName"]
        tl2 = ob.get("tls")
        if isinstance(tl2, dict):
            if sni is None and isinstance(tl2.get("server_name"), str):
                sni = tl2["server_name"]
        tr = ob.get("transport")
        if sni is None and isinstance(tr, dict) and isinstance(tr.get("headers"), dict):
            hd = tr["headers"]
            for hk in hd:
                if str(hk).lower() == "host" and isinstance(hd[hk], str):
                    sni = hd[hk]
    return host, port, sni


def sniff_client_yaml(text, tag=None):
    host = port = sni = None
    inblk = tag is None
    base_indent = None
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    for line in text.splitlines():
        raw = line.rstrip("\r\n")
        if tag is not None:
            m = name_re.match(raw) or plain_name_re.match(raw)
            if m:
                base_indent = len(m.group(1))
                inblk = tag in m.group(2)
                continue
            if not inblk:
                continue
            if raw.strip():
                lead = len(raw) - len(raw.lstrip())
                if base_indent is not None and lead <= base_indent \
                        and not raw.lstrip().startswith("-"):
                    inblk = False
                    continue
        m = Y_SERVER.match(raw)
        if m and host is None:
            host = _unquote(m.group(3))[0] or None
            continue
        m = Y_PORT.match(raw)
        if m and port is None:
            port = int(m.group(2))
            continue
        m = Y_SNI.match(raw)
        if m and sni is None:
            sni = _unquote(m.group(3))[0] or None
            continue
    return host, port, sni


def sniff_link(text, tag=None):
    for line in text.splitlines():
        if tag is not None and tag not in line:
            continue
        h, p, s = link_parts(line)
        if h:
            return h, p, s
    return None, None, None


def sniff(kind, text, tag=None):
    try:
        if kind == "share_meta":
            return sniff_share_meta(text)
        if kind in ("client_json", "agg_json"):
            return sniff_client_json(text, tag)
        if kind in ("client_yaml", "agg_yaml"):
            return sniff_client_yaml(text, tag)
        if kind in ("link", "agg_link"):
            return sniff_link(text, tag)
    except Exception:                       # noqa: BLE001  产物坏 → 当作嗅不到
        return None, None, None
    return None, None, None


# ------------------------------------------------------------------ 改写：链接
def _hostport_str(host, port, had_port):
    h = "[%s]" % host if ":" in host else host
    if port is None:
        return h
    if not had_port and port == 443:
        return h                           # 原本没写端口且默认 443 → 不硬加
    return "%s:%d" % (h, port)


def patch_link(text, follow, tag=None):
    out = []
    ch = False
    for line in text.splitlines(keepends=True):
        if tag is not None and tag not in line:
            out.append(line)
            continue
        nl = "\n" if line.endswith("\n") else ""
        info = parse_link(line)
        if not info:
            out.append(line)
            continue
        if info["kind"] == "vmess":
            obj = info["obj"]
            if obj.get("add") != SERVER:
                obj["add"] = SERVER
                ch = True
            if "port" in obj and port_val(obj.get("port")) != PORT:
                obj["port"] = PORT if isinstance(obj.get("port"), int) else str(PORT)
                ch = True
            if isinstance(obj.get("sni"), str) and obj.get("sni") and obj["sni"] != SNI:
                obj["sni"] = SNI
                ch = True
            if isinstance(obj.get("host"), str) and obj["host"] in follow \
                    and obj["host"] != SERVER:
                obj["host"] = SERVER
                ch = True
            enc = base64.b64encode(
                json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            ).decode("ascii")
            out.append("vmess://" + enc + info["frag"] + nl)
            continue
        host, port = split_hostport(info["hostport"])
        hp_new = _hostport_str(SERVER, PORT, port is not None)
        parts = []
        for part in (info["query"] or "").split("&"):
            k, sep, v = part.partition("=")
            kl = k.lower()
            if kl in ("sni", "peer", "servername", "server_name"):
                if v != SNI:
                    v = SNI
            elif kl == "host":
                if v in follow and v != SERVER:
                    v = SERVER
            parts.append(k + sep + v)
        query_new = "&".join(parts)
        qstr = ("?" + query_new) if info["qsep"] else ""
        newline = "%s://%s%s%s%s%s" % (info["scheme"], info["userinfo"], hp_new,
                                       qstr, info["frag"], nl)
        if newline != line:
            ch = True
        out.append(newline)
    return "".join(out), ch


# ------------------------------------------------------------------ 改写：JSON
def patch_share_meta(text, follow, tag=None):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, False
    ch = False
    if doc.get("host") != SERVER:
        doc["host"] = SERVER
        ch = True
    if port_val(doc.get("port")) != PORT:
        doc["port"] = PORT
        ch = True
    if doc.get("sni") != SNI:
        doc["sni"] = SNI
        ch = True
    # host_header 只在"跟着旧端点走"时改；故意写成别的域名的 Host 头不动。
    v = doc.get("host_header")
    if isinstance(v, str) and v in follow and v != SERVER:
        doc["host_header"] = SERVER
        ch = True
    for k in ("dl_sni", "dl_port", "dl_address", "dl_host"):
        if k in doc:
            NOTES.append("%s 字段（上下行分离的下行腿）按设计保持不变" % k)
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text, 2)) + "\n", ch


def patch_client_json_xray(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if v.get("address") != SERVER:
                        v["address"] = SERVER
                        ch = True
                    if "port" in v and port_val(v.get("port")) != PORT:
                        v["port"] = PORT
                        ch = True
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if isinstance(tl, dict) and "serverName" in tl and tl.get("serverName") != SNI:
                tl["serverName"] = SNI
                ch = True
            for nkey in ("wsSettings", "httpSettings", "xhttpSettings", "h2Settings"):
                blk = ss.get(nkey)
                if not isinstance(blk, dict):
                    continue
                if isinstance(blk.get("host"), str) and blk["host"] in follow \
                        and blk["host"] != SERVER:
                    blk["host"] = SERVER
                    ch = True
                hd = blk.get("headers")
                if isinstance(hd, dict):
                    for hk in list(hd):
                        if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                                and hd[hk] in follow and hd[hk] != SERVER:
                            hd[hk] = SERVER
                            ch = True
    # realitySettings 一个字都不碰：那里的 serverName 是伪装站握手目标。
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


def patch_client_json_sb(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    for ob in obs or []:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        if isinstance(ob.get("server"), str) and ob["server"] != SERVER:
            ob["server"] = SERVER
            ch = True
        if "server_port" in ob and port_val(ob.get("server_port")) != PORT:
            ob["server_port"] = PORT
            ch = True
        tls = ob.get("tls")
        if isinstance(tls, dict):
            if isinstance(tls.get("server_name"), str) and tls["server_name"] != SNI:
                tls["server_name"] = SNI
                ch = True
            # reality 已在节点层拒掉；这里再兜一层，绝不动 handshake。
        tr = ob.get("transport")
        if isinstance(tr, dict):
            hd = tr.get("headers")
            if isinstance(hd, dict):
                for hk in list(hd):
                    if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                            and hd[hk] in follow and hd[hk] != SERVER:
                        hd[hk] = SERVER
                        ch = True
            if isinstance(tr.get("host"), str) and tr["host"] in follow \
                    and tr["host"] != SERVER:
                tr["host"] = SERVER
                ch = True
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


# ------------------------------------------------------------------ 改写：YAML
def _patch_yaml_lines(lines, follow, i0=None):
    ch = False
    for i, line in enumerate(lines):
        if i0 is not None and i < i0:
            continue
        raw = line.rstrip("\r\n")
        m = Y_SERVER.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
            continue
        m = Y_PORT.match(raw)
        if m:
            if int(m.group(2)) != PORT:
                lines[i] = "%sport: %d\n" % (m.group(1), PORT)
                ch = True
            continue
        m = Y_SNI.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SNI:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SNI, q)
                ch = True
            continue
        m = Y_HOST.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val in follow and val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
    return ch


def patch_client_yaml(text, follow, tag=None):
    """单节点 mihomo YAML：整个文件只有自己一个 proxy，直接全量改。"""
    if tag is None:
        lines = text.splitlines(keepends=True)
        ch = _patch_yaml_lines(lines, follow)
        return "".join(lines), ch
    # 合并 YAML：只改 name 里含 tag 的那个 proxy 块
    lines = text.splitlines(keepends=True)
    ch = False
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    inblk = False
    base_indent = None
    i = 0
    while i < len(lines):
        raw = lines[i].rstrip("\r\n")
        m = name_re.match(raw) or plain_name_re.match(raw)
        if m:
            base_indent = len(m.group(1))
            inblk = tag in m.group(2)
            i += 1
            continue
        if not inblk:
            i += 1
            continue
        if raw.strip():
            lead = len(raw) - len(raw.lstrip())
            if base_indent is not None and lead <= base_indent \
                    and not raw.lstrip().startswith("-"):
                inblk = False
                i += 1
                continue
        sub = [lines[i]]
        if _patch_yaml_lines(sub, follow):
            lines[i] = sub[0]
            ch = True
        i += 1
    return "".join(lines), ch


PATCHERS = {
    "share_meta": patch_share_meta,
    "client_json": None,        # 按内核在下面钉死（xray 形态 / sing-box 形态）
    "client_yaml": patch_client_yaml,
    "link": patch_link,
    "agg_json": patch_client_json_sb,
    "agg_yaml": patch_client_yaml,
    "agg_link": patch_link,
}
PATCHERS["client_json"] = patch_client_json_xray if KERNEL == "xray" else patch_client_json_sb

CATEGORY = {
    "share_meta": "share_meta",
    "client_json": "client_config",
    "client_yaml": "client_config",
    "agg_json": "client_config",
    "agg_yaml": "client_config",
    "link": "share_link",
    "agg_link": "share_link",
}
CAT_ORDER = ["client_config", "share_link", "share_meta"]


# ------------------------------------------------------------------ 备份 / 写盘
def backup(path):
    bak = "%s.bak-%s" % (path, TS)
    if not os.path.exists(bak):
        shutil.copy2(path, bak)
    return bak


def write(path, text):
    tmp = "%s.setep.tmp" % path
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def restore(path, bak):
    try:
        shutil.copy2(bak, path)
        return True
    except OSError:
        return False


# ================================================================== 主流程
def main():
    global PORT
    frag = fragment_path(NAME)
    if not frag:
        names = list_nodes()
        done("not_found",
             "找不到节点 %s（%s 下没有同名片段）" % (NAME, CONF),
             {"kernel": KERNEL, "name": NAME, "searched": os.path.abspath(CONF),
              "available": names[:200], "available_count": len(names)})

    info = fragment_info(frag, NAME)          # 可能直接 done(unsupported/internal)
    protocol = info.get("protocol") or ""
    cfg = os.path.abspath(frag)

    arts = artifacts(NAME)
    if not arts:
        done("unsupported",
             "节点 %s 没有可回写的客户端产物（%s 下没有它的分享链接 / 客户端配置 / 分享元数据）"
             % (NAME, OUT),
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})

    # ---- ① 全部读进来；读不了就一个字节都不写
    texts = {}
    for kind, path, tag in arts:
        try:
            texts[path] = read(path)
        except OSError as e:
            done("internal", "客户端产物读不出来: %s" % e,
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})

    # ---- ② 嗅旧端点（只信单节点产物；聚合文件里别的节点不能当成本节点的旧值）
    for kind, path, tag in arts:
        if kind.startswith("agg_"):
            continue
        h, p, s = sniff(kind, texts[path])
        if OLD["host"] is None and h:
            OLD["host"] = h
        if OLD["port"] is None and p:
            OLD["port"] = p
        if OLD["sni"] is None and s:
            OLD["sni"] = s
    if WANT_PORT == 0:
        PORT = OLD["port"] or 443
    if not OLD["host"] and OLD["port"] is None:
        done("unsupported",
             "节点 %s 的客户端产物里没有任何可回写的地址字段（server/port/sni）" % NAME,
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})
    FOLLOW.update(x for x in (OLD["host"], OLD["sni"], SERVER) if x)

    # ---- ③ 演练：解析不了的产品直接报 INTERNAL，不动任何文件
    planned = []
    for kind, path, tag in arts:
        fn = PATCHERS[kind]
        try:
            new, ch = fn(texts[path], FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            done("internal", "客户端产物格式异常，拒绝改写: %s (%s)"
                 % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if new is None:
            done("internal", "客户端产物格式异常，拒绝改写: %s" % os.path.basename(path),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if ch:
            planned.append((kind, path, tag, new))

    if not planned:
        done("ok", "endpoint already set", {
            "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
            "port": PORT, "changed": False, "updated": [], "files": [],
            "backups": [], "config": cfg, "protocol": protocol,
            "notes": NOTES[:8] + ["新值与产物里的旧值一致，未写任何文件"],
        })

    # ---- ④ 备份 + 写 + 读回校验（失败整体还原）
    written = []
    for kind, path, tag, new in planned:
        try:
            bak = backup(path)
            write(path, new)
        except OSError as e:
            for p2, b2 in written:
                restore(p2, b2)
            done("internal", "写盘失败，已还原: %s (%s)" % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        written.append((path, bak))

    bad = []
    for kind, path, tag, _ in planned:
        try:
            cur = read(path)
            new2, ch2 = PATCHERS[kind](cur, FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            bad.append("%s: 读回失败 %s" % (os.path.basename(path), e))
            continue
        if ch2:
            bad.append("%s: 读回后仍与目标值不一致" % os.path.basename(path))
            continue
        h, p, s = sniff(kind, cur, tag)
        if h != SERVER:
            bad.append("%s: 读回的 server=%r（期望 %r）" % (os.path.basename(path), h, SERVER))
        elif p is None and PORT != 443:
            bad.append("%s: 读不回端口（期望 %d）" % (os.path.basename(path), PORT))
        elif p is not None and p != PORT:
            bad.append("%s: 读回的 port=%r（期望 %d）" % (os.path.basename(path), p, PORT))
        elif s is not None and s != SNI:
            bad.append("%s: 读回的 sni=%r（期望 %r）" % (os.path.basename(path), s, SNI))
    if bad:
        for path, bak in written:
            restore(path, bak)
        done("internal", "读回校验失败，已按备份还原: " + "；".join(bad[:3]),
             {"kernel": KERNEL, "node": NAME, "errors": bad[:10],
              "restored": [os.path.abspath(p) for p, _ in written]})

    cats = []
    for c in CAT_ORDER:
        if any(CATEGORY[k] == c for k, _, _, _ in planned):
            cats.append(c)
    done("ok", "endpoint updated", {
        "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
        "port": PORT, "changed": True, "updated": cats,
        "files": [os.path.abspath(p) for _, p, _, _ in planned],
        "backups": [b for _, b in written],
        "config": cfg, "protocol": protocol, "notes": NOTES[:8],
    })


if __name__ == "__main__":
    main()
PY
)
  case "$st" in
    ok)          emit "$data" "${msg:-endpoint updated}" ;;
    unsupported) _json_fail UNSUPPORTED "$msg" "$data" 3 ;;
    not_found)   _json_fail NOT_FOUND "$msg" "$data" 4 ;;
    invalid)     _json_fail INVALID_ARGUMENT "$msg" "$data" 2 ;;
    *)           _json_fail INTERNAL "${msg:-回写失败}" "${data:-null}" 1 ;;
  esac
  return 0
}

cmd_service() {
  local op="${1:-status}"
  local role; role="$(detect_role)"
  ROLE="$role"
  local unit
  case "$role" in
    client) unit="mihomo-client.service" ;;
    *) unit="mihomo.service" ;;
  esac
  case "$op" in
    status)
      emit "$(python3 - "$unit" <<'PY'
import json, subprocess, sys
u = sys.argv[1]
def q(a):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=8).stdout.strip()
    except Exception: return "unknown"
print(json.dumps({"unit": u, "active": q(["systemctl","is-active",u]),
                  "enabled": q(["systemctl","is-enabled",u])}))
PY
)" "ok"
      return 0 ;;
    start|stop|restart) ;;
    *) _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;;
  esac
  local rc=0
  systemctl "$op" "$unit" >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then _json_fail INTERNAL "systemctl $op $unit 失败" "{\"unit\":\"$unit\"}" 1; fi
  emit "$(python3 - "$unit" "$op" <<'PY'
import json, sys
print(json.dumps({"unit": sys.argv[1], "action": sys.argv[2], "done": True}))
PY
)" "ok"
}

# ------------------------------------------------------------------ server upgrade
# 契约：handoff/design-2026-12-09/UPGRADE-CONTRACT.md
#
# 提这条需求时被点名的四件事: 更新内核导致无法运行 → 自动回退 → 明确告诉
# 用户是更新导致的 → 有日志 → Web 能看到。所以这条命令的价值不在
# "换个二进制"，而在
# **换完之后敢说一句真话**：
#   1. 先备份三件套（mihomo 二进制 + conf/（含 config.d、证书）+ systemd 单元），
#      备份不成立就一步都不动（fail-closed）—— 没有回滚点的升级是赌博；
#   2. 升级**不另造链路**，直接跑仓库既有的安装器 src/core_install.sh
#      （面板「内核管理 → 更新内核」用的同一个入口：镜像链 / sha256 / 架构自检 /
#      它自己的 mihomo.bak 回滚都在里面）。没有这个入口就 UNSUPPORTED(3)，
#      不假装能升；
#   3. 验证只看**真实状态**：systemctl is-active + `mihomo -t -d conf` +
#      **该有的 listener 端口是否真的在听**。最后一项是本命令存在的理由：
#      core_install.sh 重启后只查 is-active，而 mihomo 的真实故障里最常见的是
#      "进程活着（active）、端口一个都没 bind"（SAFE_PATHS 挡证书、geo 库缺失
#      卡在启动阶段…），它会被判成成功。这里用配置里的 listeners 端口集合反查，
#      端口不在听 = 升级失败；
#   4. 失败 → 还原三件套 → 重启 → 再验一次；两次结果都写进 journal。
#
# 退出码按契约：0 成功 / 1 INTERNAL（含 ROLLED_BACK、ROLLBACK_FAILED）/
# 2 INVALID_ARGUMENT / 3 UNSUPPORTED（无升级入口/非 systemd 形态）/
# 7 DEPENDENCY_MISSING（安装器失败且内核未被改动，多是下载/校验失败）。
#
# 说明：本命令只跑**已有**入口，不实现下载/校验/配置合并；也因此它不会
# 修改 src/ 下的任何脚本。备份、journal、systemctl 都用绝对路径，
# 由下面的局部变量（BIN / CONF / INSTALLER / UNIT / JOURNAL）统一持有。
UPGRADE_JOURNAL_NAME="upgrade-history.jsonl"
UPGRADE_KEEP=50          # 契约：journal 只保留最近 50 条，永不清空

# 从二进制自报版本里取 vX.Y.Z，去掉 v 前缀（契约里 from/to 形如 26.11.9）。
_upgrade_version_of() {  # $1=二进制 → stdout 版本；取不到返回 1
  local bin="$1" out
  [[ -x "$bin" ]] || return 1
  out="$(timeout 15 "$bin" -v 2>/dev/null | awk 'NR==1')" || return 1
  out="$(printf '%s' "$out" | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | awk 'NR==1')"
  [[ -n "$out" ]] || return 1
  printf '%s' "${out#v}"
}

_upgrade_norm_ver() {  # $1=用户输入 → stdout 规范化版本；非法返回 1
  local v="${1#v}"
  v="$(printf '%s' "$v" | tr -d ' \t\r\n')"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s' "$v"
}

_upgrade_ver_gt() {  # a 比 b 新 → 0（版本号只认 X.Y.Z，不猜）
  local a="${1#v}" b="${2#v}"
  [[ "$a" == "$b" ]] && return 1
  [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)" == "$a" ]]
}

# 远端最新版本：**复用仓库既有的查询实现**（src/lib/core_mgmt.sh 的
# core_latest_tag，三级兜底 API → 镜像 → git ls-remote），不在 kctl 里再写
# 一份 —— "两处必须一致但没有机制保证"正是本项目最主要的缺陷来源。
# 用独立 bash 进程 source，避免把面板的全局变量拖进 CLI 进程。
_upgrade_latest_tag() {
  local lib="$ROOT/src/lib/core_mgmt.sh" t
  [[ -f "$lib" ]] || return 1
  t="$(timeout 60 bash -c 'source "$1" >/dev/null 2>&1; core_latest_tag' _ "$lib" 2>/dev/null)" || return 1
  t="${t//[$'\r\n']/}"
  [[ -n "$t" ]] || return 1
  printf '%s' "$t"
}

# 备份三件套 + 自校验。返回 0 才算"有回滚点"。
# ★ 用 `cp -a "$CONF/."`（覆盖式）而不是 `mv`/`rm -rf`：备份只是复制一份，
#   原目录必须原样在场 —— 备份失败时服务还得照常跑。
_upgrade_backup() {  # $1=备份目录
  local d="$1" sum_src sum_bak
  mkdir -p "$d/conf" || return 1
  cp -f "$BIN" "$d/mihomo" || return 1
  chmod +x "$d/mihomo" 2>/dev/null || return 1
  cp -a "$CONF/." "$d/conf/" || return 1
  cp -f "$UNIT_PATH" "$d/$UNIT" || return 1
  # 自校验：备份必须**真的能回滚**，不是"目录建出来了就算过"。
  [[ -x "$d/mihomo" ]] || return 1
  [[ -s "$d/$UNIT" ]] || return 1
  [[ -f "$d/conf/config.yaml" ]] || return 1
  sum_src="$(sha256sum "$BIN" 2>/dev/null | awk '{print $1}')"
  sum_bak="$(sha256sum "$d/mihomo" 2>/dev/null | awk '{print $1}')"
  [[ -n "$sum_src" && "$sum_src" == "$sum_bak" ]] || return 1
  return 0
}

# 升级：走已有安装器。MIHOMO_SKIP_IF_PRESENT=0 是安装器自己的"无条件重装"开关
# （默认见到可用内核就短路跳过，那对"升级"是错的）；MIHOMO_FORCE_TAG 锁版本。
# 其余环境变量（MIHOMO_LOCAL_BIN / 代理 / 镜像覆盖）原样透传 —— 升级路径和
# 面板"更新内核"必须是同一条，包括手动上传内核的那条。
_upgrade_install() {  # $1=to（可空）$2=日志文件 → 安装器退出码
  local to="$1" logf="$2" tmo="${KCTL_UPGRADE_TIMEOUT:-900}"
  [[ "$tmo" =~ ^[0-9]+$ && "$tmo" -gt 0 ]] || tmo=900
  ( cd "$ROOT" || exit 1
    MIHOMO_SKIP_IF_PRESENT=0 \
    MIHOMO_FORCE_TAG="$to" \
    INSTALL_DIR="$ROOT" SERVICE_NAME="mihomo" ROLE=server \
      timeout "$tmo" bash "$INSTALLER" ) >"$logf" 2>&1
}

# 把端口表读成"哪些端口在听"。
#   ① ss -H -ltnu   ：正常机器首选（netlink，TCP LISTEN + UDP UNCONN 都能看）
#   ② /proc/net/*   ：没有 ss / netlink 被禁时兜底（有表头才算可用 ——
#                      容器里 /proc/net/tcp 可能是 0 字节，那是"被屏蔽"不是"没在听"）
#   ③ TCP connect   ：两者都不可用时的下限（UDP 探不了，data.probe 里如实标注）
# ①/② 任一可用时以它为准；都不可用才退回 ③。
_upgrade_ports() {  # $1=conf 绝对路径 → stdout JSON
  python3 - "$1" <<'PY'
import json, os, re, socket, subprocess, sys
conf = sys.argv[1]

# ---------- 期望端口：conf/config.yaml 里的 listeners ----------
expected = {}          # port -> {"name","type","listen"}
err = None
try:
    import yaml
    docs = list(yaml.safe_load_all(open(os.path.join(conf, "config.yaml"),
                                        encoding="utf-8", errors="replace")))
except Exception as e:      # 没有 PyYAML / YAML 坏了：端口集合算不出来，如实报
    docs, err = [], "parse: %s" % e


def add_port(v, ln, acc):
    if isinstance(v, bool) or v is None:
        return
    if isinstance(v, int):
        acc.add(v); return
    if isinstance(v, str):
        s = v.strip()
        if s.isdigit():
            acc.add(int(s)); return
        m = re.match(r'^(\d+)\s*-\s*(\d+)$', s)
        if m:
            a, b = int(m.group(1)), int(m.group(2))
            if 0 <= a <= b and b - a <= 256:
                acc.update(range(a, b + 1))
        return
    if isinstance(v, list):
        for x in v:
            add_port(x, ln, acc)


for d in docs:
    if not isinstance(d, dict):
        continue
    for ln in (d.get("listeners") or []):
        if not isinstance(ln, dict):
            continue
        acc = set()
        add_port(ln.get("port"), ln, acc)
        for p in acc:
            expected[p] = {"name": ln.get("name"), "type": ln.get("type"),
                           "listen": ln.get("listen")}

# ---------- 内核里的监听端口集合 ----------
def from_ss():
    try:
        r = subprocess.run(["ss", "-H", "-ltnu"], capture_output=True,
                           text=True, timeout=8)
    except Exception:
        return None
    lines = [l for l in r.stdout.splitlines() if l.strip()]
    if not lines:
        return None            # 空输出既可能是"没有监听"也可能是 netlink 坏了
    ports = set()
    for line in lines:
        for tok in line.split():
            m = re.match(r'^(?:\[[0-9a-fA-F:]+\]|[0-9a-fA-F:.*%]+):(\d+)$', tok)
            if m:
                ports.add(int(m.group(1)))
                break           # 第一个是 Local Address:Port，后面是 Peer
    return ports


def from_proc():
    ports, got = set(), False
    for name in ("tcp", "tcp6", "udp", "udp6"):
        p = "/proc/net/" + name
        try:
            lines = open(p).read().splitlines()
        except Exception:
            continue
        if not lines:
            continue            # 0 字节 = 被屏蔽，不能当成"没有监听"
        got = True
        for line in lines[1:]:
            f = line.split()
            if len(f) < 4:
                continue
            if name.startswith("tcp") and f[3] != "0A":   # 0A = LISTEN
                continue
            try:
                ports.add(int(f[1].rsplit(":", 1)[1], 16))
            except Exception:
                pass
    return ports if got else None


def tcp_probe(port, listen):
    cands = []
    for a in (listen, "127.0.0.1"):
        if not a:
            continue
        a = str(a).strip("[]")
        if a in ("0.0.0.0", "::", "*", ""):
            a = "::1" if (listen and ":" in str(listen)) else "127.0.0.1"
        if a not in cands:
            cands.append(a)
    for a in cands:
        try:
            s = socket.socket(socket.AF_INET6 if ":" in a else socket.AF_INET,
                              socket.SOCK_STREAM)
            s.settimeout(0.6)
            s.connect((a, port))
            s.close()
            return True
        except Exception:
            continue
    return False


table, method = from_ss(), "ss"
if table is None:
    table, method = from_proc(), "proc"
if table is None:
    table, method = None, "connect"

expected_ports = sorted(expected)
if table is not None:
    listening = set(expected_ports) & table
    missing = [p for p in expected_ports if p not in table]
else:
    listening = {p for p in expected_ports if tcp_probe(p, expected[p]["listen"])}
    missing = [p for p in expected_ports if p not in listening]

print(json.dumps({
    "probe": method,
    "expected_ports": expected_ports,
    "expected_count": len(expected_ports),
    "listening_ports": sorted(listening),
    "missing_ports": missing,
    "ports_error": err,
}, ensure_ascii=False))
PY
}

# 真实状态验证：unit 是否 active + 内核能否加载配置 + 该有的端口是否在听。
# 三项独立取，任何一项拿不到都当 false（fail-closed）—— 宁可多回滚一次，
# 也不能把"没验证到"说成"没问题"。
_upgrade_verify() {  # $1=bin $2=conf 绝对路径 $3=unit → stdout JSON
  local bin="$1" conf="$2" unit="$3"
  local state crc=0 out tail20 vout
  state="$(timeout 15 systemctl is-active "$unit" 2>/dev/null | awk 'NR==1')"
  [[ -n "$state" ]] || state="unknown"
  out="$(timeout "${KCTL_UPGRADE_CHECK_TIMEOUT:-60}" "$bin" -t -d "$conf" 2>&1)"; crc=$?
  tail20="$(printf '%s' "$out" | tail -n 20)"
  vout="$(_upgrade_ports "$conf" 2>/dev/null)" || vout=""
  [[ -n "$vout" ]] || vout="{\"probe\":\"none\",\"expected_ports\":[],\"missing_ports\":[],\"ports_error\":\"port probe failed\"}"
  KCTL_UP_TAIL="$tail20" python3 - "$unit" "$state" "$crc" "$vout" <<'PY'
import json, os, sys
unit, state, crc, vout = sys.argv[1:5]
try:
    crc = int(crc)          # 从 argv 进来自始至终是字符串，直接比 0 会恒为 False
except Exception:
    crc = -1
try:
    ports = json.loads(vout)
except Exception:
    ports = {"probe": "none", "expected_ports": [], "missing_ports": [],
             "ports_error": "port probe failed"}
exp = ports.get("expected_ports") or []
miss = ports.get("missing_ports") or []
# 期望端口为空 = 这台机子上没有 listener 可验（例如还没建节点）：
# 此时"端口在听"无意义，记为 True 但在 data 里带 expected_count:0，
# 不让空配置把每次升级都判成失败。
# 期望端口为空有两种：① 配置本来就没有 listener（合法，不去判它）；
# ② 配置解析不了（缺 PyYAML / YAML 坏）—— 后者是"没验证到"，不能当通过。
port_ok = (not miss) if exp else (True if not ports.get("ports_error") else False)
print(json.dumps({
    "unit_active": state == "active",
    "config_valid": crc == 0,
    "port_listening": port_ok,
    "config_rc": crc,
    "unit_state": state,
    "config_tail": os.environ.get("KCTL_UP_TAIL", "")[-1200:],
    "probe": ports.get("probe"),
    "expected_ports": exp,
    "expected_count": len(exp),
    "missing_ports": miss,
    "ports_error": ports.get("ports_error"),
}, ensure_ascii=False))
PY
}

# 把 verify JSON 摊平成 4 个 bash 变量（后面的 message 要用它写"哪项没过"）。
_upgrade_verify_flat() {  # stdin=verify JSON；stdout: "active port valid missing"
  python3 -c '
import json, sys
d = json.load(sys.stdin)
print("%s %s %s %s" % (
    "true" if d.get("unit_active") else "false",
    "true" if d.get("port_listening") else "false",
    "true" if d.get("config_valid") else "false",
    ",".join(str(p) for p in (d.get("missing_ports") or [])) or "-"))
'
}

_upgrade_ok() {  # $1=verify JSON → 三项全过
  local flat
  flat="$(printf '%s' "$1" | _upgrade_verify_flat)" || return 1
  [[ "$flat" == "true true true "* ]]
}

# 人话版失败判据（写进 message 的"哪项没过"）。
_upgrade_fail_desc() {  # $1=verify JSON
  printf '%s' "$1" | python3 -c '
import json, sys
d = json.load(sys.stdin)
why = []
if not d.get("unit_active"):
    why.append("unit 未运行 (systemctl is-active=%s)" % (d.get("unit_state") or "unknown"))
if not d.get("config_valid"):
    why.append("mihomo -t 配置检查未通过 (rc=%s)" % d.get("config_rc"))
if not d.get("port_listening"):
    miss = ", ".join(str(p) for p in (d.get("missing_ports") or []))
    why.append("listener 端口未在监听 (%s)" % (("缺 " + miss) if miss else "探针报告为未监听"))
print("；".join(why) if why else "未知")
'
}

# 回滚：二进制用同目录 mv（rename(2)）落地 —— 不留半截文件；conf 用覆盖式
# 复制（不删 config.d/证书，节点与证书原地不动，符合契约"不删用户数据"）；
# 单元文件还原后 daemon-reload 再 restart。
_upgrade_rollback() {  # $1=备份目录
  local d="$1" tmp="$ROOT/.mihomo.rb.$$"
  timeout 30 systemctl stop "$UNIT" >/dev/null 2>&1 || true
  cp -f "$d/mihomo" "$tmp" && chmod +x "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$BIN" || { rm -f "$tmp"; return 1; }
  cp -a "$d/conf/." "$CONF/" || return 1
  cp -f "$d/$UNIT" "$UNIT_PATH" || return 1
  timeout 30 systemctl daemon-reload >/dev/null 2>&1 || true
  timeout 60 systemctl restart "$UNIT" >/dev/null 2>&1 || true
  return 0
}

# 每次尝试一行（追加写），超 50 条滚动丢最旧。写入用 python：路径里有空格/
# 引号也不会拼坏 JSON，且 timestamp 用整数 epoch（与契约示例一致）。
_upgrade_log() {  # $1=from $2=to $3=state $4=cause $5=verify_json $6=backup $7=actor
  mkdir -p "$(dirname "$JOURNAL")" 2>/dev/null || true
  python3 - "$JOURNAL" "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$UPGRADE_KEEP" <<'PY'
import json, os, sys, time
path, frm, to, state, cause, verify, backup, actor, keep = sys.argv[1:10]
try:
    verify_obj = json.loads(verify) if verify else {}
except Exception:
    verify_obj = {}
rec = {"ts": int(time.time()), "from": frm, "to": to, "state": state,
       "cause": cause, "verify": verify_obj, "backup": backup, "actor": actor}
try:
    lines = [l for l in open(path, encoding="utf-8", errors="replace").read().splitlines()
             if l.strip()]
except FileNotFoundError:
    lines = []
lines.append(json.dumps(rec, ensure_ascii=False))
lines = lines[-int(keep):] if int(keep) > 0 else lines
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")
os.replace(tmp, path)
PY
}

# 统一的 data 构造（避免手拼 JSON：路径里带引号/反斜杠时手拼必坏）。
_upgrade_data() {  # from to state backup verify_json steps extra_json verify_after_json rolled_back_to
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "${7:-}" "${8:-}" "${9:-}" \
           "$JOURNAL" <<'PY'
import json, sys
(frm, to, state, backup, verify, steps, extra, vafter, rb, journal) = sys.argv[1:11]
def _j(s):
    try:
        return json.loads(s) if s else None
    except Exception:
        return None
d = {"kernel": "mihomo", "from": frm, "to": to or None, "state": state,
     "backup": backup or None,
     "steps": [s for s in (steps or "").split(",") if s],
     "verify": _j(verify) or {},
     "journal": journal}
if vafter:
    d["verify_after_rollback"] = _j(vafter)
if rb:
    d["rolled_back_to"] = rb
e = _j(extra)
if isinstance(e, dict):
    d.update(e)
print(json.dumps(d, ensure_ascii=False))
PY
}

# --status：只读 journal + 当前版本，绝不执行升级（面板用它显示"上次升级怎么了"）。
_upgrade_status() {
  ROLE=server
  local cur=""
  cur="$(_upgrade_version_of "$ROOT/mihomo" 2>/dev/null || true)"
  if [[ -z "$cur" && ! -s "$JOURNAL" ]]; then
    _json_fail UNSUPPORTED "未安装服务端内核（$ROOT/mihomo 不存在或不可执行），也没有升级日志" \
      "{\"kernel\":\"mihomo\",\"root\":\"$ROOT\"}" 3
  fi
  local out
  out="$(python3 - "$JOURNAL" "$cur" <<'PY'
import json, sys
path, cur = sys.argv[1], sys.argv[2]
hist, corrupt = [], 0
try:
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except Exception:
            corrupt += 1
            continue
        if isinstance(obj, dict):
            hist.append(obj)
except FileNotFoundError:
    pass
print(json.dumps({
    "kernel": "mihomo",
    "current": cur or None,
    "last": hist[-1] if hist else None,
    "history": hist[-20:],          # 契约：最近 20 条给人看
    "history_count": len(hist),
    "corrupt_lines": corrupt,
    "journal": path,
}, ensure_ascii=False))
PY
)"
  [[ -n "$out" ]] || _json_fail INTERNAL "读取升级日志失败: $JOURNAL" "null" 1
  emit "$out" "ok"
}

cmd_server_upgrade() {
  local to_arg="" dry=0 do_status=0
  while (( $# )); do
    case "$1" in
      --to)       _need_value --to "$#" "${2:-}"; to_arg="$2"; shift 2 ;;
      --dry-run)  dry=1; shift ;;
      --status)   do_status=1; shift ;;
      *) _json_fail INVALID_ARGUMENT \
           "未知参数: $1（用法: server upgrade [--to <ver>] [--dry-run] [--status]）" "null" 2 ;;
    esac
  done
  [[ $dry -eq 1 && $do_status -eq 1 ]] && _json_fail INVALID_ARGUMENT \
    "--dry-run 与 --status 不能同时用（前者预演升级，后者只读日志）" "null" 2

  ROLE=server
  # ---- 路径（局部变量；下面各 _upgrade_* 辅助函数靠动态作用域读它们） ----
  local BIN="$ROOT/mihomo"
  local CONF="$ROOT/conf"
  local INSTALLER="$ROOT/src/core_install.sh"
  local UNIT="mihomo.service"
  local UNIT_PATH="/etc/systemd/system/$UNIT"
  local JOURNAL="$ROOT/$UPGRADE_JOURNAL_NAME"
  local ACTOR="${KCTL_ACTOR:-cli}"
  local SETTLE="${KCTL_UPGRADE_SETTLE:-2}"
  [[ "$SETTLE" =~ ^[0-9]+([.][0-9]+)?$ ]] || SETTLE=2

  if [[ $do_status -eq 1 ]]; then _upgrade_status; return 0; fi

  # ---- 目标版本 ----
  local to=""
  if [[ -n "$to_arg" ]]; then
    if ! to="$(_upgrade_norm_ver "$to_arg")"; then
      _json_fail INVALID_ARGUMENT \
        "版本号格式不支持: $to_arg（要 vX.Y.Z 或 X.Y.Z，例如 v1.19.34）" "null" 2
    fi
  fi
  # 手动上传内核的那条路：目标版本 = 那个文件自报的版本，不必联网。
  if [[ -z "$to" && -n "${MIHOMO_LOCAL_BIN:-}" ]]; then
    to="$(_upgrade_version_of "$MIHOMO_LOCAL_BIN" 2>/dev/null || true)"
  fi
  local to_src="latest"
  if [[ -n "$to_arg" ]]; then to_src="arg"
  elif [[ -n "${MIHOMO_LOCAL_BIN:-}" ]]; then to_src="local_bin"; fi

  # ---- 升级前置：缺一项就不动手（fail-closed），把缺什么一次说清 ----
  local from="" missing=()
  from="$(_upgrade_version_of "$BIN" 2>/dev/null || true)"
  [[ -f "$INSTALLER" ]] || missing+=("升级入口 $INSTALLER")
  if [[ ! -e "$BIN" ]]; then
    missing+=("内核二进制 $BIN")
  elif [[ -z "$from" ]]; then
    missing+=("可执行的内核（$BIN -v 无输出：架构不对或文件损坏）")
  fi
  [[ -f "$CONF/config.yaml" ]] || missing+=("配置文件 $CONF/config.yaml")
  [[ -f "$UNIT_PATH" ]] || missing+=("systemd 单元 $UNIT_PATH")
  command -v systemctl >/dev/null 2>&1 || missing+=("systemctl")
  command -v sha256sum >/dev/null 2>&1 || missing+=("sha256sum")

  local miss_json
  miss_json="$(printf '%s\n' "${missing[@]+"${missing[@]}"}" \
    | python3 -c 'import json,sys; print(json.dumps([l for l in sys.stdin.read().splitlines() if l], ensure_ascii=False))')"
  if [[ ${#missing[@]} -gt 0 ]]; then
    local miss_txt; miss_txt="$(printf '%s' "$miss_json" | python3 -c 'import json,sys; print("、".join(json.load(sys.stdin)))')"
    _json_fail UNSUPPORTED \
      "无法安全升级，缺少：$miss_txt。升级需要「仓库安装器 + 可执行内核 + conf/config.yaml + systemd 单元」四件齐备，否则既不能升级也不能回滚" \
      "$(printf '{"kernel":"mihomo","root":"%s","installer":"%s","missing":%s,"from":"%s"}' \
          "$ROOT" "$INSTALLER" "$miss_json" "${from:-}")" 3
  fi

  # 安装器只会装 MIHOMO_LOCAL_BIN 指的那份文件；它和 --to 指的不是同一个版本时
  # 无论装成哪个都对不上 —— 早失败，别在装完之后把它演成"升级导致故障"。
  if [[ -n "$to_arg" && -n "${MIHOMO_LOCAL_BIN:-}" ]]; then
    local lb_ver; lb_ver="$(_upgrade_version_of "$MIHOMO_LOCAL_BIN" 2>/dev/null || true)"
    if [[ -n "$lb_ver" && "$lb_ver" != "$to" ]]; then
      _json_fail INVALID_ARGUMENT \
        "MIHOMO_LOCAL_BIN 自带版本 $lb_ver，与 --to $to 不一致：安装器只会装那份文件。请去掉 --to（按文件版本升），或换成本目标版本的内核文件" \
        "$(printf '{"kernel":"mihomo","from":"%s","to":"%s","local_bin_version":"%s"}' "${from:-}" "$to" "$lb_ver")" 2
    fi
  fi

  # ---- 查远端最新（--to / MIHOMO_LOCAL_BIN 都不用时才需要联网） ----
  # 指定了本地内核文件时**不联网**：安装器只会装那份文件，查 tag 没有意义，
  # 而且会把"离线机器 + 手动上传内核"这条最可靠的升级路堵死。
  if [[ -z "$to" && -z "${MIHOMO_LOCAL_BIN:-}" ]]; then
    to="$(_upgrade_latest_tag 2>/dev/null || true)"
    if [[ -z "$to" ]]; then
      if [[ $dry -eq 1 ]]; then
        emit "$(_upgrade_data "$from" "" "ok" "" "{}" "" \
                 '{"dry_run":true,"can_upgrade":false,"reason":"查不到远端最新版本（GitHub API / 镜像 / git ls-remote 均不可达）；可改用 --to <ver> 或 MIHOMO_LOCAL_BIN"}')" "dry-run"
        return 0
      fi
      _json_fail DEPENDENCY_MISSING \
        "查不到远端最新版本（GitHub API / 镜像 / git ls-remote 均不可达）。可以：1) 用 --to <ver> 指定版本；2) 用 MIHOMO_LOCAL_BIN=<文件> 指定本机已有的内核；3) 开通能访问 GitHub 的网络后重试" \
        "$(printf '{"kernel":"mihomo","from":"%s","to":null,"root":"%s"}' "$from" "$ROOT")" 7
    fi
  fi
  local to_norm; to_norm="$(_upgrade_norm_ver "$to" 2>/dev/null || true)"
  [[ -n "$to_norm" ]] && to="$to_norm"

  local can_upgrade="false"
  [[ "$to" != "$from" ]] && can_upgrade="true"

  # ---- --dry-run：只报告，不备份、不动任何文件 ----
  if [[ $dry -eq 1 ]]; then
    local reason="" direction="same"
    if [[ -z "$to" ]]; then
      direction="unknown"
      reason="目标版本由 MIHOMO_LOCAL_BIN 指定，安装前无法预读（装完以文件自报版本为准）"
    elif [[ "$can_upgrade" == "false" ]]; then
      reason="当前已是目标版本 $from，无需升级"
    elif _upgrade_ver_gt "$from" "$to"; then
      direction="downgrade"      # 显式 --to 旧版本是允许的（回到已知能跑的版本）
    else
      direction="upgrade"
    fi
    local extra
    extra="$(python3 - "$can_upgrade" "$reason" "$UNIT" "$UNIT_PATH" "$INSTALLER" "$JOURNAL" "$direction" "$to_src" <<'PY'
import json, sys
can, reason, unit, unit_path, installer, journal, direction, src = sys.argv[1:9]
d = {"dry_run": True, "can_upgrade": can == "true", "direction": direction,
     "target_source": src, "unit": unit, "unit_path": unit_path,
     "will_restart": [unit], "installer": installer, "journal": journal}
if reason:
    d["reason"] = reason
d["backup_root"] = journal.rsplit("/", 1)[0] + "/backup"
print(json.dumps(d, ensure_ascii=False))
PY
)"
    emit "$(_upgrade_data "$from" "$to" "ok" "" "{}" "" "$extra")" "dry-run"
    return 0
  fi

  # ---- 已是最新：明确回一句，不写 journal（没发生升级，不能污染证据链） ----
  if [[ "$can_upgrade" == "false" ]]; then
    emit "$(_upgrade_data "$from" "$to" "ok" "" "{}" "" \
             '{"changed":false,"reason":"already_latest"}')" "already latest ($from)"
    return 0
  fi

  local bak="$ROOT/backup/upgrade-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$ROOT/backup" 2>/dev/null || _json_fail INTERNAL "无法创建备份根目录 $ROOT/backup" "null" 1
  [[ -e "$bak" ]] && bak="$bak-$$"

  # ---- 步骤 1: 备份（失败即放弃，一步都不动） ----
  if ! _upgrade_backup "$bak"; then
    rm -rf "$bak" 2>/dev/null || true
    _json_fail INTERNAL \
      "备份失败，已放弃升级（内核/配置/单元均未改动，服务未重启）。检查磁盘空间与 $ROOT/backup 写权限" \
      "$(_upgrade_data "$from" "$to" "failed" "" "{}" "backup" '{"cause":"backup"}')" 1
  fi
  python3 - "$bak" "$ROOT" "$from" "$to" "$UNIT_PATH" "$JOURNAL" "$ACTOR" <<'PY' 2>/dev/null || true
import json, sys, time
bak, root, frm, to, unit_path, journal, actor = sys.argv[1:8]
json.dump({"ts": int(time.time()), "from": frm, "to": to, "root": root,
           "unit_path": unit_path, "journal": journal, "actor": actor,
           "contents": ["mihomo", "conf/", unit_path.rsplit("/", 1)[-1]]},
          open(bak + "/meta.json", "w", encoding="utf-8"), ensure_ascii=False)
PY

  # ---- 步骤 2: 升级（已有安装器；它内部会下载/校验/替换/重启） ----
  local logf="$bak/install.log" irc=0
  : >"$logf" 2>/dev/null || true
  _upgrade_install "$to" "$logf" || irc=$?
  local new_ver old_sha new_sha
  old_sha="$(sha256sum "$bak/mihomo" 2>/dev/null | awk '{print $1}')"
  new_sha="$(sha256sum "$BIN" 2>/dev/null | awk '{print $1}')"
  new_ver="$(_upgrade_version_of "$BIN" 2>/dev/null || true)"

  # 目标版本是"确定的"吗？
  #   --to / 本地内核文件自报版本 → 确定，装完必须**正好**是这个版本；
  #   从网络查到的 latest（tag）→ 不作数：release tag 和内核自报版本可能对不齐，
  #   以装完实际自报的版本为准（否则会把正常升级误判成失败）。
  local enforce_to=0
  [[ -n "$to_arg" ]] && enforce_to=1
  [[ "$to_src" == "local_bin" && -n "$to" ]] && enforce_to=1

  local install_cause=""
  if [[ $irc -ne 0 ]]; then
    install_cause="安装器失败 (rc=$irc)"
  elif [[ -z "$new_ver" ]]; then
    install_cause="安装后的二进制不可执行（mihomo -v 无输出）"
  elif [[ $enforce_to -eq 1 ]] && [[ "$new_ver" != "$to" ]]; then
    install_cause="安装器装出的是 $new_ver，不是目标 $to（可能被它自己的启动检查回滚了；见 $logf）"
  elif [[ $enforce_to -eq 0 ]] && [[ "$new_ver" == "$from" ]] \
       && [[ -n "$old_sha" && "$old_sha" == "$new_sha" ]]; then
    # 版本号没变、字节也没变 = 安装器其实什么都没换（被它自己的启动检查回滚了）。
    # 只看版本号会误判"同版本重装"（字节变了）这种情况。
    install_cause="安装器没有换成新版本（仍是 $from，且二进制字节未变；可能被它自己的启动检查回滚了，见 $logf）"
  fi
  # 目标版本不确定时，to 以实际装成的版本为准（journal / 输出一致）。
  if [[ $enforce_to -eq 0 && -n "$new_ver" && "$new_ver" != "$to" ]]; then
    to="$new_ver"
  fi

  local steps="backup,install,restart,verify"
  local vj=""

  if [[ -z "$install_cause" ]]; then
    # ---- 步骤 3: 重启（安装器已重启过一次；这里显式再重启一次，确保跑的是
    #      刚落地的那份二进制，而不是它检查通过时的旧进程） ----
    timeout 60 systemctl restart "$UNIT" >/dev/null 2>&1 || true
    sleep "$SETTLE" 2>/dev/null || sleep 2
    # ---- 步骤 4: 验证（真实状态） ----
    vj="$(_upgrade_verify "$BIN" "$(_m_conf_abs)" "$UNIT")"
    if ! _upgrade_ok "$vj"; then
      # 给内核一次机会：刚 restart 时 bind 可能晚一拍，2 秒后复验一次，
      # 避免把"慢"误判成"坏"（误回滚也是有代价的）。
      sleep 2 2>/dev/null || true
      vj="$(_upgrade_verify "$BIN" "$(_m_conf_abs)" "$UNIT")"
    fi
    if _upgrade_ok "$vj"; then
      _upgrade_log "$from" "$to" "ok" "" "$vj" "$bak" "$ACTOR" || true
      emit "$(_upgrade_data "$from" "$to" "ok" "$bak" "$vj" "$steps" \
               "{\"changed\":true,\"unit\":\"$UNIT\",\"target_source\":\"$to_src\"}")" \
        "upgraded"
      return 0
    fi
  fi

  # ---- 失败：归因 + 回滚 ----
  # install_cause 非空 = 安装器那一步就失败了（二进制可能压根没换）。
  local cause="$install_cause"
  if [[ -z "$cause" ]]; then
    cause="$(_upgrade_fail_desc "$vj")"
  fi
  [[ -n "$vj" ]] || vj="$(_upgrade_verify "$BIN" "$(_m_conf_abs)" "$UNIT")"

  local rb_ok=1 rb_cmd_ok=0 vafter=""
  if _upgrade_rollback "$bak"; then
    rb_cmd_ok=1
    sleep "$SETTLE" 2>/dev/null || sleep 2
    vafter="$(_upgrade_verify "$BIN" "$(_m_conf_abs)" "$UNIT")"
    if _upgrade_ok "$vafter"; then rb_ok=0; fi
  fi

  local steps_rb="backup,install,restart,verify,rollback"
  [[ -n "$install_cause" ]] && steps_rb="backup,install,rollback,verify"
  local rolled_to
  rolled_to="$(_upgrade_version_of "$BIN" 2>/dev/null || true)"
  [[ -n "$rolled_to" ]] || rolled_to="$from"

  if [[ $rb_ok -eq 0 ]]; then
    # 回滚成功：契约要求 message 同时说清三件事。
    local vtxt="$cause"
    local changed=0
    [[ -n "$old_sha" && -n "$new_sha" && "$old_sha" != "$new_sha" ]] && changed=1
    if [[ -z "$install_cause" || $changed -eq 1 ]]; then
      _upgrade_log "$from" "$to" "rolled_back" "$vtxt" "$vj" "$bak" "$ACTOR" || true
      _json_fail ROLLED_BACK \
        "升级到 $to 后服务未通过验证（$vtxt），已回滚到 $rolled_to；本次故障由升级导致" \
        "$(_upgrade_data "$from" "$to" "rolled_back" "$bak" "$vj" "$steps_rb" \
             '{"cause":"upgrade"}' "$vafter" "$rolled_to")" 1
    fi
    # 安装器失败且内核字节完全没变：这不是"升级导致故障"，是升级没做成
    # （下载/校验失败）。用契约里的 DEPENDENCY_MISSING(7)，别谎报故障归因。
    _upgrade_log "$from" "$to" "failed" "$vtxt" "$vj" "$bak" "$ACTOR" || true
    _json_fail DEPENDENCY_MISSING \
      "升级未完成：$vtxt；内核与配置保持原样（当前 $rolled_to），服务已验证可用。缺的多是网络/下载或内核文件本身，详见 $logf" \
      "$(_upgrade_data "$from" "$to" "failed" "$bak" "$vj" "$steps_rb" \
           '{"cause":"install","unchanged":true,"install_log":"'"$logf"'"}' "$vafter" "$rolled_to")" 7
  fi

  # 回滚也失败：不假装。state=failed + ROLLBACK_FAILED + 需要人工介入。
  _upgrade_log "$from" "$to" "failed" "rollback failed: $cause" "${vafter:-$vj}" "$bak" "$ACTOR" || true
  local rb_note="回滚命令执行成功但服务仍不可用"
  [[ $rb_cmd_ok -eq 0 ]] && rb_note="回滚命令本身就失败了（cp/mv/systemctl 报错，见 $logf 与上面的备份目录）"
  local rb_cmd_json="true"
  [[ $rb_cmd_ok -eq 1 ]] || rb_cmd_json="false"     # JSON 要 true/false，不要 1/0
  _json_fail ROLLBACK_FAILED \
    "升级到 $to 后验证未通过（$cause），回滚到 $rolled_to 后**仍不可用**（$rb_note：$(_upgrade_fail_desc "${vafter:-$vj}")）。需要人工介入：systemctl status $UNIT；看 $ROOT/error-mihomo.log；备份在 $bak（mihomo + conf + 单元可直接拷回）" \
    "$(_upgrade_data "$from" "$to" "failed" "$bak" "$vj" "$steps_rb" \
         '{"cause":"upgrade","rollback_failed":true,"rollback_cmd_ok":'"$rb_cmd_json"',"install_log":"'"$logf"'"}' \
         "${vafter:-}" "")" 1
}

# ------------------------------------------------------------------ 分发
# gen 表只读一次（见 _m_node_gen_table 的缓存说明）；all.sh 缺失时不预读，
# 各命令仍按自己的闸门报 UNSUPPORTED。
if [[ -f "$ROOT/src/conf/all.sh" ]]; then
  _M_NODE_GEN_TABLE_CACHE="$(_m_node_gen_table)"
fi
# 把 gen 表展开成两个 bash 关联数组：单档位行 + 协议族→档位列表。
# 之后所有 helper 都只查内存，不再为每一行起 python/awk（性能实测差 10 倍）。
declare -A _M_NODE_GEN_ROWS=()
declare -A _M_NODE_FAMILY_IDS=()
if [[ -n "${_M_NODE_GEN_TABLE_CACHE:-}" ]]; then
  while IFS=$'\t' read -r _gi _gl _gr _gt _gm _gf; do
    [[ -n "$_gi" ]] || continue
    _M_NODE_GEN_ROWS["$_gi"]="$_gi"$'\t'"$_gl"$'\t'"$_gr"$'\t'"$_gt"$'\t'"$_gm"$'\t'"$_gf"
    _gfam="$(_m_node_family_of_mproto "$_gm")"
    [[ "$_gfam" == "vless" && "$_gr" == "1" ]] && _gfam="reality"
    [[ -n "$_gfam" ]] || continue
    _M_NODE_FAMILY_IDS["$_gfam"]+="${_M_NODE_FAMILY_IDS["$_gfam"]:+ }$_gi"
  done <<< "$_M_NODE_GEN_TABLE_CACHE"
fi

CMD="${1:-}"; shift || true

case "$CMD" in
  version)      cmd_version ;;
  capabilities) cmd_capabilities ;;
  status)
    role=""
    if [[ ${1:-} == "--role" ]]; then _need_value --role "$#" "${2:-}"; role="$2"; shift 2; fi
    cmd_status "${role:-}" ;;
  client)
    sub="${1:-}"; shift || true
    case "$sub" in
      list)   cmd_client_list ;;
      import) cmd_client_import "$@" ;;
      remove) cmd_client_remove "$@" ;;
      check)  cmd_client_check ;;
      apply)  cmd_client_apply ;;
      "")     _json_fail INVALID_ARGUMENT "缺少 client 子命令" "null" 2 ;;
      *)      _json_fail UNSUPPORTED "client $sub 未实现" "null" 3 ;;
    esac ;;
  server)
    sub="${1:-}"; shift || true
    case "$sub" in
      nodes) cmd_server_nodes ;;
      upgrade) cmd_server_upgrade "$@" ;;
      config)  # server config validate（只读校验：真的跑 mihomo -t -d conf）
               csub="${1:-}"; shift || true
               case "$csub" in
                 validate) cmd_server_config_validate "$@" ;;
                 "")       _json_fail INVALID_ARGUMENT "缺少 config 子命令（可用: validate）" "null" 2 ;;
                 *)        _json_fail UNSUPPORTED "server config $csub 未实现（可用: validate）" "null" 3 ;;
               esac ;;
      firewall)  # server firewall status/plan（只读：不写规则）
               fsub="${1:-}"; shift || true
               case "$fsub" in
                 status) cmd_server_firewall_status "$@" ;;
                 plan)   cmd_server_firewall_plan "$@" ;;
                 apply)  _json_fail UNSUPPORTED "server firewall apply 未实现（只读 plan/status 已提供；不写规则）" "null" 3 ;;
                 "")     _json_fail INVALID_ARGUMENT "缺少 firewall 子命令（可用: status, plan）" "null" 2 ;;
                 *)      _json_fail UNSUPPORTED "server firewall $fsub 未实现（可用: status, plan）" "null" 3 ;;
               esac ;;
      node)  # 外层已 shift 一次：此时 $1 才是 node 的子命令（草稿误用了 $2）。
             nsub="${1:-}"; shift || true
             case "$nsub" in
               create) cmd_server_node_create "$@" ;;
               schema) cmd_server_node_schema "$@" ;;
               remove) cmd_server_node_remove "$@" ;;
               export) cmd_server_node_export "$@" ;;
               set-endpoint) cmd_server_node_set_endpoint "$@" ;;
               "")     _json_fail INVALID_ARGUMENT "缺少 node 子命令（create|schema|remove|export）" "null" 2 ;;
               *)      _json_fail UNSUPPORTED "server node $nsub 未实现（可用: create|schema|remove|export|set-endpoint）" "null" 3 ;;
             esac ;;
      "")    _json_fail INVALID_ARGUMENT "缺少 server 子命令" "null" 2 ;;
      *)     _json_fail UNSUPPORTED "server $sub 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  ""|"-h"|"--help")
    echo "用法: kctl.sh {version|capabilities|status|client|server|service} ..." >&2
    [[ "$JSON" == "1" ]] && _json_fail INVALID_ARGUMENT "缺少命令" "null" 2
    exit 2 ;;
  *) _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3 ;;
esac
