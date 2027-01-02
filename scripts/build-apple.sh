#!/usr/bin/env bash
# shellcheck disable=SC2034
# Build Apple slices of libmpv.
# Compatible with macOS bash 3.2.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

BUILD_START=$SECONDS

# Homebrew lives in different prefixes on Intel and Apple Silicon hosts.
for _brew_bin in /opt/homebrew/bin /usr/local/bin; do
  if [ -d "$_brew_bin" ]; then
    case ":${PATH}:" in
      *":${_brew_bin}:"*) ;;
      *) PATH="${PATH}:${_brew_bin}" ;;
    esac
  fi
done
unset _brew_bin
export PATH

usage() {
  cat <<'USAGE'
Usage: scripts/build-apple.sh --slice SLICE

Slices:
  macos-arm64          build Libmpv.framework and MoltenVK.framework
  ios-arm64            iOS device (arm64)
  ios-arm64-simulator  iOS Simulator (arm64)
USAGE
}

SLICE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --slice)
      [ "$#" -ge 2 ] || die "--slice requires a value"
      SLICE="$2"
      shift 2
      ;;
    --slice=*)
      SLICE="${1#--slice=}"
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

HOST_OS="$(uname -s)"

case "$SLICE" in
  macos-arm64)
    SLICE_OS="macos"
    SLICE_SDK_NAME="macosx"
    SLICE_DEPLOYMENT="$MACOS_MIN_VERSION"
    SLICE_TARGET_TRIPLE=""
    SLICE_MOLTENVK_REL="dynamic/MoltenVK.xcframework/macos-arm64_x86_64/MoltenVK.framework"
    SLICE_MPV_SECTIONS=(common apple apple-macos)
    if [ "$HOST_OS" = "Darwin" ]; then
      SLICE_FFMPEG_ARGS=(--target-os=darwin --arch=arm64)
    else
      SLICE_TARGET_TRIPLE="arm64-apple-macos${MACOS_MIN_VERSION}"
      SLICE_FFMPEG_ARGS=(--enable-cross-compile --target-os=darwin --arch=arm64)
    fi
    SLICE_PLATFORM_ID=1
    SLICE_PLATFORM_NAME="macos"
    SLICE_PLATFORM_LABEL="macOS"
    SLICE_MOLTENVK_VERSIONED=1
    ;;
  ios-arm64)
    SLICE_OS="ios"
    SLICE_SDK_NAME="iphoneos"
    SLICE_DEPLOYMENT="$IOS_MIN_VERSION"
    SLICE_TARGET_TRIPLE="arm64-apple-ios${IOS_MIN_VERSION}"
    SLICE_MOLTENVK_REL="dynamic/MoltenVK.xcframework/ios-arm64/MoltenVK.framework"
    SLICE_MPV_SECTIONS=(common apple apple-ios)
    SLICE_FFMPEG_ARGS=(--enable-cross-compile --target-os=darwin --arch=arm64)
    SLICE_PLATFORM_ID=2
    SLICE_PLATFORM_NAME="ios"
    SLICE_PLATFORM_LABEL="iOS"
    SLICE_MOLTENVK_VERSIONED=0
    ;;
  ios-arm64-simulator)
    SLICE_OS="ios"
    SLICE_SDK_NAME="iphonesimulator"
    SLICE_DEPLOYMENT="$IOS_MIN_VERSION"
    SLICE_TARGET_TRIPLE="arm64-apple-ios${IOS_MIN_VERSION}-simulator"
    SLICE_MOLTENVK_REL="dynamic/MoltenVK.xcframework/ios-arm64_x86_64-simulator/MoltenVK.framework"
    SLICE_MPV_SECTIONS=(common apple apple-ios)
    SLICE_FFMPEG_ARGS=(--enable-cross-compile --target-os=darwin --arch=arm64)
    SLICE_PLATFORM_ID=7
    SLICE_PLATFORM_NAME="iossimulator"
    SLICE_PLATFORM_LABEL="iOS Simulator"
    SLICE_MOLTENVK_VERSIONED=0
    ;;
  '')
    usage >&2
    die "--slice is required"
    ;;
  *)
    die "unsupported slice: ${SLICE}"
    ;;
esac

log_info "building slice ${SLICE} (${SLICE_PLATFORM_LABEL}, minimum ${SLICE_DEPLOYMENT}, host ${HOST_OS}/$(uname -m))"

_find_tool() {
  local cand
  for cand in "$@"; do
    if command -v "$cand" >/dev/null 2>&1; then
      command -v "$cand"
      return 0
    fi
  done
  return 1
}

if [ "$HOST_OS" = "Darwin" ]; then
  require_cmd awk cp df find grep head lipo ln mkdir nm otool sed sort strings tail wc xcrun codesign install_name_tool
else
  require_cmd awk cp df find grep head ln mkdir sed sort strings tail wc codesign
fi
require_cmd meson cmake make patch pkg-config python3

case "$(uname -m)" in
  arm64|aarch64) ;;
  *) die "slice ${SLICE} requires an arm64/aarch64 build host" ;;
esac

require_free_space "$BUILD_DIR"

SLICE_BUILD_DIR="${BUILD_DIR}/apple/${SLICE}"
DEP_PREFIX="${SLICE_BUILD_DIR}/prefix"
DEP_BUILD_ROOT="${SLICE_BUILD_DIR}/deps"
DIST_ROOT="${VELOX_DIST_ROOT:-${REPO_ROOT}/dist}"
DIST_DIR="${DIST_ROOT}/${SLICE}"

