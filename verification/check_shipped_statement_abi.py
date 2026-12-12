"""Linux, real Node ABI as a reference vs the scoped DB CLI. Two fresh owned stores."""
import argparse
import base64
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

P, U, N, I, D = C.c_void_p, C.c_uint32, C.c_uint64, C.c_int64, C.c_double
ref = C.byref
def sha(p):
    with Path(p).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

def sqlite_dsos():
    # Only the current test process; never import Python's sqlite module here.
    names = set()
    for line in Path("/proc/self/maps").read_text().splitlines():
        cols = line.split(maxsplit=5)
        if len(cols)==6 and Path(cols[5]).name.startswith("libsqlite3.so"):
            names.add(Path(cols[5]).resolve(strict=True))
    return names

class Node:
    def __init__(self, path):
        self.lib=C.CDLL(str(path)); self.called=set(); self.freed=0
        self.calls={}
        for name, sig in {
            "version_json":[C.POINTER(P),C.POINTER(N)], "open":[P,N,C.POINTER(P)],
            "close":[P], "exec":[P,P,N], "prepare":[P,P,N,C.POINTER(P)], "finalize":[P],
            "step_json":[P,C.POINTER(U),C.POINTER(P),C.POINTER(N)],
            "reset":[P], "clear_bindings":[P], "bind_int":[P,N,I], "bind_null":[P,N],
            "bind_blob":[P,N,P,N], "bind_text":[P,N,P,N], "bind_double":[P,N,D],
            "changes":[P,C.POINTER(N)], "last_insert_rowid":[P,C.POINTER(I)]}.items():
            fn=getattr(self.lib,"sa_node_plugin_sqlite_"+name)
            fn.argtypes=sig; fn.restype=U; self.calls[name]=fn
        self.free=self.lib.sa_node_plugin_free_buffer
        self.free.argtypes=[P,N];self.free.restype=U
    def rc(self,name,*args):
        self.called.add(name)
        return self.calls[name](*args)
    def ok(self,name,*args):
        code=self.rc(name,*args)
        assert code==0,(name,code)
    def owned(self,ptr,n):
        assert ptr.value and 0<n.value<65536
        try:
            return json.loads(C.string_at(ptr,n.value))
        finally:
            assert self.free(ptr,n)==0
            self.freed+=1
    def version(self):
        p,n=P(),N()
        self.ok("version_json",ref(p),ref(n))
        return self.owned(p,n)["sqlite"]
    @contextlib.contextmanager
    def db(self,path):
        h=P(); data=os.fsencode(path)
        self.ok("open",data,len(data),ref(h));assert h.value
        try:yield h
        finally:self.ok("close",h)
    def exec(self,h,sql):
        b=sql.encode();self.ok("exec",h,b,len(b))
    @contextlib.contextmanager
    def statement(self,h,sql):
        s=P();b=sql.encode();self.ok("prepare",h,b,len(b),ref(s));assert s.value
        try:yield s
        finally:self.ok("finalize",s)
    def step(self,s):
        ready,ptr,n=U(9),P(),N(99)
        code=self.rc("step_json",s,ref(ready),ref(ptr),ref(n))
        if code: return ("error",code)
        if ready.value==0:
            assert not ptr.value and n.value==0
            return ("done",None)
        assert ready.value==1
        return ("row",self.owned(ptr,n))
    def done(self,s):
        assert self.step(s)==("done",None)
    def all(self,s):
        rows=[]
        while len(rows)<100:
            tag,v=self.step(s)
            if tag=="done": return rows
            assert tag=="row"
            rows.append(v)
        raise AssertionError("unexpected row count")

