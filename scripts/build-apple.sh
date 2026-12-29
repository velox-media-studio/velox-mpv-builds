#!/usr/bin/env bash
# Build Apple slices of libmpv.
# Compatible with macOS bash 3.2.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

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
  macos-arm64     build Libmpv.framework and MoltenVK.framework
  ios-arm64       not implemented yet
  iossim-arm64    not implemented yet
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

case "$SLICE" in
  macos-arm64)
    ;;
  ios-arm64|iossim-arm64)
    log_error "slice ${SLICE}: not implemented yet"
    exit 2
    ;;
  '')
    usage >&2
    die "--slice is required"
    ;;
  *)
    die "unsupported slice: ${SLICE}"
    ;;
esac

log_info "building slice ${SLICE}"

require_cmd awk cp df find grep head lipo ln mkdir nm otool sed strings tail xcrun codesign install_name_tool
require_cmd meson cmake make pkg-config python3

if [ "$(uname -m)" != "arm64" ]; then
  die "slice macos-arm64 requires an arm64 build host"
fi

require_free_space "$BUILD_DIR"

SLICE_BUILD_DIR="${BUILD_DIR}/apple/${SLICE}"
DEP_PREFIX="${SLICE_BUILD_DIR}/prefix"
DEP_BUILD_ROOT="${SLICE_BUILD_DIR}/deps"
DIST_ROOT="${VELOX_DIST_ROOT:-${REPO_ROOT}/dist}"
DIST_DIR="${DIST_ROOT}/${SLICE}"

[ -d "${SRC_DIR}/mpv" ] || die "source tree missing: ${SRC_DIR}/mpv (run scripts/fetch-sources.sh --platform apple first)"
for name in dav1d freetype fribidi harfbuzz libunibreak libass glslang libplacebo ffmpeg mpv moltenvk-macos; do
  [ -d "${SRC_DIR}/${name}" ] || die "source tree missing: ${SRC_DIR}/${name} (run scripts/fetch-sources.sh --platform apple first)"
done

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
CC="$(xcrun --find clang)"
CXX="$(xcrun --find clang++)"
AR="$(xcrun --find ar)"
RANLIB="$(xcrun --find ranlib)"
NM="$(xcrun --find nm)"
STRIP="$(xcrun --find strip)"
export SDKROOT CC CXX AR RANLIB NM STRIP

DEP_PLATFORM="apple"
DEP_FONT_BACKEND="coretext"
DEP_MESON_CROSS=""
DEP_HOST=""
DEP_CFLAGS="-arch arm64 -mmacosx-version-min=${MACOS_MIN_VERSION} -isysroot ${SDKROOT} -O2"
DEP_LDFLAGS="-arch arm64 -mmacosx-version-min=${MACOS_MIN_VERSION} -isysroot ${SDKROOT} -lc++"
DEP_CMAKE_ARGS=(
  "-DCMAKE_OSX_ARCHITECTURES=arm64"
  "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_MIN_VERSION}"
  "-DCMAKE_OSX_SYSROOT=${SDKROOT}"
)
DEP_FFMPEG_ARGS=(--target-os=darwin --arch=arm64)
DEP_MPV_SECTIONS=(common apple apple-macos)
DEP_MPV_LINK_ARGS=("-Wl,-rpath,@loader_path/../../.." -Xlinker -exported_symbols_list -Xlinker "${CONFIG_DIR}/libmpv.exports")
DEP_MPV_OBJC_LINK_ARGS=("${DEP_MPV_LINK_ARGS[@]}")
DEP_PLACEBO_OPENGL="disabled"

# shellcheck source=scripts/lib/deps.sh
. "${REPO_ROOT}/scripts/lib/deps.sh"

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

setup_moltenvk() {
  local mvk_root="${SRC_DIR}/moltenvk-macos/MoltenVK"
  local fw_src="${mvk_root}/dynamic/MoltenVK.xcframework/macos-arm64_x86_64/MoltenVK.framework"
  local header="${mvk_root}/include/vulkan/vulkan_core.h"
  local include_root="${mvk_root}/include"
  local vk_version
  [ -f "${fw_src}/Versions/A/MoltenVK" ] || die "MoltenVK dynamic framework not found under ${fw_src}"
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

  mkdir -p "${DEP_PREFIX}/frameworks" "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib/pkgconfig"
  rm -rf "${DEP_PREFIX}/frameworks/MoltenVK.framework"
  cp -RP "$fw_src" "${DEP_PREFIX}/frameworks/MoltenVK.framework"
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
  log_info "MoltenVK: Vulkan headers ${vk_version}"
  _dep_export_env
  pkg-config --modversion vulkan >/dev/null || die "generated vulkan.pc is not usable"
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
  mkdir -p "${fw}/Versions/A/Headers/mpv" "${fw}/Versions/A/Modules" "${fw}/Versions/A/Resources"
  cp "$mpv_lib" "${fw}/Versions/A/Libmpv"
  chmod 755 "${fw}/Versions/A/Libmpv"
  cp "${SRC_DIR}/mpv/include/mpv/"*.h "${fw}/Versions/A/Headers/mpv/"

  cat > "${fw}/Versions/A/Modules/module.modulemap" <<'MODULEMAP'
framework module Libmpv {
  header "mpv/client.h"
  header "mpv/render.h"
  header "mpv/render_d3d11.h"
  header "mpv/render_gl.h"
  header "mpv/stream_cb.h"
  export *
}
MODULEMAP

  cat > "${fw}/Versions/A/Resources/Info.plist" <<PLIST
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
</dict>
</plist>
PLIST

  ln -s A "${fw}/Versions/Current"
  ln -s Versions/Current/Libmpv "${fw}/Libmpv"
  ln -s Versions/Current/Headers "${fw}/Headers"
  ln -s Versions/Current/Modules "${fw}/Modules"
  ln -s Versions/Current/Resources "${fw}/Resources"

  install_name_tool -id "@rpath/Libmpv.framework/Versions/A/Libmpv" "${fw}/Versions/A/Libmpv"
  codesign --force --sign - "$fw"

  cp -RP "${DEP_PREFIX}/frameworks/MoltenVK.framework" "${DIST_DIR}/MoltenVK.framework"
  codesign --force --sign - "${DIST_DIR}/MoltenVK.framework"
  log_info "packaged ${fw}"
}

