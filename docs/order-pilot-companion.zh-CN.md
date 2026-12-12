# 正式只读伴随进程：要改哪条宿主边界

**设计评审，不是运行结果。** 本轮不改 SCI，不启用新入口。现有正式安装仍须拒绝；
[上轮正式加载记录](../verification/evidence/order-pilot-lifetime.json)中的 8 次拒绝不是成功读。
建议第一步只做**一条命令、一个由宿主取得并核验的完整视图、一次性进程**。
不要把正式运行的条件改成“有子进程”，也不要把磁盘上的安装确认当成隔离证明。

## 现状和最小改动

目标是 [SCI 79780b44](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/readme.md#L130-L136)
与 [DB 的 Linux x86-64 发布目标](../sap.json#L9-L32)。当前 DB 包含一个本机动态库，
不是独立读进程；它声明的文件操作还包括写、建、删，不能原样当成只读权限。

| 边界 | 钉版实际行为 | 新模式必须具备（均未实现） |
|---|---|---|
| 安装 | [确认记录](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/remote.zig#L120-L149)有权限及依赖摘要，没有当前实例证明；[制品校验](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L190-L217)以清单的可选摘要为依据。 | 在独立审核的清单变体内固定只读命令、平台、协议、可信启动器和读取器的制品摘要。与受信发布记录核对；缺项拒绝。安装只记录同意范围，不发运行许可。 |
| 发现与加载 | [正式准入](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L219-L261)先检查目录；通过后，[动态加载](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_load.zig#L207-L325)在宿主中打开库、取描述符、调用初始化。 | 在正式准入点选择受支持的隔离执行器，**早于任何插件代码加载**；单独保存远程命令端点，不进入宿主的动态库路径。未支持新模式的任一端拒绝。 |
| 调度 | [现有调用](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_dispatch.zig#L53-L85)及 [Context](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker.zig#L71-L80)包含分配器、回调、指针和流；[描述符检查](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/util.zig#L346-L352)针对同进程 ABI。 | 只传有版本、定长头、明确字节序和总长度上限的值。双方核对主机兼容范围、目标、协议版本、功能集合、请求号和视图身份。插件 ABI 1 与 broker ABI 1 不能说明支持跨进程协议；拒绝未知版本或仅有旧描述符。 |
| 文件与视图 | [宿主单文件读](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L551-L575)要求双层授权；[实际读](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/project_root_object.zig#L156-L187)依赖宿主持有的根对象。 | 目录句柄始终只在宿主。宿主按本次命令、调用方、只读包三者交集，逐项批准并取得必要字节。单文件权限不代表存在双表一致性；没有正式选代与完整性证明时，双表读取仍不可用。 |

## Linux 上确切有的能力与缺口

本次构建机为 Linux 6.18.64 x86-64，Zig 0.17.0。随附 Zig 的 Linux 标准库有
`prctl`、`seccomp`、`pidfd_open` 接口，x64 系统调用表及 UAPI 头文件包含 Landlock。
[SCI 子进程包装](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/sa_io_child.zig#L18-L105)能配置环境、目录和管道，默认继承标准流和工作目录，
环境未指定时复制当前环境。`waitForSpawn` 不返回策略证据。上述只说明**可构建的接口**，
不证明内核开放了相应策略或该进程受到约束。本轮没有申请额外权限、改系统配置或启动隔离器。

拟议的首个平台策略：只接受非特权、预先审核过的固定配置。由可信启动器确认实际可用的
[Landlock 能力版本](https://docs.kernel.org/userspace-api/landlock.html)，约束文件等环境权限；
[no_new_privs](https://docs.kernel.org/userspace-api/no_new_privs.html) 限制执行新程序取得额外权限，
[seccomp 过滤](https://docs.kernel.org/userspace-api/seccomp_filter.html)限制所需系统调用，
单独使用任何一项都不是本协议要求的证明。不能满足整套最低配置就拒绝，不做尽力降级。
[进程句柄](https://man7.org/linux/man-pages/man2/pidfd_open.2.html)可用于绑定进程生命期，不证明代码身份或策略。

## 谁出具证据，谁决定放行

1. **宿主**固定经验证的启动制品和读取器身份，建立当次专用双向通道并持有实例句柄。
   禁止通过公共监听端点或插件自报的进程号认领连接。环境、工作目录、继承描述符逐项限定；
   读取器不拿项目根、普通文件、网络、启动其他程序、写库或维护权。首版优先固定构建的只读解码器，
   不加载通用插件。该新制品必须单独发布审核，不是现有动态库的可选装载方法。
2. **受信启动器**在任何业务数据或非受信代码进入前建立约束，由宿主监督的初始化阶段收集
   实际策略版本、应用结果、制品身份、实例句柄绑定及本次宿主挑战。将确认绑定到宿主专管、与业务通道分离的启动通道和
   可信启动阶段；宿主确认后封存本次证据，进入读取阶段前关闭证明写端。若不能把证明来源与业务端区分，拒绝启动。
   读取器的自报成功、配置摘要、环境标志或安装文件均不充当证据。
3. **宿主**核对启动证明与预期配置、实例、制品和挑战一致，且实例仍存活，才在内存中签发当次许可。
   未核对前不给任何订单字节。许可只绑定该连接、请求、授权和选代，不能缓存到下次。
   新申请独立选择当前根；已确认持有的结果不能冒充当前结果。完整根、两表、索引及原回执必须同代可核对。
4. **宿主**审核完整响应的类型、大小、请求身份、代和业务结果后才交付。权限不足返回拒绝；
   能力不足、策略未生效、超时、实例结束或证据不全返回不可用，均无部分数据，释放资源和当次许可。
   只有合法完整的同代读取才允许返回未命中。没有回退到宿主内加载、旧读路径或其他权限的选项。

**首轮正式验收**：在受支持的真实后端上由普通安装入口读取一个合法只读样本，记录启动证明的宿主判定、
精确结果和零写入；分别少一项调用方或清单读权均不得交付数据。再检查旧宿主、旧制品、无可用后端
和新实例各自的准入结果。双表只有在另行通过[正式选择器及读协议评审](order-pilot-shipment.zh-CN.md)
后才可测试，不把本机 SDK 或工作区结果算成正式成功。

## 另行验证：一次性只读消息，不是隔离启动器

[测试驱动](../verification/check_order_companion.py)仅在自建测试根复用逐对象读者，
取得与[旧账本演练](order-restore-cutoff.zh-CN.md)两份第一代内容摘要分别相同的视图。
[独立 Zig 解码器](../verification/order_companion_wire.zig)只处理一单两行，不接受路径、SQL、目录句柄或授权设置。
它从空的专用工作目录启动，调用方只传标准管道，不加载插件。**进程分离不是隔离证明**，
没有启用新的 SCI 命令、授予产品权限、分配正式操作号或替代正式加载。正式运行仍阻塞。

* 双方先交换 24 字节的测试版本标识和本次随机值。旧版在此结束，业务数据发送量为零。
  通过时才发送 32 字节关联摘要和 240 字节固定正文：库、选择器和原回执三个 32 字节标识，
  两个小端 64 位业务号，再加 128 字节列及索引。摘要绑定本次随机值和正文，不能用来认证进程。
* 解码器检查单号、行号、两个索引、位置和有符号合计，成功只回 96 字节。驱动逐字节对照独立的业务输入。
  morning 是请求 1229、订单 9573777015、850−163=687 分；evening 是请求 99071、订单 930017、950−163=787 分。
* Debug、ReleaseSafe 各自重新生成两本账，共 4 次精确应答、4 次旧版本拒绝。
  分别在两层少给选择器或第一代五个对象之一的读取权，共 48 次在交付前拒绝。
  两种构建的结果相同，验证前后文件树一致。只验证消息和已有测试读者；并未实现可信启动、证明验证或持久备份。

用[已有两个测试程序](order-pilot-selection.zh-CN.md#单独复跑)，在同一专用工作盘运行：

```sh
set -eu
: "${WORK:?}"
for mode in Debug ReleaseSafe; do
  zig test -O "$mode" --cache-dir "$WORK/wire-cache" verification/order_companion_wire.zig \
    --test-filter 'owned companion schema:' --test-no-exec -femit-bin="$WORK/wire-$mode"
  python3 -B verification/check_order_companion.py "$WORK/read-$mode" "$WORK/flat-$mode" \
    "$WORK/wire-$mode" "$WORK" >"$WORK/wire-$mode.json"
done
cmp "$WORK/wire-Debug.json" "$WORK/wire-ReleaseSafe.json"
```

报告 SHA-256 为 `8d7fd5b308e3411f3679fbfbf5be190dd2f01ab888e491ac1c9b395795be8204`。

### 实际平台检查：在查询 Landlock 能力时停止

上面的工具链接口检查之后，只在同一 Linux 6.18.64 x86-64 环境的普通非特权进程中，
按[内核文档](https://docs.kernel.org/userspace-api/landlock.html)查询了最高可用 ABI。
本机头文件提供该接口，`landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)`
却返回 **−1，errno 38（ENOSYS）**，没有得到可用的正版本号。
这是[系统调用不可用](https://man7.org/linux/man-pages/man2/syscall.2.html)的观测，
不是[接口文档](https://man7.org/linux/man-pages/man2/landlock_create_ruleset.2.html)
中表示已编译但启动时关闭的 EOPNOTSUPP。仅凭这次结果不能判断是底层内核配置还是运行环境限制。

未创建规则集、未启动受约束读取器；“允许指定文件”和“拒绝未声明文件”均为**未运行**，
不是零失败。没有切换权限、修改运行策略或用管道通信代替文件隔离。下一次必须在明确支持
所需约束的普通运行环境，从受信启动器产生真实实例证据并分别核实这两个结果，
再谈正式宿主准入。只拿到 ABI 版本也不够。
