#!/usr/bin/env bash
# tests/test_node_params.sh —— R2-2 离线自检（不需要安装、不碰服务、不需要 mihomo 二进制）
#
# 覆盖两件事，两件都是"错了会静默"的类型：
#
#   A. kctl 的参数层（--params / schema / 端口区间校验）
#      契约: handoff/design-2026-12-12/R2-CONTRACT.md §2.2 §2.3
#      这里跑的是**仓库自己的 kctl.sh**（ROOT 探测到源码树就够了），
#      参数校验发生在调内核之前，所以没有安装也能验。
#      注意: 校验通过的用例会在"未安装服务端组件"处停下（UNSUPPORTED=3）——
#      那正是"参数层放行"的证据；真机建节点在 RN 上另测。
#
#   B. all.sh 的两个注入点（端口区间改写 / decryption/encryption 注入）
#      这两个函数是本轮唯一"写了但可能没落盘"的地方，所以直接单元测:
#      用 awk 把函数原文抠出来 source，喂临时 YAML 片段，断言改写结果。
#      **失败即报错，绝不静默**（例如 port 行是 "a,b" 逗号列表时必须返回非 0）。
#
# 用法: bash tests/test_node_params.sh
# 退出码: 0 = 全过
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
REPO="$PWD"
KCTL="$REPO/kctl.sh"
ALLSH="$REPO/src/conf/all.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      %s\n' "$2"; }

# run_kctl <期望退出码> <描述> <argv...>
# 输出落在 $TMP/out.json，$TMP/err 里
run_kctl() {
    local want="$1" desc="$2"; shift 2
    local rc=0
    bash "$KCTL" "$@" >"$TMP/out.json" 2>"$TMP/err" || rc=$?
    if [[ "$rc" == "$want" ]]; then
        ok "$desc (rc=$rc)"
    else
        bad "$desc" "期望 rc=$want，实际 rc=$rc；stdout=$(head -c 300 "$TMP/out.json")"
    fi
}

# jq_py <python 表达式（d 为解析后的 JSON）> —— 断言用；不通过时打印原文
jq_py() {
    local expr="$1" desc="$2"
    if python3 - "$TMP/out.json" "$expr" <<'PY'
import json, sys
path, expr = sys.argv[1:3]
try:
    d = json.load(open(path, encoding="utf-8"))
except Exception as e:                                      # noqa: BLE001
    print("JSON 解析失败: %s" % e); raise SystemExit(3)
raise SystemExit(0 if eval(expr, {"d": d}) else 1)
PY
    then ok "$desc"; else bad "$desc" "$(head -c 400 "$TMP/out.json")"; fi
}

printf '\n\033[36m── A. kctl 参数层（--params / schema / 端口区间）──\033[0m\n'

# ---- schema --------------------------------------------------------------
run_kctl 0 "schema vless 可用" server node schema --proto vless --json
jq_py 'd["data"]["fields"][0]["name"] == "port" and d["data"]["fields"][0]["type"] == "port" and d["data"]["fields"][0].get("range") is True' \
      "vless: port 字段是 port 类型且带 range:true（PCC 据此放开 a-b）"
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port", "enc"]' \
      "vless: 字段表 = [port, enc]（顺序即渲染顺序）"
jq_py 'd["data"]["fields"][1]["type"] == "bool" and d["data"]["fields"][1]["default"] is False and d["data"]["fields"][1].get("advanced") is True' \
      "vless: enc 是 bool / 默认 false / advanced"
jq_py 'd["data"]["protocols"] == ["vless", "hysteria2", "tuic"]' \
      "schema.protocols 只列已接通的三个"

run_kctl 0 "schema hysteria2 可用" server node schema --proto hysteria2 --json
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port"]' "hysteria2: 只有 port"
run_kctl 0 "schema tuic 可用" server node schema --proto tuic --json
jq_py 'd["data"]["listener_type"] == "tuic" and [f["name"] for f in d["data"]["fields"]] == ["port"]' \
      "tuic: listener 类型映射正确"

# 档位名也能解析（reality 的 listener type 是 vless）
run_kctl 0 "schema reality（档位名）可用" server node schema --proto reality --json
jq_py 'd["data"]["proto"] == "vless" and d["data"]["listener_type"] == "vless" and [f["name"] for f in d["data"]["fields"]] == ["port", "enc"]' \
      "reality → vless 字段表（管理协议叫 reality 但 listener 是 vless）"

