#!/usr/bin/env python3
"""Generate SwiftiumKit/Sources/SwiftiumDerived/Resources/StrokeFonts.json from the Hershey fonts.

Usage: python3 tools/gen_stroke_fonts.py <folder holding part1 part2 part3> [output.json]

Source: the first Usenet distribution of the Hershey fonts (mod.sources volume 4, issues 42-46, Pete Holzmann, 1986),
shell archives from https://sources.vsta.org/comp.sources.unix/volume4/hershey/part1 ... part3 (part4 and part5
hold the Oriental glyphs, not used). The script checks their sha256, reads the glyph data (hersh.oc1-4) and the ASCII
maps (romans.hmp, romanc.hmp) straight from the archives, and writes the JSON read by `Scene/StrokeFont.swift`.

Distribution notice (README of the distribution, kept with the data as it requires):
    The Hershey Fonts were originally created by Dr. A. V. Hershey while working at the U. S. National Bureau of
    Standards.
    The format of the Font data in this distribution was originally created by James Hurt, Cognition, Inc.,
    900 Technology Park Drive, Billerica, MA 01821.
    Use restriction: the distribution may be used by anyone for any purpose, commercial or otherwise, providing the
    acknowledgements above are distributed with the font data, and the data is not converted into the format
    distributed by the U.S. NTIS.

Output format: {font name: {character code: [polyline, ...]}}, each polyline a list of [x, y] points in text heights:
cap height 1, baseline y = 0, y up, each glyph's ink starting at x = 0. Advances are not in the file: StrokeFont.swift
holds Altium's measured advances, and this script reads them from there to narrow a glyph whose ink would leave less
than GAP before the next pen position. The Latin-1 letters with a diacritic (and Ø ø) are composed from the base letter plus a drawn mark (see `compose`). Fonts: STROKE_FONT_DEFAULT and STROKE_FONT_SANS_SERIF from Roman Simplex,
STROKE_FONT_SERIF from Roman Complex (they differ in advances, so in spacing and narrowing).
"""
import hashlib
import json
import math
import os
import re
import sys
import unicodedata

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "SwiftiumKit", "Sources", "SwiftiumDerived")
OUT = os.path.join(ROOT, "Resources", "StrokeFonts.json")
SHA256 = {
    "part1": "a7f7352175482d9f872c85c355e3bab66a29ffdf2d6e313aa8bc4cf4b96bf2ad",
    "part2": "bda5c6f963e29389c86a630564587e7fe39f89fee86747a3093c3bec9f4a4787",
    "part3": "1be653d385280f42828178a05782398d20a8132f27b4be8c05d680e0b7330696",
}
BASELINE, CAP = 9, -12  # Hershey normal size, y down
GAP = 0.2  # least ink-free space before the next pen position, in text heights
# Latin-1 codes beyond the .hmp maps (which give 32-126 and the degree sign): Hershey glyph numbers per map.
EXTRA = {
    "romans": {0xA0: 699, 0xB1: 2233, 0xB5: 638, 0xB7: 729, 0xD7: 727, 0xF7: 2237},
    "romanc": {0xA0: 2199, 0xB1: 2233, 0xB5: 2138, 0xB7: 2236, 0xD7: 2235, 0xF7: 2237},
}
# (font name, map, advance unit and table in StrokeFont.swift)
FONTS = [("STROKE_FONT_DEFAULT", "romans", 0.9997 / 6, "defaultUnits"), ("STROKE_FONT_SANS_SERIF", "romans", 0.05237, "sansSerifUnits"),
         ("STROKE_FONT_SERIF", "romanc", 0.042847, "serifUnits")]


def advances(unit, name):
    """Advance in text heights by code 32...255, from the `name` table of StrokeFont.swift."""
    swift = open(os.path.join(ROOT, "Scene", "StrokeFont.swift")).read()
    units = re.search(name + r": \[UInt8\] = \[(.*?)\]", swift, re.S).group(1).replace(",", " ").split()
    return dict(zip(range(32, 256), (int(u) * unit for u in units)))


def archives(folder):
    files = {}
    for part, digest in SHA256.items():
        data = open(os.path.join(folder, part), "rb").read()
        if hashlib.sha256(data).hexdigest() != digest:
            sys.exit(f"{part}: sha256 differs from the recorded source")
        for name, body in re.findall(r"cat << \\SHAR_EOF > '([^']+)'\n(.*?)\nSHAR_EOF\n", data.decode("latin-1"), re.S):
            files[name] = body
    return files


def glyphs(files):
    """Hershey glyph number -> list of strokes, each a list of (x, y) in raw units (y down)."""
    out, lines = {}, "\n".join(files[f"hersh.oc{i}"] for i in range(1, 5)).split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if not line.strip():
            continue
        number, count, data = int(line[:5]), int(line[5:8]), line[8:]
        while len(data) < 2 * count and i < len(lines):
            data += lines[i]
            i += 1
        strokes, stroke = [], []
        for k in range(2, 2 * count, 2):  # the first pair is the left and right bearing
            if data[k:k + 2] == " R":
                strokes.append(stroke)
                stroke = []
            else:
                stroke.append((ord(data[k]) - ord("R"), ord(data[k + 1]) - ord("R")))
        strokes.append(stroke)
        out[number] = [s for s in strokes if len(set(s)) > 1]  # drop empty and zero-length strokes
    return out


