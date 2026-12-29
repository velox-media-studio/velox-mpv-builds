#!/usr/bin/env python3
"""Convert a binary P6 PPM from the host app screenshot into PNG."""
import struct
import sys
import zlib


def chunk(kind, data):
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    )


def main():
    if len(sys.argv) != 3:
        print("usage: ppm_to_png.py <in.ppm> <out.png>", file=sys.stderr)
        return 2
    with open(sys.argv[1], "rb") as handle:
        data = handle.read()
    if not data.startswith(b"P6"):
        raise SystemExit("not a P6 PPM")
    pos = 2
    tokens = []
    while len(tokens) < 3:
        while pos < len(data) and data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while pos < len(data) and data[pos:pos + 1] != b"\n":
                pos += 1
            continue
        start = pos
        while pos < len(data) and not data[pos:pos + 1].isspace():
            pos += 1
        tokens.append(int(data[start:pos]))
    pos += 1
    width, height, maxval = tokens
    if maxval != 255:
        raise SystemExit(f"unsupported maxval {maxval}")
    rgb = data[pos:]
    expected = width * height * 3
    if len(rgb) < expected:
        raise SystemExit("truncated PPM data")
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        start = y * width * 3
        raw.extend(rgb[start:start + width * 3])
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    with open(sys.argv[2], "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n")
        handle.write(chunk(b"IHDR", ihdr))
        handle.write(chunk(b"IDAT", zlib.compress(bytes(raw), 6)))
        handle.write(chunk(b"IEND", b""))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
