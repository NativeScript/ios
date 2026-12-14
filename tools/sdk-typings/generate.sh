#!/usr/bin/env bash
# Generates the iOS SDK typings for @nativescript/types-ios from the active
# Xcode's simulator SDK, in two variants:
#
#   global/   objc-<arch>/objc!<Module>.d.ts and ios.d.ts, the layout
#             types-ios ships today
#   modules/  the same file names, each a stub over ns-native/global!<Module>.d.ts,
#             which re-exposes the ns:native/ios/<Module> module from
#             ns-native/ns!<Module>.d.ts as globals
#
# Only SDK modules are generated. types-ios also ships typings for frameworks
# that come from @nativescript/core (TNSWidgets, NativeScriptEmbedder, ...) and
# its hand-kept runtime.d.ts, interop.d.ts and common.d.ts: merge a variant into
# types-ios/src/lib/ios rather than replacing the directory.
#
# Usage: generate.sh --out <dir> [--generator-dir <dir>] [--arch <x86_64|arm64>]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
GENERATOR_DIR="$ROOT/metadata-generator/build/bin"
# types-ios ships the x86_64 simulator set; arm64 adds arm64-only C APIs
# (Hypervisor, BrowserEngineCore JIT helpers).
ARCH=x86_64
OUT=

while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT=$2; shift ;;
        --generator-dir) GENERATOR_DIR=$2; shift ;;
        --arch)
            case "$2" in
                x86_64|arm64) ARCH=$2 ;;
                *) echo "unsupported arch: $2" >&2; exit 2 ;;
            esac
            shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -n "$OUT" ] || { echo "--out is required" >&2; exit 2; }
[ -x "$GENERATOR_DIR/objc-metadata-generator" ] || { echo "no objc-metadata-generator in $GENERATOR_DIR" >&2; exit 2; }

SDK_PATH=$(xcrun --sdk iphonesimulator --show-sdk-path)
SDK_VERSION=$(xcrun --sdk iphonesimulator --show-sdk-version)
XCODE=$(xcodebuild -version | paste -sd ' ' -)

# C shims no framework typings take types from, kept out of the globals of both
# variants. The module variant keeps their ns!<Module> files: index.d.ts and
# other modules reference them.
PRUNED=(libunwind libxml2 rpc _Builtin_intrinsics _Builtin_stdatomic libkern unwind xlocale)
REQUIRED=(ObjectiveC Foundation CoreFoundation CoreGraphics QuartzCore UIKit Darwin Dispatch)
MIN_MODULES=150

rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
RAW="$OUT/raw"
mkdir -p "$RAW"

# The arguments mirror build-step-metadata-generator.py for the app template:
# the triple carries the SDK version (not the deployment target) so every API
# is emitted, and the template builds without clang modules.
(
    cd "$GENERATOR_DIR"
    ./objc-metadata-generator \
        -output-bin "$RAW/metadata.bin" \
        -output-umbrella "$RAW/umbrella.h" \
        -output-typescript "$RAW/global" \
        -output-typescript-modules "$RAW/modules" \
        Xclang \
        -isysroot "$SDK_PATH" \
        -std=gnu17 \
        -target "$ARCH-apple-ios$SDK_VERSION-simulator" \
        -F"$SDK_PATH/System/Library/SubFrameworks" \
        -DDEBUG=1
) > "$RAW/generator-stdout.log" 2> "$OUT/generator-stderr.log"

module_count=$(find "$RAW/global" -name 'objc!*.d.ts' | wc -l | tr -d ' ')
if [ "$module_count" -lt "$MIN_MODULES" ]; then
    echo "error: only $module_count modules generated (expected at least $MIN_MODULES); see $OUT/generator-stderr.log" >&2
    exit 1
fi
for module in "${REQUIRED[@]}"; do
    for file in "$RAW/global/objc!$module.d.ts" "$RAW/modules/ns!$module.d.ts" "$RAW/modules/global!$module.d.ts"; do
        [ -s "$file" ] || { echo "error: $file was not generated" >&2; exit 1; }
    done
done

HEADER="// iPhoneSimulator $SDK_VERSION SDK ($XCODE), $ARCH"
LIB_DIR="objc-$ARCH"

write_entry() {
    local lib=$1
    {
        printf '%s\n' "$HEADER"
        printf '%s\n' '/// <reference path="runtime.d.ts" />'
        find "$lib/$LIB_DIR" -name 'objc!*.d.ts' -exec basename {} \; | LC_ALL=C sort |
            while IFS= read -r name; do
                printf '/// <reference path="%s/%s" />\n' "$LIB_DIR" "$name"
            done
    } > "$lib/ios.d.ts"
}

# Global variant.
GLOBAL_LIB="$OUT/global/lib/ios"
mkdir -p "$GLOBAL_LIB/$LIB_DIR"
cp "$RAW/global/"objc\!*.d.ts "$GLOBAL_LIB/$LIB_DIR/"
for module in "${PRUNED[@]}"; do
    rm -f "$GLOBAL_LIB/$LIB_DIR/objc!$module.d.ts"
done
# <time.h>'s `extern long timezone` shadows the `struct timezone` handle that
# Darwin's settimeofday() takes, and nothing references the global.
perl -0pi -e 's/\ndeclare var timezone: number;\n//' "$GLOBAL_LIB/$LIB_DIR/objc!_DarwinFoundation2.d.ts"
write_entry "$GLOBAL_LIB"

# Module variant.
MODULES_LIB="$OUT/modules/lib/ios"
NATIVE_DIR="$MODULES_LIB/ns-native"
mkdir -p "$NATIVE_DIR" "$MODULES_LIB/$LIB_DIR"
cp "$RAW/modules/"*.d.ts "$NATIVE_DIR/"
for module in "${PRUNED[@]}"; do
    rm -f "$NATIVE_DIR/global!$module.d.ts"
    find "$NATIVE_DIR" -name '*.d.ts' ! -name 'ns!*' -exec \
        perl -ni -e "print unless m{^/// <reference path=\"\\./global!\\Q$module\\E\\.d\\.ts\" />\$}" {} +
done
find "$NATIVE_DIR" -name 'global!*.d.ts' -exec basename {} \; | LC_ALL=C sort |
    while IFS= read -r name; do
        module=${name#global!}
        printf '/// <reference path="../ns-native/%s" />\n' "$name" > "$MODULES_LIB/$LIB_DIR/objc!$module"
    done
write_entry "$MODULES_LIB"

rm -rf "$RAW"
printf '%s\n' "$HEADER"
printf 'global:  %s modules\n' "$(find "$GLOBAL_LIB/$LIB_DIR" -name '*.d.ts' | wc -l | tr -d ' ')"
printf 'modules: %s modules\n' "$(find "$NATIVE_DIR" -name 'ns!*.d.ts' | wc -l | tr -d ' ')"
