#!/usr/bin/env bash
# The toolchain and the recipes only Windows needs. Source after deps.sh.

set -euo pipefail

_deps_windows_script_sha() {
  sha256_file "${BASH_SOURCE[0]}"
}

# Download the pinned llvm-mingw release, check its SHA256, unpack it under
# BUILD_DIR/toolchain and set LLVM_MINGW_ROOT.
install_llvm_mingw() {
  local name="llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-x86_64"
  local dir="${BUILD_DIR}/toolchain"
  local archive stage actual
  LLVM_MINGW_ROOT="${dir}/${name}"
  [ -x "${LLVM_MINGW_ROOT}/bin/clang" ] && return 0
  mkdir -p "$dir"
  stage="$(mktemp -d "${dir}/fetch.XXXXXX")"
  archive="${stage}/${name}.tar.xz"
  curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 -o "$archive" \
    "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VERSION}/${name}.tar.xz" \
    || die "llvm-mingw download failed"
  actual="$(sha256_file "$archive")"
  [ "$actual" = "$LLVM_MINGW_SHA256" ] \
    || die "SHA256 mismatch for llvm-mingw: expected ${LLVM_MINGW_SHA256}, got ${actual}"
  mkdir "${stage}/out"
  tar -xf "$archive" -C "${stage}/out"
  [ -x "${stage}/out/${name}/bin/clang" ] || die "unexpected llvm-mingw archive layout"
  rm -rf "$LLVM_MINGW_ROOT"
  mv "${stage}/out/${name}" "$LLVM_MINGW_ROOT"
  rm -rf "$stage"
}

# zlib's configure script does not know mingw; its own makefile does. It
# builds in the source directory, so it works on a copy.
build_zlib_windows() {
  local name="zlib"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log key
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  key="$(_dep_key "$name" "$name" "$(_deps_windows_script_sha)")"
  if _dep_is_current "$name" "$key" "${DEP_PREFIX}/lib/libz.a" "${DEP_PREFIX}/lib/pkgconfig/zlib.pc"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  cp -R "${SRC_DIR}/${name}/." "$build/"
  _dep_run "$log" "$build" make -f win32/Makefile.gcc -j "$(_dep_jobs)" libz.a \
    "CC=${CC}" "AR=${AR}" "CFLAGS=${CFLAGS}" || return 1
  mkdir -p "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib/pkgconfig"
  cp "${build}/libz.a" "${DEP_PREFIX}/lib/"
  cp "${build}/zlib.h" "${build}/zconf.h" "${DEP_PREFIX}/include/"
  _write_pc zlib zlib "$(_source_version zlib)" "-L\${libdir} -lz"
  _dep_mark "$name" "$key"
}

build_win_iconv() {
  local name="win-iconv"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log key
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  key="$(_dep_key "$name" "$name" "$(_deps_windows_script_sha)")"
  if _dep_is_current "$name" "$key" "${DEP_PREFIX}/lib/libiconv.a" "${DEP_PREFIX}/include/iconv.h"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  # shellcheck disable=SC2086
  _dep_run "$log" "$build" "$CC" $CFLAGS -c "${SRC_DIR}/${name}/win_iconv.c" -o win_iconv.o || return 1
  mkdir -p "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib"
  rm -f "${DEP_PREFIX}/lib/libiconv.a"
  _dep_run "$log" "$build" "$AR" rcs "${DEP_PREFIX}/lib/libiconv.a" win_iconv.o || return 1
  cp "${SRC_DIR}/${name}/iconv.h" "${DEP_PREFIX}/include/"
  _dep_mark "$name" "$key"
}

