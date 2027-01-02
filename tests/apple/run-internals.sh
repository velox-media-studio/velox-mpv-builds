#!/usr/bin/env bash
# Tests that reach into the patched libraries and so link the static ones of a
# macOS build, not Libmpv.framework.
#
# usage: tests/apple/run-internals.sh [--prefix DIR] [--sample FILE]...
#   DIR   dependency prefix of the macOS slice
#         (default build/apple/macos-arm64/prefix)
#   FILE  further video to seek around in, such as a 4K60 HEVC one
#
# Needs ffmpeg with libx264 and pkg-config.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PREFIX="${REPO_ROOT}/build/apple/macos-arm64/prefix"
SAMPLES=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix) [ "$#" -ge 2 ] || { echo "--prefix needs a directory" >&2; exit 2; }; PREFIX="$2"; shift 2 ;;
    --sample) [ "$#" -ge 2 ] || { echo "--sample needs a file" >&2; exit 2; }; SAMPLES+=("$2"); shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -f "${PREFIX}/lib/libavcodec.a" ] || { echo "no macOS build in ${PREFIX}" >&2; exit 2; }
PREFIX="$(cd "$PREFIX" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-internals.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

# libplacebo links MoltenVK, which the build leaves unsigned in the prefix
cp -RP "${PREFIX}/frameworks/MoltenVK.framework" "${TMP_ROOT}/MoltenVK.framework"
codesign --force --sign - "${TMP_ROOT}/MoltenVK.framework" 2>/dev/null

build() {
  local name="$1"
  shift
  local flags
  flags="$(PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig" pkg-config --static --cflags --libs "$@")"
  # shellcheck disable=SC2086 # the flags are a list
  "$(xcrun --find clang)" -Wall -Wextra -Werror -Wno-deprecated-declarations \
    -isysroot "$SDKROOT" \
    "${REPO_ROOT}/tests/apple/${name}.c" $flags -lc++ \
    -Wl,-rpath,"${TMP_ROOT}" -o "${TMP_ROOT}/${name}"
}

build vt_async libavformat libavcodec libavutil
build mtl_cache libplacebo

ffmpeg -hide_banner -loglevel error -nostdin -y \
  -f lavfi -i testsrc2=size=1280x720:rate=30 -t 4 -pix_fmt yuv420p \
  -c:v libx264 -preset veryfast -g 30 -bf 3 "${TMP_ROOT}/seek.mp4"

failed=""
echo "== asynchronous VideoToolbox decoding"
"${TMP_ROOT}/vt_async" "${TMP_ROOT}/seek.mp4" ${SAMPLES[@]+"${SAMPLES[@]}"} || failed="${failed} vt_async"
echo "== Metal shader cache"
"${TMP_ROOT}/mtl_cache" || failed="${failed} mtl_cache"

if [ -n "$failed" ]; then
  echo "run-internals: failed:${failed}" >&2
  exit 1
fi
echo "run-internals: all checks passed"
