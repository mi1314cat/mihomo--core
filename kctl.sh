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
#   kctl.sh server node create --proto <gen-id> [--port N] [--domain D] [--timeout S] [--json]
#   kctl.sh server node remove --name <片段名|tag> [--timeout S] [--json]
#   kctl.sh server node export [--name <片段名|listener 名>] [--json]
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
  [[ -d "$CONFIGD_DIR" || -f "$ROOT/src/server.sh" ]] && has_server="true"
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
  emit "$(python3 - "$role" "$has_client" "$has_server" "$SCHEMA" "$CLIENT_ROOT" "$CONFIGD_DIR" "$client_reason" \
                          "$has_configd" "$has_bin" "$has_pyyaml" "$u_ok" "$u_reason" <<'PY'
import json, sys
role, hc, hs, schema, croot, cdir, reason, hcd, hbin, hyaml, uok, ureason = sys.argv[1:13]
b = lambda s: s == "true"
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
                           "reason": None if b(hs) else "未安装服务端组件"},
    # create：编排 all.sh --only <proto> --quick --self-sign，上游零改动。
    # 协议名单直接读 all.sh 的 ALL_GEN_IDS，不维护第二份。
    "server.node.create": {"supported": True, "since": 1,
                           "note": "kctl 编排 all.sh --only --quick（上游零改动）；--proto 必填"},
    # remove：走单协议面板菜单 3（delete_config）+ m_sync_reload，仓库里只有
    # 这一条删除路径。vmess-*/ss 片段没有对应面板脚本 → 该节点返回 UNSUPPORTED(3)。
    "server.node.remove": {"supported": True, "since": 1,
                           "note": "编排 src/conf/<管理协议>.sh 面板菜单 3；vmess-*/ss 片段无面板脚本，返回 UNSUPPORTED"},
    # export：只读汇总 config.d/*.yaml（片段是唯一真源）+ config.yaml 里手工添加的
    # listener。只输出 name/protocol/port/config 四个字段，凭据永不进 JSON ——
    # 实现里还有一道密钥守卫（输出里一旦出现片段中的 uuid/psk/密码就整体失败）。
    "server.node.export": {"supported": e_ok, "since": 1 if e_ok else None,
                           "reason": e_reason,
                           "secrets_included": False,
                           "fields": ["name", "protocol", "port", "config"],
                           "note": "只读；secrets_included=false（不含 uuid/密码/私钥/证书私钥）；--name 按片段名或 listener 名筛选"},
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

cmd_server_node_create() {
  local proto="" port="" domain="" timeout=240
  while (( $# )); do
    case "$1" in
      --proto)   _need_value --proto "$#" "${2:-}";   proto="$2";   shift ;;
      --port)    _need_value --port "$#" "${2:-}";    port="$2";    shift ;;
      --domain)  _need_value --domain "$#" "${2:-}";  domain="$2";  shift ;;
      --timeout) _need_value --timeout "$#" "${2:-}"; timeout="$2"; shift ;;
      "") ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（create 支持 --proto/--port/--domain/--timeout）" "null" 2 ;;
    esac
    shift
  done

  local ids; ids="$(_m_node_gen_ids)"
  [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT "缺少 --proto（可用: $ids）" "null" 2
  local ok=0 p
  for p in $ids; do [[ "$p" == "$proto" ]] && { ok=1; break; }; done
  [[ $ok -eq 1 ]] || _json_fail INVALID_ARGUMENT "不支持的协议: $proto（all.sh gen 名单: $ids）" "null" 2

  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "端口必须是数字: $port" "null" 2
    [[ "$port" -ge 1024 && "$port" -le 65535 ]] || \
      _json_fail INVALID_ARGUMENT "端口必须在 1024-65535: $port" "null" 2
  fi
  if [[ -n "$domain" ]]; then
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] || \
      _json_fail INVALID_ARGUMENT "--domain 不是合法域名: $domain" "null" 2
  fi
  [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || \
    _json_fail INVALID_ARGUMENT "--timeout 必须是正整数: $timeout" "null" 2

  local allsh="$ROOT/src/conf/all.sh"
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件（无 $CONFIGD_DIR）" "null" 3
  [[ -f "$allsh" ]] || _json_fail UNSUPPORTED "找不到 $allsh（服务端组件未安装？）" "null" 3

  # 显式端口先自己判冲突：all.sh 的 next_port 在端口被占时**静默换随机端口**，
  # 不拦的话会"成功"创建一个不在调用方指定端口上的节点。
  if [[ -n "$port" ]] && _m_node_port_used "$port"; then
    _json_fail CONFLICT "端口 $port 已被占用（监听中或已有片段声明）" \
      "$(_m_node_errdata "$proto" "$port" 0 "")" 4
  fi

  # 记录创建前的片段清单（纯内存，不用临时文件 —— 也就没有 trap RETURN 的坑）
  local -a before after
  mapfile -t before < <(_m_node_frags)

  local env_range=""; [[ -n "$port" ]] && env_range="$port-$port"
  # --domain 的落点：Reality 系钉死 dest/SNI（--dest）；CDN 档位额外喂 CDN_DOMAIN。
  # 自签证书链路的 SNI 由 all.sh 自己生成，--domain 不参与（见报告"已知限制"）。
  local cdn_dom=""
  case "$proto" in cdn-*|xhttp-cdn) cdn_dom="$domain" ;; esac
  local -a args=(bash "$allsh" --only "$proto" --quick --self-sign)
  [[ -n "$domain" ]] && args+=(--dest "$domain")

  # all.sh 里有些生成器默认关着（要靠显式开关才开）。调用方点名要它时替它
  # 打开 —— 都是 all.sh 文件头文档化的开关，不是改上游。vmess/ss 另有
  # "没有单协议面板"的问题：能建，但 remove 会明确报 UNSUPPORTED。
  _m_node_gate_env() {  # $1=proto → 形如 ALL_MKCP=1（空=不需要开关）
    case "$1" in
      vmess-mkcp|vmess-mekya)                      printf 'ALL_MKCP=1' ;;
      vmess-reality|vmess-grpc|cdn-m-ws|cdn-m-grpc) printf 'ALL_VMESS=1' ;;
      cdn-v-grpc|cdn-t-grpc)                       printf 'ALL_CDN_GRPC=1' ;;
      ss)                                          printf 'ALL_PLAIN=1' ;;
      *)                                           printf '' ;;
    esac
  }

  local gate; gate="$(_m_node_gate_env "$proto")"
  local -a genv=( SRV_ROOT="$ROOT" CONF_DIR="$CONFIGD_DIR" OUT_DIR="$ROOT/out"
                  ALL_PORT_RANGE="$env_range" ALL_CERT_MODE=self
                  NO_SHARE="${NO_SHARE:-1}" CDN_DOMAIN="$cdn_dom" )
  [[ -n "$gate" ]] && genv+=("$gate")

  local out rc
  out="$( cd "$ROOT" && env "${genv[@]}" timeout "$timeout" "${args[@]}" 2>&1 )"; rc=$?

  mapfile -t after < <(_m_node_frags)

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
      "$(_m_node_errdata "$proto" "$port" "$rc" "")" "$exitc"
  fi

  local frag="$CONFIGD_DIR/$created"
  [[ -f "$frag" ]] || _json_fail INTERNAL "片段 $created 未落盘" \
    "$(_m_node_errdata "$proto" "$port" "$rc" "$created")" 1

  # 真实端口从片段里回填（--quick 自动分配时这是唯一真源）。端口可能是
  # "数字" 或 "起-止"（Mieru 区间），统一交给 python 解析。
  local payload
  payload="$(python3 - "$frag" "$created" "$proto" <<'PY'
