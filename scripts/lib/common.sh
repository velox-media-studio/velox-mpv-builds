#!/usr/bin/env bash
# shellcheck disable=SC2034
# Shared logging, paths, versions.env and sources.lock helpers.
# Compatible with macOS bash 3.2 and modern bash on Linux.

set -euo pipefail

_common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_common_dir}/../.." && pwd)"
unset _common_dir

CONFIG_DIR="${REPO_ROOT}/config"
VERSIONS_FILE="${REPO_ROOT}/versions.env"
SOURCES_LOCK="${REPO_ROOT}/sources.lock"

# Working root for downloads, extracted sources and build trees.
# Override with VELOX_BUILD_DIR (absolute, or relative to the caller's cwd).
BUILD_DIR="${VELOX_BUILD_DIR:-${REPO_ROOT}/build}"
SRC_DIR="${BUILD_DIR}/src"
DL_DIR="${BUILD_DIR}/downloads"
TMP_DIR="${BUILD_DIR}/tmp"

# Refuse downloads when less than 2 GiB is free (in KiB).
VELOX_MIN_FREE_KB="${VELOX_MIN_FREE_KB:-2097152}"

log_info() {
  printf '[info] %s\n' "$*" >&2
}

log_warn() {
  printf '[warn] %s\n' "$*" >&2
}

log_error() {
  printf '[error] %s\n' "$*" >&2
}

die() {
  log_error "$*"
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
}

require_free_space() {
  local path="${1:-$BUILD_DIR}"
  local avail
  while [ ! -e "$path" ] && [ "$path" != "/" ]; do
    path="$(dirname "$path")"
  done
  avail="$(df -Pk "$path" | awk 'NR == 2 { print $4 }')"
  [ -n "$avail" ] || die "cannot determine free disk space for ${path}"
  if [ "$avail" -lt "$VELOX_MIN_FREE_KB" ]; then
    die "less than 2 GB free at ${path} (${avail} KiB available); stopping"
  fi
}

sha256_file() {
  local file="$1"
  [ -f "$file" ] || die "file not found: ${file}"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{ print $1 }'
  else
    die "neither shasum nor sha256sum is available"
  fi
}

# Load versions.env (strict KEY=VALUE lines) and export every value.
load_versions() {
  local file="$VERSIONS_FILE"
  local line key value
  [ -f "$file" ] || die "versions file not found: ${file}"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    case "$line" in
      *=*) ;;
      *) die "invalid line in versions.env: ${line}" ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      ''|*[!A-Za-z0-9_]*) die "invalid key in versions.env: ${key}" ;;
    esac
    [ -n "$value" ] || die "empty value in versions.env for ${key}"
    export "${key}=${value}"
  done < "$file"
}

# Every platform the repository builds for. To add one, add its name here; the
# README section "Adding a platform" lists the rest.
VELOX_PLATFORMS="apple android linux windows"

validate_platform() {
  case " all ${VELOX_PLATFORMS} " in
    *" ${1:-<empty>} "*) ;;
    *) die "invalid platform: ${1:-<empty>} (expected all or one of: ${VELOX_PLATFORMS})" ;;
  esac
}

validate_sources_lock() {
  local lock="${1:-$SOURCES_LOCK}"
  [ -f "$lock" ] || die "sources lock not found: ${lock}"
  awk -F '\t' -v platforms="all ${VELOX_PLATFORMS}" '
    BEGIN {
      ok = 1
      split(platforms, names, " ")
      for (i in names) known[names[i]] = 1
    }
    /^[[:space:]]*$/ { next }
    /^[[:space:]]*#/ { next }
    {
      if (NF != 7) {
        printf "sources.lock:%d: expected 7 tab-separated fields, got %d\n", NR, NF > "/dev/stderr"
        ok = 0
        next
      }
      for (i = 1; i <= 7; i++) {
        if ($i == "") {
          printf "sources.lock:%d: field %d is empty\n", NR, i > "/dev/stderr"
          ok = 0
        }
      }
      if ($1 !~ /^[A-Za-z0-9][A-Za-z0-9._+-]*$/ || $2 ~ /[[:space:]]/ || $4 ~ /[[:space:]]/) {
        printf "sources.lock:%d: name must start with a letter or digit; version/url must not contain whitespace\n", NR > "/dev/stderr"
        ok = 0
      }
      if ($3 != "tarball" && $3 != "git") {
        printf "sources.lock:%d: type must be tarball or git\n", NR > "/dev/stderr"
        ok = 0
      } else if ($3 == "tarball") {
        if (length($5) != 64 || $5 !~ /^[0-9a-f]+$/) {
          printf "sources.lock:%d: tarball revision must be a 64-char lowercase SHA256\n", NR > "/dev/stderr"
          ok = 0
        }
      } else {
        if (length($5) != 40 || $5 !~ /^[0-9a-f]+$/) {
          printf "sources.lock:%d: git revision must be a 40-char lowercase commit SHA\n", NR > "/dev/stderr"
          ok = 0
        }
      }
      n = split($7, listed, ",")
      for (i = 1; i <= n; i++) {
        if (!(listed[i] in known)) {
          printf "sources.lock:%d: unknown platform %s (expected %s)\n", NR, listed[i], platforms > "/dev/stderr"
          ok = 0
        }
      }
      if ($1 in seen) {
        printf "sources.lock:%d: duplicate name %s\n", NR, $1 > "/dev/stderr"
        ok = 0
      } else {
        seen[$1] = 1
      }
    }
    END { if (!ok) exit 1 }
  ' "$lock" || die "invalid sources.lock: ${lock}"
}

