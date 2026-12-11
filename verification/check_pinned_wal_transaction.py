"""Normal archive/rename of an owned workspace while a real writer holds its directory."""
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

if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("normal durability and assertions required")
p=argparse.ArgumentParser()
p.add_argument("library",type=Path);p.add_argument("work",type=Path)
a=p.parse_args();so=a.library.resolve(strict=True);a.work.mkdir(parents=True,exist_ok=True)
if sys.platform!="linux":raise SystemExit("SKIP: Linux pinned-WAL fixture requires Linux")
u,b,h=C.c_uint64,C.c_char_p,C.c_void_p
class Info(C.Structure):_fields_=[(k,u) for k in ("rows","segments","epoch","locked")]
def span(data):return data,len(data)
def existing(role,root,count=256):
    cmd=[sys.executable,str(Path(__file__).with_name("check_unique_order_ack.py")),str(so),str(root),"--role",role,"--count",str(count)]
    return json.loads(subprocess.check_output(cmd,text=True,timeout=30))
with tempfile.TemporaryDirectory(dir=a.work.resolve(),prefix="work-archive-") as td:
    root=Path(td)/"orders-current";root.mkdir();archive=Path(td)/"orders-archived"
    epoch=existing("init",root)["epoch"]
    lib=C.CDLL(str(so));o=C.byref
    def api(name,*types):
        f=getattr(lib,"sa_db_"+name);f.argtypes=types;f.restype=C.c_uint32;return f
    tx=h();info=Info()
    assert api("tx_begin",b,u,b,u,C.POINTER(h))(*span(os.fsencode(root)),*span(b"Orders_2026"),o(tx))==0 and tx.value
    put=api("tx_insert_row",h,b,u,C.POINTER(Info))
    for key in range(1,257):
        assert put(tx,*span(struct.pack("<Qq",key,key*10-900)),o(info))==0
    # The test owns both names. No substituted directory, links or other
    # principal: this is the ordinary rename of the already-open project.
    previous_signal=root/"Orders_2026.epoch"
    initial_signal=previous_signal.stat() if previous_signal.exists() else None
    root.rename(archive)
    assert api("tx_commit",h,C.POINTER(Info))(tx,o(info))==0
    assert (info.rows,info.epoch)==(256,epoch+1)
    wal=archive/"Orders_2026.wal";first=wal.read_bytes()
    assert first and not root.exists()
    signal=archive/"Orders_2026.epoch"; first_signal=signal.stat()
    assert first_signal.st_size==0
    if initial_signal:
        assert (first_signal.st_dev,first_signal.st_ino)==(initial_signal.st_dev,initial_signal.st_ino)
        assert first_signal.st_mtime_ns>initial_signal.st_mtime_ns
    # A new process opens the *existing same* WAL by the new directory name.
    second=existing("new",archive)
    assert (second["receipt"][0],second["receipt"][2])==(512,epoch+2)
    second_signal=signal.stat()
    assert second_signal.st_size==0 and second_signal.st_mtime_ns>first_signal.st_mtime_ns
    assert (second_signal.st_dev,second_signal.st_ino)==(first_signal.st_dev,first_signal.st_ino)
    combined=wal.read_bytes()
    assert len(combined)>len(first) and combined.startswith(first)
    check=existing("read",archive,512)
    assert check=={"rows":512,"epoch":epoch+2} and not root.exists()
    print(json.dumps({"new_wal_bytes":len(first),"appended_wal_bytes":len(combined),
                      "earlier_prefix_unchanged":True,"held_directory_signal_present_after_first_commit":True,"later_mtime_on_same_inode":True,
                      "initial_signal_existed":initial_signal is not None,"original_directory_recreated":False,
                      "fresh_reader":check,"libdb_sha256":hashlib.sha256(so.read_bytes()).hexdigest(),
                      "physical_power_loss_test":False},sort_keys=True))
