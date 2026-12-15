# 项目说明（PROJECT）

> 本文只回答"这是什么、东西在哪、怎么装、怎么测"。
> 对外契约见 [`PCC-INTEGRATION.md`](PCC-INTEGRATION.md)；日常维护的操作清单见
> [`MAINTAINER.md`](MAINTAINER.md)。

---

## 1. 这是什么项目

**它是一层跑在 Mihomo Meta 内核之上的部署与分发面板**，不是内核本体，也不是内核的分支。

- 仓库里**没有**任何 Mihomo 源码或子模块，只有 shell + python 脚本。
- 内核二进制由 `src/core_install.sh` 从官方 release 下载并事务化安装（带校验和/冒烟测试/失败回滚）。
- 本项目做的是：建节点 YAML 片段 → 合并成完整配置 → 严格校验 → `mihomo -t` → 重载 →
  生成分享/订阅产物 → 客户端导入。

与上游 `MetaCubeX/mihomo` 的耦合点只有三处，改动上游不需要动我们的代码：

| 耦合点 | 用在哪 | 文件 |
|---|---|---|
| YAML schema（listener 类型与字段） | 片段生成、字段白名单校验 | `src/conf/*.sh`、`src/lib/validate.py` |
| `mihomo -t -d <conf>` 能否加载 | 最后一道配置校验 | `src/lib/merge.py` 调用方、`kctl.sh server config validate` |
| `mihomo -v` 第一行 | 版本探测 | `src/lib/env.sh`、`kctl.sh` |

**上游新增一个协议 = 我们新增一个生成器 + 一条校验白名单**，不是改内核。
具体改动点见 [`MAINTAINER.md`](MAINTAINER.md) 场景 a。

一句话定位：**上游给"能跑什么"，我们给"怎么建、怎么校验、怎么回滚、怎么发出去"**。

---

## 2. 目录结构

仓库里**没有**顶层 `conf/`、`share/` —— 那两个是**部署之后**的运行时目录
（`$SRV_ROOT/conf`、`$SRV_ROOT/share`）。源码对应的是 `src/conf/`、`src/share/`。

```
mihomo--core/
├── install.sh          安装器入口（唯一入口，见 §3）
├── kctl.sh             给外部调用方（PCC）的 CLI 薄适配层（见 PCC-INTEGRATION.md）
├── install-preset.sh   无交互预设安装（profile 一整套；根目录分发条目）
├── presets/            预设真源：defaults.conf（默认值）/ profiles.conf（组合档）
├── src/                面板与库 —— 部署到 $SRV_ROOT/src/
│   ├── server.sh       服务端面板主入口（节点/协议/内核/分享）
│   ├── client.sh       客户端面板主入口（节点/分组/订阅/服务）
│   ├── core_install.sh 内核安装/更新（事务化 + 回滚）
│   ├── VERSION         版本号（内容哈希，见 §4）
│   ├── manifest.txt    分发清单（唯一真源；install.sh 读它决定下载什么）
│   ├── lib/            公共库：env / cert / cert_sync / cdn / dns / fw / preset /
│   │                   merge.py / validate.py / envtool.py / naming.py / ...
│   ├── conf/           协议生成器 —— "节点从哪来"的唯一真源
│   │   ├── all.sh      全协议一键生成（含 ALL_GEN_IDS 档位名单）
│   │   ├── Reality.sh VLESS.sh Trojan.sh hysteria2.sh TUIC.sh AnyTLS.sh
│   │   ├── Snell.sh Mieru.sh Sudoku.sh XRevise.sh
│   │   └── nginx_apply.py
│   └── share/          分享产物与订阅：share.sh / build_sub.py / share_client.py /
│                       lan_config.py / lan_server.py / link_check.py
├── tools/              仓库内机械校验与工具
│   ├── check_all.sh    一次跑完全部闸门（当前 20 项）
│   ├── check_*.sh      单项闸门（清单漂移/常量漂移/接线/菜单编号/脱敏/对角线...）
│   ├── check_preset_install.sh  install-preset 契约门禁（真机建节点再删；未装服务端自动跳过）
│   ├── git-hooks/pre-push  防"本地过期 main 把远端推回退"（见 §4）
│   ├── menu_drive.py   驱动交互菜单（PTY）
│   └── scrub.py        发布前脱敏
├── tests/              冒烟 / 回归 / 真机验收（见 §5）
└── docs/               本目录
```

