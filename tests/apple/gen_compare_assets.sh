#!/usr/bin/env bash
# Generate the clips used by compare.m, present.m, layers.m and switch.m. Needs
# ffmpeg with libx264, libx265 and hevc_videotoolbox, and python3.
# Usage: gen_compare_assets.sh OUTDIR
set -euo pipefail

out="${1:?usage: gen_compare_assets.sh OUTDIR}"
mkdir -p "$out"

ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
src() { printf 'testsrc2=size=%s:rate=%s:duration=%s' "$1" "$2" "$3"; }
tags() { printf 'setparams=color_primaries=%s:color_trc=%s:colorspace=%s:range=tv' "$1" "$2" "$3"; }
sdr="$(tags bt709 bt709 bt709)"

ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv420p,${sdr}" \
   -c:v libx264 -preset veryfast -crf 14 "${out}/h264-1080.mp4"
ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv420p10le,${sdr}" \
   -c:v libx265 -preset veryfast -x265-params log-level=error -crf 14 -tag:v hvc1 "${out}/hevc10-1080.mp4"
ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv444p,${sdr}" \
   -c:v libx264 -preset veryfast -crf 14 "${out}/h264-444.mp4"
ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv420p10le,$(tags bt2020 smpte2084 bt2020nc)" \
   -c:v libx265 -preset veryfast -crf 14 -tag:v hvc1 \
   -x265-params "log-level=error:hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400" \
   "${out}/hdr10.mp4"
ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv420p10le,$(tags bt2020 arib-std-b67 bt2020nc)" \
   -c:v libx265 -preset veryfast -crf 14 -tag:v hvc1 \
   -x265-params "log-level=error:repeat-headers=1:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc" \
   "${out}/hlg.mp4"
ff -f lavfi -i "$(src 1920x1080 24 3)" -vf "format=yuv420p10le,$(tags bt2020 bt2020-10 bt2020nc)" \
   -c:v libx265 -preset veryfast -x265-params log-level=error:colorprim=bt2020:transfer=bt2020-10:colormatrix=bt2020nc -crf 14 -tag:v hvc1 "${out}/sdr2020.mp4"
ff -f lavfi -i "$(src 1280x720 60 3)" -vf "format=yuv420p,${sdr}" \
   -c:v libx264 -preset veryfast -crf 16 "${out}/p60.mp4"
ff -f lavfi -i "$(src 3840x2160 60 30)" -vf "format=p010le,${sdr}" \
   -c:v hevc_videotoolbox -profile:v main10 -b:v 40M -tag:v hvc1 "${out}/uhd60.mp4"

# 50 fields per second, top field first.
ff -f lavfi -i "$(src 1920x1080 50 3)" -vf "format=yuv420p,${sdr},interlace=scan=tff:lowpass=off" \
   -c:v libx264 -preset veryfast -crf 14 -flags +ildct+ilme "${out}/interlaced.mp4"

# Many styled events on screen at once.
python3 "$(dirname "$0")/gen_big_ass.py" "${out}/big.ass"

cat > "${out}/text.srt" <<'SRT'
1
00:00:00,000 --> 00:00:03,000
Plain subtitle: 0123456789
普通字幕，中文也要对。
SRT

cat > "${out}/fx.ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Helvetica,90,&H00FFFFFF,&H000000FF,&H00202020,&H80000000,0,0,0,0,100,100,0,0,1,4,3,2,30,30,40,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.00,0:00:03.00,Default,,0,0,0,,{\pos(960,300)\frz15\bord8\3c&H0000FF&\blur4}Rotated blurred outline
Dialogue: 0,0:00:00.00,0:00:03.00,Default,,0,0,0,,{\pos(960,600)\1c&H00FFFF&\alpha&H60&\fscx180\shad8}Translucent stretched shadow
Dialogue: 0,0:00:00.00,0:00:03.00,Default,,0,0,0,,{\an7\pos(200,700)\p1\1c&H00FF00&\1a&H40&\be6}m 0 0 l 600 0 600 200 0 200
Dialogue: 0,0:00:00.00,0:00:03.00,Default,,0,0,0,,{\fad(2000,0)\t(\frx40)}逐渐出现并翻转
ASS
ls -l "$out"
