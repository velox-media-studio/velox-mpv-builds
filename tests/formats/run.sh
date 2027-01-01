#!/usr/bin/env bash
# Play one sample of every supported format with a macOS framework directory.
# usage: run.sh [--framework-dir] DIR [--simulator UDID]
# With --simulator, DIR holds the simulator slice and the probe runs there.
# FORMAT_VO=null checks the decoded frames instead of drawing them on the GPU.
# Every file is drawn once per gpu-context in VELOX_CONTEXTS (default:
# "moltenvk metal").
# KEEP_DIR=<dir> keeps the samples, the table and the thumbnails there.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

[ "${1:-}" = "--framework-dir" ] && shift
[ -d "${1:-}/Libmpv.framework" ] || { echo "usage: run.sh [--framework-dir] DIR" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$1" && pwd)"
shift
SIMULATOR=""
[ "${1:-}" = "--simulator" ] && SIMULATOR="${2:?--simulator requires a UDID}"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-formats.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM
WORK="${KEEP_DIR:-$TMP_ROOT}"
mkdir -p "${WORK}/media" "${WORK}/thumbs"

[ -f "${WORK}/media/list.tsv" ] ||
  python3 "${REPO_ROOT}/tests/formats/gen_samples.py" "${WORK}/media"

BIN="${TMP_ROOT}/probe"
if [ -n "$SIMULATOR" ]; then
  SDKROOT="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  TARGET="arm64-apple-ios$(sed -n 's/^IOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")-simulator"
  export SIMCTL_CHILD_FORMAT_VO="${FORMAT_VO:-}"
else
  SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  TARGET="arm64-apple-macos$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")"
fi
"$(xcrun --find clang)" -Wall -Wextra -Werror -fobjc-arc \
  -isysroot "$SDKROOT" -target "$TARGET" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/formats/probe.m" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -framework Foundation -framework QuartzCore -framework Metal \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "$BIN"

export BIN WORK TMP_ROOT SIMULATOR
[ -z "$SIMULATOR" ] || codesign --force --sign - "$BIN" >/dev/null 2>&1
CONTEXTS="${VELOX_CONTEXTS:-moltenvk metal}"
# Without drawing there is only one way to run.
[ "${FORMAT_VO:-}" != "null" ] || CONTEXTS="moltenvk"

run_context() {
  export VELOX_GPU_CONTEXT="$1" SIMCTL_CHILD_VELOX_GPU_CONTEXT="$1"
  rm -f "${TMP_ROOT}"/*.row
# Each file gets its own process, so a crash only loses that row.
# shellcheck disable=SC2016
cut -f1-3 "${WORK}/media/list.tsv" | tr '\t' ' ' |
  xargs -n 3 -P "${FORMAT_JOBS:-3}" bash -c '
    run=()
    [ -z "$SIMULATOR" ] || run=(xcrun simctl spawn "$SIMULATOR")
    out="$(${run[@]+"${run[@]}"} "$BIN" "$WORK/media/$0" "$1" "$2" "$TMP_ROOT/$0.wav" "$WORK/thumbs/$VELOX_GPU_CONTEXT-$0.ppm" 2>/dev/null)"
    status=$?
    rm -f "$TMP_ROOT/$0.wav"
    [ -n "$out" ] || out="$(printf "FAIL\t%s\tprobe exited with %s" "$0" "$status")"
    printf "%s\n" "$out" > "$TMP_ROOT/$0.row"
  '

local table="${WORK}/table-$1.tsv"
cat "${TMP_ROOT}"/*.row > "$table"
cat "$table"
local total failed crashed row
total="$(wc -l < "$table" | tr -d ' ')"
failed="$(grep -c '^FAIL' "$table" || true)"
echo "formats ($1): ${total} files, ${failed} failed"
# A crash leaves no message, so run the first crashed file again under lldb.
crashed="$(grep -m 1 'probe exited with' "$table" | cut -f2 || true)"
if [ -n "$crashed" ] && [ -z "$SIMULATOR" ]; then
  row="$(grep -m 1 "^${crashed}	" "${WORK}/media/list.tsv")"
  lldb -b -o run -k "thread backtrace all" -k quit -- "$BIN" "${WORK}/media/${crashed}" \
    "$(printf '%s' "$row" | cut -f2)" "$(printf '%s' "$row" | cut -f3)" "${TMP_ROOT}/crash.wav" 2>&1 |
    grep -v -e 'VK_' -e 'mvk-' | tail -60 || true
fi
[ "$total" -eq "$(wc -l < "${WORK}/media/list.tsv")" ] && [ "$failed" -eq 0 ]
}

status=0
for context in $CONTEXTS; do
  run_context "$context" || status=1
done
exit "$status"
