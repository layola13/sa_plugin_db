# 订单双表：从私有验证转入原生 DB 的决定

**停止扩展私有格式。下一笔工程交付是原生引擎的双表准备器，不是新 CLI。**
只针对 Linux、本地新库、订单和明细两张定型表。保留旧库及现有默认入口。
[两代验证](../verification/evidence/order-serial-receipts.json)能核实两份回执和旧读者，
不能让产品原子提交。它使用固定文件、两个不可复用的槽位、一个串行写者，不同步磁盘；
副本中的旧决定不是可长期保留的生产回执索引。

## 下一次改什么，怎样判定完成

1. **先接真实类型，不接文件写入。** 在原生 DB 内部以非导出函数接收同一基底的一对
   [TableMeta](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L247-L263)、实际定宽列和两组已核验的唯一键数据。首版由内部测试
   提供不可变输入，不从路径各自打开，不增加宿主调用。核对表名、模式摘要、列序、
   类型、容量、版本、行数和索引定义。订单键是 [单列 u64](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L6870-L6881)，
   明细键是 [u64_pair](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L6974-L6986)。受管
   [prepareBoundAppendImpl](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L31297-L31321) 要求带键时只有单列唯一索引，
   无键时不能有索引。它不能直接接明细表，更不能删掉复合约束来复用。
2. **只交一份可放弃的准备结果。** 接受业务请求号、订单头和任意顺序的明细；
   以行号规范化后用整数分核对合计与归属，同时检查已有键与本笔新键。
   返回绑定基底的两组列增量、唯一键增量、行数、请求内容摘要，或整体失败。
   结果不含已提交回执，丢弃即可回滚。不得触发文件操作、WAL、缓存发布或改动借用输入。
3. **验收后才进存储。** 用[实际定型样本](../verification/check_order_line_receipts.py)
   的字段、正负金额和业务键，重放[48 条业务次序](order-transaction-v1.zh-CN.md)，逐行比对
   [逻辑预期](../verification/evidence/order-sqlite-reference.json)，包括零单 306。
   分别核对两索引命中、未命中、重复请求与重复业务键，任一拒绝后无增量遗留。
   通过只表示准备器可接入，**不是第 C 项事务通过**。

## 以下任一项未满足，禁止开放新模式

