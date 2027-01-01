#!/usr/bin/env bash
# Build the smoke and CAMetalLayer render tests for the iOS Simulator and run
# them with `xcrun simctl spawn` on each requested iOS runtime.
# Compatible with macOS bash 3.2.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

FRAMEWORK_DIR=""
SCREENSHOT_DIR=""
RUNTIMES="18.5 27.0"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --framework-dir)
      [ "$#" -ge 2 ] || { echo "--framework-dir requires a value" >&2; exit 2; }
      FRAMEWORK_DIR="$2"
      shift 2
      ;;
    --screenshots)
      [ "$#" -ge 2 ] || { echo "--screenshots requires a value" >&2; exit 2; }
      SCREENSHOT_DIR="$2"
      shift 2
      ;;
    --runtimes)
      [ "$#" -ge 2 ] || { echo "--runtimes requires a value" >&2; exit 2; }
      RUNTIMES="$2"
      shift 2
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$FRAMEWORK_DIR" ] || { echo "usage: $0 --framework-dir DIR [--screenshots DIR] [--runtimes \"18.5 27.0\"]" >&2; exit 2; }
FRAMEWORK_DIR="$(cd "$FRAMEWORK_DIR" && pwd)"
[ -d "${FRAMEWORK_DIR}/Libmpv.framework" ] || { echo "missing Libmpv.framework in ${FRAMEWORK_DIR}" >&2; exit 1; }
[ -d "${FRAMEWORK_DIR}/MoltenVK.framework" ] || { echo "missing MoltenVK.framework in ${FRAMEWORK_DIR}" >&2; exit 1; }

if [ -z "$SCREENSHOT_DIR" ]; then
  SCREENSHOT_DIR="${REPO_ROOT}/dist/test-results/ios"
