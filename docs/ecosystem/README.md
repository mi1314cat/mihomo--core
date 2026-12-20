# mihomo-core 生态说明

> 本文梳理 `mihomo--core` 在 PCC 生态中的角色、目录/子模块边界、与 PCC 的关系，以及可被其他组件复用的共用能力。
> 示例值一律使用 `example.com` / `198.51.100.10` / `<占位符>`，不包含真实凭据。

## 1. 角色定位

`mihomo--core` 是 **Mihomo Meta 内核的服务端/客户端封装层**，不是内核本体，也不是内核分支。

它负责：

- 节点生成（按协议/档位生成 listener 片段）
- 配置合并与校验（片段 -> 主配置 -> `mihomo -t`）
- 服务生命周期管理（安装/更新/启停/状态）
- 分享与订阅产物生成（服务端导出、客户端导入）
- 证书/CDN/端口等部署配套能力
- 对外暴露稳定的机器接口（`kctl.sh`，JSON 信封）

它不负责：

- PCC 面板 UI / 业务编排（由 PCC 负责）
- Mihomo 内核源码本身（由上游 release 提供）
- 统一防火墙后端实现（由 catSafety 负责；本项目只做端口意图联动）

## 2. 目录 / 子模块

仓库源码（部署时由 `src/manifest.txt` 分发到安装根）：

```text
mihomo--core/
├── install.sh              # 安装器入口（服务端/客户端）
├── install-preset.sh       # 无交互预设安装入口（profile / preset / --json）
├── kctl.sh                 # 机器接口薄适配层（PCC 唯一契约）
├── presets/                # 预设真源
│   ├── defaults.conf       # 默认值（KV）
│   └── profiles.conf       # 组合档位（minimal/recommended/full/...）
├── src/
│   ├── server.sh           # 服务端面板入口
│   ├── client.sh           # 客户端面板入口
│   ├── core_install.sh     # 内核下载/校验/事务化安装/回滚
│   ├── VERSION             # 版本标识（内容哈希）
│   ├── manifest.txt        # 分发清单（安装器唯一真源）
│   ├── conf/               # 协议/档位生成器（节点从哪来）
│   │   ├── all.sh          # 全协议/批量编排，ALL_GEN_IDS 真源
│   │   ├── Reality.sh ...  # 各协议独立面板/生成器
│   │   └── nginx_apply.py  # Nginx 回源/应用辅助
│   ├── lib/                # 公共库
│   │   ├── env.sh          # 环境/路径/内核探测
│   │   ├── merge.py        # 片段合并
│   │   ├── validate.py     # 严格字段校验
│   │   ├── fw.sh           # 端口放行/回收（本地登记表 + catSafety 联动）
│   │   ├── cert*.sh/.py    # 证书签发/同步/预检
│   │   ├── cdn.sh          # CDN/Argo/Nginx 入口编排
│   │   ├── dns*.sh/.py     # DNS 辅助
│   │   ├── preset.sh       # 预设读取
│   │   ├── naming*.py      # 命名/迁移
│   │   ├── portcheck.sh    # 端口检查
│   │   └── ...
│   └── share/              # 分享/订阅产物
│       ├── share.sh        # 服务端分享入口
│       ├── share_client.py # 客户端分享/导入逻辑
│       ├── build_sub.py    # 订阅构建
│       ├── lan_*.py        # LAN 分发
│       └── link_check.py   # 链接检查
├── tools/                  # 离线检查/门禁/辅助工具
├── tests/                  # 冒烟/回归测试
└── docs/                   # 项目/PCC/维护/协议文档
```

运行时（安装后，非仓库内）典型路径：

```text
$SRV_ROOT/
├── mihomo                  # 内核二进制
├── install_info.env        # 环境值（UUID/端口/密钥等）
├── conf/config.yaml        # 合并后的主配置
├── conf/config.d/*.yaml    # 节点片段（每协议/节点一个文件）
├── conf/certs/             # 证书
├── out/                    # 分享/客户端产物
├── share/shares/           # 分享 Token 状态
└── .fw-ports               # 本面板登记的防火墙端口
```

## 3. 与 PCC 的关系

PCC 与 `mihomo--core` 的契约边界是 **`kctl.sh`**（单文件、薄适配层、`schema=1` JSON 信封）。

```text
PCC (编排/UI/业务)
  -> bash <kctl> ... --json
     -> 参数校验 / 调已有脚本 / 读已有产物
        -> src/conf/*.sh / src/lib/* / src/share/* / mihomo -t / systemctl
```

约束：

- PCC 只调用 `kctl.sh`，不直接读写本项目配置文件，不自行拼节点 YAML。
- `kctl.sh` 不重写业务逻辑，只适配已有能力。
- `capabilities` 必须如实反映当前部署机真实能力（不撒谎）；不支持的能力返回明确错误码。
- `--json` 输出必须是单行可解析 JSON；日志/提示走 stderr。
- 部署机上的 `kctl.sh`/`src/conf/all.sh`/`src/VERSION` 决定真实能力；仓库代码与部署机不同步时，以部署机实际文件为准（排查见 PCC 集成文档）。

