"""Durable Linux writer receipts, ordinary checkpoints and a bounded WAL-prefix model.

Only freshly initialized private fixtures. No process interruption, injected I/O
errors, unsynced configuration, real user data, or physical power-loss claim.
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

TABLE = "Orders_2026"
# 108 ordinary two-i64 rows at 38 bytes cross the 4096-byte WAL threshold.
COUNT = 108
TX_BYTES = 29 + COUNT * 38 + 29
HERE = Path(__file__).resolve()


def orders(batch):
    return [(batch * 1000 + i, (-1 if i % 2 else 1) * (batch * 100 + i))
            for i in range(1, COUNT + 1)]


def digest(pairs):
    return hashlib.sha256(b"".join(struct.pack("<Qq", *pair) for pair in pairs)).hexdigest()


def stage(lib, root, batch, rollback=False):
    api = Native(lib, root)
    tx, result = C.c_void_p(), Info()
    assert api.begin(*api.addr, C.byref(tx)) == 0 and tx.value
    for pair in orders(batch):
        row = struct.pack("<Qq", *pair)
        assert api.put(tx, row, len(row), C.byref(result)) == 0
    if rollback:
        abort = C.CDLL(str(lib)).sa_db_tx_rollback
        abort.argtypes, abort.restype = [C.c_void_p], C.c_uint32
        assert abort(tx) == 0
        return {"rolled_back": batch}
    result = Info()
    assert api.commit(tx, C.byref(result)) == 0
    return {"batch": batch, "epoch": result.epoch, "rows": result.rows}


def read(lib, root):
    api = Native(lib, root)
    with api.reader() as h:
        meta = Snapshot()
        assert api.meta(h, C.byref(meta)) == 0
        assert (meta.columns, meta.width) == (2, 16) and meta.rows <= 4096
        data = []
        for pos in range(meta.rows):
            row = C.create_string_buffer(16)
            assert api.get(h, pos, row, 16) == 0
            k, cents = struct.unpack("<Qq", row.raw)
            hit, index = C.c_uint64(), C.c_uint64()
            assert api.find(h, 0, k, C.byref(hit), C.byref(index)) == 0
            assert hit.value == 1 and index.value == pos
            data.append((k, cents))
        assert len({k for k, _ in data}) == meta.rows
        return {"epoch": meta.epoch, "rows": meta.rows, "sha256": digest(data)}


def command(lib, root, role, batch=0):
    return [sys.executable, str(HERE), str(lib), str(root), "--role", role, "--batch", str(batch)]


def run(lib, root, role, batch=0):
    return json.loads(subprocess.check_output(command(lib, root, role, batch), text=True, timeout=30))


def wave(lib, root, ids):
    processes = []
    try:
        for batch in ids:
            child = subprocess.Popen(command(lib, root, "writer", batch),
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            processes.append(child)
        for child in processes:
            assert select.select([child.stdout], [], [], 20)[0] and child.stdout.readline() == "ready\n"
        for child in processes:
            child.stdin.write("go\n")
            child.stdin.flush()
        receipts = []
        for child in processes:
            response, _ = child.communicate(timeout=40)
            assert child.returncode == 0
            receipts.append(json.loads(response))
        assert {r["batch"] for r in receipts} == set(ids)
        return sorted(receipts, key=lambda r: r["epoch"])
    finally:
        for child in processes:
            if child.poll() is None:
                child.stdin.close()
                child.wait(timeout=40)


def expect(lib, root, batches):
    pairs = [p for batch in batches for p in orders(batch)]
    expected = {"rows": len(pairs), "epoch": len(batches) + 1, "sha256": digest(pairs)}
    for _ in range(2):
        observed = run(lib, root, "read")
        assert observed == expected, (observed, expected, batches)
    return expected


def execute(lib, area):
    root = area / "orders"
    root.mkdir()
    init = [sys.executable, str(HERE.with_name("check_unique_order_ack.py")), str(lib), str(root), "--role", "init"]
    assert json.loads(subprocess.check_output(init, text=True, timeout=30)) == {"epoch": 1}
    manifest, wal = root / (TABLE + ".manifest"), root / (TABLE + ".wal")
    def disk_epoch():
        return json.loads(manifest.read_bytes())["epoch"]

    journal = area / "receipts.jsonl"  # independent of the database under test
    batches, receipts = [], []
    def record(pair):
        replies = wave(lib, root, pair)
        with journal.open("a", encoding="ascii") as stream:
            for r in replies:
                batches.append(r["batch"])
                assert (r["epoch"], r["rows"]) == (len(batches) + 1, len(batches) * COUNT)
                stream.write(json.dumps(r) + "\n")
                receipts.append(r)
            stream.flush()
            os.fsync(stream.fileno())
        assert [json.loads(x) for x in journal.read_text().splitlines()] == receipts

    # Retain a reader for the complete first wave; it never mutates into a fresh reader.
    observer = Native(lib, root)
    with observer.reader() as h:
        record((1, 2))
        m = Snapshot()
        assert observer.meta(h, C.byref(m)) == 0 and (m.rows, m.epoch) == (0, 1)
    assert disk_epoch() == 1 and wal.stat().st_size == 2 * TX_BYTES
    first = expect(lib, root, batches)
    assert disk_epoch() == 3 and wal.stat().st_size == 0
    assert run(lib, root, "rollback", 30) == {"rolled_back": 30}
    record((3, 4))
    confirmed = wal.read_bytes()
    assert disk_epoch() == 3 and len(confirmed) == 2 * TX_BYTES

    # A separately owned normal transaction supplies the next legal bytes.
    # It is NOT a reported success in any of the independent prefix models.
    template = area / "template"
    shutil.copytree(root, template)
    assert run(lib, template, "commit", 5) == {"batch": 5, "epoch": 6, "rows": 5 * COUNT}
    image = (template / wal.name).read_bytes()
    assert image.startswith(confirmed) and len(image) == len(confirmed) + TX_BYTES
    candidate = image[len(confirmed):]
    cases = []
    # No bytes, short header, intact begin, short row, complete row,
    # all rows without commit, short commit, full transaction.
    for cut in (0, 2, 29, 44, 67, len(candidate) - 29, len(candidate) - 1, len(candidate)):
        copy = area / f"prefix-{cut}"
        shutil.copytree(root, copy)
        with (copy / wal.name).open("ab") as f:
            f.write(candidate[:cut])
            f.flush()
            os.fsync(f.fileno())
        # The very next accessor is a real independent writer, not a reader
        # that would help it by folding the log first. Never replay batch 5.
        expected = batches + ([5] if cut == len(candidate) else []) + [6]
        ack = run(lib, copy, "commit", 6)
        assert ack == {"batch": 6, "epoch": len(expected) + 1, "rows": len(expected) * COUNT}, (cut, ack)
        state = expect(lib, copy, expected)
        cases.append({"next_tx_bytes": cut, "in_doubt_rows": COUNT if cut == len(candidate) else 0, **state})
    assert wal.read_bytes() == confirmed and disk_epoch() == 3
    final = expect(lib, root, batches)
    assert disk_epoch() == 5
    return {"native_sha256": hashlib.sha256(lib.read_bytes()).hexdigest(),
            "writers_per_wave": 2, "held_reader_rows_epoch": [0, 1], "wal_bytes_per_wave": 2 * TX_BYTES,
            "receipts": receipts, "first_checkpoint": first, "confirmed_on_independent_reopen": final,
            "rolled_back_rows_absent": COUNT, "model_cases": cases, "fresh_readers_per_result": 2,
            "full_physical_order_and_index_checked": True, "blind_retries": 0, "physical_power_loss": False,
            "real_io_failure": False, "prefix_simulation_only": True}


def main():
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, assertions and normal durability")
    p = argparse.ArgumentParser()
    p.add_argument("library", type=Path)
    p.add_argument("work", type=Path)
    p.add_argument("--role", choices=["writer", "rollback", "read", "commit"])
    p.add_argument("--batch", type=int, default=0)
    args = p.parse_args()
    lib = args.library.resolve(strict=True)
    if args.role:
        if args.role == "writer":
            print("ready", flush=True)
            assert input() == "go"
        result = read(lib, args.work) if args.role == "read" else stage(lib, args.work, args.batch, args.role == "rollback")
    else:
        args.work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.work.resolve(), prefix="owned-receipt-recovery-") as tmp:
            result = execute(lib, Path(tmp))
    print(json.dumps(result, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
