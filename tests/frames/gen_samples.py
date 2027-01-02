#!/usr/bin/env python3
"""Make the sample files for the velox_frames test with the host ffmpeg.

Everything is synthetic. A 17-bit barcode across the top gives the frame number.
Writes the files and samples.json into the output directory, and the samples of
the format playback test into its formats/ subdirectory.
"""
import concurrent.futures
import json
import os
import subprocess
import sys

FPS = 24
BOX = 32  # of a 640 pixel wide picture
HERE = os.path.dirname(os.path.abspath(__file__))


def run(args):
    subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + args,
                   check=True, timeout=600)


def barcode():
    parts = [f"drawbox=x=0:y=0:w={BOX * 17}:h={BOX}:color=black:t=fill"]
    for bit in range(17):
        parts.append(f"drawbox=x={bit * BOX}:y=0:w={BOX}:h={BOX}:color=white:t=fill:"
                     f"enable='gte(mod(n\\,{2 ** (bit + 1)})\\,{2 ** bit})'")
    return ",".join(parts)


def source(seconds, size="640x360", extra=""):
    video = ["-f", "lavfi", "-i", f"testsrc2=size={size}:rate={FPS}:duration={seconds}"]
    audio = ["-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration={seconds}"]
    return video + audio, barcode() + extra


def x264(gop, bframes=3):
    return ["-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-bf", str(bframes),
            "-g", str(gop), "-keyint_min", str(gop), "-sc_threshold", "0", "-b:v", "1M"]


def x265(gop, pix="yuv420p", params=""):
    return ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", pix, "-b:v", "1M",
            "-tag:v", "hvc1", "-x265-params",
            f"keyint={gop}:min-keyint={gop}:scenecut=0:bframes=3:log-level=error" + params]


def hdr(transfer):
    """SDR pictures carried as PQ or HLG, SDR white at 203 nits."""
    linear = "pow(val/65535\\,2.4)"
    if transfer == "smpte2084":
        y = "pow(val/65535*203/10000\\,0.1593017578125)"
        curve = f"65535*pow((0.8359375+18.8515625*{y})/(1+18.6875*{y})\\,78.84375)"
    else:  # HLG: SDR white at signal 0.75 of a 1000 nit display
        scene = "val/65535*0.26496"
        curve = (f"65535*if(lte({scene}\\,1/12)\\,sqrt(3*{scene})\\,"
                 f"0.17883277*log(12*{scene}-0.28466892)+0.55991073)")
    curve = curve.replace("val/65535", "(val/65535)")
    return ("format=gbrp16le,"
            f"lutrgb=r='65535*{linear}':g='65535*{linear}':b='65535*{linear}',"
            "colorchannelmixer=rr=0.6274:rg=0.3293:rb=0.0433:gr=0.0691:gg=0.9195:gb=0.0114:"
            "br=0.0164:bg=0.0880:bb=0.8956,"
            f"lutrgb=r='{curve}':g='{curve}':b='{curve}',"
            "scale=out_color_matrix=bt2020:out_range=tv,format=yuv420p10le,"
            f"setparams=color_primaries=bt2020:color_trc={transfer}:colorspace=bt2020nc")


def encode(out, name, seconds, video, audio=("-c:a", "aac"), size="640x360", extra="",
           after=()):
    inputs, filters = source(seconds, size, extra)
    run(inputs + ["-vf", filters] + video + list(audio) + list(after) +
        [os.path.join(out, name)])


def remux(out, name, src, args=(), before=()):
    run(list(before) + ["-i", os.path.join(out, src), "-c", "copy"] + list(args) +
        [os.path.join(out, name)])


def element(data, at):
    """(ID, header length, size) of the Matroska element at a position."""
    id_length = 9 - data[at].bit_length()
    size_length = 9 - data[at + id_length].bit_length()
    size = int.from_bytes(data[at + id_length:at + id_length + size_length], "big")
    return (int.from_bytes(data[at:at + id_length], "big"), id_length + size_length,
            size - (1 << (7 * size_length)))


def void(length):
    """A Void element of exactly this many bytes (at least 9, or none)."""
    if not length:
        return b""
    return b"\xec" + ((1 << 56) | (length - 9)).to_bytes(8, "big") + bytes(length - 9)


