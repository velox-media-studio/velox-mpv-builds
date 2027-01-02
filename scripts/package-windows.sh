#!/usr/bin/env bash
# Pack one architecture's stage into libmpv-windows-<arch>.zip and
# libmpv-windows-<arch>-symbols.zip.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/package-windows.sh <x86_64|arm64> [--out DIR]

  --out DIR   output directory (default: <repo>/dist)
EOF
}

ARCH=""
OUT_DIR="${REPO_ROOT}/dist"
while [ "$#" -gt 0 ]; do
  case "$1" in
    x86_64|arm64) ARCH="$1"; shift ;;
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

STAGE="${REPO_ROOT}/dist/windows/${ARCH}"
for path in bin/libmpv-2.dll lib/mpv.lib lib/libmpv.dll.a lib/mpv.def lib/pkgconfig/mpv.pc include/mpv/client.h include/velox_frames.h licenses/LICENSE symbols/bin/libmpv-2.pdb; do
  [ -f "${STAGE}/${path}" ] || die "missing from the stage: ${STAGE}/${path}"
done

require_cmd zip
{
  printf 'libmpv-windows\n'
  printf 'mpv_version=%s\n' "$MPV_VERSION"
  printf 'build_revision=%s\n' "$BUILD_REVISION"
  printf 'arch=%s\n' "$ARCH"
  printf 'llvm_mingw=%s\n' "$LLVM_MINGW_VERSION"
  printf 'source_commit=%s\n' "${GITHUB_SHA:-$(git -C "$REPO_ROOT" rev-parse HEAD)}"
} > "${STAGE}/VERSION.txt"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
MAIN="${OUT_DIR}/libmpv-windows-${ARCH}.zip"
SYMBOLS="${OUT_DIR}/libmpv-windows-${ARCH}-symbols.zip"
rm -f "$MAIN" "$SYMBOLS"
(cd "$STAGE" && zip -q -X -r "$MAIN" VERSION.txt bin lib include licenses)
(cd "$STAGE/symbols" && zip -q -X -r "$SYMBOLS" bin)
(cd "$STAGE" && zip -q -X "$SYMBOLS" VERSION.txt)
log_info "wrote ${MAIN} ($(wc -c < "$MAIN") bytes)"
log_info "wrote ${SYMBOLS} ($(wc -c < "$SYMBOLS") bytes)"
