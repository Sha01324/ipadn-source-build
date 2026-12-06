#!/usr/bin/env python3
"""Build pinned AppleAuth+TestFlight static XCFramework slices on macOS/Xcode.

No account/login is used. Source archives are SHA256 checked before safe extraction.
The upstream release does not contain APPLE_AUTH_WITH_TESTFLIGHT; this builds its
pinned source and keeps the real download implementation enabled.
"""
from __future__ import annotations
import argparse, hashlib, json, os, platform, shutil, subprocess, sys, tarfile, tempfile, urllib.request, zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
LOCK = HERE / "vendor/apple-auth-lock.json"

def run(*args, env=None):
    print("+", " ".join(map(str, args)), flush=True)
    subprocess.run([str(x) for x in args], check=True, env=env)

def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""): h.update(block)
    return h.hexdigest()

def fetch(item, cache: Path) -> Path:
    dest = cache / Path(item["url"]).name
    if not dest.exists():
        cache.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(dest.suffix + ".part")
        request = urllib.request.Request(item["url"], headers={"User-Agent": "iPadn-AppleAuth-builder/1"})
        with urllib.request.urlopen(request, timeout=120) as r, tmp.open("wb") as out:
            shutil.copyfileobj(r, out)
        tmp.replace(dest)
    actual = digest(dest)
    if actual != item["sha256"]:
        raise RuntimeError(f"SHA-256 mismatch: {dest.name}: {actual}")
    return dest

def safe_extract(archive: Path, dest: Path) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:*") as tf:
        members = tf.getmembers()
        roots = {Path(m.name).parts[0] for m in members if Path(m.name).parts}
        if len(roots) != 1 or any(Path(m.name).is_absolute() or ".." in Path(m.name).parts for m in members):
            raise RuntimeError(f"Unsafe archive layout: {archive.name}")
        tf.extractall(dest, filter="data")
    root = dest / next(iter(roots))
    if not root.is_dir(): raise RuntimeError(f"Missing archive root: {archive.name}")
    return root

def replace_once(text: str, old: str, new: str, label: str) -> str:
    n = text.count(old)
    if n != 1: raise RuntimeError(f"Upstream {label} anchor changed (expected exactly once, got {n})")
    return text.replace(old, new, 1)

