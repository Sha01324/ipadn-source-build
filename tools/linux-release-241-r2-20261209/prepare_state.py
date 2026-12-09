from pathlib import Path
import hashlib,json
from pygments.lexers import SwiftLexer
from pygments.token import Name
ALIAS='IPadnLinuxLegacyState'
DECL='import SwiftUI\ntypealias '+ALIAS+'<Value> = SwiftUI.State<Value>\n'
def digest(b):return hashlib.sha256(b).hexdigest()
def rewrite(text):
 assert ALIAS not in text,'unexpected alias collision'
 positions=[i for i,t,v in SwiftLexer().get_tokens_unprocessed(text) if t in Name and v=='State' and i>0 and text[i-1]=='@']
 out=text
 for i in reversed(positions):out=out[:i]+ALIAS+out[i+5:]
 restored=out.replace('@'+ALIAS,'@State')
 assert restored==text,'non-reversible transformation'
 return out,len(positions)
def prepare(files,root,dest):
 root=Path(root);dest=Path(dest);records=[];result=[]
 for f in sorted(map(Path,files)):
  before=f.read_bytes();text=before.decode('utf-8');new,n=rewrite(text);after=new.encode('utf-8')
  p=dest/f.relative_to(root);p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes(after);assert f.read_bytes()==before
  result.append(p);records.append({'source':str(f),'compiled':str(p),'source_sha256':digest(before),'compiled_sha256':digest(after),'state_attribute_count':n})
 alias=dest/'IPadnLinuxStateCompatibility.swift';assert not alias.exists();alias.write_text(DECL);result.append(alias)
 report={'schema':'ipadn-state-compat/v1','adaptation':'@State -> @'+ALIAS+'; real SwiftUI.State typealias','semantics':'traditional SDK property wrapper; no claim of identical new macro lazy storage/runtime behavior','frozen_sources_modified':False,'files':records,'attributes':sum(r['state_attribute_count'] for r in records),'alias':{'path':str(alias),'sha256':digest(alias.read_bytes())},'tests':'No XCTest or device runtime validation'}
 (dest/'STATE-COMPATIBILITY.json').write_text(json.dumps(report,indent=2));return result,report
