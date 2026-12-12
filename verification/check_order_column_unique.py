"""Two ordinary column imports offer one order already held by the book or its peer.

Run: python3 -B verification/check_order_column_unique.py LIBDB WORK
Use the reviewed Linux ReleaseSafe library (INDEXES) and a scratch parent.
Compare the JSON to evidence/order-column-unique.json. A business refusal is
not a promise that every unselected file was physically removed.
"""
import argparse
from contextlib import ExitStack, contextmanager
import ctypes as C
import json
import os
from pathlib import Path
import platform
import tempfile

from check_column_order_receipts import (SEED, Column, Info, Native, Ptr, U, inspect,
                                         rows, setup, sha, stage_files, stage_hashes)
from check_mixed_order_recovery import MANIFEST, configure
from check_order_column_handoff import submitter, two_reopens
from check_order_line_receipts import HEAD, Table
from order_native_builds import INDEXES
from owned_project_state import snapshot


COUNT = 8193  # Both ordinary batches exceed the SDK's inline threshold.


@contextmanager
def pending(lib, root, batch):
    table, tx = Table(lib, root, HEAD), Ptr()
    table.call("coltx_begin", (*table.fields, C.POINTER(Ptr)), *table.address, C.byref(tx))
    assert tx.value
    submitted = False
    try:
        ids, amounts = zip(*batch)
        data = [(U * COUNT)(*ids), (C.c_int64 * COUNT)(*amounts)]
        columns = (Column * 2)(*(Column(C.cast(a, Ptr), C.sizeof(a)) for a in data))
        table.call("coltx_add_columns", (Ptr, U, C.POINTER(Column), U), tx, COUNT, columns, 2)

        def offer(prior):
            nonlocal submitted
            assert not submitted
            slot = Info(*prior)
            commit = configure(table.lib, "coltx_commit", Ptr, C.POINTER(Info))
            submitted = True
            return commit(tx, C.byref(slot)), (slot.rows, slot.segments, slot.epoch, slot.locked)

        yield offer
    finally:
        if not submitted:
            table.call("coltx_rollback", (Ptr,), tx)


def unselected(root, objects, epoch):
    manifest = json.loads((root / MANIFEST).read_bytes())
    meta_path = root / manifest["meta_path"]
    assert meta_path.parent == root and sha(meta_path) == manifest["meta_sha256"]
    meta = json.loads(meta_path.read_bytes())
    assert manifest["epoch"] == meta["epoch"] == epoch
    paths = [f["path"] for segment in meta["segments"] for f in segment["files"]]
    paths += [i["path"] for i in meta["indexes"]]
    state = snapshot(root)
    assert all((state[p][:2], state[p][-1]) not in objects.items() for p in paths)
    return sum(entry[:2] in objects and entry[-1] == objects[entry[:2]]
               for entry in state.values())


def exercise(lib, root, peer_first):
    setup(lib, root, 32768)
    db = Native(lib, root)
    first, other = rows("A", COUNT), rows("B", COUNT)
    repeated = first[0] if peer_first else SEED[0]
    second = other[:-1] + (repeated,)
    expected = SEED + first
    absent = tuple(key for key, _ in other[:-1]) + (999,)
    initial_misses = (first[0][0], first[-1][0], other[0][0], 999)
    with db.reader() as held, submitter(lib, root, "coltx", COUNT) as peer:
        initial = inspect(db, held, SEED, 2, initial_misses)
        theirs = stage_files(root)
        assert len(theirs) == 2 and set(theirs.values()) == stage_hashes(first)
        with pending(lib, root, second) as offer, ExitStack() as observer:
            all_files = stage_files(root)
            ours = {k: v for k, v in all_files.items() if k not in theirs}
            assert len(ours) == 2 and set(ours.values()) == stage_hashes(second)
            assert all_files == theirs | ours
            # Hold only our own staged files across the next publication.
            # An unlinked inode could otherwise be reused by a new index.
            held_files = []
            for path, entry in snapshot(root).items():
                if entry[:2] in ours:
                    held_files.append(observer.enter_context((root / path).open("rb")))
            assert len(held_files) == 2

            def accept_peer():
                peer.send((0, 0, 0, 0))
                status, receipt = peer.recv()
                peer.close()
                assert (status, receipt) == (0, (len(expected), 2, 3, 0))
                return receipt

            prior = (len(SEED), 1, 2, 0)
            if peer_first:
                prior = accept_peer()
                assert stage_files(root) == ours
            before = snapshot(root)
            status, slot = offer(prior)
            assert (status, slot) == (9, (0, 0, 0, 0)), (status, slot)
            after = snapshot(root)
            # Neither the peer's staged bytes nor previously published files
            # can change. The containing directory may have new entries.
            for path, entry in before.items():
                if entry[-1] is not None and entry[:2] not in ours:
                    assert after[path] == entry, path
            assert stage_files(root) == ({} if peer_first else theirs)
            remaining = unselected(root, ours, prior[2])
            with db.reader() as visible:
                if peer_first:
                    prior_view = inspect(db, visible, expected, 3, absent)
                else:
                    assert inspect(db, visible, SEED, 2, initial_misses) == initial
                    assert stage_files(root) == theirs
            receipt = prior if peer_first else accept_peer()
            linked = sum(os.fstat(f.fileno()).st_nlink != 0 for f in held_files)
            assert linked == unselected(root, ours, 3)
        assert inspect(db, held, SEED, 2, initial_misses) == initial
        assert not stage_files(root)
        with db.reader() as now:
            end = inspect(db, now, expected, 3, absent)
            if peer_first:
                assert prior_view == end
    two_reopens(lib, root, expected, 3, absent, end)
    assert len(end.pop("misses")) == COUNT
    assert unselected(root, ours, 3) == linked
    return dict(shared_order=repeated[0], accepted=receipt, refusal_status=status, refusal_slot=slot,
                rejected_batch_nonshared_keys_absent=COUNT - 1, view=end, independent_reopens=2,
                unselected_objects_from_refused_batch=dict(after_refusal=remaining,
                                                            after_reopens=linked))


def main():
    if not __debug__ or platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("requires ordinary Linux x86-64 and assertions")
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ or "SA_PLUGIN_DEV" in os.environ:
        raise SystemExit("ordinary durability and no development loader")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    lib = args.library.resolve(strict=True)
    assert sha(lib) == INDEXES
    cases = {}
    for peer_first in (False, True):
        with tempfile.TemporaryDirectory(dir=args.work, prefix="book-unique-") as area:
            cases["peer-then-refusal" if peer_first else "refusal-then-peer"] = exercise(
                lib, Path(area), peer_first)
    assert cases["peer-then-refusal"]["view"] == cases["refusal-then-peer"]["view"]
    print(json.dumps(dict(cases=cases, library=INDEXES, power_failure_tested=False,
                          receipt_fields=["rows", "segments", "epoch", "locked"],
                          scope="Linux native SDK, unique order ID; no physical cleanup guarantee"),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
