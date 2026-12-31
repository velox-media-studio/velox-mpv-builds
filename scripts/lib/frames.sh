#!/usr/bin/env bash
# The velox_frames functions (src/frames) as a static library that libmpv takes
# whole. Source after deps.sh. Compatible with macOS bash 3.2.

# shellcheck disable=SC2034
FRAMES_DIR="${REPO_ROOT}/src/frames"
FRAMES_LIB="${DEP_PREFIX}/lib/libveloxframes.a"
# shellcheck disable=SC2034
FRAMES_FUNCTIONS="velox_frames_version velox_frames_open velox_frames_duration_ms velox_frames_keyframes velox_frames_grab velox_frames_close"

# One line per source file, for cache keys.
frames_sources_key() {
  local file
  for file in "${FRAMES_DIR}"/*.[ch]; do
    printf '%s %s\n' "${file##*/}" "$(sha256_file "$file")"
  done
}

# Makes libmpv take the whole library on Apple. meson links its compiler checks
# with the same arguments, so FFmpeg has to come along. (Android already lists
# FFmpeg and takes the library with --whole-archive, see build-android.sh.)
_frames_link_apple() {
  local -a args
  local flag
  args=("-Wl,-force_load,${FRAMES_LIB}")
  for flag in $(pkg-config --static --libs libavformat libavcodec libswscale libavutil); do
    args+=("$flag")
  done
  DEP_MPV_LINK_ARGS+=("${args[@]}")
  DEP_MPV_OBJC_LINK_ARGS+=("${args[@]}")
}

build_frames() {
  local build="${DEP_BUILD_ROOT}/frames"
  local key source object
  local -a objects
  objects=()
  _dep_require_toolchain
  _dep_export_env
  key="$({
    frames_sources_key
    printf 'cc=%s %s\nar=%s\ncflags=%s\n' "$CC" "$("$CC" --version 2>/dev/null | head -n 1)" "$AR" "$CFLAGS"
    cat "${DEP_BUILD_ROOT}/.stamps/ffmpeg"
  } | _dep_sha256_stdin)"
  if [ "$DEP_PLATFORM" = "apple" ]; then
    _frames_link_apple
  fi
  if _dep_is_current frames "$key" "$FRAMES_LIB" "${DEP_PREFIX}/include/velox_frames.h"; then
    log_info "frames: up to date"
    return 0
  fi
  log_info "frames: building"
  rm -rf "$build" "$FRAMES_LIB"
  mkdir -p "$build"
  for source in "${FRAMES_DIR}"/*.c; do
    object="${build}/$(basename "$source" .c).o"
    # shellcheck disable=SC2086
    "$CC" $CFLAGS -std=c11 -Wall -Wextra -Werror "-ffile-prefix-map=${FRAMES_DIR}=frames" \
      -c "$source" -o "$object" || return 1
    objects+=("$object")
  done
  "$AR" rcs "$FRAMES_LIB" "${objects[@]}" || return 1
  cp "${FRAMES_DIR}/velox_frames.h" "${DEP_PREFIX}/include/velox_frames.h"
  _dep_mark frames "$key"
}
