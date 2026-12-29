#!/usr/bin/env bash
# Build and run the Apple moltenvk CAMetalLayer render test.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

FRAMEWORK_DIR=""
LLDB_ON_FAIL=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --framework-dir)
      FRAMEWORK_DIR="$2"
      shift 2
      ;;
    --lldb-on-fail)
      LLDB_ON_FAIL=1
      shift
      ;;
    *)
      if [ -z "$FRAMEWORK_DIR" ] && [ -d "$1/Libmpv.framework" ]; then
        FRAMEWORK_DIR="$1"
        shift
      else
        echo "unknown argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done
[ -n "$FRAMEWORK_DIR" ] || { echo "usage: run.sh [--framework-dir DIR]" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$FRAMEWORK_DIR" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-render.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

ASSETS="${TMP_ROOT}/assets"
python3 "${REPO_ROOT}/tests/apple/gen_assets.py" "$ASSETS"

BIN="${TMP_ROOT}/render-test"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
"$(xcrun --find clang)" -Wall -Wextra -Werror -fobjc-arc \
  -isysroot "$SDKROOT" -mmacosx-version-min="$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/apple/render.m" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -framework Foundation -framework QuartzCore -framework Metal -lz \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "$BIN"

status=0
"$BIN" "${ASSETS}/quadrants.png" "${ASSETS}/portrait.png" || status=$?
if [ "$status" -eq 77 ]; then
  echo "render test skipped (exit 77)" >&2
  exit 0
fi
if [ "$status" -ne 0 ] && [ "$LLDB_ON_FAIL" -eq 1 ]; then
  echo "render test failed (exit ${status}); rerunning under lldb for a backtrace" >&2
  lldb -b -o run -k "thread backtrace all" -k quit -- \
    "$BIN" "${ASSETS}/quadrants.png" "${ASSETS}/portrait.png" || true
fi
exit "$status"
