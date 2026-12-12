# 受管订单读取：一项许可都不能少

**本次新证据是源级只读测试，不是正式宿主验收。** Linux x86-64，DB [11c6ecda 的 src](https://github.com/layola13/sa_plugin_db/tree/11c6ecda18a7343a6d77ec0e88007d557244d695/src)，SCI [79780b44](https://github.com/layola13/sci/tree/79780b44851da24e4645309305debe830a0df9f7)。发行库只用来准备并复读核对本次普通订单。读测试不装载插件、不编辑包、不开启开发模式，也不为正式沙箱作证。

## 哪些入口实际可达

[SCI 命令转交](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_dispatch.zig#L52-L75)把调用方授权和包策略交给同一 broker。
[DB 描述符](../src/plugin.zig#L1024-L1082)走[正向命令表](../src/managed_dispatch.zig#L5-L44)和[穷举分发](../src/plugin.zig#L872-L888)。
[声明](../src/plugin.zig#L336-L349)八个命令族，select 分两条路径，合计九个 DB 路由。
[DB 调用点](../src/plugin_api.zig#L99-L276)只使用下列八个存储操作编号；枚举中余下的旧编号不能算可达调用。

| 入口 | DB 代码实际调用 | 许可范围 |
|---|---|---|
| init | 7，非标准输出时再用 15 | 读取 schema；生成接口文件另需写与创建，替换时另需两侧删除许可。 |
| create | 7，然后 16 或 17 | 普通表或带指定唯一列的表；只创建原先不存在的目录项，不能替换现有表。 |
| insert、insert-batch、ingest | 7，然后 18 / 19 / 20 | 普通单行、唯一单行、唯一批量。托管 CSV 也须读取输入，**一行走 19**，多行走 20。写、创建与读取不能互代。 |
| select --current | 7 和 11 | 读取本代目录与所需列；另须在共同读锁下确认当前增量。 |
| select --checkpointed、row --checkpointed、status --checkpointed | 7 | 读本代清单和元数据；前两项还读需要的列。status 不证明当前值。 |

[受管入口详表](managed-db-boundary.md)另列未开放的操作。未发现通过这份正向命令表选择原生递归删除的入口。
[公开 SDK](../db.sai)是另一条信任线：按首参分类为显式根 75、已持句柄 221、已持读取者 10、纯值或自有缓冲 14、进程设置 1。321 个符号和发行库一致，**不是 321 项均已授权隔离**。
仓库 [sap.json](../sap.json) 的四类文件权限是项目范围的包上限，不自动赋给调用方；本次给测试策略的只是所需的精确读取子集。

## 同一笔应用查询，两种读契约

正常提交四笔订单后得到第 3 代、两个段，WAL 和下一代保护项恰好不存在。
按 ID 取 TOTAL：首段 301 为 1200，第二段 303 为 −120，未提交过的 399 为真缺席。三种查询都要在输出前核验全部所需对象。

| 模式 | 每侧必需的读许可 | 完整成功 | 仅调用方少一项 | 仅插件策略少一项 |
|---|---|---:|---:|---:|
| 已落盘 | 清单、本代元数据、两个段各自的 ID 与 TOTAL，共 6 项 | 3 | 18 次拒绝 | 18 次拒绝 |
| 当前 | 上述 6 项，另加旧式元数据名、下代元数据名、下代 pending 与 commit、写者锁、WAL，共 12 项 | 3 | 36 次拒绝 | 36 次拒绝 |

[SCI 的第 11 号操作](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L485-L515)必须先取得两侧读取许可，才可[在锁内判断是否确实没有 WAL](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_db_append.zig#L475-L512)。没有权限与确实不存在是两个结果。两种模式均未给索引、通知文件或任何写入许可。

[测试](../verification/managed_read_authority.zig)在静态链接的单元中直接调用实际分类器、预编译查询、StatementReader、SCI 运行时授权和 broker；不通过正式加载器、描述符或 CLI 参数处理。每例由新进程读取同一份自有数据，并核对宿主根目录与所有者描述符指向同一挂载、设备和 inode。
[驱动](../verification/check_managed_read_authority.py)每次都检查父目录、表目录和文件名、设备、inode、权限、硬链接数、mtime、ctime 与文件摘要不变（忽略读取时间）。
拒绝必须明确返回 AccessDenied、无结果快照且无标准输出。即使首段已有命中，第二段缺许可也不能交出首行；真缺席也不能代替拒绝。

[记录](../verification/evidence/managed-read-authority.json)中 Debug 与 ReleaseSafe 各 114 例：6 个完全授权结果，108 个明确拒绝，两种构建逐例一致。只对上述合成表成立。
[正式预检](order-release-preflight.zh-CN.md)的沙箱限制不变，不能据此宣称全部原生接口、递归文件操作或 SQLite 替换已完成。

## 复验

在 DB 根目录，使用预检已钉版的发行库和 SCI 工作树；WORK 是专用工作盘目录，不传入真实数据库。
驱动校验已提交的两个源树和库摘要，只把已核准的常规源文件和测试程序复制到独立编译目录；不在任何检出树内安装或改写代码。

```sh
python3 -B verification/check_managed_read_authority.py "$LIB" "$SCI" "$WORK" >"$WORK/result.json"
cmp "$WORK/result.json" verification/evidence/managed-read-authority.json
```

## 初始化：标准输出、首次创建、替换

这里比上面的 SELECT 单元多走了一层：[静态 ABI 单元](../verification/managed_init_authority.zig)
调用 DB 的 [handle_command](../src/plugin.zig#L1024-L1082)，经过同一命令表、[runDbInit](../src/plugin.zig#L552-L585)
及 SCI 的[实际读与发布处理](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L517-L576)。
没有动态加载或安装插件。调用方精确读、写授权由测试给出，创建和删除选项经宿主目录项解析器；包策略是独立的精确子集。不是完整 CLI 选项解析或正式沙箱验收。

| 场景 | 调用方与策略各自需要 | 成功 | 缺一项拒绝 |
|---|---|---:|---:|
| 标准输出，生成接口前和已有接口后 | 读取 Orders_2026.sadb-schema | 2 | 4 |
| 首次创建 Orders_2026.sai | 读 schema；写、创建该接口 | 1 | 6 |
| 替换该接口 | 以上三项，加该接口的删除权 | 1 | 8 |

[两种构建各 22 例](../verification/evidence/managed-init-authority.json)。
每个拒绝都为命令退出码 1，明确报拒绝，没有成功输出。18 次拒绝与两次标准输出前后目录和所有对象不变。
夹具单独把容量由 8 调至 16；只有一次授权替换后新打开才读到新版，先前持有的文件仍为原版。
只观察到授权的接口和直接父目录变更。该项删除权用于替换一个目录项，不是递归删除许可。
复用目录对象核对后，前述 SELECT 结果逐字节保持不变。

```sh
python3 -B verification/check_managed_init_authority.py "$LIB" "$SCI" "$WORK" >"$WORK/init.json"
cmp "$WORK/init.json" verification/evidence/managed-init-authority.json
```

本轮源码与库已更新，初始化和读取对照仅这两个固定摘要变化。SCI 仍在[安装证据](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/remote.zig#L131-L140)标记隔离未执行，[正式装载](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L248-L260)必须有真实隔离证据。受管授权测试没有让该条件成立，未启动正式插件。

## 四个读命令的实际静态回调：同一笔订单，两种视图

这轮使用同一个[命令回调和输出断言](../verification/managed_init_authority.zig#L94-L115)。[只读夹具](../verification/managed_command_authority.zig)把带精确读取选项的命令交给 DB 的 `handle_command`，经过 `runManagedStatus`、`runManagedRow` 或 `runManagedSelect`，由 SCI 的实际 broker 核对两套独立许可。不是直接调用底层读取器。初始化、接口创建及替换在共用回调后重新核对，两种构建各 22 项，输出报告与原参照逐字节相同。

先用已钉版原生库写入两段 4 笔，清单在第 3 代。另一进程再写入 108 笔，获得第 4 代 112 行回执，WAL 4,162 字节。此后只执行读命令，末尾清单和日志仍保持原样。

| 命令 | 每一层需要的精确读取项 | 完整许可下的输出 | 逐项少一个许可的拒绝总数 |
|---|---:|---|---:|
| `status --checkpointed` | 2 | 第 3 代，4 行 2 段，未锁定 | 4 |
| `row 2 --checkpointed` | 4 | 第 3 代的 303 号订单，−120 分，核对完整行字节 | 8 |
| `select --checkpointed` | 6 | 第 3 代，5001 号尚不存在 | 12 |
| `select --current` | 12 | 第 4 代，5001 号 −501 分 | 24 |

[Debug 与 ReleaseSafe 各 52 项](../verification/evidence/managed-command-authority.json)：4 次成功、48 次退出码 1 且提示拒绝、无业务输出。包括查无记录的查询，缺权时也不得输出空结果冒充真缺席。每次比较调用目录、项目目录及文件状态，忽略读取时间，无变更。

```sh
python3 -B verification/check_managed_command_authority.py "$LIB" "$SCI" "$WORK" >"$WORK/command.json"
cmp "$WORK/command.json" verification/evidence/managed-command-authority.json
```

**仍然不能发布。** [SCI 当前安装记录](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/remote.zig#L120-L143)没有可验证的强制隔离，[正式加载](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L248-L261)仍会拒绝。这里使用编译到测试单元的可信代码，真实插件加载次数为 0。下一步须由受支持宿主建立强制隔离并核实当前实例的插件身份、执行策略和目录对象，然后从正式入口重跑上表及替换拒绝；不能用单元测试结果补写正式凭据。

## 第二个原生索引：已落地读取可用，现读明确不可用

**没有放宽任何读取。** 在当前钉版上分别用原生 SDK 给两个新账本加一个辅助索引：金额唯一键 `i64` 或订单号与金额联合唯一键 `u64_i64_pair`。每本最初都有一个 `u64` 订单号主键，4 行、2 段。原生建索引回执均为第 4 代 4 行 2 段，前后行字节一致，未留下待处理日志。

| [静态命令检查](../verification/evidence/managed-secondary-authority.json) | 303 号 | 999 号 |
|---|---|---|
| 第 3 代，仅主键，已落地和现读 | −120 分 | 真缺席 |
| 第 4 代，加一个辅助索引，原生独立重开、已落地读取 | −120 分 | 真缺席 |
| 第 4 代，加一个辅助索引，现读 | 不可用，退出码 1 | 同样不可用，不能当作缺席 |

[测试](../verification/check_managed_secondary_authority.py)每种构建跑 16 个静态命令，12 次精确返回、4 次明确不可用且业务输出为空。原生读者在每组前后分别重开，核对全部订单、现有索引及查无记录。调用方与包策略仍各只声明 6 个已落地或 12 个现读对象，不含任何索引文件。只在每次独立测试命令存续期间，对本账本已核过摘要的索引文件统计 Linux 打开和读取事件，观察到 0 个。每种构建另在命令之后对相同文件做 24 次正常读取正对照，均观察到两种事件。目录与文件快照不变（不计读取时间）。这是受控测试的观察，不是通用文件访问隔离证明。

**为何保留拒绝：** [现读准入](../src/published_status.zig#L228-L254)在请求共享锁视图前就排除了两个索引。[行扫描](../src/published_status.zig#L257-L338)本身依赖经摘要验证的列与日志，现有 [SCI 视图采集](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_db_append.zig#L475-L511)也不需要辅助索引文件。这使得将一个已知辅助键只视作元数据成为可评估的只读方向，不构成放行证据。当前测试没有执行双索引现读成功路径，不能由已落地读取推导出现读已验证。最小下一关须在不改变授权的前提下，单独约定有效主键和一个辅助键的列类型与组合、核对同一锁定代次和日志边界，并证明原生结果、缺权拒绝及无额外文件读取。不能让读取规则同时改变写入约束，更不能在现读不可用时自动回退。

```sh
python3 -B verification/check_managed_secondary_authority.py "$LIB" "$SCI" "$WORK" >"$WORK/secondary.json"
cmp "$WORK/secondary.json" verification/evidence/managed-secondary-authority.json
```