[ -d "${SRC_DIR}/mpv" ] || die "source tree missing: ${SRC_DIR}/mpv (run scripts/fetch-sources.sh --platform apple first)"
for name in dav1d freetype fribidi harfbuzz libunibreak libass xxhash glslang spirv-cross libplacebo ffmpeg mpv moltenvk-all; do
  [ -d "${SRC_DIR}/${name}" ] || die "source tree missing: ${SRC_DIR}/${name} (run scripts/fetch-sources.sh --platform apple first)"
done

IS_CROSS=0
if [ "$SLICE_OS" = "ios" ] || [ "$HOST_OS" != "Darwin" ]; then
  IS_CROSS=1
fi

if [ "$HOST_OS" = "Darwin" ]; then
  SDKROOT="$(xcrun --sdk "${SLICE_SDK_NAME}" --show-sdk-path)"
  REAL_CC="$(xcrun --find clang)"
  REAL_CXX="$(xcrun --find clang++)"
  AR="$(xcrun --find ar)"
  RANLIB="$(xcrun --find ranlib)"
  NM="$(xcrun --find nm)"
  STRIP="$(xcrun --find strip)"
  LIPO="$(command -v lipo)"
  OTOOL="$(command -v otool)"
  INSTALL_NAME_TOOL="$(command -v install_name_tool)"
  DSYMUTIL="$(xcrun --find dsymutil)"
  DWARFDUMP="$(xcrun --find dwarfdump)"
  OBJDUMP=""
else
  case "$SLICE" in
    macos-arm64)
      SDKROOT="${MACOSX_SDKROOT:-${SDKROOT:-}}"
      REAL_CC="$(_find_tool macos-arm64-clang)" || die "macos-arm64-clang not found in PATH (setup ShintoKosei/apple-cross-action first)"
      REAL_CXX="$(_find_tool macos-arm64-clang++)" || die "macos-arm64-clang++ not found in PATH"
      ;;
    ios-arm64)
      SDKROOT="${IPHONEOS_SDKROOT:-}"
      REAL_CC="$(_find_tool ios-arm64-clang)" || die "ios-arm64-clang not found in PATH (enable-ios: true required)"
      REAL_CXX="$(_find_tool ios-arm64-clang++)" || die "ios-arm64-clang++ not found in PATH"
      ;;
    ios-arm64-simulator)
      SDKROOT="${IPHONESIMULATOR_SDKROOT:-}"
      REAL_CC="$(_find_tool ios-sim-arm64-clang)" || die "ios-sim-arm64-clang not found in PATH (enable-ios: true required)"
      REAL_CXX="$(_find_tool ios-sim-arm64-clang++)" || die "ios-sim-arm64-clang++ not found in PATH"
      ;;
  esac
  [ -n "$SDKROOT" ] && [ -d "$SDKROOT" ] || die "SDKROOT not found for ${SLICE}: '${SDKROOT}'"
  AR="$(_find_tool llvm-ar llvm-ar-21 llvm-ar-20 llvm-ar-19 llvm-ar-18)" || die "llvm-ar not found"
  RANLIB="$(_find_tool llvm-ranlib llvm-ranlib-21 llvm-ranlib-20 llvm-ranlib-19 llvm-ranlib-18)" || die "llvm-ranlib not found"
  NM="$(_find_tool llvm-nm llvm-nm-21 llvm-nm-20 llvm-nm-19 llvm-nm-18)" || die "llvm-nm not found"
  STRIP="$(_find_tool llvm-strip llvm-strip-21 llvm-strip-20 llvm-strip-19 llvm-strip-18)" || die "llvm-strip not found"
  LIPO="$(_find_tool lipo llvm-lipo llvm-lipo-21 llvm-lipo-20 llvm-lipo-19 llvm-lipo-18)" || die "lipo / llvm-lipo not found"
  OTOOL="$(_find_tool otool llvm-otool llvm-otool-21 llvm-otool-20 llvm-otool-19 llvm-otool-18)" || die "otool / llvm-otool not found"
  INSTALL_NAME_TOOL="$(_find_tool install_name_tool llvm-install-name-tool llvm-install-name-tool-21 llvm-install-name-tool-20 llvm-install-name-tool-19 llvm-install-name-tool-18)" || die "install_name_tool / llvm-install-name-tool not found"
  DSYMUTIL="$(_find_tool dsymutil dsymutil-21 dsymutil-20 dsymutil-19 dsymutil-18)" || die "dsymutil not found"
  DWARFDUMP="$(_find_tool llvm-dwarfdump llvm-dwarfdump-21 llvm-dwarfdump-20 llvm-dwarfdump-19 llvm-dwarfdump-18 dwarfdump)" || die "llvm-dwarfdump not found"
  OBJDUMP="$(_find_tool llvm-objdump llvm-objdump-21 llvm-objdump-20 llvm-objdump-19 llvm-objdump-18)" || die "llvm-objdump not found"
fi
CC="$REAL_CC"
CXX="$REAL_CXX"

_write_target_compiler_wrapper() {
  local out="$1"
  local real="$2"
  mkdir -p "$(dirname "$out")"
  python3 - "$out" "$real" "$SLICE_TARGET_TRIPLE" "$SDKROOT" "${DEP_PREFIX}/lib" <<'PY'
import os
import shlex
import sys

out, real, target, sdk, libdir = sys.argv[1:6]
text = f"""#!/bin/sh
set -eu
search=0
for arg in "$@"; do
  case "$arg" in
    --print-search-dirs|-print-search-dirs) search=1 ;;
  esac
done
if [ "$search" -eq 1 ]; then
  out=$({shlex.quote(real)} -target {shlex.quote(target)} -isysroot {shlex.quote(sdk)} "$@")
  printf '%s\\n' "$out" | awk -v extra={shlex.quote(libdir)} '/^libraries:/ {{ print $0 ":" extra; next }} {{ print }}'
  exit 0
fi
exec {shlex.quote(real)} -target {shlex.quote(target)} -isysroot {shlex.quote(sdk)} "$@"
"""
with open(out, "w", encoding="utf-8") as handle:
    handle.write(text)
os.chmod(out, 0o755)
PY
}

