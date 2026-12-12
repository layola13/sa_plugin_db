"""Native test: closed historical and corrected snapshot pairs, no restore.

Only approved, ordinary 301/304 amount changes; no key changes or deletes.
The verifier receives frozen archive copies and owner sidecars only.
"""
import argparse
from dataclasses import replace
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

from check_closed_order_pair import PACKAGES, catalog, same_copies
from check_native_order_cutoff import (COUNTS, EDITS, FINAL, correct, pinned, view)
from check_native_pair_preflight import LIB, orders, save
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import EPOCHS, HEAD, LINES, TABLES, reconcile, separate, sha
from check_order_set_contract import native_snapshot
from order_correction_evidence import History, Pair, review
from owned_project_state import snapshot

# Public business request, not inferred by looking at the resulting files.
REQUESTS = {
    HEAD: [dict(key=[301], before=1200, after=1100), dict(key=[304], before=705, after=805)],
    LINES: [dict(key=[301, 1], before=1500, after=1400), dict(key=[304, 1], before=400, after=500)],
}


def issue(so, initial, application):
    log = []
    for seq, name in enumerate(TABLES, 1):
        rows = REQUESTS[name]
        assert tuple((*r["key"], r["after"]) for r in rows) == EDITS[name]
        create(application / (name + ".request"), encode(rows))
        receipt = separate(correct, so, initial.source, name)
        create(application / (name + ".reply"), encode(receipt))
        log.append(dict(sequence=seq, receipt=receipt, changes=rows))
    history = encode(dict(version="owned-order-amounts/1", book=initial.name,
                          base_cutoff_sha256=initial.ledger_id, updates=log))
    path = application / "accepted"
    create(path, history)
    return History(path, digest(history))


def current_pair(so, initial, application, history):
    previous = json.loads(initial.record.read_bytes())
    parts = {}
    for table in TABLES:
        epoch, count = separate(native_snapshot, so, initial.source, table)
        assert epoch == FINAL[table] and count == COUNTS[table]
        folder = initial.source / PACKAGES / table / str(epoch)
        same_copies(catalog(initial.source, table, epoch, count), folder)
        meta = json.loads((folder / (table + ".meta")).read_bytes())
        segment, = meta["segments"]
        assert segment["rows"] == count
        files = {p.name: dict(size=p.stat().st_size, sha256=sha(p)) for p in folder.iterdir()}
        index, = meta["indexes"]
        assert files[index["path"]] == previous["members"][table]["files"][index["path"]]
        parts[table] = dict(table=table, epoch=epoch, rows=count, segment=segment["id"], files=files)
    record = encode(dict(version="owned-native-corrected-set/1", book=initial.name,
                         base_set_sha256=initial.set_id, cutoff_sha256=history.sha256, members=parts))
    path = application / "corrected.set"
    create(path, record)
    return path, digest(record), parts


def archive(area, source, epochs, catalog_path, catalog_id, log_path, log_id):
    area.mkdir()
    folders = {name: area / name / str(epochs[name]) for name in TABLES}
    for name, folder in folders.items():
        shutil.copytree(source / PACKAGES / name / folder.name, folder)
    record = shutil.copyfile(catalog_path, area / "set")
    log = shutil.copyfile(log_path, area / "receipts")
    return Pair(record, catalog_id, log, log_id, folders[HEAD], folders[LINES])


def assert_readback(so, root, epochs, book):
    result = separate(reconcile, so, root, epochs, orders(book))
    assert result == separate(reconcile, so, root, epochs, orders(book))
    assert result["index_hits"] == 11 and result["index_misses"] == 10
    assert result["head_or_line_mismatches"] == result["orphan_items"] == 0
    return result


def test(so, area):
    owner, app = area / "owner", area / "app"
    owner.mkdir()
    app.mkdir()
    source = save(so, owner, "north")
    before = assert_readback(so, source.source, EPOCHS, "north")
    old = archive(area / "old", source.source, EPOCHS, source.record, source.set_id,
                  source.ledger, source.ledger_id)
    archived = snapshot(area / "old")
    with pinned(so, source.source) as original:
        retained = view(original)
        history = issue(so, source, app)
        assert view(original) == retained
        current = assert_readback(so, source.source, FINAL, "south")
        path, set_id, members = current_pair(so, source, app, history)
        fresh = archive(area / "fresh", source.source, FINAL, path, set_id, history.path, history.sha256)
        assert view(original) == retained
    assert snapshot(area / "old") == archived
    assert old.set_sha256 != fresh.set_sha256
    frozen = snapshot(area)
    assert current == assert_readback(so, source.source, FINAL, "south")
    proof = History(fresh.receipts, fresh.cutoff_sha256)
    historical = review(old, proof)
    latest = review(old, proof, corrected_pair=fresh)
    assert historical["selected_status"] == latest["selected_status"] == "matched"
    assert historical["selected_files"] == 19 and latest["selected_files"] == 11
    assert historical["against_supplied_history"] == "stopped"
    assert historical["changes"] == [dict(order=301, delta_cents=-100), dict(order=304, delta_cents=100)]
    assert historical["delta_cents"] == latest["delta_cents"] == 0
    assert latest["against_supplied_history"] == "matched-to-cutoff-only" and latest["changes"] == []
    # Withhold the later evidence, or provide only the complete old history.
    # Neither is evidence about the correction cutoff.
    missing = review(old, None, corrected_pair=fresh)
    assert missing == review(old, History(old.receipts, old.cutoff_sha256), corrected_pair=fresh)
    assert missing == review(old, History(fresh.receipts, None), corrected_pair=fresh)
    assert missing == review(old, History(None, fresh.cutoff_sha256), corrected_pair=fresh)
    assert missing == review(old, History(old.receipts, fresh.cutoff_sha256), corrected_pair=fresh)
    assert missing["original_status"] == "matched" and missing["selected_status"] == "unverified"
    partial = review(old, None)
    assert partial["selected_status"] == "matched"
    for item in (missing, partial):
        assert item["against_supplied_history"] == "unverified"
        assert item["delta_cents"] is None and item["changes"] is None
    # A legitimate older detail package is not part of the corrected pair.
    mixed = review(old, proof, corrected_pair=replace(fresh, details=old.details))
    assert mixed["selected_status"] == "stopped" and mixed["changes"] is None
    assert mixed["against_supplied_history"] == "unverified"
    assert review(fresh, proof)["original_status"] == "unverified"
    for item in (historical, latest, missing, partial, mixed):
        assert not item["activation_allowed"] and not item["replay_allowed"]
    assert snapshot(area) == frozen
    return dict(native_library_sha256=sha(so), initial=before, corrected=current,
                reopens_at_each_native_check=2, corrected_checked_before_and_after_capture=True,
                correction_history_sha256=history.sha256, historical_pair=historical, corrected_pair=latest,
                old_without_new_proof=partial, new_without_verified_history=missing,
                mixed_selection=mixed, insert_only_base_required=True,
                segment_ids={k: v["segment"] for k, v in members.items()},
                unchanged_index_bytes=True, earlier_view_held=True, unchanged_during_review=True,
                updates_only=True, restores=0, switches=0, atomic_cross_table_commit=False)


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
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-corrected-sets-") as folder:
        print(json.dumps(test(so, Path(folder)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
