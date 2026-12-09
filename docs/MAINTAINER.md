# 维护手册（MAINTAINER）

> "以后要改它的时候看哪几行"。
> 每条都按 **改哪个文件 → 改完跑什么 → 怎么验证** 三格写，不写"注意质量"这种空话。
> 起步先读 [`PROJECT.md`](PROJECT.md)（结构/安装/分支）与
> [`PCC-INTEGRATION.md`](PCC-INTEGRATION.md)（对外契约/部署链）。

通用前置（后面每节都会引用）：

```bash
# 一次跑完全部机械闸门（19 项，约 1-2 分钟）
bash tools/check_all.sh
```

> 当前基线：干净 HEAD（`4606c81` + 本轮三处修复，未提交）= **19/19 全绿**。
> 三处已修的旧账：`管道早退`（`kctl.sh` 的 `sed | head -1` 换成 `awk`）、
> `kctl server nodes` 不数 `listeners:`、`pre-push` 判据失效。
> 改完你自己的东西之后，红灯**不应该变多**。

---

## a. 上游新增一个协议

"上游新增"= Mihomo 新增了一种 listener 类型（比如又出了一个 `foo`）。
**不改内核代码**，只加生成器和校验。

### a.1 改哪里

| 顺序 | 文件 | 改什么 | 漏了会怎样 |
|---|---|---|---|
| 1 | `src/conf/<Proto>.sh` | 新建单协议面板（照 `src/conf/Snell.sh` 抄结构）：`BASH_SOURCE` 守卫、带 `add` 参数直接进新增向导、菜单含 `3) 删除配置`（`delete_config`）、改完走 `m_sync_reload` | 没有面板 = 只能靠 `all.sh` 批量建，`kctl server node remove` 也删不掉它（删除只能走面板菜单 3） |
| 2 | `src/conf/all.sh` | `ALL_GEN_IDS`（约 614 行）追加 gen-id；再加生成分支（照现有 `_gen_xxx`）；端口走统一区间分配 | gen-id 不在名单 → 菜单选不到、`kctl ... --proto` 直接 `INVALID_ARGUMENT` |
| 3 | `src/lib/validate.py` | 新 listener 的**字段白名单**（按方向分键集） | 拦不住"看起来生成了但内核永远连不上"的组合；或者反过来把合法字段当非法 |
| 4 | `src/server.sh` | 「添加节点」菜单加一项；若属于某个批量档位，同步 `BATCH_PROTO_ONLY`（约 204 行） | `check_menu_ids.sh` / `档位 id 一致` 两道闸门会拦下 |
| 5 | `src/lib/preset.sh` | 若要提供推荐档 | `预置不越权` 闸门会拦（预置表不许宣传脚本产不出的形态） |
| 6 | `src/manifest.txt` | 新增的文件必须列进去（**唯一真源**） | `check_manifest.sh` 拦；不拦的后果是全新安装缺文件、面板启动瞬间报错一闪而过 |
| 7 | `kctl.sh` | ① `M_NODE_PROTOS`（约 868 行）兜底副本；② `_m_node_del_script` 加映射（要支持 remove 的话）；③ `_m_node_gate_env`（生成器默认关闭时需要显式开关） | create 在"`all.sh` 读不出来"的机器上不认这个 id；remove 报 `UNSUPPORTED` |
| 8 | PCC `manifests/projects/mihomo.json` | `roles.*.protocols` / `protocols.*`（展示层） | 只是 UI 不展示，不影响功能 |

> **不要**为了让 `kctl` 认识新 id 而去改 `M_NODE_PROTOS` 就算完事：
> `_m_node_gen_ids()` 的**真源是部署机上的 `all.sh`**，兜底副本只在读不出 `all.sh` 时生效。
> 见 `PCC-INTEGRATION.md` §7。

### a.2 跑什么

```bash
bash tools/check_all.sh                 # 应有：清单漂移 / 档位 id 一致 / 预置不越权 / 语法 全绿
bash -n src/conf/<Proto>.sh
python3 -m py_compile src/lib/validate.py
```

### a.3 怎么验证

