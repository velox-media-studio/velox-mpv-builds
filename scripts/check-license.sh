#!/usr/bin/env bash
# License gate for FFmpeg build config, mpv build options, final dynamic
# libraries and sources.lock. Omitted optional inputs are reported as skipped.
# Compatible with macOS bash 3.2 and modern bash on Linux.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

# Licenses approved for sources.lock. glslang's multi-license LICENSE.txt is
# recorded faithfully as an SPDX expression; its components are listed here.
ALLOWED_LICENSES="
LGPL-2.1-or-later
ISC
FTL
MIT
MIT-Modern-Variant
HPND-sell-variant
Zlib
BSD-2-Clause
Apache-2.0
BSD-3-Clause
GPL-3.0-or-later WITH Bison-exception-2.2
AML-glslang
MIT-Khronos-old
LicenseRef-public-domain
"

usage() {
  cat <<'EOF'
Usage: scripts/check-license.sh [options]

  --ffmpeg-build DIR   FFmpeg build directory containing config.h
  --mpv-build DIR      mpv meson build directory (meson-info intro JSON)
  --lib FILE           final dynamic library (repeatable)
  --sources-lock FILE  sources.lock to validate (default: repo sources.lock)
  -h, --help           show this help

Omitted inputs are reported as skipped; provided but missing paths fail.
EOF
}

FFMPEG_BUILD=""
MPV_BUILD=""
LIBS=""
LOCK_FILE="$SOURCES_LOCK"
FAILURES=0

fail() {
  log_error "$*"
  FAILURES=$((FAILURES + 1))
}

add_lib() {
  if [ -n "$LIBS" ]; then
    LIBS="${LIBS}"$'\n'"$1"
  else
    LIBS="$1"
  fi
  return 0
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ffmpeg-build)
      [ "$#" -ge 2 ] || die "--ffmpeg-build requires a value"
      FFMPEG_BUILD="$2"
      shift 2
      ;;
    --ffmpeg-build=*)
      FFMPEG_BUILD="${1#--ffmpeg-build=}"
      shift
      ;;
    --mpv-build)
      [ "$#" -ge 2 ] || die "--mpv-build requires a value"
      MPV_BUILD="$2"
      shift 2
      ;;
    --mpv-build=*)
      MPV_BUILD="${1#--mpv-build=}"
      shift
      ;;
    --lib)
      [ "$#" -ge 2 ] || die "--lib requires a value"
      add_lib "$2"
      shift 2
      ;;
    --lib=*)
      add_lib "${1#--lib=}"
      shift
      ;;
    --sources-lock)
      [ "$#" -ge 2 ] || die "--sources-lock requires a value"
      LOCK_FILE="$2"
      shift 2
      ;;
    --sources-lock=*)
      LOCK_FILE="${1#--sources-lock=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

require_cmd awk df grep sed strings

check_ffmpeg_build() {
  local build_dir="$1"
  local config="${build_dir}/config.h"
  local macro line value license
  if [ ! -d "$build_dir" ]; then
    fail "FFmpeg build directory not found: ${build_dir}"
    return 0
  fi
  if [ ! -f "$config" ]; then
    fail "FFmpeg config.h not found: ${config}"
    return 0
  fi
  for macro in CONFIG_GPL CONFIG_NONFREE CONFIG_VERSION3; do
    line="$(grep -E "^#define[[:space:]]+${macro}[[:space:]]+" "$config" | head -n 1 || true)"
    if [ -z "$line" ]; then
      fail "FFmpeg ${macro} is missing from ${config}"
      continue
    fi
    value="$(printf '%s\n' "$line" | awk '{ print $3 }')"
    if [ "$value" != "0" ]; then
      fail "FFmpeg ${macro} must be 0 (got ${value}) in ${config}"
    fi
  done
  license="$(sed -nE 's/^#define[[:space:]]+FFMPEG_LICENSE[[:space:]]+"([^"]*)".*/\1/p' "$config" | head -n 1)"
  if [ "$license" != "LGPL version 2.1 or later" ]; then
    fail "FFmpeg FFMPEG_LICENSE must be 'LGPL version 2.1 or later' (got '${license}') in ${config}"
  fi
  return 0
}

check_mpv_build() {
  local build_dir="$1"
  local opts_json="${build_dir}/meson-info/intro-buildoptions.json"
  local state
  if [ ! -d "$build_dir" ]; then
    fail "mpv build directory not found: ${build_dir}"
    return 0
  fi
  if [ ! -f "$opts_json" ]; then
    fail "mpv meson build options not found: ${opts_json}"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    fail "python3 is required to read ${opts_json}"
    return 0
  fi
  state="$(python3 - "$opts_json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    options = json.load(handle)
values = [
    item.get("value")
    for item in options
    if isinstance(item, dict) and item.get("name") == "gpl"
]
if not values:
    print("missing")
elif len(values) > 1:
    print("duplicate")
elif values[0] is False:
    print("false")
elif values[0] is True:
    print("true")
else:
    print("invalid:" + repr(values[0]))
PY
)" || {
    fail "failed to parse mpv build options: ${opts_json}"
    return 0
  }
  if [ "$state" != "false" ]; then
    fail "mpv option gpl must be false (got ${state}) in ${opts_json}"
  fi
  return 0
}

