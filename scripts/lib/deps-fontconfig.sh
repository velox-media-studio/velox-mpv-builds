#!/usr/bin/env bash
# Platform-neutral build recipes for expat and fontconfig.
# Compatible with macOS bash 3.2 and modern bash on Linux.
#
# Expects the same DEP_* interface as scripts/lib/deps.sh and is sourced after
# that file by platform build scripts.

set -euo pipefail

_deps_fc_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_deps_fc_dir}/common.sh"
if ! declare -F _dep_require_toolchain >/dev/null 2>&1; then
  # shellcheck source=scripts/lib/deps.sh
  . "${_deps_fc_dir}/deps.sh"
fi
unset _deps_fc_dir

_deps_fontconfig_script_sha() {
  sha256_file "${BASH_SOURCE[0]}"
}

build_expat() {
  local start=$SECONDS
  local name="expat"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(
    -DCMAKE_BUILD_TYPE=Release
    "-DCMAKE_INSTALL_PREFIX=${DEP_PREFIX}"
    -DCMAKE_INSTALL_LIBDIR=lib
    -DCMAKE_INSTALL_INCLUDEDIR=include
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    -DBUILD_SHARED_LIBS=OFF
    -DEXPAT_SHARED_LIBS=OFF
    -DEXPAT_BUILD_TOOLS=OFF
    -DEXPAT_BUILD_EXAMPLES=OFF
    -DEXPAT_BUILD_TESTS=OFF
    -DEXPAT_BUILD_DOCS=OFF
    -DEXPAT_BUILD_FUZZERS=OFF
    -DEXPAT_BUILD_PKGCONFIG=ON
    -DEXPAT_CONTEXT_BYTES=1024
  )
  opts+=(${DEP_CMAKE_ARGS[@]+"${DEP_CMAKE_ARGS[@]}"})
  local extra
  extra="$(_dep_join_args "${opts[@]}" "$(_deps_fontconfig_script_sha)")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libexpat.a" "${DEP_PREFIX}/include/expat.h" \
    "${DEP_PREFIX}/lib/pkgconfig/expat.pc"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$DEP_BUILD_ROOT" cmake -S "$src" -B "$build" "${opts[@]}" || return 1
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$DEP_BUILD_ROOT" cmake --build "$build" --parallel "$jobs" || return 1
  _dep_run "$log" "$DEP_BUILD_ROOT" cmake --install "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_fontconfig() {
  local start=$SECONDS
  local name="fontconfig"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(
    -Ddoc=disabled
    -Dnls=disabled
    -Dtests=disabled
    -Dtests-external-fonts=disabled
    -Dtools=disabled
    -Dcache-build=disabled
    -Diconv=disabled
    -Dfontations=disabled
    -Dxml-backend=expat
    -Dbaseconfig-dir=/etc/fonts
    -Dconfig-dir=/etc/fonts/conf.d
    -Dcache-dir=/var/cache/fontconfig
    -Dtemplate-dir=/usr/share/fontconfig/conf.avail
    -Dxml-dir=/usr/share/xml/fontconfig
  )
  local extra
  extra="$(_dep_join_args "${opts[@]}" "$(_deps_fontconfig_script_sha)")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libfontconfig.a" \
    "${DEP_PREFIX}/include/fontconfig/fontconfig.h" \
    "${DEP_PREFIX}/lib/pkgconfig/fontconfig.pc"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}
