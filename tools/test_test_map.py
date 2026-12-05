"""Regressions for tools/test_map.py: dependency closure, hosted IDs, mapping, --changed and the layout check.
No Swift toolchain needed: the package model is a fixture dict."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("test_map", ROOT / "tools/test_map.py")
test_map = importlib.util.module_from_spec(spec)
spec.loader.exec_module(test_map)

DUMP = {"targets": [
    {"name": "Model", "type": "regular", "path": None, "dependencies": []},
    {"name": "FileIO", "type": "regular", "path": "Sources/Session/FileIO", "dependencies": []},
    {"name": "Session", "type": "regular", "path": None,
     "dependencies": [{"byName": ["Model", None]}, {"target": ["FileIO", None]}]},
    {"name": "Editor", "type": "regular", "path": None, "dependencies": [{"byName": ["Session", None]}]},
    {"name": "swiftium", "type": "executable", "path": None, "dependencies": [{"byName": ["Session", None]}]},
    {"name": "Occt", "type": "binary", "path": "Vendor/Occt.xcframework", "dependencies": []},
    {"name": "ModelTests", "type": "test", "path": None, "dependencies": [{"byName": ["Model", None]}]},
    {"name": "SessionTests", "type": "test", "path": None, "dependencies": [{"byName": ["Session", None]}, {"product": ["X", None, None, None]}]},
    {"name": "EditorTests", "type": "test", "path": None, "dependencies": [{"byName": ["Editor", None]}]},
    {"name": "SwiftiumCLITests", "type": "test", "path": None, "dependencies": [{"byName": ["swiftium", None]}]},
]}
TEST = "@Suite struct T { @Test func a() {} }\n"
SMOKE_NAMES = [n for n in test_map.SMOKE_PACKAGE[1]]


def write(root, rel, text="x"):
    f = Path(root) / rel
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(text)


class PerfNeededTests(unittest.TestCase):
    def test_perf_path_rules(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            write(root, "tools/perf-baseline.json", '{"scenarios": {"a": {"test": "PcbEditWorkCountTests/viaEditWork"}, "b": {"test": "SwiftiumAppTests/catalogSelectionWorkCounts()"}}}')
            write(root, "SwiftiumKit/Tests/XTests/PcbEditWorkCountTests.swift", "struct PcbEditWorkCountTests {}")
            write(root, "SwiftiumKit/Tests/XTests/OtherTests.swift", "struct OtherTests {}")
            need = lambda *p: test_map.perf_needed(list(p), root)[0]
            self.assertTrue(need("SwiftiumKit/Sources/SwiftiumDerived/Scene/A.swift"))
            self.assertTrue(need("SwiftiumKit/Sources/SwiftiumZlib/SwiftiumZlib.c"))
            self.assertTrue(need("Swiftium/Catalog/CatalogBrowser.swift"))
            write(root, "SwiftiumTests/Catalog/CatalogSelectionWorkTests.swift", "@Test func catalogSelectionWorkCounts() {}")
            self.assertTrue(need("SwiftiumTests/Catalog/CatalogSelectionWorkTests.swift"))
            self.assertTrue(need("SwiftiumKit/Tests/XTests/GoneTests.swift"))  # deleted
            self.assertTrue(need("SwiftiumKit/Tests/XTests/PcbEditWorkCountTests.swift"))
            self.assertFalse(need("SwiftiumKit/Sources/swiftium/Main.swift", "docs/a.md", "tools/x.py", "SwiftiumKit/Tests/XTests/OtherTests.swift"))


class PackageModelTests(unittest.TestCase):
    def setUp(self):
        self.targets = test_map.parse_package(DUMP)

    def test_custom_path_and_defaults(self):
        self.assertEqual(self.targets["FileIO"]["path"], "Sources/Session/FileIO")
        self.assertEqual(self.targets["Model"]["path"], "Sources/Model")
        self.assertEqual(self.targets["ModelTests"]["path"], "Tests/ModelTests")
        self.assertEqual(self.targets["SessionTests"]["deps"], {"Session"})

    def test_dependents_are_transitive(self):
        self.assertEqual(test_map.tests_for_target(self.targets, "Model"),
                         {"ModelTests", "SessionTests", "EditorTests", "SwiftiumCLITests"})
        self.assertEqual(test_map.tests_for_target(self.targets, "FileIO"), {"SessionTests", "EditorTests", "SwiftiumCLITests"})
        self.assertEqual(test_map.tests_for_target(self.targets, "Editor"), {"EditorTests"})

    def test_longest_path_wins(self):
        self.assertEqual(test_map.owner(self.targets, "Sources/Session/FileIO/A.swift", False), "FileIO")
        self.assertEqual(test_map.owner(self.targets, "Sources/Session/Project/A.swift", False), "Session")
        self.assertEqual(test_map.owner(self.targets, "Tests/ModelTests/A.swift", True), "ModelTests")
        self.assertIsNone(test_map.owner(self.targets, "Sources/Other/A.swift", False))


class HostedIdTests(unittest.TestCase):
    def test_ids(self):
        text = """import Testing
