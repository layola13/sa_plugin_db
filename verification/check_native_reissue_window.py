"""Observe an ordinary gap between two independent single-table commits.

The coordinator withholds permission to START the second transaction while
a fresh reader and a closed-package check run. There is no unfinished write,
process interruption, fault injection, restore, replay or application switch.
"""
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import replace
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
from threading import Event

from check_closed_order_pair import PACKAGES, catalog, operation, same_copies
from check_closed_order_snapshot import package_digest
from check_native_order_cutoff import COUNTS, FINAL, original_entries, pinned, view
from check_native_pair_preflight import LIB, save
from check_native_reissue import REQUEST, inspect, publish, receipts, reopen
from check_order_backup_set import create, digest, encode
from check_order_line_receipts import EPOCHS, FORMATS, HEAD, LINES, TABLES, separate, sha
from check_order_set_contract import native_snapshot
from order_correction_evidence import Pair
from owned_project_state import snapshot
from verify_order_snapshot_set import Different, verify

BASELINE = Path(__file__).resolve().parent / "evidence/native-reissue.json"


def commit(so, base, app, request_sha, step, name):
    reply = separate(publish, so, base.source, name, REQUEST[name])
    record = encode(dict(sequence=step, request_sha256=request_sha, receipt=reply))
    create(app / name, record)
    return digest(record)


def wait_to_begin(ready, permission, so, base, app, request_sha, second):
    ready.set()
    if permission.result(timeout=90):
        return commit(so, base, app, request_sha, 2, second)
    return None


def observe(so, root):
    with pinned(so, root) as handles:
        state = view(handles)
        # Confirm both the superseded and replacement keys at the actual
        # native index endpoints, including both signed line amounts.
        for name, (db, handle) in handles.items():
            fn = "find_u64_handle" if name == HEAD else "find_u64_pair_handle"
            types = (C.c_void_p,) + (C.c_uint64,) * (2 * len(db.columns)) + (C.POINTER(C.c_uint64),) * 2
            for row in REQUEST[name]["cancel"] + REQUEST[name]["reissue"]:
                key = tuple(row[:-1])
                hit, slot = C.c_uint64(2), C.c_uint64()
                db.call(fn, types, handle, *db.columns, *key, C.byref(hit), C.byref(slot))
                assert hit.value == int(key in state[name][1])
                if hit.value:
                    raw = C.create_string_buffer(struct.calcsize(FORMATS[name]))
                    db.call("get_row_handle", (C.c_void_p, C.c_uint64, C.c_void_p, C.c_uint64),
                            handle, slot.value, raw, len(raw))
                    assert raw.raw == struct.pack(FORMATS[name], *row)
    return state


def describe(state):
    orders = {key: value for (key,), value in state[HEAD][1].items()}
    items = {key for key, _ in state[LINES][1]}
    heads = set(orders)
    return dict(epochs={n: state[n][0] for n in TABLES}, header_without_lines=sorted(heads - items),
                lines_without_header=sorted(items - heads), header_cents=sum(orders.values()),
                detail_cents=sum(state[LINES][1].values()), fresh_native_key_checks=6)


def packages(so, base, changed, epochs):
    # Only the changed table needs a new snapshot. Its unchanged partner's
    # complete package is already available; never recapture an old epoch.
    assert separate(native_snapshot, so, base.source, changed) == (epochs[changed], COUNTS[changed])
    for name in TABLES:
        epoch = epochs[name]
        assert separate(operation, so, base.source, name, "verify", epoch) == dict(epoch=epoch, rows=COUNTS[name])
        folder = base.source / PACKAGES / name / str(epoch)
        same_copies(catalog(base.source, name, epoch, COUNTS[name]), folder)
    return Pair(base.record, base.set_id, base.ledger, base.ledger_id,
                base.source / PACKAGES / HEAD / str(epochs[HEAD]),
                base.source / PACKAGES / LINES / str(epochs[LINES]))


def old_cutoff_check(selection):
    # Deliberately ask the unchanged, insert-only verifier only whether the
    # selection matches the specified OLD cutoff. It cannot bless a reissue.
    try:
        status, _, _ = verify(selection)
    except Different as err:
        assert str(err) == "not-one-anchored-set"
        return "stopped"
    return status


def eligible(base, app, request_sha, replies, observed):
    """Additional fixture oracle only, not a capability of the v1 verifier."""
    fields = describe(observed)
    if fields["header_without_lines"] or fields["lines_without_header"]:
        return "stopped:inconsistent-pair"
    if set(replies) != set(TABLES):
        return "unverified:missing-receipt"
    approved = separate(receipts, base, app, request_sha, replies)
    return "matched:closed-rehearsal-only" if approved == observed else "stopped:different-state"


