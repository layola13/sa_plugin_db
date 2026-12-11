#!/usr/bin/env python3
"""Replay one selected ordinary ReleaseSafe test from the real qmod backend.

Usage: python3 verification/check_group_admission.py --zig /path/to/zig --sio ../sci/src/sa_io.zig --work /existing/private/workdir
No service, failure injection, or power-cycle test is involved. The workspace
retains the raw log of each process; a skipped/zero-test run cannot pass.
"""
import argparse, hashlib, json, os, re, subprocess, sys, tempfile
from pathlib import Path

NAME = "qmod ordinary admitted group updates preserve the durable frontier"
OBS = re.compile(r"ordinary_updates=(\d+) base_epoch=(\d+) ack_epoch=(\d+) rows=(\d+) sum=(\d+)")
def main():
    p = argparse.ArgumentParser(description=__doc__)
    for opt in ("zig", "sio", "work"):
        p.add_argument("--" + opt, type=Path, required=True)
    a = p.parse_args()
    if sys.platform != "linux" or "SA_DB_UNSAFE_NO_SYNC" in os.environ:
        raise SystemExit("requires normal Linux durable mode")
    root = Path(__file__).resolve().parents[1]
    zig,sio = (v.resolve(strict=True) for v in (a.zig,a.sio))
    work=Path(tempfile.mkdtemp(prefix="qmod-admission-",dir=a.work.resolve(strict=True)))
    (work/"tmp").mkdir()
    env={**os.environ,"TMPDIR":str(work/"tmp"),"ZIG_LOCAL_CACHE_DIR":str(work/"local-cache")}
    env.setdefault("ZIG_GLOBAL_CACHE_DIR",str(work/"global-cache"))
    executable=work/"qmod-selected"
    setup=[str(zig),"test","-OReleaseSafe","-lc","--dep","sio","-Mroot="+str(root/"src/db_stub.zig"),
           "-Msio="+str(sio),"--test-filter",NAME,"-femit-bin="+str(executable)]
    observations=[]
    for i,cmd in enumerate((setup,[str(executable)],[str(executable)]),1):
        proc=subprocess.run(cmd,cwd=work,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        (work/("round-%d.log"%i)).write_text(proc.stdout)
        m=OBS.search(proc.stdout)
        if (proc.returncode or proc.stdout.count("1/1 db_stub.test."+NAME+"...")!=1
                or "All 1 tests passed." not in proc.stdout or m is None):
            raise SystemExit("named test did not run and pass: "+str(work))
        updates,base,tip,rows,total=map(int,m.groups())
        if (updates!=4 or tip!=base+4 or rows!=600 or total not in (rows*31,rows*47)):
            raise SystemExit("unexpected acknowledged epochs/sum: "+str(work))
        observations.append(dict(base_epoch=base,ack_epoch=tip,rows=rows,final_sum=total))
    print(json.dumps({"executable_sha256":hashlib.sha256(executable.read_bytes()).hexdigest(),
                      "work":str(work),"observations":observations},sort_keys=True))
if __name__=="__main__": main()
