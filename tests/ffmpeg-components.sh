#!/usr/bin/env bash
# Fixture cases for ffmpeg_verify_components using fake config_components.h.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/ffmpeg.sh
. "${_test_dir}/../scripts/lib/ffmpeg.sh"
unset _test_dir

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-ffmpeg-components.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

generate_header() {
  local out="$1"
  awk '
    /^\[/ {
      active = ($0 == "[common]" || $0 == "[apple]")
      next
    }
    /^[[:space:]]*#/ || NF == 0 { next }
    active {
      key = $1
      suffix = toupper(key)
      for (i = 2; i <= NF; i++) {
        if ($i == "all") continue
        printf "#define CONFIG_%s_%s 1\n", toupper($i), suffix
      }
    }
  ' "$FFMPEG_COMPONENTS_FILE" > "$out"
}

mkdir -p "${TMP_ROOT}/build"

# Case 1: all components enabled.
generate_header "${TMP_ROOT}/build/config_components.h"
if output="$(ffmpeg_verify_components "${TMP_ROOT}/build" apple 2>&1)"; then
  printf 'PASS (accepted): all configured components enabled\n'
else
  printf 'FAIL (expected pass): all configured components enabled\n%s\n' "$output"
  exit 1
fi

# Case 2: one component missing.
generate_header "${TMP_ROOT}/build/config_components.h"
grep -v '^#define CONFIG_H264_DECODER ' "${TMP_ROOT}/build/config_components.h" \
  > "${TMP_ROOT}/build/config_components.h.tmp"
mv "${TMP_ROOT}/build/config_components.h.tmp" "${TMP_ROOT}/build/config_components.h"
if output="$(ffmpeg_verify_components "${TMP_ROOT}/build" apple 2>&1)"; then
  printf 'FAIL (expected rejection): missing CONFIG_H264_DECODER\n%s\n' "$output"
  exit 1
fi
if printf '%s\n' "$output" | grep -q 'missing component: decoder h264 (CONFIG_H264_DECODER'; then
  printf 'PASS (rejected): missing CONFIG_H264_DECODER\n'
else
  printf 'FAIL: missing component was not reported correctly\n%s\n' "$output"
  exit 1
fi

# Case 3: one component defined as 0.
generate_header "${TMP_ROOT}/build/config_components.h"
sed 's/^#define CONFIG_FILE_PROTOCOL 1$/#define CONFIG_FILE_PROTOCOL 0/' \
  "${TMP_ROOT}/build/config_components.h" > "${TMP_ROOT}/build/config_components.h.tmp"
mv "${TMP_ROOT}/build/config_components.h.tmp" "${TMP_ROOT}/build/config_components.h"
if output="$(ffmpeg_verify_components "${TMP_ROOT}/build" apple 2>&1)"; then
  printf 'FAIL (expected rejection): CONFIG_FILE_PROTOCOL=0\n%s\n' "$output"
  exit 1
fi
if printf '%s\n' "$output" | grep -q 'disabled component: protocol file (CONFIG_FILE_PROTOCOL=0)'; then
  printf 'PASS (rejected): CONFIG_FILE_PROTOCOL=0\n'
else
  printf 'FAIL: disabled component was not reported correctly\n%s\n' "$output"
  exit 1
fi

printf 'All ffmpeg component verification cases passed.\n'
