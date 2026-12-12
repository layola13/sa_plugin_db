"""Actual ordinary Linux order constraint: reject one row now; keep its transaction alive."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from check_bound_native_transaction import query
from check_shipped_statement_abi import Node,check_managed,sha,sqlite_dsos
from check_cross_process_order_snapshots import Native,Info
from check_retained_statement_abi import common,run_current
P,N,U,I=C.c_void_p,C.c_uint64,C.c_uint32,C.c_int64
ref=C.byref
def inspect_root(r):
    sf=r/"Orders_2026.manifest";m=json.loads(sf.read_text());meta=json.loads((r/m["meta_path"]).read_text())
    w=r/"Orders_2026.wal"
    return [meta["row_count"],m["epoch"],w.stat().st_size if w.exists() else 0]
def files(r):return {f.name:(sha(f),f.stat().st_mtime_ns) for f in r.iterdir() if f.is_file()}
def native(so,host,home,r):
    assert not sqlite_dsos() and check_managed(host,home,r,common)==common
    a=Native(so,r);lib=C.CDLL(str(so));fn=lib.sa_db_tx_stage_unique_i64
    fn.argtypes=[P,P,N,C.POINTER(I),N,P,N,C.POINTER(N)];fn.restype=U
    rollback=lib.sa_db_tx_rollback;rollback.argtypes=[P];rollback.restype=U
    q=query.encode()
    def start():
        tx=P();assert a.begin(*a.addr,ref(tx))==0 and tx.value;return tx
    def put(tx,k,v,rc,count,key=b"ID"):
        b=(I*2)(v,k);n=N(777)
        code=fn(tx,q,len(q),b,2,key,len(key),ref(n))
        assert (code,n.value)==(rc,count),(k,v,(code,n.value),(rc,count),inspect_root(r))
    def commit(tx,count,epoch):
        out=Info();assert a.commit(tx,ref(out))==0 and [out.rows,out.epoch]==[count,epoch]
    def present(ids):
        got=[]
        for k in ids:got+=run_current(host,home,r,k)["rows"]
        return sorted(got)
    ids=[row["ID"] for row in common]+[62601,62602,62603,62604,62605]
    original=sorted([[z["ID"],z["CENTS"]] for z in common])
    before=inspect_root(r);assert before[0:2]==[0,1] and before[2]>0
    tx=start();inside=inspect_root(r)
    assert inside==before,"first transaction must actually exercise committed WAL before checkpoint"
    pristine=files(r)
    put(tx,62401,42,9,0) # committed in not-yet-checkpointed WAL
    put(tx,62601,-870,0,4)
    put(tx,62601,10,9,0) # sibling proposed in this transaction
    put(tx,62602,850,2,0,key=b"CENTS")
    put(tx,62602,850,0,5)
    assert files(r)==pristine
    commit(tx,5,4)
    after_first=sorted(original+[[62601,-870],[62602,850]])
    assert present(ids)==after_first
    with a.reader():pass # independent normal open materializes a stable checkpoint
    after=inspect_root(r);assert after[:2]==[5,4]
    tx=start();disk_before=files(r)
    put(tx,62603,33,0,6)
    put(tx,62601,20,9,0) # actual hashed on-disk key column
    put(tx,62604,44,0,7);assert files(r)==disk_before
    commit(tx,7,5)
    final=sorted(after_first+[[62603,33],[62604,44]])
    assert present(ids)==final
    tx=start();put(tx,62605,55,0,8);put(tx,62604,99,9,0);assert rollback(tx)==0
    assert present(ids)==final
    with a.reader():pass
    assert inspect_root(r)[:2]==[7,5] and not sqlite_dsos()
    # Separate new owned DB, reversed physical schema. The real key column is
    # now index 1; amounts must not accidentally take the uniqueness role.
    with tempfile.TemporaryDirectory(dir=r,prefix="other-layout-") as tmp:
        alt=Path(tmp);name="Orders_2026"
        (alt/(name+".sadb-schema")).write_text("#def MAX_ROWS = 64\n#def COL_CENTS_STRIDE = 8 // i64\n#def COL_ID_STRIDE = 8 // u64\n")
        env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
        rd=[".sadb-schema",".meta",".wal",".epoch",".meta.2",".tx.1.pending",".tx.1.commit",".tx.2.pending",".tx.2.commit"]
        wr=[".write.lock",".sai",".meta.0",".idx.u64.1.1.dat",".meta.1",".manifest"]
        out=subprocess.run([str(host),"db","create",name+".sadb-schema","--unique-u64=ID",
            *["--allow-read=$PROJECT/"+name+v for v in rd],*["--allow-"+op+"=$PROJECT/"+name+v for op in ("write","create") for v in wr]],
            cwd=alt,env=env,text=True,capture_output=True,timeout=20,check=True)
        assert "publication: confirmed" in out.stdout and not out.stderr
        alternate=Native(so,alt);xt=P();assert alternate.begin(*alternate.addr,ref(xt))==0
        put(xt,63601,-22,0,1);put(xt,63602,-22,0,2);put(xt,63601,99,9,0);commit(xt,2,2)
        with alternate.reader():pass
        xt=P();assert alternate.begin(*alternate.addr,ref(xt))==0
        put(xt,63602,99,9,0,key=b"id");put(xt,63603,5,0,3);commit(xt,3,3)
        alt_rows=[run_current(host,home,alt,k)["rows"] for k in (63601,63602,63603)]
        assert alt_rows==[[[63601,-22]],[[63602,-22]],[[63603,5]]]
    return {"second_physical_key_rows":alt_rows,"after_first":after_first,"final":final,"precheckpoint_disk_rows_epoch_wal_bytes":before,"postcheckpoint_rows_epoch":after[:2],
            "same_row_error_did_not_abort_transaction":True,"refusal_and_staging_before_commit_changed_no_files":True,
            "duplicate_in_committed_wal":True,"duplicate_within_transaction":True,"duplicate_in_checkpointed_rows":True,
            "other_declared_label_refused":True,"explicit_rollback_removed_new_sibling":True,"sqlite_mapped":False}
def node(so,r):
    n=Node(so);ver=n.version()
    with n.db(r/"node.db") as d:
        n.exec(d,"PRAGMA journal_mode=WAL");n.exec(d,"PRAGMA synchronous=FULL")
        n.exec(d,"CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
        def put(k,v,good):
            with n.statement(d,query) as q:
                n.ok("bind_int",q,1,v);n.ok("bind_int",q,2,k)
                if good:n.done(q)
                else:assert n.step(q)[0]=="error"
        def read():
            with n.statement(d,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as q:return [[x["ID"],x["CENTS"]] for x in n.all(q)]
        for v in common:put(v["ID"],v["CENTS"],True)
        n.exec(d,"BEGIN");put(62401,42,False);put(62601,-870,True);put(62601,10,False);put(62602,850,True);n.exec(d,"COMMIT")
        first=read()
        n.exec(d,"BEGIN");put(62603,33,True);put(62601,20,False);put(62604,44,True);n.exec(d,"COMMIT")
        n.exec(d,"BEGIN");put(62605,55,True);put(62604,99,False);n.exec(d,"ROLLBACK")
    with n.db(r/"node.db") as d:
        with n.statement(d,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as q: fin=[[x["ID"],x["CENTS"]] for x in n.all(q)]
    return {"after_first":first,"final":fin,"sqlite":ver,"error_at_step_and_transaction_kept_live":True}
def main():
    p=argparse.ArgumentParser()
    for k in ("host","home","realnode","work"):p.add_argument(k,type=Path)
    p.add_argument("--role",choices=("native","node"));p.add_argument("--sa-caller",type=Path);a=p.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("ordinary Linux durable checks required")
    h,home,n,w=[getattr(a,k).resolve(strict=True) for k in ("host","home","realnode","work")]
    so=home/"installed/db/current/libdb.so"
    if a.role:
        print(json.dumps(native(so,h,home,w) if a.role=="native" else node(n,w),sort_keys=True));return
    with tempfile.TemporaryDirectory(dir=w,prefix="owned-immediate-key-") as d:
        values={}
        for role in ("native","node"):
            r=Path(d)/role;r.mkdir()
            values[role]=json.loads(subprocess.check_output([sys.executable,__file__,str(h),str(home),str(n),str(r),"--role",role],text=True,timeout=75))
    for field in ("after_first","final"):assert values['native'][field]==values['node'][field]
    caller_path=a.sa_caller.resolve(strict=True) if a.sa_caller else None
    facade=None
    if caller_path:
        with tempfile.TemporaryDirectory(dir=w,prefix="owned-sa-order-client-") as wd:
            outer=Path(wd);project=outer/"owned-sa-unique-order-fixture-v1";project.mkdir()
            assert check_managed(h,home,project,common)==common
            answer=subprocess.run([str(caller_path)],cwd=outer,capture_output=True,text=True,timeout=20)
            assert (answer.returncode,answer.stdout,answer.stderr)==(0,"",""),answer
            found=[run_current(h,home,project,k) for k in (62401,62402,62403,62701,62702)]
            expect=[[x["ID"],x["CENTS"]] for x in common]+[[62701,-275],[62702,525]]
            assert all(x["epoch"]==4 for x in found) and [x["rows"] for x in found]==[[row] for row in expect]
            facade={"sha256":sha(caller_path),"exit":0,"fresh_complete_rows":expect,"epoch":4}
    print(json.dumps({"sa_facade_executed":facade,"installed_db_sha256":sha(so),"host_sha256":sha(h),"node_sha256":sha(n),"only_linux_append_and_declared_u64":True,**values},sort_keys=True))
if __name__=="__main__":main()
