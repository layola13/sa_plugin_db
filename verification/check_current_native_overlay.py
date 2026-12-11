"""Ordinary CLI and native writers: current reads corroborate, never replay, a checkpointed prefix."""
import argparse
import ctypes as C
import json
import os
import shutil
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
from check_retained_statement_abi import common, run_current
from check_shipped_statement_abi import check_managed, sha, sqlite_dsos
from check_cross_process_order_snapshots import Native, Info
from check_bound_native_transaction import query

def objects(root):
    return {f.name:(sha(f),f.stat().st_mtime_ns) for f in root.iterdir() if f.is_file()}
def layout(root):
    m=json.loads((root/"Orders_2026.manifest").read_bytes())
    v=json.loads((root/m["meta_path"]).read_bytes())
    w=root/"Orders_2026.wal"
    return (v["row_count"],m["epoch"],w.stat().st_size)
def check(host,home,root,old):
    so=home/"installed/db/current/libdb.so";t="Orders_2026"
    assert not sqlite_dsos() and check_managed(host,home,root,common)==common
    before=layout(root);assert before[:2]==(0,1) and before[2]>0
    api=Native(so,root);lib=C.CDLL(str(so))
    f=lib.sa_db_tx_stage_bound_i64;P=C.c_void_p;U=C.c_uint64;I=C.c_int64
    f.argtypes=[P,P,U,C.POINTER(I),U,C.POINTER(U)];f.restype=C.c_uint32
    h=P();assert api.begin(*api.addr,C.byref(h))==0 and h.value
    assert layout(root)==before  # no open-read/checkpoint between the two writers
    for i,(k,v) in enumerate(((62571,-910),(62572,345))):
        a=(I*2)(v,k);n=U();sql=query.encode()
        assert f(h,sql,len(sql),a,2,C.byref(n))==0 and n.value==4+i
    ack=Info();assert api.commit(h,C.byref(ack))==0 and [ack.rows,ack.epoch]==[5,4]
    after=layout(root);assert after==(5,4,before[2])
    pristine=objects(root)
    expected=[[r["ID"],r["CENTS"]] for r in common]+[[62571,-910],[62572,345]]
    flags=[t+q for q in (".manifest",".meta.4",".meta",".meta.5",".tx.5.pending",".tx.5.commit",".write.lock",".wal")]
    env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(home/"installed/db/current")}
    def one(mode,cols):
        return subprocess.run([str(host),"db","select",t,mode,"SELECT ID FROM Orders_2026 WHERE ID=?1",
                               "--bind-i64=62572",*["--allow-read=$PROJECT/"+x for x in flags+cols]],
                              cwd=root,env=env,capture_output=True,text=True,timeout=20)
    index=t+".col0.0.dat";amount=t+".col1.0.dat"
    checkpoint=one("--checkpointed",[index]);assert checkpoint.returncode==0 and json.loads(checkpoint.stdout)["rows"]==[[62572]]
    missing=one("--current",[index]);assert missing.returncode==1 and not missing.stdout
    positive=one("--current",[index,amount])
    if old:
        assert positive.returncode==1 and not positive.stdout and "unavailable" in positive.stderr.lower()
        observed=[]
    else:
        assert positive.returncode==0 and json.loads(positive.stdout)["rows"]==[[62572]] and not positive.stderr
        observed=[]
        for k,_ in expected+[[62599,0]]:
            result=run_current(host,home,root,k)
            assert result["view"]=="current-locked" and result["epoch"]==4
            observed+=result["rows"]
        assert observed==expected
    assert objects(root)==pristine and not sqlite_dsos()
    # Keep a separately owned, normal snapshot before the follow-on append.
    # Update a previously recorded amount by the native API, never by editing
    # database bytes: a historical ID match alone must not justify a fresh view.
    with tempfile.TemporaryDirectory(dir=root.parent,prefix="owned-order-update-") as other:
        changed=Path(other)/"orders";shutil.copytree(root,changed)
        b=Native(so,changed);tx=P();assert b.begin(*b.addr,C.byref(tx))==0
        upd=lib.sa_db_tx_update_row_u64_key
        upd.argtypes=[P,U,U,P,U,C.POINTER(Info)];upd.restype=C.c_uint32
        buf=struct.pack("<Qq",62401,115);info=Info()
        assert upd(tx,0,62401,buf,len(buf),C.byref(info))==0 and b.commit(tx,C.byref(info))==0
        assert [info.rows,info.epoch]==[5,5] and layout(changed)==(5,5,before[2])
        change_m=json.loads((changed/(t+".manifest")).read_bytes())
        cm=json.loads((changed/change_m["meta_path"]).read_bytes()); seg=cm["segments"][0]
        assert struct.unpack_from("<q",(changed/seg["files"][1]["path"]).read_bytes(),0)[0]==115
        changed_objects=objects(changed)
        try:run_current(host,home,changed,62401)
        except subprocess.CalledProcessError as err:
            assert err.returncode==1 and not err.stdout and "unavailable" in err.stderr.lower()
        else:raise AssertionError("different legitimate historical amount was treated as present-day corroboration")
        assert objects(changed)==changed_objects
    # One more real native atomic upsert appends an applicable suffix after
    # the stale prefix, without a checkpoint. The reader must include it once.
    wal=root/(t+".wal"); previous=wal.read_bytes()
    up=lib.sa_db_upsert_row_u64_key;up.argtypes=[P,U,P,U,U,U,P,U,C.POINTER(U),C.POINTER(Info)];up.restype=C.c_uint32
    new_id=62574;amount=120;buf=struct.pack("<Qq",new_id,amount);inserted=U();rcpt=Info()
    assert up(*api.addr,0,new_id,buf,len(buf),C.byref(inserted),C.byref(rcpt))==0 and inserted.value==1
    assert [rcpt.rows,rcpt.epoch]==[6,5]
    mixed=layout(root);assert mixed[:2]==(5,4) and mixed[2]>after[2] and wal.read_bytes().startswith(previous)
    mixed_files=objects(root);suffix_rows=[]
    if old:
        try:run_current(host,home,root,new_id)
        except subprocess.CalledProcessError as err:assert err.returncode==1 and not err.stdout
        else:raise AssertionError("old implementation unexpectedly returned a mixed-prefix view")
    else:
        for k,_ in expected+[[new_id,amount],[62599,0]]:
            result=run_current(host,home,root,k);assert result["view"]=="current-locked" and result["epoch"]==5
            suffix_rows+=result["rows"]
        assert suffix_rows==expected+[[new_id,amount]]
    assert objects(root)==mixed_files and not sqlite_dsos()
    return {"physical_before_native":before,"physical_after_native":after,"native_receipt":[ack.rows,ack.epoch],
            "changed_historical_amount":"explicitly unavailable, files untouched", "mixed_physical_rows_epoch_wal_bytes":mixed,
            "follow_on_native_receipt":[rcpt.rows,rcpt.epoch],"verified_mixed_rows":suffix_rows,
            "native_sqlite_mapped":False,"checkpointed_and_current_distinguished":True,
            "historical_nonprojected_column_ungranted":"unavailable without rows","project_files_unchanged_by_reads":True,
            "old_current_unavailable_despite_confirmed_order":old,"verified_current_rows":observed,
            "host_sha256":sha(host),"installed_db_sha256":sha(so),"hardware_power_loss_test":False}
def main():
    a=argparse.ArgumentParser()
    for n in ("host","home","work"):a.add_argument(n,type=Path)
    a.add_argument("--expect-old-unavailable",action="store_true");a=a.parse_args()
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("normal Linux durable mode and real checks required")
    h,d,w=[x.resolve(strict=True) for x in (a.host,a.home,a.work)]
    with tempfile.TemporaryDirectory(dir=w,prefix="owned-checkpoint-witness-") as td:
        print(json.dumps(check(h,d,Path(td),a.expect_old_unavailable),sort_keys=True))
if __name__=="__main__":main()
