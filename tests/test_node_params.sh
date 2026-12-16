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
# R5-M: vless 档位 = vless-ws（TLS+WS）：字段表 = port/enc/fp/self_sign。
# dest 不在里面 —— vless-ws 没有 reality 段（谁把 dest 塞进来，下一段 C 的
# 生成器交叉核对会当场抓出来）。
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port", "enc", "fp", "self_sign", "tag", "listen_addr", "domain", "preset"]' \
      "vless: 字段表 = [port, enc, fp, self_sign, tag, listen_addr, domain, preset]（顺序即渲染顺序）"
jq_py 'd["data"]["field_keys"] == ["port", "enc", "fp", "self_sign", "tag", "listen_addr", "domain", "preset"] and d["data"]["meta"]["field_keys"] == d["data"]["field_keys"]' \
      "vless: field_keys 与 fields 同序，且 meta 里有同一份（PCC 只透传 meta）"
jq_py 'd["data"]["fields"][1]["type"] == "bool" and d["data"]["fields"][1]["default"] is False and d["data"]["fields"][1].get("advanced") is True' \
      "vless: enc 是 bool / 默认 false / advanced"
jq_py 'd["data"]["protocols"] == ["vless", "reality", "trojan", "hysteria2", "tuic", "anytls", "vmess", "shadowsocks", "snell", "mieru", "sudoku"]' \
      "schema.protocols 列全终端 9 单协议 + vmess/shadowsocks（11 个）"

run_kctl 0 "schema hysteria2 可用" server node schema --proto hysteria2 --json
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port", "self_sign", "up", "down", "domain", "obfs", "obfs_password", "ports", "hop_interval", "masquerade", "fingerprint", "tag", "listen_addr", "preset"]' \
      "hysteria2: port/self_sign + 带宽/域名/obfs/跳跃/伪装/证书 pin + preset"
run_kctl 0 "schema tuic 可用" server node schema --proto tuic --json
jq_py 'd["data"]["listener_type"] == "tuic" and [f["name"] for f in d["data"]["fields"]] == ["port", "self_sign", "tag", "listen_addr", "preset"]' \
      "tuic: listener 类型映射正确（port + self_sign + preset）"

# 档位名也能解析（reality 的 listener type 是 vless）
run_kctl 0 "schema reality（档位名）可用" server node schema --proto reality --json
jq_py 'd["data"]["proto"] == "reality" and d["data"]["listener_type"] == "vless" and d["data"]["field_keys"] == ["port", "enc", "dest", "fp", "tag", "listen_addr", "preset"]' \
      "reality: listener 是 vless，字段表 = [port, enc, dest, fp, preset]（有 dest、无 self_sign）"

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
check_gen reality   reality     true  "reality: gen=reality / proto_alias=true（R5-M 起它也是协议名）"
check_gen vless-ws  vless-ws    false "vless-ws（档位名）: gen=vless-ws / proto_alias=false"
check_gen tuicv5    tuicv5      false "tuicv5（档位名）: gen=tuicv5 / proto_alias=false"

# gen 与 create 用的是**同一个映射函数**（不是两处各写一份）
if grep -q '_m_node_proto_alias "\$proto"' <<<"$(sed -n '/^cmd_server_node_create()/,/^}/p' "$KCTL")"; then
    ok "create 里确实调 _m_node_proto_alias（与 schema 同源）"
else
    bad "create 里没调 _m_node_proto_alias（映射可能被抄成了两份）"
fi

run_kctl 3 "schema shadowtls → UNSUPPORTED(3)" server node schema --proto shadowtls --json
run_kctl 3 "schema naive → UNSUPPORTED(3)" server node schema --proto naive --json
jq_py 'd["code"] == "UNSUPPORTED" and d["data"]["protocols"] == ["vless", "reality", "trojan", "hysteria2", "tuic", "anytls", "vmess", "shadowsocks", "snell", "mieru", "sudoku"]' \
      "未接通协议: UNSUPPORTED + 只列已接通的清单"

# ---- 终端 9 单协议 + 2 批量协议全部接通（schema）----------------------
for _np in anytls trojan vmess shadowsocks snell mieru sudoku; do
    run_kctl 0 "schema $_np 可用（终端协议）" server node schema --proto "$_np" --json
    jq_py 'd["data"]["fields"] and d["data"]["field_keys"] == [f["name"] for f in d["data"]["fields"]] and len(d["data"]["presets"]) >= 1' \
          "$_np: fields/field_keys/presets 自洽"
done

run_kctl 0 "schema anytls（字段断言）" server node schema --proto anytls --json
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port", "fp", "self_sign", "tag", "listen_addr", "preset"]' \
      "anytls: port/fp/self_sign/preset"
run_kctl 0 "schema trojan（字段断言）" server node schema --proto trojan --json
jq_py '[f["name"] for f in d["data"]["fields"]] == ["port", "dest", "fp", "tag", "listen_addr", "self_sign", "domain", "preset"]' \
      "trojan: 字段并集含 reality(dest) / tls(self_sign) / CDN(domain)"
jq_py 'any(p["id"] == "trojan-tls" for p in d["data"]["presets"]) and any(p["id"] == "cdn-t-ws" for p in d["data"]["presets"])' \
      "trojan: presets 覆盖 TLS 与 CDN 档位"

# presets：点一下 = 把 preset 字段换成该 gen；自带 params/字段表/开关
run_kctl 0 "schema vless（presets 断言）" server node schema --proto vless --json
jq_py 'next(f for f in d["data"]["fields"] if f["name"] == "preset")["default"] == "vless-ws"' \
      "vless: preset 默认 = vless-ws"
jq_py 'any(p["id"] == "xhttp-cdn" and p["params"].get("preset") == "xhttp-cdn" and p["params"].get("transport") == "xhttp" and p["params"].get("security") == "tls" for p in d["data"]["presets"])' \
      "vless: xhttp-cdn 预置带 params.preset + 传输/安全提示"
jq_py 'next(f for f in d["data"]["fields"] if f["name"] == "self_sign").get("show_if", {}).get("preset") == ["vless-ws", "xhttp-tls", "xhttp-split"]' \
      "vless: self_sign 只在 tls=1 的预置下显示（CDN 预置隐藏）"
jq_py 'any(p["id"] == "cdn-v-grpc" and p["requires_env"] == "ALL_CDN_GRPC=1" for p in d["data"]["presets"])' \
      "vless: cdn-v-grpc 预置如实标 requires_env"

