# 双表只读：工作区插件实测与正式接入条件

**可以读回先验明确的一代，不能从当前产品取得权威最新代。** 实测对象是
[只读测试插件](../verification/observe_fixture/src/plugin.zig)，不是已发布的 `db` 插件。
它由单次试验的独立工作区从源码构建、加载并调度，不进全局插件目录或产品命令表。
[结果记录](../verification/evidence/order-pilot-observer.json)分开列出读回、拒绝和版本核对。

后续[宿主自主选择验证](order-pilot-authority.zh-CN.md)已去掉对外部答案的依赖，仍限工作区试验。

## 读到了什么，没证明什么

测试所有者在新目录里准备订单 9573777015，金额 687 分（850、−163）；
[原有独立写者](../verification/order_pilot_selection.zig)再正常选入订单 20005，
金额 −150 分（23、−170、−3）。写者与读者是分开的进程，读者只得到精确读权限。
第二代共 2 张单、5 行明细、合计 537 分。检查的是列、两个唯一键索引、选择器、
两份完整原回执及其父代关联，不只看总数和总额。

[所有者驱动](../verification/check_order_pilot_observer.py#L27-L47)用 Python 业务模型和原生内存产物
先行相互核对，在写者启动前算出预期值。摘要以带版本域区分的前缀开始，按固定次序纳入每个
角色名、零分隔符和内容 SHA-256。它由测试所有者独立提供，不从待测目录读取。
[宿主测试](../verification/order_pilot_observer.zig#L37-L103)核对实际宿主绑定的根对象和所有者
已持有的目录一致。工作区内声明的命令走 `loadWorkspacePlugins → dispatchCommand`；
动态库仅通过 [DB 既有单文件接口](../src/plugin_api.zig#L99-L129)读取固定角色，
核对命名空间、选择器与回执及整组预期摘要后才提交一次输出。测试动态库自行管理有界缓冲区，
不把 Zig 分配器的内部调用约定当作跨构建模式的公开 ABI。

Linux x86-64，Zig 0.17.0，Debug / ReleaseSafe 两种测试宿主，SCI 工作区默认构建 ReleaseFast 测试插件。
以下合计只计算最终两轮；读回和拒绝均在独立新进程执行。

| 分组 | 次数 | 验收 |
| --- | ---: | --- |
| 第一代已选中，调用方只有 7 项读权限 | 2 | 精确返回第一代，不代表可读未来版本 |
| 新进程读第二代，两层各有 12 项读权限 | 4 | 每模式两次，完整字节和原回执完全相同 |
| 调用方分别少首笔回执、少第二代明细索引或仅有旧 7 项 | 6 | 拒绝，无业务数据 |
| 插件清单分别少首笔回执或第二代明细索引 | 4 | 拒绝，无业务数据 |
| 旧代已非当前、无预期、同号同额但另一组明细的预期 | 6 | 身份不可确认，无业务数据，绝不当作请求不存在 |
| 独立普通加载器，非工作区声明路径 | 6 | `SA-PLUGIN-SANDBOX-NOT-ENFORCED`，未加载，不调度 |

工作区安装和独立写者的选入动作不计入只读区间。上述 28 次各自比对整个试验目录、
父目录和调用目录的名称、设备、inode、模式、链接数、mtime/ctime 纳秒及文件 SHA-256；
不计 atime，区间前后一致。六次工作区构建核对源码产物与加载副本、`sap.lock` 记录；
`readelf -x .text` 输出摘要一致，并非各自整库文件必然相同。没有使用开发模式、手写锁、
默认库或旧 SDK。正式加载的拒绝是单独的停止条件，不回退到另一种加载方式。

**证明边界。** 这是按外部给定的正确答案核对，不能让业务调用者自报一个摘要来证明“最新”。
第一代是在选入第二代之前读到；之后再要求第一代时这里拒绝，不是已经持有的快照句柄。
没有验证请求缺席、任意代历史、并发回收或物理持久性。旧读者在切换时保持一致的证据
来自[不同的独立试验](order-pilot-selection.zh-CN.md)，不能移植成正式加载结论。

## 两端能力核对：以下是静态证据，不是四种组合的运行报告

* 宿主 H0：[b0c1c79f](https://github.com/layola13/sci/blob/b0c1c79f6d04e04f3fef78472c251ef17da8cfe5/src/plugins/broker.zig#L95-L111)；H1：[79780b44](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker.zig#L95-L119)。
* 产品 DB D0：[65e8edfd](https://github.com/layola13/sa_plugin_db/blob/65e8edfd89bb3a57502f45b3a75f7d002b5a9fba/src/plugin_api.zig#L44-L59)；D1：[16a84aab](https://github.com/layola13/sa_plugin_db/blob/16a84aab286f33f5c6607be422d101af53ac7f6c/src/plugin_api.zig#L44-L66)。
  D0/D1 的 [managed 入口路由](../src/managed_dispatch.zig#L5-L45)逐字节相同，均未声明双表读。
  H1 上面执行的是另行编译的测试插件，不是 D1 产品命令。

| 宿主 × 产品 DB | 静态共有的 project 操作编号 | 不能由此推得 |
| --- | --- | --- |
| H0 × D0 | 7–14 | 无整组读、无新的作用域协议 |
| H0 × D1 | 7–14 | D1 所需的 15–20 在 H0 无对应处理，禁止降级 |
| H1 × D0 | 7–14 | 宿主升级不赋予旧客户端新能力或新权限 |
| H1 × D1 | 7–20 | 有新增作用域写接口，但仍没有按根决定固定的整组读 |

四者都给出 `sci-0.2`、插件 ABI 1 和 broker ABI 1。单叶读 7 的请求和响应字段声明在
四者中对齐，不能据此推论所有结构、编译选项或执行结果等价。
[描述符检查](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/util.zig#L347-L352)
只检查版本、大小和名称；[通用 broker 检查](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker.zig#L251-L255)
也没有逐操作确认。宿主对[未知操作返回 unsupported](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L278-L306)，
现有 DB 单叶助手把该状态与拒绝都映射为 `AccessDenied`。这不是可用于能力协商的正向应答。
[单叶读](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/broker_runtime.zig#L551-L575)
逐项做两层授权，没有跨调用的选择器保留、完整历史范围或可信视图身份。

另有独立阻塞：本次 SCI 的[工作区源码安装](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_load.zig#L52-L136)
与[正式运行准入](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L219-L261)
不是同一条路。安装记录的 `workspace_declared=true`、`confirmed=true` 不是 `sandbox_enforced=true`。
只有受信试验工作区有本次成功证据。不能把清单中某个值改成真来代替实际隔离。

## 下一步只读协议草案，未分配操作号

沿用[出货条件](order-pilot-shipment.zh-CN.md)的建议名称
`project_order_pair_observe_scoped_v1`。目前不注册操作、不改变默认搜索路径、
授权或 321 个 DB 函数。需要独立评审以下四项：

1. **协商。** 在独立实验配置里以宿主明确支持的操作名、协议版本、请求/响应布局和上限做双端确认；
   仅版本号、命令存在或某个文件可读均不够。旧宿主、旧客户端、未知布局、未启用均明确“不支持”。
   不能读取超出旧上下文尺寸的新增字段，也不能借用其他操作的编号或权限。
2. **输入与权属。** 仅受信宿主签发的库引用、当前或已持有的视图引用、可选业务请求号。
   宿主验证调用者和插件对每个必要角色的独立只读授权，绑定根对象和引用生存期。
   不接收外部路径、任意字节或调用者的“证明摘要”；无需写、建、删、改名权限。
3. **选择与输出。** 宿主在一次选择内取得并保留完整一代的库身份、代号、父链和可查历史边界，
   校验两表、两索引和原回执。使用有大小和版本的明确字段、定宽计数与调用侧有界输出缓冲。
   输出空间不足时不能跨代拼接，必须保留原视图或声明不可查。旧持有者只读其已固定一代。
4. **应答与停止。** 区分已核对的原回执、在可证明完整的历史内查无此请求、无权、不支持、
   不可查及容量不足。不确定状态不发部分数据、不自动重提请求。先在真正具备隔离的宿主验收
   正式路径、旧新双方组合和引用释放，再讨论写协议。产品当前没有这些语义。

## 复核实验

使用工作盘新建专用空目录 `WORK`，`SCI` 指向上面的 H1，目录均为绝对路径。
从 DB 根目录执行，需 Linux x86-64、Zig 0.17.0、GNU nm/readelf 和启用断言的 Python 3.10+。
仅运行测试目录的代码，不对已有库执行任何步骤。每个测试工作区由驱动创建并清理。

```sh
set -eu
: "${SCI:?}" "${WORK:?}"
export ZIG_GLOBAL_CACHE_DIR="$WORK/global-cache"
for mode in Debug ReleaseSafe; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep sio -Mroot=src/table.zig \
    -Msio="$SCI/src/sa_io.zig" -lc --test-filter 'native order input:' \
    --test-no-exec -femit-bin="$WORK/read-$mode"
  for target in selection observer; do
    case "$target" in
      selection) filter='owned flat selection:' ;;
      observer) filter='order observer:' ;;
    esac
    zig test -O "$mode" --cache-dir "$WORK/cache" --dep plugins \
      -Mroot="verification/order_pilot_$target.zig" --dep sio -Mplugins="$SCI/src/plugins.zig" \
      -Msio="$SCI/src/sa_io.zig" -lc --test-filter "$filter" \
      --test-no-exec -femit-bin="$WORK/$target-$mode"
  done
  python3 -B verification/check_order_pilot_observer.py "$WORK/read-$mode" \
    "$WORK/selection-$mode" "$WORK/observer-$mode" "$WORK" >"$WORK/observer-$mode.json"
done
```
