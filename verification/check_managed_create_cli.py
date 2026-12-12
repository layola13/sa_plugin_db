"""Real installed CLI: per-file authority, create-only receipt, independent native use."""
import argparse
import concurrent.futures
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
from owned_project_state import snapshot
import subprocess
import sys
import tempfile

p = argparse.ArgumentParser()
p.add_argument('host',type=Path); p.add_argument('plugins',type=Path); p.add_argument('library',type=Path); p.add_argument('work',type=Path)
p.add_argument('--previous-host',type=Path); p.add_argument('--index-existing',action='store_true'); a = p.parse_args()
if not __debug__ or 'SA_DB_UNSAFE_NO_SYNC' in os.environ or sys.platform != 'linux': raise SystemExit('requires normal Linux durability and assertions')
sa,home,lib = (x.resolve(strict=True) for x in (a.host,a.plugins,a.library))
T='Orders_2026'; source=T+'.sadb-schema'; schema=b'#def MAX_ROWS = 4096\n#def COL_ID_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n'
if a.index_existing:
    class Info(C.Structure): _fields_=[(s,C.c_uint64) for s in ('rows','segments','epoch','locked')]
    u,b=C.c_uint64,C.c_char_p; create_index=C.CDLL(str(lib)).sa_db_create_u64_index
    create_index.argtypes=[b,u,b,u,u,C.c_uint32,C.POINTER(Info)]; create_index.restype=C.c_uint32
    root,name=os.fsencode(a.work),T.encode(); info=Info()
    assert create_index(root,len(root),name,len(name),0,1,C.byref(info))==0 and (info.rows,info.epoch)==(0,1)
    print(json.dumps({'rows':0,'epoch':1})); sys.exit(0)
if (home/'installed/db/current/libdb.so').resolve(strict=True)!=lib: raise SystemExit('actual installed DB binary required')
env=os.environ.copy();env.update(SA_PLUGIN_DEV='1',SA_PLUGINS_HOME=str(home),SA_PLUGINS_PATH=str(home/'installed/db/current'))
read=[T+x for x in ('.sadb-schema','.meta','.wal')];write=[T+x for x in ('.write.lock','.sai','.meta.0','.manifest')]
grants=['--allow-read=$PROJECT/'+s for s in read]+['--allow-write=$PROJECT/'+s for s in write]+['--allow-create=$PROJECT/'+s for s in write]
def sha(path): return hashlib.sha256(path.read_bytes()).hexdigest()
def files(root):return {p.name:sha(p) for p in root.iterdir() if p.is_file()}
def call(root,opts=grants,host=sa,sub='create'):
    return subprocess.run([str(host),'db',sub,source,*opts],cwd=root,env=env,text=True,capture_output=True,timeout=25)
def unchanged_denial(root,opts,expect,host=sa):
    before=snapshot(root); result=call(root,opts,host); assert result.returncode!=0 and result.stdout=='', (result.returncode,result.stdout,result.stderr)
    assert expect in result.stderr.lower() and before==snapshot(root), (opts,result.stderr)
def fixture(base,name):
    root=base/name; root.mkdir();(root/source).write_bytes(schema);return root

a.work.mkdir(parents=True,exist_ok=True)
with tempfile.TemporaryDirectory(dir=a.work.resolve(),prefix='managed-first-create-') as td:
    base=Path(td); root=fixture(base,'orders'); original=files(root)
    unchanged_denial(root,[],'access denied')
    for i in range(len(grants)): unchanged_denial(root,grants[:i]+grants[i+1:],'access denied')
    if a.previous_host: unchanged_denial(root,grants,'does not support scoped table creation',a.previous_host.resolve(strict=True))
    ok=call(root); assert ok.returncode==0 and ok.stderr=='',(ok.returncode,ok.stdout,ok.stderr)
    assert ok.stdout==f'table: {T}\nrows: 0\nepoch: 0\npublication: confirmed\n',ok.stdout
    assert set(files(root))=={source,*write} and files(root)[source]==original[source]
    assert all((root/n).stat().st_mode & 0o777==0o600 for n in write)
    meta=(root/(T+'.meta.0')).read_bytes(); m=json.loads((root/(T+'.manifest')).read_bytes()); v=json.loads(meta)
    assert m['meta_sha256']==hashlib.sha256(meta).hexdigest() and m['meta_bytes']==len(meta) and m['epoch']==0
    assert v['row_count']==0 and v['schema_hash']==original[source]
    unchanged_denial(root,grants,'already exists')
    # This deliberately separate, trusted native caller is a FORMAT witness,
    # not evidence that independent raw FFI calls are broker-confined.
    arg=[sys.executable,str(Path(__file__).resolve()),str(sa),str(home),str(lib),str(root),'--index-existing']
    assert json.loads(subprocess.check_output(arg,text=True,timeout=20))=={'rows':0,'epoch':1}
    def data(role):
        arg=[sys.executable,str(Path(__file__).with_name('check_unique_order_ack.py')),str(lib),str(root),'--role',role]
        return json.loads(subprocess.check_output(arg,text=True,timeout=20))
    assert data('seed')['receipt'][0]==256; unchanged_denial(root,grants,'already exists')
    assert data('read')=={'rows':256,'epoch':2}
    has_iface=fixture(base,'interface-only'); iface=call(has_iface,[grants[0],grants[4],'--allow-create=$PROJECT/'+T+'.sai'],sub='init')
    assert iface.returncode==0 and (has_iface/(T+'.sai')).is_file(),iface.stderr
    unchanged_denial(has_iface,grants,'already exists')
    racing=fixture(base,'parallel-clean')
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool: answers=list(pool.map(lambda _:call(racing),range(2)))
    wins=[r for r in answers if r.returncode==0 and 'publication: confirmed' in r.stdout]
    refusals=[r for r in answers if r.returncode!=0 and not r.stdout and 'already exists' in r.stderr.lower()]
    assert (len(wins),len(refusals))==(1,1),[(r.returncode,r.stdout,r.stderr) for r in answers]
    assert files(racing)[source]==original[source] and set(files(racing))=={source,*write}
    print(json.dumps({'host':sha(sa),'installed_plugin':sha(lib),'missing_grant_cases':1+len(grants),'older_host_refused':bool(a.previous_host),
        'created_private_new_files':4,'duplicate_creators':{'confirmed':1,'refused':1},'existing_iface_or_table_unchanged':True,
        'fresh_native_rows':256,'fresh_epoch':2,'verified_all_ids_and_cents':True,'tested_platform':'Linux x86_64','hardware_power_loss_test':False},sort_keys=True))
