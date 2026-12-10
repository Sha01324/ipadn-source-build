"""Portable read-only 2.4.2 source/project/nominal contract 2.4.5."""
from pathlib import Path
import json,re,hashlib,struct
VERSION='2.4.4(52)'
INTENTS=['CheckUpdatesIntent','DownloadAllUpdatesIntent','DownloadAppIntent','DownloadIPAURLIntent','DownloadStatusIntent','FollowAppIntent','ImportIPAIntent','PauseAllDownloadsIntent','ResumeAllDownloadsIntent','SearchAppIntent','ToolShortcuts']
FEATURE_SYMBOLS={n:'_$s5iPadn'+str(len(n))+n+k+'Mn' for n,k in [('PurchaseLedgerView','V'),('PurchaseLedgerAccumulator','V'),('PackageNavigationStack','V'),('DownloadedIPADecryptRoute','V'),('DecryptedIPAsView','V'),('DecryptDuplicatePolicy','O')]}
# Swift mangling length for nominal names is UTF-8/ASCII identifier length; fixed contracts below are independent receipts.
FEATURE_SYMBOLS.update({'PurchaseLedgerView':'_$s5iPadn18PurchaseLedgerViewVMn','PurchaseLedgerAccumulator':'_$s5iPadn25PurchaseLedgerAccumulatorVMn','PackageNavigationStack':'_$s5iPadn22PackageNavigationStackVMn','DownloadedIPADecryptRoute':'_$s5iPadn25DownloadedIPADecryptRouteVMn','DecryptDuplicatePolicy':'_$s5iPadn22DecryptDuplicatePolicyOMn'})
class OpenStepParser:
 def __init__(self,s):self.tokens=re.findall(r'"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,]+',re.sub(r'//[^\n]*','',s,count=1));self.i=0
 def take(self):v=self.tokens[self.i];self.i+=1;return v
 def expect(self,v):assert self.take()==v
 def value(self):
  t=self.take()
  if t=='{':
   d={}
   while self.tokens[self.i]!='}':k=self.value();self.expect('=');d[k]=self.value();self.expect(';')
   self.expect('}');return d
  if t=='(':
   a=[]
   while self.tokens[self.i]!=')':a.append(self.value());self.expect(',')
   self.expect(')');return a
  return json.loads(t) if t.startswith('"') else t

def file_size_clamping_gate(root):
 root=Path(root);p=root/'iPadn/Views/DecryptedIPAsView.swift';s=p.read_text()
 expression='Int64(clamping: (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0).byteLabel'
 assert s.count(expression)==1,'DecryptedIPAsView file-size Int64 clamping regression missing/duplicated'
 assert 'let size = '+expression in s,'file-size clamp must feed byteLabel directly'
 return {'path':'iPadn/Views/DecryptedIPAsView.swift','expression':expression,'occurrences':1}

def source_contract(root):
 root=Path(root);clamp=file_size_clamping_gate(root);o=OpenStepParser((root/'iPadn.xcodeproj/project.pbxproj').read_text()).value()['objects']
 app=sorted(p.relative_to(root/'iPadn').as_posix() for p in (root/'iPadn').rglob('*.swift'))
 assert app,'no production Swift sources'
 import approved_scope as approved
 if approved.FINALIZED:assert app==approved.APP_PATHS,'production paths differ from finalized scope'
 targets={}
 for t in o.values():
  if t.get('isa')!='PBXNativeTarget':continue
  paths=[o[o[x]['fileRef']]['path'] for ph in t['buildPhases'] if o[ph]['isa']=='PBXSourcesBuildPhase' for x in o[ph]['files']]
  assert len(paths)==len(set(paths)),t['name'];targets[t['name']]=paths
 assert 'Services/CommerceSync.swift' in app,'CommerceSync.swift production source missing'
 assert set(targets['iPadn'])==set(app)|{'../TestFlightKit/SigningCapability.swift','FairPlayCore.c'},'PBX main set drift'
 tests=sorted(p.name for p in (root/'iPadnTests').glob('*.swift'))
 assert tests and set(targets['iPadnTests'])==set(tests),'PBX test set drift: all current Swift tests must be registered'
 if approved.FINALIZED:assert tests==sorted(approved.TEST_PATHS),'test paths differ from finalized scope'
 gen=(root/'scripts/generate_project.py').read_text();assert '"MARKETING_VERSION": "2.4.4", "CURRENT_PROJECT_VERSION": "52"' in gen,'generator version'
 for name in ['iPadn','iPadnLiveActivity']:
  t=next(v for v in o.values() if v.get('isa')=='PBXNativeTarget' and v.get('name')==name)
  for config in o[t['buildConfigurationList']]['buildConfigurations']:
   bs=o[config]['buildSettings'];assert bs['MARKETING_VERSION']=='2.4.4' and bs['CURRENT_PROJECT_VERSION']=='52','PBX version'
 return {'version':VERSION,'app_swift':len(app),'signing_swift':1,'app_pbx_total':len(targets['iPadn']),'c_source':'FairPlayCore.c','c_policy':'NOT Swift input; locked local FairPlay archive','test_swift':len(tests),'hybrid_main_swift_expected':len(app)+3,'main_originals':['iPadn/'+n for n in app]+['TestFlightKit/SigningCapability.swift'],'test_sources':tests,'feature_symbols':FEATURE_SYMBOLS,'file_size_clamping_regression':clamp}

def defined_symbols(b,kind):
 assert len(b)>=32 and struct.unpack_from('<4I',b)[:2]==(0xfeedfacf,0x100000c),'not arm64 Mach-O'
 assert struct.unpack_from('<I',b,12)[0]==kind,'Mach-O kind mismatch'
 pos=32;sym=None
 for _ in range(struct.unpack_from('<I',b,16)[0]):
  cmd,size=struct.unpack_from('<II',b,pos);assert size>=8 and pos+size<=len(b)
  if cmd==2:sym=struct.unpack_from('<4I',b,pos+8)
  pos+=size
 assert sym is not None;so,ns,stro,ss=sym;assert so+ns*16<=len(b) and stro+ss<=len(b)
 out=set()
 for i in range(ns):
  idx,typ,sect,desc,value=struct.unpack_from('<IBBHQ',b,so+i*16)
  if typ&0xe0 or (typ&0x0e) not in (2,14):continue
  assert idx<ss;end=b.find(b'\0',stro+idx,stro+ss);assert end>=0;out.add(b[stro+idx:end].decode())
 return out

def nominal_gate(b,kind):
 names=defined_symbols(b,kind);required={**{n:'_$s5iPadn'+str(len(n))+n+'VMn' for n in INTENTS},**FEATURE_SYMBOLS}
 assert set(required.values())<=names,('missing exact descriptors',set(required.values())-names)
 return {n:s for n,s in required.items()}
