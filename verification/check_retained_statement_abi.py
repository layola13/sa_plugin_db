"""Held READ-only snapshot ABI, independently compared with real Node. Linux owned fixtures."""
import argparse
import concurrent.futures
import contextlib
import ctypes as C
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from check_shipped_statement_abi import Node, check_managed, sha, sqlite_dsos
from check_cross_process_order_snapshots import Native, Info

P,N,U,I = C.c_void_p,C.c_uint64,C.c_uint32,C.c_int64
ref=C.byref
class Result(C.Structure):
    _fields_=[("ready",U),("columns",U),("epoch",N),("values",I*8)]
class Name(C.Structure):
    _fields_=[("length",N),("bytes",C.c_char*128)]
pairs=[(62401,-495),(62402,-495),(62403,725)]
common=[{"ID":k,"CENTS":v} for k,v in pairs]
sql="SELECT ID,CENTS FROM Orders_2026 WHERE CENTS=?1"
def run_current(host,home,root,key):
    t="Orders_2026";m=json.loads((root/(t+".manifest")).read_text());e=m["epoch"]
    meta=json.loads((root/m["meta_path"]).read_text())
    read=[t+o for o in (".manifest",f".meta.{e}",".meta",f".meta.{e+1}",f".tx.{e+1}.pending",f".tx.{e+1}.commit",".write.lock",".wal")]
    for seg in meta["segments"]: read.extend(c["path"] for c in seg["files"])
    env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
    q=subprocess.run([str(host),"db","select",t,"--current","SELECT ID,CENTS FROM Orders_2026 WHERE ID=?1","--bind-i64="+str(key),
                      *["--allow-read=$PROJECT/"+o for o in dict.fromkeys(read)]],cwd=root,env=env,capture_output=True,text=True,timeout=20,check=True)
    assert not q.stderr
    return json.loads(q.stdout)
class Abi:
    def __init__(self,so):
        self.lib=C.CDLL(str(so))
        for n,args in {"prepare":[P,P,N,C.POINTER(N)],"bind_i64":[P,N,N,I],"bind_null":[P,N,N],"clear_bindings":[P,N],
                       "reset":[P,N],"step_i64":[P,N,C.POINTER(Result)],"column_name":[P,N,N,C.POINTER(Name)],"finalize":[P,N]}.items():
            f=getattr(self.lib,"sa_db_read_stmt_"+n);f.argtypes=args;f.restype=U;setattr(self,n,f)
    @contextlib.contextmanager
    def statement(self,owner,text):
        inp=C.create_string_buffer(text.encode())
        ident=N();assert self.prepare(owner,inp,len(text),ref(ident))==0 and ident.value
        C.memset(inp,ord('x'),len(text)) # caller reuses its own SQL scratch
        try: yield ident.value
        finally: assert self.finalize(owner,ident)==0
    def name(self,h,s,i):
        v=Name();assert self.column_name(h,s,i,ref(v))==0 and 0<v.length<=128
        return bytes(v.bytes)[:v.length].decode()
    def row(self,h,s,e):
        r=Result();assert self.step_i64(h,s,ref(r))==0 and r.epoch==e
        if r.ready==0:
            assert r.columns==0 and list(r.values)==[0]*8
            return None
        assert r.ready==1 and 1<=r.columns<=8 and not any(r.values[r.columns:])
        return list(r.values[:r.columns])
    def all(self,h,s,e):
        result=[]
        for _ in range(10):
            row=self.row(h,s,e)
            if row is None:return result
            result.append(row)
        raise AssertionError("unexpected cardinality")
