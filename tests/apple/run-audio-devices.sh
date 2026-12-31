#!/usr/bin/env bash
# Read the CoreAudio device names through a macOS framework directory.
# usage: run-audio-devices.sh [--framework-dir] DIR
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

[ "${1:-}" = "--framework-dir" ] && shift
[ -d "${1:-}/Libmpv.framework" ] || { echo "usage: run-audio-devices.sh [--framework-dir] DIR" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$1" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-audio.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

# Half a second of silence.
python3 -c 'import sys, wave
w = wave.open(sys.argv[1], "wb")
w.setnchannels(2)
w.setsampwidth(2)
w.setframerate(48000)
w.writeframes(bytes(96000))' "${TMP_ROOT}/silence.wav"

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
"$(xcrun --find clang)" -std=c11 -D_DARWIN_C_SOURCE -Wall -Wextra -Werror \
  -isysroot "$SDKROOT" -mmacosx-version-min="$(sed -n 's/^MACOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/apple/audio-devices.c" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "${TMP_ROOT}/audio-devices"

"${TMP_ROOT}/audio-devices" "${TMP_ROOT}/silence.wav"
