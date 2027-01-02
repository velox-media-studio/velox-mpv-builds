#!/usr/bin/env bash
# Recipes and pkg-config setup only Linux needs. Source after deps.sh.

set -euo pipefail

_deps_linux_script_sha() {
  sha256_file "${BASH_SOURCE[0]}"
}

# Put the .pc files of the named system packages, and of everything they
# require, into DEP_PC_DIR. Builds only search DEP_PREFIX and DEP_PC_DIR, so
# no other system library can slip into libmpv.
link_system_pc() {
  local queue="$*" name dir requires seen=" "
  mkdir -p "$DEP_PC_DIR"
  while [ -n "$queue" ]; do
    name="${queue%% *}"
    case "$queue" in
      *' '*) queue="${queue#* }" ;;
      *) queue="" ;;
    esac
    [ -n "$name" ] || continue
    case "$seen" in
      *" ${name} "*) continue ;;
    esac
    seen="${seen}${name} "
    dir="$(pkg-config --variable=pcfiledir "$name")" || die "system package not found: ${name}"
    ln -sf "${dir}/${name}.pc" "${DEP_PC_DIR}/${name}.pc"
    requires="$({ pkg-config --print-requires "$name"; pkg-config --print-requires-private "$name"; } | awk '{ print $1 }' | tr '\n' ' ')"
    queue="${queue} ${requires}"
  done
}

build_zlib() {
  local start=$SECONDS
  local name="zlib"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local key
  key="$(_dep_key "$name" "$name" "$(_deps_linux_script_sha)")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libz.a" "${DEP_PREFIX}/lib/pkgconfig/zlib.pc"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$build" "$src/configure" --static "--prefix=${DEP_PREFIX}" || return 1
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$build" make -j "$jobs" || return 1
  _dep_run "$log" "$build" make install || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

# Headers, registry and a vulkan.pc that names the system loader.
install_vulkan_headers() {
  local src="${SRC_DIR}/vulkan-headers"
  local header="${src}/include/vulkan/vulkan_core.h"
  [ -f "$header" ] || die "Vulkan headers not found: ${header}"
  local patch majmin loader
  patch="$(sed -n 's/^#define VK_HEADER_VERSION \([0-9][0-9]*\).*/\1/p' "$header" | head -n 1)"
  majmin="$(sed -nE 's/^#define VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION\(0, ([0-9]+), ([0-9]+), VK_HEADER_VERSION\).*/\1.\2/p' "$header" | head -n 1)"
  [ -n "$patch" ] && [ -n "$majmin" ] || die "cannot parse Vulkan header version from ${header}"
  loader="/usr/lib/$("$CC" -dumpmachine)/libvulkan.so.1"
  [ -e "$loader" ] || die "Vulkan loader not found: ${loader}"
  mkdir -p "${DEP_PREFIX}/include" "${DEP_PREFIX}/share/vulkan/registry" "${DEP_PREFIX}/lib/pkgconfig"
  cp -R "${src}/include/vulkan" "${src}/include/vk_video" "${DEP_PREFIX}/include/"
  cp "${src}/registry/vk.xml" "${DEP_PREFIX}/share/vulkan/registry/"
  cat > "${DEP_PREFIX}/lib/pkgconfig/vulkan.pc" <<PC
includedir=${DEP_PREFIX}/include

Name: Vulkan
Description: Vulkan headers and the system loader
Version: ${majmin}.${patch}
Cflags: -I\${includedir}
Libs: ${loader}
PC
}

# Header-only: FFmpeg and mpv load the NVIDIA driver libraries at run time.
install_nv_codec_headers() {
  local log
  log="$(_dep_log_path nv-codec-headers)"
  : > "$log"
  _dep_run "$log" "${SRC_DIR}/nv-codec-headers" make "PREFIX=${DEP_PREFIX}" install || return 1
}

# Protocol XML files, read when mpv is built. Nothing of them is linked.
install_wayland_protocols() {
  local build="${DEP_BUILD_ROOT}/wayland-protocols"
  local log
  log="$(_dep_log_path wayland-protocols)"
  : > "$log"
  _dep_meson_configure "$log" "${SRC_DIR}/wayland-protocols" "$build" -Dtests=false || return 1
  _dep_meson_build "$log" "$build" || return 1
}
