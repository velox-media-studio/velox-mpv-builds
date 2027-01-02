#!/usr/bin/env bash
# Shared static-dependency build recipes for every platform.
# Compatible with macOS bash 3.2 and modern bash on Linux.
#
# Caller-provided inputs (canonical names are part of the interface):
#   DEP_PREFIX          installation prefix
#   DEP_BUILD_ROOT      build/log/stamp root
#   DEP_PLATFORM        one of VELOX_PLATFORMS (selects FFmpeg sections)
#   DEP_FONT_BACKEND    coretext, fontconfig or directwrite
#   DEP_MESON_CROSS     meson cross file, empty for native builds
#   DEP_CMAKE_ARGS      array of extra CMake arguments
#   DEP_FFMPEG_ARGS     array of extra FFmpeg configure arguments
#   DEP_MPV_SECTIONS    array of config/mpv-options.txt sections
#   DEP_HOST            autotools host triplet, empty for native builds
#   DEP_CFLAGS          compiler flags for the target
#   DEP_LDFLAGS         linker flags for the target final link
#   CC CXX AR RANLIB NM STRIP
#
# Optional inputs:
#   DEP_PC_DIR              extra directory with platform-generated .pc files
#   DEP_PLACEBO_OPENGL      enabled or disabled (default: disabled)
#   DEP_PLACEBO_METAL       enabled or disabled (default: disabled); needs the
#                           libplacebo Metal patch and build_spirv_cross
#   DEP_PLACEBO_VULKAN      enabled or disabled (default: enabled)
#   DEP_PLACEBO_D3D11       enabled or disabled (default: disabled); needs
#                           shaderc and SPIRV-Cross with HLSL
#   DEP_PLACEBO_SPIRV       glslang (default) or shaderc
#   DEP_SPIRV_CROSS_HLSL    ON or OFF (default: OFF)
#   DEP_LIBASS_ASM          enabled or disabled (default: enabled)
#   DEP_MPV_LINK_ARGS       array of extra link arguments for libmpv
#   DEP_MPV_EXTRA_KEY       extra string included in the mpv build cache key
#   DEP_MPV_OBJC_LINK_ARGS  array of extra Objective-C linker arguments for
#                           libmpv (macOS targets containing Objective-C code)

set -euo pipefail

_deps_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_deps_lib_dir}/common.sh"
# shellcheck source=scripts/lib/ffmpeg.sh
. "${_deps_lib_dir}/ffmpeg.sh"
unset _deps_lib_dir

_dep_sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{ print $1 }'
  else
    sha256sum | awk '{ print $1 }'
  fi
}

_dep_jobs() {
  local jobs
  if [ -n "${VELOX_JOBS:-}" ]; then
    jobs="$VELOX_JOBS"
  else
    jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  fi
  case "$jobs" in
    ''|*[!0-9]*) jobs=4 ;;
  esac
  if [ "$jobs" -gt 16 ]; then
    jobs=16
  fi
  if [ "$jobs" -lt 1 ]; then
    jobs=1
  fi
  printf '%s\n' "$jobs"
}

# Run independent dependency builder functions concurrently in one wave.
# Divides CPU jobs across the wave to avoid oversubscription while overlapping
# single-threaded configure/cmake phases. Compatible with macOS bash 3.2.
_dep_run_parallel() {
  local count="$#"
  [ "$count" -gt 0 ] || return 0
  if [ "$count" -eq 1 ]; then
    "$1"
    return $?
  fi
  _dep_require_toolchain
  _dep_export_env
  local total per_job
  total="$(_dep_jobs)"
  per_job=$((total / count))
  if [ "$per_job" -lt 2 ]; then
    per_job=2
  fi
  local -a pids
  pids=()
  local fn
  for fn in "$@"; do
    (
      VELOX_JOBS="$per_job" "$fn"
    ) &
    pids+=("$!")
  done
  local failed=0 pid
  for pid in "${pids[@]}"; do
    if ! wait "$pid"; then
      failed=1
    fi
  done
  return "$failed"
}

