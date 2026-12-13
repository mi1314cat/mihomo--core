# 与 PCC 的集成契约（PCC-INTEGRATION）

> 本文只描述**本仓库对 PCC 承诺什么、PCC 实际怎么调、以及改动怎么到达真机**。
> 出现"界面显示支持、真机走回退"时，先看 §7。

---

## 1. 唯一契约：`kctl.sh`

PCC 与本仓库之间**只有一条接口**：仓库根的 `kctl.sh`（Core CLI v1.0，`schema=1`）。

- `kctl.sh` 是**薄适配层**：不实现协议生成、不合并配置、不碰证书。
  它只做三件事：参数校验 → 调本项目已有脚本 / 读本项目已有产物 → 输出 JSON。
- 因此"补一个能力"= 把已有面板路径接到 CLI 上，而不是在 `kctl.sh` 里重写一遍逻辑。
- 删掉 `kctl.sh`，面板与所有脚本照常工作。

## 2. PCC 怎么找到它

| 环节 | 实现 | 说明 |
|---|---|---|
| 定位 | `server/pcc/kernelcli.py` → `find_kctl()` | 顺序：环境变量 `PCC_KERNEL_MIHOMO_KCTL`（或 `PCC_KERNEL_MIHOMO_DIR`，由 `_env_key` 拼出）→ manifest 的 `install_dir` → `_CANDIDATES["mihomo"]`（`/root/catmi/mihomo`、`/root/catmi/mihomo-client`、`/opt/mihomo`）→ `~/.pcc/kernels/mihomo/kctl.sh` → 源码缓存 |
| 调用 | `kernelcli.call(project, *args)` | `subprocess.run(["bash", <kctl>, *args, "--json"])`；**`--json` 由 PCC 追加** |
| 解析 | 同上 | 从 stdout **最后一行能解析的 `{` 开头文本**取 JSON；解析不出报 `INTERNAL` |
| 能力 | `kernelcli.capabilities()` | 缓存 **30 秒**（`_CAPS_TTL`）；`?refresh=1` 或 `kernelcli.invalidate()` 强制重探 |

PCC 不读本仓库的配置文件、不解析片段、不自己生成节点配置 —— 这是硬约束
（`builtins.py` 文件头、`kernelcli.py` 文件头都写着）。

## 3. 命令面

### 3.1 PCC 实际会发出的 argv

`<kctl>` 是上一步找到的路径，`--json` 一律由调用方追加：

| 用途 | argv | PCC 超时 |
|---|---|---|
| 版本 | `bash <kctl> version --json` | 默认 120s |
| 能力 | `bash <kctl> capabilities --json` | 30s |
| 状态 | `bash <kctl> status --json`（可选 `--role server\|client`） | 120s |
| 建节点 | `bash <kctl> server node create --proto <gen-id> [--port N] [--domain D] --json` | 300s |
| 删节点 | `bash <kctl> server node remove --name <片段名\|listener tag> --json` | 300s |
| 导出节点 | `bash <kctl> server node export [--name X] --json` | 120s |
| 配置校验 | `bash <kctl> server config validate --json` | 120s |
| 服务控制 | `bash <kctl> service status\|start\|stop\|restart --json` | 120s |
| 客户端 | `bash <kctl> client list\|import\|remove\|check\|apply ... --json` | 120s |

`--proto` 的合法值 = 部署机上 `src/conf/all.sh` 的 `ALL_GEN_IDS`（当前 28 个：
`reality reality-grpc reality-xhttp vmess-mkcp vmess-mekya cdn-v-ws cdn-v-grpc
cdn-m-ws cdn-m-grpc cdn-t-ws cdn-t-grpc trojan trojan-grpc vmess-reality vmess-grpc
trojan-tls vless-ws xhttp-tls xhttp-split xhttp-cdn hysteria2 tuicv5 anytls ss snell
snell-v6 mieru sudoku`）。**注意是部署机上的那份**，见 §7。

