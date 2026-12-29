#!/usr/bin/env bash
# FFmpeg configure argument and output helpers.
# Compatible with macOS bash 3.2 and modern bash on Linux.

set -euo pipefail

_ffmpeg_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_ffmpeg_lib_dir}/common.sh"
unset _ffmpeg_lib_dir

FFMPEG_COMPONENTS_FILE="${CONFIG_DIR}/ffmpeg-components.txt"
FFMPEG_FLAGS_FILE="${CONFIG_DIR}/ffmpeg-flags.txt"

_spaces_to_csv() {
  printf '%s\n' "$1" | tr -s '[:space:]' ',' | sed -e 's/^,//' -e 's/,$//'
}

_emit_csv_flag() {
  local flag="$1"
  local values="$2"
  local csv
  csv="$(_spaces_to_csv "$values")"
  if [ -n "$csv" ]; then
    printf '%s=%s\n' "$flag" "$csv"
  fi
}

_emit_all_or_list() {
  local all_flag="$1"
  local list_flag="$2"
  local values="$3"
  local tok
  local csv=""
  local has_all=0
  # Word splitting is intentional: the list comes from our own config file.
  # shellcheck disable=SC2086
  for tok in $values; do
    if [ "$tok" = "all" ]; then
      has_all=1
    else
      csv="${csv},${tok}"
    fi
  done
  if [ "$has_all" -eq 1 ]; then
    printf '%s\n' "$all_flag"
  fi
  if [ -n "$csv" ]; then
    csv="${csv#,}"
    printf '%s=%s\n' "$list_flag" "$csv"
  fi
}

# Print FFmpeg configure arguments derived from config/ffmpeg-components.txt.
# Platform must be apple or android; "all" merges common + apple + android.
ffmpeg_component_flags() {
  local platform="${1:-}"
  local -a sections
  sections=(common)
  case "$platform" in
    apple|android)
      sections+=("$platform")
      ;;
    all)
      sections+=(apple android)
      ;;
    *)
      die "ffmpeg_component_flags: platform must be apple, android or all"
      ;;
  esac

  local protocols=""
  local muxers=""
  local encoders=""
  local demuxers=""
  local decoders=""
  local parsers=""
  local bsfs=""
  local filters=""
  local hwaccels=""
  local line key rest

  while IFS= read -r line; do
    key="${line%%[[:space:]]*}"
    case "$line" in
      *[[:space:]]*) rest="${line#"$key"}" ;;
      *) rest="" ;;
    esac
    rest="$(printf '%s' "$rest" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$key" in
      protocol) protocols="${protocols} ${rest}" ;;
      muxer) muxers="${muxers} ${rest}" ;;
      encoder) encoders="${encoders} ${rest}" ;;
      demuxer) demuxers="${demuxers} ${rest}" ;;
      decoder) decoders="${decoders} ${rest}" ;;
      parser) parsers="${parsers} ${rest}" ;;
      bsf) bsfs="${bsfs} ${rest}" ;;
      filter) filters="${filters} ${rest}" ;;
      hwaccel) hwaccels="${hwaccels} ${rest}" ;;
      *) die "unknown component key in ${FFMPEG_COMPONENTS_FILE}: ${key}" ;;
    esac
  done < <(config_section_lines "$FFMPEG_COMPONENTS_FILE" "${sections[@]}")

  _emit_csv_flag "--enable-protocol" "$protocols"
  _emit_csv_flag "--enable-muxer" "$muxers"
  _emit_csv_flag "--enable-demuxer" "$demuxers"
  _emit_csv_flag "--enable-encoder" "$encoders"
  _emit_csv_flag "--enable-decoder" "$decoders"
  _emit_all_or_list "--enable-parsers" "--enable-parser" "$parsers"
  _emit_all_or_list "--enable-bsfs" "--enable-bsf" "$bsfs"
  _emit_csv_flag "--enable-filter" "$filters"
  _emit_csv_flag "--enable-hwaccel" "$hwaccels"
}

# Print platform configure flags from config/ffmpeg-flags.txt.
ffmpeg_flag_args() {
  local platform="${1:-}"
  local -a sections
  sections=(common)
  case "$platform" in
    apple|android)
      sections+=("$platform")
      ;;
    all)
      sections+=(apple android)
      ;;
    *)
      die "ffmpeg_flag_args: platform must be apple, android or all"
      ;;
  esac
  config_section_lines "$FFMPEG_FLAGS_FILE" "${sections[@]}"
}

