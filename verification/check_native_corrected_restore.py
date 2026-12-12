"""Synthetic, corrected order snapshots: isolated native restore and first use.

Only the independent owner authorizes these three empty test roots. The pair
never accepts application writes. The shipping single-table writer exercises
one ordinary append in each of two OTHER disposable roots, never as a group.
"""
import argparse
import ctypes as C
from dataclasses import replace
import json
import os
from pathlib import Path
import sys
import tempfile

from check_column_order_receipts import BASE, CANDIDATE
from check_closed_order_pair import PACKAGES, catalog, operation
from check_native_corrected_set import archive, assert_readback, current_pair, issue
from check_native_order_cutoff import COUNTS, FINAL
from check_native_pair_preflight import LIB, orders, save
from check_order_backup_set import create, digest
from check_order_line_receipts import (ABSENT, EPOCHS, HEAD, LINES, TABLES,
                                      Table, separate, sha)
from order_correction_evidence import History, review
from owned_project_state import snapshot

BASELINE = Path(__file__).resolve().parent / "evidence/native-corrected-set.json"
INSTALLED = {name: FINAL[name] + 1 for name in TABLES}
NEW_ROWS = {HEAD: (306, 420), LINES: (306, 1, 420)}


def approved_images(so, area):
    owner, app = area / "owner", area / "requests"
    owner.mkdir()
    app.mkdir()
    source = save(so, owner, "north")
    old = archive(area / "earlier", source.source, EPOCHS, source.record, source.set_id,
                  source.ledger, source.ledger_id)
    history = issue(so, source, app)
    record, control, _ = current_pair(so, source, app, history)
    new = archive(area / "corrected", source.source, FINAL, record, control, history.path, history.sha256)
    frozen = snapshot(area)
    proof = History(new.receipts, new.cutoff_sha256)
    cases = dict(historical_pair=review(old, proof), corrected_pair=review(old, proof, corrected_pair=new),
                 old_without_new_proof=review(old, None), new_without_verified_history=review(old, None, corrected_pair=new),
                 mixed_selection=review(old, proof, corrected_pair=replace(new, details=old.details)))
    assert sha(BASELINE) == "5455c9e147d04ae941bd0c08e178ca11e7d460a72fede7c6238d9400398481e6"
    expected = json.loads(BASELINE.read_bytes())
    assert all(expected[key] == value for key, value in cases.items())
    assert cases["corrected_pair"]["against_supplied_history"] == "matched-to-cutoff-only"
    assert all(not c["activation_allowed"] and not c["replay_allowed"] for c in cases.values())
    # Re-pin every archive byte before creating any destination. Later code
    # receives no source paths and cannot switch to a different package.
    raw = new.catalog.read_bytes()
    assert digest(raw) == control
    members, images = json.loads(raw)["members"], {}
    for name, folder in ((HEAD, new.orders), (LINES, new.details)):
        files = tuple((f.name, f.read_bytes()) for f in sorted(folder.iterdir()))
        assert {n: dict(size=len(data), sha256=digest(data)) for n, data in files} == members[name]["files"]
        images[name] = files
    assert sum(map(len, images.values())) == 11 and snapshot(area) == frozen
    return images, cases


def metadata(root, name, epoch, count):
    files = catalog(root, name, epoch, count)
    meta = json.loads(files[name + ".meta"].read_bytes())
    idx, = meta["indexes"]
    return idx["path"], files


def install(so, target, images):
    target.mkdir()
    for name, files in images.items():
        folder = target / PACKAGES / name / str(FINAL[name])
        folder.mkdir(parents=True)
        for leaf, content in files:
            create(folder / leaf, content)
            assert (folder / leaf).read_bytes() == content
    frozen = snapshot(target / PACKAGES)
    for name in images:
        result = separate(operation, so, target, name, "restore", FINAL[name])
        assert result == dict(epoch=INSTALLED[name], rows=COUNTS[name])
    # The first check of the restored active files starts before verify.
    ready = snapshot(target)
    indexes = {}
    for name, files in images.items():
        epoch = INSTALLED[name]
        assert separate(operation, so, target, name, "verify", epoch) == dict(epoch=epoch, rows=COUNTS[name])
        recovered, active = metadata(target, name, epoch, COUNTS[name])
        packaged, = [leaf for leaf, data in files if leaf.startswith(name + ".idx.")]
        for leaf, data in files:
            if leaf == name + ".meta":
                continue  # schema location and publication epoch are local
            installed = active[recovered if leaf == packaged else leaf]
            assert installed.parent == target and installed.read_bytes() == data
            assert not installed.samefile(target / PACKAGES / name / str(FINAL[name]) / leaf)
        indexes[name] = dict(package_index=packaged, installed_index=recovered,
                             same_bytes=True, schema_local=True, epoch=epoch)
    assert snapshot(target) == ready and snapshot(target / PACKAGES) == frozen
    return indexes


