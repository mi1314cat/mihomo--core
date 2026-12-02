# Snell / Mieru / Sudoku 三协议实现说明

> 2026-12-02。内核实测版本：Mihomo Meta **v1.19.32**（服务端机 / 客户端机）
> 与 **v1.19.34**（同配置单独起内核复测）。三协议全部使用 Mihomo 原生
> listener / proxy，**不安装 snell-server、mita、sudoku 等外部守护进程**。

## 1. 为什么不用 New-Suoha 的独立进程模式

New-Suoha 的 Snell / Mieru / Sudoku 分别起 `snell-server`、`mita`、`sudoku`
三个独立进程，再由脚本拼 Clash YAML。本项目现有架构是：

```
conf/config.d/<proto>-NN.yaml  →  merge.py  →  validate.py  →  mihomo -t  →  热重载
```

Mihomo v1.19.32 已经提供三个协议的**服务端 listener 和客户端 proxy**：

| 协议 | listener 源码 | proxy 源码 | 结论 |
|---|---|---|---|
| Snell | `listener/inbound/snell.go` | `adapter/outbound/snell.go` | 原生可用 |
| Mieru | `listener/inbound/mieru.go` | `adapter/outbound/mieru.go` | 原生可用 |
| Sudoku | `listener/inbound/sudoku.go` | `adapter/outbound/sudoku.go` | 原生可用 |

服务端真机 loopback 实测（v1.19.32 跑 v1-v5；v1.19.34 跑 v1-v6）：

| 协议 | TCP | UDP | IPv6 | 补充 |
|---|---|---|---|---|
| Snell | ✅ | ✅ | ✅ | v3/v4/v5/v6、obfs http/tls、reuse 均通过；v6 需内核 ≥ v1.19.34 |
| Mieru | ✅ | ✅ | ✅ | TCP/UDP transport、端口区间、多路复用均通过 |
| Sudoku | ✅ | ✅ | ✅ | UUID 共享密钥、ED25519 密钥对、HTTPMask stream/ws、custom-table(s)、multiplex 均通过 |

因此不引入额外进程、不新增 systemd 单元、不改变现有节点文件与分享格式。

## 2. 入口

服务端：

| 入口 | 位置 |
|---|---|
| 独立创建 / 管理 | 添加节点 → 7) Snell / 8) Mieru / 9) Sudoku |
| 节点管理 | 管理节点 → 同上编号；支持查看、修改监听端口、删除、重建客户端、导出订阅 |
| 全协议一键 | 添加节点 → 12) 全协议一键生成；`ALL_GEN_IDS` 含 `snell snell-v6 mieru sudoku`，默认生成 v4 + v6 两个 Snell 节点 |
| 单独批量 | `all.sh --only snell,mieru,sudoku` |
| 分享 | 现有「生成分享链接」自动包含三协议产物 |

客户端：

| 入口 | 位置 |
|---|---|
| 全协议订阅导入 | 添加节点 → 分享链接/订阅 URL；导入后三协议自动进 provider |
| 单节点分享导入 | 添加节点 → 本地文件；Snell/Sudoku 用 YAML，Mieru 用 `mierus://` |
| 分享解析 | 内核原生 proxy-provider 解析，不需要额外转换 |

## 3. 字段与"两侧必须一致"

### Snell

服务端 listener：

```yaml
listeners:
  - name: mSnell01-plain
    type: snell
    listen: "::"
    port: 25001
    psk: "<24 位随机串>"
    version: 4          # 1-6；v3 起支持 UDP；v6 需内核 >= 1.19.34
    # mode: default     # 仅 v6：default / unshaped / unsafe-raw
    udp: true
    # obfs 可选：
    # obfs-opts:
    #   mode: http      # http / tls
    #   host: www.bing.com   # 仅客户端真正读取
```

客户端 proxy：

```yaml
proxies:
  - name: mSnell01-plain
    type: snell
    server: 203.0.113.10
    port: 25001
    psk: "<同一个 PSK>"
    version: 4          # ★ 必须写；客户端缺省是 v1，连 v4 服务端必失败
    # mode: default     # 仅 v6；必须与服务端一致
    udp: true
    reuse: true         # 仅客户端字段；listener 没有这个键
    # obfs-opts 必须与服务端一致（mode/host）
```

要点：

- `psk` 两侧相同；listener 无长度限制，本项目生成 24 位字母数字。
- listener 的 `obfs-opts.host` 是死字段（源码保存但不读），host 由客户端使用；
  本项目仍写入是为了配置可读，客户端必须写同一值。
