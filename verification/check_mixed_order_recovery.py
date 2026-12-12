"""Private Linux receipts for corrections to existing and newly staged orders.

Existing indexed orders use full publication; a qualifying edit of pending
rows can still use the WAL. Validate both actual ABI paths; model only ordinary
transaction prefixes, never a media or power failure.
"""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import struct
import subprocess
import sys
import tempfile

from check_cross_process_order_snapshots import Info, Native, Snapshot
from check_writer_recovery import COUNT, TABLE, digest, orders, run

HERE = Path(__file__).resolve()
TOTAL = 5 * COUNT
UPDATED = COUNT - 4
AFTER_INSERTS = 29 + COUNT * 38
AFTER_UPDATES = AFTER_INSERTS + UPDATED * 38
AFTER_CANCEL = AFTER_UPDATES + 4 * 22
TX_BYTES = AFTER_CANCEL + 4 * 38 + 29
WAL = TABLE + ".wal"
MANIFEST = TABLE + ".manifest"


def corrections(batch):
    # Last writer must win on one shared key, but not lose unrelated edits.
    updates = [(batch * 1000 + i, -batch * 10000 - i) for i in range(1, UPDATED + 1)]
    if batch < 5:
        updates.insert(0, (5001, 95500 + batch))
    cancelled = [batch * 1000 + i for i in range(UPDATED + 1, COUNT + 1)]
    return updates, cancelled, [(k + 100, k * 3) for k in cancelled]


def reference(batches):
    state = dict(pair for b in range(1, 6) for pair in orders(b))
    for b in batches:
        if b > 5:
            state.update(orders(b))
        changes, removed, added = corrections(b)
        for key, amount in changes:
            assert key in state
            state[key] = amount
        for key in removed:
            del state[key]
        for key, amount in added:
            assert key not in state
            state[key] = amount
    assert len(state) == TOTAL + COUNT * sum(b > 5 for b in batches)
    return list(state.items())


def configure(lib, name, *types):
    fn = getattr(lib, "sa_db_" + name)
    fn.argtypes, fn.restype = types, C.c_uint32
    return fn


def init(so, root):
    lib = C.CDLL(str(so))
    u, field = C.c_uint64, (C.c_char_p, C.c_uint64)
    start = configure(lib, "init_schema", *field, *field, *field, C.POINTER(Info))
    index = configure(lib, "create_u64_index", *field, *field, u, C.c_uint32, C.POINTER(Info))
    schema = b"#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
    table, directory = TABLE.encode(), os.fsencode(root)
    name = table + b".sadb-schema"
    info = Info()
    assert start(directory, len(directory), name, len(name), schema, len(schema), C.byref(info)) == 0
    assert index(directory, len(directory), table, len(table), 0, 1, C.byref(info)) == 0
    assert (info.epoch, info.rows) == (1, 0)


def edit(so, root, batch, role, *, pending_changes=None):
    db, lib = Native(so, root), C.CDLL(str(so))
    h, u = C.c_void_p, C.c_uint64
    update = configure(lib, "tx_update_row_u64_key", h, u, u, C.c_char_p, u, C.POINTER(Info))
    delete = configure(lib, "tx_delete_u64_key", h, u, u, C.POINTER(Info))
    tx, result = h(), Info()
    if role == "following":
        print("entering", flush=True)
    assert db.begin(*db.addr, C.byref(tx)) == 0 and tx.value
    if batch > 5 and pending_changes is None:
        for k, v in orders(batch):
            assert db.put(tx, struct.pack("<Qq", k, v), 16, C.byref(result)) == 0
    changes, removed, added = corrections(batch) if pending_changes is None else pending_changes
    for k, v in changes:
        assert update(tx, 0, k, struct.pack("<Qq", k, v), 16, C.byref(result)) == 0
    before = result.rows
    for i, k in enumerate(removed, 1):
        assert delete(tx, 0, k, C.byref(result)) == 0 and result.rows == before - i
    for k, v in added:
        assert db.put(tx, struct.pack("<Qq", k, v), 16, C.byref(result)) == 0
    assert result.rows == before
    if role == "leading":
        print("staged", flush=True)
        assert input() == "publish"
    if role == "rollback":
        assert configure(lib, "tx_rollback", h)(tx) == 0
        return {"rollback": batch}
    result = Info()
    assert db.commit(tx, C.byref(result)) == 0
    return {"batch": batch, "epoch": result.epoch, "rows": result.rows}