def node_reference(node,where):
    # One relative business schema; references are owned only by this private test.
    ids=(62401,62402,62403); amounts=(-495,-495,725)
    records=[{"ID":k,"CENTS":v} for k,v in zip(ids,amounts)]
    filename=where/"node-reference.db"
    with node.db(filename) as db:
        node.exec(db,"PRAGMA journal_mode=WAL");node.exec(db,"PRAGMA synchronous=FULL")
        node.exec(db,"CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
        with node.statement(db,"PRAGMA journal_mode") as s: assert node.all(s)==[{"journal_mode":"wal"}]
        with node.statement(db,"PRAGMA synchronous") as s: assert node.all(s)==[{"synchronous":2}]
        with node.statement(db,"INSERT INTO Orders_2026(CENTS,ID) VALUES(?1,?2)") as s:
            node.exec(db,"BEGIN")
            node.ok("bind_int",s,1,amounts[0]);node.ok("bind_int",s,2,ids[0]);node.done(s)
            node.ok("reset",s);node.ok("bind_int",s,2,ids[1]);node.done(s) # unchanged amount retained
            changed,rowid=N(),I()
            node.ok("changes",db,ref(changed));node.ok("last_insert_rowid",db,ref(rowid))
            assert (changed.value,rowid.value)==(1,ids[1])
            node.exec(db,"COMMIT")
            node.ok("reset",s);node.ok("clear_bindings",s)
            node.ok("bind_int",s,1,amounts[2]);node.ok("bind_int",s,2,ids[2]);node.done(s)
            node.ok("reset",s)
            # Legitimate duplicate ID must not create a second order.
            node.ok("bind_int",s,1,330);node.ok("bind_int",s,2,ids[0])
            assert node.step(s)[0]=="error"
        node.exec(db,"BEGIN")
        with node.statement(db,"INSERT INTO Orders_2026 VALUES(?1,?2)") as s:
            node.ok("bind_int",s,1,62404);node.ok("bind_int",s,2,42);node.done(s)
        node.exec(db,"ROLLBACK")
        with node.statement(db,"SELECT ID,CENTS FROM Orders_2026 WHERE ID=?1") as s:
            node.ok("bind_int",s,1,ids[0]);assert node.all(s)==[records[0]]
            node.ok("reset",s);assert node.all(s)==[records[0]]
            node.ok("reset",s);node.ok("clear_bindings",s);assert node.all(s)==[]
            node.ok("reset",s);node.ok("bind_int",s,1,62404);assert node.all(s)==[]
        with node.statement(db,"SELECT ID FROM Orders_2026 WHERE CENTS=?1 ORDER BY ID") as s:
            node.ok("bind_int",s,1,-495)
            assert node.step(s)==("row",{"ID":ids[0]})
            node.ok("clear_bindings",s)
            assert node.step(s)==("row",{"ID":ids[1]})
            node.done(s);node.done(s) # automatic fresh execution, now with NULL
            assert node.rc("bind_int",s,1,-495)!=0 # explicit reset before rebinding
            node.ok("reset",s);node.ok("bind_int",s,1,-495)
            assert node.all(s)==[{"ID":ids[0]},{"ID":ids[1]}]
            assert node.step(s)==("row",{"ID":ids[0]}) # read-only restart after DONE
        with node.statement(db,"SELECT ?1 AS label, ?2 AS cents, ?3 AS ratio, ?4 AS sample, ?5 AS absent") as s:
            label="普通订单".encode();blob=b"order-v1"
            node.ok("bind_text",s,1,label,len(label));node.ok("bind_int",s,2,-495)
            node.ok("bind_double",s,3,1.25);node.ok("bind_blob",s,4,blob,len(blob));node.ok("bind_null",s,5)
            row={"label":"普通订单","cents":-495,"ratio":1.25,"sample":base64.b64encode(blob).decode(),"absent":None}
            assert node.all(s)==[row]
            node.ok("reset",s);assert node.all(s)==[row]
            node.ok("reset",s);node.ok("clear_bindings",s);assert node.all(s)==[{k:None for k in row}]
    with node.db(filename) as db:
        with node.statement(db,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as s:
            assert node.all(s)==records
    return records

def check_managed(host,home,where,expected):
    name="Orders_2026";env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
    def flags(leaves,kind="read"):return [f"--allow-{kind}=$PROJECT/{name}{v}" for v in leaves]
    def call(args,ok=True):
        r=subprocess.run([str(host),"db",*args],cwd=where,env=env,capture_output=True,text=True,timeout=20)
        if ok:assert r.returncode==0 and not r.stderr,(r.returncode,r.stdout,r.stderr)
        else:assert r.returncode==1 and not r.stdout and "declared unique order key already exists" in r.stderr.lower(),r
        return r.stdout
    (where/(name+".sadb-schema")).write_text("#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
    read=flags([".sadb-schema",".meta",".wal",".epoch",".meta.2",".tx.1.pending",".tx.1.commit",".tx.2.pending",".tx.2.commit"])
    new_entries=[".write.lock",".sai",".meta.0",".idx.u64.0.1.dat",".meta.1",".manifest"]
    out=flags(new_entries,"write")+flags(new_entries,"create")
    assert "publication: confirmed" in call(["create",name+".sadb-schema","--unique-u64=ID",*read,*out])
    view=flags([".manifest",".meta.1",".meta",".meta.2",".tx.2.pending",".tx.2.commit",".write.lock",".wal"])
    write=view+flags([".epoch",".idx.u64.0.1.dat"])+flags([".write.lock",".wal",".epoch"],"write")+flags([".wal",".epoch"],"create")
    sql="INSERT INTO Orders_2026(CENTS,ID) VALUES(?1,?2)"
    def binds(rows):return [f"--bind-i64={v}" for row in rows for v in (row["CENTS"],row["ID"])]
    a=call(["insert-batch",name,sql,"--rows=2",*binds(expected[:2]),"--require-unique-u64=ID",*write])
    assert a=="publication: confirmed\ninserted: 2\nrows: 2\nepoch: 2\n",a
    b=call(["insert",name,sql,*binds(expected[2:]),"--require-unique-u64=ID",*write])
    assert b=="publication: confirmed\nrows: 3\nepoch: 3\n",b
    call(["insert",name,sql,"--bind-i64=330","--bind-i64=62401","--require-unique-u64=ID",*write],False)
    result=[]
    for k in [*(r["ID"] for r in expected),62404]:
        row=json.loads(call(["select",name,"--current","SELECT ID,CENTS FROM Orders_2026 WHERE ID=?1",f"--bind-i64={k}",*view]))
        assert (row["epoch"],row["view"],row["columns"])==(3,"current-locked",["ID","CENTS"])
        result += [dict(zip(row["columns"],r,strict=True)) for r in row["rows"]]
    assert result==expected
    return result

def main():
    p=argparse.ArgumentParser();p.add_argument("node",type=Path);p.add_argument("host",type=Path)
    p.add_argument("plugins",type=Path);p.add_argument("work",type=Path);a=p.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires Linux, assertions and normal sync")
    lib,host,home,work=(v.resolve(strict=True) for v in (a.node,a.host,a.plugins,a.work))
    assert not sqlite_dsos() and "sqlite3" not in sys.modules
    compiled=Node(lib)
    assert not sqlite_dsos(),"use a fresh interpreter; Node test must observe first load"
    version=compiled.version()
    mapped=sqlite_dsos();assert len(mapped)==1,mapped
    provider=next(iter(mapped))
    with tempfile.TemporaryDirectory(dir=work,prefix="owned-shipped-abi-") as t:
        n,m=Path(t)/"reference",Path(t)/"managed";n.mkdir();m.mkdir()
        rows=node_reference(compiled,n);managed=check_managed(host,home,m,rows)
    print(json.dumps({"node_sha256":sha(lib),"sqlite_loaded_on_first_node_call":True,
        "sqlite_dso":provider.name,"sqlite_dso_sha256":sha(provider),"sqlite_version":version,"node_sqlite_exports_executed":sorted(compiled.called),
        "owned_json_buffers_released":compiled.freed,"scoped_db_sha256":sha(home/"installed/db/current/libdb.so"),
        "scoped_host_sha256":sha(host),"matching_complete_order_rows":managed,
        "node_rollback_missing_id":62404,"node_prepared_reset_preserves":True,"node_clear_preserves_statement_sets_NULL":True,
        "node_reopened":True,"node_clear_mid_cursor_retains_current_rows":True,"node_readonly_step_after_DONE_reexecutes":True,"managed_comparison":"unique typed batch + single and current point reads; no statement ABI adapter",
        "shipped_default_changed":False},sort_keys=True,ensure_ascii=False))
if __name__=="__main__":main()