PCC 典型调用：

| 动作 | kctl 命令 |
|---|---|
| 探测版本/能力 | `version --json` / `capabilities --json` |
| 状态 | `status --json` / `service status --json` |
| 建节点 | `server node create --proto <gen-id> [--port N] [--domain D] [--params ...] --json` |
| 删节点 | `server node remove --name <片段名|tag> --json` |
| 导出/校验 | `server node export --json` / `server config validate --json` |
| 客户端订阅 | `client list/import/remove/check/apply --json` |

## 4. 共用功能

### 4.1 Schema / 字段校验

- `src/lib/validate.py`：严格字段白名单校验；未知键按策略处理，防止“写了但内核静默忽略”。
- `src/lib/merge.py`：合并 `conf/config.d/*.yaml` 片段为主配置。
- 关键原则：不能只信 `mihomo -t` 或写入成功；新字段必须回读落盘 YAML 校验。

### 4.2 kctl（机器接口）

- 入口：`kctl.sh`。
- 输出：统一信封 `{ok,code,message,data,meta:{schema:1,...}}`。
- 退出码：`0/1/2/3/4/5/6/7/8`（按命令语义区分，见 kctl 头部注释）。
- 能力发现：`capabilities` 暴露命令支持、协议/档位、前缀等；PCC 侧有短 TTL 缓存。

### 4.3 Share / 订阅

- 服务端分享：`src/share/share.sh`、`src/share/build_sub.py`，产物在 `out/`、状态在 `share/shares/`。
- 客户端导入：`src/share/share_client.py`，将订阅转为 provider/节点配置。
- LAN 分发：`src/share/lan_config.py`、`src/share/lan_server.py`、`src/lib/lan_dispatch.sh`。
- 链接检查：`src/share/link_check.py`。

### 4.4 证书

- `src/lib/cert.sh`：证书申请/安装流程（acme.sh 外部依赖）。
- `src/lib/cert_sync.sh`：证书同步到运行目录。
- `src/lib/cert_preflight.py`：证书前置检查。
- 证书供 TLS 类协议（Trojan/Hysteria2/TUIC/AnyTLS/部分 VLESS/XHTTP 档位）和 Nginx/CDN 回源使用。

### 4.5 Argo / CDN / Nginx

- `src/lib/cdn.sh`：CDN/回源相关编排入口。
- `src/conf/nginx_apply.py`：Nginx 配置应用辅助。
- Argo/Nginx 属于“入口/回源”层：对外入口域名与节点监听地址/端口分离；回源档位通常可配合 loopback tier。
- install-preset 支持 `--cdn off|argo|nginx` 选择入口策略（具体能力以部署机脚本为准）。

### 4.6 端口与防火墙

- `src/lib/portcheck.sh`：端口可用性检查。
- `src/lib/fw.sh`：端口放行/回收的本地封装。
  - 本地登记表：`.fw-ports`（本面板放行过的端口）与 `.fw-closed-ports`（主动关闭记录）。
  - 安全闸门：不在登记表不关；sshd 实测监听端口不关；系统常用端口不关；不写死 SSH 端口。
  - catSafety 联动：检测 `command -v catSafety` 或 `/opt/catSafety/api.sh`。
    - 存在：调用 `catSafety port open/close mihomo <port>/<proto> --family both`（owner=`mihomo`，tcp+udp），由 catSafety 统一后端/账本/审计。
    - 不存在：走原有内置 iptables 兼容逻辑，并给一次不阻断提示。
    - catSafety 已安装但调用失败：输出清晰警告，不静默改写 iptables 造成双规则源。
- 端口区间（如 Mieru `port: "a-b"`）按原生端口区间处理，不用 iptables DNAT 绕。

### 4.7 生成器（协议/档位）

- 真源：`src/conf/all.sh` 的 `ALL_GEN_IDS`（当前 28 个档位）。
- 协议面板：`src/conf/*.sh`（Reality/VLESS/Trojan/Hysteria2/TUIC/AnyTLS/Snell/Mieru/Sudoku/XRevise 等）。
- `--proto` 同时接受协议名与 gen 档位名；真实落盘形态以回执/落盘 YAML 为准。
- 预设安装：`presets/profiles.conf` 按档位组合，`install-preset.sh` 负责无交互编排并输出 JSON 回执。

## 5. 变更注意事项

- 改 kctl 命令/回执形状前先评估 PCC 兼容性（属于公共接口）。
- 改协议字段时同步更新生成器、校验白名单、回读校验与测试。
- 不在示例/文档/日志中写入真实 IP、域名、token、凭据。
- 防火墙联动保持“catSafety 优先、无 catSafety 兼容、失败清晰告警”的边界。