# hysteria2 带宽默认值现读（不手抄），且状态文件优先
if [[ -f .hy2-bandwidth ]]; then read -r HYUP HYDOWN < .hy2-bandwidth; else
    HYUP="$(sed -n 's/^M_HY2_UP_DEFAULT=\([0-9][0-9]*\).*/\1/p' src/lib/env.sh | awk 'NR==1')"
    HYDOWN="$(sed -n 's/^M_HY2_DOWN_DEFAULT=\([0-9][0-9]*\).*/\1/p' src/lib/env.sh | awk 'NR==1')"
fi
[[ -n "$HYUP" && -n "$HYDOWN" ]] && ok "读到 hy2 带宽默认值（$HYUP/$HYDOWN）" || bad "读不到 hy2 带宽默认值"
run_kctl 0 "schema hysteria2（带宽默认断言）" server node schema --proto hysteria2 --json
jq_py "next(f for f in d['data']['fields'] if f['name'] == 'up')['default'] == $HYUP" \
      "hy2: up.default == src/lib/env.sh（或状态文件）的当前值"
jq_py "next(f for f in d['data']['fields'] if f['name'] == 'down')['default'] == $HYDOWN" \
      "hy2: down.default == src/lib/env.sh（或状态文件）的当前值"
HYMASQ="$(awk '/^g_hysteria2\(\) \{/,/^\}/' src/conf/all.sh | sed -n 's/^[[:space:]]*masquerade:[[:space:]]*//p' | awk 'NR==1')"
[[ -n "$HYMASQ" ]] && ok "读到 all.sh 的 hy2 masquerade 默认值" || bad "读不到 hy2 masquerade 默认值"
jq_py "next(f for f in d['data']['fields'] if f['name'] == 'masquerade')['default'] == '$HYMASQ'" \
      "hy2: masquerade.default == all.sh g_hysteria2（现读）"
jq_py 'next(f for f in d["data"]["fields"] if f["name"] == "obfs")["values"] == ["salamander", "gecko"]' \
      "hy2: obfs 是枚举 salamander/gecko"
jq_py 'next(f for f in d["data"]["fields"] if f["name"] == "obfs_password").get("required_if") == {"obfs": ["salamander", "gecko"]}' \
      "hy2: obfs_password 在 obfs 开时必须给（required_if）"

# ---- preset / 新字段的 create 参数面 ------------------------------------
run_kctl 3 "preset=xhttp-cdn（vless）→ 参数层放行" \
    server node create --proto vless --params '{"preset":"xhttp-cdn"}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "preset 选档后停在未安装（参数层放行）"
run_kctl 2 "preset 跨协议 → 拒" server node create --proto vless --params '{"preset":"hysteria2"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "preset"' \
      "preset: 不许借 preset 跨协议"
run_kctl 2 "preset 不存在 → 拒" server node create --proto vless --params '{"preset":"nope"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "preset"' "preset: 未知档位被拒"

run_kctl 3 "hy2 全套字段 → 参数层放行" server node create --proto hysteria2 \
    --params '{"obfs":"salamander","obfs_password":"pw","up":70,"down":180,"ports":"30000-31000","hop_interval":"15-30","domain":"example.com","masquerade":"https://example.org"}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "hy2: obfs/带宽/跳跃/域名/伪装全部通过校验"
run_kctl 2 "hy2 obfs 缺密码 → 拒" server node create --proto hysteria2 --params '{"obfs":"salamander"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "obfs_password"' \
      "hy2: 有 obfs 无 obfs_password 被拒（内核会硬报）"
run_kctl 2 "hy2 只有密码没 obfs → 拒" server node create --proto hysteria2 --params '{"obfs_password":"pw"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT"' "hy2: 只有密码会被内核静默忽略 → 直接拒"
run_kctl 2 "hy2 hop 缺 ports → 拒" server node create --proto hysteria2 --params '{"hop_interval":"15-30"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "ports"' \
      "hy2: hop_interval 需要 ports"
run_kctl 2 "hy2 obfs 非法值 → 拒" server node create --proto hysteria2 --params '{"obfs":"none","obfs_password":"pw"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "obfs"' "hy2: 未知 obfs type 被拒"
run_kctl 2 "hy2 ports 段非法 → 拒" server node create --proto hysteria2 --params '{"ports":"80-90"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "ports"' "hy2: 特权端口段被拒"
run_kctl 2 "hy2 hop 逗号区间 → 拒" server node create --proto hysteria2 --params '{"ports":"30000-31000","hop_interval":"15,30"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "hop_interval"' \
      "hy2: hop-interval 只认单区间（写 15,30 内核报 invalid range）"
run_kctl 2 "hy2 fingerprint 非 hex → 拒" server node create --proto hysteria2 --params '{"fingerprint":"zzzz"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "fingerprint"' \
      "hy2: fingerprint 必须是 64 位 hex"
run_kctl 3 "hy2 fingerprint（合法 64 hex）→ 参数层放行" server node create --proto hysteria2 \
    --params '{"fingerprint":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "hy2: 合法 cert pin 被放行"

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
    awk '/^m_apply_hy2_overrides\(\) \{/,/^\}$/' "$ALLSH"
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

# ---- hysteria2 带宽：状态文件优先；ALL_HY2_UP/DOWN 只影响本次（终端不受影响）----
HYROOT="$TMP/hyroot"; mkdir -p "$HYROOT"; printf '55 155\n' > "$HYROOT/.hy2-bandwidth"
HYOUT="$(SRV_ROOT="$HYROOT" bash -c 'source "$1"; m_hy2_bw_get' _ "$REPO/src/lib/env.sh")"
[[ "$HYOUT" == "55 155" ]] && ok "hy2 带宽：不设注入点时读状态文件（终端原路径不变）" \
    || bad "hy2 带宽状态文件被改坏" "实际: $HYOUT"
HYOUT2="$(SRV_ROOT="$HYROOT" ALL_HY2_UP=70 ALL_HY2_DOWN=180 bash -c 'source "$1"; m_hy2_bw_get' _ "$REPO/src/lib/env.sh")"
[[ "$HYOUT2" == "70 180" ]] && ok "hy2 带宽：ALL_HY2_UP/DOWN 覆盖状态文件（仅本次）" \
    || bad "hy2 带宽注入点无效" "实际: $HYOUT2"