def exercise(so, area, order, previous):
    area.mkdir()
    app = area / "owner-records"
    app.mkdir()
    base = save(so, area, "north")
    old = original_entries(base.ledger, base.ledger_id)
    earlier = Pair(base.record, base.set_id, base.ledger, base.ledger_id,
                   base.source / PACKAGES / HEAD / str(EPOCHS[HEAD]),
                   base.source / PACKAGES / LINES / str(EPOCHS[LINES]))
    assert old_cutoff_check(earlier) == "matched"
    request = encode(dict(base=base.ledger_id, sequence=order, operations=REQUEST))
    request_sha = digest(request)
    assert request_sha == previous["request_sha256"]
    create(app / "request", request)
    first, second = order
    with pinned(so, base.source) as held:
        prior = inspect(held, old, EPOCHS)
        replies = {first: commit(so, base, app, request_sha, 1, first)}
        assert replies[first] == previous["application_receipt_sha256"][first]
        ready, permission = Event(), Future()
        with ThreadPoolExecutor(max_workers=1) as worker:
            next_reply = worker.submit(wait_to_begin, ready, permission, so, base, app, request_sha, second)
            try:
                assert ready.wait(timeout=20) and not next_reply.done() and not (app / second).exists()
                halfway = {**EPOCHS, first: FINAL[first]}
                before_capture = separate(observe, so, base.source)
                middle = packages(so, base, first, halfway)
                stable = snapshot(area)
                observed = separate(observe, so, base.source)
                assert observed == before_capture == separate(observe, so, base.source)
                assert observed[second] == old[second]
                changed = old[first][1].copy()
                for row in REQUEST[first]["cancel"]:
                    assert changed.pop(tuple(row[:-1])) == row[-1]
                for row in REQUEST[first]["reissue"]:
                    assert tuple(row[:-1]) not in changed
                    changed[tuple(row[:-1])] = row[-1]
                assert observed[first] == (FINAL[first], changed)
                status = describe(observed)
                assert status["epochs"] == halfway
                stranded = (306, 301) if first == HEAD else (301, 306)
                assert status["header_without_lines"] == [stranded[0]]
                assert status["lines_without_header"] == [stranded[1]]
                assert status["header_cents"] == status["detail_cents"] == 1785
                assert old_cutoff_check(middle) == "stopped" and old_cutoff_check(earlier) == "matched"
                assert old_cutoff_check(replace(middle, receipts=None)) == "unverified"
                stop = eligible(base, app, request_sha, replies, observed)
                assert stop == "stopped:inconsistent-pair"
                assert inspect(held, old, EPOCHS) == prior and snapshot(area) == stable
                saved = (package_digest(middle.orders), package_digest(middle.details))
                assert not next_reply.done() and not (app / second).exists()
            except BaseException:
                permission.set_result(False)
                raise
            permission.set_result(True)
            replies[second] = next_reply.result(timeout=60)
        assert replies == previous["application_receipt_sha256"]
        final = packages(so, base, second, FINAL)
        assert saved == (package_digest(middle.orders), package_digest(middle.details))
        assert inspect(held, old, EPOCHS) == prior
    frozen = snapshot(area)
    assert old_cutoff_check(earlier) == "matched"
    assert old_cutoff_check(middle) == old_cutoff_check(final) == "stopped"
    observed_final = separate(observe, so, base.source)
    missing = eligible(base, app, request_sha, {first: replies[first]}, observed_final)
    assert missing == "unverified:missing-receipt"
    decision = eligible(base, app, request_sha, replies, observed_final)
    assert decision == "matched:closed-rehearsal-only"
    verified = reopen(so, base.source, observed_final, FINAL)
    assert json.loads(encode(verified)) == previous["current"] and snapshot(area) == frozen
    return dict(sequence=order, held_before_and_after="complete-original", between=intermediate_report(status, stop),
                final=dict(visible=describe(observed_final), missing_second_receipt=missing,
                           full_receipts=decision, old_catalog_verifier="stopped",
                           independent_reopens=2, exact_rows_and_indexes_match_prior=True),
                prior_captured_pair_retained=True, restores=0, switches=0, replays=0)


def intermediate_report(status, stop):
    return dict(visible=status, first_receipt_only=True, second_transaction_started=False,
                native_individual_verifies=2, stable_before_and_after_capture=True,
                old_catalog_verifier="stopped",
                without_owner_cutoff="unverified", paired_decision=stop,
                private_restore_eligible=False, activation_allowed=False)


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
    assert sha(BASELINE) == "7f50723d0248cd3cf4a7998d92e98fec1843ccf82759c878c0f40daef289f560"
    previous = json.loads(BASELINE.read_bytes())["cases"]
    os.environ["TMPDIR"] = str(work)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-window-") as folder:
        cases = [exercise(so, Path(folder) / str(i), order, previous[i])
                 for i, order in enumerate((TABLES, TABLES[::-1]))]
    print(json.dumps(dict(native_sha256=sha(so), cases=cases, activation_allowed=False,
                          cooperative_start_gate=True, product_cross_table_atomicity=False,
                          old_verifier_supports_reissue=False), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
