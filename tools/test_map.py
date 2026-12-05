#!/usr/bin/env python3
"""Which tests cover these files, and the layout check that keeps that answer true.

  tools/test_map.py [paths...] [--changed] [--base B] [--full] [--json] [--feature F] [--sim UUID]
  tools/test_map.py --check
  tools/test_map.py --perf-needed [paths...] [--changed]   YES/NO: does a perf-scenario run apply
  tools/test_map.py --heavy-skip                           the `swift test --skip` regex of the HEAVY tests

The repo mapper behind the kit's `test_map.py` (config `test_map.command`): the kit passes its arguments through.
Quick tier (default): the package line skips the HEAVY tests (`--skip`, listed by --help) except those declared in a given test
file; --full keeps them all and marks the line with the env word `PARALAX_TIER=full`, so run_tests.py adds no skip. A
hand-written focused `swift test` gets the `--heavy-skip` regex from the kit's run_tests.py. --json adds `tier` and
`heavy_skipped`.

Default output is one command per line, each meant to follow
`python3 "<kit>/tools/run_tests.py" start --agent A --label L [--sim] --`; a line that needs the simulator starts with `SIM `
(run it with --sim and without that prefix). Nothing to run: no output.
--changed: `git diff --name-only <base>...HEAD` (--base, default the first `protected_branches` entry of
.claude/paralax.json) plus staged, unstaged and untracked paths.

Map: package source SwiftiumKit/Sources/<T>/... -> tests of T and of every target depending on T (transitively,
from `swift package dump-package`, ~1 s); Package.swift -> all package tests; a package test file -> its target;
hosted tests of a package source file, symbol rule first: the top-level type/func names it declares (and the types it
extends; a deleted file is read from `git show HEAD:`, the whole hosted suite if that fails) are searched as whole
words in Swiftium/ and SwiftiumTests/, which selects the test files that mention them and the test files that mention
the names of each app file or test helper that does (that app file is not run by area). Only when no app or test file mentions any
name, a source under Sources/<T>/<Area>/ falls back to all hosted IDs of SwiftiumTests/<Area>/ (when that app folder
exists; areas with no app match keep smoke only; the full hosted suite runs at merge).
App source Swiftium/<Area>/... given by the caller -> hosted IDs of SwiftiumTests/<Area>/ plus the top-level
SwiftiumTests/*.swift (whole SwiftiumAppTests when the area has no mirrored folder, except App) and, by symbol, the
test files in any area that mention the file's names. An app source or perf-baseline.json
change also selects tools/test_perf_baseline.py. An app test file -> its own IDs (a helper file with
no tests, also a deleted one read from HEAD -> whole SwiftiumAppTests); tools/*.py and tools/private/*.py -> its tools test; docs -> nothing. Any Swift change adds the smoke set. Mirrored layout: Sources/<T>/<Area>/X.swift is tested in
Tests/<T>Tests/<Area>/ (the folder must hold a test), Swiftium/<Area> in SwiftiumTests/<Area> (--check enforces it, ratchet style).
"""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
APP_SUITE = "SwiftiumAppTests"

# Smoke set (at most 5 tests, run with every Swift change). It catches a broken package boundary or a broken app host:
#  - packageSourcesGainNoNewImports, appSourceDoesNotImportFormatsOrReexportModules, editorImportsStayUIFreeAndCLIAvoidsEditor:
#    the import ratchet and source boundary, a few seconds in SwiftiumSessionTests, fail on any module-boundary slip.
#  - settingsDetectHostedTestsWithoutTheConfigurationEnvironmentVariable: the app host launches and test settings are isolated.
#  - barRowsKeepOneLineAndTheColumnFitsThem: a hosted layout test that renders the app's FittingRows (needs the views to link and run).
SMOKE_PACKAGE = ("SwiftiumSessionTests", ["packageSourcesGainNoNewImports", "appSourceDoesNotImportFormatsOrReexportModules",
                                          "editorImportsStayUIFreeAndCLIAvoidsEditor"])
SMOKE_HOSTED = ["settingsDetectHostedTestsWithoutTheConfigurationEnvironmentVariable()", "barRowsKeepOneLineAndTheColumnFitsThem()"]

