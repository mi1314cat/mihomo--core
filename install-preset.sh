#!/usr/bin/env bash
# =============================================================
# install-preset.sh —— mihomo--core 的「无交互预设安装」
#
# 给 PCC / 终端 / CI 用：一条命令、带参数、可 -f 喂默认值文件，stdout 只出
# 一个 JSON 信封（schema 1，与 kctl.sh 同一套）。契约：
#   handoff/_tasks/20261214-pcc-presets/output/CONTRACT-install-preset.md
#
# 用法:
#   install-preset.sh [-f FILE] [--preset NAME] [--proto P] [--port N] [--domain D]
#                     [--tag-prefix S] [--tier loopback|public] [--count N]
#                     [--cdn none|auto|nginx|argo] [--cdn-fallback fail|skip]
#                     [--cert-path FILE --key-path FILE] [--on-exist reuse|recreate]
#                     [--cdn-remove SLUG]
#                     [--profile NAME [--include-internal] | --list-profiles]
#                     [--dry-run] [--json] [--force] [-h|--help]
#
# 优先级：命令行参数 > -f FILE > presets/defaults.conf > 脚本内建默认
#
# ★★★ 最重要的一条：**本脚本不生成任何内核配置** ★★★
#
#   配置生成的唯一真源是 `kctl.sh server node create`（它自己编排
#   src/conf/all.sh --quick，并回读落盘 YAML 复核）。本脚本只做四件事：
#     ① 默认值 + 参数解析（+ 协议名→档位名解析，也走 kctl 的 schema 回执）
#     ② 编排（循环建 N 个 / 幂等复用 / 失败逐个记账）
#     ③ 入口（--cdn nginx 写 Nginx 片段并 reload；--cdn argo 只声明意图；
#        --cdn auto 只读探测，有可用 nginx+受信证书才选 nginx，否则 none，
#        绝不安装 nginx/Argo、不登录不建隧道）
#     ④ 回执（统一信封 + 退出码）
#   一旦在这里手拼 YAML/JSON 配置，就会出现第二份真源 —— 那正是本项目
#   历史上 10+ 次事故的共同形状（面板全绿、节点连不上）。
#
# 关于「协议名 vs 档位名」（最容易写错，所以单独说）:
#   capabilities 的 server.node.create.protocols = [vless reality hysteria2 tuic]
#   是**协议名**；all.sh 吃的是**档位名**（gen id，共 28 个：vless-ws /
#   reality / tuicv5 / xhttp-cdn / trojan-tls …）。两者的映射**只在 kctl 里
#   有一份**（_m_node_proto_alias）。本脚本不抄第二份：`--proto vless` 时先
#   `kctl server node schema --proto vless --json` 读回 `.data.gen`（= vless-ws），
#   再拿这个档位名去 create（回执里的 proto_alias 就是它）。
#   回执：data.nodes[].proto 给**协议名**，data.nodes[].profile 给**档位名**。
#
# 关于 `--profile`（契约 §10：一次装**一整套组合**，不是一次一个档位）:
#   --profile recommended        按 presets/profiles.conf 的组合逐档安装（默认档）
#   --profile minimal|full|MINE  两个内置档 + full + 用户自己加的自定义档
#   --list-profiles              列出所有 profile 及其组合（协议名 + 档位名并排）
#   --include-internal           把 PROFILE_INTERNAL（socks/http 这类内部档）也并进来
#
#   · 与 --preset / --proto **互斥**：同时给 → 退出码 2。一个是"装一整套"，
#     一个是"装一个档位"，混着给没法说清要哪个（契约 §10.1 最后一句）。
#   · 组合清单的唯一真源是 presets/profiles.conf —— 本脚本只读它，
#     不在代码里内建第二份（两份真源必然互相漂，那是本项目 10+ 次事故的形状）。
#   · 逐档**串行**，逐节点 ok/err；某档在本机装不了（缺真证书 / 内核不支持该协议）
#     → 进 data.skipped[]（带原因），**不整单失败**（契约 §10.1：
#     "退出码 0 但 data.skipped[]>0"）。别的错（端口冲突/超时/参数错）照常非 0。
#   · 组合里的 @loopback / @public 后缀 = 该档的建议监听形态（见 profiles.conf 头注）；
#     用户显式给了 --tier（或 -f 里写了 TIER）时以用户为准，后缀不生效。
#
# 关于 tier=loopback:
#   kctl create 现在有 listen_addr 字段（写 all.sh 的 ALL_LISTEN_ADDR，生成后
#   由 m_apply_listen_addr 注入并回读校验），但本脚本的 --tier 仍沿用既有契约：
#   create 之后把片段里那一行 listen 改成 127.0.0.1，再走**内核自己的**
#   m_sync_reload（merge.py → validate.py → mihomo -t → reload，src/lib/env.sh）
#   落地。回执写 listen_patched=true 并给 warning —— 不假装这是内核的某个档位。
#
# 退出码（契约 §5）:
#   0 成功 ｜ 2 参数错误 ｜ 3 不支持（缺依赖/内核未装/本机无 nginx）
#   4 冲突（端口占用/片段重名/nginx server_name 重名）
#   6 需要人工介入（证书/域名缺失、nginx -t 失败、备份失败）
#   另有 1 = 内部错（契约未定义；与 kctl 的 INTERNAL 一致），只为"任何一步
#   失败退出码必须非 0"这条服务，不会用它表示"部分成功"。
#
# 不接管系统：不装 nginx、不改 iptables/防火墙、不写 shell rc、不起
# cloudflared。--cdn nginx 只写带 `# pcc-managed:` 标记的
# `conf.d/pcc-<slug>.conf`（绝不改删别人的文件），且 nginx -t 通过才 reload。
# =============================================================
set -uo pipefail

SCHEMA=1
PROJECT=mihomo

# 预先初始化所有会出现在回执/失败信封里的变量。
# 为什么：本脚本开着 `set -u`，而"参数错"这类失败发生在任何赋值之前 ——
# 不预置就会变成 `P_VER: unbound variable`，退出码被 bash 改成 1，契约要求的
# "未知参数 → 退 2" 直接失效（实测踩到，所以留这条注释）。
P_VER=""
P_ROLE="server"
P_TIER=""
P_PORT=""
P_DOMAIN=""
P_TAG=""
P_COUNT=""
P_CDN=""
P_ONEXIST=""
P_NGMODE=""
P_NGCERT=""
P_NGKEY=""
P_SELFSIGN=""
P_DEST=""
P_FP=""
P_ENC=""
P_PRESET=""
P_PRESET_INPUT=""
P_PROTO=""
P_PROFILE=""
P_PROTOS=""
P_SELECT=""
P_PARAMS=""
P_SERVICE="untouched"
P_NG_HOST="none"
P_NG_SNIPPET=""
P_NG_EXISTING=""
P_NG_UPSTREAM=""
P_NG_HTTP=""
P_NG_APPLIED="false"
P_NG_REASON=""
P_LISTEN_PATCHED="0"
# ---- --profile（契约 §10）：一次装一整套组合 ----
P_PROFILE_SET=""          # 选中的 profile 名（minimal / recommended / full / 自定义）
P_INCLUDE_INTERNAL=0      # --include-internal：把 PROFILE_INTERNAL 并进来
CLI_LIST_PROFILES=0       # --list-profiles：只列组合，什么都不装
PROFILE_MEMBERS=()        # 展开后的成员（档位名，可能带 @public/@loopback 后缀）
TIER_EXPLICIT=0           # 用户**显式**给了 tier（命令行或 -f）→ 成员后缀不生效
PROFILES_FILE=""          # 组合清单真源路径（presets/profiles.conf）
PCC_SKIP_WHY=""           # 最近一次"本机装不了"的原因（进 skipped[]）
declare -A PROFILE_DEF=() # PROFILE_<名字> / PROFILE_<名字>_DESC → 值
PROFILE_DEF_ORDER=()      # 定义顺序（--list-profiles 按它输出，不按 hash 顺序）
PROFILE_KIND="tcp"
P_TAGBASE="pcc"
P_TABLE=""
PCC_ALL_META=""
PCC_ALL_META_DONE=0
NG_FAIL_CODE=""
NG_FAIL_MSG=""
NG_FAIL_RC=""
CLI_FILE=""
CLI_REMOVE_SLUG=""
DRY_RUN=0
CLI_FORCE=0

# -------------------------------------------------------------
# 路径发现：脚本自己所在目录优先，其次标准安装位置。
#
# 与 kctl.sh 同一套路（它已经是"装在安装根"的脚本），所以本脚本既能在仓库
# 检出里跑（此时 create 会因为没装服务端而如实退 3），也能在
# /root/catmi/mihomo 里跑。测试可用 PRESET_ROOT 显式钉住根目录。
# -------------------------------------------------------------
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT=""
if [[ -n "${PRESET_ROOT:-}" ]]; then
    ROOT="$PRESET_ROOT"
elif [[ -n "${MIHOMO_ROOT:-}" ]]; then
    ROOT="$MIHOMO_ROOT"
elif [[ -n "${SRV_ROOT:-}" ]]; then
    ROOT="$SRV_ROOT"
else
    for _c in "$SELF_DIR" /root/catmi/mihomo /opt/mihomo /usr/local/mihomo; do
        [[ -f "$_c/kctl.sh" ]] && { ROOT="$_c"; break; }
    done
    [[ -z "$ROOT" ]] && ROOT="$SELF_DIR"
fi
KCTL="$ROOT/kctl.sh"
CONFD="$ROOT/conf/config.d"

# -------------------------------------------------------------
# 输出：人类日志一律 stderr；stdout 在 --json 时**只有一个 JSON 对象**。
# 契约 §3/§4 的硬要求（PCC 直接 json.loads(stdout)）。
# -------------------------------------------------------------
JSON=0
for _a in "$@"; do [[ "$_a" == "--json" ]] && JSON=1; done

pcc_log()  { printf '%s\n' "$*" >&2; }
pcc_warn() { printf 'WARN: %s\n' "$*" >&2; }
pcc_err()  { printf 'ERROR: %s\n' "$*" >&2; }
# 只在该说话的时候说（--json 时人类摘要会污染 stdout）
pcc_say()  { [[ "$JSON" == "1" ]] && return 0; printf '%s\n' "$*"; }

pcc_usage() {
    # 只打文件头那段**连续注释**。原来写死 `sed -n '2,90p'`，头部一加行就会把
    # 后面的代码行（`set -uo pipefail`、`P_SELFSIGN=""` …）一起当用法打出来
    # （--help 输出里真的能看到那些行）。改成"遇到第一行非注释就停"。
    awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]:-$0}"
}

# 临时件（回执用的 TSV）。trap 里删，任何退出路径都不留垃圾。
NODE_TSV="$(mktemp)"
WARN_TSV="$(mktemp)"
SKIP_TSV="$(mktemp)"    # 契约 §10.2 的 skipped[]：只收"本机装不了"的档位
NODE_CTX="$(mktemp)"
PCC_ERRF="$(mktemp)"
# pcc_json_get 的 python 程序**必须落在文件里**，不能写成 `python3 - <<'PY'`：
# 那种写法让 python 从 stdin 读程序，管道喂进来的 JSON 就被吞掉了（实测踩到：
# 每个回执都解析失败，脚本一路报"kctl version 跑不通"）。
PCC_JGET="$(mktemp)"
cat > "$PCC_JGET" <<'JGET_PY'
import json, sys
path = [x for x in sys.argv[1].split("/") if x]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(3)
for k in path:
    if isinstance(d, list):
        try:
            d = d[int(k)]
        except Exception:
            raise SystemExit(4)
    elif isinstance(d, dict):
        if k not in d:
            raise SystemExit(4)
        d = d[k]
    else:
        raise SystemExit(4)
if d is None:
    raise SystemExit(5)
if isinstance(d, bool):
    print("true" if d else "false")
elif isinstance(d, (list, tuple)):
    for x in d:
        print(x if not isinstance(x, (dict, list)) else json.dumps(x, ensure_ascii=False))
elif isinstance(d, dict):
    print(json.dumps(d, ensure_ascii=False))
else:
    print(d)
JGET_PY
cleanup_tmp() { rm -f "$NODE_TSV" "$WARN_TSV" "$SKIP_TSV" "$NODE_CTX" "$PCC_ERRF" "$PCC_JGET" 2>/dev/null; }
trap cleanup_tmp EXIT

# =============================================================
# 一、JSON 工具
#
# 读 kctl 回执用 pcc_json_get（路径用 / 分隔 —— 键名里有点，例如
# "server.node.create"，用 . 分隔会切错）。写回执用 python3 组装：手拼
# JSON 迟早被引号/中文/换行打破，本项目已有充分教训。
# =============================================================
pcc_json_get() {  # $1=路径(a/b/c) ; stdin=JSON ; stdout=标量或逐行数组
    python3 "$PCC_JGET" "$1" 2>/dev/null
}

# 失败信封。$3 = data 的 JSON 片段（调用方构造，保证合法），$4 = 退出码。
pcc_fail() {  # <code> <message> <data-json|null> <exit>
    local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
    if [[ "$JSON" == "1" ]]; then
        P_CODE="$code" P_MSG="$msg" P_DATA="$data" P_VER="$P_VER" \
        python3 - <<'PY'
import json, os, sys
raw = os.environ.get("P_DATA") or "null"
try:
    data = json.loads(raw) if raw != "null" else None
except Exception:
    data = None
meta = {"schema": 1, "project": "mihomo"}
if os.environ.get("P_VER"):
    meta["project_version"] = os.environ["P_VER"]
sys.stdout.write(json.dumps({
    "ok": False, "code": os.environ.get("P_CODE", "INTERNAL"),
    "message": os.environ.get("P_MSG", ""), "data": data, "meta": meta,
}, ensure_ascii=False) + "\n")
PY
    else
        pcc_err "[$code] $msg"
        [[ -n "$data" && "$data" != "null" ]] && pcc_err "detail: $data"
    fi
    exit "$rc"
}

# =============================================================
# 二、默认值：三层 KV（defaults.conf / -f / CLI）+ 内建默认
#
# 契约 §2 要求默认值文件是"可 source 的纯 KV"。本脚本**只解析不 source**
# （更安全：文件里写命令也不会被执行），但会拒绝非 KV 行 —— 免得用户写了
# 一段 shell 以为会生效。
#
# 三层各自存成 V_<layer>_<KEY>，取值按层覆盖。层优先级（契约 §2）：
#   CLI(c) > -f(f) > presets/defaults.conf(d) > 内建
# 同层内 PROTO 比 PRESET 更具体：某层只要给了 PROTO 就用它，只有 PROTO
# 为空才用该层 PRESET。这样 `--preset reality` 能压过默认值文件里的
# `PROTO=vless`（CLI 层高于文件层），而不是被反压。
# =============================================================
PCC_KEYS="PRESET PROFILE PROTO TIER PORT DOMAIN TAG_PREFIX COUNT CDN_MODE ON_EXIST \
NGINX_MODE NGINX_CERT NGINX_KEY SELF_SIGN REALITY_DEST CLIENT_FP ENC \
CDN_FALLBACK CERT_PATH KEY_PATH"

pcc_key_allowed() {
    local k
    for k in $PCC_KEYS; do [[ "$k" == "$1" ]] && return 0; done
    return 1
}