def attach(out, name, src, size, at_end):
    """src with an attached file, ahead of the clusters or after everything."""
    font = os.path.join(out, name + ".ttf")
    with open(font, "wb") as handle:
        handle.write(os.urandom(size))
    remux(out, name, src, ["-attach", font, "-metadata:s:t", "mimetype=font/ttf"])
    os.remove(font)
    if not at_end:
        return
    with open(os.path.join(out, name), "rb") as handle:
        data = bytearray(handle.read())
    segment = sum(element(data, 0)[1:])
    _, header, _ = element(data, segment)
    body, at, children = segment + header, segment + header, []
    while at < len(data):
        ident, length, content = element(data, at)
        children.append((ident, at, length + content, length))
        at += length + content
    _, start, total, _ = next(c for c in children if c[0] == 0x1941A469)
    blob = data[start:start + total]
    data[start:start + total] = void(total)
    moved = len(data) - body
    data += blob
    data[segment + 4:body] = ((1 << 56) | (len(data) - body)).to_bytes(8, "big")

    index = next(i for i, c in enumerate(children) if c[0] == 0x114D9B74)
    _, head, room, length = children[index]
    if children[index + 1][0] == 0xEC:
        room += children[index + 1][2]
    entries, at = {}, head + length
    while at < head + children[index][2]:
        ident, size_of, content = element(data, at)
        if ident == 0x4DBB:
            fields, inner = {}, at + size_of
            while inner < at + size_of + content:
                field, skip, count = element(data, inner)
                fields[field] = int.from_bytes(data[inner + skip:inner + skip + count], "big")
                inner += skip + count
            entries[fields[0x53AB]] = fields[0x53AC]
        at += size_of + content
    entries[0x1941A469] = moved
    seeks = b"".join(b"\x4d\xbb\x8e\x53\xab\x84" + ident.to_bytes(4, "big") +
                     b"\x53\xac\x84" + position.to_bytes(4, "big")
                     for ident, position in entries.items())
    new = b"\x11\x4d\x9b\x74" + ((1 << 56) | len(seeks)).to_bytes(8, "big") + seeks
    data[head:head + room] = new + void(room - len(new))
    with open(os.path.join(out, name), "wb") as handle:
        handle.write(data)


def build(out, jobs):
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        for future in [pool.submit(job) for job in jobs]:
            future.result()


