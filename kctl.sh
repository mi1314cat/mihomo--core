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
#   kctl.sh service status|start|stop|restart [--json]
#
# --json 语义（V-35 修：此前这里解析了 flag 却**什么都不做**，属空操作）：
#   不加 --json  → 给人读的摘要（stdout 每行 key: value，复杂结构原样 JSON）
#   加了 --json  → 给机器读的单行 JSON（schema 见 cmd_capabilities）
#   **要解析 JSON 的调用方必须显式传 --json。** 两种模式退出码完全一致，
#   只判退出码的调用方无需改动。
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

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
  ROLE="$role"
  # V-36：reason 不再硬编码"未安装客户端组件"。审核指出：client.* 被拒的真实
  # 原因可能是"客户端根是服务端布局"，而调用方拿到的 reason 却是"没装客户端"，
  # 于是在错的方向上排查。这里复用 _client_unavailable_reason —— 与真正拦住
  # client.* 的是同一句话（同源）。可用时该参数不会被输出。
  local client_reason; client_reason="$(_client_unavailable_reason)"
  emit "$(python3 - "$role" "$has_client" "$has_server" "$SCHEMA" "$CLIENT_ROOT" "$CONFIGD_DIR" "$client_reason" <<'PY'
import json, sys
role, hc, hs, schema, croot, cdir, reason = sys.argv[1:8]
b = lambda s: s == "true"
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
    "server.node.create": {"supported": False, "reason": "协议脚本为交互式，需上游参数化"},
    "server.node.remove": {"supported": False, "reason": "需上游 node.sh delete <tag> 接入"},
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

# ------------------------------------------------------------------ server nodes
cmd_server_nodes() {
  ROLE=server
  [[ -d "$CONFIGD_DIR" ]] || _json_fail UNSUPPORTED "未安装服务端组件 (无 config.d)" "null" 3
  python3 - "$CONFIGD_DIR" <<'PY' > /tmp/.kctl-sn.$$
import json, os, sys, glob, re
cdir = sys.argv[1]
nodes = []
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
            for pr in (doc.get("proxies") or []):
                if isinstance(pr, dict):
                    nodes.append({"name": pr.get("name"), "type": pr.get("type"), "file": name})
    else:
        txt = open(p, encoding="utf-8", errors="replace").read()
        # 简易：按 - name: 行提取
        for m in re.finditer(r'^\s*-\s*name\s*:\s*(.+)$', txt, re.M):
            nodes.append({"name": m.group(1).strip().strip('"\''), "type": "", "file": name})
print(json.dumps({"node_count": len(nodes), "nodes": nodes}, ensure_ascii=False))
PY
  local out; out="$(cat /tmp/.kctl-sn.$$ 2>/dev/null)"; rm -f /tmp/.kctl-sn.$$
  [[ -z "$out" ]] && out='{"node_count":0,"nodes":[]}'
  emit "$out" "ok"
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
      node)  _json_fail UNSUPPORTED "server node create/remove 需要上游协议脚本参数化" "null" 3 ;;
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