# Heavy tier: the one definition of the package tests a focused (quick-tier) run skips; `--full`, the lane gate and the merge tip run them.
# Measured 2026-11-24 from /private/tmp/swiftium-runs (`Test X() passed|failed after N seconds`, 193 runs in 36 h). Threshold 10 s:
#  - the MEDIAN over focused runs (logs of <= 300 results; whole-target and whole-suite runs are dominated by parallel contention and
#    the HeavyTestGate queue) is over 10 s on at least 2 runs, and no run finished under 1 s (that is a light test that waited);
#  - plus the corpus-wide / large-board / *Timing(s) tests seen only in bigger runs, whose fastest run took over 60 s.
# No naming rule: `corpus*`, `*Work` and `*Timing` also name light tests (pastePolygonWork 0.1 s, corpusPolygonArcsReshapedSave 4 s).
# Entries are `Suite/function` (free @Test: `function`); HEAVY_SKIP matches the Swift Testing identifier `Target.Suite/function(`
# exactly, so a light test sharing a prefix or a name in another suite still runs (drcRunGpu, PcbEditWorkCountTests/componentMoveWork).
# Hosted: the only hosted test over 10 s is shellShowsTheClusterPerView (10.7 s median), so no -skip-testing.
# ponytail: hand-kept list from one measurement; re-measure (same rule) when focused runs get slow again or a heavy test is renamed.
HEAVY = (
    # AltiumFormatsTests
    "PcbStackWriterTests/corpusStackEditsRoundTrip", "PcbStackLayerTests/corpusAddRemoveRoundTrip",
    "PcbRuleSchemaTests/corpusChoicesAndClearanceMatrices", "PolygonSaveTests/corpusDeletedFirstPolygonSaves",
    "PolygonSaveTests/corpusDeletedMiddlePolygonSaves", "PolygonSaveTests/corpusTwoDeletedPolygonsSave",
    "PcbComponentRemovePlaceTests/corpusDeletedAndPlacedComponentSaves", "PcbComponentRemovalTests/corpusRemovedComponentSaves",
    "PcbDimensionsTests/corpusRemovedDimensionSaves", "PcbDimensionsTests/corpusRemovedDimensionReferenceSaves",
    "PcbDimensionsTests/bytesOutsideTheValuesMustBeTheOpenedOnes",
    "EcoPackBuilderTests/nec01NetAddedWithTwoPads", "EcoPackBuilderTests/nec02ClassedNetRenamedLonger",
    "EcoPackBuilderTests/nec03NetRemovedWithPolygonOnALaterNet", "EcoPackBuilderTests/nec04FourPadsMovedBetweenNets",
    "EcoPackBuilderTests/nec07ClassesEdited", "EcoPackBuilderTests/nec09NamedNetWithOnePad",
    "corpusPcbDocsImportWithoutProblems", "corpusRowwiseEncodeEqualsFullTableEncode", "corpusStructuralSavesReopenByOrder",
    "dependencyGuardsOnTheCorpus", "everyCorpusBinaryBoardReencodesExactly", "everyCorpusBinarySchematicSavesUnchangedAndStructurally",
    "libraryAndProjectCorpusExplicitCoverage", "libraryViaCorpusRecordsReencodeUnchanged", "padStackBlocksRegenerateFromTheirStacks",
    # SwiftiumDerivedTests, SwiftiumRenderTests
    "PcbRuleOracleTests/corpusOracleAgreesWithTheBatch", "PcbQueryEvaluatorTests/corpusPerObjectScopes", "PcbDrcTests/previewForkOnCorpus",
    "bandRuleKeepsTheKernelHitsOnTheLargeBoard", "kernelPicksEqualTheDoubleTestOnGeneratedShapes",
    "MetalNarrowPhaseTests/corpusEqualsTheCpuPass", "RegionMoveCorpusTests/corpusMovedHoledAndArcRegionsSave",
    "PcbSmdCheckTests/cornerDragOnUrukul",
    # SwiftiumSessionTests, SwiftiumCLITests
    "OutputJobEditingTests/corpusPreservesEveryByteAndOnlyPatchesExpectedLines", "PcbDrcRunWorkTests/drcRun",
    "PcbLargeDrcAdvanceWorkTests/largeDrcAdvance", "FabricationOutputTests/editedCopperNextToAPourWarnsOnce",
    "PcbEditWorkCountTests/largestBoardTiming", "EcoQueriesTests/openRexIsInSync", "EcoQueriesTests/tiExplainedLinesAndTiming",
    "ProbeSearchTests/openRexProbeSearchTiming", "PCBScenePatchTests/parallelFullBuildEqualsSerialOnTheTIBoard",
    "PCBScenePatchTests/tiPadSizeEditPatches", "EcoApplyTests/tiMutatedCopyAppliesInOneUndoStep",
    "PcbEditCLITests/pcbAddMoveDeleteOnACorpusBoard",
    # SwiftiumEditorPCBTests (work counts), SwiftiumEditorWorkspaceTests (timings)
    "PcbLargeBoardWorkTests/largeBoardWork", "PcbLargeComponentMoveWorkTests/componentMoveWork",
    "PcbLargeComponentRotateWorkTests/componentRotateWork", "PcbLargePolygonDragWorkTests/polygonDragWork",
    "PcbSnapHoverWorkTests/snapHoverWork", "PcbRepourViewerPatchWorkTests/repourViewerPatch",
    "PcbRepourWorkTests/repourAfterAViaMove", "PcbRepourWorkTests/repourSelectedLarge",
    "PcbPropertiesPreviewTimingTests/largeBoardPolygonEdit", "PcbPropertiesPreviewTimingTests/largeBoardPolygonHatchDone",
    "PcbLargeBoardRenderTimingTests/largeBoardTargets", "LargeOutJobTimingTests/largeOutJobTimings",
    "LargeLibraryTimingTests/largePcbLibTimings", "LargeSheetTimingTests/largeSheetTimings",
)
def heavy_skip(entries=HEAVY):
    """`swift test --skip` regex of these HEAVY entries (searched in each test identifier)."""
    return r"\.(" + "|".join(map(re.escape, entries)) + r")\("


