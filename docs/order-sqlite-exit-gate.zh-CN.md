# 订单业务退出 SQLite：可以复核的发布条件

**裁定：不能切换。** 目前可以单独运行自有订单表，也能在停写后恢复两份表快照。
三个直接阻断项是：兼容调用链仍依赖 SQLite，自有引擎不能用一笔交易确认订单
与明细，没有与该交易一致的整库备份和恢复入口。对照引擎通过、模型通过、
业务最后对账一致，均不能替代实装验收。

这里只评估 Linux x86-64 的本地整数订单业务，不代表全部外部应用或全部 SQLite
接口。用已公开源码和检查结果定位调用链；本轮只新跑了 SQLite 测试参照，
未构建或修改 Node，也未切换产品。历史实装证据保留各自版本，不能拼成
一套发行二进制的联合通过。

## 先确认实际用的是哪个引擎

| 入口和固定版本 | 代码与证据 | 判定 |
| --- | --- | --- |
| SCI `79780b44` 的兼容门面 | [SA prelude](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/sa_std/db/prelude.sa#L8) 与 [SLA 入口](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/sa_std/db/storage/plugin_sqlite.sla#L1-L2) 导入[同一份 14 个宏](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/sa_std/db/storage/plugin_sqlite.sa#L7-L105)，调用 `sa_node_plugin_sqlite_*`。 | 14 个目标名均在下列 37 个声明中。导入不等于执行，不计为 14 个已迁移接口。 |
| Node 主线样本 `2a5e6de3` | [37 个声明](https://github.com/layola13/sa_plugin_node/blob/2a5e6de360b6e348f66d1ebd730bf226666ffec6/node_extra.sai#L839-L875)；[open](https://github.com/layola13/sa_plugin_node/blob/2a5e6de360b6e348f66d1ebd730bf226666ffec6/src/node_saasm_extra.zig#L9817-L9824)、[prepare/step](https://github.com/layola13/sa_plugin_node/blob/2a5e6de360b6e348f66d1ebd730bf226666ffec6/src/node_saasm_extra.zig#L9913-L9929) 经[动态装载器](https://github.com/layola13/sa_plugin_node/blob/2a5e6de360b6e348f66d1ebd730bf226666ffec6/src/node_saasm_extra.zig#L9480-L9509)调用系统 SQLite。 | 这条路径未退出。仅查静态链接会漏。另有[旧版实装记录](../verification/evidence/shipped-statement-abi.json)：`ffe3fec1` 的 16 个调用、SQLite 3.46.1 动态映射，不当作当前提交的运行结果。 |
| 可选读者 `bd12d292` | [构建选项](https://github.com/layola13/sa_plugin_node/blob/bd12d292579840abfa9d910b3ff5ae932c380bf4/build.zig#L13-L19)默认仍为 SQLite；[候选契约](https://github.com/layola13/sa_plugin_node/blob/bd12d292579840abfa9d910b3ff5ae932c380bf4/docs/native-held-orders.zh-CN.md)要求已有原生只读快照。 | 八项读/生命周期操作，一项状态说明，另 28 项不可用。不是原有路径打开、写入、备份、session/changeset 或 tag store 的替代。 |
| 直接使用自有库 `4376b97d`，配套 SCI `79780b44` | [清单](../sap.json#L9-L23)指向 `libdb.so`、`db.sai` 和 `db.sal`。示例 [SA 写](../verification/immediate_order_caller.sa#L18-L31)、[SA 读](../verification/retained_statement_orders.sa#L25-L47)经原生门面。另有 [8 类受管命令](../src/managed_dispatch.zig#L25-L44)。[实装证据](../verification/evidence/order-line-receipts.json)核对 321 个 SDK 名称和命令列表。 | 是不同入口，不会自动接管旧宏。受信原生操作不等于受管权限；单表写、受限读取和独立对账不等于全库事务。 |

## 本次新增的独立参照

```sh
# WORK 是已存在的自有工作盘目录，不传任何既有数据库。
python3 verification/check_order_sqlite_reference.py "$WORK"
```

[脚本](../verification/check_order_sqlite_reference.py)与[两轮结果](../verification/evidence/order-sqlite-reference.json)
仅用于开发验证，不在 [npm 文件白名单](../package.json)里。每条轨迹独立创建
**一个 SQLite 主库文件**，订单及明细同库，没有 ATTACH；正常 WAL 辅助文件不算
另一个库。SQLite 3.53.1，回读确认 WAL、FULL、外键开启。明细引用订单的外键
延迟到提交检查，允许先暂存明细。仅用小范围正整数 ID 和有符号整数分，
不推论整个 u64 取值范围与 SQLite 有符号整数等价。

从 4 单、7 条明细、1785 分开始。订单 305 有 500 与 −80 两行，306 有一条
零金额明细。每笔交易只有一次提交或回滚。两笔共 4 种结局 × 12 种暂存次序
= 48 条轨迹。每步检查新读者不能见到草稿；每笔开始前在同一读事务先读表头，
等写者完成后再读明细，再核对两张表的完整值。新读事务按各自结局核对。
所有连接正常关闭后再独立打开两次，检查数据、外键和 `quick_check`。

两轮均与[规格的四组预期](order-transaction-v1.zh-CN.md)相符。两笔都提交时
为 6 单、10 行、2205 分；只提交 305 时同样 2205 分，却是 5 单、9 行。
**只看总金额就会漏掉 306。** SQLite 未提供规格中的自有根回执；本次不是
两引擎对跑、独立进程恢复或在同一持久性保证下的性能测量。

## 发布前逐项判定

所有必需项都要在同一套发行候选上标明源码、二进制摘要、平台、调用方和输出。
“未支持”“未测”“只测子集”均不计通过。任一反例足以否决相应项。

| 项目 | 必须交付的正面证据及否决条件 | 当前状态 |
| --- | --- | --- |
| A. 真实调用方与依赖 | 逐一登记原调用方、14 个宏、37 个声明及其他公开入口的业务去向。隔离安装不含 SQLite，实际走默认订单调用，核对包、静态依赖、运行时加载、读写结果与错误。仍加载、缺调用、空实现、静默回退、或改走测试专用 API，均失败。 | **未通过**，见上表；实际外部应用清单未齐。 |
| B. 订单接口等价 | 固定输入，比完整行值、排序、重复键拒绝时机、参数绑定、reset/clear、NULL 与无行、旧持读及关闭顺序。必须核对[实际语句对照](../verification/evidence/retained-statement-abi.json)与[立即唯一键](../verification/evidence/immediate-native-order-key.json)的适用入口。错误、不可用或忙不能返回空结果。 | **仅子集**，历史单表证据，未覆盖全部发布入口。 |
| C. 原子订单与读视图 | 在自有实装 API 重放 48 条轨迹，逐次与上面独立参照比两表业务值，另外检查每笔仅一个根代次和一份回执、回滚没有回执。任一半单、混代、丢行、重复或只提交一表均失败。 | **未支持**。[五笔分表回执](../verification/evidence/order-line-receipts.json)和内存模型均不作实装通过。 |
| D. 并发、恢复与权限 | 两位合作写者操作独立订单，按确认单据逐次核对两表、索引与两次全新进程重开；不确定结果按请求号查证，不能盲重发。缺必要权限须在变更前拒绝且对象不变。未确认、不可用、空结果不得互换。 | **仅单表子集**，见[受管恢复](../verification/evidence/managed-writer-recovery.json)和[恢复后首写](../verification/evidence/restored-order-grants.json)。没有跨表或硬件持久性结论。 |
| E. 同一备份集 | 备份固定一个已提交根和共同备份集 ID，列出完整参与表、各自版本、行数、内容摘要。恢复到空库后，整套验证通过才开放读者；逐行核对和重开。表版本相等不构成配对，单独一表可读不算成功。 | **仅停写分表**。[双表快照](../verification/evidence/closed-order-pair.json)版本 3/4→4/5，靠应用配对；没有原子整库决定、在线备份或等价的分步备份。 |
| F. 迁移和撤回 | 先在新建的自有样本上演练源库只读、目标独立导入、全量对账、重复执行及切回验证，记录切换后新增订单如何归还。源库被改写、不能核实新增订单或不能回退即失败。 | **未测**，此次只创建测试参照，没有导入或切换。 |
| G. 同一持久性下的性能 | 先通过 C、D，声明相同的确认/恢复保证和事先约定的延迟、吞吐、错误及波动门槛。同机同盘交错比较，单笔含两表、一次提交、同样索引约束和读者复用。保留完整交易 p99、吞吐、CPU、写入量、检查点与重开成本、错误和 A/A 变化。未对齐持久性、未计确认或门槛事后改动均不能过线。 | **未测**。[早期基准](../verification/README-durable-orders.md)是单表实验，不能证明双表等价；本次没有计时。 |

即便本订单范围全过，仍需覆盖其他对外承诺的 SQL、类型、备份接口、会话、
变更集、各平台及其他业务，才可作出“全面替代”的结论。

### C 项进度：仍未在产品中通过

[私有 Zig 内存原型](../verification/order_root_prototype.zig)已核对 48 条轨迹、
一名独立读线程跨发布持读，以及写者忙后回滚与后继整单提交。它没有接入
已安装引擎或持久化路径。[现有存储接口与四个接入边界](order-storage-boundary.zh-CN.md)
列出旧读写者隔离、根对象、两表准备、单一决定、按根读取和后续实装验收条件。