_dep_require_toolchain() {
  local var
  for var in DEP_PREFIX DEP_BUILD_ROOT DEP_PLATFORM DEP_FONT_BACKEND; do
    if [ -z "${!var:-}" ]; then
      die "${var} must be set before calling dependency builders"
    fi
  done
  require_cmd "$CC" "$CXX" "$AR" "$RANLIB" "$NM" "$STRIP" meson cmake make pkg-config
  mkdir -p "$DEP_PREFIX" "$DEP_BUILD_ROOT" "${DEP_BUILD_ROOT}/logs" "${DEP_BUILD_ROOT}/.stamps"
}

_dep_prefix_map_flags() {
  local flags=""
  local path
  for path in "$SRC_DIR" "$DEP_BUILD_ROOT" "$DEP_PREFIX" "$BUILD_DIR" "$REPO_ROOT" "$HOME"; do
    if [ -n "$path" ]; then
      flags="${flags} -ffile-prefix-map=${path}=."
    fi
  done
  if [ -n "${TMP_DIR:-}" ]; then
    flags="${flags} -ffile-prefix-map=${TMP_DIR}=tmp"
  fi
  printf '%s\n' "$flags"
}

_dep_write_cxx_wrapper() {
  local real_cxx="$1"
  local wrapper_dir="${DEP_BUILD_ROOT}/toolchain"
  local wrapper="${wrapper_dir}/cxx"
  mkdir -p "$wrapper_dir"
  python3 - "$wrapper" "$real_cxx" "${DEP_PREFIX}/lib" <<'PY'
import os
import shlex
import sys
import tempfile

wrapper, real_cxx, libdir = sys.argv[1], sys.argv[2], sys.argv[3]
text = f"""#!/bin/sh
set -eu
search=0
for arg in "$@"; do
  case "$arg" in
    --print-search-dirs|-print-search-dirs) search=1 ;;
  esac
done
if [ "$search" -eq 1 ]; then
  out=$({shlex.quote(real_cxx)} "$@")
  printf '%s\\n' "$out" | awk -v extra={shlex.quote(libdir)} '/^libraries:/ {{ print $0 ":" extra; next }} {{ print }}'
  exit 0
fi
exec {shlex.quote(real_cxx)} "$@"
"""
if os.path.exists(wrapper):
    try:
        with open(wrapper, "r", encoding="utf-8") as existing:
            if existing.read() == text:
                sys.exit(0)
    except OSError:
        pass
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(wrapper), prefix=".cxx.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chmod(tmp, 0o755)
    os.replace(tmp, wrapper)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
  printf '%s\n' "$wrapper"
}

_dep_export_env() {
  local pcdirs
  pcdirs="${DEP_PREFIX}/lib/pkgconfig:${DEP_PREFIX}/share/pkgconfig"
  if [ -n "${DEP_PC_DIR:-}" ]; then
    pcdirs="${pcdirs}:${DEP_PC_DIR}"
  fi
  export PKG_CONFIG_LIBDIR="$pcdirs"
  unset PKG_CONFIG_PATH || true
  if [ -z "${_DEP_REAL_CXX:-}" ]; then
    _DEP_REAL_CXX="$CXX"
  fi
  CXX="$(_dep_write_cxx_wrapper "$_DEP_REAL_CXX")"
  export CC CXX AR RANLIB NM STRIP
  if [ -z "${_DEP_ENV_READY:-}" ]; then
    _DEP_MAP_CFLAGS=""
    if printf 'int velox_check;\n' | "$CC" -x c -c -ffile-prefix-map=/tmp/x=/tmp/y -o /dev/null - >/dev/null 2>&1; then
      _DEP_MAP_CFLAGS="$(_dep_prefix_map_flags)"
    fi
    _DEP_ENV_READY=1
  fi
  local cxx_extra=""
  case " ${DEP_CFLAGS:-} " in
    *" -fvisibility=hidden "*) cxx_extra=" -fvisibility-inlines-hidden" ;;
  esac
  export CFLAGS="${DEP_CFLAGS:-} -I${DEP_PREFIX}/include${_DEP_MAP_CFLAGS} -fPIC"
  export CXXFLAGS="${DEP_CFLAGS:-}${cxx_extra} -I${DEP_PREFIX}/include${_DEP_MAP_CFLAGS} -fPIC"
  export OBJCFLAGS="${DEP_CFLAGS:-} -I${DEP_PREFIX}/include${_DEP_MAP_CFLAGS}"
  export LDFLAGS="${DEP_LDFLAGS:-} -L${DEP_PREFIX}/lib"
  export CPPFLAGS=""
  export CPATH="${DEP_PREFIX}/include"
  export LIBRARY_PATH="${DEP_PREFIX}/lib"
  export CMAKE_PREFIX_PATH="$DEP_PREFIX"
  export MESON_FORCE_BACKTRACE=1
}

