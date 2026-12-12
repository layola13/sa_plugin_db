"""Check only an explicitly marked candidate, owned inputs and real CLI/SDK metadata."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from check_shipped_statement_abi import check_managed,sha
from check_retained_statement_abi import common,run_current

def inventory(src,so):
    declarations={}
    for line in (src/"db.sai").read_text().splitlines():
        m=re.match(r"^@extern (sa_db_\w+)\((.*)\) ->",line)
        if m:declarations[m[1]]=m[2].split(",")[0].split(":")[0].strip()
    names={line.split()[-1] for line in subprocess.check_output(["nm","-D","--defined-only",str(so)],text=True).splitlines() if line and line.split()[-1].startswith("sa_db_")}
    assert names==declarations.keys()
    scalar={"decimal_from_parts","decimal_to_parts","date_from_ymd","date_to_ymd","timestamp_ms_from_parts","timestamp_ms_to_parts","timestamp_us_from_parts","timestamp_us_to_parts","bool_encode","bool_decode","null_bitmap_required_bytes","null_bitmap_clear","null_bitmap_set","null_bitmap_get"}
    groups={"native_root":0,"native_handle":0,"native_held_owner":0,"conversion_or_owned_buffer":0,"process_setting":0}
    for name,first in declarations.items():
        if first in ("&root","handle","owner"):group={"&root":"native_root","handle":"native_handle","owner":"native_held_owner"}[first]
        elif name.removeprefix("sa_db_") in scalar:group="conversion_or_owned_buffer"
        elif name=="sa_db_set_unsafe_no_sync":group="process_setting"
        else:raise AssertionError("new SDK family requires explicit review: "+name)
        groups[group]+=1
    assert sum(groups.values())==len(names)
    return groups

def snapshot(root):
    # Ordinary own direct files; include inode, both change times and bytes, not read access time.
    out={}
    for p in root.rglob("*"):
        st=p.lstat()
        out[str(p.relative_to(root))]=[st.st_dev,st.st_ino,st.st_mode,st.st_nlink,st.st_mtime_ns,st.st_ctime_ns,
                                        hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None]
    return out

def main():
    p=argparse.ArgumentParser()
    for k in ("host","home","work"):p.add_argument(k,type=Path)
    a=p.parse_args();h,home,work=[getattr(a,n).resolve(strict=True) for n in ("host","home","work")]
    if not __debug__ or sys.platform!="linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:raise SystemExit("requires Linux, normal durability and assertions")
    so=home/"installed/db/current/libdb.so";src=Path(__file__).resolve().parents[1]
    groups=inventory(src,so)
    env={**os.environ,"SA_PLUGIN_DEV":"1","SA_PLUGINS_HOME":str(home),"SA_PLUGINS_PATH":str(so.parent)}
    def run(root,*args):return subprocess.run([str(h),*args],cwd=root,env=env,text=True,capture_output=True,timeout=25)
    with tempfile.TemporaryDirectory(prefix="managed-boundary-owned-",dir=work) as t:
        root=Path(t)/"orders";root.mkdir()
        skills=run(root,"skills","--json");assert skills.returncode==0,skills
        desc=next(x for x in json.loads(skills.stdout)["skills"] if x["name"]=="database")
        assert desc["summary"].startswith("Managed DB: explicit project-object operations only;"),"wrong/older plugin; refusing to try maintenance calls"
        cmds=[x.split()[1] for x in desc["items"]]
        assert cmds==["init","create","ingest","insert","insert-batch","select","row","status"],cmds
        assert check_managed(h,home,root,common)==common
        table="Orders_2026";schema=table+".sadb-schema";iface=table+".sai"
        grant=lambda op,leaf:"--allow-"+op+"=$PROJECT/"+leaf
        def yes(*args):
            r=run(root,"db",*args);assert r.returncode==0 and not r.stderr,(args,r);return r.stdout
        def no(*args,why):
            before=snapshot(root);r=run(root,"db",*args)
            assert r.returncode==1 and not r.stdout and why in r.stderr.lower(),(args,r)
            assert snapshot(root)==before,(args,"unexpected change on refusal")
        assert "Orders_2026" in yes("init",schema,"--stdout",grant("read",schema))
        no("init",schema,"--stdout",why="access denied")
        meta=[grant("read",table+x) for x in (".manifest",".meta.1")]
        assert "view: checkpointed-manifest" in yes("status",table,"--checkpointed",*meta)
        q="SELECT ID,CENTS FROM Orders_2026 WHERE ID=?1"
        early=json.loads(yes("select",table,"--checkpointed",q,"--bind-i64=62401",*meta))
        assert early["view"]=="checkpointed-manifest" and not early["rows"] and early["epoch"]==1
        assert run_current(h,home,root,62401)["rows"]==[[62401,-495]]
        (root/"book-1.csv").write_text("ID,CENTS\n62701,-325\n")
        leaves=[table+v for v in (".manifest",".meta.1",".meta",".meta.2",".tx.2.pending",".tx.2.commit",".write.lock",".wal",".epoch",".idx.u64.0.1.dat")]
        csv_args=["ingest",table,"book-1.csv","--managed-csv","--require-unique-u64=ID"]
        r=[grant("read",x) for x in leaves];w=[grant("write",table+x) for x in (".write.lock",".wal",".epoch")]
        no(*csv_args,*r,*w,why="access denied")
        assert "inserted: 1\nrows: 4\nepoch: 4\n" in yes(*csv_args,*r,*w,grant("read","book-1.csv"))
        assert run_current(h,home,root,62701)["rows"]==[[62701,-325]]
        # Valid CLI shapes only, frozen candidate marker confirmed above. These are not executed against the legacy package.
        digest=hashlib.sha256(b"ordinary daily order totals").hexdigest()
        shapes=[["register","daily-report.sa"],["register-aot",digest,"--lib","daily-report.so"],["exec",digest],
                ["ingest",table,"book-1.csv"],["index-u64",table,"0","unique"],["inspect",table],["inspect",digest],["status",table],
                ["snapshot",table],["restore",table,"1"],["recover",table],["verify",table],["compact",table],["lock",table],["unlock",table]]
        exact=[grant("read",schema),grant("read","book-1.csv"),grant("write",iface),grant("write",table+".write.lock")]
        for flags in ([],exact):
            for shape in shapes:no(*shape,*flags,why="operation unavailable in managed db mode")
        assert run_current(h,home,root,62701)["rows"]==[[62701,-325]]
    print(json.dumps({"managed_command_families":cmds,"denied_shapes":shapes,"refusals_before_storage":len(shapes)*2,
                      "all_refusals_preserved_owned_file_names_identity_times_and_contents":True,"named_current_order":[62701,-325],
                      "checkpointed_before_wal":[0,1],"current_after_csv":[4,4],"sdk_export_classification_not_authorization":groups,
                      "installed_db_sha256":sha(so),"host_sha256":sha(h),"includes_direct_ffi_sandbox":False,"hardware_power_loss_tested":False},sort_keys=True))
if __name__=="__main__":main()
