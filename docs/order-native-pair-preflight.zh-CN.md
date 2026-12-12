# 订单与明细：先核整组，再建恢复目录

**结论：只凭行数、代次，甚至两张表全部原生提交回执，都可能选错账本。** 这次用[原生库](order-native-backup-pilot.zh-CN.md)保存两组已停写、正常关闭的订单和明细。它们各有 4 单、7 条明细、合计 1,785 分，原生五张回执逐项相同；但 301、304 两单正好相差 100 分，合计抵消。不能靠总额相同就切换。

| 完整合成账 | 301 | 302 | 303 | 304 | 表头、明细代次 |
|---|---:|---:|---:|---:|---|
| north | 1,200 | 0 | −120 | 705 | 3、4 |
| south | 1,100 | 0 | −120 | 805 | 3、4 |

## 预检规则和结果

1. [先留回执](../verification/check_native_pair_preflight.py#L38-L49)。在拍快照前，应用独立记录实际提交回执（表名、代次、累计行数）及各批原始业务行。两张表各自有截止点，不存在一个共同引擎代次。回执没有自带逐单内容。
2. [再留整组标识](../verification/check_native_pair_preflight.py#L75-L89)。独立清单绑定账本、截止记录摘要、两张表的代次和行数，以及包内每个文件的名字、长度与 SHA-256。两包各 7、12 个文件。所有者保留清单和截止记录的预期摘要，不从待恢复目录反推；这是可信离线环境中的防误选校验，不是外来包认证。
3. [只读选择](../verification/check_native_pair_preflight.py#L99-L120)。目标路径不传入预检。完整核对后只把已检查的不可变字节交给[恢复阶段](../verification/check_native_pair_preflight.py#L123-L148)，不再按原路径重读。每组输入、父目录和文件在预检前后都核对身份、权限、链接数、修改时间、状态变化时间与内容。
4. 仅匹配者可新建私有空目录。两组分别以表头在先、明细在先的顺序执行两次原生恢复。均完成后才核验两张表、关闭再以两个独立新进程逐行复读。每轮有 11 个索引命中、10 个未命中，逐单明细合计相符，零孤行；新根的表头、明细分别为 4、5 代。源、回执和备份包不变。

| [24 个正常选择](../verification/evidence/native-pair-preflight.json) | 次数 | 动作 |
|---|---:|---|
| `matched:cutoff-only` | 2 | 独立空根演练。只证明截止点，不启写。 |
| `stopped:other-package` | 6 | 截止正确，但有一张或两张表拿成了另一本账。 |
| `stopped:other-cutoff` | 8 | 先发现截止点来自另一本账，停止。 |
| `unverified:no-cutoff` | 8 | 缺少独立截止记录，不能当作空账或无后续提交。 |

组合为 2 个清单 × 2 个表头包 × 2 个明细包 × 3 种截止记录。先检查截止记录，再检查整组数据；22 次拒绝均未创建目标或调用恢复。

**整组预检不是原子恢复。** 实际仍是两张表依次恢复，不能向运行中的业务暴露中间状态；不能据此保证在线备份、断电恢复、真实数据迁移或正式受管装载。若另有后续回执，须[另做截止点对账](order-restore-cutoff.zh-CN.md)，不自动重放。脚本只处理当次生成的自有数据，不收外部包、数据库路径或生产目标。

## 复核

同[原生预检](order-release-preflight.zh-CN.md)构建 Linux x86-64 ReleaseSafe 库，用专用空白工作盘：

```sh
set -eu
: "${WORK:?}"
python3 -B verification/check_native_pair_preflight.py "$WORK/release/lib/libdb.so" "$WORK" >"$WORK/pair.json"
cmp "$WORK/pair.json" verification/evidence/native-pair-preflight.json
```

两轮报告逐字节一致，SHA-256 为 `557b6e71474f6858f9abc08b26bf1e560387ddaadcf64b185923e302b7a881cc`。加 `--show-set-ids` 可显示当轮精确备份集摘要；原生包元数据包含每轮不同的合成源目录，不能把两轮物理摘要当成同一个值。第三轮确认两份物理标识不同，除这两个字段外其余结果一致。[旧双表回归](../verification/check_order_release.py#L146-L164)两个恢复顺序仍与冻结结果相符。
