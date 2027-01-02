#!/usr/bin/env python3
"""Check the velox_frames functions of a built library. Started by run.sh.

usage: run.py TOOL WORK_DIR [NAME_FILTER]
Set SIMULATOR=<udid> to run the tool in a booted simulator.
"""
import concurrent.futures
import json
import os
import subprocess
import sys

FPS = 24
CANCELLED, READ_FAILED, UNSUPPORTED = -1, -2, -3
failures = []


def check(ok, name, what):
    if not ok:
        failures.append(f"{name}: {what}")
    return ok


def tool(*args, timeout=120):
    command = [TOOL, *map(str, args)]
    if os.environ.get("SIMULATOR"):
        command = ["xcrun", "simctl", "spawn", os.environ["SIMULATOR"], *command]
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "timeout"
    return done, "" if done.returncode == 0 else f"exit {done.returncode} {done.stderr[-400:]}"


class Result:
    def __init__(self, output):
        self.grabs, self.injects, self.open_cancels = [], [], []
        self.open = self.duration = None
        self.table = []
        for line in output.splitlines():
            kind, *v = line.split()
            if kind == "open":
                self.open, self.duration = int(v[0]), int(v[1])
                self.open_bytes, self.open_requests = int(v[3]), int(v[4])
            elif kind == "table":
                self.table = [int(x) for x in v]
            elif kind == "grab":
                keys = ("ms exact code time width height bar bytes requests cpu alpha number "
                        "expects").split()
                self.grabs.append(dict(zip(keys, map(int, v))))
            elif kind == "inject":
                keys = "fail after hit code next time bar".split()
                self.injects.append(dict(zip(keys, map(int, v))))
            elif kind == "open_cancel":
                self.open_cancels.append([int(x) for x in v])


def grab(path, requests, extra=()):
    done, error = tool(*extra, "grab", path, *requests)
    if error:
        check(False, os.path.basename(path), error)
        return None
    return Result(done.stdout)


PLAYER_DURATION = {}


def probe(path):
    """Presentation times of the video frames and keyframes, as the player counts them."""
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "V:0", "-show_entries",
         "packet=pts_time,dts_time,flags:format=start_time", "-of", "json", path],
        capture_output=True, text=True, timeout=120, check=True).stdout
    data = json.loads(out)
    start = float(data.get("format", {}).get("start_time", 0) or 0)
    # Ask the player: it does not use FFmpeg's start time for Matroska or MP4.
    # AVI has packets without presentation times, so ffprobe's start is kept.
    if not path.endswith(".avi"):
        done, error = tool("zero", path)
        if check(not error, os.path.basename(path), f"player: {error}"):
            shown = min(float(p.get("pts_time", p.get("dts_time")))
                        for p in data["packets"] if "D" not in p["flags"])
            position, duration = done.stdout.split()[-2:]
            start = shown - float(position)
            PLAYER_DURATION[path] = float(duration) * 1000
    frames, keys = [], []
    for packet in data.get("packets", []):
        time = packet.get("pts_time", packet.get("dts_time"))
        if time is None:
            continue
        ms = (float(time) - start) * 1000
        frames.append(ms)
        if "K" in packet["flags"]:
            keys.append(ms)
    return sorted(frames), sorted(keys)


def at_or_before(times, ms):
    """Index of the last time shown at ms (times are compared in whole ms)."""
    best = 0
    for i, t in enumerate(times):
        if max(0, round(t)) <= ms:
            best = i
    return best


def expect_picture(name, g, want_ms, want_bar=None, slack=1):
    if not check(g["code"] == 0, name, f"grab {g['ms']} exact={g['exact']} gave {g['code']}"):
        return
    check(abs(g["time"] - want_ms) <= slack, name,
          f"grab {g['ms']} exact={g['exact']}: time {g['time']}, wanted {want_ms:.0f}")
    check(g["alpha"] == 1, name, "alpha is not 255")
    if want_bar is not None:
        check(g["bar"] == want_bar, name,
              f"grab {g['ms']} exact={g['exact']}: frame {g['bar']}, wanted {want_bar}")