### 3.2 统一外壳

成功：

```json
{"ok": true, "code": "OK", "message": "created",
 "data": { ... },
 "meta": {"schema": 1, "project": "mihomo", "project_version": "b4674ccf913f", "role": "server"}}
```

失败：

```json
{"ok": false, "code": "INVALID_ARGUMENT", "message": "不支持的协议: xxx（all.sh gen 名单: ...）",
 "data": null,
 "meta": {"schema": 1, "project": "mihomo", "project_version": "...", "role": "unknown"}}
```

- `meta.project_version` 读的是 `src/VERSION`（**内容哈希**，不是 commit，见 `PROJECT.md` §4）。
- `meta.role` 由 `detect_role()` 现判（`KCTL_ROLE` 环境变量优先）。
- **不加 `--json`** 时输出人读摘要（`key: value` 多行），退出码与 `--json` 完全一致。
  要解析 JSON 的调用方必须显式传 `--json`。

### 3.3 各命令 `data` 的确切形状

```jsonc
// version
{"project":"mihomo","project_version":"b4674ccf913f","core_version":"Mihomo Meta v1.19.34 linux amd64 ...","schema":1}

// status
{"role":"server","installed":true,"node_count":1,"provider_count":0,
 "units":{"mihomo.service":{"active":"active","enabled":"enabled"}},
 "core_version":"Mihomo Meta v1.19.34 ...","client_root":"/root/catmi/mihomo-client","root":"/root/catmi/mihomo"}

// capabilities —— 见 §4 完整键集
{"schema":1,"role":"server","commands":{...},"prefix":{"client":"M_TAG_PREFIX","server":"M_TAG_PREFIX","default":"M-","source":"src/lib/env.sh:592"},
 "client_root":"/root/catmi/mihomo-client","server_root":"/root/catmi/mihomo"}

// server nodes
{"node_count":0,"nodes":[{"name":"...","type":"...","file":"<片段文件名>"}]}

// server node create（成功）
{"kernel":"mihomo","node":"trojan-01","protocol":"trojan","port":20001,
 "config":"/root/catmi/mihomo/conf/config.d/trojan-01.yaml"}   // config = 片段绝对路径，不是内容

// server node remove（成功）
{"kernel":"mihomo","node":"trojan-01","removed":true}

// server node export（成功）—— 只读，凭据永不出现
{"kernel":"mihomo","secrets_included":false,
 "nodes":[{"name":"MTrojan01","protocol":"trojan","port":20001,
           "config":"/root/catmi/mihomo/conf/config.d/trojan-01.yaml"}]}  // config = 片段绝对路径

// server config validate（成功；坏配置 ok=false + code=INVALID_CONFIG + 退出码 1）
{"kernel":"mihomo","config":"/root/catmi/mihomo/conf","valid":true,
 "cmd":"mihomo -t -d conf","output_tail":"<内核原文最后 30 行，截到 1600 字符>"}

// service status
{"unit":"mihomo.service","active":"active","enabled":"enabled"}
// service start|stop|restart
{"unit":"mihomo.service","action":"restart","done":true}

// client list
{"client_root":"/root/catmi/mihomo-client","subscription_count":2,"provider_count":2,"node_count":37,
 "subscriptions":[{"source_id":"s1","name":"...","prefix":"s1","kind":"","url_set":true,"url_host":"example.com",
                   "nodes_declared":18,"nodes_found":18,"added_at":""}],
 "extra_providers":[]}

// client import
{"source_id":"s1","provider_count_before":1,"provider_count_after":2,"log_tail":"..."}
```

要点：**`export` 的 `config` 是片段文件路径**，调用方要内容自己去读那个文件；
接口明确承诺 `secrets_included=false`，实现里还有两道守卫（字段白名单
`{name,protocol,port,config}` + 凭据值扫描，命中就整体拒绝、失败关闭）。

### 3.4 退出码

