"""Authorized local orders across managed, native and managed writers; no real user DBs."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
from check_cross_process_order_snapshots import Native, Info
from check_current_native_overlay import objects, layout
from check_retained_statement_abi import common, run_current
from check_shipped_statement_abi import Node, check_managed, sha, sqlite_dsos
from check_bound_native_transaction import query

T="Orders_2026"
original=[(r["ID"],r["CENTS"]) for r in common]+[(62571,-910),(62572,345)]
later=[(62781,-750),(62782,250),(62783,640),(62784,-556)]

def seed(host,home,root):
    so=home/"installed/db/current/libdb.so"
    assert not sqlite_dsos() and check_managed(host,home,root,common)==common
    d=Native(so,root);lib=C.CDLL(str(so));U=C.c_uint64;I=C.c_int64;P=C.c_void_p
    stage=lib.sa_db_tx_stage_bound_i64;stage.argtypes=[P,P,U,C.POINTER(I),U,C.POINTER(U)];stage.restype=C.c_uint32
    tx=P();assert d.begin(*d.addr,C.byref(tx))==0 and tx.value and layout(root)[:2]==(0,1)
    for i,(k,v) in enumerate(original[3:]):
        args=(I*2)(v,k);n=U();q=query.encode()
        assert stage(tx,q,len(q),args,2,C.byref(n))==0 and n.value==4+i
    receipt=Info();assert d.commit(tx,C.byref(receipt))==0 and [receipt.rows,receipt.epoch]==[5,4]
    assert layout(root)==(5,4,230)

def request(host,home,root,rows,skip_col=None):
    mf=json.loads((root/(T+".manifest")).read_bytes());e=mf["epoch"];md=json.loads((root/mf["meta_path"]).read_bytes())
    reads=[T+x for x in (".manifest",f".meta.{e}",".meta",f".meta.{e+1}",f".tx.{e+1}.pending",f".tx.{e+1}.commit",".write.lock",".wal",".epoch")]
    for seg in md["segments"]:reads.extend(f["path"] for col,f in enumerate(seg["files"]) if col!=skip_col)
    reads.extend(ix["path"] for ix in md["indexes"])
    writes=[T+x for x in (".write.lock",".wal",".epoch")]
    cmd=[str(host),"db","insert" if len(rows)==1 else "insert-batch",T,query]
    if len(rows)!=1:cmd.append("--rows="+str(len(rows)))
    cmd.extend(f"--bind-i64={v}" for key,cents in rows for v in (cents,key))
    cmd+=["--require-unique-u64=ID",*["--allow-read=$PROJECT/"+x for x in reads],*["--allow-write=$PROJECT/"+x for x in writes]]
    return cmd,dict(cwd=root,env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")},text=True)

def run(host,home,root,rows,denied=None,skip_col=None):
    before=objects(root);cmd,opts=request(host,home,root,rows,skip_col);r=subprocess.run(cmd,**opts,capture_output=True,timeout=20)
    if denied is not None:
        assert r.returncode==1 and not r.stdout and r.stderr and objects(root)==before,(denied,r,layout(root))
        if denied=="constraint":
            expected="declared unique order key already exists" if len(rows)==1 else "whole batch was not published: conflicting declared order key"
            assert expected in r.stderr.lower(),r
        elif denied=="authority":assert "denied" in r.stderr.lower() or "permission" in r.stderr.lower(),r
        return r.stderr.splitlines()[0]
    assert r.returncode==0 and not r.stderr and "publication: confirmed" in r.stdout,(r,layout(root))
    return r.stdout

def native(host,home,oldhost,oldhome,root):
    seed(host,home,root);before=objects(root);so=home/"installed/db/current/libdb.so"
    assert run_current(host,home,root,62572)["rows"]==[[62572,345]]
    assert not run_current(host,home,root,62781)["rows"]
    prior_host=run(oldhost,home,root,[later[0]],"old host")
    prior_plugin=run(host,oldhome,root,[later[0]],"old plugin")
    authority=run(host,home,root,[later[0]],"authority",skip_col=1)
    published=run(host,home,root,[original[0]],"constraint")
    assert objects(root)==before
    with tempfile.TemporaryDirectory(dir=root.parent,prefix="owned-repriced-order-") as td:
        changed=Path(td)/"orders";shutil.copytree(root,changed)
        d=Native(so,changed);lib=C.CDLL(str(so));P=C.c_void_p;U=C.c_uint64
        tx=P();assert d.begin(*d.addr,C.byref(tx))==0
        update=lib.sa_db_tx_update_row_u64_key;update.argtypes=[P,U,U,P,U,C.POINTER(Info)];update.restype=C.c_uint32
        data=struct.pack("<Qq",62401,115);ack=Info()
        assert update(tx,0,62401,data,len(data),C.byref(ack))==0 and d.commit(tx,C.byref(ack))==0
        assert (ack.rows,ack.epoch)==(5,5) and layout(changed)==(5,5,230)
        corrected=run(host,home,changed,[later[0]],"different actual historical amount")
    first=run(host,home,root,[later[0]]);assert "rows: 6\nepoch: 5" in first
    assert run_current(host,home,root,62781)["rows"]==[[62781,-750]]
    duplicate=run(host,home,root,[later[1],later[0]],"constraint")
    frame=run(host,home,root,[(62785,9),(62785,9)],"constraint")
    second=run(host,home,root,later[1:3]);assert "rows: 8\nepoch: 6" in second
    pair=[request(host,home,root,[later[3]]) for _ in range(2)]
    children=[subprocess.Popen(cmd,**opts,stdout=subprocess.PIPE,stderr=subprocess.PIPE) for cmd,opts in pair]
    try:ans=[(proc.communicate(timeout=20),proc.returncode) for proc in children]
    finally:
        for proc in children:
            if proc.poll() is None:proc.terminate();proc.wait(timeout=10)
    assert sorted(code for _,code in ans)==[0,1],ans
    success=next(io for io,c in ans if c==0);losing=next(io for io,c in ans if c==1)
    assert "rows: 9\nepoch: 7" in success[0] and not success[1]
    assert not losing[0] and any(tag in losing[1].lower() for tag in ("declared unique order key already exists","another writer holds the table","refresh the table state")),losing
    after=objects(root);found=[]
    for k,_ in original+later+[(62785,9)]:
        read=run_current(host,home,root,k);assert read["view"]=="current-locked" and read["epoch"]==7
        found+=read["rows"]
    assert found==[list(row) for row in original+later]
    assert objects(root)==after and layout(root)[:2]==(5,4) and not sqlite_dsos()
    return {"final":found,"confirmed_managed_rows_epochs":[[6,5],[8,6],[9,7]],"physical_after":layout(root),"before":[5,4,230],
            "old_host":prior_host,"old_plugin":prior_plugin,"missing_non_key_grant":authority,"different_historical_amount":corrected,
            "existing_physical_key":published,"existing_live_key_in_batch":duplicate,"within_batch_key":frame,
            "same_key_two_processes":[0,1],"second_process_outcome":losing[1].splitlines()[0],"fresh_no_match_for_rejected_row":True,
            "refusals_changed_no_files":True,"native_sqlite_mapped":False}
def oracle(node,root):
    app=Node(node)
    with app.db(root/"node.db") as db:
        app.exec(db,"PRAGMA journal_mode=WAL");app.exec(db,"PRAGMA synchronous=FULL")
        app.exec(db,"CREATE TABLE Orders_2026(ID INTEGER PRIMARY KEY,CENTS INTEGER NOT NULL)")
        for chunk in (original[:2],original[2:3],original[3:],later[:1],later[1:3],later[3:]):
            app.exec(db,"BEGIN")
            for k,v in chunk:
                with app.statement(db,query) as st:
                    app.ok("bind_int",st,1,v);app.ok("bind_int",st,2,k);app.done(st)
            app.exec(db,"COMMIT")
    with app.db(root/"node.db") as db:
        with app.statement(db,"SELECT ID,CENTS FROM Orders_2026 ORDER BY ID") as st:
            result=[[row["ID"],row["CENTS"]] for row in app.all(st)]
    return {"final":result,"version":app.version(),"scope":"independent clean durable order-state oracle, not the contention experiment"}
def main():
    parser=argparse.ArgumentParser()
    for name in ("host","home","previous_host","previous_home","node","work"):parser.add_argument(name,type=Path)
    parser.add_argument("--role",choices=("managed","node"));a=parser.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("ordinary durable Linux tests required")
    h,d,oh,od,n,w=[getattr(a,k).resolve(strict=True) for k in ("host","home","previous_host","previous_home","node","work")]
    if a.role:print(json.dumps(oracle(n,w) if a.role=="node" else native(h,d,oh,od,w),sort_keys=True));return
    with tempfile.TemporaryDirectory(dir=w,prefix="owned-writer-lineage-") as tmp:
        result={}
        for role in ("managed","node"):
            project=Path(tmp)/role;project.mkdir()
            result[role]=json.loads(subprocess.check_output([sys.executable,__file__,str(h),str(d),str(oh),str(od),str(n),str(project),"--role",role],text=True,timeout=85))
    assert result["node"]["final"]==result["managed"]["final"]
    print(json.dumps(dict(result,host_sha256=sha(h),db_sha256=sha(d/"installed/db/current/libdb.so"),old_host_sha256=sha(oh),old_db_sha256=sha(od/"installed/db/current/libdb.so"),node_sha256=sha(n),hardware_power_loss_test=False,production_changes=False),sort_keys=True))
if __name__=="__main__":main()
