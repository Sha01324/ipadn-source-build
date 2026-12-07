#!/usr/bin/env python3
import hashlib,json,struct,sys,subprocess
from pathlib import Path
here=Path(__file__).resolve().parent
src,sdk,cc=map(Path,sys.argv[1:])
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
p=here/'out/fairplay/FairPlayCore.o'; b=p.read_bytes(); h=struct.unpack_from('<8I',b)
assert h[0]==0xfeedfacf and h[1]==0x100000c and h[3]==1,'not ARM64 MH_OBJECT'
pos=32; builds=[]
for _ in range(h[4]):
 cmd,size=struct.unpack_from('<II',b,pos)
 assert size>=8 and pos+size<=len(b)
 if cmd==0x32:
  plat,minimum,version,tools=struct.unpack_from('<4I',b,pos+8)
  assert plat==2 and minimum==0x100000,'not device iOS16'
  builds.append({'platform':plat,'minos':minimum,'sdk':version})
 pos+=size
assert builds
symbols=(here/'out/fairplay/defined-symbols.txt').read_text()
required=['fp_is_macho','fp_parse','fp_attempt','fp_decrypt_file','fp_decrypt_file_ex','fp_heuristic_mode','fp_attempt_describe','fp_attempt_looks_decrypted','fp_attempt_looks_decrypted_legacy']
assert all('_'+n in symbols.split() for n in required)
files=[src/'FairPlayCore/FairPlayCore.c',src/'FairPlayCore/include/FairPlayCore.h',src/'FairPlayCore/include/module.modulemap']
report={'source_commit':'d0dc901cdc6c54c751a673d49b730beba893bb7c','target':'arm64-apple-ios16.0','sdk_path':str(sdk),'sdk_settings_sha256':sha(sdk/'SDKSettings.json'),'sdk_origin':'existing xybp888/iOS-SDKs mirror; full SDK content hash not yet verified','compiler':str(cc.resolve()),'compiler_sha256':sha(cc.resolve()),'inputs':{str(x.relative_to(src)):sha(x) for x in files},'outputs':{n:sha(here/'out/fairplay'/n) for n in ['FairPlayCore.o','libFairPlayCore.a']},'macho_build':builds,'required_definitions':required,'result':'PASS: real relocatable FairPlay C, not complete IPA or runtime decryption verification'}
(here/'out/fairplay/provenance.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(report,indent=2))
