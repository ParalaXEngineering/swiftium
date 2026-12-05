"""tools/perf_check.py: the PERF / verdict parser, the faster-of-two-runs rule and the WARN / BETTER / NOISY flag rule."""
import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest

import perf_check as pc

LOG = """\
PERF doc-sheet-open class=loading ms=812.5
PERF-PHASE doc-sheet-open.scene class=loading ms=300.0
✔ Test largeSheetTimings() passed after 9.1 seconds.
➜ Test largeOutJobTimings() was cancelled after 0.001 seconds: "missing"
✘ Test largeProjectTimings() recorded an issue at DocTests.swift:90:9: Expectation failed: (elapsed → 4.2 seconds) < (limit → 3.5 seconds)
✘ Test largeProjectTimings() failed after 3.0 seconds.
✘ Test ruleOkWork() recorded an issue at PcbRuleEditWorkCountTests.swift:46:31: Issue recorded
✘ Test ruleOkWork() failed after 1.0 seconds.
"""


class ParserTests(unittest.TestCase):
    def test_lines_and_verdicts(self):
        s, p, v = pc.parse(LOG)
        self.assertEqual(s, {"doc-sheet-open": {"class": "loading", "ms": 812.5}})
        self.assertEqual(p["doc-sheet-open.scene"]["ms"], 300.0)
        self.assertEqual(v, {"failed": ["largeProjectTimings()", "ruleOkWork()"], "cancelled": ["largeOutJobTimings()"], "skipped": [],
                             "timing_failed": ["largeProjectTimings()"]})

    def test_two_runs_keep_the_faster(self):
        a, b = pc.parse(LOG)[0], pc.parse(LOG.replace("812.5", "700.0"))[0]
        self.assertEqual(pc.faster([a, b])["doc-sheet-open"], {"class": "loading", "ms": 700.0, "runs": [812.5, 700.0]})


class SettleTests(unittest.TestCase):
    def test_a_target_missed_in_one_run_only_is_load(self):
        slow = pc.parse(LOG)[2]
        ok = {"failed": ["ruleOkWork()"], "cancelled": [], "skipped": [], "timing_failed": []}
        got = pc.settle([slow, ok])
        self.assertEqual(got["failed"], ["ruleOkWork()"])  # largeProjectTimings() ran green in run 2; the work-count failure stays
        self.assertEqual(got["timing_failed"], [])
        got = pc.settle([slow, slow])  # missed in both runs: a real regression stays failed
        self.assertEqual(got["timing_failed"], ["largeProjectTimings()"])
        self.assertIn("largeProjectTimings()", got["failed"])


class FlagTests(unittest.TestCase):
    def test_interactive(self):
        self.assertEqual(pc.flag("interactive", 100, 131), "WARN")  # +31 % and +31 ms
        self.assertEqual(pc.flag("interactive", 100, 129), "")  # under +30 ms
        self.assertEqual(pc.flag("interactive", 400, 490), "")  # +22 %
        self.assertEqual(pc.flag("interactive", 190, 210), "WARN")  # crosses 200 ms
        self.assertEqual(pc.flag("interactive", 300, 250), "")  # only -17 %
        self.assertEqual(pc.flag("interactive", 200, 140), "BETTER")
        self.assertEqual(pc.flag("interactive", 210, 195), "BETTER")  # crosses back under 200 ms

    def test_loading(self):
        self.assertEqual(pc.flag("loading", 1000, 1300), "WARN")
        self.assertEqual(pc.flag("loading", 1000, 1240), "")  # under +250 ms
        self.assertEqual(pc.flag("loading", 4000, 4900), "")  # +22 %
        self.assertEqual(pc.flag("loading", 1000, 700), "BETTER")
        self.assertEqual(pc.flag("loading", 1000, 800), "")

    def test_background(self):
        self.assertEqual(pc.flag("background", 100, 300), "")  # +200 % but under +250 ms (the interactive rule would WARN)
        self.assertEqual(pc.flag("background", 1000, 1300), "WARN")
        self.assertEqual(pc.parse("PERF-PHASE doc-sheet-edit.background.compile class=background ms=900.0")[1],
                         {"doc-sheet-edit.background.compile": {"class": "background", "ms": 900.0}})

    def test_noisy(self):
        self.assertTrue(pc.noisy([100, 131]))
        self.assertFalse(pc.noisy([100, 129]))
        self.assertFalse(pc.noisy([100]))