[[ "$(cat "$HYROOT/.hy2-bandwidth")" == "55 155" ]] && ok "hy2 带宽注入不写回状态文件" \
    || bad "hy2 带宽注入污染了状态文件"

# ---- hysteria2 参数注入（obfs / 端口跳跃 / masquerade / sni）----
HSRV="$TMP/hy2srv.yaml"; HCLI="$TMP/hy2cli.yaml"
cat > "$HSRV" <<'EOF'
listeners:
  - name: hy2-01
    type: hysteria2
    listen: "0.0.0.0"
    port: 20500
    users:
      user1: test
    certificate: /tmp/x.pem
    private-key: /tmp/x.key
    masquerade: https://www.bing.com
EOF
cat > "$HCLI" <<'EOF'
proxies:
  - name: hy2-01
    type: hysteria2
    server: 198.51.100.10
    port: 20500
    password: test
    sni: example.com
    up: "60"
    down: "200"
    skip-cert-verify: true
EOF
if env ALL_HY2_OBFS=salamander ALL_HY2_OBFS_PASSWORD='p@ss w0rd' \
       ALL_HY2_PORTS='30000-31000,32000' ALL_HY2_HOP_INTERVAL='15-30' \
       ALL_HY2_MASQUERADE='https://example.org' ALL_HY2_SNI='hy2.example.net' \
       bash -c 'source "$1"; m_apply_hy2_overrides "$2" "$3"' _ "$LIB" "$HSRV" "$HCLI"; then
    ok "hy2 注入函数返回 0"
else
    bad "hy2 注入函数返回非 0"
fi
if grep -qx '    obfs: "salamander"' "$HSRV" && grep -qx '    obfs-password: "p@ss w0rd"' "$HSRV" \
   && grep -qx '    masquerade: "https://example.org"' "$HSRV"; then
    ok "服务端写入 obfs / obfs-password / masquerade（两侧一致）"
else
    bad "服务端 hy2 字段没写对" "$(cat "$HSRV")"
fi
if grep -qx '    obfs: "salamander"' "$HCLI" && grep -qx '    obfs-password: "p@ss w0rd"' "$HCLI" \
   && grep -qx '    ports: "30000-31000,32000"' "$HCLI" \
   && grep -qx '    hop-interval: "15-30"' "$HCLI" \
   && grep -qx '    sni: "hy2.example.net"' "$HCLI" \
   && grep -qx '    up: "60"' "$HCLI" && grep -qx '    down: "200"' "$HCLI"; then
    ok "客户端写入 obfs / ports / hop-interval / sni，up/down 原样保留"
else
    bad "客户端 hy2 字段没写对" "$(cat "$HCLI")"
fi
if python3 - "$HSRV" "$HCLI" <<'PY'
import sys, yaml
s = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["listeners"][0]
c = yaml.safe_load(open(sys.argv[2], encoding="utf-8"))["proxies"][0]
ok = (s.get("masquerade") == "https://example.org"
      and s.get("obfs") == "salamander"
      and s.get("obfs-password") == "p@ss w0rd"
      and c.get("ports") == "30000-31000,32000"
      and c.get("hop-interval") == "15-30"
      and c.get("sni") == "hy2.example.net"
      and c.get("up") == "60" and c.get("down") == "200")
sys.exit(0 if ok else 1)
PY
then
    ok "hy2 注入后的两份 YAML 都能解析（引号/特殊字符安全）"
else
    bad "hy2 注入后的 YAML 解析/值不对"
fi

# fingerprint 注入：写 pin 并把 skip-cert-verify 改成 false
cat > "$HCLI" <<'EOF'
proxies:
  - name: hy2-01
    type: hysteria2
    server: 198.51.100.10
    port: 20500
    password: test
    sni: example.com
    skip-cert-verify: true
EOF
if env ALL_HY2_FINGERPRINT=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
       bash -c 'source "$1"; m_apply_hy2_overrides "$2" "$3"' _ "$LIB" "$HSRV" "$HCLI"; then
    ok "fingerprint 注入返回 0"
else
    bad "fingerprint 注入返回非 0"
fi
if grep -qx '    fingerprint: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"' "$HCLI" \
   && grep -qx '    skip-cert-verify: false' "$HCLI"; then
    ok "fingerprint 写入且 skip-cert-verify 改为 false"
else
    bad "fingerprint/skip-cert-verify 注入不对" "$(cat "$HCLI")"
fi

printf '\n\033[36m── C. 新字段 × 生成器交叉核对（dest / fp / self_sign）──\033[0m\n'

# 判据全部**现算**：all.sh 的 gen 表（reality/tls 两列）+ 生成器函数体 +
# kctl 的 schema 输出。三方任何一方漂了这里就红 —— 这是"schema 说有、生成器
# 其实不写"（= 字段是装饰）的唯一机械防线。R5-M 加的每个字段都过这一关。
CROSS_OUT="$TMP/cross.txt"
if python3 - "$REPO" >"$CROSS_OUT" 2>&1 <<'PY'
import json
import os
import re
import subprocess
import sys

repo = sys.argv[1]
allsh = os.path.join(repo, "src/conf/all.sh")
kctl = os.path.join(repo, "kctl.sh")
src = open(allsh, encoding="utf-8").read()

# gen 表：gen <id> "<标签>" <需要reality> <需要tls> <管理协议> <生成函数> ...
gens = {}
for line in src.splitlines():
    m = re.match(r'^\s*gen\s+(\S+)\s+"[^"]*"\s+(\d+)\s+(\d+)\s+(\S+)\s+(\S+)', line)
    if m:
        gens[m.group(1)] = {"reality": m.group(2) == "1",
                            "tls": int(m.group(3)),
                            "mproto": m.group(4),
                            "fn": m.group(5)}

# 生成器函数体（按花括号配平截取）
funcs = {}
for m in re.finditer(r'^([A-Za-z_][A-Za-z0-9_]*)\(\)\s*\{', src, re.M):
    name = m.group(1)
    i, depth = m.end(), 1
    while i < len(src) and depth:
        if src[i] == '{':
            depth += 1
        elif src[i] == '}':
            depth -= 1
        i += 1
    funcs[name] = src[m.start():i]

