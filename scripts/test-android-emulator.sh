#!/usr/bin/env bash
# Boot an Android emulator, cross-compile the smoke tests, and run them via adb.
# Compatible with bash 3.2 (runs on Linux with the Android SDK installed).

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/test-android-emulator.sh --zip FILE --system-image PACKAGE --label NAME

  --zip FILE             packaged dist/libmpv-android.zip
  --system-image PACKAGE sdkmanager system image package (x86_64)
  --label NAME           label used in logs
USAGE
}

ZIP_FILE=""
SYSTEM_IMAGE=""
LABEL=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --zip)
      [ "$#" -ge 2 ] || die "--zip requires a value"
      ZIP_FILE="$2"
      shift 2
      ;;
    --zip=*)
      ZIP_FILE="${1#--zip=}"
      shift
      ;;
    --system-image)
      [ "$#" -ge 2 ] || die "--system-image requires a value"
      SYSTEM_IMAGE="$2"
      shift 2
      ;;
    --system-image=*)
      SYSTEM_IMAGE="${1#--system-image=}"
      shift
      ;;
    --label)
      [ "$#" -ge 2 ] || die "--label requires a value"
      LABEL="$2"
      shift 2
      ;;
    --label=*)
      LABEL="${1#--label=}"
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

[ -n "$ZIP_FILE" ] || { usage >&2; die "--zip is required"; }
[ -n "$SYSTEM_IMAGE" ] || { usage >&2; die "--system-image is required"; }
[ -n "$LABEL" ] || { usage >&2; die "--label is required"; }
[ -f "$ZIP_FILE" ] || die "zip file not found: ${ZIP_FILE}"

require_cmd awk basename cat chmod find head mkdir mktemp python3 rm sed sleep tail tr unzip
require_free_space "$BUILD_DIR"