@MainActor @Suite
struct Alpha {
    @Test func inside() {}
}
extension Alpha {
    @Test func more() {}
}
final class Beta: XCTestCase {
    func testX() {}
}
@Suite("named") enum Gamma {}
/// doc
@MainActor @Test func freeOne() {}
@Test(.isolated)
func freeTwo() {}
@MainActor @Test(arguments: ["a", "b"],
                 [1, 2])
func parameterized(_ s: String, _ n: Int) {}
@Test(
    arguments: [1]
) func multiLine(_ n: Int) {}
private struct Helper: View {}
"""
        self.assertEqual(test_map.hosted_ids(text, "S"), {
            "S/Alpha", "S/Beta", "S/Gamma", "S/freeOne()", "S/freeTwo()", "S/parameterized", "S/multiLine"})

    def test_real_smoke_ids_exist(self):
        found = test_map.ids_of_files(test_map.swift_files(ROOT / "SwiftiumTests"))
        for name in test_map.SMOKE_HOSTED:
            self.assertIn(f"SwiftiumAppTests/{name}", found)
        text = (ROOT / "SwiftiumKit/Tests/SwiftiumSessionTests").rglob("*.swift")
        body = "".join(f.read_text() for f in text)
        for name in SMOKE_NAMES:
            self.assertIn(f"func {name}(", body)
        self.assertLessEqual(len(SMOKE_NAMES) + len(test_map.SMOKE_HOSTED), 5)


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.targets = test_map.parse_package(DUMP)
        write(self.root, "SwiftiumTests/PCB/ViewerTests.swift", "@Suite struct ViewerTests { @Test func a() {} }\n")
        write(self.root, "SwiftiumTests/Top.swift", "@Test func top() {}\n")
        write(self.root, "SwiftiumTests/Helper.swift", "final class Helper {}\n")
        write(self.root, "SwiftiumTests/Session/SessionAreaTests.swift", "@Suite struct SessionAreaTests { @Test func a() {} }\n")
        write(self.root, "Swiftium/PCB/V.swift")
        write(self.root, "Swiftium/Library/L.swift")
        write(self.root, "Swiftium/Resources/Assets.xcassets/a.json")
        write(self.root, "tools/foo.py")
        write(self.root, "tools/test_foo.py")
        write(self.root, "tools/bar.py")
        write(self.root, "tools/test_baz.py")
        write(self.root, "tools/private/qux.py")
        write(self.root, "tools/private/test_qux.py")
        for f in ("Session/A", "Other/A", "A"):
            write(self.root, f"SwiftiumKit/Sources/Model/{f}.swift", "struct Plain {}\n")
        write(self.root, "SwiftiumKit/Sources/Model/Used.swift", "public struct UsedThing {}\nextension Widget { }\n")
        write(self.root, "SwiftiumKit/Sources/Model/Unused.swift", "public enum NobodyMentionsThis {}\n")
        write(self.root, "Swiftium/Library/Uses.swift", "let x = UsedThing()\n")

    def tearDown(self):
        self.temp.cleanup()

    def plan(self, *paths):
        return test_map.plan(list(paths), self.root, self.targets)

    def test_package_source_and_test(self):
        r = self.plan("SwiftiumKit/Sources/Session/FileIO/A.swift")
        self.assertEqual(r["package_tests"], ["EditorTests", "SessionTests", "SwiftiumCLITests"])
        self.assertEqual(len(r["smoke"]["package"]), 3)
        self.assertEqual(self.plan("SwiftiumKit/Tests/ModelTests/X/A.swift")["package_tests"], ["ModelTests"])
        self.assertEqual(len(self.plan("SwiftiumKit/Package.swift")["package_tests"]), 4)

    def test_app_area_maps_to_mirrored_ids(self):
        r = self.plan("Swiftium/PCB/V.swift")
        self.assertEqual(r["hosted"], ["SwiftiumAppTests/ViewerTests", "SwiftiumAppTests/top()"])  # area plus top-level tests
        self.assertEqual(self.plan("SwiftiumTests/Top.swift")["hosted"], ["SwiftiumAppTests/top()"])
        self.assertEqual(self.plan("Swiftium/App/X.swift")["hosted"], ["SwiftiumAppTests/top()"])

    def test_package_area_selects_the_app_area_tests(self):
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Session/A.swift")["hosted"], ["SwiftiumAppTests/SessionAreaTests"])
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Other/A.swift")["hosted"], [])
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/A.swift")["hosted"], [])

    def test_package_symbol_selects_the_app_areas_that_mention_it(self):
        write(self.root, "tools/test_perf_baseline.py")
        r = self.plan("SwiftiumKit/Sources/Model/Used.swift")
        self.assertEqual(r["hosted"], ["SwiftiumAppTests"])  # Library has no mirrored folder: whole suite, as for a Library change
        self.assertIn("tools/test_perf_baseline.py", r["tools"])
        write(self.root, "Swiftium/PCB/Uses.swift", "let y = UsedThing()\n")
        write(self.root, "Swiftium/Library/Uses.swift", "let z = 1\n")
        r = self.plan("SwiftiumKit/Sources/Model/Used.swift")
        self.assertEqual(r["hosted"], ["SwiftiumAppTests/ViewerTests", "SwiftiumAppTests/top()"])
        write(self.root, "SwiftiumTests/Session/SessionAreaTests.swift", "@Suite struct SessionAreaTests { @Test func a() { _ = UsedThing() } }\n")
        self.assertIn("SwiftiumAppTests/SessionAreaTests", self.plan("SwiftiumKit/Sources/Model/Used.swift")["hosted"])

    def test_symbol_hit_skips_the_area_fallback_and_no_hit_keeps_it(self):
        write(self.root, "SwiftiumTests/Session/OtherTests.swift", "@Suite struct OtherTests { @Test func a() {} }\n")
        write(self.root, "SwiftiumKit/Sources/Model/Session/Named.swift", "public struct NamedThing {}\n")
        write(self.root, "SwiftiumKit/Sources/Model/Session/Quiet.swift", "public struct QuietThing {}\n")
        write(self.root, "SwiftiumTests/PCB/NamedTests.swift", "@Suite struct NamedTests { @Test func a() { _ = NamedThing() } }\n")
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Session/Named.swift")["hosted"], ["SwiftiumAppTests/NamedTests"])
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Session/Quiet.swift")["hosted"],
                         ["SwiftiumAppTests/OtherTests", "SwiftiumAppTests/SessionAreaTests"])

    def test_cascaded_app_file_selects_only_its_mentioning_tests(self):
        write(self.root, "Swiftium/Library/Uses.swift", "let z = 1\n")
        write(self.root, "Swiftium/PCB/Uses.swift", "struct PcbView { let y = UsedThing() }\n")
        write(self.root, "SwiftiumTests/Session/ViewTests.swift", "@Suite struct ViewTests { @Test func a() { _ = PcbView() } }\n")
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Used.swift")["hosted"], ["SwiftiumAppTests/ViewTests"])
        # given directly, the same app file keeps its area rule
        self.assertIn("SwiftiumAppTests/ViewerTests", self.plan("Swiftium/PCB/Uses.swift")["hosted"])

    def test_import_lines_are_not_mentions(self):
        write(self.root, "Swiftium/Library/Uses.swift", "let z = 1\n")
        write(self.root, "Swiftium/PCB/Ext.swift", "struct ExtView { let y = UsedThing() }\n")
        write(self.root, "Swiftium/PCB/SwiftiumApp.swift", "struct SwiftiumApp { let y = UsedThing() }\n")
        write(self.root, "SwiftiumTests/Session/ImpTests.swift", "@testable import SwiftiumApp\n@Suite struct ImpTests { @Test func a() {} }\n")
        write(self.root, "SwiftiumTests/Session/ExtTests.swift", "@Suite struct ExtTests { @Test func a() { _ = ExtView() } }\n")
        h = self.plan("SwiftiumKit/Sources/Model/Used.swift")["hosted"]
        self.assertIn("SwiftiumAppTests/ExtTests", h)
        self.assertNotIn("SwiftiumAppTests/ImpTests", h)

    def test_cascaded_app_file_does_not_select_tests_of_the_type_it_extends(self):
        write(self.root, "Swiftium/Library/Uses.swift", "let z = 1\n")
        write(self.root, "Swiftium/PCB/Ext.swift", "struct ExtView { let y = UsedThing() }\nextension WideType { func f() {} }\n")
        write(self.root, "SwiftiumTests/Session/WideTests.swift", "@Suite struct WideTests { @Test func a() { _ = WideType() } }\n")
        write(self.root, "SwiftiumTests/Session/ExtTests.swift", "@Suite struct ExtTests { @Test func a() { _ = ExtView() } }\n")
        h = self.plan("SwiftiumKit/Sources/Model/Used.swift")["hosted"]
        self.assertIn("SwiftiumAppTests/ExtTests", h)
        self.assertNotIn("SwiftiumAppTests/WideTests", h)

    def test_package_symbol_nobody_mentions_keeps_smoke_only(self):
        r = self.plan("SwiftiumKit/Sources/Model/Unused.swift")
        self.assertEqual((r["hosted"], r["tools"]), ([], []))
        self.assertTrue(r["smoke"]["hosted"])

    def test_deleted_package_file_outside_git_selects_the_suite(self):
        self.assertEqual(self.plan("SwiftiumKit/Sources/Model/Gone.swift")["hosted"], ["SwiftiumAppTests"])

    def test_perf_test_follows_app_source_and_baseline(self):
        write(self.root, "tools/test_perf_baseline.py")
        self.assertEqual(self.plan("Swiftium/PCB/V.swift")["tools"], ["tools/test_perf_baseline.py"])
        self.assertEqual(self.plan("tools/perf-baseline.json")["tools"], ["tools/test_perf_baseline.py"])

    def test_hosted_helper_without_tests_selects_the_suite(self):
        self.assertEqual(self.plan("SwiftiumTests/Helper.swift")["hosted"], ["SwiftiumAppTests"])

    def test_app_type_selects_tests_that_mention_it_in_any_area(self):
        write(self.root, "Swiftium/PCB/Model.swift", "final class BoardModel {}\nextension Widget {}\n")
        write(self.root, "SwiftiumTests/Session/SessionAreaTests.swift",
              "@Suite struct SessionAreaTests { @Test func a() { _ = BoardModel() } }\n")
        r = self.plan("Swiftium/PCB/Model.swift")
        self.assertEqual(r["hosted"], ["SwiftiumAppTests/SessionAreaTests", "SwiftiumAppTests/ViewerTests", "SwiftiumAppTests/top()"])
        write(self.root, "Swiftium/Library/Uses.swift", "let m = BoardModel()\n")  # an app file mentioning it does not cascade
        self.assertNotIn("SwiftiumAppTests", self.plan("Swiftium/PCB/Model.swift")["hosted"])

    def test_reached_test_file_with_shared_helper_selects_the_tests_naming_it(self):
        write(self.root, "SwiftiumTests/Library/MixedTests.swift",
              "@Suite struct MixedTests { @Test func m() { _ = SharedFixture() } }\nfunc SharedFixture() {}\n")
        write(self.root, "SwiftiumTests/Catalog/UserTests.swift",
              "@Suite struct UserTests { @Test func u() { SharedFixture() } }\n")
        write(self.root, "SwiftiumKit/Sources/Model/Library/Fix.swift", "public struct FixThing {}\n")
        write(self.root, "SwiftiumTests/Library/MixedTests.swift",
              "@Suite struct MixedTests { @Test func m() { _ = FixThing(); _ = SharedFixture(); until() } }\nfunc SharedFixture() {}\nprivate func until() {}\n")
        write(self.root, "SwiftiumTests/Catalog/OtherTests.swift",
              "@Suite struct OtherTests { @Test func m() { until() } }\nprivate func until() {}\n")
        r = self.plan("SwiftiumKit/Sources/Model/Library/Fix.swift")
        self.assertIn("SwiftiumAppTests/MixedTests", r["hosted"])
        self.assertIn("SwiftiumAppTests/UserTests", r["hosted"])
        self.assertNotIn("SwiftiumAppTests/OtherTests", r["hosted"])  # a private helper name does not cascade

    def test_deleted_hosted_helper_is_read_from_head(self):
        with mock.patch.object(test_map, "package_file_text", return_value="final class Gone {}\n"):
            self.assertEqual(self.plan("SwiftiumTests/Gone.swift")["hosted"], ["SwiftiumAppTests"])
        with mock.patch.object(test_map, "package_file_text", return_value="@Suite struct GoneTests { @Test func a() {} }\n"):
            self.assertEqual(self.plan("SwiftiumTests/GoneTests.swift")["hosted"], [])

    def test_app_area_without_test_folder_maps_to_whole_suite(self):
        self.assertEqual(self.plan("Swiftium/Library/L.swift")["hosted"], ["SwiftiumAppTests"])
        self.assertEqual(self.plan("Swiftium/Resources/Assets.xcassets/a.json")["hosted"], [])
        self.assertTrue(self.plan("Swiftium/Resources/Assets.xcassets/a.json")["smoke"]["hosted"])

    def test_tools_and_docs(self):
        self.assertEqual(self.plan("tools/foo.py")["tools"], ["tools/test_foo.py"])
        self.assertEqual(self.plan("tools/test_foo.py")["tools"], ["tools/test_foo.py"])
        self.assertEqual(self.plan("tools/bar.py")["tools"], ["tools/private/test_qux.py", "tools/test_baz.py", "tools/test_foo.py"])
        self.assertEqual(self.plan("tools/private/qux.py")["tools"], ["tools/private/test_qux.py"])
        empty = self.plan("docs/ai-reference/README.md")
        self.assertEqual(test_map.commands(empty, "f", "S"), [])

    def test_tools_command_uses_the_venv(self):
        line = test_map.commands(self.plan("tools/foo.py"), "f", "S")[0]
        self.assertIn("PYTHONPATH=tools:tools/private ", line)
        self.assertRegex(line, r"tools/\.venv/bin/python3 -m unittest tools/test_foo\.py$")

    def test_commands(self):
        lines = test_map.commands(self.plan("SwiftiumKit/Sources/Model/A.swift", "Swiftium/PCB/V.swift"), "feat", "UUID-1")
        self.assertEqual(len(lines), 2)
        self.assertIn("--scratch-path /private/tmp/swiftium-scratch/feat", lines[0])
        self.assertIn("ModelTests\\.", lines[0])
        self.assertIn("id=UUID-1", lines[1])
        self.assertIn("/private/tmp/swiftium-dd/feat-test", lines[1])
        self.assertIn("-only-testing:SwiftiumAppTests/ViewerTests", lines[1])
        self.assertTrue(lines[0].startswith("env DEVELOPER_DIR="))
        self.assertTrue(lines[1].startswith("SIM env DEVELOPER_DIR="))  # the kit runs a SIM line with --sim
        whole = test_map.commands(self.plan("Swiftium/Library/L.swift"), "f", "S")
        self.assertEqual(whole[1].count("-only-testing"), 1)

    def test_quick_tier_skips_the_heavy_tests_and_full_keeps_them(self):
        import re
        import shlex
        quick = shlex.split(test_map.commands(self.plan("SwiftiumKit/Sources/Model/A.swift"), "f", "S")[0])
        full = shlex.split(test_map.commands(self.plan("SwiftiumKit/Sources/Model/A.swift"), "f", "S", full=True)[0])
        self.assertEqual(quick[quick.index("--skip") + 1], test_map.HEAVY_SKIP)
        self.assertNotIn("--skip", full)
        self.assertEqual((test_map.FULL_TIER in quick, test_map.FULL_TIER in full), (False, True))
        self.assertEqual(full[:2], ["env", "PARALAX_TIER=full"])  # the kit's run_tests.py reads the env word
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(test_map.main(["--heavy-skip"]), 0)
        self.assertEqual(out.getvalue(), test_map.HEAVY_SKIP + "\n")
        skip = re.compile(test_map.HEAVY_SKIP)
        for heavy in ("SwiftiumEditorPCBTests.PcbLargeBoardWorkTests/largeBoardWork()",
                      "SwiftiumEditorPCBTests.PcbLargeComponentMoveWorkTests/componentMoveWork()",
                      "AltiumFormatsTests.corpusStructuralSavesReopenByOrder()",  # free @Test
                      "SwiftiumSessionTests.PcbDrcRunWorkTests/drcRun()/PcbEditingTests.swift:999:36"):
            self.assertTrue(skip.search(heavy), heavy)
        for light in ("SwiftiumRenderTests.PcbDrcRunGpuWorkTests/drcRunGpu()",  # shares a prefix
                      "SwiftiumSessionTests.PcbEditWorkCountTests/componentMoveWork()",  # same name, light suite
                      "SwiftiumEditorPCBTests.PcbLargeBoardWorkTests/largeBoardWorkSmall()",
                      "AltiumFormatsTests.xcorpusStructuralSavesReopenByOrder()"):
            self.assertIsNone(skip.search(light), light)
        with tempfile.TemporaryDirectory() as d:  # a changed heavy test runs in the quick tier
            write(d, "SwiftiumKit/Tests/T/W.swift", "@Suite struct PcbLargeBoardWorkTests {\n    @Test func largeBoardWork() {}\n}\n")
            keep = test_map.heavy_in(Path(d), ["SwiftiumKit/Tests/T/W.swift", "SwiftiumKit/Sources/Model/A.swift"])
        self.assertEqual(keep, {"PcbLargeBoardWorkTests/largeBoardWork"})
        kept = shlex.split(test_map.commands(self.plan("SwiftiumKit/Sources/Model/A.swift"), "f", "S", keep=keep)[0])
        kept = re.compile(kept[kept.index("--skip") + 1])
        self.assertIsNone(kept.search("SwiftiumEditorPCBTests.PcbLargeBoardWorkTests/largeBoardWork()"))
        self.assertTrue(kept.search("SwiftiumEditorPCBTests.PcbSnapHoverWorkTests/snapHoverWork()"))

    def test_heavy_tests_exist(self):
        """A renamed or deleted heavy test must leave the list (the skip would silently stop matching)."""
        text = "\n".join(f.read_text(errors="replace") for f in (ROOT / "SwiftiumKit/Tests").rglob("*.swift"))
        for entry in test_map.HEAVY:
            suite, _, name = entry.rpartition("/")
            self.assertRegex(text, rf"\bfunc {name}\(", entry)
            if suite:
                self.assertRegex(text, rf"\b(?:struct|class|extension) {suite}\b", entry)


class ChangedPathsTests(unittest.TestCase):
    def test_collects_branch_staged_unstaged_and_untracked(self):
        with tempfile.TemporaryDirectory() as d:
            git = lambda *a: subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", *a], check=True, capture_output=True)
            git("init", "-b", "main")
            for n in "abcd":
                write(d, f"{n}.txt", "0")
            git("add", "."); git("commit", "-m", "base")
            git("checkout", "-b", "feat")
            write(d, "a.txt", "1"); git("commit", "-am", "branch")
            write(d, "b.txt", "1"); git("add", "b.txt")
            write(d, "c.txt", "1")
            write(d, "new.txt", "1")
            self.assertEqual(test_map.changed_paths(Path(d)), ["a.txt", "b.txt", "c.txt", "new.txt"])

    def test_base_selects_the_diff_against_that_ref(self):
        with tempfile.TemporaryDirectory() as d:
            git = lambda *a: subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", *a], check=True, capture_output=True)
            git("init", "-b", "main")
            write(d, "a.txt", "0"); git("add", "."); git("commit", "-m", "base")
            git("checkout", "-b", "lane")
            write(d, "a.txt", "1"); git("commit", "-am", "lane work")
            git("checkout", "-b", "sub")
            write(d, "b.txt", "1"); git("add", "."); git("commit", "-m", "sub work")
            self.assertEqual(test_map.changed_paths(Path(d)), ["a.txt", "b.txt"])
            self.assertEqual(test_map.changed_paths(Path(d), "lane"), ["b.txt"])


class LayoutCheckTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.targets = test_map.parse_package(DUMP)
        write(self.root, "SwiftiumKit/Sources/Model/Area/A.swift")
        write(self.root, "SwiftiumKit/Tests/ModelTests/Area/ATests.swift", TEST)
        write(self.root, "SwiftiumKit/Sources/Session/Area/A.swift")
        write(self.root, "SwiftiumKit/Sources/Session/FileIO/F.swift")  # a target of its own, not an area of Session
        write(self.root, "SwiftiumKit/Tests/SessionTests/Area/ATests.swift", TEST)
        write(self.root, "SwiftiumKit/Sources/Editor/Area/A.swift")
        write(self.root, "SwiftiumKit/Tests/EditorTests/Area/ATests.swift", TEST)
        write(self.root, "SwiftiumKit/Sources/swiftium/main.swift")
        write(self.root, "SwiftiumKit/Tests/SwiftiumCLITests/CLITests.swift", TEST)
        write(self.root, "Swiftium/PCB/V.swift")
        write(self.root, "SwiftiumTests/PCB/VTests.swift", "@Suite struct VTests { @Test func a() {} }\n")
        self.base = {"no-tests:FileIO"}

    def tearDown(self):
        self.temp.cleanup()

    def check(self, exceptions=None):
        return test_map.check(self.root, self.targets, self.base if exceptions is None else exceptions)

    def test_clean(self):
        self.assertEqual(self.check(), [])

    def test_extension_file_is_tested_by_its_base_types_test_file(self):
        write(self.root, "SwiftiumKit/Sources/Model/Area/A+Extra.swift")
        self.assertEqual(self.check(), [])  # ATests.swift covers A+Extra.swift
        write(self.root, "SwiftiumKit/Sources/Model/Area/B+Extra.swift")
        self.assertEqual(self.check(), ["violation: source-file-no-test:SwiftiumKit/Sources/Model/Area/B+Extra.swift"])

    def test_source_area_without_test_folder(self):
        write(self.root, "Swiftium/Lib/L.swift")
        write(self.root, "SwiftiumKit/Sources/Model/Extra/E.swift")
        self.assertEqual(self.check(), ["violation: source-no-test:Swiftium/Lib",
                                        "violation: source-no-test:SwiftiumKit/Sources/Model/Extra"])

    def test_test_area_without_source_folder(self):
        write(self.root, "SwiftiumTests/Old/OTests.swift")
        write(self.root, "SwiftiumKit/Tests/ModelTests/Old/OTests.swift")
        write(self.root, "SwiftiumKit/Tests/ModelTests/Fixtures/data.bin")  # resources are not test areas
        self.assertEqual(self.check(), ["violation: test-no-source:SwiftiumKit/Tests/ModelTests/Old",
                                        "violation: test-no-source:SwiftiumTests/Old"])

    def test_target_missing_from_map(self):
        self.assertEqual(self.check(set()), ["violation: no-tests:FileIO"])
        self.targets["Late"] = {"type": "regular", "path": "Sources/Late", "deps": set()}
        write(self.root, "SwiftiumKit/Sources/Late/L.swift")
        self.assertIn("violation: no-tests:Late", self.check())
        # a C target (no Swift) and a binary target need no tests
        self.targets["C"] = {"type": "regular", "path": "Sources/C", "deps": set()}
        write(self.root, "SwiftiumKit/Sources/C/c.c")
        self.assertNotIn("violation: no-tests:C", self.check())

    def test_test_folder_of_helpers_only_is_not_tested(self):
        write(self.root, "Swiftium/Lib/L.swift")
        write(self.root, "SwiftiumTests/Lib/Helper.swift", "final class Helper {}\n")
        write(self.root, "SwiftiumKit/Sources/Model/Extra/E.swift")
        write(self.root, "SwiftiumKit/Tests/ModelTests/Extra/Helper.swift", "struct Helper {}\n")
        self.assertEqual(self.check(), ["violation: source-no-test:Swiftium/Lib",
                                        "violation: source-no-test:SwiftiumKit/Sources/Model/Extra"])
        write(self.root, "SwiftiumKit/Tests/ModelTests/Extra/ETests.swift", "final class ETests: XCTestCase {}\n")
        write(self.root, "SwiftiumTests/Lib/LTests.swift", "@Suite struct LTests { @Test func a() {} }\n")
        self.assertEqual(self.check(), [])

    def test_source_file_needs_its_test_file(self):
        write(self.root, "SwiftiumKit/Sources/Model/Area/Deep/D.swift")
        write(self.root, "SwiftiumKit/Sources/Model/Area/B.swift")
        want = ["violation: source-file-no-test:SwiftiumKit/Sources/Model/Area/B.swift",
                "violation: source-file-no-test:SwiftiumKit/Sources/Model/Area/Deep/D.swift"]
        self.assertEqual(self.check(), want)
        listed = self.base | {l.split(" ", 1)[1] for l in want}
        self.assertEqual(self.check(listed), [])
        write(self.root, "SwiftiumKit/Tests/ModelTests/Area/BTests.swift", TEST)
        self.assertEqual(self.check(listed), [
            "stale exception (remove it): source-file-no-test:SwiftiumKit/Sources/Model/Area/B.swift"
            " (delete that line from tools/test_map_layout_exceptions.txt)"])

    def test_file_exceptions_come_from_the_list_file(self):
        write(self.root, "SwiftiumKit/Sources/Model/Area/B.swift")
        line = "source-file-no-test:SwiftiumKit/Sources/Model/Area/B.swift"
        write(self.root, test_map.LAYOUT_EXCEPTIONS, line + "\n")
        with mock.patch.object(test_map, "EXCEPTIONS", self.base):
            self.assertEqual(test_map.check(self.root, self.targets), [])

    def test_stale_exception_fails(self):
        self.assertEqual(self.check(self.base | {"source-no-test:Swiftium/Gone"}),
                         ["stale exception (remove it): source-no-test:Swiftium/Gone"])

    def test_real_repo_passes(self):
        # needs the Swift toolchain only through dump-package; the checked-in exception list must match today's tree
        try:
            targets = test_map.load_package(ROOT)
        except SystemExit as e:
            self.skipTest(str(e))
        self.assertEqual(test_map.check(ROOT, targets), [])


class ReleaseBuildTests(unittest.TestCase):
    def test_workcount_or_debug_code_asks_for_the_release_test_build(self):
        line = test_map.release_build(["SwiftiumKit/Sources/SwiftiumModel/WorkCount.swift"], "lane")
        self.assertEqual(len(line), 1)
        self.assertIn("-c release -Xswiftc -enable-testing", line[0])
        self.assertIn("/private/tmp/swiftium-scratch/lane-release", line[0])
        self.assertEqual(test_map.release_build(["docs/ai-reference/workflow.md"], "lane"), [])


if __name__ == "__main__":
    unittest.main()
