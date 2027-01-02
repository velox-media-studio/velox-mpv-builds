#!/usr/bin/env bash
# The meson cross file of a cross-compiled platform. Compatible with macOS
# bash 3.2.

_meson_arg_list() {
  local sep=""
  local arg
  for arg in "$@"; do
    printf '%s' "$sep"
    printf "'%s'" "$(printf '%s' "$arg" | sed "s/'/\\\\'/g")"
    sep=", "
  done
}

# usage: write_meson_cross_file FILE SYSTEM CPU_FAMILY CPU LINK_ARGS C_ARG...
# LINK_ARGS is the inside of the meson link argument list, such as "'-flto'".
# CC, CXX, AR, STRIP, RANLIB and NM name the target tools; WINDRES too when set.
write_meson_cross_file() {
  local file="$1" system="$2" cpu_family="$3" cpu="$4" link_args="$5"
  shift 5
  local arg_list
  arg_list="$(_meson_arg_list "$@")"
  local windres_line=""
  if [ -n "${WINDRES:-}" ]; then
    windres_line=$'\n'"windres = '${WINDRES}'"
  fi
  cat > "$file" <<INI
[binaries]
c = '${CC}'
cpp = '${CXX}'
ar = '${AR}'
strip = '${STRIP}'
ranlib = '${RANLIB}'
nm = '${NM}'
pkgconfig = 'pkg-config'${windres_line}

[properties]
needs_exe_wrapper = true

[host_machine]
system = '${system}'
cpu_family = '${cpu_family}'
cpu = '${cpu}'
endian = 'little'

[built-in options]
prefer_static = true
c_args = [${arg_list}]
cpp_args = [${arg_list}]
c_link_args = [${link_args}]
cpp_link_args = [${link_args}]
INI
  log_info "generated meson cross file: ${file}"
}