pcc_load_layer() {  # $1=层(d|f) $2=文件
    local layer="$1" file="${2:-}" line key val ln=0
    [[ -n "$file" && -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        ln=$((ln + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            pcc_err "默认值文件 $file 第 $ln 行不是 KV：$line"
            pcc_err "只允许大写变量赋值与注释（契约 §2：不许出现命令）"
            exit 2
        fi
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
            val="${BASH_REMATCH[1]}"
        fi
        # PROFILE_* 是**组合清单**的键（契约 §10），不是"参数"：它走 pcc_def_set
        # 的分层覆盖（profiles.conf < defaults.conf < -f），不进默认值 KV 层。
        # 这样用户能 `-f my.conf` 里加一个 PROFILE_MINE="..."（契约 §10.3 末行）。
        if [[ "$key" == PROFILE_* ]]; then
            pcc_def_set "$key" "$val"
            continue
        fi
        if ! pcc_key_allowed "$key"; then
            pcc_warn "忽略未知键 $key（$file:$ln）—— 可用: $PCC_KEYS（组合清单键另见 PROFILE_*）"
            continue
        fi
        printf -v "V_${layer}_${key}" '%s' "$val"
    done < "$file"
    return 0
}

# 环境变量层的白名单：只放**名字唯一、不会被别的程序占用**的键。
# PORT / DOMAIN / PROTO 这类通用名**不读环境变量** —— 生产机的 shell 里
# 随时可能有同名变量，读了就是"配置随环境漂"。CDN 三个键（NGINX_MODE/
# NGINX_CERT/NGINX_KEY）足够特殊，既能被 CI/测试驱动，又不会误伤。
PCC_ENV_KEYS="NGINX_MODE NGINX_CERT NGINX_KEY"

pcc_load_env() {
    local k v
    for k in $PCC_ENV_KEYS; do
        v="${!k:-}"
        [[ -n "$v" ]] && printf -v "V_e_${k}" '%s' "$v"
    done
    return 0
}

# -------------------------------------------------------------
# 组合清单（presets/profiles.conf，契约 §10）：`--profile` 的成员表真源。
#
# 与默认值一样**只解析不 source**。同一个 PROFILE_<名字> 可以在三处定义，
# 按优先级覆盖：presets/profiles.conf(p) < defaults.conf(d) < -f 文件(f)。
# 值 = 逗号分隔的**档位名**（src/conf/all.sh 的 gen id），可选 @public/@loopback。
#
# 为什么不在脚本里内建一份组合表：契约 §10.1 明确要求组合写在内核仓库里、
# 由 `--list-profiles` 输出、PCC 只读不写（§10.4）。留在代码里就又变成两份真源。
# -------------------------------------------------------------
pcc_def_set() {  # $1=键 $2=值（后写的覆盖先写的 = 高优先级层）
    local k="$1"
    [[ "$k" == PROFILE_* ]] || return 0
    [[ -z "${PROFILE_DEF[$k]+x}" ]] && PROFILE_DEF_ORDER+=("$k")
    PROFILE_DEF["$k"]="$2"
    return 0
}

pcc_load_profiles() {  # $1=文件（不存在就跳过，由调用方决定算不算错）
    local file="${1:-}" line key val ln=0
    [[ -n "$file" && -f "$file" ]] || return 0
    PROFILES_FILE="$file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        ln=$((ln + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
            pcc_err "组合清单 $file 第 $ln 行不是 KV：$line"
            pcc_err "只允许大写变量赋值与注释（契约 §10.1：组合清单是纯 KV）"
            exit 2
        fi
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
            val="${BASH_REMATCH[1]}"
        fi
        case "$key" in
            PROFILE_*) pcc_def_set "$key" "$val" ;;
            *) pcc_warn "忽略组合清单里的未知键 $key（$file:$ln）—— 只认 PROFILE_*" ;;
        esac
    done < "$file"
    return 0
}

# 名字 → 键：minimal / MINIMAL / PROFILE_MINIMAL 三种写法都收
pcc_profile_key() {
    local n="$1"
    n="${n#PROFILE_}"
    n="${n#profile_}"
    printf 'PROFILE_%s' "$(printf '%s' "$n" | tr 'a-z' 'A-Z')"
}

pcc_profile_names() {  # stdout=已定义的档名（小写、空格分隔、按定义顺序）
    local k out=""
    for k in ${PROFILE_DEF_ORDER[@]+"${PROFILE_DEF_ORDER[@]}"}; do
        [[ "$k" == *_DESC ]] && continue
        out="${out}${k#PROFILE_}"$'\n'
    done
    printf '%s' "$out" | tr 'A-Z' 'a-z' | awk 'NF{print}' | tr '\n' ' '
}

pcc_kind_of() {  # $1=档位 → 传输类别（只用来给代码分支/回执归类，不参与生成）
    case "$1" in
        *grpc*)  printf 'grpc' ;;
        *xhttp*) printf 'xhttp' ;;
        *ws*)    printf 'ws' ;;
        *)       printf 'tcp' ;;
    esac
}

pcc_member_tier() {  # $1=成员（可能带 @public/@loopback）→ 该成员生效的监听档位
    local m="$1" t=""
    [[ "$m" == *@* ]] && t="${m##*@}"
    # 用户**显式**给了 tier（命令行或 -f）→ 一律听用户的，成员后缀不生效。
    # 没显式：有后缀用后缀，没后缀跟随全局 TIER（defaults.conf / 内建）。
    (( TIER_EXPLICIT )) && t="$P_TIER"
    [[ -z "$t" ]] && t="$P_TIER"
    printf '%s' "$t"
}

pcc_member_name() {  # $1=成员 → 去掉 @tier 后缀的纯档位名
    printf '%s' "${1%%@*}"
}

# 契约 §10.1：把 presets/profiles.conf 里那一行展开成成员数组，并做全部前置校验
# （名字认不认识、成员写法、--port 冲突、--include-internal）。**动手之前**做完。
pcc_resolve_profile_members() {
    local key members tok n=0 IFS2 intern
    key="$(pcc_profile_key "$P_PROFILE_SET")"
    members="${PROFILE_DEF[$key]:-}"
    if [[ -z "$members" ]]; then
        pcc_err "--profile 不认识这一档：$P_PROFILE_SET"
        pcc_err "可用: $(pcc_profile_names)"
        pcc_err "组合真源: ${PROFILES_FILE:-$SELF_DIR/presets/profiles.conf（不存在）}"
        pcc_fail INVALID_ARGUMENT \
            "--profile 不认识：$P_PROFILE_SET（可用: $(pcc_profile_names)）" \
            "{\"field\":\"profile\",\"value\":\"${P_PROFILE_SET//\"/}\"}" 2
    fi
    PROFILE_MEMBERS=()
    local IFS=','
    for tok in $members; do
        tok="${tok//[[:space:]]/}"
        [[ -z "$tok" ]] && continue
        if [[ ! "$tok" =~ ^[A-Za-z0-9._-]+(@(loopback|public))?$ ]]; then
            pcc_fail INVALID_ARGUMENT \
                "profile $P_PROFILE_SET 里的成员写法不合法：$tok（只允许 档位名 或 档位名@loopback|@public）" \
                "{\"field\":\"profile\",\"member\":\"${tok//\"/}\"}" 2
        fi
        PROFILE_MEMBERS+=("$tok")
    done
    unset IFS
    n=${#PROFILE_MEMBERS[@]}
    (( n == 0 )) && pcc_fail INVALID_ARGUMENT \
        "profile $P_PROFILE_SET 是空的：${PROFILES_FILE:-profiles.conf} 里那一行没有任何档位" \
        "{\"field\":\"profile\",\"value\":\"$P_PROFILE_SET\"}" 2

    if (( P_INCLUDE_INTERNAL )); then
        intern="${PROFILE_DEF[PROFILE_INTERNAL]:-}"
        if [[ -z "$intern" ]]; then
            pcc_warn "--include-internal：PROFILE_INTERNAL 是空的（本内核 28 个 gen 档位里没有 socks/http 生成器），等于没加"
        else
            local -a extra=()
            IFS2=","
            IFS="$IFS2" read -r -a extra <<< "$intern"
            for tok in ${extra[@]+"${extra[@]}"}; do
                tok="${tok//[[:space:]]/}"
                [[ -n "$tok" ]] && PROFILE_MEMBERS+=("$tok")
            done
            pcc_log "--include-internal：并入 PROFILE_INTERNAL 的 ${#extra[@]} 个档位"
        fi
    fi
    n=${#PROFILE_MEMBERS[@]}

    # 一套里有多个档位，端口必须由内核逐个分配：--port 在 profile 模式下没有意义
    if [[ -n "$P_PORT" ]]; then
        pcc_fail INVALID_ARGUMENT \
            "--profile 模式不能用 --port/PORT（一套 $P_PROFILE_SET 有 $n 个档位，每个档位的端口由内核自己分配）" \
            '{"field":"port"}' 2
    fi
    if (( P_COUNT > 1 )); then
        pcc_warn "--profile 模式下 COUNT=$P_COUNT 被忽略：一档一个节点（要多个请对单个档位用 --preset + --count）"
        P_COUNT=1
    fi
    pcc_log "profile $P_PROFILE_SET：$n 个档位（$(pcc_member_name "${PROFILE_MEMBERS[*]}")）"
    return 0
}

pcc_skip_reason() {  # $1=kctl code $2=message → 0=这是"本机装不了"，该进 skipped[]
    local code="${1:-}" msg="${2:-}"
    PCC_SKIP_WHY=""
    [[ "$code" == "UNSUPPORTED" ]] || return 1
    [[ -z "$msg" ]] && msg="kctl 报 UNSUPPORTED 但没给原因"
    msg="${msg#创建失败：}"
    [[ ${#msg} -gt 200 ]] && msg="${msg:0:200}…"
    PCC_SKIP_WHY="$msg"
    return 0
}

pcc_get() {  # $1=KEY ；stdout=值，全层都没设时返回 1
    # 层优先级（契约 §2 + 环境变量垫在最底下）：
    #   命令行(c) > -f(f) > presets/defaults.conf(d) > 环境变量(e) > 内建默认
    local key="$1" layer var
    for layer in c f d e; do
        var="V_${layer}_${key}"
        if [[ -n "${!var:-}" ]]; then printf '%s' "${!var}"; return 0; fi
    done
    return 1
}

# 统一证书预检（vendored cert_preflight.py：与 PCC/xray/sing-box 同一份规则）。
pcc_cert_profile() {
    case "$P_CDN" in
        nginx) printf 'nginx' ;;
        argo)  printf 'argo' ;;
        *)     printf 'direct' ;;
    esac
}
pcc_cert_preflight() { # <profile> → stdout JSON
    python3 "$SELF_DIR/src/lib/cert_preflight.py" \
        --cert "$P_CERT_PATH" --key "$P_KEY_PATH" --domain "$P_DOMAIN" \
        --profile "$1"
}
pcc_cert_require() { # <profile>
    [[ -n "$P_CERT_PATH" ]] || {
        if [[ "$1" == "nginx" && -z "$P_NGCERT" ]]; then
            pcc_fail CERT_MISSING "--cdn nginx 需要 --cert-path/--key-path（或 NGINX_CERT/NGINX_KEY）" \
                '{"field":"cert_path"}' 6
        fi
        return 0
    }
    local out code reason
    out="$(pcc_cert_preflight "$1")" || {
        code="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("code") or "CERT_INVALID")
except Exception: print("CERT_INVALID")' "$out")"
        reason="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("reason") or "")
except Exception: print("")' "$out")"
        pcc_fail CERT_INVALID "证书预检失败 [$code]：$reason" '{"field":"cert_path"}' 6
    }
    python3 - "$out" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(0)
for w in (d.get("warnings") or []):
    print("  [WARN] " + str(w), file=sys.stderr)
PY
}

# =============================================================
# 三、参数解析
#
# 未知参数：契约 §3 要求 **stderr 一行 `unknown arg: --xxx` + 退出码 2**，
# 且 --json 时 stdout 给错误信封。**不许静默忽略** —— 忽略一个 --tier 会让
# 用户以为自己设了公网监听，实际还在环回上。
# =============================================================
need_value() {  # $1=选项 $2=剩余个数 $3=值
    if (( ${2:-0} < 2 )) || [[ -z "${3:-}" ]]; then
        pcc_err "参数 $1 缺少值"
        pcc_fail INVALID_ARGUMENT "参数 $1 缺少值（用法: $1 <VALUE>）" \
            "{\"field\":\"${1#--}\"}" 2
    fi
}

# 预先把 --opt=value 拆成两段（契约只写空格形式，两者都收没坏处）
_pa=()
for _a in "$@"; do
    if [[ "$_a" == --*=* ]]; then _pa+=("${_a%%=*}" "${_a#*=}"); else _pa+=("$_a"); fi
done
set -- ${_pa[@]+"${_pa[@]}"}

CLI_FILE=""
CLI_REMOVE_SLUG=""
DRY_RUN=0
CLI_FORCE=0
while (( $# )); do
    case "$1" in
        -h|--help)     pcc_usage; exit 0 ;;
        -f)            need_value -f "$#" "${2:-}";          CLI_FILE="$2"; shift ;;
        --preset)      need_value --preset "$#" "${2:-}";     printf -v V_c_PRESET '%s' "$2"; shift ;;
        --proto)       need_value --proto "$#" "${2:-}";      printf -v V_c_PROTO '%s' "$2"; shift ;;
        --port)        need_value --port "$#" "${2:-}";       printf -v V_c_PORT '%s' "$2"; shift ;;
        --domain)      need_value --domain "$#" "${2:-}";     printf -v V_c_DOMAIN '%s' "$2"; shift ;;
        --tag-prefix)  need_value --tag-prefix "$#" "${2:-}"; printf -v V_c_TAG_PREFIX '%s' "$2"; shift ;;
        --tier)        need_value --tier "$#" "${2:-}";       printf -v V_c_TIER '%s' "$2"; shift ;;
        --count)       need_value --count "$#" "${2:-}";      printf -v V_c_COUNT '%s' "$2"; shift ;;
        --cdn)         need_value --cdn "$#" "${2:-}";        printf -v V_c_CDN_MODE '%s' "$2"; shift ;;
        --cdn-fallback) need_value --cdn-fallback "$#" "${2:-}"; printf -v V_c_CDN_FALLBACK '%s' "$2"; shift ;;
        --cert-path)   need_value --cert-path "$#" "${2:-}"; printf -v V_c_CERT_PATH '%s' "$2"; shift ;;
        --key-path)    need_value --key-path "$#" "${2:-}";  printf -v V_c_KEY_PATH '%s' "$2"; shift ;;
        --on-exist)    need_value --on-exist "$#" "${2:-}";   printf -v V_c_ON_EXIST '%s' "$2"; shift ;;
        --cdn-remove)  need_value --cdn-remove "$#" "${2:-}"; CLI_REMOVE_SLUG="$2"; shift ;;
        --profile)     need_value --profile "$#" "${2:-}";         printf -v V_c_PROFILE '%s' "$2"; shift ;;
        --list-profiles)   CLI_LIST_PROFILES=1 ;;
        --include-internal) P_INCLUDE_INTERNAL=1 ;;
        --dry-run)     DRY_RUN=1 ;;
        --json)        JSON=1 ;;
        --force)       CLI_FORCE=1 ;;
        *)
            printf 'unknown arg: %s\n' "$1" >&2
            pcc_fail INVALID_ARGUMENT "unknown arg: $1" \
                "{\"unknown_arg\":\"${1//\"/}\"}" 2 ;;
    esac
    shift
done
[[ "$CLI_FORCE" == "1" ]] && printf -v V_c_ON_EXIST '%s' 'recreate'

# -------------------------------------------------------------
# 默认值三层加载：presets/defaults.conf(d) → -f 文件(f) → CLI(c)
# （c 层不读文件，来自上面的参数解析）
# -------------------------------------------------------------
pcc_load_env
DEF_FILE="$SELF_DIR/presets/defaults.conf"
# 组合清单**最先**加载（最低优先级）：profiles.conf(p) < defaults.conf(d) < -f(f)
pcc_load_profiles "$SELF_DIR/presets/profiles.conf"
if [[ -f "$DEF_FILE" ]]; then
    pcc_load_layer d "$DEF_FILE"
else
    pcc_warn "找不到出厂默认值文件 $DEF_FILE（用脚本内建默认继续）"
fi
if [[ -n "$CLI_FILE" ]]; then
    [[ -f "$CLI_FILE" ]] || pcc_fail INVALID_ARGUMENT \
        "-f 指定的文件不存在：$CLI_FILE" '{"field":"file"}' 2
    pcc_load_layer f "$CLI_FILE"
fi

# -------------------------------------------------------------
# 校验：全部在动手之前做完（参数错不该留下半个节点）
# -------------------------------------------------------------
P_TIER="$(pcc_get TIER || true)";         P_TIER="${P_TIER:-loopback}"
P_PORT="$(pcc_get PORT || true)"
P_DOMAIN="$(pcc_get DOMAIN || true)"
P_TAG="$(pcc_get TAG_PREFIX || true)";    P_TAG="${P_TAG:-pcc}"
P_COUNT="$(pcc_get COUNT || true)";       P_COUNT="${P_COUNT:-1}"
P_CDN="$(pcc_get CDN_MODE || true)";      P_CDN="${P_CDN:-off}"
P_CDN_REQ="$P_CDN"
P_CDN_DEGRADED=0
P_CDN_SKIP_REASON=""
P_CDNFB="$(pcc_get CDN_FALLBACK || true)"; P_CDNFB="${P_CDNFB:-fail}"
P_CERT_PATH="$(pcc_get CERT_PATH || true)"
P_KEY_PATH="$(pcc_get KEY_PATH || true)"
P_ONEXIST="$(pcc_get ON_EXIST || true)";  P_ONEXIST="${P_ONEXIST:-reuse}"
P_NGMODE="$(pcc_get NGINX_MODE || true)"; P_NGMODE="${P_NGMODE:-auto}"
P_NGCERT="$(pcc_get NGINX_CERT || true)"
P_NGKEY="$(pcc_get NGINX_KEY || true)"
P_SELFSIGN="$(pcc_get SELF_SIGN || true)"
P_DEST="$(pcc_get REALITY_DEST || true)"
P_FP="$(pcc_get CLIENT_FP || true)"
P_ENC="$(pcc_get ENC || true)"

