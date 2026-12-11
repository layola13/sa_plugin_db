"""Owned two-column orders: no ambient read, no partial rows, no implicit WAL checkpoint."""
import argparse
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
for arg in ("sa","plugins","libdb","work"):p.add_argument(arg,type=Path)
a=p.parse_args()
sa,plugins,lib,work=(x.resolve(strict=True) for x in (a.sa,a.plugins,a.libdb,a.work))
env=os.environ.copy();env.update(SA_PLUGIN_DEV="1",SA_PLUGINS_HOME=str(plugins),SA_PLUGINS_PATH=str(plugins/"installed/db/current"))
def digest(p):
    with p.open("rb") as f:return hashlib.file_digest(f,"sha256").hexdigest()
assert digest(lib)==digest(plugins/"installed/db/current/libdb.so")
with tempfile.TemporaryDirectory(dir=work,prefix="owned-published-rows-") as td:
    root=Path(td);table="Orders_2026";outcomes=[]
    def setup(role,count=256):
        cmd=[sys.executable,str(Path(__file__).with_name("check_unique_order_ack.py")),str(lib),str(root),"--role",role,"--count",str(count)]
        return json.loads(subprocess.check_output(cmd,text=True,timeout=30))
    def checkpointed():
        m=json.loads((root/(table+".manifest")).read_text())
        return m,json.loads((root/m["meta_path"]).read_text())
    def all_hashes():return {f.name:digest(f) for f in root.iterdir() if f.is_file()}
    def meta_leafs(m):return [table+".manifest",m["meta_path"]]
    def data_leafs(meta,row):
        for seg in meta["segments"]:
            if row<seg["rows"]:return [f["path"] for f in seg["files"]]
            row-=seg["rows"]
        raise RuntimeError("fixture row missing")
    def case(label,at,names,*,epoch=None,expected=None,error=None):
        history=all_hashes()
        result=subprocess.run([str(sa),"db","row",table,str(at),"--checkpointed",
                  *["--allow-read=$PROJECT/"+n for n in names]],cwd=root,env=env,capture_output=True,text=True,timeout=15)
        if error:
            assert result.returncode==1 and result.stdout=="" and error in result.stderr.lower(),(label,result)
        else:
            assert result.returncode==0,(label,result)
            fields=dict(q.split(": ",1) for q in result.stdout.strip().splitlines())
            assert set(fields)=={"view","wal_tip","epoch","row_index","row_hex"}
            assert (fields["view"],fields["wal_tip"],int(fields["epoch"]),int(fields["row_index"]))==("checkpointed-manifest","not-read",epoch,at)
            assert bytes.fromhex(fields["row_hex"])==struct.pack("<Qq",*expected),(label,fields)
        assert all_hashes()==history,"inspection changed the input project"
        outcomes.append(label)
    initial=setup("init")["epoch"];setup("seed")
    m,_=checkpointed();case("pending orders not disclosed",0,meta_leafs(m),error="not present in the checkpointed")
    setup("read");m,meta=checkpointed();head=meta_leafs(m);cols=data_leafs(meta,255)
    assert m["epoch"]==initial+1 and len(cols)==2
    case("no authority",255,[],error="access denied")
    case("metadata alone",255,head,error="access denied")
    case("no amount grant",255,head+cols[:1],error="access denied")
    case("no identity grant",255,head+cols[1:],error="access denied")
    case("one signed row",255,head+cols,epoch=m["epoch"],expected=(1,-890))
    case("first row in previous segment",0,head+cols,epoch=m["epoch"],expected=(256,1660))
    setup("new")
    case("WAL tip stays separate",256,head+cols,error="not present in the checkpointed")
    setup("read",512)
    m2,data=checkpointed();h2=meta_leafs(m2);second=data_leafs(data,256)
    assert m2["epoch"]==initial+2 and len(data["segments"])>=2 and not set(second)&set(cols)
    case("stale metadata grant",256,head+second,error="access denied")
    case("different segment not authority",256,h2+cols,error="access denied")
    case("first row in second segment",256,h2+second,epoch=m2["epoch"],expected=(512,4220))
    case("last row in second segment",511,h2+second,epoch=m2["epoch"],expected=(257,1670))
    print(json.dumps({"real_cli_cases":outcomes,"succeeded_rows":4,"denied_or_not_checkpointed":8,
                      "all_project_digests_unchanged":True,"host":digest(sa),"plugin":digest(lib)},sort_keys=True))