HEAVY_SKIP = heavy_skip()
FULL_TIER = "PARALAX_TIER=full"  # env word on a package line with no skip: the kit's run_tests.py leaves it full


def heavy_in(root, paths):
    """HEAVY entries declared in the given test files: a change to a heavy test runs it in the quick tier too."""
    texts = [package_file_text(root, p) or "" for p in paths if p.endswith(".swift") and "Tests/" in p]
    return {e for e in HEAVY for t in texts if re.search(rf"\bfunc {e.rpartition('/')[2]}\(", t)}

# Until E1 moves the top-level SwiftiumTests/*.swift files into area folders, every app source change also selects them,
# and the App area (no mirrored folder) maps to them alone. Any other area without a mirrored folder maps to the whole suite.
# Test target of a source target not named <T>Tests.
TEST_TARGET_ALIASES = {"swiftium": "SwiftiumCLITests"}

LAYOUT_EXCEPTIONS = "tools/test_map_layout_exceptions.txt"  # per-file ratchet: one source-file-no-test:<path> per line

# Today's layout violations ("kind:path"). A new violation fails; an entry that no longer applies fails too, so this only shrinks.
EXCEPTIONS = {
    "no-tests:SwiftiumFileIO",
    "source-no-test:SwiftiumKit/Sources/SwiftiumModel/Library",
    "source-no-test:SwiftiumKit/Sources/SwiftiumModel/Project",
    "source-no-test:SwiftiumKit/Sources/SwiftiumModel/Schematic",
    "source-no-test:SwiftiumKit/Sources/SwiftiumSession/Documents",
    "test-no-source:SwiftiumKit/Tests/SwiftiumSessionTests/PCB",
}


# ---- package model -------------------------------------------------------------------------------------------------

def parse_package(dump):
    """dump-package dict -> {name: {"type", "path", "deps"}}; type is regular|test|executable|binary|..."""
    targets = {}
    for t in dump["targets"]:
        deps = set()
        for d in t.get("dependencies", []):
            for kind in ("target", "byName"):
                if kind in d:
                    deps.add(d[kind][0])
        default = ("Tests/" if t["type"] == "test" else "Sources/") + t["name"]
        targets[t["name"]] = {"type": t["type"], "path": (t.get("path") or default).strip("/"), "deps": deps}
    return targets


def load_package(root):
    env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
    out = subprocess.run(["swift", "package", "dump-package", "--package-path", str(root / "SwiftiumKit")],
                         capture_output=True, text=True, env=env)
    if out.returncode:
        sys.exit(f"test_map: swift package dump-package failed: {out.stderr.strip()[:300]}")
    return parse_package(json.loads(out.stdout))


