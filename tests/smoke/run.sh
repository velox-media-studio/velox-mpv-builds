#!/usr/bin/env bash
# Build and run the platform-neutral decode smoke test against a macOS
# framework directory. Pass --include/--lib-file for other layouts.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

FRAMEWORK_DIR=""
INCLUDE_DIR=""
LIB_FILE=""
CC="${CC:-cc}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --framework-dir)
      FRAMEWORK_DIR="$2"
      shift 2
      ;;
    --include)
      INCLUDE_DIR="$2"
      shift 2
      ;;
    --lib-file)
      LIB_FILE="$2"
      shift 2
      ;;
    --cc)
      CC="$2"
      shift 2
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

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-smoke.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

ASSETS="${TMP_ROOT}/assets"
python3 "${REPO_ROOT}/tests/smoke/gen_assets.py" "$ASSETS"

BIN="${TMP_ROOT}/decode"
if [ -n "$FRAMEWORK_DIR" ]; then
  FRAMEWORK_DIR="$(cd "$FRAMEWORK_DIR" && pwd)"
  "$CC" -Wall -Wextra -Werror -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
    "${REPO_ROOT}/tests/smoke/decode.c" \
    -F "$FRAMEWORK_DIR" -framework Libmpv \
    -Wl,-rpath,"$FRAMEWORK_DIR" -o "$BIN"
elif [ -n "$INCLUDE_DIR" ] && [ -n "$LIB_FILE" ]; then
  "$CC" -Wall -Wextra -Werror -I "$INCLUDE_DIR" \
    "${REPO_ROOT}/tests/smoke/decode.c" "$LIB_FILE" \
    -Wl,-rpath,"$(cd "$(dirname "$LIB_FILE")" && pwd)" -o "$BIN"
else
  echo "usage: run.sh [--framework-dir DIR | --include DIR --lib-file FILE]" >&2
  exit 2
fi

PORT_FILE="${TMP_ROOT}/port"
python3 "${REPO_ROOT}/tests/smoke/http_server.py" "$ASSETS" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  [ -f "$PORT_FILE" ] && break
  sleep 0.05
done
[ -f "$PORT_FILE" ] || { echo "HTTP server did not start" >&2; exit 1; }
PORT="$(cat "$PORT_FILE")"

"$BIN" "${ASSETS}/tone.wav" "${ASSETS}/test.srt" "${ASSETS}/test.ass" \
  "http://127.0.0.1:${PORT}/tone.wav"