_dep_key() {
  local name="$1"
  local srcname="$2"
  shift 2
  local marker="${SRC_DIR}/${srcname}/.velox-source"
  local script="${BASH_SOURCE[0]}"
  local cc_version=""
  local cxx_version=""
  cc_version="$("$CC" --version 2>/dev/null | head -n 1 || true)"
  cxx_version="$("$CXX" --version 2>/dev/null | head -n 1 || true)"
  {
    printf 'name=%s\n' "$name"
    printf 'script_sha=%s\n' "$(sha256_file "$script")"
    printf 'platform=%s\n' "${DEP_PLATFORM:-}"
    printf 'font=%s\n' "${DEP_FONT_BACKEND:-}"
    printf 'cflags=%s\n' "${DEP_CFLAGS:-}"
    printf 'ldflags=%s\n' "${DEP_LDFLAGS:-}"
    printf 'cc=%s|%s\n' "${CC:-}" "$cc_version"
    printf 'cxx=%s|%s\n' "${CXX:-}" "$cxx_version"
    printf 'ar=%s ranlib=%s nm=%s strip=%s\n' "${AR:-}" "${RANLIB:-}" "${NM:-}" "${STRIP:-}"
    printf 'prefix=%s build_root=%s\n' "${DEP_PREFIX:-}" "${DEP_BUILD_ROOT:-}"
    if [ -f "$marker" ]; then
      printf 'source='
      cat "$marker"
      printf '\n'
    fi
    if [ -f "${SRC_DIR}/${srcname}/.velox-patches" ]; then
      printf 'patches='
      cat "${SRC_DIR}/${srcname}/.velox-patches"
      printf '\n'
    fi
    if [ -n "${DEP_MESON_CROSS:-}" ] && [ -f "$DEP_MESON_CROSS" ]; then
      printf 'cross='
      cat "$DEP_MESON_CROSS" | _dep_sha256_stdin
      printf '\n'
    fi
    printf 'extra=%s\n' "$*"
  } | _dep_sha256_stdin
}

_dep_is_current() {
  local name="$1"
  local key="$2"
  shift 2
  local stamp="${DEP_BUILD_ROOT}/.stamps/${name}"
  local expected
  local path
  [ -f "$stamp" ] || return 1
  expected="$(cat "$stamp")"
  [ "$expected" = "$key" ] || return 1
  for path in "$@"; do
    [ -e "$path" ] || return 1
  done
  return 0
}

_dep_mark() {
  local name="$1"
  local key="$2"
  mkdir -p "${DEP_BUILD_ROOT}/.stamps"
  printf '%s\n' "$key" > "${DEP_BUILD_ROOT}/.stamps/${name}"
}

_dep_log_path() {
  printf '%s/logs/%s.log\n' "$DEP_BUILD_ROOT" "$1"
}

_dep_run() {
  local log="$1"
  local dir="$2"
  shift 2
  local status=0
  printf '+ (cd %s) %s\n' "$dir" "$*" >> "$log"
  ( cd "$dir" && "$@" ) >> "$log" 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    log_error "command failed (exit ${status}): $*"
    log_error "last 80 lines of ${log}:"
    tail -n 80 "$log" >&2 || true
    return "$status"
  fi
}

_dep_reset_build_dir() {
  local build="$1"
  rm -rf "$build"
  mkdir -p "$build"
}

_dep_meson_configure() {
  local log="$1"
  local src="$2"
  local build="$3"
  shift 3
  local -a args
  args=(setup "$build" "$src" \
    --prefix="$DEP_PREFIX" \
    --libdir=lib \
    --buildtype=release \
    --wrap-mode=nodownload \
    --default-library=static \
    -Db_staticpic=true)
  if [ -n "${DEP_MESON_CROSS:-}" ]; then
    args+=(--cross-file "$DEP_MESON_CROSS")
  fi
  args+=("$@")
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$DEP_BUILD_ROOT" meson "${args[@]}" || return 1
}

