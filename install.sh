#!/usr/bin/env bash
# =============================================================
# mihomo--core 安装引导
#
#   bash <(curl -fsSL <仓库>/install.sh)              # 服务器 + 客户端 菜单
#   bash <(curl -fsSL <仓库>/install.sh) server
#   bash <(curl -fsSL <仓库>/install.sh) client
#
# 客户端与服务端装在不同目录, 共用一个内核安装器, 但 systemd 服务名不同。
# =============================================================
set -uo pipefail

REPO_RAW="${REPO_RAW:-https://github.com/mi1314cat/mihomo--core/raw/refs/heads/main}"

# 镜像链: 国内机器经常连不上 github.com, 单个镜像又不够稳, 所以按顺序全试一遍。
# 每个前缀后面直接拼 <相对路径> 即可, 结构一致。
#
# 顺序很讲究:
#   * ghproxy / gh-proxy 是**实时回源**的, 能立刻拿到刚推上去的版本
#   * jsdelivr 是 CDN **带缓存**的 —— 实测推完 commit 后它仍然返回旧文件,
#     加时间戳也绕不过去。所以只能放最后兜底。
#   * cfgithub 在部分机器上直接超时, 排中间。
REPO_MIRRORS=(
    "https://ghproxy.net/https://raw.githubusercontent.com/mi1314cat/mihomo--core/main"
    "https://gh-proxy.com/https://raw.githubusercontent.com/mi1314cat/mihomo--core/main"
    "${REPO_PROXY:-https://cfgithub.gw2333.workers.dev/https://github.com/mi1314cat/mihomo--core/raw/refs/heads/main}"
    "https://cdn.jsdelivr.net/gh/mi1314cat/mihomo--core@main"
    "https://fastly.jsdelivr.net/gh/mi1314cat/mihomo--core@main"
)

# 整包 (tar.gz) 下载源 —— 逐个 raw 拉 40+ 个文件实测 7.7 秒, 一个整包 1 秒。
# 这是"从 GitHub 进面板时卡一下"的主要来源。
#
# 第一条允许用 TAR_SOURCE 覆盖, 和 REPO_RAW / REPO_PROXY 一个道理:
#   * 自建镜像 / 内网源 (整包放在别处, 不想让安装器去碰 github);
#   * 可重复的验证 —— 把仓库副本打成 tar.gz 放本地, 用 file:// 注入,
#     才能断言"整包这条快路径真的会把仓库根的 kctl.sh 装下去"。
# 不设就完全保持原有行为 (生产默认值不变)。
TAR_SOURCES=(
    "${TAR_SOURCE:-https://codeload.github.com/mi1314cat/mihomo--core/tar.gz/refs/heads/main}"
    "https://ghproxy.net/https://github.com/mi1314cat/mihomo--core/archive/refs/heads/main.tar.gz"
    "https://gh-proxy.com/https://github.com/mi1314cat/mihomo--core/archive/refs/heads/main.tar.gz"
)

# 上次选中的下载源 —— 每次都从主站重新探测, 网络差时要白等几十秒。
SRC_CACHE="${SRC_CACHE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/mihomo-core.src}"

SRV_ROOT="${SRV_ROOT:-/root/catmi/mihomo}"
CLI_ROOT="${CLI_ROOT:-/root/catmi/mihomo-client}"

# ---- 非交互 / 自动化入口（K-03）----
# 默认（无参数或纯 server/client）行为保持不变：装完直接进原生面板。
# 自动化调用显式给动作 + --yes（--non-interactive 同义），不提问、不进面板、
# 退出码可判定，关键步骤写日志，破坏性操作先备份。
ACTION=""
TARGET=""
LEVEL=""
ASSUME_YES=0
NONINTERACTIVE=0
NO_PANEL=0
LOG_FILE="${LOG_FILE:-}"
LOG_EXPLICIT=0
UPDATE_CORE=0
BACKUP_DIR="${BACKUP_DIR:-}"

_install_usage() {
    cat <<'USAGE'
用法:
  install.sh [server|client|all] [--no-panel] [--log FILE]
  install.sh install                          # 交互安装菜单
  install.sh update [--target server|client|all] [--core] [--yes] [--log FILE]
  install.sh uninstall [--target server|client|all]
                       [--level service|nodes|purge] [--yes]
                       [--backup-dir DIR] [--log FILE]
  install.sh --mode <server|client|all|install|update|uninstall> ...

选项:
  -y, --yes, --non-interactive  不提问（安装/更新不进面板；卸载必须带它）
  --no-panel                    安装/更新后不进原生面板
  --core                        与 update 一起用：同时更新 mihomo 内核二进制
  --mode ACTION                 动作（等价于位置参数动作）
  --target server|client|all    update/uninstall 的目标（默认：update=已装侧，uninstall=server）
  --level service|nodes|purge   卸载档位：service=仅服务(默认，保留配置/证书/节点)
                                nodes=再删节点配置；purge=彻底删除（先整目录备份）
  --purge                       --level purge 的简写
  --backup-dir DIR              卸载前备份存放目录（默认安装根同级的 backup-*）
  --log FILE                    追加写操作日志（非交互默认 /var/log/mihomo-core-install.log）
  -h, --help                    显示本帮助

退出码: 0 成功 / 1 执行失败 / 2 参数错误 / 3 未安装或前置不满足
USAGE
}

_arg_die() {
    printf '\033[31m[Error]\033[0m %s\n' "$1" >&2
    exit 2
}

_need_arg() {  # $1=选项 $2=剩余个数
    if (( ${2:-0} < 2 )); then _arg_die "参数 $1 缺少值"; fi
}

while (( $# )); do
    _arg="$1"
    case "$_arg" in
        server|client|all|install|panel|update|uninstall)
            [[ -z "$ACTION" ]] || _arg_die "动作重复: $ACTION 与 $_arg"
            ACTION="$_arg" ;;
        --mode)       _need_arg --mode "$#"; ACTION="$2"; shift ;;
        --mode=*)     ACTION="${_arg#*=}" ;;
        --target)     _need_arg --target "$#"; TARGET="$2"; shift ;;
        --target=*)   TARGET="${_arg#*=}" ;;
        --level)      _need_arg --level "$#"; LEVEL="$2"; shift ;;
        --level=*)    LEVEL="${_arg#*=}" ;;
        --purge)      LEVEL="purge" ;;
        --yes|-y|--non-interactive|--noninteractive)
                      ASSUME_YES=1; NONINTERACTIVE=1 ;;
        --no-panel)   NO_PANEL=1 ;;
        --core)       UPDATE_CORE=1 ;;
        --log)        _need_arg --log "$#"; LOG_FILE="$2"; LOG_EXPLICIT=1; shift ;;
        --log=*)      LOG_FILE="${_arg#*=}"; LOG_EXPLICIT=1 ;;
        --backup-dir) _need_arg --backup-dir "$#"; BACKUP_DIR="$2"; shift ;;
        --backup-dir=*) BACKUP_DIR="${_arg#*=}" ;;
        -h|--help)    _install_usage; exit 0 ;;
        *) _install_usage >&2; _arg_die "未知参数: $_arg" ;;
    esac
    shift
done

case "$ACTION" in
    ""|server|client|all|install|panel|update|uninstall) ;;
    *) _arg_die "未知动作: $ACTION" ;;
esac
case "${TARGET:-}" in
    ""|server|client|all) ;;
    *) _arg_die "--target 只能是 server|client|all: $TARGET" ;;
esac
case "${LEVEL:-}" in
    ""|service|nodes|purge|1|2|3) ;;
    *) _arg_die "--level 只能是 service|nodes|purge: $LEVEL" ;;
esac
if (( NONINTERACTIVE )) && [[ -z "$ACTION" ]]; then
    _arg_die "非交互模式必须明确动作（server|client|all|install|update|uninstall）"
fi
if (( NONINTERACTIVE )) && [[ "$ACTION" == "install" ]]; then
    _arg_die "非交互安装请指定 server、client 或 all（install 是交互菜单）"
fi
if (( NONINTERACTIVE )); then
    export MIHOMO_NONINTERACTIVE=1
