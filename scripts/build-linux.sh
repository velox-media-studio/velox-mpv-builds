#!/usr/bin/env bash
# Build and verify the LGPL libmpv shared library for Linux, natively on the
# machine's own architecture. The oldest supported system is Ubuntu 24.04.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
# shellcheck source=scripts/lib/ffmpeg.sh
. "${_script_dir}/lib/ffmpeg.sh"
# shellcheck source=scripts/lib/deps.sh
. "${_script_dir}/lib/deps.sh"
# shellcheck source=scripts/lib/deps-linux.sh
. "${_script_dir}/lib/deps-linux.sh"
# shellcheck source=scripts/lib/artifacts.sh
. "${_script_dir}/lib/artifacts.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/build-linux.sh <x86_64|aarch64>

The architecture must be the machine's own; there is no cross-compilation.

Environment:
  VELOX_BUILD_DIR    working directory (default: <repo>/build)
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  x86_64|aarch64) ARCH="$1" ;;
  *) usage >&2; die "expected x86_64 or aarch64" ;;
esac
[ "$#" -eq 1 ] || die "unexpected arguments after the architecture"
[ "$(uname -s)" = "Linux" ] || die "Linux builds require a Linux host"
[ "$(uname -m)" = "$ARCH" ] || die "this machine is $(uname -m), not ${ARCH}"

BUILD_START=$SECONDS

require_cmd awk cmake df find gcc g++ grep head make meson nasm nm objcopy patch pkg-config python3 readelf sed sort strings strip wayland-scanner
require_free_space "$BUILD_DIR"

CC=gcc
CXX=g++
AR='ar'
RANLIB=ranlib
NM='nm'
STRIP='strip'
export CC CXX AR RANLIB NM STRIP

for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang vulkan-headers zlib nv-codec-headers wayland-protocols; do
  [ -d "${SRC_DIR}/${name}" ] || die "source tree missing: ${SRC_DIR}/${name} (run scripts/fetch-sources.sh --platform linux first)"
done

apply_mpv_patches mpv-ass-full-picture-when-cropped.patch mpv-wayland-1.22.patch
apply_source_patches ffmpeg "${CONFIG_DIR}/patches/linux-ffmpeg-vulkan-headers.patch"

ARCH_BUILD_DIR="${BUILD_DIR}/linux/${ARCH}"
DEP_PREFIX="${ARCH_BUILD_DIR}/prefix"
DEP_BUILD_ROOT="${ARCH_BUILD_DIR}/deps"
DEP_PC_DIR="${ARCH_BUILD_DIR}/pc"
DIST_DIR="${REPO_ROOT}/dist/linux/${ARCH}"
mkdir -p "$DEP_PREFIX/lib" "$DEP_BUILD_ROOT" "$DEP_PC_DIR"
# shellcheck source=scripts/lib/frames.sh
. "${REPO_ROOT}/scripts/lib/frames.sh"
DEP_MPV_EXTRA_KEY="${DEP_MPV_EXTRA_KEY} frames: $(frames_sources_key)"

DEP_PLATFORM="linux"
DEP_FONT_BACKEND="fontconfig"
DEP_MESON_CROSS=""
DEP_HOST=""
# libdrm's headers sit in their own directory, which not every user of them asks for.
DEP_CFLAGS="-O3 -g -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections -isystem /usr/include/libdrm"
DEP_LDFLAGS="-O3 -fPIC"
DEP_CMAKE_ARGS=()
DEP_FFMPEG_ARGS=("--cc=${CC}" "--cxx=${CXX}")
DEP_MPV_SECTIONS=(common linux)
DEP_PLACEBO_OPENGL="disabled"
DEP_LIBASS_ASM="enabled"

# The C++ runtime goes inside libmpv: a directory searched first holds only the
# static archive, so every -lstdc++ finds that one.
LIBSTDCXX="$("$CXX" -print-file-name=libstdc++.a)"
[ -f "$LIBSTDCXX" ] || die "libstdc++.a not found (got ${LIBSTDCXX})"
cp "$LIBSTDCXX" "${DEP_PREFIX}/lib/libstdc++.a"

link_system_pc wayland-client wayland-cursor wayland-scanner xkbcommon \
  libva libva-drm libva-wayland libdrm libpipewire-0.3 libpulse alsa fontconfig
VULKAN_LOADER="/usr/lib/$("$CC" -dumpmachine)/libvulkan.so.1"

_dep_require_toolchain
_dep_export_env
install_vulkan_headers
install_nv_codec_headers
install_wayland_protocols

