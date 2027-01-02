#!/usr/bin/env bash
# Test the velox_frames functions of a macOS framework directory, or of a Linux
# library.
# usage: run.sh [--framework-dir] DIR [--simulator UDID]
#        run.sh --include DIR --lib-file FILE
# With --simulator, DIR holds the simulator slice and the tool runs there.
# KEEP_DIR=<dir> keeps the samples, pictures and the comparison sheet there.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

INCLUDE_DIR=""
LIB_FILE=""
SIMULATOR=""
if [ "${1:-}" = "--include" ]; then
  INCLUDE_DIR="$(cd "${2:?--include requires a directory}" && pwd)"
  [ "${3:-}" = "--lib-file" ] && [ -f "${4:-}" ] || { echo "--include needs --lib-file FILE" >&2; exit 2; }
  LIB_FILE="$4"
else
  [ "${1:-}" = "--framework-dir" ] && shift
  [ -d "${1:-}/Libmpv.framework" ] || { echo "usage: run.sh [--framework-dir] DIR" >&2; exit 2; }
  FRAMEWORK_DIR="$(cd "$1" && pwd)"
  shift
  [ "${1:-}" = "--simulator" ] && SIMULATOR="${2:?--simulator requires a UDID}"
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-frames.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM
WORK="${KEEP_DIR:-$TMP_ROOT}"
mkdir -p "${WORK}/media"

[ -f "${WORK}/media/formats/list.tsv" ] ||
  python3 "${REPO_ROOT}/tests/frames/gen_samples.py" "${WORK}/media" >"${TMP_ROOT}/gen.log" 2>&1 ||
  { tail -30 "${TMP_ROOT}/gen.log" >&2; exit 1; }

BIN="${TMP_ROOT}/frames_test"
if [ -n "$LIB_FILE" ]; then
  "${CC:-cc}" -std=c11 -D_DEFAULT_SOURCE -Wall -Wextra -Werror -I "$INCLUDE_DIR" \
    "${REPO_ROOT}/tests/frames/frames_test.c" "$LIB_FILE" \
    -Wl,-rpath,"$(cd "$(dirname "$LIB_FILE")" && pwd)" -o "$BIN"
else
  if [ -n "$SIMULATOR" ]; then
    SDKROOT="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    TARGET="arm64-apple-ios$(sed -n 's/^IOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")-simulator"
  else
    SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
    TARGET="arm64-apple-macos$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")"
  fi
  "$(xcrun --find clang)" -std=c11 -Wall -Wextra -Werror \
    -isysroot "$SDKROOT" -target "$TARGET" \
    -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
    "${REPO_ROOT}/tests/frames/frames_test.c" \
    -F "$FRAMEWORK_DIR" -framework Libmpv \
    -Wl,-rpath,"$FRAMEWORK_DIR" -o "$BIN"
  [ -z "$SIMULATOR" ] || codesign --force --sign - "$BIN" >/dev/null 2>&1
fi

SIMULATOR="$SIMULATOR" python3 "${REPO_ROOT}/tests/frames/run.py" "$BIN" "$WORK"
