#!/usr/bin/env bash
# Generate THIRD_PARTY.md from sources.lock, or check that it is current.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/gen-third-party.sh [--check]

  (no arguments)  regenerate THIRD_PARTY.md from sources.lock
  --check         exit non-zero if THIRD_PARTY.md is missing or stale
USAGE
}

CHECK=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      CHECK=1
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

require_cmd awk cmp mktemp mv rm
validate_sources_lock

TARGET="${REPO_ROOT}/THIRD_PARTY.md"
TMP_FILE="$(mktemp "${TMPDIR:-/tmp}/velox-third-party.XXXXXX")"
cleanup() {
  rm -f "$TMP_FILE"
}
trap cleanup EXIT INT TERM

{
  printf '# Third-party licenses\n\n'
  printf "Generated from \`sources.lock\` by \`scripts/gen-third-party.sh\`; do not edit by hand.\n\n"
  printf "mpv is built from the upstream source below plus the patches in \`config/patches/\`.\n\n"
  printf '| Name | Version | License (SPDX) | Platform | Source |\n'
  printf '| --- | --- | --- | --- | --- |\n'
  # shellcheck disable=SC2034
  while IFS=$'\t' read -r name version type url revision license platform; do
    printf '| %s | %s | %s | %s | %s |\n' \
      "$name" "$version" "$license" "$platform" "$url"
  done < <(lock_entries)
  printf '\nThe Linux libraries also contain parts of the GCC runtime (libstdc++ and\n'
  printf 'libgcc) of the Ubuntu toolchain that built them, linked statically, under\n'
  printf 'GPL-3.0-or-later with the GCC Runtime Library Exception.\n'
  printf '\nThe Windows libraries also contain the C++, compiler and mingw-w64\n'
  printf 'runtimes of the llvm-mingw release named in \x60versions.env\x60, linked\n'
  printf 'statically, under their permissive licenses.\n'
} > "$TMP_FILE"

if [ "$CHECK" -eq 1 ]; then
  if [ ! -f "$TARGET" ]; then
    log_error "THIRD_PARTY.md is missing; run scripts/gen-third-party.sh"
    exit 1
  fi
  if ! cmp -s "$TMP_FILE" "$TARGET"; then
    log_error "THIRD_PARTY.md is stale; run scripts/gen-third-party.sh"
    exit 1
  fi
  log_info "THIRD_PARTY.md is up to date"
else
  mv "$TMP_FILE" "$TARGET"
  log_info "wrote ${TARGET}"
fi
