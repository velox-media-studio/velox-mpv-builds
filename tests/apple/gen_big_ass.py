#!/usr/bin/env python3
"""Write an ASS file with many styled events on screen at once.

usage: gen_big_ass.py OUTFILE
"""
import sys

HEAD = """[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Helvetica,48,&H00FFFFFF,&H000000FF,&H00202020,&H80000000,0,0,0,0,100,100,0,0,1,3,2,7,0,0,0,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""


def main() -> None:
    with open(sys.argv[1], "w", encoding="utf-8") as out:
        out.write(HEAD)
        for i in range(240):
            x, y = 20 + (i % 8) * 235, 10 + (i // 8) * 35
            tags = "\\pos(%d,%d)\\1c&H%06X&\\frz%d\\blur%d\\alpha&H%02X&" % (
                x, y, (i * 7919) % 0xFFFFFF, i % 20 - 10, i % 4, (i * 3) % 128)
            out.write("Dialogue: %d,0:00:00.00,0:00:03.00,Default,,0,0,0,,{%s}字幕 line %03d\n"
                      % (i % 3, tags, i))


if __name__ == "__main__":
    main()
