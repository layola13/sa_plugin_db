#!/usr/bin/env python3
"""Ordinary, strictly serialized writer handoff using a newly created, owned test table."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

if not __debug__:
    raise SystemExit("assertions must be enabled")
p = argparse.ArgumentParser()
p.add_argument("library", type=Path)
p.add_argument("work_dir", type=Path)
p.add_argument("--part", choices=["owner", "second", "reader"], default="owner")
a = p.parse_args()
library = a.library.resolve(strict=True)
db = C.CDLL(str(library))
U, B, H = C.c_uint64, C.c_char_p, C.c_void_p
class Info(C.Structure):
    _fields_ = [(k, U) for k in ("rows", "segments", "epoch", "locked")]
class Snapshot(C.Structure):
    _fields_ = [(k, U) for k in ("rows", "columns", "row_bytes", "epoch")]
def entry(name,*args):
    f=getattr(db, "sa_db_"+name)
    f.argtypes=args
    f.restype=C.c_uint32
    return f
pair=(B,U)
init=entry("init_schema",*pair,*pair,*pair,C.POINTER(Info))
begin=entry("tx_begin",*pair,*pair,C.POINTER(H))
insert=entry("tx_insert_row",H,*pair,C.POINTER(Info))
commit=entry("tx_commit",H,C.POINTER(Info))
verify=entry("verify",*pair,*pair,C.POINTER(Info))
op=entry("open_read_table",*pair,*pair,C.POINTER(H))
snap=entry("snapshot_info_handle",H,C.POINTER(Snapshot))
row=entry("get_row_handle",H,U,H,U)
cl=entry("close_read_table",H)
def buf(b): return b,len(b)
name=b"Orders_2026"
def append(root,value):
    h,info=H(),Info()
    assert begin(*buf(root),*buf(name),C.byref(h))==0 and h.value
    assert insert(h,*buf(value.to_bytes(8,"little")),C.byref(info))==0
    assert commit(h,C.byref(info))==0
    return (info.rows,info.epoch)
def read(root):
    info=Info()
    assert verify(*buf(root),*buf(name),C.byref(info))==0
    h,s=H(),Snapshot()
    assert op(*buf(root),*buf(name),C.byref(h))==0 and h.value
    try:
        assert snap(h,C.byref(s))==0 and s.rows==info.rows and s.row_bytes==8
        values=[]
        for i in range(s.rows):
            dest=C.create_string_buffer(8)
            assert row(h,i,dest,len(dest))==0
            values.append(int.from_bytes(dest.raw,"little"))
        return values
    finally:
        assert cl(h)==0
if a.part=="second":
    print(json.dumps(append(os.fsencode(a.work_dir),102)))
elif a.part=="reader":
    print(json.dumps(read(os.fsencode(a.work_dir))))
else:
    a.work_dir.mkdir(parents=True, exist_ok=True)
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("run with SA_DB_UNSAFE_NO_SYNC unset (durable default required)")
    with tempfile.TemporaryDirectory(prefix="writer-handoff-",dir=a.work_dir.resolve())as d:
        root=os.fsencode(d)
        schema=b"#def MAX_ROWS = 8\n#def COL_ID_STRIDE = 8 // u64\n"
        info=Info()
        assert init(*buf(root),*buf(name+b".sadb-schema"),*buf(schema),C.byref(info))==0
        def peer(part):
            return json.loads(subprocess.check_output([sys.executable,str(Path(__file__).resolve()),
                str(library),d,"--part",part], text=True,timeout=20))
        # Awaits every successful commit before starting the next operation.
        a1=append(root,101); b=peer("second"); a2=append(root,103)
        assert [a1[0],b[0],a2[0]]==[1,2,3] and a1[1]<b[1]<a2[1], (a1,b,a2)
        assert peer("reader")==[101,102,103]
        print("three separately acknowledged commits; fresh reader verified all three rows in order")