| 顺序 | 必要条件和拒绝线 |
| --- | --- |
| 1. 兼容与授权 | 新根只交给理解协议的宿主。旧读、写、维护、恢复均不能接入；不改变旧库或自动转换。[现行操作](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/plugin_api.zig#L45-L66)没有两表根提交；[宿主权限](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_entry_grants.zig#L1-L41)区分准确目录项的创建、删除。在绑定同一根及所需对象，并按实际操作逐项核准读、写、创建、移除或替换之前，不得改动任何对象。缺权、旧宿主或无法隔离即拒绝，不退回路径或两次分表调用。 |
| 2. 存储与可见性 | 同根写者跨进程互斥，锁内重读一个基底。先同步两表数据、索引、元数据及所需目录，再以**一份**决定绑定父代、代次、两表摘要与回执，确认决定和目录后才开放新读者并应答。禁止串接[两次单表提交](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L11019-L11055)；只有重命名或各表 epoch 相等都不算。 |
| 3. 检查点与读者 | 首版只支持完整同步影像，不接逐表 WAL。读者一次固定根，不得调用会[单表折叠 WAL 的打开路径](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L15752-L15768)；任一参与表无法确认则整次不可用。重开、今后的检查点、备份与恢复都须保留同一根决定及被引用的回执和索引；不得逐表挑版本。占用旧视图时禁止回收。 |
| 4. 回执与验证 | 以库身份及请求号定位不可变原始摘要和原回执。相同内容只返回原回执，不同内容冲突；查证不可用、不确定、未找到严格区分。无法确认不报成功、不自动重写。明确保留期限及到期语义。实装必须重放 48 条轨迹、两位正常写者、持读跨代、缺权零变更、两次独立重开与整套备份恢复；正常重开不能替代持久性证据。 |

没有越过这些条件前，不接入[受管分发](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/plugin.zig#L870-L887)，不增加
[命令](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/managed_dispatch.zig#L24-L45)，不将验证目录当作数据库。即使本项完成，
替代 SQLite 仍须另过[发布清单 A 至 G](order-sqlite-exit-gate.zh-CN.md)。

## 第一步进展：原生准备器已接入内部测试，未接入产品入口

[实现](../src/order_prepare.zig)在[表引擎内部](../src/table.zig#L31502-L31532)
复用了原有单列与复合唯一索引的形状校验、检索、编码和块摘要校验。
[独立测试](../src/order_prepare_test.zig)用原生模式编译器构造 `TableMeta`，
按真实的 8 字节定宽列和 16 / 24 字节索引项独立编码。订单 304 的两条明细故意按
2、1 的物理次序存放。准备器还要确认每个业务键指向正确的物理行。

* 限定上述两张表，各有且只有指定的唯一索引，单笔 1 至 64 条明细，两表各至多
  65536 行且不超过自身容量。两张表的原始版本可以不同，但必须绑定同一根摘要。
  本次基底由测试构造，没有从磁盘获取、锁定或授权生产根。
* 输出只含基底标识、请求号与内容摘要、两表列增量和指向绝对行号的索引增量。
  增量不是已经合并的整份索引，不能直接附加到任意旧索引尾部。准备函数不做 I/O。
* SHA-256 输入是 ASCII `sa-db.order-append.v1`、一个零字节、订单号、带符号总分、
  明细条数，以及按行号排序的每组（行号、带符号分值）。数值均为 8 字节小端。
  请求号在摘要外单列。已知同号同内容返回 `MatchingRequest`，同号不同内容返回
  `RequestConflict`，两者都不产生增量。调用方必须实际查证过请求状态；
  准备器没有查询或承诺回执的能力，不能把不确定当作 `checked_absent`。

[结果和版本](../verification/evidence/native-order-plan.json)：ReleaseSafe、Debug 各 3/3。
每个构建运行 48 条轨迹、96 次准备；按四种结局在**测试私有副本**上保留或丢弃增量，
各 12 次。检查完整业务行、索引项和原输入摘要。以另一套编码核对 305、306 和同额
不同拆分的 3 份请求内容摘要。仅比既有 SQLite 参照的行数、合计与每类轨迹数，
没有重跑 SQLite；没有实装跨表提交。

```sh
# Linux, Zig 0.17.0；WORK 为独立工作盘目录，../sci 为配套宿主源码。
for mode in ReleaseSafe Debug; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep sio -Mroot=src/table.zig \
    -Msio=../sci/src/sa_io.zig -lc --test-filter "native order prepare:"
done
# 在改动前后源码上分别执行，下述 OUT、CACHE 分别指向独立构建输出和缓存目录。
zig build -j2 -Doptimize=ReleaseSafe --cache-dir "$CACHE" --prefix "$OUT"
bash tests/check_abi_symbols.sh db.sai "$OUT/lib/libdb.so"
bash tests/check_sal_facade.sh db.sai db.sal
bash tests/check_manifest_layout.sh sap.json
```

| 核对项 | 结果 |
| --- | --- |
| 发行目标 Linux x86-64 | 改前、改后同配置及改后另用新项目缓存构建，三份库逐字节一致。321 个 `sa_db_*` 名称与声明、门面一致，另有 2 个插件描述符，共 323 个已定义动态导出。 |
| 额外的 32 位编译检查 | 加 `-Dtarget=x86-linux-musl`，改前改后均为同 7 处 64 位原子操作编译错误，未生成库。32 位导出数未知，不是零，也不算通过。清单未声明此平台。 |
| 默认入口与宿主 | 未改构建脚本、声明、门面、权限清单、分发或宿主。SCI `79780b44` 的 I/O 源文件与构建输入相同。 |

**下一步仍不是开放写入。** 需要受信内部调用方提供经核准、同一代的两表捕获及请求查证状态，
再把增量与既有键合并为完整候选，并保持旧读者不变。没有这些条件时，不能从独立单表快照
拼接输入。根级持久决定、事务回执、检查点和恢复仍未交付。