def ascii_map(text):
    numbers = []
    for token in text.split():
        a, _, b = token.partition("-")
        numbers += range(int(a), int(b or a) + 1)
    assert len(numbers) == 96, len(numbers)
    return dict(zip([*range(32, 127), 0xB0], numbers))


def marks(kind, cx, top, cap):
    """Strokes of one diacritic centred on x = cx above y = top (below the baseline for the cedilla), text heights."""
    y = top + (0.12 if cap else 0.08)
    if kind == "acute":
        return [[(cx - 0.03, y), (cx + 0.06, y + 0.14)]]
    if kind == "grave":
        return [[(cx + 0.03, y), (cx - 0.06, y + 0.14)]]
    if kind == "circumflex":
        return [[(cx - 0.07, y), (cx, y + 0.13), (cx + 0.07, y)]]
    if kind == "diaeresis":
        return [[(cx + d, y + 0.02), (cx + d, y + 0.06)] for d in (-0.07, 0.07)]
    if kind == "tilde":
        return [[(cx + dx, y + dy) for dx, dy in ((-0.09, 0.03), (-0.05, 0.08), (0, 0.05), (0.05, 0.02), (0.09, 0.07))]]
    if kind == "ring":
        return [[(cx + 0.05 * math.cos(a * math.pi / 4), y + 0.06 + 0.05 * math.sin(a * math.pi / 4)) for a in range(9)]]
    if kind == "cedilla":
        return [[(cx, 0), (cx - 0.01, -0.07), (cx + 0.05, -0.1), (cx + 0.05, -0.16), (cx - 0.02, -0.18)]]
    if kind == "stroke":
        return [[(cx - 0.45 * (top + 0.1), -0.05), (cx + 0.45 * (top + 0.1), top + 0.05)]]
    raise KeyError(kind)


MARK_OF = {0x300: "grave", 0x301: "acute", 0x302: "circumflex", 0x303: "tilde", 0x308: "diaeresis", 0x30A: "ring", 0x327: "cedilla"}
# ponytail: Ð Þ ß Æ Œ (and ª º) have no clean composition from a base letter and a mark: they keep drawing `?`.
COMPOSED = [c for c in range(0xC0, 0x100) if unicodedata.decomposition(chr(c)).split()[-1:] and
            int(unicodedata.decomposition(chr(c)).split()[-1], 16) in MARK_OF] + [0xD8, 0xF8]


def compose(glyphs):
    """Add the COMPOSED code points to one font ({code string: strokes}) from base strokes plus mark strokes."""
    xh = max(p[1] for s in glyphs[str(ord("x"))] for p in s)
    for c in COMPOSED:
        if c in (0xD8, 0xF8):
            base, kind = ord("O" if c == 0xD8 else "o"), "stroke"
        else:
            d = unicodedata.decomposition(chr(c)).split()
            base, kind = int(d[0], 16), MARK_OF[int(d[1], 16)]
        strokes = [[tuple(p) for p in s] for s in glyphs[str(base)]]
        cap = chr(base).isupper()
        if base in (ord("i"), ord("j")):  # the mark replaces the dot
            strokes = [s for s in strokes if min(p[1] for p in s) < xh + 0.02]
        top = max([p[1] for s in strokes for p in s] or [0])  # the base glyph's own top
        width = max([p[0] for s in strokes for p in s] or [0])
        strokes += marks(kind, width / 2, top, cap)
        shift = -min(0, min(p[0] for s in strokes for p in s))
        glyphs[str(c)] = [[[num(x + shift), num(y)] for x, y in s] for s in strokes]


def num(v):
    return round(v, 5) + 0.0


def main(folder, out=OUT):
    files = archives(folder)
    table = glyphs(files)
    result = {}
    for font, style, unit, units in FONTS:
        codes, advance = {**ascii_map(files[f"{style}.hmp"]), **EXTRA[style]}, advances(unit, units)
        result[font] = {}
        for code, number in sorted(codes.items()):
            strokes, h = table[number], BASELINE - CAP
            xs = [x for s in strokes for x, _ in s] or [0]
            ink = (max(xs) - min(xs)) / h
            sx = min(1, (advance[code] - GAP) / ink) if ink else 1
            if sx < 0.5:
                print(f"{font} {code}: ink {ink:.3f} narrowed to {sx:.2f} for advance {advance[code]:.3f}", file=sys.stderr)
            result[font][str(code)] = [[[num((x - min(xs)) * sx / h), num((BASELINE - y) / h)] for x, y in s] for s in strokes]
        compose(result[font])
    with open(out, "w") as f:
        json.dump(result, f, separators=(",", ":"))
        f.write("\n")


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    main(*sys.argv[1:])
