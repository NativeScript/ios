#!/bin/bash
set -euo pipefail
#
# Installs the prebuilt V8 libraries and headers for the pinned release.
#
# The artifacts are built by NativeScript/v8-buildscripts and published as
# GitHub release assets rather than committed here: the full matrix cannot be
# produced on any single machine (the 32-bit Android ABIs need an ia32 host,
# the Apple variants need macOS), so hand-assembled binaries are neither
# reproducible nor verifiable.
#
# Deliberately a standalone script rather than an Xcode build phase, matching
# download_llvm.sh: it is a prerequisite you run once, trivial to skip when you
# already have the artifacts, and easy to override with a local V8 build.
#
# Set V8_SKIP_DOWNLOAD=1 to make it a no-op -- use that when you have built V8
# yourself and do not want a pinned release overwriting it.
#
# Usage: download_v8.sh [--release <tag>] [--tvos] [--force]
#

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
UPSTREAM="NativeScript/v8-buildscripts"
RELEASE_FILE="$REPO_ROOT/V8_RELEASE"
CACHE_DIR="${V8_PREBUILT_CACHE:-$REPO_ROOT/.v8-prebuilt}"

NS_DIR="$REPO_ROOT/NativeScript"
LIB_DIR="$NS_DIR/lib"
STAMP="$LIB_DIR/.v8-release-stamp"

RELEASE=""
FORCE=0
TVOS=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--release <tag>] [--tvos] [--force]

  --release <tag>  Release to install (default: contents of V8_RELEASE)
  --tvos           Also install the tvOS slices (arm64-appletvos,
                   arm64-appletvsimulator). Off by default: only the tvOS
                   runtime build needs them, and not every release ships them.
  --force          Reinstall even if the pinned release is already in place

Downloads are cached in $CACHE_DIR (override with \$V8_PREBUILT_CACHE).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --release)   RELEASE="$2"; shift 2 ;;
        --release=*) RELEASE="${1#*=}"; shift ;;
        --tvos)      TVOS=1; shift ;;
        --force)     FORCE=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ "${V8_SKIP_DOWNLOAD:-0}" != "0" ]; then
    echo "V8_SKIP_DOWNLOAD is set; leaving NativeScript/{lib,include,inspector} alone."
    exit 0
fi

if [ -z "$RELEASE" ]; then
    [ -f "$RELEASE_FILE" ] || { echo "Missing $RELEASE_FILE" >&2; exit 1; }
    RELEASE="$(tr -d '[:space:]' < "$RELEASE_FILE")"
fi

# V8 has no visionOS target -- target_environment is only simulator, device or
# catalyst -- so the xros directories get the iOS libraries with every object's
# build platform set to visionOS: the linker rejects an iOS object in a visionOS
# image, archive or not. minos is the lowest visionOS so it is never newer than
# the image that links it; minos and sdk are fixed so the result does not depend
# on the Xcode that ran this script.
#
# tvOS is different: V8 does have a tvOS target (target_platform="tvos"), and
# the build repo ships it as its own variants rather than a relabelled iOS
# build, so those slices are only installed when asked for.
VARIANTS=(
    "arm64-device:arm64-iphoneos arm64-xros"
    "arm64-simulator:arm64-iphonesimulator arm64-xrsimulator"
    "x64-simulator:x86_64-iphonesimulator"
    "arm64-catalyst:arm64-maccatalyst"
    "x64-catalyst:x86_64-maccatalyst"
)
if [ "$TVOS" = "1" ]; then
    VARIANTS+=(
        "arm64-tvdevice:arm64-appletvos"
        "arm64-tvsimulator:arm64-appletvsimulator"
    )
fi
TVOS_DIRS=(arm64-appletvos arm64-appletvsimulator)

RETAG=(
    "arm64-xros:visionos"
    "arm64-xrsimulator:visionossim"
)
XROS_MINOS="1.0"
XROS_SDK="1.0"

# libffi.a is installed by download_libffi.sh into the same directories, so it
# is never one of V8's.
v8_archives() {
    find "$LIB_DIR/$1" -maxdepth 1 -name '*.a' ! -name 'libffi.a' | sort
}

# With --check, succeeds only if no object needs a new platform.
set_xros_platforms() {
    local entry dir archives
    for entry in "${RETAG[@]}"; do
        dir="${entry%%:*}"
        [ -d "$LIB_DIR/$dir" ] || return 1
        archives=()
        while IFS= read -r a; do archives+=("$a"); done < <(v8_archives "$dir")
        [ "${#archives[@]}" -gt 0 ] || return 1
        python3 "$REPO_ROOT/tools/v8/set_archive_platform.py" "$@" \
            --platform "${entry#*:}" --minos "$XROS_MINOS" --sdk "$XROS_SDK" \
            "${archives[@]}" || return 1
    done
}

