import unittest,tempfile
from pathlib import Path
from prepare_state import rewrite,prepare,ALIAS
class Tests(unittest.TestCase):
 def test_exact(self):
  s='@State private var x=0\n@StateObject var y=Y()\n';r,n=rewrite(s);self.assertEqual(n,1);self.assertEqual(r,'@'+ALIAS+' private var x=0\n@StateObject var y=Y()\n')
 def test_comments(self):
  s='// @State\n/* @State */\n@State var x=0';r,n=rewrite(s);self.assertEqual(n,1);self.assertTrue(r.startswith('// @State\n/* @State */'))
 def test_strings(self):
  for s in ['let a="@State"','let a=#"@State"#','let a="""\n@State\n"""']:
   self.assertEqual(rewrite(s),(s,0))
 def test_qualified_unchanged(self):self.assertEqual(rewrite('@SwiftUI.State var a=0'),('@SwiftUI.State var a=0',0))
 def test_collision(self):
  with self.assertRaises(AssertionError):rewrite('typealias '+ALIAS+' = Int')
 def test_scope(self):
  with tempfile.TemporaryDirectory() as d:
   p=Path(d);src=p/'src';src.mkdir();f=src/'A.swift';s='import SwiftUI\n@State var x=0';f.write_text(s);files,r=prepare([f],src,p/'out');self.assertEqual(f.read_text(),s);self.assertEqual(r['attributes'],1);self.assertEqual(len(files),2);self.assertFalse(r['frozen_sources_modified'])
if __name__=='__main__':unittest.main()
