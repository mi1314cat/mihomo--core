#!/usr/bin/env bash
# =============================================================
# prepush_check.sh — pre-push 闸门（快进安全判据）＋ 安装/校验/自测
#
# 为什么需要这个钩子（这个坑实际踩了三次）：
#
#   本地 main 停在旧位置时执行 `git push origin main`，推的是**过期的本地
#   main**，远端 main 直接倒退；而 git 只报一句 `forced update`、**退出码
#   仍是 0**，看起来像成功 —— 远端已有提交被悄悄丢掉。
#
# ★ 旧判据已失效，必须换掉，不是"可以换"：
#   旧钩子要求「本地 main 必须等于本地 refactor/v2」。两条分支已分叉
#   192 / 224 个提交（merge-base bd0240a），这个等式**永远不成立** ——
#   于是钩子拒掉所有 main 推送，成了纯粹的路障，而不是保护。
#
# 新判据（快进安全，与"哪条分支"无关）：
#
#   推 refs/heads/main 时，
#     * 远端 main 不存在（remote_sha 全 0）        → 放行（首次推送）
#     * 远端 main 是本地待推提交的祖先
#       （git merge-base --is-ancestor <remote> <local>）→ 放行（快进）
#     * 否则（会发生**回退 / 强推**）                → 拒绝，并提示"请先合并/对齐"
#
#   任何情况下都不允许**丢弃远端已有提交** —— 包括删除远端 main
#   （local_sha 全 0）也一律拒绝，因为那同样是"把远端提交丢掉"。
#
#   要发版而本地 main 落后时，正确做法是把远端 main 合进本地再推：
#       git fetch <remote> main && git merge <remote>/main
#       git push <remote> main
#   历史分叉（比如 main 与 refactor/v2）也走同一条路：先合并，让远端提交
#   成为本地提交的祖先，快进判据自然成立。
#
# 用法：
#   bash tools/prepush_check.sh                  # 钩子模式（git 调用，stdin 读 ref 行）
#   bash tools/prepush_check.sh hook [remote]    # 显式钩子模式（自测/调试用）
#   bash tools/prepush_check.sh install          # 安装到 .git/hooks/pre-push
#   bash tools/prepush_check.sh check            # 校验"已安装且未过期"（check_all 用）
#   bash tools/prepush_check.sh selftest         # 临时 git 仓库跑三条路径
#
# 钩子本体（.git/hooks/pre-push）不进 git，所以**逻辑只在本文件**：
#   安装/校验都走 `bash tools/prepush_check.sh install|check`。
# =============================================================
set -uo pipefail

ZERO=0000000000000000000000000000000000000000
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
IMPL="$HERE/$(basename "${BASH_SOURCE[0]}")"

usage() {
    sed -n '/^# 用法/,/^# =/p' "$IMPL" | sed 's/^# \{0,1\}//' >&2
}

