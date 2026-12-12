# 工作区只读：由宿主认定并保留选中的双表视图

**本次进展：受测进程不再收到“正确答案”。** 上一轮验证的是
[所有者预置摘要的读回](order-pilot-observer.zh-CN.md)。这一轮仍在显式、独立的 Linux 合成账本内；
读者从实际绑定的根认定当前选择，在同一进程内持有确认后的结果。正式加载仍不可用，
不是产品接口或任意历史代的查询能力。详见[机器记录](../verification/evidence/order-pilot-authority.json)。

另见[两个读者按不同次序关闭的验证及正式隔离停止条件](order-pilot-formal.zh-CN.md)。

## 决定来自哪里

1. [驱动](../verification/check_order_pilot_authority.py#L25-L43)只交给测试宿主目录描述符和标签、
   调度方式及要省略的读权。输入结构没有账本 ID、代号、请求号、摘要或期望结果。独立业务模型
   只在进程外判分。准备数据和完成一次正常选择的写者另行启动，与读者不共享写权限。
2. [宿主](../verification/order_pilot_authority.zig#L25-L76)先确认所有者与 SCI 绑定的是同一目录。
   每个对象都用已加载插件的真实清单与调用方只读授权分别检查，再经已绑定根读取。
   账本身份来自固定标记，当前代只由实际 `pilot.selected` 决定。复用[原生选择器](../verification/order_pilot_selection.zig#L104-L132)
   核对规范记录、所属库、父代、两张表及两份索引的摘要、完整回执和宽度。
   宿主获取阶段每个角色只读一次；第二代对象即使齐全，也不能反推它已经被选中。
3. 宿主据此构造只限本次命令的内部比对值，不由外部传入。工作区测试动态库未经改动，
   仍经 SCI 真实调度和单叶读 7 进行交叉确认。**这里有两次物理选择器读取，但只有一次选代。**
   插件的第二次读取不能选另一代；若两次之间发生正常切换，本次未完成的读明确不可查。
   [输出前](../verification/order_pilot_authority.zig#L79-L128)宿主还逐字节核对选择器、列影像、
   索引和原回执。确认完毕的 `held` 读者只返回已持有的字节，不再次访问目录。
4. 本节只证明两代、固定角色、已授权且属于本次试验的正常数据。它不是对不受信插件的隔离保证。
   正式产品仍需由受信宿主提供有生存期的整组读取能力，明确可查历史范围、引用释放与回收、
   一致的应答和正式沙箱准入。不得把测试命令的参数转成真实业务授权。

## 选择变化的时点决定应答

两套订单均合计 537 分，但账本、订单号、金额分配及两笔原回执均不同。
Debug 与 ReleaseSafe 两种宿主各跑一轮，工作区测试插件为 ReleaseFast。以下共 64 个独立结果，
不含旧回归数据和 12 次工作区安装。

| 情形 | 次数 | 预期与实测 |
| --- | ---: | --- |
| 第一代在用 | 4 | 返回第一代的两表、两索引和首笔回执 |
| 第二代的五个对象均已备好，尚未切换 | 4 | 仍只返回第一代，没有混入新明细 |
| 已核定且持有后发生切换 | 4 | 只用旧 7 项读权，交付标作 `held` 的第一代原结果 |
| 宿主已选择，插件确认前发生切换 | 4 | 明确不可查，不返回两代中的任何业务字节，不重选或自动重试 |
| 选入后两次独立新进程 | 8 | `current` 为第二代；完整两表、两索引与两笔原始回执均一致 |
| 调用方缺项 | 20 | 分别少标记、选择器、首笔回执、第二代明细索引，或只有旧 7 项，均拒绝 |
| 插件清单缺项 | 8 | 分别少标记、选择器、首笔回执或第二代明细索引，均拒绝 |
| 普通加载器单独检查 | 12 | 均为 `SA-PLUGIN-SANDBOX-NOT-ENFORCED`，零加载、未调度 |

[同步点](../verification/check_order_pilot_authority.py#L73-L105)只用于正常调度，不中断进程。
检查读操作前后整个试验区的目录、调用方目录、文件身份、时间和内容，不计 atime。跨选择持有时，
单独比对写者动作前和动作后的稳定区间，不能把写者的合法变更算作“目录始终未变”。
插件和调用方缺权在本次宿主获取阶段拒绝，不是把拒绝交给插件后再过滤结果。

[上轮选择、双提交者](order-pilot-selection.zh-CN.md)及[旧工作区读](order-pilot-observer.zh-CN.md)
也用改动后的公共测试函数复跑。前两份报告与先前逐字节一致；旧工作区读除不同构建路径下的整库
散列外，结果和 `readelf -x .text` 摘要一致。产品 Linux x86-64 ReleaseSafe 重新构建
5/5，默认库、321 个公开函数与两个描述符、清单及授权文件均未改变。未重跑 32 位。

## 单独复核

从 DB 根目录执行。Linux x86-64、Zig 0.17.0、GNU nm/readelf、Python 3.10+；
`SCI` 指向[伴随源码](https://github.com/layola13/sci/tree/79780b44851da24e4645309305debe830a0df9f7)，
`WORK` 为工作盘上的专用空目录，均为绝对路径。此命令不操作任何已有数据库。

```sh
set -eu
: "${SCI:?}" "${WORK:?}"
export ZIG_GLOBAL_CACHE_DIR="$WORK/global-cache"
for mode in Debug ReleaseSafe; do
  zig test -O "$mode" --cache-dir "$WORK/cache" --dep sio -Mroot=src/table.zig \
    -Msio="$SCI/src/sa_io.zig" -lc --test-filter 'native order input:' \
    --test-no-exec -femit-bin="$WORK/read-$mode"
  for target in selection authority; do
    case "$target" in
      selection) filter='owned flat selection:' ;;
      authority) filter='order authority:' ;;
    esac
    zig test -O "$mode" --cache-dir "$WORK/cache" --dep plugins \
      -Mroot="verification/order_pilot_$target.zig" --dep sio -Mplugins="$SCI/src/plugins.zig" \
      -Msio="$SCI/src/sa_io.zig" -lc --test-filter "$filter" \
      --test-no-exec -femit-bin="$WORK/$target-$mode"
  done
  python3 -B verification/check_order_pilot_authority.py "$WORK/read-$mode" \
    "$WORK/selection-$mode" "$WORK/authority-$mode" "$WORK" >"$WORK/authority-$mode.json"
done
```
