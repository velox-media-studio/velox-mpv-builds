#!/usr/bin/env bash
# Build and verify the LGPL libmpv DLL for Windows, cross-compiled on x86_64
# Linux with llvm-mingw (UCRT).

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
# shellcheck source=scripts/lib/ffmpeg.sh
. "${_script_dir}/lib/ffmpeg.sh"
# shellcheck source=scripts/lib/deps.sh
. "${_script_dir}/lib/deps.sh"
# shellcheck source=scripts/lib/deps-windows.sh
. "${_script_dir}/lib/deps-windows.sh"
# shellcheck source=scripts/lib/meson-cross.sh
. "${_script_dir}/lib/meson-cross.sh"
# shellcheck source=scripts/lib/artifacts.sh
. "${_script_dir}/lib/artifacts.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/build-windows.sh <x86_64|arm64>

Runs on x86_64 Linux.

Environment:
  VELOX_BUILD_DIR    working directory (default: <repo>/build)
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  x86_64) ARCH="$1" TARGET_CPU="x86_64" CPU_FAMILY="x86_64" CMAKE_CPU="AMD64" MACHINE="i386:x86-64" ;;
  arm64) ARCH="$1" TARGET_CPU="aarch64" CPU_FAMILY="aarch64" CMAKE_CPU="ARM64" MACHINE="arm64" ;;
  *) usage >&2; die "expected x86_64 or arm64" ;;
esac
[ "$#" -eq 1 ] || die "unexpected arguments after the architecture"
[ "$(uname -s)-$(uname -m)" = "Linux-x86_64" ] || die "Windows builds require an x86_64 Linux host"

BUILD_START=$SECONDS

require_cmd awk cmake curl df find grep head make meson nasm patch pkg-config python3 sed sort strings tar
require_free_space "$BUILD_DIR"

for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang zlib nv-codec-headers spirv-cross shaderc spirv-tools spirv-headers win-iconv; do
  [ -d "${SRC_DIR}/${name}" ] || die "source tree missing: ${SRC_DIR}/${name} (run scripts/fetch-sources.sh --platform windows first)"
done

apply_mpv_patches mpv-ass-full-picture-when-cropped.patch

install_llvm_mingw
TRIPLE="${TARGET_CPU}-w64-mingw32"
TOOLS="${LLVM_MINGW_ROOT}/bin"
export PATH="${TOOLS}:${PATH}"
CC="${TOOLS}/${TRIPLE}-clang"
CXX="${TOOLS}/${TRIPLE}-clang++"
AR="${TOOLS}/llvm-ar"
RANLIB="${TOOLS}/llvm-ranlib"
NM="${TOOLS}/llvm-nm"
STRIP="${TOOLS}/llvm-strip"
WINDRES="${TOOLS}/${TRIPLE}-windres"
export CC CXX AR RANLIB NM STRIP WINDRES

ARCH_BUILD_DIR="${BUILD_DIR}/windows/${ARCH}"
DEP_PREFIX="${ARCH_BUILD_DIR}/prefix"
DEP_BUILD_ROOT="${ARCH_BUILD_DIR}/deps"
DIST_DIR="${REPO_ROOT}/dist/windows/${ARCH}"
mkdir -p "$DEP_PREFIX/lib" "$DEP_BUILD_ROOT"
# shellcheck source=scripts/lib/frames.sh
. "${REPO_ROOT}/scripts/lib/frames.sh"
DEP_MPV_EXTRA_KEY="${DEP_MPV_EXTRA_KEY} frames: $(frames_sources_key)"

DEP_PLATFORM="windows"
DEP_FONT_BACKEND="directwrite"
DEP_MESON_CROSS="${ARCH_BUILD_DIR}/meson-cross.ini"
DEP_HOST="$TRIPLE"
# CodeView, so that the linker can write a PDB.
DEP_CFLAGS="-O3 -flto=thin -gcodeview -ffunction-sections -fdata-sections"
DEP_LDFLAGS="-O3 -flto=thin -static"
DEP_CMAKE_ARGS=(-DCMAKE_SYSTEM_NAME=Windows "-DCMAKE_SYSTEM_PROCESSOR=${CMAKE_CPU}"
  "-DCMAKE_RC_COMPILER=${WINDRES}" "-DCMAKE_AR=${AR}" "-DCMAKE_RANLIB=${RANLIB}")
