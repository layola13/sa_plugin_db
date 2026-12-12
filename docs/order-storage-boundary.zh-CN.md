# 双表订单怎样接入真实存储：最小边界

**先做仅新库可选的整根提交，不要在旧库目录中加一个清单后同时维护两份旧清单。**
本文是对 DB [4376b97d](https://github.com/layola13/sa_plugin_db/tree/4376b97d1f6203f14c62219d320b4ea16fe1e400)
现有源码的静态核对和后续设计，不是落盘实现。没有改动 ABI、默认格式、授权或部署。
[私有原型](order-transaction-v1.zh-CN.md)解决的是同进程固定读视图，不能提供持久性。

## 旧读者是先决问题

[旧原生读入口](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/db_saasm_api.zig#L3443-L3462)只传一个表名。
[openReadSnapshot](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L15730-L15781)可先为此表完成检查点，
然后取这张表的活动元数据。[readActiveMetaSource](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L1887-L1921)
按表名找清单；若没有清单，还会进入[按表选择恢复元数据](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L1769-L1783)。
现有[恢复入口](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L22923-L22960)还会重写该表清单。换句话说，
今天的旧读者既没有整根代次参数，也不一定是纯文件读取者。不能要求它理解新决定。

因此首个持久版本应限于**全新、隔离、由受信宿主管理的根**。只有认识该模式的
宿主才获得根对象；旧应用继续使用原格式的独立库。新模式不把待发布文件放进旧表
的活动或恢复命名空间，不靠一个旧程序不会检查的标志位隔离。若宿主无法阻止任意
旧原生库直接打开同一根，就不启用该模式。新旧库共存不意味着能在同一根混写。

## 最小的四个内部边界

这些是职责名，不是新增的函数、文件格式或公开 ABI。

| 职责 | 可借鉴的现有代码 | 接入时必须改变的边界 |
| --- | --- | --- |
| 取得一份根写许可 | [TableWriteLock](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L358-L379) 持有可同步目录，Linux [锁入口](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L953-L963)与[已绑定目录内的对象](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/pinned_wal.zig#L410-L446)可供参考。 | 宿主先授权根及固定两表需要的对象和操作；绑定同一个根对象，跨进程串行化根写者，随后按固定次序取得参与者。只在锁内读取一份基底，不重开两个普通路径来代替。文件已绑定不等于调用方已获授权。 |
| 准备两张表，不发布 | [事务私有状态](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L401-L424)、[从指定元数据构造事务](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L10887-L10918)、[新增段](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L4120-L4145)、[重建索引](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L15333-L15335)、[序列化版本及摘要](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L5883-L5901)、[按表校验](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L5091-L5103)。 | 拆出无发布的准备步骤。只接受根决定指向的基底，在隔离代次构造两份不可变候选，核对表结构、段、唯一索引、行数和订单小计。不直接复用旧路径写入或可被旧恢复选择的名字。准备失败或取消不能给成功回执。 |
| 一次决定与回执 | [现有表清单](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L492-L518)、[单表发布](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L5937-L5966)及[目录确认](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L11019-L11031)说明了现有粒度。 | 两份候选和必需目录持久化后，才允许一次根决定绑定根代次、父代、请求号与输入摘要，两表各自的版本、元数据长度和摘要、数量及回执。对外可见与交付成功回执都须受协调，直到决定完成持久确认；无法判定时只报不确定，通过请求号查证，不能盲重发。 |
| 打开同一代的两份只读数据 | [ReadSnapshot](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L685-L707)含段、索引、映射和生命周期；[加载段](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L15768-L15804)以特定元数据描述内容。 | 读者只取一次已确认根，通过它指定的两份元数据打开。任一表无法核验时整次读取不可用，不得单独取另一张表的最新版本。读者、备份和仍可恢复的决定释放前保留所需对象；第一版不做在线回收。 |

## 哪些接口不能直接串接

* [显式写入选择](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L11033-L11055)可能走逐表 WAL，也可能
  [逐表发布清单](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L11150-L11172)。两次调用会产生两个独立的
  提交点。最小版本可先只做同步的不可变影像，不接入旧的逐表 WAL 确认、
  检查点、组提交或压缩。不能为了速度关同步。
* [命令分类](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/managed_dispatch.zig#L25-L44)、[宿主分发](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/plugin.zig#L873-L887)与
  [受管追加](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/published_status.zig#L342-L358)只承认现有的逐表协议；
  [Qmod 读取](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/db_stub.zig#L1869-L1884)按表固定版本，写入也只有
  [一个写目标](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/db_stub.zig#L4342-L4358)。不把它们改接未获授权的原生调用。
* [原生快照、恢复](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/src/table.zig#L22871-L22921)按表运行。匹配的两表
  [可以是 3/4，恢复后变为 4/5](../verification/evidence/closed-order-pair.json)。
  整库备份须有共同备份集 ID、同一已确认根和逐表摘要；完成整套校验并以新根
  一次发布后才能开放读者。

## 可否进入下一阶段

1. 先用只含普通订单的私有新库验证“两表准备、尚未决定、完整发布、完整回滚”。
   提交前旧根不变，回滚不前进，提交仅前进一步。原版本读者持有期间仍能对账。
2. 在隔离的新模式上复跑 [48 条业务轨迹](../verification/evidence/order-sqlite-reference.json)，
   核对 305 的 500 与 −80 分及 306 的零金额行、两张唯一索引和逐笔回执。
   每个结局经两个新进程独立打开后仍须一致。旧模式的单表回归另跑。
3. 两个正常写者按实际确认顺序对账，两个持读者分别跨越发布和回滚；同一请求
   查证不产生第二笔回执。每次授权不足必须在改变对象前明确拒绝。不支持的
   旧宿主只能留在原库，不能自动降级或被授予新权限。
4. 单独验证配套恢复、整套备份、未确认状态和运行环境的持久化承诺。没有独立
   证据时保持未完成；正常重开不等于掉电验证。仍须满足[完整发布条件](order-sqlite-exit-gate.zh-CN.md)。

以上四步目前都不是已交付的生产能力。

## 进度一：全新私有目录的准备与正常重开

[独立 Zig 程序](../verification/order_pair_namespace.zig)只接受固定测试命令，
不接受数据库路径。请只由[验证驱动](../verification/check_order_pair_namespace.py)在
自建的空目录中运行。它使用独立的 `private-order-proof.v1` 目录、测试专用类型标记和
固定的 `*-proof` 文件，不生成旧表清单、WAL 或 SDK 可以直接使用的表，也不调用旧 SDK。
此格式仅用于验证，不是拟议的发行格式。

```sh
# WORK 指向已存在的独立工作盘目录。Zig 0.17.0，Linux。
for mode in ReleaseSafe Debug; do
  zig build-exe verification/order_pair_namespace.zig --cache-dir "$WORK/zig-cache" \
    -O "$mode" -lc -femit-bin="$WORK/order-pair-$mode"
  python3 verification/check_order_pair_namespace.py "$WORK/order-pair-$mode" "$WORK"
done
```

从 4 单 7 行起，一个所有者逐个运行命令，每个命令由一个全新进程正常完成。
先写入一份候选表，再写另一份，最后准备一份候选决定。它记录前一选择的 SHA-256、
两表的角色、版本、行数、长度和 SHA-256，以及拟议回执。直到选定前，普通读取只会
打开 `selected.pair-proof` 所指定的旧版本。选定时只在同一目录内对根选择器做一次
重命名。取消时将草稿另存为未选中的文件，原选择器完全不动。没有依靠两次提交。

[实测记录](../verification/evidence/order-pair-namespace.json)：每种构建各跑两个账簿、
表头先或明细先、选定或取消，共 8 组。初建、第一份候选、第二份候选、准备完成和
最终决定五个阶段，各用两个独立新进程正常重开，共 80 次读进程。每次检查完整行值、
两份摘要、归属、旧对象和回执；读取不改变目录对象、文件身份、修改时间或内容。
选定时得到 5 单 9 行、2205 分；取消后仍为 4 单 7 行、1785 分。两种构建结果一致。

这证明的是串行测试所有者正常关闭后，按一个根读取两份匹配影像。不做持久化屏障，
未验证并发写者、重启恢复、设备持久性、跨进程持读回收、权限或正式数据库接入；
不能据此升级订单发布条件 C、D、E。

## 进度二：相同总额不能代替备份集身份

两个合法账簿都为 5 单、9 条明细，合计 **2205 分**，根代次均为 1，两表版本
均为 4、5，表头和明细影像长度也恰好分别为 208 与 399 字节。不同之处是北账簿的
订单 301 / 304 分别为 **1200 / 705** 分，南账簿为 **1100 / 805** 分。仅按总额、
长度、版本或行数配对都无法区分。

[测试专用配对器](../verification/check_order_backup_set.py)从每套已选决定生成内容 ID，
绑定账簿、根决定摘要、代次、两表角色、版本、长度、行数与 SHA-256。两个成员分别
随附所属 ID 和摘要信息。先验明清单及完整成员，之后才在新目录使用已验证的字节
建立两表和选择器。ID 是内容标识，不是签名或来源认证；相同内容的再次备份仍是
相同 ID。只用本次自建的成套材料，没有修改任何备份内容或接收外部文件。

```sh
# 复用上一节的两个私有 Zig 程序及独立工作目录。
for mode in ReleaseSafe Debug; do
  python3 verification/check_order_backup_set.py "$WORK/order-pair-$mode" "$WORK"
done
```

[两个构建的记录](../verification/evidence/order-backup-set.json)一致。对清单、表头、明细
三个位置分别选择南或北账簿，每轮 8 种组合：

* 两套完全匹配，分别恢复到新目录，两个新进程各自核对全部业务行、回执及摘要。
* 四种表头与明细分属不同账簿，另两种成员成套但不属于选定清单，共六种均在
  创建目标目录之前拒绝。拒绝前后整个测试目录的对象身份、修改时间和内容不变。

这里只验证外部测试配对器与专用读程序的普通流程，不是生产备份 API，也不代表
在线一致性、跨库导入、介质持久性或 SQLite 备份接口替代。

## 进度三：两个独立读进程持有同一对旧表

[验证驱动](../verification/check_order_held_pair.py)对每个账簿、两种准备顺序、
正常选定或取消各运行一次。读者甲在第一份候选前打开，读者乙在候选决定已准备好后
才打开。两者先验证并保存完整的根决定，只向调用者返回订单。独立写进程正常选定或
取消后，另两个新读进程先读完两表。甲和乙在此期间一直存活，随后各自用保存的根
重新打开对应的两份影像并核验明细和金额，不重新选择最新根。

[实测记录](../verification/evidence/order-held-pair.json)：ReleaseSafe 与 Debug 各 8 组。
每个构建中 16 个持读进程持续读到 4 单 7 行；16 个新读进程在选定后读到 5 单 9 行，
在取消后读到 4 单 7 行。没有候选决定时请求选定或取消返回 `not-prepared`；本例唯一
新代已选定后再请求操作返回 `already-selected`。各 40 次正常拒绝没有回执，也未改变
测试目录的内容、对象身份或修改时间。以上状态不是按请求号查证结果。

按进度一用当前源码重新构建后运行：

```sh
for mode in ReleaseSafe Debug; do
  python3 verification/check_order_held_pair.py "$WORK/order-pair-$mode" "$WORK"
done
```

同一构建复跑进度一和进度二，业务结果摘要分别与原记录相同。此处只允许一个串行写者，
旧影像保留至样本结束，没有文件回收、并发写入、非正常退出或持久性验证。

## 进度四：按请求号核对一份已选回执

仍为只追加一张固定新订单的私有格式。每套账簿有独立请求号空间，只保留一次
新选择。准备时可分别使用 8305、8306，不从订单号推导请求号。首次 `confirm`
要求请求号、订单号、总额、明细条数和按行号排列的每笔金额与当前候选一致，
否则在选择前拒绝。此处订单一经确认永不编辑，故可直接从已选两表校对内容。
允许后续更正或保留多笔历史时，必须另存每笔原始请求的规范摘要，不能从当前
余额反推原请求。

| 操作 | 结果 |
| --- | --- |
| 查到本请求或以相同内容再次确认 | `confirmed`，返回同一份回执；再次确认不写文件、不增加代次。 |
| 还在准备、已取消或查询另一个请求号 | `no-selected-receipt`，只表示这一代没有该回执。不是回滚证明，更不是重发许可。 |
| 没有候选或候选与请求不一致 | `not-prepared` 或 `different-proposal`，均无回执。 |
| 已选同号但内容不同 | `request-conflict`，不返回原回执。即使总额相同也逐行比较。 |
| 已确认后再提交另一个号 | `capacity-reached`，本例没有第二个槽，不能借用第一份回执。 |

[独立查证驱动](../verification/check_order_request_receipt.py)每个操作均用新进程，
两种账簿轮换两个 ID，分别确认、取消。[两种构建各 8 组](../verification/evidence/order-request-receipt.json)：
4 份首次确认，8 次同内容确认取回原回执且未改写，4 次取消没有回执。用 520 − 100
代替 500 − 80（同为 420 分）以及另一张零金额订单，共 8 次同号不同内容被拒绝，
8 次另号确认也未串单。所有查证与拒绝均比较目录对象、修改时间和内容。
上一节持读、备份配对与分表准备的结果摘要均未变。

```sh
# 用进度一的命令重新构建当前验证程序。
for mode in ReleaseSafe Debug; do
  python3 verification/check_order_request_receipt.py "$WORK/order-pair-$mode" "$WORK"
done
```

此处不涉及并发写、查证不确定提交、旧回执淘汰、正常操作之外的恢复、
硬件持久性或产品接口。读取失败不能作为未查到回执处理。

## 进度五：第二笔提交后，第一份回执仍可查证

沿用进度四的验证程序，显式 `prepare_next` 才准备第二个固定槽；只调用
`confirm` 不会自动新增槽位。第一笔为订单 305（500 − 80 分），第二笔为 306
（单行，0 分）。第二个候选决定通过父摘要绑定第一份决定的原始字节。
读取第二代时还须核对第一代双表、两个请求号互异，以及新表完整保留旧行。
请求号查证只从当前选择及其绑定的第一代取回执，不扫描尚未选定的草稿。

[正常双笔验证](../verification/check_order_serial_receipts.py)把 8305 / 8306 两个
请求号顺序对调，分别在南、北账簿执行。第一笔总是提交，再提交或取消第二笔。

| 第二笔结局 | 可见根 | 订单 / 明细 | 合计（分） | 取回的已确认回执 |
| --- | ---: | ---: | ---: | --- |
| 提交 | 2 | 6 / 10 | 2205 | 305 原第 1 代、306 第 2 代 |
| 取消 | 1 | 5 / 9 | 2205 | 仅 305 原第 1 代 |

[ReleaseSafe 与 Debug](../verification/evidence/order-serial-receipts.json) 各 8 组。
每组两名持读者在两笔操作前分别固定初始根与第一代，最后仍能逐行读完原订单和明细。
每个结局由两个新进程分别重开完整视图，再由独立进程按号查证。每种构建在最终决定后
进行了 16 次原回执查询、24 次相同内容的重复确认，均未改写。同号新明细、串号和
未准备的第三笔均不能取得成功回执。两个结局的行数与金额也分别对照了
[已有 SQLite 逻辑样本](../verification/evidence/order-sqlite-reference.json)，
本次未运行 SQLite。前四项验证的业务结果摘要不变。

```sh
# 按进度一构建当前源码；只使用空的自有工作盘目录。
for mode in ReleaseSafe Debug; do
  python3 verification/check_order_serial_receipts.py "$WORK/order-pair-$mode" "$WORK"
done
```

仍是单写者、固定两笔、只追加不更正的私有验证。第二笔取消只移开候选决定，
已选根不变；保留草稿影像，不再复用此槽。前述备份测试只覆盖第一代。
没有实现通用回执历史、跨表检查点、实装事务、故障恢复或硬件持久性。

[转入原生 DB 的决定与禁入条件](order-native-entry.zh-CN.md)：下一步复用真实列与复合唯一键，先做无文件写入的双表准备器，不继续扩展私有格式。
