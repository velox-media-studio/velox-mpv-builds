#!/usr/bin/env python3
"""Generate a still PNG and a Chinese SRT for the Android subtitle test."""
import os
import struct
import sys
import zlib


def write_png(path, width, height, rgb):
    raw = bytearray()
    row = bytes(rgb) * width
    for _ in range(height):
        raw.append(0)
        raw.extend(row)

    def chunk(kind, data):
        body = kind + data
        return (
            struct.pack(">I", len(data))
            + body
            + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
        )

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as handle:
        handle.write(png)


def main():
    if len(sys.argv) != 2:
        print("usage: gen_fixtures.py <dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    write_png(os.path.join(out, "subtitle-bg.png"), 640, 360, (32, 48, 80))
    with open(os.path.join(out, "zh.srt"), "w", encoding="utf-8") as handle:
        handle.write(
            "1\n"
            "00:00:00,000 --> 00:01:00,000\n"
            "\u4f60\u597d\u4e16\u754c \u4e2d\u6587\u5b57\u5e55\u6d4b\u8bd5\n"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