_dep_meson_build() {
  local log="$1"
  local build="$2"
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$DEP_BUILD_ROOT" meson compile -C "$build" -j "$jobs" || return 1
  _dep_run "$log" "$DEP_BUILD_ROOT" meson install -C "$build" --no-rebuild || return 1
}

_dep_join_args() {
  local -a values
  values=()
  while [ "$#" -gt 0 ]; do
    values+=("$1")
    shift
  done
  local IFS=$'\n'
  printf '%s' "${values[*]:-}"
}

build_dav1d() {
  local start=$SECONDS
  local name="dav1d"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-Denable_tools=false -Denable_tests=false -Denable_examples=false -Denable_docs=false)
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libdav1d.a" "${DEP_PREFIX}/lib/pkgconfig/dav1d.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_freetype() {
  local start=$SECONDS
  local name="freetype"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-Dbrotli=disabled -Dbzip2=disabled -Dpng=disabled -Dharfbuzz=disabled
        -Dtests=disabled -Dzlib=disabled -Dmmap=enabled)
  # Apple's system fonts such as PingFang store outlines in the 'hvgl' table,
  # which FreeType reads through the system's libhvf.
  if [ "${DEP_PLATFORM}" = "apple" ]; then
    # libhvf is a system library with no static form, which the iOS cross
    # file's prefer_static would ask for.
    opts+=(-Dhvf=enabled -Dprefer_static=false)
  else
    opts+=(-Dhvf=disabled)
  fi
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libfreetype.a" "${DEP_PREFIX}/lib/pkgconfig/freetype2.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_fribidi() {
  local start=$SECONDS
  local name="fribidi"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-Ddocs=false -Dbin=false -Dtests=false)
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libfribidi.a" "${DEP_PREFIX}/lib/pkgconfig/fribidi.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_harfbuzz() {
  local start=$SECONDS
  local name="harfbuzz"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled
        -Dpng=disabled -Dzlib=disabled -Dicu=disabled -Dgraphite2=disabled
        -Dfreetype=disabled -Dcoretext=disabled -Dfontations=disabled
        -Dharfrust=disabled -Dkbts=disabled -Dwasm=disabled
        -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dgpu_demo=disabled
        -Dsubset=disabled -Dutilities=disabled -Ddocs=disabled
        -Ddoc_tests=false -Dtests=disabled -Dintrospection=disabled
        -Dbenchmark=disabled)
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libharfbuzz.a" "${DEP_PREFIX}/lib/pkgconfig/harfbuzz.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_libunibreak() {
  local start=$SECONDS
  local name="libunibreak"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(--disable-shared --enable-static --with-pic --disable-dependency-tracking
        "--prefix=${DEP_PREFIX}" "--libdir=${DEP_PREFIX}/lib")
  if [ -n "${DEP_HOST:-}" ]; then
    opts+=("--host=${DEP_HOST}")
  fi
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libunibreak.a" "${DEP_PREFIX}/lib/pkgconfig/libunibreak.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$build" "$src/configure" "${opts[@]}" || return 1
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$build" make -j "$jobs" || return 1
  _dep_run "$log" "$build" make install || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_libass() {
  local start=$SECONDS
  local name="libass"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  local libass_asm="${DEP_LIBASS_ASM:-enabled}"
  opts=("-Dasm=${libass_asm}" -Dlibunibreak=enabled -Dtest=disabled -Dcompare=disabled
        -Dprofile=disabled -Dfuzz=disabled -Dcheckasm=disabled)
  case "${DEP_FONT_BACKEND:-}" in
    coretext)
      opts+=(-Dcoretext=enabled -Dfontconfig=disabled)
      ;;
    fontconfig)
      opts+=(-Dcoretext=disabled -Dfontconfig=enabled)
      ;;
    directwrite)
      opts+=(-Dcoretext=disabled -Dfontconfig=disabled -Ddirectwrite=enabled)
      ;;
    *)
      die "DEP_FONT_BACKEND must be coretext, fontconfig or directwrite (got '${DEP_FONT_BACKEND:-}')"
      ;;
  esac
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libass.a" "${DEP_PREFIX}/lib/pkgconfig/libass.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_glslang() {
  local start=$SECONDS
  local name="glslang"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_INSTALL_PREFIX=${DEP_PREFIX}"
        -DCMAKE_INSTALL_LIBDIR=lib
        -DCMAKE_INSTALL_INCLUDEDIR=include
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        -DBUILD_SHARED_LIBS=OFF
        -DENABLE_OPT=OFF
        -DENABLE_HLSL=OFF
        -DENABLE_GLSLANG_BINARIES=OFF
        -DGLSLANG_TESTS=OFF
        -DBUILD_TESTING=OFF
        -DBUILD_EXTERNAL=OFF
        -DGLSLANG_ENABLE_INSTALL=ON)
  opts+=(${DEP_CMAKE_ARGS[@]+"${DEP_CMAKE_ARGS[@]}"})
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libSPIRV.a" "${DEP_PREFIX}/lib/libglslang.a" \
    "${DEP_PREFIX}/include/glslang/build_info.h"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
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
  local expected
  for expected in "${DEP_PREFIX}/lib/libSPIRV.a" "${DEP_PREFIX}/lib/libglslang.a" "${DEP_PREFIX}/include/glslang/build_info.h"; do
    if [ ! -f "$expected" ]; then
      log_error "glslang install did not produce ${expected}"
      find "$DEP_PREFIX" -maxdepth 3 -type f >&2 || true
      return 1
    fi
  done
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

