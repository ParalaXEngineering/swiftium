"""`.claude/paralax.json` run_tests.refuse: hosted tests on macOS are refused in either word order (the kit's run_tests.py
matches each pattern with fnmatch on the joined command)."""
from fnmatch import fnmatch
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class RefusePatternsTests(unittest.TestCase):
    def test_macos_hosted_tests_refused_in_any_order(self):
        patterns = [r["pattern"] for r in json.loads((ROOT / ".claude/paralax.json").read_text())["run_tests"]["refuse"]]
        refused = lambda c: any(fnmatch(c, p) for p in patterns)
        for action in ("test", "test-without-building"):
            for command in (f"xcodebuild {action} -project P -destination platform=macOS",
                            f"xcodebuild -project P -scheme Swiftium {action} -destination platform=macOS",
                            f"env DEVELOPER_DIR=/x xcodebuild -project P -destination 'platform=macOS' -only-testing:A {action}"):
                self.assertTrue(refused(command), command)
        for command in ("xcodebuild -project P -scheme Swiftium -destination platform=macOS build",
                        "xcodebuild -project P -scheme Swiftium -destination platform=macOS build-for-testing",
                        "xcodebuild -project P -destination platform=iOS Simulator,id=X -only-testing:A test"):
            self.assertFalse(refused(command), command)


if __name__ == "__main__":
    unittest.main()
