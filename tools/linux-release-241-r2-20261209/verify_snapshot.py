import json,hashlib,subprocess,os
from pathlib import Path
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def verify(root):
 root=Path(root);__import__('source_contract').source_contract(root/'iPadn-iOS');manifest=json.loads((root/'tools/linux-release-241-r2-20261209/SOURCE-SNAPSHOT.json').read_text());records=manifest['records'];actual=[]
 for r in records:
  f=root/r['path'];b=f.read_bytes();assert len(b)==r['bytes'] and hashlib.sha256(b).hexdigest()==r['sha256'],r['path'];assert hashlib.sha1(b'blob '+str(len(b)).encode()+b'\0'+b).hexdigest()==r['blob'],r['path'];actual.append(r)
 paths={p.relative_to(root).as_posix() for p in (root/'iPadn-iOS').rglob('*') if p.is_file()};assert paths=={r['path'] for r in records},paths^{r['path'] for r in records}
 digest=hashlib.sha256(json.dumps(actual,ensure_ascii=False,separators=(',',':')).encode()).hexdigest();assert digest==manifest['manifest_sha256']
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
