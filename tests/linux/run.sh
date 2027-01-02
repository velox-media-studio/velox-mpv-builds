#!/usr/bin/env bash
# Test an unpacked libmpv-linux-<arch>.tar.gz: build against it through its
# pkg-config file, render Chinese subtitles in software, and draw colour bars
# on a headless Wayland compositor with a software Vulkan driver.
#
# usage: tests/linux/run.sh DIR [OUT_DIR]
# Needs: cc pkg-config python3 ffmpeg weston, lavapipe and a CJK font.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir

[ -f "${1:-}/lib/pkgconfig/mpv.pc" ] || { echo "usage: run.sh DIR [OUT_DIR]" >&2; exit 2; }
LIB_ROOT="$(cd "$1" && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-linux.XXXXXX")"
WESTON_PID=""
cleanup() {
  if [ -n "$WESTON_PID" ]; then
    kill "$WESTON_PID" 2>/dev/null || true
    wait "$WESTON_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM
OUT_DIR="${2:-$TMP_ROOT/out}"
mkdir -p "$OUT_DIR"

read -r -a FLAGS <<< "$(PKG_CONFIG_PATH="${LIB_ROOT}/lib/pkgconfig" pkg-config --cflags --libs mpv)"
for name in subtitles video; do
  source="${REPO_ROOT}/tests/smoke/subtitles.c"
  [ "$name" = "video" ] && source="${REPO_ROOT}/tests/linux/video.c"
  "${CC:-cc}" -std=c11 -D_DEFAULT_SOURCE -Wall -Wextra -Werror "$source" "${FLAGS[@]}" \
    -Wl,-rpath,"${LIB_ROOT}/lib" -o "${TMP_ROOT}/${name}"
done

python3 "${REPO_ROOT}/tests/android/gen_fixtures.py" "${TMP_ROOT}/fixtures"
"${TMP_ROOT}/subtitles" "${TMP_ROOT}/fixtures/subtitle-bg.png" "${TMP_ROOT}/fixtures/zh.srt"

# Eight 75% colour bars, stored without loss in RGB.
python3 - "${TMP_ROOT}/bars.ppm" <<'PY'
import sys

bars = [(191, 191, 191), (191, 191, 0), (0, 191, 191), (0, 191, 0),
        (191, 0, 191), (191, 0, 0), (0, 0, 191), (0, 0, 0)]
row = b"".join(bytes(colour) * 80 for colour in bars)
with open(sys.argv[1], "wb") as handle:
    handle.write(b"P6\n640 360\n255\n" + row * 360)
PY
ffmpeg -nostdin -hide_banner -loglevel error -loop 1 -framerate 10 -i "${TMP_ROOT}/bars.ppm" \
  -t 60 -c:v ffv1 -pix_fmt bgr0 "${TMP_ROOT}/bars.mkv"
printf '1\n00:00:00,000 --> 00:01:00,000\n中文字幕测试：汉字显示正常\n' > "${TMP_ROOT}/chinese.srt"

export XDG_RUNTIME_DIR="${TMP_ROOT}/runtime"
mkdir -m 700 "$XDG_RUNTIME_DIR"
weston --backend=headless --renderer=pixman --socket=velox-test --idle-time=0 \
  --log="${OUT_DIR}/weston.log" &
WESTON_PID=$!
for _ in $(seq 1 100); do
  [ -S "${XDG_RUNTIME_DIR}/velox-test" ] && break
  sleep 0.1
done
[ -S "${XDG_RUNTIME_DIR}/velox-test" ] || { cat "${OUT_DIR}/weston.log" >&2; exit 1; }

WAYLAND_DISPLAY=velox-test timeout 180 "${TMP_ROOT}/video" \
  "${TMP_ROOT}/bars.mkv" "${TMP_ROOT}/chinese.srt" waylandvk "$OUT_DIR"
