#!/usr/bin/env bash
# Build and verify one Android ABI of the LGPL libmpv shared library.
# Compatible with bash 3.2 (the build itself runs on Linux with the NDK).

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
# shellcheck source=scripts/lib/ffmpeg.sh
. "${_script_dir}/lib/ffmpeg.sh"
# shellcheck source=scripts/lib/deps.sh
. "${_script_dir}/lib/deps.sh"
# shellcheck source=scripts/lib/deps-fontconfig.sh
. "${_script_dir}/lib/deps-fontconfig.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/build-android.sh --abi ABI

ABI:
  arm64-v8a
  armeabi-v7a
  x86_64

Environment:
  ANDROID_NDK_HOME   NDK install root (or ANDROID_HOME/ndk/<version>)
  VELOX_BUILD_DIR    working directory (default: <repo>/build)
EOF
}

ABI=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --abi)
      [ "$#" -ge 2 ] || die "--abi requires a value"
      ABI="$2"
      shift 2
      ;;
    --abi=*)
      ABI="${1#--abi=}"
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

case "$ABI" in
  arm64-v8a|armeabi-v7a|x86_64) ;;
  '')
    usage >&2
    die "--abi is required"
    ;;
  *)
    die "unsupported ABI: ${ABI} (expected arm64-v8a, armeabi-v7a or x86_64)"
    ;;
esac

BUILD_START=$SECONDS

if [ "$(uname -s)" != "Linux" ]; then
  die "Android builds require a Linux host with the Linux NDK toolchain"
fi

require_cmd awk cmake df find grep head make meson patch patchelf pkg-config python3 sed strings tee wc
require_free_space "$BUILD_DIR"

NDK_ROOT="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [ -z "$NDK_ROOT" ]; then
  _sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  if [ -n "$_sdk_root" ]; then
    NDK_ROOT="${_sdk_root}/ndk/${ANDROID_NDK_VERSION}"
  fi
  unset _sdk_root
fi
[ -n "$NDK_ROOT" ] || die "ANDROID_NDK_HOME is not set and no Android SDK root was found"
[ -d "$NDK_ROOT" ] || die "Android NDK not found: ${NDK_ROOT}"

NDK_PROPS="${NDK_ROOT}/source.properties"
[ -f "$NDK_PROPS" ] || die "NDK source.properties not found: ${NDK_PROPS}"
NDK_REVISION="$(sed -n 's/^Pkg\.Revision[[:space:]]*=[[:space:]]*//p' "$NDK_PROPS" | tr -d '\r' | head -n 1)"
if [ "$NDK_REVISION" != "$ANDROID_NDK_VERSION" ]; then
  die "NDK revision mismatch at ${NDK_ROOT}: expected ${ANDROID_NDK_VERSION}, got ${NDK_REVISION:-unknown}"
fi
log_info "NDK ${NDK_REVISION} at ${NDK_ROOT}"

TOOLCHAIN="${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64"
[ -d "$TOOLCHAIN" ] || die "NDK LLVM toolchain not found: ${TOOLCHAIN}"
SYSROOT="${TOOLCHAIN}/sysroot"
[ -d "$SYSROOT" ] || die "NDK sysroot not found: ${SYSROOT}"

case "$ABI" in
  arm64-v8a)
    CLANG_TRIPLE="aarch64-linux-android"
    SYSROOT_TRIPLE="aarch64-linux-android"
    FFMPEG_ARCH="aarch64"
    MESON_CPU_FAMILY="aarch64"
    MESON_CPU="aarch64"
    MAX_PAGE_SIZE="16384"
    ;;
  armeabi-v7a)
    CLANG_TRIPLE="armv7a-linux-androideabi"
    SYSROOT_TRIPLE="arm-linux-androideabi"
    FFMPEG_ARCH="arm"
    MESON_CPU_FAMILY="arm"
    MESON_CPU="armv7-a"
    MAX_PAGE_SIZE=""
    ;;
  x86_64)
    CLANG_TRIPLE="x86_64-linux-android"
    SYSROOT_TRIPLE="x86_64-linux-android"
    FFMPEG_ARCH="x86_64"
    MESON_CPU_FAMILY="x86_64"
    MESON_CPU="x86_64"
    MAX_PAGE_SIZE="16384"
    ;;