`src/conf/*.sh` 的定位要说清：**每一个都是独立可跑的面板**（`bash src/conf/Trojan.sh`
进它的新增/查看/改端口/删除/重建/导出菜单），`all.sh` 是批量编排器。
`kctl.sh` 的建/删节点就是复用这些面板，不另写一套生成逻辑。

---

## 3. 安装与更新

### 3.1 入口

```bash
# 在线
bash <(curl -fsSL https://github.com/mi1314cat/mihomo--core/raw/refs/heads/main/install.sh)

# 带角色
bash install.sh server      # 服务端
bash install.sh client      # 客户端
```

安装根默认可覆盖：

| 变量 | 默认 | 含义 |
|---|---|---|
| `SRV_ROOT` | `/root/catmi/mihomo` | 服务端安装根 |
| `CLI_ROOT` | `/root/catmi/mihomo-client` | 客户端安装根 |

### 3.2 部署形态：哪些文件落到安装根

`install.sh` → `fetch_repo()` 按 **`src/manifest.txt`** 逐条 fetch（**不是** `git clone`，
只下发清单里的文件），再由 `src/core_install.sh` 落内核、建目录。

服务端 `$SRV_ROOT` 落地内容：

| 路径 | 来源 | 说明 |
|---|---|---|
| `mihomo` | `src/core_install.sh` | 内核二进制（含校验和/冒烟测试/失败回滚） |
| `install_info.env` | 面板首次运行生成 | UUID/端口/密钥等环境值 |
| `kctl.sh` | `manifest.txt` 的**根目录条目** | 原子落地（临时文件 + mv）；**拉取失败只 warn，绝不先删旧文件** |
| `src/**` | `manifest.txt` 逐条 | 面板与库；`chmod +x` 只对 `core_install.sh`/`server.sh`/`client.sh` |
| `conf/config.yaml` | 合并产物 | 由 `merge.py` 从片段生成，手工改动会被下次合并覆盖 |
| `conf/config.d/` | 协议生成器写入 | 节点片段，**每协议一个文件**，`config.d` 的存在是"装了服务端"的唯一硬标记 |
| `conf/certs/` | 证书逻辑写入 | 证书副本（真证书由 acme.sh 签发后同步至此） |
| `out/` | 生成阶段写入 | 分享/客户端产物 |
| `share/shares/` | 分享逻辑写入 | 分享 Token 台账 |
| `.fw-ports` | `src/lib/fw.sh` | 本程序登记的防火墙端口（卸载只回收这里登记过的） |
| `backup/scripts-<ts>/` | 自动更新前 | 旧脚本备份，更新后跑语法检查，不过自动回滚 |

客户端 `$CLI_ROOT` 同构，区别是：`conf/providers/`（每个订阅一个 provider 文件）、
`nodes/`、`subscriptions.json`，且**没有** `conf/config.d/`。

> `conf/config.d/` 是服务端布局的一票否决标记：`kctl.sh` 用它区分
> "服务端根"和"客户端根"，客户端根的 `conf/providers|nodes|subscriptions.json`
> 则是另一侧的判据。别在客户端根里手工建 `conf/config.d/`，那会让角色判定翻成服务端。

### 3.3 更新

三条路，行为不同，**先看清走的是哪条**：

| 方式 | 覆盖什么 | 触发 |
|---|---|---|
| 从 `install.sh` 进面板 | 比对 GitHub 上的 `src/VERSION`，有新版静默更新 `src/**` + `kctl.sh` | 每次 `bash install.sh` 之后自动 |
| 面板「安装 / 内核管理 → 更新脚本」 | 同上，手动入口；更新完问是否重新载入 | 面板内 |
| `MIHOMO_SKIP_IF_PRESENT=0 bash src/core_install.sh` | 只换内核二进制 | 面板菜单 4 / PCC 的 `core.update_kernel.batch` |

