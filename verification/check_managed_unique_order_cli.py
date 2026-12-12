"""Ordinary managed order writes, fresh reads and a DECLARED u64 key. Private data only."""
import argparse
import concurrent.futures
import contextlib
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
from owned_project_state import snapshot
import sqlite3
import subprocess
import sys
import tempfile

from check_cross_process_order_snapshots import Native, Snapshot

p=argparse.ArgumentParser()
for n in ("host","plugins","library","work"):p.add_argument(n,type=Path)
p.add_argument("--previous-host",type=Path)
p.add_argument("--managed-create",action="store_true");p.add_argument("--previous-create-host",type=Path)
p.add_argument("--atomic-batch",action="store_true");p.add_argument("--previous-batch-host",type=Path)
args=p.parse_args()
if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
    raise SystemExit("requires ordinary Linux durability and enabled checks")
host,home,library,work=(getattr(args,k).resolve(strict=True) for k in ("host","plugins","library","work"))
old=args.previous_host.resolve(strict=True) if args.previous_host else None
t="Orders_2026"
env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
def sha(f):
    with f.open("rb") as s:return hashlib.file_digest(s,"sha256").hexdigest()
assert sha(library)==sha(home/"installed/db/current/libdb.so")
def flags(names,kind="read"):
    return [f"--allow-{kind}=$PROJECT/{n}" for n in names]
def run(root,argv,binary=host):
    return subprocess.run([str(binary),"db",*argv],cwd=root,env=env,capture_output=True,text=True,timeout=25)
def durable(root):
    return {f.name:(sha(f),f.stat().st_mtime_ns) for f in root.iterdir() if f.is_file()}
def ctl(root):
    m=json.loads((root/(t+".manifest")).read_bytes()); data=json.loads((root/m["meta_path"]).read_bytes())
    assert m["epoch"]==data["epoch"]
    return m,data
def grants(root):
    m,data=ctl(root);ep=m["epoch"]
    refs=[t+x for x in (".manifest",f".meta.{ep}",".meta",f".meta.{ep+1}",f".tx.{ep+1}.pending",f".tx.{ep+1}.commit",".write.lock",".wal")]
    reads=flags(refs)
    writes=reads+flags([t+".epoch"])+flags([t+x for x in (".write.lock",".wal",".epoch")],"write")+flags([t+".wal",t+".epoch"],"create")
    keys=[];remaining=[]
    for ix in data["indexes"]:keys+=flags([ix["path"]])
    for s in data["segments"]:
        keys+=flags([s["files"][0]["path"]]);remaining+=flags([s["files"][1]["path"]])
    return reads+[k for k in keys if ".col" in k]+remaining,writes+keys,keys
def one(root,k,v,g,binary=host,key="ID"):
    return run(root,["insert",t,"INSERT INTO Orders_2026(CENTS,ID) VALUES (?1,?2)",
                     "--bind-i64="+str(v),"--bind-i64="+str(k),"--require-unique-u64="+key,*g],binary)
def refused(root,action,reason):
    before=snapshot(root);r=action()
    assert r.returncode==1 and not r.stdout and reason in r.stderr.lower(),(r.returncode,r.stdout,r.stderr,reason)
    assert snapshot(root)==before
def ack(r):
    assert r.returncode==0 and not r.stderr,(r.returncode,r.stdout,r.stderr)
    d=dict(s.split(": ",1) for s in r.stdout.strip().splitlines())
    assert set(d)=={"publication","rows","epoch"} and d["publication"]=="confirmed"
    return int(d["rows"]),int(d["epoch"])
def observed(root,k,g,expected_epoch,current=True):
    before=durable(root);r=run(root,["select",t,"--current" if current else "--checkpointed",
        "SELECT ID,CENTS FROM orders_2026 WHERE id=?1","--bind-i64="+str(k),*g])
    assert r.returncode==0 and not r.stderr,(r.returncode,r.stdout,r.stderr)
    d=json.loads(r.stdout)
    assert (d["view"],d["wal_tip"],d["epoch"],d["columns"])==(
        "current-locked" if current else "checkpointed-manifest","read" if current else "not-read",expected_epoch,["ID","CENTS"])
    assert durable(root)==before
    return [tuple(pair) for pair in d["rows"]]
def native(root,role):
    cmd=[sys.executable,str(Path(__file__).with_name("check_managed_insert_cli.py")),str(host),str(home),str(library),str(root),"--role",role]
    return json.loads(subprocess.check_output(cmd,text=True,timeout=25))
def fresh_permits(col=0):
    controls=[t+v for v in (".sadb-schema",".meta",".wal",".epoch",".meta.2",".tx.1.pending",".tx.1.commit",".tx.2.pending",".tx.2.commit")]
    outputs=[t+v for v in (".write.lock",".sai",".meta.0",f".idx.u64.{col}.1.dat",".meta.1",".manifest")]
    return controls,outputs
