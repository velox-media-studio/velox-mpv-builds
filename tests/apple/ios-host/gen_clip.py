#!/usr/bin/env python3
"""Generate a short animated PNG/PCM QuickTime clip and an external SRT file.

The clip is written with only Python's standard library so the iOS host test
does not depend on a host ffmpeg installation. The video track uses PNG frames
(decoded by our libmpv build) and the audio track is 48 kHz mono 16-bit PCM.
"""
import math
import os
import struct
import sys
import zlib


def png_chunk(kind, data):
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    )


def make_png(width, height, frame_no, frames):
    raw = bytearray()
    # Three moving color bands plus a bright square, so every frame differs.
    shift = (frame_no * 12) % width
    for y in range(height):
        raw.append(0)
        for x in range(width):
            band = ((x + shift) * 3) // width
            if band == 0:
                r, g, b = 220, 40, 40
            elif band == 1:
                r, g, b = 40, 200, 60
            else:
                r, g, b = 40, 70, 220
            bx = (shift * 2) % (width - 40)
            by = (frame_no * (height - 40)) // max(1, frames - 1)
            if bx <= x < bx + 40 and by <= y < by + 40:
                r, g, b = 250, 220, 30
            raw.extend((r, g, b, 255))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + png_chunk(b"IEND", b"")
    )


def box(kind, payload):
    return struct.pack(">I", 8 + len(payload)) + kind + payload


def full_box(kind, version, flags, payload):
    return box(kind, struct.pack(">I", (version << 24) | flags) + payload)


def mvhd(timescale, duration, next_track_id):
    matrix = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000]
    payload = (
        struct.pack(">IIII", 0, 0, timescale, duration)
        + struct.pack(">I", 0x00010000)
        + struct.pack(">H", 0x0100)
        + b"\x00" * 10
        + struct.pack(">9I", *matrix)
        + b"\x00" * 24
        + struct.pack(">I", next_track_id)
    )
    return full_box(b"mvhd", 0, 0, payload)


def tkhd(track_id, duration, width, height, volume, is_audio):
    matrix = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000]
    flags = 3
    payload = (
        struct.pack(">IIII", 0, 0, track_id, 0)
        + struct.pack(">I", duration)
        + b"\x00" * 8
        + struct.pack(">H", 0)
        + struct.pack(">H", 0)
        + struct.pack(">H", 0x0100 if is_audio else 0)
        + struct.pack(">H", 0)
        + struct.pack(">9I", *matrix)
        + struct.pack(">II", (width << 16) if width else 0, (height << 16) if height else 0)
    )
    return full_box(b"tkhd", 0, flags, payload)


def mdhd(timescale, duration):
    return full_box(
        b"mdhd",
        0,
        0,
        struct.pack(">IIIIHH", 0, 0, timescale, duration, 0, 0),
    )


def hdlr(kind):
    return full_box(b"hdlr", 0, 0, struct.pack(">I", 0) + kind + b"\x00" * 12 + b"\x00")


def dref():
    url = full_box(b"url ", 0, 1, b"")
    return full_box(b"dref", 0, 0, struct.pack(">I", 1) + url)


def stbl(entries):
    count = struct.pack(">I", len(entries))
    return box(b"stbl", count[0:0] + b"".join(entries))


def stsd(entry):
    return full_box(b"stsd", 0, 0, struct.pack(">I", 1) + entry)


def video_sample_entry(width, height):
    payload = (
        b"\x00" * 6
        + struct.pack(">H", 1)
        + struct.pack(">HH", 0, 0)
        + struct.pack(">3I", 0, 0, 0)
        + struct.pack(">HH", width, height)
        + struct.pack(">II", 0x00480000, 0x00480000)
        + struct.pack(">I", 0)
        + struct.pack(">H", 1)
        + b"\x00" * 32
        + struct.pack(">H", 24)
        + struct.pack(">h", -1)
    )
    return box(b"png ", payload)


def audio_sample_entry(channels, sample_size, sample_rate):
    payload = (
        b"\x00" * 6
        + struct.pack(">H", 1)
        + struct.pack(">HHI", 0, 0, 0)
        + struct.pack(">HHHHI", channels, sample_size, 0, 0, sample_rate << 16)
    )
    return box(b"sowt", payload)


def make_mov(path, width, height, fps, seconds, audio_rate=48000):
    frame_count = fps * seconds
    pngs = [make_png(width, height, i, frame_count) for i in range(frame_count)]

    audio_frames = audio_rate * seconds
    pcm = bytearray()
    for i in range(audio_frames):
        value = int(0.15 * 32767 * math.sin(2 * math.pi * 440.0 * i / audio_rate))
        pcm.extend(struct.pack("<h", value))
    pcm = bytes(pcm)

    ftyp = box(b"ftyp", b"qt  " + struct.pack(">I", 0x200) + b"qt  ")
    audio_offset = len(ftyp) + 8 + sum(len(p) for p in pngs)
    video_offset = len(ftyp) + 8
    mdat = box(b"mdat", b"".join(pngs) + pcm)

    video_stbl = stbl([
        stsd(video_sample_entry(width, height)),
        full_box(b"stts", 0, 0, struct.pack(">III", 1, frame_count, 1)),
        full_box(b"stsc", 0, 0, struct.pack(">IIII", 1, 1, frame_count, 1)),
        full_box(
            b"stsz",
            0,
            0,
            struct.pack(">II", 0, frame_count)
            + b"".join(struct.pack(">I", len(p)) for p in pngs),
        ),
        full_box(b"stco", 0, 0, struct.pack(">II", 1, video_offset)),
    ])
    video_minf = box(
        b"minf",
        full_box(b"vmhd", 0, 1, struct.pack(">HHHH", 0, 0, 0, 0))
        + box(b"dinf", dref())
        + video_stbl,
    )
    video_trak = box(
        b"trak",
        tkhd(1, seconds * 1000, width, height, 0, False)
        + box(b"mdia", mdhd(fps, frame_count) + hdlr(b"vide") + video_minf),
    )

    audio_stbl = stbl([
        stsd(audio_sample_entry(1, 16, audio_rate)),
        full_box(b"stts", 0, 0, struct.pack(">III", 1, audio_frames, 1)),
        full_box(b"stsc", 0, 0, struct.pack(">IIII", 1, 1, audio_frames, 1)),
        full_box(b"stsz", 0, 0, struct.pack(">II", 2, audio_frames)),
        full_box(b"stco", 0, 0, struct.pack(">II", 1, audio_offset)),
    ])
    audio_minf = box(
        b"minf",
        full_box(b"smhd", 0, 0, struct.pack(">HH", 0, 0))
        + box(b"dinf", dref())
        + audio_stbl,
    )
    audio_trak = box(
        b"trak",
        tkhd(2, seconds * 1000, 0, 0, 0, True)
        + box(b"mdia", mdhd(audio_rate, audio_frames) + hdlr(b"soun") + audio_minf),
    )

    moov = box(b"moov", mvhd(1000, seconds * 1000, 3) + video_trak + audio_trak)
    with open(path, "wb") as handle:
        handle.write(ftyp + mdat + moov)


def main():
    if len(sys.argv) != 2:
        print("usage: gen_clip.py <out-dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    make_mov(os.path.join(out, "host-clip.mov"), 320, 180, 10, 3)
    with open(os.path.join(out, "host-clip.srt"), "w", encoding="utf-8") as handle:
        handle.write(
            "1\n"
            "00:00:00,200 --> 00:00:02,800\n"
            "VELOX IOS HOST OK\n"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