else
    export MIHOMO_NONINTERACTIVE="${MIHOMO_NONINTERACTIVE:-0}"
fi

# 操作日志：只写关键动作 + 非交互/显式 --log 时把命令输出 tee 进去。
_install_log() {
    [[ -n "$LOG_FILE" ]] || return 0
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null || true
}
_install_log_init() {
    if [[ -z "$LOG_FILE" ]] && (( NONINTERACTIVE || LOG_EXPLICIT )); then
        LOG_FILE="/var/log/mihomo-core-install.log"
    fi
    [[ -n "$LOG_FILE" ]] || return 0
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    touch "$LOG_FILE" 2>/dev/null || true
    _install_log "==== install.sh $ACTION ${TARGET:+target=$TARGET} ${LEVEL:+level=$LEVEL} yes=$ASSUME_YES ===="
}
_run_logged() {
    if [[ -n "$LOG_FILE" ]] && command -v tee >/dev/null 2>&1; then
        local run_rc
        "$@" 2>&1 | tee -a "$LOG_FILE"
        run_rc=${PIPESTATUS[0]}
        return "$run_rc"
    fi
    "$@"
}

# install.sh 是独立下载执行的, 拿不到 src/lib/ui.sh, 所以这几行在本地再写一份。
# 颜色存**真正的 ESC 字节**: 存字面量时只有 printf "格式串"/echo -e 会解转义,
# printf '%s' "$CYAN" 会原样打印反斜杠, 颜色全废。
_esc() { printf '%b' "$1"; }
GREEN="$(_esc '\e[32m')"; RED="$(_esc '\e[31m')"; YELLOW="$(_esc '\e[33m')"
CYAN="$(_esc '\e[96m')"; MAGENTA="$(_esc '\e[95m')"
BOLD="$(_esc '\e[1m')"; RESET="$(_esc '\e[0m')"

ui_menu() { printf "  ${CYAN}%2s${RESET}. %s\n" "$1" "$2"; }

say()  { printf "${CYAN}[Info]${RESET} %s\n" "$1"; }
ok()   { printf "${GREEN}[OK]${RESET} %s\n" "$1"; }
err()  { printf "${RED}[Error]${RESET} %s\n" "$1"; }
warn() { printf "${YELLOW}[Warn]${RESET} %s\n" "$1"; }
die()  { err "$1"; exit 1; }

[[ "$(id -u)" == "0" ]] || die "请使用 root 权限运行"
command -v curl >/dev/null || die "缺少 curl"
command -v python3 >/dev/null || die "缺少 python3"

# Python 依赖: merge.py / validate.py / build_sub.py 都要 yaml
ensure_yaml() {
    python3 -c "import yaml" 2>/dev/null && return 0
    say "安装 Python 依赖 (PyYAML)..."
    if command -v apt-get >/dev/null; then
        apt-get install -y python3-yaml >/dev/null 2>&1
    elif command -v yum >/dev/null; then
        yum install -y python3-pyyaml >/dev/null 2>&1
    else
        python3 -m pip install --break-system-packages pyyaml >/dev/null 2>&1 \
            || python3 -m pip install pyyaml >/dev/null 2>&1
    fi
    python3 -c "import yaml" 2>/dev/null || die "PyYAML 安装失败"
    ok "PyYAML 就绪"
}

# 探测一次可用源, 结果记在 _SRC 里, 后面所有文件直接用它。
# 之前是每个文件都把整条镜像链重试一遍, 在只能走镜像的国内机器上
# 14 个文件要磨好几十分钟 —— 实测 4 分钟才下完 2 个。
_SRC=""

# ---------- 本机代理兜底 ----------
#
# 客户端的机器常常"网络不行", 这是安装路径上最先撞到的墙。三道防线:
#   1. 用户显式设过 http_proxy/https_proxy -> curl 原生就认, 不用管
#   2. 镜像链 (上面那 6 条)
#   3. 本机自己开着代理, 但代理只写在 /etc/profile.d 下 —— 而
#      `bash <(curl ...)`、ssh 非登录 shell、cron 都不加载那个文件。
#      于是"明明开着代理, 却一路直连到超时"。
#
# 扫端口本质是猜 —— 实测有过扫描表"命中"四个端口、结果全是别的服务。
# 所以按可靠性从高到低找, 扫端口放最后:
#   1. 显式环境变量
#   2. 本项目自己的 mixed-port (我们亲手写下去的值, 最对得上)
#   3. 系统配置文件里真写着的 (/etc/profile.d、~/.bashrc、git config)
#   4. 手动输入
#   5. 端口扫描
_PROXY=""

# 从本项目自己的配置里读 mixed-port
_own_mixed_port() {
    local root="$1" f p
    f="$root/settings.env"
    if [[ -f "$f" ]]; then
        p=$(sed -n 's/^PORT_MIXED=["]*\([0-9]\{2,5\}\)["]*$/\1/p' "$f" 2>/dev/null | awk 'NR==1')
        [[ -n "$p" && "$p" != "0" ]] && { printf '%s' "$p"; return 0; }
    fi
    f="$root/conf/config.yaml"
    if [[ -f "$f" ]]; then
        p=$(sed -n 's/^mixed-port:[[:space:]]*\([0-9]\{2,5\}\)$/\1/p' "$f" 2>/dev/null | awk 'NR==1')
        [[ -n "$p" && "$p" != "0" ]] && { printf '%s' "$p"; return 0; }
    fi
    return 1
}

# 从系统配置文件里读真实写过的代理
_sys_file_proxies() {
    local f v
    for f in /etc/environment /etc/profile /etc/wgetrc /etc/curlrc \
             "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile" "$HOME/.curlrc" \
             /etc/profile.d/*.sh; do
        [[ -f "$f" ]] || continue
        v=$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\?\(https\?\|all\)_proxy[[:space:]]*=[[:space:]]*["'"'"']\?\([^"'"'"'[:space:]]\+\)["'"'"']\?.*/\3/ip' "$f" 2>/dev/null | awk 'NR==1')
        [[ -n "$v" ]] && printf '%s\n' "$v"
    done
    v=$(git config --global --get http.proxy 2>/dev/null)
    [[ -n "$v" ]] && printf '%s\n' "$v"
    return 0
}

