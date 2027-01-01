#!/usr/bin/env bash
# Compare gpu-context=moltenvk and gpu-context=metal on a macOS framework
# directory: each case must differ by at most 1 in any channel.
# usage: run_compare.sh COMPARE_BINARY ASSET_DIR OUT_DIR
# Assets come from gen_compare_assets.sh. Compatible with macOS bash 3.2.

set -euo pipefail

bin="${1:?compare binary}"
a="${2:?asset dir}"
out="${3:?out dir}"
mkdir -p "$out"
failed=0
total=0

one() {
  local name="$1" file="$2" w="$3" h="$4"
  shift 4
  total=$((total + 1))
  "$bin" "$name" "$out" "${a}/${file}" "$w" "$h" start=1 "$@" 2>"${out}/${name}.log" || {
    printf '%-22s FAILED (see %s.log)\n' "$name" "$name"
    failed=$((failed + 1))
  }
}

one h264-8bit     h264-1080.mp4   1920 1080
one hevc-10bit    hevc10-1080.mp4 1920 1080
one h264-444      h264-444.mp4    1920 1080
one sdr-bt2020    sdr2020.mp4     1920 1080
one hdr10         hdr10.mp4       1920 1080
one hlg           hlg.mp4         1920 1080
one hdr10-to-sdr  hdr10.mp4       1920 1080 target-colorspace-hint=no
one hlg-to-sdr    hlg.mp4         1920 1080 target-colorspace-hint=no
one hdr10-bt709   hdr10.mp4       1920 1080 target-prim=bt.709 target-trc=bt.1886
one upscale-720p  p60.mp4         2560 1440
one downscale     h264-1080.mp4   640 360
one rotate-90     h264-1080.mp4   1920 1080 video-rotate=90
one crop-fill     h264-1080.mp4   1440 1080 panscan=1.0
one video-crop    h264-1080.mp4   1280 720  video-crop=1280x720+100+50
one deinterlace   interlaced.mp4  1920 1080 deinterlace=yes
one sub-text      h264-1080.mp4   1920 1080 "sub-files=${a}/text.srt"
one sub-ass       h264-1080.mp4   1920 1080 "sub-files=${a}/fx.ass"
one sub-ass-large h264-1080.mp4   1920 1080 "sub-files=${a}/big.ass"
one ewa-scaler    h264-1080.mp4   2560 1440 scale=ewa_lanczossharp cscale=ewa_lanczossharp
one dither-on     hevc10-1080.mp4 1920 1080 dither-depth=8 dither=fruit
one deband-on     h264-1080.mp4   1920 1080 deband=yes
one interp-on     p60.mp4         1280 720  interpolation=yes video-sync=display-resample display-fps-override=144 tscale=oversample
one vt-h264       h264-1080.mp4   1920 1080 hwdec=videotoolbox
one vt-hevc10     hevc10-1080.mp4 1920 1080 hwdec=videotoolbox
one vt-hdr10      hdr10.mp4       1920 1080 hwdec=videotoolbox

echo "compare: ${total} cases, ${failed} failed"
[ "$failed" -eq 0 ]