if [ "$IS_CROSS" -eq 1 ]; then
  TOOLCHAIN_DIR="${SLICE_BUILD_DIR}/toolchain-target"
  CC="${TOOLCHAIN_DIR}/cc"
  CXX="${TOOLCHAIN_DIR}/cxx"
  _write_target_compiler_wrapper "$CC" "$REAL_CC"
  _write_target_compiler_wrapper "$CXX" "$REAL_CXX"
fi
if [ "$SLICE_OS" = "macos" ]; then
  export SDKROOT
fi
export CC CXX AR RANLIB NM STRIP

DEP_PLATFORM="apple"
DEP_FONT_BACKEND="coretext"
DEP_MESON_CROSS=""
DEP_HOST=""
if [ "$IS_CROSS" -eq 1 ]; then
  DEP_HOST="aarch64-apple-darwin"
fi
if [ "$SLICE_OS" = "macos" ]; then
  DEP_CFLAGS="-arch arm64 -mcpu=apple-m1 -mmacosx-version-min=${MACOS_MIN_VERSION} -isysroot ${SDKROOT} -O3 -g -flto=thin -fvisibility=hidden -ffunction-sections -fdata-sections"
  DEP_LDFLAGS="-arch arm64 -mmacosx-version-min=${MACOS_MIN_VERSION} -isysroot ${SDKROOT} -flto=thin -lc++"
  DEP_CMAKE_ARGS=(
    "-DCMAKE_OSX_ARCHITECTURES=arm64"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_MIN_VERSION}"
    "-DCMAKE_OSX_SYSROOT=${SDKROOT}"
  )
  if [ "$HOST_OS" != "Darwin" ]; then
    DEP_CMAKE_ARGS+=(
      "-DCMAKE_SYSTEM_NAME=Darwin"
      "-DCMAKE_C_COMPILER=${CC}"
      "-DCMAKE_CXX_COMPILER=${CXX}"
      "-DCMAKE_AR=${AR}"
      "-DCMAKE_RANLIB=${RANLIB}"
      "-DCMAKE_STRIP=${STRIP}"
    )
  fi
else
  # Disable the mpv subprocess backend (fork/exec) on iOS. The macro is only
  # consumed by mpv's cc.has_function('fork') probe and subprocess-posix.c is
  # not compiled when the probe fails.
  DEP_CFLAGS="-mcpu=apple-a11 -O3 -g -flto=thin -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections"
  DEP_LDFLAGS="-flto=thin -lc++"
  DEP_CMAKE_ARGS=(
    "-DCMAKE_SYSTEM_NAME=iOS"
    "-DCMAKE_OSX_ARCHITECTURES=arm64"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=${IOS_MIN_VERSION}"
    "-DCMAKE_OSX_SYSROOT=${SDKROOT}"
    "-DCMAKE_C_COMPILER=${CC}"
    "-DCMAKE_CXX_COMPILER=${CXX}"
    "-DCMAKE_AR=${AR}"
    "-DCMAKE_RANLIB=${RANLIB}"
    "-DCMAKE_STRIP=${STRIP}"
  )
fi
DEP_FFMPEG_ARGS=("${SLICE_FFMPEG_ARGS[@]}")
if [ "$IS_CROSS" -eq 1 ]; then
  DEP_FFMPEG_ARGS+=(
    "--cc=${CC}"
    "--cxx=${CXX}"
    "--ar=${AR}"
    "--ranlib=${RANLIB}"
    "--nm=${NM}"
    "--strip=${STRIP}"
    "--sysroot=${SDKROOT}"
  )
fi
DEP_MPV_SECTIONS=("${SLICE_MPV_SECTIONS[@]}")
DEP_MPV_LINK_ARGS=("-flto=thin" "-Wl,-object_path_lto,${DEP_BUILD_ROOT}/mpv/lto-objects" "-Wl,-rpath,@loader_path/../../.." "-Wl,-weak-lhvf" "-Wl,-dead_strip" -Xlinker -exported_symbols_list -Xlinker "${CONFIG_DIR}/libmpv.exports")
if [ "$SLICE_OS" = "ios" ]; then
  DEP_MPV_LINK_ARGS+=(-framework AVFoundation)
fi
# The static libraries need these; naming them keeps every symbol tied to a
# library (see check_undefined_symbols).
DEP_MPV_LINK_ARGS+=(-framework Foundation -framework Metal -lc++)
DEP_MPV_OBJC_LINK_ARGS=("${DEP_MPV_LINK_ARGS[@]}")
DEP_PLACEBO_OPENGL="disabled"
DEP_PLACEBO_METAL="enabled"

# shellcheck source=scripts/lib/deps.sh
. "${REPO_ROOT}/scripts/lib/deps.sh"
# shellcheck source=scripts/lib/frames.sh
. "${REPO_ROOT}/scripts/lib/frames.sh"

apply_mpv_patches mpv-moltenvk-context.patch mpv-vulkan-dynamic-1.1.patch mpv-ass-full-picture-when-cropped.patch mpv-no-subprocess.patch mpv-utils-mac-without-cocoa.patch \
  mpv-metal-context.patch mpv-vt-metal-device.patch mpv-no-fstatfs-on-ios.patch mpv-hwdec-map-fallback.patch
