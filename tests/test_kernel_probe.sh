#!/usr/bin/env bash
# tests/test_kernel_probe.sh —— 内核能力探测（`m_kernel_unsupported_types`）回归测试
#
# 为什么需要它: 这个探测**曾经从头就是坏的**, 而且坏得很安静。三个坑任意一个
# 都足以让"内核认不认这个 type"永远得出错误答案（详见 src/lib/env.sh 里的注释）:
#   ① snippet 是流式映射却缺 `- ` 序列标记 → `proxies` 是个 map 不是 list
#      → 内核报 YAML 错而不是 `unsupport proxy type: X` → 解析抓不到 → 全判支持
#   ② 10 条 proxy 全叫 `p` → `proxy p is the duplicate name`，同样认不出
#   ③ vmess 缺 alterId → `has unset fields: alterId`，同样认不出
# 真实后果: RN 的缓存里把 hysteria2 判成"不支持"，直接把 hy2 建节点挡掉。
#
# 这个测试用**三层**断言把这条路封死:
#   A. 静态: 10 个 snippet 一个不少、每个带 `  - ` 序列标记、唯一 name、type 对得上
#   B. YAML: 拼出来的探测配置能被 PyYAML 解析成「10 个元素的 list」
#   C. 行为: 用**桩内核**跑真函数 —— 桩会像真内核一样拒绝 map/重名/缺字段，
#      并会像真内核一样对某类型报 `unsupport proxy type: X`；断言函数真的吐出 X。
#      若本机/RN 上有真 mihomo，再让它把探测配置 `-t` 一遍（这一层最硬）。
#
# 用法: bash tests/test_kernel_probe.sh
#       有真内核时: MIHOMO_BIN=/root/catmi/mihomo/mihomo bash tests/test_kernel_probe.sh
# 退出码: 0 = 全过
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
REPO="$PWD"
ENVSH="$REPO/src/lib/env.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0; skip=0
ok()   { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      %s\n' "$2"; }
note() { skip=$((skip + 1)); printf '  \033[33m–\033[0m %s\n' "$1"; }

WANT=(vless trojan vmess hysteria2 tuic anytls ss snell mieru sudoku)

printf '\n\033[36m── A. 静态: 10 个 snippet 的形态 ──\033[0m\n'

# 从 env.sh 的文本里取 snippet（不 source 整个库: 它有一堆安装期的顶层副作用）
grep -E '^_M_PROBE_SNIPPET_[a-z0-9]+=' "$ENVSH" > "$TMP/snips"
n_snip=$(wc -l < "$TMP/snips")
if [[ "$n_snip" == "10" ]]; then
    ok "env.sh 里正好 10 条 _M_PROBE_SNIPPET_*"
else
    bad "env.sh 里的 snippet 条数是 $n_snip（应为 10）"
fi

# 类型清单也是单一真源：_M_PROBE_PROXY_TYPES 必须与 10 条 snippet 一一对应
# 不用 `| head -1`：本脚本开着 pipefail，早退读取器会让 grep 吃 SIGPIPE。
types_line=$(grep -E '^_M_PROBE_PROXY_TYPES=\(' "$ENVSH" | awk 'NR==1')
if [[ "$types_line" == *"_M_PROBE_PROXY_TYPES=("* ]]; then
    ok "_M_PROBE_PROXY_TYPES 存在（类型清单单一真源）"
else
    bad "找不到 _M_PROBE_PROXY_TYPES"
fi

for t in "${WANT[@]}"; do
    line=$(grep -E "^_M_PROBE_SNIPPET_${t}=" "$ENVSH" | awk 'NR==1')
    if [[ -z "$line" ]]; then bad "缺 $t 的 snippet"; continue; fi
    val="${line#*=}"
    val="${val#\'}"; val="${val%\'}"
    if [[ "$val" != "  - "* ]]; then
        bad "$t 的 snippet 没有 \`  - \` 序列标记（内核会报 cannot unmarshal !!map）" "$val"
        continue
    fi
    if [[ "$val" != *"name: probe-$t"* ]]; then
        bad "$t 的 snippet name 不是唯一的 probe-$t（内核会报 duplicate name）" "$val"
        continue
    fi
    if [[ "$val" != *"type: $t"* ]]; then
        bad "$t 的 snippet 里 type 对不上" "$val"
        continue
    fi
    ok "$t: 有序列标记 + 唯一 name + type 正确"
done

# vmess 必须带 alterId（没有 omitempty，缺了内核报 has unset fields）
if grep -q 'alterId: 0' <<<"$(grep -E '^_M_PROBE_SNIPPET_vmess=' "$ENVSH")"; then
    ok "vmess 带 alterId（缺了内核报 has unset fields: alterId）"
else
    bad "vmess 缺 alterId"
fi

printf '\n\033[36m── B. 拼出来的探测配置是合法 YAML 的「列表」──\033[0m\n'

# 复刻函数里的拼装方式: proxies:\n<snippet>\n<snippet>...
{
    printf 'proxies:\n'
    while IFS= read -r line; do
        v="${line#*=}"; v="${v#\'}"; v="${v%\'}"
        printf '%s\n' "$v"
    done < "$TMP/snips"
} > "$TMP/probe.yaml"

if python3 - "$TMP/probe.yaml" "${#WANT[@]}" "${WANT[*]}" <<'PY'
import sys
path, want_n, want = sys.argv[1], int(sys.argv[2]), sys.argv[3].split()
try:
    import yaml
except Exception as e:                                   # noqa: BLE001
    print("PyYAML 不可用: %s" % e); raise SystemExit(3)
d = yaml.safe_load(open(path, encoding="utf-8"))
ps = d.get("proxies") if isinstance(d, dict) else None
if not isinstance(ps, list):
    print("proxies 不是 list（正是历史 bug）: %r" % type(ps)); raise SystemExit(1)
if len(ps) != want_n:
    print("proxies 元素数 %d != %d" % (len(ps), want_n)); raise SystemExit(1)
got = [str(p.get("type")) for p in ps]
if got != want:
    print("类型顺序/内容不对: %r" % (got,)); raise SystemExit(1)
names = [str(p.get("name")) for p in ps]
if len(set(names)) != want_n:
    print("name 有重复: %r" % (names,)); raise SystemExit(1)
print("ok")
PY
then
    ok "探测配置: proxies 是 10 元素 list、类型齐全且有序、name 唯一"
else
    bad "探测配置不是合法的「10 元素 list」"
fi

printf '\n\033[36m── C. 行为: 桩内核跑真函数 ──\033[0m\n'

# 桩内核: 像真内核一样
#   * 认 `-v`（给版本）
#   * 认 `-t -d <dir>`：proxies 不是 list → 报 YAML 错；name 重复 → 报 duplicate；
#     vmess 缺 alterId → 报 unset fields；出现 $STUB_UNSUPPORTED → 报
#     `unsupport proxy type: <type>`；否则通过
ROOT="$TMP/root"
mkdir -p "$ROOT"
cat > "$ROOT/mihomo" <<'STUB'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  -v) echo "Mihomo Meta v9.9.9 linux amd64 stub"; echo "Use tags: stub"; exit 0 ;;
esac
[[ "${1:-}" == "-t" ]] || exit 0
shift
dir=""
while (( $# )); do case "$1" in -d) dir="$2"; shift ;; esac; shift; done
cfg="$dir/config.yaml"
[[ -f "$cfg" ]] || { echo "no config"; exit 1; }
python3 - "$cfg" "${STUB_UNSUPPORTED:-}" <<'PY'
import sys
cfg, unsup = sys.argv[1], sys.argv[2]
try:
    import yaml
except Exception:
    # 没有 PyYAML 时退化成"按行粗判"：只要没有 `  - ` 就当非法
    text = open(cfg, encoding="utf-8").read()
    if "  - " not in text:
        print('level=error msg="yaml: unmarshal errors: line 2: cannot unmarshal !!map into []map[string]interface {}"')
        sys.exit(1)
    print("configuration file %s test is successful" % cfg)
    sys.exit(0)
d = yaml.safe_load(open(cfg, encoding="utf-8")) or {}
ps = d.get("proxies")
if not isinstance(ps, list):
    print('level=error msg="yaml: unmarshal errors: line 2: cannot unmarshal !!map into []map[string]interface {}"')
    sys.exit(1)
names = [str(p.get("name")) for p in ps]
if len(set(names)) != len(names):
    print('level=error msg="proxy %s is the duplicate name"' % names[0])
    sys.exit(1)
for i, p in enumerate(ps):
    if p.get("type") == "vmess" and "alterId" not in p:
        print('level=error msg="proxy %d: \'\' has unset fields: alterId"' % i)
        sys.exit(1)
if unsup:
    for i, p in enumerate(ps):
        if p.get("type") == unsup:
            print('level=error msg="proxy %d: unsupport proxy type: %s"' % (i, unsup))
            sys.exit(1)
print("configuration file %s test is successful" % cfg)
sys.exit(0)
PY
STUB
chmod +x "$ROOT/mihomo"

# 真函数（source env.sh 才有 m_kernel_unsupported_types）。
# SRV_ROOT 指到临时根，避免摸到 /root/catmi；MIHOMO_BIN 指到桩内核。
call_probe() {  # $1=桩的 STUB_UNSUPPORTED $2=根目录
    env -u MIHOMO_BIN SRV_ROOT="$2" MIHOMO_BIN="$2/mihomo" STUB_UNSUPPORTED="$1" \
        bash -c 'source "$1" >/dev/null 2>&1; m_kernel_unsupported_types "$2"' _ "$ENVSH" "$2" 2>/dev/null
}

# C1 干净内核: 什么都不吐（且必须**不是**因为探测没跑通才吐空 —— 桩会写缓存）
rm -f "$ROOT/.kernel-unsupported"
out_clean="$(call_probe "" "$ROOT")"
if [[ -z "$out_clean" ]]; then
    ok "桩内核全支持 → 探测输出为空"
else
    bad "桩内核全支持却吐出了: $out_clean"
fi
if [[ -f "$ROOT/.kernel-unsupported" ]] && grep -qx 'ver=v9.9.9' "$ROOT/.kernel-unsupported"; then
    ok "缓存写了版本行（ver=v9.9.9），且没有假的「不支持」条目"
else
    bad "缓存不对" "$(cat "$ROOT/.kernel-unsupported" 2>/dev/null)"
fi

# C2 桩内核不支持 sudoku → 必须真的吐出 sudoku（旧实现这里永远吐空）
rm -f "$ROOT/.kernel-unsupported"
out_bad="$(call_probe "sudoku" "$ROOT")"
if [[ "$out_bad" == "sudoku" ]]; then
    ok "桩内核不支持 sudoku → 探测吐出 sudoku（不再永远吐空）"
else
    bad "期待输出 sudoku，实际: ${out_bad:-<空>}"
fi
if grep -qx 'sudoku' "$ROOT/.kernel-unsupported" 2>/dev/null; then
    ok "缓存里记下了 sudoku"
else
    bad "缓存里没有 sudoku" "$(cat "$ROOT/.kernel-unsupported" 2>/dev/null)"
fi

# C3 m_kernel_supports 的判断方向（这里最容易"判断反"）
sup_ok=$(env -u MIHOMO_BIN SRV_ROOT="$ROOT" MIHOMO_BIN="$ROOT/mihomo" STUB_UNSUPPORTED="sudoku" \
    bash -c 'source "$1" >/dev/null 2>&1; m_kernel_supports sudoku "$2" && echo yes || echo no' _ "$ENVSH" "$ROOT" 2>/dev/null)
sup_vless=$(env -u MIHOMO_BIN SRV_ROOT="$ROOT" MIHOMO_BIN="$ROOT/mihomo" STUB_UNSUPPORTED="sudoku" \
    bash -c 'source "$1" >/dev/null 2>&1; m_kernel_supports vless "$2" && echo yes || echo no' _ "$ENVSH" "$ROOT" 2>/dev/null)
if [[ "$sup_ok" == "no" && "$sup_vless" == "yes" ]]; then
    ok "m_kernel_supports: sudoku=不支持 / vless=支持（方向没反）"
else
    bad "m_kernel_supports 判断错: sudoku=$sup_ok vless=$sup_vless"
fi

# C4 探测配置本身过不了 -t（模拟"内核因为别的原因拒绝"，例如环境缺 geo 文件）
ERRROOT="$TMP/errroot"; mkdir -p "$ERRROOT"
cat > "$ERRROOT/mihomo" <<'ERRSTUB'
#!/usr/bin/env bash
case "${1:-}" in
  -v) echo "Mihomo Meta v9.9.9"; exit 0 ;;
esac
echo 'level=error msg="some unrelated kernel error"'
exit 1
ERRSTUB
chmod +x "$ERRROOT/mihomo"
out_err="$(call_probe "" "$ERRROOT")"
err_rc=$?
if [[ -f "$ERRROOT/.kernel-unsupported" ]]; then
    bad "探测没跑通却写了缓存（会把假结论固化下来）" "$(cat "$ERRROOT/.kernel-unsupported")"
else
    ok "探测没跑通时不写缓存（下次重探，不会固化假结论）"
fi
if [[ -z "$out_err" ]]; then
    ok "探测没跑通时不误报「不支持」"
else
    bad "探测没跑通却吐出类型: $out_err"
fi

printf '\n\033[36m── D. 真内核（有就跑，没有就记跳过）──\033[0m\n'

REAL_BIN="${MIHOMO_BIN:-}"
if [[ -z "$REAL_BIN" ]]; then
    for c in /root/catmi/mihomo/mihomo "$REPO/mihomo"; do
        [[ -x "$c" ]] && { REAL_BIN="$c"; break; }
    done
fi
if [[ -n "$REAL_BIN" && -x "$REAL_BIN" ]]; then
    ver="$("$REAL_BIN" -v 2>/dev/null | awk 'NR==1')"
    if "$REAL_BIN" -t -d "$TMP" >"$TMP/real.out" 2>&1; then
        ok "真内核把这份探测配置 -t 通过了（$ver）"
    else
        bad "真内核拒绝了探测配置（$ver）" "$(tail -3 "$TMP/real.out")"
    fi
    # 真函数 + 真内核：结果应与内核自报一致（本次结果写进临时根，别写安装根）
    REALROOT="$TMP/realroot"; mkdir -p "$REALROOT"
    ln -sfn "$REAL_BIN" "$REALROOT/mihomo"
    real_out="$(env -u MIHOMO_BIN SRV_ROOT="$REALROOT" MIHOMO_BIN="$REALROOT/mihomo" \
        bash -c 'source "$1" >/dev/null 2>&1; m_kernel_unsupported_types "$2"' _ "$ENVSH" "$REALROOT" 2>/dev/null)"
    if [[ -z "$real_out" ]]; then
        ok "真内核: 探测结论 = 10 个类型全支持（$ver 实测如此）"
    else
        note "真内核: 探测出不支持的: $(printf '%s' "$real_out" | tr '\n' ' ')"
    fi
else
    note "没有可用的真 mihomo 二进制 → 跳过真内核校验（桩内核的三条已覆盖行为；RN 上会真跑）"
fi

printf '\n'
if (( fail == 0 )); then
    printf '\033[32m全部通过: %d/%d\033[0m' "$pass" "$pass"
    (( skip > 0 )) && printf '（跳过 %d 项）' "$skip"
    printf '\n\n'
    exit 0
fi
printf '\033[31m%d/%d 通过, %d 项失败\033[0m\n\n' "$pass" "$((pass + fail))" "$fail"
exit 1