DEP_FFMPEG_ARGS=(--enable-cross-compile --target-os=mingw32 "--arch=${TARGET_CPU}"
  "--cross-prefix=${TOOLS}/${TRIPLE}-" "--cc=${CC}" "--cxx=${CXX}" "--ar=${AR}"
  "--ranlib=${RANLIB}" "--nm=${NM}" "--strip=${STRIP}" "--windres=${WINDRES}"
  --pkg-config=pkg-config --pkg-config-flags=--static --enable-lto=thin)
DEP_MPV_SECTIONS=(common windows)
DEP_PLACEBO_VULKAN="disabled"
DEP_PLACEBO_D3D11="enabled"
DEP_PLACEBO_SPIRV="shaderc"
DEP_SPIRV_CROSS_HLSL="ON"
DEP_LIBASS_ASM="enabled"

_dep_require_toolchain
_dep_export_env
# Meson looks for a static library only in the directories the compiler prints,
# and clang leaves out the one with mingw-w64's import libraries.
MESON_CC="${ARCH_BUILD_DIR}/meson-cc"
cat > "$MESON_CC" <<WRAPPER
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    --print-search-dirs|-print-search-dirs)
      "${CC}" "\$@" | sed "s|^libraries: =.*|&:${LLVM_MINGW_ROOT}/${TRIPLE}/lib|"
      exit ;;
  esac
done
exec "${CC}" "\$@"
WRAPPER
chmod 755 "$MESON_CC"
CC="$MESON_CC" write_meson_cross_file "$DEP_MESON_CROSS" windows "$CPU_FAMILY" "$TARGET_CPU" \
  "'-flto=thin', '-static', '-L${DEP_PREFIX}/lib'" \
  -O3 -flto=thin -gcodeview -ffunction-sections -fdata-sections "-I${DEP_PREFIX}/include" \
  "-ffile-prefix-map=${SRC_DIR}=." "-ffile-prefix-map=${DEP_BUILD_ROOT}=." \
  "-ffile-prefix-map=${DEP_PREFIX}=."
install_nv_codec_headers

# Only the velox_frames functions need naming: mpv marks its own for export.
FRAMES_DEF="${ARCH_BUILD_DIR}/velox-frames.def"
{
  printf 'EXPORTS\n'
  for name in $FRAMES_FUNCTIONS; do printf '%s\n' "$name"; done
} > "$FRAMES_DEF"

DEP_MPV_LINK_ARGS=(
  "-L${DEP_PREFIX}/lib"
  "-flto=thin"
  "-static"
  "-Wl,--gc-sections"
  "-Wl,--pdb=${ARCH_BUILD_DIR}/libmpv-2.pdb"
  "-Wl,-Xlink=-pdbaltpath:libmpv-2.pdb"
  "$FRAMES_DEF"
  "-Wl,--whole-archive,${DEP_PREFIX}/lib/libveloxframes.a,--no-whole-archive"
  "-Wl,--start-group"
  -lplacebo
  -lass
  -lfreetype
  -lharfbuzz
  -lfribidi
  -lunibreak
  -lavfilter
  -lavformat
  -lavcodec
  -lswscale
  -lswresample
  -lavutil
  -ldav1d
  -lshaderc_combined
  -lspirv-cross-c
  -lspirv-cross-hlsl
  -lspirv-cross-msl
  -lspirv-cross-glsl
  -lspirv-cross-core
  -liconv
  -lz
  -lc++
  "-Wl,--end-group"
  -lbcrypt
  -lole32
  -luuid
  -lversion
  -lws2_32
)

log_info "${ARCH}: building dependencies"
_dep_run_parallel build_zlib_windows build_win_iconv build_dav1d build_freetype \
  build_fribidi build_harfbuzz build_libunibreak build_xxhash
_dep_run_parallel build_shaderc build_spirv_cross
write_spirv_cross_pc
_dep_run_parallel build_libplacebo build_ffmpeg
_dep_run_parallel build_libass build_frames
build_mpv

READOBJ="${TOOLS}/llvm-readobj"

