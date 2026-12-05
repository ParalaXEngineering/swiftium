"""Every hosted limit in tools/perf-baseline.json that is not a work.* count must be a Perf.event/Perf.begin/Perf.body name in Swiftium/ or SwiftiumKit/Sources/SwiftiumEditor*/:
the Swift check treats an absent app count as zero, so a renamed event would otherwise pass silently."""
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PerfBaselineKeysTests(unittest.TestCase):
    def test_hosted_limit_keys_are_perf_names(self):
        names = set()
        for f in [*(ROOT / "Swiftium").rglob("*.swift"), *(ROOT / "SwiftiumKit/Sources").glob("SwiftiumEditor*/**/*.swift")]:
            names |= set(re.findall(r'Perf\.(?:event|begin|body)\("([^"]+)"', f.read_text(errors="replace")))
        scenarios = json.loads((ROOT / "tools/perf-baseline.json").read_text())["scenarios"]
        missing = {(n, k) for n, s in scenarios.items() if s["test"].startswith("SwiftiumAppTests/")
                   for k in s["limits"] if not k.startswith("work.") and k not in names}
        self.assertEqual(missing, set())


if __name__ == "__main__":
    unittest.main()