# ------------------------------------------------------------------ 判定核心
# stdin（pre-push 协议，每行 4 字段）:
#   <local_ref> <local_sha> <remote_ref> <remote_sha>
# 返回 0 = 放行，1 = 拒绝。
hook_main() {
    local remote="${1:-origin}" status=0
    local lref lsha rref rsha
    while read -r lref lsha rref rsha; do
        [[ -n "${rref:-}" ]] || continue
        # 只守 main；其它分支（含 refactor/v2、特性分支）不拦
        case "$rref" in
            refs/heads/main) ;;
            *) continue ;;
        esac

        # 删除远端 main = 丢弃远端全部提交 → 一律拒绝
        if [[ "${lsha:-}" == "$ZERO" ]]; then
            printf '\n  ✘ 拒绝删除远端 main（refs/heads/main）\n' >&2
            printf '    删除远端分支等于丢弃远端已有提交, 本钩子不允许。\n' >&2
            printf '    确实要下线仓库请走 GitHub 设置, 别用 push 删分支。\n\n' >&2
            status=1
            continue
        fi

        # 远端不存在（新分支/首次推送）→ 无提交可丢，放行
        if [[ -z "${rsha:-}" || "${rsha:-}" == "$ZERO" ]]; then
            printf '  ✔ 远端 main 不存在, 首次推送, 放行。\n' >&2
            continue
        fi

        # 本地没有远端那个提交对象：无法证明是快进 → 保守拒绝（fail closed）
        if ! git cat-file -e "${rsha}^{commit}" 2>/dev/null; then
            printf '\n  ✘ 拒绝推送 main: 本地没有远端 main 的提交 %s\n' "${rsha:0:12}" >&2
            printf '    无法证明这次推送是快进, 按"可能丢远端提交"处理。\n' >&2
            printf '    请先合并/对齐: git fetch %s main\n\n' "$remote" >&2
            status=1
            continue
        fi

        # 快进判据：远端 tip 是本地待推提交的祖先 → 不丢任何远端提交
        if git merge-base --is-ancestor "$rsha" "$lsha" 2>/dev/null; then
            continue
        fi

        # 剩下的就是回退 / 强推
        printf '\n  ✘ 拒绝推送 refs/heads/main（会丢弃远端已有提交）\n\n' >&2
        printf '    本地 main = %s\n' "$(git rev-parse --short "$lsha" 2>/dev/null || printf '%s' "${lsha:0:12}")" >&2
        printf '    远端 main = %s\n' "$(git rev-parse --short "$rsha" 2>/dev/null || printf '%s' "${rsha:0:12}")" >&2
        printf '    远端 main 不是本地 HEAD 的祖先 → 这次推送是回退/强推。\n' >&2
        printf '    (git 对此只报 forced update, 退出码仍是 0 —— 看起来像成功)\n\n' >&2
        printf '    请先合并/对齐（把远端提交变成你的祖先, 快进判据自然成立）:\n' >&2
        printf '        git fetch %s main && git merge %s/main\n' "$remote" "$remote" >&2
        printf '        git push %s main\n\n' "$remote" >&2
        printf '    只是想把本地另一条分支发到 main? 用 refspec 之前也先确认远端提交在里面:\n' >&2
        printf '        git merge %s/main <你的分支>\n\n' "$remote" >&2
        status=1
    done
    return "$status"
}

# ---------- 写 src/VERSION ----------
#
# 内容哈希, 不是提交号: 用提交号的话每次提交 (哪怕只改 README) 都会让面板
# 提示有更新, 而版本号的用处恰恰是回答"我这台机器的脚本是不是最新的"。
# ⚠ 内容哈希在推送**之后**才算最终值, 所以推完这一轮还要再补一个提交 ——
#   这是自指的固有代价, 不影响判断: 比对的是"本机装的"与"GitHub 上的"。
#
# 先算好再决定推不推: 闸门拒绝时不能留下"版本已更新但没推上去"的 VERSION。
update_version() {
    local cur v
    [[ -f src/manifest.txt ]] || return 0
    v=$(while read -r f; do
            case "$f" in ''|'#'*) continue ;; src/VERSION) continue ;; esac
            cat "$f" 2>/dev/null
        done < src/manifest.txt | sha1sum 2>/dev/null | cut -c1-12)
    [[ -n "$v" ]] || return 0
    cur=$(head -1 src/VERSION 2>/dev/null | tr -d '[:space:]')
    if [[ "$cur" != "$v" ]]; then
        printf '%s\n' "$v" > src/VERSION
        git add src/VERSION 2>/dev/null || true
        printf '  已更新 src/VERSION -> %s\n' "$v" >&2
    fi
}

# ------------------------------------------------------------------ 安装 / 校验
# 装的是 tools/git-hooks/pre-push（薄包装: 逻辑仍只在本文件）。这样
# 本文件改动无需重装钩子, 而 check_all 仍能查出"钩子根本没装"。
WRAPPER_SRC="$REPO_ROOT/tools/git-hooks/pre-push"

_hook_dst() {
    local gd
    gd="$(git rev-parse --git-dir 2>/dev/null)" || return 1
    printf '%s/hooks/pre-push\n' "$(cd "$gd" && pwd -P)"
}