- `reuse` 只存在于 proxy；listener 写了会被静默忽略。
- v6 需要内核 >= v1.19.34；v1.19.32 只支持 v1-v5。
- v6 的 `mode` 三档：
  - `default`：完整 PSK 派生整形，抗探测最强，CPU/带宽开销最高
  - `unshaped`：去掉整形层，保留加密，开销低、伪装较弱
  - `unsafe-raw`：去掉加密，仅调试，禁止真实出网
- v6 不支持 http/tls 简单混淆（用 PSK 派生整形替代）；shadow-tls/restls/jls 仍可配合。
- v6 的 psk 长度必须 12-255 字节；本项目生成 24 位。
- v5 在 Mihomo 中会按 v4 兼容处理，没有独立 v5 线协议。

### Mieru

服务端 listener：

```yaml
listeners:
  - name: mMieru01-plain
    type: mieru
    listen: "::"
    port: 25002          # 或 "25002-25004"
    transport: TCP       # TCP / UDP，必填
    users:
      mieru-01: "<密码>"
    # traffic-pattern: "<base64>"   # 可选
```

客户端 proxy：

```yaml
proxies:
  - name: mMieru01-plain
    type: mieru
    server: 203.0.113.10
    port: 25002          # 与 port-range 二选一
    # port-range: "25002-25004"
    transport: TCP
    username: mieru-01
    password: "<同一个密码>"
    udp: true
    multiplexing: MULTIPLEXING_LOW      # OFF/LOW/MIDDLE/HIGH（DEFAULT 也可）
    handshake-mode: HANDSHAKE_STANDARD  # 或 HANDSHAKE_NO_WAIT
```

要点：

- `transport`、`port`、`username`、`password` 必须两侧一致。
- `multiplexing` / `handshake-mode` / `traffic-pattern` 是客户端本地参数，
  不要求服务端同值；本项目默认 LOW + STANDARD。
- 端口区间：listener `port: "a-b"`，proxy 用 `port-range: "a-b"`；防火墙会
  逐端口放行（区间上限 20 个）。
- mieru 官方 `mita` 只是同协议服务端，Mihomo listener 已等价，不安装。

### Sudoku

服务端 listener：

```yaml
listeners:
  - name: mSudoku01-plain
    type: sudoku
    listen: "::"
    port: 25003
    key: "<服务端 key>"
    aead-method: chacha20-poly1305   # chacha20-poly1305 / aes-128-gcm / none
    padding-min: 10
    padding-max: 30
    table-type: prefer_ascii
    handshake-timeout: 5
    enable-pure-downlink: true
    httpmask:
      disable: false
      mode: legacy        # legacy / stream / poll / auto / ws
```

客户端 proxy：

```yaml
proxies:
  - name: mSudoku01-plain
    type: sudoku
    server: 203.0.113.10
    port: 25003
    key: "<客户端 key>"
    aead-method: chacha20-poly1305
    padding-min: 10
    padding-max: 30
    table-type: prefer_ascii
    enable-pure-downlink: true
    httpmask:
      disable: false
      mode: legacy
    # multiplex: "on"     # off / auto / on
```

**密钥两种模式，不能混：**

| 模式 | 服务端 key | 客户端 key |
|---|---|---|
| UUID 共享密钥 | 任意 UUID 字符串 | **同一个** UUID 字符串 |
| ED25519 密钥对 | **公钥**（64 hex） | **私钥**（128 hex） |

ED25519 用 `mihomo generate sudoku-keypair` 生成。两边内部都会把私钥/公钥
规范化成同一个 public point seed，所以能互通，但配置里的字符串不同。
注意：这只是 KDF 输入，**没有签名/公钥认证**，安全性等同 PSK。

必须两侧一致：`key` 的 seed、`aead-method`、`padding`、`table-type` /
`custom-table(s)`、`enable-pure-downlink`、HTTPMask 模式 / path-root。
HTTPMask 模式不匹配会直接连不上（实测 000）；padding 不匹配内核可容忍，
但本项目仍全部写同值。

## 4. 分享格式

- **全协议订阅**：Mihomo 原生 `proxies:` YAML，客户端直接作为
  proxy-provider。三协议产物由 `out/*_client-*.yaml` 自动收集，无需改分享服务。
- **Snell 单节点**：`out/snell_share-NN.txt` 是可直接导入的 `proxies:` YAML。
  Mihomo 没有 `snell://` URI 解析器，不生成假链接。
- **Sudoku 单节点**：同上，YAML。Mihomo 没有 `sudoku://`。
- **Mieru 单节点**：`mierus://user:pass@host:port?port=...&protocol=TCP...#name`。
  Mihomo 内置转换器支持 `mierus://`（`common/convert/converter.go`）。
  不支持 `mieru://`。

## 5. 本机验证方法（可复现）

