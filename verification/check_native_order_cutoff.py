"""One offline rehearsal, ordinary authored orders only.

Restore a legitimate old pair to a fresh private target. Separately evaluate
whether it covers later signed corrections, using independent native readers
and acknowledgments. No automatic replay, switching or activation procedure.
"""
import argparse
from contextlib import contextmanager, ExitStack
import ctypes as C
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
from time import perf_counter_ns

from check_closed_order_pair import PACKAGES, catalog
from check_native_pair_preflight import LIB, orders, preflight, restore, save
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import (EPOCHS, FORMATS, HEAD, LINES, TABLES, Info, Snapshot,
                                       Table, reconcile, separate, sha, span)
from owned_project_state import snapshot

EDITS = {HEAD: ((301, 1100), (304, 805)), LINES: ((301, 1, 1400), (304, 1, 500))}
FINAL = {name: EPOCHS[name] + 1 for name in TABLES}
COUNTS = {HEAD: 4, LINES: 7}


def correct(so, base, name):
    db = Table(so, base, name)
    tx, info = C.c_void_p(), Info()
    db.call("tx_begin", (*db.fields, C.POINTER(C.c_void_p)), *db.address, C.byref(tx))
    assert tx.value
    op = "tx_update_row_u64_key" if name == HEAD else "tx_update_row_u64_pair_key"
    args = (C.c_void_p,) + (C.c_uint64,) * (2 * len(db.columns)) + (
        C.c_char_p, C.c_uint64, C.POINTER(Info))
    for row in EDITS[name]:
        db.call(op, args, tx, *db.columns, *row[:-1], *span(struct.pack(FORMATS[name], *row)), C.byref(info))
        assert info.rows == COUNTS[name]
    reply = Info()
    db.call("tx_commit", (C.c_void_p, C.POINTER(Info)), tx, C.byref(reply))
    assert (reply.epoch, reply.rows) == (FINAL[name], COUNTS[name])
    return dict(table=name, epoch=reply.epoch, rows=reply.rows)


@contextmanager
def pinned(so, base):
    with ExitStack() as stack:
        readers = {}
        for name in TABLES:
            db, handle = Table(so, base, name), C.c_void_p()
            db.call("open_read_table", (*db.fields, C.POINTER(C.c_void_p)), *db.address, C.byref(handle))
            assert handle.value
            stack.callback(db.call, "close_read_table", (C.c_void_p,), handle)
            readers[name] = db, handle
        yield readers


def view(readers):
    result = {}
    for name, (db, handle) in readers.items():
        state = Snapshot()
        db.call("snapshot_info_handle", (C.c_void_p, C.POINTER(Snapshot)), handle, C.byref(state))
        assert (state.rows, state.width) == (COUNTS[name], struct.calcsize(FORMATS[name]))
        records = {}
        for i in range(state.rows):
            buf = C.create_string_buffer(state.width)
            db.call("get_row_handle", (C.c_void_p, C.c_uint64, C.c_void_p, C.c_uint64),
                    handle, i, buf, len(buf))
            row = struct.unpack(FORMATS[name], buf.raw)
            assert row[:-1] not in records
            records[row[:-1]] = row[-1]
        result[name] = (state.epoch, records)
    return result


def original_entries(ledger, expected_hash):
    evidence = ledger.read_bytes()
    assert digest(evidence) == expected_hash
    book = json.loads(evidence)
    assert book["book"] == "north" and book["table_cutoffs"] == EPOCHS
    result = {name: (EPOCHS[name], {}) for name in TABLES}
    for entry in book["acknowledged"]:
        values = result[entry["receipt"]["table"]][1]
        for row in entry["requested_rows"]:
            key = tuple(row[:-1])
            assert key not in values
            values[key] = row[-1]
        assert len(values) == entry["receipt"]["rows"]
    return result


def later_entries(ledger, expected_hash, log, checksums):
    # Reconstruct from the independent five original and two later receipts.
    result = original_entries(ledger, expected_hash)
    for name in TABLES:
        raw = (log / name).read_bytes()
        assert digest(raw) == checksums[name]
        entry = json.loads(raw)
        prior, values = result[name]
        assert entry["base"] == expected_hash
        receipt = entry["receipt"]
        assert receipt == dict(table=name, epoch=prior + 1, rows=len(values))
        for row in entry["requested_updates"]:
            key = tuple(row[:-1])
            assert key in values
            values[key] = row[-1]
        result[name] = (receipt["epoch"], values)
    return result


def by_order(state):
    heads, items = state[HEAD][1], state[LINES][1]
    assert {k for k, _ in items} == {k for k, in heads}
    out = {}
    for (key,), cents in sorted(heads.items()):
        lines = {n: v for (k, n), v in sorted(items.items()) if k == key}
        assert lines and sum(lines.values()) == cents
        out[key] = dict(cents=cents, details=lines)
    return out