# ---- --profile（契约 §10）：CLI > -f > defaults.conf > 内建（内建 = 不装 profile）----
# TIER_EXPLICIT：用户是否**显式**给了监听档位。显式 → 成员后缀(@public/@loopback)
# 不生效，一律听用户的；没显式 → 用成员自带的建议形态，没有后缀才落到 TIER。
TIER_EXPLICIT=0
[[ -n "${V_c_TIER:-}" || -n "${V_f_TIER:-}" ]] && TIER_EXPLICIT=1
P_PROFILE_SET="$(pcc_get PROFILE || true)"

bad() { pcc_fail INVALID_ARGUMENT "$1" "{\"field\":\"$2\"}" 2; }

if [[ -n "$P_PROFILE_SET" ]]; then
    # 契约 §10 / 验收⑬：与单档选择器互斥，同时给 → 退 2（在任何动作之前）
    if [[ -n "${V_c_PRESET:-}" || -n "${V_c_PROTO:-}" ]]; then
        pcc_fail INVALID_ARGUMENT \
            "--profile 与 --preset/--proto 互斥：一个装一整套组合、一个装单个档位，同时给没法确定要哪个" \
            "{\"field\":\"profile\",\"profile\":\"$P_PROFILE_SET\",\"conflict\":\"preset_or_proto\"}" 2
    fi
    pcc_resolve_profile_members
fi

case "$P_TIER" in loopback|public) ;; *) bad "tier 只能是 loopback|public：$P_TIER" tier ;; esac
case "$P_CDN" in off|none|auto|argo|nginx) ;; *) bad "cdn 只能是 none|auto|nginx|argo（off 兼容）：$P_CDN" cdn ;; esac
[[ "$P_CDN" == "none" ]] && P_CDN="off"
case "$P_CDNFB" in fail|skip) ;; *) bad "cdn-fallback 只能是 fail|skip：$P_CDNFB" cdn_fallback ;; esac
if [[ -n "$P_CERT_PATH" || -n "$P_KEY_PATH" ]]; then
    [[ -n "$P_CERT_PATH" && -n "$P_KEY_PATH" ]] || bad "cert-path 与 key-path 必须成对给出" cert_path
    [[ -f "$P_CERT_PATH" ]] || bad "cert-path 不存在：$P_CERT_PATH" cert_path
    [[ -f "$P_KEY_PATH" ]] || bad "key-path 不存在：$P_KEY_PATH" key_path
fi
case "$P_ONEXIST" in reuse|recreate) ;; *) bad "on-exist 只能是 reuse|recreate：$P_ONEXIST" on_exist ;; esac
case "$P_NGMODE" in auto|host|docker) ;; *) bad "NGINX_MODE 只能是 auto|host|docker：$P_NGMODE" nginx_mode ;; esac
if ! [[ "$P_COUNT" =~ ^[0-9]+$ ]] || (( P_COUNT < 1 || P_COUNT > 20 )); then
    bad "count 必须是 1-20 的整数：$P_COUNT" count
fi
[[ "$P_TAG" =~ ^[A-Za-z0-9._-]+$ ]] || bad "tag-prefix 只允许字母数字 . _ -：$P_TAG" tag_prefix
if [[ -n "$P_PORT" ]]; then
    [[ "$P_PORT" =~ ^[0-9]+(-[0-9]+)?$ ]] || bad "port 必须是 N 或 a-b：$P_PORT" port
    if [[ "$P_PORT" == *-* ]] && (( P_COUNT > 1 )); then
        bad "count>1 时 port 不能是区间（区间本身已经是一段）；留空让内核分配，或写单端口" port
    fi
fi
if [[ -n "$P_DOMAIN" ]]; then
    [[ "$P_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] \
        || bad "domain 不是合法域名：$P_DOMAIN" domain
fi
if [[ -n "$P_DEST" ]]; then
    [[ "$P_DEST" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]] \
        || bad "REALITY_DEST 不是合法域名：$P_DEST" reality_dest
fi
for _pair in "SELF_SIGN:P_SELFSIGN" "ENC:P_ENC"; do
    _key="${_pair%%:*}"; _var="${_pair#*:}"
    _v="${!_var}"
    [[ -z "$_v" ]] && continue
    case "$_v" in true|false|1|0|yes|no) ;; *)
        bad "$_key 只能是 true|false：$_v" "$(printf '%s' "$_key" | tr 'A-Z' 'a-z')" ;;
    esac
done
if [[ -n "$P_NGCERT" || -n "$P_NGKEY" ]]; then
    [[ -n "$P_NGCERT" && -n "$P_NGKEY" ]] || bad "NGINX_CERT 与 NGINX_KEY 必须成对出现" nginx_cert
    [[ -f "$P_NGCERT" ]] || bad "NGINX_CERT 不存在：$P_NGCERT" nginx_cert
    [[ -f "$P_NGKEY" ]]  || bad "NGINX_KEY 不存在：$P_NGKEY" nginx_key
fi

# 证书预检：显式给了证书就不允许静默回退自签/扫描。
case "$P_CDN" in
    # nginx 的证书缺失错误延后到 nginx 探测之后：没有 nginx 时应先报 UNSUPPORTED(3)，
    # 而不是拿"缺证书"盖住真正的环境原因。显式给了 --cert-path 仍在这里预检。
    nginx) [[ -n "$P_CERT_PATH" ]] && pcc_cert_require nginx ;;
    argo)  pcc_cert_require argo ;;
    *)     pcc_cert_require direct ;;
esac

# =============================================================
# 四、内核（kctl）就绪判定 + 协议名→档位解析
#
# 所有"内核到底支持什么"都问 kctl，不在这里拍脑袋：
#   version 跑不通            → 退出码 3（内核未装/损坏）
#   capabilities.protocols    → 协议名清单（真源）
#   schema --proto <名字>     → .data.gen = 实际档位（真源，唯一一份映射）
# =============================================================
P_VER=""
P_ROLE="server"
PCC_TIMEOUT="${PCC_KCTL_TIMEOUT:-300}"

pcc_kctl() {  # 跑 kctl：stdout 原样返回，stderr 落 PCC_ERRF（由调用方转发）
    local out rc
    out="$( cd "$ROOT" && timeout "$PCC_TIMEOUT" bash "$KCTL" "$@" --json 2>"$PCC_ERRF" )"
    rc=$?
    printf '%s' "$out"
    return $rc
}

if [[ ! -f "$KCTL" ]]; then
    pcc_fail UNSUPPORTED "找不到 $KCTL（mihomo 内核未安装？）" \
        "{\"root\":\"$ROOT\",\"missing\":\"kctl.sh\"}" 3
fi

_ver="$(pcc_kctl version)"
if [[ -z "$_ver" ]] || ! printf '%s' "$_ver" | pcc_json_get data/project_version >/dev/null 2>&1; then
    pcc_fail UNSUPPORTED "kctl.sh version 跑不通（内核未装或损坏）：$KCTL" \
        "{\"root\":\"$ROOT\",\"step\":\"version\"}" 3
fi
P_VER="$(printf '%s' "$_ver" | pcc_json_get data/project_version || true)"
[[ -z "$P_VER" ]] && P_VER="unknown"
P_ROLE="$(printf '%s' "$_ver" | pcc_json_get meta/role || true)"
[[ -z "$P_ROLE" ]] && P_ROLE="server"

_caps="$(pcc_kctl capabilities || true)"
P_PROTOS="$(printf '%s' "$_caps" | pcc_json_get 'data/commands/server.node.create/protocols' || true)"
[[ -z "$P_PROTOS" ]] && P_PROTOS="vless reality hysteria2 tuic"

P_TABLE=""
# ------------------------------------------------------------------
# 一次 kctl 调用取全量档位元数据（K-09：--list-profiles 曾每档调一次 schema，
# 28 档串行 60 秒以上超时）。kctl `server node schema --all` 用同一套内部
# helper 现算所有 gen 的 proto / listener_type / require，不再逐档 fork。
# 失败时退回旧的逐协议调用（结果不变，只是慢）—— 不编任何映射。
# ------------------------------------------------------------------
pcc_load_all_meta() {
    (( PCC_ALL_META_DONE )) && { [[ -n "${P_TABLE:-}" ]]; return; }
    PCC_ALL_META_DONE=1
    PCC_ALL_META="$(pcc_kctl server node schema --all 2>/dev/null || true)"
    [[ -n "$PCC_ALL_META" ]] || return 1
    local kind a b c d e cert
    while IFS=$'\t' read -r kind a b c d e; do
        [[ -n "$kind" ]] || continue
        case "$kind" in
            A)
                P_TABLE="${P_TABLE:-}${a}"$'\t'"${b}"$'\n' ;;
            G)
                case "$e" in
                    0) cert=none ;;
                    1) cert=self ;;
                    2) cert=trusted ;;
                    *) cert=unknown ;;
                esac
                # G 行: gen / proto / listener_type / require_tls
                TIER_META["$a"]="${b}|${cert}" ;;
        esac
    done < <(printf '%s' "$PCC_ALL_META" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
d = (d or {}).get("data") or {}
for p, g in (d.get("aliases") or {}).items():
    print("A\t%s\t%s" % (p, g))
for g, meta in (d.get("gens") or {}).items():
    req = meta.get("require") or {}
    print("G\t%s\t%s\t%s\t%s\t%s" % (
        g, meta.get("proto") or "", meta.get("listener_type") or "",
        req.get("reality", False), req.get("tls", None)))
')
    [[ -n "${P_TABLE:-}" ]] || return 1
    return 0
}

pcc_ensure_proto_table() {
    [[ -n "${P_TABLE:-}" ]] && return 0
    pcc_load_all_meta || true
    [[ -n "${P_TABLE:-}" ]] && return 0
    # 旧路径兜底（kctl 不支持 --all 或调用失败时）；逐协议问，结果同源。
    P_TABLE="$(pcc_build_proto_table)"
    return 0
}

pcc_build_proto_table() {  # 协议名 → 档位（旧的逐协议回退；读不到就不编）
    local p g
    for p in $P_PROTOS; do
        g="$(pcc_kctl server node schema --proto "$p" | pcc_json_get data/gen || true)"
        [[ -n "$g" ]] && printf '%s\t%s\n' "$p" "$g"
    done
}
pcc_profile_of_proto() {  # $1=协议名 → 档位
    local l p g
    while IFS=$'\t' read -r p g; do
        [[ -n "$p" ]] || continue
        [[ "$p" == "$1" ]] && { printf '%s' "$g"; return 0; }
    done <<< "$P_TABLE"
    return 1
}
pcc_proto_of_profile() {  # $1=档位 → 协议名
    local l p g
    while IFS=$'\t' read -r p g; do
        [[ -n "$p" ]] || continue
        [[ "$g" == "$1" ]] && { printf '%s' "$p"; return 0; }
    done <<< "$P_TABLE"
    return 1
}


# =============================================================
# 四之二、--list-profiles：只读目录（契约 §10.5 ⑭）
#
# PCC 靠它出下拉，并且**不再维护第二份组合表**（契约 §10.4）。所以这里只读
# profiles.conf + 问 kctl，一个写操作都没有。
#
# 协议名怎么来（三层，越往后越退让，**绝不编**）：
#   ① 协议名→档位 对照表（kctl schema 的 4 条协议：vless/reality/hysteria2/tuic）
#   ② 对档位本身再问一次 schema 的 listener_type —— vless 系每个档位都问得出来
#      （cdn-v-ws / xhttp-cdn / xhttp-split … 都是 vless listener）
#   ③ 都问不出来 → 输出「—」并说明：trojan / vmess / ss / snell / mieru / sudoku /
#      anytls 这 7 类的字段表 kctl 还没接通，协议名它不导出。装完节点后回执
#      nodes[].proto 会用 listener type 补上真实值 —— 不在这里编一个假名字。
# =============================================================
# 每个档位要问 kctl 一次（协议名 + 证书要求两样都从同一次 schema 回执里取），
# 一个 kctl 调用约 1 秒、full 有 19 个档位 —— 不缓存的话 --list-profiles 要跑
# 40 秒以上（实测超时）。缓存键是档位名，跨 profile 复用。
declare -A TIER_META=()   # 档位 → "协议名|证书要求"

# ★ 结果写进全局 TIER_PROTO / TIER_CERT，**不要**用 $(pcc_tier_meta_for ...) 调用：
#   命令替换是子 shell，函数里写的缓存会丢；一丢就变成每个档位都重建一次协议名
#   对照表（4 次 kctl），19 个档位能跑到 60 秒以上（实测踩到）。改成写全局后 ~13 秒。
pcc_tier_meta_for() {  # $1=档位 → 设 TIER_PROTO（空=不知道）/ TIER_CERT
    local t="$1" j lt tlsr proto=""
    if [[ -n "${TIER_META[$t]+x}" ]]; then
        TIER_PROTO="${TIER_META[$t]%%|*}"
        TIER_CERT="${TIER_META[$t]##*|}"
        return 0
    fi
    # 先尝试一次性的全量元数据（覆盖所有 gen）；失败再走逐档兜底。
    if pcc_load_all_meta; then
        if [[ -n "${TIER_META[$t]+x}" ]]; then
            TIER_PROTO="${TIER_META[$t]%%|*}"
            TIER_CERT="${TIER_META[$t]##*|}"
            return 0
        fi
    fi
    pcc_ensure_proto_table
    # ① 档位正好是某条协议名的默认档位（reality / hysteria2 / tuicv5）→ 用协议名，
    #    它比 listener_type 更准（reality 的 listener_type 是 vless，会把 REALITY 说成 vless）。
    proto="$(pcc_proto_of_profile "$t" || true)"
    j="$(pcc_kctl server node schema --proto "$t" 2>/dev/null || true)"
    lt="$(printf '%s' "$j" | pcc_json_get data/listener_type || true)"
    tlsr="$(printf '%s' "$j" | pcc_json_get data/require/tls || true)"
    [[ -z "$proto" ]] && proto="$lt"
    case "$tlsr" in
        0) tlsr=none ;;
        1) tlsr=self ;;
        2) tlsr=trusted ;;
        *) tlsr=unknown ;;
    esac
    TIER_META["$t"]="${proto}|${tlsr}"
    TIER_PROTO="$proto"
    TIER_CERT="$tlsr"
    return 0
}

pcc_proto_for_list() {  # $1=档位 → stdout=协议名（问不出来返回 1，由调用方标「—」）
    pcc_tier_meta_for "$1"
    [[ -z "$TIER_PROTO" ]] && return 1
    printf '%s' "$TIER_PROTO"
}

pcc_cert_need() {  # $1=档位 → none|self|trusted|unknown（all.sh 的 require-tls 第 4 列）
    pcc_tier_meta_for "$1"
    printf '%s' "$TIER_CERT"
}

