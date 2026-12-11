#!/usr/bin/env python3
"""Check the public table-name contract against the actual DB library (no external DB)."""
import argparse
import ctypes as C
import hashlib
import re
import tempfile
from pathlib import Path

if not __debug__:
    raise SystemExit("assertions must be enabled")
p = argparse.ArgumentParser()
p.add_argument("library", type=Path)
p.add_argument("work_dir", type=Path)
a = p.parse_args()
source = Path(__file__).resolve().parents[1]
builtin = C.CDLL(str(a.library.resolve(strict=True)))
inventory = (source / "db.sai").read_text()
native = (source / "src/db_saasm_api.zig").read_text()
named = {name for name, args in re.findall(r"^@extern (\w+)\(([^\n]*)\)", inventory, re.M) if "&table_name:" in args}
bodies = {name: (args, body) for name, args, body in
          re.findall(r"^pub export fn (\w+)\((.*?)\) u32 \{(.*?)^\}", native, re.M | re.S)}
assert named and named == {n for n, (args, _) in bodies.items() if "table_ptr:" in args}
for name in sorted(named):
    assert getattr(builtin, name), name
    body = bodies[name][1]
    assert body.count("tableIdentifierBytes(table_ptr, table_len)") == 1, name
    assert body.count("table_ptr") == body.count("table_len") == 1, name
print(f"declarations, ELF exports and single decoder agree for {len(named)} named-table interfaces")

U = C.c_uint64
Bytes = C.c_char_p
Pair = (Bytes, U)
Ptr = C.c_void_p
OutPtr = C.POINTER(Ptr)
class Info(C.Structure):
    _fields_ = [(name, U) for name in ("rows", "segments", "epoch", "locked")]
class Snapshot(C.Structure):
    _fields_ = [(name, U) for name in ("rows", "columns", "row_bytes", "epoch")]
def abi(name, *args):
    fn = getattr(builtin, "sa_db_" + name)
    fn.argtypes, fn.restype = args, C.c_uint32
    return fn
init = abi("init_schema", *Pair, *Pair, *Pair, C.POINTER(Info))
insert = abi("insert_row", *Pair, *Pair, *Pair, C.POINTER(Info))
verify = abi("verify", *Pair, *Pair, C.POINTER(Info))
open_read = abi("open_read_table", *Pair, *Pair, OutPtr)
close_read = abi("close_read_table", Ptr)
snap = abi("snapshot_info_handle", Ptr, C.POINTER(Snapshot))
read_row = abi("get_row_handle", Ptr, U, Ptr, U)
begin = abi("tx_begin", *Pair, *Pair, OutPtr)
rollback = abi("tx_rollback", Ptr)
remove = abi("remove_table", *Pair, *Pair, C.POINTER(Info))
def buf(value): return (value, len(value))
def state(path):
    return {p.relative_to(path).as_posix(): None if p.is_dir() else hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(path.rglob("*"))}
expected = b"#def MAX_ROWS = 8\n#def COL_ID_STRIDE = 8 // u64\n"
def readback(root, name, value):
    h, info = Ptr(), Snapshot()
    assert open_read(*buf(root), *buf(name), C.byref(h)) == 0 and h.value
    try:
        assert snap(h, C.byref(info)) == 0 and info.rows == 1 and info.row_bytes == 8
        dest = C.create_string_buffer(8)
        assert read_row(h, 0, dest, len(dest)) == 0 and dest.raw == value
    finally:
        assert close_read(h) == 0
a.work_dir.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="db-identifiers-", dir=a.work_dir.resolve()) as d:
    own = Path(d)
    for root in (str(own).encode(), b":memory:db_table_identifier_contract"):
        name, value = b"Orders_2026", (42).to_bytes(8, "little")
        info = Info()
        assert init(*buf(root), *buf(name+b".sadb-schema"), *buf(expected), C.byref(info)) == 0
        assert insert(*buf(root), *buf(name), *buf(value), C.byref(info)) == 0
        assert verify(*buf(root), *buf(name), C.byref(info)) == 0 and info.rows == 1
        readback(root,name,value)
        before = state(own)
        # Ordinary display labels are not database identifiers. A refusal
        # must not create storage, acquire a table, or alter existing values.
        for label in (b"Quarterly totals", b"2026Orders", b"Two-words", b""):
            for f in (open_read, begin):
                out = Ptr()
                assert f(*buf(root), *buf(label), C.byref(out)) == 1 and not out.value, (f.__name__, label)
            for f in (verify, remove):
                out = Info()
                assert f(*buf(root), *buf(label), C.byref(out)) == 1, (f.__name__, label)
            assert insert(*buf(root), *buf(label), *buf(value), C.byref(info)) == 1, label
        assert state(own) == before
        readback(root,name,value)
        h = Ptr()
        assert begin(*buf(root), *buf(name), C.byref(h)) == 0 and h.value
        assert rollback(h) == 0
        assert remove(*buf(root), *buf(name), C.byref(info)) == 0
        print("disk" if root != b":memory:db_table_identifier_contract" else "named memory",
              "normal create/insert/verify/read/rollback and display-label refusals passed")
