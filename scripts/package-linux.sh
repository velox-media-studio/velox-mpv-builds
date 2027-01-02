#!/usr/bin/env bash
# Pack one architecture's stage into libmpv-linux-<arch>.tar.gz and
# libmpv-linux-<arch>-symbols.tar.gz.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/package-linux.sh <x86_64|aarch64> [--out DIR]

  --out DIR   output directory (default: <repo>/dist)
EOF
}

ARCH=""
OUT_DIR="${REPO_ROOT}/dist"
while [ "$#" -gt 0 ]; do
  case "$1" in
    x86_64|aarch64) ARCH="$1"; shift ;;
    --out)
      [ "$#" -ge 2 ] || die "--out requires a value"
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$ARCH" ] || { usage >&2; die "the architecture is required"; }

STAGE="${REPO_ROOT}/dist/linux/${ARCH}"
for path in lib/libmpv.so.2 lib/pkgconfig/mpv.pc include/mpv/client.h include/velox_frames.h licenses/LICENSE symbols/lib/libmpv.so.2.debug; do
  [ -f "${STAGE}/${path}" ] || die "missing from the stage: ${STAGE}/${path}"
done

{
  printf 'libmpv-linux\n'
  printf 'mpv_version=%s\n' "$MPV_VERSION"
  printf 'build_revision=%s\n' "$BUILD_REVISION"
  printf 'arch=%s\n' "$ARCH"
  printf 'max_glibc=%s\n' "$LINUX_MAX_GLIBC"
  printf 'source_commit=%s\n' "${GITHUB_SHA:-$(git -C "$REPO_ROOT" rev-parse HEAD)}"
} > "${STAGE}/VERSION.txt"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
MAIN="${OUT_DIR}/libmpv-linux-${ARCH}.tar.gz"
SYMBOLS="${OUT_DIR}/libmpv-linux-${ARCH}-symbols.tar.gz"
tar -czf "$MAIN" --owner=0 --group=0 -C "$STAGE" VERSION.txt lib include licenses
tar -czf "$SYMBOLS" --owner=0 --group=0 -C "${STAGE}/symbols" lib -C "$STAGE" VERSION.txt
log_info "wrote ${MAIN} ($(wc -c < "$MAIN") bytes)"
log_info "wrote ${SYMBOLS} ($(wc -c < "$SYMBOLS") bytes)"