要点：

- 直接 `bash src/server.sh` 进面板**不会**触发自动更新（不经过 `install.sh`）。
- 更新只覆盖 `src/**` 和 `kctl.sh`，**不碰** `conf/`（节点与证书）。
- 更新前备份到 `<安装根>/backup/scripts-<时间戳>/`；更新后全部过 `bash -n`，不过就回滚。

---

## 4. 版本与分支约定

### 4.1 `src/VERSION`

`src/VERSION` 是**内容哈希**，不是 commit 号：`tools/git-hooks/pre-push` 把
`src/manifest.txt` 里列出的文件内容拼接后取 `sha1` 前 12 位写进去。

- 为什么：版本号的用途是回答"我这台机器的脚本是不是最新的"。用 commit 号的话，
  改一行 README 也会让所有机器提示有更新。
- 代价（自指）：内容哈希在**推送之后**才算最终值，所以推完还要再补一个
  `chore: 更新版本号 xxxx` 提交。这是设计上的固有成本，不是 bug。
- 别手改 `src/VERSION` 然后提交后又改内容 —— 钩子会重算，手改的值没有意义。

### 4.2 `main` 与 `refactor/v2`：**现在已分叉，别再按旧约定操作**

历史约定（写在 `tools/git-hooks/pre-push` 里）是"两条分支内容完全一致，推完
`refactor/v2` 再推 `main`"。**这个前提今天已经不成立**：

| 事实 | 值 |
|---|---|
| merge base | `bd0240a` |
| `refactor/v2` 独有提交 | **192** 个（`git rev-list --count main..refactor/v2`） |
| `main` 独有提交 | **224** 个（`git rev-list --count refactor/v2..main`） |
| 当前检出分支 | 不是这两条（工作区在一条 `pcc/*` 功能分支上） |

**这意味什么（如实说）**：

1. `pre-push` 钩子的判据是"本地 `main` 必须等于 `refactor/v2` 才允许推 `main`"。
   分叉之后这条永远不成立 → **任何 `git push origin main` 都会被拒**。
2. 钩子要防的那个坑本身仍然真实存在：本地 `main` 一旦落后，`git push origin main`
   会把远端 main 推回退，而 git 只报一句 `forced update`、**退出码为 0**，看着像成功
   （历史上踩过三次）。
3. 所以现在不能简单删钩子，也不能直接 `git branch -f main refactor/v2`
   （那会丢掉 main 独有的 224 个提交）。

**建议（按优先级）**：

1. **先定一条发布分支**。二选一，别继续双头：
   - 选 `main` 为唯一发布分支：把 `refactor/v2` 里还有价值的东西 rebase/挑拣过来，
     然后把 `refactor/v2` 冻结（或改名 `archive/refactor-v2`）不再推。
   - 选 `refactor/v2` 为发布分支：把 `main` 独有提交合并进去，之后只推 `refactor/v2`，
     `main` 只做"快进到 `refactor/v2`"。
2. 收敛之后**改钩子判据**：目标应改为"拒绝非快进推送 `main`"
   （`git merge-base --is-ancestor <remote_sha> <local_sha>`），而不是
   "本地 main == 本地 refactor/v2"。现在的判据把"分支内容相等"当成了"没有回退"
   的充要条件，分叉后两者不再等价。
3. 收敛完成前，**不要**从这条仓库直接推 `main`；要发版就推目标发布分支的显式 refspec。

---

## 5. 跑什么测试

### 5.1 干净 HEAD 上就能过（无系统依赖）

| 命令 | 覆盖 | 干净 HEAD 实测 |
|---|---|---|
| `bash tools/check_all.sh` | 20 项机械闸门 | **19/20 通过**，见 5.3 |
| `bash tests/test_env.sh` | `env.sh` 读写 + 注入防护 | 通过（rc 0） |
| `bash tests/test_addr_family.sh` | 产物地址族改写 20 项 | 通过（rc 0） |