def closure(targets, name, seen=None):
    """name and everything it depends on, transitively."""
    seen = seen if seen is not None else set()
    if name in targets and name not in seen:
        seen.add(name)
        for d in targets[name]["deps"]:
            closure(targets, d, seen)
    return seen


def tests_for_target(targets, name):
    """Test targets whose dependency closure contains `name` (its own tests and every dependent's)."""
    return {t for t, v in targets.items() if v["type"] == "test" and name in closure(targets, t)}


def owner(targets, rel, tests):
    """Target whose path is the longest prefix of rel (package-relative); tests picks test or non-test targets."""
    best = None
    for name, v in targets.items():
        if (v["type"] == "test") == tests and (rel == v["path"] or rel.startswith(v["path"] + "/")):
            if best is None or len(v["path"]) > len(targets[best]["path"]):
                best = name
    return best


# ---- hosted test IDs -----------------------------------------------------------------------------------------------

TOP_TYPE = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:final|public|private|fileprivate|internal)\s+)*"
                      r"(?:struct|class|enum|actor|extension)\s+(\w+)(.*)")
FUNC = re.compile(r"\bfunc\s+(\w+)")


def hosted_ids(text, suite=APP_SUITE):
    """IDs `<suite>/<name>` of one test file: top-level suites and XCTestCase classes by type, free @Test by function."""
    lines = text.splitlines()
    ids = set()
    current = None  # (name, is_suite_so_far)

    def close():
        if current and current[1]:
            ids.add(f"{suite}/{current[0]}")

    for i, line in enumerate(lines):
        m = TOP_TYPE.match(line)
        if m:
            close()
            attrs = line
            j = i - 1
            while j >= 0 and lines[j].startswith("@"):
                attrs += lines[j]
                j -= 1
            current = [m.group(1), "@Suite" in attrs or "XCTestCase" in m.group(2)]
            continue
        if line[:1] not in (" ", "\t") and re.match(r"(?:@\w+(?:\([^)]*\))?\s+)*@Test\b", line):
            # free test: collect the attribute (parentheses may span lines) and the function name after it
            close()
            current = None
            tail = "\n".join(lines[i:i + 12])
            attr = tail[tail.index("@Test"):]
            params = False
            if attr.startswith("@Test("):
                depth, k = 0, 5
                while k < len(attr):
                    depth += attr[k] == "("
                    depth -= attr[k] == ")"
                    k += 1
                    if depth == 0:
                        break
                params = "arguments:" in attr[:k]
                attr = attr[k:]
            f = FUNC.search(attr)
            if f:
                ids.add(f"{suite}/{f.group(1)}" + ("" if params else "()"))
        elif current and re.match(r"\s+(?:@\w+(?:\([^)]*\))?\s+)*@Test\b", line):
            current[1] = True
    close()
    return ids


def ids_of_files(files):
    ids = set()
    for f in files:
        ids |= hosted_ids(Path(f).read_text(errors="replace"))
    return ids


# ---- mapping -------------------------------------------------------------------------------------------------------

def swift_files(d):
    return sorted(d.rglob("*.swift")) if d.is_dir() else []


DECL = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|open|final|private|fileprivate|internal|indirect|nonisolated)\s+)*"
                  r"(struct|class|enum|actor|protocol|typealias|func|extension)\s+(\w+)", re.M)


# Extending these says nothing about a file (every app file mentions String): not searched.
IMPORT_LINE = re.compile(r"^[ \t]*(?:@\w+\s+)*import\s.*$", re.M)  # `@testable import SwiftiumApp` is not a mention of the type SwiftiumApp
COMMON_TYPES = {"String", "Substring", "Character", "Int", "UInt", "Double", "Float", "Bool", "Array", "Dictionary", "Set",
                "Optional", "Sequence", "Collection", "Data", "Date", "URL", "UUID", "CGFloat", "CGPoint", "CGSize", "CGRect"}


