#!/usr/bin/env bash
# Build and run the Chinese subtitle test on macOS, or on a booted iOS
# Simulator with --simulator UDID.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

FRAMEWORK_DIR=""
SIMULATOR=""
IMAGE_DIR=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --framework-dir) FRAMEWORK_DIR="$2"; shift 2 ;;
    --simulator) SIMULATOR="$2"; shift 2 ;;
    --images) IMAGE_DIR="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$FRAMEWORK_DIR" ] || { echo "usage: run-cjk.sh --framework-dir DIR [--simulator UDID] [--images DIR]" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$FRAMEWORK_DIR" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-cjk.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

# An opaque RGB image: the software screenshot draws subtitles onto it.
python3 - "${TMP_ROOT}/black.png" <<'PY'
import struct
import sys
import zlib


def chunk(kind, data):
    crc = zlib.crc32(kind + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)


rows = (b"\x00" + bytes(1280 * 3)) * 720
with open(sys.argv[1], "wb") as handle:
    handle.write(b"\x89PNG\r\n\x1a\n")
    handle.write(chunk(b"IHDR", struct.pack(">IIBBBBB", 1280, 720, 8, 2, 0, 0, 0)))
    handle.write(chunk(b"IDAT", zlib.compress(rows, 9)))
    handle.write(chunk(b"IEND", b""))
PY

if [ -n "$SIMULATOR" ]; then
  SDK=iphonesimulator
  TARGET="arm64-apple-ios$(sed -n 's/^IOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")-simulator"
else
  SDK=macosx
  TARGET="arm64-apple-macos$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")"
fi

BIN="${TMP_ROOT}/cjk-subtitles"
"$(xcrun --find clang)" -Wall -Wextra -Werror -target "$TARGET" \
  -isysroot "$(xcrun --sdk "$SDK" --show-sdk-path)" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/apple/cjk_subtitles.c" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "$BIN"

args=("${TMP_ROOT}/black.png" "$TMP_ROOT")
if [ -n "$IMAGE_DIR" ]; then
  mkdir -p "$IMAGE_DIR"
  args+=("$(cd "$IMAGE_DIR" && pwd)")
fi

if [ -n "$SIMULATOR" ]; then
  codesign --force --sign - "$BIN" >/dev/null 2>&1
  xcrun simctl spawn "$SIMULATOR" "$BIN" "${args[@]}"
else
  "$BIN" "${args[@]}"
fi
