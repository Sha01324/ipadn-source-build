import json,hashlib,subprocess,os
from pathlib import Path
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
SNAPSHOT_SHA256='29c2a078c5e4a4be73bf5a994c3b0c1330b3f082a06b59d17f5468ac445f3647' # Set only by finalize_offline.py after explicit final-source approval.
def verify(root,manifest_path=None,git=True):
 root=Path(root);contract=__import__('source_contract').source_contract(root/'iPadn-iOS');manifest=json.loads((Path(manifest_path) if manifest_path else root/'tools/linux-release-244-r2-20261211/SOURCE-SNAPSHOT.json').read_text());records=manifest['records'];actual=[]
 assert manifest['version']=='2.4.4(52)' and manifest['source_contract']==contract
 assert SNAPSHOT_SHA256 is not None,'244 source NOT FINALIZED'
 assert len(records)==manifest['files'] and sum(r['bytes'] for r in records)==manifest['bytes']
 assert len({r['path'] for r in records})==len(records) and all(r['mode']=='100644' and r['path'].startswith('iPadn-iOS/') and '..' not in Path(r['path']).parts for r in records)
 assert all(not p.is_symlink() for p in (root/'iPadn-iOS').rglob('*')),'symlinks forbidden in frozen source'
 for r in records:
  f=root/r['path'];b=f.read_bytes();assert len(b)==r['bytes'] and hashlib.sha256(b).hexdigest()==r['sha256'],r['path'];assert hashlib.sha1(b'blob '+str(len(b)).encode()+b'\0'+b).hexdigest()==r['blob'],r['path'];actual.append(r)
 paths={p.relative_to(root).as_posix() for p in (root/'iPadn-iOS').rglob('*') if p.is_file()};assert paths=={r['path'] for r in records},paths^{r['path'] for r in records}
 digest=hashlib.sha256(json.dumps(actual,ensure_ascii=False,separators=(',',':')).encode()).hexdigest();assert digest==manifest['manifest_sha256']==SNAPSHOT_SHA256
 if not git:return {'passed':True,'files':len(records),'manifest_sha256':digest,'git_readback':'NOT_RUN_offline_frozen_directory'}
 tree=subprocess.check_output(['git','ls-tree','-rl','HEAD','--','iPadn-iOS'],cwd=root,text=True)
 entries=[]
 for line in tree.splitlines():
  meta,path=line.split('\t');mode,kind,blob,size=meta.split();entries.append({'path':path,'blob':blob,'bytes':int(size),'mode':mode})
 assert sorted(entries,key=lambda r:r['path'])==sorted([{k:r[k] for k in ('path','blob','bytes','mode')} for r in records],key=lambda r:r['path'])
 return {'passed':True,'files':len(records),'manifest_sha256':digest,'head':subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip(),'tree':subprocess.check_output(['git','rev-parse','HEAD^{tree}'],cwd=root,text=True).strip(),'git_blob_readback':entries}
def sdk_tree(root):
 root=Path(root);records=[]
 for p in sorted(root.rglob('*')):
  rel=p.relative_to(root).as_posix()
  if p.is_symlink():
   assert p.resolve().is_relative_to(root.resolve()) and p.exists(),rel;records.append([rel,'symlink',os.readlink(p)])
  elif p.is_file():records.append([rel,p.stat().st_size,sha(p)])
 return {'files':sum(isinstance(x[1],int) for x in records),'sha256':hashlib.sha256(json.dumps(records,ensure_ascii=False,separators=(',',':')).encode()).hexdigest(),'records':records}