def declared_names(text, extended=True, visible=False):
    """Top-level (column 0) type and function names of a Swift file, and (extended) the type each extension extends.
    `visible`: only what another file can use (no private/fileprivate, @Test functions, @Suite or *Tests types)."""
    names = set()
    for m in DECL.finditer(text):
        if not extended and m.group(1) == "extension":
            continue
        if visible:
            before = text[:m.start()].rstrip().rsplit("\n", 1)[-1].strip()
            if (re.search(r"\b(?:private|fileprivate)\b", m.group(0)) or re.fullmatch(r"@(?:Test|Suite)(?:\(.*\))?", before)
                    or "@Test" in m.group(0) or "@Suite" in m.group(0) or m.group(2).endswith("Tests")):
                continue
        names.add(m.group(2))
    return names - COMMON_TYPES


def package_file_text(root, p):
    """Content of a changed package file; a deleted one comes from HEAD. None when neither works."""
    f = root / p
    if f.is_file():
        return f.read_text(errors="replace")
    out = subprocess.run(["git", "-C", str(root), "show", f"HEAD:{p}"], capture_output=True, text=True)
    return out.stdout if out.returncode == 0 else None


def all_tools_tests(root):
    return sorted(str(p.relative_to(root)) for p in [*(root / "tools").glob("test_*.py"), *(root / "tools/private").glob("test_*.py")])


def plan(paths, root, targets):
    """Structured set of tests covering `paths` (repo-relative)."""
    pkg, hosted, whole, tools = set(), set(), False, set()
    smoke = False
    perf_test = {"tools/test_perf_baseline.py"} if (root / "tools/test_perf_baseline.py").is_file() else set()
    all_tests = {n for n, v in targets.items() if v["type"] == "test"}
    app_texts = None  # {repo-relative path: text} of Swiftium/ and SwiftiumTests/, read once when a package file needs it
    paths = list(paths)  # files that mention a changed package symbol are appended and handled like changed app files
    given = len(paths)  # only the given paths cascade by symbol: one level

    def mentions(names):
        nonlocal app_texts
        if app_texts is None:
            app_texts = {str(f.relative_to(root)): IMPORT_LINE.sub("", f.read_text(errors="replace"))
                         for d in ("Swiftium", "SwiftiumTests") for f in swift_files(root / d)}
        word = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(names))) + r")\b")
        return [a for a, t in sorted(app_texts.items()) if word.search(t)]

    def tests_naming(p, extended=True, visible=False):
        """SwiftiumTests files that mention the names of app file p (all of them, also those already queued)."""
        names = declared_names(package_file_text(root, p) or "", extended, visible) if p.endswith(".swift") else set()
        return [a for a in mentions(names) if a.startswith("SwiftiumTests/")] if names else []

    for i, p in enumerate(paths):
        parts = p.split("/")
        if p == "SwiftiumKit/Package.swift":
            pkg |= all_tests
            smoke = True
        elif parts[0] == "SwiftiumKit" and len(parts) > 2 and parts[1] in ("Sources", "Tests"):
            rel = "/".join(parts[1:])
            smoke = True
            test = owner(targets, rel, True)
            src = owner(targets, rel, False)
            if test:
                pkg.add(test)
            elif src:
                pkg |= tests_for_target(targets, src)
                rest = rel[len(targets[src]["path"]) + 1:].split("/")
                text = package_file_text(root, p) if p.endswith(".swift") else ""
                if text is None:
                    whole = True  # deleted and not in HEAD: conservative
                names = declared_names(text or "")
                hits = mentions(names) if names else []
                if len(rest) > 1 and not hits:  # the symbol rule decides; the whole app area is only the fallback
                    hosted |= ids_of_files(swift_files(root / "SwiftiumTests" / rest[0]))
                paths += [a for a in hits if a not in paths]
        elif parts[0] == "Swiftium" and len(parts) > 1:
            smoke = True
            tools |= perf_test
            area = parts[1] if len(parts) > 2 else None
            if area is None:
                whole = True
            else:
                hits = tests_naming(p, i < given)  # a cascaded file's extensions are not its names; tests in any area that mention this file's names
                paths += [a for a in hits if a not in paths]
                if i < given or not hits:  # a cascaded app file with mentioning tests does not pull its whole area
                    folder = root / "SwiftiumTests" / area
                    top = ids_of_files(sorted((root / "SwiftiumTests").glob("*.swift")))
                    found = ids_of_files(swift_files(folder))
                    if found:
                        hosted |= found | top
                    elif area == "App":
                        hosted |= top
                    elif folder.is_dir() or swift_files(root / "Swiftium" / area):
                        whole = True  # no mirrored folder: conservative
        elif parts[0] == "SwiftiumTests" and p.endswith(".swift"):
            smoke = True
            text = package_file_text(root, p)  # a deleted file comes from HEAD
            if text is None:
                whole = True
            else:
                found = hosted_ids(text)
                if found:
                    hosted |= found if (root / p).is_file() else set()  # a deleted test's IDs no longer exist
                elif i < given:
                    whole = True  # a helper without tests: conservative
                if i >= given:  # reached by symbol: the tests that name its (helper) types stand for it, also if it holds tests
                    paths += [a for a in tests_naming(p, False, True) if a not in paths]
        elif p == "tools/perf-baseline.json":
            tools |= perf_test
        elif parts[0] == "tools" and p.endswith(".py") and (len(parts) == 2 or (len(parts) == 3 and parts[1] == "private")):
            mine = "/".join([*parts[:-1], f"test_{parts[-1]}"])
            if not (root / mine).is_file() and parts[-1].startswith("test_"):
                mine = p  # a tools test itself
            tools |= {mine} if (root / mine).is_file() else set(all_tools_tests(root))
        elif parts[0] == ".claude" and p.endswith(".py"):
            tools |= set(all_tools_tests(root))
    if whole:
        hosted = {APP_SUITE}
    return {"package_tests": sorted(pkg), "hosted": sorted(hosted), "tools": sorted(tools),
            "smoke": {"package": [f"{SMOKE_PACKAGE[0]}.{n}" for n in SMOKE_PACKAGE[1]] if smoke else [],
                      "hosted": [f"{APP_SUITE}/{n}" for n in SMOKE_HOSTED] if smoke else []}}