def scan(db, h):
    state = Snapshot()
    assert db.meta(h, C.byref(state)) == 0 and (state.columns, state.width) == (2, 16)
    assert TOTAL <= state.rows <= TOTAL + 4 * COUNT
    pairs, keys = [], set()
    for i in range(state.rows):
        buf = C.create_string_buffer(16)
        assert db.get(h, i, buf, 16) == 0
        k, v = struct.unpack("<Qq", buf.raw)
        assert k not in keys
        hit, pos = C.c_uint64(), C.c_uint64()
        assert db.find(h, 0, k, C.byref(hit), C.byref(pos)) == 0
        assert (hit.value, pos.value) == (1, i)
        pairs.append((k, v))
        keys.add(k)
    # Check index misses too: old cancelled IDs and IDs which were never committed.
    universe = {k for b in range(1, 10) for k, _ in orders(b)}
    universe.update(k for b in (1, 2, 3, 4, 6, 7, 8, 9) for k, _ in corrections(b)[2])
    assert keys <= universe
    for absent in universe - keys:
        hit, pos = C.c_uint64(1), C.c_uint64()
        assert db.find(h, 0, absent, C.byref(hit), C.byref(pos)) == 0 and not hit.value
    return {"epoch": state.epoch, "rows": state.rows, "shared_cents": dict(pairs)[5001], "sha256": digest(pairs)}


def expected(batches):
    state = reference(batches)
    return {"epoch": 6 + len(batches), "rows": len(state), "shared_cents": dict(state)[5001], "sha256": digest(state)}


def command(lib, root, role, batch=0):
    return [sys.executable, str(HERE), str(lib), str(root), "--role", role, "--batch", str(batch)]


def child(lib, root, role, batch=0):
    return json.loads(subprocess.check_output(command(lib, root, role, batch), timeout=40))


def signal(p, expected):
    assert select.select([p.stdout], [], [], 25)[0] and p.stdout.readline() == expected + "\n"


def send(p, instruction):
    p.stdin.write(instruction + "\n")
    p.stdin.flush()


def publish_pair(ids, worker, handoff):
    ps = []
    try:
        roles = ("following", "leading") if handoff else ("writer", "writer")
        for b, role in zip(ids, roles):
            ps.append(subprocess.Popen(worker(role, b), stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, text=True))
        for p in ps:
            signal(p, "ready")
        if handoff:
            # Keep the second worker's transaction open while the old reader
            # rechecks the entire snapshot. No sleep or assumed lock timing.
            send(ps[1], "go")
            signal(ps[1], "staged")
            handoff()
            send(ps[0], "go")
            signal(ps[0], "entering")
            send(ps[1], "publish")
        else:
            for p in ps:
                send(p, "go")
        receipts = []
        for p in ps:
            answer, _ = p.communicate(timeout=40)
            assert p.returncode == 0
            receipts.append(json.loads(answer))
        receipts.sort(key=lambda r: r["epoch"])
        assert {r["batch"] for r in receipts} == set(ids)
        if handoff:
            assert [r["batch"] for r in receipts] == list(reversed(ids))
        return receipts
    finally:
        for p in ps:
            if p.poll() is None and not p.stdin.closed:
                p.stdin.close()
        for p in ps:
            if p.poll() is None:
                p.wait(timeout=40)


def writers(lib, root, pending, handoff):
    ids = (6, 7) if pending else (1, 2)
    receipts = publish_pair(ids, lambda role, b: command(lib, root, role, b), handoff)
    assert [(r["epoch"], r["rows"]) for r in receipts] == [(7, TOTAL + COUNT * pending), (8, TOTAL + 2 * COUNT * pending)]
    return receipts


def check(lib, root, batches):
    want = expected(batches)
    for _ in range(2):
        got = child(lib, root, "scan")
        assert got == want, (batches, got, want)
    return want


def narrow_read(project):
    # A managed scan needs the declared projection and WAL, not the index
    # bytes or process notification signal. Never add writable grants.
    manifest = json.loads((project / MANIFEST).read_bytes())
    meta = json.loads((project / manifest["meta_path"]).read_bytes())
    assert len(meta["indexes"]) == 1 and meta["segments"]
    omit = (TABLE + ".epoch", meta["indexes"][0]["path"])
    return omit, meta["segments"][0]["files"][1]["path"]