DEP_MPV_EXTRA_KEY="${DEP_MPV_EXTRA_KEY} frames: $(frames_sources_key)"
apply_source_patches freetype "${CONFIG_DIR}/patches"/freetype-*.patch
apply_source_patches libass "${CONFIG_DIR}/patches"/libass-*.patch
apply_source_patches libplacebo "${CONFIG_DIR}/patches"/libplacebo-*.patch
apply_source_patches ffmpeg "${CONFIG_DIR}/patches"/ffmpeg-*.patch

_version_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "."); split(b, y, ".");
    for (i = 1; i <= 3; i++) {
      xv = (i in x) ? x[i] + 0 : 0;
      yv = (i in y) ? y[i] + 0 : 0;
      if (xv > yv) exit 0;
      if (xv < yv) exit 1;
    }
    exit 0;
  }'
}

_header_vulkan_version() {
  local header="$1"
  local patch majmin
  patch="$(sed -n 's/^#define VK_HEADER_VERSION \([0-9][0-9]*\).*/\1/p' "$header" | head -n 1)"
  majmin="$(sed -n -E 's/^#define VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION\(0, ([0-9]+), ([0-9]+), VK_HEADER_VERSION\).*/\1.\2/p' "$header" | head -n 1)"
  if [ -z "$patch" ] || [ -z "$majmin" ]; then
    return 1
  fi
  printf '%s.%s\n' "$majmin" "$patch"
}

_write_meson_arg_list() {
  local sep=""
  local arg quoted
  for arg in "$@"; do
    quoted="$(printf '%s' "$arg" | sed "s/'/\\\\'/g")"
    printf "%s'%s'" "$sep" "$quoted"
    sep=", "
  done
}

_generate_meson_cross_file() {
  local cross="${SLICE_BUILD_DIR}/meson-cross.ini"
  local -a args
  if [ "$SLICE_OS" = "macos" ]; then
    args=(-arch arm64 -mcpu=apple-m1 "-mmacosx-version-min=${MACOS_MIN_VERSION}" -O3 -g -flto=thin -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections "-I${DEP_PREFIX}/include")
  else
    args=(-mcpu=apple-a11 -O3 -g -flto=thin -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections "-I${DEP_PREFIX}/include")
  fi
  local flag
  for flag in $(_dep_prefix_map_flags); do
    [ -n "$flag" ] || continue
    args+=("$flag")
  done
  local arg_list
  arg_list="$(_write_meson_arg_list "${args[@]}")"
  mkdir -p "$SLICE_BUILD_DIR"
  cat > "$cross" <<EOF
[binaries]
c = '${CC}'
cpp = '${CXX}'
objc = '${CC}'
objcpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
ranlib = '${RANLIB}'
nm = '${NM}'
pkgconfig = 'pkg-config'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[built-in options]
prefer_static = true
c_args = [${arg_list}]
cpp_args = [${arg_list}]
c_link_args = ['-flto=thin', '-L${DEP_PREFIX}/lib']
cpp_link_args = ['-flto=thin', '-L${DEP_PREFIX}/lib']
EOF
  DEP_MESON_CROSS="$cross"
  log_info "generated Meson cross file: ${DEP_MESON_CROSS}"
}

if [ "$IS_CROSS" -eq 1 ]; then
  _generate_meson_cross_file
  export MACOS_SDK="$SDKROOT"
  export MACOS_SDK_VERSION="$SLICE_DEPLOYMENT"
fi

_lipo_archs() {
  "$LIPO" -archs "$1" | awk '{$1=$1; print}'
}

setup_moltenvk() {
  local mvk_root="${SRC_DIR}/moltenvk-all/MoltenVK"
  local fw_src="${mvk_root}/${SLICE_MOLTENVK_REL}"
  local header="${mvk_root}/include/vulkan/vulkan_core.h"
  local include_root="${mvk_root}/include"
  local vk_version
  local mvk_dest="${DEP_PREFIX}/frameworks/MoltenVK.framework"
  [ -d "$fw_src" ] || die "MoltenVK dynamic framework not found under ${fw_src}"
  [ -f "$header" ] || die "MoltenVK Vulkan headers not found: ${header}"

  vk_version="$(_header_vulkan_version "$header")" || die "cannot parse Vulkan header version from ${header}"
  if ! _version_ge "$vk_version" "1.4.309"; then
    local alt_root="${SRC_DIR}/vulkan-headers/include"
    local alt_header="${alt_root}/vulkan/vulkan_core.h"
    if [ ! -f "$alt_header" ]; then
      die "MoltenVK Vulkan headers ${vk_version} are older than 1.4.309 and ${SRC_DIR}/vulkan-headers is not available"
    fi
    include_root="$alt_root"
    header="$alt_header"
    vk_version="$(_header_vulkan_version "$header")" || die "cannot parse Vulkan header version from ${header}"
    if ! _version_ge "$vk_version" "1.4.309"; then
      die "vulkan-headers version ${vk_version} is older than 1.4.309"
    fi
  fi
  if ! _version_ge "$vk_version" "1.4.309"; then
    die "Vulkan headers version ${vk_version} is older than 1.4.309"
  fi

  mkdir -p "${DEP_PREFIX}/frameworks" "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib/pkgconfig"
  rm -rf "$mvk_dest"
  cp -RP "$fw_src" "$mvk_dest"
  local mvk_bin
  if [ "$SLICE_MOLTENVK_VERSIONED" -eq 1 ]; then
    mvk_bin="${mvk_dest}/Versions/A/MoltenVK"
  else
    mvk_bin="${mvk_dest}/MoltenVK"
  fi
  [ -f "$mvk_bin" ] || die "MoltenVK binary missing in ${mvk_dest}"
  local mvk_archs
  mvk_archs="$(_lipo_archs "$mvk_bin")"
  if [ "$mvk_archs" != "arm64" ]; then
    "$LIPO" -thin arm64 "$mvk_bin" -output "${mvk_bin}.arm64"
    mv "${mvk_bin}.arm64" "$mvk_bin"
    chmod 755 "$mvk_bin"
  fi
  rm -rf "${DEP_PREFIX}/include/vulkan" "${DEP_PREFIX}/include/vk_video" "${DEP_PREFIX}/include/MoltenVK"
  cp -R "${include_root}/." "${DEP_PREFIX}/include/"
  cat > "${DEP_PREFIX}/lib/pkgconfig/vulkan.pc" <<PC
prefix=${DEP_PREFIX}
includedir=\${prefix}/include
Name: Vulkan
Description: Vulkan headers and MoltenVK framework
Version: ${vk_version}
Cflags: -I\${includedir}
Libs: -F\${prefix}/frameworks -framework MoltenVK
PC
  if [ "$HOST_OS" != "Darwin" ]; then
    cat > "${DEP_PREFIX}/lib/pkgconfig/zlib.pc" <<'PC'
prefix=/usr
Name: zlib
Description: Apple SDK zlib
Version: 1.2.12
Libs: -lz
PC
  fi
  log_info "MoltenVK: Vulkan headers ${vk_version}, slice ${SLICE_MOLTENVK_REL}"
  _dep_export_env
  pkg-config --modversion vulkan >/dev/null || die "generated vulkan.pc is not usable"
}