bad, checked = [], 0
for gid, g in sorted(gens.items()):
    out = subprocess.run(["bash", kctl, "server", "node", "schema",
                          "--proto", gid, "--json"],
                         capture_output=True, text=True).stdout
    try:
        d = json.loads(out)
    except Exception:                                        # noqa: BLE001
        bad.append("%s: schema 输出不是 JSON" % gid)
        continue
    if not d.get("ok"):
        bad.append("%s: schema 未接通（本轮应覆盖全部 gen）" % gid)
        continue
    # 字段适用性按**该 gen 自己的 preset** 取：schema 对 gen-id 也返回协议族
    # 字段并集（带 show_if），并集里包含其它档位的字段，不能拿来判"这个字段
    # 在生成器里有没有落点"。presets[].field_keys 才是这个 gen 的适用字段。
    presets = (d.get("data") or {}).get("presets") or []
    one = next((x for x in presets if x.get("id") == gid), None)
    if one is None:
        bad.append("%s: schema presets 里找不到本档位" % gid)
        continue
    keys = one.get("field_keys") or []
    body = funcs.get(g["fn"], "")
    checked += 1
    if not body:
        bad.append("%s: 找不到生成器函数 %s" % (gid, g["fn"]))
        continue
    # fp ⇔ 客户端产物里真有 client-fingerprint（双向）
    if ("fp" in keys) != ("client-fingerprint" in body):
        bad.append("%s: schema fp=%s，但生成器 %s %s client-fingerprint"
                   % (gid, "fp" in keys, g["fn"],
                      "写了" if "client-fingerprint" in body else "没写"))
    # dest ⇔ 生成器真写 reality-config（双向）。
    # 注意 reality-config 有两处落点：直接写在模板里，或走共享渲染器
    # `_m_reality_block`（grpc/xhttp 两个 reality 档位就是后者）——
    # 后者也必须真的含 reality-config，否则一样算没写。
    direct = "reality-config" in body
    via_helper = ("_m_reality_block" in body and
                  "reality-config:" in funcs.get("_m_reality_block", "") and
                  "dest:" in funcs.get("_m_reality_block", ""))
    if ("dest" in keys) != (direct or via_helper):
        bad.append("%s: schema dest=%s，但生成器 %s %s reality-config"
                   % (gid, "dest" in keys, g["fn"],
                      "写了" if (direct or via_helper) else "没写"))
    # self_sign ⇔ gen 表 tls 列 == 1（tls==2 的 CDN 档位不认自签，必须不导出）
    if ("self_sign" in keys) != (g["tls"] == 1):
        bad.append("%s: self_sign=%s，但 gen 表 tls=%d"
                   % (gid, "self_sign" in keys, g["tls"]))
    if "self_sign" in keys and "certificate:" not in body:
        bad.append("%s: 导出了 self_sign，但生成器不写 certificate:" % gid)
    # 反向：gen 表 reality=1 的档位必须导出 dest
    if g["reality"] and "dest" not in keys:
        bad.append("%s: gen 表 reality=1，但 schema 没导出 dest" % gid)
    # tag / listen_addr 所有档位都必须导出，且生成器真带 listener 的 name/listen 行
    if "tag" not in keys:
        bad.append("%s: 没导出 tag（自定义节点名）" % gid)
    if "listen_addr" not in keys:
        bad.append("%s: 没导出 listen_addr（监听地址）" % gid)
    if "listen:" not in body:
        bad.append("%s: 生成器 %s 没有 listen: 行，listen_addr 无落点" % (gid, g["fn"]))

print("CHECKED\t%d" % checked)
for b in bad:
    print("BAD\t%s" % b)
raise SystemExit(0 if not bad else 1)
PY
then
    ok "生成器 × schema 交叉核对通过（$(awk -F'\t' '$1=="CHECKED"{print $2}' "$CROSS_OUT") 个档位）"
else
    bad "生成器 × schema 交叉核对失败（schema 字段与生成器落点不一致）" \
        "$(grep '^BAD' "$CROSS_OUT" > "$TMP/bad.txt" 2>/dev/null; sed -n '1,6p' "$TMP/bad.txt" | sed 's/^BAD\t//' | tr '\n' '; ')"
fi

printf '\n\033[36m── D. R5-M 新字段（dest / fp / self_sign）参数面 ──\033[0m\n'

# 未导出的键必须**真的**不被接受：tls / cert / key 都是"看起来该有、其实没有"的
# 假字段（tls → --no-tls 是流程开关；cert/key → mihomo 自动挑证书，没有这两个旗标）。
run_kctl 2 "tls 不是字段（拒绝）" server node create --proto vless --params '{"tls":false}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "tls"' \
      "tls: 未导出 → 参数层也拒（不给假字段开口子）"
run_kctl 2 "cert 不是字段（拒绝）" server node create --proto vless --params '{"cert":"/x/y.pem"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "cert"' \
      "cert: 未导出 → 拒（mihomo 用 CERTS_DIR+find_cert 自动挑证书）"
run_kctl 2 "key 不是字段（拒绝）" server node create --proto vless --params '{"key":"/x/y.key"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "key"' \
      "key: 未导出 → 拒"

# dest：只适用 REALITY 档位，且必须是域名
run_kctl 2 "dest 在 vless（非 reality）上被拒" server node create --proto vless --params '{"dest":"example.com"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "dest"' \
      "dest: vless-ws 没有 reality 段 → 拒（不静默忽略）"
run_kctl 2 "dest 是 IP 被拒" server node create --proto reality --params '{"dest":"198.51.100.10"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "dest"' \
      "dest: IPv4 字面量被拒"
run_kctl 2 "dest 空串被拒" server node create --proto reality --params '{"dest":"  "}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "dest"' \
      "dest: 空串被拒（要么给域名，要么整项不传）"
run_kctl 2 "dest 在 hysteria2 上被拒" server node create --proto hysteria2 --params '{"dest":"example.com"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "dest"' \
      "dest: hysteria2 不适用 → 拒"
run_kctl 3 "dest 合法（reality）→ 参数层放行" \
    server node create --proto reality --params '{"dest":"example.com","port":20510}' --json
jq_py 'd["code"] == "UNSUPPORTED" and "config.d" in d["message"]' \
      "dest: 合法域名在参数层被放行（停在未安装）"

# fp：取值只认 all.sh 的 M_FP_VALUES
run_kctl 2 "fp 非法取值被拒" server node create --proto vless --params '{"fp":"netscape"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "fp"' \
      "fp: 不在 M_FP_VALUES 里 → 拒"