`kctl.sh` 的主表：

| 退出码 | 语义码 | 含义 |
|---|---|---|
| 0 | `OK` | 成功 |
| 2 | `INVALID_ARGUMENT` | 参数缺失/非法 |
| 3 | `UNSUPPORTED` | 未实现 / 该环境不可用（如未装服务端） |
| 4 | `NOT_FOUND` | 不存在 |
| 5 | `CONFLICT` | 冲突 |
| 6 | `PERMISSION_DENIED` | 权限 |
| 7 | `DEPENDENCY_MISSING` | 缺依赖 |
| 8 | `TIMEOUT` | 超时 |
| 1 | `INTERNAL` | 内部错误 |

**但 `server node create` / `server node remove` 按 PCC 契约另有取值**（写在
`kctl.sh` 文件头）：

| 命令 | 退出码 | 该命令里的含义 |
|---|---|---|
| `server node create` | 4 | `CONFLICT`（端口被占 / 指定端口没抢到） |
| `server node create` | 6 | `TIMEOUT`（`all.sh` 超 `--timeout`，默认 240s） |
| `server node remove` | 4 | `NOT_FOUND`（既不是片段名也不是 listener tag） |

> ⚠ **已知不一致（未修）**：PCC 侧 `kernelcli._EXIT_CODE` 把 4 映射成 `NOT_FOUND`、
> 6 映射成 `PERMISSION_DENIED`，与上面 create 的 `CONFLICT`/`TIMEOUT` 冲突。
> 目前**不会误判**，因为 `kctl.sh` 失败时一定会输出带 `code` 的 JSON，而
> `kernelcli.call()` 优先用 JSON 里的 `code`（只有"没有合法 JSON"时才退回退出码表）。
> 但这是靠"JSON 一定在"这个隐含前提撑着的 —— 一旦某条路径崩溃到没输出 JSON，
> `create` 的端口冲突就会被报成"节点不存在"，排查方向直接错。

## 4. 本仓库声明了哪些能力

下面是从 `kctl.sh` 的 `cmd_capabilities()` **实际输出**里读到的判据
（不是设计意图）：

| 能力 | supported 判据（真实实现） | 备注 |
|---|---|---|
| `version` | 恒 `true` | |
| `status` | 恒 `true` | |
| `capabilities` | 恒 `true` | |
| `client.list` / `client.import` / `client.remove` / `client.check` / `client.apply` | `_client_available`：找得到 `client.sh` **且** `CLI_CONF` 目录存在 **且** 客户端根不是服务端布局（含 `conf/config.d` 一票否决） | 不可用时 `reason` 与命令真正拒绝的原因**同一句**（`_client_unavailable_reason`） |
| `server.nodes` | `conf/config.d` 存在 **或** `src/server.sh` 存在 | |
| `server.node.create` | **恒 `true`** | ⚠ 声明层不过滤环境；真到命令里仍会因"无 `conf/config.d`"或"找不到 `all.sh`"回 `UNSUPPORTED(3)` |
| `server.node.remove` | **恒 `true`** | ⚠ 同上；且 `vmess-*` / `ss` 片段没有面板脚本 → 该节点必回 `UNSUPPORTED(3)` |
| `server.node.export` | `conf/config.d` 存在 **且** `python3 -c 'import yaml'` 成功 | 缺 PyYAML → `supported:false` + reason |
| `server.config.validate` | `conf/config.d` 存在 **且** 找得到 `mihomo` 二进制 | 坏配置不改变 supported，只回 `INVALID_CONFIG` |
| `service.control` | 恒 `true` | 角色决定 unit：server→`mihomo.service`，client→`mihomo-client.service` |
| `share.list` | `false` | `reason: "未实现"` |

`client.import` 额外声明：`isolated: true`、`isolation: "per-provider-file"`、
`modes: ["url","file"]`（每个来源落成独立 `providers/<prefix>.yaml` + 独立台账，
删一个不影响另一个）。