_list_macho_exports_trie() {
  local lib="$1"
  if [ "$HOST_OS" = "Darwin" ]; then
    xcrun dyld_info -arch arm64 -exports "$lib" | awk '$1 ~ /^0x[0-9a-fA-F]+$/ { print $2 }'
  else
    "$OBJDUMP" --macho --arch=arm64 --exports-trie "$lib" | awk '
      /\[.*0x[0-9a-fA-F]+.*\]/ { print $NF; next }
      $1 ~ /^0x[0-9a-fA-F]+$/ { print $2; next }
    '
  fi
}

_list_macho_imports() {
  local lib="$1"
  if [ "$HOST_OS" = "Darwin" ]; then
    xcrun dyld_info -imports "$lib" | awk '{ print $NF }'
  else
    "$NM" -u "$lib" | awk '{ print $NF }'
  fi
}

# List what an arm64 Mach-O exports, from both the symbol table and the dyld
# export trie, in a stable order.
list_exports() {
  local lib="$1"
  local table trie
  table="$("$NM" -arch arm64 -gUj "$lib")" || return 1
  trie="$(_list_macho_exports_trie "$lib")" || return 1
  [ -n "$table" ] || return 1
  printf '%s\n' "$table" | LC_ALL=C sort
  printf '%s\n' "$trie" | awk 'NF { print "trie " $1 }' | LC_ALL=C sort
}

# Remove debug and local symbols. External symbols stay.
strip_symbols() {
  local name="$1"
  local bin="$2"
  local before after
  before="$(wc -c < "$bin" | awk '{ print $1 }')"
  "$STRIP" -S -x "$bin"
  after="$(wc -c < "$bin" | awk '{ print $1 }')"
  log_info "strip ${name}: ${before} -> ${after} bytes"
}

