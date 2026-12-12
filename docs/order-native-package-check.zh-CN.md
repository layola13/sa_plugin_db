# 只读验包参考命令：只判定是不是原来那一组

[verify_native_order_packages.py](../verification/verify_native_order_packages.py) 只使用 Python 标准库。它不加载数据库、不接收恢复目标、不执行 SQL、引擎维护、恢复、重放或切换，也不向目录写报告。结果是标准输出中的一行 JSON。**退出 0 仅证明这 19 个文件与历史备份清单逐字节对应，不授权恢复或启写。**

## 输入及操作

仅限已隔离、可信、全程静止的合成订单包 `north` / `south`。归档方在[保存时](../verification/check_native_pair_preflight.py#L75-L89)独立保留：

- `BOOK.set`：应用清单 `owned-native-order-set/1`，包含两表代次、行数和各包文件名、字节数、SHA-256，另有截止记录摘要。
- `BOOK.receipts`：同批原始申请与单表回执。两份文件各自的预期 SHA-256 来自所有者在归档时另存的记录。**不能拿待检文件现算的值充作预期值。**
- [原生表快照目录布局](../README_cn.md#L100)：表头 `Orders_2026/3` 下 7 个文件，明细 `OrderLines_2026/4` 下 12 个文件。只传归档副本的叶目录，不给活动数据根。此处只引用布局，不表示正式受管命令开放了维护功能。

在仓库根目录执行。令 `BOOK` 为本次合成账名，`OFFLINE` 为离线副本目录，`SNAPS` 是其下对应的 `.sa/db/snapshots` 目录。两份 SHA-256 来自上述独立记录：

```sh
python3 -I -S -B verification/verify_native_order_packages.py \
  --catalog "${OFFLINE:?}/${BOOK:?}.set" --receipts "$OFFLINE/$BOOK.receipts" \
  --orders "${SNAPS:?}/Orders_2026/3" --details "$SNAPS/OrderLines_2026/4" \
  --set-sha256 "${SET_SHA256:?}" --cutoff-sha256 "${CUTOFF_SHA256:?}"
```

| 码 | 状态 | 操作 |
|---:|---|---|
| 0 | `matched` | 只记“历史整组字节相符”。仍需独立验证和[当前回执对账](order-native-cutoff.zh-CN.md)。 |
| 3 | `unverified` | 缺证据、无法打开或不支持；补齐原始记录后再核，不用空值替代。 |
| 4 | `stopped` | 清单、回执、独立标识或包不属于选定整组，停止并核对原始批次。 |

其他错误退出、无报告或报告不可读均无结论，不得继续。命令只按明确传入的目录和文件读取，单文件上限 1 MiB；[原生元数据作为原始字节](../verification/verify_native_order_packages.py#L37-L88)参与比对，不跟随里面的路径。此处依赖受信任且静止的归档，不认证提供者、不接收任意外来归档、不解析引擎行内容、也不保证后续换时间或换地点读取的还是相同字节。两份清单是本验证方案的独立记录，不是引擎自动生成的标准文件。

## 无需现成包的复核

[独立样例生成器](../verification/check_native_package_command.py)才使用[已固定的原生库](order-release-preflight.zh-CN.md)，在工作盘临时生成两组关账快照、复制归档后启动只读子命令；不需要也不接受真实账本。示例：

```sh
set -eu
: "${WORK:?}"
python3 -B verification/check_native_package_command.py "$WORK/release/lib/libdb.so" "$WORK" >"$WORK/check.json"
cmp "$WORK/check.json" verification/evidence/native-package-command.json
```

[两轮均为 32 次](../verification/evidence/native-package-command.json)：2 次历史匹配；12 次缺截止记录或独立预期值；2 次选错清单、8 次选错回执、2 次各自正确的标识不属于同一组、6 次选错成员包。每次命令前后均核对源目录及离线副本，文件内容、身份、权限与修改状态不变。0 次恢复、重放或切换。报告 SHA-256：`b448dd8c0eb92d70d1d3c15f2da88d82210310a3dd49a1ded9290e99c67182de`。