pcc_list_profiles() {  # 只读：列所有 profile + 每档的协议名/监听形态/证书要求
    local k name members tok preset proto n desc lst mrows="" pinned=0
    if (( ${#PROFILE_DEF_ORDER[@]} == 0 )); then
        pcc_fail UNSUPPORTED \
            "找不到组合清单 ${SELF_DIR}/presets/profiles.conf —— --profile 用不了" \
            "{\"step\":\"list_profiles\",\"file\":\"${SELF_DIR}/presets/profiles.conf\"}" 3
    fi
    lst="$(mktemp)"
    # 先在**主 shell** 里把全量元数据建好（1 次 kctl，缓存所有档位）
    pcc_ensure_proto_table
    for k in ${PROFILE_DEF_ORDER[@]+"${PROFILE_DEF_ORDER[@]}"}; do
        [[ "$k" == *_DESC ]] && continue
        name="$(printf '%s' "${k#PROFILE_}" | tr 'A-Z' 'a-z')"
        members="${PROFILE_DEF[$k]:-}"
        desc="${PROFILE_DEF[${k}_DESC]:-}"
        n=0
        mrows=""
        IFS=','
        for tok in $members; do
            tok="${tok//[[:space:]]/}"
            [[ -z "$tok" ]] && continue
            preset="$(pcc_member_name "$tok")"
            pcc_tier_meta_for "$preset"
            if [[ "$tok" == *@* ]]; then pinned=1; else pinned=0; fi
            mrows="${mrows}M|${name}|${preset}|${TIER_PROTO:--}|$(pcc_member_tier "$tok")|${pinned}|${TIER_CERT}"$'\n'
            n=$((n + 1))
        done
        unset IFS
        # P 行必须先于它的成员行：下面的 python 按 P 建对象、按 M 追加成员
        printf 'P|%s|%s|%s\n' "$name" "${desc//|//}" "$n" >> "$lst"
        printf '%s' "$mrows" >> "$lst"
    done

    LST_JSON="$JSON" LST_SRC="${PROFILES_FILE:-}" python3 - "$lst" <<'PY'
import json, os, sys

rows = [l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.strip()]
profs, order = {}, []
for l in rows:
    f = l.split("|")
    if f[0] == "P":
        profs[f[1]] = {"name": f[1], "description": f[2], "member_count": int(f[3]),
                       "members": []}
        order.append(f[1])
    else:
        profs[f[1]]["members"].append({
            "preset": f[2],
            "proto": None if f[3] == "-" else f[3],
            "tier": f[4],
            "tier_pinned": f[5] == "1",
            "cert": f[6],
        })
for n in order:
    profs[n]["count"] = len(profs[n]["members"])
data = {
    "source": os.environ.get("LST_SRC", ""),
    "profiles": [profs[n] for n in order],
    "internal_note": ("PROFILE_INTERNAL 为空：本内核 28 个 gen 档位里没有 socks/http "
                      "生成器，--include-internal 目前是 no-op"),
}
if os.environ.get("LST_JSON") == "1":
    print(json.dumps({"ok": True, "code": "OK", "message": "profiles", "data": data,
                      "meta": {"schema": 1, "project": "mihomo"}}, ensure_ascii=False))
else:
    print("组合真源: %s" % (data["source"] or "<无>"))
    print("")
    cert_txt = {"none": "不需要证书", "self": "自签即可（有真证书更好）",
                "trusted": "必须真证书", "unknown": "证书要求未导出"}
    for n in order:
        p = profs[n]
        print("%-12s %s（%d 档）" % (p["name"], p["description"] or "", p["count"]))
        i = 0
        for m in p["members"]:
            i += 1
            tier = m["tier"] + ("（钉住）" if m["tier_pinned"] else "（跟随全局 tier）")
            print("  %2d. 协议=%-9s 档位=%-15s tier=%-20s %s"
                  % (i, m["proto"] or "—", m["preset"], tier, cert_txt[m["cert"]]))
        print("")
    print("注：协议名现读 kctl server node schema。显示「—」= kctl 还没接通该档位的字段表")
    print("    （trojan / vmess / ss / snell / mieru / sudoku / anytls），协议名它不导出；")
    print("    不编假名字 —— 装完后回执 nodes[].proto 会用 listener type 补上真实值。")
PY
    rm -f "$lst"
    return 0
}

# ---- --list-profiles：列完就退 0（不建、不改、不重载）----
if (( CLI_LIST_PROFILES )); then
    pcc_list_profiles
    exit 0
fi


# ---- 选择器：CLI 层 > -f 层 > 默认值文件层（同层内 PROTO 比 PRESET 具体）----
#
# --profile 模式**不进下面这块**：一整套组合没有"那一个档位"，成员在
# pcc_run_profile 里逐个展开（每个成员自己设 P_PROFILE/P_PROTO/P_TAGBASE/
# PROFILE_KIND/P_TIER，再跑一次同一个 pcc_create_loop）。

if [[ -z "$P_PROFILE_SET" ]]; then
    P_SELECT=""
    for _lay in c f d; do
        _vp="V_${_lay}_PROTO"; _vs="V_${_lay}_PRESET"
        if [[ -n "${!_vp:-}" ]]; then P_SELECT="${!_vp}"; break; fi
        if [[ -n "${!_vs:-}" ]]; then P_SELECT="${!_vs}"; break; fi
    done
    [[ -z "$P_SELECT" ]] && P_SELECT="vless"
    P_PRESET_INPUT="$(pcc_get PRESET || true)"

    P_PROTO=""
    P_PROFILE=""
    _isp=0
    for _p in $P_PROTOS; do [[ "$_p" == "$P_SELECT" ]] && { _isp=1; break; }; done
    pcc_ensure_proto_table
    if (( _isp )); then
        P_PROTO="$P_SELECT"
        P_PROFILE="$(pcc_profile_of_proto "$P_PROTO" || true)"
        [[ -z "$P_PROFILE" ]] && pcc_fail UNSUPPORTED \
            "协议名 $P_PROTO 查不到默认档位（kctl server node schema 回执没有 data.gen）" \
            "{\"proto\":\"$P_PROTO\",\"step\":\"schema\"}" 3
    else
        P_PROFILE="$P_SELECT"
        P_PROTO="$(pcc_proto_of_profile "$P_PROFILE" || true)"
    fi

    PROFILE_KIND="$(pcc_kind_of "$P_PROFILE")"

    P_PRESET="$P_PROFILE"
    if [[ -n "$P_PRESET_INPUT" && "$P_PRESET_INPUT" != "$P_PROFILE" ]]; then
        P_PRESET="$P_PRESET_INPUT"
    fi
    P_TAGBASE="$(printf '%s-%s' "$P_TAG" "$P_PRESET" | tr -c 'A-Za-z0-9._-' '-')"
fi

# =============================================================
# 五、回执（--json）
#
# 节点与告警都走 TSV（字段固定、值里不许有 | 和换行；err 文本写入前已把 |
# 换成 /）。最终 JSON 由 python3 组装 —— 中文/引号/路径都交给它转义。
# =============================================================
node_add() {  # tag proto profile port transport security enc reused ok err config client [tier]
    local tag="$1" proto="$2" prof="$3" port="${4:-0}" tr="${5:-tcp}" sec="${6:-unknown}"
    local enc="${7:-0}" reused="${8:-0}" nok="${9:-1}" err="${10:-}" cfg="${11:-}" cli="${12:-}"
    # 第 13 列 tier：--profile 下一套里各档的监听形态可以不同（直连 @public /
    # 回源 @loopback），逐节点记下来，回执才能说清"这个节点到底听哪儿"。
    local ntier="${13:-${P_TIER:-}}"
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$tag" "$proto" "$prof" "$port" "$tr" "$sec" "$enc" "$reused" "$nok" \
        "$(printf '%s' "$err" | tr '|' '/')" "$cfg" "$cli" "$ntier" >> "$NODE_TSV"
}
warn_add() {  # tag msg
    printf '%s|%s\n' "$1" "$(printf '%s' "$2" | tr '|\n' '/ ')" >> "$WARN_TSV"
}
warn_global() { warn_add "_" "$1"; }
# 契约 §10.2：skipped[] 只收"本机装不了"的档位（缺真证书 / 内核不支持该协议），
# 与"失败"（端口冲突/超时/参数错）分开记 —— 混在一起就分不出
# "这台机器本来就不该装它"和"这次装坏了"。
skip_add() {  # $1=档位名 $2=原因
    printf '%s|%s\n' "$1" "$(printf '%s' "$2" | tr '|\n' '/ ')" >> "$SKIP_TSV"
}

P_SERVICE="untouched"
P_NG_HOST="none"
P_NG_SNIPPET=""
P_NG_EXISTING=""
P_NG_UPSTREAM=""
P_NG_HTTP=""
P_NG_APPLIED="false"
P_NG_REASON=""
P_LISTEN_PATCHED="0"

pcc_emit() {  # $1=ok(0|1) $2=code $3=message
    local isok="$1" code="$2" msg="$3"
    if [[ "$JSON" != "1" ]]; then
        if [[ "$isok" == "1" ]]; then
            pcc_say "ok: $msg"
            if [[ -n "$P_PROFILE_SET" ]]; then
                pcc_say "  profile: $P_PROFILE_SET（${#PROFILE_MEMBERS[@]} 档，逐档串行）"
            else
                pcc_say "  preset : $P_PRESET   (proto=${P_PROTO:-?} profile=$P_PROFILE)"
            fi
            pcc_say "  tier   : $P_TIER     cdn=$P_CDN    service=$P_SERVICE"
            local line tag
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                tag="${line%%|*}"
                pcc_say "  node   : $tag"
            done < "$NODE_TSV"
            # 契约 §10.2：skipped 要在人也能看见，不然"装了一半"看不出为什么
            if [[ -s "$SKIP_TSV" ]]; then
                local sp sr
                while IFS='|' read -r sp sr; do
                    [[ -n "$sp" ]] && pcc_say "  skip   : $sp —— $sr"
                done < "$SKIP_TSV"
            fi
        else
            pcc_err "[$code] $msg"
            local line
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                pcc_err "  node: $(printf '%s' "$line" | tr '|' ' ')"
            done < "$NODE_TSV"
        fi
        return 0
    fi
    P_OK="$isok" P_CODE="$code" P_MSG="$msg" \
    NTSV="$NODE_TSV" WTSV="$WARN_TSV" STS_T="$SKIP_TSV" \
    D_PROFSET="$P_PROFILE_SET" D_PROFSRC="$PROFILES_FILE" \
    D_PRESET="$P_PRESET" D_PRESET_INPUT="$P_PRESET_INPUT" D_PROTO="$P_PROTO" \
    D_PROFILE="$P_PROFILE" D_TIER="$P_TIER" D_PORT_IN="$P_PORT" \
    D_DOMAIN="$P_DOMAIN" D_TAG="$P_TAG" D_COUNT="$P_COUNT" D_CDN="$P_CDN" \
    D_DRY="$DRY_RUN" D_SERVICE="$P_SERVICE" D_PATCHED="$P_LISTEN_PATCHED" \
    D_NGHOST="$P_NG_HOST" D_NGSITE="$P_NG_SNIPPET" D_NGEXIST="$P_NG_EXISTING" \
    D_NGUP="$P_NG_UPSTREAM" D_NGHTTP="$P_NG_HTTP" D_NGAPPLIED="$P_NG_APPLIED" \
    D_NGWHY="$P_NG_REASON" D_VER="$P_VER" \
    D_CDNREQ="$P_CDN_REQ" D_CDNFB="${P_CDNFB:-fail}" \
    D_CDNDEG="$P_CDN_DEGRADED" D_CDNSKIP="$P_CDN_SKIP_REASON" \
    python3 - <<'PY'
import json, os

def g(k, d=""):
    return os.environ.get(k, d)

def truthy(v):
    return str(v).strip().lower() in ("1", "true", "yes", "on")

nodes = []
for line in open(g("NTSV"), encoding="utf-8").read().splitlines():
    if not line.strip():
        continue
    f = (line.split("|") + [""] * 13)[:13]
    tag, proto, prop, port, tr, sec, enc, reused, nok, err, cfg, cli, ntier = f
    nodes.append({
        "tag": tag,
        "proto": proto or None,
        # 契约 §10.2 的键名是 preset（档位名）；本人原有键叫 profile。
        # 两个键都给同一个值，免得调用方照哪份契约读都要特判。
        "preset": prop or None,
        "profile": prop or None,
        "tier": ntier or None,
        "action": ("reuse" if truthy(reused) else ("create" if truthy(nok) else "fail")),
        "port": int(port) if str(port).isdigit() else (port or None),
        "transport": tr or None,
        "security": sec or None,
        "enc": truthy(enc),
        "reused": truthy(reused),
        "ok": truthy(nok),
        "err": err or None,
        "config": cfg or None,
        "client_config": cli or None,
    })

# 契约 §10.2 的 skipped[]：本机装不了的档位（缺真证书 / 内核不支持该协议）
skips = []
for line in open(g("STS_T"), encoding="utf-8").read().splitlines():
    if not line.strip():
        continue
    sp, sr = (line.split("|", 1) + [""])[:2]
    skips.append({"preset": sp or None, "reason": sr or ""})

warns = {}
for line in open(g("WTSV"), encoding="utf-8").read().splitlines():
    if not line.strip():
        continue
    tag, msg = (line.split("|", 1) + [""])[:2]
    if not msg:
        continue
    warns.setdefault(tag, []).append(msg)
for n in nodes:
    if n["tag"] in warns:
        n["warnings"] = warns[n["tag"]]

count_in = g("D_COUNT", "1")
first_port = None
for n in nodes:
    if isinstance(n["port"], int):
        first_port = n["port"]
        break
allw = [m for v in warns.values() for m in v]
cdn = {
    "mode": g("D_CDN", "off"),
    "applied": truthy(g("D_NGAPPLIED", "false")),
    "requested": g("D_CDNREQ", "") or g("D_CDN", "off"),
    "fallback": g("D_CDNFB", "fail"),
    "degraded": truthy(g("D_CDNDEG", "0")),
    "skipped": ([g("D_CDNSKIP")] if g("D_CDNSKIP") else []),
    "host": g("D_NGHOST", "none") or "none",
    "snippet": g("D_NGSITE") or None,
    "existing_sites": [x for x in g("D_NGEXIST").split("\n") if x],
    "upstream": g("D_NGUP") or None,
    "verify": {"http_code": int(g("D_NGHTTP")) if g("D_NGHTTP", "").isdigit() else None},
    "reason": g("D_NGWHY") or "",
}
data = {
    "project": "mihomo",
    # 契约 §10.2：--profile 模式 data.preset = null（档位名逐个在 nodes[].preset）；
    # 单档模式仍是那个档位名（旧行为不变）。
    "preset": None if g("D_PROFSET") else (g("D_PRESET") or None),
    "preset_input": g("D_PRESET_INPUT") or None,
    "proto": g("D_PROTO") or None,
    # data.profile：单档模式 = 实际档位名（旧行为，别破坏）；--profile 模式 =
    # profile 名（契约 §10.2）。档位名在 data.preset 与 nodes[].preset。
    "profile": (g("D_PROFSET") or None) or (g("D_PROFILE") or None),
    "profile_source": g("D_PROFSRC") or None,
    "tier": g("D_TIER") or None,
    "port": first_port,
    "port_input": g("D_PORT_IN") or None,
    "domain": g("D_DOMAIN") or None,
    "tag_prefix": g("D_TAG") or None,
    # --profile 的 count = 本次**真正处理**的档位数（契约 §10.2 的例子里 4 档 4 个
    # 节点、另 1 个进 skipped，count 数的是 nodes 而不是 skipped）
    "count": (len(nodes) if g("D_PROFSET")
              else (int(count_in) if count_in.isdigit() else 1)),
    # dry-run 时 created 恒为 0：**什么都没建**，别让调用方把它当已建数量。
    # 计划数放 planned（dry-run 之外没有意义，故只在 dry-run 里给）。
    "created": 0 if truthy(g("D_DRY")) else
               len([n for n in nodes if not n["reused"] and n["ok"]]),
    "reused_count": len([n for n in nodes if n["reused"] and n["ok"]]),
    "failed": len([n for n in nodes if not n["ok"]]),
    "dry_run": truthy(g("D_DRY")),
    "listen_patched": truthy(g("D_PATCHED")),
    "service": g("D_SERVICE") or "untouched",
    "nodes": nodes,
    "cdn": cdn,
    "warnings": allw,
    "skipped": skips,
    "skip_count": len(skips),
    "ok_count": len([n for n in nodes if n["ok"]]),
    "fail_count": len([n for n in nodes if not n["ok"]]),
}
if truthy(g("D_DRY")):
    data["planned"] = len(nodes)
meta = {"schema": 1, "project": "mihomo", "dry_run": truthy(g("D_DRY"))}
if g("D_VER"):
    meta["project_version"] = g("D_VER")
print(json.dumps({"ok": truthy(g("P_OK")), "code": g("P_CODE", "OK"),
                  "message": g("P_MSG", "ok"), "data": data, "meta": meta},
                 ensure_ascii=False))
PY
}

# =============================================================
# 六、幂等标记：「这个节点是本脚本建的」
#
# 片段第一行写一行注释（YAML 注释，内核与 merge.py 都忽略）：
#   # pcc-preset: v1 tag=<tag> profile=<档位> proto=<协议名> port=<端口> tier=<档位> node=<片段名> client=<客户端产物>
#
# 为什么必须打标记：kctl create 每次都**追加新序号**（已有 2 个 vless 就建
# vless-03），所以"同 tag 已存在"没有现成真源。标记让"复用"变成一次 grep，
# 而且能区分"本脚本建的"和"面板建的"。
# 已知限制：all.sh --force 重新生成同名片段会丢掉这一行，于是下一次预设安装
# 会再建一个 —— 那种情况请用 --on-exist recreate。
# =============================================================
pcc_fragment_meta() {  # $1=片段 → stdout: tag|profile|proto|port|tier|node|client
    local f="$1" line tok
    local tag="" profile="" proto="" port="" tier="" node="" client=""
    [[ -f "$f" ]] || return 1
    # awk 自己 exit：不要 `head -3 | grep -m1`（pipefail 下 head 早退会吃
    # SIGPIPE 141，repo 的「管道早退」闸门就是这么抓的）
    line="$(awk 'NR<=3 && /^# pcc-preset:/{print; exit}' "$f" 2>/dev/null)" || return 1
    [[ -n "$line" ]] || return 1
    for tok in $line; do
        case "$tok" in
            tag=*)     tag="${tok#tag=}" ;;
            profile=*) profile="${tok#profile=}" ;;
            proto=*)   proto="${tok#proto=}" ;;
            port=*)    port="${tok#port=}" ;;
            tier=*)    tier="${tok#tier=}" ;;
            node=*)    node="${tok#node=}" ;;
            client=*)  client="${tok#client=}" ;;
        esac
    done
    printf '%s|%s|%s|%s|%s|%s|%s' "$tag" "$profile" "$proto" "$port" "$tier" "$node" "$client"
}