package_libmpv() {
  local mpv_lib=""
  local candidate
  for candidate in "${DEP_BUILD_ROOT}/mpv"/libmpv*.dylib; do
    if [ -f "$candidate" ]; then
      mpv_lib="$candidate"
      break
    fi
  done
  [ -n "$mpv_lib" ] || die "built libmpv dynamic library not found under ${DEP_BUILD_ROOT}/mpv"

  local fw="${DIST_DIR}/Libmpv.framework"
  local fw_bin
  local install_id
  if [ "$SLICE_OS" = "macos" ]; then
    mkdir -p "${fw}/Versions/A/Headers/mpv" "${fw}/Versions/A/Modules" "${fw}/Versions/A/Resources"
    fw_bin="${fw}/Versions/A/Libmpv"
    install_id="@rpath/Libmpv.framework/Versions/A/Libmpv"
  else
    # Do not create an empty Resources directory in a shallow iOS framework:
    # codesign then treats it as a versioned bundle and ignores Info.plist.
    mkdir -p "${fw}/Headers/mpv" "${fw}/Modules"
    fw_bin="${fw}/Libmpv"
    install_id="@rpath/Libmpv.framework/Libmpv"
  fi
  cp "$mpv_lib" "$fw_bin"
  chmod 755 "$fw_bin"
  if [ "$SLICE_OS" = "macos" ]; then
    cp "${SRC_DIR}/mpv/include/mpv/"*.h "${fw}/Versions/A/Headers/mpv/"
    cp "${FRAMES_DIR}/velox_frames.h" "${fw}/Versions/A/Headers/"
  else
    cp "${SRC_DIR}/mpv/include/mpv/"*.h "${fw}/Headers/mpv/"
    cp "${FRAMES_DIR}/velox_frames.h" "${fw}/Headers/"
  fi

  local modulemap
  if [ "$SLICE_OS" = "macos" ]; then
    modulemap="${fw}/Versions/A/Modules/module.modulemap"
  else
    modulemap="${fw}/Modules/module.modulemap"
  fi
  cat > "$modulemap" <<'MODULEMAP'
framework module Libmpv {
  header "mpv/client.h"
  header "mpv/render.h"
  header "mpv/render_d3d11.h"
  header "mpv/render_gl.h"
  header "mpv/stream_cb.h"
  header "velox_frames.h"
  export *
}
MODULEMAP

  local plist
  if [ "$SLICE_OS" = "macos" ]; then
    plist="${fw}/Versions/A/Resources/Info.plist"
  else
    plist="${fw}/Info.plist"
  fi
  local platform_plist=""
  if [ "$SLICE_OS" = "ios" ]; then
    local supported_platform="iPhoneOS"
    if [ "$SLICE_SDK_NAME" = "iphonesimulator" ]; then
      supported_platform="iPhoneSimulator"
    fi
    platform_plist="	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>${supported_platform}</string>
	</array>
	<key>MinimumOSVersion</key>
	<string>${IOS_MIN_VERSION}</string>
"
  fi
  cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>Libmpv</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.velox-media-studio.libmpv</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Libmpv</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>${MPV_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${MPV_VERSION}</string>
${platform_plist}</dict>
</plist>
PLIST

  if [ "$SLICE_OS" = "macos" ]; then
    ln -s A "${fw}/Versions/Current"
    ln -s Versions/Current/Libmpv "${fw}/Libmpv"
    ln -s Versions/Current/Headers "${fw}/Headers"
    ln -s Versions/Current/Modules "${fw}/Modules"
    ln -s Versions/Current/Resources "${fw}/Resources"
  fi

  "$INSTALL_NAME_TOOL" -id "$install_id" "$fw_bin"

  mkdir -p "${DIST_DIR}/dSYMs"
  rm -rf "${DIST_DIR}/dSYMs/Libmpv.framework.dSYM"
  "$DSYMUTIL" "$fw_bin" -o "${DIST_DIR}/dSYMs/Libmpv.framework.dSYM"
  [ -d "${DIST_DIR}/dSYMs/Libmpv.framework.dSYM" ] || die "dsymutil did not produce Libmpv dSYM"
  python3 - "${DIST_DIR}/dSYMs/Libmpv.framework.dSYM" <<'PYDSYM'
import glob
import os
import re
import sys

root = sys.argv[1]
for path in glob.glob(os.path.join(root, "Contents", "Resources",
                                   "Relocations", "*", "*.yml")):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    text = re.sub(r"(?m)^binary-path:.*$",
                  "binary-path:     'Libmpv.framework/Libmpv'", text)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
PYDSYM
  mkdir -p "$DEP_BUILD_ROOT"
  list_exports "$fw_bin" > "${DEP_BUILD_ROOT}/libmpv.exports.unstripped" || die "cannot list Libmpv exports"
  strip_symbols Libmpv "$fw_bin"

  # Apple asks every embedded library for its own privacy manifest.
  local resources="$fw"
  [ "$SLICE_OS" != "macos" ] || resources="${fw}/Versions/A/Resources"
  cp "${CONFIG_DIR}/privacy/Libmpv.xcprivacy" "${resources}/PrivacyInfo.xcprivacy"

  codesign --force --sign - "$fw"

  rm -rf "${DIST_DIR}/MoltenVK.framework"
  cp -RP "${DEP_PREFIX}/frameworks/MoltenVK.framework" "${DIST_DIR}/MoltenVK.framework"
  local mvk_bin="${DIST_DIR}/MoltenVK.framework/MoltenVK"
  if [ "$SLICE_MOLTENVK_VERSIONED" -eq 1 ]; then
    mvk_bin="${DIST_DIR}/MoltenVK.framework/Versions/A/MoltenVK"
  fi
  strip_symbols MoltenVK "$mvk_bin"
  resources="${DIST_DIR}/MoltenVK.framework"
  if [ "$SLICE_MOLTENVK_VERSIONED" -eq 1 ]; then
    resources="${resources}/Versions/A/Resources"
  fi
  cp "${CONFIG_DIR}/privacy/MoltenVK.xcprivacy" "${resources}/PrivacyInfo.xcprivacy"
  codesign --force --sign - "${DIST_DIR}/MoltenVK.framework"
  log_info "packaged ${fw} and MoltenVK.framework"
}

check_exports() {
  local lib="$1"
  local bad="" missing=""
  local count=0
  local sym exported name
  exported="$(_list_macho_exports_trie "$lib")"
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    count=$((count + 1))
    case "$sym" in
      _mpv_*) ;;
      *)
        case " ${FRAMES_FUNCTIONS} " in
          *" ${sym#_} "*) ;;
          *) bad="${bad}${sym}"$'\n' ;;
        esac
        ;;
    esac
  done <<< "$exported"
  if [ "$count" -eq 0 ]; then
    log_error "no exported symbols found in ${lib}"
    return 1
  fi
  for name in $FRAMES_FUNCTIONS; do
    # No pipe into grep -q: with pipefail its early exit can fail the writer.
    grep -qx "_${name}" <<< "$exported" || missing="${missing} ${name}"
  done
  if [ -n "$missing" ]; then
    log_error "missing exports in ${lib}:${missing}"
    return 1
  fi
  if [ -n "$bad" ]; then
    log_error "unexpected exported symbols in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check exports: OK (${count} symbols: _mpv_* and the velox_frames functions)"
}

# meson links with -undefined dynamic_lookup, so a missing source file does not
# fail the link: the symbol is looked up at run time and the call crashes.
check_undefined_symbols() {
  local lib="$1"
  local symbols flat
  symbols="$("$NM" -m "$lib")" || return 1
  flat="$(awk '/\(dynamically looked up\)/ { print $(NF-3) }' <<< "$symbols")"
  if [ -n "$flat" ]; then
    log_error "symbols in ${lib} that no linked library provides:"
    printf '%s\n' "$flat" >&2
    return 1
  fi
  log_info "check undefined symbols: OK"
}