esac

CC="${TOOLCHAIN}/bin/${CLANG_TRIPLE}${ANDROID_MIN_API}-clang"
CXX="${TOOLCHAIN}/bin/${CLANG_TRIPLE}${ANDROID_MIN_API}-clang++"
AR="${TOOLCHAIN}/bin/llvm-ar"
RANLIB="${TOOLCHAIN}/bin/llvm-ranlib"
NM="${TOOLCHAIN}/bin/llvm-nm"
STRIP="${TOOLCHAIN}/bin/llvm-strip"
READELF="${TOOLCHAIN}/bin/llvm-readelf"
for tool in "$CC" "$CXX" "$AR" "$RANLIB" "$NM" "$STRIP" "$READELF"; do
  [ -x "$tool" ] || die "NDK tool not found: ${tool}"
done
export CC CXX AR RANLIB NM STRIP
export PATH="${TOOLCHAIN}/bin:${PATH}"

for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang vulkan-headers fontconfig expat; do
  [ -d "${SRC_DIR}/${name}" ] || die "source tree missing: ${SRC_DIR}/${name} (run scripts/fetch-sources.sh --platform android first)"
done

apply_mpv_patches mpv-moltenvk-context.patch mpv-vulkan-dynamic-1.1.patch mpv-android-vulkan-zerocopy.patch mpv-ass-full-picture-when-cropped.patch

ABI_BUILD_DIR="${BUILD_DIR}/android/${ABI}"
DEP_PREFIX="${ABI_BUILD_DIR}/prefix"
DEP_BUILD_ROOT="${ABI_BUILD_DIR}/deps"
DEP_PC_DIR="${ABI_BUILD_DIR}/pc"
ABI_DIST_DIR="${REPO_ROOT}/dist/android/${ABI}"
mkdir -p "$DEP_PREFIX" "$DEP_BUILD_ROOT" "$DEP_PC_DIR"
# shellcheck source=scripts/lib/frames.sh
. "${REPO_ROOT}/scripts/lib/frames.sh"
DEP_MPV_EXTRA_KEY="${DEP_MPV_EXTRA_KEY} frames: $(frames_sources_key)"

_android_map_flags() {
  local pair path token
  for pair in \
    "${NDK_ROOT}=ndk" \
    "${ANDROID_HOME:-}=android-sdk" \
    "${ANDROID_SDK_ROOT:-}=android-sdk" \
    "${SRC_DIR}=src" \
    "${DEP_BUILD_ROOT}=obj" \
    "${DEP_PREFIX}=/usr/local" \
    "${BUILD_DIR}=build" \
    "${REPO_ROOT}=repo" \
    "${HOME}=home" \
    "${TMP_DIR}=tmp"; do
    path="${pair%%=*}"
    token="${pair#*=}"
    if [ -n "$path" ]; then
      printf '%s\n' "-ffile-prefix-map=${path}=${token}"
    fi
  done
}

_map_cflags=""
while IFS= read -r _map_flag; do
  [ -n "$_map_flag" ] || continue
  _map_cflags="${_map_cflags} ${_map_flag}"
done < <(_android_map_flags)
unset _map_flag

