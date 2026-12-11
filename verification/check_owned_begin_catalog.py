"""Ordinary current and legacy catalog layouts under self-owned Linux directories.
No live user data, external files, deliberate corruption, or interruption tests."""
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
from check_cross_process_order_snapshots import Native,Info
from check_managed_successor_order import seed
from check_current_native_overlay import objects
from check_retained_statement_abi import run_current
from check_shipped_statement_abi import sha,sqlite_dsos
T="Orders_2026"
SCHEMA=b"#def MAX_ROWS = 16\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n"
def run(so,root):
    d=Native(so,root);lib=C.CDLL(str(so));tx=C.c_void_p()
    rb=lib.sa_db_tx_rollback;rb.argtypes=[C.c_void_p];rb.restype=C.c_uint32
    assert not sqlite_dsos()
    assert d.begin(*d.addr,C.byref(tx))==0 and tx.value
    rec=Info();sample=struct.pack("<Qq",63951,-831)
    assert d.put(tx,sample,len(sample),C.byref(rec))==0
    assert rb(tx)==0 and not sqlite_dsos()
    return {"tentative_rows":rec.rows,"tentative_epoch":rec.epoch,"rollback":0}
def child(so,wd):
    p=subprocess.run([sys.executable,__file__,"--probe",str(so),str(wd)],capture_output=True,text=True,timeout=25)
    assert p.returncode==0 and not p.stderr,(p.returncode,p.stderr)
    return json.loads(p.stdout)
def without_lock(root):
    return {k:v for k,v in objects(root).items() if k!=T+".write.lock"}
def suite(host,new,old,base):
    one=new/"installed/db/current/libdb.so";before=old/"installed/db/current/libdb.so"
    blank=base/"fresh-schema";blank.mkdir();(blank/(T+".sadb-schema")).write_bytes(SCHEMA)
    current=base/"normal-published";current.mkdir();seed(host,new,current)
    m=json.loads((current/(T+".manifest")).read_bytes());versioned=current/m["meta_path"]
    assert m["epoch"]==4 and m["meta_path"]==T+".meta.4" and m["meta_bytes"]==versioned.stat().st_size and m["meta_sha256"]==sha(versioned)
    # Export a complete, coherent historical recovery layout into a NEW test
    # store. No object in the source is modified or removed to simulate failure.
    legacy=base/"legacy-versioned";legacy.mkdir()
    for item in current.iterdir():
        if item.is_file() and item.name!=T+".manifest":shutil.copyfile(item,legacy/item.name)
    result={}
    for label,root,want in (("first_schema",blank,1),("published_v1",current,6),("complete_legacy_versioned",legacy,6)):
        stable=without_lock(root)
        x=child(before,root);y=child(one,root)
        assert x==y and y["tentative_rows"]==want,(label,x,y)
        assert without_lock(root)==stable
        result[label]=y
    # Read the original SOURCE through a fresh managed process, not a cache of
    # the copied legacy store. A rolled-back ordinary row is not committed.
    for k,v in ((62571,-910),(62572,345)):
        q=run_current(host,new,current,k);assert q["epoch"]==4 and q["rows"]==[[k,v]]
    assert not run_current(host,new,current,63951)["rows"]
    return {"previous_and_current_agree_in_separate_processes":result,"normal_schema_first_begin_rollback":True,
            "actual_published_manifest_epoch":m["epoch"],"actual_canonical_metadata_bytes":m["meta_bytes"],
            "actual_published_metadata_sha256":m["meta_sha256"],"ordinary_rollback_left_catalog_and_rows_unchanged":True,
            "legacy_fixture":"deliberate self-owned old-format export; not a power-failure run",
            "installed_sha256":sha(one),"previous_db_sha256":sha(before),"host_sha256":sha(host),"sqlite_mapped":False}
def main():
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("requires normal Linux durable mode")
    if len(sys.argv)==4 and sys.argv[1]=="--probe":print(json.dumps(run(*map(lambda x:Path(x).resolve(strict=True),sys.argv[2:]))));return
    p=argparse.ArgumentParser()
    for n in ("host","newhome","oldhome","owned_work"):p.add_argument(n,type=Path)
    a=p.parse_args();h,new,old,work=[getattr(a,n).resolve(strict=True) for n in ("host","newhome","oldhome","owned_work")]
    with tempfile.TemporaryDirectory(dir=work,prefix="owned-begin-catalog-") as w:result=suite(h,new,old,Path(w))
    print(json.dumps(result,sort_keys=True))
if __name__=="__main__":main()
