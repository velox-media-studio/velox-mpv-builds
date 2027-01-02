#!/usr/bin/env bash
# Tests of gpu-context=metal next to moltenvk on a macOS framework directory:
# layer settings, pixel comparison, presentation, leaks, fallback and
# switching, and the change of --hwdec when frames cannot be mapped. Needs ffmpeg with libx264, libx265 and hevc_videotoolbox.
# usage: run-metal.sh --framework-dir DIR [--out DIR]
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

FRAMEWORK_DIR=""
OUT_DIR=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --framework-dir) FRAMEWORK_DIR="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$FRAMEWORK_DIR" ] || { echo "usage: run-metal.sh --framework-dir DIR [--out DIR]" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$FRAMEWORK_DIR" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-metal.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM
OUT_DIR="${OUT_DIR:-${TMP_ROOT}/out}"
mkdir -p "$OUT_DIR"

A="${TMP_ROOT}/assets"
"${REPO_ROOT}/tests/apple/gen_compare_assets.sh" "$A" >/dev/null

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
build() {
  local name="$1"
  "$(xcrun --find clang)" -Wall -Wextra -Werror -fobjc-arc \
    -isysroot "$SDKROOT" -mmacosx-version-min="$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")" \
    -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
    "${REPO_ROOT}/tests/apple/${name}.m" \
    -F "$FRAMEWORK_DIR" -framework Libmpv \
    -framework AppKit -framework Foundation -framework QuartzCore -framework Metal \
    -framework IOSurface -framework CoreGraphics -lz \
    -Wl,-rpath,"$FRAMEWORK_DIR" -o "${TMP_ROOT}/${name}"
}
for name in layers compare present switch layer_state map_fallback; do
  build "$name"
done

"$(xcrun --find clang)" -Wall -Wextra -Werror -dynamiclib -DINTERPOSER -isysroot "$SDKROOT" \
  "${REPO_ROOT}/tests/apple/map_fallback.m" -framework CoreVideo -framework Metal \
  -o "${TMP_ROOT}/fail_maps.dylib"
ffmpeg -hide_banner -loglevel error -nostdin -y \
  -f lavfi -i testsrc2=size=1280x720:rate=30 -t 8 -pix_fmt yuv420p \
  -c:v libx264 -preset veryfast -g 30 "${TMP_ROOT}/long.mp4"

# MoltenVK prints its whole feature list on every start.
export MVK_CONFIG_LOG_LEVEL=1
failed=""

echo "== layer settings"
"${TMP_ROOT}/layers" "${A}/h264-1080.mp4" "${A}/sdr2020.mp4" "${A}/hdr10.mp4" "${A}/hlg.mp4" ||
  failed="${failed} layers"

echo "== pixel comparison"
"${REPO_ROOT}/tests/apple/run_compare.sh" "${TMP_ROOT}/compare" "$A" "${OUT_DIR}/compare" ||
  failed="${failed} compare"

echo "== pixel comparison without 32-bit float filtering"
# The lookup tables for tone mapping, gamut mapping and scaling then have to be
# half floats. PL_MTL_BASELINE_GPU forces that on GPUs that can filter floats.
# HDR to SDR has a limit of its own: MoltenVK filters 32-bit floats here, and
# half floats leave a few dark channels of saturated pixels up to 5/255 apart.
baseline() {
  local name="$1" limit="$2" file="$3"
  shift 3
  PL_MTL_BASELINE_GPU=1 COMPARE_MAX="$limit" "${TMP_ROOT}/compare" "baseline-${name}" "${OUT_DIR}" \
    "${A}/${file}" 1920 1080 start=1 "$@" 2>"${OUT_DIR}/baseline-${name}.log" || {
    cat "${OUT_DIR}/baseline-${name}.log" >&2
    failed="${failed} baseline-${name}"
  }
}
baseline hdr10-to-sdr 8 hdr10.mp4 target-colorspace-hint=no
baseline hlg-to-sdr   8 hlg.mp4   target-colorspace-hint=no
baseline hdr10-to-pq  1 hdr10.mp4 target-prim=bt.2020 target-trc=pq
baseline hlg-to-pq    1 hlg.mp4   target-prim=bt.2020 target-trc=pq
baseline bt2020-bt709 1 sdr2020.mp4 target-prim=bt.709 target-trc=bt.1886
baseline ewa-scaler   1 h264-1080.mp4 scale=ewa_lanczossharp cscale=ewa_lanczossharp
baseline gpu-hdr10    8 hdr10.mp4 vo=gpu scale=ewa_lanczossharp target-prim=bt.709 target-trc=bt.1886

