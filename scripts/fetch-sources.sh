#!/usr/bin/env bash
# Download, verify and extract sources listed in sources.lock.
# --verify-only downloads one entry at a time, verifies it and deletes it.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/fetch-sources.sh [--platform all|apple|android] [--verify-only]

  --platform PLATFORM  all (default), apple or android
  --verify-only        download/verify one entry at a time, then delete it
  -h, --help           show this help

Environment:
  VELOX_BUILD_DIR      working directory (default: <repo>/build)
EOF
}

PLATFORM="all"
VERIFY_ONLY=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --platform)
      [ "$#" -ge 2 ] || die "--platform requires a value"
      PLATFORM="$2"
      shift 2
      ;;
    --platform=*)
      PLATFORM="${1#--platform=}"
      shift
      ;;
    --verify-only)
      VERIFY_ONLY=1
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

validate_platform "$PLATFORM"
require_cmd awk curl git grep mkdir mktemp mv rm sed tar
validate_sources_lock
require_free_space "$BUILD_DIR"

mkdir -p "$TMP_DIR"
WORK_TMP="$(mktemp -d "${TMP_DIR}/fetch.XXXXXX")"

cleanup() {
  if [ -n "${WORK_TMP:-}" ] && [ -d "$WORK_TMP" ]; then
    rm -rf "$WORK_TMP"
  fi
  rmdir "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

download_archive() {
  local name="$1"
  local url="$2"
  local dest="$3"
  log_info "downloading ${name}"
  curl -fsSL \
    --retry 5 \
    --retry-all-errors \
    --retry-delay 2 \
    --connect-timeout 30 \
    --max-filesize 314572800 \
    -o "$dest" \
    "$url" || die "download failed: ${name} (${url})"
}

fetch_tarball() {
  local name="$1"
  local version="$2"
  local url="$3"
  local expected_sha="$4"
  local archive="${WORK_TMP}/${name}.archive"
  local actual_sha entry_count top stage

  download_archive "$name" "$url" "$archive"
  actual_sha="$(sha256_file "$archive")"
  if [ "$actual_sha" != "$expected_sha" ]; then
    die "SHA256 mismatch for ${name} ${version}: expected ${expected_sha}, got ${actual_sha}"
  fi
  log_info "verified ${name} ${version} (sha256 ${actual_sha})"

  if [ "$VERIFY_ONLY" -eq 1 ]; then
    rm -f "$archive"
    return 0
  fi

  stage="${WORK_TMP}/${name}.extract"
  mkdir -p "$stage"
  tar -xf "$archive" -C "$stage"
  entry_count="$(find "$stage" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
  if [ "$entry_count" != "1" ]; then
    die "unexpected archive layout for ${name}: expected one top-level entry, got ${entry_count}"
  fi
  top="$(find "$stage" -mindepth 1 -maxdepth 1)"
  if [ ! -d "$top" ]; then
    die "unexpected archive layout for ${name}: top-level entry is not a directory"
  fi

  mkdir -p "$SRC_DIR"
  rm -rf "${SRC_DIR:?}/${name}"
  mv "$top" "${SRC_DIR}/${name}"
  rm -rf "$stage" "$archive"
  log_info "extracted ${name} -> ${SRC_DIR}/${name}"
}

fetch_git() {
  local name="$1"
  local version="$2"
  local url="$3"
  local commit="$4"
  local repo="${WORK_TMP}/${name}.git"
  local actual_commit

  log_info "fetching ${name} ${version} (${commit})"
  git init -q "$repo"
  git -C "$repo" remote add origin "$url"
  GIT_TERMINAL_PROMPT=0 git -C "$repo" fetch --quiet --depth 1 --no-tags origin "$commit" \
    || die "failed to fetch locked commit for ${name}: ${commit}"
  GIT_TERMINAL_PROMPT=0 git -C "$repo" checkout --quiet --detach FETCH_HEAD
  actual_commit="$(git -C "$repo" rev-parse HEAD)"
  if [ "$actual_commit" != "$commit" ]; then
    die "commit mismatch for ${name}: expected ${commit}, got ${actual_commit}"
  fi
  log_info "verified ${name} ${version} (commit ${actual_commit})"

  GIT_TERMINAL_PROMPT=0 git -C "$repo" submodule update --quiet --init --recursive --depth 1 \
    || die "failed to fetch shallow submodules for ${name}"
  if git -C "$repo" submodule status --recursive | grep -q '^-'; then
    die "submodule checkout is incomplete for ${name}"
  fi

  if [ "$VERIFY_ONLY" -eq 1 ]; then
    rm -rf "$repo"
    return 0
  fi

  mkdir -p "$SRC_DIR"
  rm -rf "${SRC_DIR:?}/${name}"
  mv "$repo" "${SRC_DIR}/${name}"
  log_info "checked out ${name} -> ${SRC_DIR}/${name}"
}

count=0
# shellcheck disable=SC2034
while IFS=$'\t' read -r name version type url revision license platform; do
  count=$((count + 1))
  case "$type" in
    tarball)
      fetch_tarball "$name" "$version" "$url" "$revision"
      ;;
    git)
      fetch_git "$name" "$version" "$url" "$revision"
      ;;
    *)
      die "unsupported source type for ${name}: ${type}"
      ;;
  esac
  # Keep at most one downloaded/fetched entry on disk at a time.
  rm -rf "${WORK_TMP:?}/${name}.archive" "${WORK_TMP:?}/${name}.extract" "${WORK_TMP:?}/${name}.git"
done < <(sources_for_platform "$PLATFORM")

[ "$count" -gt 0 ] || die "no sources matched platform ${PLATFORM}"
if [ "$VERIFY_ONLY" -eq 1 ]; then
  log_info "verify-only OK: ${count} source(s) for platform ${PLATFORM}"
else
  log_info "fetched ${count} source(s) into ${SRC_DIR}"
fi