check_dependencies() {
  local lib="$1"
  local bad=""
  local dep
  local saw_moltenvk=0
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in
      "@rpath/Libmpv.framework/Versions/A/Libmpv"|"@rpath/Libmpv.framework/Libmpv")
        continue
        ;;
      /System/Library/*|/usr/lib/*|@rpath/MoltenVK.framework/*)
        if [ "$SLICE_OS" = "ios" ]; then
          case "$dep" in
            */AppKit.framework/*|*/CoreAudio.framework/*|*/Cocoa.framework/*)
              bad="${bad}${dep}"$'\n'
              continue
              ;;
          esac
        fi
        case "$dep" in
          @rpath/MoltenVK.framework/*) saw_moltenvk=1 ;;
        esac
        ;;
      *) bad="${bad}${dep}"$'\n' ;;
    esac
  done < <("$OTOOL" -L "$lib" | awk 'NR > 1 { print $1 }')
  if [ -n "$bad" ]; then
    log_error "unexpected dynamic dependencies in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  if [ "$saw_moltenvk" -ne 1 ]; then
    log_error "${lib} does not link @rpath/MoltenVK.framework"
    return 1
  fi
  log_info "check dynamic dependencies: OK"
}

check_ios_disabled_features() {
  local lib="$1"
  [ "$SLICE_OS" = "ios" ] || return 0
  local bad="" sym count=0
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    case "$sym" in
      _fork|_vfork|_execve|_execv|_execvp|_posix_spawn|_posix_spawnp|_proc_pidpath|_proc_pidinfo|_proc_listpids|_proc_listchildpids|_proc_name|_NSApplicationMain|_AudioObjectGetPropertyData)
        bad="${bad}${sym}"$'\n'
        count=$((count + 1))
        ;;
    esac
  done < <(_list_macho_imports "$lib")
  if [ -n "$bad" ]; then
    log_error "iOS-disabled APIs are referenced by ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check iOS-disabled APIs: OK (no subprocess/libproc/AppKit/CoreAudio HAL imports)"
}

# libhvf is missing before macOS 15.4 and iOS 18.4. A strong reference would
# stop the app from starting there.
check_weak_hvf() {
  local lib="$1"
  local commands symbols strong
  commands="$("$OTOOL" -L "$lib")" || return 1
  # No pipe into grep -q: with pipefail its early exit can fail the writer.
  if ! grep -q '/usr/lib/libhvf\.dylib .*, weak)' <<<"$commands"; then
    log_error "${lib} does not link libhvf weakly"
    return 1
  fi
  symbols="$("$NM" -m -u "$lib")" || return 1
  strong="$(printf '%s\n' "$symbols" | grep 'from libhvf' | grep -cv 'weak external' || true)"
  if [ "$strong" -ne 0 ]; then
    log_error "${lib} has ${strong} strong references to libhvf"
    return 1
  fi
  log_info "check libhvf: OK (weak library and weak symbols)"
}

_platform_matches() {
  local got
  got="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [ "$got" = "$SLICE_PLATFORM_ID" ] || [ "$got" = "$SLICE_PLATFORM_NAME" ]
}

check_arch_and_minos() {
  local lib="$1"
  local archs minos platform mvk_lib mvk_archs mvk_minos mvk_platform
  archs="$(_lipo_archs "$lib")"
  if [ "$archs" != "arm64" ]; then
    log_error "Libmpv architecture is '${archs}', expected arm64"
    return 1
  fi
  platform="$("$OTOOL" -l "$lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*platform /{print $2; exit}')"
  minos="$("$OTOOL" -l "$lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*minos /{print $2; exit}')"
  if ! _platform_matches "$platform"; then
    log_error "Libmpv platform is '${platform}', expected ${SLICE_PLATFORM_ID} (${SLICE_PLATFORM_LABEL})"
    return 1
  fi
  if [ "$minos" != "$SLICE_DEPLOYMENT" ]; then
    log_error "Libmpv minimum ${SLICE_PLATFORM_LABEL} version is '${minos}', expected ${SLICE_DEPLOYMENT}"
    return 1
  fi
  if [ "$SLICE_MOLTENVK_VERSIONED" -eq 1 ]; then
    mvk_lib="${DIST_DIR}/MoltenVK.framework/Versions/A/MoltenVK"
  else
    mvk_lib="${DIST_DIR}/MoltenVK.framework/MoltenVK"
  fi
  [ -f "$mvk_lib" ] || { log_error "MoltenVK binary missing: ${mvk_lib}"; return 1; }
  mvk_archs="$(_lipo_archs "$mvk_lib")"
  if [ "$mvk_archs" != "arm64" ]; then
    log_error "MoltenVK architecture '${mvk_archs}' is not arm64"
    return 1
  fi
  mvk_platform="$("$OTOOL" -l "$mvk_lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*platform /{print $2; exit}')"
  if ! _platform_matches "$mvk_platform"; then
    log_error "MoltenVK platform is '${mvk_platform}', expected ${SLICE_PLATFORM_ID} (${SLICE_PLATFORM_LABEL})"
    return 1
  fi
  mvk_minos="$("$OTOOL" -l "$mvk_lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*minos /{print $2; exit}')"
  if [ -n "$mvk_minos" ] && ! _version_ge "$SLICE_DEPLOYMENT" "$mvk_minos"; then
    log_error "MoltenVK minimum ${SLICE_PLATFORM_LABEL} version ${mvk_minos} is newer than target ${SLICE_DEPLOYMENT}"
    return 1
  fi
  log_info "check arch/platform/min OS: OK (Libmpv arm64, platform ${platform}, minos ${minos}; MoltenVK arm64, platform ${mvk_platform}, minos ${mvk_minos:-unknown})"
}

check_no_build_paths() {
  local lib="$1"
  local strings_file="${DEP_BUILD_ROOT}/libmpv.strings"
  local forbidden
  local failures=0
  mkdir -p "$DEP_BUILD_ROOT"
  strings -a "$lib" > "$strings_file"
  for forbidden in "$REPO_ROOT" "$BUILD_DIR" "$SRC_DIR" "$DEP_BUILD_ROOT" "$DEP_PREFIX" "$HOME" "/Users/" "/home/" "/opt/homebrew/" "/var/folders/"; do
    [ -n "$forbidden" ] || continue
    if grep -Fq -- "$forbidden" "$strings_file"; then
      log_error "Libmpv contains build-machine path: ${forbidden}"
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

# Fail if a library still has local symbols or if its exports differ from the
# list taken from the unstripped library.
check_stripped() {
  local name="$1"
  local lib="$2"
  local expected="$3"
  local table locals actual
  table="$("$NM" -m "$lib")" || { log_error "cannot read symbols of ${name}"; return 1; }
  locals="$(printf '%s\n' "$table" | grep -c 'non-external' || true)"
  if [ "$locals" -ne 0 ]; then
    log_error "${name} still has ${locals} local symbols"
    return 1
  fi
  actual="$(list_exports "$lib")" || { log_error "cannot list exports of ${name}"; return 1; }
  if [ "$actual" != "$expected" ]; then
    log_error "${name} exports changed while stripping:"
    diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | head -n 20 >&2 || true
    return 1
  fi
  log_info "check stripped ${name}: OK (no local symbols, exports unchanged)"
}

check_libmpv_stripped() {
  local lib="$1"
  local expected
  expected="$(cat "${DEP_BUILD_ROOT}/libmpv.exports.unstripped")" || return 1
  check_stripped Libmpv "$lib" "$expected"
}

# Compare MoltenVK with the binary in the official release. The UUID has to stay
# the same so that the official binary can symbolicate crash reports.
check_moltenvk_stripped() {
  local official="${SRC_DIR}/moltenvk-all/MoltenVK/${SLICE_MOLTENVK_REL}/MoltenVK"
  local lib="${DIST_DIR}/MoltenVK.framework/MoltenVK"
  local expected official_uuid uuid
  if [ "$SLICE_MOLTENVK_VERSIONED" -eq 1 ]; then
    official="${SRC_DIR}/moltenvk-all/MoltenVK/${SLICE_MOLTENVK_REL}/Versions/A/MoltenVK"
    lib="${DIST_DIR}/MoltenVK.framework/Versions/A/MoltenVK"
  fi
  expected="$(list_exports "$official")" || { log_error "cannot list exports of ${official}"; return 1; }
  official_uuid="$("$DWARFDUMP" --arch arm64 --uuid "$official" | awk '{ print $2 }')"
  uuid="$("$DWARFDUMP" --arch arm64 --uuid "$lib" | awk '{ print $2 }')"
  if [ -z "$uuid" ] || [ "$uuid" != "$official_uuid" ]; then
    log_error "MoltenVK UUID '${uuid}' does not match the official binary '${official_uuid}'"
    return 1
  fi
  check_stripped MoltenVK "$lib" "$expected"
}

check_license() {
  local lib="$1"
  "${REPO_ROOT}/scripts/check-license.sh" \
    --ffmpeg-build "${DEP_BUILD_ROOT}/ffmpeg" \
    --mpv-build "${DEP_BUILD_ROOT}/mpv" \
    --lib "$lib"
}

setup_moltenvk

_dep_run_parallel build_dav1d build_freetype build_fribidi build_harfbuzz \
  build_libunibreak build_xxhash build_glslang build_spirv_cross
_dep_run_parallel build_libass build_libplacebo build_ffmpeg
build_frames
build_mpv
if ! awk '/^build libmpv[^ ]*\.dylib:/{inblock=1} inblock{print} inblock && /^$/{exit}' "${DEP_BUILD_ROOT}/mpv/build.ninja" | grep -Fq -- "-exported_symbols_list"; then
  die "mpv build.ninja libmpv link rule does not include exported_symbols_list"
fi
if [ "$SLICE_OS" = "ios" ]; then
  if grep -Eq 'osdep_subprocess(-posix|-dummy)?\.c\.o' "${DEP_BUILD_ROOT}/mpv/build.ninja"; then
    die "mpv build still compiles subprocess sources on iOS"
  fi
  if ! grep -Eq '^#define HAVE_SUBPROCESS 0' "${DEP_BUILD_ROOT}/mpv/config.h"; then
    die "mpv config.h does not have HAVE_SUBPROCESS 0 on iOS"
  fi
fi
if [ "$SLICE_OS" = "ios" ] && grep -Eq 'audio_out_ao_coreaudio(\.c|_exclusive\.c|_properties\.c)\.o' "${DEP_BUILD_ROOT}/mpv/build.ninja"; then
  die "mpv build still compiles CoreAudio HAL output on iOS"
fi

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
package_libmpv

LIBMPV_BIN="${DIST_DIR}/Libmpv.framework/Versions/A/Libmpv"
if [ "$SLICE_OS" = "ios" ]; then
  LIBMPV_BIN="${DIST_DIR}/Libmpv.framework/Libmpv"
fi
log_info "verifying ${LIBMPV_BIN}"
failures=0
for check in check_exports check_undefined_symbols check_dependencies check_weak_hvf check_ios_disabled_features check_arch_and_minos check_no_build_paths check_license check_libmpv_stripped check_moltenvk_stripped; do
  if ! "$check" "$LIBMPV_BIN"; then
    failures=$((failures + 1))
  fi
done
if ! "${REPO_ROOT}/tests/apple/check-privacy.sh" "$DIST_DIR"; then
  failures=$((failures + 1))
fi
if [ "$failures" -ne 0 ]; then
  die "artifact verification failed with ${failures} failure(s)"
fi

log_info "slice ${SLICE} ready in ${DIST_DIR} in $((SECONDS - BUILD_START))s"