```bash
# 1) 名单真的进去了（读的是部署机/工作树里的 all.sh）
bash kctl.sh server node create --proto <gen-id> --json   # 参数层不再报"不支持的协议"

# 2) 生成器真的能产出一个片段（真机，会写文件并重载）
SRV_ROOT=/root/catmi/mihomo bash src/conf/all.sh --only <gen-id> --quick --self-sign
ls /root/catmi/mihomo/conf/config.d/                    # 应出现 <proto>-NN.yaml
grep -c "name:" /root/catmi/mihomo/conf/config.yaml     # 合并进去了

# 3) 三道关都过：合并 → 字段校验 → 内核
bash kctl.sh server config validate --json              # ok:true
bash kctl.sh server node export --json                  # 片段能被读出来、且不含凭据
```

---

## b. 新增 / 修改一个 `kctl.sh` 能力

### b.1 改哪里（**四处必须一起动**）

| # | 位置 | 要求 |
|---|---|---|
| 1 | `cmd_<xxx>()` | 实现：参数校验 → 调本项目已有脚本/读已有产物 → 出 JSON。**不许**在 kctl 里重新实现协议生成/合并/证书 |
| 2 | 文件头用法注释 + 分发 `case`（`kctl.sh` 末尾） | 两条都要加，否则调用方看见帮助里没有、敲了报"未知命令" |
| 3 | `cmd_capabilities()` 的 `commands{...}` | `supported` 的判据必须与命令里**第一道真实闸门是同一个布尔/同一个函数**（例：`v_ok = has_configd and has_bin`，命令里也是这两条）。不允许"能力表 true、命令回 UNSUPPORTED" |
| 4 | `_need_value` 守卫 | 每个"键 + 值"分支必须过它（`--url` 是最后一个参数时的死循环就是漏了这个） |

硬性约定：

- `--json` 必须在**任何可能失败的逻辑之前**解析（现在是 `kctl.sh` 顶部的预扫）。
- 失败一律走 `_json_fail <CODE> <msg> <data|null> <exit>`；成功走 `emit <json> <message>`。
- 非 `--json` 模式人读输出、`--json` 模式单行 JSON，**两者退出码必须一致**。
- 能力不可用时，`reason` 要与命令真正拒绝时的原因**同一句话**（用同一个函数，
  别写第二份，参考 `_client_unavailable_reason`）。

### b.2 跑什么

```bash
bash tools/check_all.sh          # shell 语法名单里含 kctl.sh；幽灵函数/调用有定义也会扫
bash -n kctl.sh
```

### b.3 怎么验证（**关键是"两个环境都说真话"**）

```bash
# 1) 没装的空根：能力必须 false + reason，命令必须 UNSUPPORTED(3)
SRV_ROOT=$(mktemp -d) bash kctl.sh capabilities --json | python3 -c '
import json,sys; d=json.load(sys.stdin)["data"]["commands"]
print({k:v for k,v in d.items() if k.startswith("server.")})'
SRV_ROOT=$(mktemp -d) bash kctl.sh server config validate --json; echo "rc=$?"   # 期望 3

# 2) 最小可用的假根（有 config.d、无二进制）：supported 与命令结论一致性
R=$(mktemp -d); mkdir -p "$R/conf/config.d" "$R/src/conf"
SRV_ROOT="$R" bash kctl.sh capabilities --json     # validate 应 false（缺二进制），export 视 PyYAML
SRV_ROOT="$R" bash kctl.sh server config validate --json; echo "rc=$?"

# 3) 真机：能力表与命令逐个对一遍，不许有"表 true 命令 3"
bash kctl.sh capabilities --json
bash kctl.sh status --json
```

> 已知历史欠账：`server.node.create` / `server.node.remove` 的 `supported` 是**恒 true**，
> 但命令在"无 `conf/config.d`"时回 `UNSUPPORTED(3)`。要修就按上面的同源原则改成
> `(config.d 存在 && all.sh 存在)`。

---

## c. 修改交互菜单文案 / 流程

### c.1 改哪里

| 界面 | 文件 |
|---|---|
| 服务端主菜单、节点管理、内核管理 | `src/server.sh`（`status_block` 输出走 **stderr**，别改成 stdout —— 会污染 `$(...)` 捕获） |
| 客户端主菜单、订阅、分组 | `src/client.sh` |
| 单协议面板（新增/查看/改端口/删除/重建/导出） | `src/conf/<Proto>.sh` |
| 全协议批量 | `src/conf/all.sh` |
| UI 原语（颜色/标题/菜单/消息分级） | `src/lib/ui.sh`（**唯一来源**，不要在别的文件里重写颜色常量） |
| 进度/暂停 | `src/lib/ui.sh` 的 `pause`；`src/server.sh` 有一份本地覆盖（EOF 时 `return 1` 而不是 `exit`），改动两边要一起看 |