check_exports() {
  local out sym count=0 bad=""
  out="$("$READOBJ" --coff-exports "$1" | sed -n 's/^ *Name: //p')"
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    case "$sym" in
      mpv_*) count=$((count + 1)) ;;
      velox_frames_*)
        case " ${FRAMES_FUNCTIONS} " in
          *" ${sym} "*) count=$((count + 1)) ;;
          *) bad="${bad}${sym}"$'\n' ;;
        esac
        ;;
      *) bad="${bad}${sym}"$'\n' ;;
    esac
  done <<< "$out"
  if [ "$count" -eq 0 ]; then
    log_error "no exported symbols found in $1"
    return 1
  fi
  for sym in $FRAMES_FUNCTIONS mpv_create mpv_render_context_create mpv_stream_cb_add_ro; do
    if ! grep -qx "$sym" <<< "$out"; then
      log_error "${sym} is not exported from $1"
      return 1
    fi
  done
  if [ -n "$bad" ]; then
    log_error "unexpected exported symbols in $1:"
    printf '%s' "$bad" | head -n 40 >&2
    return 1
  fi
  log_info "check exports: OK (${count} symbols, all mpv_* or velox_frames_*)"
}

# Only DLLs that are part of Windows; see config/windows-allowed-dlls.txt.
check_dynamic_dependencies() {
  local allowed="${CONFIG_DIR}/windows-allowed-dlls.txt"
  local deps dep bad="" list=""
  deps="$("$READOBJ" --coff-imports "$1" | sed -n 's/^  Name: //p' | tr '[:upper:]' '[:lower:]' | sort -u)"
  if [ -z "$deps" ]; then
    log_error "no imported DLLs read from $1"
    return 1
  fi
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    list="${list} ${dep}"
    grep -Fqx -- "$dep" "$allowed" || bad="${bad}${dep}"$'\n'
  done <<< "$deps"
  log_info "libmpv imports:${list}"
  if [ -n "$bad" ]; then
    log_error "imported DLLs not in ${allowed}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check dynamic dependencies: OK"
}

check_build_paths() {
  check_no_build_paths "$1" "$LLVM_MINGW_ROOT"
}

check_ffmpeg_components() {
  ffmpeg_verify_components "${DEP_BUILD_ROOT}/ffmpeg" windows || return 1
  log_info "check FFmpeg components: OK"
}

_require_defines() {
  local file="$1" name failed=0
  shift
  for name in "$@"; do
    if ! grep -Eq "^#define ${name} 1\$" "$file"; then
      log_error "${file} does not define ${name} 1"
      failed=1
    fi
  done
  return "$failed"
}

# Hardware decoding and audio output cannot be exercised on a build machine, and
# a build without assembly still works, only slowly.
check_features() {
  local simd_ffmpeg simd_dav1d
  if [ "$ARCH" = "x86_64" ]; then
    simd_ffmpeg="HAVE_X86ASM HAVE_AVX2_EXTERNAL"
    simd_dav1d="HAVE_ASM ARCH_X86_64"
  else
    simd_ffmpeg="HAVE_NEON HAVE_DOTPROD HAVE_I8MM"
    simd_dav1d="HAVE_ASM ARCH_AARCH64 HAVE_DOTPROD HAVE_I8MM"
  fi
  # shellcheck disable=SC2086
  _require_defines "${DEP_BUILD_ROOT}/ffmpeg/config.h" $simd_ffmpeg HAVE_W32THREADS CONFIG_D3D11VA || return 1
  # shellcheck disable=SC2086
  _require_defines "${DEP_BUILD_ROOT}/dav1d/config.h" $simd_dav1d || return 1
  _require_defines "${DEP_PREFIX}/include/libplacebo/config.h" PL_HAVE_D3D11 PL_HAVE_SHADERC || return 1
  _require_defines "${DEP_BUILD_ROOT}/mpv/config.h" HAVE_D3D11 HAVE_D3D_HWACCEL HAVE_WASAPI \
    HAVE_SHADERC HAVE_SPIRV_CROSS HAVE_WIN32_THREADS HAVE_ICONV HAVE_CUDA_HWACCEL || return 1
  log_info "check features and assembly: OK"
}

check_license() {
  "${REPO_ROOT}/scripts/check-license.sh" \
    --ffmpeg-build "${DEP_BUILD_ROOT}/ffmpeg" \
    --mpv-build "${DEP_BUILD_ROOT}/mpv" \
    --lib "$1"
}

BUILT_LIB="${DEP_PREFIX}/bin/libmpv-2.dll"
[ -f "$BUILT_LIB" ] || die "libmpv-2.dll not found after build_mpv"
[ -f "${ARCH_BUILD_DIR}/libmpv-2.pdb" ] || die "libmpv-2.pdb was not written"

rm -rf "$DIST_DIR"
mkdir -p "${DIST_DIR}/bin" "${DIST_DIR}/lib/pkgconfig" "${DIST_DIR}/include/mpv" \
  "${DIST_DIR}/licenses" "${DIST_DIR}/symbols/bin"
