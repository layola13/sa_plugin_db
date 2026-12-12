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
按真实的 8 字节定宽列和 16 / 24 字节索引项独立编码。订单 304 的前两条明细故意按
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

**仅有增量还不能开放写入。** 需要受信内部调用方提供经核准、同一代的两表捕获及请求查证状态，
再把增量与既有键合并为完整候选，并保持旧读者不变。没有这些条件时，不能从独立单表快照
拼接输入。根级持久决定、事务回执、检查点和恢复仍未交付。

## 第二步进展：原生内存候选能按业务键归并，不靠简单拼接

[两表候选](https://github.com/layola13/sa_plugin_db/blob/c29ecd012f42daea05533caddf6fae92f3f656bd/src/order_prepare.zig#L213-L275)在一次调用内先准备增量，再把旧列和新行复制到
候选自己的内存。单列、复合索引分别调用原生[单键归并](../src/table.zig#L13858-L13944)、
[复合键归并](../src/table.zig#L14042-L14153)。返回前检查完整索引的有序性、唯一性、
行号范围及每个业务键实际指向的物理行。两个候选表只能成套取得和释放。

[测试](https://github.com/layola13/sa_plugin_db/blob/c29ecd012f42daea05533caddf6fae92f3f656bd/src/order_prepare_test.zig#L258-L350)分别按 306→305、305→306 运行。
两次均以第一份候选的真实列和索引字节作为下一次输入；模拟已选基底、版本与摘要
由测试另行提供，并非产品根已经提交。每次用独立的明细排序与编码逐字节核对两表和
两份索引。物理行号从 0 起：

| 准备顺序 | 订单索引 305 / 306 | 明细索引 305:1 / 305:2 / 306:1 |
| --- | --- | --- |
| 306→305 | 5 / 4 | 8 / 9 / 7 |
| 305→306 | 4 / 5 | 7 / 8 / 9 |

每个构建在 8 次视图核对中，逐次用真实索引查询订单号 300…307、对应明细号 1…4，
与独立的逐行答案比较。按覆盖范围统计，单键 44 次命中、20 次未命中；复合键
74 次命中、182 次未命中。零金额返回 0，未命中返回空。构造第二份后重读第一份，
释放第一份后重读第二份，结果均不变。这里的持有与释放在同一进程内按顺序完成。

[验收记录](../verification/evidence/native-order-candidate.json)：按上节同一过滤器运行，
ReleaseSafe、Debug 各 4/4；此前的 48 条增量轨迹仍通过，完整归并另外验证上述两个
顺序。另用新项目缓存重建 Linux x86-64 发行路径，库与上节基线逐字节一致，321 个
公开数据库函数未变。未重编 32 位，既有结果仍不能算通过。这里仍没有持久化、发布、
真实根捕获、跨进程读写协调或新的授权入口。

## 第三步进展：一份待定决议绑定整对影像，仍未提交

[准备入口](https://github.com/layola13/sa_plugin_db/blob/484e45c22cc92fe8feded4d0b97a5d4169ae22fe/src/order_prepare.zig#L361-L377)将两表完整列、两份唯一索引和一份待定决议
放在同一个只读视图内，随候选一起释放。决议不是存储格式、授权凭据或成功回执。
没有单表决议、写盘或选择根的函数。核对接口接收**完整候选**，不是两个可任选的表号。

[查证结果](https://github.com/layola13/sa_plugin_db/blob/484e45c22cc92fe8feded4d0b97a5d4169ae22fe/src/order_prepare.zig#L44-L66)由受信调用方提供，包含父代、请求号及状态。
初次准备和[复核](https://github.com/layola13/sa_plugin_db/blob/484e45c22cc92fe8feded4d0b97a5d4169ae22fe/src/order_prepare.zig#L308-L319)均要求已经明确查无该请求号：
未查、不能查、结局不确定分别返回 `UnverifiedReceipt`、`ReceiptUnavailable`、
`ReceiptUncertain`。已登记的同号同内容返回 `MatchingRequest`，同号不同内容返回
`RequestConflict`，均不再生成候选。**没有实现查证服务**，这些结果只表明怎样消费
查证结果，不能证明外部提交成功。复核还区分父代已变或换库（`StaleParent`）、
查证号不同（`DifferentRequest`）和整对候选不符（`CandidateMismatch`）。

[摘要规则](https://github.com/layola13/sa_plugin_db/blob/484e45c22cc92fe8feded4d0b97a5d4169ae22fe/src/order_prepare.zig#L240-L306)：SHA-256，域名后跟一个零字节，
数值为 8 字节小端，摘要为原始 32 字节。

1. 订单与明细的域名分别是 `sa-db.order-head-image.v1`、`sa-db.order-line-image.v1`。
   各含模式摘要、行数、按模式顺序的全部定宽列、整份有序唯一索引。每列及索引分别
   带字节长度；域名固定列和索引定义，不含地址、未用容量、目录布局或将来的文件元数据。
2. `sa-db.pending-order-root.v1` 依次包含库身份摘要、选中根摘要、父代号、订单和明细
   各自的（epoch、行数、模式摘要）、拟议下一代号、订单和明细影像摘要、请求号和
   第一步的规范请求摘要。复核从候选重新算两份影像摘要。拟议代号不会推进现有代次。

[原生测试](../src/order_prepare_test.zig#L365-L442)与[独立编码](../verification/check_pending_order_vectors.py)
使用相同普通样本。订单 305 的三部分六种排列和订单 306 的两种排列在各自请求内
给出同一决议。把 500、−80 分改为 520、−100 分，合计仍为 420，订单表摘要相同，
但明细表变了，原决议不会接受。只把请求号 8305 改为 9305 则两个表和请求内容均
未变，决议仍不同。更换库身份或改用下一次选中的基底，原决议均已过期。

[验收记录](../verification/evidence/native-order-pending.json)：沿用上文过滤器，
ReleaseSafe、Debug 各 5/5。可用 `python3 verification/check_pending_order_vectors.py`
重算四组摘要。Linux x86-64 发行库另用新项目缓存重建，与前两步和原基线逐字节一致，
321 个公开 DB 名称未变。没有重编 32 位，没有接入宿主授权、持久化或产品分发。
**真实根的捕获、写者协调、回执查证及同步发布仍是未交付的前置条件。**

### 第三步留下的验收：同根出发的两个请求应如何判定

本次 `verify` 只判断旧候选能否沿用：基底改变先返回 `StaleParent`。当前 `known`
只携带原请求身份，不含真实回执，**不能据此向业务方报成功或要求重试**。以后应将
业务请求查证与候选复核分开，用同库最新选中根下的权威查证结果做以下验收：

| 同一父代下另一位写者先完成后，最新查证结果 | 要求 |
| --- | --- |
| 同号同内容已有原回执 | 返回那一份原回执，不再生成候选，不把更新后的根代次当作原回执。 |
| 同号不同内容已登记 | 明确冲突，不复用旧候选。 |
| 另一号推进了根，本号已明确查无 | 旧候选仍过期；只有绑定新根的查证和两表再准备才能得到新候选。 |
| 未查证、不可查或结局未定 | 保持相应状态，不当作查无，不自动重试。 |

## 第四步：先查业务请求，再决定是否能沿用旧候选

[重试分类](../src/order_prepare.zig#L361-L383)消费受信调用方给出的完整历史回执，
不会把旧候选的过期直接当作业务失败。[测试](../src/order_prepare_test.zig#L444-L522)
从同一基底准备普通订单，查证与读者视图均由夹具提供：

* 同库同号同内容已确认：在第 1 代及第 2 代查 8305，均原样交还第 1 代的凭据，
  包括原代次、原根和决议摘要、请求身份、订单号及两表新增条数。金额拆分不同则冲突。
* 另一请求推进了基底且 8306 明确查无：只返回 `reprepare`。调用方另从新基底准备，
  原来的 5 单 8 明细仍可读，新候选是 6 单 10 明细。即使两次决议不同，收到第 2 代
  对同一 8306 的历史回执后，原候选也能识别并原样返回这份回执。
* 同基底且查无，仍须整对复核才是 `candidate_current`。这不代表已提交。
  身份相同但没有完整回执，只能阻止重复生成，重试查证返回 `IncompleteReceipt`。
  未查、不可查、结局未定仍分别处理。不自动提交，不从当前代次合成业务回执。

这里**不读取历史链**，也不声称已验证某份回执属于生产历史；其真实性与查证的新鲜度
由调用方负责。第三步留下的验收在这一层有了判定逻辑，尚缺真实历史服务。

## 第五步：独立进程按一个已核对的输入打开两张原生表

[独立驱动](../verification/check_native_order_input.py)在给定工作盘新建一次性
`private-native-order-input.v1`，每个输入 12 个固定的 `.fixture` 文件，仅含合成数据。
它不接收现成数据库路径。两本账使用[原有独立样本](../verification/check_order_pair_namespace.py)：
北账 301/304 为 1200/705 分，南账为 1100/805 分。两账总额相同，但逐单金额不同。

[只读适配器](../src/order_read_test.zig)仅在指定的 Linux 测试运行器中启用，先核对由驱动
单独给出的整对输入摘要，然后以同一个目录句柄读取两表的模式、元数据、列和索引。
每个文件名是编译期常量，不根据元数据中的路径开文件。两张表均复用原生
`parseOwnedTableMeta` 及模式编译器；物理模式文件保持私有后缀，逻辑模式名使用真实表名
和 `.sadb-schema` 后缀。未改模式解析器。输入中只有测试的完备请求号列表，
**不是历史回执索引**，只用来为本次普通新请求确认未登记。

| 每本账各自独立给出的输入 | 只在内存中准备 | 预期完整候选 |
| --- | --- | --- |
| 第 0 代：4 单 7 明细，1785 分 | 8305，订单 305，500−80 分 | 5 单 9 明细，2205 分 |
| 第 1 代：5 单 9 明细，2205 分 | 8306，订单 306，0 分 | 6 单 10 明细，2205 分 |

[核对](../src/order_prepare_test.zig#L524-L543)在目录句柄关闭后调用原生候选流程，
按独立答案比对每列和两份索引的全部字节、单键与复合键查询及完整待定决议摘要。
每组用两个新进程分别打开；比对读前、每次读后的目录与文件名、设备号、inode、模式、
链接数、mtime、ctime 和文件内容摘要，不含 atime。**两代是相互独立的只读输入，
第 1 代不是从第 0 代发布或恢复出来的。** 没有存储切换、产品根授权、写盘或掉电保证。

```sh
# 与上文相同的 Linux、工作盘和配套源码。另跑上文的纯内存过滤器。
for mode in ReleaseSafe Debug; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep sio -Mroot=src/table.zig \
    -Msio=../sci/src/sa_io.zig -lc --test-filter 'native order input:' \
    --test-no-exec -femit-bin="$WORK/read-$mode"
  python3 verification/check_native_order_input.py "$WORK/read-$mode" "$WORK"
done
```

[核对记录](../verification/evidence/native-order-read.json)：ReleaseSafe、Debug 各有
4 组 × 2 进程，合计 16 次打开；两个构建的结果完全相同。两节各自复跑纯内存测试，
两种构建各 6/6。两节各用新项目缓存独立重编 Linux x86-64 发行路径，库逐字节未变，
321 个 DB 名称与声明、门面一致，SCI、入口、权限和产品格式未改。未重编 32 位。