```bash
# 1. 服务端建节点（独立入口）
cd /root/catmi/mihomo
printf '1\n25001\n\n\n' | bash src/conf/Snell.sh add
printf '1\n25002\n\n\n' | bash src/conf/Mieru.sh add
printf '1\n25003\n'     | bash src/conf/Sudoku.sh add

# 2. 端口在听
ss -tlnp | grep -E '2500[123]'

# 3. 生成订阅内容（不经过分享服务，直接看内容）
python3 src/share/build_sub.py --out-dir out --conf-dir conf --tag all -o /tmp/sub.yaml
python3 -c 'import yaml;d=yaml.safe_load(open("/tmp/sub.yaml"));print(len(d["proxies"]))'

# 4. 分享文件一致性
python3 src/share/link_check.py --out-dir out --conf-dir conf
```

客户端侧（客户端机）：

```bash
# 面板导入订阅 URL / 本地分享文件后
curl -s -H "Authorization: Bearer <secret>" \
  http://127.0.0.1:9090/proxies/<组名> | python3 -m json.tool
# 选择节点后真实请求
curl -x http://127.0.0.1:7890 -o /dev/null -w '%{http_code}\n' \
  https://www.gstatic.com/generate_204
```

实测结果（2026-12-02，服务端 v1.19.34 ↔ 客户端 v1.19.34；v1.19.32 做过 v1-v5 回归）：

| 测试 | 结果 |
|---|---|
| 独立入口创建三协议 | ✅ 三个端口均在监听 |
| 服务端全协议脚本 | ✅ 完整批次 21 个 listener（含 Snell v4+v6），三协议均成功；`--only snell,snell-v6,mieru,sudoku` 也成功 |
| 分享订阅内容 | ✅ 31 个节点，含 snell/mieru/sudoku |
| 客户端面板导入订阅 | ✅ provider 31/31 加载；订阅记录写入 `subscriptions.json` |
| TCP 真实连接 | ✅ 三协议均 HTTP 204 |
| UDP 真实连接 | ✅ 三协议 SOCKS5 UDP DNS 均收到回包 |
| IPv6 连接 | ✅ 三协议经 IPv6 服务端地址均 HTTP 204 / UDP 回包 |
| 修改端口 | ✅ listener、客户端产物、分享文件同步更新 |
| 删除节点 | ✅ listener 被合并层移除、端口关闭、订阅重新生成后不含该节点 |
| `mierus://` 导入 | ✅ 客户端内核加载 1 个 Mieru 节点并连通 |
| YAML 单节点分享导入 | ✅ Snell / Sudoku 各加载 1 个节点并连通 |
| Snell v6 default | ✅ TCP 200 / UDP 回包 / IPv6 TCP 200 + UDP 回包 |
| Snell v6 unshaped | ✅ TCP 200 / UDP 回包 |
| Snell v6 unsafe-raw | ✅ TCP 200 / UDP 回包；validate 会告警“不加密” |
| 全协议 v4+v6 | ✅ v1.19.34 下同批生成 v4 和 v6 两个 Snell 节点，配置校验通过 |
| 旧内核 v1.19.32 | ✅ 全协议自动跳过 v6；独立脚本选 v6 自动退回 v4 |
| v6 非法组合 | ✅ psk < 12 字节、http/tls obfs 被 validate 拦截 |

## 6. 已知限制

1. **网络层抖动**：测试期间客户端机到服务端机的新端口偶发 SYN 超时（同一端口重试
   即通，`ss`/`ufw` 均正常），属于链路偶发丢包，不是协议失败；验证时需重试。
2. **Snell v6 需要 v1.19.34+**：v1.19.32 不支持 v6，全协议脚本会按版本跳过 v6；
   独立脚本选 v6 时如果内核过旧会自动退回 v4。
3. **Mieru 端口区间**最多 20 个：防火墙逐端口放行，区间太大拖慢操作。
4. **Sudoku ED25519 私钥**存放于 `conf/config.d/.sudoku-key-NN`（600），
   不参与合并、不进分享；丢失后无法从公钥反推，只能重建节点。
5. **Sudoku `none` AEAD** 仅保留为高级选项，不提供任何加密保护。
6. 分享服务对 YAML 单节点文件的校验由 `link_check.py` 的 YAML 分支完成；
   全协议订阅仍走原有 proxy-provider 路径。

## 7. 版本

| 内核 | 三协议 listener/proxy | 备注 |
|---|---|---|
| v1.19.32 | ✅ v1-v5 | 不支持 Snell v6 |
| v1.19.34 | ✅ v1-v6 | v6 + `mode`；`userkey` 尚未进入该发布版源码 |

升级到 v1.19.34 对现有配置无破坏；v6 节点只在 >= v1.19.34 时生成。