def before_recovery(pair, project, n):
    from check_managed_writer_recovery import request
    from owned_project_state import snapshot
    host, home, _ = pair
    before = snapshot(project)
    omit, _ = narrow_read(project)
    result = request(host, home, project, 8001, omit_reads=omit)
    assert snapshot(project) == before
    if 0 < n < TX_BYTES:
        assert result.returncode == 1 and not result.stdout and "current managed read unavailable" in result.stderr
        return "unavailable"
    assert result.returncode == 0 and not result.stderr
    view = json.loads(result.stdout)
    assert (view["view"], view["wal_tip"], view["epoch"]) == ("current-locked", "read", 9 if n else 8)
    assert view["rows"] == ([[8001, -80001]] if n else [])
    return "corrected" if n else "absent"


def models(lib, source, area, batches, prefix, pair):
    template = area / "next-normal"
    shutil.copytree(source, template)
    assert child(lib, template, "commit", 8) == {"batch": 8, "epoch": 9, "rows": TOTAL + 3 * COUNT}
    image = (template / WAL).read_bytes()
    assert image.startswith(prefix) and len(image) == len(prefix) + TX_BYTES
    candidate = image[len(prefix):]
    cases = []
    # Stop before or inside a correction, after two/all cancellations, between
    # replacements, and immediately before or at the complete commit boundary.
    cuts = [0, AFTER_INSERTS, AFTER_UPDATES - 1, AFTER_UPDATES, AFTER_UPDATES + 44, AFTER_CANCEL,
            AFTER_CANCEL + 76, TX_BYTES - 29, TX_BYTES - 1, TX_BYTES]
    for n in cuts:
        project = area / f"correction-{n}"
        shutil.copytree(source, project)
        with (project / WAL).open("ab") as f:
            f.write(candidate[:n])
            f.flush()
            os.fsync(f.fileno())
        observed = before_recovery(pair, project, n) if pair else None
        order = batches + ([8] if n == TX_BYTES else []) + [9]
        receipt = child(lib, project, "commit", 9)
        assert receipt == {"batch": 9, "rows": TOTAL + len(order) * COUNT, "epoch": 6 + len(order)}, (n, receipt)
        cases.append({"candidate_bytes": n, "in_doubt_edit_included": n == TX_BYTES,
                      "current_before_native": observed, **check(lib, project, order)})
    return cases


def managed_gate(pair, project, order, *, before_fold):
    from check_managed_writer_recovery import request
    from owned_project_state import snapshot
    host, home, previous = pair
    before = snapshot(project)
    omit, column = narrow_read(project)
    checks = {}
    if before_fold:
        # Neither a missing grant nor a committed edit stream authorizes a
        # silent miss, a checkpoint, or an extension by the plain writer.
        for name in (WAL, column):
            for key in (6001, 6105, 17001):
                denied = request(host, home, project, key, omit_reads=(*omit, name))
                assert denied.returncode == 1 and not denied.stdout and "access denied" in denied.stderr.lower(), denied
                assert snapshot(project) == before
        write = request(host, home, project, 17001, -19)
        assert write.returncode == 1 and not write.stdout and "unsupported managed INSERT" in write.stderr
        assert snapshot(project) == before
        checks.update(missing_grant_denials=6, write_unpublished=True)
    expected_rows = dict(reference(order))
    selected = [5001, 17001]
    for b in order:
        selected.extend([b * 1000 + 1, b * 1000 + 105, b * 1000 + 205])
    answers = {}
    for key in selected:
        if before_fold and previous:
            prior = request(host, previous, project, key, omit_reads=omit)
            assert prior.returncode == 1 and not prior.stdout and "current managed read unavailable" in prior.stderr
            assert snapshot(project) == before
        result = request(host, home, project, key, omit_reads=omit)
        assert result.returncode == 0 and not result.stderr, (key, result)
        view = json.loads(result.stdout)
        assert (view["view"], view["wal_tip"], view["epoch"]) == ("current-locked", "read", 8)
        assert view["rows"] == ([[key, expected_rows[key]]] if key in expected_rows else [])
        answers[str(key)] = view["rows"]
        assert snapshot(project) == before
    if before_fold and previous:
        checks["previous_unavailable"] = len(selected)
    return {"answers": answers, "no_index_or_signal_grant": True, "epoch": 8, "unchanged": True, **checks}