_normalize_proxy() {
    local v="$1"
    v="${v// /}"
    [[ -z "$v" ]] && return 1
    # 端口必须 <=65535 —— 只按位数判会放过 99999 这种不存在的端口
    if [[ "$v" =~ ^[0-9]+$ ]]; then
        (( v >= 1 && v <= 65535 )) && { printf 'http://127.0.0.1:%s' "$v"; return 0; }
        return 1
    fi
    if [[ "$v" =~ ^([^:/]+):([0-9]+)$ ]]; then
        (( BASH_REMATCH[2] >= 1 && BASH_REMATCH[2] <= 65535 )) || return 1
        printf 'http://%s:%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; return 0
    fi
    [[ "$v" =~ ^(https?|socks5h?|socks4a?):// ]] && { printf '%s' "$v"; return 0; }
    return 1
}

_proxy_works() {
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
           --proxy "$1" https://api.github.com/ 2>/dev/null)
    [[ "$code" =~ ^[1-4] ]]
}

# 扫端口: 最后的兜底
_scan_ports() {
    local host port code
    for host in 127.0.0.1 localhost; do
        for port in 7890 7891 7897 10808 10809 8080 8118 1080 1081 20171 33211 9444; do
            (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null || continue
            { exec 3<&-; exec 3>&-; } 2>/dev/null
            _proxy_works "http://$host:$port" && printf '%s\n' "http://$host:$port"
        done
    done
    return 0
}

# 找代理。找到就设 _PROXY, 返回 0
_find_proxy() {
    # 用户显式设过 -> 不打扰, curl 自己会认
    [[ -n "${https_proxy:-}${http_proxy:-}${HTTPS_PROXY:-}${HTTP_PROXY:-}" ]] && return 0

    local -a cand=()
    local p mp
    # 2. 本项目自己的 mixed-port
    for p in "$CLI_ROOT" "$SRV_ROOT"; do
        mp="$(_own_mixed_port "$p" 2>/dev/null)" || continue
        cand+=("http://127.0.0.1:$mp")
    done
    # 3. 系统配置文件
    while IFS= read -r p; do [[ -n "$p" ]] && cand+=("$p"); done < <(_sys_file_proxies)

    # 逐个验证
    for p in "${cand[@]}"; do
        if _proxy_works "$p"; then
            _PROXY="$p"
            say "直连全不通, 但读到本机代理: $_PROXY (改走它)"
            return 0
        fi
    done

    # 4. 手动输入 (只在交互时问)
    if [[ -t 0 ]]; then
        printf "  直连与镜像都不通。若你知道本机代理端口, 现在可以填 (直接回车=跳过): " >&2
        local man; read -r man || man=""
        if [[ -n "${man// /}" ]]; then
            local nv; nv="$(_normalize_proxy "$man")" || nv=""
            if [[ -n "$nv" ]] && _proxy_works "$nv"; then
                _PROXY="$nv"
                say "使用手动指定的代理: $_PROXY"
                return 0
            fi
            err "这个代理连不通 (拿 api.github.com 试过)"
        fi
    fi

    # 5. 扫端口
    while IFS= read -r p; do
        [[ -n "$p" ]] && { _PROXY="$p"; say "扫描发现可用代理: $_PROXY"; return 0; }
    done < <(_scan_ports)
    return 1
}

# curl 参数: 有代理就带上
_cargs() { [[ -n "$_PROXY" ]] && printf '%s' "--proxy $_PROXY"; }

_pick_source() {
    [[ -n "$_SRC" ]] && return 0
    local base probe="$1" i
    # 上次用通的源先用**很短**的超时验一遍: 还通就直接用, 不再逐个探测。
    if [[ -r "$SRC_CACHE" ]]; then
        local cached; cached=$(head -1 "$SRC_CACHE" 2>/dev/null | tr -d '[:space:]')
        if [[ -n "$cached" ]] && curl -fsSL --connect-timeout 3 --max-time 6 $(_cargs) \
                "$cached/$probe" -o /dev/null 2>/dev/null; then
            _SRC="$cached"
            return 0
        fi
    fi
    # 第一轮: 直连 / 镜像
    for base in "$REPO_RAW" "${REPO_MIRRORS[@]}"; do
        # 探测给 25 秒而不是 12 秒, 且每个源试两次。
        #
        # 实测: github.com 在那台机器上是连接超时而非拒绝,
        # 12 秒的探测窗口会把本来能用的镜像也判成"不通", 结果整条链全废、
        # 安装直接卡死。而 cdn.jsdelivr.net / ghproxy.net 实际都能通,
        # 只是首包慢 —— 给够时间 + 重试一次就下来了。
        # 探测: 连接 3 秒、总计 8 秒。原来是 25 秒 × 2 次 —— 主站被墙时
        # 光探测就要等 50 秒, 用户看到的是"面板卡死"。连接建不起来就是不通。
        for i in 1 2; do
            if curl -fsSL --connect-timeout 3 --max-time 8 $(_cargs) "$base/$probe" -o /dev/null 2>/dev/null; then
                _SRC="$base"
                mkdir -p "$(dirname "$SRC_CACHE")" 2>/dev/null
                printf '%s\n' "$base" > "$SRC_CACHE" 2>/dev/null || true
                [[ "$base" == "$REPO_RAW" ]] || say "主站不通, 已选用镜像: $(echo "$base" | cut -d/ -f3)"
                return 0
            fi
        done
    done
    # 第二轮: 按可靠性找本机代理, 带着它把整条链再走一遍
    if _find_proxy; then
        for base in "$REPO_RAW" "${REPO_MIRRORS[@]}"; do
            if curl -fsSL --max-time 25 $(_cargs) "$base/$probe" -o /dev/null 2>/dev/null; then
                _SRC="$base"
                say "已选用: $(echo "$base" | cut -d/ -f3) (经代理 $_PROXY)"
                return 0
            fi
        done
    fi
    return 1
}

fetch() {  # fetch <远端相对路径> <本地路径>
    local rel="$1" dst="$2" base
    mkdir -p "$(dirname "$dst")"
    rm -f "$dst"
    _pick_source "README.md" || {
        err "所有下载通道都不可用 (github.com + 各镜像 + 本机代理)"
        err "可先在本机开好代理再重跑; 或用有网的机器下载后 scp 过来"
        return 1
    }
    # 下载超时 90 秒: 内核解压脚本之类的文件在慢网线上确实要这个量级
    for base in "$_SRC"; do
        if curl -fsSL --max-time 90 -H 'Cache-Control: no-cache' $(_cargs) "$base/$rel" -o "$dst" 2>/dev/null && [[ -s "$dst" ]]; then
            return 0
        fi
    done
    # 选中的源中途挂了, 换一个再来
    _SRC=""
    for base in "$REPO_RAW" "${REPO_MIRRORS[@]}"; do
        if curl -fsSL --max-time 90 -H 'Cache-Control: no-cache' $(_cargs) "$base/$rel" -o "$dst" 2>/dev/null && [[ -s "$dst" ]]; then
            _SRC="$base"
            [[ "$base" == "$REPO_RAW" ]] || say "切换到镜像: $(echo "$base" | cut -d/ -f3)"
            return 0
        fi
        rm -f "$dst"
    done
    return 1
}

# ---------- kctl.sh (仓库根的那个文件, 不在 src/ 下) ----------
#
# kctl.sh 是 PCC 的 CLI 薄适配层, 也是**最先装在安装根、而不是 src/ 下**的
# 分发文件 (后面还要加 install-preset.sh / presets/ / tools/check_preset_install.sh,
# 见 _root_entries 一节)。它不能走上面 fetch() 的通用循环, 原因有三条, 每条都是硬约束:
#
#   1) fetch() 第一件事是 `rm -f "$dst"` —— 对 src/ 下的面板文件无所谓
#      (反正整包/清单失败会 die 重来), 但对 kctl.sh 就是**下载失败先把用户
#      手上能用的旧 kctl 删了**, 装完既没有新的也没有旧的。
#   2) fetch() 失败时调用方一律 die。kctl.sh 是可选通道: 拉不到只该 warn,
#      不能把整套面板安装打断 (面板没有 kctl 也能用)。
#   3) 落点必须原子: 先下到**同目录**临时文件, 语法检查通过、chmod 之后
#      再 `mv` —— 同目录 mv 是 rename(2), 不会留下半截文件。
#
# 所以这里给 kctl 单独一套: 失败只 warn / 绝不先删旧文件 / 临时文件 + mv。
KCTL_FILE="kctl.sh"
KCTL_MODE="755"

# 把已存在的 kctl 文件原子装到 <根>/kctl.sh。失败时**不碰**旧文件。
_kctl_install_from() {  # $1=源文件  $2=安装根
    local src="$1" root="$2" tmp
    [[ -f "$src" ]] || return 1
    # 语法不过关的文件不能覆盖旧版本 —— 旧版本至少还能跑。
    bash -n "$src" 2>/dev/null || { warn "$KCTL_FILE 语法检查未通过, 保留旧版本"; return 1; }
    mkdir -p "$root" 2>/dev/null || return 1
    tmp="$root/.$KCTL_FILE.new.$$"
    cp -f "$src" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    chmod "$KCTL_MODE" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$root/$KCTL_FILE" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}

# 从远端拉一次 kctl.sh 并原子安装。0=装好, 1=没装成 (调用方只 warn)
_fetch_kctl() {  # $1=安装根
    local root="$1" tmp="$1/.$KCTL_FILE.dl.$$"
    if ! fetch "$KCTL_FILE" "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        warn "$KCTL_FILE 拉取失败, 本次跳过 (已安装的旧版本原样保留)"
        return 1
    fi
    if _kctl_install_from "$tmp" "$root"; then
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    warn "$KCTL_FILE 安装失败, 已安装的旧版本原样保留"
    return 1
}

# ---------- 仓库根其它分发文件 (install-preset.sh / presets/ / tools/) ----------
#
# 这些和 kctl.sh 一样不在 src/ 下, 但不像 kctl 有专门的落地器。统一按根条目
# 约定: 同目录临时文件 + 语法检查 + chmod + mv; 失败只 warn, 保留旧版本。
# 白名单与 src/manifest.txt 的根条目、tools/check_manifest.sh 三处一致 ——
# 不放开任意顶层文件名, 免得清单里混进别的东西就随手写进安装根。
_root_entry_allowed() {
    case "$1" in
        install-preset.sh|presets/defaults.conf|presets/profiles.conf|tools/check_preset_install.sh) return 0 ;;
    esac
    return 1
}

# 备份/回滚用: 根条目的目录粒度清单 (kctl.sh 另有单独的原子落地器, 不在此列)
_ROOT_DIST_ENTRIES=(install-preset.sh presets tools/check_preset_install.sh)

_root_entry_mode() {
    case "$1" in
        *.sh) printf '755' ;;
        *)    printf '644' ;;
    esac
}

_root_entry_install_from() {  # $1=源文件  $2=安装根  $3=相对路径
    local src="$1" root="$2" rel="$3" dest tmp mode
    [[ -f "$src" ]] || return 1
    case "$rel" in
        *.sh) bash -n "$src" 2>/dev/null \
                  || { warn "$rel 语法检查未通过, 保留旧版本"; return 1; } ;;
    esac
    dest="$root/$rel"
    mode="$(_root_entry_mode "$rel")"
    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
    tmp="$(dirname "$dest")/.$(basename "$dest").new.$$"
    cp -f "$src" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    chmod "$mode" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$dest" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}

# 从清单里取出根目录条目 (不以 src/ 开头、且不是 kctl.sh —— kctl 有专门落地器)。
_list_root_entries() {  # $1=manifest 路径
    local line
    while IFS= read -r line; do
        line="${line%%#*}"
        line="$(printf '%s' "$line" | tr -d '[:space:]')"
        case "$line" in
            ""|src/*|"$KCTL_FILE") continue ;;
        esac
        _root_entry_allowed "$line" && printf '%s\n' "$line"
    done < "$1"
}

# 整包下载: 一次 tar.gz 拿全部 src/, 替代"逐个 raw 下 40+ 个文件"。
fetch_tarball() { # <目标根目录>
    local dst="$1" url tmp ex top
    # 上一轮可能残留的暂存 kctl (只在本次包真的带 kctl.sh 时才重写)
    rm -f "$dst/.$KCTL_FILE.staged" 2>/dev/null
    for url in "${TAR_SOURCES[@]}"; do
        tmp=$(mktemp) || continue
        if curl -fsSL --connect-timeout 5 --max-time 60 $(_cargs) "$url" -o "$tmp" 2>/dev/null \
           && tar -tzf "$tmp" >/dev/null 2>&1; then
            ex=$(mktemp -d) || { rm -f "$tmp"; continue; }
            if tar -xzf "$tmp" -C "$ex" 2>/dev/null; then
                top=$(find "$ex" -maxdepth 1 -mindepth 1 -type d -print -quit 2>/dev/null)
                if [[ -n "$top" && -f "$top/src/manifest.txt" ]]; then
                    mkdir -p "$dst"
                    cp -rf "$top/src/." "$dst/src/" 2>/dev/null
                    # 仓库根的 kctl.sh (清单里的根目录条目) 也一起拿出来, 但先放成
                    # 暂存名: $dst 在 fetch_repo 里就是**安装根**, 直接覆盖可能留下
                    # 半截文件。落地的原子性由调用方走 _kctl_install_from 负责。
                    if [[ -f "$top/kctl.sh" ]]; then
                        cp -f "$top/kctl.sh" "$dst/.$KCTL_FILE.staged" 2>/dev/null || true
                    fi
                    # 清单里的其它根条目同样先暂存, 由调用方原子落地。不硬编码
                    # 文件名: 清单是唯一真源, 新增根条目时这里自动跟上。
                    rm -rf "$dst/.rootdist.staged" 2>/dev/null
                    while IFS= read -r rel; do
                        [[ -n "$rel" && -f "$top/$rel" ]] || continue
                        mkdir -p "$dst/.rootdist.staged/$(dirname "$rel")" 2>/dev/null || true
                        cp -f "$top/$rel" "$dst/.rootdist.staged/$rel" 2>/dev/null || true
                    done < <(_list_root_entries "$top/src/manifest.txt")
                    rm -rf "$ex" "$tmp"
                    return 0
                fi
            fi
            rm -rf "$ex" "$tmp"
            continue
        fi
        rm -f "$tmp"
    done
    return 1
}

# 兜底清单 —— 只在连 src/manifest.txt 都拉不下来时使用。
#
# 为什么不把清单直接写死在这里: 原先就是写死的, 后来新增了 cert.sh /
# preset.sh / cdn.sh 却没人记得同步, 于是全新安装缺了 8 个文件:
# 证书、推荐配置、CDN、防火墙四块功能全部失效, 而**面板照样能启动** ——
# 报错只在启动瞬间刷三行, 用户根本不会注意到, 直到点「添加节点」才发现
# 命令不存在。清单挪进仓库变成 src/manifest.txt 之后, 它和代码在同一个
# 提交里, 改代码时更容易被一起改到, 而且能用 tools/check_manifest.sh 卡住。
#
# ★ 这份兜底**必须和清单逐条一致** (此前悄悄少了 5 个: naming.py /
#   naming_migrate.py / server_extra.sh / link_check.py / VERSION, 于是清单
#   拉不下来的机器会装出一个少了命名迁移/落地检测的面板)。现在
#   tools/check_manifest.sh 会把 install.sh 这份也机械比对, 不再靠"记得同步"。
_FALLBACK_FILES=(
    "src/lib/cdn.sh" "src/lib/cert.sh" "src/lib/cert_sync.sh" "src/lib/cert_preflight.py" "src/lib/core_mgmt.sh"
    "src/lib/dl_route.sh" "src/lib/dns.sh" "src/lib/dns_edit.py"
    "src/lib/env.sh" "src/lib/envtool.py"
    "src/lib/fw.sh" "src/lib/lan_dispatch.sh" "src/lib/merge.py"
    "src/lib/naming.py" "src/lib/naming_migrate.py"
    "src/lib/portcheck.sh" "src/lib/preset.sh" "src/lib/rules_bind.sh"
    "src/lib/server_extra.sh"
    "src/lib/simple_proxy.sh" "src/lib/ui.sh" "src/lib/validate.py"
    "src/lib/webui.sh"
    "src/conf/AnyTLS.sh" "src/conf/Reality.sh" "src/conf/TUIC.sh"
    "src/conf/Trojan.sh" "src/conf/VLESS.sh" "src/conf/XRevise.sh"
    "src/conf/Snell.sh" "src/conf/Mieru.sh" "src/conf/Sudoku.sh"
    "src/conf/all.sh" "src/conf/hysteria2.sh" "src/conf/nginx_apply.py"
    "src/share/build_sub.py" "src/share/link_check.py" "src/share/share.sh" "src/share/share_client.py" "src/share/lan_config.py" "src/share/lan_server.py"
    "src/core_install.sh" "src/server.sh" "src/client.sh"
    "src/VERSION"
    # 仓库根的分发文件 (装在安装根, 不在 src/ 下) —— 见 _fetch_kctl / 根条目
    "kctl.sh"
    "install-preset.sh" "presets/defaults.conf" "presets/profiles.conf"
    "tools/check_preset_install.sh"
)

fetch_repo() {  # 把面板需要的文件拉到本地
    local base="$1"
    local files=()
    local mf="$base/src/manifest.txt"

    # 快路径: 一个整包拿全 (实测 1 秒 vs 逐个 7.7 秒)。
    if fetch_tarball "$base"; then
        chmod +x "$base/src/core_install.sh" 2>/dev/null
        [[ -f "$base/src/server.sh" ]] && chmod +x "$base/src/server.sh" 2>/dev/null
        [[ -f "$base/src/client.sh" ]] && chmod +x "$base/src/client.sh" 2>/dev/null
        # 整包只负责把仓库根的 kctl.sh 放到 .kctl.sh.staged, 落地必须原子
        # (整包解出来的是安装根, 直接 cp 覆盖会留半截文件)。
        if [[ -f "$base/.$KCTL_FILE.staged" ]]; then
            _kctl_install_from "$base/.$KCTL_FILE.staged" "$base" \
                || warn "$KCTL_FILE 安装失败, 已安装的旧版本原样保留"
            rm -f "$base/.$KCTL_FILE.staged"
        else
            # 旧版本的整包里没有 kctl.sh (或者包来自缓存镜像): 再按单文件试一次。
            _fetch_kctl "$base" || true
        fi
        # 清单里的其它根条目 (install-preset.sh / presets/ / tools/) 从暂存区
        # 原子落地。旧整包没有这些条目时跳过, 保留旧版本。
        if [[ -d "$base/.rootdist.staged" ]]; then
            local rel
            while IFS= read -r rel; do
                _root_entry_allowed "$rel" || continue
                _root_entry_install_from "$base/.rootdist.staged/$rel" "$base" "$rel" \
                    || warn "$rel 安装失败, 已安装的旧版本原样保留"
            done < <(cd "$base/.rootdist.staged" && find . -type f -print | sed 's|^\./||')
            rm -rf "$base/.rootdist.staged"
        fi
        ok "面板文件已就绪 ($base/src, 整包下载)"
        return 0
    fi

    # 清单优先走仓库 —— 它是唯一真源
    local tmp; tmp="$(mktemp)"
    if fetch "src/manifest.txt" "$tmp" 2>/dev/null; then
        local line
        while IFS= read -r line; do
            line="${line%%#*}"                    # 去注释
            line="$(printf '%s' "$line" | tr -d '[:space:]')"
            [[ -n "$line" ]] && files+=("$line")
        done < "$tmp"
    fi
    rm -f "$tmp"

    if [[ ${#files[@]} -eq 0 ]]; then
        say "清单拉取失败, 使用内置兜底清单"
        files=("${_FALLBACK_FILES[@]}")
    fi

    local f
    for f in "${files[@]}"; do
        # kctl.sh 单独装: 它失败只 warn, 而且不能先删旧文件 (见 _fetch_kctl)
        [[ "$f" == "$KCTL_FILE" ]] && continue
        # 根条目 (不在 src/ 下): 同样不能先删旧文件, 先取到临时文件再原子落地;
        # 取不到只 warn (清单里的根条目约定)。白名单外的未知条目直接忽略。
        if [[ "$f" != src/* ]]; then
            if ! _root_entry_allowed "$f"; then
                warn "忽略未登记的根目录条目: $f"
                continue
            fi
            local rtmp; rtmp="$(mktemp)"
            if fetch "$f" "$rtmp" >/dev/null 2>&1; then
                _root_entry_install_from "$rtmp" "$base" "$f" \
                    || warn "$f 安装失败, 已安装的旧版本原样保留"
            else
                warn "$f 拉取失败, 本次跳过 (已安装的旧版本原样保留)"
            fi
            rm -f "$rtmp"
            continue
        fi
        fetch "$f" "$base/$f" || { err "下载失败: $f"; return 1; }
    done
    chmod +x "$base/src/core_install.sh" 2>/dev/null
    [[ -f "$base/src/server.sh" ]] && chmod +x "$base/src/server.sh" 2>/dev/null
    [[ -f "$base/src/client.sh" ]] && chmod +x "$base/src/client.sh" 2>/dev/null
    # 清单里没有 kctl.sh 的旧仓库也要试一次: 装的是新 install.sh、源却是旧镜像
    # (jsdelivr 带缓存) 时, 保留一条"能装就装上"的通道。
    _fetch_kctl "$base" || true
    ok "面板文件已就绪 ($base/src, ${#files[@]} 个文件)"
}

# 与面板 print_title 同款: 左边一个空格 + %-42s + 一个空格, 框才是方的。
# 之前左边写了两个空格右边不写, 右边框线被顶掉一格, 看着就是歪的。
banner() {
    printf "${MAGENTA}${BOLD}╔══════════════════════════════════════════════╗\n"
    printf "║ %-42s ║\n" "$1"
    printf "╚══════════════════════════════════════════════╝${RESET}\n"
}

install_server() {
    banner "服务端安装"
    ensure_yaml
    fetch_repo "$SRV_ROOT" || die "面板文件下载失败"

    INSTALL_DIR="$SRV_ROOT" SERVICE_NAME="mihomo" \
        bash "$SRV_ROOT/src/core_install.sh" || die "内核安装失败"

    # 服务端需要的依赖
    [[ -f "$SRV_ROOT/src/server.sh" ]] || {
        fetch "src/server.sh" "$SRV_ROOT/src/server.sh" || die "服务端面板下载失败"
    }
    chmod +x "$SRV_ROOT/src/server.sh"

    ok "服务端安装完成"
    printf '\n  启动面板:\n    \033[1mbash %s/src/server.sh\033[0m\n\n' "$SRV_ROOT"
}

install_client() {
    banner "客户端安装"
    ensure_yaml
    fetch_repo "$CLI_ROOT" || die "面板文件下载失败"

    INSTALL_DIR="$CLI_ROOT" SERVICE_NAME="mihomo-client" \
        bash "$CLI_ROOT/src/core_install.sh" || die "内核安装失败"

    # fetch_repo 已经按清单拉过了, 这里只是兜底 (与服务端那段保持一致)
    [[ -f "$CLI_ROOT/src/client.sh" ]] || {
        fetch "src/client.sh" "$CLI_ROOT/src/client.sh" || die "客户端面板下载失败"
    }
    chmod +x "$CLI_ROOT/src/client.sh"

    # 客户端的配置目录名与服务端一致 (core_install.sh 统一用 conf/)
    ok "客户端安装完成"
    printf '\n  启动面板:\n    \033[1mbash %s/src/client.sh\033[0m\n\n' "$CLI_ROOT"
}

menu() {
    banner "mihomo--core 安装"
    ui_menu 1 "安装服务端 (建节点、发分享)"
    ui_menu 2 "安装客户端 (拉节点、出网)"
    ui_menu 3 "两边都装"
    ui_menu 0 "退出"
    printf "\n  ${CYAN}请选择${RESET}: "
    local c; read -r c
    case "$c" in
        1) install_server; enter_panel "$SRV_ROOT" server.sh ;;
        2) install_client; enter_panel "$CLI_ROOT" client.sh ;;
        3) install_server; install_client; enter_panel "$CLI_ROOT" client.sh ;;
        0) exit 0 ;;
        *) err "无效选项: $c" ;;
    esac
}

# ---------- 进面板 ----------
#
# install.sh 同时是"装"和"进面板"的入口 —— 用户的其它脚本直接调它进面板,
# 所以这里统一收尾: 装完(发现内核已存在而跳过下载也一样)直接拉起面板。
#
# 为什么放在 install.sh 而不是 core_install.sh: 面板脚本 (server.sh /
# client.sh) 是 core_install **之后**才下载的, 从 core_install 里拉会找不到
# 文件 —— 那正是最容易在旧机器上踩到的顺序问题。
# ==================== 进面板前的自动更新 ====================
#
# 目标: 每次 `bash <(curl .../install.sh)` 进面板时自动比对 GitHub, 有新版就
#       静默更新, 不用再手动去菜单里找「更新脚本」。
#
# ★ 铁律: **任何情况下都不能把人挡在面板外面。**
#   fetch() 网络失败会 die 直接退出整个脚本 —— 自动更新绝不能走那条路:
#   GitHub 连不上只是"这次没更新成", 用本地版本继续才是对的。
#   状态码: 0=已更新  10=已是最新  2=取不到(网络/仓库)  3=取到了但落地失败
#
# ★ 为什么放在 install.sh 而不是 server.sh/client.sh 里:
#   进入面板前更新完, 紧接着执行的 `bash src/server.sh` 拿到的**就是新代码**。
#   若放在面板自己里面, bash 早已把脚本读进内存, 更新完界面上仍毫无变化 ——
#   用户会判定成"更新没用"。实测就是这个症状。

# 取版本标记 (src/VERSION, 内容哈希, 只有 12 字节)。
#
# ★ 这是整个自动更新里唯一的**必经网络请求**, 正常情况下就这一次。
#   原来的做法是进面板前把 34 个文件全下下来比一遍, 实测要 7~17 秒,
#   慢一点的网络就是好几分钟 —— 面板卡在"检测到已安装, 直接进入面板"不动,
#   看着像面板坏了。
#   先用一个 12 字节的探针判断, 真的有新版再去下全部。
#
# 超时给得很短 (默认 8 秒): 连不上就跳过更新, 照常进面板。
# 让人多等十几秒去换一个"可能根本没更新", 不划算。
_probe_version() {   # 远端版本号取不到返回非 0
    local t out base; t=$(mktemp) || return 1
    # 原来的探针只打 github.com/raw —— 会 302 到 raw.githubusercontent.com,
    # 而后者在部分网络上直接挂起, 于是每次进面板都白等满 8 秒超时。
    # 现在按实测速度依次试: 实时镜像 -> jsdelivr -> 直连; 每条只给 5 秒。
    for base in \
        "https://gh-proxy.com/https://raw.githubusercontent.com/mi1314cat/mihomo--core/main" \
        "https://fastly.jsdelivr.net/gh/mi1314cat/mihomo--core@main" \
        "${REPO_RAW}"; do
        out=$(curl -fsSL --max-time "${_VERSION_PROBE_TIMEOUT:-5}" -H 'Cache-Control: no-cache' \
                $(_cargs) "${base}/src/VERSION" -o "$t" 2>/dev/null) || true
        if [[ -s "$t" ]]; then
            tr -d '[:space:]' < "$t"; rm -f "$t"; return 0
        fi
    done
    rm -f "$t"; return 1
}

# 取新版到临时目录, 只返回状态码, 从不退出。
fetch_soft() {
    local tmp; tmp="$(mktemp -d)" || return 2
    local f n=0
    local mf="$tmp/manifest.txt"
    # 快路径同 fetch_repo: 整包比逐个文件快一个数量级。
    # ★ 必须把 manifest 也放到 $tmp/manifest.txt —— auto_update 后面是用
    #   `done < "$tmp/manifest.txt"` 逐个比对的; 少了这个文件循环一次都不跑,
    #   于是"内容有差异"被误判成"已是最新", 更新静默失效。
    if fetch_tarball "$tmp" && [[ -f "$tmp/src/manifest.txt" ]]; then
        cp -f "$tmp/src/manifest.txt" "$tmp/manifest.txt"
        # 整包里的仓库根 kctl.sh 挪到 $tmp/kctl.sh —— auto_update 的逐个
        # cmp 与落地都按"清单条目 --> $tmp/<条目>" 取值, 少了它就会被判成
        # "kctl.sh 不存在" 而永远不更新 (同 manifest.txt 那个坑)。
        [[ -f "$tmp/.$KCTL_FILE.staged" ]] && mv -f "$tmp/.$KCTL_FILE.staged" "$tmp/$KCTL_FILE"
        # 其它根条目同样归位到 $tmp/<条目> —— 比对与落地都按这个路径取值。
        if [[ -d "$tmp/.rootdist.staged" ]]; then
            local rel
            while IFS= read -r rel; do
                _root_entry_allowed "$rel" || continue
                mkdir -p "$tmp/$(dirname "$rel")" 2>/dev/null
                cp -f "$tmp/.rootdist.staged/$rel" "$tmp/$rel" 2>/dev/null || true
            done < <(cd "$tmp/.rootdist.staged" && find . -type f -print | sed 's|^\./||')
            rm -rf "$tmp/.rootdist.staged"
        fi
        printf '%s\n' "$tmp"
        return 0
    fi
    if ! fetch "src/manifest.txt" "$mf" 2>/dev/null; then
        rm -rf "$tmp"; return 2
    fi
    local files=() line
    while IFS= read -r line; do
        line="${line%%#*}"
        line="$(printf '%s' "$line" | tr -d '[:space:]')"
        [[ -n "$line" ]] && files+=("$line")
    done < "$mf"
    (( ${#files[@]} > 0 )) || { rm -rf "$tmp"; return 2; }

    for f in "${files[@]}"; do
        # 白名单外的根条目 (不以 src/ 开头) 直接忽略; kctl 单独拉。
        if [[ "$f" != src/* && "$f" != "$KCTL_FILE" ]] && ! _root_entry_allowed "$f"; then
            warn "忽略未登记的根目录条目: $f"
            continue
        fi
        mkdir -p "$tmp/$(dirname "$f")"
        if ! fetch "$f" "$tmp/$f" >/dev/null 2>&1; then
            # 根条目 (kctl.sh / install-preset.sh / presets/ / tools/) 是可选的:
            # 拉不到就跳过这一个文件, 不要把整次更新判成失败 (已安装的旧版本
            # 原样保留)。src/ 下的面板文件仍然保持"缺一个就整体不更新"的老规矩。
            if [[ "$f" == "$KCTL_FILE" || "$f" != src/* ]]; then
                warn "$f 拉取失败, 本次跳过 (已安装的旧版本原样保留)"
                rm -f "$tmp/$f"
                continue
            fi
            rm -rf "$tmp"; return 3
        fi
        n=$((n+1))
    done
    printf '%s\n' "$tmp"
    return 0
}

# 更新前备份。静默改自己的代码必须留退路 —— 万一新版有问题, 没有备份就只能
# 靠用户手工抢救。
backup_scripts() {
    local root="$1"
    local b="$root/backup/scripts-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$b" 2>/dev/null || { printf ''; return 1; }
    cp -rf "$root/src" "$b/" 2>/dev/null
    # kctl.sh 不在 src/ 下 —— 只备份 src 就等于"它永远不会被回滚"。
    [[ -f "$root/$KCTL_FILE" ]] && cp -f "$root/$KCTL_FILE" "$b/" 2>/dev/null
    # 无交互预设安装的根分发文件同样不在 src/ 下, 一起备份。
    local rel
    for rel in "${_ROOT_DIST_ENTRIES[@]}"; do
        [[ -e "$root/$rel" ]] || continue
        mkdir -p "$b/$(dirname "$rel")" 2>/dev/null || continue
        cp -rf "$root/$rel" "$b/$(dirname "$rel")/" 2>/dev/null
    done
    printf '%s' "$b"
}

restore_scripts() {
    local b="$1" root="$2"
    [[ -n "$b" && -d "$b/src" ]] || return 1
    cp -rf "$b/src/." "$root/src/" 2>/dev/null || return 1
    if [[ -f "$b/$KCTL_FILE" ]]; then
        cp -f "$b/$KCTL_FILE" "$root/$KCTL_FILE" 2>/dev/null && chmod "$KCTL_MODE" "$root/$KCTL_FILE" 2>/dev/null
    fi
    local rel
    for rel in "${_ROOT_DIST_ENTRIES[@]}"; do
        [[ -e "$b/$rel" ]] || continue
        mkdir -p "$root/$(dirname "$rel")" 2>/dev/null || continue
        cp -rf "$b/$rel" "$root/$(dirname "$rel")/" 2>/dev/null
    done
    return 0
}

# 更新后的脚本必须全部通过语法检查, 否则立刻回滚。
# 有语法错误的面板会直接起不来, 而用户此刻正要进面板 —— 那等于把门锁死了。
scripts_sane() {
    local root="$1" f
    for f in "$root"/src/*.sh "$root"/src/conf/*.sh "$root"/src/lib/*.sh; do
        [[ -f "$f" ]] || continue
        bash -n "$f" 2>/dev/null || return 1
    done
    # kctl.sh 也是 bash 脚本, 同样要过闸 —— 它坏了 CLI 通道就整条不可用。
    [[ -f "$root/$KCTL_FILE" ]] && { bash -n "$root/$KCTL_FILE" 2>/dev/null || return 1; }
    # 根分发的可执行脚本 (install-preset.sh / tools/check_preset_install.sh)
    for f in "$root/install-preset.sh" "$root/tools/check_preset_install.sh"; do
        [[ -f "$f" ]] || continue
        bash -n "$f" 2>/dev/null || return 1
    done
    local py
    for py in "$root"/src/lib/*.py "$root"/src/conf/*.py "$root"/src/share/*.py; do
        [[ -f "$py" ]] || continue
        python3 -c "import ast,sys; ast.parse(open(sys.argv[1],encoding='utf-8').read())" "$py" 2>/dev/null || return 1
    done
    return 0
}

# 自动更新。0=已更新  10=已是最新  其它=没更新成 (调用方照常进面板)
auto_update() {
    local root="$1" rc=0 t0=$SECONDS tmp
    [[ -d "$root/src" ]] || return 2

    # ---- 第 0 步: 5 分钟内探过就跳过 ----
    # 每次进面板都为一个 12 字节文件去等网络没有意义; 断网时更糟 ——
    # 探针失败也会记时间戳, 否则每次进面板都要等满超时。
    local cache="$root/.version-check" now last
    now=$(date +%s)
    last=$(head -1 "$cache" 2>/dev/null | tr -dc '0-9')
    if [[ -n "$last" ]] && (( now - last < 300 )); then
        return 10
    fi

    # ---- 第一步: 12 字节探针, 绝大多数情况到这就结束了 ----
    local cur rem
    cur=$(head -1 "$root/src/VERSION" 2>/dev/null | tr -d '[:space:]')
    if rem=$(_probe_version) && [[ -n "$rem" ]]; then
        printf '%s\n' "$now" > "$cache" 2>/dev/null || true
        if [[ "$cur" == "$rem" ]]; then
            return 10          # 已是最新, 一个文件都不用下
        fi
        say "面板有新版本 (${cur:-未知} → $rem), 正在更新…"
    else
        printf '%s\n' "$now" > "$cache" 2>/dev/null || true
        warn "暂时连不上 GitHub, 跳过更新 (不影响使用)"
        return 2
    fi

    tmp=$(fetch_soft) || rc=$?
    case $rc in
        2) warn "暂时连不上 GitHub, 这次跳过更新 (不影响使用)"; return 2 ;;
        3) warn "新版文件没取全, 已保留本地版本"; return 1 ;;
    esac
    [[ -d "$tmp" ]] || { warn "更新失败, 已保留本地版本"; return 1; }

    # 内容一致就别白覆盖一遍 (每次进面板都重写文件 + 建备份, 用户会以为在改动)。
    #
    # ⚠ 必须**逐个清单文件**比对, 不能 diff -rq 整个 src 目录:
    #   src/manifest.txt 是清单自己, 不会列进自己, 于是 diff 永远报
    #   "Only in src: manifest.txt" —— 每次进面板都判定为"有更新",
    #   白跑一遍下载还建一个备份目录。同理用户自己加的本地文件也会被算进去。
    local same=1 f2
    while IFS= read -r f2; do
        f2="${f2%%#*}"
        f2="$(printf '%s' "$f2" | tr -d '[:space:]')"
        [[ -n "$f2" ]] || continue
        cmp -s "$tmp/$f2" "$root/$f2" || { same=0; break; }
    done < "$tmp/manifest.txt"
    if (( same )); then
        rm -rf "$tmp"; return 10
    fi

    local bak; bak=$(backup_scripts "$root")
    [[ -n "$bak" ]] || warn "备份目录创建失败, 继续更新 (出问题请手动回滚)"

    cp -rf "$tmp/src/." "$root/src/" || { rm -rf "$tmp"; warn "覆盖失败, 已保留本地版本"; return 1; }
    chmod +x "$root"/src/*.sh "$root"/src/conf/*.sh "$root"/src/lib/*.sh 2>/dev/null
    # kctl.sh 不在 src/ 下, 上面的 cp 覆盖不到它 —— 必须单独原子落地。
    # 只有本次真的取到了才动它: 取不到就保留旧版本 (fetch_soft 已 warn)。
    if [[ -f "$tmp/$KCTL_FILE" ]]; then
        _kctl_install_from "$tmp/$KCTL_FILE" "$root" \
            || warn "$KCTL_FILE 更新失败, 已安装的旧版本原样保留"
    fi
    # 其它根条目 (install-preset.sh / presets/ / tools/) 同样不在 src/ 下,
    # 按清单从 $tmp 原子落地; 没取到就保留旧版本 (fetch_soft 已 warn)。
    local rel
    while IFS= read -r rel; do
        rel="${rel%%#*}"
        rel="$(printf '%s' "$rel" | tr -d '[:space:]')"
        case "$rel" in ""|src/*|"$KCTL_FILE") continue ;; esac
        _root_entry_allowed "$rel" || continue
        [[ -f "$tmp/$rel" ]] || continue
        _root_entry_install_from "$tmp/$rel" "$root" "$rel" \
            || warn "$rel 更新失败, 已安装的旧版本原样保留"
    done < "$tmp/manifest.txt"
    rm -rf "$tmp"

    if ! scripts_sane "$root"; then
        warn "新版脚本没通过语法检查, 已自动回滚"
        restore_scripts "$bak" "$root" && ok "已回滚到更新前的版本"
        return 1
    fi
    ok "已自动更新到最新版本  [$((SECONDS - t0))s]"
    [[ -n "$bak" ]] && say "旧版本备份: $bak"
    return 0
}

enter_panel() {
    local root="$1" script="$2"
    [[ -f "$root/src/$script" ]] || { err "面板未就绪, 请手动运行 $root/src/$script"; return 0; }
    printf '\n'
    # 进面板前先自动更新 —— 这样紧接着执行的 server.sh/client.sh 拿到的
    # 就是新代码, 当场生效 (见 auto_update 上面的说明)。
    auto_update "$root" || true
    bash "$root/src/$script"
}

# ---------- 已装检测: 这条命令的心智模型是"进面板", 不是"安装" ----------
#
# 对齐 SB install.sh 的 existing():
#
#     if systemctl is-active sing-box && [[ -x "$SRV_ROOT/sing-box.sh" ]]; then
#         existing; exit $?        # 装过的机器再跑一次 -> 整个安装菜单直接跳过
#     fi
#
# 它那条一键命令的意思是"**进入面板**"。第一次跑是装完进面板, 第一百次跑是
# 直接进面板 —— 用户永远不需要记住"我这边到底是客户端还是服务端"。
#
# 我们之前没这一步: 每次跑都先甩一个"1. 服务端 / 2. 客户端"的安装菜单,
# 用户明明已经装好了客户端, 还是得先回答一个和当下意图无关的问题, 然后
# 打完安装日志就退出 (menu() 当时没接 enter_panel) —— 一点都不丝滑。
#
# 我们比 SB 多一侧 (服务端 + 客户端), 所以规则按"装了几侧"分:
#   只装了一侧 -> 直接进那一侧   (用户不用回忆自己在哪边)
#   两侧都装了 -> 让用户选进哪边 (不猜, 猜错比多问一句更烦)
#   一侧都没装 -> 走安装菜单
_panel_ready() { [[ -f "$1/src/$2" ]]; }

smart_entry() {
    local s=0 c=0
    _panel_ready "$SRV_ROOT" server.sh && s=1
    _panel_ready "$CLI_ROOT" client.sh && c=1

    if (( s && c )); then
        banner "mihomo--core"
        say "本机已装: 服务端 + 客户端"
        ui_menu 1 "进入服务端面板 (建节点、发分享)"
        ui_menu 2 "进入客户端面板 (拉节点、出网)"
        ui_menu 3 "重新安装 / 安装另一端"
        ui_menu 0 "退出"
        printf "\n  ${CYAN}请选择${RESET}: "
        local k; read -r k
        case "$k" in
            1) enter_panel "$SRV_ROOT" server.sh ;;
            2) enter_panel "$CLI_ROOT" client.sh ;;
            3) menu ;;
            0) exit 0 ;;
            *) err "无效选项: $k" ;;
        esac
    elif (( c )); then
        say "检测到已安装客户端, 直接进入面板"
        enter_panel "$CLI_ROOT" client.sh
    elif (( s )); then
        say "检测到已安装服务端, 直接进入面板"
        enter_panel "$SRV_ROOT" server.sh
    else
        menu
    fi
}

# 安装/更新一侧：失败时把脚本回滚到操作前的备份（内核二进制由 core_install.sh
# 自己的失败回滚负责）。$1=server|client
install_side_checked() {
    local side="$1" root bak="" rc=0
    if [[ "$side" == "server" ]]; then root="$SRV_ROOT"; else root="$CLI_ROOT"; fi
    if [[ -d "$root" && ( -d "$root/src" || -f "$root/kctl.sh" || -f "$root/src/server.sh" || -f "$root/src/client.sh" ) ]]; then
        bak="$(backup_scripts "$root")"
        _install_log "install($side) backup=${bak:-FAILED}"
        [[ -n "$bak" ]] || warn "更新前备份失败（将不自动回滚脚本）: $root"
    fi
    if [[ "$side" == "server" ]]; then
        ( install_server ) || rc=$?
    else
        ( install_client ) || rc=$?
    fi
    if (( rc != 0 )); then
        _install_log "install($side) failed rc=$rc"
        if [[ -n "$bak" ]]; then
            if restore_scripts "$bak" "$root"; then
                _install_log "install($side) scripts restored from $bak"
                warn "安装失败，脚本已回滚到操作前的版本（备份: $bak）"
            else
                _install_log "install($side) scripts restore FAILED from $bak"
                err "脚本回滚失败，请手工从 $bak 恢复: $root"
            fi
        fi
    else
        _install_log "install($side) ok"
    fi
    return "$rc"
}

# 更新脚本（--core 时连同内核一起走 core_install.sh）。只覆盖脚本/内核，
# 不碰 conf/（节点与证书）；失败自动还原操作前的脚本备份。
do_update() {
    local target="${TARGET:-all}" rc=0 spec role root svc bak
    local -a specs=()
    case "$target" in
        server) specs=("server:$SRV_ROOT") ;;
        client) specs=("client:$CLI_ROOT") ;;
        all)
            [[ -d "$SRV_ROOT" ]] && specs+=("server:$SRV_ROOT")
            [[ -d "$CLI_ROOT" ]] && specs+=("client:$CLI_ROOT") ;;
    esac
    if (( ${#specs[@]} == 0 )); then
        err "没有找到可更新的安装（SRV_ROOT=$SRV_ROOT CLI_ROOT=$CLI_ROOT）"
        return 3
    fi
    for spec in "${specs[@]}"; do
        role="${spec%%:*}"; root="${spec#*:}"
        if [[ ! -d "$root/src" ]]; then
            err "更新目标不是已安装目录（缺 src/）: $root"
            rc=3; continue
        fi
        _install_log "update($role) start root=$root core=$UPDATE_CORE"
        bak="$(backup_scripts "$root")"
        if [[ -z "$bak" ]]; then
            err "更新前备份失败, 已中止: $root"
            _install_log "update($role) backup FAILED"
            rc=1; continue
        fi
        _install_log "update($role) backup=$bak"
        if ! ( fetch_repo "$root" ); then
            err "下载/落盘新版脚本失败: $root"
            restore_scripts "$bak" "$root" && warn "已回滚脚本到: $bak"
            _install_log "update($role) fetch failed; restored"
            rc=1; continue
        fi
        if ! scripts_sane "$root"; then
            err "新版脚本未通过语法检查，已回滚: $root"
            restore_scripts "$bak" "$root" && warn "已回滚脚本到: $bak"
            _install_log "update($role) syntax failed; restored"
            rc=1; continue
        fi
        if (( UPDATE_CORE )); then
            svc="mihomo"; [[ "$role" == "client" ]] && svc="mihomo-client"
            _install_log "update($role) core_install start"
            if ! ( INSTALL_DIR="$root" SERVICE_NAME="$svc" ROLE="$role" \
                       MIHOMO_SKIP_IF_PRESENT=0 bash "$root/src/core_install.sh" ); then
                err "内核更新失败, 回滚脚本: $root"
                restore_scripts "$bak" "$root" && warn "已回滚脚本到: $bak"
                _install_log "update($role) core_install failed; restored scripts"
                rc=1; continue
            fi
        fi
        _install_log "update($role) ok root=$root backup=$bak"
        ok "已更新 $role: $root（脚本备份: $bak）"
    done
    return "$rc"
}

# 卸载：默认只卸服务并保留配置/证书/节点；nodes 再删节点；purge 彻底删除。
# 任何档位都先备份（由 server.sh/client.sh 的 __uninstall 实现，备份失败即中止）。
do_uninstall() {
    local target="${TARGET:-server}" level="${LEVEL:-service}" rc=0 spec role root script lvl urc
    local -a specs=()
    case "$level" in
        1) level=service ;; 2) level=nodes ;; 3) level=purge ;;
    esac
    case "$target" in
        server) specs=("server:$SRV_ROOT") ;;
        client) specs=("client:$CLI_ROOT") ;;
        all) specs=("server:$SRV_ROOT" "client:$CLI_ROOT") ;;
    esac
    for spec in "${specs[@]}"; do
        role="${spec%%:*}"; root="${spec#*:}"
        script="$root/src/${role}.sh"
        if [[ ! -f "$script" ]]; then
            err "找不到卸载入口 $script（该侧未安装？）"
            (( rc == 0 )) && rc=3
            continue
        fi
        lvl="$level"
        if [[ "$role" == "client" ]]; then
            case "$level" in
                nodes) err "客户端没有 nodes 档位（用 service 或 purge）"; (( rc == 0 )) && rc=2; continue ;;
                purge) lvl="purge" ;;
                *)     lvl="service" ;;
            esac
        fi
        if (( ASSUME_YES )); then
            local -a uargs=(__uninstall --mode "$lvl" --yes)
            [[ -n "$BACKUP_DIR" ]] && uargs+=(--backup-dir "$BACKUP_DIR")
            _install_log "uninstall($role) start level=$lvl root=$root"
            if [[ "$role" == "server" ]]; then
                ( SRV_ROOT="$root" bash "$script" "${uargs[@]}" ); urc=$?
            else
                ( CLI_ROOT="$root" bash "$script" "${uargs[@]}" ); urc=$?
            fi
            if (( urc != 0 )); then
                err "卸载失败 ($role): 退出码 $urc"
                _install_log "uninstall($role) failed rc=$urc"
                rc=$urc
            else
                _install_log "uninstall($role) ok"
            fi
        else
            if [[ -t 0 ]]; then
                # 原生交互卸载面板（保留原行为）
                if [[ "$role" == "server" ]]; then
                    ( SRV_ROOT="$root" bash "$script" uninstall ); urc=$?
                else
                    ( CLI_ROOT="$root" bash "$script" uninstall ); urc=$?
                fi
                (( urc == 0 )) || rc=$urc
            else
                err "非交互环境卸载必须加 --yes（--level service|nodes|purge）"
                (( rc == 0 )) && rc=2
            fi
        fi
    done
    return "$rc"
}

# 面板里的"切换到另一端"会以 `install.sh client` / `install.sh server` 回来,
# 所以这两条子命令必须既能装也能进 —— 装完直接进, 已装则直接进。
_install_log_init
run_rc=0
case "$ACTION" in
    server)
        _run_logged install_side_checked server || run_rc=$?
        if (( run_rc == 0 && NO_PANEL == 0 && NONINTERACTIVE == 0 )); then
            enter_panel "$SRV_ROOT" server.sh
        fi ;;
    client)
        _run_logged install_side_checked client || run_rc=$?
        if (( run_rc == 0 && NO_PANEL == 0 && NONINTERACTIVE == 0 )); then
            enter_panel "$CLI_ROOT" client.sh
        fi ;;
    all)
        _run_logged install_side_checked server || run_rc=$?
        if (( run_rc == 0 )); then
            _run_logged install_side_checked client || run_rc=$?
        fi
        if (( run_rc == 0 && NO_PANEL == 0 && NONINTERACTIVE == 0 )); then
            enter_panel "$CLI_ROOT" client.sh
        fi ;;
    install) menu ;;        # 想强制走安装菜单时用 (不给就按已装情况智能进)
    panel)   smart_entry ;;
    update)  _run_logged do_update || run_rc=$? ;;
    uninstall) _run_logged do_uninstall || run_rc=$? ;;
    *)       smart_entry ;;
esac
exit "$run_rc"