### c.2 跑什么（哪个闸门会挡你）

| 闸门 | 挡什么 |
|---|---|
| `tools/check_menu_ids.sh` | 菜单标签编号与 `case` 分支号错位（历史上"4) 重启"真跑的是"状态"） |
| `tools/check_wiring.sh` | 定义了但没接进调用链 |
| `幽灵函数` / `孤立菜单`（在 `check_all.sh` 里） | `*_menu()` 零调用点 = 用户根本进不去（`cdn_menu` 曾整块够不到） |
| `tools/check_called_defined.sh` | 调了但全仓库没有定义（`extract_cert_domain` vs `cert_extract_domain`，静默失败） |
| `tools/check_pipe_early.sh` | `set -o pipefail` 脚本里的 `| head`（有 `-e` 随机猝死、没有就判断反） |
| `tools/check_yaml_guard.sh` | 从 YAML 取值时的守卫 |
| `tools/check_interfaces.sh` | 调用方 vs 生产者的接口/字段数 |
| `tools/check_share_products.sh` | 分享产物能不能真的生成、链接端口与监听是否自洽 |

```bash
bash tools/check_all.sh
bash tests/test_env.sh          # 5 秒；env.sh 读写与注入防护
bash tests/test_addr_family.sh  # 10 秒；产物地址族改写 20 项
```

### c.3 怎么验证（真机）

```bash
# 驱动交互菜单：按"看到什么 → 回什么"写规则，不靠 sleep 猜时序
bash tools/menu_drive.py /tmp/menu.log <<'RULES'
请选择	3\n
按回车继续	\n
RULES
cat /tmp/menu.log     # 没被规则接住的提示会原样留在日志里，用它补规则
```

改完菜单**至少手走一遍**：进入 → 目标项 → 返回主菜单 → 退出（用 `0`），
确认没有多问一个问题、也没有漏问（`case` 缺分支时会直接吃掉下一次输入）。

---

## d. 发版流程

顺序不能乱。**第 3 步和第 4 步是两个不同的发布物**，漏一个就出现"PCC 界面支持、
真机跑不了"。

```bash
# 0) 脱敏 + 全绿（scrub 是闸门的一部分，check_all 里会跑 --check）
python3 tools/scrub.py
bash tools/check_all.sh

# 1) 提交（一句话说清改了什么、为什么）
git add -A && git commit -m "feat(...): ..."

# 2) 推内核仓库（顺序敏感：pre-push 会重算并写入 src/VERSION）
git push origin HEAD:refs/heads/refactor/v2
git push origin HEAD:refs/heads/main        # ⚠ 见"已知坑 1"，当前会被拒

# 3) 同步 PCC 的 vendor/kctl（只搬 kctl.sh，原样复制，绝不改内容）
cd /root/deepseek/pcc/proxy-control-center
bash scripts/sync_vendor_kctl.sh            # 内核仓库工作树脏 → 直接拒绝
#   会：复制 vendor/kctl/mihomo/kctl.sh、重写 vendor/kctl/sources.json（commit/sha256/bytes）
#   不会：改 vendor/kctl/README.md 第 2 节的表 —— 那行要**人**去更新

# 4) 内核安装器更新真机 src/（vendor 里没有 src/conf，PCC 下发不了）
#    真机上：面板「安装/内核管理 → 更新脚本」，或重跑 install.sh

# 5) PCC 发版 / 下发：install.sh --mode update（把新 kctl.sh 落到安装根）
#    kctldist 只往**存在**的安装目录放；sha 不同先 .bak-<epoch> 再原子替换

# 6) RN 验（真机，不是本地）
ssh <测试机> 'bash /root/catmi/mihomo/kctl.sh capabilities --json'   # 看 schema/能力/版本
ssh <测试机> 'bash /root/catmi/mihomo/kctl.sh server node export --json'  # 只读、无凭据
#   然后在 PCC 上点一次"创建节点（无终端）"和"删除节点（无终端）"
```

发版后自查（30 秒内能看出漏了哪步）：