install_hook() {
    local dst
    [[ -f "$WRAPPER_SRC" ]] || { printf '❌ 包装脚本缺失: %s\n' "$WRAPPER_SRC" >&2; return 1; }
    [[ -f "$IMPL" ]] || { printf '❌ 实现文件缺失: %s\n' "$IMPL" >&2; return 1; }
    dst="$(_hook_dst)" || { printf '❌ 不在 git 仓库里, 无法安装钩子\n' >&2; return 1; }
    mkdir -p "$(dirname "$dst")" || return 1
    cp "$WRAPPER_SRC" "$dst" && chmod 755 "$dst" || return 1
    printf '✅ 已安装 pre-push 钩子 -> %s\n' "$dst"
    printf '   实现: %s（改它即可, 无需重装）\n' "$IMPL"
}

check_hook() {
    local dst rc=0
    [[ -f "$IMPL" ]] || { printf '❌ 实现文件缺失: %s\n' "$IMPL"; rc=1; }
    [[ -f "$WRAPPER_SRC" ]] || { printf '❌ 钩子源文件缺失: %s\n' "$WRAPPER_SRC"; rc=1; }
    dst="$(_hook_dst)" || { printf '❌ 不在 git 仓库里, 无法校验钩子\n'; return 1; }
    if [[ ! -f "$dst" ]]; then
        printf '❌ pre-push 钩子未安装: %s\n' "$dst"
        printf '   安装: bash tools/prepush_check.sh install\n'
        return 1
    fi
    if [[ ! -x "$dst" ]]; then
        printf '❌ pre-push 钩子不可执行: %s\n' "$dst"
        printf '   修复: chmod 755 %s\n' "$dst"
        return 1
    fi
    # 内容必须一致 —— 只存在但内容过期同样没意义
    if ! cmp -s "$WRAPPER_SRC" "$dst"; then
        printf '❌ pre-push 钩子内容过期: %s\n' "$dst"
        printf '   更新: bash tools/prepush_check.sh install\n'
        return 1
    fi
    return $rc
}

