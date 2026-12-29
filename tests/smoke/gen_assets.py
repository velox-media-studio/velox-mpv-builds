#!/usr/bin/env python3
"""Generate WAV, SRT and ASS fixtures for the smoke test."""
import math
import os
import struct
import sys
import wave


def write_wav(path):
    sample_rate = 48000
    duration = 1.2
    frames = int(sample_rate * duration)
    with wave.open(path, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(sample_rate)
        samples = bytearray()
        for i in range(frames):
            value = int(0.1 * 32767 * math.sin(2.0 * math.pi * 440.0 * i / sample_rate))
            samples += struct.pack("<h", value)
        wav.writeframes(bytes(samples))


def main():
    if len(sys.argv) != 2:
        print("usage: gen_assets.py <dir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    write_wav(os.path.join(out, "tone.wav"))
    with open(os.path.join(out, "test.srt"), "w", encoding="utf-8") as handle:
        handle.write(
            "1\n"
            "00:00:00,100 --> 00:00:01,000\n"
            "SMOKE SRT OK\n"
        )
    with open(os.path.join(out, "test.ass"), "w", encoding="utf-8") as handle:
        handle.write(
            "[Script Info]\n"
            "ScriptType: v4.00+\n"
            "PlayResX: 384\n"
            "PlayResY: 288\n"
            "\n"
            "[V4+ Styles]\n"
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, "
            "OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, "
            "ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, "
            "Alignment, MarginL, MarginR, MarginV, Encoding\n"
            "Style: Default,Sans,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,"
            "0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1\n"
            "\n"
            "[Events]\n"
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, "
            "Effect, Text\n"
            "Dialogue: 0,0:00:00.10,0:00:01.00,Default,,0,0,0,,SMOKE ASS OK\n"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
