# Native test-only order timing harness

This is an explicit opt-in test, never part of the installed database. It
drives the public native interfaces from one C executable. The optional SQLite
system library is linked to **that executable only**, not to the plugin. No
external service, application data or migration is involved. Linux x86-64,
C11, Python 3.11+, and the system SQLite shared library suffice for the driver.

Rebuild both plugin revisions with the same Zig 0.17.0 compiler, linked local
SCI `sio` module, and `zig build -j2 -Doptimize=ReleaseSafe`. Save both
`libdb.so` files outside the tree. Use the same working disk and a **new**
results directory (existing results are not overwritten):

```sh
cc -O2 -std=c11 -Wall -Wextra -Werror verification/bench_durable_orders_native.c -ldl -l:libsqlite3.so.0 -o "$WORK/orders-driver"
python3 verification/run_durable_orders_profile.py "$WORK/orders-driver" "$BASE/libdb.so" "$CANDIDATE/libdb.so" "$WORK/scratch" "$WORK/new-results"
```

Each row has a unique integer business ID and signed integer cents. The plugin
uses a unique index and ordinary per-row inserts inside **one explicit
transaction per group**. SQLite uses its integer primary key, prepared binds,
BEGIN IMMEDIATE and WAL with synchronous=FULL (read back). The target's normal
barriers stay in place; no unsafe/no-sync mode. This does not constitute a
power-loss trial or a promise that all backends/hardware order durable writes
identically. SQLite code or data is not shipped by the plugin change.

After every group the writer exits normally. A different process, using the
*opposite* plugin binary for the plugin comparisons, checks every row, unique
lookup, signed amount, row count and snapshot epoch. The SQLite control checks
the corresponding records and quick_check. Before that reopen, the harness
also fingerprints complete on-disk WAL row frames in bulk groups; transaction
IDs in the enclosing begin/commit records are not part of that fingerprint.

The reported wall time covers begin, inserts and durable commit acknowledgment.
It excludes schema setup, reopening and the cost of checkpointing incurred by
that later reader. Therefore a quick bulk commit is **not** a claim of faster
full lifecycle or a measured read-latency win. Each group uses a fresh schema,
one pinned process CPU and a same-disk fixture, no system tuning. Three arms
appear in all six orders. Raw transaction times and per-group CPU/WAL/checks
are in the evidence directory, including slow outcomes. For 96 samples,
nearest-rank per-group p99 is that group's maximum; it is not stable service
p99. No p99 is presented for 32 or 1 transaction per arm.

## Diagnostic, broad frame helper (not installed)

Baseline product source is [e661cfa4](https://github.com/layola13/sa_plugin_db/commit/e661cfa4fd687a85ce94a76903b43ee1ac979087).
The local broad trial reserved an entire frame and copied row header and body
directly into the final WAL buffer. It changed the common frame encoder and
removed the per-row temporary list. This trial is **not** a product change in
this checkpoint. [Raw timings](evidence/wal-orders-wide/raw.csv),
[group metadata](evidence/wal-orders-wide/arms.csv) and
[hashes/paired summaries](evidence/wal-orders-wide/summary.json) identify the
exact tested binaries. Native control is system SQLite 3.46.1, not the Python
SQLite used in the separate compatibility test.

| Fixed group | Baseline / trial / SQLite wall per transaction (median of group means) | Interpretation |
|---|---:|---|
| 1 row per tx, 96 tx | 6.95 / 7.57 / 0.247 ms | Trial p99 (group maximum) 33.34 ms vs baseline 11.78 ms. Not a general fix. |
| 32 rows per tx, 32 tx | 5.53 / 5.36 / 0.252 ms | Staging faster; no robust win for a complete transaction. |
| 8192 rows, 1 tx | 47.65 / 2.38 / 2.84 ms | Baseline/trial wall paired 19.53x [14.17,55.78]. Trial/SQLite [0.666,1.067], not a reliable win vs SQLite. |

54 fresh native groups, 167,616 fully checked rows. The two plugin builds
produced the same row-frame fingerprint (8192 records; actual WAL 311354
bytes before reading). The small groups use the existing legacy route:
commit occupies roughly 86% of broad-trial wall time for one-row
transactions. This is stage wall-time attribution, not per-syscall evidence,
not physical drive timings, and does not reproduce the external 600x number.
Next: restrict the change to transactions already large enough for the existing
WAL path, preserve all other framing/commit behavior and qualify small tails.

### Predeclared small-transaction guard for the bounded follow-up

Before timing the narrower change, the auxiliary `--tail-control` run sets
eight windows, 256 single-row transactions in every arm and two copies of
the **same baseline ELF** alongside candidate and SQLite. Four balanced
position/predecessor orders repeat in reverse order. Report every ratio and
the identical-ELF spread. For the candidate over the geometric mean of its
two same-window baseline arms, require the seventh ordered ratio out of
eight to be at most 1.05 for wall time and 1.10 for full-transaction p99.
This is a conservative practical gate, not a hardware SLA; if the two
identical controls are unstable, report that uncertainty rather than infer
equivalence. The native driver and transaction/wire semantics are unchanged.

### Result: bulk benefit reproduced; bounded candidate remains experimental

The narrower local candidate uses the old frame encoder and barriers. Only
when the transaction **already** has at least the preexisting 4096 bytes of
staged WAL and the next row fits 256 bytes does it use bounded local framing
scratch. Small, empty and wide rows keep the existing path. Named frame bytes
and real 2×4096 independent writers, acknowledgment/reconciliation and small
writer checks passed (11/11 build steps in native Linux ReleaseSafe).

[Native groups](evidence/wal-orders-bounded-native/summary.json) and
[matched tail and A/A](evidence/wal-orders-bounded-tail/summary.json) include
all arms; `arms.csv` and `raw.csv` in each directory preserve the per-arm and
per-transaction samples. 54 + 32 arms, 175,808 complete row lookups. The
old/new writer and opposite reader still agreed on all 8192 bulk record frames.

* Bulk wall medians 58.84 / 3.05 / 2.95 ms (baseline / trial / SQLite);
  baseline/trial paired 18.38×, range 11.41–31.03×. This is ordinary valid
  data, not a proof of full SQLite semantics.
* Eight 256-transaction small windows: p99 medians 27.58 / 25.73 /
  25.12 ms for baseline / trial / identical baseline repeat (SQLite 1.23).
  The 7th-of-8 trial/geometric-baseline ratio is **1.275**, failing 1.10.
  A/A median tail spread is 22.4%; do not infer the candidate caused or fixed
  that spread. Wall 7th-of-8 **1.0525** also misses 1.05. Neither gate passed.
* No product optimization is promoted. Both trials stay out of the shipping
  branch. The original SHA-qualified read/reopen proof remains valid.

A separate static finding breaks any claim of equality for *all* business
semantics: the explicit large-transaction dispatcher selects WAL by staged
size, while legacy index building is where uniqueness errors can surface.
The measurements above verify unique, nonconflicting orders, not that the
large route rejects a conflicting business ID before acknowledging it.
Fix/verify that transaction contract before re-scoring performance on it.
