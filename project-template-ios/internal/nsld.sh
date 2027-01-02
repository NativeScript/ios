#!/usr/bin/env bash

function resolve_clang() {
    # 1) If NS_LD is set and executable, honor it.
    if [[ -n "$NS_LD" && -x "$NS_LD" ]]; then
        echo "$NS_LD"
        return 0
    fi

    # 2) TOOLCHAIN_DIR (if provided)
    if [[ -n "$TOOLCHAIN_DIR" && -x "$TOOLCHAIN_DIR/usr/bin/clang" ]]; then
        echo "$TOOLCHAIN_DIR/usr/bin/clang"
        return 0
    fi

    # 3) Xcode's DT_TOOLCHAIN_DIR (provided by xcodebuild)
    if [[ -n "$DT_TOOLCHAIN_DIR" && -x "$DT_TOOLCHAIN_DIR/usr/bin/clang" ]]; then
        echo "$DT_TOOLCHAIN_DIR/usr/bin/clang"
        return 0
    fi

    # 4) xcrun lookup (most reliable within Xcode build env)
    local xcrun_clang
    xcrun_clang=$(xcrun --find clang 2>/dev/null) || true
    if [[ -n "$xcrun_clang" && -x "$xcrun_clang" ]]; then
        echo "$xcrun_clang"
        return 0
    fi

    # 5) Xcode default toolchain from xcode-select
    local xcode_path
    xcode_path=$(xcode-select -p 2>/dev/null) || true
    if [[ -n "$xcode_path" && -x "$xcode_path/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang" ]]; then
        echo "$xcode_path/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
        return 0
    fi

    # 6) System fallback
    if [[ -x "/usr/bin/clang" ]]; then
        echo "/usr/bin/clang"
        return 0
    fi

    return 1
}

is_framework_stub_link() {
    local arg previous_arg=""
    local dynamiclib=0 adhoc_codesign=0 framework_install_name=0

    for arg in "$@"; do
        case "$arg" in
            __TNSMetadata|-Wl,*__TNSMetadata*) return 1 ;;
            -dynamiclib) dynamiclib=1 ;;
            -adhoc_codesign) adhoc_codesign=1 ;;
        esac

        if [[ "$previous_arg" == "-install_name" && "$arg" == @rpath/*.framework/* ]]; then
            framework_install_name=1
        fi
        previous_arg="$arg"
    done

    (( dynamiclib && adhoc_codesign && framework_install_name ))
}

# Xcode links framework stubs without the app's build environment.
if is_framework_stub_link "$@"; then
    if ! clang_path=$(resolve_clang); then
        printf '%s\n' 'NSLD: Could not locate clang for the framework stub.' >&2
        exit 1
    fi
    exec "$clang_path" "$@"
fi

source ./.build_env_vars.sh

function getArch() {
    while [[ $# -gt 0 ]]
    do
        case $1 in
            -arch)
                printf $2
                return
                ;;
            -target)
                printf `echo $2 | cut -f1 -d'-'`
                return
                ;;
        esac
        shift
    done
}

# Workaround for ARCH being set to `undefined_arch` here. Extract it from command line arguments.
TARGET_ARCH=$(getArch "$@")

if [ -z "$TARGET_ARCH" ]; then
    printf '%s\n' "NSLD: Unable to determine target architecture from arguments: $*" >&2
    exit 1
fi

# Use per-architecture directory to avoid race conditions with parallel linker invocations
MODULES_DIR="$SRCROOT/internal/Swift-Modules-$TARGET_ARCH"

function DELETE_SWIFT_MODULES_DIR() {
    rm -rf "$MODULES_DIR"
}

function GEN_MODULEMAP() {
    ARCH_ARG=$1
    SWIFT_HEADER_DIR=$PER_VARIANT_OBJECT_FILE_DIR/$ARCH_ARG

    DELETE_SWIFT_MODULES_DIR
    if [ -d "$SWIFT_HEADER_DIR" ]; then
        HEADER_PATH=$(find "$SWIFT_HEADER_DIR" -name '*-Swift.h' 2>/dev/null)
        if [ -n "$HEADER_PATH" ]; then
            mkdir -p "$MODULES_DIR"
            CONTENT="module nsswiftsupport { \n header \"$HEADER_PATH\" \n export * \n}"
            printf "$CONTENT" > "$MODULES_DIR/module.modulemap"
        else
            echo "NSLD: Swift bridging header '*-Swift.h' not found under '$SWIFT_HEADER_DIR'"
        fi
    else
        echo "NSLD: Directory for Swift headers ($SWIFT_HEADER_DIR) not found."
    fi
}

function GEN_METADATA() {
    TARGET_ARCH=$1
    set -e
    cpu_arch=$(uname -m)
    pushd "$SRCROOT/internal/metadata-generator-${cpu_arch}/bin"
    ./build-step-metadata-generator.py $TARGET_ARCH
    popd
}

# With SWIFT_OPTIMIZATION_LEVEL = -Onone, a debug build also links a stub executable,
# which only loads <app>.debug.dylib and embeds no metadata.
if [[ "$*" == *__TNSMetadata* ]]; then
    GEN_MODULEMAP $TARGET_ARCH
    export OTHER_CFLAGS="$OTHER_CFLAGS -fmodule-map-file=\"$MODULES_DIR/module.modulemap\""
    printf "Generating metadata..."
    GEN_METADATA $TARGET_ARCH
    DELETE_SWIFT_MODULES_DIR
fi

CLANG_PATH=$(resolve_clang)
if [[ -z "$CLANG_PATH" ]]; then
    echo "NSLD: ERROR: Could not locate a usable clang. TOOLCHAIN_DIR='${TOOLCHAIN_DIR}' DT_TOOLCHAIN_DIR='${DT_TOOLCHAIN_DIR}'."
    exit 1
fi

# Weak-link NS_DEBUG_FRAMEWORKS (file names): most configurations don't embed them.
DEBUG_FRAMEWORKS=" ${NS_DEBUG_FRAMEWORKS} "
LINK_ARGS=()
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-framework" && $# -gt 1 && "$DEBUG_FRAMEWORKS" == *" $2.framework "* ]]; then
        LINK_ARGS+=("-weak_framework" "$2")
        shift 2
        continue
    fi
    LINK_ARGS+=("$1")
    shift
done

# For visibility downstream, set NS_LD to the resolved path and invoke.
NS_LD="$CLANG_PATH"
"$NS_LD" "${LINK_ARGS[@]}"