# ---- gen / proto_alias：schema 必须自己讲清"协议名 → 实际档位" ----------
# 背景：PCC 照 schema 画表单。用户看到 `vless`，实际建出来是 `vless-ws`（TLS+WS）
# —— 这是个必须提前讲明的差异，不许靠猜。下面的期望值是**测试里的钉死值**
# （测试的职责就是把映射钉住）；实现侧仍只从 _m_node_proto_alias 取一份。
ALLGEN="$(sed -n 's/^ALL_GEN_IDS="\(.*\)"/\1/p' src/conf/all.sh)"
[[ -n "$ALLGEN" ]] && ok "读到 all.sh 的 ALL_GEN_IDS（gen 档位真源）" || bad "读不到 ALL_GEN_IDS"

check_gen() {  # $1=proto $2=期望 gen $3=期望 proto_alias(true/false) $4=描述
    local p="$1" want_gen="$2" want_alias="$3" desc="$4"
    run_kctl 0 "schema $p 可用（gen 断言）" server node schema --proto "$p" --json
    # 注意：这里**不能**写 `if ! python3 ...` —— 那会把断言成败反过来（成功走
    # else 分支）。踩过：6 条 gen 断言明明都对，却全被报成失败。
    if python3 - "$TMP/out.json" "$p" "$want_gen" "$want_alias" "$ALLGEN" <<'PY'
import json, sys
path, proto, want_gen, want_alias, allgen = sys.argv[1:6]
d = json.load(open(path, encoding="utf-8"))
x = d.get("data") or {}
gen, alias = x.get("gen"), x.get("proto_alias")
ok = (gen == want_gen
      and alias is (want_alias == "true")
      and gen in allgen.split()
      and (x.get("meta") or {}).get("gen") == gen
      and (x.get("meta") or {}).get("proto_alias") is alias)
if not ok:
    print("gen=%r alias=%r meta.gen=%r ALL_GEN_IDS命中=%s"
          % (gen, alias, (x.get("meta") or {}).get("gen"), gen in allgen.split()))
raise SystemExit(0 if ok else 1)
PY
    then
        ok "$desc"
    else
        bad "$desc" "$(head -c 300 "$TMP/out.json")"
    fi
}

check_gen vless     vless-ws    true  "vless: gen=vless-ws / proto_alias=true / gen 在 ALL_GEN_IDS 里 / meta 同值"
check_gen hysteria2 hysteria2   true  "hysteria2: gen=hysteria2（协议名与档位名同名）/ proto_alias=true"
check_gen tuic      tuicv5      true  "tuic: gen=tuicv5 / proto_alias=true"
check_gen reality   reality     false "reality（档位名）: gen=reality / proto_alias=false（没有映射）"
check_gen vless-ws  vless-ws    false "vless-ws（档位名）: gen=vless-ws / proto_alias=false"
check_gen tuicv5    tuicv5      false "tuicv5（档位名）: gen=tuicv5 / proto_alias=false"

# gen 与 create 用的是**同一个映射函数**（不是两处各写一份）
if grep -q '_m_node_proto_alias "\$proto"' <<<"$(sed -n '/^cmd_server_node_create()/,/^}/p' "$KCTL")"; then
    ok "create 里确实调 _m_node_proto_alias（与 schema 同源）"
else
    bad "create 里没调 _m_node_proto_alias（映射可能被抄成了两份）"
fi

run_kctl 3 "schema anytls → UNSUPPORTED(3)" server node schema --proto anytls --json
jq_py 'd["code"] == "UNSUPPORTED" and d["data"]["protocols"] == ["vless", "hysteria2", "tuic"]' \
      "未接通协议: UNSUPPORTED + 只列已接通的清单"

run_kctl 2 "schema 缺 --proto → INVALID_ARGUMENT(2)" server node schema --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "proto"' \
      "缺 --proto: data.field=proto"

# ---- --params: 未知键 / 类型 / 适用范围 --------------------------------
run_kctl 2 "未知键 foo → INVALID_ARGUMENT(2)" server node create --proto hysteria2 --params '{"foo":1}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "foo"' \
      "未知键: data.field 指向具体那个键"

run_kctl 2 "enc 只适用于 vless" server node create --proto hysteria2 --params '{"enc":true}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "enc"' \
      "hy2 + enc: data.field=enc"

