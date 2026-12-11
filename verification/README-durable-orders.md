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