DEP_PLATFORM="android"
DEP_FONT_BACKEND="fontconfig"
DEP_MESON_CROSS="${ABI_BUILD_DIR}/meson-cross.ini"
DEP_HOST="$CLANG_TRIPLE"
DEP_CFLAGS="-O3 -flto=thin -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections -DXML_STATIC${_map_cflags}"
DEP_LDFLAGS="-O3 -flto=thin -fPIC"
DEP_CMAKE_ARGS=(
  "-DCMAKE_TOOLCHAIN_FILE=${NDK_ROOT}/build/cmake/android.toolchain.cmake"
  "-DANDROID_ABI=${ABI}"
  "-DANDROID_PLATFORM=android-${ANDROID_MIN_API}"
  "-DANDROID_STL=c++_static"
  "-DCMAKE_C_FLAGS=${DEP_CFLAGS}"
  "-DCMAKE_CXX_FLAGS=${DEP_CFLAGS}"
)
DEP_FFMPEG_ARGS=(
  --enable-cross-compile
  --target-os=android
  "--arch=${FFMPEG_ARCH}"
  "--cc=${CLANG_TRIPLE}${ANDROID_MIN_API}-clang"
  "--cxx=${CLANG_TRIPLE}${ANDROID_MIN_API}-clang++"
  "--ar=llvm-ar"
  "--ranlib=llvm-ranlib"
  "--nm=llvm-nm"
  "--strip=llvm-strip"
)
DEP_MPV_SECTIONS=(common android)
DEP_PLACEBO_OPENGL="enabled"
if [ "$ABI" = "armeabi-v7a" ]; then
  DEP_LIBASS_ASM="disabled"
else
  DEP_LIBASS_ASM="enabled"
fi

_write_meson_arg_list() {
  local sep=""
  local arg
  for arg in "$@"; do
    printf '%s' "$sep"
    printf "'%s'" "$(printf '%s' "$arg" | sed "s/'/\\\\'/g")"
    sep=", "
  done
}

_generate_meson_cross_file() {
  local -a args
  args=(-O3 -flto=thin -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections -DXML_STATIC "-I${DEP_PREFIX}/include")
  local flag
  while IFS= read -r flag; do
    [ -n "$flag" ] || continue
    args+=("$flag")
  done < <(_android_map_flags)
  local arg_list
  arg_list="$(_write_meson_arg_list "${args[@]}")"
  cat > "$DEP_MESON_CROSS" <<EOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
ranlib = '${RANLIB}'
nm = '${NM}'
pkgconfig = 'pkg-config'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'android'
cpu_family = '${MESON_CPU_FAMILY}'
cpu = '${MESON_CPU}'
endian = 'little'

[built-in options]
prefer_static = true
c_args = [${arg_list}]
cpp_args = [${arg_list}]
c_link_args = ['-flto=thin']
cpp_link_args = ['-flto=thin']
EOF
  log_info "generated meson cross file: ${DEP_MESON_CROSS}"
}

