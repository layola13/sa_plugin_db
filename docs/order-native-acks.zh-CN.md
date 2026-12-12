# 单表：哪些写入有了可核对的回执

范围是受信任原生 SDK、Linux x86-64、普通同步、同一张合成订单表。[当前引擎源码](https://github.com/layola13/sa_plugin_db/tree/11c6ecda18a7343a6d77ec0e88007d557244d695/src)；表中短摘要指[实际受测库](../verification/order_native_builds.py)，不是把前几轮都算成当前库重测。E 加数字表示表的代次。**回执是 API 返回的行数、段数、代次和锁状态，不是持久化的请求编号，也不证明调用方收到过回复。**

| 入口 | 成功前的检查 | 已核实的正常交接与重开 |
|---|---|---|
| [`sa_db_tx_commit`](../src/db_saasm_api.zig#L2400-L2425)、[`sa_db_insert_row`](../src/db_saasm_api.zig#L948-L966) | [事务取得写锁并吸收已有日志](../src/table.zig#L7801-L7915)；[提交分流](../src/table.zig#L11065-L11149)根据事务内容走普通发布或 [WAL 同步](../src/pinned_wal.zig#L163-L199)。有变更时再确认持锁目录。 | [33605f0c](../verification/evidence/native-row-followup.json)：已确认 108 笔追加后直接插 1 笔，E3 / 110 → E4 / 111；第一次重开和另两次重开均精确匹配。|
| [`sa_db_coltx_commit`](../src/db_saasm_api.zig#L2490-L2501) | 独占暂存后[取锁重读基底](../src/table.zig#L6506-L6573)，核对列宽、容量、索引和新清单；普通同步下[缓存代次恒为 0](../src/table.zig#L2656-L2660)。 | [f8944973](../verification/evidence/column-order-receipts.json)：两进程各 8,193 行，AB/BA 均 E4 / 16,388，含旧视图及两次重开。另有下行同等交接。 |
| [`sa_db_ingest_columns`](../src/db_saasm_api.zig#L916-L946) | [一次性列写](../src/table.zig#L6405-L6437)与列事务共用持锁日志交接和目录确认。 | [1067834e](../verification/evidence/order-column-handoff.json)：两个列入口各测 3 组，114 / 8,411 行成功，满额返回 5、保持 110 行，每组两次重开。[同时放行](../verification/evidence/order-column-overlap.json)另有 12 本账、24 个成功回执、24 次重开，未强制锁顺序。 |
| [`sa_db_compact`](../src/db_saasm_api.zig#L3387-L3402) | [合并前](../src/table.zig#L23048-L23084)吸收已确认日志，重建索引后再发布；空表不加代。 | [8499697f](first-order-compact.zh-CN.md)：E7 / 540、E8 / 648，旧视图 108 行，每组两次独立重开。 |
| [`sa_db_create_indexes` 与类型便捷入口](../src/db_saasm_api.zig#L2509-L2868) | [同一个持锁入口](../src/table.zig#L3812-L3867)按最新数据校验约束并建索引。 | [33605f0c](first-order-indexes.zh-CN.md)：3 组成功升至 E5，2 组金额唯一约束拒绝保留 E4。每本 218 行，各两次独立重开。 |

## 本轮新增：WAL 后的单笔小事务

旧读者持有 E2 的两笔。首进程追加 108 笔得到 E3，清单仍为 E2，日志 4,162 字节。另一进程不先读表、不手工做检查点，直接插入 91001 号订单（−1,103 分），收到 `[111,2,4,0]`。清单此时到 E4，旧日志仍在。第一次新进程打开后日志归零，E4 没有再推进；随后两个进程重开前后目录快照不变。三次都按位置核对 111 行、每个主键命中和两个确实不存在的键，合计 151 分。旧读者仍只看到原来两笔。**首次打开确有维护写入，不能把原生读说成永远不写。**

```sh
python3 -B verification/check_native_row_followup.py "$LIB" "$SCI" "$WORK"
```

[脚本](../verification/check_native_row_followup.py)只在专用工作目录内新建测试账，核对当前源码和库摘要。不是现场维护工具。

## 何时不能当作成功

- 新清单写入共用[持锁基底与确认](../src/table.zig#L6370-L6403)。未变更或同一索引的重复声明不等于一次新提交。容量 5、约束 9 是本表实测的业务拒绝；输出清零不表示此前已确认的日志不会被维护操作折叠。
- [状态 10](../src/db_saasm_api.zig#L367-L380)表示结果不确定，不是确认未写。不得直接重试。状态 8 等 I/O 错误也不能充当“订单不存在”的证据。已核对的是错误映射和[返回值单元](../src/db_saasm_api.zig#L2427-L2434)，本轮没有让真实存储发生故障，不能保证所有故障都能返回 10。
- [目录确认条件](../src/table.zig#L358-L380)限 Linux 磁盘锁；其他系统、内存、关闭同步、并发组提交、异常退出及硬件掉电均不在此通过范围。正式宿主隔离和跨表生产事务也未由这些检查证明。