check_exports() {
  local lib="$1"
  local bad=""
  local count=0
  local sym
  while IFS= read -r sym; do
    [ -n "$sym" ] || continue
    count=$((count + 1))
    case "$sym" in
      _mpv_*) ;;
      *) bad="${bad}${sym}"$'\n' ;;
    esac
  done < <(xcrun dyld_info -exports "$lib" | awk '$1 ~ /^0x[0-9a-fA-F]+$/ { print $2 }')
  if [ "$count" -eq 0 ]; then
    log_error "no exported symbols found in ${lib}"
    return 1
  fi
  if [ -n "$bad" ]; then
    log_error "unexpected exported symbols in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  log_info "check exports: OK (${count} symbols, all _mpv_*)"
}

check_dependencies() {
  local lib="$1"
  local bad=""
  local dep
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    if [ "$dep" = "@rpath/Libmpv.framework/Versions/A/Libmpv" ]; then
      continue
    fi
    case "$dep" in
      /System/Library/*|/usr/lib/*|@rpath/MoltenVK.framework/*) ;;
      *) bad="${bad}${dep}"$'\n' ;;
    esac
  done < <(otool -L "$lib" | awk 'NR > 1 { print $1 }')
  if [ -n "$bad" ]; then
    log_error "unexpected dynamic dependencies in ${lib}:"
    printf '%s' "$bad" >&2
    return 1
  fi
  if ! otool -L "$lib" | grep -Fq '@rpath/MoltenVK.framework/'; then
    log_error "${lib} does not link @rpath/MoltenVK.framework"
    return 1
  fi
  log_info "check dynamic dependencies: OK"
}

check_arch_and_minos() {
  local lib="$1"
  local archs minos mvk_lib mvk_archs mvk_minos
  archs="$(lipo -archs "$lib")"
  if [ "$archs" != "arm64" ]; then
    log_error "Libmpv architecture is '${archs}', expected arm64"
    return 1
  fi
  minos="$(otool -l "$lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*minos /{print $2; exit}')"
  if [ -z "$minos" ] || ! _version_ge "$minos" "$MACOS_MIN_VERSION" || ! _version_ge "$MACOS_MIN_VERSION" "$minos"; then
    log_error "Libmpv minimum macOS version is '${minos}', expected ${MACOS_MIN_VERSION}"
    return 1
  fi
  mvk_lib="${DIST_DIR}/MoltenVK.framework/Versions/A/MoltenVK"
  [ -f "$mvk_lib" ] || { log_error "MoltenVK binary missing: ${mvk_lib}"; return 1; }
  mvk_archs="$(lipo -archs "$mvk_lib")"
  case " ${mvk_archs} " in
    *" arm64 "*) ;;
    *) log_error "MoltenVK architecture '${mvk_archs}' does not contain arm64"; return 1 ;;
  esac
  mvk_minos="$(otool -l "$mvk_lib" | awk '/cmd LC_BUILD_VERSION/{f=1} f && /^[[:space:]]*minos /{print $2; exit}')"
  if [ -n "$mvk_minos" ] && ! _version_ge "$MACOS_MIN_VERSION" "$mvk_minos"; then
    log_error "MoltenVK minimum macOS version ${mvk_minos} is newer than target ${MACOS_MIN_VERSION}"
    return 1
  fi
  log_info "check arch/min OS: OK (Libmpv arm64, minos ${minos}; MoltenVK ${mvk_archs}, minos ${mvk_minos:-unknown})"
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

check_license() {
  local lib="$1"
  "${REPO_ROOT}/scripts/check-license.sh" \
    --ffmpeg-build "${DEP_BUILD_ROOT}/ffmpeg" \
    --mpv-build "${DEP_BUILD_ROOT}/mpv" \
    --lib "$lib"
}

setup_moltenvk

build_dav1d
build_freetype
build_fribidi
build_harfbuzz
build_libunibreak
build_libass
build_glslang
build_libplacebo
build_ffmpeg
build_mpv
if ! awk '/^build libmpv[^ ]*\.dylib:/{inblock=1} inblock{print} inblock && /^$/{exit}' "${DEP_BUILD_ROOT}/mpv/build.ninja" | grep -Fq -- "-exported_symbols_list"; then
  die "mpv build.ninja libmpv link rule does not include exported_symbols_list"
fi

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
package_libmpv

LIBMPV_BIN="${DIST_DIR}/Libmpv.framework/Versions/A/Libmpv"
log_info "verifying ${LIBMPV_BIN}"
failures=0
for check in check_exports check_dependencies check_arch_and_minos check_no_build_paths check_license; do
  if ! "$check" "$LIBMPV_BIN"; then
    failures=$((failures + 1))
  fi
done
if [ "$failures" -ne 0 ]; then
  die "artifact verification failed with ${failures} failure(s)"
fi

log_info "slice ${SLICE} ready in ${DIST_DIR}"
