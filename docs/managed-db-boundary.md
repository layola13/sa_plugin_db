# Managed DB boundary and native SDK (Linux x86-64)

This is a dispatch and authority inventory, not a claim that native machine code is sandboxed. It applies to this DB branch with the [SCI scoped broker](https://github.com/layola13/sci/tree/dot-db-scoped-root) supporting operations 15–20. No database was migrated or reset.

## The entry that actually runs

SCI’s `src/plugins/runtime_dispatch.zig` installs the loaded package policy and per-invocation host authorization in the plugin broker; it invokes the published `PluginDescriptor.handle_command`. In DB that descriptor calls `runDbCommandAbi`. Every DB request through that descriptor, including one made by an older host or without callbacks, is **managed**. The classifier in [managed_dispatch.zig](../src/managed_dispatch.zig) and the exhaustive switch in [plugin.zig](../src/plugin.zig) are the single routing point. There is no `--trusted` switch; supplying grant-shaped arguments does not make a handler trusted. Without a usable broker the valid managed shapes refuse to access storage. Missing/mistyped arguments may instead return a syntax error, still without storage access.

The broker's pinned project-directory object and generated/validated leaf names select actual storage. Host and manifest policies must both agree; a manifest describes a ceiling rather than an OS-wide sandbox. This DB source calls **7, 11 and 15–20**. The intervening legacy identifiers are not outgoing calls from this version. See the [two-layer SELECT source contract](managed-read-authority.zh-CN.md) and [checked inventory](../verification/evidence/managed-read-authority.json); the source unit is not a formal plugin load.

| Available hosted shape | Bound storage operation | Not implied |
|---|---|---|
| `init SCHEMA --stdout` | Read that schema leaf (7), emit only to caller stream | No table or output file is created |
| `init SCHEMA` | Same read; publish the generated interface (15) | No implicit overwrite: SCI checks host and manifest write/create, plus delete on both before replacing an existing interface |
| `create SCHEMA [--unique-u64=KEY]` | Read exact schema/required catalog leaves, exclusively create catalog (16/17); unique form also creates its empty declared index | Not a reset, delete, recovery or grant to unrelated tables |
| `insert`, `insert-batch` | Existing parameterized planner + host-verified append/unique/unique-batch (18/19/20); receipts only on confirmation | Not general UPDATE/DELETE, cross-table SQL, or a guarantee an uncertain commit rolled back |
| `ingest T leaf.csv --managed-csv --require-unique-u64=KEY` | Read the exact project CSV (7), then unique row (19) for one row or unique batch (20) for 2–64 | Not the old CSV/JSONL importer; names, 32 KiB and 64-row limits remain |
| `select T --current …` | Verify current catalog/WAL via held root, cooperating table lock and snapshot operation (11) | No checkpoint substituted for a current miss |
| `select T --checkpointed …`, `row T N --checkpointed`, `status T --checkpointed` | Read the authorized manifest, generation metadata and requested column objects as required | Checkpointed status is not full verification or a current view |

**Read/write/create/delete are not synonyms.** For a new interface use
`sa db init Orders.sadb-schema '--allow-read=$PROJECT/Orders.sadb-schema' '--allow-write=$PROJECT/Orders.sai' '--allow-create=$PROJECT/Orders.sai'`.
Replacing it additionally requires `'--allow-delete=$PROJECT/Orders.sai'`.
The caller grants are for that exact entry of the bound project; the plugin manifest must also grant the operation.
There is no managed arbitrary-delete entry, no fallback to operation 8, and no implicit creation even with broad write.
For read-only generation use `--stdout` plus the read grant alone.
For a new **table** grant both write and create on each new output leaf:
`.write.lock`, `.sai`, `.meta.0`, `.manifest`, plus `.meta.1` and the declared
`.idx.u64.COL.1.dat` for a unique order table (COL is the physical key
column number). These never replace existing entries. Retain the separate
read grants on the schema and guard leaves.

On **insert** or **managed CSV**, keep the original read grants and writes
on the lock, WAL and epoch signal. Grant create on each new WAL or epoch
entry, e.g. `'--allow-create=$PROJECT/Orders.wal'` and
`'--allow-create=$PROJECT/Orders.epoch'`. When both already exist no new
caller create grant is necessary. This is decided by the host with its
writer lock held, not by an existence bit in the plugin. The manifest
remains a ceiling. No retry through an older operation is attempted.

## Explicitly unavailable in managed mode

Qmod register, register-aot and exec; bare CSV/JSONL ingest; index-u64; inspect (table or module) and full status; snapshot/restore/recover/verify/compact; lock/unlock. They now return **operation unavailable in managed DB mode** without inspecting the candidate table, file or module. This does not implement them, nor permit stale data or a weaker managed equivalent. Unknown future commands have no default handler. Legacy examples elsewhere describe engine capabilities, not a promise that they can be invoked via `sa db`. Existing data and trusted native APIs are preserved.

## The separate native SDK

The public `db.sai/db.sal` interface and native ELF are reconciled by exact symbol name. The current 321 exports divide by **first argument**, not by security approval:

| SDK family | Count | Trust contract |
|---|---:|---|
| explicit native root argument | 75 | Trusted native caller must authorize and supply the intended root; not a broker-issued project grant |
| existing engine handle | 221 | Depends on how the caller acquired and kept the handle; no automatic isolation |
| already-open reader owner | 10 | Retained statement or lease on an existing native owner; no path-open permission |
| numeric/date/bool conversions and caller-owned bitmap helpers | 14 | No project root or storage authority granted |
| process durability setting | 1 | Trusted process-level switch, not a managed CLI option and not exercised here |

The SLA database wrapper and native functions remain native clients, not a route from the descriptor to trusted I/O. Cached native code/FFI and arbitrary process loads are not made safe by this table. Native persistence, multiwriter consistency across every checkpoint/reopen, backup/restore, physical power loss, and a full SQLite replacement require their own evidence.

## Replay on fresh owned resources

From the DB checkout with fixed SCI as a sibling; `WORK` is a directory on the work disk and `HOME_DB` a dedicated plugin installation. No old package, external server or real business data should be given to the dispatch test.

```sh
zig test -OReleaseSafe src/managed_dispatch.zig --test-filter 'managed entry accepts only explicit'
zig build -j2 -Doptimize=ReleaseSafe install check-abi-symbols check-sal-facade check-interfaces check-order-reconciliation
SA_PLUGINS_HOME="$HOME_DB" "$HOST" plugin install --dev "$PWD"
python3 verification/check_managed_dispatch.py "$HOST" "$HOME_DB" "$WORK"
python3 verification/check_published_row_cli.py "$HOST" "$HOME_DB" "$HOME_DB/installed/db/current/libdb.so" "$WORK"
python3 verification/check_project_schema_cli.py "$HOST" "$HOME_DB" "$WORK" --previous-host "$OLD_HOST"  # b0c1c79f
```

The dispatcher check requires the candidate's specific installed skill marker before it attempts any maintenance-shaped command. Ordinary, owned operations must report the correct view/receipts. Disabled operations must produce an error and no output, with no changes to file names, identity, contents or modification/change times. Named checks are reported separately from ABI counts and from durability at power loss.

[Recorded Linux result and artifact fingerprints](../verification/evidence/managed-dispatch.json).

[Installed entry-grant checks and artifact fingerprints](../verification/evidence/project-schema-grants.json).

## Replaying data-entry authorization

After installing, set `LIB="$HOME_DB/installed/db/current/libdb.so"`. Use
the op-15 host (0bf2fad6) as `OP15` and the pre-managed-CSV home (575efe76)
as `PRE_CSV` to exercise explicitly unsupported versions on owned fixtures.

```sh
python3 verification/check_managed_create_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK" --previous-host "$OP15"
python3 verification/check_managed_insert_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK" --previous-host "$OP15"
python3 verification/check_managed_unique_order_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK" --managed-create --previous-create-host "$OP15" --previous-host "$OP15"
python3 verification/check_managed_unique_order_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK" --atomic-batch --previous-batch-host "$OP15"
python3 verification/check_managed_unique_order_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK"
python3 verification/check_managed_csv.py "$HOST" "$HOME_DB" "$PRE_CSV" "$WORK"
```

[Eight installed checks](../verification/evidence/managed-data-grants.json),
including the two schema and dispatch checks above, test real old-host refusals
and missing entry grants. Denials check names, contents, device/inode,
mode, link counts, mtime and ctime for the owned directory and its entries.

## Correcting orders: a native action, not a new grant

The paired Linux test uses the trusted native transaction ABI to **update, cancel,
and replace** ordinary orders. It does not add those commands to the managed CLI.
The [previous installed gate](../verification/evidence/mixed-order-recovery.json)
correctly refused to treat a mixed native WAL as a current miss. The new read
path handles one more complete, witnessed case **without checkpointing**:

* The existing shared-lock capture (operation 11) still identifies one exact
  manifest generation, generation metadata and a bounded WAL. All normal grants
  and projected-column checks apply. This is not a new index grant.
* In a contiguous current stream, the reader applies inserts plus replacements
  and order-preserving deletions of rows inserted in the same transaction
  **or in a prior committed transaction of this captured WAL**. It mutates only
  a private list of borrowed row slices, never a checkpoint row or any stored
  transaction. Frame checks, commit IDs, epoch continuity and
  table limits remain mandatory. Cumulative deletion movement is bounded at
  1,048,576 row references per capture, in addition to the 1 MiB WAL byte cap.
* Incomplete or unverified captures, edits touching physical rows,
  mixed historical streams and unsupported
  shapes are still unavailable. No result escapes from a partial scan.
  Unavailable is not a missing order and does not authorize retry.
* The writer and historical witness paths stay append-only. Managed INSERT
  still refuses to extend a correction stream. Only the separate trusted
  native reader performs the checkpoint in this test.

[Current read and prior-build comparison](../verification/evidence/current-pending-corrections.json)
uses the same ordinary fixture as before. The old held reader retains its
original rows and unique index. For the paired run, `PREVIOUS` is an isolated
installation of DB 8b8516c7, and `HOME_DB` contains this version on the same host.

```sh
zig build -Doptimize=ReleaseSafe check-mixed-order-recovery
python3 verification/check_mixed_order_recovery.py "$LIB" "$WORK" --host "$HOST" --home "$HOME_DB" --previous-home "$PREVIOUS"
python3 verification/check_mixed_order_recovery.py "$LIB" "$WORK" --host "$HOST" --home "$HOME_DB" --previous-home "$PREVIOUS" --second-first
```

The last invocation deliberately stages the second writer first and rechecks
the complete old snapshot before letting it publish. It does not infer physical
lock wait time, device failure behavior, or cross-machine coordination.

### Reading an earlier writer's pending order

DB 34a18ef1 handled changes to rows staged inside their own transaction.
The [installed handoff check](../verification/evidence/current-order-handoff.json)
instead publishes two **separate** batches before two new native processes
correct them. One correction has no inserts; the other cancels and reissues
orders in the earlier batch, moving the second batch's positions. Their common
business key must reflect the later receipt, with both writers' independent
changes retained. An indexed old reader stays at epoch 6 throughout. The
managed checks use only the existing operation 11 read grants, without index
or notification grants, and compare the same objects before and after every
read and refusal. A separate trusted native reader folds the log **after** the
managed checks. This is not a managed UPDATE or DELETE command.

Use the previous isolated installation of **34a18ef1** as `PRIOR` and the
same SCI 79780b44 host. The three schedules use fresh projects. Two further
checks run the independent native and managed recovery contracts on this
installed library, not just the build-tree copy.

```sh
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --previous-home "$PRIOR"
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --previous-home "$PRIOR" --hold six-first
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --previous-home "$PRIOR" --hold seven-first
python3 verification/check_writer_recovery.py "$LIB" "$WORK"
python3 verification/check_managed_writer_recovery.py "$HOST" "$HOME_DB" "$WORK"
```

No model simulates a failed device or tests actual power loss. A rejected
partial capture cannot certify absence of an order or authorize its retry.

### Original orders already checkpointed

Use the **same installed runtime** (DB c9ea6952 and SCI 79780b44), changing
only the timing of the first checkpoint:

```sh
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --checkpoint-seeds --hold six-first
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --checkpoint-seeds --hold seven-first
python3 verification/check_current_order_handoff.py "$HOST" "$HOME_DB" "$WORK" --checkpoint-seeds
```

The seeds are now physically published at epoch 8. Keep that reader open
through both real writers. An edit to an existing indexed row no longer meets
the append-only unique-index conditions in `canAcknowledgeUniqueRowsViaWal`.
The writers publish the table directly: **epoch 10 and zero WAL bytes** before
the first managed read of 6104. No fresh native open, recovery or checkpoint
intervenes after the edits. A held snapshot still sees the original 756 orders.
The new reader also sees 756, with the corrected amounts, cancellations and
replacements. Compare results by last receipt, not process start order.
[Both paths and full-row digests](../verification/evidence/current-checkpointed-orders.json)
agree in each order. This validates the existing synchronous path; it does
**not** add a decoder for WAL edits addressing physical rows, make unavailable
equivalent to a miss, or expand any grant.

### Independent process exit after receipt

```sh
python3 verification/check_post_receipt_exit.py "$HOST" "$HOME_DB" "$WORK"
```

Run on the same pair as above. This separate [installed check](../verification/evidence/post-receipt-exit.json)
starts each correcting writer in its own process. The parent validates the
successful receipt, records it in a separate file outside the table directory,
syncs and rereads that file, then tells the writer to exit immediately using
`os._exit(86)`. The parent verifies that exact exit status before any current
lookup. No other process is terminated. There is no blind retry or write-back
during verification. The first writer has exited before its successor starts.
After both writers have exited, two fresh native processes verify the complete
table, row order and unique index. This covers a specific process lifetime
boundary, **not** failure during commit, OS crash, lost storage, or power loss.

### Closed native snapshots in new owner directories

This is an installed **trusted native** contract for one indexed, two-column
table. It does not add managed snapshot, restore or verify commands. The
fixture never copies an active DB directory. It first closes each writer,
uses a fresh native reader to finish the checkpoint, checks the manifest and
empty WAL, closes the reader, and completes `sa_db_verify` and `sa_db_snapshot`
in separate processes. Only the resulting five ordinary snapshot files
(metadata, schema, two columns, unique index) are copied to an empty,
test-owned destination under `.sa/db/snapshots/Orders_2026/<epoch>/`.

The snapshot package remains unchanged, including its original schema
location. A restore publishes the location of the **destination's** own
schema in the new active metadata. DB 5bb4de1a copied the right schema bytes
but kept the source location. Each of two paired runs uses the same package
for old and new DBs in separate directories. Package hashes are checked
within a transfer, not across distinct source roots.

| Closed snapshot | Order receipts | Rows | Order 5001 (cents) | Fresh restore | After 108 new orders |
|---|---:|---:|---:|---:|---:|
| Before corrections | 5 | 540 | −501 | epoch 7 | 648 rows at epoch 8 |
| After corrections | 7 | 540 | 95502 | epoch 9 | 648 rows at epoch 10 |

The source epochs are 6 and 8. Fresh restore publishes one generation above
the saved epoch; it is not a new order receipt. Every restored state and
successor state gets two independent native reopens, including all 1,004
candidate index hits/misses, plus a direct byte comparison of every row.
Each run also checks 32 narrow managed point reads and 16 missing-grant
refusals without changing the inspected tree. See [recorded results](../verification/evidence/closed-order-snapshot.json).
The five ordinary regression groups below are separate from the restore fixture.

```sh
LIB="$HOME_DB/installed/db/current/libdb.so"
python3 verification/check_closed_order_snapshot.py "$HOST" "$HOME_DB" "$WORK"
# Optional: PRIOR is a dedicated installation of DB 5bb4de1a.
python3 verification/check_closed_order_snapshot.py "$HOST" "$HOME_DB" "$WORK" --previous-home "$PRIOR"
python3 verification/check_project_schema_cli.py "$HOST" "$HOME_DB" "$WORK"
python3 verification/check_managed_create_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK"
python3 verification/check_managed_dispatch.py "$HOST" "$HOME_DB" "$WORK"
python3 verification/check_managed_unique_order_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK" --atomic-batch
python3 verification/check_published_row_cli.py "$HOST" "$HOME_DB" "$LIB" "$WORK"
```

This does not establish live copy, cross-table consistency, in-place rollback
over an active WAL, arbitrary archive import, native sandboxing, or durability
under OS/device failure. It does not migrate a real database.

### First managed writes after a trusted restore

A native write after restore does not prove the managed application can
write. In DB 025a6511, restoring the epoch-8 package into an empty root
published a new catalog at 9 but still named its sole unique u64 index for 8.
The paired host requires the declared key object for the published generation.
With all ordinary grants, each first write was refused, without a receipt.
No managed authorization rule was relaxed.

For this supported index shape, durable restore now copies the original
index bytes under the destination generation's generated name, updates the
owned catalog path, and validates the copy before publishing the manifest.
The package, checksum fields and column data are unchanged. This applies to
new restores, not an in-place conversion of already restored catalogs.

```sh
python3 verification/check_restored_order_grants.py "$HOST" "$HOME_DB" "$WORK"
# Optional: PRE_INDEX is an isolated installation of DB 025a6511.
python3 verification/check_restored_order_grants.py "$HOST" "$HOME_DB" "$WORK" --previous-home "$PRE_INDEX"
```

The [installed cases](../verification/evidence/restored-order-grants.json)
rotate the first writer across three fresh restores. Single insert (1),
batch (2) and CSV (3) add the same six order IDs in different receipt orders.
Each starts at 540 rows and finishes at 546, epoch 12. Physical digests
differ by order; each is checked against its own independent sequence.
No native open, repair, or checkpoint intervenes between restore and the
three successful managed publications. The first write requires explicit
WAL and notification creation grants; later appends need no new entries.
Each rotation checks 19 declared missing-grant refusals and 25 normal reads
against a same-tree identity/time/content witness, then reconciles all rows
and the unique index on two independent reopens. Scope remains a trusted
single-table snapshot in an empty owner destination, not online migration.

## Order headers and line items: where a transaction ends

Scope at DB `4376b97d` and SCI `79780b44`, Linux. A single order and its
line items cannot be committed or rolled back together through the public
interfaces checked here. A successful header write says nothing about a
subsequent line write.

* [README, transaction contract](https://github.com/layola13/sa_plugin_db/blob/4376b97d1f6203f14c62219d320b4ea16fe1e400/README.md#L883-L895)
  specifies a single-table transaction. [SDK declarations](../db.sai#L45-L89)
  bind each `tx_begin` or `coltx_begin` to a root and **one** table. Commit
  and rollback take one handle. The [bound insert helpers](../db.sai#L324-L328)
  stage on that same handle. [WriteTransaction](../src/table.zig#L401-L424)
  owns one table lock, table metadata and per-table WAL state. See
  [begin](../src/db_saasm_api.zig#L1583-L1599) and
  [commit](../src/db_saasm_api.zig#L2399-L2415).
* A Qmod [read-source/write-target procedure](../src/db_stub.zig#L4342-L4358)
  has [one write target](../src/db_stub.zig#L696-L714). Pinning another table
  for reading does not enlist it in the commit. See the
  [VM publication contract](vm_concurrency_epoch.md#L110-L124).
* The [managed command routes](../src/managed_dispatch.zig#L25-L44)
  expose no transaction coordinator. [Batch insert](../src/plugin.zig#L890-L927)
  binds several rows to one table, not multiple tables to one receipt.

The [installed witness](../verification/evidence/order-line-receipts.json)
matches all 321 SDK declarations to dynamic symbols, checks the 43 `tx` and
4 `coltx` signatures for table/handle scope and lists eight managed families.
The business test uses **only** supported native row transactions: two
commits for four headers, three for seven lines, plus one separate rollback
per table. After all writers close, two fresh processes each check row bytes
and positions, 11 unique index hits and 10 misses including both rolled-back
keys, and reconcile every signed line total to its header. The sum is 1,785
cents. This is application reconciliation, not foreign-key enforcement or
a test of an unavailable multi-table transaction.

```sh
python3 verification/check_order_line_receipts.py "$HOST" "$HOME_DB" "$WORK"
```

Before promising atomic orders, specify a root transaction ID and fixed,
authorized participant set, take locks in a stable order and stage private
table generations. Readers and backups must pin one root decision mapping
all participants to their generations and digests. Acknowledge only after
that decision is durable. Resolve uncertain outcomes by ID, not blind retry;
discard uncommitted generations together. This is a design requirement, not
an implemented API.

## Closed order and line-item snapshot pair

These are two **separate** trusted native snapshots, not an atomic database
backup. Each [SDK call](../db.sai#L127-L130) takes one table name; restore
also takes that table's epoch. The [native wrappers](../src/db_saasm_api.zig#L3323-L3355)
call a [per-table snapshot and restore](../src/table.zig#L22871-L22920).
Each [package location](../src/table.zig#L1097-L1113) includes that table and
its epoch. The [destination publication](../src/table.zig#L4607-L4644)
advances its local epoch. No managed snapshot command was enabled.

```sh
python3 verification/check_closed_order_pair.py "$HOST" "$HOME_DB" "$WORK"
```

[Installed check](../verification/evidence/closed-order-pair.json) with DB
`4376b97d` and SCI `79780b44`: the owner fixture stops writing, finishes
normal reads/checkpoints, closes all handles, checks both WALs are absent
or empty, and verifies each table. No writer runs during either capture.
The fixture records each package digest alongside its table's last receipt
in memory. It checks every saved file against the corresponding active
artifact, then copies **only** these packages to separate empty roots:

| Table | Receipts | Rows | Saved epoch | Files | Restored epoch |
| --- | ---: | ---: | ---: | ---: | ---: |
| Orders_2026 | 2 | 4 | 3 | 7 | 4 |
| OrderLines_2026 | 3 | 7 | 4 | 12 | 5 |

One root restores headers first; the other restores lines first. The
application opens neither until both tables are restored. Each table
passes native verification, schema-location and artifact checks. Two fresh
processes per destination check every row and its ordinal, both unique
index shapes, negative/zero amounts, absent keys and per-order totals.
In both orders the sum is 1,785 cents. The full source tree and the
destination packages are unchanged across restores, excluding access times.
Two complete runs give identical business results. Package hashes are
checked within each run, since source schema paths are specific to the run.

The owner supplies quiescence and the table pairing. Different table epochs
are **not** a joint database version. This does not test a live backup,
all-or-nothing publication across tables, opening a partially restored
destination, managed writes against a composite index, or a migration.