# The stamp alone is not enough: it says which release was installed, not that
# the trees are still on disk, nor which slices -- an iOS-only install stamps
# the same release a --tvos install does. Re-install rather than leave a
# half-removed or slice-short checkout looking up to date.
installed() {
    [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$RELEASE" ] \
        && [ -f "$NS_DIR/include/v8.h" ] \
        && [ -f "$NS_DIR/inspector/third_party/inspector_protocol/crdtp/json.h" ] \
        && set_xros_platforms --check || return 1
    local entry dest
    for entry in "${VARIANTS[@]}"; do
        for dest in ${entry#*:}; do
            [ -f "$LIB_DIR/$dest/libv8_base_without_compiler.a" ] || return 1
        done
    done
}

if [ "$FORCE" = "0" ] && installed; then
    echo "V8 $RELEASE already installed. Use --force to reinstall."
    exit 0
fi

BASE_URL="https://github.com/$UPSTREAM/releases/download/$RELEASE"
DL="$CACHE_DIR/$RELEASE"
mkdir -p "$DL"

fetch() {
    local name="$1"
    [ -f "$DL/$name" ] && return 0
    echo "  downloading $name"
    curl -fSL --retry 3 -o "$DL/$name.part" "$BASE_URL/$name"
    mv "$DL/$name.part" "$DL/$name"
}

echo "Installing V8 $RELEASE from $UPSTREAM"
fetch SHA256SUMS

ASSETS=()
for entry in "${VARIANTS[@]}"; do
    variant="${entry%%:*}"
    asset="$(grep -oE "v8-[^ ]*-ios-$variant\.tar\.gz" "$DL/SHA256SUMS" | head -1 || true)"
    if [ -z "$asset" ]; then
        echo "Release $RELEASE has no ios-$variant asset." >&2
        case "$variant" in
            *-tv*) echo "The tvOS slices need a $UPSTREAM release that builds the arm64-tvdevice and arm64-tvsimulator variants; pin one in V8_RELEASE." >&2 ;;
        esac
        exit 1
    fi
    ASSETS+=("$asset")
done
src_headers="$(grep -oE 'v8-[^ ]*-src-headers\.tar\.gz' "$DL/SHA256SUMS" | head -1 || true)"
[ -n "$src_headers" ] || { echo "Release $RELEASE has no src-headers asset." >&2; exit 1; }
ASSETS+=("$src_headers")

for a in "${ASSETS[@]}"; do
    fetch "$a"
done

# Verify before unpacking anything. A release is only trustworthy because the
# archive matches the checksum published with it.
#
# Linux has sha256sum, macOS has shasum; neither has both reliably.
if command -v sha256sum > /dev/null 2>&1; then
    SHA256_CHECK="sha256sum -c -"
else
    SHA256_CHECK="shasum -a 256 -c -"
fi
echo "Verifying checksums"
( cd "$DL" && grep -E "$(printf '%s|' "${ASSETS[@]}" | sed 's/|$//')" SHA256SUMS | $SHA256_CHECK ) \
    || { echo "Checksum verification FAILED for $RELEASE" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
for a in "${ASSETS[@]}"; do tar -xzf "$DL/$a" -C "$STAGE"; done

echo "Installing libraries"
for entry in "${VARIANTS[@]}"; do
    variant="${entry%%:*}"
    src="$STAGE/ios-$variant/lib"
    [ -d "$src" ] || { echo "Archive for $variant has no lib/" >&2; exit 1; }
    for dest in ${entry#*:}; do
        mkdir -p "$LIB_DIR/$dest"
        # libffi.a is installed by download_libffi.sh into the same directory,
        # so only the V8 archives are replaced.
        find "$LIB_DIR/$dest" -maxdepth 1 -name '*.a' ! -name 'libffi.a' -delete
        cp "$src"/*.a "$LIB_DIR/$dest/"
    done
done
# tvOS slices left from an earlier --tvos install belong to another release.
# Removing them makes the next --tvos run reinstall instead of mixing releases.
if [ "$TVOS" = "0" ]; then
    for dir in "${TVOS_DIRS[@]}"; do
        [ -d "$LIB_DIR/$dir" ] || continue
        find "$LIB_DIR/$dir" -maxdepth 1 -name '*.a' ! -name 'libffi.a' -delete
    done
fi

echo "Setting the visionOS libraries' build platform"
set_xros_platforms || { echo "Could not set the visionOS build platform" >&2; exit 1; }

echo "Installing public headers"
# libffi's headers (installed by download_libffi.sh) live in the same directory,
# so V8's are replaced selectively rather than by wiping include/.
SRC_INC="$STAGE/ios-arm64-device/include"
[ -d "$SRC_INC" ] || { echo "Archive has no include/" >&2; exit 1; }
for entry in cppgc libplatform inspector; do
    rm -rf "${NS_DIR:?}/include/$entry"
done
find "$NS_DIR/include" -maxdepth 1 -type f ! -name 'libffi.h' -delete
cp -R "$SRC_INC/." "$NS_DIR/include/"

echo "Vendoring the inspector's V8 internals"
# The closure is computed here rather than shipped, because what the glue
# includes is this repo's business, not the build repo's.
python3 "$REPO_ROOT/tools/v8/vendor_inspector_sources.py" \
    --v8-dir "$STAGE/src-headers" \
    --gen-dir "$STAGE/src-headers" \
    --dest "$NS_DIR/inspector"

echo "$RELEASE" > "$STAMP"
echo "Installed V8 $RELEASE"