LIB_OUT="${DIST_DIR}/bin/libmpv-2.dll"
cp "$BUILT_LIB" "$LIB_OUT"
"$STRIP" --strip-unneeded "$LIB_OUT"
# The debugger finds the PDB through this record.
"$READOBJ" --coff-debug-directory "$LIB_OUT" | grep -q 'PDBFileName: libmpv-2.pdb' \
  || die "the stripped DLL does not name libmpv-2.pdb"
cp "${ARCH_BUILD_DIR}/libmpv-2.pdb" "${DIST_DIR}/symbols/bin/"

log_info "${ARCH}: verifying ${LIB_OUT}"
failures=0
for check in check_exports check_dynamic_dependencies check_build_paths check_ffmpeg_components check_features check_license; do
  if ! "$check" "$LIB_OUT"; then
    failures=$((failures + 1))
  fi
done
[ "$failures" -eq 0 ] || die "${ARCH}: artifact verification failed with ${failures} failure(s)"

{
  printf 'LIBRARY libmpv-2.dll\nEXPORTS\n'
  "$READOBJ" --coff-exports "$LIB_OUT" | sed -n 's/^ *Name: \(.*[^ ]\)$/\1/p' | grep -E '^(mpv|velox_frames)_' | sort
} > "${DIST_DIR}/lib/mpv.def"
# An import library that MSVC's linker takes, and the one for MinGW.
"${TOOLS}/llvm-dlltool" -m "$MACHINE" -d "${DIST_DIR}/lib/mpv.def" -D libmpv-2.dll -l "${DIST_DIR}/lib/mpv.lib"
cp "${DEP_PREFIX}/lib/libmpv.dll.a" "${DIST_DIR}/lib/"

cp "${SRC_DIR}/mpv/include/mpv/"*.h "${DIST_DIR}/include/mpv/"
cp "${FRAMES_DIR}/velox_frames.h" "${DIST_DIR}/include/"

API_VERSION="$(sed -n 's/^Version: //p' "${DEP_PREFIX}/lib/pkgconfig/mpv.pc")"
[ -n "$API_VERSION" ] || die "cannot read the client API version from mpv.pc"
{
  # shellcheck disable=SC2016
  printf '%s\n' 'prefix=${pcfiledir}/../..' 'libdir=${prefix}/lib' 'includedir=${prefix}/include' ''
  printf '%s\n' 'Name: mpv' 'Description: mpv media player client library (LGPL build)'
  printf 'Version: %s\n' "$API_VERSION"
  # shellcheck disable=SC2016
  printf '%s\n' 'Libs: -L${libdir} -lmpv' 'Cflags: -I${includedir}'
} > "${DIST_DIR}/lib/pkgconfig/mpv.pc"

cp "${REPO_ROOT}/LICENSE" "${REPO_ROOT}/THIRD_PARTY.md" "${DIST_DIR}/licenses/"
for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang zlib spirv-cross shaderc spirv-tools spirv-headers; do
  copy_license_files "$name" "${DIST_DIR}/licenses/${name}"
done
# The NVIDIA headers and win-iconv carry their terms at the top of their files.
mkdir -p "${DIST_DIR}/licenses/nv-codec-headers" "${DIST_DIR}/licenses/win-iconv"
cp "${SRC_DIR}/nv-codec-headers/include/ffnvcodec/dynlink_loader.h" "${DIST_DIR}/licenses/nv-codec-headers/"
cp "${SRC_DIR}/win-iconv/win_iconv.c" "${DIST_DIR}/licenses/win-iconv/"
# The C++ runtime, compiler runtime and mingw-w64 runtime are linked statically.
mkdir -p "${DIST_DIR}/licenses/llvm-mingw"
cp "${LLVM_MINGW_ROOT}/LICENSE.txt" "${DIST_DIR}/licenses/llvm-mingw/"
find "$LLVM_MINGW_ROOT" -type f \( -iname 'COPYING*' -o -iname 'LICENSE*' -o -iname 'DISCLAIMER*' \) >&2

log_info "${ARCH}: staged in ${DIST_DIR}"
log_info "${ARCH}: libmpv-2.dll $(wc -c < "$LIB_OUT") bytes, PDB $(wc -c < "${DIST_DIR}/symbols/bin/libmpv-2.pdb") bytes"
log_info "${ARCH}: total build time $((SECONDS - BUILD_START))s"
