#!/usr/bin/env python3
import os,sys,json,hashlib,shutil,subprocess,plistlib,importlib.util
from pathlib import Path
ROOT=Path.cwd(); SRC=ROOT/'iPadn-iOS'; OUT=ROOT/'native-out'; W=ROOT/'native-work'; W.mkdir(exist_ok=True); OUT.mkdir(exist_ok=True)
kind=sys.argv[1]
def run(*a,**kw):
 print('+',' '.join(map(str,a)),flush=True); return subprocess.run(list(map(str,a)),check=True,**kw)
def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def clone(url,commit,d):
 run('git','clone','--filter=blob:none','--no-checkout',url,d); run('git','-C',d,'checkout','--detach',commit)
 assert subprocess.check_output(['git','-C',str(d),'rev-parse','HEAD'],text=True).strip()==commit
SDKCOMMIT='4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff'
sdkrepo=W/'sdk'; run('git','clone','--filter=blob:none','--no-checkout','https://github.com/xybp888/iOS-SDKs.git',sdkrepo)
run('git','-C',sdkrepo,'sparse-checkout','set','iPhoneOS27.1.sdk');run('git','-C',sdkrepo,'checkout','--detach',SDKCOMMIT)
assert subprocess.check_output(['git','-C',str(sdkrepo),'rev-parse','HEAD'],text=True).strip()==SDKCOMMIT
SDK=sdkrepo/'iPhoneOS27.1.sdk'; assert sha(SDK/'SDKSettings.json')=='569805cc3f63c4b414a7dcc2766d9ff780caba748a5526ee6b785a56a7a0417d'
# Only text target declarations are normalized; preserve before/after hashes.
import re
sdkfiles={}
for f in sorted(SDK.rglob('*')):
 if f.is_file() and not f.is_symlink():sdkfiles[str(f.relative_to(SDK))]=sha(f)
(OUT/'sdk-original-files.json').write_text(json.dumps(sdkfiles,sort_keys=True))
patches={}
for f in SDK.rglob('*.tbd'):
 text=f.read_text(); old=text
 def target(m):
  items=[x.strip() for x in m.group(2).split(',') if 'arm64e.x1' not in x]
  if 'arm64e-ios' in items and 'arm64-ios' not in items:items.insert(0,'arm64-ios')
  return m.group(1)+'[ '+', '.join(items)+' ]'
 text=re.sub(r'^(\s*(?:-\s*)?targets:\s*)\[(.*)\]$',target,text,flags=re.M)
 if text!=old:
  before=sha(f);f.write_text(text);patches[str(f.relative_to(SDK))]={'before':before,'after':sha(f)}
(OUT/'sdk-tbd-normalization.json').write_text(json.dumps(patches,indent=2))
# A real Darwin cross toolchain, never an xcrun/Xcode impersonator.
TC=W/'ios.cmake'; TC.write_text('''set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_OSX_ARCHITECTURES arm64)
set(CMAKE_OSX_DEPLOYMENT_TARGET 16.0)
set(CMAKE_OSX_SYSROOT "'''+str(SDK)+'''")
set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_C_COMPILER_TARGET arm64-apple-ios16.0)
set(CMAKE_CXX_COMPILER_TARGET arm64-apple-ios16.0)
set(CMAKE_ASM_COMPILER clang)
set(CMAKE_ASM_COMPILER_TARGET arm64-apple-ios16.0)
set(CMAKE_AR llvm-ar)
set(CMAKE_RANLIB llvm-ranlib)
set(CMAKE_C_ARCHIVE_CREATE "<CMAKE_AR> qc <TARGET> <LINK_FLAGS> <OBJECTS>")
set(CMAKE_CXX_ARCHIVE_CREATE "<CMAKE_AR> qc <TARGET> <LINK_FLAGS> <OBJECTS>")
set(CMAKE_C_ARCHIVE_FINISH "<CMAKE_RANLIB> <TARGET>")
set(CMAKE_CXX_ARCHIVE_FINISH "<CMAKE_RANLIB> <TARGET>")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld")
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_TRY_COMPILE_TARGET_TYPE EXECUTABLE)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
''')
P=W/'prefix'; P.mkdir(exist_ok=True)
def cmake(name,source,extra=(),install=True):
 b=W/(name+'-build')
 run('cmake','-S',source,'-B',b,'-G','Ninja',f'-DCMAKE_TOOLCHAIN_FILE={TC}','-DCMAKE_BUILD_TYPE=Release','-DBUILD_SHARED_LIBS=OFF',f'-DCMAKE_INSTALL_PREFIX={P}',f'-DCMAKE_PREFIX_PATH={P}',f'-DCMAKE_FIND_ROOT_PATH={P};{SDK}',*extra)
 run('cmake','--build',b,'--parallel','4')
 if install:run('cmake','--install',b)
 return b
