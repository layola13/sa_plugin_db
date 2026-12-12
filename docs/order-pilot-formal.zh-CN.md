# 双表读：正式加载停止条件与两个持有者的生命周期

**正式沙箱验收未通过。** 受信工作区里同时保留两个已核对结果的测试通过。
下面是两项独立判断，后者不能抵销前者。[可核对记录](../verification/evidence/order-pilot-lifetime.json)

## 正式运行为什么还不能测成功路径

Linux x86-64，SCI 钉版 [79780b44](https://github.com/layola13/sci/tree/79780b44851da24e4645309305debe830a0df9f7)。
另对照此次读取的 [main 快照 ca28dc0f](https://github.com/layola13/sci/tree/ca28dc0f160e1bc2211a0badae6b26ecb5deff2c)：
两版列出的 8 个构建、声明、安装、加载及设计文件的 Git blob 逐项相同。只在钉版上运行，
不据此判定其他宿主、系统内核能力或所有平台的情况。

1. 测试插件只声明精确读权。只要文件权限列表非空，[权限解析](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/permissions.zig#L305-L311)
   就要求沙箱。[正常安装](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/install.zig#L451-L459)
   和[确认](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/install.zig#L272-L286)
   都使用[同一记录生成器](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/remote.zig#L120-L149)，
   它固定记录 `sandbox_enforced=false`。同意权限不等于运行时隔离。
2. [普通运行准入](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/src/plugins/runtime_frontends.zig#L219-L261)
   在执行插件命令前拒绝。本轮 8 个专用工作区各用一个独立普通加载器核验，
   均为 `SA-PLUGIN-SANDBOX-NOT-ENFORCED`，加载数为零。**正式隔离下业务成功用例：未执行**，
   不能因为看见错误信息就算通过。没有更改权限、锁文件或运行策略。
3. [宿主设计](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/docs/design_cn.md#L199)
   与[插件说明](https://github.com/layola13/sci/blob/79780b44851da24e4645309305debe830a0df9f7/docs/pluginssytem_cn.md#L325-L329)
   均把强制隔离列为宿主能力，安装检查不代表运行时隔离。本钉版没有可用的正式启动配置来完成这项验收。

**最小后续门槛（未实现）。** 先由 SCI 提供受支持的隔离执行环境，由宿主保留真实目录对象和权限判定；
再让普通加载器核验当前实例、插件身份和实际生效策略，不依赖手工声明。隔离不可用时继续拒绝。
最后通过正式入口验证同一普通账本的正向读、分别少一项调用方或清单授权时的零业务输出，
并复核视图释放。任何宿主协议变更需单独评审，不在 DB 验证分支预留编号或启用能力。

## 同时持有第一代和第二代

[新增驱动](../verification/check_order_pilot_lifetime.py#L18-L70)直接复用
[宿主取证及工作区命令](order-pilot-authority.zh-CN.md)，不再向读进程提供正确答案。
第一位读者在正常切换前核对完整第一代，第二位在切换后取得完整第二代。
两位都确认持有且同时存活，先让其中一位交付并正常退出，另起当前读者，
再由仍在等待的一位交付并退出，最后再次独立读取当前代。

两种同号、同总额但明细归属不同的订单，在**独立新账本**中分别验证“先关旧”“先关新”，
再乘以 Debug / ReleaseSafe 两种宿主，共 8 轮。16 份持有结果精确对应原代，
16 次独立当前读均为第二代。32 次新申请只给旧代读权或缺少选择器、原回执、第二代明细索引，
均在获得持有结果之前拒绝，没有交付数据。稳定读区间目录快照一致。上一轮“已选择但尚未确认时发生切换”
的不可查对照沿用原验收，不计入本轮。这里持有的是各进程内已核对的字节，
不是跨进程令牌、持久快照、版本回收或授权撤销机制。

复核时按[上一节](order-pilot-authority.zh-CN.md)构建 `read`、`selection`、`authority`
三个测试程序，保留同一工作盘和工具配置，仅对专用测试区运行：

```sh
set -eu
: "${WORK:?}"
for mode in Debug ReleaseSafe; do
  python3 -B verification/check_order_pilot_lifetime.py "$WORK/read-$mode" \
    "$WORK/selection-$mode" "$WORK/authority-$mode" "$WORK" >"$WORK/lifetime-$mode.json"
done
```
