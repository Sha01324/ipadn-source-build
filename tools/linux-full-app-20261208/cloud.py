import os,sys,json,hashlib,subprocess,time,shutil,zipfile,struct,re,urllib.request,urllib.error
from pathlib import Path
ROOT=Path.cwd(); SRC=ROOT/'iPadn-iOS'; OUT=Path(os.environ['FULL_OUT']); W=Path(os.environ['FULL_WORK'])
OUT.mkdir(parents=True,exist_ok=True);W.mkdir(parents=True,exist_ok=True)
SDK=W/'sdk/iPhoneOS27.1.sdk'
def sha(p):
 h=hashlib.sha256()
 with open(p,'rb') as f:
  for b in iter(lambda:f.read(1048576),b''):h.update(b)
 return h.hexdigest()
def save(n,d): (OUT/n).write_text(json.dumps(d,indent=2))
def run(cmd,name,timeout=900):
 cmd=list(map(str,cmd));save(name+'.command.json',cmd);t=time.monotonic()
 with open(OUT/(name+'.stdout.log'),'wb') as a,open(OUT/(name+'.stderr.log'),'wb') as b:
  p=subprocess.run(cmd,stdout=a,stderr=b,timeout=timeout)
 save(name+'.result.json',{'rc':p.returncode,'seconds':time.monotonic()-t});print(name,p.returncode,round(time.monotonic()-t,2),flush=True)
 if p.returncode:
  print((OUT/(name+'.stderr.log')).read_text(errors='replace')[-24000:],flush=True);raise RuntimeError(name+' failed')
 return p
class NoRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,*args,**kwargs):return None
def artifact(n,aid,digest):
 url=f'https://api.github.com/repos/Sha01324/ipadn-source-build/actions/artifacts/{aid}/zip'
 req=urllib.request.Request(url,headers={'Authorization':'Bearer '+os.environ['GH_TOKEN'],'Accept':'application/vnd.github+json'})
 try: r=urllib.request.build_opener(NoRedirect).open(req,timeout=60)
 except urllib.error.HTTPError as e:
  if e.code!=302:raise
  loc=e.headers['Location'];assert loc.startswith('https://');r=urllib.request.urlopen(loc,timeout=180)
 p=W/(n+'.zip')
 with open(p,'wb') as f:shutil.copyfileobj(r,f)
 assert sha(p)==digest,(n,'artifact SHA mismatch')
 z=zipfile.ZipFile(p);assert z.testzip() is None
 for i in z.infolist():assert not Path(i.filename).is_absolute() and '..' not in Path(i.filename).parts
 d=W/n;z.extractall(d);save(n+'-artifact.json',{'id':aid,'sha256':sha(p),'bytes':p.stat().st_size,'crc':'all members verified'})
 return d
if sys.argv[1]=='setup':
 arc=W/'swift.tar.zst';run(['curl','-fL','--retry','3','https://github.com/OpenMinis/ish-pkgs/releases/download/v6.4.2/swift-ish-arm64-v6.4.2.tar.zst','-o',arc],'download-toolchain',300)
 assert sha(arc)=='d8e9257ce1f0224b92a4efedfd7048518108ab5d373764e9977634af49ec2a0d'
 u=W/'toolchain';u.mkdir();run(['tar','--zstd','-xf',arc,'-C',u],'unpack-toolchain')
 front=list(u.rglob('bin/swift-frontend'));assert len(front)==1;save('toolchain-path.json',str(front[0]))
 assert sha(front[0])=='886796ba3c99a68307f60cc3e4eb8fdbce72c3c0945112dfe50a1e7042338425'
 run([front[0],'--version'],'swift-version')
 run(['git','clone','--filter=blob:none','--no-checkout','https://github.com/xybp888/iOS-SDKs.git',W/'sdk'],'sdk-clone',300)
 run(['git','-C',W/'sdk','sparse-checkout','set','iPhoneOS27.1.sdk'],'sdk-sparse')
 run(['git','-C',W/'sdk','checkout','--detach','4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff'],'sdk-checkout',420)
 assert sha(SDK/'SDKSettings.json')=='569805cc3f63c4b414a7dcc2766d9ff780caba748a5526ee6b785a56a7a0417d'
 aa=artifact('appleauth',16091674719,'fdcab177e5945e42c09bf2116219b61305e5e4a6138780a56e19db87d11fbfe4')
 go=artifact('macpkg',16092932967,'5db0913d77cd627b662c1027c448ff4af68400bf4c3ca40619c86cac051c3715')
 artifact('rust',16091850333,'003685acfc1bf2f88bda649c47bed7e593d1d6922bbb30cc4c7819093ea5fb59')
 artifact('fairplay',16089519373,'141ede87ae7d0dd182356c3a30ed57863bc334c896c7f668355a354a323606be')
 before=subprocess.check_output(['llvm-ar','t',str(go/'libiPadnMacPKG.a')]);old=sha(go/'libiPadnMacPKG.a')
 # Archive index only; verify all 16 object payloads unchanged.
 def members(p):
  b=p.read_bytes();assert b[:8]==b'!<arch>\n';pos=8;out=[]
  while pos<len(b):
   hdr=b[pos:pos+60];n=int(hdr[48:58]);data=b[pos+60:pos+60+n];name=hdr[:16].decode().strip()
   if name.startswith('#1/'):
    count=int(name[3:]);name=data[:count].rstrip(b'\0').decode();data=data[count:]
   if not name.startswith('__.SYMDEF') and name not in ['/','//']:out.append((name,hashlib.sha256(data).hexdigest()))
   pos+=60+n+(n%2)
  return out
 payloads=members(go/'libiPadnMacPKG.a');assert len(payloads)==16
 run(['llvm-ranlib',go/'libiPadnMacPKG.a'],'index-go');assert members(go/'libiPadnMacPKG.a')==payloads
 save('go-index.json',{'before':old,'after':sha(go/'libiPadnMacPKG.a'),'members':payloads})
 run(['git','clone','--no-checkout','https://github.com/weichsel/ZIPFoundation.git',W/'ZIPFoundation'],'zip-clone',240)
 run(['git','-C',W/'ZIPFoundation','checkout','--detach','02b6abe5f6eef7e3cbd5f247c5cc24e246efcfe0'],'zip-checkout')
 save('environment.json',{'compiler':sha(front[0]),'sdk_source':'third-party xybp888/iOS-SDKs','sdk_commit':'4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff','sdk_settings':sha(SDK/'SDKSettings.json'),'uname':list(os.uname()),'version':'2.3.10(46)','base_commit':'d0dc901cdc6c54c751a673d49b730beba893bb7c','base_tree':'f2ac121d8a7db58032017b14b2efbf17d9ad65df'})