def main():
    if len(sys.argv) != 2:
        print("usage: gen_samples.py <dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)

    build(out, [
        lambda: encode(out, "bframes_tail.mp4", 40, x264(48, 5)),
        lambda: encode(out, "gop20.mp4", 65, x264(480)),
        lambda: encode(out, "h264.mkv", 30, x264(48)),
        lambda: encode(out, "hevc_opengop.mp4", 30, x265(48, params=":open-gop=1:b-adapt=2")),
        lambda: encode(out, "sdr.mp4", 10, x265(48, params=":colormatrix=bt709:colorprim=bt709:transfer=bt709")),
        lambda: encode(out, "pq.mp4", 10, x265(48, "yuv420p10le", ":colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc"), extra="," + hdr("smpte2084")),
        lambda: encode(out, "hlg.mkv", 10, x265(48, "yuv420p10le", ":colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc"), extra="," + hdr("arib-std-b67")),
        lambda: encode(out, "av1.mkv", 20, ["-c:v", "libsvtav1", "-preset", "12", "-pix_fmt", "yuv420p", "-g", "48"]),
        lambda: encode(out, "vp9.webm", 20, ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-g", "48", "-b:v", "1M"], audio=("-c:a", "libopus")),
        lambda: encode(out, "mpeg2.ts", 60, ["-c:v", "mpeg2video", "-g", "12", "-bf", "2", "-b:v", "4M", "-flags", "+ildct+ilme"], extra=",setfield=tff"),
        lambda: encode(out, "xvid.avi", 30, ["-c:v", "mpeg4", "-vtag", "XVID", "-bf", "2", "-g", "48", "-b:v", "2M"], audio=("-c:a", "ac3")),
        lambda: encode(out, "sar.mp4", 10, x264(48), size="640x360", extra=",setsar=4/3"),
        lambda: encode(out, "sd.mp4", 10, x264(48)),
        lambda: run(["-f", "lavfi", "-i", "sine=duration=5", "-c:a", "aac", os.path.join(out, "audio_only.mp4")]),
    ])

    build(out, [
        lambda: remux(out, "fragmented.mp4", "bframes_tail.mp4", ["-movflags", "frag_keyframe+empty_moov+default_base_moof"]),
        lambda: remux(out, "fragmented_sidx.mp4", "bframes_tail.mp4", ["-movflags", "frag_keyframe+empty_moov+default_base_moof+global_sidx+skip_trailer"]),
        lambda: remux(out, "fragmented_bare.mp4", "bframes_tail.mp4", ["-movflags", "frag_keyframe+empty_moov+skip_trailer"]),
        lambda: remux(out, "editlist.mp4", "h264.mkv", before=["-ss", "3.5"]),
        lambda: remux(out, "rotated.mp4", "sd.mp4", before=["-display_rotation", "90"]),
        lambda: remux(out, "offset.ts", "h264.mkv", ["-output_ts_offset", "3600"]),
        lambda: remux(out, "h264.ts", "h264.mkv"),
        # Files whose first timestamp is not zero (offset.ts is the TS one).
        lambda: remux(out, "start.mkv", "h264.mkv", ["-output_ts_offset", "5"]),
        lambda: remux(out, "start.mp4", "h264.mkv", ["-output_ts_offset", "5"]),
        # Picture starts 21 ms after the sound and comes first in the file.
        lambda: run(["-i", os.path.join(out, "h264.mkv"), "-itsoffset", "0.021",
                     "-i", os.path.join(out, "h264.mkv"), "-map", "1:v", "-map", "0:a",
                     "-c", "copy", os.path.join(out, "late_video.mkv")]),
        lambda: remux(out, "h264.flv", "h264.mkv"),
        lambda: attach(out, "fonts_front.mkv", "h264.mkv", 30 << 20, False),
        lambda: attach(out, "fonts_end.mkv", "h264.mkv", 30 << 20, True),
        lambda: attach(out, "fonts_small.mkv", "h264.mkv", 64 << 10, True),
        # Written to a pipe, so that the muxer cannot go back and add Cues.
        lambda: no_cues(out),
        lambda: cover(out),
    ])

    with open(os.path.join(out, "empty.mp4"), "wb"):
        pass
    with open(os.path.join(out, "bframes_tail.mp4"), "rb") as full:
        data = full.read()
    with open(os.path.join(out, "truncated.mp4"), "wb") as handle:
        handle.write(data[:len(data) // 2])
    with open(os.path.join(out, "h264.mkv"), "rb") as full:
        data = full.read()
    with open(os.path.join(out, "truncated.mkv"), "wb") as handle:
        handle.write(data[:len(data) // 2])

    subprocess.run([sys.executable, os.path.join(HERE, "..", "formats", "gen_samples.py"),
                    os.path.join(out, "formats")], check=True, timeout=900)
    return 0


def no_cues(out):
    with open(os.path.join(out, "nocues.mkv"), "wb") as handle:
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", os.path.join(out, "h264.mkv"),
                        "-c", "copy", "-f", "matroska", "pipe:1"], stdout=handle, check=True, timeout=120)


def cover(out):
    picture = os.path.join(out, "cover.png")
    run(["-f", "lavfi", "-i", "color=red:size=600x600", "-frames:v", "1", picture])
    remux(out, "cover.mkv", "h264.mkv", ["-attach", picture, "-metadata:s:t", "mimetype=image/png"])
    run(["-i", os.path.join(out, "h264.mkv"), "-i", picture, "-map", "0", "-map", "1", "-c", "copy",
         "-disposition:v:1", "attached_pic", os.path.join(out, "cover.mp4")])
    run(["-i", os.path.join(out, "audio_only.mp4"), "-i", picture, "-map", "0", "-map", "1", "-c",
         "copy", "-disposition:v:0", "attached_pic", os.path.join(out, "cover_only.mp4")])


if __name__ == "__main__":
    raise SystemExit(main())
