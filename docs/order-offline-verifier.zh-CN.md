# 离线订单验包：谁给证据，何时停止

1. **应用负责人**在关账时独立保存[完整申请及确认回执](../verification/check_order_set_contract.py#L68-L91)和备份集清单，另行交付两份原始 SHA-256。缺其中任何一份就停。原生快照本身不提供完整业务回执，不能事后用待验包重建信任。
2. **归档方**只交付两张表已关闭的[快照目录](../README_cn.md#L100)副本。包内字节待核，不是信任来源；接收方须先把副本放在自己控制、稳定且已获准读取的本地目录。不要指向活动库或任意外部归档。
3. **操作员**从独立记录取 `SET_SHA`、`LOG_SHA` 和两张表各自的截止代次，指定清单、回执文件和包目录，运行一次：

```sh
python3 -I -S -B verification/verify_order_snapshot_set.py \
  --catalog "${CATALOG:?}" --set-sha256 "${SET_SHA:?}" \
  --receipts "${RECEIPTS:?}" --cutoff-sha256 "${LOG_SHA:?}" \
  --orders "${SNAPS:?}/Orders_2026/${ORDER_EPOCH:?}" \
  --details "$SNAPS/OrderLines_2026/${LINE_EPOCH:?}"
```

**0 / matched**：仅该历史备份与独立证据相符。**3 / unverified**：缺少证据、无法读取或超出支持范围。**4 / stopped**：证据或包不一致。后两者和其他错误均停止，回到应用负责人核对。**任何结果都不执行恢复，不批准切换，不允许重放。** [同代次、同总额的旧账仍可能落后。](order-native-cutoff.zh-CN.md)

### 适用条件

[命令](../verification/verify_order_snapshot_set.py)仅依赖 Python 标准库，输出一行 JSON，不加载数据库。支持应用侧 `owned-native-order-set/1` 两份规范 JSON（键排序、紧凑编码）和[现有固定宽度表头及明细模式](../verification/check_order_line_receipts.py#L23-L36)。账本标识 1–64 个 ASCII 字母、数字、下划线或连字符，首位须为字母或数字；不依赖预设账本名。

- 从建表代次 1 起，只接受连续、非空、仅追加的已确认批次。逐次核对行数、唯一键、明细归属与有符号分值；按原始申请顺序[重算各列字节摘要](../verification/verify_order_snapshot_set.py#L111-L148)。不把索引字节相符当作引擎查询验证。
- 每表最多 128 行、64 个文件；每份独立记录和每个包文件最多 1 MiB，两包合计最多 8 MiB。不适用于更新、删除、压缩重排后的历史，也不负责认证归档提供者或授权访问文件。
- [核对记录](../verification/evidence/order-set-contract.json)：原 32 种选择与[旧参考命令](order-native-package-check.zh-CN.md)逐字节输出及退出码一致；新 18、20 文件的两组合成账共 36 种选择，2 匹配、18 停止、16 未核实。两轮一致，零恢复、零切换。