# One static library holding shaderc, glslang and SPIRV-Tools.
build_shaderc() {
  local start=$SECONDS
  local name="shaderc"
  local build="${DEP_BUILD_ROOT}/${name}"
  local log key source
  log="$(_dep_log_path "$name")"
  _dep_require_toolchain
  _dep_export_env
  local -a opts
  opts=(-DCMAKE_BUILD_TYPE=Release
        "-DSHADERC_GLSLANG_DIR=${SRC_DIR}/glslang"
        "-DSHADERC_SPIRV_TOOLS_DIR=${SRC_DIR}/spirv-tools"
        "-DSHADERC_SPIRV_HEADERS_DIR=${SRC_DIR}/spirv-headers"
        -DSHADERC_SKIP_TESTS=ON
        -DSHADERC_SKIP_EXAMPLES=ON
        -DSHADERC_SKIP_COPYRIGHT_CHECK=ON
        -DSPIRV_SKIP_TESTS=ON
        -DSPIRV_SKIP_EXECUTABLES=ON
        -DSPIRV_WERROR=OFF
        -DENABLE_GLSLANG_BINARIES=OFF
        -DGLSLANG_TESTS=OFF
        -DBUILD_SHARED_LIBS=OFF)
  opts+=(${DEP_CMAKE_ARGS[@]+"${DEP_CMAKE_ARGS[@]}"})
  local extra=""
  for source in glslang spirv-tools spirv-headers; do
    extra="${extra} $(cat "${SRC_DIR}/${source}/.velox-source")"
  done
  key="$(_dep_key "$name" "$name" "$(_dep_join_args "${opts[@]}") ${extra}")"
  if _dep_is_current "$name" "$key" "${DEP_PREFIX}/lib/libshaderc_combined.a" "${DEP_PREFIX}/lib/pkgconfig/shaderc.pc"; then
    log_info "${name}: up to date"
    return 0
  fi
  log_info "${name}: building"
  : > "$log"
  _dep_reset_build_dir "$build"
  _dep_run "$log" "$DEP_BUILD_ROOT" cmake -S "${SRC_DIR}/${name}" -B "$build" "${opts[@]}" || return 1
  _dep_run "$log" "$DEP_BUILD_ROOT" cmake --build "$build" --parallel "$(_dep_jobs)" \
    --target shaderc_combined || return 1
  mkdir -p "${DEP_PREFIX}/include" "${DEP_PREFIX}/lib"
  cp -R "${SRC_DIR}/${name}/libshaderc/include/shaderc" "${DEP_PREFIX}/include/"
  cp "${build}/libshaderc/libshaderc_combined.a" "${DEP_PREFIX}/lib/"
  _write_pc shaderc shaderc "$(_source_version shaderc)" "-L\${libdir} -lshaderc_combined -lc++"
  _dep_mark "$name" "$key"
  log_info "${name}: built in $((SECONDS - start))s"
}

# libplacebo and mpv ask for "spirv-cross-c-shared"; a static build only
# installs the pieces.
write_spirv_cross_pc() {
  local installed="${DEP_PREFIX}/lib/pkgconfig/spirv-cross-c.pc"
  [ -f "$installed" ] || die "SPIRV-Cross installed no spirv-cross-c.pc"
  _write_pc spirv-cross-c-shared spirv-cross-c-shared \
    "$(sed -n 's/^Version: //p' "$installed")" \
    "-L\${libdir} -lspirv-cross-c -lspirv-cross-hlsl -lspirv-cross-msl -lspirv-cross-glsl -lspirv-cross-core -lc++" \
    "-I\${includedir}/spirv_cross"
}

_source_version() {
  awk -F '\t' -v name="$1" '$1 == name { print $2; exit }' "$SOURCES_LOCK"
}

# usage: _write_pc FILE NAME VERSION LIBS [CFLAGS]
_write_pc() {
  mkdir -p "${DEP_PREFIX}/lib/pkgconfig"
  {
    printf 'prefix=%s\n' "$DEP_PREFIX"
    # shellcheck disable=SC2016
    printf '%s\n' 'libdir=${prefix}/lib' 'includedir=${prefix}/include' ''
    printf 'Name: %s\nDescription: %s\nVersion: %s\nLibs: %s\n' "$2" "$2" "$3" "$4"
    printf 'Cflags: %s\n' "${5:--I\${includedir\}}"
  } > "${DEP_PREFIX}/lib/pkgconfig/$1.pc"
}