def activation(restored, fresh, accepted):
    if not fresh or not accepted or fresh != accepted:
        return dict(status="unverified", changes=None, net_cents=None, switch_allowed=False)
    previous, current = by_order(restored), by_order(fresh)
    assert previous.keys() == current.keys()
    changes = [dict(order=key, historical=previous[key], latest=current[key],
                    difference_cents=current[key]["cents"] - previous[key]["cents"])
               for key in previous if previous[key] != current[key]]
    # An exact amount match still would not authorize promotion in this drill.
    return dict(status="stopped" if changes else "matched", switch_allowed=False, changes=changes,
                net_cents=sum(c["difference_cents"] for c in changes))


def exercise(so, area):
    start = perf_counter_ns()
    owner, log, target = area / "owner", area / "later", area / "private-copy"
    owner.mkdir()
    log.mkdir()
    backup = save(so, owner, "north")
    historical = original_entries(backup.ledger, backup.ledger_id)
    original = snapshot(backup.source / PACKAGES)
    early = perf_counter_ns()
    checksums = {}
    with pinned(so, backup.source) as held:
        assert view(held) == historical
        # Both source transactions complete normally before current reads.
        # They are not a cross-table transaction or a live backup.
        for name in TABLES:
            ack = separate(correct, so, backup.source, name)
            entry = encode(dict(base=backup.ledger_id, receipt=ack, requested_updates=EDITS[name]))
            create(log / name, entry)
            checksums[name] = digest(entry)
        stable = snapshot(owner), snapshot(log)
        for name in TABLES:
            catalog(backup.source, name, FINAL[name], COUNTS[name])
        assert view(held) == historical and snapshot(backup.source / PACKAGES) == original
        truth = separate(later_entries, backup.ledger, backup.ledger_id, log, checksums)
        assert separate(reconcile, so, backup.source, FINAL, orders("south"))["grand_total_cents"] == 1785
        selection_start = perf_counter_ns()
        with pinned(so, backup.source) as latest:
            current = view(latest)
            assert current == truth and current != historical
            status, plan = preflight(backup, backup, backup, backup)
            assert status == "matched:cutoff-only" and plan.set_id == backup.set_id and not target.exists()
            restoration_start = perf_counter_ns()
            result = restore(so, plan, target)
            fixed = snapshot(target)
            review_start = perf_counter_ns()
            with pinned(so, target) as reader:
                restored = view(reader)
                assert by_order(restored) == by_order(historical)
                assert {n: restored[n][0] for n in TABLES} == {n: current[n][0] for n in TABLES} == FINAL
                assert view(held) == historical and view(latest) == current
                report = activation(restored, current, truth)
                unknown = activation(restored, current, None)
                assert unknown == activation(restored, None, truth) == activation(restored, historical, truth)
                assert unknown == dict(status="unverified", changes=None, net_cents=None, switch_allowed=False)
                assert report["status"] == "stopped" and report["net_cents"] == 0
                assert [(c["order"], c["difference_cents"]) for c in report["changes"]] == [(301, -100), (304, 100)]
    assert snapshot(target) == fixed and (snapshot(owner), snapshot(log)) == stable
    end = perf_counter_ns()
    stamps = (start, early, selection_start, restoration_start, review_start, end)
    labels = ("fixture_and_backup", "later_writes_and_independent_read", "pin_and_preflight",
              "isolated_restore_and_reopens", "compare_and_close")
    timing = {k: (b-a) // 1000 for k, a, b in zip(labels, stamps, stamps[1:])}
    timing.update(recovery_phase=(end-selection_start)//1000, entire_drill=(end-start)//1000)
    return dict(native_sha256=sha(so), historical_preflight=status, cutoff_sha256=backup.ledger_id,
                subsequent_receipt_and_request_sha256=checksums, recovery="restored-privately-not-activated",
                original_epochs=EPOCHS, current_epochs=FINAL, restored_epochs=result["business"]["epochs"],
                held_original_preserved=True, source_unchanged_after_last_commit=True,
                target_unchanged_after_restores=True, current_review=report,
                incomplete_or_old_evidence=unknown, native_table_restores=2,
                fresh_target_reopens=result["independent_reopens"], cross_table_atomicity=False,
                replays=0, switches=0, recovery_commands=1), timing


def main():
    if not __debug__ or sys.platform != "linux" or os.uname().machine != "x86_64":
        raise SystemExit("requires Linux x86-64 with assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    args = p.parse_args()
    so, work = (path.resolve(strict=True) for path in (args.library, args.work))
    assert sha(so) == LIB
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-native-cutoff-") as folder:
        evidence, timing = exercise(so, Path(folder))
    print(json.dumps({"elapsed_microseconds": timing}, sort_keys=True), file=sys.stderr)
    print(json.dumps(evidence, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
