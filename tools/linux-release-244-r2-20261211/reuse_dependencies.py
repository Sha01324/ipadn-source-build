import json,hashlib,shutil
from pathlib import Path
DEPENDENCY_RUN=48115701948
DEPENDENCY_HEAD='efa6509a792fc9115d2632807557c067e917bf40'
ARTIFACT_ID=16192484384
ARTIFACT_SHA256='00d9ea0d665c27cb98749a54624350a0d21df4e7908ffd47f202146739bfc33c'
def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def reuse(root,out,work,artifact):
 old=artifact('swiftdeps-48115701948',ARTIFACT_ID,ARTIFACT_SHA256)
 env=json.loads((old/'environment.json').read_text());now=json.loads((out/'environment.json').read_text())
 assert env['head']==DEPENDENCY_HEAD
 assert all(env[k]==now[k] for k in ('compiler','sdk_commit','sdk_settings'))
 oldsdk=json.loads((old/'SDK-TREE.json').read_text());newsdk=json.loads((out/'SDK-TREE.json').read_text());assert oldsdk==newsdk,'binary module reuse requires identical entire raw SDK tree'
 manifest=json.loads((old/'source-manifest.json').read_text());aa=work/'appleauth/source/vendor/AppleAuth'
 current={'AppleAuth':sorted((aa/'Sources/AppleAuth').glob('*.swift')),'TestFlightKit':sorted(p for p in (root/'iPadn-iOS/TestFlightKit').rglob('*.swift') if p.name!='Package.swift'),'ZIPFoundation':sorted((work/'ZIPFoundation/Sources/ZIPFoundation').glob('*.swift'))}
 provenance={'source_run':DEPENDENCY_RUN,'source_head':DEPENDENCY_HEAD,'official_artifact_id':ARTIFACT_ID,'artifact_sha256':ARTIFACT_SHA256,'compiler_sha256':now['compiler'],'raw_sdk_tree_sha256':newsdk['sha256'],'policy':'exact same toolchain/complete SDK/binary modules and per-source byte manifest, same Linux ARM target and output filesystem layout; not cross-toolchain cache','modules':{}}
 for name,files in current.items():
  records=manifest[name];assert len(records)==len(files)
  for f,r in zip(files,records):assert str(f)==r['path'] and f.stat().st_size==r['bytes'] and sha(f)==r['sha256'],(name,str(f))
  result=json.loads((old/('compile-'+name+'.result.json')).read_text());assert result['rc']==0
  cmd=json.loads((old/('compile-'+name+'.command.json')).read_text());assert '-O' in cmd and '-whole-module-optimization' in cmd and cmd[cmd.index('-target')+1]=='arm64-apple-ios16.0'
  (out/'modules').mkdir(exist_ok=True);(out/'objects').mkdir(exist_ok=True)
  items=[]
  assert (old/'objects'/(name+'.o')).is_file() and (old/'modules'/(name+'.swiftmodule')).is_file(),'dependency object/module missing'
  for src in sorted((old/'modules').glob(name+'.*'))+[old/'objects'/(name+'.o')]:
   target=out/('objects' if src.suffix=='.o' else 'modules')/src.name;shutil.copyfile(src,target);items.append({'file':str(target),'sha256':sha(target),'bytes':target.stat().st_size})
  prov=out/'dependency-original-provenance';prov.mkdir(exist_ok=True)
  for suffix in ('command.json','result.json','stderr.log','stdout.log'):shutil.copyfile(old/('compile-'+name+'.'+suffix),prov/('compile-'+name+'.'+suffix))
  provenance['modules'][name]={'files':items,'original_compile_result':result,'original_command_sha256':sha(old/('compile-'+name+'.command.json'))}
 (out/'DEPENDENCY-REUSE.json').write_text(json.dumps(provenance,indent=2));return old,provenance
