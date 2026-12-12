"""Ordinary scoped INSERT on private projects, actual durable native readback and independent SQL oracle."""
import argparse
import concurrent.futures
import contextlib
import ctypes as C
import hashlib
import fcntl
import json
import os
from pathlib import Path
from owned_project_state import snapshot
import sqlite3
import struct
import subprocess
import sys
import tempfile

p=argparse.ArgumentParser()
for n in ("host","plugins","library","work"):p.add_argument(n,type=Path)
p.add_argument("--previous-host",type=Path);p.add_argument("--previous-view-host",type=Path);p.add_argument("--role",choices=("read","index"))
a=p.parse_args()
if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("requires normal Linux durability")
sa,home,lib,work=(x.resolve(strict=True) for x in (a.host,a.plugins,a.library,a.work))
T="Orders_2026"
if a.role:
    dyn=C.CDLL(str(lib));u,b,h=C.c_uint64,C.c_char_p,C.c_void_p;ptr=C.POINTER;o=C.byref
    class Info(C.Structure):_fields_=[(n,u) for n in ("rows","segments","epoch","locked")]
    class Meta(C.Structure):_fields_=[(n,u) for n in ("rows","columns","width","epoch")]
    def fn(n,*types):
        f=getattr(dyn,"sa_db_"+n);f.argtypes=types;f.restype=C.c_uint32;return f
    root=os.fsencode(work);name=T.encode();loc=(root,len(root),name,len(name));pair=(b,u)
    if a.role=="index":
        info=Info();assert fn("create_u64_index",*pair,*pair,u,C.c_uint32,ptr(Info))(*loc,0,1,o(info))==0
        print(json.dumps({"epoch":info.epoch,"rows":info.rows}));sys.exit()
    handle=h();assert fn("open_read_table",*pair,*pair,ptr(h))(*loc,o(handle))==0 and handle.value
    try:
        meta=Meta();assert fn("snapshot_info_handle",h,ptr(Meta))(handle,o(meta))==0 and (meta.columns,meta.width)==(2,16)
        get=fn("get_row_handle",h,u,h,u);data=[]
        for i in range(meta.rows):
            row=C.create_string_buffer(16);assert get(handle,i,row,16)==0
            data.append(struct.unpack("<Qq",row.raw))
        print(json.dumps({"epoch":meta.epoch,"rows":data}))
    finally:assert fn("close_read_table",h)(handle)==0
    sys.exit()

def sha(f):
    with f.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()
assert sha(lib)==sha(home/"installed/db/current/libdb.so")
env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
statement="INSERT INTO orders_2026 (CENTS, id) VALUES (?1, ?2);"
schema=b"#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
def flags(names,typ):return ["--allow-"+typ+"=$PROJECT/"+n for n in names]
def grants(epoch):
    return (flags([T+v for v in (".manifest",f".meta.{epoch}",".meta",f".meta.{epoch+1}",f".tx.{epoch+1}.pending",f".tx.{epoch+1}.commit",".write.lock",".wal",".epoch")],"read")+
            flags([T+v for v in (".write.lock",".wal",".epoch")],"write")+flags([T+v for v in (".wal",".epoch")],"create"))
def cmd(root,args,host=sa):
    return subprocess.run([str(host),"db",*args],cwd=root,env=env,capture_output=True,text=True,timeout=20)
def native(root,role):
    return json.loads(subprocess.check_output([sys.executable,str(Path(__file__).resolve()),str(sa),str(home),str(lib),str(root),"--role",role],text=True,timeout=20))
def unchanged(root):return {f.name:(sha(f),f.stat().st_mtime_ns) for f in root.iterdir() if f.is_file()}
def insert(root,ord_id,cents,g,host=sa,sql=statement):
    return cmd(root,["insert",T,sql,"--bind-i64="+str(cents),"--bind-i64="+str(ord_id),*g],host)
def ref_check(root,expect,epoch):
    got=native(root,"read")
    assert got["epoch"]==epoch and sorted(map(tuple,got["rows"]))==expect.execute("SELECT ID,CENTS FROM Orders_2026 ORDER BY ID,CENTS").fetchall(),got
    return len(got["rows"])
def denial(root,run,pattern):
    before=snapshot(root);ans=run()
    assert ans.returncode==1 and ans.stdout=="" and pattern in ans.stderr.lower(),(ans.returncode,ans.stdout,ans.stderr,pattern)
    assert snapshot(root)==before,"denied request had a persistent side effect"
def ack(result,n,e):
    assert result.returncode==0 and result.stderr=="" and result.stdout==f"publication: confirmed\nrows: {n}\nepoch: {e}\n",(result.returncode,result.stdout,result.stderr)