check_library() {
  local lib="$1"
  local strings_out bad_flags bad_gpl
  if [ ! -f "$lib" ]; then
    fail "final dynamic library not found: ${lib}"
    return 0
  fi
  if ! strings_out="$(strings "$lib" 2>/dev/null)"; then
    fail "failed to run strings on ${lib}"
    return 0
  fi
  bad_flags="$(printf '%s\n' "$strings_out" | grep -E 'enable-gpl|enable-nonfree|enable-version3' | sort -u || true)"
  if [ -n "$bad_flags" ]; then
    fail "forbidden configure string in ${lib}:"
    printf '%s\n' "$bad_flags" >&2
  fi
  # Match standalone "GPL version", not the substring inside "LGPL version".
  bad_gpl="$(printf '%s\n' "$strings_out" | grep -E '(^|[^[:alpha:]])GPL version' | sort -u || true)"
  if [ -n "$bad_gpl" ]; then
    fail "forbidden GPL version string in ${lib}:"
    printf '%s\n' "$bad_gpl" >&2
  fi
  if ! grep -q 'LGPL version' <<< "$strings_out"; then
    log_warn "note: no 'LGPL version' string found in ${lib}; binary check cannot confirm the license, so the conclusion depends only on FFmpeg config.h"
  fi
  return 0
}

license_term_allowed() {
  local term="$1"
  local allowed
  while IFS= read -r allowed; do
    [ -n "$allowed" ] || continue
    if [ "$term" = "$allowed" ]; then
      return 0
    fi
  done <<EOF
$ALLOWED_LICENSES
EOF
  return 1
}

# Separate function to keep the SPDX tokenizer readable and shellcheck-clean.
_license_terms() {
  local license="$1"
  VELOX_LICENSE_EXPR="$license" awk 'BEGIN {
    expr = ENVIRON["VELOX_LICENSE_EXPR"]
    gsub(/[()]/, "", expr)
    gsub(/[[:space:]]+AND[[:space:]]+/, "\n", expr)
    gsub(/[[:space:]]+OR[[:space:]]+/, "\n", expr)
    print expr
  }'
}

check_sources_lock_impl() {
  local lock="$1"
  local name version type url revision license platform term
  if [ ! -f "$lock" ]; then
    fail "sources.lock not found: ${lock}"
    return 0
  fi
  validate_sources_lock "$lock"
  # shellcheck disable=SC2034
  while IFS=$'\t' read -r name version type url revision license platform; do
    while IFS= read -r term; do
      term="$(printf '%s' "$term" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
      [ -n "$term" ] || continue
      if ! license_term_allowed "$term"; then
        fail "sources.lock license for ${name} is not in the allowed list: ${term}"
      fi
    done < <(_license_terms "$license")
  done < <(lock_entries "$lock")
  return 0
}

if [ -z "$FFMPEG_BUILD" ]; then
  log_info "skipped: FFmpeg build directory not provided"
else
  check_ffmpeg_build "$FFMPEG_BUILD"
fi

if [ -z "$MPV_BUILD" ]; then
  log_info "skipped: mpv build directory not provided"
else
  check_mpv_build "$MPV_BUILD"
fi

if [ -z "$LIBS" ]; then
  log_info "skipped: final dynamic library not provided"
else
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    check_library "$lib"
  done <<< "$LIBS"
fi

check_sources_lock_impl "$LOCK_FILE"

if [ "$FAILURES" -gt 0 ]; then
  log_error "license check failed: ${FAILURES} issue(s)"
  exit 1
fi
log_info "license check passed"
