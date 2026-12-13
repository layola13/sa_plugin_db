# SQLite 订单：只检查离线副本，不导入

本工具只供自有合成样本演练。**`exact_rows` 只表示现有两表的业务值能按指定布局无损编码。**
所有结果都返回 `migration_ready: false`，没有创建目标库、执行迁移或启用替换。

## 用法

```sh
# 重跑全部样本。WORK 是工作盘上已有的独立测试目录。
python3 -B verification/check_sqlite_order_preflight.py "$WORK"

# 单独检查：输入负责人已完整检查点并关闭的自有单文件副本和事先留存的摘要。
python3 -B verification/sqlite_order_preflight.py "$CLOSED_COPY" "$WORK" --closed-sha256 "$RECORDED_SHA256"
```

输入负责人保证停写、检查点成功、所有连接关闭并留存摘要。仅有哈希或没看到
`-wal` **不能证明**副本包含最新提交。缺少停写证明、仍有辅助文件或无法确定
副本来源时停止，不能自行删除辅助文件。检查不向 SQLite 传入源路径：
[WAL 只读打开仍可能在旁创建共享文件](https://sqlite.org/wal.html#read_only_databases)。
因此先用普通只读文件接口核对摘要，再把相同字节复制到独立工作目录，在副本上
用 [mode=ro](https://docs.python.org/3/library/sqlite3.html#how-to-work-with-sqlite-uris)、
`query_only` 和一个读事务查两表。保留 SQLite 默认文件锁；临时副本随检查结束移除。
源文件身份与摘要前后都核对；自动化测试还比对源目录所有条目（不含访问时间）。
WAL/FULL 是测试建库时核实的配置，不从关闭后的文件推断历史同步行为。

## 怎么读结果

| 退出码 | 结果 | 处理 |
| --- | --- | --- |
| 0 | `exact_rows` | 核实表头、明细两份按业务键排序的行摘要和十进制分值合计；不是数据库文件哈希。 |
| 2 | `needs_policy` | 需要为额外字段、可空声明、其他唯一规则、缺少约束或未识别的建表语句确定映射。不要丢字段。 |
| 3 | `rejected` | 该样本不满足当前目标布局或业务约定，如金额不是整数分、键重复、孤立明细、逐单总额不符或超容量。 |
| 4 | `unverified` | 摘要不符、读取不完整、输入类型或环境不受支持；不能推断库为空。 |

仅支持 4 MiB 内普通 WAL 单文件、各表至多 128 行的[原生订单样本布局](check_order_line_receipts.py)。
`Orders_2026(ID:u64,TOTAL:i64)` 和 `OrderLines_2026(ORDERID:u64,LINE:u64,CENTS:i64)`
分别按 ID 及 (ORDERID,LINE) 唯一。检查实际整数值而非只看列声明；零、负金额均保留，
不把 NULL 或空串变成零。明细从 1 连号、每单至少一行，逐单用宽整数核对，有符号金额
不经过浮点。检查源外键和实际关联，不代表自家库已支持延期外键、自动分配 ID 或跨表原子事务。

[验收结果](evidence/sqlite-order-preflight.json)包含 4 单 7 明细的已有参照、不同 ID
的唯一键样本、容量两侧及逐单错配。原表头摘要另与[已发布原生读结果](evidence/order-maintenance.json)
比较；本次没有打开自家库。完整迁移与撤回仍按[发布条件 F](../docs/order-sqlite-exit-gate.zh-CN.md)判断。

## 预检后：两引擎的业务对账样本

```sh
python3 -B verification/check_sqlite_native_orders.py "$LIBDB" "$WORK"
```

使用[已验证的原生 Linux 构建](order_native_builds.py) `INDEXES`。只接收库文件和工作目录，
不接收数据库。独立生成 SQLite 与原生测试账本，不从源端导出行来喂给另一端。
各本停止写入后由两个独立进程重开；SQLite 对同一读事务做完整扫描和按键查找，
原生通过两张表各自的读句柄核对全行、ID 和 (订单号, 行号) 点查。两端都查业务键并集
和额外缺失键。只证明这些 API 的观察结果，不推断原生内部查找算法。

[5 组记录](evidence/sqlite-native-orders.json)各有 4 单、7 明细、1,850 分，逐本均能对账。
仅行顺序不同的一组相等；跨单调整、同表头改拆分、把零元明细改归另一单、零元订单换号
均须停止。差异值顺序为 SQLite、原生；此处 `null` 表示该端查无此键，不是金额为空。
这不是从 SQLite 执行导入、跨表事务、在线一致性或切换验收。