def patch_upstream_builder(source: Path, simulator_arch: str, lzfse: Path) -> Path:
    """Small checked extension of upstream's build_apple.py; source remains pinned."""
    original = source / "tools/build_apple.py"
    text = original.read_text()
    text = replace_once(text, 'import hashlib\n', 'import hashlib\nimport os\n', "PKG_CONFIG environment import")
    text = replace_once(text,
        '    parser.add_argument("--with-client", action="store_true", help="Include the account client and Swift package")\n',
        '    parser.add_argument("--with-client", action="store_true", help="Include the account client and Swift package")\n'
        '    parser.add_argument("--with-testflight", action="store_true", help="Build pinned TestFlight download support")\n'
        '    parser.add_argument("--simulator-arch", choices=("arm64", "x86_64"), default="' + simulator_arch + '")\n',
        "CLI flags")
    text = replace_once(text,
        '        platforms.append(("iphonesimulator", "arm64;x86_64"))\n',
        '        platforms.append(("iphonesimulator", args.simulator_arch))\n', "simulator architectures")
    text = replace_once(text,
        '        prefixes = f"{prefix};{json_prefix}" if args.with_client else str(prefix)\n',
        '        prefixes = f"{prefix};{json_prefix}" if args.with_client else str(prefix)\n'
        '        if args.with_testflight:\n'
        '            prefixes += f";{folder / \'curl-install\'};{folder / \'zip-install\'}"\n'
        '            os.environ["PKG_CONFIG_PATH"] = str(folder / "zip-install/lib/pkgconfig")\n',
        "dependency prefixes")
    text = replace_once(text,
        '            f"-DAPPLE_AUTH_WITH_CLIENT={\'ON\' if args.with_client else \'OFF\'}", "-DAPPLE_AUTH_WITH_CURL=OFF",\n',
        '            f"-DAPPLE_AUTH_WITH_CLIENT={\'ON\' if args.with_client else \'OFF\'}",\n'
        '            f"-DAPPLE_AUTH_WITH_CURL={\'ON\' if args.with_testflight else \'OFF\'}",\n'
        '            f"-DAPPLE_AUTH_WITH_TESTFLIGHT={\'ON\' if args.with_testflight else \'OFF\'}",\n'
        '            "-DFETCHCONTENT_SOURCE_DIR_LZFSE=" + ' + repr(str(lzfse.resolve())) + ',\n',
        "feature flags")
    text = replace_once(text,
        '        run("xcrun", "libtool", "-static", "-o", combined, *sorted((stage / "lib").glob("libapple_auth*.a")),\n'
        '            *sorted((prefix / "lib").rglob("*.a")))\n',
        '        extra = []\n'
        '        if args.with_testflight:\n'
        '            extra = [*sorted((folder / "curl-install/lib").rglob("*.a")),\n'
        '                     *sorted((folder / "zip-install/lib").rglob("*.a"))]\n'
        '        bridge = folder / "tf_archive_bridge.o"\n'
        '        if args.with_testflight:\n'
        '            sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()\n'
        '            bridge_target = f"{architectures}-apple-ios{deployment}" + ("-simulator" if sdk == "iphonesimulator" else "")\n'
        '            run("xcrun", "--sdk", sdk, "clang", "-target", bridge_target, "-isysroot", sdk_path,\n'
        '                "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-I", folder / "zip-install/include",\n'
        '                "-c", ' + repr(str((HERE / "scripts/tf_archive_bridge.c").resolve())) + ', "-o", bridge)\n'
        '            extra.append(bridge)\n'
        '        run("xcrun", "libtool", "-static", "-o", combined, *sorted((stage / "lib").glob("*.a")),\n'
        '            *sorted((prefix / "lib").rglob("*.a")), *extra)\n'
        '        if args.with_testflight:\n'
        '            defined = subprocess.check_output(["xcrun", "nm", "-gU", str(combined)], text=True)\n'
        '            expected = {"_tf_add_sinf", "_tf_zip_open_read", "_tf_zip_close_read", "_tf_zip_count", "_tf_zip_name", "_tf_zip_read", "_tf_free", "_tf_last_error"}\n'
        '            missing = expected - {line.split()[-1] for line in defined.splitlines() if line.split()}\n'
        '            if missing: raise RuntimeError("TFSINF bridge definitions missing: " + str(sorted(missing)))\n',
        "static archive aggregation")
    # The upstream probe only linked the core/client's pre-TestFlight frameworks.
    # force_load now includes curl+libzip objects: mirror their required system links.
    text = replace_once(text,
        '                *(["-framework", "CoreFoundation"] if args.with_client else []),\n',
        '                *(["-framework", "CoreFoundation"] if args.with_client else []),\n'
        '                *(["-lz", "-framework", "Security", "-framework", "SystemConfiguration"] if args.with_testflight else []),\n',
        "TestFlight probe system links")
    staged = source / "tools/prepare_apple_auth_build.py"
    staged.write_text(text)
    return staged

def patch_curl_ios(source: Path):
    cmake = source / "CMakeLists.txt"
    text = cmake.read_text()
    old = '  find_library(CORESERVICES_FRAMEWORK NAMES "CoreServices")\n  mark_as_advanced(CORESERVICES_FRAMEWORK)\n  if(NOT CORESERVICES_FRAMEWORK)\n    message(FATAL_ERROR "CoreServices framework not found")\n  endif()\n  list(APPEND CURL_LIBS "-framework CoreServices")\n'
    scoped = '  if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")\n' + old + '  endif()\n'
    cmake.write_text(replace_once(text, old, scoped, "curl iOS CoreServices lookup"))

