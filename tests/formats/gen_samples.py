#!/usr/bin/env python3
"""Make short sample files for the format playback test with the host ffmpeg.

Every sample is synthetic (testsrc2 picture, sine sound). Writes the files and
list.tsv (name, audio tracks, extra check) into the output directory.
"""
import concurrent.futures
import os
import subprocess
import sys

SECONDS = "6"

# name, video args, audio args, options
X264 = "-c:v libx264 -preset ultrafast -pix_fmt yuv420p"
AAC = "-c:a aac"
MP3 = "-c:a libmp3lame"
PCM = "-c:a pcm_s16le"


def v(codec, pix=None, extra=""):
    args = "-c:v " + codec
    if pix:
        args += " -pix_fmt " + pix
    return (args + " " + extra).strip()


SAMPLES = [
    ("xvid_bframes.avi", v("mpeg4", extra="-vtag XVID -bf 2"), MP3, {}),
    ("divx3.avi", v("msmpeg4", extra="-vtag DIV3"), MP3, {}),
    ("msmpeg4v2.avi", v("msmpeg4v2"), MP3, {}),
    ("h264_ac3.avi", X264, "-c:a ac3", {}),
    ("mjpeg_pcm.avi", v("mjpeg", "yuvj420p"), PCM, {}),
    ("dv_pcm.avi", v("dvvideo", "yuv420p"), PCM, {"size": "720x576"}),
    ("huffyuv.avi", v("huffyuv", "yuv422p"), PCM, {}),
    ("ffvhuff.avi", v("ffvhuff", "yuv420p"), PCM, {}),
    ("utvideo.avi", v("utvideo", "yuv420p"), PCM, {}),
    ("magicyuv.avi", v("magicyuv", "yuv420p"), PCM, {}),
    ("raw_rgb.avi", v("rawvideo", "bgr24"), PCM, {}),
    ("raw_yuv420.avi", v("rawvideo", "yuv420p"), PCM, {}),
    ("raw_uyvy.avi", v("rawvideo", "uyvy422"), PCM, {}),
    ("msvideo1.avi", v("msvideo1", "rgb555le"), PCM, {}),
    ("msrle.avi", v("msrle", "pal8"), PCM, {}),
    ("cinepak.avi", v("cinepak"), PCM, {}),
    ("zmbv.avi", v("zmbv", "bgr0"), PCM, {}),
    ("h261.avi", v("h261", "yuv420p"), PCM, {"size": "352x288"}),
    ("wmv2_wma2.avi", v("wmv2"), "-c:a wmav2", {}),
    ("adpcm_ms.avi", v("mpeg4"), "-c:a adpcm_ms", {}),
    ("adpcm_ima.avi", v("mpeg4"), "-c:a adpcm_ima_wav", {}),
    ("adpcm_yamaha.avi", v("mpeg4"), "-c:a adpcm_yamaha", {}),
    ("pcm_u8.avi", v("mpeg4"), "-c:a pcm_u8", {}),
    ("h264_aac.mov", X264, AAC, {}),
    ("hevc8.mov", v("libx265", "yuv420p", "-preset ultrafast -tag:v hvc1 -x265-params log-level=error"), AAC, {}),
    ("hevc10.mov", v("libx265", "yuv420p10le", "-preset ultrafast -tag:v hvc1 -x265-params log-level=error"), AAC, {}),
    ("prores422.mov", v("prores_ks", "yuv422p10le", "-profile:v 2"), "-c:a pcm_s24be", {}),
    ("prores4444.mov", v("prores_ks", "yuva444p10le", "-profile:v 4444"), "-c:a pcm_s24be", {}),
    ("alac.mov", X264, "-c:a alac", {}),
    ("mjpeg.mov", v("mjpeg", "yuvj420p"), PCM, {}),
    ("dnxhr.mov", v("dnxhd", "yuv422p", "-profile:v dnxhr_sq"), PCM, {}),
    ("cineform.mov", v("cfhd", "yuv422p10le"), PCM, {}),
    ("qtrle.mov", v("qtrle", "rgb24"), PCM, {}),
    ("cinepak.mov", v("cinepak"), PCM, {}),
    # ffmpeg's RPZA and Graphics encoders mark every frame as a key frame, so the
    # picture right after a seek is incomplete for these two, with any player.
    ("rpza.mov", v("rpza", "rgb555le"), PCM, {}),
    ("smc.mov", v("smc", "pal8"), PCM, {}),
    ("dv.mov", v("dvvideo", "yuv420p"), PCM, {"size": "720x576"}),
    ("png.mov", v("png", "rgb24"), PCM, {}),
    ("jpeg2000.mov", v("jpeg2000", "yuv420p"), PCM, {}),
    ("tiff.mov", v("tiff", "rgb24"), PCM, {}),
    ("raw_uyvy.mov", v("rawvideo", "uyvy422"), PCM, {}),
    ("v210.mov", v("v210", "yuv422p10le"), PCM, {}),
    ("r210.mov", v("r210", "gbrp10le"), PCM, {}),
    ("svq1.mov", v("svq1", "yuv410p"), PCM, {}),
    ("ima_qt.mov", v("mpeg4"), "-c:a adpcm_ima_qt", {}),
    ("pcm_s8.mov", v("mpeg4"), "-c:a pcm_s8", {}),
    ("pcm_alaw.mov", v("mpeg4"), "-c:a pcm_alaw", {}),
    ("two_audio.mov", X264, AAC, {"tracks": 2}),
    ("timecode.mov", X264, AAC, {"extra": "-timecode 01:00:00:00"}),
    ("chapters.mov", X264, AAC, {"chapters": True, "check": "chapters"}),
    ("rotated.mov", X264, AAC, {"rotate": True, "check": "rotated"}),
    ("mpeg2.mxf", v("mpeg2video", "yuv422p"), PCM, {}),
    ("dnxhr.mxf", v("dnxhd", "yuv422p", "-profile:v dnxhr_sq"), PCM, {}),
    ("raw.dv", v("dvvideo", "yuv420p"), PCM, {"size": "720x576"}),
]


