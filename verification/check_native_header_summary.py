"""Trusted owner of an already checkpointed, fixed-schema header table.

The report consumes values, never a root. The capture step borrows one
existing reader, not a write handle. Only internally generated ordinary books.
"""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
from struct import unpack
import sys
import tempfile

from check_closed_order_pair import catalog, operation
from check_cross_process_order_snapshots import Snapshot
from check_mixed_order_recovery import configure
from check_native_pair_preflight import BOOKS, LIB, orders
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import EPOCHS, HEAD, separate, sha, span, transact
from owned_project_state import snapshot


def prepare(so, area, book):
    base = area / book
    base.mkdir()
    requests = orders(book)
    receipts = separate(transact, so, base, HEAD, requests)
    # The owner kept the actual submitted rows and two acknowledgments
    # independently. An epoch alone is neither a ledger nor a cutoff proof.
    record = encode([dict(receipt=ack, submitted=batch)
                     for ack, batch in zip(receipts, requests[HEAD], strict=True)])
    path = area / (book + ".receipts")
    create(path, record)
    assert sha(path) == digest(record)
    # This is maintenance, NOT part of the read-only report. Verify the fixed
    # schema, native index and checkpointed files before lending any handle.
    assert separate(operation, so, base, HEAD, "verify", EPOCHS[HEAD]) == dict(epoch=3, rows=4)
    files = catalog(base, HEAD, 3, 4)
    manifest = json.loads(files[HEAD + ".meta"].read_bytes())
    fields = dict(epoch=manifest["epoch"], rows=manifest["row_count"],
                  segments=len(manifest["segments"]), locked=manifest["locked"])
    return fields, digest(record)


def capture(handle, info, get):
    """Only an already authorized, live, typed reader and two existing calls."""
    state = Snapshot()
    if info(handle, C.byref(state)) != 0 or (state.columns, state.width, state.rows) != (2, 16, 4):
        return None
    values = {}
    for position in range(state.rows):
        data = C.create_string_buffer(16)
        if get(handle, position, data, len(data)) != 0:
            return None
        key, cents = unpack("<Qq", data.raw)
        if key in values:
            return None
        values[key] = cents
    return state.epoch, values


def borrow(so, base):
    # Lifecycle belongs to the trusted owner. Opening on a dirty table might
    # checkpoint its WAL, so this fixture explicitly prepares clean tables.
    lib = C.CDLL(str(so))
    h, u = C.c_void_p, C.c_uint64
    enter = configure(lib, "open_read_table", C.c_char_p, u, C.c_char_p, u, C.POINTER(h))
    close = configure(lib, "close_read_table", h)
    info = configure(lib, "snapshot_info_handle", h, C.POINTER(Snapshot))
    get = configure(lib, "get_row_handle", h, u, h, u)
    handle = h()
    assert enter(*span(os.fsencode(base)), *span(HEAD.encode()), C.byref(handle)) == 0 and handle.value
    try:
        first = capture(handle, info, get)
        assert first is not None and capture(handle, info, get) == first
        return first
    finally:
        assert close(handle) == 0


def report(view, owner_ledger):
    unknown = dict(status="unverified", amounts=None, net_delta_cents=None)
    if view is None or owner_ledger is None:
        return unknown
    epoch, actual = view
    records = json.loads(owner_ledger)
    required = {}
    for generation, group in enumerate(records, 2):
        for key, cents in group["submitted"]:
            assert key not in required
            required[key] = cents
        assert group["receipt"] == dict(table=HEAD, epoch=generation, rows=len(required))
    if not records or epoch != records[-1]["receipt"]["epoch"] or actual.keys() != required.keys():
        return unknown
    amounts = [dict(order=key, accepted_cents=required[key], observed_cents=actual[key],
                    delta_cents=required[key] - actual[key]) for key in sorted(required)]
    return dict(status="matched" if actual == required else "stopped", header_epoch=epoch,
                amounts=amounts, net_delta_cents=sum(row["delta_cents"] for row in amounts))


def exercise(so, area):
    ready = {b: prepare(so, area, b) for b in BOOKS}
    assert ready["north"][0] == ready["south"][0] and ready["north"][1] != ready["south"][1]
    stable = snapshot(area)
    ledgers, views = {}, {}
    for book in BOOKS:
        ledgers[book] = (area / (book + ".receipts")).read_bytes()
        assert digest(ledgers[book]) == ready[book][1]
        views[book] = separate(borrow, so, area / book)
        assert views[book] == separate(borrow, so, area / book)
        assert sum(views[book][1].values()) == 1785
        assert snapshot(area) == stable
    comparisons = {}
    for book, other in (BOOKS, BOOKS[::-1]):
        same = report(views[book], ledgers[book])
        unlike = report(views[book], ledgers[other])
        unknown = report(None, ledgers[book])
        assert unknown == report(views[book], None)
        assert unknown == dict(status="unverified", amounts=None, net_delta_cents=None)
        assert same["status"] == "matched" and unlike["status"] == "stopped"
        assert same["net_delta_cents"] == unlike["net_delta_cents"] == 0
        delta = -100 if book == "north" else 100
        assert [row["delta_cents"] for row in unlike["amounts"]] == [delta, 0, 0, -delta]
        comparisons[book] = dict(accepted_sha256=ready[book][1], same_cutoff=same,
                                 compared_against=other, other_book_control=unlike,
                                 no_values_or_no_ledger=unknown)
    assert snapshot(area) == stable
    return dict(scope="synthetic header only; accepted minus held view", comparisons=comparisons,
                shared_checkpoint_fields=ready["north"][0], library_sha256=sha(so),
                processes_per_table=2, captures_per_borrowed_reader=2, held_phase_files_unchanged=True,
                formal_cli_exercised=False, detail_rows_checked=False, latest_or_replay_allowed=False)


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
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-native-header-") as folder:
        print(json.dumps(exercise(so, Path(folder)), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