run_kctl 2 "enc 类型错（字符串 yes）" server node create --proto vless-ws --params '{"enc":"yes"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "enc"' \
      "enc=\"yes\" 被拒"

run_kctl 2 "params 不是合法 JSON" server node create --proto hysteria2 --params '{bad' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "坏 JSON 被拒"

run_kctl 2 "params 不是对象（数组）" server node create --proto hysteria2 --params '[1,2]' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "数组 params 被拒"

run_kctl 2 "port 是 bool" server node create --proto hysteria2 --params '{"port":true}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "port"' "port=true 被拒"

# ---- 端口 / 区间校验收口 ------------------------------------------------
run_kctl 2 "区间倒置 20510-20500" server node create --proto hysteria2 --params '{"port":"20510-20500"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "port"' "区间倒置 → 参数错"
run_kctl 2 "区间跨度 > 200" server node create --proto hysteria2 --params '{"port":"20500-20750"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and "200" in d["message"]' "跨度超限 → 参数错（文案带上限）"
run_kctl 2 "区间左端 < 1024" server node create --proto hysteria2 --params '{"port":"80-90"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "特权端口段被拒"
run_kctl 2 "端口 > 65535" server node create --proto hysteria2 --params '{"port":"70000"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "超范围端口被拒"
run_kctl 2 "端口不是数字" server node create --proto hysteria2 --params '{"port":"abc"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "非数字端口被拒"
run_kctl 2 "跨度 201 被拒" server node create --proto hysteria2 --params '{"port":"20500-20701"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "跨度 201 被拒"

# 边界内、类型正确的用例：参数层放行 → 停在"未安装服务端组件"(3)。
# （源码树里没有 conf/config.d，这条断言同时证明"没有越权去动内核"）
run_kctl 3 "合法单端口 → 参数层放行（无安装时停在 UNSUPPORTED）" \
    server node create --proto hysteria2 --params '{"port":20500}' --json
jq_py 'd["code"] == "UNSUPPORTED" and "config.d" in d["message"]' \
      "合法参数没有在参数层被误拒"
run_kctl 3 "合法区间（跨度正好 200）→ 参数层放行" \
    server node create --proto hysteria2 --params '{"port":"20500-20700"}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "跨度 200 的边界合法"
run_kctl 3 "vless + enc + 区间 → 参数层放行" \
    server node create --proto vless --params '{"enc":true,"port":"20500-20502"}' --json
jq_py 'd["code"] == "UNSUPPORTED" and "config.d" in d["message"]' \
      "vless/enc/区间组合在参数层全部放行"

# ---- 未知 flag 的文案要跟着更新 -----------------------------------------
run_kctl 2 "create 的未知参数文案列全 5 个 flag" server node create --proto hysteria2 --bogus 1 --json
jq_py '"--params" in d["message"]' "未知参数文案里带 --params"

printf '\n\033[36m── B. all.sh 注入点单元测（端口区间 / decryption-encryption）──\033[0m\n'

# 把两个函数原文抠出来 source —— 测的就是仓库里这段代码，不是复制品。
LIB="$TMP/inject.sh"
{
    echo 'set -uo pipefail'
    awk '/^m_apply_listen_range\(\) \{/,/^\}$/' "$ALLSH"
    awk '/^m_apply_vless_enc\(\) \{/,/^\}$/' "$ALLSH"
} > "$LIB"
if grep -q 'm_apply_listen_range' "$LIB" && grep -q 'm_apply_vless_enc' "$LIB"; then
    ok "两个注入函数都从 all.sh 里抠出来了"
else
    bad "抠函数失败（all.sh 里的函数签名变了？）"
fi

frag="$TMP/server.yaml"
cat > "$frag" <<'EOF'
listeners:
  - name: t1
    type: hysteria2
    listen: "0.0.0.0"
    port: 20500
EOF
if ALL_LISTEN_PORT=20500-20502 bash -c 'source "$1"; m_apply_listen_range "$2" 20500' _ "$LIB" "$frag"; then
    ok "区间改写返回 0"
else
    bad "区间改写返回非 0"
fi
if grep -qx '    port: "20500-20502"' "$frag"; then
    ok '片段里变成字符串区间 port: "20500-20502"'
else
    bad '片段里的 port 行不对' "$(grep -n port "$frag")"
fi