fi
mkdir -p "$SCREENSHOT_DIR"
SCREENSHOT_DIR="$(cd "$SCREENSHOT_DIR" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-ios-test.XXXXXX")"
SERVER_PID=""
DEVICE_UDID=""
BOOT_PID=""
BOOT_TIMEOUT="${VELOX_SIM_BOOT_TIMEOUT:-300}"
cleanup() {
  if [ -n "$BOOT_PID" ]; then
    kill "$BOOT_PID" 2>/dev/null || true
    wait "$BOOT_PID" 2>/dev/null || true
  fi
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [ -n "$DEVICE_UDID" ]; then
    xcrun simctl shutdown "$DEVICE_UDID" >/dev/null 2>&1 || true
    xcrun simctl delete "$DEVICE_UDID" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

# `simctl bootstatus` has no time limit of its own. Returns 124 after
# BOOT_TIMEOUT seconds, otherwise the status of bootstatus.
wait_for_boot() {
  local deadline status=0
  deadline=$((SECONDS + BOOT_TIMEOUT))
  xcrun simctl bootstatus "$1" -b &
  BOOT_PID=$!
  while kill -0 "$BOOT_PID" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      # Stop waiting before the caller shuts the device down: a shutdown makes
      # bootstatus return as if the boot had finished.
      kill "$BOOT_PID" 2>/dev/null || true
      wait "$BOOT_PID" 2>/dev/null || true
      BOOT_PID=""
      return 124
    fi
    sleep 1
  done
  wait "$BOOT_PID" || status=$?
  BOOT_PID=""
  return "$status"
}

# Boots the device, restarting it once if the boot does not finish in time.
boot_simulator() {
  local attempt status
  for attempt in 1 2; do
    status=0
    wait_for_boot "$1" || status=$?
    [ "$status" -ne 0 ] || return 0
    if [ "$status" -ne 124 ]; then
      echo "simulator $1 failed to boot (bootstatus exit ${status})" >&2
      return 1
    fi
    echo "simulator $1 did not boot within ${BOOT_TIMEOUT}s (attempt ${attempt} of 2)" >&2
    xcrun simctl shutdown "$1" >/dev/null 2>&1 || true
  done
  echo "simulator $1 did not boot after a restart; giving up" >&2
  return 1
}

SMOKE_ASSETS="${TMP_ROOT}/smoke-assets"
RENDER_ASSETS="${TMP_ROOT}/render-assets"
python3 "${REPO_ROOT}/tests/smoke/gen_assets.py" "$SMOKE_ASSETS"
python3 "${REPO_ROOT}/tests/apple/gen_assets.py" "$RENDER_ASSETS"

IOS_MIN_VERSION="$(sed -n 's/^IOS_MIN_VERSION=//p' "${REPO_ROOT}/versions.env")"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
CLANG="$(xcrun --find clang)"

SMOKE_BIN="${TMP_ROOT}/decode"
RENDER_BIN="${TMP_ROOT}/render-test"
COMMON_FLAGS=(
  -target "arm64-apple-ios${IOS_MIN_VERSION}-simulator"
  -isysroot "$SIM_SDK"
)

"$CLANG" -Wall -Wextra -Werror "${COMMON_FLAGS[@]}" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/smoke/decode.c" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "$SMOKE_BIN"

"$CLANG" -Wall -Wextra -Werror -fobjc-arc "${COMMON_FLAGS[@]}" \
  -I "${FRAMEWORK_DIR}/Libmpv.framework/Headers" \
  "${REPO_ROOT}/tests/apple/render.m" \
  -F "$FRAMEWORK_DIR" -framework Libmpv \
  -framework Foundation -framework QuartzCore -framework Metal -lz \
  -Wl,-rpath,"$FRAMEWORK_DIR" -o "$RENDER_BIN"

codesign --force --sign - "$SMOKE_BIN" >/dev/null
codesign --force --sign - "$RENDER_BIN" >/dev/null

PORT_FILE="${TMP_ROOT}/port"
python3 "${REPO_ROOT}/tests/smoke/http_server.py" "$SMOKE_ASSETS" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  [ -f "$PORT_FILE" ] && break
  sleep 0.05
done
[ -f "$PORT_FILE" ] || { echo "HTTP server did not start" >&2; exit 1; }
PORT="$(cat "$PORT_FILE")"

for runtime_version in $RUNTIMES; do
  runtime_id="$(xcrun simctl list runtimes | sed -n "s/^iOS ${runtime_version} .* - //p" | head -n 1)"
  [ -n "$runtime_id" ] || { echo "iOS ${runtime_version} simulator runtime not installed" >&2; exit 1; }

  DEVICE_TYPE=""
  for candidate in \
    com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro \
    com.apple.CoreSimulator.SimDeviceType.iPhone-16 \
    com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro \
    com.apple.CoreSimulator.SimDeviceType.iPhone-17; do
    if xcrun simctl list devicetypes | grep -Fq "$candidate"; then
      DEVICE_TYPE="$candidate"
      break
    fi
  done
  [ -n "$DEVICE_TYPE" ] || { echo "no usable iPhone simulator device type" >&2; exit 1; }

  DEVICE_NAME="velox-ios-test-${runtime_version//./-}-$$"
  DEVICE_UDID="$(xcrun simctl create "$DEVICE_NAME" "$DEVICE_TYPE" "$runtime_id")"
  echo "== iOS ${runtime_version} (${DEVICE_UDID}) =="
  echo "boot: $(date '+%H:%M:%S')"
  boot_simulator "$DEVICE_UDID"

  LOG="${TMP_ROOT}/ios-${runtime_version}.log"
  echo "smoke: $(date '+%H:%M:%S')"
  smoke_start=$SECONDS
  xcrun simctl spawn "$DEVICE_UDID" "$SMOKE_BIN" \
    "${SMOKE_ASSETS}/tone.wav" "${SMOKE_ASSETS}/test.srt" \
    "${SMOKE_ASSETS}/test.ass" "http://127.0.0.1:${PORT}/tone.wav" \
    2>&1 | tee -a "$LOG"
  echo "smoke elapsed: $((SECONDS - smoke_start))s"

  SHOT_DIR="${SCREENSHOT_DIR}/ios-${runtime_version}"
  mkdir -p "$SHOT_DIR"
  "${REPO_ROOT}/tests/apple/run-cjk.sh" --framework-dir "$FRAMEWORK_DIR" \
    --simulator "$DEVICE_UDID" 2>&1 | tee -a "$LOG"

  echo "formats: $(date '+%H:%M:%S')"
  # Drawing these samples crashes in the simulator GPU driver; the render test
  # below covers drawing.
  FORMAT_VO=null "${REPO_ROOT}/tests/formats/run.sh" --framework-dir "$FRAMEWORK_DIR" \
    --simulator "$DEVICE_UDID" 2>&1 | tee -a "$LOG"

  echo "render: $(date '+%H:%M:%S')"
  render_start=$SECONDS
  for context in moltenvk metal; do
    for vo in gpu gpu-next; do
      mkdir -p "${SHOT_DIR}/${context}-${vo}"
      SIMCTL_CHILD_VELOX_GPU_CONTEXT="$context" SIMCTL_CHILD_VELOX_VO="$vo" \
        xcrun simctl spawn "$DEVICE_UDID" "$RENDER_BIN" \
        "${RENDER_ASSETS}/quadrants.png" "${RENDER_ASSETS}/portrait.png" \
        "${SHOT_DIR}/${context}-${vo}" 2>&1 | tee -a "$LOG"
    done
  done
  echo "render elapsed: $((SECONDS - render_start))s"

  ls -l "$SHOT_DIR"/*/*.png

  xcrun simctl shutdown "$DEVICE_UDID" >/dev/null 2>&1 || true
  xcrun simctl delete "$DEVICE_UDID" >/dev/null 2>&1 || true
  DEVICE_UDID=""
done