def check_indexed(name, base=0, hw=1, bar=True, most_open=None):
    """Containers with a keyframe table: the table, every entry, times between."""
    path = os.path.join(MEDIA, name)
    frames, keys = probe(path)
    shown = [t for t in frames if round(t) >= 0]
    want_keys = sorted({max(0, round(t)) for t in keys})
    last = int(frames[-1])
    between = [1, last // 7, last // 3, last // 2 + 13, last - 1, last + 5000]
    extra = ["--hw", hw] + (["--barcode", "0.05"] if bar else [])
    r = grab(path, ["sweep", *between, *(f"x:{ms}" for ms in between),
                    f"inject:{last // 2}"], extra)
    if r is None or not check(r.open == 0, name, f"open gave {r.open}"):
        return
    if most_open:
        check(r.open_bytes <= most_open, name, f"open read {r.open_bytes} bytes")
    check(len(r.table) == len(want_keys) and
          all(abs(a - b) <= 1 for a, b in zip(r.table, want_keys)), name,
          f"table {r.table[:6]}... ({len(r.table)}), ffprobe {want_keys[:6]}... ({len(want_keys)})")
    # The player's timeline of a late-starting MP4 does not begin at zero.
    length = last - max(0, round(shown[0])) + 1000 / FPS
    # A Matroska file that starts late counts the gap in its duration, and so
    # does the player.
    same = abs(r.duration - PLAYER_DURATION.get(path, -1e9)) <= 50
    check(r.duration > 0 and (same or abs(r.duration - length) < 1500), name,
          f"duration {r.duration}, last frame {last}")

    def bar_of(t):
        return base + at_or_before(frames, round(t)) if bar else None

    count = len(r.table)
    for t, g in zip(r.table, r.grabs[:count]):
        # A keyframe cut off by an edit list shows the first frame of the edit.
        cut = any(round(k) < 0 for k in keys) and t == 0
        expect_picture(name, g, 0 if cut else t, bar_of(shown[0] if cut else t))
    for ms, g in zip(between, r.grabs[count:count + len(between)]):
        key = r.table[max(0, len([t for t in r.table if t <= ms]) - 1)]
        cut = any(round(k) < 0 for k in keys) and key == 0
        expect_picture(name, g, 0 if cut else key, bar_of(shown[0] if cut else key))
    for ms, g in zip(between, r.grabs[count + len(between):]):
        i = at_or_before(frames, ms)
        # Without presentation times (AVI) a time may be off by the reorder delay.
        expect_picture(name, g, max(0, round(frames[i])), base + i if bar else None,
                       slack=1 if bar else 90)
    check_injects(name, r, bar_of(r.table[max(0, len([t for t in r.table if t <= last // 2]) - 1)]))
    check_open_cancel(name, r)
    record(name, r)


def check_unindexed(name, hw=1, gap=2100, base=0, table=False):
    """Seeking by time or by byte position: at or before, and not far before."""
    path = os.path.join(MEDIA, name)
    frames, keys = probe(path)
    last = int(frames[-1])
    between = [0, 1500, last // 7, last // 3, last // 2 + 13, last - 1, last + 5000]
    r = grab(path, [*between, *(f"x:{ms}" for ms in between), f"inject:{last // 2}"],
             ["--hw", hw, "--barcode", "0.05"])
    if r is None or not check(r.open == 0, name, f"open gave {r.open}"):
        return
    check(table or not r.table, name, "unexpected keyframe table")
    check(abs(r.duration - round(last)) <= 300, name, f"duration {r.duration}, last frame {last}")
    for ms, g in zip(between, r.grabs[:len(between)]):
        if not check(g["code"] == 0, name, f"grab {ms} gave {g['code']}"):
            continue
        near = min(range(len(keys)), key=lambda i: abs(keys[i] - g["time"]))
        check(abs(keys[near] - g["time"]) <= 1, name, f"grab {ms}: {g['time']} is no keyframe")
        check(g["time"] <= max(ms, keys[0]) + 1 and min(ms, last) - g["time"] <= gap, name,
              f"grab {ms}: keyframe {g['time']}")
        check(g["bar"] == base + at_or_before(frames, g["time"]), name,
              f"grab {ms}: frame {g['bar']} at {g['time']}")
    for ms, g in zip(between, r.grabs[len(between):]):
        i = at_or_before(frames, ms)
        expect_picture(name, g, max(0, round(frames[i])), base + i)
    check_injects(name, r, None)
    check_open_cancel(name, r)
    record(name, r)


def check_injects(name, r, bar):
    hit = 0
    for i in r.injects:
        wanted = READ_FAILED if i["fail"] else CANCELLED
        if i["code"]:
            hit += 1
            check(i["code"] == wanted, name, f"inject {i['fail']}/{i['after']} gave {i['code']}")
        check(i["next"] == 0, name, f"grab after inject {i['fail']}/{i['after']} gave {i['next']}")
        if bar is not None:
            check(i["bar"] == bar, name,
                  f"after inject {i['fail']}/{i['after']}: frame {i['bar']}, wanted {bar}")
    check(hit >= 2, name, f"only {hit} injections took effect")


def check_open_cancel(name, r):
    before, during = r.open_cancels
    check(before[2] == CANCELLED and before[3] == 0, name, f"open while cancelled: {before}")
    check(during[2] in (0, CANCELLED) and (during[2] == 0) == bool(during[3]), name,
          f"open cancelled part way: {during}")


rows = {}


def record(name, r):
    ok = [g for g in r.grabs if g["code"] == 0 and not g["exact"]]
    rows[name] = (os.path.getsize(os.path.join(MEDIA, name)), r.open_bytes, r.open_requests,
                  sum(g["bytes"] for g in ok) // max(1, len(ok)),
                  sum(g["requests"] for g in ok) / max(1, len(ok)),
                  sum(g["expects"] for g in ok))


def check_refused(name):
    r = grab(os.path.join(MEDIA, name), [])
    if r is not None:
        check(r.open == UNSUPPORTED, name, f"open gave {r.open}, wanted -3")
        check(r.open_bytes < max(2 << 20, os.path.getsize(os.path.join(MEDIA, name)) // 2), name,
              f"read {r.open_bytes} bytes to refuse")


def reference(path, index, width, height):
    done = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", path, "-map", "0:V:0", "-vf",
         f"select=eq(n\\,{index}),scale={width}:{height}:flags=area", "-frames:v", "1",
         "-pix_fmt", "bgra", "-f", "rawvideo", "-"], capture_output=True, timeout=120)
    return done.stdout


def difference(a, b):
    """Mean absolute difference of the colour bytes of two BGRA pictures."""
    if len(a) != len(b) or not a:
        return 255.0
    total = sum(abs(x - y) for c in range(3) for x, y in zip(a[c::4], b[c::4]))
    return total / (len(a) // 4 * 3)


def picture(name, ms, hw, side=480, exact=False, tag=""):
    out = os.path.join(WORK, "pictures", f"{name}.{hw}{tag}")
    os.makedirs(out, exist_ok=True)
    r = grab(os.path.join(MEDIA, name), [f"x:{ms}" if exact else ms],
             ["--hw", hw, "--side", side, "--dump", out])
    if r is None or not r.grabs or r.grabs[0]["code"]:
        check(False, name, f"no picture at {ms} (open {r and r.open}, "
              f"grab {r and r.grabs and r.grabs[0]['code']})")
        return None
    g = r.grabs[0]
    with open(os.path.join(out, f"{g['number']}.bgra"), "rb") as handle:
        return g, handle.read(), r


def compare_with_ffmpeg(name, ms=3000, hw=1, limit=8.0, size=None):
    """The same frame as ffmpeg decodes, scaled and turned the same way."""
    got = picture(name, ms, hw)
    if not got:
        return None
    g, pixels, r = got
    path = os.path.join(MEDIA, name)
    frames, _ = probe(path)
    if size:
        check((g["width"], g["height"]) == size, name, f"size {g['width']}x{g['height']}")
    want = reference(path, at_or_before(frames, g["time"]), g["width"], g["height"])
    d = difference(pixels, want)
    check(d <= limit, name, f"hw={hw}: differs from ffmpeg by {d:.1f}")
    return d, r


def check_format(row):
    name = os.path.join("formats", row.split("\t")[0])
    # Every sample of these is flagged as a keyframe although it only holds
    # changes, so any seek shows a partial picture: only check that one comes.
    limit = 255.0 if row.startswith(("rpza.", "smc.")) else 14.0
    result = compare_with_ffmpeg(name, limit=limit)
    if result:
        differences[name] = round(result[0], 1)
        record(name, result[1])


differences = {}


def check_colours():
    """HDR: the VideoToolbox path and the portable one give close pictures."""
    sheet = []
    for name in ("sdr.mp4", "pq.mp4", "hlg.mkv"):
        hard, soft = picture(name, 4000, 1), picture(name, 4000, 0)
        if not hard or not soft:
            continue
        d = difference(hard[1], soft[1])
        differences[f"{name} hardware/portable"] = round(d, 1)
        check(d <= 8.0, name, f"hardware and portable paths differ by {d:.1f}")
        sheet.append((name, hard, soft))
    if len(sheet) == 3:
        for _, hard, soft in sheet[1:]:
            for path, (g, pixels, _) in (("hardware", hard), ("portable", soft)):
                d = difference(pixels, sheet[0][1 if path == "hardware" else 2][1])
                differences[f"{_name(sheet, hard)} {path} vs SDR"] = round(d, 1)
        inputs, order = [], []
        for name, hard, soft in sheet:
            for kind, (g, pixels, _) in (("hw", hard), ("sw", soft)):
                raw = os.path.join(WORK, "pictures", f"sheet-{name}-{kind}.bgra")
                with open(raw, "wb") as handle:
                    handle.write(pixels)
                inputs += ["-f", "rawvideo", "-pix_fmt", "bgra", "-s", f"{g['width']}x{g['height']}",
                           "-i", raw]
        order = "[0][2][4]hstack=3[top];[1][3][5]hstack=3[bottom];[top][bottom]vstack"
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *inputs, "-filter_complex",
                        order, "-frames:v", "1", os.path.join(WORK, "hdr_compare.png")],
                       check=True, timeout=60)


def _name(sheet, hard):
    return next(name for name, h, _ in sheet if h is hard)


def check_memory_and_mpv():
    for name, hw in (("h264.mkv", 1), ("bframes_tail.mp4", 0), ("mpeg2.ts", 1)):
        done, error = tool("--hw", hw, "loop", os.path.join(MEDIA, name), 300, timeout=600)
        if check(not error, name, f"loop: {error}"):
            _, rounds, failed, before, after, peak = done.stdout.split()
            print(f"loop {name} hw={hw}: {rounds} rounds, footprint {before} -> {after} MB "
                  f"(peak {peak})")
            check(int(failed) == 0, name, f"{failed} rounds failed")
            # 300 rounds of bframes_tail.mp4 grow by 4 to 16 MB from one run to
            # the next (mean 9 MB), and one run reached 17. 1500 rounds grow no
            # more than that, so it is the allocator and not a leak.
            check(float(after) - float(before) < 20, name, f"footprint {before} -> {after} MB")
    done, error = tool("mpv", os.path.join(MEDIA, "h264.mkv"))
    if check(not error, "mpv", error):
        _, grabs, failed, errors, playing, first, last, frame = done.stdout.split()[-8:]
        print(f"mpv: {grabs} grabs, {failed} failed, playback {first} -> {last} s")
        check(int(failed) == 0 and int(errors) == 0 and playing == "1" and
              float(last) - float(first) > 1.5, "mpv", done.stdout)


def main():
    listing = os.path.join(MEDIA, "formats", "list.tsv")
    with open(listing, encoding="utf-8") as handle:
        formats = handle.read().splitlines()
    indexed = [("bframes_tail.mp4", 0), ("gop20.mp4", 0), ("h264.mkv", 0), ("hevc_opengop.mp4", 0),
               ("av1.mkv", 0), ("vp9.webm", 0), ("editlist.mp4", 48),
               ("cover.mkv", 0), ("cover.mp4", 0), ("sd.mp4", 0),
               ("start.mkv", 0), ("start.mp4", 0), ("late_video.mkv", 0)]
    jobs = [lambda n=n, b=b: check_indexed(n, b) for n, b in indexed]
    # Attached files must not be read.
    jobs += [lambda n=n: check_indexed(n, most_open=2 << 20)
             for n in ("fonts_front.mkv", "fonts_end.mkv", "fonts_small.mkv")]
    jobs += [lambda n=n: check_indexed(n, hw=0) for n in ("h264.mkv", "hevc_opengop.mp4")]
    # B-frames of MPEG-4 in AVI have no presentation times to compare frames with.
    jobs += [lambda: check_indexed("xvid.avi", bar=False)]
    jobs += [lambda n=n: check_unindexed(n) for n in ("fragmented.mp4", "fragmented_sidx.mp4",
                                                      "h264.ts", "offset.ts")]
    jobs += [lambda: check_unindexed("mpeg2.ts", gap=1100)]
    jobs += [lambda n=n: check_refused(n) for n in (
        "nocues.mkv", "audio_only.mp4", "cover_only.mp4", "empty.mp4", "truncated.mp4",
        "truncated.mkv", "fragmented_bare.mp4", "h264.flv")]
    jobs += [lambda: compare_with_ffmpeg("rotated.mp4", size=(270, 480)),
             lambda: compare_with_ffmpeg("rotated.mp4", hw=0, size=(270, 480)),
             lambda: compare_with_ffmpeg("sar.mp4", size=(480, 203)),
             lambda: compare_with_ffmpeg("sd.mp4", hw=0),
             check_colours]
    jobs += [lambda row=row: check_format(row) for row in formats]
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        for future in [pool.submit(job) for job in jobs]:
            future.result()
    check_memory_and_mpv()

    print("\nfile\tsize\topen bytes\topen requests\tgrab bytes\tgrab requests\texpects")
    for name in sorted(rows):
        size, open_bytes, open_requests, bytes_, requests, expects = rows[name]
        print(f"{name}\t{size}\t{open_bytes}\t{open_requests}\t{bytes_}\t{requests:.1f}\t{expects}")
    print("\npicture differences (mean, 0..255):")
    for name, value in sorted(differences.items()):
        print(f"  {value}\t{name}")
    print(f"\nframes: {len(formats)} format samples, {len(failures)} failures")
    for line in failures[:60]:
        print("FAIL", line)
    return 1 if failures else 0


if __name__ == "__main__":
    TOOL, WORK = sys.argv[1], sys.argv[2]
    MEDIA = os.path.join(WORK, "media")
    raise SystemExit(main())
