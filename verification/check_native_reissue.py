"""Ordinary cancellation and reissue of an existing signed order.

Only synthetic, owner-created data. Each table uses a separate SDK commit,
and each snapshot a separate restore. No physical erasure or atomic pair
claim; neither restored copy may take over the book.
"""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import struct
import sys
import tempfile

from check_closed_order_pair import PACKAGES, catalog, same_copies
from check_native_corrected_restore import INSTALLED, install
from check_native_order_cutoff import COUNTS, FINAL, by_order, original_entries, pinned, view
from check_native_pair_preflight import LIB, directory, freeze, preflight, restore, save
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import (ABSENT, EPOCHS, FORMATS, HEAD, LINES, TABLES,
                                       Info, Table, separate, sha, span)
from check_order_set_contract import native_snapshot
from owned_project_state import snapshot


REQUEST = {
    HEAD: dict(cancel=[[301, 1200]], reissue=[[306, 1200]]),
    LINES: dict(cancel=[[301, 1, 1500], [301, 2, -300]],
                reissue=[[306, 1, 1500], [306, 2, -300]]),
}


def publish(so, root, name, requested):
    db, tx, info = Table(so, root, name), C.c_void_p(), Info()
    db.call("tx_begin", (*db.fields, C.POINTER(C.c_void_p)), *db.address, C.byref(tx))
    assert tx.value
    remove = "tx_delete_u64_key" if name == HEAD else "tx_delete_u64_pair_key"
    types = (C.c_void_p,) + (C.c_uint64,) * (len(db.columns) * 2) + (C.POINTER(Info),)
    count = COUNTS[name]
    for row in requested["cancel"]:
        db.call(remove, types, tx, *db.columns, *row[:-1], C.byref(info))
        count -= 1
        assert info.rows == count
    for row in requested["reissue"]:
        data = struct.pack(FORMATS[name], *row)
        db.call("tx_insert_row", (C.c_void_p, C.c_char_p, C.c_uint64, C.POINTER(Info)),
                tx, *span(data), C.byref(info))
        count += 1
        assert info.rows == count
    reply = Info()
    db.call("tx_commit", (C.c_void_p, C.POINTER(Info)), tx, C.byref(reply))
    assert (reply.epoch, reply.rows) == (FINAL[name], COUNTS[name])
    return dict(table=name, epoch=reply.epoch, rows=reply.rows)


def receipts(base, app, request_sha, reply_shas):
    # The expected state comes from the independent application request
    # and the actual transaction receipts, never from reading the output.
    raw = (app / "request").read_bytes()
    assert digest(raw) == request_sha
    request = json.loads(raw)
    assert request["base"] == base.ledger_id and request["operations"] == REQUEST
    result = original_entries(base.ledger, base.ledger_id)
    for seq, name in enumerate(request["sequence"], 1):
        reply = (app / name).read_bytes()
        assert digest(reply) == reply_shas[name]
        prior, records = result[name]
        for row in request["operations"][name]["cancel"]:
            assert records.pop(tuple(row[:-1])) == row[-1]
        for row in request["operations"][name]["reissue"]:
            key = tuple(row[:-1])
            assert key not in records
            records[key] = row[-1]
        assert json.loads(reply) == dict(sequence=seq, request_sha256=request_sha,
            receipt=dict(table=name, epoch=prior + 1, rows=len(records)))
        result[name] = (prior + 1, records)
    assert set(reply_shas) == set(TABLES)
    return result


def inspect(readers, expected, epochs):
    actual = view(readers)  # exact signed values; duplicate business keys reject
    hits = misses = 0
    for name, (db, handle) in readers.items():
        values = expected[name][1]
        assert actual[name] == (epochs[name], values)
        method = "find_u64_handle" if name == HEAD else "find_u64_pair_handle"
        types = (C.c_void_p,) + (C.c_uint64,) * (len(db.columns) * 2) + (C.POINTER(C.c_uint64),) * 2
        choices = {tuple(r[:-1]) for rows in REQUEST[name].values() for r in rows}
        positions = set()
        for key in sorted(set(values) | choices | set(ABSENT[name])):
            hit, slot = C.c_uint64(2), C.c_uint64()
            db.call(method, types, handle, *db.columns, *key, C.byref(hit), C.byref(slot))
            if key not in values:
                assert hit.value == 0
                misses += 1
                continue
            assert hit.value == 1 and slot.value < len(values) and slot.value not in positions
            row = C.create_string_buffer(struct.calcsize(FORMATS[name]))
            db.call("get_row_handle", (C.c_void_p, C.c_uint64, C.c_void_p, C.c_uint64),
                    handle, slot.value, row, len(row))
            assert row.raw == struct.pack(FORMATS[name], *key, values[key])
            positions.add(slot.value)
            hits += 1
        assert positions == set(range(COUNTS[name]))
    assert (hits, misses) == (11, 13)
    business = by_order(actual)
    assert sum(r["cents"] for r in business.values()) == 1785
    return dict(epochs=epochs, index_hits=hits, index_misses=misses, orders=business,
                grand_total_cents=1785)


