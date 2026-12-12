"""Installed scope witness: separate order-header and line-item transactions.

Only ordinary single-table operations are exercised. Pair checks below are
application checks over private, quiescent fixtures, not a transaction API.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import ctypes as C
import hashlib
import json
import multiprocessing
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

from check_cross_process_order_snapshots import Info, Snapshot
from check_mixed_order_recovery import configure

HEAD, LINES = "Orders_2026", "OrderLines_2026"
TABLES = (HEAD, LINES)
BATCHES = {
    HEAD: (((301, 1200), (302, 0)), ((303, -120), (304, 705))),
    LINES: (((301, 1, 1500), (301, 2, -300)), ((302, 1, 0), (303, 1, -120)),
            ((304, 2, 300), (304, 1, 400), (304, 3, 5))),
}
VOID = {HEAD: ((399, 150),), LINES: ((399, 1, 150),)}
ABSENT = {HEAD: ((305,), (399,), (999,)),
          LINES: ((301, 3), (302, 2), (303, 2), (304, 4), (305, 1), (399, 1), (999, 1))}
FORMATS = {HEAD: "<Qq", LINES: "<QQq"}
EPOCHS = {table: len(batches) + 1 for table, batches in BATCHES.items()}
SCHEMAS = {HEAD: b"#def MAX_ROWS = 128\n#def COL_ID_STRIDE = 8 // u64\n#def COL_TOTAL_STRIDE = 8 // i64\n",
           LINES: b"#def MAX_ROWS = 128\n#def COL_ORDERID_STRIDE = 8 // u64\n#def COL_LINE_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(host, home, work):
    # Compare every public SDK symbol, not only names known to this fixture.
    sai = Path(__file__).resolve().parents[1] / "db.sai"
    declarations = dict(re.findall(r"^@extern (sa_db_\w+)\((.*)\) ->", sai.read_text(), re.M))
    lib = home / "installed/db/current/libdb.so"
    lines = subprocess.check_output(["nm", "-D", "--defined-only", str(lib)], text=True).splitlines()
    names = {s.split()[-1] for s in lines if s and s.split()[-1].startswith("sa_db_")}
    assert declarations.keys() == names and len(names) == 321
    families = {}
    for family in ("tx", "coltx"):
        prefix = f"sa_db_{family}_"
        group = {k: v for k, v in declarations.items() if k.startswith(prefix)}
        start = group.pop(prefix + "begin")
        assert start == "&root: ptr, root_len: u64, &table_name: ptr, table_name_len: u64, &out_handle: ptr"
        assert all(v.startswith("handle: ptr") and "&table_name" not in v for v in group.values())
        assert group[prefix + "commit"] == "handle: ptr, &out_info: ptr"
        assert group[prefix + "rollback"] == "handle: ptr"
        families[family] = 1 + len(group)
    assert families == {"tx": 43, "coltx": 4}
    env = {**os.environ, "SA_PLUGIN_DEV": "1", "SA_PLUGINS_HOME": str(home),
           "SA_PLUGINS_PATH": str(lib.parent)}
    raw = subprocess.check_output([str(host), "skills", "--json"], cwd=work, env=env, timeout=20)
    db = next(s for s in json.loads(raw)["skills"] if s["name"] == "database")
    commands = [s.split()[1] for s in db["items"]]
    assert commands == ["init", "create", "ingest", "insert", "insert-batch", "select", "row", "status"]
    return {"installed_db_sha256": sha(lib), "host_sha256": sha(host), "declared_sdk_exports": len(names),
            "transaction_family_sizes": families, "managed_command_families": commands}


def span(data):
    return data, len(data)


class Table:
    def __init__(self, so, root, name):
        assert name in TABLES
        self.lib, self.name = C.CDLL(str(so)), name
        self.address = (*span(os.fsencode(root)), *span(name.encode()))
        self.fields = (C.c_char_p, C.c_uint64) * 2
        self.columns = (0,) if name == HEAD else (0, 1)

    def call(self, method, types, *args):
        rc = configure(self.lib, method, *types)(*args)
        assert rc == 0, (self.name, method, rc)

    def setup(self):
        result = Info()
        self.call("init_schema", (*self.fields, C.c_char_p, C.c_uint64, C.POINTER(Info)),
                  *self.address[:2], *span((self.name + ".sadb-schema").encode()),
                  *span(SCHEMAS[self.name]), C.byref(result))
        op = "create_u64_index" if self.name == HEAD else "create_u64_pair_index"
        self.call(op, self.fields + (C.c_uint64,) * len(self.columns) + (C.c_uint32, C.POINTER(Info)),
                  *self.address, *self.columns, 1, C.byref(result))
        assert (result.epoch, result.rows) == (1, 0)

    def write(self, rows, *, rollback=False):
        tx, info = C.c_void_p(), Info()
        self.call("tx_begin", (*self.fields, C.POINTER(C.c_void_p)), *self.address, C.byref(tx))
        assert tx.value
        for row in rows:
            self.call("tx_insert_row", (C.c_void_p, C.c_char_p, C.c_uint64, C.POINTER(Info)),
                      tx, *span(struct.pack(FORMATS[self.name], *row)), C.byref(info))
        if rollback:
            self.call("tx_rollback", (C.c_void_p,), tx)
            return None
        result = Info()
        self.call("tx_commit", (C.c_void_p, C.POINTER(Info)), tx, C.byref(result))
        return {"table": self.name, "epoch": result.epoch, "rows": result.rows}

    def inspect(self, epoch, batches=BATCHES):
        handle, data = C.c_void_p(), Snapshot()
        self.call("open_read_table", (*self.fields, C.POINTER(C.c_void_p)), *self.address, C.byref(handle))
        assert handle.value
        try:
            self.call("snapshot_info_handle", (C.c_void_p, C.POINTER(Snapshot)), handle, C.byref(data))
            expected = [row for batch in batches[self.name] for row in batch]
            assert (data.epoch, data.rows, data.columns, data.width) == (
                epoch, len(expected), len(self.columns) + 1, struct.calcsize(FORMATS[self.name]))
            records = []
            for pos, row in enumerate(expected):
                buf = C.create_string_buffer(data.width)
                self.call("get_row_handle", (C.c_void_p, C.c_uint64, C.c_void_p, C.c_uint64),
                          handle, pos, buf, len(buf))
                assert buf.raw == struct.pack(FORMATS[self.name], *row)
                records.append(struct.unpack(FORMATS[self.name], buf.raw))
            lookup = "find_u64_handle" if self.name == HEAD else "find_u64_pair_handle"
            args = (C.c_void_p,) + (C.c_uint64,) * (2 * len(self.columns)) + (C.POINTER(C.c_uint64),) * 2
            for pos, key in enumerate([r[:-1] for r in records] + list(ABSENT[self.name])):
                hit, found = C.c_uint64(2), C.c_uint64()
                self.call(lookup, args, handle, *self.columns, *key, C.byref(hit), C.byref(found))
                if pos < len(records):
                    assert hit.value == 1 and found.value == pos
                else:
                    assert hit.value == 0
            return records
        finally:
            self.call("close_read_table", (C.c_void_p,), handle)

    def maintenance(self, op, epoch):
        assert op in ("verify", "snapshot", "restore")
        info = Info()
        types = (C.c_uint64,) if op == "restore" else ()
        extra = (epoch,) if op == "restore" else ()
        self.call(op, self.fields + types + (C.POINTER(Info),), *self.address, *extra, C.byref(info))
        assert info.rows == sum(map(len, BATCHES[self.name]))
        assert info.epoch == epoch + int(op == "restore")
        return {"rows": info.rows, "epoch": info.epoch}


def separate(fn, *args):
    with ProcessPoolExecutor(max_workers=1, mp_context=multiprocessing.get_context("spawn")) as worker:
        return worker.submit(fn, *args).result(timeout=35)


def transact(so, root, name, batches=BATCHES):
    table = Table(so, root, name)
    table.setup()
    receipts, total = [], 0
    for epoch, batch in enumerate(batches[name], 2):
        answer = table.write(batch)
        total += len(batch)
        assert answer == {"table": name, "epoch": epoch, "rows": total}
        receipts.append(answer)
    assert table.write(VOID[name], rollback=True) is None
    return receipts


def reconcile(so, root, epochs, batches=BATCHES):
    headers = Table(so, root, HEAD).inspect(epochs[HEAD], batches)
    items = Table(so, root, LINES).inspect(epochs[LINES], batches)
    totals = dict(headers)
    assert len(totals) == len(headers)
    lines = {key: {} for key in totals}
    for order, number, cents in items:
        assert order in totals and number not in lines[order]
        lines[order][number] = cents
    for order, detail in lines.items():
        assert detail and sorted(detail) == list(range(1, len(detail) + 1))
        assert sum(detail.values()) == totals[order]
    assert sum(totals.values()) == sum(cents for _, _, cents in items) == 1785
    assert 399 not in totals and all(order != 399 for order, _, _ in items)
    return {"epochs": epochs, "headers": len(headers), "items": len(items), "grand_total_cents": 1785,
            "header_to_item_total_cents": totals, "index_hits": 11, "index_misses": 10,
            "rolled_back_ids_absent": True, "orphan_items": 0, "head_or_line_mismatches": 0}


def seed(so, root, batches=BATCHES):
    root.mkdir()
    receipts = [separate(transact, so, root, name, batches) for name in TABLES]
    first = separate(reconcile, so, root, EPOCHS, batches)
    assert separate(reconcile, so, root, EPOCHS, batches) == first
    return {"single_table_receipts": receipts, "single_table_rollbacks": 2,
            "independent_reopens": 2, "application_reconciliation": first,
            "cross_table_transaction_exercised": False}


def args_for(doc):
    if not __debug__ or sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires ordinary Linux durability and assertions")
    parser = argparse.ArgumentParser(description=doc)
    for name in ("host", "home", "work"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    return args.host.resolve(strict=True), args.home.resolve(strict=True), args.work.resolve(strict=True)


def main():
    host, home, work = args_for(__doc__)
    with tempfile.TemporaryDirectory(dir=work, prefix="owned-order-lines-") as folder:
        area = Path(folder)
        result = inventory(host, home, area)
        result.update(seed(home / "installed/db/current/libdb.so", area / "books"))
        print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