**两处"声明恒 true"是刻意的取舍**（create/remove 的编排本身与是否安装无关），
代价是 PCC 的 UI 会把两个按钮显示为可用，然后在命令阶段拿到 `UNSUPPORTED(3)`。
要做**严格同源**的话，判据应改成 `(config.d 存在 && all.sh 存在)`，与命令里的
第一道闸门逐字对齐 —— 这与 `config.validate`/`node.export` 已经采用的做法一致。

## 5. PCC 如何"看见"这个内核

### 5.1 manifest：`pcc/proxy-control-center/manifests/projects/mihomo.json`

| 字段 | 值 | 谁在用 |
|---|---|---|
| `project.id` | `mihomo` | 与 `kctl.sh` 的 `PROJECT` 常量、`capabilities` 的 `meta.project` 必须一致 |
| `project.kind` | `kernel` | |
| `roles.server.install_dir` | `/root/catmi/mihomo` | `kctldist` 只往**存在**的目录放 `kctl.sh`；`kernelcli.find_kctl()` 的 manifest 分支 |
| `roles.server.config_path` | `/root/catmi/mihomo/conf` | 配置备份/恢复的动作路径 |
| `roles.server.service_name` | `mihomo.service` | 与服务控制类动作对齐 |
| `roles.client.install_dir` | `/root/catmi/mihomo-client` | 同上 |
| `roles.*.protocols` | `vless/vmess/trojan/shadowsocks/anytls/snell/hysteria2/tuic/mieru/sudoku/reality` | UI 展示层；**不是** `--proto` 的合法值（那是 gen-id，见 §3.1） |
| `capabilities.*` | `status: supported \| experimental` + `invoke` | 人读的能力台账；**runtime 真值以 `kctl capabilities` 为准** |
| `actions[]` 里的 `node.create.machine` / `node.delete.machine` | `exec.kind = builtin` | 这是 PCC **首选的无终端路径**，`builtins.py` 里转成 `kctl server node create/remove` |
| 其余 `node.create` / `node.delete` / `node.batch_create` | `exec.kind = pty` | 交互逃生门，保留不删 |

改 manifest 的注意：`kind=kernel`、`id=mihomo`、`install_dir` 会同时影响
**kctl 分发落点**和**探测落点**，改错一边就出现"PCC 说没装、其实装了"。

### 5.2 探测：`server/pcc/readers.py` 的 `PROBES`

```python
PROBES = {
    ...
    ("mihomo", "server"): lambda: probe_mihomo("server"),
    ("mihomo", "client"): lambda: probe_mihomo("client"),
    ...
}
```

`probe_mihomo(role)` 的判据链（改内核侧布局会直接打断它）：

1. 安装目录：server `["/root/catmi/mihomo","/etc/mihomo","/opt/mihomo"]`，
   client `["/root/catmi/mihomo-client","/etc/mihomo-client","/opt/mihomo-client"]`。
   都找不到 → 返回空报告（= 没装）。
2. `installed` = `<conf>/config.yaml` 存在。**目录在、配置不在**是合法的中间态
   （安装中断或卸载残留），会单独报健康原因。
3. 项目版本：依次找 `<d>/VERSION`、`<d>/src/VERSION`、`<d>/.version`，
   读第一行；都没有则退回 `install_info.env` 的 `PROJECT_VERSION`。
   **所以 `src/VERSION` 必须在分发清单里且内容是一行**。
4. 内核版本：`mihomo -v` 抓 `vX.Y.Z`，失败再试 `mihomo version`。
5. 服务：`systemd_exists("mihomo.service")` / `mihomo-client.service`；
   开机自启统一由 `detect_all()` 补一次。
6. 节点：先读 `config.yaml` 的 `listeners`，**再补 `conf/config.d/*.yaml` 里
   解析得出 listener 的片段**，按**节点名**去重（历史 bug 是按文件名主干去重，
   与显示名永远比不中，同一批节点被数两遍：18+18+16=52 个幻影）。
   解析不出 `type`/`port` 的片段不算节点（不伪造同名节点）。