run_kctl 2 "fp 在 hysteria2 上被拒" server node create --proto hysteria2 --params '{"fp":"chrome"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "fp"' \
      "fp: hysteria2 客户端不写 client-fingerprint → 拒"
run_kctl 3 "fp 合法（vless）→ 参数层放行" \
    server node create --proto vless --params '{"fp":"firefox","port":20511}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "fp: 合法取值被放行"

# fp 的 values / default 必须与 all.sh 现读值一致（不是手抄的第二份）
FPFROM="$(sed -n 's/^M_FP_VALUES="\(.*\)"[[:space:]]*$/\1/p' "$ALLSH")"
[[ -n "$FPFROM" ]] && ok "读到 all.sh 的 M_FP_VALUES（$FPFROM）" || bad "读不到 M_FP_VALUES"
FPDEF="$(sed -n 's/^CLIENT_FP="${CLIENT_FP:-\([^}]*\)}"$/\1/p' "$ALLSH")"
[[ -n "$FPDEF" ]] && ok "读到 all.sh 的 CLIENT_FP 默认值（$FPDEF）" || bad "读不到 CLIENT_FP 默认值"
run_kctl 0 "schema vless（fp 断言）" server node schema --proto vless --json
jq_py "d['data']['fields'][2]['name'] == 'fp' and d['data']['fields'][2]['values'] == '''$FPFROM'''.split()" \
      "fp.values == all.sh 的 M_FP_VALUES（现读比对）"
jq_py "d['data']['fields'][2]['default'] == '$FPDEF'" \
      "fp.default == all.sh 的 CLIENT_FP 默认值（$FPDEF）"
jq_py "d['data']['fields'][2]['type'] == 'enum'" "fp 是 enum 类型"

# self_sign：bool，默认 true（= create 现在实际行为）
run_kctl 2 "self_sign 类型错被拒" server node create --proto hysteria2 --params '{"self_sign":"maybe"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "self_sign"' \
      "self_sign: 非布尔值被拒"
run_kctl 3 "self_sign 合法（hysteria2）→ 放行" \
    server node create --proto hysteria2 --params '{"self_sign":false,"port":20512}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "self_sign: false 在参数层被放行"
run_kctl 0 "schema hysteria2（self_sign 断言）" server node schema --proto hysteria2 --json
jq_py "d['data']['fields'][1]['name'] == 'self_sign' and d['data']['fields'][1]['type'] == 'bool' and d['data']['fields'][1]['default'] is True" \
      "self_sign: bool / 默认 true（= 不传时 create 仍传 --self-sign，与改动前一致）"

# tag / listen_addr（K-07）：参数面放行 + 非法值在调内核前拒绝 + schema 有字段
run_kctl 2 "tag 非法字符被拒" server node create --proto vless --params '{"tag":"bad tag"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "tag"' \
      "tag: 空格/引号等 YAML 危险字符被拒（只允许 [A-Za-z0-9._-]）"
run_kctl 2 "tag 空串被拒" server node create --proto vless --params '{"tag":""}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "tag"' "tag: 空串被拒"
run_kctl 3 "tag 合法 → 参数层放行" \
    server node create --proto vless --params '{"tag":"qa-node-1","port":20513}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "tag: 合法名称在参数层放行（停在未安装）"
run_kctl 2 "listen_addr 域名被拒" server node create --proto vless --params '{"listen_addr":"example.com"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "listen_addr"' \
      "listen_addr: 只认 IP，域名被拒"
run_kctl 2 "listen_addr 越界 IP 被拒" server node create --proto vless --params '{"listen_addr":"999.1.1.1"}' --json
jq_py 'd["code"] == "INVALID_ARGUMENT" and d["data"]["field"] == "listen_addr"' \
      "listen_addr: 非法 IPv4 被拒"
run_kctl 3 "listen_addr 合法 → 参数层放行" \
    server node create --proto vless --params '{"listen_addr":"127.0.0.1","port":20514}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "listen_addr: 合法地址在参数层放行"
run_kctl 3 "listen_addr IPv6 :: 合法 → 参数层放行" \
    server node create --proto snell --params '{"listen_addr":"::","port":20515}' --json
jq_py 'd["code"] == "UNSUPPORTED"' "listen_addr: :: 通过 IP 校验"
run_kctl 0 "schema vless（tag/listen_addr 字段断言）" server node schema --proto vless --json
jq_py 'next(f for f in d["data"]["fields"] if f["name"] == "tag")["type"] == "text" and next(f for f in d["data"]["fields"] if f["name"] == "listen_addr")["type"] == "text"' \
      "tag/listen_addr: 都是 text，可输入"
# 默认值必须与实现同源：create 未给 self_sign 时 self_sign_eff 必须是 1
if grep -q 'local self_sign_set=0 self_sign_eff=1' "$KCTL"; then
    ok "create 的 self_sign 默认值 = true（源码钉住）"
else
    bad "create 的 self_sign 默认值被改动，schema 的 default 可能已撒谎"
fi
# --self-sign 必须只在 self_sign_eff=1 时出现（不再是写死的一行）
if grep -qF '[[ $self_sign_eff -eq 1 ]] && args+=(--self-sign)' "$KCTL"; then
    ok "命令行上的 --self-sign 由 self_sign 决定（不再写死）"
else
    bad "--self-sign 仍是写死的（self_sign 字段会变成装饰）"
fi

# 档位的 reality/tls 真值必须如实导出（调用方据此解释"为什么没有某个字段"）
run_kctl 0 "schema reality（require 断言）" server node schema --proto reality --json
jq_py "d['data']['require'] == {'reality': True, 'tls': 0}" \
      "reality: require = {reality: true, tls: 0}（无证书 → 无 self_sign）"
run_kctl 0 "schema vless（require 断言）" server node schema --proto vless --json
jq_py "d['data']['require'] == {'reality': False, 'tls': 1}" \
      "vless: require = {reality: false, tls: 1}（有证书 → 有 self_sign）"
run_kctl 0 "schema xhttp-cdn（tls=2）" server node schema --proto xhttp-cdn --json
jq_py "d['data']['require']['tls'] == 2 and next(p for p in d['data']['presets'] if p['id'] == 'xhttp-cdn')['field_keys'].count('self_sign') == 0 and next(f for f in d['data']['fields'] if f['name'] == 'self_sign')['show_if']['preset'].count('xhttp-cdn') == 0" \
      "xhttp-cdn: tls=2（CDN 只认真证书）→ 本档位不适用 self_sign（show_if 隐藏）"