_ndk_stub_dir() {
  local name="$1"
  local dir
  for dir in "${SYSROOT}/usr/lib/${SYSROOT_TRIPLE}/${ANDROID_MIN_API}" "${SYSROOT}/usr/lib/${SYSROOT_TRIPLE}"; do
    if [ -f "${dir}/${name}" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
  done
  return 1
}

_generate_pc_files() {
  local vk_header="${SRC_DIR}/vulkan-headers/include/vulkan/vulkan_core.h"
  [ -f "$vk_header" ] || die "Vulkan headers not found: ${vk_header}"
  local vk_patch vk_majmin vk_version
  vk_patch="$(sed -n 's/^#define VK_HEADER_VERSION \([0-9][0-9]*\).*/\1/p' "$vk_header" | head -n 1)"
  vk_majmin="$(sed -nE 's/^#define VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION\(0, ([0-9]+), ([0-9]+), VK_HEADER_VERSION\).*/\1.\2/p' "$vk_header" | head -n 1)"
  if [ -z "$vk_patch" ] || [ -z "$vk_majmin" ]; then
    die "cannot parse Vulkan header version from ${vk_header}"
  fi
  vk_version="${vk_majmin}.${vk_patch}"

  local vk_libdir
  vk_libdir="$(_ndk_stub_dir libvulkan.so)" || die "NDK libvulkan.so stub not found for ${ABI} API ${ANDROID_MIN_API}"
  local vk_lib="${vk_libdir}/libvulkan.so"
  log_info "vulkan.pc: headers ${vk_version} (${vk_header}), library ${vk_lib}"

  cat > "${DEP_PC_DIR}/vulkan.pc" <<PC
includedir=${SRC_DIR}/vulkan-headers/include
libdir=${vk_libdir}

Name: Vulkan
Description: Vulkan loader and headers
Version: ${vk_version}
Cflags: -I\${includedir}
Libs: -L\${libdir} -lvulkan
PC

  local zlib_header="${SYSROOT}/usr/include/zlib.h"
  [ -f "$zlib_header" ] || die "NDK zlib.h not found: ${zlib_header}"
  local zlib_version zlib_libdir
  zlib_version="$(sed -n 's/^#define ZLIB_VERSION "\([^"]*\)".*/\1/p' "$zlib_header" | head -n 1)"
  [ -n "$zlib_version" ] || die "cannot parse zlib version from ${zlib_header}"
  zlib_libdir="$(_ndk_stub_dir libz.so)" || die "NDK libz.so stub not found for ${ABI} API ${ANDROID_MIN_API}"
  log_info "zlib.pc: version ${zlib_version}, library ${zlib_libdir}/libz.so"

  cat > "${DEP_PC_DIR}/zlib.pc" <<PC
includedir=${SYSROOT}/usr/include
libdir=${zlib_libdir}

Name: zlib
Description: zlib compression library (NDK stub)
Version: ${zlib_version}
Cflags: -I\${includedir}
Libs: -L\${libdir} -lz
PC

  if ! PKG_CONFIG_LIBDIR="$DEP_PC_DIR" pkg-config --modversion vulkan >/dev/null; then
    die "generated vulkan.pc is not usable"
  fi
  if ! PKG_CONFIG_LIBDIR="$DEP_PC_DIR" pkg-config --modversion zlib >/dev/null; then
    die "generated zlib.pc is not usable"
  fi
}

_link_args() {
  local -a args
  args=(
    "-flto=thin"
    "-L${DEP_PREFIX}/lib"
    "-Wl,--no-undefined"
    "-Wl,--gc-sections"
    "-Wl,--icf=safe"
    "-Wl,--version-script=${CONFIG_DIR}/libmpv-android.map"
    "-Wl,--undefined=av_jni_set_java_vm"
    "-Wl,--build-id=sha1"
  )
  if [ -n "$MAX_PAGE_SIZE" ]; then
    args+=("-Wl,-z,max-page-size=${MAX_PAGE_SIZE}")
  fi
  args+=(
    "-Wl,--whole-archive,${DEP_PREFIX}/lib/libveloxframes.a,--no-whole-archive"
    -lplacebo
    -lglslang-default-resource-limits
    -lSPIRV
    -lglslang
    -lMachineIndependent
    -lOSDependent
    -lGenericCodeGen
    -lass
    -lfontconfig
    -lfreetype
    -lharfbuzz
    -lfribidi
    -lunibreak
    -lexpat
    -lavfilter
    -lavformat
    -lavcodec
    -lswscale
    -lswresample
    -lavutil
    -ldav1d
    -lz
    -lvulkan
    -lc++_static
    -lc++abi
    -landroid
    -lEGL
    -lmediandk
    -lm
    -ldl
  )
  local arg
  for arg in "${args[@]}"; do
    printf '%s\n' "$arg"
  done
}

_build_link_args_array() {
  DEP_MPV_LINK_ARGS=()
  local arg
  while IFS= read -r arg; do
    [ -n "$arg" ] || continue
    DEP_MPV_LINK_ARGS+=("$arg")
  done < <(_link_args)
}

_generate_meson_cross_file
_generate_pc_files
_build_link_args_array

log_info "${ABI}: building dependencies"
_dep_run_parallel build_dav1d build_expat build_freetype build_fribidi \
  build_harfbuzz build_libunibreak build_xxhash build_glslang
_dep_run_parallel build_fontconfig build_libplacebo build_ffmpeg
_dep_run_parallel build_libass build_frames
build_mpv

_find_built_libmpv() {
  local candidate
  for candidate in "${DEP_PREFIX}/lib"/libmpv.so*; do
    if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

_build_id() {
  local out
  out="$("$READELF" -n "$1")"
  printf '%s\n' "$out" | sed -n 's/.*Build ID: \([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' | head -n 1
}

check_exports() {
  local lib="$1"
  local out sym count=0 bad="" seen_jni=0
  out="$("$NM" -D --defined-only "$lib")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    sym="$(printf '%s\n' "$line" | awk '{ print $NF }')"
    case "$sym" in
      mpv_*)
        count=$((count + 1))
        ;;
      velox_frames_*)
        case " ${FRAMES_FUNCTIONS} " in
          *" ${sym} "*) count=$((count + 1)) ;;
          *) bad="${bad}${sym}"$'\n' ;;
        esac
        ;;
      av_jni_set_java_vm)
        count=$((count + 1))
        seen_jni=1
        ;;
      *)
        bad="${bad}${sym}"$'\n'
        ;;
    esac
  done <<< "$out"
  if [ "$count" -eq 0 ]; then
    log_error "no exported symbols found in ${lib}"
    return 1
  fi
  local name
  for name in $FRAMES_FUNCTIONS; do
    # No pipe into grep -q: with pipefail its early exit can fail the writer.
    if ! grep -q " T ${name}\$" <<< "$out"; then
      log_error "${name} is not exported from ${lib}"
      return 1
    fi
  done
  if [ "$seen_jni" -ne 1 ]; then
    log_error "av_jni_set_java_vm is not exported from ${lib}"
    return 1
  fi
  if [ -n "$bad" ]; then
    log_error "unexpected exported symbols in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check exports: OK (${count} symbols: mpv_*, velox_frames_* and av_jni_set_java_vm)"
}