> 与 `kctl server nodes` 的口径差异：探测读 `listeners`，而 `kctl server nodes`
> 只数 `proxies` → 服务端片段（用 `listeners:`）在 `server nodes` 里计数为 0。
> 详见 `MAINTAINER.md` 已知坑 3。

## 5.3 `server node schema` 的字段表（R5-M 起：5 个字段，按档位分开）

`kctl.sh server node schema --proto <协议名|gen 档位> --json` 的 `data.fields`
是面板画表单的**唯一真源**。字段**不按"协议名"写死**，而是按"档位"现算：
判据来自 `src/conf/all.sh` 的 gen 表两列（`需要reality` / `需要tls`）与 listener
类型，实现只有一处 —— `kctl.sh` 的 `_m_node_field_keys()`。schema、`create --params`
的白名单、`tests/test_node_params.sh` 的 C 段交叉核对全部调它。

| 字段 | 类型 | 默认（= create 不传时**实际**用的值） | 真源（可直接 grep 到） | 落盘位置（回读校验） |
|---|---|---|---|---|
| `port` | `port`（`range:true`） | 空 = 内核自挑 | 既有能力（R2-2） | 片段 `port:`（区间是字符串 `"a-b"`） |
| `enc` | bool | `false` | `mihomo generate vless-mlkem768\|vless-x25519` | 片段 `decryption:` + 客户端 `encryption:` |
| `dest` | text（域名） | 空 = 每次从域名池现取+实测 | `all.sh:88-89` 的 `--dest` → `ALL_REALITY_DEST`；`resolve_batch_dest()` | 片段 `reality-config.dest: <域名>:443` + `server-names`，客户端 `sni:` |
| `fp` | enum | `chrome` | `all.sh:188` 的 `M_FP_VALUES`（**现读**，schema 的 `values` 就是它）+ `all.sh:64` 的 `CLIENT_FP="${CLIENT_FP:-chrome}"` | 客户端 `client-fingerprint:` |
| `self_sign` | bool | `true` | `all.sh:80-81` 的 `--self-sign` → `CERT_MODE=self`；`all.sh:73` 的 `ALL_CERT_MODE=real\|self\|none` | 片段 `certificate:`/`private-key:` + 客户端 `skip-cert-verify:`（自签 ⇔ openssl 的 issuer==subject） |

**按档位分开**（不适用的字段不出现；`data.require` 会写出该档位的 `reality`/`tls` 真值）：

| 协议名（`protocols`） | 落盘档位 `gen` | `field_keys` |
|---|---|---|
| `vless` | `vless-ws`（TLS+WS） | `port, enc, fp, self_sign` |
| `reality` | `reality`（VLESS+Reality） | `port, enc, dest, fp` |
| `hysteria2` | `hysteria2` | `port, self_sign` |
| `tuic` | `tuicv5` | `port, self_sign` |

gen 档位名也可以直接传（`--proto reality-grpc` / `xhttp-tls` / `xhttp-cdn` …），
字段表按同一套判据算：`xhttp-cdn` 这类 `tls=2`（CDN 只认真证书）的档位**不导出**
`self_sign`。

### 故意**不**导出的字段（`data.excluded` 里逐条带理由）

