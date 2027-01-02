#!/usr/bin/env bash
# Checks and staging steps shared by the platform build scripts. Source after
# deps.sh. Compatible with macOS bash 3.2.

# Fail if a library holds a path of the machine that built it. The arguments
# after the library are further paths to reject, such as a toolchain root.
# Strings that start with VELOX_UPSTREAM_PATH_PREFIX, when set, are paths
# compiled into a prebuilt toolchain library and are not looked at.
check_no_build_paths() {
  local lib="$1"
  shift
  local strings_file="${DEP_BUILD_ROOT}/libmpv.strings"
  local forbidden failures=0
  strings -a "$lib" > "$strings_file"
  if [ -n "${VELOX_UPSTREAM_PATH_PREFIX:-}" ]; then
    awk -v prefix="$VELOX_UPSTREAM_PATH_PREFIX" 'index($0, prefix) != 1' "$strings_file" > "${strings_file}.kept"
    mv "${strings_file}.kept" "$strings_file"
  fi
  for forbidden in \
    "$REPO_ROOT" "$BUILD_DIR" "$SRC_DIR" "$DEP_BUILD_ROOT" "$DEP_PREFIX" \
    "$HOME" "$@" "/home/runner" "/Users/" "/root/" "/workspace/"; do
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

# Copy the license files of one fetched source tree into a directory.
copy_license_files() {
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
