#!/bin/sh
# No Swift compilation, signing, install or source mutation.
set -eu
HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
SRC=${IPADN_SOURCE:-/var/minis/shared/ipadn-audit/feature-work/iPadn-iOS}
SDK=${SDKROOT:-/root/.ios-sdk/iPhoneOS27.1.sdk}
CC=${CC:-/usr/local/swift/bin/clang}
mkdir -p "$HERE/out/fairplay"
"$CC" --version > "$HERE/out/fairplay/compiler-version.txt"
"$CC" -target arm64-apple-ios16.0 -isysroot "$SDK" -std=gnu17 -O2 -fPIC -Wall -Wextra \
  -I "$SRC/FairPlayCore/include" -c "$SRC/FairPlayCore/FairPlayCore.c" \
  -o "$HERE/out/fairplay/FairPlayCore.o" > "$HERE/out/fairplay/compile.log" 2>&1
llvm-objdump --macho --private-headers "$HERE/out/fairplay/FairPlayCore.o" > "$HERE/out/fairplay/macho.txt"
llvm-nm --defined-only --extern-only "$HERE/out/fairplay/FairPlayCore.o" > "$HERE/out/fairplay/defined-symbols.txt"
llvm-nm --undefined-only "$HERE/out/fairplay/FairPlayCore.o" > "$HERE/out/fairplay/undefined-symbols.txt"
llvm-ar rcs "$HERE/out/fairplay/libFairPlayCore.a" "$HERE/out/fairplay/FairPlayCore.o"
python3 "$HERE/verify_fairplay.py" "$SRC" "$SDK" "$CC"
