#!/usr/bin/env bash
# Build, test and package the three Apple slices on a Mac, add them to the draft
# release that the release workflow created, then publish it.
# Compatible with macOS bash 3.2.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/release-apple.sh [--build-only]

Check out the release tag, wait for the release workflow to create the draft
release, then run this. --build-only builds, tests and packages without looking
at the tag or the release and uploads nothing.

VELOX_SIM_LOCK is the lock file that serialises simulator runs on this Mac
(default: /private/tmp/velox-sim.lock).
USAGE
}

BUILD_ONLY=0
case "${1:-}" in
  "") ;;
  --build-only) BUILD_ONLY=1 ;;
  -h|--help) usage; exit 0 ;;
  *) die "unknown argument: $1" ;;
esac

require_cmd awk ffmpeg gh git mktemp shasum xcrun
load_versions
cd "$REPO_ROOT"

TAG="v${MPV_VERSION}-velox.${BUILD_REVISION}"
REPO="velox-media-studio/velox-mpv-builds"
SLICES="macos-arm64 ios-arm64 ios-arm64-simulator"
APPLE_ASSETS="Libmpv.xcframework.zip MoltenVK.xcframework.zip dSYMs.zip"
OUT_DIR="${REPO_ROOT}/dist/apple-release"

changes="$(git status --porcelain)"
[ -z "$changes" ] || die "the work tree has uncommitted changes:
${changes}"

if [ "$BUILD_ONLY" -eq 0 ]; then
  head_commit="$(git rev-parse HEAD)"
  local_commit="$(git rev-parse -q --verify "refs/tags/${TAG}^{commit}")" \
    || die "tag ${TAG} does not exist here; fetch tags first"
  [ "$local_commit" = "$head_commit" ] || die "tag ${TAG} is not the current commit"
  # An annotated tag lists the commit on the "^{}" line, which sorts last.
  remote_commit="$(git ls-remote origin "refs/tags/${TAG}" "refs/tags/${TAG}^{}" | awk 'END { print $1 }')"
  [ "$remote_commit" = "$head_commit" ] || die "tag ${TAG} on origin is not the current commit"
  draft="$(gh release view "$TAG" --repo "$REPO" --json isDraft --jq .isDraft)" \
    || die "no release for ${TAG} yet; wait for the release workflow"
  [ "$draft" = "true" ] || die "release ${TAG} is already published"
fi

scripts/fetch-sources.sh --platform apple
for slice in $SLICES; do
  rm -rf "${REPO_ROOT}/dist/${slice}"
  scripts/build-apple.sh --slice "$slice"
done

log_info "testing on macOS"
tests/smoke/run.sh --framework-dir dist/macos-arm64
tests/apple/run.sh --framework-dir dist/macos-arm64
tests/apple/run-cjk.sh --framework-dir dist/macos-arm64
tests/apple/run-audio-devices.sh --framework-dir dist/macos-arm64
tests/formats/run.sh --framework-dir dist/macos-arm64
tests/apple/run-metal.sh --framework-dir dist/macos-arm64
tests/apple/run-internals.sh

log_info "testing on the iOS Simulator (waiting for the lock if it is taken)"
/usr/bin/lockf -k -t 3000 "${VELOX_SIM_LOCK:-/private/tmp/velox-sim.lock}" \
  tests/apple/run-ios.sh --framework-dir dist/ios-arm64-simulator

scripts/package-apple.sh --input dist --out "$OUT_DIR"

if [ "$BUILD_ONLY" -eq 1 ]; then
  log_info "build only: nothing uploaded; files are in ${OUT_DIR}"
  exit 0
fi

# The build takes long enough for the tree to have changed under it.
[ -z "$(git status --porcelain)" ] && [ "$(git rev-parse HEAD)" = "$head_commit" ] \
  || die "the work tree changed during the build"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velox-release.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT INT TERM

# One SHA256SUMS for the whole release: the workflow's lines plus ours.
gh release download "$TAG" --repo "$REPO" --pattern SHA256SUMS --dir "$WORK_DIR"
{
  cat "${OUT_DIR}/SHA256SUMS"
  grep -v -e ' Libmpv\.xcframework\.zip$' -e ' MoltenVK\.xcframework\.zip$' \
    -e ' dSYMs\.zip$' "${WORK_DIR}/SHA256SUMS"
} > "${WORK_DIR}/SHA256SUMS.all"
mv "${WORK_DIR}/SHA256SUMS.all" "${WORK_DIR}/SHA256SUMS"

files=("${WORK_DIR}/SHA256SUMS")
for name in $APPLE_ASSETS; do
  files+=("${OUT_DIR}/${name}")
done
gh release upload "$TAG" "${files[@]}" --repo "$REPO" --clobber

# Publish only if what is on the release has every file and matches.
mkdir "${WORK_DIR}/download"
gh release download "$TAG" --repo "$REPO" --dir "${WORK_DIR}/download"
cmp "${WORK_DIR}/SHA256SUMS" "${WORK_DIR}/download/SHA256SUMS" \
  || die "uploaded SHA256SUMS differs"
for name in $APPLE_ASSETS libmpv-android.zip libmpv-android-symbols.zip \
  "velox-mpv-sources-${MPV_VERSION}-velox.${BUILD_REVISION}.tar.zst"; do
  grep -q " ${name}\$" "${WORK_DIR}/download/SHA256SUMS" || die "${name} is not in SHA256SUMS"
done
(cd "${WORK_DIR}/download" && shasum -a 256 -c SHA256SUMS)

{
  scripts/release-notes.sh "$TAG"
  printf '\n## Apple checksums (SHA-256)\n\n```\n'
  cat "${OUT_DIR}/SHA256SUMS"
  printf '```\n'
} > "${WORK_DIR}/notes.md"
gh release edit "$TAG" --repo "$REPO" --notes-file "${WORK_DIR}/notes.md" --draft=false --prerelease
log_info "published ${TAG}"