| 名字 | 为什么不导出 |
|---|---|
| `tls` | `--no-tls` 的真实语义是"跳过**所有**需要证书的协议"（`all.sh:836`、`2354-2356`），不是 listener 的 `tls: false`。已接通协议的 gen 行 `require-tls` 列全是 `1`/`2`，`tls=false` 只会让该档位被跳过（create 必失败）；仓库里也没有明文档位（`all.sh:2893` 的 `# 明文档 (无 TLS)` 是空注释）。导出一个只能用默认值的开关 = 撒谎。 |
| `cert` / `key` | mihomo 的证书**不是参数**：`CERTS_DIR=<root>/conf/certs` + `find_cert()`/`scan_certs()` 自动挑（按内容判证书/私钥、按归一化名字配对）。没有 `--cert`/`--key` 旗标，面板只能整体选 `self_sign`。 |
| `up` | hysteria2 服务端限速（Brutal）只有交互面板能设，未接 `--params`。 |
| `hop` | 端口跳变有两档（内核原生区间 / iptables DNAT），只接了原生区间（`port=a-b`）。 |

### 回读校验（为什么必须有）

mihomo 对**未知键静默忽略**、`mihomo -t` 照样通过。所以 `create` 在每个字段
写完后都回读**落盘文件本身**（片段 / 客户端产物 / merge 后的 `conf/config.yaml`
三处），任一条对不上就 `INTERNAL(1)` 并在 `data.verified.errors` 里指名是哪一条：

- `dest` → 片段 `reality-config.dest` 必须是 `<域名>:443` 且 `server-names` 含该域名，
  客户端 `sni` 必须等于它，merge 后 listener 的 `reality-config.dest` 必须一致；
- `fp` → 客户端产物的 `client-fingerprint` 必须等于请求值（这个键服务端片段里没有）；
- `self_sign` → 片段 `certificate:` 指向的证书必须真的自签（`openssl x509`
  的 issuer==subject），客户端 `skip-cert-verify` 必须与之一致（自签 true、真证书 false）。

## 6. PCC 侧的相关文档（改契约时一起看）

- `docs/engineering-knowledge/pcc/integration.md` §4 数据归属、§8 kctl 分发
- `vendor/kctl/README.md`（发布产物来历表，含 commit/sha256）
- `docs/PCC_CORE_CLI_V1_DESIGN.md`（schema 1 的原始设计）

---

## 7. 部署链路：内核改动怎么到达真机（**这条是实战踩过的坑**）

一个改动要真正在生产机上生效，取决于它属于**哪条分发链**。两条链完全独立：

| 改动位置 | 分发链 | 谁负责落到真机 |
|---|---|---|
| `kctl.sh`（仓库根） | **PCC 的 vendor** | PCC：`install.sh --mode server\|client\|update` → `server/pcc/kctldist.py dist` → `vendor/kctl/mihomo/kctl.sh` → manifest `install_dir`；**同时**内核安装器也会落一份（`install.sh` 的 `_kctl_install_from`、`src/lib/core_mgmt.sh` 的 `_m_kctl_install_from`） |
| `src/**`（面板、`src/conf/*.sh`、`src/lib/*`） | **内核安装器** | 只能靠内核自己的安装/更新链：`install.sh` 按 `src/manifest.txt` 逐条 fetch，或面板「安装/内核管理 → 更新脚本」。**PCC 的 vendor 里没有这些文件，PCC 不会、也不能下发它们** |

### 7.1 坑的完整形态

现象：PCC 侧一切正常（`capabilities` 说 `server.node.create: supported`），
点"创建节点"却立刻报参数错误。

根因链：

1. 你在内核仓库新增了一个协议档位（比如 `sudoku`），改了 `src/conf/all.sh`
   的 `ALL_GEN_IDS` 与生成器。
2. 你同步了 PCC 的 vendor：`bash scripts/sync_vendor_kctl.sh` → 真机上的
   `kctl.sh` 是新的。
3. 但真机上的 `$SRV_ROOT/src/conf/all.sh` **还是旧的** —— 它不走 vendor。
4. `kctl.sh` 的 `_m_node_gen_ids()` 以**部署机的 `all.sh` 为真源**
   （`M_NODE_PROTOS` 只是 `all.sh` 读不出来时的兜底副本）。
   旧 `all.sh` 里没有新 id → `server node create --proto sudoku` 直接
   `INVALID_ARGUMENT(2)`：「不支持的协议: sudoku（all.sh gen 名单: ...）」。