def read(so, root, expected, epochs):
    with pinned(so, root) as readers:
        return inspect(readers, expected, epochs)


def reopen(so, root, expected, epochs):
    before = snapshot(root)
    first = separate(read, so, root, expected, epochs)
    assert first == separate(read, so, root, expected, epochs)
    assert snapshot(root) == before
    return first


def capture(so, base, sequence):
    images = {}
    for name in sequence:
        epoch, count = separate(native_snapshot, so, base.source, name)
        assert (epoch, count) == (FINAL[name], COUNTS[name])
        folder = base.source / PACKAGES / name / str(epoch)
        files = catalog(base.source, name, epoch, count)
        same_copies(files, folder)
        image = tuple((p.name, p.read_bytes()) for p in sorted(folder.iterdir()))
        assert {n: digest(data) for n, data in image} == {n: sha(p) for n, p in files.items()}
        images[name] = image
    return images


def exercise(so, area, sequence):
    area.mkdir()
    app = area / "evidence"
    app.mkdir()
    base = save(so, area, "north")
    original = original_entries(base.ledger, base.ledger_id)
    decision, plan = preflight(base, base, base, base)
    assert decision == "matched:cutoff-only" and plan.set_id == base.set_id
    older = {name: snapshot(directory(base.source, name)) for name in TABLES}
    request = encode(dict(base=base.ledger_id, sequence=sequence, operations=REQUEST))
    create(app / "request", request)
    answers = {}
    with pinned(so, base.source) as held:
        before = inspect(held, original, EPOCHS)
        for seq, name in enumerate(sequence, 1):
            reply = separate(publish, so, base.source, name, REQUEST[name])
            record = encode(dict(sequence=seq, request_sha256=digest(request), receipt=reply))
            create(app / name, record)
            answers[name] = digest(record)
            assert inspect(held, original, EPOCHS) == before
        current = separate(receipts, base, app, digest(request), answers)
        images = capture(so, base, sequence)
        assert inspect(held, original, EPOCHS) == before
    for name in TABLES:
        assert snapshot(directory(base.source, name)) == older[name]
        assert freeze(base.source, name) == dict(plan.members)[name]
    unchanged = {p: snapshot(p) for p in (app, base.source, base.ledger, base.record)}
    latest = reopen(so, base.source, current, FINAL)
    old_root, new_root = area / "previous-copy", area / "reissued-copy"
    previous = restore(so, plan, old_root)
    assert previous["business"]["epochs"] == FINAL
    old_rows = reopen(so, old_root, original, FINAL)
    assert old_rows == {**before, "epochs": FINAL}
    assert old_rows["epochs"] == latest["epochs"] and old_rows["orders"] != latest["orders"]
    indexes = install(so, new_root, images)
    new_rows = reopen(so, new_root, current, INSTALLED)
    assert new_rows == {**latest, "epochs": INSTALLED}
    old, new = old_rows["orders"], new_rows["orders"]
    assert 301 not in new and 306 not in old and old[301] == new[306]
    assert old[301] == dict(cents=1200, details={1: 1500, 2: -300})
    assert all(old[k] == new[k] for k in (302, 303, 304))
    delta = {k: (new[k]["cents"] if k in new else 0) - (old[k]["cents"] if k in old else 0)
             for k in old.keys() | new.keys() if old.get(k) != new.get(k)}
    assert delta == {301: -1200, 306: 1200} and sum(delta.values()) == 0
    assert all(snapshot(p) == state for p, state in unchanged.items())
    return dict(publication_sequence=sequence, request_sha256=digest(request),
                application_receipt_sha256=answers, historical=old_rows, current=latest,
                restored_epochs=new_rows["epochs"], restored_indexes=indexes, held_reader_preserved=True,
                current_minus_historical_cents=delta, net_cents=sum(delta.values()),
                older_copy_against_later_receipts="stopped", reissued_copy="matched-to-supplied-cutoff-only",
                unchanged_source_and_archives=True, independent_reopens_per_root=2)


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
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-reissue-") as folder:
        cases = [exercise(so, Path(folder) / str(i), order) for i, order in enumerate((TABLES, TABLES[::-1]))]
    assert cases[0]["current"] == cases[1]["current"]
    print(json.dumps(dict(native_sha256=sha(so), cases=cases, cross_table_atomicity=False,
                          physical_erasure_proven=False, product_verifier_coverage=False,
                          activation_allowed=False, replay_allowed=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