| 检查 | 说明 |
|---|---|
| `meta.project_version` 变新了 | 内核侧 `src/VERSION` 已到真机 |
| `kctl.sh` 的 sha256 与 `vendor/kctl/sources.json` 一致 | PCC 侧已对齐 |
| `--proto <新id>` 不报"不支持的协议" | 真机 `src/conf/all.sh` 也到了（第 4 步没漏） |

---

## 已知坑

### 坑 1：`pre-push` 为什么要拦 `main`（判据已换成**快进安全**）

它防的是这个坑（**实际踩了三次**）：本地 `main` 停在旧位置时执行
`git push origin main`，推的是**过期的本地 main**，远端 main 直接倒退；
而 git 只报一句 `forced update`、**退出码 0**，看起来像成功。

旧判据「本地 `main` 必须等于本地 `refactor/v2`」**已作废**（坑 2：两分支分叉
192/224，等式永远为假 → 钩子拒掉所有 `main` 推送，成了路障）。现在的判据
**只看快进关系，不看是哪条分支**：

| 推 `refs/heads/main` 时 | 结果 |
|---|---|
| 远端 main 不存在（`remote_sha` 全 0） | **放行**（首次推送） |
| 远端 main 是本地待推提交的祖先 | **放行**（快进，不丢远端任何提交） |
| 不是祖先（会**回退/强推**） | **拒绝**，打印"请先合并/对齐" |
| 删除远端 main（`local_sha` 全 0） | **拒绝**（同样是丢远端提交） |
| 本地没有远端那个提交对象（没 fetch 到） | **拒绝**（无法证明快进，fail closed，提示先 `git fetch`） |

要发版而本地落后时，正确做法是**先把远端合进来**，让远端提交成为祖先：

```bash
git fetch origin main && git merge origin/main   # 解决冲突后
git push origin main
```

分叉收敛（如 `main` 与 `refactor/v2`）也走同一条路：先 `git merge`，快进判据
自然成立。**再没有"必须用 `--force` refspec"这种绕法** —— 强推会被钩子拒。

判据实现只有一份：**`tools/prepush_check.sh`**（`hook` / `install` / `check` /
`selftest` 四个模式）。`tools/git-hooks/pre-push` 只是一层薄包装（转给实现），
所以改判据只改 `prepush_check.sh`，已安装的钩子不用重装。钩子可由
`tools/prepush_check.sh` **安装/校验**：

```bash
bash tools/prepush_check.sh install    # 装到 .git/hooks/pre-push（cp 包装 + chmod）
bash tools/prepush_check.sh check      # 校验"已安装、可执行、未过期"（check_all 闸门）
bash tools/prepush_check.sh selftest   # 临时 git 仓库跑：首次/快进/回退/删分支四条路径
```

`check_all.sh` 的 `pre-push 钩子` 闸门已改为转调 `check`。新 clone 的机器上
钩子是缺的，闸门红一次就是提醒你装；`selftest` 是判据本身的回归测试（不碰网络、
不碰真实仓库）。

### 坑 2：`refactor/v2` 与 `main` 已分叉 192 / 224（判据已改，分叉不再是阻塞）

| 事实 | 值 |
|---|---|
| merge base | `bd0240a` |
| `refactor/v2` 独有 | 192 个提交 |
| `main` 独有 | 224 个提交 |

旧判据（"两者相等"）在分叉下永远为假，于是 `git push origin main` 必被拒。
现在钩子已改成快进判据（坑 1），**分叉本身不再阻塞推送** —— 阻塞解除的方式
是把远端 main 合进本地，而不是对齐分支。

仍然成立的一条：`git branch -f main refactor/v2` 会丢掉 main 独有的 224 个提交，
**别再这么做**；要么 `git merge`，要么保留 `main` 的历史。

**建议**：先定一条发布分支（推荐 `main`），把另一条上有价值的东西挑过来，
然后把 `refactor/v2` 冻结。

### 坑 3：`kctl server nodes` 曾对纯 listener 片段计数为 **0**（已修）

服务端节点片段用的是 `listeners:`（`src/conf/*.sh` 生成的都是这个结构），
而 `cmd_server_nodes()` 原来只读 `doc.get("proxies")` → 真实安装上 `node_count`
恒为 0（`status` / `node export` 都对，只有它错，PCC 界面显示"0 个节点"）。