def venv_python():
    """tools/.venv python of this checkout, else of the main checkout (worktrees share it); Pillow and the other tool deps live there."""
    rel = "tools/.venv/bin/python3"
    if (ROOT / rel).exists():
        return rel
    common = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    main = Path(common).parent / rel if common else None
    return str(main) if main and main.exists() else rel


def commands(result, feature, sim, full=False, keep=()):
    """Ready command lines for a plan; the package line skips the HEAVY tests (but those in `keep`) unless `full`."""
    prefix = ["env", f"DEVELOPER_DIR={DEVELOPER_DIR}"]
    skipped = [] if full else [e for e in HEAVY if e not in keep]
    tier = ["env", FULL_TIER] + prefix[1:] if not skipped else prefix
    out = []
    alts = [f"{t}\\." for t in result["package_tests"]]
    if result["smoke"]["package"]:
        target, names = SMOKE_PACKAGE
        if target not in result["package_tests"]:
            alts.append(f"{target}\\.({'|'.join(names)})")
    if alts:
        out.append(tier + ["swift", "test", "--package-path", "SwiftiumKit", "--scratch-path",
                             f"/private/tmp/swiftium-scratch/{feature}", "--filter", f"^({'|'.join(alts)})"]
                   + (["--skip", heavy_skip(skipped)] if skipped else []))
    hosted = result["hosted"] if APP_SUITE in result["hosted"] else sorted(set(result["hosted"]) | set(result["smoke"]["hosted"]))
    if hosted:
        out.append(["SIM"] + prefix + ["xcodebuild", "-project", "Swiftium.xcodeproj", "-scheme", "Swiftium", "-destination",
                             f"platform=iOS Simulator,id={sim}", "-derivedDataPath", f"/private/tmp/swiftium-dd/{feature}-test",
                             "-collect-test-diagnostics", "never"] + [f"-only-testing:{i}" for i in hosted] + ["test"])
    if result["tools"]:
        out.append(["env", "PYTHONPATH=tools:tools/private", venv_python(), "-m", "unittest"] + result["tools"])
    return [" ".join(shlex.quote(a) for a in c) for c in out]


# ---- layout check --------------------------------------------------------------------------------------------------

PACKAGE_TEST = re.compile(r"@Test\b|@Suite\b|\bXCTestCase\b")