pcc_find_marked() {  # $1=profile $2=port(可空) $3=排除的 tag 列表 → stdout "片段|meta"
    local want_profile="$1" want_port="${2:-}" skip=" ${3:-} " f meta tg pf pt
    shopt -s nullglob
    for f in "$CONFD"/*.yaml; do
        meta="$(pcc_fragment_meta "$f")" || continue
        [[ -n "$meta" ]] || continue
        tg="$(printf '%s' "$meta" | cut -d'|' -f1)"
        pf="$(printf '%s' "$meta" | cut -d'|' -f2)"
        pt="$(printf '%s' "$meta" | cut -d'|' -f4)"
        [[ "$pf" == "$want_profile" ]] || continue
        [[ -n "$want_port" && "$pt" != "$want_port" ]] && continue
        [[ "$skip" == *" $tg "* ]] && continue
        printf '%s|%s' "$f" "$meta"
        shopt -u nullglob
        return 0
    done
    shopt -u nullglob
    return 1
}

pcc_find_all_marked() {  # 同 pcc_find_marked，但打印**全部**匹配
    local want_profile="$1" want_port="${2:-}" f meta tg pf pt
    shopt -s nullglob
    for f in "$CONFD"/*.yaml; do
        meta="$(pcc_fragment_meta "$f")" || continue
        [[ -n "$meta" ]] || continue
        tg="$(printf '%s' "$meta" | cut -d'|' -f1)"
        pf="$(printf '%s' "$meta" | cut -d'|' -f2)"
        pt="$(printf '%s' "$meta" | cut -d'|' -f4)"
        [[ "$pf" == "$want_profile" ]] || continue
        [[ -n "$want_port" && "$pt" != "$want_port" ]] && continue
        printf '%s|%s\n' "$f" "$meta"
    done
    shopt -u nullglob
    return 0
}

pcc_mark_fragment() {  # $1=片段 $2=tag $3=profile $4=proto $5=port $6=node $7=client
    local f="$1" client="${7:-}" line tmp
    [[ -f "$f" ]] || return 1
    # 客户端产物路径带空格就不写这一格（标记靠空格分词，写进去会切错）
    [[ "$client" == *" "* ]] && client="/nonexistent/space-path"
    line="# pcc-preset: v1 tag=$2 profile=$3 proto=$4 port=$5 tier=$P_TIER node=$6 client=$client"
    tmp="$f.pccmark.$$"
    if [[ -n "$(awk 'NR<=3 && /^# pcc-preset:/{print; exit}' "$f" 2>/dev/null)" ]]; then
        { printf '%s\n' "$line"; grep -v '^# pcc-preset:' "$f"; } > "$tmp" && mv -f "$tmp" "$f"
    else
        { printf '%s\n' "$line"; cat "$f"; } > "$tmp" && mv -f "$tmp" "$f"
    fi
    return 0
}

# =============================================================
# 七、建一个节点（只调 kctl，不碰配置内容）
# =============================================================
P_PARAMS=""
pcc_build_params() {
    local pairs="" k v
    [[ -n "$P_SELFSIGN" ]] && pairs="${pairs}self_sign=$P_SELFSIGN"$'\n'
    [[ -n "$P_ENC" ]]      && pairs="${pairs}enc=$P_ENC"$'\n'
    [[ -n "$P_DEST" ]]     && pairs="${pairs}dest=$P_DEST"$'\n'
    [[ -n "$P_FP" ]]       && pairs="${pairs}fp=$P_FP"$'\n'
    [[ -z "$pairs" ]] && return 0
    P_PAIRS="$pairs" python3 - <<'PY'
import json, os
out = {}
for line in os.environ.get("P_PAIRS", "").splitlines():
    if "=" not in line:
        continue
    k, v = line.split("=", 1)
    if k in ("self_sign", "enc"):
        out[k] = str(v).strip().lower() in ("1", "true", "yes")
    else:
        out[k] = v
print(json.dumps(out, ensure_ascii=False))
PY
}

pcc_used_default_warnings() {  # $1=tag $2=used_defaults $3=port
    local tag="$1" used="$2" port="$3" k
    while IFS= read -r k; do
        case "$k" in
            port)      warn_add "$tag" "端口未指定：内核从空闲端口里挑，本次是 $port（可用 --port 钉死）" ;;
            enc)       warn_add "$tag" "enc 未开（默认 false）：VLESS 会话是明文，未启用后量子加密（ENC=true 可开）" ;;
            domain)    warn_add "$tag" "未给 --domain：SNI / REALITY dest 由 all.sh 现取实测（可用 DOMAIN / REALITY_DEST 固定）" ;;
            dest)      warn_add "$tag" "REALITY dest 未钉死：all.sh 每次从域名池现取 + 实测，客户端 SNI 会变（REALITY_DEST 可固定）" ;;
            fp)        warn_add "$tag" "client-fingerprint 用默认 chrome（CLIENT_FP 可改）" ;;
            self_sign) warn_add "$tag" "self_sign 用默认 true：本机没有真证书时现生成自签，客户端写 skip-cert-verify: true" ;;
        esac
    done <<< "$used"
}

pcc_create_one() {  # $1=序号(0基) $2=目标端口(可空) ；成功 0 / 失败=kctl 退出码
    local idx="$1" want_port="${2:-}" out rc em
    local -a cargs=(server node create --proto "$P_PROFILE")
    [[ -n "$want_port" ]]  && cargs+=(--port "$want_port")
    [[ -n "$P_DOMAIN" ]]   && cargs+=(--domain "$P_DOMAIN")
    [[ -n "$P_PARAMS" ]]   && cargs+=(--params "$P_PARAMS")
    [[ -n "$P_CERT_PATH" ]] && cargs+=(--cert-file "$P_CERT_PATH" --key-file "$P_KEY_PATH")
    out="$(pcc_kctl "${cargs[@]}")"; rc=$?
    if [[ -s "$PCC_ERRF" ]]; then sed 's/\x1b\[[0-9;]*m//g' "$PCC_ERRF" >&2; fi
    : > "$PCC_ERRF"

    if [[ $rc -ne 0 ]]; then
        em="$(printf '%s' "$out" | pcc_json_get message || true)"
        PCC_LAST_CODE="$(printf '%s' "$out" | pcc_json_get code || true)"
        [[ -z "$em" ]] && em="kctl create 退出码 $rc"
        [[ -z "$PCC_LAST_CODE" ]] && PCC_LAST_CODE="INTERNAL"
        node_add "$P_TAGBASE-${want_port:-auto}" "$P_PROTO" "$P_PROFILE" "$want_port" \
                 "$PROFILE_KIND" "unknown" 0 0 0 "$em" "" ""
        return "$rc"
    fi

    local node frag port pfam alias prof client tag sec tr mtr used
    node="$(printf '%s' "$out" | pcc_json_get data/node || true)"
    frag="$(printf '%s' "$out" | pcc_json_get data/config || true)"
    port="$(printf '%s' "$out" | pcc_json_get data/port || true)"
    pfam="$(printf '%s' "$out" | pcc_json_get data/protocol_family || true)"
    alias="$(printf '%s' "$out" | pcc_json_get data/protocol || true)"
    client="$(printf '%s' "$out" | pcc_json_get data/client_config || true)"
    tag="$P_TAGBASE-$port"

    # 协议名：优先用对照表；不在表里的档位退回 kctl 回的 listener type
    local pname="$P_PROTO"
    if [[ -z "$pname" ]]; then
        pname="$pfam"
        [[ -n "$pname" ]] && warn_add "$tag" \
            "协议名取自 listener type（$pfam）：该档位不在 4 条协议名对照表里，proto 不是 PCC 的协议名"
    fi
    # 档位名：以回执 data.protocol 为准（= 实际落盘的 gen id）
    prof="$P_PROFILE"
    [[ -n "$alias" && "$alias" != "None" ]] && prof="$alias"

    # 传输/安全：从落盘片段读回（片段是唯一真源），比按名字猜可靠
    sec="none"
    if grep -q 'reality-config:' "$frag" 2>/dev/null; then sec="reality"
    elif grep -qE '^[[:space:]]*certificate:' "$frag" 2>/dev/null; then sec="tls"; fi
    tr="$PROFILE_KIND"
    mtr="$(cdn_node_meta_from_fragment "$frag" 2>/dev/null || true)"
    [[ -n "$mtr" && "$mtr" != "|" ]] && tr="${mtr%%|*}"

    pcc_mark_fragment "$frag" "$tag" "$prof" "$pname" "$port" "$node" "$client" \
        || warn_add "$tag" "写幂等标记失败（$frag 不可写？）—— 下次运行无法复用这个节点"

    # 用了哪些默认值：kctl 回执的 used_defaults 是唯一真源（不在这里另算）
    used="$(printf '%s' "$out" | pcc_json_get data/used_defaults || true)"
    pcc_used_default_warnings "$tag" "$used" "$port"

    node_add "$tag" "$pname" "$prof" "$port" "$tr" "$sec" 0 0 1 "" "$frag" "$client"
    printf '%s|%s|%s|%s|%s|%s\n' "$tag" "$frag" "$port" "$prof" "$client" "$P_TIER" >> "$NODE_CTX"
    return 0
}

# =============================================================
# 八、tier=loopback 的落地（mihomo 没有地址参数，只能改片段那一行）
#
# 只做一件事：把片段里**独占一行的** `listen: <addr>` 改成 127.0.0.1。
# 连 "::" 也一起改：nginx/argo 回源目标都是 127.0.0.1，留一条 v6 监听等于
# 端口还在外面露着，与 loopback 的目的直接矛盾。
# 改完走内核自己的 m_sync_reload（merge → validate → mihomo -t → reload），
# 不自己 reload：merge/校验的真源在 src/lib/env.sh，抄一份就等着漂。
# =============================================================
pcc_patch_listen() {  # $1=片段 → 0=改上了 / 2=没有 listen 行 / 1=失败
    local f="$1"
    [[ -f "$f" ]] || return 1
    python3 - "$f" <<'PY'
import re, sys
p = sys.argv[1]
try:
    s = open(p, encoding="utf-8").read()
except OSError as e:
    sys.stderr.write("读不到片段: %s\n" % e)
    raise SystemExit(1)
pat = re.compile(r'^(\s*)listen:\s*(\S+)\s*$', re.M)
ms = list(pat.finditer(s))
if not ms:
    sys.stderr.write("片段里没有独占一行的 listen:\n")
    raise SystemExit(2)
# 已经是 127.0.0.1 就别再写盘（幂等复用时不制造无谓的 mtime 变化与 reload）
changed = [m for m in ms if m.group(2).strip('"\'') != "127.0.0.1"]
if not changed:
    print(0)
    raise SystemExit(0)
s2 = pat.sub(lambda m: m.group(1) + 'listen: "127.0.0.1"', s)
try:
    open(p, "w", encoding="utf-8").write(s2)
except OSError as e:
    sys.stderr.write("写不回片段: %s\n" % e)
    raise SystemExit(1)
print(len(changed))
PY
}

pcc_reload_kernel() {  # 走内核自己的 m_sync_reload；0=通过
    local out rc
    [[ -f "$ROOT/src/lib/env.sh" ]] || return 3
    out="$( cd "$ROOT" && SRV_ROOT="$ROOT" bash -c '
        set -uo pipefail
        source "$0/src/lib/env.sh" >/dev/null 2>&1 || exit 97
        declare -F m_sync_reload >/dev/null 2>&1 || exit 96
        m_sync_reload quiet
    ' "$ROOT" 2>&1 )"; rc=$?
    [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' >&2
    return $rc
}

pcc_verify_loopback() {  # $1=port → 0=真的只听环回（没有 ss 时不装懂）
    local port="$1" dump
    dump="$(ss -tulnH 2>/dev/null || true)"
    [[ -n "$dump" ]] || return 0
    grep -qE "[[:space:]]127\.0\.0\.1:${port}[[:space:]]" <<< "$dump" || return 1
    if grep -qE "[[:space:]](\*|0\.0\.0\.0|\[::\]|::):${port}[[:space:]]" <<< "$dump"; then
        return 1
    fi
    return 0
}

# =============================================================
# 九、--cdn nginx：只写带标记的自己的文件，nginx -t 通过才 reload
#
# 回源 location 复用 src/lib/cdn.sh 的 cdn_render_location —— xhttp 必须
# grpc_pass、grpc 必须 grpcs://、ws 必须 1.1 升维、Host 头不能少……这些
# 结论是项目已经踩过一遍的，不在这里重写第二份。
#
# 与 src/lib/cdn.sh 原有做法的差异（**刻意**）：那边用 nginx_apply.py 把
# location 插进用户已有的站点；契约 §9.1 要求写**自己的** conf.d 文件 +
# `# pcc-managed: <slug> v1` 标记 + 同名 server_name 冲突退 4。本脚本因此
# 不碰别人的文件。
# =============================================================
NG_MODE="none"; NG_NAME=""; NG_CONF=""; NG_MOUNTS=""

pcc_source_cdn() {  # 只 source 渲染 location 需要的那两个文件（不 source env.sh）
    [[ -n "${PCC_CDN_SOURCED:-}" ]] && return 0
    local ui="$ROOT/src/lib/ui.sh" cdn="$ROOT/src/lib/cdn.sh"
    # shellcheck source=/dev/null
    [[ -f "$ui" ]] && source "$ui" >/dev/null 2>&1
    # shellcheck source=/dev/null
    [[ -f "$cdn" ]] && source "$cdn" >/dev/null 2>&1
    declare -F cdn_render_location >/dev/null 2>&1 || return 1
    PCC_CDN_SOURCED=1
    return 0
}

pcc_ng_detect() {  # 0=探到了；3=没有
    local want="$P_NGMODE" host_ok=0 dock_ok=0 name=""
    command -v nginx >/dev/null 2>&1 && [[ -f /etc/nginx/nginx.conf ]] && host_ok=1
    if command -v docker >/dev/null 2>&1; then
        name="$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
                | awk 'tolower($2) ~ /nginx/ {print $1; exit}')"
        [[ -n "$name" ]] && dock_ok=1
    fi
    case "$want" in
        host)   (( host_ok )) && { NG_MODE=host; return 0; }
                NG_MODE=none; return 3 ;;
        docker) (( dock_ok )) && { NG_MODE=docker; NG_NAME="$name"; return 0; }
                NG_MODE=none; return 3 ;;
        auto)
            if (( host_ok )); then NG_MODE=host; return 0; fi
            if (( dock_ok )); then NG_MODE=docker; NG_NAME="$name"; return 0; fi
            NG_MODE=none; return 3 ;;
    esac
    NG_MODE=none; return 3
}

pcc_ng_probe_conf() {  # 填 NG_CONF（主机侧路径）与 NG_MOUNTS；0=可用
    if [[ "$NG_MODE" == "host" ]]; then
        [[ -d /etc/nginx/conf.d ]] && { NG_CONF=/etc/nginx/conf.d; return 0; }
        return 1
    fi
    NG_MOUNTS="$(docker inspect "$NG_NAME" --format '{{json .Mounts}}' 2>/dev/null \
        | python3 -c '
import json, sys
try:
    ms = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
for m in ms or []:
    print("%s\t%s" % (m.get("Source", ""), m.get("Destination", "")))
' 2>/dev/null)" || NG_MOUNTS=""
    [[ -n "$NG_MOUNTS" ]] || return 1
    local src dst
    while IFS=$'\t' read -r src dst; do
        [[ "$dst" == "/etc/nginx/conf.d" && -n "$src" ]] && { NG_CONF="$src"; return 0; }
    done <<< "$NG_MOUNTS"
    return 1
}

pcc_ng_in_container() {  # $1=主机路径 → stdout=容器内路径；不在挂载里返回 1
    if [[ "$NG_MODE" == "host" ]]; then printf '%s' "$1"; return 0; fi
    local src dst best_src="" best_dst="" bestlen=0
    while IFS=$'\t' read -r src dst; do
        [[ -n "$src" ]] || continue
        if [[ "$1" == "$src"/* && ${#src} -gt $bestlen ]]; then
            bestlen=${#src}; best_src="$src"; best_dst="$dst"
        fi
    done <<< "$NG_MOUNTS"
    [[ -n "$best_src" ]] || return 1
    printf '%s%s' "$best_dst" "${1#"$best_src"}"
    return 0
}

pcc_ng_test() {  # 0=nginx -t 通过（输出打到 stderr）
    local out rc
    if [[ "$NG_MODE" == "host" ]]; then out="$(nginx -t 2>&1)"; rc=$?
    else out="$(docker exec "$NG_NAME" nginx -t 2>&1)"; rc=$?; fi
    printf '%s\n' "$out" | sed 's/^/    /' >&2
    return $rc
}

pcc_ng_reload() {
    local out rc
    if [[ "$NG_MODE" == "host" ]]; then
        if command -v systemctl >/dev/null 2>&1 && systemctl cat nginx >/dev/null 2>&1; then
            out="$(systemctl reload nginx 2>&1)"; rc=$?
        else
            out="$(nginx -s reload 2>&1)"; rc=$?
        fi
    else
        out="$(docker exec "$NG_NAME" nginx -s reload 2>&1)"; rc=$?
    fi
    printf '%s\n' "$out" | sed 's/^/    /' >&2
    return $rc
}

pcc_ng_sites() {  # 只读枚举 server_name → "域名<TAB>文件"
    local f
    local -a files=()
    shopt -s nullglob
    for f in "$NG_CONF"/*.conf; do files+=("$f"); done
    if [[ "$NG_MODE" == "host" ]]; then
        for f in /etc/nginx/sites-enabled/*; do [[ -f "$f" ]] && files+=("$f"); done
    fi
    shopt -u nullglob
    for f in ${files[@]+"${files[@]}"}; do
        awk -v file="$f" '
            # 注释行必须先跳过：站点配置里 "# server_name xxx" 是**说明文字**
            # （本项目的 nginx_apply.py 生成的站点里就有），当成真实域名会让
            # existing_sites 出现"的/起不来。/块会导致"这种词（实测踩到）。
            /^[[:space:]]*#/ { next }
            /(^|[[:space:]])server_name[[:space:]]/ {
                line=$0
                sub(/.*server_name[[:space:]]+/, "", line)
                sub(/;.*/, "", line)
                n=split(line, a, /[[:space:]]+/)
                for (i=1;i<=n;i++) {
                    d=a[i]; gsub(/["\047]/, "", d)
                    if (d != "") print d "\t" file
                }
            }' "$f" 2>/dev/null
    done
}