if args.atomic_batch:
    from check_managed_order_batch import verify_batch
    out=verify_batch(t=t,host=host,work=work,library=library,previous=args.previous_batch_host.resolve(strict=True) if args.previous_batch_host else None,
        catalog=fresh_permits,flags=flags,run=run,grants=grants,refused=refused,observed=observed,native=native,ctl=ctl)
    print(json.dumps({"host_sha256":sha(host),"installed_sha256":sha(library),**out},sort_keys=True))
    sys.exit(0)
with tempfile.TemporaryDirectory(dir=work,prefix="owned-managed-unique-") as wd,contextlib.ExitStack() as stack:
    root=Path(wd);(root/(t+".sadb-schema")).write_text("#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
    missing_ddl=0;creators=0
    if args.managed_create:
        controls,outputs=fresh_permits()
        permits=flags(controls)+flags(outputs,"write")+flags(outputs,"create")
        def create(perm,key="ID",binary=host):
            return run(root,["create",t+".sadb-schema","--unique-u64="+key,*perm],binary)
        assert len(permits)==21
        for i in range(len(permits)):
            refused(root,lambda i=i:create(permits[:i]+permits[i+1:]),"access denied");missing_ddl+=1
        refused(root,lambda:create(permits,"CENTS"),"operation is not implemented")
        if args.previous_create_host:
            refused(root,lambda:create(permits,binary=args.previous_create_host.resolve(strict=True)),"does not support object-bound unique table creation")
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            builds=list(pool.map(lambda _:create(permits),range(2)))
        for r in builds:
            if r.returncode==0:
                assert r.stderr=="" and r.stdout==f"table: {t}\nrows: 0\nepoch: 1\nunique-u64: ID\npublication: confirmed\n";creators+=1
            else:assert r.returncode==1 and not r.stdout and "already exists" in r.stderr.lower(),r
        assert creators==1
        assert {f.name for f in root.iterdir()}=={t+".sadb-schema",*outputs}
        m,md=ctl(root);assert m["epoch"]==1 and md["row_count"]==0 and len(md["indexes"])==1
        ix=md["indexes"][0];assert ix["kind"]=="u64" and ix["unique"] and ix["column_index"]==0
        assert ix["sha256"]==sha(root/ix["path"]) and ix["bytes"]==0
        refused(root,lambda:create(permits),"already exists")
    else:
        sr=flags([t+n for n in (".sadb-schema",".meta",".wal")]);sw=flags([t+n for n in (".write.lock",".sai",".meta.0",".manifest")],"write")
        r=run(root,["create",t+".sadb-schema",*sr,*sw,*(v.replace("--allow-write=", "--allow-create=") for v in sw)]);assert r.returncode==0 and "publication: confirmed" in r.stdout
        _,g,_=grants(root)
        refused(root,lambda:one(root,62401,-495,g),"unsupported managed insert")
        # Separate regression lane: previously predeclared native index. The
        # managed-create lane above uses no native schema/index-changing call.
        assert native(root,"index")=={"epoch":1,"rows":0}
    rd,wr,keygrants=grants(root);assert len(keygrants)==1
    refused(root,lambda:one(root,62401,-495,[f for f in wr if f!=keygrants[0]]),"access denied")
    refused(root,lambda:one(root,62401,-495,wr,key="CENTS"),"unsupported managed insert")
    for entry in flags([t+".wal",t+".epoch"],"create"):
        refused(root,lambda:one(root,62401,-495,[v for v in wr if v!=entry]),"access denied")
    if old:refused(root,lambda:one(root,62401,-495,wr,old),"does not support object-bound unique insert")
    trusted=Native(library,root);h=stack.enter_context(trusted.reader())
    def held():
        meta=Snapshot();assert trusted.meta(h,C.byref(meta))==0;return meta.rows,meta.epoch
    assert held()==(0,1)
    oracle=sqlite3.connect(":memory:");oracle.execute("CREATE TABLE orders(id INTEGER PRIMARY KEY,cents INTEGER NOT NULL)")
    # The fixture records the successful low-level receipt for the oracle, but
    # deliberately doesn't give it to the caller performing reconciliation.
    receipt=ack(one(root,62401,-495,wr));assert receipt==(1,2)
    oracle.execute("INSERT INTO orders VALUES (?,?)",(62401,-495))
    def reconcile(order,expected,ep):
        got=observed(root,order,rd,ep);assert got==oracle.execute("SELECT id,cents FROM orders WHERE id=?",(order,)).fetchall()
        if not got:return "unresolved_no_replay"
        assert len(got)==1
        return "confirmed_by_key_and_amount" if got[0]==(order,expected) else "conflict_stop"
    assert ctl(root)[0]["epoch"]==1 and observed(root,62401,rd,1,current=False)==[] and held()==(0,1)
    decisions=[reconcile(62401,-495,2),reconcile(62401,-495,2),reconcile(62401,725,2),reconcile(62402,725,2)]
    assert decisions==["confirmed_by_key_and_amount"]*2+["conflict_stop","unresolved_no_replay"]
    refused(root,lambda:one(root,62401,725,wr),"declared unique order key already exists")
    for nominal in [-495,725]:
        try:oracle.execute("INSERT INTO orders VALUES (?,?)",(62401,nominal))
        except sqlite3.IntegrityError:pass
        else:raise AssertionError("reference did not preserve the unique key")
    assert reconcile(62401,-495,2)=="confirmed_by_key_and_amount"
    # Two independent legitimate submissions use the same distinct business ID.
    # Either can win; an earlier plan may see busy/stale instead of duplicate.
    amounts=[705,-805]
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:dispatch=list(pool.map(lambda v:one(root,62410,v,wr),amounts))
    good=[(v,ack(r)) for v,r in zip(amounts,dispatch) if r.returncode==0]
    bad=[r for r in dispatch if r.returncode!=0]
    assert len(good)==len(bad)==1 and good[0][1]==(2,3) and bad[0].returncode==1 and not bad[0].stdout and "was not published" in bad[0].stderr.lower()
    oracle.execute("INSERT INTO orders VALUES (?,?)",(62410,good[0][0]))
    assert reconcile(62410,good[0][0],3)=="confirmed_by_key_and_amount" and held()==(0,1)
    stack.close()
    fresh=native(root,"read")
    assert fresh["epoch"]==3 and sorted(map(tuple,fresh["rows"]))==oracle.execute("SELECT id,cents FROM orders ORDER BY id").fetchall()
    # After the native checkpoint, the conflict must be detected from the
    # actual persisted index+key columns, not from stale process memory/WAL.
    rd,wr,keygrants=grants(root);assert len(keygrants)>=2 and ctl(root)[0]["epoch"]==3
    for missing in keygrants:refused(root,lambda m=missing:one(root,62401,110,[x for x in wr if x!=m]),"access denied")
    refused(root,lambda:one(root,62401,110,wr),"declared unique order key already exists")
    assert ack(one(root,62500,-900,wr))==(3,4);oracle.execute("INSERT INTO orders VALUES (?,?)",(62500,-900))
    assert reconcile(62500,-900,4)=="confirmed_by_key_and_amount" and reconcile(62410,good[0][0],4)=="confirmed_by_key_and_amount"
    done=native(root,"read");assert done["epoch"]==4 and sorted(map(tuple,done["rows"]))==oracle.execute("SELECT id,cents FROM orders ORDER BY id").fetchall()
    oracle.close()
    second_position=False
    if args.managed_create:
        # Independent table with the same logical query but reversed physical
        # columns. No raw database or index creation in this second case either.
        with tempfile.TemporaryDirectory(dir=work,prefix="owned-key-second-position-") as sd:
            other=Path(sd)
            (other/(t+".sadb-schema")).write_text("#def MAX_ROWS = 4096\n#def COL_CENTS_STRIDE = 8 // i64\n#def COL_ID_STRIDE = 8 // u64\n")
            other_out=[t+v for v in (".write.lock",".sai",".meta.0",".idx.u64.1.1.dat",".meta.1",".manifest")]
            d=run(other,["create",t+".sadb-schema","--unique-u64=id",*flags(controls),*flags(other_out,"write"),*flags(other_out,"create")])
            assert d.returncode==0 and d.stderr=="" and "publication: confirmed" in d.stdout,(d.returncode,d.stdout,d.stderr)
            m,md=ctl(other);assert m["epoch"]==1 and md["indexes"][0]["column_index"]==1
            columns=[c["name"] for c in md["columns"]];assert columns==["CENTS","ID"]
            rd2,wr2,_=grants(other);assert ack(one(other,97001,-140,wr2))==(1,2)
            assert observed(other,97001,rd2,2)==[(97001,-140)]
            refused(other,lambda:one(other,97001,150,wr2),"declared unique order key already exists")
            second_position=True
    print(json.dumps({"host_sha256":sha(host),"installed_sha256":sha(library),"sqlite_oracle":sqlite3.sqlite_version,
      "declaration":"managed create unique u64 on ID" if args.managed_create else "native unique u64 on ID",
      "key_on_second_physical_column":second_position,"missing_individual_ddl_grants_unchanged":missing_ddl,"competing_table_creators_confirmed":creators,
      "previous_creation_host_refused":bool(args.managed_create and args.previous_create_host),"caller_receipt":"withheld_after_success","decisions":decisions,"blind_resubmissions":0,
      "held_native_snapshot_rows_epoch":[0,1],"checkpointed_miss_before_fold":True,"managed_precheckpoint_reconciled":True,
      "definite_duplicate_unchanged":["WAL","checkpointed"],"competing_distinct_amounts_same_id_confirmed":1,
      "missing_postcheckpoint_key_objects_unchanged":len(keygrants),"previous_host_refused":bool(old),
      "final_reference_rows":len(done["rows"]),"final_epoch":done["epoch"],"actual_io_fault":False,"hardware_power_loss_test":False},sort_keys=True))
