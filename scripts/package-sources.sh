#!/usr/bin/env bash
# Build the LGPL corresponding-source bundle for a release.
# Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/package-sources.sh [--version VERSION] [--out DIR]

  --version VERSION  release version used in the archive name
                     (default: <MPV_VERSION>-velox.<BUILD_REVISION>)
  --out DIR          output directory (default: <repo>/dist)
USAGE
}

VERSION="${MPV_VERSION}-velox.${BUILD_REVISION}"
OUT_DIR="${REPO_ROOT}/dist"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      shift
      ;;
    --out)
      [ "$#" -ge 2 ] || die "--out requires a value"
      OUT_DIR="$2"
      shift 2
      ;;
    --out=*)
      OUT_DIR="${1#--out=}"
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

[ -n "$VERSION" ] || die "--version must not be empty"
require_cmd awk basename curl find git mkdir mktemp rm sed sort tar zstd
validate_sources_lock
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=gc.auto
export GIT_CONFIG_VALUE_0=0
export GIT_CONFIG_KEY_1=maintenance.auto
export GIT_CONFIG_VALUE_1=false
export GIT_AUTHOR_NAME="Velox Build"
export GIT_AUTHOR_EMAIL="build@localhost"
export GIT_COMMITTER_NAME="Velox Build"
export GIT_COMMITTER_EMAIL="build@localhost"
export GIT_CONFIG_GLOBAL=/dev/null

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velox-sources.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

STAGE_NAME="velox-mpv-sources-${VERSION}"
STAGE="${WORK_DIR}/${STAGE_NAME}"
mkdir -p "${STAGE}/sources" "${STAGE}/patches"

log_info "assembling corresponding source bundle ${STAGE_NAME}"
cp -R "${REPO_ROOT}/scripts" "${STAGE}/scripts"
cp -R "${REPO_ROOT}/config" "${STAGE}/config"
if [ -d "${REPO_ROOT}/config/patches" ]; then
  cp -R "${REPO_ROOT}/config/patches/." "${STAGE}/patches/"
fi
cp "${REPO_ROOT}/versions.env" "${STAGE}/versions.env"
cp "${REPO_ROOT}/sources.lock" "${STAGE}/sources.lock"
cp "${REPO_ROOT}/THIRD_PARTY.md" "${STAGE}/THIRD_PARTY.md"
cp "${REPO_ROOT}/LICENSE" "${STAGE}/LICENSE"
if [ -f "${REPO_ROOT}/README.md" ]; then
  cp "${REPO_ROOT}/README.md" "${STAGE}/README.md"
fi
find "$STAGE" -name '.DS_Store' -delete

MANIFEST="${STAGE}/sources/SOURCES.txt"
{
  printf '# name\tversion\ttype\tfile\tlock_value\tarchive_sha256\n'
} > "$MANIFEST"

while IFS=$'\t' read -r name version type url revision license platform; do
  : "$license" "$platform"
  dest="${STAGE}/sources/${name}"
  mkdir -p "$dest"
  archive=""
  case "$type" in
    tarball)
      filename="$(basename "$url")"
      archive="${dest}/${filename}"
      log_info "sources: downloading ${name} ${version}"
      curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
        --connect-timeout 30 --max-filesize 314572800 \
        -o "$archive" "$url"
      actual="$(sha256_file "$archive")"
      if [ "$actual" != "$revision" ]; then
        die "SHA256 mismatch for ${name}: expected ${revision}, got ${actual}"
      fi
      ;;
    git)
      log_info "sources: fetching ${name} ${version} (${revision})"
      git_parent="${WORK_DIR}/git-${name}"
      mkdir -p "$git_parent"
      repo="${git_parent}/${name}"
      git init -q -b main "$repo" 2>/dev/null || git init -q "$repo"
      git -C "$repo" remote add origin "$url"
      git -C "$repo" fetch --quiet --depth 1 --no-tags origin "$revision"
      git -C "$repo" checkout --quiet --detach FETCH_HEAD
      actual_commit="$(git -C "$repo" rev-parse HEAD)"
      if [ "$actual_commit" != "$revision" ]; then
        die "commit mismatch for ${name}: expected ${revision}, got ${actual_commit}"
      fi
      git -C "$repo" submodule update --quiet --init --recursive --depth 1
      submodule_status="$(git -C "$repo" submodule status --recursive)"
      if grep -q '^-' <<< "$submodule_status"; then
        die "submodule checkout is incomplete for ${name}"
      fi
      # Keep git metadata (so the pinned commit can be verified offline), but
      # drop reflogs and transient fetch metadata.
      find "${repo}/.git" -type d -name logs -prune -exec rm -rf {} + 2>/dev/null || true
      rm -f "${repo}/.git/FETCH_HEAD" "${repo}/.git/ORIG_HEAD" "${repo}/.git/COMMIT_EDITMSG"
      find "$repo" -name '.DS_Store' -delete
      archive="${dest}/${name}-${version}-${revision}.tar.gz"
      ( cd "$git_parent" && COPYFILE_DISABLE=1 tar -czf "$archive" \
          --exclude='.DS_Store' "$name" )
      ;;
    *)
      die "unsupported source type for ${name}: ${type}"
      ;;
  esac
  archive_sha="$(sha256_file "$archive")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$name" "$version" "$type" "${archive#"${STAGE}"/}" "$revision" "$archive_sha" >> "$MANIFEST"
done < <(lock_entries)

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
OUT_FILE="${OUT_DIR}/velox-mpv-sources-${VERSION}.tar.zst"
rm -f "$OUT_FILE"
log_info "compressing ${OUT_FILE}"
tar -cf - -C "$WORK_DIR" "$STAGE_NAME" | zstd -T0 -10 -q -o "$OUT_FILE"
[ -s "$OUT_FILE" ] || die "source archive was not created: ${OUT_FILE}"
log_info "wrote ${OUT_FILE} ($(wc -c < "$OUT_FILE" | tr -d ' ') bytes, sha256 $(sha256_file "$OUT_FILE"))"