pcc_slug() {  # $1=域名 → conf.d/pcc-<slug>.conf 的 slug
    local s
    s="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    s="$(printf '%s' "$s" | tr -c 'a-z0-9\n' '-')"
    s="$(printf '%s' "$s" | tr -s '-')"
    s="${s#-}"; s="${s%-}"
    [[ -z "$s" ]] && s="preset"
    printf '%s' "$s"
}

pcc_ng_backup() {  # $1=slug → stdout=备份目录；失败 1
    local slug="$1" bak f
    bak="/var/backups/pcc-nginx/$(date -u +%Y%m%dT%H%M%SZ)-${slug}"
    mkdir -p "$bak/conf.d" 2>/dev/null || return 1
    shopt -s nullglob
    for f in "$NG_CONF"/*.conf; do
        cp -a "$f" "$bak/conf.d/" 2>/dev/null || { shopt -u nullglob; return 1; }
    done
    shopt -u nullglob
    printf '%s' "$bak"
}

pcc_ng_restore() {  # $1=备份目录 $2=目标片段
    # ★ 只回滚**我们自己的那个文件**，绝不把整个 conf.d 目录倒回去。
    #   为什么：这台机器上 nginx 配置可能同时被别的管理器改（实测同机就有
    #   sbpanel / pcc 两套在写 conf.d）。整目录 cp -a 回去会把别人刚写好的
    #   改动一并回退成我备份时的样子 —— 那不是回滚，那是踩别人。
    #   目录快照仍然照做（契约 §9.1 要求，用于人工排查），只是不整目录覆盖。
    local bak="$1" target="$2" base slugfile
    slugfile="$(basename "$target")"
    rm -f "$target" 2>/dev/null
    if [[ -f "$bak/conf.d/$slugfile" ]]; then
        cp -a "$bak/conf.d/$slugfile" "$target" 2>/dev/null
    fi
    return 0
}

pcc_ng_ver() {  # nginx 版本（host 或容器内）
    local v
    if [[ "$NG_MODE" == "host" ]]; then v="$(nginx -v 2>&1)"
    else v="$(docker exec "$NG_NAME" nginx -v 2>&1)"; fi
    # 不要 `| head -1`：pipefail 下 head 早退会让 sed 吃 SIGPIPE(141)。
    # sed 的 `p` + `q` 自己就只输出第一行。
    printf '%s' "$v" | sed -n 's#.*nginx/\([0-9][0-9.]*\).*#\1#p;q'
}

pcc_ver_ge() {  # $1=ver $2=min → 0=大于等于
    python3 - "$1" "$2" <<'PY'
import sys
def t(s):
    return tuple(int(x) for x in s.split(".") if x.isdigit())[:3]
a, b = t(sys.argv[1]), t(sys.argv[2])
raise SystemExit(0 if a >= b else 1)
PY
}

# 生成片段内容（stdout）：$1=slug $2=域名 $3=cert(容器内路径) $4=key $5=locations
pcc_ng_render() {
    local slug="$1" dom="$2" cert="$3" key="$4" locs="$5" http2="" ver=""
    if grep -qE 'grpc_pass|grpc_set_header' <<< "$locs"; then
        # gRPC/xHTTP 必须 HTTP/2。nginx ≥1.25.1 用 `http2 on;`（旧写法
        # `listen 443 ssl http2` 在新版只是 warn，但老版不认 `http2 on`）
        ver="$(pcc_ng_ver)"
        if [[ -n "$ver" ]] && pcc_ver_ge "$ver" "1.25.1"; then http2="    http2 on;"; fi
    fi
    printf '# pcc-managed: %s v1\n' "$slug"
    printf '# 由 mihomo--core install-preset.sh 生成；删它请用:\n'
    printf '#   install-preset.sh --cdn-remove %s\n' "$slug"
    printf '# 本脚本只写/只删带上一行标记的文件，别的配置一个字都不碰。\n'
    printf '# 回源链路: 客户端 -> CDN -> 本机 Nginx(443) -> 127.0.0.1:<节点端口>\n'
    printf '\n'
    if grep -q 'pcc_connection_upgrade' <<< "$locs"; then
        # 用**自己的**变量名，绝不重定义 $connection_upgrade：用户站点里
        # 通常已经有一份 `map $http_upgrade $connection_upgrade`，再来一份
        # 会让 nginx 直接报 duplicate map name。
        printf 'map $http_upgrade $pcc_connection_upgrade {\n'
        printf '    default upgrade;\n'
        printf "    ''      close;\n"
        printf '}\n\n'
    fi
    printf 'server {\n'
    printf '    listen 443 ssl;\n'
    [[ -n "$http2" ]] && printf '%s\n' "$http2"
    printf '    server_name %s;\n' "$dom"
    printf '    ssl_certificate     %s;\n' "$cert"
    printf '    ssl_certificate_key %s;\n' "$key"
    printf '    ssl_protocols TLSv1.2 TLSv1.3;\n'
    # 这三个指令在 location 里无效，必须在 server/http 层（见 cdn.sh 的
    # cdn_required_directives：缺 client_max_body_size 会 413，缺
    # proxy_request_buffering off 会让 xhttp/ws 上行被缓冲住）
    printf '    client_max_body_size 0;\n'
    printf '    proxy_request_buffering off;\n'
    printf '    proxy_buffering off;\n'
    printf '\n'
    printf '%s\n' "$locs"
    printf '}\n'
}

pcc_ng_fail() {  # $1=code $2=message $3=exit → 记进全局并返回 1（不 exit）
    NG_FAIL_CODE="$1"; NG_FAIL_MSG="$2"; NG_FAIL_RC="$3"
    P_NG_REASON="$2"
    return 1
}

pcc_ng_precheck() {  # $1=域名 → 0=可写；4=被别人的站点占用
    local dom="$1" slug target d f conflicts=""
    slug="$(pcc_slug "$dom")"
    target="$NG_CONF/pcc-$slug.conf"
    local existing; existing="$(pcc_ng_sites)"
    while IFS=$'\t' read -r d f; do
        [[ -n "$d" ]] || continue
        [[ "$d" == "$dom" ]] || continue
        [[ "$f" == "$target" ]] && continue      # 我们自己的文件可以重写（幂等）
        conflicts="${conflicts}${d}->${f} "
    done <<< "$existing"
    P_NG_EXISTING="$(printf '%s' "$existing" | cut -f1 | sort -u | grep -v '^$' || true)"
    if [[ -n "$conflicts" ]]; then
        pcc_fail CONFLICT "server_name $dom 已被其它 nginx 配置占用：$conflicts（本脚本不合并、不覆盖别人的站点）" \
            "{\"step\":\"cdn_nginx\",\"domain\":\"$dom\",\"conflict\":\"${conflicts//\"/}\"}" 4
    fi
    return 0
}

# $1=域名 $2=cert主机路径 $3=key主机路径 $4=locations $5=upstream
pcc_ng_apply() {
    local dom="$1" cert_h="$2" key_h="$3" locs="$4" upstream="$5"
    local slug target cert key bak d f conflicts="" tmpf
    slug="$(pcc_slug "$dom")"
    target="$NG_CONF/pcc-$slug.conf"

    # ---- ② 同名 server_name 冲突 → 退 4（判据与 pcc_ng_precheck 同一份）----
    pcc_ng_precheck "$dom"

    # ---- 证书必须 nginx 能看到（docker 模式下要落在挂载里）----
    if ! cert="$(pcc_ng_in_container "$cert_h")"; then
        pcc_ng_fail CERT_MISSING "证书 $cert_h 不在 nginx 容器的任何挂载里 —— 把证书放进挂载目录，或用 NGINX_CERT/NGINX_KEY 指定容器可见的路径" 6
        return 1
    fi
    if ! key="$(pcc_ng_in_container "$key_h")"; then
        pcc_ng_fail CERT_MISSING "私钥 $key_h 不在 nginx 容器的任何挂载里" 6
        return 1
    fi

    # ---- ④a 备份（到 /var/backups/pcc-nginx/<UTC 时间戳>/）----
    if ! bak="$(pcc_ng_backup "$slug")"; then
        pcc_ng_fail BACKUP_FAILED "备份 $NG_CONF 到 /var/backups/pcc-nginx 失败，未写任何片段" 6
        return 1
    fi
    pcc_log "nginx 备份: $bak"

    # ---- ④b 写片段（临时文件 + mv：nginx 不会读到半截文件）----
    tmpf="$NG_CONF/.pcc-$slug.conf.tmp.$$"
    if ! pcc_ng_render "$slug" "$dom" "$cert" "$key" "$locs" > "$tmpf" 2>/dev/null; then
        rm -f "$tmpf"
        pcc_ng_fail INTERNAL "渲染 nginx 片段失败" 1
        return 1
    fi
    if ! mv -f "$tmpf" "$target" 2>/dev/null; then
        rm -f "$tmpf"
        pcc_ng_fail BACKUP_FAILED "写 nginx 片段失败：$target" 6
        return 1
    fi
    pcc_log "已写片段: $target"

    # ---- ④c nginx -t：失败 → 删片段 + 恢复备份 + 退 6，**绝不 reload** ----
    if ! pcc_ng_test; then
        pcc_ng_restore "$bak" "$target"
        pcc_ng_test >/dev/null 2>&1 || pcc_warn "恢复备份后 nginx -t 仍不通过 —— 请人工检查 $NG_CONF"
        pcc_ng_fail INVALID_CONFIG "nginx -t 未通过：已删除刚写的片段并恢复备份（$bak），**未 reload**" 6
        return 1
    fi

    # ---- ④d reload：失败 → 恢复备份 + 再 nginx -t + 退 6 ----
    if ! pcc_ng_reload; then
        pcc_ng_restore "$bak" "$target"
        pcc_ng_test >/dev/null 2>&1 || pcc_warn "恢复备份后 nginx -t 不通过 —— 请人工检查 $NG_CONF"
        pcc_ng_fail RELOAD_FAILED "nginx reload 失败：已恢复备份并重新校验，配置**未生效**" 6
        return 1
    fi

    # ---- ④e 回读状态码（失败只 warn，不影响退出码）----
    P_NG_HTTP=""
    if command -v curl >/dev/null 2>&1; then
        P_NG_HTTP="$(curl -s -o /dev/null -m 6 -w '%{http_code}' -H "Host: $dom" http://127.0.0.1/ 2>/dev/null || true)"
        if [[ -z "$P_NG_HTTP" || "$P_NG_HTTP" == "000" || "$P_NG_HTTP" == "0" ]]; then
            pcc_warn "回读 http://127.0.0.1/ (Host: $dom) 失败（不影响退出码）"
            warn_global "nginx 回读失败：本机回环没响应 Host: $dom（容器可能没把 80 发布到宿主）"
            P_NG_HTTP=""
        fi
    else
        pcc_warn "没有 curl，跳过 nginx 回读"
    fi

    P_NG_SNIPPET="$target"
    P_NG_APPLIED="true"
    P_NG_UPSTREAM="$upstream"
    P_NG_REASON=""
    P_SERVICE="reloaded"
    return 0
}

pcc_ng_remove() {  # $1=slug
    local slug="$1" target bak
    [[ "$slug" =~ ^[A-Za-z0-9._-]+$ ]] || bad "slug 只允许字母数字 . _ -：$slug" slug
    if ! pcc_ng_detect; then
        pcc_fail UNSUPPORTED "本机没有可用的 nginx（host/docker 都没探到）" \
            "{\"step\":\"cdn_remove\",\"nginx_mode\":\"$P_NGMODE\"}" 3
    fi
    if ! pcc_ng_probe_conf; then
        pcc_fail UNSUPPORTED "找不到 nginx 的 conf.d 目录" '{"step":"cdn_remove"}' 3
    fi
    P_NG_HOST="$NG_MODE"
    target="$NG_CONF/pcc-$slug.conf"
    if [[ ! -f "$target" ]]; then
        pcc_fail NOT_FOUND "没有这个片段：$target" \
            "{\"step\":\"cdn_remove\",\"file\":\"$target\"}" 4
    fi
    _h1="$(awk 'NR==1{print; exit}' "$target" 2>/dev/null)"
    if ! grep -qE "^# pcc-managed: ${slug} v[0-9]+$" <<< "$_h1"; then
        pcc_fail CONFLICT "该文件没有本脚本的标记（不是我们管理的），**不会删除**：$target" \
            "{\"step\":\"cdn_remove\",\"file\":\"$target\",\"reason\":\"no_marker\"}" 4
    fi
    bak="$(pcc_ng_backup "$slug")" || pcc_fail BACKUP_FAILED "备份失败，未删任何文件" '{"step":"cdn_remove"}' 6
    rm -f "$target" || pcc_fail INTERNAL "删除 $target 失败" '{"step":"cdn_remove"}' 1
    if ! pcc_ng_test; then
        cp -a "$bak/conf.d/pcc-$slug.conf" "$target" 2>/dev/null
        pcc_fail INVALID_CONFIG "删掉片段后 nginx -t 不通过：已恢复该片段，**未 reload**" \
            "{\"step\":\"cdn_remove\",\"file\":\"$target\",\"reloaded\":false}" 6
    fi
    if ! pcc_ng_reload; then
        pcc_warn "nginx reload 失败（片段已删，配置需人工重载）"
    fi
    P_NG_SNIPPET="$target"; P_NG_APPLIED="false"; P_NG_REASON="removed"; P_SERVICE="reloaded"
    P_CDN="nginx"
    P_PRESET="$slug"
    warn_global "已删除 nginx 片段：$target（备份 $bak）"
    pcc_emit 1 OK "cdn removed"
    exit 0
}

# =============================================================
# 十、dry-run：只打印"会做什么 + 最终参数"，不建/不改/不重启
#
# 契约 §8③ 要求 dry-run 不产生文件、不重载 —— 所以这里只调**只读**命令
# （kctl version/capabilities/schema、nginx 探测），一个写操作都没有。
# 任务书还要求把「协议名 → 实际档位」打印出来，所以 dry-run 里做全表解析。
# =============================================================
pcc_join_tiers() {  # $1=空格分隔的 tier 列表 → 单值 或 mixed
    printf '%s' "$1" | awk '{for(i=1;i<=NF;i++) u[$i]=1}
        END{n=0; for(k in u) n++; if(n==1){for(k in u) print k} else print "mixed"}'
}

pcc_dry_run_report_profile() {  # --profile 版：逐个档位说清"会建什么"
    local m preset proto n=0 total cert
    total=${#PROFILE_MEMBERS[@]}
    pcc_say "最终参数："
    pcc_say "  profile        : $P_PROFILE_SET（组合真源 ${PROFILES_FILE:-<无>}）"
    pcc_say "  成员           : $total 档（逐档串行，每档 1 个节点）"
    if (( TIER_EXPLICIT )); then
        pcc_say "  tier           : $P_TIER（用户显式指定 → 成员自带的 @public/@loopback 不生效）"
    else
        pcc_say "  tier           : 默认 $P_TIER；带 @public/@loopback 的档位按成员自己的来"
    fi
    pcc_say "  cdn            : $P_CDN"
    pcc_say "  on_exist       : $P_ONEXIST"
    pcc_say ""
    pcc_say "逐个档位（协议名 + 档位名，现读 kctl 的 schema）："
    for m in ${PROFILE_MEMBERS[@]+"${PROFILE_MEMBERS[@]}"}; do
        n=$((n + 1))
        preset="$(pcc_member_name "$m")"
        pcc_tier_meta_for "$preset"
        proto="$TIER_PROTO"
        case "$TIER_CERT" in
            none)    cert="不需要证书" ;;
            self)    cert="自签即可" ;;
            trusted) cert="必须真证书（本机没有就 skipped）" ;;
            *)       cert="证书要求未导出" ;;
        esac
        pcc_say "  [$n/$total] 协议=${proto:-—}  档位=$preset  tier=$(pcc_member_tier "$m")  $cert"
    done
    pcc_say ""
    pcc_say "会执行的动作："
    pcc_say "  逐档 kctl server node create --proto <档位>（一档一个节点，端口内核分配）"
    case "$P_CDN" in
        nginx) pcc_say "  → 最后只把**过得了 CDN 的**档位挂到 nginx（其余只 warn 不挂）" ;;
        argo)  pcc_say "  → 只摆成回源形态；不起 cloudflared、不碰 argo 状态" ;;
        off)   ;;
    esac
    pcc_say "  → 回源档（@loopback / 全局 loopback）改 listen 为 127.0.0.1 后走 m_sync_reload"
}

pcc_dry_run_report() {
    pcc_say "── dry-run：什么都没做（不建、不改、不重启）──"
    pcc_say ""
    if [[ -n "$P_PROFILE_SET" ]]; then
        pcc_dry_run_report_profile
        return 0
    fi
    pcc_say "最终参数："
    pcc_say "  preset         : $P_PRESET   (preset_input=${P_PRESET_INPUT:-<空>})"
    pcc_say "  协议名 proto   : ${P_PROTO:-<未知>}"
    pcc_say "  实际档位 profile: $P_PROFILE"
    if [[ "$P_TIER" == "loopback" ]]; then
        pcc_say "  tier           : loopback → 片段 listen 改写为 127.0.0.1 + m_sync_reload"
    else
        pcc_say "  tier           : public → 保持 all.sh 默认 0.0.0.0"
    fi
    pcc_say "  port           : ${P_PORT:-<内核挑>}"
    pcc_say "  domain         : ${P_DOMAIN:-<无>}"
    pcc_say "  tag_prefix     : $P_TAG    count=$P_COUNT"
    pcc_say "  cdn            : $P_CDN"
    pcc_say "  on_exist       : $P_ONEXIST"
    [[ -n "$P_PARAMS" ]] && pcc_say "  create --params: $P_PARAMS"
    pcc_say ""
    pcc_say "协议名 → 实际档位（现读 kctl server node schema 的 .data.gen，不手抄）："
    if [[ -n "$P_TABLE" ]]; then
        local p g
        while IFS=$'\t' read -r p g; do
            [[ -n "$p" ]] || continue
            pcc_say "  $(printf '%-10s' "$p") → $g"
        done <<< "$P_TABLE"
    else
        pcc_say "  （读不到 schema 回执：kctl 版本过旧或内核未装）"
    fi
    pcc_say ""
    pcc_say "会执行的动作："
    local i=0 want
    while (( i < P_COUNT )); do
        want=""
        if [[ -n "$P_PORT" ]]; then
            if [[ "$P_PORT" == *-* ]]; then want="$P_PORT"; else want="$((P_PORT + i))"; fi
        fi
        pcc_say "  [$((i + 1))/$P_COUNT] kctl server node create --proto $P_PROFILE${want:+ --port $want}${P_DOMAIN:+ --domain $P_DOMAIN}${P_PARAMS:+ --params '$P_PARAMS'}"
        i=$((i + 1))
    done
    if [[ "$P_TIER" == "loopback" ]]; then
        pcc_say "  → 改写片段 listen 为 127.0.0.1，再走 m_sync_reload（merge→validate→mihomo -t→reload）"
    fi
    case "$P_CDN" in
        nginx)
            if pcc_ng_detect && pcc_ng_probe_conf; then
                local slug; slug="$(pcc_slug "${P_DOMAIN:-$P_PRESET}")"
                pcc_say "  → 写 $NG_CONF/pcc-$slug.conf（首行 '# pcc-managed: $slug v1'）→ nginx -t → reload"
                pcc_say "  → nginx 探测: $NG_MODE${NG_NAME:+（容器 $NG_NAME）}，conf.d=$NG_CONF"
            else
                pcc_say "  → 本机没有可用的 nginx（host/docker 都没探到），真跑会退 3"
            fi ;;
        argo)
            pcc_say "  → 只摆成回源形态（tier 强制 loopback）；不起 cloudflared、不碰 argo 状态" ;;
        off) ;;
    esac
}

# =============================================================
# 十一、主流程
# =============================================================
pcc_build_params

# --cdn-remove 是独立动作：探测 → 只删自己带标记的片段 → nginx -t → reload
if [[ -n "$CLI_REMOVE_SLUG" ]]; then
    pcc_ng_remove "$CLI_REMOVE_SLUG"
fi

# --cdn argo 的语义就是"回源形态"，tier 强制 loopback（契约 §9.2）
if [[ "$P_CDN" == "argo" && "$P_TIER" != "loopback" ]]; then
    pcc_warn "--cdn argo 要求节点只监听 127.0.0.1，已忽略 tier=$P_TIER 并强制 loopback"
    P_TIER="loopback"
fi

# --cdn auto：只读探测。有 nginx + 域名 + 可用证书（受信）才选 nginx；否则 off。
# 绝不安装 nginx、绝不登录/创建/启动 Argo。
AUTO_CDN_REASON=""
if [[ "$P_CDN" == "auto" ]]; then
    _auto_ok=0
    if [[ -z "$P_DOMAIN" ]]; then
        AUTO_CDN_REASON="缺 --domain"
    elif [[ -z "$P_CERT_PATH" && -z "$P_NGCERT" ]]; then
        AUTO_CDN_REASON="缺 --cert-path/--key-path（或 NGINX_CERT/NGINX_KEY）"
    elif ! pcc_ng_detect; then
        AUTO_CDN_REASON="本机没有可用的 nginx"
    elif ! pcc_ng_probe_conf; then
        AUTO_CDN_REASON="找不到 nginx 的 conf.d 目录"
    else
        _auto_ok=1
        if [[ -n "$P_CERT_PATH" ]]; then
            _auto_out="$(pcc_cert_preflight nginx)" || {
                _auto_ok=0
                AUTO_CDN_REASON="证书预检失败（nginx/CDN 需要受信证书）"
            }
        fi
    fi
    if [[ "$_auto_ok" == "1" ]]; then
        P_CDN="nginx"
        P_TIER="loopback"
        P_CDN_AUTO_SELECTED="nginx"
    else
        P_CDN="off"
        P_CDN_AUTO_SELECTED="none"
    fi
fi

if [[ "$DRY_RUN" == "1" ]]; then
    pcc_dry_run_report
    if [[ -n "$P_PROFILE_SET" ]]; then
        # 契约 §10.5 ⑮：dry-run 的节点数 == profiles.conf 里这一档的条数
        # （PROFILE_INTERNAL 的档位不在其中，除非 --include-internal）
        _dry_loop=0
        _dry_tiers=" "
        for _m in ${PROFILE_MEMBERS[@]+"${PROFILE_MEMBERS[@]}"}; do
            _mm="$(pcc_member_name "$_m")"
            _mt="$(pcc_member_tier "$_m")"
            pcc_tier_meta_for "$_mm"
            node_add "$P_TAGBASE-$_mm-planned" "$TIER_PROTO" \
                     "$_mm" "" "$(pcc_kind_of "$_mm")" "unknown" 0 0 1 "" "" "" "$_mt"
            [[ "$_mt" == "loopback" ]] && _dry_loop=1
            _dry_tiers="${_dry_tiers}${_mt} "
        done
        # 回执的 data.tier：一套里各档可能不同 → mixed（逐节点真值在 nodes[].tier）
        P_TIER="$(pcc_join_tiers "$_dry_tiers")"
        if (( _dry_loop )); then
            P_LISTEN_PATCHED=1
            warn_global "tier=loopback：install-preset 会把片段里的 listen 改写为 127.0.0.1 再走内核 m_sync_reload"
            [[ "$P_CDN" == "off" ]] && \
                warn_global "tier=loopback + cdn=off：回源档只在 127.0.0.1 上听，外部无法直连（要对外直连的档位在 profiles.conf 里标 @public）"
        fi
        [[ "$P_CDN" == "argo" ]] && P_NG_UPSTREAM="127.0.0.1:<回源档端口>"
        pcc_emit 1 OK "dry-run"
        exit 0
    fi
    _i=0
    while (( _i < P_COUNT )); do
        _want=""
        if [[ -n "$P_PORT" ]]; then
            if [[ "$P_PORT" == *-* ]]; then _want="$P_PORT"; else _want="$((P_PORT + _i))"; fi
        fi
        node_add "$P_TAGBASE-${_want:-planned}" "$P_PROTO" "$P_PROFILE" "$_want" \
                 "$PROFILE_KIND" "unknown" 0 0 1 "" "" ""
        _i=$((_i + 1))
    done
    if [[ "$P_TIER" == "loopback" ]]; then
        P_LISTEN_PATCHED=1
        warn_global "tier=loopback：all.sh 没有监听地址参数，install-preset 会改写片段里的 listen 为 127.0.0.1 再走内核 m_sync_reload"
        [[ "$P_CDN" == "off" ]] && \
            warn_global "tier=loopback + cdn=off：节点只在 127.0.0.1 上听，外部无法直连（要对外直连用 --tier public）"
    fi
    [[ "$P_CDN" == "argo" ]] && P_NG_UPSTREAM="127.0.0.1:${P_PORT:-<port>}"
    pcc_emit 1 OK "dry-run"
    exit 0
fi

# ---- 真跑：--cdn nginx 先探 nginx（早失败早退，不留半个节点）----
if [[ "$P_CDN" == "nginx" && "$P_CDNFB" == "skip" ]]; then
    _pre_why=""
    if ! pcc_ng_detect; then
        _pre_why="本机没有可用的 nginx"
    elif ! pcc_ng_probe_conf; then
        _pre_why="找不到 nginx 的 conf.d 目录"
    elif [[ -z "$P_DOMAIN" ]]; then
        _pre_why="缺 --domain"
    fi
    if [[ -n "$_pre_why" ]]; then
        pcc_warn "--cdn nginx 预检失败，按 --cdn-fallback=skip 跳过 CDN 入口: $_pre_why"
        P_CDN_SKIP_REASON="$_pre_why"; P_CDN_DEGRADED=1; P_CDN="off"
    fi
fi
if [[ "$P_CDN" == "nginx" ]]; then
    if ! pcc_ng_detect; then
        pcc_fail UNSUPPORTED "本机没有可用的 nginx（host 模式要 nginx 可执行 + /etc/nginx/nginx.conf；docker 模式要 nginx 容器）" \
            "{\"step\":\"cdn_nginx\",\"nginx_mode\":\"$P_NGMODE\",\"host\":\"none\"}" 3
    fi
    P_NG_HOST="$NG_MODE"
    if ! pcc_ng_probe_conf; then
        pcc_fail UNSUPPORTED "找不到 nginx 的 conf.d 目录（不确定该把片段写哪儿）" \
            "{\"step\":\"cdn_nginx\",\"host\":\"$NG_MODE\"}" 3
    fi
    if [[ -z "$P_DOMAIN" ]]; then
        pcc_fail DOMAIN_REQUIRED "--cdn nginx 需要 --domain（回源 server_name 与证书都必须有域名）" \
            '{"step":"cdn_nginx","field":"domain"}' 6
    fi
    # 只读冲突预检：域名已被别人的站点占用时**先退 4**，一个节点都不建
    # （否则用户拿到的是"节点建了、入口没挂上"的半成品）。
    pcc_ng_precheck "$P_DOMAIN"
    if ! pcc_source_cdn; then
        pcc_fail UNSUPPORTED "找不到 src/lib/cdn.sh 的 cdn_render_location（服务端组件未装？）" \
            '{"step":"cdn_nginx","missing":"cdn_render_location"}' 3
    fi
fi

# ---- 节点循环：复用 / 重建 / 新建 ----
#
# 循环体在 pcc_create_loop 里（抽成函数是为了 --profile：一个 profile 是"多个
# 档位"，逐档串行、每档各跑一遍这个循环）。FAILED/FIRST_* 必须留在全局——
# 收尾判定与退出码要看**全部档位**的结果（契约 §6.2 事务性）。
FAILED=0
FIRST_RC=0
FIRST_CODE=""
FIRST_ERR=""
REUSED_TAGS=" "
pcc_create_loop() {  # 建/复用当前 P_PROFILE 的 P_COUNT 个节点
    local i=0 want_port="" hit frag rest tag pf pn pt tier_old cli sec tr mtr crc _last _em
    local _skip_slot=0 ofrag orest otag onode ocli obak rout rrc rmsg
    while (( i < P_COUNT )); do
        want_port=""
        if [[ -n "$P_PORT" ]]; then
            if [[ "$P_PORT" == *-* ]]; then want_port="$P_PORT"; else want_port="$((P_PORT + i))"; fi
        fi

        hit=""
        if [[ "$P_ONEXIST" == "reuse" ]]; then
            hit="$(pcc_find_marked "$P_PROFILE" "${want_port:-}" "$REUSED_TAGS" || true)"
        fi

        if [[ -n "$hit" ]]; then
            frag="${hit%%|*}"; rest="${hit#*|}"
            tag="$(printf '%s' "$rest" | cut -d'|' -f1)"
            pf="$(printf '%s' "$rest" | cut -d'|' -f2)"
            pn="$(printf '%s' "$rest" | cut -d'|' -f3)"
            pt="$(printf '%s' "$rest" | cut -d'|' -f4)"
            tier_old="$(printf '%s' "$rest" | cut -d'|' -f5)"
            cli="$(printf '%s' "$rest" | cut -d'|' -f7)"
            [[ "$cli" == "/nonexistent/space-path" ]] && cli=""
            sec="none"
            if grep -q 'reality-config:' "$frag" 2>/dev/null; then sec="reality"
            elif grep -qE '^[[:space:]]*certificate:' "$frag" 2>/dev/null; then sec="tls"; fi
            tr="$PROFILE_KIND"
            mtr="$(cdn_node_meta_from_fragment "$frag" 2>/dev/null || true)"
            [[ -n "$mtr" && "$mtr" != "|" ]] && tr="${mtr%%|*}"
            # NODE_CTX 第 6 列 = 这个节点**实际**的监听档位（复用时用旧节点记录的，
            # 不是本次请求的）：--profile 下一套里各档可以不同，tier=loopback 的
            # 落地与回读都要按节点自己那一列来。
            node_add "$tag" "${pn:-$P_PROTO}" "${pf:-$P_PROFILE}" "${pt:-0}" "$tr" "$sec" 0 1 1 "" "$frag" "$cli" "${tier_old:-$P_TIER}"
            printf '%s|%s|%s|%s|%s|%s\n' "$tag" "$frag" "$pt" "${pf:-$P_PROFILE}" "$cli" "${tier_old:-$P_TIER}" >> "$NODE_CTX"
            REUSED_TAGS="${REUSED_TAGS}${tag} "
            [[ -n "$tier_old" && "$tier_old" != "$P_TIER" ]] && \
                warn_add "$tag" "复用节点的监听档位是 $tier_old（本次请求 $P_TIER）—— 复用不重建，要改请用 --on-exist recreate"
            i=$((i + 1))
            continue
        fi

        # recreate：先备份 → 再删（可回滚）→ 再建
        if [[ "$P_ONEXIST" == "recreate" ]]; then
            _skip_slot=0
            while IFS= read -r old; do
                [[ -n "$old" ]] || continue
                ofrag="${old%%|*}"; orest="${old#*|}"
                otag="$(printf '%s' "$orest" | cut -d'|' -f1)"
                onode="$(printf '%s' "$orest" | cut -d'|' -f6)"
                ocli="$(printf '%s' "$orest" | cut -d'|' -f7)"
                [[ "$ocli" == "/nonexistent/space-path" ]] && ocli=""
                obak="$ROOT/.pcc-preset-bak/$(date -u +%Y%m%dT%H%M%SZ)-$$"
                if ! mkdir -p "$obak" 2>/dev/null || ! cp -a "$ofrag" "$obak/" 2>/dev/null; then
                    FAILED=$((FAILED + 1)); _skip_slot=1
                    node_add "$otag" "$P_PROTO" "$P_PROFILE" "" "$PROFILE_KIND" "unknown" 0 0 0 \
                        "recreate 前备份片段失败，未删除旧节点：$ofrag" "" ""
                    continue
                fi
                [[ -n "$ocli" && -f "$ocli" ]] && cp -a "$ocli" "$obak/" 2>/dev/null
                pcc_log "旧节点已备份到 $obak（回滚: cp -a $obak/* $CONFD/）"
                rout="$(pcc_kctl server node remove --name "${onode:-${ofrag##*/}}")"; rrc=$?
                if [[ $rrc -ne 0 ]]; then
                    rmsg="$(printf '%s' "$rout" | pcc_json_get message || true)"
                    FAILED=$((FAILED + 1)); _skip_slot=1
                    [[ $FIRST_RC -eq 0 ]] && FIRST_RC=$rrc
                    node_add "$otag" "$P_PROTO" "$P_PROFILE" "" "$PROFILE_KIND" "unknown" 0 0 0 \
                        "recreate 删旧节点失败：${rmsg:-kctl remove 退出码 $rrc}（备份在 $obak）" "" ""
                fi
            done < <(pcc_find_all_marked "$P_PROFILE" "${want_port:-}")
            if (( _skip_slot )); then i=$((i + 1)); continue; fi
        fi

        PCC_LAST_CODE=""
        pcc_create_one "$i" "$want_port"
        crc=$?
        if [[ $crc -ne 0 ]]; then
            _em="$(tail -1 "$NODE_TSV" | cut -d'|' -f10)"
            # 契约 §10.1：--profile 下"本机装不了"的档位（kctl 的 UNSUPPORTED=3：
            # 缺真证书 / 内核不支持该协议 / 试验开关没开）进 skipped[]，**不算失败**，
            # 整体退出码仍是 0；其它错（端口冲突 4 / 参数 2 / 超时 6 / 内部 1）照旧
            # 记失败并让退出码非 0 —— 两类混在一起就分不出"不该装"和"装坏了"。
            if [[ -n "$P_PROFILE_SET" ]] && pcc_skip_reason "${PCC_LAST_CODE:-}" "$_em"; then
                sed -i '$d' "$NODE_TSV"     # 撤销刚写的那条失败行：skipped 不是节点
                skip_add "$P_PROFILE" "$PCC_SKIP_WHY"
                pcc_log "[skip] 档位 $P_PROFILE 本机装不了：$PCC_SKIP_WHY"
            else
                FAILED=$((FAILED + 1))
                if [[ $FIRST_RC -eq 0 ]]; then
                    FIRST_RC=$crc
                    FIRST_CODE="${PCC_LAST_CODE:-INTERNAL}"
                    FIRST_ERR="$_em"
                fi
            fi
        else
            _last="$(tail -1 "$NODE_TSV" | cut -d'|' -f1)"
            REUSED_TAGS="${REUSED_TAGS}${_last} "
        fi
        i=$((i + 1))
    done
}