def run_native(lib,host,home,root):
    assert not sqlite_dsos()
    assert check_managed(host,home,root,common)==common
    native=Native(lib,root);a=Abi(lib)
    def files():return {f.name:(sha(f),f.stat().st_mtime_ns) for f in root.iterdir() if f.is_file()}
    assert C.sizeof(Result)==80 and C.sizeof(Name)==136
    with native.reader() as h,native.reader() as independent:
        before=files()
        with a.statement(h,sql) as s:
            assert native.close(h)==4 # ordinary BUSY while a statement retains this one snapshot
            denied=Result(ready=1,columns=8,epoch=19,values=(I*8)(*range(8)))
            assert a.step_i64(independent,s,ref(denied))==1 and bytes(denied)==bytes(80)
            assert a.bind_i64(h,s,1,-495)==0
            names=[a.name(h,s,i) for i in range(2)];assert names==["ID","CENTS"]
            first=a.row(h,s,3);assert first is not None
            assert a.clear_bindings(h,s)==0
            rest=a.all(h,s,3);assert len(rest)==1
            initial=sorted([first,*rest]);assert initial==[list(p) for p in pairs[:2]]
            assert a.row(h,s,3) is None # after DONE, NULL is seen; same held version
            assert a.reset(h,s)==0 and a.bind_i64(h,s,1,-495)==0
            assert sorted(a.all(h,s,3))==initial
            assert a.reset(h,s)==0 and sorted(a.all(h,s,3))==initial # preserved bindings
            assert a.reset(h,s)==0 and a.bind_null(h,s,1)==0 and a.all(h,s,3)==[]
            assert files()==before # ordinary held reads/ownership checks wrote nothing
            tx=P();meta=Info()
            assert native.begin(*native.addr,ref(tx))==0
            raw=struct.pack("<Qq",62405,-495)
            assert native.put(tx,raw,len(raw),ref(meta))==0 and native.commit(tx,ref(meta))==0
            assert (meta.rows,meta.epoch)==(4,4)
            assert a.reset(h,s)==0 and a.bind_i64(h,s,1,-495)==0 and sorted(a.all(h,s,3))==initial
            live=run_current(host,home,root,62405);assert live["rows"]==[[62405,-495]] and live["epoch"]==4
        # Only the statement's owner was held; independent native handles are untouched.
    with native.reader() as fresh:
        with a.statement(fresh,sql) as f:
            assert a.bind_i64(fresh,f,1,-495)==0
            full=sorted(a.all(fresh,f,4));assert full==initial+[[62405,-495]]
        def run_one(value):
            with a.statement(fresh,sql) as j:
                assert a.bind_i64(fresh,j,1,value)==0
                return sorted(a.all(fresh,j,4))
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results=list(pool.map(run_one,(-495,725)))
        assert results==[full,[[62403,725]]]
        # Ordinary unsupported SQL is refused by PREPARE; there is no provider fallback.
        q=b"SELECT COUNT(*) FROM Orders_2026";out=N(9)
        assert a.prepare(fresh,q,len(q),ref(out))==2 and out.value==0
    assert not sqlite_dsos()
    return {"initial":initial,"fresh":full,"held_epoch":3,"fresh_epoch":4,"canonical_names":names,
        "typed_exports_executed":8,"reader_close_busy_until_finalize":True,"other_snapshot_did_not_receive_rows":True,
        "sqlite_mapped_in_native_process":False,"held_reads_left_owned_files_unchanged":True,"different_statements_concurrent":True,"ordinary_unsupported_refused":True}
def run_reference(so,root):
    assert not sqlite_dsos()
    n=Node(so);version=n.version()
    with n.db(root/"node-reference.db") as d:
        n.exec(d,"PRAGMA journal_mode=WAL");n.exec(d,"PRAGMA synchronous=FULL")
        n.exec(d,"CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
        with n.statement(d,"INSERT INTO Orders_2026 VALUES(?1,?2)") as i:
            for k,v in pairs:
                n.ok("reset",i);n.ok("bind_int",i,1,k);n.ok("bind_int",i,2,v);n.done(i)
        def get():
            with n.statement(d,sql) as s:
                n.ok("bind_int",s,1,-495);return sorted([[r["ID"],r["CENTS"]] for r in n.all(s)])
        start=get()
        with n.statement(d,"INSERT INTO Orders_2026 VALUES(?1,?2)") as i:
            n.ok("bind_int",i,1,62405);n.ok("bind_int",i,2,-495);n.done(i)
        fresh=get()
    return {"initial":start,"fresh":fresh,"version":version,"sqlite_dso_present":bool(sqlite_dsos())}
def main():
    p=argparse.ArgumentParser()
    for k in ("host","home","node","workspace"):p.add_argument(k,type=Path)
    p.add_argument("--role",choices=("native","node"));a=p.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("needs normal Linux durability")
    host,home,node,wd=[getattr(a,k).resolve(strict=True) for k in ("host","home","node","workspace")]
    lib=home/"installed/db/current/libdb.so"
    if a.role:
        print(json.dumps(run_reference(node,wd) if a.role=="node" else run_native(lib,host,home,wd),sort_keys=True));return
    with tempfile.TemporaryDirectory(dir=wd,prefix="owned-retained-abi-") as t:
        root=Path(t);r={}
        for role in ("native","node"):
            d=root/role;d.mkdir()
            out=subprocess.check_output([sys.executable,__file__,str(host),str(home),str(node),str(d),"--role",role],text=True,timeout=50)
            r[role]=json.loads(out)
    assert r["node"]["sqlite_dso_present"] and r["native"]["initial"]==r["node"]["initial"] and r["native"]["fresh"]==r["node"]["fresh"]
    print(json.dumps({"host_sha256":sha(host),"db_sha256":sha(lib),"reference_node_sha256":sha(node),**r,
        "scope":"held native capability only; not a cross-tenant sandbox, a live/current lease, or the Node default"},sort_keys=True))
if __name__=="__main__":main()
