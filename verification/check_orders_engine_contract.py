#!/usr/bin/env python3
"""Opt-in test oracle only. SQLite is never used by the product-side driver."""
import argparse
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

if not __debug__:
    raise SystemExit("enable Python assertions")
p=argparse.ArgumentParser()
p.add_argument("library",type=Path)
p.add_argument("work_dir",type=Path)
p.add_argument("--reader",choices=["own","control"])
a=p.parse_args()
libpath=a.library.resolve(strict=True)
name=b"Orders_2026"
schema=b"#def MAX_ROWS = 32\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
keys=(101,102,103,104)
initial=[9900,-250,None,None]
published=[9900,-250,0,None]
def buf(b): return b,len(b)
class Own:
    # No import of sqlite3, no SQL parser, no emulated matches.
    def __init__(self,root):
        self.root=buf(os.fsencode(root))
        self.lib=C.CDLL(str(libpath)); u,b,h=C.c_uint64,C.c_char_p,C.c_void_p
        class Info(C.Structure):
            _fields_=[(k,u)for k in ("rows","segments","epoch","locked")]
        self.Info=Info
        def bind(s,*types):
            f=getattr(self.lib,"sa_db_"+s); f.argtypes=types; f.restype=C.c_uint32;return f
        pair=(b,u)
        self.init=bind("init_schema",*pair,*pair,*pair,C.POINTER(Info))
        self.index=bind("create_u64_index",*pair,*pair,u,C.c_uint32,C.POINTER(Info))
        self.begin=bind("tx_begin",*pair,*pair,C.POINTER(h))
        self.insert=bind("tx_insert_row",h,*pair,C.POINTER(Info))
        self.commit=bind("tx_commit",h,C.POINTER(Info));self.rollback=bind("tx_rollback",h)
        self.op=bind("open_read_table",*pair,*pair,C.POINTER(h));self.cl=bind("close_read_table",h)
        self.find=bind("find_u64_handle",h,u,u,C.POINTER(u),C.POINTER(u))
        self.row=bind("get_row_handle",h,u,h,u);self.verify=bind("verify",*pair,*pair,C.POINTER(Info))
    def create(self):
        info=self.Info()
        assert self.init(*self.root,*buf(name+b".sadb-schema"),*buf(schema),C.byref(info))==0
        assert self.index(*self.root,*buf(name),0,1,C.byref(info))==0
    def write(self, rows, keep):
        h,info=C.c_void_p(),self.Info()
        assert self.begin(*self.root,*buf(name),C.byref(h))==0 and h.value
        for k,v in rows: assert self.insert(h,*buf(struct.pack("<Qq",k,v)),C.byref(info))==0
        assert (self.commit(h,C.byref(info)) if keep else self.rollback(h))==0
    @contextlib.contextmanager
    def snapshot(self):
        h=C.c_void_p()
        assert self.op(*self.root,*buf(name),C.byref(h))==0 and h.value
        try: yield h
        finally: assert self.cl(h)==0
    def lookup(self,h):
        values=[]
        for k in keys:
            hit,i=C.c_uint64(),C.c_uint64()
            assert self.find(h,0,k,C.byref(hit),C.byref(i))==0 and hit.value in (0,1)
            if not hit.value: values.append(None); continue
            buff=C.create_string_buffer(16);assert self.row(h,i.value,buff,16)==0
            identity,cents=struct.unpack("<Qq",buff.raw);assert identity==k;values.append(cents)
        return values
    def integrity(self):
        info=self.Info()
        assert self.verify(*self.root,*buf(name),C.byref(info))==0 and info.rows==3
class Control:
    def __init__(self,path):
        import sqlite3
        self.driver=sqlite3;self.path=path
    def connect(self):
        c=self.driver.connect(self.path,isolation_level=None)
        c.execute("PRAGMA synchronous=FULL")
        assert c.execute("PRAGMA synchronous").fetchone()==(2,)
        return c
    def create(self):
        with contextlib.closing(self.connect())as c:
            assert c.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower()=="wal"
            c.execute("CREATE TABLE orders(id INTEGER PRIMARY KEY, cents INTEGER NOT NULL)")
    def write(self,rows,keep):
        with contextlib.closing(self.connect())as c:
            c.execute("BEGIN IMMEDIATE")
            c.executemany("INSERT INTO orders VALUES(?,?)",rows)
            c.execute("COMMIT" if keep else "ROLLBACK")
    @contextlib.contextmanager
    def snapshot(self):
        with contextlib.closing(self.connect())as c:
            c.execute("BEGIN")
            try:yield c
            finally:c.execute("ROLLBACK")
    def lookup(self,c):
        values=[]
        for k in keys:
            rows=c.execute("SELECT id,cents FROM orders WHERE id=?",(k,)).fetchall()
            if not rows:values.append(None);continue
            assert len(rows)==1 and rows[0][0]==k;values.append(rows[0][1])
        return values
    def integrity(self):
        with contextlib.closing(self.connect())as c:
            assert c.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
            assert c.execute("SELECT count(*) FROM orders").fetchone()==(3,)
def run(d):
    d.create();d.write([(101,9900),(102,-250)],True)
    with d.snapshot() as prior:
        before=d.lookup(prior);assert before==initial
        d.write([(103,0)],True);d.write([(104,500)],False)
        old=d.lookup(prior);assert old==initial
    with d.snapshot() as now:
        new=d.lookup(now);assert new==published
    d.integrity()
    return {"prior":before,"held_snapshot":old,"new_snapshot":new}
if a.reader:
    backend=Own(a.work_dir)if a.reader=="own"else Control(a.work_dir)
    with backend.snapshot() as now: values=backend.lookup(now)
    backend.integrity();print(json.dumps(values))
else:
    if "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("durable mode required")
    a.work_dir.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="orders-engine-contract-",dir=a.work_dir.resolve()) as test:
        root=Path(test); primary=root/"owned-column-store";primary.mkdir()
        reference=root/"reference.sqlite"
        own=Own(primary); control=Control(reference)
        result=run(own);assert run(control)==result
        for role,path in (("own",primary),("control",reference)):
            raw=subprocess.check_output([sys.executable,str(Path(__file__).resolve()),str(libpath),str(path),"--reader",role],timeout=20)
            assert json.loads(raw)==published
        print(json.dumps({"status":"pass: single-table ordinary order workflow only",
              "oracle_sqlite":control.driver.sqlite_version,"libdb_sha256": hashlib.sha256(libpath.read_bytes()).hexdigest(),
              "snapshots_in_key_order":result,"fresh_process":published},sort_keys=True))
