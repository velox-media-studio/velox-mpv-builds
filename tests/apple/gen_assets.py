#!/usr/bin/env python3
"""Generate PNG fixtures for the Apple render test."""
import os
import struct
import sys
import zlib


def write_png(path, width, height, pixel_fn):
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            r, g, b, a = pixel_fn(x, y)
            raw.extend((r, g, b, a))

    def chunk(kind, data):
        return (
            struct.pack(">I", len(data))
            + kind
            + data
            + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
        )

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    with open(path, "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n")
        handle.write(chunk(b"IHDR", ihdr))
        handle.write(chunk(b"IDAT", zlib.compress(bytes(raw), 9)))
        handle.write(chunk(b"IEND", b""))


def four_color(x, y):
    if y < 180:
        if x < 320:
            return 255, 0, 0, 255
        return 0, 255, 0, 255
    if x < 320:
        return 0, 0, 255, 255
    return 255, 255, 0, 255


def main():
    if len(sys.argv) != 2:
        print("usage: gen_assets.py <dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    write_png(os.path.join(out, "quadrants.png"), 640, 360, four_color)
    write_png(os.path.join(out, "portrait.png"), 320, 400,
              lambda x, y: (0, 255, 255, 255))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
