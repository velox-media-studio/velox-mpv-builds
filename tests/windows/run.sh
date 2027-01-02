#!/usr/bin/env bash
# Test an unpacked libmpv-windows-<arch>.zip on Windows (Git Bash): build the
# test programs with MSVC against lib/mpv.lib, then run the decode, subtitle,
# HTTP, video output and frame tests.
#
# usage: tests/windows/run.sh PACKAGE_DIR KIT_DIR OUT_DIR
# KIT_DIR is made by tests/windows/make-kit.sh. Needs cl on PATH and python.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

[ -f "${1:-}/lib/mpv.lib" ] && [ -f "${2:-}/bin/ffmpeg.exe" ] && [ -n "${3:-}" ] \
  || { echo "usage: run.sh PACKAGE_DIR KIT_DIR OUT_DIR" >&2; exit 2; }
PKG="$(cd "$1" && pwd)"
KIT="$(cd "$2" && pwd)"
mkdir -p "$3"
OUT="$(cd "$3" && pwd)"

WORK="${OUT}/work"
BIN="${WORK}/bin"
mkdir -p "$BIN"
cp "${PKG}/bin/libmpv-2.dll" "$BIN/"

compile() {
  local name="$1" source="$2"
  echo "cl: ${name}"
  (cd "$BIN" && cl -nologo -std:c11 -utf-8 -W3 -D_CRT_SECURE_NO_WARNINGS \
    -I "$(cygpath -m "${PKG}/include")" -I "$(cygpath -m "${REPO_ROOT}/tests/windows/compat")" \
    -FIcompat.h "$(cygpath -m "${REPO_ROOT}/${source}")" "$(cygpath -m "${PKG}/lib/mpv.lib")" \
    "-Fe${name}.exe")
}
compile decode tests/smoke/decode.c
compile subtitles tests/smoke/subtitles.c
compile video tests/windows/video.c
compile frames_test tests/frames/frames_test.c

# Every section runs even after one fails, so one run shows every problem.
failed=""

SERVER_PID=""
trap '[ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true' EXIT

echo "== decode and HTTP"
python "${REPO_ROOT}/tests/smoke/gen_assets.py" "${WORK}/assets"
python "${REPO_ROOT}/tests/smoke/http_server.py" "${WORK}/assets" "${WORK}/port" &
SERVER_PID=$!
for _ in $(seq 1 200); do
  [ -s "${WORK}/port" ] && break
  sleep 0.05
done
[ -s "${WORK}/port" ] || { echo "HTTP server did not start" >&2; exit 1; }
assets="$(cygpath -m "${WORK}/assets")"
"${BIN}/decode.exe" "${assets}/tone.wav" "${assets}/test.srt" "${assets}/test.ass" \
  "http://127.0.0.1:$(tr -d '\r\n' < "${WORK}/port")/tone.wav" || failed="${failed} decode"

echo "== software subtitles"
python "${REPO_ROOT}/tests/android/gen_fixtures.py" "${WORK}/fixtures"
fixtures="$(cygpath -m "${WORK}/fixtures")"
"${BIN}/subtitles.exe" "${fixtures}/subtitle-bg.png" "${fixtures}/zh.srt" || failed="${failed} subtitles"

echo "== video output"
# Eight 75% colour bars, stored without loss in RGB.
python - "${WORK}/bars.ppm" <<'PY'
import sys

bars = [(191, 191, 191), (191, 191, 0), (0, 191, 191), (0, 191, 0),
        (191, 0, 191), (191, 0, 0), (0, 0, 191), (0, 0, 0)]
row = b"".join(bytes(colour) * 80 for colour in bars)
with open(sys.argv[1], "wb") as handle:
    handle.write(b"P6\n640 360\n255\n" + row * 360)
PY
"${KIT}/bin/ffmpeg.exe" -nostdin -hide_banner -loglevel error -loop 1 -framerate 10 \
  -i "$(cygpath -m "${WORK}/bars.ppm")" -t 60 -c:v ffv1 -pix_fmt bgr0 "$(cygpath -m "${WORK}/bars.mkv")"
printf '1\n00:00:00,000 --> 00:01:00,000\n中文字幕测试：汉字显示正常\n' > "${WORK}/chinese.srt"
timeout 240 "${BIN}/video.exe" "$(cygpath -m "${WORK}/bars.mkv")" \
  "$(cygpath -m "${WORK}/chinese.srt")" "$(cygpath -m "$OUT")" || failed="${failed} video"

echo "== frames"
PATH="${KIT}/bin:${PATH}" SIMULATOR="" python "${REPO_ROOT}/tests/frames/run.py" \
  "$(cygpath -m "${BIN}/frames_test.exe")" "$(cygpath -m "$KIT")" || failed="${failed} frames"

[ -z "$failed" ] || { echo "failed:${failed}" >&2; exit 1; }
echo "all Windows tests passed"