def lane(lib, area, pending, pair, second_first):
    root = area / ("pending" if pending else "existing")
    root.mkdir()
    init(lib, root)
    for batch in range(1, 6):
        assert run(lib, root, "commit", batch) == {"batch": batch, "epoch": batch + 1, "rows": batch * COUNT}
    assert child(lib, root, "scan") == expected([])
    cancel = 9 if pending else 4
    assert child(lib, root, "rollback", cancel) == {"rollback": cancel}
    db = Native(lib, root)
    with db.reader() as h:
        initial = scan(db, h)
        assert initial == expected([])
        def while_uncommitted():
            assert scan(db, h) == initial
        receipts = writers(lib, root, pending, while_uncommitted if second_first else None)
        order = [r["batch"] for r in receipts]
        assert scan(db, h) == initial
        disk_epoch = json.loads((root / MANIFEST).read_bytes())["epoch"]
        prefix = (root / WAL).read_bytes()
        assert (disk_epoch, len(prefix)) == ((6, 2 * TX_BYTES) if pending else (8, 0)), (disk_epoch, len(prefix))
        managed = {}
        if pair and pending:
            managed["before_fold"] = managed_gate(pair, root, order, before_fold=True)
            assert scan(db, h) == initial
        result = models(lib, root, area, order, prefix, pair) if pending else []
        assert (root / WAL).read_bytes() == prefix
        final = check(lib, root, order)
        if pair:
            managed["settled"] = managed_gate(pair, root, order, before_fold=False)
            if pending:
                assert managed["before_fold"]["answers"] == managed["settled"]["answers"]
        assert scan(db, h) == initial
    assert json.loads((root / MANIFEST).read_bytes())["epoch"] == 8
    return {"unique": True, "managed": managed, "receipts": receipts, "rolled_back_edit": cancel,
            "manifest_after_replies": disk_epoch, "pending_wal_bytes": len(prefix),
            "retained_before_and_after_checkpoint": initial, "fresh": final, "models": result}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires ordinary Linux durability and assertions")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    p.add_argument("--host", type=Path)
    p.add_argument("--home", type=Path)
    p.add_argument("--previous-home", type=Path, help="optional pre-correction plugin, same SCI and same owned data")
    p.add_argument("--second-first", action="store_true",
                   help="hold writer 2 after staging, recheck the old reader, then let writer 1 enter")
    p.add_argument("--role", choices=["scan", "writer", "leading", "following", "commit", "rollback"])
    p.add_argument("--batch", type=int, default=0)
    args = p.parse_args()
    lib = args.library.resolve(strict=True)
    if args.role == "scan":
        db = Native(lib, args.work)
        with db.reader() as h:
            result = scan(db, h)
    elif args.role:
        if args.role in ("writer", "leading", "following"):
            print("ready", flush=True)
            assert input() == "go"
        result = edit(lib, args.work, args.batch, args.role)
    else:
        pair = None
        if args.host or args.home or args.previous_home:
            assert args.host and args.home
            pair = (args.host.resolve(strict=True), args.home.resolve(strict=True),
                    args.previous_home.resolve(strict=True) if args.previous_home else None)
            assert lib.samefile(pair[1] / "installed/db/current/libdb.so")
        args.work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.work.resolve(), prefix="owned-corrections-") as folder:
            area = Path(folder)
            result = {"native_sha256": hashlib.sha256(lib.read_bytes()).hexdigest(),
                      "host_sha256": hashlib.sha256(pair[0].read_bytes()).hexdigest() if pair else None,
                      "previous_db_sha256": (hashlib.sha256((pair[2] / "installed/db/current/libdb.so").read_bytes()).hexdigest()
                                             if pair and pair[2] else None),
                      "second_first_staged_reader_check": args.second_first,
                      "existing_direct": lane(lib, area, False, pair, args.second_first),
                      "pending_wal": lane(lib, area, True, pair, args.second_first),
                      "existing_edit": {"updated": UPDATED + 1, "cancelled": 4, "added": 4},
                      "pending_edit": {"inserted": COUNT, "updated": UPDATED, "cancelled": 4, "added": 4},
                      "index_hits_and_misses_per_scan": 9 * COUNT + 32, "new_processes_per_result": 2,
                      "physical_failure_or_power_loss": False, "synthetic_private_fixtures": True}
    print(json.dumps(result, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