check_soname() {
  local lib="$1"
  local out soname
  out="$("$READELF" -d "$lib")"
  soname="$(printf '%s\n' "$out" | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p' | head -n 1)"
  if [ "$soname" != "libmpv.so" ]; then
    log_error "SONAME is '${soname:-missing}', expected libmpv.so"
    return 1
  fi
  log_info "check SONAME: OK (libmpv.so)"
}

check_dynamic_dependencies() {
  local lib="$1"
  local out line dep bad="" list=""
  out="$("$READELF" -d "$lib")"
  while IFS= read -r line; do
    case "$line" in
      *'(NEEDED)'*) ;;
      *) continue ;;
    esac
    dep="$(printf '%s\n' "$line" | sed -n 's/.*\[\(.*\)\].*/\1/p')"
    [ -n "$dep" ] || continue
    list="${list} ${dep}"
    case "$dep" in
      libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libEGL.so|libGLESv1_CM.so|libGLESv2.so|libOpenSLES.so|libaaudio.so|libmediandk.so|libvulkan.so|libz.so|libjnigraphics.so|libcamera2ndk.so|libnativewindow.so|libneuralnetworks.so|libsync.so|libOpenMAXAL.so|libamidi.so|libbinder_ndk.so)
        ;;
      *)
        bad="${bad}${dep}"$'\n'
        ;;
    esac
  done <<< "$out"
  if [ -n "$bad" ]; then
    log_error "unexpected dynamic dependencies in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  if printf '%s\n' "$list" | grep -q 'libc++_shared'; then
    log_error "libmpv must not depend on libc++_shared"
    return 1
  fi
  log_info "check dynamic dependencies: OK (${list# })"
}

check_page_alignment() {
  local lib="$1"
  if [ -z "$MAX_PAGE_SIZE" ]; then
    log_info "check 16 KB page alignment: not required for ${ABI}"
    return 0
  fi
  local out aligns align value found=0 failures=0
  out="$("$READELF" -l --wide "$lib")"
  aligns="$(printf '%s\n' "$out" | awk '$1 == "LOAD" { print $NF }')"
  while IFS= read -r align; do
    [ -n "$align" ] || continue
    case "$align" in
      0x*|[0-9]*) ;;
      *)
        log_error "cannot parse LOAD alignment '${align}' in ${lib}"
        failures=$((failures + 1))
        continue
        ;;
    esac
    value=$((align))
    found=$((found + 1))
    if [ "$value" -lt "$MAX_PAGE_SIZE" ] || [ $((value % MAX_PAGE_SIZE)) -ne 0 ]; then
      log_error "LOAD segment alignment ${align} is not a multiple of ${MAX_PAGE_SIZE} in ${lib}"
      failures=$((failures + 1))
    fi
  done <<< "$aligns"
  if [ "$found" -eq 0 ]; then
    log_error "no LOAD segments found in ${lib}"
    return 1
  fi
  if [ "$failures" -ne 0 ]; then
    return 1
  fi
  log_info "check 16 KB page alignment: OK (${found} LOAD segments at ${MAX_PAGE_SIZE} bytes)"
}