if [ ! -e /dev/kvm ]; then
  die "/dev/kvm is not available on this runner"
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  die "/dev/kvm is not readable/writable; run 'sudo chmod 666 /dev/kvm' first"
fi

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK_ROOT" ] || die "ANDROID_HOME or ANDROID_SDK_ROOT must be set"
ADB="${SDK_ROOT}/platform-tools/adb"
EMULATOR="${SDK_ROOT}/emulator/emulator"
AVDMANAGER=""
for candidate in "${SDK_ROOT}"/cmdline-tools/*/bin/avdmanager "${SDK_ROOT}"/tools/bin/avdmanager; do
  if [ -x "$candidate" ]; then
    AVDMANAGER="$candidate"
    break
  fi
done
if [ -z "$AVDMANAGER" ]; then
  AVDMANAGER="$(command -v avdmanager || true)"
fi
for tool in "$ADB" "$EMULATOR" "$AVDMANAGER"; do
  [ -n "$tool" ] && [ -x "$tool" ] || die "Android SDK tool not found: ${tool:-avdmanager}"
done

NDK_ROOT="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [ -z "$NDK_ROOT" ]; then
  NDK_ROOT="${SDK_ROOT}/ndk/${ANDROID_NDK_VERSION}"
fi
TOOLCHAIN="${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64"
CC="${TOOLCHAIN}/bin/x86_64-linux-android${ANDROID_MIN_API}-clang"
[ -x "$CC" ] || die "Android test compiler not found: ${CC}"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-android-emulator.XXXXXX")"
AVD_NAME="velox_android_test"
export ANDROID_USER_HOME="${TMP_ROOT}/android-user"
export ANDROID_AVD_HOME="${TMP_ROOT}/avd"
mkdir -p "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME"
EMU_PID=""
SERVER_PID=""
REMOTE="/data/local/tmp/mpvtest"

cleanup() {
  trap - EXIT INT TERM
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
  fi
  if [ -n "${EMU_PID:-}" ]; then
    timeout 10 "$ADB" emu kill >/dev/null 2>&1 || true
    kill -TERM "$EMU_PID" 2>/dev/null || true
    sleep 1
    kill -KILL "$EMU_PID" 2>/dev/null || true
  fi
  if [ -n "${SERVER_PID:-}" ]; then
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [ -n "${EMU_PID:-}" ]; then
    wait "$EMU_PID" 2>/dev/null || true
  fi
  timeout 10 "$ADB" kill-server >/dev/null 2>&1 || true
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

log_info "${LABEL}: extracting ${ZIP_FILE}"
mkdir -p "${TMP_ROOT}/dist" "${TMP_ROOT}/assets"
unzip -q "$ZIP_FILE" -d "${TMP_ROOT}/dist"
DIST_DIR="${TMP_ROOT}/dist"
[ -f "${DIST_DIR}/jniLibs/x86_64/libmpv.so" ] || die "zip has no x86_64 libmpv.so"
[ -f "${DIST_DIR}/include/mpv/client.h" ] || die "zip has no mpv client headers"
[ -f "${DIST_DIR}/fonts.conf" ] || die "zip has no fonts.conf"

python3 "${REPO_ROOT}/tests/smoke/gen_assets.py" "${TMP_ROOT}/assets"
python3 "${REPO_ROOT}/tests/android/gen_fixtures.py" "${TMP_ROOT}/assets"

log_info "${LABEL}: building x86_64 smoke tests"
"$CC" -O2 -Wall -Wextra -Werror -Wl,-z,max-page-size=16384 \
  -I "${DIST_DIR}/include" \
  "${REPO_ROOT}/tests/smoke/decode.c" \
  -L "${DIST_DIR}/jniLibs/x86_64" -lmpv \
  -Wl,-rpath,"${REMOTE}" -o "${TMP_ROOT}/decode"
"$CC" -O2 -Wall -Wextra -Werror -Wl,-z,max-page-size=16384 \
  -I "${DIST_DIR}/include" \
  "${REPO_ROOT}/tests/smoke/subtitles.c" \
  -L "${DIST_DIR}/jniLibs/x86_64" -lmpv \
  -Wl,-rpath,"${REMOTE}" -o "${TMP_ROOT}/subtitles"

log_info "${LABEL}: creating AVD for ${SYSTEM_IMAGE}"
"$ADB" start-server >/dev/null 2>&1 || true
"$AVDMANAGER" delete avd --name "$AVD_NAME" >/dev/null 2>&1 || true
if ! printf 'no\n' | "$AVDMANAGER" create avd --force --name "$AVD_NAME" --package "$SYSTEM_IMAGE"; then
  die "${LABEL}: avdmanager failed to create ${AVD_NAME}"
fi
if [ ! -f "${ANDROID_AVD_HOME}/${AVD_NAME}.ini" ]; then
  log_error "${LABEL}: AVD definition was not created in ${ANDROID_AVD_HOME}:"
  find "$ANDROID_AVD_HOME" -maxdepth 3 -print >&2 || true
  die "${LABEL}: missing AVD definition for ${AVD_NAME}"
fi

boot_emulator() {
  local attempt=1
  local deadline booted state boot log_file
  while [ "$attempt" -le 3 ]; do
    log_info "${LABEL}: emulator boot attempt ${attempt}/3"
    log_file="${TMP_ROOT}/emulator-${attempt}.log"
    : > "$log_file"
    "$EMULATOR" -avd "$AVD_NAME" \
      -no-window -no-audio -no-boot-anim -no-snapshot \
      -gpu swiftshader_indirect -accel on -memory 2048 \
      > "$log_file" 2>&1 &
    EMU_PID=$!
    deadline=$((SECONDS + 240))
    booted=0
    while [ "$SECONDS" -lt "$deadline" ]; do
      if ! kill -0 "$EMU_PID" 2>/dev/null; then
        break
      fi
      state="$("$ADB" get-state 2>/dev/null || true)"
      if [ "$state" = "device" ]; then
        boot="$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
        if [ "$boot" = "1" ]; then
          booted=1
          break
        fi
      fi
      sleep 2
    done
    if [ "$booted" -eq 1 ]; then
      log_info "${LABEL}: emulator booted on attempt ${attempt}"
      "$ADB" shell input keyevent 82 >/dev/null 2>&1 || true
      return 0
    fi
    log_warn "${LABEL}: emulator did not boot on attempt ${attempt}; emulator log tail:"
    tail -n 40 "$log_file" >&2 || true
    timeout 10 "$ADB" emu kill >/dev/null 2>&1 || true
    kill -TERM "$EMU_PID" 2>/dev/null || true
    sleep 1
    kill -KILL "$EMU_PID" 2>/dev/null || true
    wait "$EMU_PID" 2>/dev/null || true
    EMU_PID=""
    timeout 10 "$ADB" kill-server >/dev/null 2>&1 || true
    sleep 3
    attempt=$((attempt + 1))
  done
  log_error "${LABEL}: emulator failed to boot after 3 attempts for ${SYSTEM_IMAGE}"
  return 1
}

boot_emulator || exit 1
"$ADB" wait-for-device

log_info "${LABEL}: pushing test files"
"$ADB" shell "rm -rf ${REMOTE} && mkdir -p ${REMOTE}/assets ${REMOTE}/cache"
"$ADB" push "${DIST_DIR}/jniLibs/x86_64/libmpv.so" "${REMOTE}/libmpv.so" >/dev/null
"$ADB" push "${TMP_ROOT}/decode" "${REMOTE}/decode" >/dev/null
"$ADB" push "${TMP_ROOT}/subtitles" "${REMOTE}/subtitles" >/dev/null
"$ADB" push "${DIST_DIR}/fonts.conf" "${REMOTE}/fonts.conf" >/dev/null
for file in "${TMP_ROOT}/assets"/*; do
  "$ADB" push "$file" "${REMOTE}/assets/$(basename "$file")" >/dev/null
done
"$ADB" shell "chmod 755 ${REMOTE} ${REMOTE}/decode ${REMOTE}/subtitles ${REMOTE}/libmpv.so"

PORT_FILE="${TMP_ROOT}/port"
python3 "${REPO_ROOT}/tests/smoke/http_server.py" "${TMP_ROOT}/assets" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  if [ -f "$PORT_FILE" ]; then
    break
  fi
  sleep 0.05
done
[ -f "$PORT_FILE" ] || die "HTTP server did not start"
PORT="$(cat "$PORT_FILE")"
"$ADB" reverse "tcp:${PORT}" "tcp:${PORT}"

log_info "${LABEL}: running decode smoke test"
"$ADB" shell "cd ${REMOTE} && export LD_LIBRARY_PATH=${REMOTE} FONTCONFIG_FILE=${REMOTE}/fonts.conf XDG_CACHE_HOME=${REMOTE}/cache && ./decode assets/tone.wav assets/test.srt assets/test.ass http://127.0.0.1:${PORT}/tone.wav"

log_info "${LABEL}: running subtitle smoke test"
"$ADB" shell "cd ${REMOTE} && export LD_LIBRARY_PATH=${REMOTE} FONTCONFIG_FILE=${REMOTE}/fonts.conf XDG_CACHE_HOME=${REMOTE}/cache && ./subtitles assets/subtitle-bg.png assets/zh.srt"

log_info "${LABEL}: all emulator tests passed"
