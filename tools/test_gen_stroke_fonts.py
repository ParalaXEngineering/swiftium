#!/usr/bin/env python3
"""Offline checks for tools/gen_stroke_fonts.py: python3 tools/test_gen_stroke_fonts.py"""
import json
import sys
import unicodedata
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gen_stroke_fonts as g

JSON = Path(g.OUT)


class GenStrokeFontsTests(unittest.TestCase):
    def test_records_wrap_lines_split_at_pen_up_and_drop_dots(self):
        # Glyph 1: bearings MW, a stroke wrapped onto the next line, a pen-up, a zero-length dot, a pen-up, a second stroke.
        oc = "    1  9MWRMNV RRMRM\n RPSTS\n    2  1MW\n"
        files = {"hersh.oc1": oc, "hersh.oc2": "", "hersh.oc3": "", "hersh.oc4": ""}
        table = g.glyphs(files)
        self.assertEqual(table[1], [[(0, -5), (-4, 4)], [(-2, 1), (2, 1)]])
        self.assertEqual(table[2], [])

    def test_ascii_map_expands_ranges_to_96_codes(self):
        codes = g.ascii_map(" ".join(str(n) for n in range(1, 34)) + " 501-526 " + " ".join(str(n) for n in range(40, 77)))
        self.assertEqual((codes[32], codes[65], codes[90], codes[91], codes[0xB0]), (1, 501, 526, 40, 76))

    def test_written_table_conventions(self):
        fonts = json.loads(JSON.read_text())
        self.assertEqual(sorted(fonts), ["STROKE_FONT_DEFAULT", "STROKE_FONT_SANS_SERIF", "STROKE_FONT_SERIF"])
        for font in fonts.values():
            self.assertTrue(all(str(c) in font for c in range(32, 127)))
            ys = [p[1] for s in font[str(ord("H"))] for p in s]
            self.assertEqual((min(ys), max(ys)), (0, 1))  # baseline 0, cap height 1
            for strokes in font.values():
                xs = [p[0] for s in strokes for p in s]
                self.assertTrue(not xs or min(xs) == 0)  # ink starts at the pen
                self.assertTrue(all(len({tuple(p) for p in s}) > 1 for s in strokes))

    def test_composed_letters_exist_in_all_fonts_with_added_mark_strokes(self):
        fonts = json.loads(JSON.read_text())
        self.assertEqual(len(g.COMPOSED), 55)
        for name, font in fonts.items():
            for c in g.COMPOSED:
                base = {0xD8: "O", 0xF8: "o"}.get(c) or unicodedata.decomposition(chr(c)).split()[0]
                base = base if len(base) == 1 else chr(int(base, 16))
                n = len(font[str(ord(base))]) - (base in "ij")  # i and j lose their dot
                self.assertGreater(len(font[str(c)]), n, (name, c))


if __name__ == "__main__":
    unittest.main()