# Static SPIRV-Cross, which libplacebo's Metal backend uses to make MSL.
build_spirv_cross() {
  local start=$SECONDS
  local name="spirv-cross"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_INSTALL_PREFIX=${DEP_PREFIX}"
        -DCMAKE_INSTALL_LIBDIR=lib
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        -DSPIRV_CROSS_STATIC=ON
        -DSPIRV_CROSS_SHARED=OFF
        -DSPIRV_CROSS_CLI=OFF
        -DSPIRV_CROSS_ENABLE_TESTS=OFF
        -DSPIRV_CROSS_ENABLE_C_API=ON
        "-DSPIRV_CROSS_ENABLE_HLSL=${DEP_SPIRV_CROSS_HLSL:-OFF}"
        -DSPIRV_CROSS_ENABLE_CPP=OFF
        -DSPIRV_CROSS_ENABLE_REFLECT=OFF
        -DSPIRV_CROSS_ENABLE_UTIL=OFF)
  opts+=(${DEP_CMAKE_ARGS[@]+"${DEP_CMAKE_ARGS[@]}"})
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libspirv-cross-msl.a" "${DEP_PREFIX}/lib/pkgconfig/spirv-cross-c.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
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

build_xxhash() {
  local start=$SECONDS
  local name="xxhash"
  local src="${SRC_DIR}/${name}"
  _dep_require_toolchain
  _dep_export_env
  local key
  key="$(_dep_key "$name" "$name" "header-only")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/include/xxhash.h" "${DEP_PREFIX}/include/xxh3.h" \
    "${DEP_PREFIX}/lib/pkgconfig/libxxhash.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: installing headers"
  [ -f "${src}/xxhash.h" ] || die "xxhash.h missing under ${src}"
  [ -f "${src}/xxh3.h" ] || die "xxh3.h missing under ${src}"
  local ver
  ver="$(awk -F'\t' '$1 == "xxhash" { print $2; exit }' "$SOURCES_LOCK")"
  [ -n "$ver" ] || ver="0.8.4"
  mkdir -p "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib/pkgconfig"
  cp "${src}/xxhash.h" "${src}/xxh3.h" "${DEP_PREFIX}/include/"
  cat > "${DEP_PREFIX}/lib/pkgconfig/libxxhash.pc" <<PC
prefix=${DEP_PREFIX}
includedir=\${prefix}/include
Name: libxxhash
Description: Extremely fast hash algorithm (header-only for libplacebo)
Version: ${ver}
Cflags: -I\${includedir}
PC
  _dep_mark "$name" "$key"
  log_info "${name}: installed in $((SECONDS - start))s"
}

