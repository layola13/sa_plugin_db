# SQLite 完全退出发布产品：可验收的兼容边界

**状态：未替代；未切默认，没有迁移或改写用户数据。** 终点是发布产品通过自有 `sa_plugin_db` 提供现有业务和公开接口承诺，不在安装或运行时链接、加载或回退到 SQLite。SQLite 仅可作为独立测试对照或经批准的、与发布产物分离的迁移工具。读多、单表或某个性能项目通过，均为中间结果。

## 当前受管写权限（替代下文旧版操作号与示例，不改变历史测量）

只读仍用 7 和 11。写接口只用 15；普通建表、唯一建表及普通、唯一、整批追加分别用 16、17、18、19、20。
旧宿主不支持时明确失败，不重试旧操作。新建对象不再只靠调用方 write；建表的每个输出对象均需逐项
`--allow-create=$PROJECT/具体文件名`。首次追加和 CSV 导入除了原读写权限外，还要给缺少的
`'--allow-create=$PROJECT/Orders_2026.wal'` 和 `'--allow-create=$PROJECT/Orders_2026.epoch'`。
两者均已存在则可只授调用方原有读写权限。是否需创建由宿主在持有写锁后决定；两道授权不足时不发表业务回执。
既有表不会被重建，替换旧接口文件才另需同名的 delete 许可。独立原生 FFI 不因此受限。

## 已钉住的直接证据