# 未导出字段必须**如实列进 excluded**（不是悄悄没有）
run_kctl 0 "schema reality（excluded 断言）" server node schema --proto reality --json
jq_py "all(n in [e['name'] for e in d['data']['excluded']] for n in ('tls','cert','key'))" \
      "excluded 里如实列了 tls / cert / key（附理由）"
run_kctl 0 "schema hysteria2（excluded 断言）" server node schema --proto hysteria2 --json
jq_py "'up' not in [e['name'] for e in d['data']['excluded']] and 'obfs' not in [e['name'] for e in d['data']['excluded']] and 'ports' not in [e['name'] for e in d['data']['excluded']]" \
      "hy2: up/down/obfs/ports 已是真字段，不再列为 excluded"
jq_py "any(e['name'] == 'tls' and '--no-tls' in e['reason'] for e in d['data']['excluded'])" \
      "excluded.tls 的理由点名 --no-tls（讲清为什么不是 listener 的 tls: false）"
jq_py "any(e['name'] == 'cert' and 'find_cert' in e['reason'] for e in d['data']['excluded'])" \
      "excluded.cert 的理由点名 find_cert（证书不是参数）"

printf '\n\033[36m── E. 能力表 × schema 同源（字段表不许抄两份）──\033[0m\n'

CAP_OUT="$TMP/cap.json"
if bash "$KCTL" capabilities --json >"$CAP_OUT" 2>"$TMP/cap.err"; then
    ok "capabilities 可读"
else
    bad "capabilities 跑不起来" "$(head -c 200 "$TMP/cap.err")"
fi
if python3 - "$KCTL" "$CAP_OUT" <<'PY'
import json
import subprocess
import sys

kctl, cap_path = sys.argv[1:3]
cap = json.load(open(cap_path, encoding="utf-8"))["data"]["commands"]
proto = cap["server.node.create.params"].get("protocols") or []
bad = []
if proto != ["vless", "reality", "trojan", "hysteria2", "tuic", "anytls", "vmess", "shadowsocks", "snell", "mieru", "sudoku"]:
    bad.append("create.params.protocols=%r" % (proto,))
if (cap["server.node.schema"].get("protocols") or []) != proto:
    bad.append("schema.protocols 与 create.params.protocols 不一致")
if (cap["server.node.create"].get("protocols") or []) != proto:
    bad.append("create.protocols 与 create.params.protocols 不一致")
fields = cap["server.node.create.params"].get("fields") or {}
by_proto = cap["server.node.schema"].get("fields_by_proto") or {}
if fields != by_proto:
    bad.append("create.params.fields 与 schema.fields_by_proto 不一致")
for p in proto:
    out = subprocess.run(["bash", kctl, "server", "node", "schema",
                          "--proto", p, "--json"],
                         capture_output=True, text=True).stdout
    d = json.loads(out)
    keys = (d.get("data") or {}).get("field_keys") or []
    if fields.get(p) != keys:
        bad.append("%s: 能力表 %r != schema %r" % (p, fields.get(p), keys))
    if len(keys) < 2:
        bad.append("%s: 字段数 %d 太少" % (p, len(keys)))
if len((cap["server.node.create.params"].get("excluded_fields") or [])) < 2:
    bad.append("excluded_fields 没如实列出未导出字段")
for b in bad:
    print(b)
raise SystemExit(0 if not bad else 1)
PY
then
    ok "每个协议的字段表：capabilities == schema（四处同源）"
else
    bad "能力表与 schema 字段表漂了" "$(python3 - "$CAP_OUT" <<'PY2'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["data"]["commands"]
      ["server.node.create.params"].get("fields"))
PY2
)"
fi

printf '\n\033[36m── F. all.sh 交互入口（R5-M 新增两问，不能只有 Web 能选）──\033[0m\n'

# F1. fp 的终端入口：非交互（--quick / 非 TTY）必须**不问也不改** CLIENT_FP。
#     这条比"能问"更重要 —— 批量和 kctl 都走非交互，多问一句就会卡死流水线。
LIB_FP="$TMP/ask_fp.sh"
{
    echo 'set -uo pipefail'
    echo 'M_FP_VALUES="'"$FPFROM"'"'
    echo 'print_warn() { printf "%s\n" "$*" >&2; }'
    # 颜色变量在 all.sh 里来自 src/lib，这里给空串（set -u 下必须已定义）
    echo 'BOLD=""; CYAN=""; GREEN=""; YELLOW=""; DIM=""; RESET=""'
    awk '/^valid_fp\(\) \{/,/^\}$/' "$ALLSH"
    awk '/^ask_client_fp\(\) \{/,/^\}$/' "$ALLSH"
} > "$LIB_FP"
if grep -q 'ask_client_fp' "$LIB_FP" && grep -q 'valid_fp' "$LIB_FP"; then
    ok "ask_client_fp / valid_fp 从 all.sh 抠出来了"
else
    bad "抠 ask_client_fp 失败（函数签名变了？）"
fi
OUT_FP="$(QUICK=1 CLIENT_FP=chrome bash -c 'source "$1"; ask_client_fp </dev/null; printf "FP=%s" "$CLIENT_FP"' _ "$LIB_FP" 2>/dev/null)"
[[ "$OUT_FP" == "FP=chrome" ]] && ok "QUICK=1 时 fp 那一问不问、CLIENT_FP 不变" \
    || bad "QUICK=1 时 fp 那一问动了 CLIENT_FP（实际: $OUT_FP）"
OUT_FP2="$(QUICK=0 CLIENT_FP=safari bash -c 'source "$1"; ask_client_fp </dev/null; printf "FP=%s" "$CLIENT_FP"' _ "$LIB_FP" 2>/dev/null)"
[[ "$OUT_FP2" == "FP=safari" ]] && ok "非 TTY 时 fp 那一问不问、CLIENT_FP 不变" \
    || bad "非 TTY 时 fp 那一问动了 CLIENT_FP（实际: $OUT_FP2）"
