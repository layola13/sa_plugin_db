"""Normal Linux native working-set load, using two separate ordinary owned order databases."""
import argparse
import ctypes as C
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from check_cross_process_order_snapshots import Native,Info
from check_shipped_statement_abi import check_managed,sha,sqlite_dsos
from check_retained_statement_abi import run_current
from check_current_native_overlay import objects,layout
from check_bound_native_transaction import query
P=C.c_void_p;U=C.c_uint64;I=C.c_int64;R=C.byref
TABLE="Orders_2026"

def stage_probe(so,root):
    assert not sqlite_dsos()
    a=Native(so,root);lib=C.CDLL(str(so));tx=P()
    put=lib.sa_db_tx_stage_unique_i64;put.argtypes=[P,P,U,C.POINTER(I),U,P,U,C.POINTER(U)];put.restype=C.c_uint32
    rollback=lib.sa_db_tx_rollback;rollback.argtypes=[P];rollback.restype=C.c_uint32
    os.write(2,b"OWNED_BEGIN_START\n")
    rc=a.begin(*a.addr,R(tx))
    os.write(2,b"OWNED_BEGIN_END\n")
    assert rc==0 and tx.value
    args=(I*2)(100,62401);n=U(99);q=query.encode()
    assert put(tx,q,len(q),args,2,b"ID",2,R(n))==9 and n.value==0
    args[0]=-123;args[1]=62888
    assert put(tx,q,len(q),args,2,b"ID",2,R(n))==0 and n.value==4
    assert rollback(tx)==0 and not sqlite_dsos()
    return {"begin":0,"prior_wal_key_rejected":True,"tentative_row_count":n.value,"rollback":0}

def empty(host,home,root):
    root.mkdir();name=TABLE
    (root/(name+".sadb-schema")).write_text("#def MAX_ROWS = 64\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n")
    read=[".sadb-schema",".meta",".wal",".epoch",".meta.2",".tx.1.pending",".tx.1.commit",".tx.2.pending",".tx.2.commit"]
    write=[".write.lock",".sai",".meta.0",".idx.u64.0.1.dat",".meta.1",".manifest"]
    env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
    create=subprocess.run([str(host),"db","create",name+".sadb-schema","--unique-u64=ID",
        *["--allow-read=$PROJECT/"+name+o for o in read],*["--allow-"+op+"=$PROJECT/"+name+o for op in ("write","create") for o in write]],
        cwd=root,env=env,capture_output=True,text=True,timeout=25)
    assert create.returncode==0 and not create.stderr and "publication: confirmed" in create.stdout
    old=objects(root);assert not (root/(name+".wal")).exists()
    so=home/"installed/db/current/libdb.so";a=Native(so,root);lib=C.CDLL(str(so));tx=P()
    rollback=lib.sa_db_tx_rollback;rollback.argtypes=[P];rollback.restype=C.c_uint32
    assert a.begin(*a.addr,R(tx))==0 and tx.value and rollback(tx)==0
    assert objects(root)==old and not (root/(name+".wal")).exists()
    return {"begin":0,"rollback":0,"missing_wal_not_created":True}

def threshold(so,root):
    a=Native(so,root);lib=C.CDLL(str(so));up=lib.sa_db_upsert_row_u64_key
    up.argtypes=[P,U,P,U,U,U,P,U,C.POINTER(U),C.POINTER(Info)];up.restype=C.c_uint32
    for i in range(105):
        k,v=63500+i,23-i;row=struct.pack("<Qq",k,v);inserted=U();receipt=Info()
        assert up(*a.addr,0,k,row,len(row),R(inserted),R(receipt))==0 and inserted.value==1
        assert [receipt.rows,receipt.epoch]==[4+i,4+i]
    disk=layout(root);assert 100<=disk[0]<=108 and 100<=disk[1]<=108,disk
    # Original active threshold is still allowed to perform normal native
    # maintenance; this slice does not certify those broader filesystem paths.
    return {"normal_successive_upserts":105,"last_ack":[108,108],"physical_after":disk}

def suite(host,home,oldhome,work):
    newso=home/"installed/db/current/libdb.so";oldso=oldhome/"installed/db/current/libdb.so"
    allstats={};amounts=([-495,725,-30],[113,-627,201])
    for which,vals in enumerate(amounts):
        root=work/("separate-orders-"+str(which));root.mkdir()
        expected=[{"ID":62401+n,"CENTS":c} for n,c in enumerate(vals)]
        assert check_managed(host,home,root,expected)==expected and layout(root)==(0,1,230)
        stable=objects(root)
        for tag,so in (("previous",oldso),("candidate",newso)):
            proc=subprocess.run([sys.executable,__file__,"--probe",str(so),str(root)],capture_output=True,text=True,timeout=25)
            assert proc.returncode==0 and proc.stderr=="OWNED_BEGIN_START\nOWNED_BEGIN_END\n",(proc.returncode,proc.stderr)
            allstats[f"{which}-{tag}"]=json.loads(proc.stdout)
            assert objects(root)==stable
        for k,amt in ((row["ID"],row["CENTS"]) for row in expected):
            assert run_current(host,home,root,k)["rows"]==[[k,amt]]
        assert not run_current(host,home,root,62888)["rows"] and objects(root)==stable
    extra=work/"normal-threshold-orders";extra.mkdir()
    expected=[{"ID":62401+n,"CENTS":v} for n,v in enumerate(amounts[0])]
    assert check_managed(host,home,extra,expected)==expected
    pr=subprocess.run([sys.executable,__file__,"--threshold",str(newso),str(extra)],capture_output=True,text=True,timeout=90)
    assert pr.returncode==0 and not pr.stderr,(pr.returncode,pr.stderr)
    saved=json.loads(pr.stdout)
    for k in (63500,63557,63604):
        x=run_current(host,home,extra,k);assert x["rows"]==[[k,23-(k-63500)]] and x["epoch"]==108
    blank=empty(host,home,work/"empty-native-orders")
    return {"fresh_empty_table":blank,"previous_and_candidate_application_contract":allstats,"kernel_syscall_counts":None,"distinct_roots_same_table_name":2,"unchanged_files_after_read_stage_rollback":True,
            "normal_threshold_control":saved,"threshold_checkpoint_object_authority_claim":False,"native_metadata_object_authority_claim":False,
            "hardware_power_loss_test":False,"installed_sha256":sha(newso),"previous_sha256":sha(oldso),"host_sha256":sha(host)}
def main():
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("ordinary Linux durable mode and real checks required")
    if len(sys.argv)==4 and sys.argv[1] in ("--probe","--threshold"):
        so,root=map(lambda v:Path(v).resolve(strict=True),sys.argv[2:])
        outcome=stage_probe(so,root) if sys.argv[1]=="--probe" else threshold(so,root)
        print(json.dumps(outcome,sort_keys=True));return
    p=argparse.ArgumentParser()
    for n in ("host","home","previous_home","work"):p.add_argument(n,type=Path)
    a=p.parse_args();host,home,old,work=[getattr(a,k).resolve(strict=True) for k in ("host","home","previous_home","work")]
    with tempfile.TemporaryDirectory(dir=work,prefix="owned-native-begin-") as wd:
        print(json.dumps(suite(host,home,old,Path(wd)),sort_keys=True))
if __name__=="__main__":main()
