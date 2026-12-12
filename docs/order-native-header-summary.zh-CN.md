# 单表只读摘要：现有接口能做什么

**可以在受信任应用内，借用已获准读取整张订单表的现有句柄，核对这一版表头。不能只凭状态或这份摘要批准恢复。** 本次只用两组合成的订单表，未建明细表，未注册命令、增加权限、改动 SDK 或启用插件。发布库仍为 321 个 SDK 导出。

## 哪些输入是充分的

| 已有条件 | 可做 | 不能据此推出 |
|---|---|---|
| 只有 [`status --checkpointed` 的四项数据](../src/published_status.zig#L81-L84) | 报告已落表代次、行数、分段数、锁标志。 | 两组均为第 3 代、4 行、2 段、未锁。状态不带订单金额，也[没有读 WAL 末端](../src/plugin.zig#L968-L976)。本轮根据真实原生清单比较这些字段，**未运行正式 CLI**。 |
| 已有范围明确、生命周期有效的同一张表的持读句柄 | [`sa_db_snapshot_info_handle`](../src/db_saasm_api.zig#L3472-L3477) 确认版次、行数和布局，[`sa_db_get_row_handle`](../src/db_saasm_api.zig#L6955-L6966) 逐行读取。持有者已核准固定模式、整行可见性和读者身份，另备可信业务清单时，可核对该版本的表头。 | 绝不扩大原有可见列，也不把原生调用方当作沙箱。句柄不能证明当前最新、明细匹配、跨表原子性或完整备份归属。 |
| 只有单笔查询或元数据授权 | 只提供授权范围内的结果。 | 不拼出全表，不从单笔缺失推断整张表缺单，不为显示摘要而新增读取、维修或写权限。 |

## 真实读数及停止条件

[脚本](../verification/check_native_header_summary.py)先在独立工作目录完成普通原生提交，保存真实单表回执和申请写入的订单，再做维护核验、模式和索引核对。每组由两个独立进程分别借读；每个句柄固定读两次，报告函数不接收路径、写句柄或数据库对象。持读阶段前后文件身份、权限、时间和内容未变（不比较访问时间）。

[两轮报告](../verification/evidence/native-header-summary.json)一致。金额按“确认清单减持有版本”计算，单位分：

| 已持有的表头 | 独立清单 | 301 / 302 / 303 / 304 的差额 | 净额 | 裁定 |
|---|---|---|---:|---|
| 两本账分别对本账 | 同一截止点 | 0 / 0 / 0 / 0 | 0 | `matched`，仅此表头 |
| north | south | −100 / 0 / 0 / +100 | 0 | `stopped` |
| south | north | +100 / 0 / 0 / −100 | 0 | `stopped` |
| 只有状态或缺独立清单 | 证据不全 | null | null | `unverified` |

两本账都合计 1,785 分，302 号确为 0 分，303 号确为 −120 分。逐单结果不同即停止，不能拿净差额零当成功。**任何状态均不允许自动重放或启写。**

[打开读句柄](../src/table.zig#L15752-L15766)本身可能处理未合入主表的日志；本次明确将维护放在只读观察之前。若没有现成的、已授权的固定视图，不能声称临时打开任意活动库也零写入。需要两表及备份身份时，应单独走[整组预检](order-native-pair-preflight.zh-CN.md)；正式宿主仍受[独立加载条件](order-release-preflight.zh-CN.md)约束。

沿用上述发布预检的 Linux x86-64 ReleaseSafe 库和合成工作目录复核：

```sh
set -eu
: "${WORK:?}"
python3 -B verification/check_native_header_summary.py "$WORK/release/lib/libdb.so" "$WORK" >"$WORK/headers.json"
cmp "$WORK/headers.json" verification/evidence/native-header-summary.json
```

两次独立报告 SHA-256：`65fc17b113b913d42e9e028d742e2a8ed6170d06032be3043133902a8feb132d`。