# 交互分支里**真的**把 CLIENT_FP 换成选中的值。
# 只有真 TTY 才进那个分支，所以这里用 script(1) 造一个 pty 喂应答；没有 script(1)
# 的机器上如实跳过（不假绿）。
cat > "$TMP/fp_pick.sh" <<'PICK'
source "$1"
CLIENT_FP=chrome
ask_client_fp
printf 'FP=%s' "$CLIENT_FP"
PICK
if command -v script >/dev/null 2>&1; then
    OUT_FP3="$(printf '2\n' | script -qec "bash $TMP/fp_pick.sh $LIB_FP" /dev/null 2>/dev/null \
               | tr -d '\r' | grep -o 'FP=[a-z]*' | sed -n '1p')"
    # M_FP_VALUES 的第 2 项（顺序即真源顺序）
    WANT_FP_IDX2="$(printf '%s\n' $FPFROM | sed -n '2p')"
    [[ "$OUT_FP3" == "FP=$WANT_FP_IDX2" ]] && ok "pty 下选编号 2 → CLIENT_FP=$WANT_FP_IDX2" \
        || bad "pty 下选编号 2 的结果不对（期望 FP=$WANT_FP_IDX2，实际: $OUT_FP3）"
else
    printf '  \033[33m—\033[0m %s\n' "跳过：本机没有 script(1)，pty 下的指纹选择未测（已列进报告未测清单）"
fi

# F2. Reality dest 的终端入口：本批有没有 REALITY 档位（现读 gen 表）
LIB_REL="$TMP/rel.sh"
{ echo 'set -uo pipefail'; awk '/^_m_selected_reality_ids\(\) \{/,/^\}$/' "$ALLSH"; } > "$LIB_REL"
if grep -q '_m_selected_reality_ids' "$LIB_REL"; then
    ok "_m_selected_reality_ids 从 all.sh 抠出来了"
else
    bad "抠 _m_selected_reality_ids 失败"
fi
REL_ALL="$(ONLY= bash -c 'source "$1"; _m_selected_reality_ids "$2"' _ "$LIB_REL" "$ALLSH" 2>/dev/null)"
[[ "$REL_ALL" == *reality* ]] && ok "ONLY 为空（全协议）→ 本批含 REALITY 档位（$REL_ALL）" \
    || bad "全协议时没认出 REALITY 档位（实际: $REL_ALL）"
REL_VLESS="$(ONLY=vless-ws bash -c 'source "$1"; _m_selected_reality_ids "$2"' _ "$LIB_REL" "$ALLSH" 2>/dev/null)"
[[ -z "$REL_VLESS" ]] && ok "ONLY=vless-ws → 本批无 REALITY 档位（不问 dest）" \
    || bad "ONLY=vless-ws 时居然有 REALITY 档位（实际: $REL_VLESS）"
REL_ONE="$(ONLY=reality-grpc bash -c 'source "$1"; _m_selected_reality_ids "$2"' _ "$LIB_REL" "$ALLSH" 2>/dev/null)"
[[ "$REL_ONE" == "reality-grpc" ]] && ok "ONLY=reality-grpc → 认出该档位" \
    || bad "ONLY=reality-grpc 认错了（实际: $REL_ONE）"

# F3. 交互入口的两个函数必须真的被主流程调用（否则就是死代码/摆设）
if grep -q '^ask_reality_dest$' "$ALLSH"; then
    ok "主流程里调了 ask_reality_dest（dest 终端入口已接线）"
else
    bad "ask_reality_dest 定义了但主流程没调（终端选不到 dest）"
fi
if grep -q '^ask_client_fp$' "$ALLSH"; then
    ok "主流程里调了 ask_client_fp（fp 终端入口已接线）"
else
    bad "ask_client_fp 定义了但主流程没调（终端选不到 fp）"
fi

# F4. vless-ws 的客户端产物必须写 client-fingerprint（R5-M 之前它没写，
#     于是 fp 对最常用的协议完全没有落点）
awk '/^g_vless_ws_tls\(\) \{/,/^\}$/' "$ALLSH" > "$TMP/vlessws.txt"
if grep -q 'client-fingerprint: \$CLIENT_FP' "$TMP/vlessws.txt"; then
    ok "g_vless_ws_tls 的客户端产物写了 client-fingerprint（fp 对 vless 真的有落点）"
else
    bad "g_vless_ws_tls 仍不写 client-fingerprint（fp 对 vless 是装饰）"
fi

printf '\n\033[36m── G. 回读校验器单元测（新字段到底有没有落盘，靠它说话）──\033[0m\n'

# create 里的回读校验是一段内嵌 python。这里把**同一段代码**抠出来，喂现造的
# 落盘夹具（片段 / 客户端产物 / merged），正反两个方向都断言：
#   * 写对了 → verified.ok = true
#   * 写错了（fp 不符 / dest 不符 / 自签与请求相反）→ ok=false 且**指名**哪条
# 这是"字段不是装饰"的最后一道机械证据，而且不需要安装、不碰服务。
VER="$TMP/verifier.py"
python3 - "$KCTL" "$VER" <<'PY'
import sys
kctl, out = sys.argv[1:3]
src = open(kctl, encoding="utf-8").read()
i = src.index('verify_out="$(python3 -')
st = src.index("<<'PY'", i) + len("<<'PY'")
en = src.index("\nPY\n", st)
open(out, "w", encoding="utf-8").write(src[st:en])
PY
if [[ -s "$VER" ]]; then
    ok "从 kctl.sh 抠出回读校验器（create 里内嵌的那段 python）"
else
    bad "抠不出回读校验器（kctl.sh 里的 heredoc 形状变了？）"
fi

V="$TMP/v"; mkdir -p "$V"
HAVE_SSL=0
if command -v openssl >/dev/null 2>&1; then
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$V/k.pem" -out "$V/self.pem" \
        -days 1 -subj "/CN=example.com" >/dev/null 2>&1 \
    && openssl req -x509 -newkey rsa:2048 -nodes -keyout "$V/ca.key" -out "$V/ca.pem" \
        -days 1 -subj "/CN=Test CA" >/dev/null 2>&1 \
    && openssl req -newkey rsa:2048 -nodes -keyout "$V/r.key" -out "$V/r.csr" \
        -subj "/CN=example.com" >/dev/null 2>&1 \
    && openssl x509 -req -in "$V/r.csr" -CA "$V/ca.pem" -CAkey "$V/ca.key" \
        -CAcreateserial -out "$V/real.pem" -days 1 >/dev/null 2>&1 \
    && HAVE_SSL=1