lock_entries() {
  local lock="${1:-$SOURCES_LOCK}"
  awk -F '\t' '
    /^[[:space:]]*$/ { next }
    /^[[:space:]]*#/ { next }
    { print $0 }
  ' "$lock"
}

# Print lock entries for a platform. "all" prints every entry; a platform name
# prints the entries marked "all" and those whose comma-separated platform list
# has that name.
sources_for_platform() {
  local target="${1:-all}"
  local name version type url revision license platform
  validate_platform "$target"
  validate_sources_lock
  while IFS=$'\t' read -r name version type url revision license platform; do
    if [ "$target" = "all" ] || [ "$platform" = "all" ] || [[ ",${platform}," == *",${target},"* ]]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$name" "$version" "$type" "$url" "$revision" "$license" "$platform"
    fi
  done < <(lock_entries)
}

# Print trimmed, non-comment lines from the selected [section] blocks of a
# config file. Usage: config_section_lines <file> <section>...
config_section_lines() {
  local file="$1"
  shift
  local wanted=" $* "
  [ -f "$file" ] || die "config file not found: ${file}"
  awk -v wanted="$wanted" '
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/#.*/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "") next
      if (line ~ /^\[.*\]$/) {
        section = substr(line, 2, length(line) - 2)
        active = index(wanted, " " section " ") > 0
        next
      }
      if (active) print line
    }
  ' "$file"
}

# Apply config/patches/<name> to the fetched mpv tree, in the order given. Sets
# DEP_MPV_EXTRA_KEY so that a changed patch list rebuilds mpv.
apply_mpv_patches() {
  local name
  local -a files
  files=()
  DEP_MPV_EXTRA_KEY="mpv-patches:"
  for name in "$@"; do
    files+=("${CONFIG_DIR}/patches/${name}")
  done
  apply_source_patches mpv "${files[@]}"
  for name in "${files[@]}"; do
    DEP_MPV_EXTRA_KEY="${DEP_MPV_EXTRA_KEY} $(sha256_file "$name")"
  done
}

# Apply config/patches/<file> to the fetched tree of a source, in the order
# given. Applied patches are recorded in the tree, so a second run is a no-op.
# Usage: apply_source_patches <source name> <patch file>...
apply_source_patches() {
  local source="$1"
  shift
  local dir="${SRC_DIR}/${source}"
  local stamp="${dir}/.velox-patches"
  local file name sum
  for file in "$@"; do
    [ -f "$file" ] || die "patch not found: ${file}"
    name="${file##*/}"
    sum="$(sha256_file "$file")"
    if [ -f "$stamp" ] && grep -Fqx "${name} ${sum}" "$stamp"; then
      log_info "patch: ${name} already applied"
      continue
    fi
    # Dry run first so a failing patch leaves the tree untouched.
    patch -p1 -N -f --dry-run -d "$dir" < "$file" >/dev/null \
      || die "patch ${name} does not apply; delete ${dir} and run scripts/fetch-sources.sh again"
    patch -p1 -N -f -d "$dir" < "$file" >/dev/null || die "failed to apply patch ${name}"
    printf '%s %s\n' "$name" "$sum" >> "$stamp"
    log_info "patch: applied ${name}"
  done
}

# Succeed if every patch recorded in a source tree is still the one in
# config/patches, so that a changed patch leads to a fresh tree.
source_patches_current() {
  local stamp="${SRC_DIR}/$1/.velox-patches"
  local name sum
  [ -f "$stamp" ] || return 0
  while read -r name sum; do
    [ -f "${CONFIG_DIR}/patches/${name}" ] || return 1
    [ "$(sha256_file "${CONFIG_DIR}/patches/${name}")" = "$sum" ] || return 1
  done < "$stamp"
}

load_versions
