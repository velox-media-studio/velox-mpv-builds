#!/usr/bin/env bash
# Generate, build and run the minimal iOS host app on the iOS Simulator.
# The generated .xcodeproj lives only in a temporary directory.
# Compatible with macOS bash 3.2.

set -euo pipefail

_host_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_host_dir}/../../.." && pwd)"
unset _host_dir

XCFRAMEWORK_DIR=""
SCREENSHOT_DIR=""
RUNTIMES="18.5 27.0"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --xcframework-dir)
      [ "$#" -ge 2 ] || { echo "--xcframework-dir requires a value" >&2; exit 2; }
      XCFRAMEWORK_DIR="$2"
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

[ -n "$XCFRAMEWORK_DIR" ] || { echo "usage: $0 --xcframework-dir DIR [--screenshots DIR] [--runtimes \"18.5 27.0\"]" >&2; exit 2; }
XCFRAMEWORK_DIR="$(cd "$XCFRAMEWORK_DIR" && pwd)"
[ -d "${XCFRAMEWORK_DIR}/Libmpv.xcframework" ] || { echo "missing Libmpv.xcframework in ${XCFRAMEWORK_DIR}" >&2; exit 1; }
[ -d "${XCFRAMEWORK_DIR}/MoltenVK.xcframework" ] || { echo "missing MoltenVK.xcframework in ${XCFRAMEWORK_DIR}" >&2; exit 1; }
if [ -z "$SCREENSHOT_DIR" ]; then
  SCREENSHOT_DIR="${REPO_ROOT}/dist/test-results/ios-host"
fi
mkdir -p "$SCREENSHOT_DIR"
SCREENSHOT_DIR="$(cd "$SCREENSHOT_DIR" && pwd)"

HOST_DIR="${REPO_ROOT}/tests/apple/ios-host"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-ios-host.XXXXXX")"
DEVICE_UDID=""
cleanup() {
  if [ -n "$DEVICE_UDID" ]; then
    xcrun simctl shutdown "$DEVICE_UDID" >/dev/null 2>&1 || true
    xcrun simctl delete "$DEVICE_UDID" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

python3 "${HOST_DIR}/gen_clip.py" "${TMP_ROOT}/clip"
python3 "${HOST_DIR}/gen_xcodeproj.py" \
  --out "${TMP_ROOT}/project" \
  --source-dir "$HOST_DIR" \
  --framework-dir "$XCFRAMEWORK_DIR" \
  --resources-dir "${TMP_ROOT}/clip"

echo "xcodebuild: $(date '+%H:%M:%S')"
xcodebuild_start=$SECONDS
if ! xcodebuild \
  -project "${TMP_ROOT}/project/Host.xcodeproj" \
  -scheme Host \
  -configuration Release \
  -sdk iphonesimulator \
  -arch arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CONFIGURATION_BUILD_DIR="${TMP_ROOT}/build" \
  -derivedDataPath "${TMP_ROOT}/dd" \
  build > "${TMP_ROOT}/xcodebuild.log" 2>&1; then
  echo "xcodebuild failed:" >&2
  tail -n 120 "${TMP_ROOT}/xcodebuild.log" >&2
  exit 1
fi
echo "xcodebuild elapsed: $((SECONDS - xcodebuild_start))s"
APP="${TMP_ROOT}/build/Host.app"
[ -x "${APP}/Host" ] || { echo "missing built app: ${APP}" >&2; exit 1; }
[ -d "${APP}/Frameworks/Libmpv.framework" ] || { echo "Libmpv.xcframework was not embedded" >&2; exit 1; }
[ -d "${APP}/Frameworks/MoltenVK.framework" ] || { echo "MoltenVK.xcframework was not embedded" >&2; exit 1; }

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

  DEVICE_UDID="$(xcrun simctl create "velox-ios-host-${runtime_version//./-}-$$" "$DEVICE_TYPE" "$runtime_id")"
  echo "== iOS ${runtime_version} host app (${DEVICE_UDID}) =="
  xcrun simctl boot "$DEVICE_UDID"
  xcrun simctl bootstatus "$DEVICE_UDID" -b
  xcrun simctl install "$DEVICE_UDID" "$APP"

  HOST_LOG="${TMP_ROOT}/host-${runtime_version}.log"
  launch_start=$SECONDS
  xcrun simctl launch --console "$DEVICE_UDID" io.github.velox-media-studio.ioshost > "$HOST_LOG" 2>&1 &
  LAUNCH_PID=$!
  waited=0
  while kill -0 "$LAUNCH_PID" 2>/dev/null && [ "$waited" -lt 240 ]; do
    sleep 0.5
    waited=$((waited + 1))
  done
  if kill -0 "$LAUNCH_PID" 2>/dev/null; then
    echo "host app did not exit within 120s" >&2
    kill "$LAUNCH_PID" 2>/dev/null || true
  fi
  wait "$LAUNCH_PID" || true
  echo "host app elapsed: $((SECONDS - launch_start))s"

  CONTAINER="$(xcrun simctl get_app_container "$DEVICE_UDID" io.github.velox-media-studio.ioshost data)"
  RESULT="${CONTAINER}/Documents/host-result.txt"
  OUT_DIR="${SCREENSHOT_DIR}/ios-${runtime_version}"
  mkdir -p "$OUT_DIR"
  if [ -f "$RESULT" ]; then
    cp "$RESULT" "${OUT_DIR}/host-result.txt"
    head -n 14 "${OUT_DIR}/host-result.txt"
  else
    echo "missing host result file; app log:" >&2
    cat "$HOST_LOG" >&2
    exit 1
  fi
  if [ -f "${CONTAINER}/Documents/host-frame.ppm" ]; then
    python3 "${HOST_DIR}/ppm_to_png.py" \
      "${CONTAINER}/Documents/host-frame.ppm" "${OUT_DIR}/host-frame.png"
    ls -l "${OUT_DIR}/host-frame.png"
  else
    echo "host app did not save a screenshot frame" >&2
    cat "$HOST_LOG" >&2
    exit 1
  fi
  cp "$HOST_LOG" "${OUT_DIR}/host-launch.log"
  if ! grep -q '^status=ok$' "${OUT_DIR}/host-result.txt"; then
    echo "host app result was not ok" >&2
    cat "${OUT_DIR}/host-result.txt" >&2
    cat "$HOST_LOG" >&2
    exit 1
  fi

  xcrun simctl shutdown "$DEVICE_UDID" >/dev/null 2>&1 || true
  xcrun simctl delete "$DEVICE_UDID" >/dev/null 2>&1 || true
  DEVICE_UDID=""
done