DEP_MPV_LINK_ARGS=(
  "-L${DEP_PREFIX}/lib"
  "-static-libgcc"
  "-Wl,--no-undefined"
  "-Wl,--gc-sections"
  "-Wl,-Bsymbolic"
  "-Wl,--build-id=sha1"
  "-Wl,--version-script=${CONFIG_DIR}/libmpv-linux.map"
  "-Wl,--whole-archive,${DEP_PREFIX}/lib/libveloxframes.a,--no-whole-archive"
  "-Wl,--start-group"
  -lplacebo
  -lglslang-default-resource-limits
  -lSPIRV
  -lglslang
  -lMachineIndependent
  -lOSDependent
  -lGenericCodeGen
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
  -lz
  -lstdc++
  "-Wl,--end-group"
  -lfontconfig
  -lva-drm
  -lva
  -ldrm
  "$VULKAN_LOADER"
  -lm
  -lpthread
  -ldl
)

log_info "${ARCH}: building dependencies"
_dep_run_parallel build_zlib build_dav1d build_freetype build_fribidi \
  build_harfbuzz build_libunibreak build_xxhash build_glslang
_dep_run_parallel build_libplacebo build_ffmpeg
_dep_run_parallel build_libass build_frames
build_mpv

check_exports() {
  local lib="$1"
  local out line sym count=0 bad=""
  out="$("$NM" -D --defined-only "$lib")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    sym="${line##* }"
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
    log_error "no exported symbols found in ${lib}"
    return 1
  fi
  local name
  for name in $FRAMES_FUNCTIONS; do
    if ! grep -q " T ${name}\$" <<< "$out"; then
      log_error "${name} is not exported from ${lib}"
      return 1
    fi
  done
  if [ -n "$bad" ]; then
    log_error "unexpected exported symbols in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check exports: OK (${count} symbols, all mpv_* or velox_frames_*)"
}

check_soname() {
  local soname
  soname="$(readelf -d "$1" | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p')"
  if [ "$soname" != "libmpv.so.2" ]; then
    log_error "SONAME is '${soname:-missing}', expected libmpv.so.2"
    return 1
  fi
  log_info "check SONAME: OK (libmpv.so.2)"
}

check_dynamic_dependencies() {
  local lib="$1"
  local allowed="${CONFIG_DIR}/linux-allowed-libs.txt"
  local deps dep bad="" list=""
  deps="$(readelf -d "$lib" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p')"
  if [ -z "$deps" ]; then
    log_error "no dynamic dependencies read from ${lib}"
    return 1
  fi
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    list="${list} ${dep}"
    grep -Fqx -- "$dep" "$allowed" || bad="${bad}${dep}"$'\n'
  done <<< "$deps"
  log_info "libmpv needs:${list}"
  if [ -n "$bad" ]; then
    log_error "dynamic dependencies not in ${allowed}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check dynamic dependencies: OK"
}

check_glibc() {
  local lib="$1"
  local versions highest
  versions="$(readelf --version-info -W "$lib")"
  if grep -Eq 'GLIBCXX_|CXXABI_' <<< "$versions"; then
    log_error "${lib} needs the system's libstdc++"
    return 1
  fi
  highest="$(grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' <<< "$versions" | sed 's/GLIBC_//' | sort -uV | tail -n 1)"
  if [ -z "$highest" ]; then
    log_error "no GLIBC versions read from ${lib}"
    return 1
  fi
  if [ "$(printf '%s\n%s\n' "$highest" "$LINUX_MAX_GLIBC" | sort -V | tail -n 1)" != "$LINUX_MAX_GLIBC" ]; then
    log_error "${lib} needs GLIBC ${highest}, newer than ${LINUX_MAX_GLIBC}"
    return 1
  fi
  log_info "check glibc: OK (highest symbol version GLIBC_${highest}, limit ${LINUX_MAX_GLIBC})"
}

check_textrel() {
  local out
  out="$(readelf -d "$1")"
  if grep -q 'TEXTREL' <<< "$out"; then
    log_error "TEXTREL found in $1"
    return 1
  fi
  log_info "check TEXTREL: OK (none)"
}

check_build_paths() {
  check_no_build_paths "$1"
}

check_ffmpeg_components() {
  ffmpeg_verify_components "${DEP_BUILD_ROOT}/ffmpeg" linux || return 1
  log_info "check FFmpeg components: OK"
}

# Hardware decoding and audio outputs cannot be exercised on a build machine, so
# check that mpv was configured with them.
check_mpv_features() {
  local config="${DEP_BUILD_ROOT}/mpv/config.h"
  local name failed=0
  for name in WAYLAND VULKAN VAAPI VAAPI_WAYLAND CUDA_HWACCEL CUDA_INTEROP PIPEWIRE PULSE ALSA ICONV; do
    if ! grep -Eq "^#define HAVE_${name} 1\$" "$config"; then
      log_error "mpv was built without HAVE_${name}"
      failed=1
    fi
  done
  [ "$failed" -eq 0 ] || return 1
  log_info "check mpv features: OK"
}

check_license() {
  "${REPO_ROOT}/scripts/check-license.sh" \
    --ffmpeg-build "${DEP_BUILD_ROOT}/ffmpeg" \
    --mpv-build "${DEP_BUILD_ROOT}/mpv" \
    --lib "$1"
}

BUILT_LIB="$(find "${DEP_PREFIX}/lib" -maxdepth 1 -type f -name 'libmpv.so.*' | head -n 1)"
[ -n "$BUILT_LIB" ] || die "built libmpv.so not found after build_mpv"

log_info "${ARCH}: verifying ${BUILT_LIB}"
failures=0
for check in check_exports check_soname check_dynamic_dependencies check_glibc check_textrel check_build_paths check_ffmpeg_components check_mpv_features check_license; do
  if ! "$check" "$BUILT_LIB"; then
    failures=$((failures + 1))
  fi
done
[ "$failures" -eq 0 ] || die "${ARCH}: artifact verification failed with ${failures} failure(s)"

rm -rf "$DIST_DIR"
mkdir -p "${DIST_DIR}/lib/pkgconfig" "${DIST_DIR}/include/mpv" "${DIST_DIR}/licenses" "${DIST_DIR}/symbols/lib"

LIB_OUT="${DIST_DIR}/lib/libmpv.so.2"
DEBUG_OUT="${DIST_DIR}/symbols/lib/libmpv.so.2.debug"
objcopy --only-keep-debug "$BUILT_LIB" "$DEBUG_OUT"
cp "$BUILT_LIB" "$LIB_OUT"
"$STRIP" --strip-unneeded "$LIB_OUT"
objcopy "--add-gnu-debuglink=${DEBUG_OUT}" "$LIB_OUT"
chmod 755 "$LIB_OUT"
ln -s libmpv.so.2 "${DIST_DIR}/lib/libmpv.so"

cp "${SRC_DIR}/mpv/include/mpv/"*.h "${DIST_DIR}/include/mpv/"
cp "${FRAMES_DIR}/velox_frames.h" "${DIST_DIR}/include/"

API_VERSION="$(sed -n 's/^Version: //p' "${DEP_PREFIX}/lib/pkgconfig/mpv.pc")"
[ -n "$API_VERSION" ] || die "cannot read the client API version from mpv.pc"
# pkg-config works the paths out from where this file is.
{
  # shellcheck disable=SC2016
  printf '%s\n' 'prefix=${pcfiledir}/../..' 'libdir=${prefix}/lib' 'includedir=${prefix}/include' ''
  printf '%s\n' 'Name: mpv' 'Description: mpv media player client library (LGPL build)'
  printf 'Version: %s\n' "$API_VERSION"
  # shellcheck disable=SC2016
  printf '%s\n' 'Libs: -L${libdir} -lmpv' 'Cflags: -I${includedir}'
} > "${DIST_DIR}/lib/pkgconfig/mpv.pc"

cp "${REPO_ROOT}/LICENSE" "${REPO_ROOT}/THIRD_PARTY.md" "${DIST_DIR}/licenses/"
for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang vulkan-headers zlib wayland-protocols; do
  copy_license_files "$name" "${DIST_DIR}/licenses/${name}"
done
# The NVIDIA headers carry their license at the top of each file.
mkdir -p "${DIST_DIR}/licenses/nv-codec-headers"
cp "${SRC_DIR}/nv-codec-headers/include/ffnvcodec/dynlink_loader.h" "${DIST_DIR}/licenses/nv-codec-headers/"
# libstdc++ and libgcc, linked statically: GPL with the GCC Runtime Library Exception.
mkdir -p "${DIST_DIR}/licenses/gcc-runtime"
cp "/usr/share/doc/gcc-$("$CC" -dumpversion | cut -d. -f1)-base/copyright" "${DIST_DIR}/licenses/gcc-runtime/"

log_info "${ARCH}: staged in ${DIST_DIR}"
log_info "${ARCH}: libmpv.so.2 $(wc -c < "$LIB_OUT") bytes, debug symbols $(wc -c < "$DEBUG_OUT") bytes"
log_info "${ARCH}: total build time $((SECONDS - BUILD_START))s"