实测（一个只含 `listeners:` 的假根，修复前 / 修复后）：

```bash
# 夹具: conf/config.d/01-hy2.yaml + 02-tj.yaml (都只有 listeners:)
SRV_ROOT=$R bash kctl.sh status --json       # node_count: 2       ← 数 `- name:` 行
# 修复前:
SRV_ROOT=$R bash kctl.sh server nodes --json # node_count: 0       ← 只数 proxies, 漏了
# 修复后:
SRV_ROOT=$R bash kctl.sh server nodes --json # node_count: 2
#   nodes: [{"name":"HK-01","type":"hysteria2","file":"01-hy2.yaml","port":25001,"protocol":"hysteria2"},
#           {"name":"JP-02","type":"trojan","file":"02-tj.yaml","port":25002,"protocol":"trojan"}]
SRV_ROOT=$R bash kctl.sh server node export --json  # 2 个节点（一直是对的）
```

当前实现（`cmd_server_nodes()`）与 `node export` 口径一致：

- **两种形态都数**：每个 doc 先读 `listeners:`（服务端），再读 `proxies:`（客户端形态）；
- **字段兼容**：老调用方用的 `name` / `type` / `file` 三个键原样保留，只**新增**
  `port`（区间端口原样保留字符串）与 `protocol`（与 `type` 同值）；
- 去重键 `(name, type, port)`：同一节点被两侧重复声明只算一次，不同端口各算一个；
- `00-*.yaml` 仍然跳过（与合并顺序里的基础片段约定一致）。

> 无 PyYAML 时的兜底分支按 `- name:` 行提取，listeners / proxies 两种形态都是这个形状，
> 所以也一并修好了。
>
> **回归自测夹具**（本机跑，不需要部署服务）：造一个只含 `listeners:` 的
> `conf/config.d/*.yaml`，`SRV_ROOT=<假根> bash kctl.sh server nodes --json`
> 应得到与 `status` 同样数量的节点（注意 `00-*` 不计）。
> 更省事的做法：把上面那段 `node_count` 断言写进 `tools/` 的闸门。


### 坑 4：`src/conf/*.sh` 不走 PCC 的 vendor

`vendor/kctl/` 里**只有 `kctl.sh`**（hysteria2 额外带面板）。生成器、`all.sh`、
`src/lib/*` 都只能由**内核安装器**落地。所以"更新了 kctl"≠"更新了生成器"，
新协议档位会出现"能力声明了、`--proto` 却被拒"。完整链路与实测复现见
`PCC-INTEGRATION.md` §7。

### 坑 5：`src/VERSION` 是内容哈希，且自指

`pre-push` 把 `src/manifest.txt` 里的文件内容拼起来取 `sha1` 前 12 位写进
`src/VERSION`。所以：

- 别手改它（下次推送会被重算）。
- 推完通常会多出一个 `chore: 更新版本号 xxxx` 提交，这是设计代价，不是谁忘了 squash。
- 它回答的是"本机脚本是不是最新"，与 commit 号无关。

### 坑 6：`kctl server node create` 的端口是**精确命中**契约

`all.sh` 的 `next_port` 在端口被占时会**静默换成随机端口**。所以 `kctl` 做了两件事：
创建前自己判冲突（回 `CONFLICT(4)`），创建后回读片段里的真实端口，
与 `--port` 不一致就报 `CONFLICT(4)` 并在 `data` 里带回 `actual_port`
（节点已建在真实端口上，调用方可以 `remove` 掉）。别把这条当成"应该自动改端口"。

### 坑 7：真机测试脚本会动生产配置

`tests/test_server.sh` 会把 `$SRV/conf/config.yaml` 与 `install_info.env`
备份到 `/tmp/server_backup` 再操作，且需要 systemd 是 PID 1。
只在测试机上跑，别在生产机上顺手跑（详见 `PROJECT.md` §5.2）。

---

## 附：最容易踩的"两处必须一致"

这个项目的主导 bug 类型是**"两处必须一致，但没有任何机制保证"**（已出现 10+ 次，
全都是静默失败：面板能启动、界面正常，某处悄悄不生效）。所以每修一处就配一个闸门。
改代码时先问自己："我这次改动，第二处是谁？"——然后去 `tools/check_all.sh` 里
确认有没有对应的门；没有就补一个。