elif sys.argv[1]=='compile':
 front=Path(json.loads((OUT/'toolchain-path.json').read_text()));resource=W/'darwin-resource';resource.mkdir(exist_ok=True)
 (resource/'clang').symlink_to(front.parent.parent/'lib/swift/clang',target_is_directory=True)
 cache=W/'cache';cache.mkdir(exist_ok=True);mods=OUT/'modules';mods.mkdir(exist_ok=True);objs=OUT/'objects';objs.mkdir(exist_ok=True)
 aa=W/'appleauth/source/vendor/AppleAuth';headers=aa/'Artifacts/apple_auth.xcframework/ios-arm64/Headers'
 common=[str(front),'-frontend','-target','arm64-apple-ios16.0','-sdk',str(SDK),'-resource-dir',str(resource),'-module-cache-path',str(cache),'-swift-version','5','-parse-as-library','-O','-whole-module-optimization','-I',str(mods),'-I',str(headers),'-I',str(SRC/'FairPlayCore/include'),'-Xcc','-Wno-deprecated-declarations']
 common+=[ '-load-plugin-executable',str(front.parent/'swift-builtin-macros')+'#SwiftMacros,ObservationMacros,FoundationMacros,TestingMacros','-enable-objc-interop','-Xllvm','-aarch64-use-tbi','-external-plugin-path',str(SDK/'usr/lib/swift/host/plugins')+'#'+str(SDK/'usr/bin/swift-plugin-server'),'-external-plugin-path',str(SDK/'usr/local/lib/swift/host/plugins')+'#'+str(SDK/'usr/bin/swift-plugin-server'),'-external-plugin-path','/Developer/usr/lib/swift/host/plugins#/Developer/usr/bin/swift-plugin-server','-external-plugin-path','/Developer/usr/local/lib/swift/host/plugins#/Developer/usr/bin/swift-plugin-server','-in-process-plugin-server-path',str(front.parent.parent/'lib/swift/host/libSwiftInProcPluginServer.so'),'-plugin-path',str(front.parent.parent/'lib/swift/host/plugins'),'-plugin-path',str(front.parent.parent/'local/lib/swift/host/plugins')]
 manifest={}
 def compile(name,files):
  files=sorted(files);assert files
  manifest[name]=[{'path':str(f),'bytes':f.stat().st_size,'sha256':sha(f)} for f in files];save('source-manifest.json',manifest)
  cmd=common+['-module-name',name,'-emit-module','-emit-module-path',str(mods/(name+'.swiftmodule')),'-c']+list(map(str,files))+['-o',str(objs/(name+'.o'))]
  run(cmd,'compile-'+name,1200)
 compile('AppleAuth',(aa/'Sources/AppleAuth').glob('*.swift'))
 compile('TestFlightKit',[p for p in (SRC/'TestFlightKit').rglob('*.swift') if p.name!='Package.swift'])
 compile('ZIPFoundation',(W/'ZIPFoundation/Sources/ZIPFoundation').glob('*.swift'))
 app=list((SRC/'iPadn').rglob('*.swift'));assert len(app)==120,len(app)
 app.append(SRC/'TestFlightKit/SigningCapability.swift')
 from prepare_state import prepare
 app,adaptation=prepare(app,SRC,W/'state-compatible-source')
 save('STATE-COMPATIBILITY.json',adaptation)
 anchor=W/'state-compatible-source/ShortcutsMetadataAnchor.swift';anchor.write_text('import AppIntents\n@_cdecl("ipadn_preserve_shortcuts_metadata")\npublic func ipadnPreserveShortcutsMetadata() -> UnsafeRawPointer {\n unsafeBitCast(ToolShortcuts.self, to: UnsafeRawPointer.self)\n}\n')
 app.append(anchor)
 common=[x for x in common if x not in ('-O','-Osize','-whole-module-optimization')]+['-Onone']
 common+=['-strict-concurrency=targeted','-enable-cross-import-overlays','-Rcross-import']
 compile('iPadn',app)
 # ld64 requires normalized target lists from the fixed third-party SDK.
 changes={}
 for p in SDK.rglob('*.tbd'):
  old=p.read_text()
  def fix(m):
   targets=[x.strip() for x in m.group(2).split(',') if 'arm64e.x1' not in x]
   if 'arm64e-ios' in targets and 'arm64-ios' not in targets:targets.insert(0,'arm64-ios')
   return m.group(1)+'[ '+', '.join(targets)+' ]'
  new=re.sub(r'^(\s*(?:-\s*)?targets:\s*)\[(.*)\]$',fix,old,flags=re.M)
  if new!=old:
   before=sha(p);p.write_text(new);changes[str(p.relative_to(SDK))]={'before':before,'after':sha(p)}
 save('sdk-tbd-normalization.json',changes)
 linker=shutil.which('ld64.lld') or shutil.which('ld64.lld-18');assert linker
 run([linker,'--version'],'linker-version')
 native=[W/'appleauth/libapple_auth.a',W/'macpkg/libiPadnMacPKG.a',W/'macpkg/libunicorn.a',W/'rust/libipadn_native.a',W/'fairplay/fairplay/libFairPlayCore.a']
 exe=OUT/'iPadn';cmd=[linker,'-arch','arm64','-platform_version','ios','16.0','27.1','-syslibroot',str(SDK),'-o',str(exe),'-e','_main','-rpath','@executable_path/Frameworks','-L',str(SDK/'usr/lib/swift'),'-L',str(SDK/'usr/lib'),'-F',str(SDK/'System/Library/Frameworks'),'-ObjC','-export_dynamic','-map',str(OUT/'iPadn.linkmap')]
 cmd+=list(map(str,sorted(objs.glob('*.o'))))
 for p in native:cmd+=['-force_load',str(p)]
 cmd+=['-lSystem','-lc++','-lz','-lresolv','-liconv','-framework','Security','-framework','CoreFoundation','-framework','SystemConfiguration','-weak_framework','Translation']
 run(cmd,'link-iPadn',300)
 magic,cpu,sub,typ=struct.unpack('<IIII',exe.read_bytes()[:16]);assert (magic,cpu,typ)==(0xfeedfacf,0x100000c,2)
 run(['llvm-nm','--defined-only',exe],'iPadn-defined-symbols')
 symbols=(OUT/'iPadn-defined-symbols.stdout.log').read_text()
 intent_source=(SRC/'iPadn/App/ToolIntents.swift').read_text();names=re.findall(r'struct\s+(\w+)\s*:\s*(?:AppIntent|AppShortcutsProvider)\b',intent_source);assert len(names)==11,names
 definitions={n: any(('5iPadn'+str(len(n))+n in ln and ('VN' in ln or 'VMn' in ln)) for ln in symbols.splitlines()) for n in names}
 save('intent-nominals.json',definitions);assert all(definitions.values()),definitions
 run(['llvm-objdump','--macho','--all-headers',exe],'iPadn-macho')
 save('delivery.json',{'sha256':sha(exe),'bytes':exe.stat().st_size,'type':'ARM64 MH_EXECUTE','modules':{p.name:sha(p) for p in mods.iterdir() if p.is_file()},'objects':{p.name:sha(p) for p in objs.iterdir()},'native':{str(p):sha(p) for p in native},'intent_nominals':definitions,'tests':'No XCTest/simulator/device execution','source_adaptation':'State attribute renamed to real SDK traditional wrapper alias in isolated copy; see STATE-COMPATIBILITY.json; not byte-identical frozen build'})
 print('FULL_RELEASE_WMO_IPADN_LINKED',sha(exe),flush=True)