echo "== presentation, resize, 40 opens"
for context in moltenvk metal; do
  "${TMP_ROOT}/present" check "$context" videotoolbox "${A}/h264-1080.mp4" ||
    failed="${failed} present-${context}"
done
"${TMP_ROOT}/present" check metal no "${A}/hevc10-1080.mp4" || failed="${failed} present-software"

echo "== leaks"
MTL_DEBUG_LAYER=0 leaks --atExit -- "${TMP_ROOT}/present" check metal videotoolbox "${A}/h264-1080.mp4" \
  > "${OUT_DIR}/leaks.txt" 2>&1 || true
grep -E '^Process [0-9]+: [0-9]+ leaks for' "${OUT_DIR}/leaks.txt" || true
grep -Eq '^Process [0-9]+: 0 leaks for' "${OUT_DIR}/leaks.txt" || failed="${failed} leaks"

echo "== Metal API validation"
# The same checks a debug build on a device would make.
MTL_DEBUG_LAYER=1 "${TMP_ROOT}/present" check metal videotoolbox "${A}/hdr10.mp4" \
  > "${OUT_DIR}/validation.txt" 2>&1 || failed="${failed} validation"
grep -E 'validation|^present:|^FAIL' "${OUT_DIR}/validation.txt" || true
MTL_DEBUG_LAYER=1 PL_MTL_BASELINE_GPU=1 "${TMP_ROOT}/present" check metal videotoolbox "${A}/hdr10.mp4" \
  > "${OUT_DIR}/validation-baseline.txt" 2>&1 || failed="${failed} validation-baseline"
grep -E 'validation|^present:|^FAIL' "${OUT_DIR}/validation-baseline.txt" || true
# Subtitles drawn into a screenshot reuse the shaders of the window: a pipeline
# built for the wrong pixel format only shows up here.
MTL_DEBUG_LAYER=1 COMPARE_A=metal COMPARE_B=metal "${TMP_ROOT}/compare" subtitles \
  "${OUT_DIR}" "${A}/h264-1080.mp4" 1920 1080 "sub-files=${A}/fx.ass" ||
  failed="${failed} validation-subtitles"

echo "== fallback and switching"
"${TMP_ROOT}/switch" "${A}/h264-1080.mp4" || failed="${failed} switch"

echo "== frames that cannot be mapped"
DYLD_INSERT_LIBRARIES="${TMP_ROOT}/fail_maps.dylib" \
  "${TMP_ROOT}/map_fallback" "${TMP_ROOT}/long.mp4" 2>"${OUT_DIR}/map-fallback.log" ||
  failed="${failed} map-fallback"

echo "== hidden layer, resize, display reports (moltenvk)"
for mode in runloop norunloop; do
  "${TMP_ROOT}/layer_state" "${A}/h264-1080.mp4" "$mode" || failed="${failed} layer-state-${mode}"
done

echo "== display link and screen in a window (moltenvk)"
perl -e 'alarm 280; exec @ARGV' \
  "${TMP_ROOT}/layer_state" "${A}/h264-1080.mp4" window || failed="${failed} layer-state-window"

echo "== closing players while the main thread changes the layer"
NSZombieEnabled=YES MallocScribble=1 perl -e 'alarm 280; exec @ARGV' \
  "${TMP_ROOT}/layer_state" "${A}/h264-1080.mp4" stress || failed="${failed} layer-state-stress"

if [ -n "$failed" ]; then
  echo "metal tests: FAILED:${failed}" >&2
  exit 1
fi
echo "metal tests: all passed"