def run(args):
    subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + args,
                   check=True, timeout=120)


def make(out, sample):
    name, video, audio, opt = sample
    path = os.path.join(out, name)
    size = opt.get("size", "320x180")
    args = ["-f", "lavfi", "-i", f"testsrc2=size={size}:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"]
    tracks = opt.get("tracks", 1)
    if tracks == 2:
        args += ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
                 "-map", "0:v", "-map", "1:a", "-map", "2:a"]
    if opt.get("chapters"):
        meta = path + ".meta"
        with open(meta, "w", encoding="utf-8") as handle:
            handle.write(";FFMETADATA1\n")
            for i in range(3):
                handle.write(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={i * 2000}\n"
                             f"END={(i + 1) * 2000}\ntitle=Part {i + 1}\n")
        args += ["-i", meta, "-map_chapters", "2"]
    args += video.split() + audio.split() + ["-ac", "2"]
    args += opt.get("extra", "").split() + ["-t", SECONDS]
    if opt.get("rotate"):
        flat = path + ".flat.mov"
        run(args + [flat])
        run(["-display_rotation", "90", "-i", flat, "-c", "copy", path])
        os.remove(flat)
    else:
        run(args + [path])
    if opt.get("chapters"):
        os.remove(path + ".meta")
    return f"{name}\t{tracks}\t{opt.get('check', '-')}\n"


def main():
    if len(sys.argv) != 2:
        print("usage: gen_samples.py <dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        rows = list(pool.map(lambda s: make(out, s), SAMPLES))
    with open(os.path.join(out, "list.tsv"), "w", encoding="utf-8") as handle:
        handle.writelines(rows)
    print(f"gen_samples: {len(rows)} files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
