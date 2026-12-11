"""Installed host+plugin, normal project files only. Do not checkpoint during inspection."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

if not __debug__ or "SA_DB_UNSAFE_NO_SYNC" in os.environ: raise SystemExit("durable mode and assertions required")
p=argparse.ArgumentParser()
for arg in ("host","plugins","libdb","work"):p.add_argument(arg,type=Path)
a=p.parse_args()
host,plugins,lib,work=(x.resolve(strict=True) for x in (a.host,a.plugins,a.libdb,a.work))
env=os.environ.copy();env["SA_PLUGINS_HOME"]=str(plugins);env["SA_PLUGIN_DEV"]="1"
env["SA_PLUGINS_PATH"]=str(plugins/"installed/db/current")
def sha(p):
    with p.open("rb") as f:return hashlib.file_digest(f,"sha256").hexdigest()
assert sha(lib)==sha(plugins/"installed/db/current/libdb.so"),"wrong installed plugin"
with tempfile.TemporaryDirectory(dir=work,prefix="checkpointed-view-") as tmp:
    root=Path(tmp)
    def setup(role):
        cmd=[sys.executable,str(Path(__file__).with_name("check_unique_order_ack.py")),str(lib),str(root),"--role",role]
        return json.loads(subprocess.check_output(cmd,text=True,timeout=30))
    table="Orders_2026"
    initial=setup("init")["epoch"]
    assert setup("seed")["receipt"][2]==initial+1
    wal=root/(table+".wal");before_wal=sha(wal);assert wal.stat().st_size>0
    def files():
        return {q.name:sha(q) for q in root.iterdir() if q.is_file()}
    def run(flags,expect_rc,expected=None):
        before=files()
        q=subprocess.run([str(host),"db","status",table,"--checkpointed",*flags],cwd=root,env=env,
                         capture_output=True,text=True,timeout=15)
        assert q.returncode==expect_rc,(q.returncode,q.stdout,q.stderr)
        if expected is None:
            assert q.stdout=="" and "access denied" in q.stderr.lower(),q
        else:
            out={}
            for line in q.stdout.strip().splitlines():
                k,v=line.split(": ",1);assert k not in out;out[k]=v
            assert out==expected,(out,expected)
        assert files()==before,"source project changed"
    def grant(leaf):return "--allow-read=$PROJECT/"+leaf
    manifest=grant(table+".manifest"); oldmeta=grant(f"{table}.meta.{initial}")
    expected={"view":"checkpointed-manifest","wal_tip":"not-read","row_count":"0",
              "segment_count":"0","epoch":str(initial),"locked":"false"}
    run([],1);run([oldmeta],1);run([manifest],1);run([manifest,grant("Other.meta.1")],1)
    run([manifest,oldmeta],0,expected)
    assert sha(wal)==before_wal and wal.stat().st_size>0
    # Separate explicit engine action in our test fixture, outside the CLI:
    # it folds the committed rows. No inspection invocation performs this.
    assert setup("read")=={"rows":256,"epoch":initial+1}
    run([manifest,oldmeta],1)
    newmeta=grant(f"{table}.meta.{initial+1}")
    fresh={**expected,"row_count":"256","epoch":str(initial+1),"segment_count":"1"}
    run([manifest,newmeta],0,fresh)
    print(json.dumps({"missing_or_incomplete_grants":5,"allowed_views":2,
          "before_explicit_checkpoint":expected,"after_explicit_checkpoint":fresh,
          "unconsumed_wal_sha256":before_wal,"all_cli_project_file_digests_unchanged":True,
          "host_sha256":sha(host),"plugin_sha256":sha(lib)},sort_keys=True))