# Print all configure arguments for a platform: flags file plus components.
ffmpeg_configure_args() {
  local platform="${1:-}"
  ffmpeg_flag_args "$platform"
  ffmpeg_component_flags "$platform"
}

# Fail if an FFmpeg configure log contains the "did not match anything"
# warning. FFmpeg emits that warning only when an entire comma-separated list
# matches nothing; a single wrong name in a list that also has valid names is
# not reported. Use ffmpeg_verify_components for per-component verification.
# Usage: ffmpeg_check_configure_output <logfile>   (or pipe log on stdin)
ffmpeg_check_configure_output() {
  local log="${1:-}"
  local matches
  if [ -n "$log" ]; then
    [ -f "$log" ] || die "configure log not found: ${log}"
    matches="$(grep -n -F "did not match anything" "$log" || true)"
  else
    matches="$(grep -n -F "did not match anything" || true)"
  fi
  if [ -n "$matches" ]; then
    log_error "FFmpeg configure reported unmatched component names:"
    printf '%s\n' "$matches" >&2
    return 1
  fi
  return 0
}

_ffmpeg_component_suffix() {
  case "$1" in
    protocol) printf 'PROTOCOL' ;;
    muxer) printf 'MUXER' ;;
    encoder) printf 'ENCODER' ;;
    demuxer) printf 'DEMUXER' ;;
    decoder) printf 'DECODER' ;;
    parser) printf 'PARSER' ;;
    bsf) printf 'BSF' ;;
    filter) printf 'FILTER' ;;
    hwaccel) printf 'HWACCEL' ;;
    *) die "unknown component category: $1" ;;
  esac
}

# Verify every component required by config/ffmpeg-components.txt is enabled in
# <build_dir>/config_components.h. Categories using "all" are skipped.
# Prints every missing/disabled component and returns non-zero on failure.
ffmpeg_verify_components() {
  local build_dir="${1:-}"
  local platform="${2:-}"
  local header="${build_dir}/config_components.h"
  local -a sections
  sections=(common)
  case "$platform" in
    apple|android)
      sections+=("$platform")
      ;;
    all)
      sections+=(apple android)
      ;;
    *)
      die "ffmpeg_verify_components: platform must be apple, android or all"
      ;;
  esac
  if [ ! -f "$header" ]; then
    log_error "config_components.h not found: ${header}"
    return 1
  fi

  local failures=0
  local line key rest tok suffix upper macro define_line value
  while IFS= read -r line; do
    key="${line%%[[:space:]]*}"
    case "$line" in
      *[[:space:]]*) rest="${line#"$key"}" ;;
      *) rest="" ;;
    esac
    suffix="$(_ffmpeg_component_suffix "$key")"
    # Word splitting is intentional: values come from our own config file.
    # shellcheck disable=SC2086
    set -- $rest
    if [ "$#" -eq 0 ]; then
      continue
    fi
    local has_all=0
    for tok in "$@"; do
      if [ "$tok" = "all" ]; then
        has_all=1
      fi
    done
    if [ "$has_all" -eq 1 ]; then
      continue
    fi
    for tok in "$@"; do
      upper="$(printf '%s' "$tok" | tr '[:lower:]' '[:upper:]')"
      macro="CONFIG_${upper}_${suffix}"
      define_line="$(grep -E "^#define[[:space:]]+${macro}[[:space:]]+" "$header" | head -n 1 || true)"
      if [ -z "$define_line" ]; then
        log_error "missing component: ${key} ${tok} (${macro} not found in ${header})"
        failures=$((failures + 1))
        continue
      fi
      value="$(printf '%s\n' "$define_line" | awk '{ print $3 }')"
      if [ "$value" != "1" ]; then
        log_error "disabled component: ${key} ${tok} (${macro}=${value})"
        failures=$((failures + 1))
      fi
    done
  done < <(config_section_lines "$FFMPEG_COMPONENTS_FILE" "${sections[@]}")

  if [ "$failures" -gt 0 ]; then
    log_error "FFmpeg component verification failed: ${failures} missing or disabled component(s)"
    return 1
  fi
  return 0
}
