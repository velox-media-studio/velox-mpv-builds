#!/usr/bin/env bash
# Build velox_frames with AddressSanitizer and UBSan against the FFmpeg static
# libraries of a macOS build, and run damaged copies of the samples through it.
# usage: fuzz.sh MEDIA_DIR [SECONDS_PER_FILE]
# MEDIA_DIR is what run.sh leaves in $KEEP_DIR/media. Needs the build directory
# of scripts/build-apple.sh --slice macos-arm64.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

[ -d "${1:-}" ] || { echo "usage: fuzz.sh MEDIA_DIR [SECONDS_PER_FILE]" >&2; exit 2; }
MEDIA="$(cd "$1" && pwd)"
SECONDS_PER_FILE="${2:-3}"
PREFIX="${REPO_ROOT}/build/apple/macos-arm64/prefix"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-frames-fuzz.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

read -r -a libs <<<"$(PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig" \
  pkg-config --static --libs libavformat libavcodec libswscale libavutil)"
clang -std=c11 -g -O1 -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  -fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer -Wl,-w \
  -I "${PREFIX}/include" -I "${REPO_ROOT}/src/frames" \
  "${REPO_ROOT}"/src/frames/*.c "${REPO_ROOT}/tests/frames/fuzz.c" \
  "${libs[@]}" -o "${TMP_ROOT}/fuzz"
[ -z "${FUZZ_KEEP:-}" ] || cp "${TMP_ROOT}/fuzz" "$FUZZ_KEEP"

files=()
for name in bframes_tail.mp4 fragmented.mp4 fragmented_sidx.mp4 editlist.mp4 rotated.mp4 sar.mp4 \
  pq.mp4 hlg.mkv h264.mkv cover.mkv fonts_small.mkv av1.mkv vp9.webm h264.ts xvid.avi \
  formats/mpeg2.mxf formats/raw.dv formats/h264_aac.mov formats/smc.mov formats/png.mov \
  formats/wmv2_wma2.avi; do
  files+=("${MEDIA}/${name}")
done

# FFmpeg reports each damaged packet; keep only what the sanitizers say.
log="${TMP_ROOT}/fuzz.log"
status=0
"${TMP_ROOT}/fuzz" "$SECONDS_PER_FILE" "${files[@]}" 2>"$log" || status=$?
grep -E -A30 'ERROR: |runtime error:|crashed or hung' "$log" | head -60 || true
exit "$status"
