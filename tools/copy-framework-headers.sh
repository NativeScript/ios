#!/bin/bash
# Copies every header under NativeScript/ into the framework's Headers folder,
# keeping the source tree layout. Run by the "Copy Headers into Framework"
# build phase of the NativeScript target.
#
# runtime-common's headers are included as "ns/..." (runtime-common/include is
# a header search path of the runtime build only). The framework ships them at
# Headers/runtime-common/include/ns/, which no consumer can reach through a
# quoted "ns/..." include, so the copies spell those includes framework-style:
#   #include "ns/Loop.h"  ->  #include <NativeScript/runtime-common/include/ns/Loop.h>
set -euo pipefail

usage() {
  echo "Usage: tools/copy-framework-headers.sh --src <dir> --out <dir>"
  echo ""
  echo "  --src <path>  folder to copy .h/.hpp files from (the runtime's NativeScript/)"
  echo "  --out <path>  the framework's public headers folder"
  echo "  -h, --help    show this help"
}

SRC=""
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --src)
      [ $# -ge 2 ] || { echo "--src needs a value" >&2; usage >&2; exit 1; }
      SRC="$2"
      shift 2
      ;;
    --out)
      [ $# -ge 2 ] || { echo "--out needs a value" >&2; usage >&2; exit 1; }
      OUT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [ -z "$SRC" ] || [ -z "$OUT" ]; then
  echo "--src and --out are required" >&2
  usage >&2
  exit 1
fi

COMMON_PREFIX="NativeScript/runtime-common/include/ns/"

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

cd "$SRC"
COUNT=0
while IFS= read -r -d '' H; do
  DEST="$OUT/${H#./}"
  mkdir -p "$(dirname "$DEST")"
  sed -E "s@^([[:space:]]*#[[:space:]]*(include|import)[[:space:]]*)\"ns/([^\"]+)\"@\1<${COMMON_PREFIX}\3>@" "$H" > "$TMP"
  # Rewriting an unchanged header would bump its mtime and rebuild every consumer.
  if ! cmp -s "$TMP" "$DEST"; then
    cp "$TMP" "$DEST"
  fi
  COUNT=$((COUNT + 1))
done < <(find . \( -name '*.h' -o -name '*.hpp' \) -print0)

echo "Copied $COUNT headers into $OUT"
