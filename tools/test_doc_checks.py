"""tools/doc_checks.py against a disposable git repo."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import doc_checks  # noqa: E402

LEDGER = "docs/ai-reference/private/tracking/altium-validation-ledger.md"


class DocChecksTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.saved = doc_checks.ROOT
        doc_checks.ROOT = self.root
        self.git("init", "-q", "-b", "main")
        self.write(LEDGER, "| AV-PCB-1 | old |\n")
        self.write("SwiftiumKit/Tests/ATests/OldTests.swift", "#if DEBUG\nlet c = WorkCount.counts\n#endif\n")
        self.git("add", ".")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")

    def tearDown(self):
        doc_checks.ROOT = self.saved
        self.temp.cleanup()

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True)

    def write(self, rel, text):
        (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.root / rel).write_text(text)

    def test_staged_findings_and_warnings(self):
        self.write("SwiftiumKit/Tests/ATests/NewTests.swift", "let a = 1\nlet c = WorkCount.counts\n#if DEBUG\nWorkCount.reset()\n#endif\n")
        self.write("docs/ai-reference/features/f.md", "| AV-PCB-1 | dup |\n| AV-PCB-2 | new |\n")
        self.write("Swiftium/App/V.swift", 'x.accessibilityIdentifier("newButton")\n')
        self.git("add", ".")
        fails, warns = doc_checks.check(staged=True)
        self.assertEqual(fails, ["SwiftiumKit/Tests/ATests/NewTests.swift:2: DEBUG-only WorkCount/PerfBaseline read outside #if DEBUG (Release test build fails)",
                                 "docs/ai-reference/features/f.md:1: AV-PCB-1 already exists on main"])
        self.assertEqual(warns, ["Swiftium/App/V.swift: WARN newButton not found in features docs or gui-handoff.md"])

    def test_moved_id_and_whole_tree(self):
        self.write(LEDGER, "\n")
        self.write("docs/ai-reference/private/tracking/waiting-native.md", "| AV-PCB-1 | moved |\n")
        self.git("add", ".")
        self.assertEqual(doc_checks.check(staged=True), ([], []))
        self.assertEqual(doc_checks.check(staged=False), ([], []))  # the base test file guards its read
        self.write("SwiftiumKit/Tests/ATests/OldTests.swift", "let c = WorkCount.counts\n")
        self.assertEqual(len(doc_checks.check(staged=False)[0]), 1)


if __name__ == "__main__":
    unittest.main()