实测复现（临时根 + 一份旧 `all.sh`）：

```bash
# ALL_GEN_IDS="reality trojan" 的假根
SRV_ROOT=/tmp/fakeroot bash kctl.sh server node create --proto sudoku --json
# → {"ok":false,"code":"INVALID_ARGUMENT","message":"不支持的协议: sudoku（all.sh gen 名单: reality trojan）",...}
# 退出码 2
```

同理，`server node remove` 依赖真机上的 `src/conf/<Proto>.sh` 面板脚本
（删除只能走它们的菜单 3）——那些也**不在** vendor 里。

### 7.2 正确顺序（发版 checklist 的部署部分）

```
内核仓库改代码 → 提交/推送
        ↓
① PCC 同步 vendor：bash scripts/sync_vendor_kctl.sh      （只搬 kctl.sh）
② 内核安装器更新真机 src/：面板「安装/内核管理 → 更新脚本」，或重跑 install.sh
        ↓                                   ↑ 这一步 PCC 替你做不了
③ PCC 发版/下发：install.sh --mode update（把新 kctl.sh 落到安装根）
④ 真机自查：bash <安装根>/kctl.sh capabilities --json
            bash <安装根>/kctl.sh server node create --proto <新id> --json
```

**顺序不能反**：先下发 `kctl.sh`、后更新 `src/`，中间那段时间新能力"声明了但跑不了"。

### 7.3 `kctldist.py` 落地时做了什么（知道这些就不用猜为什么没生效）

- 目标目录**只用 manifest 解析**（`project.roles.<role>.install_dir`），不硬编码路径。
- 只往**真实存在**的安装目录放；目录不存在 = 该角色没装 → `skip-absent`。
- 目录存在但是空的 → `skip-empty`（视为没装）。
- sha256 相同 → `uptodate`，不刷 mtime；不同 → 先 `.bak-<epoch>` 再原子替换。
- 发布版过不了 `bash -n` → `skip-syntax`（**绝不落地**）。
- 任何失败都只是 warn：kctl 是可选通道，**不能让 PCC 安装失败**。

内核安装器那一侧的约定（`install.sh` 的 `_kctl_install_from`）：
原子落地（临时文件 + `mv`）、拉取失败**只 warn**、**绝不先删旧文件**
（半截文件比旧文件更糟）。

---

## 8. 排障速查

| 现象 | 先查 |
|---|---|
| PCC 显示"CLI 不可用" | `<安装根>` 下有没有 `kctl.sh`；`bash kctl.sh capabilities --json` 能不能出 JSON |
| 能力显示可用、命令报 `UNSUPPORTED(3)` | 该能力的 `reason`；`conf/config.d` 是否存在；`mihomo` 二进制在不在 |
| 刚更新完 kctl、界面还是旧能力 | 缓存 30s；或 `GET /api/kernels/cli?refresh=1` |
| 建节点报 `不支持的协议` | **部署机上 `src/conf/all.sh` 的 `ALL_GEN_IDS`**（不是仓库里的）→ §7 |
| 建节点报 `CONFLICT(4)` | 端口被占，或 `all.sh` 把端口换成了随机端口（`--port` 必须精确命中） |
| 删节点报 `UNSUPPORTED(3)` | 片段前缀是 `vmess-*` / `ss`：没有单协议面板脚本，只能走原生菜单 |
| 删节点报 `NOT_FOUND(4)` | `--name` 既不是片段名（`trojan-01[.yaml]`）也不是 listener tag |
| `server config validate` 报 `INVALID_CONFIG` | 看 `data.output_tail`（内核原文）；别去看 `validate.py`，那是另一道关 |
| `server nodes` 计数为 0 但节点确实在 | 已知问题：只数 `proxies`，不数 `listeners`（`MAINTAINER.md` 坑 3）；用 `status` 或 `node export` |
