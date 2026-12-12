# 订单试点预检：从一个已选中的根到下一代

**只规定权限，不授予权限。** 本页只讨论专属测试根上的一次普通读取，或者第 1 代
到第 2 代的完整权限预检，不执行提交。根、身份标识、当前选择器、第 1 代五个对象及
写锁已由测试所有者准备。没有初次建库、覆盖旧库、目录清理和回收操作。
[就绪标志](order-native-pilot.zh-CN.md#c仅验证独立测试根与一个明确的新目录项)
不在所需授权中。它不能换取任一数据权限。

## 每个对象要什么权限

以下都是同一已绑定根下的**固定单层名称**。为限制首轮范围，表定义与定宽列视作同一个
完整影像；唯一键索引单独保存。此处定义权限对象，不定义上磁盘的格式。
每代五个对象的后缀都是这五种：`orders`、`details`、`orders.index`、`details.index`、
`receipt`。前两项是订单和明细完整影像；后两组索引依次对应订单号与（订单号、行号）。
回执是该代不可变的原始决定记录，关联父代与两个影像、两个索引及请求身份。
固定选择器只选一个完整集合，不能分别选择两张表。

| 目录项 | 普通读取 | 推进一代前的预检 | 为什么 |
| --- | --- | --- | --- |
| `private-order-pilot.identity` | 读 | 读 | 核对测试域；不是凭据 |
| `pilot.selected` | 读 | 读、写、创建、仅此项允许替换 | 先固定原根；将来只有一个选择动作 |
| `pilot.g1.` 加上五种后缀，各一个 | 各读 | 各读 | 原始影像、索引与回执不能修改 |
| `pilot.write.lock` | 无 | 读、写 | 仅预先存在的互斥对象，不授予新建或移除 |
| `pilot.g2.` 加上五种后缀，各一个 | 无 | 各读、写、创建 | 只允许新项，将来需读回核对；本次不创建 |

同一矩阵须同时满足两层，既不允许一层代替另一层，也不允许从普通写推断创建。
只读每层 **7 读**；完整推进每层 **13 读、7 写、6 创建、1 项替换所需的精确移除权限**，
即每层 27 项。其中新项的读取授权是预检将来的自校验需要，不意味着目标现在已存在。
本轮检查不应读新项、取锁、修改或删除任何内容。

1. 调用者层：使用 [SCI 主机授权](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/plugin_types.zig#L257-L338)
   的精确读写列表和[精确目录项集合](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_entry_grants.zig#L5-L41)。
   一次推进需要 7 个精确目录项授权，低于该集合 64 项上限。不能仅据此宣布可以发布。
2. 插件层：以 [SCI 运行时权限策略](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/plugin_types.zig#L171-L239)
   逐项检查同名、同操作。这里设计的是测试用精确清单，不复用现有项目通配声明。
3. 固定选择器已有旧项，**替换不等于写原文件**。按
   [SCI 现有接口文件替换规则](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L517-L543)，
   替换另需精确 `delete`，本页将它限于 `pilot.selected`，仅用于核对替换的必要条件，
   不设计独立删除操作。不把 `delete` 给其他对象。不为具名临时项预留权限；若将来需要
   具名暂存或另设清理动作，必须另行定义、核准，再验收，不能沿用此表。

## 验收与停止条件

* 先验证调用者持有的专属根与 SCI 绑定对象相同。只有两层所需权限同时满足，才读身份标识
  和第 1 代完整集合；只读路径不带任何写、创建或移除权限。
* 对两层各做一次完整清单，再分别只缺一个精确操作和名称。完整推进 54 种缺项，
  只读 14 种缺项。任一缺项必须拒绝且不返回业务内容。
  所有通过和拒绝路径均核对包含父目录、根、对象身份和内容的快照，不计算 atime。
* [SCI 的操作表](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker.zig#L95-L119)
  与 [DB 已接入的操作](../src/plugin_api.zig#L45-L66)没有双表整根发布；
  现有替换操作只接受接口文件，不应借用它来写选择器。即便权限能同时表达，**预检通过
  也只是必要条件**，不是获准写入、提交成功或已具备产品持久性。

## 实测：两层能同时表达所需权限，仍不能用现有接口提交

[预检代码与独立驱动](https://github.com/layola13/sa_plugin_db/commit/61edab218a23658f50e42420e6f7f1f3789ec9af)，
[结果与版本指纹](../verification/evidence/order-pilot-preflight.json)。在 Linux x86-64 上，分别用
Debug 和 ReleaseSafe 对两本测试账（相同笔数和总额、不同的逐笔归属）运行，每例单独启动进程。

| 每种构建、每本账 | 两层完整 | 只缺调用者一项 | 只缺插件一项 | 文件树不变 |
| --- | ---: | ---: | ---: | ---: |
| 只读 | 1 通过 | 7 拒绝 | 7 拒绝 | 15/15 |
| 推进预检 | 1 通过 | 27 拒绝 | 27 拒绝 | 55/55 |

合计 **8 次完整通过，272 次按缺少的层、名称和操作逐一拒绝，280 次目录快照不变**。
两份构建结果逐字节一致。即使就绪文件已经存在，也没有自动获得任何一个缺项。
只读检查不持有任何写入、创建、移除权限，其七个已有对象的摘要与推进预检一致，
也与独立驱动计算的摘要相同。拒绝路径只返回缺项，不读业务文件、不返回摘要。
快照覆盖样例父目录、调用工作目录、授权根、所有目录项的设备、inode、模式、硬链接数、
纳秒级修改和状态变更时间及文件内容摘要；不计读取访问时间。

这里直接使用钉版 SCI 的主机授权、目录项集合、运行时插件权限判断和受约束读取。
测试所有者预先持有专属测试目录，SCI 绑定后的目录与其设备、挂载号、inode 必须一致。
两份独立的精确清单仅从驱动送入测试进程，没有改已安装清单，没有新增权限或上线入口。
测试负载不是拟定磁盘格式；没有取写锁、创建新代、替换选择器或实际提交。
下一步如需写入，仍须有独立、受约束的整组发布操作和暂存边界，不能把这次预检当作写入凭据。

用新项目缓存构建 Linux x86-64 ReleaseSafe，安装 5/5 步通过。与上述单个就绪标志阶段相比，
`libdb.so` 和 `.text` 逐字节一致，321 个 SA DB 函数加两个描述符、SA 门面、清单及安装布局未变。
本次没有重测 32 位。

### 复跑

在 DB 代码根目录，先将 `SCI` 设为上述伴随版本的绝对路径，`WORK` 设为工作盘上专用的空目录。
使用 Zig 0.17.0、Python 3（启用断言）。测试程序仅由驱动调用；驱动在该目录新建并回收自有样例。

```sh
set -eu
: "${SCI:?}" "${WORK:?}"
for mode in Debug ReleaseSafe; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep plugins \
    -Mroot=verification/order_pilot_preflight.zig --dep sio \
    -Mplugins="$SCI/src/plugins.zig" -Msio="$SCI/src/sa_io.zig" -lc \
    --test-filter 'owned order preflight:' --test-no-exec -femit-bin="$WORK/plan-$mode"
  python3 -B verification/check_order_pilot_preflight.py \
    "$WORK/plan-$mode" "$WORK" >"$WORK/result-$mode.json"
done
cmp "$WORK/result-Debug.json" "$WORK/result-ReleaseSafe.json"
```

## 连接现有读入口与持锁复核：到哪里必须停

[独立测试程序](https://github.com/layola13/sa_plugin_db/commit/ed007883c3ede5e668f54a67649ed447a93593c1)
在预检期间保持同一个 SCI 运行时、已绑定的目录对象和两份精确权限清单。
本次不把“预检通过”或摘要传给第二个进程作为授权。测试程序内嵌一个只读命令，
通过 [SCI 的实际分发](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_dispatch.zig#L52-L80)
调用 [DB 的读取辅助函数](../src/plugin_api.zig#L98-L129)，走现有
[操作 7](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L551-L575)
读回七个对象。没有安装新插件，也没有注册产品命令。

只读路径不取锁。完整推进权限下，测试宿主用
[已有对象的打开方式](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_root_object.zig#L138-L154)
打开已有的 `pilot.write.lock`，独占后再核实同一目录项并通过操作 7 重读。
比较持锁前、持锁内及另一个只读进程重开的七项摘要、选择器原文和第 1 代回执原文。
这里看到的是**测试所有者预置的旧回执**，不是新的原生事务成功记录。

### 不能直连旧测试写者的三个具体原因

| 旧入口的实际要求 | 本轮权限为什么不满足 |
| --- | --- |
| [选择根](https://github.com/layola13/sa_plugin_db/blob/ccb23267e07c63c89fc35cc1673fc365c2d278f3/src/order_publish_test.zig#L220-L224)使用进程工作目录下的旧命名空间，[取锁](https://github.com/layola13/sa_plugin_db/blob/ccb23267e07c63c89fc35cc1673fc365c2d278f3/src/order_publish_test.zig#L283-L289)使用 `PrivateOrderPair.write.lock`，且[缺锁时可创建](../src/pinned_wal.zig#L48-L65)。 | 测试根必须是已绑定对象，锁名为 `pilot.write.lock` 且只有既有对象的读写权，没有建锁权。 |
| [写入阶段](https://github.com/layola13/sa_plugin_db/blob/ccb23267e07c63c89fc35cc1673fc365c2d278f3/src/order_publish_test.zig#L130-L169)需要创建多个子目录，并在其中写入分列数据、元数据和历史。 | 这里只给五个新叶名授权，不含目录操作。新叶名也不是旧数据格式的别名。 |
| [选择阶段](https://github.com/layola13/sa_plugin_db/blob/ccb23267e07c63c89fc35cc1673fc365c2d278f3/src/order_publish_test.zig#L198-L211)先写 `pending.fixture` 再改名为 `selected.fixture`。 | 没有这两个名称的权限，也没有临时项的创建、移除权限。既有接口发布只适用于 `.sai`，不能挪用。 |

因此**没有调用旧写者，没有切根**。完整清单下的 `publisher_unavailable` 是测试程序在此边界
明确停止的结果，不是产品返回的错误码，也不是一次提交尝试。下一步须使写者只接受已绑定根并
使用与授权一致的布局，且在任何新对象写入前明确整个发布操作和暂存范围。改名时不能把源项
移除权推断为目标替换权，也不能忽略暂存项的独立授权。

[结果](../verification/evidence/order-pilot-readback.json)：两种构建、两本账共 60 个独立进程。
8 次只读重开，4 次完整权限下的持锁复核，48 次在某一层少一项时被预检拒绝。
两份报告逐字节一致，60 次文件树快照均不变，零新回执。以上未包含旧的 280 次预检；
后者作为回归单独核对，输出与上节逐字节一致。Linux x86-64 ReleaseSafe 用新项目缓存构建
5/5 步通过，产品库、导出、门面、安装布局、清单和授权规则均未改。未重跑 32 位。

### 单独复跑读回检查

与上节相同的环境变量及版本，本次需动态链接 glibc。测试描述符属于当前进程自身，不加载外部插件。

```sh
set -eu
: "${SCI:?}" "${WORK:?}"
for mode in Debug ReleaseSafe; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep plugins --dep plugin_api \
    -Mroot=verification/order_pilot_readback.zig --dep sio \
    -Mplugins="$SCI/src/plugins.zig" -Msio="$SCI/src/sa_io.zig" \
    -Mplugin_api=src/plugin_api.zig -lc --test-filter 'owned order readback:' \
    --test-no-exec -femit-bin="$WORK/readback-$mode"
  python3 -B verification/check_order_pilot_readback.py \
    "$WORK/readback-$mode" "$WORK" >"$WORK/readback-$mode.json"
done
cmp "$WORK/readback-Debug.json" "$WORK/readback-ReleaseSafe.json"
```

下一步：[比较两种决定方式，限定独立试验域的权限与产品停止条件](order-pilot-selection.zh-CN.md)。