def insert(so, root, name):
    return Table(so, root, name).write((NEW_ROWS[name],))


def inspect(so, root, name, after):
    table = Table(so, root, name)
    batches = orders("south")
    if after:
        batches[name] += ((NEW_ROWS[name],),)
    rows = table.inspect(INSTALLED[name] + int(after), batches)
    # In addition to the full row/unique-index and baseline absent-key checks,
    # explicitly track the new key from absent to its exact final position.
    handle, hit, slot = C.c_void_p(), C.c_uint64(2), C.c_uint64()
    table.call("open_read_table", (*table.fields, C.POINTER(C.c_void_p)), *table.address, C.byref(handle))
    assert handle.value
    try:
        op = "find_u64_handle" if name == HEAD else "find_u64_pair_handle"
        types = (C.c_void_p,) + (C.c_uint64,) * (len(table.columns) * 2) + (C.POINTER(C.c_uint64),) * 2
        table.call(op, types, handle, *table.columns, *NEW_ROWS[name][:-1], C.byref(hit), C.byref(slot))
        assert hit.value == int(after)
        if after:
            assert slot.value == len(rows) - 1 and rows[slot.value] == NEW_ROWS[name]
    finally:
        table.call("close_read_table", (C.c_void_p,), handle)
    return rows


def first_write(so, root, name, image):
    installed = install(so, root, {name: image})[name]
    frozen = snapshot(root / PACKAGES)
    before = separate(inspect, so, root, name, False)
    reply = separate(insert, so, root, name)
    assert reply == dict(table=name, epoch=INSTALLED[name] + 1, rows=COUNTS[name] + 1)
    # An ordinary first read after insertion is allowed to checkpoint WAL.
    wanted = before + [NEW_ROWS[name]]
    assert separate(inspect, so, root, name, True) == wanted
    index, _ = metadata(root, name, reply["epoch"], reply["rows"])
    stable = snapshot(root)
    assert separate(inspect, so, root, name, True) == wanted
    assert snapshot(root) == stable and snapshot(root / PACKAGES) == frozen
    return dict(installed=installed, submitted=NEW_ROWS[name], receipt=reply,
                index_after_insert=index, first_key_was_absent=True, new_key_verified=True,
                original_rows_preserved=len(before), baseline_misses_per_read=len(ABSENT[name]),
                independent_reopens_after_insert=2)


def test(so, area):
    inputs = area / "inputs"
    inputs.mkdir()
    images, statuses = approved_images(so, inputs)
    intact = snapshot(inputs)
    pair = area / "pair"
    indexes = install(so, pair, images)
    frozen = snapshot(pair)
    business = assert_readback(so, pair, INSTALLED, "south")
    # Order IDs are integers in memory but JSON object keys on the wire.
    expected = json.loads(BASELINE.read_bytes())["corrected"]
    assert json.loads(json.dumps(business)) == {**expected, "epochs": INSTALLED}
    single = {name: first_write(so, area / ("solo-" + name), name, images[name]) for name in TABLES}
    assert snapshot(inputs) == intact and snapshot(pair) == frozen
    return dict(library_sha256=sha(so), preflight=statuses, verified_input_files=11,
                private_pair=dict(indexes=indexes, business=business, independent_reopens=2,
                                  sequential_native_restores=2, application_writes=0, unchanged=True),
                independent_single_table_trials=single, distinct_destination_roots=3,
                source_unchanged=True, atomic_cross_table_commit=False,
                activation_allowed=False, switches=0, replays=0)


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
    assert LIB == BASE and sha(so) in (BASE, CANDIDATE)
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-native-first-append-") as folder:
        print(json.dumps(test(so, Path(folder)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