def manifest(root):return json.loads((root/(T+".manifest")).read_bytes())
def current(root,epoch,bound,permission,reference,expected_epoch):
    args=["select",T,"--current","SELECT ID,CENTS FROM Orders_2026 WHERE ID=?", "--bind-null" if bound is None else "--bind-i64="+str(bound),*permission]
    before=unchanged(root);answer=cmd(root,args)
    assert answer.returncode==0 and not answer.stderr,(answer.returncode,answer.stdout,answer.stderr)
    got=json.loads(answer.stdout)
    assert got=={"view":"current-locked","wal_tip":"read","epoch":expected_epoch,"columns":["ID","CENTS"],
        "rows":[list(row) for row in reference.execute("SELECT ID,CENTS FROM Orders_2026 WHERE ID=?",(bound,))]},got
    assert manifest(root)["epoch"]==epoch and unchanged(root)==before
    return got["rows"]
with tempfile.TemporaryDirectory(dir=work,prefix="managed-order-insert-") as wd, contextlib.ExitStack() as stack:
    root=Path(wd);(root/(T+".sadb-schema")).write_bytes(schema)
    created=cmd(root,["create",T+".sadb-schema",*flags([T+x for x in (".sadb-schema",".meta",".wal")],"read"),*[g for op in ("write","create") for g in flags([T+x for x in (".write.lock",".sai",".meta.0",".manifest")],op)]])
    assert created.returncode==0 and "publication: confirmed" in created.stdout,(created.stdout,created.stderr)
    oracle=sqlite3.connect(":memory:");oracle.execute("CREATE TABLE Orders_2026(ID INTEGER NOT NULL,CENTS INTEGER NOT NULL)")
    base=grants(0);assert len(base)==14
    for i in range(len(base)):
        denial(root,lambda i=i:insert(root,62401,-495,base[:i]+base[i+1:]),"access denied")
    if a.previous_host:denial(root,lambda:insert(root,62401,-495,base,a.previous_host.resolve(strict=True)),"does not support object-bound insert")
    denial(root,lambda:insert(root,-1,-495,base),"unsupported managed insert")
    denial(root,lambda:insert(root,62401,-495,base,sql="INSERT INTO Orders_2026(CITY,ID) VALUES (?,?)"),"unsupported managed insert")
    # Cooperating native writer holds its ordinary table election. A denied
    # attempt never turns this concurrency event into a successful receipt.
    with (root/(T+".write.lock")).open("r+b") as holder:
        fcntl.flock(holder.fileno(),fcntl.LOCK_EX)
        denial(root,lambda:insert(root,62401,-495,base),"another writer holds the table")
        fcntl.flock(holder.fileno(),fcntl.LOCK_UN)
    from check_cross_process_order_snapshots import Native, Snapshot
    retained=Native(lib,root);handle=stack.enter_context(retained.reader())
    def held():
        record=Snapshot()
        assert retained.meta(handle,C.byref(record))==0 and (record.width,record.columns)==(16,2)
        return (record.rows,record.epoch)
    assert held()==(0,0)
    cur_flags=base[:8]; assert len(cur_flags)==8
    assert current(root,0,62401,cur_flags,oracle,0)==[]
    before=unchanged(root);args=["select",T,"--current","SELECT ID,CENTS FROM Orders_2026 WHERE ID=?","--bind-i64=62401"]
    for i in range(len(cur_flags)):
        denial(root,lambda i=i:cmd(root,[*args,*cur_flags[:i],*cur_flags[i+1:]]),"access denied")
    if a.previous_view_host:
        denial(root,lambda:cmd(root,[*args,*cur_flags],a.previous_view_host.resolve(strict=True)),"current managed read unavailable")
    with (root/(T+".write.lock")).open("rb") as holder:
        fcntl.flock(holder.fileno(),fcntl.LOCK_EX)
        denial(root,lambda:cmd(root,[*args,*cur_flags]),"current managed read unavailable")
        fcntl.flock(holder.fileno(),fcntl.LOCK_UN)
    assert unchanged(root)==before
    result=insert(root,62401,-495,base);ack(result,1,1);oracle.execute(statement,(-495,62401))
    assert current(root,0,62401,cur_flags,oracle,1)==[[62401,-495]] and held()==(0,0)
    wal=root/(T+".wal");first=wal.read_bytes();wi=wal.stat().st_ino
    sig=root/(T+".epoch");st=sig.stat()
    assert first and st.st_size==0 and manifest(root)["epoch"]==0
    # No fresh entries needed: write grants suffice after both objects exist.
    update_only=[opt for opt in base if not opt.startswith("--allow-create=")]
    assert len(update_only)==12
    ack(insert(root,62402,725,update_only),2,2);oracle.execute(statement,(725,62402))
    assert wi==wal.stat().st_ino and wal.read_bytes().startswith(first) and wal.stat().st_size==2*len(first)
    assert sig.stat().st_ino==st.st_ino and sig.stat().st_mtime_ns>st.st_mtime_ns
    # An acknowledged row in WAL is NOT absent just because a declared
    # checkpoint-only view does not contain it. No blind order re-submission.
    old=cmd(root,["select",T,"--checkpointed","SELECT ID,CENTS FROM Orders_2026 WHERE ID=?","--bind-i64=62401",*base[:2]])
    assert old.returncode==0 and json.loads(old.stdout)=={"view":"checkpointed-manifest","wal_tip":"not-read","epoch":0,"columns":["ID","CENTS"],"rows":[]}
    assert current(root,0,62401,cur_flags,oracle,2)==[[62401,-495]]
    assert current(root,0,62402,cur_flags,oracle,2)==[[62402,725]]
    assert current(root,0,None,cur_flags,oracle,2)==[] and held()==(0,0)
    # This handle represents its original generation; the managed SELECT is
    # independently fresh without forcing a native checkpoint or replay.
    stack.close()
    inputs=[(62403,300),(62404,-300)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        attempts=list(pool.map(lambda pair:insert(root,*pair,base),inputs))
    confirmed=0;clear_refusals=0;receipts=[]
    for (k,v),r in zip(inputs,attempts):
        if r.returncode==0:
            lines=dict(line.split(": ",1) for line in r.stdout.strip().splitlines())
            assert lines["publication"]=="confirmed" and int(lines["rows"])==int(lines["epoch"])
            receipts.append(int(lines["epoch"]));confirmed+=1;oracle.execute(statement,(v,k))
        else:
            assert r.returncode==1 and not r.stdout and ("was not published" in r.stderr.lower()),r
            clear_refusals+=1
    assert confirmed>=1 and sorted(receipts)==list(range(3,3+confirmed))
    assert manifest(root)["epoch"]==0
    total=ref_check(root,oracle,2+confirmed);assert total==2+confirmed
    disk=manifest(root)["epoch"];latest=grants(disk)
    # The first native read folded WAL; a fresh proposal can start at this
    # new manifest instead of using the old file or discarding committed rows.
    ack(insert(root,62405,800,latest),total+1,disk+1);oracle.execute(statement,(800,62405))
    checkpoint_meta=json.loads((root/manifest(root)["meta_path"]).read_bytes())
    projects=[f["path"] for segment in checkpoint_meta["segments"] for f in segment["files"]]
    full=latest[:8]+flags(projects,"read")
    assert current(root,disk,62401,full,oracle,disk+1)==[[62401,-495]]
    assert current(root,disk,62405,full,oracle,disk+1)==[[62405,800]]
    denial(root,lambda:cmd(root,[*args,*full[:-1]]),"access denied")
    assert ref_check(root,oracle,disk+1)==total+1
    idx=native(root,"index")
    denial(root,lambda:insert(root,62406,900,grants(idx["epoch"])),"unsupported managed insert")
    assert ref_check(root,oracle,idx["epoch"])==total+1
    oracle.close()
    print(json.dumps({"host_sha256":sha(sa),"installed_sha256":sha(lib),"sqlite_oracle":sqlite3.sqlite_version,
      "missing_individual_grants_unchanged":len(base),"append_without_new_creation_grants":True,"previous_host_refused":bool(a.previous_host),"normal_sequential_commits_before_checkpoint":2,
      "first_wal_bytes":len(first),"second_wal_bytes":2*len(first),"same_wal_and_signal_inodes":True,
      "concurrent_attempts":2,"concurrent_confirmed":confirmed,"concurrent_definite_nonpublication":clear_refusals,
      "fresh_complete_rows":total+1,"new_checkpoint_base_accepted":True,"precheckpoint_select_was_explicitly_not_current":True,
      "existing_unique_index_refused":True,"managed_unique_reconciliation":False,
      "precheckpoint_current_read_signed_orders":2,"held_native_snapshot_rows_epoch":[0,0],
      "current_missing_read_grants_unchanged":8,"previous_view_host_refused":bool(a.previous_view_host),
      "current_mixed_checkpoint_wal_rows_verified":2,"current_refused_held_writer":True,"held_writer_definite_refusal":True,"retried_orders":0,"physical_power_loss_test":False},sort_keys=True))