provenance={'kind':kind,'production_commit':'d0dc901cdc6c54c751a673d49b730beba893bb7c','target':'arm64-apple-ios16.0','sdk_source':'xybp888/iOS-SDKs','sdk_commit':SDKCOMMIT,'sdksettings_sha256':sha(SDK/'SDKSettings.json'),'compiler':subprocess.check_output(['clang','--version'],text=True),'compiler_sha256':sha(shutil.which('clang')),'run_id':os.environ.get('GITHUB_RUN_ID'),'build_commit':os.environ.get('GITHUB_SHA')}
(OUT/'toolchain.cmake').write_bytes(TC.read_bytes())
(OUT/'provenance.json').write_text(json.dumps(provenance,indent=2))
if kind=='appleauth':
 spec=importlib.util.spec_from_file_location('recipe',SRC/'scripts/prepare_apple_auth.py'); m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
 lock=json.loads((SRC/'vendor/apple-auth-lock.json').read_text()); sources={}
 for key,item in [('apple-auth',{'url':lock['upstream']['archive_url'],'sha256':lock['upstream']['archive_sha256']}),*lock['dependencies'].items()]:
  sources[key]=m.safe_extract(m.fetch(item,W/'downloads'),W/'sources'/key)
 provenance['lock']=lock; provenance['lock_sha256']=sha(SRC/'vendor/apple-auth-lock.json')
 m.patch_curl_ios(sources['curl'])
 cmake('mbedtls',sources['mbedtls'],['-DENABLE_TESTING=OFF','-DENABLE_PROGRAMS=OFF','-DUSE_SHARED_MBEDTLS_LIBRARY=OFF','-DUSE_STATIC_MBEDTLS_LIBRARY=ON'])
 cmake('json',sources['nlohmann_json'],['-DJSON_BuildTests=OFF'])
 cmake('curl',sources['curl'],['-DBUILD_CURL_EXE=OFF','-DBUILD_TESTING=OFF','-DBUILD_STATIC_LIBS=ON','-DCURL_USE_SECTRANSP=ON','-DCURL_USE_OPENSSL=OFF','-DCURL_USE_LIBPSL=OFF','-DCURL_USE_LIBSSH2=OFF','-DCURL_USE_LIBSSH=OFF','-DCURL_ZLIB=OFF','-DCURL_BROTLI=OFF','-DCURL_ZSTD=OFF','-DUSE_NGHTTP2=OFF','-DUSE_NGTCP2=OFF','-DUSE_QUICHE=OFF','-DCURL_ENABLE_EXPORT_TARGET=ON'])
 cmake('zip',sources['libzip'],['-DENABLE_COMMONCRYPTO=ON','-DENABLE_GNUTLS=OFF','-DENABLE_MBEDTLS=OFF','-DENABLE_OPENSSL=OFF','-DENABLE_WINDOWS_CRYPTO=OFF','-DENABLE_BZIP2=OFF','-DENABLE_LZMA=OFF','-DENABLE_ZSTD=OFF','-DBUILD_TOOLS=OFF','-DBUILD_REGRESS=OFF','-DBUILD_EXAMPLES=OFF','-DBUILD_DOC=OFF'])
 os.environ['PKG_CONFIG_PATH']=str(P/'lib/pkgconfig'); os.environ['PKG_CONFIG_LIBDIR']=str(P/'lib/pkgconfig')
 cmake('auth',sources['apple-auth'],['-DAPPLE_AUTH_WITH_CLIENT=ON','-DAPPLE_AUTH_WITH_CURL=ON','-DAPPLE_AUTH_WITH_TESTFLIGHT=ON','-DAPPLE_AUTH_BUILD_EXAMPLES=OFF',f'-DFETCHCONTENT_SOURCE_DIR_LZFSE={sources["lzfse"]}'])
 bridge=W/'tf_archive_bridge.o'; run('clang','-target','arm64-apple-ios16.0','-isysroot',SDK,'-std=c11','-Wall','-Wextra','-Werror','-O2','-I',P/'include','-c',SRC/'scripts/tf_archive_bridge.c','-o',bridge)
 archives=sorted((P/'lib').rglob('*.a')); combined=OUT/'libapple_auth.a'
 # llvm-ar MRI combines archive contents instead of embedding nested archives.
 script=f'CREATE {combined}\n'+''.join(f'ADDLIB {a}\n' for a in archives)+f'ADDMOD {bridge}\nSAVE\nEND\n'
 run('llvm-ar','-M',input=script,text=True)
 package=OUT/'source/vendor/AppleAuth'; shutil.copytree(sources['apple-auth']/'swift/AppleAuth',package,ignore=shutil.ignore_patterns('.build','.swiftpm','Artifacts'))
 xc=package/'Artifacts/apple_auth.xcframework'; sl=xc/'ios-arm64'; sl.mkdir(parents=True)
 shutil.copyfile(combined,sl/'libapple_auth.a'); shutil.copytree(P/'include',sl/'Headers')
 (sl/'Headers/module.modulemap').write_text('module apple_auth {\n header "apple_auth/client_c_api.h"\n export *\n}\n')
 (xc/'Info.plist').write_bytes(plistlib.dumps({'CFBundlePackageType':'XFWK','XCFrameworkFormatVersion':'1.0','AvailableLibraries':[{'LibraryIdentifier':'ios-arm64','LibraryPath':'libapple_auth.a','HeadersPath':'Headers','SupportedArchitectures':['arm64'],'SupportedPlatform':'ios'}]}))
 shutil.copyfile(SRC/'scripts/tf_archive_bridge.swift',package/'Sources/AppleAuth/TFArchiveBridge.swift')
 pf=package/'Package.swift'; txt=pf.read_text().replace('.iOS(.v13)','.iOS(.v16)').replace('.linkedLibrary("c++"), .linkedFramework("CoreFoundation")','.linkedLibrary("c++"), .linkedLibrary("z"), .linkedFramework("CoreFoundation"), .linkedFramework("Security"), .linkedFramework("SystemConfiguration")'); pf.write_text(txt)
 lic=package/'Licenses'; lic.mkdir(exist_ok=True)
 for key,name in [('apple-auth','LICENSE'),('mbedtls','LICENSE'),('nlohmann_json','LICENSE.MIT'),('curl','COPYING'),('libzip','LICENSE'),('lzfse','LICENSE')]: shutil.copyfile(sources[key]/name,lic/(key+'-'+name+'.txt'))
 for name in ['LICENSE','THIRD_PARTY_NOTICES.md']:shutil.copyfile(sources['apple-auth']/name,package/name)
 shutil.copytree(sources['apple-auth']/'LICENSES',lic,dirs_exist_ok=True)
 provenance['features']={'TESTFLIGHT':True,'CLIENT':True,'CURL':True,'curl_tls':'SecureTransport','zip_crypto':'CommonCrypto'}