pcc_run_profile() {  # 契约 §10.1：一次装一整套组合 —— 逐档串行，逐节点记账
    local m idx=0 total preset tiers=" "
    total=${#PROFILE_MEMBERS[@]}
    for m in "${PROFILE_MEMBERS[@]}"; do
        idx=$((idx + 1))
        preset="$(pcc_member_name "$m")"
        # 每个成员自己的一套"全局"：档位名 / 协议名 / tag 前缀 / 传输类别 / 监听档位
        P_PROFILE="$preset"
        P_PRESET="$preset"
        pcc_tier_meta_for "$preset"
        P_PROTO="$TIER_PROTO"
        P_TAGBASE="$(printf '%s-%s' "$P_TAG" "$preset" | tr -c 'A-Za-z0-9._-' '-')"
        PROFILE_KIND="$(pcc_kind_of "$preset")"
        P_TIER="$(pcc_member_tier "$m")"
        P_COUNT=1
        tiers="${tiers}${P_TIER} "
        pcc_log "[$idx/$total] 档位 $preset（协议=${P_PROTO:-kctl 未导出}，tier=$P_TIER）"
        pcc_create_loop
    done
    # 回执的 data.tier：一套里各档可以不同（直连 public + 回源 loopback），
    # 一个值讲不清就如实写 mixed；逐节点的真值在 nodes[].tier。
    P_TIER="$(pcc_join_tiers "$tiers")"
    return 0
}

# --profile：逐档串行；否则就跑当前这一个档位（与加 --profile 之前逐字一致）
if [[ -n "$P_PROFILE_SET" ]]; then
    pcc_run_profile
else
    pcc_create_loop
fi

# ---- tier=loopback：改片段 + 走内核自己的 m_sync_reload ----
#
# --profile 下一套里的档位可以各自不同的监听形态（reality 直连 @public、
# ws/grpc 回源 @loopback），所以这里看的是**每个节点自己那一列 tier**
# （NODE_CTX 第 6 列），不再看全局 P_TIER。
PATCH_FAIL=0
_any_loop=0
while IFS='|' read -r _at _af _ap _apf _ac _atier; do
    [[ "$_atier" == "loopback" ]] && { _any_loop=1; break; }
done < "$NODE_CTX"
if (( _any_loop )); then
    P_LISTEN_PATCHED=1
    patched_any=0
    while IFS='|' read -r tag frag port prof cli ntier; do
        [[ "$ntier" == "loopback" ]] || continue
        [[ -n "$frag" && -f "$frag" ]] || continue
        _n="$(pcc_patch_listen "$frag" 2>/dev/null)"; _prc=$?
        if [[ $_prc -eq 0 ]]; then
            [[ "${_n:-0}" != "0" ]] && patched_any=1
        elif ! grep -qE '^[[:space:]]*listen:[[:space:]]*"?127\.0\.0\.1"?[[:space:]]*$' "$frag" 2>/dev/null; then
            PATCH_FAIL=1
            warn_add "$tag" "listen 改写失败：该片段没有独占一行的 listen:（无法只监听环回）"
        fi
    done < "$NODE_CTX"

    if (( PATCH_FAIL == 0 )); then
        # 只有**真的改写了**片段才 reload；复用一个已经只监听环回的节点时
        # 什么都不做 —— 否则每次幂等运行都白重载一次服务。
        if (( patched_any )); then
            pcc_log "已把片段 listen 改为 127.0.0.1，走内核 m_sync_reload（merge→validate→mihomo -t→reload）"
            if pcc_reload_kernel; then
                P_SERVICE="reloaded"
            else
                PATCH_FAIL=1
                warn_global "m_sync_reload 未通过：配置可能未生效（内核保留了上一份好配置）"
            fi
        fi
        if (( PATCH_FAIL == 0 )); then
            while IFS='|' read -r tag frag port prof cli ntier; do
                [[ "$ntier" == "loopback" ]] || continue
                [[ -n "$port" && "$port" =~ ^[0-9]+$ ]] || continue
                pcc_verify_loopback "$port" || \
                    warn_add "$tag" "回读发现 $port 没有只绑 127.0.0.1（外部仍可达）—— 检查 conf/config.yaml 与内核日志"
            done < "$NODE_CTX"
        fi
    fi
    if (( PATCH_FAIL )); then
        FAILED=$((FAILED + 1))
        [[ $FIRST_RC -eq 0 ]] && FIRST_RC=6
    fi
    warn_global "tier=loopback 的落地方式：all.sh 把 listen 写死 0.0.0.0，本脚本改写片段那一行后走内核 m_sync_reload（不是 all.sh 的参数）"
    wloop="$(grep -c "|loopback\$" "$NODE_CTX" || true)"
    (( ${wloop:-0} > 0 )) && warn_global "本次 $wloop 个节点按回源形态只监听 127.0.0.1（profiles.conf 里标了 @loopback 或全局 tier=loopback 的档位）"
fi

# ---- --cdn nginx：把本次节点挂到 Nginx 上 ----
if [[ "$P_CDN" == "nginx" && $FAILED -eq 0 ]]; then
    locs=""; upstream=""; cert_h=""; key_h=""; dupcheck=""
    while IFS='|' read -r tag frag port prof cli; do
        [[ -n "$frag" && -f "$frag" ]] || continue
        mtr="$(cdn_node_meta_from_fragment "$frag" 2>/dev/null || true)"
        tr="${mtr%%|*}"; path="${mtr#*|}"
        [[ -z "$tr" ]] && tr="tcp"
        case "$tr" in
            ws|grpc|h2|httpupgrade|xhttp) ;;
            *)
                # --profile 是"一整套"：reality / hysteria2 这些**本来就不该**挂在
                # nginx 后面（它们自己终结 TLS）。整单退 3 会把"节点都建好了、只是
                # 入口没挂上"变成一条错误；所以 profile 模式只跳过这一档并 warn。
                # 单档模式仍按契约 §9 硬退 3（用户点名要 nginx 就必须成）。
                if [[ -n "$P_PROFILE_SET" ]]; then
                    pcc_warn "档位 $prof 的传输是 $tr，过不了 CDN：nginx 入口跳过它（节点本身照建）"
                    continue
                fi
                pcc_fail UNSUPPORTED "传输 $tr 过不了 CDN（只有 ws/grpc/h2/httpupgrade/xhttp 可以）；档位 $prof" \
                   "{\"step\":\"cdn_nginx\",\"profile\":\"$prof\",\"transport\":\"$tr\"}" 3 ;;
        esac
        if [[ -n "$dupcheck" && "$dupcheck" == *"|$tr:$path|"* ]]; then
            pcc_warn "节点 $tag 的 location（$tr $path）与前面重复，跳过（同名 location 会让 nginx 起不来）"
            continue
        fi
        dupcheck="${dupcheck}|$tr:$path|"
        [[ -z "$upstream" ]] && upstream="127.0.0.1:$port"
        _ocert="$(awk '/^[[:space:]]*certificate:/{gsub(/["\047]/,"",$2); print $2; exit}' "$frag" 2>/dev/null)"
        if [[ -n "$_ocert" ]] && declare -F pcc_ng_in_container >/dev/null 2>&1; then
            _ocert_c="$(pcc_ng_in_container "$_ocert" 2>/dev/null)" || _ocert_c=""
            [[ -n "$_ocert_c" ]] && _ocert="$_ocert_c"
        fi
        one="$(cdn_render_location "    " "$tag" "$port" "$tr" "$path" 1 "$_ocert" "$P_DOMAIN" 2>/dev/null)"
        one="${one//\$connection_upgrade/\$pcc_connection_upgrade}"
        locs="${locs}${one}"$'\n'
        if [[ -z "$cert_h" ]] && ! grep -q 'reality-config:' "$frag" 2>/dev/null; then
            cert_h="$(awk '/^[[:space:]]*certificate:/{gsub(/["\047]/,"",$2); print $2; exit}' "$frag")"
            key_h="$(awk '/^[[:space:]]*private-key:/{gsub(/["\047]/,"",$2); print $2; exit}' "$frag")"
        fi
    done < "$NODE_CTX"

    [[ -n "$P_NGCERT" ]] && { cert_h="$P_NGCERT"; key_h="$P_NGKEY"; }
    if [[ -z "$cert_h" || ! -f "$cert_h" ]]; then
        pcc_fail CERT_MISSING "--cdn nginx 需要 TLS 证书：本次节点没有 certificate 段，请用 NGINX_CERT/NGINX_KEY 指定（回源证书必须是真证书，Cloudflare 不认自签）" \
            "{\"step\":\"cdn_nginx\",\"profile\":\"$P_PROFILE\",\"field\":\"cert\"}" 6
    fi
    [[ -z "$locs" ]] && pcc_fail INTERNAL "没有可渲染的 location（节点都没建成？）" '{"step":"cdn_nginx"}' 1
    # 证书预检：--cdn nginx 默认要求受信 CA / Cloudflare Origin CA；自签必须显式
    # 走回退或换证书，不能只判"文件存在"。
    _cdn_apply=1
    _cert_pf="$(python3 "$SELF_DIR/src/lib/cert_preflight.py" \
        --cert "$cert_h" --key "$key_h" --domain "$P_DOMAIN" --profile nginx 2>/dev/null)" || {
        _why="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("reason") or "证书预检失败")
except Exception: print("证书预检失败")' "${_cert_pf:-{}}")"
        _cdn_apply=0
        P_NG_APPLIED="false"; P_NG_REASON="$_why"
        if [[ "$P_CDNFB" == "skip" ]]; then
            pcc_warn "--cdn nginx 证书预检失败，按 --cdn-fallback=skip 跳过 CDN 入口: $_why"
            P_CDN_SKIP_REASON="$_why"; P_CDN_DEGRADED=1
        else
            pcc_fail CERT_UNTRUSTED "证书预检失败：$_why" \
                "{\"step\":\"cdn_nginx\",\"field\":\"cert\"}" 6
        fi
    }
    if [[ "$_cdn_apply" == "1" ]] && ! pcc_ng_apply "$P_DOMAIN" "$cert_h" "$key_h" "$locs" "$upstream"; then
        # 节点已经建好了，只是入口没挂上：回**完整信封**（带 nodes[]），
        # 退出码非 0。这样调用方知道"节点在、入口不在"，不会重复建节点。
        P_NG_APPLIED="false"
        : "${NG_FAIL_CODE:=INTERNAL}"
        : "${NG_FAIL_MSG:=nginx 入口未挂上}"
        : "${NG_FAIL_RC:=1}"
        if [[ "$P_CDNFB" == "skip" ]]; then
            pcc_warn "--cdn nginx 落地失败，按 --cdn-fallback=skip 跳过 CDN 入口: $NG_FAIL_MSG"
            P_CDN_SKIP_REASON="$NG_FAIL_MSG"
            P_CDN_DEGRADED=1
        else
            pcc_emit 0 "$NG_FAIL_CODE" "$NG_FAIL_MSG"
            exit "$NG_FAIL_RC"
        fi
    fi
