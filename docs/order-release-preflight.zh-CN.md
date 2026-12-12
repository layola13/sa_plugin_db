# 订单发布预检：原生结果匹配，正式受管读仍阻塞

**重新核对：** [列事务修复](column-order-receipts.zh-CN.md)、[压实修复](first-order-compact.zh-CN.md)和[建索引修复](first-order-indexes.zh-CN.md)改动了实际引擎。库本身已变化，导出集合和普通恢复结果未变。预检退出 **3**，不是发版成功码。
[预检脚本](../verification/check_order_release.py)限定 [DB 11c6ecda 的 src](https://github.com/layola13/sa_plugin_db/tree/11c6ecda18a7343a6d77ec0e88007d557244d695/src)
及 [SCI 79780b44](https://github.com/layola13/sci/tree/79780b44851da24e4645309305debe830a0df9f7)。
Linux x86-64、Zig 0.17.0、ReleaseSafe 新构建 5/5；发布库与[基线](../verification/evidence/order-pilot-authority.json)
的摘要分别为 `33605f0c…`、`199bbe83…`，321 个 SDK 名称与接口及门面一致，另有两个既有描述符。仅原生测试加载这个库，未安装或启动插件。

| 预检项目与另列验证 | 结果与版本范围 |
|---|---|
| [行、列普通提交](column-order-receipts.zh-CN.md) | 在 `1067834e…` 上独立运行，不计入预检退出码。六组指定交接；另有 12 本账同一事件放行，24 张回执、24 次独立重开，两项对照均逐行、逐索引核实。 |
| [首次压实](first-order-compact.zh-CN.md) | 在 `8499697f…` 上独立运行，不计入预检退出码。追加及更正各留 540 / 648 行，满额拒绝、旧读者及独立重开均符合预期。 |
| [首次建索引](first-order-indexes.zh-CN.md) | 独立运行，不计入预检退出码。三种声明一次升至第 5 代，两种唯一约束拒绝仍为第 4 代，五组分别保留 218 笔。 |
| [单表](../verification/check_order_release.py#L98-L147) | 核对 7 张回执、原始和更正后的关闭快照，分别恢复到新根。两条代次链 6→7→8、8→9→10。各自追加 108 单后，独立新读者已读到 648 行，原持有者仍是完整 540 行；共享订单分别为 −501、95502 分。逐行字节及每次扫描 1004 个索引命中/未命中检查与[原基线](../verification/evidence/closed-order-snapshot.json)一致。 |
| [两张独立快照](../verification/check_order_release.py#L150-L168) | 表头和明细分别保存，按两个顺序恢复，每次独立重开两次。4 单、7 明细、1785 分，11 个命中、10 个未命中、无孤行，逐单与[原基线](../verification/evidence/closed-order-pair.json)一致。不是跨表原子备份。 |
| [四个静态读命令与接口替换](managed-read-authority.zh-CN.md) | 独立运行，非正式加载。每种构建各 52 个只读回调检查（含 48 个许可拒绝），另有 22 个初始化及替换检查，后者报告与原参照相同。 |
| [命令分类](../verification/order_release_routes.zig)和内存 SELECT | 8 族、9 条路由，包括 4 种表读；维护用的 verify、snapshot、restore 不属于受管命令。另过 2 条纯内存解析、持有与重新授权单测。不是正式 CLI 读。 |

正式业务读本轮执行 **0 次**。使用[已钉版的正式加载诊断](../verification/evidence/order-pilot-lifetime.json)标明宿主缺口；
没有把未运行的用例换成开发路径或原生结果。缺少[正式隔离执行能力](order-pilot-companion.zh-CN.md)时，无论原生结果如何都不能批准切换。

在 DB 检出目录运行，`SCI` 是上述配套检出，`WORK` 是工作盘上的空白专用目录，二者均用绝对路径：

```sh
set -eu
: "${SCI:?}" "${WORK:?}"
export TMPDIR="$WORK" ZIG_GLOBAL_CACHE_DIR="$WORK/zig-cache"
zig build -j2 -Doptimize=ReleaseSafe -Dsa-repo-root="$SCI" --cache-dir "$WORK/build" --prefix "$WORK/release"
python3 -B verification/check_order_release.py "$WORK/release/lib/libdb.so" "$SCI" "$WORK"
```

与[旧版](https://github.com/layola13/sa_plugin_db/blob/855090341153afae8868616fb743406b38c53b4e/docs/order-release-preflight.zh-CN.md)对照，原生业务结果没变；本轮新源码树和新库摘要均已记录。旧版两轮 JSON 的 SHA-256：`43fc880aae25c8757fd890845996f9a7ce15be861225355eaf1f438c042a1142`。
仅串行版 JSON SHA-256：`123bb6a17e0b6488299dd689edabc57e22fd6c264b097d1555d2a56ea26a7f9f`。
加入内部并发试验后，发布预检 JSON SHA-256：`23d713508a53f2d8836c617f52f44107e6c73f54ea6321dfce998ded6c0dc641`。
[接入原有私有选择器](order-native-pilot.zh-CN.md#私有选择器重开后如何继续)后，发布预检 JSON SHA-256：`bc17bed7e95827a3de7c6c63f47432b344253652017ec3bc41d100a421b952dd`。
加入动态单号和私有文件同步后，发布预检 JSON SHA-256：`f5afd31f6ad93dcaeb621bbd9fcf3859b2b869665547dffa920c69ddc00a44d9`。
加入可信试验所有者目录确认后，发布预检 JSON SHA-256：`ae7617ba842296fd31178c5f4c5165588b89b2d029743edcb52e06f9c8035f93`。
区分可见与已确认后，发布预检 JSON SHA-256：`4f00f1e5c04ad6520519b3b881212f5277412bd2abab0a893c22eeabf6e45a38`。
加入启动只读对账后，发布预检 JSON SHA-256：`3dda6f58a3f52ed952375fdb157132579b079e4ba07157635a05363739b0d35b`。
加入内部单根只读恢复后，发布预检 JSON SHA-256：`52c58791dedc3d04f40d03074a2da40f781243781336a07294d800f09c902f50`。
本轮变动含内部 `src/order_prepare.zig` 的返回类型；旧对照中其余十份受检文件与发行库逐字节相同。
仅“记录完整、原生匹配且正式阻塞”返回 3，其他异常需独立查明。制品或源树变动须重新核准基线，不自动接受。
范围不含全 SDK 行为、设备掉电、现场数据库或迁移。

加入独占列暂存和持锁确认后，发布预检 JSON SHA-256：`5b3aebcef9a4140cf6cf5f0001644cf5e79eecb014894de6b35fdeeb4afbb914`。
加入行列交接后，发布预检 JSON SHA-256：`34bcb90552f2a9cacb857d7825408ed8613e61821f4a306accfe6f8bd01f29f9`。与上一版相比仅库和源码标识变化。正式加载仍未获支持。
加入首个操作压实后，发布预检 JSON SHA-256：`df3e422efb59b013656ee32ce9effb9b7ff96c221191963dcfdb37f7f9f73fe4`。仅库和源码标识变化；正式加载仍阻塞。
加入首次建索引后，发布预检 JSON SHA-256：`c1e0222001018170313dfecd1488ea831e7eac1d4ce838c2492bd5a16c62bd55`。仅库和源码标识变化；正式加载仍阻塞。