| 对象与固定版本 | 看到了什么 | 不证明什么 |
|---|---|---|
| [SCI prelude](https://github.com/layola13/sci/blob/6a90a9e7f8f4db6bcca83fd4c7bed0a15bd8ff83/sa_std/db/prelude.sa) 与[正本门面](https://github.com/layola13/sci/blob/6a90a9e7f8f4db6bcca83fd4c7bed0a15bd8ff83/sa_std/db/storage/plugin_sqlite.sa) | prelude 导入门面；`sa_std/plugin_sqlite.sa` 为相同内容的兼容副本。每份 14 个宏：开关、exec/query_json、prepare、五种 bind、step_json、reset、clear、finalize。两处 .sla 是导入路径。 | 14 个宏不是 28 个不同功能；源码导入不等于每个二进制都会载入 SQLite，也不是外部调用方清单。 |
| [Node 声明](https://github.com/layola13/sa_plugin_node/blob/ffe3fec1536d1e7fa9ea7f9c1998bff96bd25e44/node_extra.sai) 与[实际装载器](https://github.com/layola13/sa_plugin_node/blob/ffe3fec1536d1e7fa9ea7f9c1998bff96bd25e44/src/node_saasm_extra.zig#L9475-L9490) | 37 个声明与本版同名 Zig 导出对应。除了上述语句类，还有状态/版本、changes/last_insert_rowid、分步备份、session/changeset/patchset、tag store。此实现运行时动态打开系统库。 | 只查静态链接依赖会漏。某接口被声明、某符号存在，并不说明它已经接自有引擎。 |
| [SCI 原生低级 shim](https://github.com/layola13/sci/blob/6a90a9e7f8f4db6bcca83fd4c7bed0a15bd8ff83/src/runtime/sa_std/core_util.zig#L292-L310)、[C 发射](https://github.com/layola13/sci/blob/6a90a9e7f8f4db6bcca83fd4c7bed0a15bd8ff83/src/emit_c/binding_emit_task_chan_pthread_sqlite.zig#L66-L85)、[JS](https://github.com/layola13/sci/blob/6a90a9e7f8f4db6bcca83fd4c7bed0a15bd8ff83/src/emit_js/shims_misc_chan_mem_globals.zig#L367-L379) | 另有原生、生成 C/JS 的 prepare/step/finalize 固定返回实现及演示。它们与 Node 的真实数据库路径不同。 | 能链接、返回成功或声称有一行，不是结果正确。实际业务见证必须读回改变过的值、检查第二次取行和关闭行为。Windows 声明需另测，不能外推。 |
| [自有库 README](https://github.com/layola13/sa_plugin_db/blob/5451386493bb09326ef56ce544d8610e7c692829/README.md#L1-L22)、[事务入口与提交选择](https://github.com/layola13/sa_plugin_db/blob/5451386493bb09326ef56ce544d8610e7c692829/src/table.zig) | 现成的是有类型列存储和读句柄；实现有持久磁盘单表事务、WAL/检查点与另一种小事务提交路径。不同入口与输入可能走不同路径。 | 有 WAL 不等于完整 SQL、跨表原子性或所有确认/恢复要求已满足。进程正常重开不是断电证明。 |

范围：以上是指定版本的发布源、门面与声明。未在此把所有外部应用、所有发行包或平台标为已审，文档示例与测试引用也不计为现网使用量。PG/MySQL 客户端及 Redis 不是被替换的本地 SQLite 引擎。保留兼容符号名可以是合法设计；必须验证背后执行者，而非只删字符串。

## 封板顺序

1. **先保护数据。** 表名是 schema 标识符，不是访问授权；主根与所有附属文件须有对象级授权。持久写者须以已发布版本为准，不得凭本进程缓存确认别人的提交。正常串行换写者、并发写/读快照、事务可见性、重开、持久性与各平台分别列证据，不能互相代签。
2. **签业务与公共契约。** 把应用、发布目标、导出、后端/平台、数据类型、空值、错误、文件格式、快照与事务需求逐项记录。区分业务实际使用与对外已承诺的功能；对外 SQL 文本入口不能因内部应用只用点查而直接裁剪。记录旧 statement 生命周期、绑定/清理和结果类型；单独签备份、变更集、跨表订单与库存一起提交/回滚，以及旧数据读取或迁移。
3. **同一份业务输入，通过两个真正的引擎。** 数据与安装物固定；比完整结果、类型与排序、错误、确认后状态和恢复。分清已测能力、明确不支持、未测。并列测试夹具可以保留 SQLite，但不能把测试包装器、模拟返回值、关闭同步、降低隔离或静默回退当成功。性能另记完整事务或取完结果的吞吐、请求级 p99、CPU、错误和同窗散布；记录句柄/连接复用次数。
4. **只读迁移演练与回滚。** 不改旧库；向全新自有库导入自有夹具，核对逐表数量、逻辑值与关系/约束、索引结果、备份还原；验证中止与重复运行不影响原件。真实数据迁移、切流或删除旧数据均需单独授权，演练成功不是执行许可。
5. **发布门。** 在干净构建和未安装 SQLite 的隔离运行环境中，盘点发布包、依赖、动态装载与后端回退；所有对外支持的业务和接口走真实自有引擎，含错误与诊断。对照/迁移工具和依赖不进入发布产品。发布矩阵、产物哈希、执行过的测试名称/数量、原始结果、失败和跳过均可回溯。缺任一必需功能时保持未完成，不靠删除 API 或宣称只支持子集达标。

## 第一条已通过的业务见证（开发检出专用）

`python3 verification/check_orders_engine_contract.py /绝对路径/libdb.so /工作盘/测试目录`。两个引擎各自创建全新的测试库：自有库用已编译的公共 ABI、唯一索引和真实读句柄；对照用 Python 的原生 SQLite、WAL、FULL 同步和完整参数绑定。测试脚本不在 npm 发布的文件白名单，自有库驱动不导入 SQLite，未切换 SCI 或 Node 默认值。

同一订单流程：提交金额 9900 与 −250，持有读快照；另一次提交金额 0，另一次回滚金额 500。旧快照只看到前两笔，新快照和各自全新进程只看到三笔已提交订单；逐键比较、复核行数和完整性。输出中的 `null` 指该键无行，**没有**测试 SQL NULL 类型。此见证不证明通用 SQL、并发双写、跨表原子性、崩溃/断电恢复或性能。

### P0-A：已接入的只读命令，不代表整个引擎受限

Linux 上，配套 SCI 的可选插件 broker 操作 `project_read_leaf` 可供真实
`sa db init` 在只读模式下使用。示例（引号保留给宿主解释的 `$PROJECT`）：

```sh
sa db init Orders_2026.sadb-schema --stdout '--allow-read=$PROJECT/Orders_2026.sadb-schema'
```

此模式把标准 .sai 内容写到 stdout，不创建项目文件。授权条件同时包括插件清单与宿主对该文件的许可；
宿主目录绑定、平台或 ABI 不支持时不退回 CWD。插件在反序列化授权时不自行解释命令行权限。
当前仅支持项目根目录下的单个普通文件。原来会写 .sai 的 init、不在此模式下的其他 DB 命令、
底层表文件/锁/WAL、AOT/FFI、缓存及预构建产物均未由此证明隔离，不能据此替换生产 SQLite。

普通验收：用本地独立安装目录安装该版本，运行
`python3 verification/check_project_schema_cli.py <新sa> <隔离插件目录> <工作盘临时目录>`。
四个普通场景：未授权、仅授权另一文件、精确授权、声明读取的大于首个缓冲区的正常 schema。
允许输出逐字节 124 字节、两种拒绝无 stdout、均不生成文件。开发安装变量只用于加载这份隔离的插件；
不给读许可的命令仍须失败。正式签名发布和其他平台不在此记录内。

### P0-B：已验证的正常多写者子集

WAL 检查点计数器现在在同一个互斥区内搜索、更新并复制结果，不再把可能随底层表扩容移动的桶指针带出锁。
两个独立表的计数/重置用命名测试单独检验。另用 ReleaseSafe 真库，在同一个自有磁盘表上同时启动三个
独立客户进程，各做三笔单行显式事务；九个成功回执的行数及 epoch 恰为 1…9，新进程完整校验后的
实际行次序与按 epoch 排序的九张回执逐项相同。进程交错顺序不固定，不要求特定客户先提交。

```sh
zig build -j2 -Doptimize=ReleaseSafe check-acknowledged-writers check-writer-handoff
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe \
  -Msio=../sci/src/sa_io.zig -lc --test-filter 'WAL checkpoint counters return value snapshots'
```

此处的九笔是正常同步磁盘、单表、小显式事务；该生产路径走 legacy 提交。不是吞吐对照、崩溃或断电证明，
也不能证明 WAL 大批次、多表事务及其他写入口都正确。不能由此推断计数器问题是此前外部报告的根因。

### P0-B：Linux 显式事务的成功回执

在真实同步磁盘、修改了数据的 **sa_db_tx_commit** 中，表锁在打开对应目录时就持有该目录的可同步 FD。
正常数据发布成功后，在释放表锁前再次 fsync 同一目录，确认后才填写成功的行数与 epoch。
目录确认失败不等于数据已回滚：返回新的公开状态 **SA_DB_ERR_COMMIT_UNCERTAIN = 10**，消费事务句柄，
清空回执信息，调用者须用业务 ID 检查结果，不能盲重试。内存、显式不安全的 no-sync、未修改事务和
非 Linux 不因此取得同等保证。这个改变也不是对不受信任 FFI 路径的授权。目录命名空间需由可信宿主管理。

`zig build -j2 -Doptimize=ReleaseSafe check-acknowledged-wal check-acknowledged-writers check-writer-handoff check-table-identifiers check-sal-facade`。
普通完整的大批次验证有两个独立作者，每人每笔 4096 单；两个回执分别为 4096/epoch 1 和 8192/epoch 2，
新读者进入前观察到真实非空 WAL（245876 字节），随后完整核对 8192 行顺序和唯一性。交换先后顺序的
两轮结果均对。九笔小事务也全数可见；普通回滚、旧快照与新快照的订单对照仍与 SQLite 测试控制相同。

编译产物 libdb.so SHA-256 `4970ed0077e15ba2ea5416fc82dabfd084a01d6b28cabe694c70f942f82b9629`。
具名纯结果契约分别检查“确认”和“不确定”的公开回执表示。没有运行数据库故障注入、介质断电或崩溃测试；
ptrace 不可用，未声称得到 strace 数据。其他写 API 及较早的 I/O 错误如何区分未执行/不确定，跨表提交，
迁移/恢复、并发目录重命名和非 Linux 仍然开放。本节不作性能声明。

### P0-A：普通 init 的输出也强制走目录对象

本阶段**取代上面“默认 init 未覆盖”**的状态，不改变 ingest/verify/WAL/FFI 等未覆盖项。例：

```sh
sa db init Orders_2026.sadb-schema '--allow-read=$PROJECT/Orders_2026.sadb-schema' '--allow-write=$PROJECT/Orders_2026.sai' '--allow-create=$PROJECT/Orders_2026.sai'
```

普通 init 和 --stdout 共用同一条受限读路径，普通 init 不再从 cwd 打开/截断目标。
普通写权限不再包含创建。宿主调用者和插件清单都要授权 write + create；替换已有接口时两方还必须授权 delete
（调用者再加 `'--allow-delete=$PROJECT/Orders_2026.sai'`）。新插件只请求操作 15，不向老宿主重试 8。
宿主核准精确目标之后，在已绑定目录里私有生成完整 .sai，再原子发布。
生成文件按私有模式 0600 创建；这不是保留原对象 ACL/属主的通用文件编辑器。
在老宿主、缺少权限/受限目录或不支持所需 Linux 文件系统特性时明确失败，不降级成旧写法。
发布已经可见但目录未能确认同步时返回明确“不确定”，应先检查结果。此版本支持项目根目录里的直接文件名；
受管理的子目录路线仍开放。安装回归：四个只读用例和独立的创建/替换/拒绝用例，核对文件内容、标识、变更时间以及旧读者仍持有的对象。

### P0-B：订单已提交，但业务端没有拿到回执

`COMMIT_UNCERTAIN`（10）不是回滚。不要再次使用已经消费的事务句柄，也不要直接重放订单。
新进程用唯一业务订单号查询，再核对金额等不可变内容：同一订单同一内容可确认；同号异金额须停止并上报；
一次查询没有该订单只表明“当前快照未见”，保持待核对，不能推出原提交必未发生。实际业务还应核对币种、
账户等全部不可变字段。本例的模型只有整数订单号和有符号分值。

`zig build -j2 -Doptimize=ReleaseSafe check-order-reconciliation` 真实打开本地新建、有唯一索引的表：
正常写入 62401 / 495 分，驱动记录实际成功回执但不把它交给业务读取者。两次独立重开都确认同一订单；
金额 496 分报告冲突；另一编号的正常回滚保持待核对。最终仍 1 行、epoch 2，重提 0 次。
具名校验不向引擎注入故障，不模拟物理断电，没有从存储系统观察到状态 10；
覆盖的是**回执未交付时的应用行为**。引擎状态 10 的表示由前节具名纯结果测试覆盖。

### P0-B：先验证业务唯一键，再发出 WAL 成功回执

大显式事务原先按已暂存的 WAL 字节数选提交路径；该条件本身不能证明业务唯一索引已经检查。
现在在表的排他写锁内，**先**验证所有适用的唯一约束，再允许 WAL 发布。对于只追加、仅有普通
u64 唯一索引的事务，校验包含三部分：本批订单彼此、之前尚未 checkpoint 的已提交订单、
校验过摘要和结构的已落地索引。升序批只读现存缓冲，无序批用私有有界于行数的排序副本；
不改订单原有顺序。只要包含另一种唯一索引、或不是可证明的纯追加，就退回既有同步索引校验与发布，
不会因为第一条索引已过而给整笔开绿灯。已拒绝的显式提交清空四个回执字段，状态 9 是确定的
约束拒绝，不与状态 10（结果不确定）混淆。

`zig build -j2 -Doptimize=ReleaseSafe check-unique-order-ack check-acknowledged-wal check-acknowledged-writers check-order-reconciliation check-sal-facade`
在 Linux 实跑 11/11。真实 256 行批次生成 9786 字节 WAL；批内重复、与未落地订单重复、
与已落地订单重复都得到状态 9 和空回执，前两次拒绝不更改 WAL。后续合法逆序批提交成功，
新进程核对 512 行的全部主键与金额、epoch 3。另一个还有第二条唯一索引的表拒绝冲突，
维持 256 行、epoch 3；独立 SQLite 3.53.1 的普通快照、回滚与重开对照继续通过。
仅在修补后的库跑该业务验收，没有对旧版做漏洞复现。实测产物 SHA-256
`55049dcd4cd5a313fd74e91e941ca0c60c9df74be86ab03d821deffc84686aa0`。
不同索引形状可能有不同成本，历史批量数据不能作为此修补后的成绩；
跨表约束、其他系统、真实物理掉电和整个产品的 SQLite 替换均未由此闭合。

### P0-A：从受管目录读取已 checkpoint 的真实表状态（不碰 WAL）

要观察**上一次落地的 manifest**而不触发恢复或写入，用：

```sh
sa db status Orders_2026 --checkpointed '--allow-read=$PROJECT/Orders_2026.manifest' '--allow-read=$PROJECT/Orders_2026.meta.2'
```

这里的 `2` 是本例中的已发布 epoch；grant 不覆盖当前版本时明确拒绝，不自行扩大权限。
manifest 和版本化元数据都从宿主预先固定的项目目录对象分别读取，两次都需要清单与宿主许可。
第二个文件名只由合法表名和 manifest 的数值 epoch 推导，还须匹配声明、字节数、SHA-256、
表身份和各段行数总和。失败不流出半段状态，不打开列/索引/WAL，不调用可能 checkpoint 的
旧 `verify` 路径。输出标明 `view: checkpointed-manifest` 和 `wal_tip: not-read`。
因此它**不是最新已确认订单数**，不能拿它单独对账，也不证明所有列和索引文件内容正确。

真实安装的 Linux 宿主 `a22fd264…` + 插件 `cbb8e6d4…`：五种缺失、单项或旧版本授权均拒绝；
两个精确授权场景通过。256 笔已提交订单还在 WAL 时报告 epoch 1 / 0 行，WAL 内容未动。
测试中的独立读者显式完成 checkpoint 后另一次查询报告 epoch 2 / 256 行。
七次 CLI 调用都核对项目完整文件集与内容摘要不变。重跑：

```sh
python3 verification/check_checkpointed_status_cli.py "$SCOPED_SA" "$TEST_PLUGIN_HOME" "$TEST_PLUGIN_HOME/installed/db/current/libdb.so" "$OWNED_WORK_DISK"
```

只覆盖这个显式只读视图及当前 Linux 配套宿主。旧的无选项 status/inspect、verify、写入、
锁、缓存/AOT/FFI 并未因此获得目录对象隔离；不向未受信任的调用者承诺这些入口已经安全。

### P0-A：受管项目可读到真实订单行，而不只读元数据

`sa db row TABLE ZERO_BASED_ROW --checkpointed ...` 用相同的已发布版本，再根据该行所属段
分别向宿主获取其全部整数列对象。每个对象都需要自己的 read grant：仅允许 manifest / 版本元数据、
只允许 ID、只允许金额、只允许另一段均不能得到任何行字节。列文件名严格对应表名、段号、列号
和可选的规范数字改写 epoch；核对每个对象完整字节数与 SHA-256 后才输出。输出中的
`row_hex` 是该行固定宽度的原始小端编码，不是 SQL 字符串；`wal_tip: not-read`
始终明确说明这不是实时查询。例（以真正被引用的文件名为准）：

```sh
sa db row Orders_2026 0 --checkpointed \
  '--allow-read=$PROJECT/Orders_2026.manifest' '--allow-read=$PROJECT/Orders_2026.meta.2' \
  '--allow-read=$PROJECT/Orders_2026.col0.0.dat' '--allow-read=$PROJECT/Orders_2026.col1.0.dat'
```

仅接受 u8/i8/u16/i16/u32/i32/u64/i64 的非空普通整数列：最多 64 列、512 字节/行、
每个被读取对象最多 16 MiB、同一行所有列合计最多扫描 64 MiB。不支持的类型/大小明确拒绝。
为了核对文件摘要，这个版本会读目标段的整列，**不能拿它声称点查提速**。不检查或读取不相关的段、
索引和 WAL，也不证明未改造的 FFI、缓存、写路径和整个 DB 都已隔离。

已安装宿主 `a22fd264…` 和插件 `5e8f4fb6…` 的 12 个实际 CLI 场景，4 次成功、8 次
缺权或行尚未 checkpoint，并验证没有部分输出。覆盖两个段、负金额 -890、最后一行，
以及新提交仍在 WAL 时不可从历史视图读取。每次都核对项目文件集和完整摘要不变。
原来 7 个状态场景、10 个 schema 场景和唯一键提交验收也通过。

```sh
python3 verification/check_published_row_cli.py "$SCOPED_SA" "$TEST_PLUGIN_HOME" "$TEST_PLUGIN_HOME/installed/db/current/libdb.so" "$OWNED_WORK_DISK"
```

### P0-B：开始写事务 WAL 以后，I/O 失败不再被误作确定拒绝

打开 WAL、取长度和寻址等尚未开始写入的失败不因此变成“已提交”。但事务帧的
write 已经尝试，或者写完后 fdatasync/file sync 无法确认，均有可能已有完整或部分字节：
现在沿引擎、FFI、命令映射返回 `COMMIT_UNCERTAIN`（10），而不是依靠通用文件错误猜成
格式错误/回滚。原显式事务句柄已消费，回执保持全零；按业务编号重新核对。成功路径仍执行原同步，
不跳过完整帧、索引约束或目录确认。现有其他 epoch-group/background 写入路径没有拿到同样结论；
legacy 发布的中途 I/O 结果等仍需分别界定。

具名纯状态检查和真实 13/13 ReleaseSafe 构建/常规 WAL、独立作者、唯一约束与业务对账通过；
底层 Linux 产物 SHA-256 `941dcd0c8af4fca4887b3e0d1ec2aa144a178a4ab3d3de04f2c25129e451d1a3`。
两项纯检查验证阶段分类和 ABI 10 的表示，未注入 I/O 故障、未宣称设备真返回错误或经历断电。

### P0-A/B：Linux 显式写事务把 WAL 绑定在原已打开的目录上

Linux 大事务的 WAL 不再按 `begin` 时的目录字符串重新打开：在写者持有的原目录描述符下，
只打开原表名生成的普通单链接 `.wal` 文件。已存在的文件先只定位，核对设备、挂载和 inode 后才追加；
创建使用独占新建和原 umask，写完必须同步文件，若为新文件再同步父目录，并在回执前核对原目录内
仍是同一对象。不能完成必要的内核对象检查时不会退回当前目录/普通路径。未开始写入的对象错误
为 `SA_DB_ERR_IO`（8）；写入尝试后确认不了则沿用 `COMMIT_UNCERTAIN`（10），不是回滚保证。

实际 ReleaseSafe ELF `b57959600b96b9f0026f2c32f4f062689d1d54e1118d42579f14ad79ec40dea4`：
自有目录正常归档改名后，已开始的真实 256 行订单事务在原目录对象新建 9,786 字节 WAL；另一个进程
按归档名追加 256 行，WAL 达 19,572 字节，前一段逐字节不变，旧目录名未重建。第三个进程核完
全部 512 行 ID/金额（epoch 3）。普通多进程写者、8,192 行两批次、唯一约束和业务回执核对仍通过；
持有/重开快照及回滚的单表流程与仅用作测试的 SQLite 3.53.1 相同。重跑：

```sh
zig build -j2 -Doptimize=ReleaseSafe check-pinned-wal check-unique-order-ack check-acknowledged-wal check-acknowledged-writers check-order-reconciliation check-sal-facade --summary all
```

这是锁持有期间**一个 WAL 写入对象**的绑定，不是对外部原始 FFI 传入的初始根目录做宿主授权。
未在此阶段封闭写锁文件、其他分组/后台 WAL、普通 checkpoint 和全部列/索引路径；不宣称持有锁时
一般元数据也已完全支持改名。策略需要 Linux openat2/statx 等支持；本阶段不改变其他系统。
上面是正常重开和目录改名，不是注入故障、设备断电或整库替换证明。

### P0-A/B：阻塞写者和非阻塞读侧选举使用同一锁文件对象

Linux 持久表的两种加锁入口都只使用原目录对象内、从已验证表名生成的 `.write.lock`。
新建与原有普通文件分别处理，现有文件先只定位，再核对类型/链接数/挂载/设备/inode，
不会截断。继续用同一套系统排他文件锁；阻塞写者获得锁后再次确认名字与所持对象相同，
非阻塞选举在占用时立即交还而不等待，释放后可再次竞争。锁与原目录一起持有到释放，
不向调用者交出 FD。内存表、已有显式非持久模式和非 Linux 路由在此阶段未改。

Linux ReleaseSafe 真实插件 `5afdcf83e01e5deaa284de362c5c7ce0ffb3b1cb117deb9e66a0d7c99536722f`。
具名普通选举检查确认：同表正在持有时非阻塞竞争失败，另一张表同时成功，自有目录归档改名后
仍然竞争同一把锁，释放后再获得。17/17 构建及真实 ABI 流程通过：3 个进程 9 个单笔独立回执、
2 个写者共 8,192 行的完整校验、512 行归档改名、唯一键/业务核对。单表持有快照、回滚和重开仍与
SQLite 3.53.1 测试对照一致。可重复运行上节命令并加 `install`；独立具名检查为：

```sh
zig test src/pinned_wal.zig -O ReleaseSafe --test-filter 'normal writer elections'
```

锁的对象绑定和互斥不等于宿主对初始目录的授权，也不是跨表原子提交；历史列/索引和恢复路径、
真实硬件掉电、其他操作系统仍不能由本结果代签。没有修改主分支、迁移数据或切换数据库默认值。

### P0-B：跨进程持有的旧快照与已确认写者

新增独立测试目标（不参与产品构建，不会给产品增加 SQLite 依赖）：

```sh
zig build -j2 -Doptimize=ReleaseSafe check-cross-process-order-snapshots --summary all
```

独立读进程先固定 256 张订单的快照；独立写者由管道标记“已暂存 256 张”和“真实提交已返回”，
不靠 sleep 猜事件顺序。读者在暂存中、确认回执之后都保有同一旧快照。全新进程打开以及原读进程
关闭再打开都看到完整 512 张。两种谁先打开的顺序都在全新的自有表上分别验证，以免第一个读者的
checkpoint 帮另一个掩盖陈旧缓存。每次按全部 512 项 ID 查存在性、已存在项逐一读真实行并核对
有符号金额，而不只比行数。旧逻辑内容 SHA-256 `3df3d969e6200e93e1a1865b4f583151db05ba5dd3107e6d6fd4221600427e48`，
新内容 `f8f9d7591824ac7e1890ef610d2ac184eb475e238b5d72623a691d29fd43950f`。

已验证真实 Linux ReleaseSafe `5afdcf83…`（上节完整 SHA）；3/3，测试专用 SQLite 3.53.1
`WAL` + `synchronous=FULL` 两种顺序的五个业务观察点均相同。不是跨表事务，未测试重启系统、
设备断电或真实生产数据，也没有并发性能结论。

### P0：持久化建表不等于重置现有业务表

Linux 的 `sa_db_init_schema` 在原已打开目录的同一排他 `.write.lock` 内，先检查固定引擎对象
`.manifest`、`.meta`、`.meta.0`、`.wal`。已存在时明确返回 **`SA_DB_ERR_TABLE_EXISTS`（11）**
并清空结果，不把新旧 schema 当成删除/迁移许可。无法确定对象是否缺失时拒绝；调用方应打开核对，不能
以移除文件、忽略错误或静默清库重试。预置的普通输入 schema 仍可用于第一次创建。此阶段不推断每种历史
孤儿文件的含义，不改变内存/显式非持久模式或其他系统；原始 FFI 根参数仍不是宿主能力。已有隐式重置
预期的调用方必须显式处理状态 11；这不是 SQLite 的 SQL 解析器或一般迁移工具。

实际 ReleaseSafe `74fd24d1d1dbb714299dbeaed23196bec8a0c9871bfb954c8c9b7089caf97fd2`：
256 张真实合成订单已提交，分 WAL 尚未折叠和已 checkpoint 两种状态，各由新进程提交同一或另一份
合法 schema，四个结果都是状态 11 且回执全零，所有文件名与内容 SHA 不变。新进程核完所有金额，
仍是 256 行、epoch 2。两个并发正常初建同一张空表，恰好一个成功、一个得到 11，独立读者随后能打开。

```sh
zig build -j2 -Doptimize=ReleaseSafe install check-create-keeps-orders check-pinned-wal check-unique-order-ack check-acknowledged-wal check-acknowledged-writers check-order-reconciliation check-cross-process-order-snapshots check-sal-facade --summary all
```

21/21。以上只在新建自有夹具上验证新版本，没有操作真实数据库或在旧版重演事故。

### 受管首次建表准备：目录和权限之外的纯格式构造

`prepareInitialTableImage` 只消费已取得的规范 schema 文件名及字节，与普通引擎共用 schema 编译、初始表结构、列类型、接口输出和 manifest 类型；不访问路径、获取权限或写盘。构造出的版本 0 元数据、manifest 和 SA 接口，已在具名 Linux ReleaseSafe 检查中与同一 schema 通过真正持久引擎产生的三个文件**逐字节相等**。只通过此检查尚不能创建受管表；根权限、原子发布及安装态业务回归应单独验证。

```sh
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'initial managed table image exactly matches'
```

### P0-A：真正安装态的受管首次建表

`sa db init schema` 仍是生成 SA 接口；新增的 `sa db create Orders_2026.sadb-schema` 才是在固定项目
目录内首次创建持久原生表。输入 schema 已存在，建表不改它，不覆盖已有文件。往已存在的表写订单不是
此授权的一部分。`create` 不能替换旧目录、恢复半成品或迁移 SQLite。

示例中 `$PROJECT` 是 SCI 的权限标签，使用单引号保留。命令没有要求删除权限：

```sh
sa db create Orders_2026.sadb-schema \
  '--allow-read=$PROJECT/Orders_2026.sadb-schema' '--allow-read=$PROJECT/Orders_2026.meta' '--allow-read=$PROJECT/Orders_2026.wal' \
  '--allow-write=$PROJECT/Orders_2026.write.lock' '--allow-write=$PROJECT/Orders_2026.sai' \
  '--allow-write=$PROJECT/Orders_2026.meta.0' '--allow-write=$PROJECT/Orders_2026.manifest' \
  '--allow-create=$PROJECT/Orders_2026.write.lock' '--allow-create=$PROJECT/Orders_2026.sai' \
  '--allow-create=$PROJECT/Orders_2026.meta.0' '--allow-create=$PROJECT/Orders_2026.manifest'
```

前两种历史控制文件 `.meta` / `.wal` 的缺失需要读授权来确认。宿主自己的策略和插件 manifest 均需通过；
源码名只接受规范标识符，不把 argv 内授权文字当成实际权限。接口、初始元数据和最终 manifest 使用原生
引擎的格式。宿主只创建新的 0600 对象，先锁、准备并同步前置文件，最后发布 manifest、同步原目录并确认
其命名对象。普通初建回执 `table / rows: 0 / epoch: 0 / publication: confirmed`；已有表、已存在接口或
老宿主不退回不受管路径。若在首个对象可见后不能确认发布，会明确返回未确认：附属文件可能保留，不能
猜测已回滚或自行删除重试。没有把多个文件说成一次原子重命名。

Linux x86-64 实际宿主 SHA-256 `e3171fd42913691affcfb0a71345534a9b9c3fa61ca50e548079cae8ef2bb3bc`，
实际安装的插件 `a7d04dc97b4dea057c1a468b0df631e6436e4362773c2005804b77667d9e9b3f`。
无权限 + 分别缺一项共 8 次拒绝，文件集和每个内容摘要未改；原已支持受管读的旧宿主明确拒绝。
两路真正并发的 CLI 首次创建恰好 1 成 1 拒，已生成的接口或已有表也不覆盖。另一个**可信原生进程**对这张
表建唯一索引并写 256 个订单，新进程核过全部 ID/金额（epoch 2）。这是本表格式与原生存储兼容证明，不是
声称后续原生 FFI 写入经过该宿主授权。原有受管行读取的 12 项回归也通过；未测试真实掉电、用户数据或非 Linux。

```sh
python3 verification/check_managed_create_cli.py "$SCOPED_SA" "$TEST_PLUGIN_HOME" "$TEST_PLUGIN_HOME/installed/db/current/libdb.so" "$OWNED_WORK_DISK" --previous-host "$PREVIOUS_SCOPED_SA"
```

### P0-B：引擎统一确认，避免便利写入口漏掉最后的目录屏障

最终目录确认从单一显式 C 包装层移到 `commitWriteTransaction` 的共享引擎边界；真实 Linux 持久
事务在释放它自己的写锁前，用原目录 FD 完成确认。显式接口不重复 fsync。代码核对：除了
`sa_db_tx_commit`，还有 35 个直调 C 写接口（普通 insert、定型的 update/upsert/delete 族）会经过
该边界。这 35 个接口现在先验证并清空回执与适用的插入数；确定拒绝或不能确认时不会把调用者上次的
成功数字当新回执。状态 10 不是回滚；原有内存、无修改事务与显式非持久模式不会凭空增加目录确认。
不涵盖未走该引擎入口的其他 qmod/epoch、备份/恢复或整个操作系统。

Linux ReleaseSafe ELF `0cb42ce101ee50ab939ad01c1d499bdb7e9ee60af442b95e586f37ac7fd668e3`：
21/21 相关构建，另一个 `check-direct-order-receipts` 3/3。通过实际 C ABI，5 次普通插入/更新/删除
成功，2 次唯一约束拒绝返回状态 9、所有回执清零，适用的插入数也为零。另一进程读完唯一剩余订单
`301 / 1195`、epoch 7，与测试专用 SQLite 3.53.1 的绑定语句结果相同。具名纯状态与 ABI 映射各
1/1，不表示实际硬盘出错；35 是源代码覆盖的入口数，不是 35 种类型都逐一动态验证或新的性能成绩。

```sh
zig build -j2 -Doptimize=ReleaseSafe check-direct-order-receipts --summary all
```

### P0-B：小事务可恢复标记和失败阶段

Linux 持久小事务的 `.tx.E.commit` 是恢复代码可采用的凭据，不能把它同最后的 `.manifest`
混为一物。现在引擎区分四个阶段：尚在准备、版本元数据可能已出现、已尝试发布 commit 标记、该标记
已可见。进入版本元数据阶段后，如果失败，保留 pending 哨兵；这样没有 commit 标记的候选不会被
误当成无标记的历史版本。准备 commit 标记所需的 JSON、私有文件写入和同步失败仍返回原错误；
从真正尝试 rename 标记起，再次确认不了则返回 `COMMIT_UNCERTAIN`，不能当成确定回滚。可正常
发布时仍先版本、再 commit 标记、再 manifest，随后清理 pending；最终目录确认仍由共享引擎持锁完成。
这只限定受管阶段的状态含义，不表示所有旧数据/列文件或物理断电均已解决。

具名纯状态检查覆盖四阶段及确定约束拒绝。真实正常小事务中，经公开 ABI 确认的订单 `62401 / 495`
留下 epoch 2 的 commit 标记和 manifest，两者指向同一个版本元数据，长度和完整摘要与文件相符；
发布完成后不再有该 epoch 的 pending，新进程按业务 ID 可重复核对且未盲目重提。Linux ReleaseSafe
`7ebb167dd26fb68f3a0de294ec869cea07564b693501f00d9a78ee6d5049d457`，23/23。没有注入存储故障、
没有从设备观察到 10，也未做物理掉电测试。

```sh
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'legacy commit marker phases'
zig build -j2 -Doptimize=ReleaseSafe check-order-reconciliation check-direct-order-receipts --summary all
```

### P0-B：首次同时读取时的快照注册

读取句柄分片表只初始化一次。发布「已初始化」使用 release，两个检查点均为 acquire；调用方看到
标志后才能使用已构造的分片互斥锁和映射。后续句柄仍按分片加锁，本改变不重新定义快照或事务语义。
Linux ReleaseSafe 原生库 `f888b4c8550e9e9a75fc776597ec2822f4573dbba961cc2ad790cab567d2bbfd`，
相关 15/15 构建步骤。真正的新进程第一次调用读表时，4 个线程分别打开、持有并关闭独立句柄；
各自读完相同 epoch 2 的 256 个订单并核对 ID 和带符号金额，共 1,024 行匹配。建表、写入和预先
形成 checkpoint 在其他进程中完成。不是竞争检测器、断电测试或任意线程时序的穷举。

```sh
zig build -j2 -Doptimize=ReleaseSafe check-threaded-reader-start --summary all
```

### 可实际执行的受管 SQL 子集：按一个整数绑定过滤已发布订单

新增普通命令形状（下例省略按项目和清单配置的各文件读许可）：

```sh
sa db select Orders_2026 --checkpointed 'SELECT CENTS,ID FROM Orders_2026 WHERE CENTS=?' --bind-i64=-12
```

SQL 先编译成列选择、逻辑表和谓词，数值或 SQL NULL 通过独立的 `--bind-i64=N` / `--bind-null`
输入，不拼 SQL。列名来自核对过摘要的版本元数据；表名必须匹配命令明确指定的表，SQL 文本不是
路径。清单和版本元数据要有读权限；全部相关分段的谓词/投影列也要逐对象核准并验证完整字节数和
SHA-256；重复选取同列不重复打开。程序直到最后一个分段也验证完才向调用方输出一份 JSON，
包含 `view`、`wal_tip`、`epoch`、列名及所有匹配行。缺少后来分段的授权时，不先返回前面的部分结果。
只投影并过滤 ID 时无需额外读取金额。产物不调用 SQLite；SQLite 仅用于单独的测试对照。

有意不接受未实现的 SQL：最多八个未加引号且非关键字的 ASCII 投影名、一个表、
`WHERE column = ?` 或 `?1`、整数/NULL 一个绑定，无汇总、排序和跨表语义。只读该 manifest
的非空普通整型列；返回值必须可表示为 SQL 的有符号 64 位整数，不会截断超界 u64。NULL 与等号
比较不匹配，仍执行原计划的权限检查。最多一百万余行（1,048,576）扫描、4,096 分段、4,096 条结果；
相关列数据每个对象不超过 16 MiB，全查询累计不超过 64 MiB，越界整次明确拒绝。未约定未排序
查询的行序。既不读未折叠 WAL，也不自动触发写入检查点。这里只是一次调用内的 prepare/execute，
不是可复用的 Node 语句句柄，未迁移现有业务调用方。

Linux 真实 CLI 主机 SHA-256 `e3171fd42913691affcfb0a71345534a9b9c3fa61ca50e548079cae8ef2bb3bc`，
安装库 `24bedf45f756fc261d17872bd068611f80ba4b977eb98d8faa6f64948dcce31d`。14/14 次完整调用
（9 成功／5 明确拒绝）；成功结果逐一对照 SQLite 3.53.1 的独立绑定执行，包括相同金额多行、
最小/最大 i64、NULL、重复投影、列选择；262 条已发布订单之外又有 256 条已获写回执但只在
WAL 中的记录，本接口没有错报可见或改动它。12 个既有逐行 CLI 用例也全过，输入项目各文件摘要
不变。纯语法/整数宽度 1/1；相关 ReleaseSafe 构建步骤 11/11。不是 SQLite 全替代或性能验收。

```sh
zig test src/read_select.zig -OReleaseSafe
python3 verification/check_bound_select_cli.py "$SCOPED_SA" "$TEST_PLUGIN_HOME" "$TEST_PLUGIN_HOME/installed/db/current/libdb.so" "$OWNED_WORK_DISK"
```

### P0：显式事务把跨进程通知与 WAL 绑定在同一目录

跨进程只读缓存把 `TABLE.epoch` 的修改时间当变更提示，不是数据库的事务 epoch 或成功回执。
Linux 持锁的显式持久 WAL 提交现在在写 WAL 前，从该锁已绑定的目录打开真正的通知对象；
小事务在它自己持同一目录锁时也走此路径。保持空文件，在同一个已识别的普通单链接 inode 上把
时间推进，fsync 元数据（新建还要确认父目录），重读时间并核对仍是同名对象，才继续发布。
不能确认证明时返回存储不可用，不回退 cwd、不删除对象，也不把未呈递的新业务事务记为已确认。
没有改内部由调用方持锁的 checkpoint、通用 qmod/epoch 发布或其余按路径写的文件；
尚非完整的任意项目写授权。未引入对物理断电或所有故障时序的结论。

Linux ReleaseSafe 原生库 SHA-256 `9cdac09eced6e907862b49a65f28d64ffc97381b059b189ee3afed36f3802f6f`。
具名单位用例 1/1：目录改名之前已持有通知文件的正常观察者，看到了同一对象的 mtime 继续向前。
实际 C ABI 也在持写事务期间把自有私有目录归档：首次提交后新通知和 9,786 字节 WAL 都在原目录对象，
第二独立进程向相同 WAL 追加至 19,572 字节；通知文件 inode 相同而修改时间向前。第三读者核对了
512 条 ID / 金额、epoch 3，旧路径没有重新出现。相关构建 15/15，包括干净重开的多进程快照、回执、
订单核对与既有小事务流程。这不是异常输入或故障注入测试，不申报性能。

```sh
zig test -OReleaseSafe --dep sio -Mroot=src/pinned_wal.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'an existing ordinary change listener'
zig build -j2 -Doptimize=ReleaseSafe check-pinned-wal check-cross-process-order-snapshots check-acknowledged-writers check-direct-order-receipts check-order-reconciliation --summary all
```

### 受管添加订单的前置：生成与原生相同的事务，但不自行写盘

准备函数只接收表标识、manifest/元数据/WAL 字节和分开绑定的整数，不打开文件。只认最多八个
非空普通整数列、无索引/字典/blob 且容量足够的单表；不会把带唯一约束的表视作无约束表。
对不超过 1 MiB 的已有日志，先用引擎的帧长度和 CRC 解码，再要求所有行事务是完整、连续的正常
INSERT，位置、基准和结束 epoch 均相符；不执行恢复，也不会接在截断、更新、未知或未完成事务之后。
新的单行记录和 begin/commit 复用原生序列化器；产物只是带输入摘要的提案，不是写入、授权或回执。

真实空表先通过引擎提交 256 笔记录，再经正式的单行 WAL 事务提交第 257 笔 62401 / −495 分。
相同事务号下，准备器产生的整段字节与实际已确认日志后缀逐字节一致；继续准备第 258 行时能看见
先前完整的两个事务。另检查给无符号字段绑定负数及新建真实唯一索引后拒绝准备。具名单位 1/1，
原生 ReleaseSafe 构建 13/13，库 SHA-256 `f238bbf5ec16bb182b7e44e15ca9fe46dc916667449b479fcdc0aa4a30431c31`。
后续宿主必须逐对象授权、持锁重验这些摘要和待恢复状态、推进通知并同步文件与目录，才可报告提交。
本节未发布托管 DML、测试物理掉电或迁移 SQLite。

```sh
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'ordinary bound order plan'
zig build -j2 -Doptimize=ReleaseSafe check-acknowledged-wal check-unique-order-ack check-direct-order-receipts check-sal-facade --summary all
```

### 实际托管 DML：仅无索引表上的一条参数化 INSERT（Linux x86-64）

真实安装的插件已可执行 `sa db insert Orders_2026 'INSERT INTO orders_2026 (CENTS,ID) VALUES (?1,?2);' --bind-i64=-495 --bind-i64=62401 …`。绑定独立传入并重排至物理列；必须列全、1–8 个普通非空整型字段。SCI 需要原子核对并发布 WAL 的专用操作 10；旧宿主明确拒绝，不回退到进程目录或 SQLite。每次需要上述九个表对象的读权（manifest、版本元数据、兼容/待恢复控制、写锁、WAL、epoch）和锁/WAL/epoch 的写权，插件自身清单也须授权。WAL 含新帧最多 1 MiB，已有字节只接受完整、连续、可校验的原生 INSERT 事务。锁忙/计划已过期是明确未写入；一旦有可能发布而最终证据不全则为 uncertain，不是回滚，也不能据此重交。

真实宿主 SHA-256 `cc6e64da3027184412e2502110b2c5e4c0f5c5bd9da27f183c16338937e4d46b`；实际安装的 Linux 插件 `758ca6c64a22ed21e8f1f99f74a3bc4048abbea9873700d6c835f62ae859ae20`。宿主构建 3/3、其普通双计划具名测试 1/1；插件构建及原生校验 13/13，SQL 解析 2/2。下列已安装 CLI 验收逐项去掉 12 个调用者授权、使用旧宿主、或让正常写者持锁，均明确拒绝且项目文件摘要和 mtime 不变。两次确认写 rows/epoch=1/1、2/2，WAL 从 96 至 192 字节，WAL 与 epoch inode 保持、通知时间推进；另两个竞争请求本次一成一拒，拒绝者没有重试。独立原生读者折叠 WAL 后，托管写在新清单上继续；最终四条完整订单与仅作测试的 SQLite 3.53.1 相同。在建立真实唯一索引后，新写入明确不支持且文件未改。既有参数 SELECT 14 项、行读取 12 项、建表 8 个缺权项也复验。

```sh
zig test -OReleaseSafe src/read_select.zig
zig build -j2 -Doptimize=ReleaseSafe install check-sal-facade check-unique-order-ack check-direct-order-receipts check-order-reconciliation --summary all
python3 verification/check_managed_insert_cli.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$INSTALLED_DB_LIBRARY" "$PRIVATE_WORK" --previous-host "$PREVIOUS_HOST"
```

这不是完整订单对账：`--checkpointed` 在未 checkpoint 时可能看不到已确认行；`--current` 此阶段明确不可用，不能把旧快照的 miss 当作重交依据。下一道门槛是在同一托管通道以业务 ID 做提交后的最新读取、与旧快照区分，并强制与证明唯一约束。恢复、通用写操作、跨表、其他平台、真实介质掉电及替换交付依赖均未由本节验证。

### 真正的最新读取：`sa db select TABLE --current`（Linux x86-64）

新操作 11 将预期清单与完整 WAL 在同一张表的共享锁下捕获；这才是本次读取的时间点。投影与过滤沿用同一参数 SELECT：基于相同清单哈希校验 checkpoint 文件，叠加连续且全部提交的普通整型 INSERT 事务，结果整体返回；没有恢复、写回、隐式 checkpoint、部分结果或回退到旧快照。清单变化、写锁忙、旧宿主、未支持的 WAL 或超过本节上限时，明确不可用；权限不足报告拒绝。读完以后表仍可继续发展，一次调用不是长期持有的事务。

以 `Orders_2026` 的普通业务夹具验证：确认 #62401/−495 和 #62402/725 后清单始终为 epoch 0；原先持有的原生只读句柄仍为 0 行 / epoch 0，显式旧 checkpoint 查询 miss，新的托管 `--current` 查询却在没有 checkpoint 的情况下返回正确行及真实 epoch 1/2。一次原生 checkpoint 之后，再次托管写入时，新的当前查询分别读到磁盘旧行和新 WAL 的行。与测试专用 SQLite 3.53.1 比较，全部内容一致；8 个缺少单项读授权、旧操作 10 宿主、写锁忙和缺少所需列文件均拒绝，文件摘要和修改时间未变。订单没有重发。无索引写原有 12 个缺权、旧宿主、竞争写及单据验收继续通过；checkpoint SELECT 14 项、行读取 12 项回归通过。

同样使用前节的 Linux 构建与本地具名测试；本节独立宿主与安装插件 SHA-256：
`9eb9c0f6ea127efa4a49e872e95809de4c7526036f3c1b7986f34d01c7d5c387`，
`4b2e42aea3ba529b56e690168273ac491b1b3dc675f8b40c416f35f7ca72f37e`。
```sh
python3 verification/check_managed_insert_cli.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$INSTALLED_DB_LIBRARY" "$PRIVATE_WORK" --previous-host "$PRE_INSERT_HOST" --previous-view-host "$PRE_CURRENT_HOST"
```
仍是有界无索引整数表（WAL ≤1 MiB），不是通用事务会话，也没有在同一托管通道证明唯一业务键；这样的当前读不能单独提供跨次提交的幂等保证。未迁移或切换任何产品。

### 已声明的 u64 业务键：同一路径写入、读最新并对账

在普通参数 INSERT 后加 `--require-unique-u64=ID`。这要求正好存在一条声明的单列 UNIQUE u64 索引，列名、类型及格式都须吻合；不会给没有唯一约束的表补一个想象的主键，也不会在旧宿主上降级成普通写。插件生成完整原生 WAL 候选；SCI 操作 12 在持有同一写锁时，根据目录对象读权及完整哈希，核对索引、全部键列、键与物理行号的对应关系，以及所有尚未 checkpoint 的已提交行。包括待提议行最多 65,536 行，WAL 含新事务最多 1 MiB。合法重复返回明确“未发布/业务键已存在”；调用者应读最新行核对金额。锁忙或计划陈旧不是提交确认。普通无索引 INSERT 不变；不同的唯一约束、旧索引版本、多指标和超限状态明确拒绝。

用真实宿主 SHA-256 `d27939a63865b8612893b4b34c43e3eccb373ddef35c8fee801a75bd2d55476c` 和实际安装插件 `34f6f9d012b93d0c5d531c08a5f663b0cf13658f3713df2ae045f638f6912227` 验证。夹具先用受信原生引擎声明真实唯一索引，此后测试中的订单写与对账均经安装后的 `sa db insert/select`。第一笔 #62401/−495 正常提交但故意不给应用回执：checkpoint 仍 miss，先前持有的读柄仍是 0 行/epoch 1；全新的 `--current` 按 ID+金额对账两次均确认，不同金额得到冲突，不存在的键为待核实，盲目重发 0 次。

在 WAL 未 checkpoint、以及独立读者完成 checkpoint 后，分别有正常重复业务输入明确拒绝，全部项目文件 SHA/mtime 不变；两个合法并发请求用同一新 ID、不同金额，恰好一个获确认。分别不给落地索引或键列读权时也不改变文件。新增合法行后独立重开三笔完整订单、epoch 4，全部与测试专用 SQLite 3.53.1 一致。原无索引写、旧宿主拒绝以及 14 项 checkpoint SELECT 回归仍通过。应用未获回执不等于复现了设备故障；没有通用托管 CREATE INDEX、跨表事务、生产迁移或完整替换的结论。

```sh
python3 verification/check_managed_unique_order_cli.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$INSTALLED_DB_LIBRARY" "$PRIVATE_WORK" --previous-host "$PRE_UNIQUE_HOST"
```

**托管声明准备（未发布 DDL）**：纯函数由同一 schema 解析、原生初始元数据与索引构造器生成两个代际。用 ID 在物理第二列、金额第一列的普通夹具，在临时目录真实运行原生“建空表 → 声明 UNIQUE u64”，对 `.sai`、`.meta.0`、`.meta.1`、空索引和最终 manifest 五份内容逐字节比对，全部一致；明确拒绝把普通有符号金额列作为 u64 键。未因此在真实项目创建任何表、授予权限或交付一个托管 DDL 命令。
```sh
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'first unique order image equals'
```

### 真正的全托管订单库创建（只建立全新的表）

`sa db create Orders_2026.sadb-schema --unique-u64=ID` 现在可直接创建带一条真实唯一键的普通整数表，不再要求受信程序替它提前建索引。由宿主固定目录对象；具体授权须覆盖 schema 和保留控制，不能只给表名。以物理第 0 列的 ID 为例，后缀如下（均以同一表名为前缀）：

- 读：`.sadb-schema`、`.meta`、`.wal`、`.epoch`、`.meta.2`、`.tx.1.pending`、`.tx.1.commit`、`.tx.2.pending`、`.tx.2.commit`。
- 创建/写：`.write.lock`、`.sai`、`.meta.0`、`.idx.u64.0.1.dat`、`.meta.1`、`.manifest`。若 ID 在第 1 列则索引对象为 `.idx.u64.1.1.dat`，不能借用第 0 列的权限。

旧版本元数据、空索引与新版本元数据先落盘，最终才发布 epoch 1 的清单；不覆盖已存在的项目对象。拒绝不被支持或缺权的请求，不调用旧的路径式 FFI 来凑成功。Linux 实装宿主 SHA-256 `7200d852c3b95b4a4b5eb8966706b309a2a7cebccad40fdd61c1b8fd7f3d8f9a`，安装插件 `1d66d702d600c408b4e950f76be31be24637ecb25eb8e0afdd5be70192e2d6b0`。宿主构建 3/3，插件原生/业务检查 13/13。十五项缺权逐项拒绝且文件 SHA/mtime 不变；旧宿主拒绝，两个并发新建恰好一个获得确认；再次新建不更改已有数据。同一业务工作流自新建、唯一订单写、未 checkpoint 时按 ID 对账到独立重开三笔订单/epoch 4，和测试专用 SQLite 3.53.1 一致。另一个真实安装测试交换物理列顺序，#97001/−140 正确，重复 ID 仍明确不发布。

```sh
python3 verification/check_managed_unique_order_cli.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$INSTALLED_DB_LIBRARY" "$PRIVATE_WORK" --managed-create --previous-create-host "$PRE_UNIQUE_CREATE_HOST" --previous-host "$PRE_UNIQUE_WRITE_HOST"
```

此处原生句柄只用于独立观察/重开，不再用于建索引或写业务订单；以前使用原生预声明索引及普通无索引建表的回归路径仍通过。这里没有给现有表加索引、物理掉电证据、跨表提交、一般 SQL 兼容或任何交付依赖的切换。

**有界单表整批准备（不是产品回执）**：同一份绑定计划可以把 2–64 行组装成一个真实 WAL 事务；前后各一个事务边界，任一字段越界连候选都不返回。以 64 行、每行 8 个普通绑定整型、SQL 列序与物理列序不同的订单，真实原生事务自然超过 4 KiB 的 WAL 选择阈值。其整笔 WAL 与生成候选逐字节相同；独立遍历确认 64 行且只推进一次 epoch，同时原来的单行对照继续通过。仅有此生成器不代表托管 CLI 已批量发布或已有吞吐提升。
```sh
zig test -OReleaseSafe --dep sio -Mroot=src/table.zig -OReleaseSafe -Msio=../sci/src/sa_io.zig -lc --test-filter 'bounded order batch emits'
```

### 单表整批订单：同一笔里 2–64 行，一次确认

```sh
# 在前节已声明 UNIQUE u64 的全新订单表上；GRANTS 为相同的逐对象权限数组。
sa db insert-batch Orders_2026 'INSERT INTO Orders_2026(CENTS,ID) VALUES (?1,?2)' --rows=2 \
  --bind-i64=-71 --bind-i64=8001 --bind-i64=42 --bind-i64=8002 --require-unique-u64=ID "${GRANTS[@]}"
```

每行绑定数与列数相同，强制要求既有唯一声明；不在旧宿主上拆成单笔。宿主持同一写锁核对生成的真实 WAL 帧（单事务、确切行数、连续行号和校验码）及整个唯一键集合。批内重复、撞已确认 WAL、撞已落地键，或最后一行绑定越界，都不允许先前几行“漏写成功”。成功回执同时包含本批新增数、总行数、epoch；若实际发布后确认链不完整仍为 uncertain，不意味回滚。

Linux 实际宿主 `2a08156c3eddfd37d2052875326101f5f5e0b89ac40d0c775e7e3496e2b10acd`，安装插件 `81611bde907a8e0a1902c1433533dd416fc765a2777f097b93b2d4e56c93d0f5`。已确认批次 2、2、64 行依次得到 epoch 2、3、4；两个有共同键而另一行不同的并发批次只确认一整个批次，落败者的独有行也不存在。上述四种普通拒绝与缺授权都保持文件摘要和修改时间；旧读柄仍为 0 行/epoch 1，最新读能看到刚确认的批次。两行与六十四行完整 WAL 分别测为 134、2490 字节。最后由独立读者重开，68 个完整 ID/金额逐项等于独立 SQLite 3.53.1 WAL/FULL（每次提交均显式一个事务），原受管新建与单订单对账继续通过。

```sh
python3 verification/check_managed_unique_order_cli.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$INSTALLED_DB_LIBRARY" "$PRIVATE_WORK" --atomic-batch --previous-batch-host "$PRE_BATCH_HOST"
```
这里只是同一张表上的批次，不提供任意 SQL BEGIN/ROLLBACK、库存和订单跨表原子性、设备掉电证明或耗时优势，也没有更改产品默认后端。

### 首个实装发布调用方的 statement 对照，不只是导出表

在 Linux x86-64 零售构建入口（ReleaseSafe）构建 [sa_plugin_node ffe3fec1](https://github.com/layola13/sa_plugin_node/tree/ffe3fec1536d1e7fa9ea7f9c1998bff96bd25e44)，SCI 源为上述 6a90a9e7。构建 4/4，发布清单实际选择的 libnode.so 为 f402822a…c527，动态导出 37 项 SQLite 名称。普通夹具中实跑 16 个不同的 SQLite API（另用公开 free_buffer 释放全部 11 个返回对象）。新进程在第一次 Node 调用之前无 SQLite 映射，调用后实际出现 libsqlite3.so.0.8.6，实报 3.46.1。只用 readelf 查 NEEDED 会错误漏报这个发布依赖；这不是前面用于别的对照的 Python SQLite 3.53.1。

通过真正 prepare、五种 bind、step/复位/清绑定/释放，断言每一行、别名、类型、顺序和最终 DONE（ready=0，指针空、长度零）。同一条已编译 INSERT 重用时只改 ID，旧金额保留；clear 后查询参数为 SQL NULL，而非销毁语句。显式 BEGIN/COMMIT 两笔、再加一笔，重复业务 ID 拒绝，另一笔显式回滚；关闭、重开，完整三笔为 62401/−495、62402/−495、62403/725，没有 62404。参考库为 WAL/FULL。另在独立目录让既有托管 CLI 真正建表、两行原子批量加一行单写，按四个 ID 查询当前视图，全部有值/无值和金额匹配。只在 Node 侧行使一般绑定生命周期和回滚；自有库没有因此取得 Node ABI 兼容。没有迁移文件，未测试备份/session，也没有更改发布默认。

```sh
# 两个钉版干净检出名为 sa_plugin_node 与 sci，放在同一父目录。Zig 0.17，Linux。
(cd "$NODE_TREE" && zig build -j2 -Doptimize=ReleaseSafe -Dsci-root="$PINNED_SCI" install --summary all)
nm -D --defined-only "$NODE_TREE/zig-out/lib/libnode.so" | grep -c ' sa_node_plugin_sqlite_'
# 这里用前一节原子批量产品宿主/插件，工作目录必须是自有测试盘。
python3 verification/check_shipped_statement_abi.py "$NODE_TREE/zig-out/lib/libnode.so" "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$PRIVATE_WORK"
```
[精确产物、实际符号和三行结果](../verification/evidence/shipped-statement-abi.json)。下一条产品门槛要验证 session 拥有的语句、绑定持有期和 ROW→DONE 的差异，尤其不能跨调用留住临时的宿主 Context 或授权 FD，也不能悄悄把旧 SQLite 加载作为 fallback。

**受管 SELECT 自有 statement（产品内部，不是假装 Node 已经换库）**：两种既有 `sa db select` 现在都使用同一条“准备 → 单独绑定 → ROW → DONE → 释放”的路径。语句复制 SQL；列名与结果整数也归本次语句所有，宿主权限对象、目录 FD、解析器 scratch、磁盘页的引用均不留在语句里。第一次取行前必须完成旧有的整批对象授权和校验；即使参数为 NULL 也不能跳过。reset 只释放当前结果，保留绑定；clear 影响下一次执行，不改变正在迭代的行。只对此只读 SELECT，DONE 后再 step 会重新经过授权取得新的视图；授权拒绝后无旧行可取，不自动重试。同一行为在真实 Node 参考中得到两行普通查询的实测，**不适用于自动重发写事务**。

具名 Zig 用例覆盖调用者复用 SQL 内存、两行/空行、clear 在两行之间、reset 保留绑定、重取/权限撤回且结果不可见。原 CLI 未新增命令，14 项完整 checkpointed 查询全部通过，当前视图的 8 项缺权拒绝、持有快照/新 WAL、完整 68 行原子批次和真实 Node 订单对照仍通过。正常安装库 SHA-256 `56addd28d9cb61b64fc6e860ade77a7c120c0302b3e0057874a7908735f362c5`；Linux ReleaseSafe 构建与 ABI/常规核对 11/11，309 个原有 db.sai 声明与导出相等。扩展后的 Node 参考先后释放 16 份返回缓冲。这里的跨 step 生命周期仅支持既有单整数参数只读子集、在同一获准调用内；尚未给 Node 暴露跨调用数据库会话，不等于实现了五种自有持久表字段类型、事务回滚或去除 SQLite。
```sh
zig test src/prepared_select.zig -OReleaseSafe --test-filter 'owned SELECT reauthorizes'
zig build -j2 -Doptimize=ReleaseSafe install check-abi-symbols check-table-identifiers check-order-reconciliation --summary all
```
[本阶段实装证据](../verification/evidence/owned-select-statement.json)。

### 自有库对程序提供只读 statement：绑定到已有原生快照

`db.sai` 和 SA 宏现在实装 8 个 `sa_db_read_stmt_*` 接口：prepare、bind_i64 / bind_null、reset、clear_bindings、step_i64、column_name、finalize。只接受已有原生读柄，与语句 ID 联用；不接受路径，不重开表，不把当前一次插件调用的宿主 Context 存进句柄。不同快照不能取用彼此的语句。持有语句期间，正常请求关闭其所属快照会得到 LOCKED，先 finalize，再关闭。不同语句可分别执行；同一语句需要调用者串行化。此为**受信原生调用方已有的读能力**，不是给不受信程序颁发目录权限，也不是跨租户隔离。原生的 open 本身可做 checkpoint；**此语句返回的是打开时固定版本，不是当前业务对账读**。

目前支持单个整型/NULL 等值参数、1–8 个普通非空整型字段，65,536 源行、4,096 个结果、每进程 256 个同时打开的语句。row 输出由调用者持有，含 ready、列数、epoch 和最多 8 个有符号整数；不适合的 SQL/类型和不可表示的整数明确拒绝，不走 SQLite。reset 保留绑定；clear 不破坏已经开始的结果；只读 DONE 后再取行可按同一持有视图重新执行。请勿从该结果没有 ID 推断“现在可再次写订单”。

Linux ReleaseSafe 构建/门面/ABI/并发读回归 14/14，317 个声明、导出与门面对应。真正安装的 libdb.so SHA-256 `2c053fc3366f950c899eacd658df7a7d8ef462ed2b6fe189fb03bf38b6b6d190`。两进程分别跑自有库与真实 Node 3.46.1 对照：原始两行、第三笔同金额订单被新提交后，新读柄三行全数匹配。原始 epoch 3 仍只有两行，新读柄与托管当前读核对为 epoch 4。旧句柄正常迭代时，文件 SHA 和 mtime 不变。自有进程前后均未映射 libsqlite3，**不等于 Node 发布默认不再加载它**。实际 SA 源使用八个宏准备、绑定、读回 62401/495、清理，生成真实对象、链接该 DSO，程序返回 0；非“只看宏名”的测试。

```sh
zig build -j2 -Doptimize=ReleaseSafe install check-abi-symbols check-sal-facade check-interfaces check-threaded-reader-start --summary all
python3 verification/check_retained_statement_abi.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$REAL_NODE_SO" "$PRIVATE_WORK"
# SA_LLVM 为支持 build-obj 的编译器；安装官方 db 插件，工作盘 SDK 的绝对路径。
"$SCI_HOST" check verification/retained_statement_orders.sa --no-incremental
"$SA_LLVM" build-obj verification/retained_statement_orders.sa -o "$PRIVATE_WORK/caller.o" --no-incremental
cc "$PRIVATE_WORK/caller.o" "$SA_STD_A" "$INSTALLED_DB_LIBRARY" "$ICUUC_SO" "$ICUDATA_SO" -Wl,-rpath,"$DB_LIB_DIR" -Wl,-rpath,"$ICU_LIB_DIR" -lpthread -lm -ldl -o "$PRIVATE_WORK/caller"
"$PRIVATE_WORK/caller"
```
[实际产物和运行证据](../verification/evidence/retained-statement-abi.json)。仍未接管 Node 对旧 .db 路径的默认路由，没有通用 SQL、文本行存储、变更集/备份或跨表提交的结论。

**同一条业务在已有原生写事务中执行绑定 INSERT**：`sa_db_tx_stage_bound_i64` / `DB_TX_STAGE_BOUND_I64` 接收明确列名的单行 INSERT 和独立的 i64 数组，按真实表列序检查整数宽度、符号和字段数，然后追加到已开启的事务。没有根路径参数；不是通用 SQL 准备句柄，也不自动 commit。成功只给暂存行数；只有 `sa_db_tx_commit` 的成功才是持久回执。不适用的类型/表/值在改变事务前返回。若进入底层暂存后出现内部错误，则消费并放弃本事务（新状态 12 TX_ABORTED），区别于提交不确定；此处没有通过 I/O 故障注入验这一分支。

同一普通场景分别通过自有安装库和实际 Node：回滚两行后仍三行；另一次确认两行后新读者是五行/epoch 4，而先前持有读者仍为三行/epoch 3。列序为金额在 SQL 第一列、ID 在物理第一列，正常的金额和值均完整对上。另一个事务先暂存普通订单再遇重复 ID，最终都未写入两者。**当前差异：自有此入口到 COMMIT 才报唯一约束且回执清零；Node 在 step 已报错，驱动随后显式 ROLLBACK**。最终相同不等于出错时点和后续应用行为等同。已记下一关：在保持原生业务键真实对象验证及同一事务语义时先行拒绝重复，不让应用拿暂存状态当确认。暂不切换产品。

Linux ReleaseSafe 14/14；318 个公开符号和 SA 门面全部匹配。独立自有进程没有映射 SQLite；实装 DB SHA-256 `ef74085eee389a84511742e66e6b5edd75ca50973035505e4606fa6cab88c923`。实际 SA 客户程序通过新增写宏及既有八个读宏，观察暂存 1 后执行显式 commit，完整读回 62401/495 并退出 0；前一节持有读者回归继续通过。未测试掉电、跨表原子性、通用 SQL 或真实数据迁移。
```sh
zig test src/bound_tx_row.zig -OReleaseSafe --test-filter 'normal bound SQL packs'
python3 verification/check_bound_native_transaction.py "$SCI_HOST" "$PRIVATE_PLUGINS_HOME" "$REAL_NODE_SO" "$PRIVATE_WORK"
```
[普通回滚、确认、两种约束时点与实际产物](../verification/evidence/bound-native-transaction.json)。

### 原生检查点保留旧 WAL：新鲜订单读的边界（Linux，自有测试目录）

托管端先确认 3 笔普通订单（磁盘 manifest 为 epoch 1、物理 0 行），再通过已经发布的原生绑定写事务确认 2 笔：回执为 **5 行、epoch 4**，物理列已有 5 行，但早先的 230 字节 WAL 仍在。旧版 `--current` 对这类历史前缀明确拒绝，尽管 `--checkpointed` 能读出已发布行。二者绝不能互相替代，更不能据“未查到”自动重提订单。

只读修复不删除或修理日志，不推动检查点，也不授予新权限。完整日志必须由原有 CRC、事务边界、epoch、行序号和宽度校验器分别验证：连续的旧追加记录在前，新记录必须从已锁定的当前 manifest 开始。每一条旧记录，还要在它对应的**物理行序号**上，对每一列的全部字节逐一印证。列文件必须逐个通过既有项目对象授权、规范名称、长度和 SHA-256 校验。任何列不给读、交易不连续、不能证明该历史行仍是同一内容等，整次新鲜读就明确不可用，不返回部分结果或当作“没有订单”。只有证据齐全时，才按物理快照加上真正的后续 WAL，每笔只计一次。

实际发布接口的普通路径：再正常 upsert 第 6 笔后，物理仍 5 行/epoch 4、WAL 230→326 字节，新鲜读报告 **6 行/epoch 5**，包括新订单与有符号金额；只读核对不改文件。另在自有副本中正常更正旧订单金额，或在窄查询中不给金额列读取权，结果均保持“不可用”。不是所有合法改写/恢复形状都已支持；未改变托管写入对纯追加前缀的约束，不证明断电恢复、跨表事务、真实用户迁移或 Node 已去掉 SQLite。

复跑：`python3 verification/check_current_native_overlay.py "$HOST" "$PLUGIN_HOME" "$WORK_DISK"`。对照旧安装才加 `--expect-old-unavailable`；两次都用临时新建的自有业务库，不接受现有用户数据库。[正常应用对照及 DSO 哈希](../verification/evidence/current-native-overlay.json)。

### 原生 Linux 写事务：一行违反唯一键不必回滚其合法兄弟

新增 `sa_db_tx_stage_unique_i64` / `DB_TX_STAGE_UNIQUE_I64`：调用者必须先持有原生磁盘表的写事务，传入普通参数化 INSERT、1–8 个完整绑定的整数，以及表内**实际声明**的那个唯一 u64 列名。已有延迟检查 API 不改语义；这个新入口遇到不支持的表形状会拒绝，不偷偷切回延迟检查。

在锁内，先核对获支持的表/列、行数、暂存状态；已发布键列从该写者持有的目录对象打开，对规范文件名、长度、对象身份和完整 SHA-256 做验证，再检查已进入该事务的 WAL 追加与尚未提交的兄弟行。键已存在立即返回约束错误、暂存计数为零，事务仍可用；成功的行计数也只是暂存状态，**只有显式 COMMIT 才有持久回执**，ROLLBACK 不留新行。仍执行原生最终约束。上限 65,536 行；逐行验证键集合，不声称大表性能。

正常应用实测覆盖三种重复：早先的 WAL 已确认但尚未 checkpoint、同事务刚绑定、已经落盘；也验证了物理第二列才是 ID 的表，与金额相同的不同订单不会误冲突。原生与真实发布 Node/SQLite 3.46.1 在单笔被拒后继续提交兄弟行，最终 7 笔及有符号金额完全一致；原生进程未映射 SQLite。真实 SA 入口单独经历“已有键拒绝、接受一笔、同事务重复拒绝、再接受一笔”，确认 5 行/epoch 4 后用安装版 CLI 新鲜读取。[验证详情](../verification/evidence/immediate-native-order-key.json)。

复跑 `python3 verification/check_immediate_native_order_key.py "$HOST" "$PLUGIN_HOME" "$NODE_SO" "$WORK_DISK" --sa-caller "$SA_CALLER"`；源码在 [verification/immediate_order_caller.sa](../verification/immediate_order_caller.sa)。SA 客户程序仅通过测试驱动在新建的自有目录中执行；不传 `--sa-caller` 不算实跑 SA 门面。此处是持有原生写者的特定接口，**不把旧原生 BEGIN 的所有文件访问宣称为受管沙箱**；未迁移 Node 默认、未支持通用 SQL/跨表写、未测试硬件断电，也未更改任何用户数据库。

从同一检出的 `db.sal` 构建上述 SA 见证（Linux x86-64；以下变量指向各自已安装的 SCI、SA 标准库和工作盘 SDK）：

```sh
"$SCI_LLVM" build-obj verification/immediate_order_caller.sa -o "$WORK_DISK/order.o" --no-incremental
cc "$WORK_DISK/order.o" "$SA_STD_DIR/libsa_std.a" "$DB_SO" "$ICU/libicuuc.so.74" "$ICU/libicudata.so.74" \
  -Wl,-rpath,"$(dirname "$DB_SO")" -Wl,-rpath,"$ICU" -lpthread -lm -ldl -o "$WORK_DISK/order"
python3 verification/check_immediate_native_order_key.py "$HOST" "$PLUGIN_HOME" "$NODE_SO" "$WORK_DISK" --sa-caller "$WORK_DISK/order"
```

本次测试为接口/业务正确性，不是 ASM 性能实验。Linux ReleaseSafe 14/14；声明、门面和 ELF 实装均为 319 个接口。未带入 SQLite 的本地数据库插件 SHA-256 为 `36a81a789968d2907ed6b175550cebc98085681be8195bceb041d8cc61bb635a`。

### 同一路径完成“原生已发布 → 受管继续写 → 当前核对”

此前只有读侧能核对已经物理发布却仍保留在旧 WAL 的订单；受管写者会拒绝继续写。这一小节只覆盖 Linux、已声明一个唯一 u64 业务键、最多 65,536 行的普通整数表，以及原有单笔/2–64 笔原子批量接口。**插件只能提出写计划，不能认证历史或自行发布。** 即便提案只用仍生效的 WAL 后段计算下一帧，提交到宿主的核对仍固定整份原始 WAL 的长度和 SHA-256。

配套 [SCI 宿主 b0c1c79f](https://github.com/layola13/sci/commit/b0c1c79f6d04e04f3fef78472c251ef17da8cfe5) 在同一个排他写锁内重新校验全部记录、逐个请求涉及列对象的读取权，并把历史每行的**全部列字节**与当前物理快照相印证。旧键只计入物理索引一次；真实 WAL 后段和候选批次的唯一性仍独立检查。没有新权限、没有截断或重置 WAL、没有省略同步。不满足条件不降级使用旧快照，更不能把不确定回执当成可直接重试。

三个独立自有数据库中，操作都从物理 5 行/epoch 4、旧 WAL 230 字节开始：受管单笔回执 6/5，原子双笔 8/6，两进程提交同一 ID 时仅一笔确认到 9/7，另一笔明确未发布。最后物理仍是 5/4，WAL 为 556 字节；使用同一受管 CLI 的当前读，完整 9 个 ID/有符号金额与独立的实际 Node/SQLite 3.46.1 结果逐行相等。缺少非键金额列读权、通过应用正常更正过旧金额、以及只替换宿主/插件之一，均明确拒绝且不改库文件。原有 68 行批次用新宿主配新旧插件分别复跑通过。没有声称所有合法历史都可写，也没有新引擎全替代、跨表事务或断电保证。

复跑：`python3 verification/check_managed_successor_order.py "$NEW_HOST" "$NEW_HOME" "$OLD_HOST" "$OLD_HOME" "$NODE_SO" "$OWNED_WORK"`。使用脚本单独建的普通业务库；不要传生产数据。[实际确认/拒绝、进程争用、逐行结果与产物哈希](../verification/evidence/managed-successor-order.json)。

### 原生 Linux BEGIN：小事务 WAL 分类与回放只消费同一对象

普通持久化磁盘写者已经持有原目录和表写锁。小于 4 MiB、未达到原有 100 笔/时间检查点条件的 WAL，现在由该目录打开同一个规范 `Table.wal` 对象，确认是常规文件和同一身份；读取实际大小和有界字节，复核身份与大小。普通行的分类与回放消费**同一次捕获的解析结果**，不再为了重新回放按工作目录字符串再次打开 WAL。文件确实不存在才代表没有 WAL；绑定/读取失败不当作空库。另将 BEGIN 从临时名字、锁与元数据移交到事务后的清理集中为一个所有者。这条错误路径是源码审阅，不报告实测崩溃或破坏性用例。

两套同名但内容不同的自有订单目录、空表首次打开并回滚、以及 105 次正常 upsert 穿越既有检查点均实际通过；最后确认 108 行/epoch 108、物理检查点 103/103，另 5 笔在 WAL。实际 SA 客户程序、9 个完整接力订单及 68 行原子批次继续通过。直接调用对象读取器的具名 ReleaseSafe 单测以两份合法的 96 字节帧核对两目录、重复定位读取和边界。此环境不允许内核跟踪，**没有实测 syscall 次数**。这不表示读元数据、阈值以上的 checkpoint、通用恢复/非 Linux 或任意原生调用均已对象化。未测试断电、未切 SQLite 默认。

```sh
zig test -OReleaseSafe --dep pinned -Mroot=verification/held_wal_object_test.zig -Mpinned=src/pinned_wal.zig --test-filter 'owned native BEGIN WAL reader'
python3 verification/check_owned_begin_wal.py "$HOST" "$CURRENT_HOME" "$PREVIOUS_HOME" "$OWNED_WORK"
```

[跨进程正常订单结果、具名模块验证、安装哈希和边界](../verification/evidence/owned-native-begin-wal.json)。

### 外部连接持有者的前置：保留已打开的只读快照，不接受文件名

如一个可信调用方要把**已有**原生只读表交给另一个组件，不能把一次调用的插件 Context 指针留到下次，也不能让第一次调用结束后原持有者关闭该快照。新增的 `DB_READ_OWNER_LEASE_ACQUIRE` / `RELEASE` 是持有期约定，不是连接、查询或权限授予接口。acquire 只接受真实并仍打开的原生快照；调用方为每次申请备一个**全新**、至少 24 字节且按 8 字节对齐的出参，不能拿正在使用的 token 作为另一次申请的输出。token 只能保存在可信进程内，不要输出或持久化。一次释放同时需要该 owner 和完整 token。成功清零缓冲区、一次性消费；不匹配不能消费。最多 256 个在用租约，申请失败不遗留引用。不同时持有 registry 锁和原读表分片锁。它保护对象的生命周期，不鉴别同一进程里的不可信本地代码。

两个真实消费者同时持有时，对同一快照的 close 返回 4；最后一个归还后可关闭。另一个受管进程正常落下一笔后，独立最新查询读取到订单 `62941/-440`、epoch 4，手中快照仍是 3 行/epoch 3。整个过程不会因一次 lease 拒绝而写入自有数据目录。真实编译的 SA 进程从一笔普通内存订单取得 owner 并完成持有、忙、释放、关闭；旧的 8 个 statement 导出与真实 Node SQLite 3.46.1 的对照也通过。**没有把 Node 的 37 个入口切到原生、改变发布默认，或实现备份/会话等价。**

复跑：使用文首指定的 SCI、安装好的插件和自有工作目录。先用 `sa check verification/read_owner_lease.sa`，按上一节相同的产品对象编译、链接方式构建该 SA 文件，再运行：

```sh
python3 verification/check_read_owner_lease.py "$HOST" "$HOME_WITH_PLUGIN" "$OWNED_WORK" --sa-caller "$BUILT_SA_EXE"
python3 verification/check_retained_statement_abi.py "$HOST" "$HOME_WITH_PLUGIN" "$REAL_NODE_SO" "$OWNED_WORK"
```

[ELF、实运行断言、产物哈希与未覆盖项](../verification/evidence/read-owner-lease.json)

### Linux 原生 BEGIN：从同一写者目录装载已发布目录清单和版本元数据

在正常持久化模式下，原生写事务原本已持有表写锁；现在它用该锁的**实际目录对象**依次打开规范的 `Table.manifest` 和 `Table.meta.<epoch>`。清单中的路径文本只用于核对是否等于引擎生成名，不用于选择文件。两个打开对象在验证结束前都保留；核对表名、epoch、大小及原格式提供的 SHA-256，最后确认对象和大小仍一致。保留原有 1 MiB/16 MiB 上限及旧格式可选摘要语义。拒绝已存在但无法验证的清单/元数据，不转到另一个目录或以旧版本冒充本次版本。

确实没有清单时，沿写锁目录进入原有版本/兼容恢复查询。若它不能提供有效版本，但该目录已有规范的版本元数据或提交/待定标记，不会当作新表。只有未见这些历史迹象时尝试从该目录打开真正的首次 schema。合法历史格式仍然可读。旧格式的内部全套索引/段恢复、其他 native 元数据消费者、阈值以上的 checkpoint 落盘/裁剪，以及非 Linux **没有因此变成全部对象化**。此处没有声称断电或敌意输入演练，不采用字符串规范化替代宿主权限。

同一份普通订单，前版和新版分别在独立进程中运行 BEGIN、试加和回滚：首次 schema 是试加第 1 行/epoch 0；正常已发布库及导出成合法历史格式的副本均为第 6 行/epoch 4。完整的真实清单与元数据摘要通过；原始订单未改，回滚行未出现。直接具名单测在两个自有目录取不同版本，且普通目录改名后持有对象不变。复跑：

```sh
zig test -OReleaseSafe --dep pinned -Mroot=verification/held_catalog_object_test.zig -Mpinned=src/pinned_wal.zig --test-filter 'owned native BEGIN catalog'
python3 verification/check_owned_begin_catalog.py "$HOST" "$CURRENT_HOME" "$PREVIOUS_HOME" "$OWNED_WORK"
```

[目录/旧格式及保留的 WAL、只读调用方和安装产物证据](../verification/evidence/owned-begin-catalog.json)

### Qmod 分组事务：排队不是业务确认

这一节针对 Linux、同进程 Qmod 分组写入，不是把 Node 默认存储切到原生 DB。对准备好的提交单元，`groupSubmit` 先校验基底的 epoch 和摘要、检查长度加法、取得一个队列空位，然后才一起更新队列和预计 WAL 长度。游标、队列位置、预计长度在接纳前不会被这个请求改变。未建立协调器时，分配失败返回普通错误，不以进程 panic 代替错误。空闲时从 epoch 缓存读取的是同一条记录内的 epoch/摘要；查询 WAL 长度只把“文件不存在”当作 0。退回独占路径时释放的是原先取得的那个协调器。

接纳只是内存状态，不能作为下单成功的依据。写入线程仍须等原有 WAL 批次同步、发布完成边界及逐请求确认。这里不把不确定提交当作回滚，不改幂等或补单规则。这个补丁也不消除其他路径的分配失败，不把以根目录字符串建键的相关缓存升级成对象授权。

可在项目根目录重跑命名用例（Zig 0.17.0、Linux x86-64，`WORK` 先创建在自己的工作盘上）。它会核对真实测试名、非零执行数、每次的确认 epoch 和整表金额总和，输出每个进程的结果。它只用临时自有订单式数据，不启动生产服务，不模拟存储损坏或掉电。

```sh
python3 verification/check_group_admission.py --zig "$ZIG" --sio ../sci/src/sa_io.zig --work "$WORK"
zig build -j2 -Doptimize=ReleaseSafe install check-abi-symbols check-sal-facade check-interfaces check-order-reconciliation
```

三次新进程各写四次、每次更新 600 行；两个顺序更新后另有两个正常并发更新。每次都必须收到四个成功结果，最终 epoch 恰好前进四步，金额总和必为最后一个完整事务的结果，不能是两批数据混合。实际记录见 [group-write-admission.json](../verification/evidence/group-write-admission.json)。未验证：跨机器/硬件掉电、内存耗尽实机行为、字符串别名之间的协调、完整 WAL 检查点、全部托管 CLI 路径，亦不代表 SQLite 已替换。

### Qmod：先登记 WAL 同步边界，再接收写入

上一小节使一次未接纳的写入不推进队列。本小节处理另一个对象：表层的 WAL 同步边界原本要在每次发布时自行分配映射条目。现在真实 Qmod 协调器在接收第一笔写入前一次登记；登记失败可以返回错误，没有请求被接纳。登记成功后，即使其他表加入而使映射扩容，协调器仍通过其稳定登记发布。复位将值归零，不回收仍可能被协调器持有的键。在同一进程中，每个不同的登记文本键保留到进程结束；这不是对无限表数或租户隔离的保证。

高速缓存最多 32 个槽，不再是确认的前提。没有槽时读真实映射；长目录键也能读到对应状态，不把内存分配失败当作“没有活动写者”。已有的 Zig 兼容发布函数仍没有错误返回，新代码不得用它作为接纳凭证；本版数据库自己的 Qmod 在编译后的执行路径上使用登记持有者。此登记没有授予文件权限：不同路径文本是否指向同一目录对象，以及跨进程协调，仍另行验证。

在独立测试进程中登记 41 个普通表，核对每个 epoch/长度及复位；另验证一个合法的深目录键，避免占用同套其余测试的高速缓存。Linux 正常两写者和现有“高速路径/回退”用例是另外两个门，不拿单元登记数替代订单验证。

```sh
zig test -OReleaseSafe -lc --dep table -Mroot=verification/frontier_owner_capacity_test.zig --dep sio -Mtable=src/table.zig -Msio=../sci/src/sa_io.zig --test-filter 'normal registered WAL frontiers survive'
zig test -OReleaseSafe -lc --dep sio -Mroot=src/table.zig -Msio=../sci/src/sa_io.zig --test-filter 'wal group frontier fast path serves'
python3 verification/check_group_admission.py --zig "$ZIG" --sio ../sci/src/sa_io.zig --work "$WORK"
```

[源版本、库摘要、正常事务与已知局限](../verification/evidence/group-frontier-owner.json)。尚未证明所有托管命令、跨目录别名、停电恢复或 SQLite 整体替换。

### 自有项目 CSV：整批读取、一次提交（显式选择）

`sa db ingest Orders_2026 book-1.csv --managed-csv --require-unique-u64=ID ...` 是一个新增的、明确选择的操作。它不改变原来的 CSV/JSONL 入口，也不能证明旧的 ingest/register/exec 有逐文件授权。调用者须已有合法项目根、CSV 叶文件的读取许可，以及目标表已有受管追加路径所要求的**逐文件**读写许可；命令行出现许可字样本身不授予权限。业务重复投递不能用盲重试解决，应按业务 ID 读取当前结果。

这个版本支持已建表、已有单个声明的 u64 唯一业务键、覆盖全部列的表头、1–8 个非空普通整型列，以及 1–64 行、最高 32 KiB 的输入。列可换序；整数可带负号。接受简单的引号及 CRLF；不是通用文本/多行字段、JSONL 或无表头的导入器。源文件名为单个字母数字/下划线/连字符的名字加 `.csv`。读源文件时由宿主绑定项目对象；校验整批完成后才使用现有的原子写入，成功一次至多推进一个 epoch，回执含本批行数和表的总行数。在本机运行的真实合同检查、精确权限清单和 [证据](../verification/evidence/managed-csv.json)：

```sh
python3 verification/check_managed_csv.py "$SA" "$CANDIDATE_HOME" "$PREVIOUS_HOME" "$OWNED_WORK"
```

测试独立对照使用私有 SQLite WAL/FULL，一个输入对应一个事务；产品不通过 SQLite 执行这个入口。旧版显式选项不可用、缺少输入/目标写权限、普通重复业务号，以及 65 行/超过字节上限时都不能部分导入；不将其等同于硬件掉电证据。通用导入、旧入口收口、多表 SQL 事务和 Node 默认切换仍不是本小节交付。

### Linux 单表：两个进程确认写入，下一位写者先恢复再追加

能读出部分 WAL 不等于可以接着写。现在，普通显式写事务取得写锁后，如果发现最后一帧尚未写完，或帧完整但事务还没有提交记录，会先走恢复与检查点，再让新事务追加。若组提交正在使用这一段日志则返回忙，不在原地抢做恢复。完整记录的校验结果不可信、或中断处之后还可读出完整帧时，检查点返回验证错误，保留原来的 WAL，不把这些字节当作可直接丢掉的短尾。格式和正常同步策略不变。

新增的独立检查使用两个进程同时起步，跑两轮，每个事务 108 行。每轮按回复中的 epoch 排序，另存回执；第一轮保留旧读快照。两轮之间有一次显式回滚。每次核对都由两个新读进程分别检查每一行的业务号、金额、物理位置、索引和总量。**最终 432 行，epoch 5**；不同运行中谁先取得锁不固定，因此整表摘要按各自回执计算，不能跨轮硬比。

在第二轮已确认的副本上，另取一笔正常事务的八种前缀，下一次访问直接由新写者提交，不让读者先代为恢复。候选事务没有回执，不盲重投。七个不含完整提交单元的副本最终各 540 行；含完整单元的副本 648 行。两种构建都通过，详见[回执、摘要及前缀长度](../verification/evidence/writer-recovery.json)。

```sh
zig build -j3 -Doptimize=ReleaseSafe check-writer-recovery check-acknowledged-writers check-writer-handoff check-acknowledged-wal
python3 verification/check_writer_recovery.py "$INSTALLED_LIBDB" "$OWNED_WORK"
```

安装回归使用 SCI `79780b44851da24e4645309305debe830a0df9f7`，与本版 DB 配套。仅证明本地 Linux 单表、合作进程和上述有限模型；不证明真实掉电、介质错误、多表事务、所有组提交路径或全量 SQLite 替换。这里没有切换任何应用默认数据库。

### P0-B：区分“本次未发布”和“此前提交结果未知”

用上一节的同一原生合同验证旧实装库 `eb0974d2`，写者成功回执经断言为 540 行、epoch 6，随后独立读进程却只能读回 432 行、epoch 5。旧合同在首个不一致处停止，未记录具体截点。修复版 `67cdf9d9` 和本次版本在各自 ReleaseSafe 与实装库上均通过全部八个模型。此证据限定于该恢复流程，不能据此认定所有并发丢单报告都是同一原因。

本次把受管写者观察到的未确认 WAL 边界与参数错误分开报告。可能仍有写者正在完成事务；不能据此断定损坏或此前订单不存在。提示先等写者完成，保留日志，必要时交给有权限的维护流程，再按业务号对账，不能盲目重投。受管追加不会自行恢复、删除或重写目录。

另一组独立试验从两个原生进程的 216 行确认为起点，使用真实安装的 SCI `79780b44851da24e4645309305debe830a0df9f7` 和本版 DB。六种不完整状态下，托管写者明确拒绝、当前读明确不可用；逐次比对根目录及其子项的设备号、对象号、模式、链接数、mtime、ctime 和文件内容摘要，排除读取本身可变动的 atime。原生后继事务完成恢复后再提交**新业务号**，不重投先前订单。另两个完整边界直接成功。八组各自核对六个当前业务号，之后各用两个独立进程读全表与索引。[实测回执与范围](../verification/evidence/managed-writer-recovery.json)。

```sh
python3 verification/check_managed_writer_recovery.py "$SA" "$SA_PLUGINS_HOME" "$OWNED_WORK"
```

托管请求未申请新建或删除权限。未切换应用默认值，未接触生产数据，也未实际制造磁盘错误或断电。

### P0-B：同样是 540 行，不一定是同一笔账

在 Linux 自有订单表上，实装 DB `95603dfd` 配 SCI `79780b44`，新增验收，不改变引擎或授权策略。两个独立原生进程各修正 **105** 个金额，其中一个业务号相同；各取消 4 单再补 4 单。表始终是 540 行，但两个成功回执对应 epoch 7 和 8。按回执顺序核对：后提交者决定共享订单金额，独有修改必须全部保留。旧快照仍是 epoch 6，不能提前看到已暂存的改动。每次扫描均逐行核对位置、金额和索引，并检查包含已取消、回滚和未提交订单在内的 1,004 个候选业务号。

还单独验证了原生的另一条真实提交路径：先暂存 108 行，同笔内改 104 行、撤 4 行并补 4 行。两个进程成功后，目录的物理版本仍为 6，混合 WAL 共 16,708 字节。十个由下一笔正常事务裁出的前缀，均让另一位原生写者先接手；九个没有完整提交记录的结果各为 864 行，完整提交为 972 行，金额、顺序和索引一起验证。每个结果由两个新进程分别复查。未制造实际存储错误或硬件掉电。

**权限边界没有改变。** 既有 8 类受管命令不因此获得通用更新、删除或恢复权限。混合日志尚未折入时，受管当前读不可用，受管追加也明确拒绝；目录及对象不变。由可信原生读取完成检查点后，受管命令再按业务号核对结果。321 个原生导出是受信接口清单，不是 321 项沙箱认证。详见[操作边界和复跑命令](managed-db-boundary.md#correcting-orders-a-native-action-not-a-new-grant)与[分类、回执和摘要](../verification/evidence/mixed-order-recovery.json)。

### P0-B：不用先做检查点，读取同一事务内已提交的纠单

本节更新上一节的读取限制，不扩大写权限。仍用 SCI `79780b44`、同一张自有表和两笔真实原生事务：清单版本为 6，16,708 字节 WAL 内含两个新提交，当前版本为 8。旧 DB `8b8516c7` 对八个业务号均明确不可读；本版受管 `select --current` 在相同授权下直接给出版本 8 的结果。金额更正、撤单、补单、从未出现的业务号以及原有订单，与原生检查点之后逐项一致。期间未申请索引或通知文件的读取权限、未新增写权限；原读者仍见版本 6。

条件是更正和撤单都只涉及**同一笔事务刚新增的行**。程序只修改内存中的行引用，不改表、WAL 或授权。缺少 WAL 或某个投影列的授权时，不能把拒绝解释成查无此单。相同十个恢复模型中，无下一笔数据时 8001 可确认不存在；有完整提交时其金额为 −80001；其余八个不完整状态一律明确不可用。受管写者仍不能往混合日志后追加。涉及之前事务或已落盘行的更正、混合历史及超过资源上限的情况，不宣称已支持。未进行硬件断电试验。

[配对读数与对象不变性检查](../verification/evidence/current-pending-corrections.json) · [复跑命令与范围](managed-db-boundary.md#correcting-orders-a-native-action-not-a-new-grant)

### P0-B：跨事务纠单，先查现值，再由原生读者做检查点

本版扩展上节的“同一笔事务”限制，只涉及**同一段连续、完整 WAL 中更早已提交的订单**，不包括物理检查点行。先有 540 行、版本 6，再提交两批各 108 单，版本到 8。新开两个写进程，一个只改金额，另一位改金额并撤四单补四单。两次确认后仍是 756 行，但版本已到 10。先后顺序相反时，共享订单 6104 的金额分别为 77104 和 −60104 分，必须由最后一份回执决定，其他独立修改也都要保留。

两种指定顺序与同时起步共三轮。每轮实装版在检查点前核对 11 个业务号，与检查点后完全一致；上版 `34a18ef1` 在相同目录和读取授权下均明确不可读。原读者始终为 540 行、版本 6。每轮还有六次缺少必要授权的拒绝、一次向混合日志追加的拒绝、四种正常事务截点各核对两个业务号。原对象与目录均未改变，未知结果不能当作订单不存在。

另用本次实装库跑两轮双进程写入，共四份确认回执。两个独立新读进程均验得 432 行、版本 5，逐行核对顺序、金额、索引。正常重开及有限前缀模型不代表设备故障或真实掉电测试。未增加托管写授权，未切换默认数据库。

[实装回执和摘要](../verification/evidence/current-order-handoff.json) · [回放步骤](managed-db-boundary.md#reading-an-earlier-writers-pending-order)

### P0-B：先做检查点的原订单，纠正后能否马上查到

对同一实装 DB `c9ea6952` 与 SCI `79780b44`，只改变种子订单的检查点时机。先将全部 756 单落入版本 8，持有这份旧读快照，再让两个进程纠单。两个写者返回版本 9、10 的回执后，尚未有新原生读者打开数据库，物理清单已经是 **10，WAL 为 0 字节**。这是唯一索引已有行的同步发布路径，不是现读器重放“修改物理行的 WAL”。无需改变写权限或放宽日志校验。

首次受管查询直接核对共享订单 6104。两种指定顺序及同时起步，每轮 11 个业务号与两个新进程重开后一致，六次缺授权拒绝和正常读取均未改变对象。旧读者仍看到未纠正的 756 单。与上一节未先做检查点的结果按最后回执比较，业务结果和整表摘要分别相同。仅新增验收，不改运行时代码。

[实装证据](../verification/evidence/current-checkpointed-orders.json) · [复跑](managed-db-boundary.md#original-orders-already-checkpointed)

### P0-B：收到成功回执后，写进程直接退出

与并发写入的验收分开。本次每次只启动一个测试写者，提交成功后，父进程把回执存入表目录外的独立文件，同步并回读。随后写进程自行退出，跳过正常退出清理。父进程核实退出状态后，立即用原有受管读取权限查 11 个业务号。前一个写者已退出，后一个才开始。

先落盘与未先落盘的两条路径各按两种顺序验证，共四组、八次确认后退出、88 次业务号读取。每组最后由两个全新原生进程独立核对 756 行、版本 10 的顺序、金额和索引。已持有的旧快照不变。结果与前一节按回执顺序得到的整表摘要一致。仅覆盖成功回执之后的进程退出，不代表提交中断、系统崩溃、介质故障或断电测试。

[实装记录](../verification/evidence/post-receipt-exit.json) · [复跑](managed-db-boundary.md#independent-process-exit-after-receipt)

### 单表备份：关闭后生成快照，恢复到新目录

旧版 `5bb4de1a` 把表结构文件正确复制到了新目录，但在恢复后的活动元数据里仍保存原库的 `schema_path`。本次恢复发布改用目标库刚生成的实际文件位置，不回写源库或快照。仅限受信原生 API，未给受管 CLI 新增备份、恢复或写入权限。

同一张订单表在纠单前后都是 540 行，业务号 5001 的金额分别是 −501 分和 95502 分。按 5 份和 7 份订单回执核对，先完成检查点并关闭读写者，仅传递快照自身的五个文件。将版本 6、8 分别恢复到空目录，按约定发布为版本 7、9；再各写入 108 个新订单，重开为版本 8、10，均为 648 行。每个结果由两个新进程独立检查行序和索引，逐行核对原始字节。两次与旧版对照、一次独立复跑，业务结果相同。另跑五组日常授权回归。

不代表在线热备、跨表恢复、覆盖已有数据库、直接接收外来备份或硬件掉电验收。[实装记录](../verification/evidence/closed-order-snapshot.json) · [复跑与范围](managed-db-boundary.md#closed-native-snapshots-in-new-owner-directories)

### 受信恢复之后，受管应用能否立即写入

上一节验证的是**原生接口**恢复后可以续写。实装 `025a6511` 的受管首笔单写、批写、CSV 在声明权限齐全时仍全部被拒绝：表已经生成版本 9，唯一索引却保留版本 8 的文件名。新版本恢复单个唯一 u64 索引时，保留原始字节和哈希，按目标版本生成索引文件名，发布前核验。未修改 SCI 对索引代次和权限的要求，也没有为旧库做原地转换。

用三份独立空目录轮换第一笔写入，单写 1 单、批写 2 单、CSV 3 单，均不需要先让原生接口打开或修理数据库。每份从 540 行到 546 行，依次取得版本 10、11、12 的回执。逐份核对 25 次读取、19 次缺权限拒绝均未改变项目，再由两个独立进程核对实际顺序、金额和索引。与旧版配对两轮，独立再跑一轮。仅限已验证的单表恢复与首写，不对线上切换或其他索引形态作保证。

[实装记录](../verification/evidence/restored-order-grants.json) · [复跑与权限范围](managed-db-boundary.md#first-managed-writes-after-a-trusted-restore)

### 跨表事务：订单和明细还不能一起确认

DB `4376b97d` 与 SCI `79780b44` 的实装接口只支持单表提交。两个写句柄不是一次提交；批写是同一表的多行；跨表读写过程只有一个写目标。核对 321 个 SDK 导出及受管命令后，没有找到把两张表纳入同一份提交或回滚决定的公开入口。因此没有把两次提交包装成“跨表事务通过”。

在独立样本中，订单表两笔提交写入 4 单，明细表三笔提交写入 7 行，各自另回滚一笔。关闭写者后，两个新进程分别逐行检查金额、单列与双列唯一索引，并按订单号核对明细连续性和小计。合计 1785 分，未发现孤项，回滚行均不存在。重复两轮，输出一致。**这是应用对账，不是数据库外键或跨表原子性。**

下一步需要一个根事务号和经授权的固定参与表集合。按固定顺序加锁、暂存各表版本，只在全库提交决定持久化后才给成功回执；读者和备份都绑定这一决定。结果不确定时按事务号查证，不能直接补写。以上仅为设计建议，未更改引擎或权限。

[实装记录](../verification/evidence/order-line-receipts.json) · [接口证据与复跑](managed-db-boundary.md#order-headers-and-line-items-where-a-transaction-ends)

### 停写后两张表分别备份和恢复

用受信原生接口分表生成快照。订单、明细都已完成正常检查点、关闭读写者，两个 WAL 均为空或不存在。订单表版本 3 保存 7 个文件，明细表版本 4 保存 12 个文件，按各自最后一份回执记录数量和版本。逐文件核对内容，只复制两份完成的快照，不复制活动库、锁或 WAL。

在两个新目录中分别先恢复订单、先恢复明细。每次等两表恢复完成后才对账。订单表成为本地版本 4，明细表成为版本 5。每个目录由两个独立进程核对行序、金额、单列和双列唯一索引；4 单 7 条明细合计 1785 分，与源库完全对应。源库和两份备份在恢复期间未变（不计访问时间）。整组重复两轮。

**停写和配对由应用保证，不是原子整库备份。** 两个表版本号不是一个全库版本，也不能据此声称可在线备份、半途开放目标库、热迁移或跨表原子提交。

[实装记录](../verification/evidence/closed-order-pair.json) · [原生接口与复跑](managed-db-boundary.md#closed-order-and-line-item-snapshot-pair)

### 跨表原子性规格（非执行引擎）

[最小原生订单协议](order-transaction-v1.zh-CN.md)把一次发布、一份回执、跨提交持读、整笔回滚和旧版隔离分开列为准入条件。纯内存模型枚举两笔普通订单提交或回滚及其表头、明细的暂存次序，每轮 48 条路径。模型通过不代表引擎支持此事务；实装、持久化和兼容验证均未完成。

### 订单业务能否退出 SQLite

[发布条件与代码路径](order-sqlite-exit-gate.zh-CN.md)将现有兼容入口、自有原生入口、受管命令和测试对照分开。新增单文件双表 SQLite 参照，每轮核对 48 条正常提交/回滚路径和跨提交持读；两轮均与规格的业务结果一致。**这只是参照，不是自有引擎过关。** 默认兼容路径仍依赖 SQLite，真正跨表原子提交、整套备份、迁移回滚和同等持久性对照尚未具备。
