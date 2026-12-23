#!/bin/bash
# Regenerates NativeScriptDefaultMetadata/metadata-arm64.bin, the snapshot hosts without metadata of
# their own run on: the iOS SDK plus @nativescript/core's native classes. Also regenerates
# NativeScript/runtime/InlineFunctionWrappers.m, the wrappers of the SDK's static inline functions.
set -euo pipefail
CALLER_DIR="$PWD"
cd "$(dirname "$0")"
source "./build_utils.sh"

CORE_VERSION="9.1.4"
CORE_PATH=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --core-version <v>  @nativescript/core version to take native headers from (default: $CORE_VERSION)
  --core-path <dir>   Use a local @nativescript/core package instead of downloading one
  -h, --help          Show this help

Run it, and commit the result, whenever the metadata format or the selected Xcode's SDK changes.
Uses the iOS SDK of the selected Xcode, and rebuilds metadata-generator/dist.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --core-version) CORE_VERSION="${2:?--core-version needs a value}"; shift 2 ;;
    --core-path) CORE_PATH="$(cd "$CALLER_DIR" && cd "${2:?--core-path needs a value}" && pwd)"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

GENERATOR_DIR="$PWD/metadata-generator/dist/$(uname -m)/bin"
# Always: a generator left over from before a format change writes the old format.
./build_metadata_generator.sh

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

if [ -z "$CORE_PATH" ]; then
  checkpoint "Downloading @nativescript/core@$CORE_VERSION"
  (cd "$WORK_DIR" && npm pack --silent "@nativescript/core@$CORE_VERSION" >/dev/null && tar xzf ./*.tgz)
  CORE_PATH="$WORK_DIR/package"
fi

CORE_IOS="$CORE_PATH/platforms/ios"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version)"
OUTPUT="$PWD/NativeScriptDefaultMetadata/metadata-arm64.bin"
WRAPPERS_OUTPUT="$PWD/NativeScript/runtime/InlineFunctionWrappers.m"

checkpoint "Generating default metadata for the iOS $SDK_VERSION SDK"
# Headers clang cannot parse are skipped, so errors in the log are expected; the generator's exit
# code and the check below decide.
LOG="$WORK_DIR/generator.log"
if ! (cd "$GENERATOR_DIR" && ./objc-metadata-generator \
    -output-bin "$WORK_DIR/metadata-arm64.bin" \
    -output-umbrella "$WORK_DIR/umbrella.h" \
    -output-inline-wrappers "$WORK_DIR/InlineFunctionWrappers.m" \
    Xclang -isysroot "$SDK" -std=gnu99 -target "arm64-apple-ios$SDK_VERSION" \
    -I"$CORE_IOS/src" \
    -F"$CORE_IOS/TNSWidgets.xcframework/ios-arm64" \
    -F"$CORE_IOS/NSCWinterTC.xcframework/ios-arm64" \
    -F"$SDK/System/Library/SubFrameworks" </dev/null >"$LOG" 2>&1); then
  tail -50 "$LOG" >&2
  exit 1
fi
grep '^Result:' "$LOG"

# A failed module build still exits 0 with most declarations missing.
for NAME in UIView NSURLSession TNSLabel NativeScriptEmbedder NativeScriptUtils; do
  if ! LC_ALL=C grep -q -a "$NAME" "$WORK_DIR/metadata-arm64.bin"; then
    echo "The generated metadata has no $NAME:" >&2
    grep 'error:' "$LOG" | head -20 >&2
    exit 1
  fi
done

if ! grep -q '"CGRectMake"' "$WORK_DIR/InlineFunctionWrappers.m"; then
  echo "The generated inline function wrappers have no CGRectMake" >&2
  exit 1
fi

mv "$WORK_DIR/metadata-arm64.bin" "$OUTPUT"
checkpoint "Wrote $OUTPUT ($(wc -c <"$OUTPUT" | tr -d ' ') bytes)"
mv "$WORK_DIR/InlineFunctionWrappers.m" "$WRAPPERS_OUTPUT"
checkpoint "Wrote $WRAPPERS_OUTPUT"
