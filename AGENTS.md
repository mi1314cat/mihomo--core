# AGENTS.md — mihomo 内核封装

> 项目级规矩。全局规矩（`~/.dsh/AGENTS.md`）优先。示例值一律 `example.com` / `198.51.100.10`。

## 这个仓库是什么
mihomo 内核的服务端封装：28 个生成档位（gen-id）、多协议 listener、终端面板、kctl 机器接口。

## 机器接口（PCC 只认这个）
```
bash kctl.sh <命令> --json      # 单行 JSON 信封：{ok,code,message,data,meta:{schema:1}}
```
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时 / `7` 依赖缺失。
**能力表不许撒谎**：`capabilities.data.commands[X].supported` 必须等于"现在真的能用"，做不到就报 false + reason。

## 怎么测
- `bash tools/check_all.sh`（总闸门：20 项）
- `bash tools/check_preset_install.sh`（install-preset 契约门禁：profile / -f / --json / --cdn；**真机**会建测试节点再删，需已安装服务端；`check_all.sh` 里是可选层，未装服务端自动跳过）
- `bash tests/test_node_params.sh`（create --params 参数面）
- `bash tests/test_kernel_probe.sh`（内核类型探测）
- `python3 tests/test_protocols.py <参数>`（协议矩阵，需要客户端参数）
- `python3 tools/scrub.py --check`（脱敏）

真机验证在**测试服务器**上做（`ssh <测试机>`），不要在开发工作站跑批量/长时间测试。

## 架构里不明显的地方
1. **写 `port: "a-b"` 是原生端口区间**（`BaseOption.Port` 走 `NewUnsignedRanges`），不要用 iptables DNAT 绕。
2. mihomo 对**未知键静默忽略**且 `mihomo -t` 照样通过 —— 任何新字段都必须**回读落盘 YAML** 校验，不能只信写入成功。
3. `--proto` 既认协议名（`vless`）也认 gen 档位（`vless-ws`），真实落盘形态见回执 `proto_alias`。
4. `env.sh` 的内核类型探测必须生成**合法 YAML**（每条 `- ` 序列 + 唯一 name），否则解析永远抓不到 `unsupport proxy type`。

## 五个通用黄金规则
1. **验证后才说完成。** 改业务逻辑跑测试，改界面真打开看。
2. **跟随周围代码。** 模仿已有文件的命名与结构。
3. **最小改动。** 不做顺手重构，不新增未经同意的依赖。
4. **大错之前先问。** 改公共接口（kctl 命令/回执形状）、删数据、改安装器 —— 先出计划。
5. **每个绿灯就提交。** 完成一个可验证的小步就 commit。

## 红线
- `git commit -F 文件`（`-m` 里带反引号会被 shell 执行）。
- 提交前跑仓库自己的检查器；示例一律用占位符，**不许**真实 IP/域名/凭据。
- kctl 的`--json` 输出必须单行、可被 `jq` 解析；日志一律走 stderr。
