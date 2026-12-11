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
p.add_argument("--part", choices=["owner", "second", "reader", "parallel", "member", "large", "large_member"], default="owner")
p.add_argument("--worker", type=int, default=0)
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
elif a.part=="large_member":
    assert sys.stdin.readline().strip() == "start"
    root=os.fsencode(a.work_dir)
    handle, info=H(),Info()
    assert begin(*buf(root),*buf(name),C.byref(handle))==0 and handle.value
    first=1+a.worker*4096
    for value in range(first,first+4096):
        assert insert(handle,*buf(value.to_bytes(8,"little")),C.byref(info))==0
    assert commit(handle,C.byref(info))==0
    print(json.dumps([info.rows,info.epoch,first]),flush=True)
elif a.part=="large":
    # Two ordinary, committed order batches large enough for the actual WAL path.
    # Inspect the WAL *before* reading: fresh readers may checkpoint it.
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ: raise SystemExit("durable mode required")
    import hashlib
    a.work_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.work_dir.resolve(),prefix="order-batches-") as d:
        root=os.fsencode(d);info=Info()
        schema=b"#def MAX_ROWS = 9000\n#def COL_ID_STRIDE = 8 // u64\n"
        assert init(*buf(root),*buf(name+b".sadb-schema"),*buf(schema),C.byref(info))==0
        start_epoch=info.epoch
        args=[sys.executable,str(Path(__file__).resolve()),str(library),d]
        clients=[]
        try:
            for k in range(2):
                clients.append(subprocess.Popen(args+["--part","large_member","--worker",str(k)],
                    stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True))
            for child in clients:
                child.stdin.write("start\n");child.stdin.flush()
            acks=[]
            for child in clients:
                out,err=child.communicate(timeout=90)
                assert child.returncode==0,err
                acks.append(json.loads(out))
        finally:
            for child in clients:
                if child.poll() is None:
                    child.terminate();child.wait(timeout=3)
        acks.sort()
        assert [(r[0],r[1]) for r in acks]==[(4096,start_epoch+1),(8192,start_epoch+2)],acks
        wal=(Path(d)/(name.decode()+".wal")).stat().st_size
        assert wal>0, "expected materialized WAL before first fresh read"
        expected=[n for _,_,first in acks for n in range(first,first+4096)]
        fresh=json.loads(subprocess.check_output(args+["--part","reader"],text=True,timeout=90))
        assert fresh==expected and len(set(fresh))==8192
        print(json.dumps({"mode":"two normal explicit WAL-producing order batches","writers":2,
            "receipts":acks,"fresh_verified_rows":len(fresh),"wal_bytes_before_read":wal,
            "libdb_sha256":hashlib.sha256(library.read_bytes()).hexdigest()},sort_keys=True))
elif a.part=="member":
    # An ordinary control pipe starts all independent clients together.
    assert sys.stdin.readline().strip() == "start"
    root = os.fsencode(a.work_dir)
    answers = []
    for sequence in range(3):
        value = 1000 + 10*a.worker + sequence
        rows, epoch = append(root, value)
        answers.append((rows, epoch, value))
    print(json.dumps(answers), flush=True)
elif a.part=="parallel":
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("run with SA_DB_UNSAFE_NO_SYNC unset")
    import hashlib
    a.work_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="owned-orders-", dir=a.work_dir.resolve()) as d:
        root=os.fsencode(d)
        info=Info()
        schema=b"#def MAX_ROWS = 32\n#def COL_ID_STRIDE = 8 // u64\n"
        assert init(*buf(root),*buf(name+b".sadb-schema"),*buf(schema),C.byref(info))==0
        base_epoch=info.epoch
        command=[sys.executable,str(Path(__file__).resolve()),str(library),d]
        workers=[]
        try:
            for which in range(3):
                workers.append(subprocess.Popen(command+["--part","member","--worker",str(which)],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
            for child in workers:
                child.stdin.write("start\n")
                child.stdin.flush()
            receipts=[]
            for child in workers:
                out, err=child.communicate(timeout=30)
                assert child.returncode==0, err
                receipts.extend(json.loads(out))
        finally:
            for child in workers:
                if child.poll() is None:
                    child.terminate(); child.wait(timeout=3)
        receipts.sort()
        assert [r[0] for r in receipts]==list(range(1,10)), receipts
        assert [r[1] for r in receipts]==list(range(base_epoch+1,base_epoch+10)), receipts
        expected=[r[2] for r in receipts]
        assert len(set(expected))==9
        reopened=json.loads(subprocess.check_output(command+["--part","reader"],text=True,timeout=20))
        assert reopened==expected, (receipts,reopened)
        print(json.dumps({"mode":"disk, sync enabled, single-row explicit transactions",
              "writers":3,"receipts":receipts, "fresh_reader":reopened,
              "libdb_sha256":hashlib.sha256(library.read_bytes()).hexdigest()},sort_keys=True))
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