fi

# ---- --cdn argo：只声明意图，绝不启动隧道 ----
if [[ "$P_CDN" == "argo" ]]; then
    P_NG_UPSTREAM="127.0.0.1:$(awk -F'|' 'NR==1{print $3}' "$NODE_CTX")"
    P_NG_APPLIED="false"
    P_NG_HOST="none"
    P_NG_REASON="内核不自动登录/创建/启动 Argo 隧道，也不写域名；需要 PCC 用已有授权隧道调用 tunnel attach（--argo-tunnel/--argo-host + landing 登记）。本脚本只把节点摆成 127.0.0.1 回源形态，不起 cloudflared、不碰 argo 状态"
    warn_global "cdn=argo：节点按回源形态（tier=loopback）建好，upstream=$P_NG_UPSTREAM；隧道请由 PCC 挂"
fi

# ---- 收尾：批量里任一失败 → 退出码非 0（契约 §6.2，不许"部分成功报成功"）----
if (( FAILED > 0 )); then
    rc="$FIRST_RC"
    (( rc == 0 )) && rc=1
    if (( FAILED == 1 && P_COUNT == 1 )); then
        # 单节点失败：错误码用 kctl 原样那个（CONFLICT/UNSUPPORTED/INVALID_ARGUMENT…），
        # PCC 才能按契约 §5 分类；message 用那一条的具体原因。
        pcc_emit 0 "${FIRST_CODE:-INTERNAL}" "失败：${FIRST_ERR:-见 nodes[]}"
    else
        pcc_emit 0 PARTIAL_FAILURE "失败 $FAILED/$P_COUNT（逐节点结果见 nodes[]）"
    fi
    exit "$rc"
fi

_created="$(awk -F'|' '$8=="0" && $9=="1"' "$NODE_TSV" | wc -l)"
_reused="$(awk -F'|' '$8=="1" && $9=="1"' "$NODE_TSV" | wc -l)"
if (( _created == 0 && _reused > 0 )); then
    pcc_emit 1 OK "reused"
elif (( _created == 0 && _reused == 0 )) && [[ -s "$SKIP_TSV" ]]; then
    # 契约 §10.1：一档都没落地，但每档都是"本机装不了"（缺真证书/内核不支持）
    # → 退出码 0，message 如实说 skipped，别写 "installed" 骗人。
    pcc_emit 1 OK "skipped"
else
    pcc_emit 1 OK "installed"
fi
exit 0