def areas(d, skip=(), has_tests=None):
    """Names of first-level folders of d holding Swift files (holding tests, per has_tests(files), when given)."""
    if not d.is_dir():
        return set()
    return {c.name for c in d.iterdir() if c.is_dir() and not c.name.startswith(".") and c.name not in skip and swift_files(c)
            and (has_tests is None or has_tests(swift_files(c)))}


def package_has_tests(files):
    return any(PACKAGE_TEST.search(f.read_text(errors="replace")) for f in files)


def layout_problems(root, targets):
    """Set of "kind:path" violations of the mirrored layout."""
    problems = set()
    pkg = root / "SwiftiumKit"
    paths = {v["path"] for v in targets.values()}
    for name, v in sorted(targets.items()):
        if v["type"] in ("test", "binary"):
            continue
        src = pkg / v["path"]
        if not swift_files(src):
            continue  # C target: nothing to test in Swift
        test = TEST_TARGET_ALIASES.get(name, f"{name}Tests")
        if test not in targets:
            problems.add(f"no-tests:{name}")
            continue
        nested = {Path(p).name for p in paths if Path(p).parent == Path(v["path"])}  # a target living inside this one
        test_dir = pkg / targets[test]["path"]
        s, t = areas(src, nested), areas(test_dir)
        tested = areas(test_dir, has_tests=package_has_tests) & s  # a folder of helpers alone tests nothing
        problems |= {f"source-no-test:SwiftiumKit/{v['path']}/{a}" for a in s - tested}
        problems |= {f"test-no-source:SwiftiumKit/{targets[test]['path']}/{a}" for a in t - s}
        for a in sorted(tested):  # per file: Sources/<T>/<rel>/X.swift needs Tests/<T>Tests/<rel>/XTests.swift
            for f in swift_files(src / a):
                rel = f.relative_to(src)
                if not any((test_dir / rel.parent / f"{n}Tests.swift").is_file() for n in dict.fromkeys((f.stem, f.stem.split("+")[0]))):  # Foo+Bar.swift: FooTests.swift
                    problems.add(f"source-file-no-test:SwiftiumKit/{v['path']}/{rel}")
    s, t = areas(root / "Swiftium"), areas(root / "SwiftiumTests")
    tested = areas(root / "SwiftiumTests", has_tests=lambda files: bool(ids_of_files(files)))
    problems |= {f"source-no-test:Swiftium/{a}" for a in s - tested}
    problems |= {f"test-no-source:SwiftiumTests/{a}" for a in t - s}
    return problems


def file_exceptions(root):
    """Lines of the per-file ratchet list (source-file-no-test:<path>, sorted); only shrinks."""
    f = root / LAYOUT_EXCEPTIONS
    return {l for l in f.read_text().splitlines() if l.strip()} if f.is_file() else set()


def check(root, targets, exceptions=None):
    """Error lines: new violations and exceptions that no longer apply."""
    if exceptions is None:
        exceptions = EXCEPTIONS | file_exceptions(root)
    problems = layout_problems(root, targets)
    return ([f"violation: {p}" for p in sorted(problems - exceptions)]
            + [f"stale exception (remove it): {p}" + (f" (delete that line from {LAYOUT_EXCEPTIONS})"
                                                    if p.startswith("source-file-no-test:") else "")
               for p in sorted(exceptions - problems)])


# ---- changed paths and CLI -----------------------------------------------------------------------------------------

def main_branch():
    """The first `protected_branches` entry of .claude/paralax.json (the kit's main branch), else main."""
    try:
        return (json.loads((ROOT / ".claude/paralax.json").read_text()).get("protected_branches") or ["main"])[0]
    except (OSError, ValueError):
        return "main"


def changed_paths(root, base="main"):
    paths = set()
    for args in (["diff", "--name-only", f"{base}...HEAD"], ["diff", "--name-only"], ["diff", "--name-only", "--cached"],
                 ["ls-files", "--others", "--exclude-standard"]):
        out = subprocess.run(["git", "-C", str(root)] + args, capture_output=True, text=True)
        if out.returncode:
            sys.exit(f"test_map: git {' '.join(args)} failed: {out.stderr.strip()[:200]}")
        paths |= {line for line in out.stdout.splitlines() if line}
    return sorted(paths)


# Package sources that no perf scenario runs through (every other target feeds the data/scene/edit path); the app is always on it.
PERF_FREE_SOURCES = ("swiftium", "SwiftiumBench", "SwiftiumSQL", "SwiftiumSTEP")  # not SwiftiumTestSupport: scenarios use its fixtures