check_textrel() {
  local lib="$1"
  local out
  out="$("$READELF" -d "$lib")"
  if printf '%s\n' "$out" | grep -q 'TEXTREL'; then
    log_error "TEXTREL found in ${lib}"
    return 1
  fi
  log_info "check TEXTREL: OK (none)"
}

check_no_build_paths() {
  local lib="$1"
  local strings_file="${DEP_BUILD_ROOT}/libmpv.strings"
  local forbidden failures=0
  strings -a "$lib" > "$strings_file"
  for forbidden in \
    "$REPO_ROOT" "$BUILD_DIR" "$SRC_DIR" "$DEP_BUILD_ROOT" "$DEP_PREFIX" \
    "$HOME" "$NDK_ROOT" "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
    "/home/runner" "/Users/" "/root/" "/workspace/"; do
    [ -n "$forbidden" ] || continue
    if grep -Fq -- "$forbidden" "$strings_file"; then
      log_error "${lib} contains build-machine path: ${forbidden}"
      grep -F -- "$forbidden" "$strings_file" | head -n 5 >&2 || true
      failures=$((failures + 1))
    fi
  done
  rm -f "$strings_file"
  if [ "$failures" -ne 0 ]; then
    return 1
  fi
  log_info "check build paths: OK (no build-machine absolute paths)"
}

check_ffmpeg_components() {
  ffmpeg_verify_components "${DEP_BUILD_ROOT}/ffmpeg" android
  log_info "check FFmpeg components: OK"
}

check_license() {
  local lib="$1"
  "${REPO_ROOT}/scripts/check-license.sh" \
    --ffmpeg-build "${DEP_BUILD_ROOT}/ffmpeg" \
    --mpv-build "${DEP_BUILD_ROOT}/mpv" \
    --lib "$lib"
}

_copy_license_files() {
  local name="$1"
  local dest="$2"
  local path found=0
  mkdir -p "$dest"
  for path in \
    "${SRC_DIR}/${name}"/COPYING* \
    "${SRC_DIR}/${name}"/LICENSE* \
    "${SRC_DIR}/${name}"/LICENCE* \
    "${SRC_DIR}/${name}"/COPYRIGHT* \
    "${SRC_DIR}/${name}"/Copyright*; do
    if [ -f "$path" ]; then
      cp "$path" "$dest/"
      found=1
    fi
  done
  if [ "$name" = "freetype" ] && [ -f "${SRC_DIR}/freetype/docs/FTL.TXT" ]; then
    cp "${SRC_DIR}/freetype/docs/FTL.TXT" "$dest/"
    found=1
  fi
  if [ "$found" -eq 0 ]; then
    die "no license file found for ${name} under ${SRC_DIR}/${name}"
  fi
}

