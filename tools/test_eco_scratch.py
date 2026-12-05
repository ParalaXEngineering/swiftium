#!/usr/bin/env python3
"""Offline checks for tools/eco_scratch.py: python3 tools/test_eco_scratch.py"""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import eco_scratch as es


class EcoScratchTests(unittest.TestCase):
    def test_private_boards_and_templates_are_never_run(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for p in ("a/design/A.PrjPcb", "boards-private/x.PrjPcb", "boards-private/y.PrjPCB", "templates/t/T.PrjPcb", "b/B.prjpcb"):
                (root / p).parent.mkdir(parents=True, exist_ok=True)
                (root / p).write_text("")
            self.assertEqual([p.name for p in es.projects(root)], ["A.PrjPcb", "B.prjpcb"])

    def test_causes_rank_by_projects_then_lines(self):
        refused = {"kind": "componentAdded", "reason": "no component", "count": 5}
        results = [{"project": "a", "refused": [refused], "netDifferences": [{"pads": 3}], "libraryFootprints": 4, "notInLibraries": 2},
                   {"project": "b", "refused": [dict(refused, count=2)], "missingComponents": ["U1"]},
                   {"project": "c", "error": "boom"}, {"project": "d"}, {"project": "e", "skipped": "no PcbDoc"}]
        ranked = es.rank(results)
        self.assertEqual(ranked[0], ("refused componentAdded: no component", [2, 7]))
        self.assertEqual(dict(ranked)["pad net differences"], [1, 3])
        self.assertTrue(es.is_pass(results[3]))
        self.assertFalse(es.is_pass(results[0]))
        self.assertFalse(es.is_pass(results[4]))
        # A skipped project ranks nothing: the refusal, pad nets, missing components, the error and a's 2 placements its PcbLibs lack.
        self.assertEqual(len(ranked), 5)
        self.assertEqual(dict(ranked)["placements whose footprint the shipped PcbLibs lack (placed from the board's own)"], [1, 2])


if __name__ == "__main__":
    unittest.main()