def perf_needed(paths, root, base="main"):
    """-> (needed, reason): a change on a perf scenario's path (data, scene, edit code, any app file, the scenario tests)."""
    baseline = root / "tools/perf-baseline.json"
    names = set()  # a package scenario names its test class, a hosted one (SwiftiumAppTests/<function>) its function
    if baseline.is_file():
        for v in json.loads(baseline.read_text())["scenarios"].values():
            cls, _, fn = v["test"].partition("/")
            names.add(fn.split("(")[0] if cls == APP_SUITE else cls)
    for p in paths:
        if p in ("Package.swift", "SwiftiumKit/Package.swift", "tools/perf-baseline.json", "tools/perf_check.py"):
            return True, p
        if p.startswith("SwiftiumKit/Sources/") and p.split("/")[2] not in PERF_FREE_SOURCES or (p.startswith("Swiftium/") and p.endswith(".swift")):
            return True, p
        if p.endswith(".swift") and "Tests/" in p:
            f = root / p
            if not f.is_file():
                return True, p + " was deleted or moved (it may have held a perf scenario test)"
            before = subprocess.run(["git", "-C", str(root), "show", f"{base}:{p}"], capture_output=True, text=True).stdout
            if any(n in f.read_text(errors="ignore") or n in before for n in names):
                return True, p + " holds (or held) a perf scenario test"
    return False, "no changed file is on a perf scenario's path"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog="heavy tier (package tests measured over 10 s; skipped unless --full; see HEAVY):\n  "
                                        + "\n  ".join(HEAVY))
    ap.add_argument("paths", nargs="*")
    ap.add_argument("--full", action="store_true", help="also run the heavy tier (lane gate); default is the quick tier")
    ap.add_argument("--changed", action="store_true")
    ap.add_argument("--base", default=main_branch(), help="ref --changed diffs against")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--perf-needed", action="store_true")
    ap.add_argument("--heavy-skip", action="store_true")
    ap.add_argument("--feature", default=ROOT.name)
    ap.add_argument("--sim", default="<iPad-UUID>")
    args = ap.parse_args(argv)
    if args.heavy_skip:
        print(HEAVY_SKIP)
        return 0
    targets = load_package(ROOT)
    if args.check:
        errors = check(ROOT, targets)
        print("\n".join(errors) if errors else "test_map: layout ok")
        return 1 if errors else 0
    paths = [str(Path(p).resolve().relative_to(ROOT)) if Path(p).is_absolute() else p for p in args.paths]
    if args.changed:
        paths += changed_paths(ROOT, args.base)
    if args.perf_needed:
        needed, why = perf_needed(paths, ROOT, args.base)
        print(f"{'YES' if needed else 'NO'}: {why}")
        return 0
    result = plan(paths, ROOT, targets)
    keep = heavy_in(ROOT, paths)
    if args.json:
        skipped = [] if args.full else [e for e in HEAVY if e not in keep]
        print(json.dumps(dict(result, tier="full" if args.full else "quick", heavy_skipped=skipped), indent=2))
        return 0
    lines = commands(result, args.feature, args.sim, args.full, keep) + release_build(paths, args.feature)
    if lines:
        print("\n".join(lines))
    return 0


RELEASE_PATHS = ("SwiftiumKit/Sources/SwiftiumModel/WorkCount.swift", "SwiftiumKit/Sources/SwiftiumTestSupport/PerfBaseline.swift")


def release_build(paths, feature):
    """The Release test build when a change touches WorkCount/PerfBaseline or a Swift file with `#if DEBUG`: a test reading
    DEBUG-only counters outside `#if DEBUG` broke the Release test build on main (pour-fields P1, found 2026-11-21)."""
    def debug_only(p):
        f = ROOT / p
        return p.endswith(".swift") and f.exists() and "#if DEBUG" in f.read_text(errors="replace")
    if not any(p in RELEASE_PATHS or debug_only(p) for p in paths):
        return []
    return [f"env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --build-tests -c release -Xswiftc -enable-testing "
            f"--package-path SwiftiumKit --scratch-path /private/tmp/swiftium-scratch/{feature}-release"]


if __name__ == "__main__":
    sys.exit(main())