def finalize_package_archives(package: Path, extra_notices):
    """Keep both redistributable archives complete after merging static dependencies."""
    licenses = package / "Licenses"; licenses.mkdir(exist_ok=True)
    shared_licenses = package.parent / "licenses"; shared_licenses.mkdir(exist_ok=True)
    for src, name in extra_notices:
        if not src.is_file(): raise RuntimeError(f"Missing upstream license: {src}")
        shutil.copy2(src, licenses / name)
        shutil.copy2(src, shared_licenses / name)
    with zipfile.ZipFile(package.parent / "AppleAuth.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for item in sorted(package.rglob("*")):
            if item.is_file(): archive.write(item, Path("AppleAuth") / item.relative_to(package))
    framework = package.parent / "apple_auth.xcframework"
    if not framework.is_dir(): raise RuntimeError("Missing built XCFramework for packaging")
    with zipfile.ZipFile(package.parent / "apple_auth.xcframework.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for item in sorted(framework.rglob("*")):
            if item.is_file(): archive.write(item, item.relative_to(package.parent))
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
            archive.write(package.parent / name, name)
        for item in sorted(shared_licenses.rglob("*")):
            if item.is_file(): archive.write(item, item.relative_to(package.parent))

def build_dep(name: str, src: Path, prefix: Path, sdk: str, arch: str, deploy: str, extra=()):
    bld = prefix.parent / (name + "-build")
    args = ["cmake", "-S", src, "-B", bld, "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
            f"-DCMAKE_OSX_SYSROOT={sdk}", f"-DCMAKE_OSX_ARCHITECTURES={arch}",
            f"-DCMAKE_OSX_DEPLOYMENT_TARGET={deploy}", "-DCMAKE_SYSTEM_NAME=iOS",
            "-DBUILD_SHARED_LIBS=OFF",
            "-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY", "-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY",
            f"-DCMAKE_INSTALL_PREFIX={prefix}", *extra]
    run(*args); run("cmake", "--build", bld, "--parallel", "3"); run("cmake", "--install", bld)

def package_is_prepared(lock: dict) -> bool:
    target = HERE / "vendor/AppleAuth"
    if not target.exists(): return False
    stamp = target / ".prepare-stamp.json"
    if not stamp.is_file():
        raise RuntimeError(f"Refusing to overwrite unmanaged package directory: {target}")
    saved = json.loads(stamp.read_text())
    if saved.get("lock_sha256") != hashlib.sha256(LOCK.read_bytes()).hexdigest():
        raise RuntimeError("AppleAuth stamp lock mismatch; remove generated vendor/AppleAuth before rebuilding")
    if saved.get("script_sha256") != digest(Path(__file__)) or saved.get("bridge_sha256") != digest(HERE / "scripts/tf_archive_bridge.c") or saved.get("wrapper_sha256") != digest(HERE / "scripts/tf_archive_bridge.swift"):
        raise RuntimeError("AppleAuth builder/bridge changed; remove the generated vendor/AppleAuth before rebuilding")
    if not saved.get("files") or "Package.swift" not in saved["files"]:
        raise RuntimeError("AppleAuth stamp has no complete package manifest")
    for rel, expected in saved["files"].items():
        path = target / rel
        if not path.is_file() or digest(path) != expected:
            raise RuntimeError(f"Generated AppleAuth package was modified: {rel}")
    print(f"AppleAuth package already prepared for this lock: {target}")
    return True

def install_package(package: Path, lock: dict, output: Path, sdk_version: list[str]):
    """Install the built local package at the stable path consumed by the Xcode generator."""
    vendor = HERE / "vendor"
    target = vendor / "AppleAuth"
    if package_is_prepared(lock): return
    stage = Path(tempfile.mkdtemp(prefix=".AppleAuth-stage-", dir=vendor))
    try:
        shutil.copytree(package, stage / "AppleAuth")
        staged = stage / "AppleAuth"
        files = {}
        for p in sorted(staged.rglob("*")):
            if p.is_file(): files[str(p.relative_to(staged))] = digest(p)
        stamp_data = {"lock_sha256": hashlib.sha256(LOCK.read_bytes()).hexdigest(),
                      "script_sha256": digest(Path(__file__)), "bridge_sha256": digest(HERE / "scripts/tf_archive_bridge.c"), "wrapper_sha256": digest(HERE / "scripts/tf_archive_bridge.swift"), "upstream_commit": lock["upstream"]["commit"],
                      "xcodebuild": sdk_version, "outputs": str(output), "files": files}
        (staged / ".prepare-stamp.json").write_text(json.dumps(stamp_data, indent=2) + "\n")
        shutil.move(str(staged), str(target))
    finally:
        shutil.rmtree(stage, ignore_errors=True)

def prepare(args):
    if sys.platform != "darwin": raise SystemExit("prepare_apple_auth.py requires macOS/Xcode; use --check elsewhere")
    for tool in ("cmake", "ninja", "xcrun", "xcodebuild", "swiftc", "pkg-config"):
        if not shutil.which(tool): raise SystemExit(f"Missing tool: {tool}")
    lock = json.loads(LOCK.read_text()); deps = lock["dependencies"]
    if package_is_prepared(lock): return
    work = args.output.resolve(); downloads = work / "downloads"; srcdir = work / "sources"
    work.mkdir(parents=True, exist_ok=True)
    repo_archive = fetch({"url": lock["upstream"]["archive_url"], "sha256": lock["upstream"]["archive_sha256"]}, downloads)
    source = safe_extract(repo_archive, srcdir / "apple-auth")
    curl_src = safe_extract(fetch(deps["curl"], downloads), srcdir / "curl")
    patch_curl_ios(curl_src)
    zip_src = safe_extract(fetch(deps["libzip"], downloads), srcdir / "libzip")
    lzfse_src = safe_extract(fetch(deps["lzfse"], downloads), srcdir / "lzfse")
    # Seed the official builder's own checksum-verified MbedTLS/json downloads.
    for sdk in ("iphoneos", "iphonesimulator"):
        folder = work / sdk; folder.mkdir(parents=True, exist_ok=True)
        for key, filename in (("mbedtls", "mbedtls-3.6.5.tar.bz2"), ("nlohmann_json", "json.tar.xz")):
            shutil.copy2(fetch(deps[key], downloads), folder / filename)
    # Build only the host simulator architecture plus device arm64.
    machine = platform.machine().lower()
    simulator_arch = args.simulator_arch or ("arm64" if machine in ("arm64", "aarch64") else "x86_64")
    builder = patch_upstream_builder(source, simulator_arch, lzfse_src)
    xcode = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    if not xcode or not Path(xcode).exists(): raise SystemExit("Active Xcode is not selected")
    env = os.environ.copy()
    for sdk in ("iphoneos", "iphonesimulator"):
        arch = "arm64" if sdk == "iphoneos" else simulator_arch
        deploy = "16.0"  # Match iPadn/TestFlightKit; avoid unsupported libc++ iOS 13 targets.
        folder = work / sdk
        curl_prefix, zip_prefix = folder / "curl-install", folder / "zip-install"
        common = [f"-DCMAKE_OSX_SYSROOT={sdk}", f"-DCMAKE_OSX_ARCHITECTURES={arch}",
                  f"-DCMAKE_OSX_DEPLOYMENT_TARGET={deploy}", "-DCMAKE_SYSTEM_NAME=iOS",
                  "-DBUILD_SHARED_LIBS=OFF"]
        build_dep("curl", curl_src, curl_prefix, sdk, arch, deploy,
            [*common, "-DBUILD_CURL_EXE=OFF", "-DBUILD_TESTING=OFF", "-DBUILD_STATIC_LIBS=ON", "-DCURL_USE_SECTRANSP=ON",
             "-DCURL_USE_OPENSSL=OFF", "-DCURL_USE_LIBPSL=OFF", "-DCURL_USE_LIBSSH2=OFF",
             "-DCURL_USE_LIBSSH=OFF", "-DCURL_ZLIB=OFF", "-DCURL_BROTLI=OFF", "-DCURL_ZSTD=OFF",
             "-DUSE_NGHTTP2=OFF", "-DUSE_NGTCP2=OFF", "-DUSE_QUICHE=OFF", "-DCURL_ENABLE_EXPORT_TARGET=ON"])
        build_dep("libzip", zip_src, zip_prefix, sdk, arch, deploy,
            [*common, "-DENABLE_COMMONCRYPTO=ON", "-DENABLE_GNUTLS=OFF", "-DENABLE_MBEDTLS=OFF",
             "-DENABLE_OPENSSL=OFF", "-DENABLE_WINDOWS_CRYPTO=OFF", "-DENABLE_BZIP2=OFF",
             "-DENABLE_LZMA=OFF", "-DENABLE_ZSTD=OFF", "-DBUILD_TOOLS=OFF", "-DBUILD_REGRESS=OFF",
             "-DBUILD_EXAMPLES=OFF", "-DBUILD_DOC=OFF"])
        env["PKG_CONFIG_PATH"] = str(zip_prefix / "lib/pkgconfig") + os.pathsep + env.get("PKG_CONFIG_PATH", "")
    run(sys.executable, builder, "--with-client", "--with-testflight", "--deployment-target", "16.0",
        "--output", work, "--simulator-arch", simulator_arch, env=env)
    package = work / "package/AppleAuth"
    # TFLogin uses upstream loginStoreWithPET directly; do not invent a session import API.
    package_file = package / "Package.swift"
    package_text = package_file.read_text()
    package_text = replace_once(package_text, '.iOS(.v13)', '.iOS(.v16)', "package deployment alignment")
    # Keep the native compatibility wrapper in the product that owns its archive.
    # An automatic product can safely become dynamic: its public Swift methods
    # reference all C bridge entries before downstream TestFlightKit is linked.
    shutil.copy2(HERE / "scripts/tf_archive_bridge.swift", package / "Sources/AppleAuth/TFArchiveBridge.swift")
    package_text = replace_once(package_text,
        '.linkedLibrary("c++"), .linkedFramework("CoreFoundation")',
        '.linkedLibrary("c++"), .linkedLibrary("z"), .linkedFramework("CoreFoundation"), '
        '.linkedFramework("Security"), .linkedFramework("SystemConfiguration")',
        "Swift package system links")
    package_file.write_text(package_text)
    # Preserve notices in the consumed Swift package and independent XCFramework ZIP.
    finalize_package_archives(package, ((curl_src / "COPYING", "curl-COPYING.txt"),
                                       (zip_src / "LICENSE", "libzip-LICENSE.txt"),
                                       (lzfse_src / "LICENSE", "LZFSE-LICENSE.txt")))
    sums=[]
    install_package(package, lock, work, subprocess.check_output(["xcodebuild", "-version"], text=True).splitlines())
    for p in sorted((work / "package").rglob("*.zip")):
        sums.append(f"{digest(p)}  {p.name}")
    (work / "package/SHA256SUMS").write_text("\n".join(sums)+"\n")
    (work / "package/BUILD-PROVENANCE.json").write_text(json.dumps({
        "lock": str(LOCK.relative_to(HERE)), "upstream_tag": lock["upstream"]["tag"],
        "upstream_commit": lock["upstream"]["commit"], "testflight": True,
        "curl_tls": "Secure Transport", "device": "arm64", "simulator": simulator_arch,
        "sdk": subprocess.check_output(["xcodebuild", "-version"], text=True).splitlines()
    }, indent=2)+"\n")
    print(f"Prepared source-built AppleAuth package: {work / 'package/AppleAuth'}")

def check():
    lock=json.loads(LOCK.read_text())
    assert lock["upstream"]["commit"] == "98c862f7bebc8283a9b87f1578e703f0765dc81d"
    for name,item in lock["dependencies"].items():
        assert len(item["sha256"]) == 64 and all(c in "0123456789abcdef" for c in item["sha256"]), name
        assert item["url"].startswith("https://"), name
    assert lock["dependencies"]["curl"]["tls_backend"] == "Apple Secure Transport"
    assert {"HTTP", "HTTPS"} <= set(lock["dependencies"]["curl"]["features"])
    script=Path(__file__).read_text()
    for required in ("APPLE_AUTH_WITH_TESTFLIGHT", "APPLE_AUTH_WITH_CURL", "CURL_USE_SECTRANSP", "loginStoreWithPET", "libtool", "SystemConfiguration"):
        assert required in script, required
    print("offline check: lock/schema/build invariants OK; no Xcode build was run")

if __name__ == "__main__":
    ap=argparse.ArgumentParser(); ap.add_argument("--check",action="store_true"); ap.add_argument("--output",type=Path,default=HERE/"build/apple-auth"); ap.add_argument("--simulator-arch",choices=("arm64","x86_64"))
    a=ap.parse_args()
    if a.check: check()
    else: prepare(a)