else:
 uc=W/'unicorn'; ip=W/'ipatool'; clone('https://github.com/Naville/unicorn.git','53471ef9cf480fab094bf13db3e5d2f9e2c30dc5',uc);clone('https://github.com/majd/ipatool.git','4484b55d366e177ae6c89758c61588712c572fad',ip)
 run('patch','-d',ip,'-p1','-i',SRC/'scripts/ipatool-guest-timeout.patch')
 # Upstream's two manual compiler probes omit CMake's cross target; fix those exact probes.
 cf=uc/'CMakeLists.txt'; original=cf.read_text(); text=original
 old='execute_process(COMMAND ${CMAKE_C_COMPILER} -dM -E -'
 assert text.count(old)==1; text=text.replace(old,'execute_process(COMMAND ${CMAKE_C_COMPILER} --target=${CMAKE_C_COMPILER_TARGET} -dM -E -')
 old='set(EXTRA_CFLAGS "${EXTRA_CFLAGS}-fPIC")'
 assert text.count(old)==1; text=text.replace(old,'set(EXTRA_CFLAGS "${EXTRA_CFLAGS}-fPIC --target=${CMAKE_C_COMPILER_TARGET}")')
 old='        --cc=${CMAKE_C_COMPILER}\n'
 assert text.count(old)==1; text=text.replace(old,old+'        --extra-ldflags=-fuse-ld=lld\n')
 cf.write_text(text); (OUT/'unicorn-CMakeLists-original.txt').write_text(original);(OUT/'unicorn-CMakeLists-patched.txt').write_text(text)
 os.environ['ARCHFLAGS']='-arch arm64'
 b=cmake('unicorn',uc,['-DUNICORN_ARCH=x86','-DUNICORN_INTERPRETER=ON','-DUNICORN_BUILD_TESTS=OFF','-DUNICORN_INSTALL=OFF',f'-Dlib_tool={shutil.which("llvm-libtool-darwin")}'],False)
 assert 'UNICORN_INTERPRETER:BOOL=ON' in (b/'CMakeCache.txt').read_text();shutil.copyfile(b/'libunicorn.a',OUT/'libunicorn.a')
 tool=ip/'tools/ipadn-macpkg';tool.mkdir(parents=True);shutil.copyfile(SRC/'MacPKGBridge/bridge.go',tool/'bridge.go')
 env=os.environ.copy();env.update({'GOOS':'ios','GOARCH':'arm64','CGO_ENABLED':'1','CC':'clang','CXX':'clang++','SDKROOT':str(SDK),'IPHONEOS_DEPLOYMENT_TARGET':'16.0','CGO_CFLAGS':f'-target arm64-apple-ios16.0 -isysroot {SDK}','CGO_LDFLAGS':f'-target arm64-apple-ios16.0 -isysroot {SDK} -fuse-ld=lld'})
 run('go','build','-trimpath','-buildmode=c-archive','-o',OUT/'libiPadnMacPKG.a','./tools/ipadn-macpkg',cwd=ip,env=env)
 for name in ['go.mod','go.sum']:shutil.copyfile(ip/name,OUT/name)
 shutil.copyfile(uc/'COPYING',OUT/'Unicorn-GPL-2.0.txt');shutil.copyfile(ip/'LICENSE',OUT/'ipatool-MIT.txt')
 provenance.update({'go_version':subprocess.check_output(['go','version'],text=True),'unicorn_commit':'53471ef9cf480fab094bf13db3e5d2f9e2c30dc5','ipatool_commit':'4484b55d366e177ae6c89758c61588712c572fad','unicorn_interpreter':True,'guest_timeout_patch_sha256':sha(SRC/'scripts/ipatool-guest-timeout.patch')})
for a in OUT.glob('*.a'):
 with (OUT/(a.name+'.nm.txt')).open('w') as f:run('llvm-nm','-g',a,stdout=f)
 with (OUT/(a.name+'.objdump.txt')).open('w') as f:run('llvm-objdump','--macho','--private-headers',a,stdout=f)
provenance['outputs']={str(p.relative_to(OUT)):sha(p) for p in OUT.rglob('*') if p.is_file() and p.name!='provenance.json'}
(OUT/'provenance.json').write_text(json.dumps(provenance,indent=2)+'\n')
print('BUILD COMPLETE',kind,flush=True)
