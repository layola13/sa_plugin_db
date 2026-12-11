"""Post-change SQL-style business contract, only synthetic order IDs/amounts."""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
    raise SystemExit("require assertions and normal disk synchronization")
p=argparse.ArgumentParser()
p.add_argument("library",type=Path);p.add_argument("scratch",type=Path)
p.add_argument("--role",choices=("init","seed","pending-repeat","prior-repeat","new","other-index","read"))
p.add_argument("--mixed",action="store_true");p.add_argument("--count",type=int,default=256)
a=p.parse_args();so=a.library.resolve(strict=True)
u,b,h=C.c_uint64,C.c_char_p,C.c_void_p
class Info(C.Structure):
    _fields_=[(k,u) for k in ("rows","segments","epoch","locked")]
class Snapshot(C.Structure):
    _fields_=[(k,u) for k in ("rows","columns","width","epoch")]
def span(x): return x,len(x)
def amount(k):return k*10-900
def run_child():
    db=C.CDLL(str(so));o=C.byref;pr=C.POINTER;pair=(b,u)
    def api(name,*types):
        f=getattr(db,"sa_db_"+name)
        f.argtypes, f.restype=types,C.c_uint32
        return f
    name=b"Orders_2026"
    addr=(*span(os.fsencode(a.scratch)),*span(name));info=Info()
    if a.role=="init":
        schema=b"#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
        assert api("init_schema",*pair,*pair,*pair,pr(Info))(*span(os.fsencode(a.scratch)),*span(name+b".sadb-schema"),*span(schema),o(info))==0
        assert api("create_u64_index",*pair,*pair,u,C.c_uint32,pr(Info))(*addr,0,1,o(info))==0
        if a.mixed:
            assert api("create_i64_index",*pair,*pair,u,C.c_uint32,pr(Info))(*addr,1,1,o(info))==0
        return {"epoch":info.epoch}
    handle=h()
    if a.role=="read":
        assert api("open_read_table",*pair,*pair,pr(h))(*addr,o(handle))==0 and handle.value
        try:
            snapshot=Snapshot()
            assert api("snapshot_info_handle",h,pr(Snapshot))(handle,o(snapshot))==0
            assert (snapshot.rows,snapshot.columns,snapshot.width)==(a.count,2,16)
            find,row=api("find_u64_handle",h,u,u,pr(u),pr(u)),api("get_row_handle",h,u,h,u)
            for key in range(1,a.count+1):
                hit,idx=u(),u();assert find(handle,0,key,o(hit),o(idx))==0 and hit.value==1 and idx.value<a.count
                raw=C.create_string_buffer(16);assert row(handle,idx.value,raw,16)==0
                assert struct.unpack("<Qq",raw.raw)==(key,amount(key))
            return {"rows":snapshot.rows,"epoch":snapshot.epoch}
        finally:
            assert api("close_read_table",h)(handle)==0
    if a.role=="seed": keys=list(range(256,0,-1))
    elif a.role=="new": keys=list(range(512,256,-1))
    elif a.role=="pending-repeat": keys=[*range(1001,1256),1003] # A repeated member within one proposed batch.
    elif a.role=="prior-repeat": keys=[*range(1001,1256),42] # A pre-existing business ID.
    else: keys=list(range(513,769)) # Distinct IDs; the secondary unique field is checked too.
    assert api("tx_begin",*pair,*pair,pr(h))(*addr,o(handle))==0 and handle.value
    put=api("tx_insert_row",h,*pair,pr(Info))
    for k in keys:
        v=amount(42) if a.role=="other-index" and k==keys[-1] else amount(k)
        assert put(handle,*span(struct.pack("<Qq",k,v)),o(info))==0
    # Staged fields are nonzero; these must not appear in a rejected receipt.
    assert info.rows>0
    rc=api("tx_commit",h,pr(Info))(handle,o(info))
    fields=[info.rows,info.segments,info.epoch,info.locked]
    if a.role in ("seed","new"): assert rc==0 and info.rows==(256 if a.role=="seed" else 512)
    else: assert rc==9 and fields==[0,0,0,0],(a.role,rc,fields)
    return {"status":rc,"receipt":fields}
def parent():
    a.scratch.mkdir(parents=True,exist_ok=True)
    cases=[]
    for mixed in (False,True):
        with tempfile.TemporaryDirectory(dir=a.scratch.resolve(),prefix="unique-orders-") as td:
            root=Path(td)
            def step(role,count=256):
                cmd=[sys.executable,str(Path(__file__).resolve()),str(so),str(root),"--role",role,"--count",str(count)]
                if mixed: cmd.append("--mixed")
                return json.loads(subprocess.check_output(cmd,text=True,timeout=30))
            def wal():
                path=root/"Orders_2026.wal";data=path.read_bytes() if path.exists() else b""
                return len(data),hashlib.sha256(data).hexdigest()
            epoch=step("init")["epoch"]
            ok=step("seed");assert ok["receipt"][2]==epoch+1
            if mixed:
                # One additional unique signed column forces the established
                # synchronous all-index path, not partial validation of ID only.
                before=step("read");conflict=step("other-index");after=step("read")
                assert before==after=={"rows":256,"epoch":epoch+1}
                cases.append({"case":"mixed-index conflict","reject":conflict,"unchanged":after})
                continue
            before=wal();assert before[0]>0
            inside=step("pending-repeat");assert wal()==before
            overlay=step("prior-repeat");assert wal()==before
            assert step("read")=={"rows":256,"epoch":epoch+1}
            # A fresh reader has materialized the committed prefix; the next
            # independent writer now checks a nonempty stable index file.
            assert wal()[0]==0
            existing=step("prior-repeat")
            assert step("read")=={"rows":256,"epoch":epoch+1}
            next_ok=step("new")
            assert next_ok["receipt"][2]==epoch+2
            final=step("read",512);assert final=={"rows":512,"epoch":epoch+2}
            cases.append({"case":"unique u64","wal_seed_bytes":before[0],"inside":inside,
                          "committed_overlay":overlay,"materialized_base":existing,"final":final})
    return {"libdb_sha256":hashlib.sha256(so.read_bytes()).hexdigest(),"cases":cases,
            "normal_reopen":True,"hardware_failure_test":False}
if __name__=="__main__": print(json.dumps(run_child() if a.role else parent(),sort_keys=True))
