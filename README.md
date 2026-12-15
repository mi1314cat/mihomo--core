# mihomo--core

> 文档索引：[`docs/PROJECT.md`](docs/PROJECT.md) 项目与安装 · [`docs/PCC-INTEGRATION.md`](docs/PCC-INTEGRATION.md) 与 PCC 的契约与部署链 · [`docs/MAINTAINER.md`](docs/MAINTAINER.md) 维护清单与已知坑

基于 [Mihomo Meta](https://github.com/MetaCubeX/mihomo) 的节点部署与分发面板。

服务端负责建节点、合并配置、发分享；客户端负责拉分享、导入节点、选组出网。
分享内容是 Mihomo 原生的订阅格式，客户端直接导入，不需要任何格式转换。

## 功能

**服务端**

- 九种协议建节点：VLESS + Reality、Trojan、Hysteria2、TUIC v5、AnyTLS、纯 VLESS、Snell、Mieru、Sudoku
- 节点按 `<协议>-<编号>.yaml` 分文件存放，改动后自动合并进主配置
- 每次改动走三道关：合并 → 严格字段校验 → `mihomo -t`，任一不过就整体回滚，不会带着坏配置重启
- 生成分享链接：可设有效期与拉取次数，支持随时禁用或重置 Token
- 拉取外部订阅并并入自己的分享体系
- 查看当前节点、分享内容、运行日志、系统信息

**客户端**

- 拉分享链接导入节点，自动转成 `proxy-provider`，新增节点不用改配置
- 区分一次性链接与永久订阅：前者只拉一次存本地，后者定时自动更新
- 节点分组（手动选择 / 自动测速）、延迟测试、一键测速全部节点
- 配置自检：严格字段校验 + 内核校验
- 内置 Web 面板，密钥保护

## 安装

```bash
bash <(curl -fsSL https://github.com/mi1314cat/mihomo--core/raw/refs/heads/main/install.sh)
```

按提示选择服务端、客户端或两者。也可以直接指定：

```bash
bash <(curl -fsSL .../install.sh) server
bash <(curl -fsSL .../install.sh) client
```

装好后：

```bash
bash /root/catmi/mihomo/src/server.sh          # 服务端
bash /root/catmi/mihomo-client/src/client.sh   # 客户端
```

### 面板更新

每次通过 `install.sh` 进面板时会自动比对 GitHub，有新版就静默更新，更新完
紧接着打开的面板就是新代码，不用重启。

- 连不上 GitHub 时只提示一句，照常用本地版本进面板
- 更新前把旧脚本备份到 `<安装目录>/backup/scripts-<时间戳>/`
- 更新后的脚本全部过一遍语法检查，不通过自动回滚
- 内容一致就跳过，不重复覆盖

面板里「安装 / 内核管理 → 更新脚本」是手动入口，更新完会问是否立即重新载入
面板。

> 直接 `bash src/server.sh` 进面板不会触发自动更新——那条命令不经过
> `install.sh`。要走自动更新，请从 `install.sh` 进。

### 无交互预设安装

安装根自带 `install-preset.sh` 与 `presets/`，一条命令按档位装一整套
（PCC / 终端 / CI 用）：

```bash
bash /root/catmi/mihomo/install-preset.sh --list-profiles
bash /root/catmi/mihomo/install-preset.sh --profile recommended --dry-run
bash /root/catmi/mihomo/install-preset.sh --profile recommended
bash /root/catmi/mihomo/install-preset.sh --profile full --cdn nginx
```

- 档位：`minimal`（最少能用）/ `recommended`（默认）/ `full`（每协议一档）；
  组合清单的唯一真源是 `presets/profiles.conf`，`-f 文件` 可临时追加自定义档。
- `--list-profiles` 只列不装；`--dry-run` 只打印计划、不落盘不重载；
  `--json` 时 stdout 只有一个 JSON 信封（人类日志全走 stderr）；`--cdn off|argo|nginx`
  选择 CDN 入口。
- `--profile` 与 `--preset` / `--proto` 互斥（一个装一整套，一个装单档）；全程不读 stdin。
- 终端面板对应入口：主菜单 `21`（按预设一键安装）。面板不硬编码档位名，交给脚本校验。

## 目录

```
服务端 /root/catmi/mihomo/
├── mihomo                  内核
├── install_info.env        环境变量 (UUID / 端口 / 密钥)
├── conf/
│   ├── config.yaml         主配置 (自动合并生成)
│   ├── config.d/           节点配置, 每协议一个文件
│   └── certs/              证书
├── out/                    节点分享内容
└── share/shares/           分享 Token 状态

客户端 /root/catmi/mihomo-client/
├── mihomo
├── conf/
│   ├── config.yaml         自动生成
│   └── providers/          每个订阅一个 provider
└── nodes/                  订阅来源记录
```

## 建节点

服务端面板里两种方式：

| 方式 | 位置 | 说明 |
|---|---|---|
| 逐个添加 | 添加节点 → 选协议 | 走向导，可选推荐档或逐项配置 |
| 一键全协议 | 添加节点 → 全协议一键生成 | 27 个档位（默认批次 18 个，含 Snell v4 + v6 / Mieru / Sudoku），端口自动顺延 |

**推荐档**：每个协议进向导后第一问就是推荐配置，一路回车 = 该协议最稳的一档。

- Reality（菜单第 1 项）—— 抗 DPI 最强，不需要证书
- VLESS / Trojan / Hysteria2 / TUIC / AnyTLS —— 需要证书或走 CDN

**REALITY 伪装域名**从 `One-click-script/domains.sh` 的域名池实时取，
取回后用真实内核握手验证一次，通不过就换下一个。只有域名池取不到时才
退回内置兜底名单（`REALITY_DESTS`，大厂域名）。

**Snell / Mieru / Sudoku** 走 Mihomo 原生 listener，不安装 snell-server / mita /
sudoku 等外部守护进程：

- Snell：v3/v4/v5/v6、UDP、reuse、obfs http/tls；v6 新增流量整形
  （mode default/unshaped/unsafe-raw，需内核 ≥ v1.19.34），全协议默认同时生成
  一个 v4 节点和一个 v6 节点
- Mieru：TCP/UDP、单端口或端口区间、users、multiplexing、handshake-mode
- Sudoku：UUID 共享密钥或 ED25519 密钥对（服务端公钥 / 客户端私钥）、
  AEAD、padding、table-type、custom-table(s)、HTTPMask、multiplex

三个协议都进入：独立协议面板、节点管理、全协议一键生成、服务端分享订阅、
客户端分享导入。字段与实测记录见 [`docs/SNELL-MIERU-SUDOKU.md`](docs/SNELL-MIERU-SUDOKU.md)。

**端口区间统一为 20000–29999**，手工添加和全协议生成都落在这个区间，
面板统计与实际监听一致。

## 质量检查

```bash
bash tools/check_all.sh    # 20 项: 语法 / 脱敏 / 函数可达 / 档位一致性等
```

新增协议档位或改菜单后跑一遍。涉及"菜单引用了不存在的档位 id"和
"推荐档宣传了脚本产不出的形态"这两类问题，关卡会自动拦下。

## 说明

- 内核版本、架构（x86_64 自动区分 v3 / compatible）与 arm64 适配由安装脚本处理
- 分享链接若包含 mTLS 客户端证书，私钥会随订阅下发，建议只用于一次性链接
- 外部依赖只剩证书签发走 acme.sh，其余脚本已全部本地化

## 许可

本项目脚本部分沿用原仓库许可；Mihomo Meta 内核遵循其上游许可。