import json, re, sys
frag, created, proto = sys.argv[1:4]
port = None
try:
    with open(frag, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = re.match(r'^\s*port:\s*"?([0-9]+)', line)
            if m:
                port = int(m.group(1)); break
except OSError:
    pass
print(json.dumps({
    "kernel": "mihomo",
    "node": created[:-5] if created.endswith(".yaml") else created,
    "protocol": proto,
    "port": port,
    "config": frag,
}, ensure_ascii=False))
PY
)"
  local real_port
  real_port="$(printf '%s' "$payload" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("port"))' 2>/dev/null)"
  if [[ -z "$real_port" || "$real_port" == "None" ]]; then
    _json_fail INTERNAL "片段 $created 里读不到 port，无法回填真实端口" \
      "$(_m_node_errdata "$proto" "$port" "$rc" "$created")" 1
  fi
  if [[ -n "$port" && "$real_port" != "$port" ]]; then
    # 契约要求 --port 精确命中；没命中就如实报冲突（节点已按 real_port 建出，
    # data 里带回去，调用方可以 remove 掉）。
    _json_fail CONFLICT "端口 $port 未能占用，all.sh 实际分配到 $real_port（节点 $created 已按 $real_port 创建）" \
      "$(printf '{"protocol":"%s","requested_port":%s,"actual_port":%s,"node":"%s"}' \
          "$proto" "$port" "$real_port" "${created%.yaml}")" 4
  fi

  # 起来了没有：片段落盘 ≠ 生效。用 merge 的产物 conf/config.yaml 复核一遍
  # （all.sh 末尾的 m_sync_reload 负责合并+严格校验+重载；它失败会回滚并退出 1）。
  local chk
  chk="$(_m_node_sync_check)"
  local missing
  missing="$(printf '%s' "$chk" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d.get("missing") or []))' 2>/dev/null)"
  if [[ "${missing:-0}" != "0" ]]; then
    _json_fail INTERNAL "节点片段已写入但未合并进 conf/config.yaml（m_sync_reload 未生效）" \
      "$(printf '{"node":"%s","port":%s,"missing":%s}' "${created%.yaml}" "$real_port" \
          "$(printf '%s' "$chk" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("missing") or [], ensure_ascii=False))' 2>/dev/null || printf '[]')"
        )" 1
  fi

  emit "$payload" "created"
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
  local payload="3\n$idx\n"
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
# 用户原话：「更新内核导致无法运行 → 自动回退 → 明确告诉我是更新导致的 →
# 有日志 → Web 能看到」。所以这条命令的价值不在"换个二进制"，而在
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
      node)  # 外层已 shift 一次：此时 $1 才是 node 的子命令（草稿误用了 $2）。
             nsub="${1:-}"; shift || true
             case "$nsub" in
               create) cmd_server_node_create "$@" ;;
               remove) cmd_server_node_remove "$@" ;;
               export) cmd_server_node_export "$@" ;;
               "")     _json_fail INVALID_ARGUMENT "缺少 node 子命令（create|remove|export）" "null" 2 ;;
               *)      _json_fail UNSUPPORTED "server node $nsub 未实现（可用: create|remove|export）" "null" 3 ;;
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