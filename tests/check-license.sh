#!/usr/bin/env bash
# Small fixture-based cases for scripts/check-license.sh.
# Every license-gate rule has at least one expected-failure case.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_test_dir}/../scripts/lib/common.sh"
unset _test_dir

CHECK="${REPO_ROOT}/scripts/check-license.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-license-case.XXXXXX")"
FIX="${TMP_ROOT}/fixture"

cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

write_config() {
  local gpl="$1"
  local nonfree="$2"
  local version3="$3"
  local license="$4"
  {
    printf '#define CONFIG_GPL %s\n' "$gpl"
    printf '#define CONFIG_NONFREE %s\n' "$nonfree"
    printf '#define CONFIG_VERSION3 %s\n' "$version3"
    printf '#define FFMPEG_LICENSE "%s"\n' "$license"
  } > "${FIX}/ffmpeg/config.h"
}

write_mpv_options() {
  local value="$1"
  printf '[{"name": "gpl", "type": "boolean", "value": %s}]\n' "$value" \
    > "${FIX}/mpv/meson-info/intro-buildoptions.json"
}

write_lib() {
  printf '%s\n' "$1" > "${FIX}/lib/libmpv.dylib"
}

make_bad_lock() {
  awk 'BEGIN { FS = OFS = "\t" }
    $1 == "libass" { $6 = "GPL-3.0-only" }
    { print }' "$SOURCES_LOCK" > "${TMP_ROOT}/bad-license.lock"
}

reset_fixture() {
  rm -rf "$FIX"
  mkdir -p "${FIX}/ffmpeg" "${FIX}/mpv/meson-info" "${FIX}/lib"
  write_config 0 0 0 "LGPL version 2.1 or later"
  write_mpv_options false
  write_lib "LGPL version 2.1 or later"
}

run_check() {
  "$CHECK" \
    --ffmpeg-build "${FIX}/ffmpeg" \
    --mpv-build "${FIX}/mpv" \
    --lib "${FIX}/lib/libmpv.dylib" \
    "$@"
}

expect_pass() {
  local label="$1"
  shift
  local output
  if output="$(run_check "$@" 2>&1)"; then
    printf 'PASS (accepted): %s\n' "$label"
  else
    printf 'FAIL (expected pass): %s\n%s\n' "$label" "$output"
    exit 1
  fi
}

expect_fail() {
  local label="$1"
  shift
  local output
  if output="$(run_check "$@" 2>&1)"; then
    printf 'FAIL (expected rejection): %s\n%s\n' "$label" "$output"
    exit 1
  fi
  printf 'PASS (rejected): %s\n' "$label"
}

make_bad_lock

reset_fixture
expect_pass "good FFmpeg/mpv/library/sources.lock"

reset_fixture
write_config 1 0 0 "LGPL version 2.1 or later"
expect_fail "FFmpeg CONFIG_GPL=1"

reset_fixture
write_config 0 1 0 "LGPL version 2.1 or later"
expect_fail "FFmpeg CONFIG_NONFREE=1"

reset_fixture
write_config 0 0 1 "LGPL version 2.1 or later"
expect_fail "FFmpeg CONFIG_VERSION3=1"

reset_fixture
write_config 0 0 0 "GPL version 2 or later"
expect_fail "FFmpeg FFMPEG_LICENSE is not LGPL 2.1 or later"

reset_fixture
write_mpv_options true
expect_fail "mpv gpl=true"

reset_fixture
write_lib "configure flags: --enable-gpl"
expect_fail "library contains enable-gpl"

reset_fixture
write_lib "configure flags: --enable-nonfree"
expect_fail "library contains enable-nonfree"

reset_fixture
write_lib "configure flags: --enable-version3"
expect_fail "library contains enable-version3"

reset_fixture
write_lib "GPL version 2 or later"
expect_fail "library contains standalone GPL version"

reset_fixture
write_lib "LGPL version 2.1 or later"
expect_pass "library containing LGPL version is accepted"

reset_fixture
expect_fail "provided but missing FFmpeg build directory" --ffmpeg-build "${FIX}/missing-ffmpeg"

reset_fixture
expect_fail "provided but missing mpv build directory" --mpv-build "${FIX}/missing-mpv"

reset_fixture
expect_fail "provided but missing final dynamic library" --lib "${FIX}/lib/missing.dylib"

reset_fixture
mkdir -p "${TMP_ROOT}/fake-bin"
printf '#!/bin/sh\nexit 1\n' > "${TMP_ROOT}/fake-bin/strings"
chmod +x "${TMP_ROOT}/fake-bin/strings"
if output="$(PATH="${TMP_ROOT}/fake-bin:${PATH}" "$CHECK" \
  --ffmpeg-build "${FIX}/ffmpeg" \
  --mpv-build "${FIX}/mpv" \
  --lib "${FIX}/lib/libmpv.dylib" 2>&1)"; then
  printf 'FAIL (expected rejection): strings command failure\n%s\n' "$output"
  exit 1
fi
if grep -q 'failed to run strings' <<< "$output"; then
  printf 'PASS (rejected): strings command failure\n'
else
  printf 'FAIL: strings failure was not reported\n%s\n' "$output"
  exit 1
fi

reset_fixture
write_lib "opaque dynamic library without license banner"
if output="$(run_check 2>&1)"; then
  if grep -q "no 'LGPL version' string found" <<< "$output" \
    && grep -q "depends only on FFmpeg config.h" <<< "$output"; then
    printf 'PASS (note printed): missing LGPL version string\n'
  else
    printf 'FAIL: missing LGPL version note was not clear\n%s\n' "$output"
    exit 1
  fi
else
  printf 'FAIL: library without LGPL string should pass with a note\n%s\n' "$output"
  exit 1
fi

reset_fixture
{
  printf 'LGPL version 2.1 or later\n'
  dd if=/dev/zero bs=1024 count=1200 2>/dev/null | tr '\0' 'A'
  printf '\n'
} > "${FIX}/lib/libmpv.dylib"
if output="$(run_check 2>&1)"; then
  if grep -q "no 'LGPL version' string found" <<< "$output"; then
    printf 'FAIL: large library text after LGPL version triggered missing note\n%s\n' "$output"
    exit 1
  fi
  printf 'PASS (accepted): >1 MB text after LGPL version does not trigger missing note\n'
else
  printf 'FAIL: large library with LGPL version was rejected\n%s\n' "$output"
  exit 1
fi

reset_fixture
expect_fail "sources.lock with disallowed license" --sources-lock "${TMP_ROOT}/bad-license.lock"

if output="$("$CHECK" 2>&1)"; then
  if grep -q 'skipped' <<< "$output"; then
    printf 'PASS (skipped inputs are reported)\n'
  else
    printf 'FAIL: missing inputs did not report skipped\n%s\n' "$output"
    exit 1
  fi
else
  printf 'FAIL: check-license.sh failed without optional inputs\n%s\n' "$output"
  exit 1
fi

printf 'All check-license cases passed.\n'
