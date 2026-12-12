#!/usr/bin/env python3
"""REDESIGN-3 colour-coverage estimate per screenshot (docs/design/tokens.md rule 2, "60-30-10 per screen").

Usage: python3 tools/color_coverage.py shot1.png [shot2.png ...]

Classifies every pixel as green (#00FF00 family), pink (#E24CF8 family), coral/red (urgency),
data (crowd yellow/orange) or neutral (black, greys, white), and prints the share of each, plus
"pink/accent" = pink / (green + pink).
Rule: neutral dominates, green is the main accent, pink is present in a small dose (the 7-10% vs
2-4% budget means pink is roughly 15-35% of green+pink), coral only when something is urgent.
Text, strokes and 7-8% tints cover few saturated pixels, so absolute shares stay far below the
budget; the check flags a screen when pink is missing (< 0.05%), dominates (pink/accent > 50%),
or green is missing (< 0.3%).

Stdlib only (zlib PNG decoder: 8-bit RGB/RGBA, non-interlaced, as written by `simctl io screenshot`).
"""
import struct
import sys
import zlib


def read_png(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: not a PNG")
    pos, idat = 8, b""
    width = height = channels = None
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or ctype not in (2, 6) or interlace:
                raise ValueError(f"{path}: only 8-bit RGB/RGBA non-interlaced PNGs are supported")
            channels = 3 if ctype == 2 else 4
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    raw = zlib.decompress(idat)
    stride = width * channels
    rows, prev = [], bytearray(stride)
    i = 0
    for _ in range(height):
        ftype = raw[i]
        line = bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - channels] if x >= channels else 0
            b = prev[x]
            c = prev[x - channels] if x >= channels else 0
            if ftype == 1:
                line[x] = (line[x] + a) & 255
            elif ftype == 2:
                line[x] = (line[x] + b) & 255
            elif ftype == 3:
                line[x] = (line[x] + ((a + b) >> 1)) & 255
            elif ftype == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                line[x] = (line[x] + pred) & 255
            elif ftype != 0:
                raise ValueError(f"{path}: bad PNG filter {ftype}")
        rows.append(line)
        prev = line
    return width, height, channels, rows


def classify(r, g, b):
    if g > 60 and g > r + 50 and g > b + 50:
        return "green"
    if r > 60 and b > 60 and r > g + 45 and b > g + 45:
        return "pink"
    if r > 150 and r > g + 90 and r > b + 60 and g < 140:
        return "coral"
    if r > 150 and g > 90 and b < 110 and r > b + 90:
        return "data"  # crowd yellow / orange
    return "neutral"


def coverage(path, step=2):
    width, height, ch, rows = read_png(path)
    counts = dict.fromkeys(("neutral", "green", "pink", "coral", "data"), 0)
    for y in range(0, height, step):
        row = rows[y]
        for x in range(0, width, step):
            o = x * ch
            counts[classify(row[o], row[o + 1], row[o + 2])] += 1
    total = sum(counts.values())
    return {k: 100.0 * v / total for k, v in counts.items()}


def main(paths):
    if not paths:
        print(__doc__)
        return 2
    print(f"{'screen':<28}{'neutral':>9}{'green':>8}{'pink':>8}{'coral':>8}{'data':>8}{'pink/acc':>10}  notes")
    status = 0
    for p in paths:
        c = coverage(p)
        notes = []
        accent = c["green"] + c["pink"]
        mix = 100.0 * c["pink"] / accent if accent else 0.0
        if c["pink"] < 0.05:
            notes.append("NO PINK")
        if c["green"] < 0.3:
            notes.append("NO GREEN")
        if mix > 50:
            notes.append("pink dominates")
        if notes:
            status = 1
        name = p.rsplit("/", 1)[-1]
        print(f"{name:<28}{c['neutral']:>8.1f}%{c['green']:>7.1f}%{c['pink']:>7.1f}%"
              f"{c['coral']:>7.1f}%{c['data']:>7.1f}%{mix:>9.0f}%  {', '.join(notes) or 'ok'}")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