单项闸门也可以单独跑（失败时输出更清楚）：
`bash tools/check_manifest.sh`、`check_mirrors.sh`、`check_wiring.sh`、
`check_menu_ids.sh`、`check_yaml_guard.sh`、`check_interfaces.sh`、
`check_pipe_early.sh`、`check_naming.sh`、`check_share_products.sh`、`check_diagonal.sh`、
`check_called_defined.sh`。

其中「预设安装契约」是**可选层**：`check_all.sh` 只在检测到已安装的服务端
（`$KERNEL_ROOT`，默认 `/root/catmi/mihomo`，含 `kctl.sh` 与 `conf/config.d`）时才跑
`tools/check_preset_install.sh`，开发工作站/CI 上明确跳过、不算失败。

### 5.2 干净 HEAD 上**必然失败**（环境依赖，不是回归）

这些脚本的写法就是"在真机上跑"，需要真安装根 / systemd / 真内核 / 真网络。
在 CI、容器、或干净 checkout 上跑，失败**不代表代码坏了**：

| 脚本 | 依赖什么 | 干净 HEAD 上的实际表现 |
|---|---|---|
| `tests/test_server.sh` | `SRV_ROOT=/root/catmi/mihomo` 真安装 + **systemd 为 PID 1**；会 `cp` 生产配置到 `/tmp/server_backup` | 走到状态检查即失败：`System has not been booted with systemd as init system (PID 1)` |
| `tests/test_share.sh` | `$ROOT/share/share_server.py`（分享服务本体**不在本仓库**，走独立 share-service）+ 端口 9443 监听 | `/status` 与每次拉取都返回 `000`（连接不上） |
| `tests/test_share_concurrency.sh` | 同上，8 并发抢 1 次额度 | `200 成功: 0 410 用尽: 0 used_count: 0` → 报"超发"（实际是服务没起来） |
| `tests/test_protocols.py` | **必须带参数**：`<secret文件或config.yaml> <控制器地址> <mixed端口>`；还需要客户端真出网 | 无参直接 `IndexError: list index out of range`（`sys.argv[1]`） |
| `tests/test_client.sh` | 真客户端根 + 内核 + 出网；`SRC` 默认 `/root/catmi/mihomo-core/src`（**与实际安装根不符**，需 `SRC=` 覆盖） | 找不到路径/内核即失败 |
| `tests/test_client_lan.sh` | 真客户端机 + `CLI_ROOT=/root/catmi/mihomo-client` | 同上 |
| `tools/check_preset_install.sh` | 已安装的服务端（`kctl.sh` + `conf/config.d`）；会真建测试节点再删，需要真内核/重载 | 退出码 2：找不到 `kctl.sh`（这台机器没装服务端？） |

### 5.3 当前 HEAD 上的一条真实红灯

`bash tools/check_all.sh` 在干净 HEAD（`850eb9f`）上 **1/20 未通过**（预置安装契约层自动跳过）：

```
▸ 管道早退  ❌
    ❌ pipefail 脚本里的早退管道会让上游吃 SIGPIPE(141): 有 -e 就随机猝死, 没有就判断反:
         kctl.sh:893
```

位置是 `kctl.sh` 的 `_m_node_gen_ids()`：

```bash
ids="$(sed -n 's/^ALL_GEN_IDS="\([^"]*\)".*/\1/p' "$allsh" | head -1)"
```

`set -o pipefail` 下 `head -1` 提前关管道会让 `sed` 收到 SIGPIPE（141）。
当前脚本只有 `set -u` + `pipefail`、没有 `set -e`，所以不会猝死，最坏是 `ids` 为空
而回落到 `M_NODE_PROTOS` 兜底 —— **行为上还能接受，但闸门该绿**。
修法：`ids="$(sed -n ... "$allsh")"; ids="${ids%%$'\n'*}"`（先读完再取第一行）。

### 5.4 探针脚本（不是断言式测试）

下面这些是**探测当前环境**的工具，输出用于人判断，别当测试套件跑：
`tests/check_ports.py`（核对端口是否真在听）、`probe_listeners.py`（内核支持哪些
listener 类型）、`probe_matrix.py`、`probe_protos.py`、`probe_templates.py`、
`verify_sub.py`。它们多数默认指向 `/root/catmi/mihomo/mihomo`，需要真内核。