# Header-only: FFmpeg and mpv load the NVIDIA driver libraries at run time.
install_nv_codec_headers() {
  local log
  log="$(_dep_log_path nv-codec-headers)"
  : > "$log"
  _dep_run "$log" "${SRC_DIR}/nv-codec-headers" make "PREFIX=${DEP_PREFIX}" install || return 1
}

build_libplacebo() {
  local start=$SECONDS
  local name="libplacebo"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local opengl="${DEP_PLACEBO_OPENGL:-disabled}"
  local vulkan="${DEP_PLACEBO_VULKAN:-enabled}"
  local d3d11="${DEP_PLACEBO_D3D11:-disabled}"
  local glslang="enabled" shaderc="disabled"
  if [ "${DEP_PLACEBO_SPIRV:-glslang}" = "shaderc" ]; then
    glslang="disabled" shaderc="enabled"
  fi
  local -a opts
  opts=("-Dvulkan=${vulkan}" "-Dglslang=${glslang}" "-Dshaderc=${shaderc}"
        -Dlcms=disabled "-Dd3d11=${d3d11}" -Ddovi=enabled -Dlibdovi=disabled
        -Dunwind=disabled -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false
        "-Dopengl=${opengl}" -Dxxhash=enabled
        "-Dvulkan-sdk=${DEP_PREFIX}")
  # The option only exists in a tree that has the Metal patch (Apple).
  if [ "${DEP_PLACEBO_METAL:-disabled}" = "enabled" ]; then
    opts+=(-Dmetal=enabled)
  fi
  local extra
  extra="$(_dep_join_args "${opts[@]}")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libplacebo.a" "${DEP_PREFIX}/lib/pkgconfig/libplacebo.pc"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_meson_configure "$log" "$src" "$build" "${opts[@]}" || return 1
  _dep_meson_build "$log" "$build" || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

build_ffmpeg() {
  local start=$SECONDS
  local name="ffmpeg"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  if [ "$DEP_PLATFORM" = "android" ]; then
    # av_jni_set_java_vm is unannotated in FFmpeg and must remain exportable
    # through config/libmpv-android.map.
    CFLAGS="$(printf '%s\n' "$CFLAGS" | sed 's/-fvisibility=hidden//g')"
    CXXFLAGS="$(printf '%s\n' "$CXXFLAGS" | sed 's/-fvisibility=hidden//g')"
    export CFLAGS CXXFLAGS
  fi
  local -a opts
  opts=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] && opts+=("$line")
  done < <(ffmpeg_configure_args "$DEP_PLATFORM")
  opts+=(--prefix="$DEP_PREFIX" --libdir="${DEP_PREFIX}/lib")
  opts+=(${DEP_FFMPEG_ARGS[@]+"${DEP_FFMPEG_ARGS[@]}"})
  local extra
  extra="$(_dep_join_args "${opts[@]}" "$(sha256_file "$FFMPEG_COMPONENTS_FILE")" "$(sha256_file "$FFMPEG_FLAGS_FILE")")"
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/lib/libavcodec.a" "${DEP_PREFIX}/lib/libavutil.a" \
    "${DEP_PREFIX}/lib/libavformat.a" "${DEP_PREFIX}/lib/libavfilter.a" \
    "${DEP_PREFIX}/lib/libswscale.a" "${DEP_PREFIX}/lib/libswresample.a" \
    "${DEP_PREFIX}/lib/pkgconfig/libavcodec.pc" "${build}/config.h"; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$build" "$src/configure" "${opts[@]}" || return 1
  _dep_sanitize_config_h "${build}/config.h" || return 1
  ffmpeg_check_configure_output "$log" || return 1
  ffmpeg_verify_components "$build" "$DEP_PLATFORM" || return 1
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$build" make -j "$jobs" || return 1
  _dep_run "$log" "$build" make install || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

_dep_sanitize_config_h() {
  local config_h="$1"
  python3 - "$config_h" "$SRC_DIR" "$DEP_BUILD_ROOT" "$DEP_PREFIX" "$BUILD_DIR" "$REPO_ROOT" "$HOME" <<'PY'
import sys

path = sys.argv[1]
replacements = []
for arg, token in zip(sys.argv[2:], ["src", "obj", "/usr/local", "build", "repo", "home"]):
    if arg:
        replacements.append((arg, token))
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()
for old, new in sorted(replacements, key=lambda item: len(item[0]), reverse=True):
    text = text.replace(old, new)
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY
}

build_mpv() {
  local start=$SECONDS
  local name="mpv"
  local src="${SRC_DIR}/${name}"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a sections
  sections=(${DEP_MPV_SECTIONS[@]+"${DEP_MPV_SECTIONS[@]}"})
  local -a opts
  opts=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] && opts+=("-D${line}")
  done < <(config_section_lines "${CONFIG_DIR}/mpv-options.txt" "${sections[@]}")
  local -a mpv_link_args
  mpv_link_args=(${DEP_MPV_LINK_ARGS[@]+"${DEP_MPV_LINK_ARGS[@]}"})
  local -a mpv_objc_link_args
  mpv_objc_link_args=(${DEP_MPV_OBJC_LINK_ARGS[@]+"${DEP_MPV_OBJC_LINK_ARGS[@]}"})
  local extra
  extra="$(_dep_join_args "${opts[@]}" "${sections[*]}" "$(sha256_file "${CONFIG_DIR}/mpv-options.txt")" "$(_dep_join_args "${mpv_link_args[@]+"${mpv_link_args[@]}"}")" "$(_dep_join_args "${mpv_objc_link_args[@]+"${mpv_objc_link_args[@]}"}")")"
  # mpv links these statically, so a rebuilt one has to relink libmpv.
  local lib
  for lib in "${DEP_PREFIX}"/lib/*.a; do
    [ -f "$lib" ] || continue
    extra="${extra}"$'\n'"${lib##*/} $(sha256_file "$lib")"
  done
  if [ -n "${DEP_MPV_EXTRA_KEY:-}" ]; then
    extra="${extra}"$'\n'"${DEP_MPV_EXTRA_KEY}"
  fi
  local key
  key="$(_dep_key "$name" "$name" "$extra")"
  if _dep_is_current "$name" "$key" \
    "${DEP_PREFIX}/include/mpv/client.h" "${build}/config.h" \
    "${build}/meson-info/intro-buildoptions.json" \
    && find "${DEP_PREFIX}/lib" -maxdepth 1 -type f \
         \( -name 'libmpv*.dylib' -o -name 'libmpv*.so' -o -name 'libmpv.so.*' \) | grep -q .; then
    log_info "${name}: up to date ($((SECONDS - start))s)"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  local -a args
  args=(setup "$build" "$src" \
    --prefix="$DEP_PREFIX" \
    --libdir=lib \
    --buildtype=release \
    --wrap-mode=nodownload \
    --default-library=shared \
    -Db_lundef=false)
  if [ -n "${DEP_MESON_CROSS:-}" ]; then
    args+=(--cross-file "$DEP_MESON_CROSS")
  fi
  args+=("${opts[@]}")
  if [ "${#mpv_link_args[@]}" -gt 0 ]; then
    local joined_ld
    joined_ld="$(python3 -c 'import shlex, sys; print(shlex.join(sys.argv[1:]))' "${mpv_link_args[@]}")"
    args+=("-Dc_link_args=${joined_ld}")
  fi
  if [ "${#mpv_objc_link_args[@]}" -gt 0 ]; then
    local joined_objc_ld
    joined_objc_ld="$(python3 -c 'import shlex, sys; print(shlex.join(sys.argv[1:]))' "${mpv_objc_link_args[@]}")"
    args+=("-Dobjc_link_args=${joined_objc_ld}")
  fi
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$DEP_BUILD_ROOT" meson "${args[@]}" || return 1
  _dep_sanitize_config_h "${build}/config.h" || return 1
  local jobs
  jobs="$(_dep_jobs)"
  _dep_run "$log" "$DEP_BUILD_ROOT" meson compile -C "$build" -j "$jobs" || return 1
  _dep_run "$log" "$DEP_BUILD_ROOT" meson install -C "$build" --no-rebuild || return 1
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}