class IncompleteAndRenderTests(unittest.TestCase):
    def test_scenario_in_one_run_is_incomplete(self):
        a, b = {"x": {"class": "loading", "ms": 1.0}, "y": {"class": "loading", "ms": 2.0}}, {"x": {"class": "loading", "ms": 3.0}}
        self.assertEqual(pc.incomplete(pc.faster([a, b]), 2), ["y"])
        self.assertEqual(pc.incomplete(pc.faster([a, a]), 2), [])

    def test_table_uses_one_machine(self):
        def e(machine, commit, ms):
            return {"branch": "main", "machine": machine, "commit": commit, "date": "2026-11-04 10:00:00", "series": "package",
                    "scenario": "pcb-x", "class": "interactive", "ms": ms}
        out = pc.render([e("A", "aaaaaaaa1", 10.0), e("B", "bbbbbbbb1", 99.0)], "A")
        self.assertIn("aaaaaaaa", out)
        self.assertNotIn("bbbbbbbb", out)
        self.assertIn("machine A", out)


class RecordAndTrendTests(unittest.TestCase):
    def setUp(self):
        d = Path(tempfile.mkdtemp())
        self.d, self.saved = d, (pc.HISTORY, pc.TABLE)
        pc.HISTORY, pc.TABLE = d / "h.jsonl", d / "perf.md"
        self.addCleanup(lambda: setattr(pc, "HISTORY", self.saved[0]) or setattr(pc, "TABLE", self.saved[1]))

    def result(self, **extra):
        v = {"class": "interactive", "ms": 5.0, "runs": [5.0, 6.0]}
        r = {"date": "2026-11-04 10:00:00", "machine": "A", "config": "debug", "load_start": 1, "load_end": 1, "failed": [], "build_failed": False,
             "series": {"package": {"ok": v, "half": v}}, "missing": [], "incomplete": []}
        r.update(extra)
        src = self.d / "r.json"
        src.write_text(json.dumps(r))
        return type("A", (), {"src": str(src), "commit": "c" * 40, "branch": "main"})()

    def test_record_refuses_failures(self):
        for bad in ({"failed": ["t"]}, {"build_failed": True}):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(pc.record(self.result(**bad)), 1)
            self.assertFalse(pc.HISTORY.exists())

    def test_record_timing_failure_records_the_rest_and_names_the_test(self):
        base = {"scenarios": {"ok": {"test": "A/okTest"}, "half": {"test": "A/slowTest"}}}
        saved = pc.BASELINE
        pc.BASELINE = self.d / "b.json"
        pc.BASELINE.write_text(json.dumps(base))
        self.addCleanup(lambda: setattr(pc, "BASELINE", saved))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(pc.record(self.result(failed=["slowTest()"], timing_failed=["slowTest()"])), 0)
        self.assertEqual([e["scenario"] for e in pc.history()], ["ok"])
        self.assertIn("timing target missed: slowTest()", pc.history()[0]["note"])
        self.assertIn("timing target missed: slowTest()", pc.render(pc.history(), "A"))
        with contextlib.redirect_stderr(io.StringIO()):  # a work-count failure beside the timing one still refuses
            self.assertEqual(pc.record(self.result(failed=["slowTest()", "countTest()"], timing_failed=["slowTest()"])), 1)

    def test_record_skips_incomplete_and_missing(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(pc.record(self.result(incomplete=["half"], missing=["gone"])), 0)
        self.assertEqual([e["scenario"] for e in pc.history()], ["ok"])

    def test_trend_is_one_machine(self):
        def e(machine, ms):
            return json.dumps({"branch": "main", "machine": machine, "commit": "abcdefgh1", "date": "2026-11-04", "series": "package",
                               "scenario": "s", "class": "interactive", "ms": ms}) + "\n"
        pc.HISTORY.write_text(e("A", 1.0) + e("B", 99.0))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            pc.trend(type("A", (), {"scenario": None, "machine": "A"})())
        self.assertIn("machine A", out.getvalue())
        self.assertIn("1.0 ms", out.getvalue())
        self.assertNotIn("99.0", out.getvalue())


if __name__ == "__main__":
    unittest.main()