# 起点与本次分配端口不一致 → 必须失败（all.sh 会静默换端口，这种"差一格"最危险）
cat > "$frag" <<'EOF'
listeners:
  - name: t2
    type: hysteria2
    port: 20501
EOF
if ALL_LISTEN_PORT=20500-20502 bash -c 'source "$1"; m_apply_listen_range "$2" 20501' _ "$LIB" "$frag" 2>/dev/null; then
    bad "起点不一致时居然返回 0（应该失败）"
else
    ok "区间起点与分配端口不一致 → 失败（不写错区间）"
fi

# xhttp-split 那种 "a,b" 逗号列表放不下区间 → 必须失败，不能假装改上
cat > "$frag" <<'EOF'
listeners:
  - name: t3
    type: vless
    port: "20500,20501"
EOF
if ALL_LISTEN_PORT=20500-20502 bash -c 'source "$1"; m_apply_listen_range "$2" 20500' _ "$LIB" "$frag" 2>/dev/null; then
    bad "逗号列表片段居然返回 0（应该失败）"
else
    ok '逗号列表片段（xhttp-split 形态）→ 失败而不是假成功'
fi

# decryption 注入（服务端片段）
cat > "$frag" <<'EOF'
listeners:
  - name: t4
    type: vless
    port: 20503
EOF
if bash -c 'source "$1"; m_apply_vless_enc "$2" decryption "mlkem768x25519plus.native.600s.ABC"' _ "$LIB" "$frag"; then
    ok "decryption 注入返回 0"
else
    bad "decryption 注入返回非 0"
fi
if grep -q '^    decryption: "mlkem768x25519plus.native.600s.ABC"$' "$frag"; then
    ok "服务端片段里出现 decryption（缩进跟随 type 行）"
else
    bad "服务端片段里没有 decryption" "$(cat "$frag")"
fi
# 不用 `... | grep -q`：pipefail 下 grep -q 早退会让上游吃 SIGPIPE，判断反。
if grep -A1 'type: vless' "$frag" > "$TMP/ctx" && grep -q decryption "$TMP/ctx"; then
    ok "decryption 紧跟在 type: vless 之后（YAML 结构正确）"
else
    bad "decryption 位置不对"
fi

# encryption 注入（客户端产物）
cat > "$frag" <<'EOF'
proxies:
  - name: t5
    type: vless
    server: 198.51.100.10
    port: 20503
EOF
if bash -c 'source "$1"; m_apply_vless_enc "$2" encryption "mlkem768x25519plus.native.0rtt.XYZ"' _ "$LIB" "$frag"; then
    ok "encryption 注入返回 0"
else
    bad "encryption 注入返回非 0"
fi
if grep -q '^    encryption: "mlkem768x25519plus.native.0rtt.XYZ"$' "$frag"; then
    ok "客户端产物里出现 encryption"
else
    bad "客户端产物里没有 encryption" "$(cat "$frag")"
fi

# 文件里没有 vless 条目 → 必须失败（否则等于静默不加密）
cat > "$frag" <<'EOF'
listeners:
  - name: t6
    type: hysteria2
    port: 20503
EOF
if bash -c 'source "$1"; m_apply_vless_enc "$2" decryption "mlkem768x25519plus.native.600s.ABC"' _ "$LIB" "$frag" 2>/dev/null; then
    bad "hy2 片段写 decryption 居然返回 0（应该失败）"
else
    ok "片段里没有 vless 条目 → decryption 注入失败（不静默）"
fi

# 值里的双引号必须被转义（json.dumps 生成 YAML 双引号标量）
cat > "$frag" <<'EOF'
proxies:
  - name: t7
    type: vless
EOF
bash -c 'source "$1"; m_apply_vless_enc "$2" encryption "a\"b"' _ "$LIB" "$frag" >/dev/null 2>&1
if python3 - "$frag" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
sys.exit(0 if d["proxies"][0].get("encryption") == 'a"b' else 1)
PY
then
    ok "含双引号的值仍是合法 YAML（转义正确）"
else
    bad "值转义后 YAML 不合法"
fi

printf '\n'
if (( fail == 0 )); then
    printf '\033[32m全部通过: %d/%d\033[0m\n\n' "$pass" "$pass"
    exit 0
fi
printf '\033[31m%d/%d 通过, %d 项失败\033[0m\n\n' "$((pass - fail))" "$pass" "$fail"
exit 1