fi
(( HAVE_SSL )) && ok "生成两张测试证书（自签 + CA 签发）" \
    || printf '  \033[33m—\033[0m %s\n' "跳过：本机没有 openssl，self_sign 的回读校验未测（已列进报告未测清单）"

# 夹具：reality 片段 + 客户端产物 + merged
mk_rel() {  # $1=dest  $2=fp（客户端里写的）
    cat > "$V/frag.yaml" <<EOF
listeners:
  - name: MREL01
    type: vless
    listen: "0.0.0.0"
    port: 20500
    reality-config:
      dest: $1:443
      private-key: AAAA
      short-id:
        - 0123abcd
      server-names:
        - $1
EOF
    # uuid/password 是**诱饵**：回执里绝不能出现它们（verified.client 会被 PCC 看到）
    cat > "$V/client.yaml" <<EOF
proxies:
  - name: MREL01
    type: vless
    server: 198.51.100.10
    port: 20500
    uuid: 00000000-0000-0000-0000-000000000000
    password: decoy-secret
    tls: true
    sni: $1
    client-fingerprint: $2
EOF
    cat > "$V/merged.yaml" <<EOF
listeners:
  - name: MREL01
    type: vless
    port: 20500
    reality-config:
      dest: $1:443
      server-names:
        - $1
EOF
    printf '%s\n' "$V/client.yaml" > "$V/clientlist.txt"
    : > "$V/usedf.txt"; : > "$V/overf.txt"
}
vrun() {  # $1=frag $2=merged $3=clientlist $4=dest $5=fp $6=self_sign $7=field_keys
    python3 "$VER" "$1" "MREL01.yaml" "reality" "vless" "" "" "0" "" "" "" \
        "$2" "$3" "$V/usedf.txt" "$V/overf.txt" "" "" "$4" "$5" "$6" "$V" "$7" 2>&1
}
vok() {  # $1=期望 ok(true/false) $2=描述 $3=期望错误里出现的子串（可选）
    local want="$1" desc="$2" needle="${3:-}" got
    got="$(vrun "$V/frag.yaml" "$V/merged.yaml" "$V/clientlist.txt" \
                 "${V_DEST:-example.com}" "${V_FP:-firefox}" "${V_SS:-0}" "${V_KEYS:-port enc dest fp}")"
    if python3 - "$got" "$want" "$needle" <<'PY'
import json, sys
raw, want, needle = sys.argv[1:4]
try:
    d = json.loads(raw)
except Exception:                                          # noqa: BLE001
    print("校验器输出不是 JSON: %s" % raw[:200]); raise SystemExit(1)
v = d.get("verified") or {}
got = "true" if v.get("ok") else "false"
errs = " | ".join(v.get("errors") or [])
ok = (got == want) and (needle in errs if needle else True)
if not ok:
    print("ok=%s（期望 %s）errors=%s" % (got, want, errs))
raise SystemExit(0 if ok else 1)
PY
    then ok "$desc"; else bad "$desc"; fi
}

mk_rel example.com firefox
V_DEST=example.com V_FP=firefox vok true "dest+fp 都写对了 → 三处回读全过"
V_DEST=example.com V_FP=chrome  vok false "fp 请求 chrome 但客户端是 firefox → 指名 client-fingerprint" "client-fingerprint"
V_DEST=other.example.net V_FP=firefox vok false "dest 请求 other 但三处都是 example → 指名 reality-config.dest" "reality-config.dest"
V_DEST=example.com V_FP=firefox V_KEYS="port enc" vok true "字段表里没有 dest/fp → 不做假检查（不误报）"

mk_ss() {  # $1=证书 $2=客户端 skip-cert-verify
    cat > "$V/frag.yaml" <<EOF
listeners:
  - name: MREL01
    type: hysteria2
    port: 20501
    certificate: $1
    private-key: $V/k.pem
EOF
    cat > "$V/client.yaml" <<EOF
proxies:
  - name: MREL01
    type: hysteria2
    server: 198.51.100.10
    port: 20501
    sni: example.com
    skip-cert-verify: $2
EOF
    cat > "$V/merged.yaml" <<EOF
listeners:
  - name: MREL01
    type: hysteria2
    port: 20501
    certificate: $1
EOF
    printf '%s\n' "$V/client.yaml" > "$V/clientlist.txt"
}
if (( HAVE_SSL )); then
    V_KEYS="port self_sign"
    mk_ss "$V/self.pem" true
    V_DEST="" V_FP="" V_SS=1 vok true "自签证书 + 请求 self_sign=true → 过（openssl issuer==subject）"
    V_DEST="" V_FP="" V_SS=0 vok false "自签证书 + 请求 self_sign=false → 拒并指名" "是自签"
    mk_ss "$V/self.pem" false
    V_DEST="" V_FP="" V_SS=1 vok false "自签但客户端 skip-cert-verify=false → 拒" "skip-cert-verify"
    mk_ss "$V/real.pem" false
    V_DEST="" V_FP="" V_SS=0 vok true "CA 签发证书 + 请求 self_sign=false → 过"
    V_DEST="" V_FP="" V_SS=1 vok false "CA 签发证书 + 请求 self_sign=true → 拒（没偷偷自签）" "不是自签"
fi

# 回执里不许出现凭据（verified.client 是会被 PCC 看到的）
mk_rel example.com firefox
python3 "$VER" "$V/frag.yaml" "MREL01.yaml" "vless" "vless" "" "" "0" "" "" "" \
    "$V/merged.yaml" "$V/clientlist.txt" "$V/usedf.txt" "$V/overf.txt" "" "" \
    "example.com" "firefox" "0" "$V" "port enc dest fp" > "$V/out.json" 2>&1
if python3 - "$V/out.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
blob = json.dumps(d, ensure_ascii=False).lower()
bad = [w for w in ("uuid", "password", "private-key", "psk", "public-key")
       if w in blob]
print("命中敏感键: %s" % bad)
raise SystemExit(0 if not bad else 1)
PY
then
    ok "回执里不回显 uuid/password/private-key/public-key（凭据守卫）"
else
    bad "回执里出现了敏感字段（verified.client 只能带非敏感键）"
fi

printf '\n'
if (( fail == 0 )); then
    printf '\033[32m全部通过: %d/%d\033[0m\n\n' "$pass" "$pass"
    exit 0
fi
printf '\033[31m%d/%d 通过, %d 项失败\033[0m\n\n' "$((pass - fail))" "$pass" "$fail"
exit 1