_locate_mpv_library() {
  local candidate
  local found
  if found="$(_find_built_libmpv)"; then
    printf '%s\n' "$found"
    return 0
  fi
  for candidate in "${DEP_BUILD_ROOT}/mpv"/libmpv.so*; do
    if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

WORK_DIR="${ABI_BUILD_DIR}/work"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
MPV_LIB="$(_locate_mpv_library)" || die "built libmpv.so not found after build_mpv"
WORK_LIB="${WORK_DIR}/libmpv.so"
cp "$MPV_LIB" "$WORK_LIB"
chmod 755 "$WORK_LIB"

SONAME="$("$READELF" -d "$WORK_LIB" | sed -n 's/.*(SONAME).*\[\(.*\)\].*/\1/p' | head -n 1)"
if [ "$SONAME" != "libmpv.so" ]; then
  log_warn "built SONAME is '${SONAME:-missing}'; setting libmpv.so with patchelf"
  patchelf --set-soname libmpv.so "$WORK_LIB"
fi

log_info "${ABI}: verifying ${WORK_LIB}"
failures=0
for check in check_exports check_soname check_dynamic_dependencies check_page_alignment check_textrel check_no_build_paths check_ffmpeg_components check_license; do
  if ! "$check" "$WORK_LIB"; then
    failures=$((failures + 1))
  fi
done
if [ "$failures" -ne 0 ]; then
  die "${ABI}: artifact verification failed with ${failures} failure(s)"
fi

rm -rf "$ABI_DIST_DIR"
mkdir -p \
  "${ABI_DIST_DIR}/jniLibs/${ABI}" \
  "${ABI_DIST_DIR}/symbols/jniLibs/${ABI}" \
  "${ABI_DIST_DIR}/include/mpv" \
  "${ABI_DIST_DIR}/licenses"

cp "$WORK_LIB" "${ABI_DIST_DIR}/symbols/jniLibs/${ABI}/libmpv.so"
cp "$WORK_LIB" "${ABI_DIST_DIR}/jniLibs/${ABI}/libmpv.so"
chmod 755 "${ABI_DIST_DIR}/symbols/jniLibs/${ABI}/libmpv.so" "${ABI_DIST_DIR}/jniLibs/${ABI}/libmpv.so"
"$STRIP" --strip-unneeded "${ABI_DIST_DIR}/jniLibs/${ABI}/libmpv.so"

BUILD_ID_UNSTRIPPED="$(_build_id "${ABI_DIST_DIR}/symbols/jniLibs/${ABI}/libmpv.so")"
BUILD_ID_STRIPPED="$(_build_id "${ABI_DIST_DIR}/jniLibs/${ABI}/libmpv.so")"
if [ -z "$BUILD_ID_UNSTRIPPED" ] || [ "$BUILD_ID_UNSTRIPPED" != "$BUILD_ID_STRIPPED" ]; then
  die "${ABI}: build-id mismatch after stripping ('${BUILD_ID_UNSTRIPPED}' vs '${BUILD_ID_STRIPPED}')"
fi
log_info "${ABI}: build-id ${BUILD_ID_UNSTRIPPED} (stripped and unstripped libraries match)"

cp "${SRC_DIR}/mpv/include/mpv/"*.h "${ABI_DIST_DIR}/include/mpv/"
cp "${FRAMES_DIR}/velox_frames.h" "${ABI_DIST_DIR}/include/"
cp "${CONFIG_DIR}/android-fonts.conf" "${ABI_DIST_DIR}/fonts.conf"

cp "${REPO_ROOT}/LICENSE" "${ABI_DIST_DIR}/licenses/LICENSE"
cp "${REPO_ROOT}/THIRD_PARTY.md" "${ABI_DIST_DIR}/licenses/THIRD_PARTY.md"
for name in mpv ffmpeg libplacebo libass freetype harfbuzz fribidi libunibreak dav1d xxhash glslang vulkan-headers fontconfig expat; do
  _copy_license_files "$name" "${ABI_DIST_DIR}/licenses/${name}"
done

STRIPPED_SIZE="$(wc -c < "${ABI_DIST_DIR}/jniLibs/${ABI}/libmpv.so" | tr -d ' ')"
UNSTRIPPED_SIZE="$(wc -c < "${ABI_DIST_DIR}/symbols/jniLibs/${ABI}/libmpv.so" | tr -d ' ')"
log_info "${ABI}: staged in ${ABI_DIST_DIR}"
log_info "${ABI}: stripped libmpv.so ${STRIPPED_SIZE} bytes, unstripped ${UNSTRIPPED_SIZE} bytes"
log_info "${ABI}: total build time $((SECONDS - BUILD_START))s"