# ------------------------------------------------------------------ 自测
# 临时 git 仓库（本地裸仓当 remote, 不碰网络、不碰真实仓库），跑三条路径：
#   ① 远端不存在 → 放行      ② 快进 → 放行      ③ 回退/强推 → 拒绝且远端未变
# 临时仓库里没有 tools/, 钩子直接装实现本体（与安装后的行为一致）。
selftest() {
    local tmp rc=0 pass=0 fail=0 remote_tip
    tmp="$(mktemp -d)" || return 1
    # 隔离环境: 不读用户的 git 配置, 身份用环境变量给足
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.com
    export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.com
    export GIT_AUTHOR_DATE='2000-01-01T00:00:00 +0000' GIT_COMMITTER_DATE='2000-01-01T00:00:00 +0000'

    _ok()  { pass=$((pass + 1)); printf '  ✔ %s\n' "$1"; }
    _bad() { fail=$((fail + 1)); rc=1; printf '  ✘ %s\n' "$1"; }

    # 所有 git 操作都带 -C（钩子由 git 自己以 worktree 为 cwd 执行, 与真机一致）
    git init -q --bare "$tmp/remote.git" || { rm -rf "$tmp"; return 1; }
    git init -q "$tmp/work" || { rm -rf "$tmp"; return 1; }
    git -C "$tmp/work" symbolic-ref HEAD refs/heads/main
    git -C "$tmp/work" remote add origin "$tmp/remote.git"
    mkdir -p "$tmp/work/.git/hooks"
    # 临时仓库里没有 tools/, 钩子直接装实现本体（= 安装后的行为）
    cp "$IMPL" "$tmp/work/.git/hooks/pre-push" && chmod 755 "$tmp/work/.git/hooks/pre-push" \
        || { printf '❌ 无法安装测试钩子\n'; rm -rf "$tmp"; return 1; }

    # ---- 路径① 远端不存在 → 放行 ----
    printf 'c1\n' > "$tmp/work/a.txt"
    git -C "$tmp/work" add a.txt && git -C "$tmp/work" commit -qm c1 \
        || { _bad "路径① 准备提交失败"; }
    if git -C "$tmp/work" push -q origin main 2>"$tmp/p1.err"; then
        _ok "路径① 远端 main 不存在 → 放行（push 成功）"
    else
        _bad "路径① 远端 main 不存在却被拒绝"; sed 's/^/      /' "$tmp/p1.err"
    fi

    # ---- 路径② 快进 → 放行 ----
    printf 'c2\n' >> "$tmp/work/a.txt"
    git -C "$tmp/work" commit -qam c2 || { _bad "路径② 准备提交失败"; }
    if git -C "$tmp/work" push -q origin main 2>"$tmp/p2.err"; then
        _ok "路径② 快进（远端 tip 是本地祖先）→ 放行（push 成功）"
    else
        _bad "路径② 快进却被拒绝"; sed 's/^/      /' "$tmp/p2.err"
    fi
    remote_tip="$(git -C "$tmp/remote.git" rev-parse refs/heads/main)"
    if [[ "$remote_tip" == "$(git -C "$tmp/work" rev-parse HEAD)" ]]; then
        _ok "路径② 远端 main 已更新到 c2"
    else
        _bad "路径② 远端 main 未更新"
    fi

    # ---- 路径③ 回退/强推 → 拒绝, 且远端一个提交都不许丢 ----
    git -C "$tmp/work" reset -q --hard HEAD~1       # 本地退回 c1（落后远端）
    if git -C "$tmp/work" push -q --force origin main 2>"$tmp/p3.err"; then
        _bad "路径③ 回退推送（强推）竟被放行"
    else
        _ok "路径③ 回退/强推 → 拒绝（push 非零退出）"
    fi
    if grep -q '请先合并/对齐' "$tmp/p3.err"; then
        _ok "路径③ 拒绝时打印了'请先合并/对齐'"
    else
        _bad "路径③ 拒绝信息里没有'请先合并/对齐'"; sed 's/^/      /' "$tmp/p3.err"
    fi
    if [[ "$(git -C "$tmp/remote.git" rev-parse refs/heads/main)" == "$remote_tip" ]]; then
        _ok "路径③ 远端 main 未被改写（${remote_tip:0:12} 仍在）"
    else
        _bad "路径③ 远端 main 被改写了"
    fi

    # ---- 路径④ 删除远端 main → 拒绝（同样不许丢远端提交）----
    if git -C "$tmp/work" push -q --force origin :refs/heads/main 2>"$tmp/p4.err"; then
        _bad "路径④ 删除远端 main 竟被放行"
    else
        _ok "路径④ 删除远端 main → 拒绝（不许丢远端提交）"
    fi

    if (( rc == 0 )); then
        printf '✅ prepush selftest 全过（%d 项）\n' "$pass"
    else
        printf '❌ prepush selftest 失败 %d 项\n' "$fail"
    fi
    rm -rf "$tmp"
    return "$rc"
}

# ------------------------------------------------------------------ 分发
# ★ 模式先记下来再 shift：下面"是否写 VERSION"要靠原始模式判断。
#   踩过: 先 shift 再按 "${1:-}" 判断, 于是 `selftest` 跑完 $1 已空 → 被当成
#   钩子模式 → 在**当前仓库**重算并改写 src/VERSION（自测污染工作树）。
mode="${1:-hook}"
case "$mode" in
    install)  install_hook ;;
    check)    check_hook ;;
    selftest) selftest ;;
    hook)     shift; hook_main "$@" ;;
    -h|--help|help) usage ;;
    *)
        # 默认是钩子模式：git 调用时 $1 = remote 名（或 URL），stdin = ref 行。
        hook_main "$@"
        ;;
esac
rc=$?
# 只有钩子模式成功后写 VERSION（install/check/selftest 不该动版本号）
case "$mode" in
    install|check|selftest|-h|--help|help) exit "$rc" ;;
esac
if [[ "$rc" -eq 0 ]]; then
    update_version
fi
exit "$rc"
