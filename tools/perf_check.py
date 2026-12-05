#!/usr/bin/env python3
"""Perf check before every merge. Stdlib only. Timings warn, never fail; only a failed test does.

  tools/perf_check.py run --out FILE [--only PREFIX...] [--hosted-log LOG]   SwiftPM Debug perf set, every scenario twice, keeps the faster
  tools/perf_check.py compare --base main --from FILE                        table against the newest main entry of this machine
  tools/perf_check.py record --from FILE [--commit SHA] [--branch NAME]      (refused on work-count failures or a failed build; incomplete/missing and timing-target-failed scenarios skipped, the failed tests named in a note) append to resources/bench/perf-history.jsonl, regenerate resources/bench/perf.md
  tools/perf_check.py trend [SCENARIO] [--machine M]                         last 20 main entries per scenario of this (or M) machine

The scenario set is the SwiftPM tests of tools/perf-baseline.json. Hosted (iPad) PERF lines come from `--hosted-log` as series ipad-sim.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "tools/perf-baseline.json"


def resources_root():
    """The parent of SWIFTIUM_CORPUS when that folder is named `boards` (a worktree reaches the main checkout's data), else <repo>/resources."""
    corpus = Path(os.environ.get("SWIFTIUM_CORPUS", ""))
    return corpus.parent if corpus.name == "boards" else ROOT / "resources"


HISTORY = resources_root() / "bench/perf-history.jsonl"
TABLE = resources_root() / "bench/perf.md"
PERF = re.compile(r"\b(PERF|PERF-PHASE) (\S+) class=(interactive|loading|background) ms=([0-9.]+)")
ISSUE = re.compile(r"Test (\S+?) recorded an issue\b.*?: (.*)")
VERDICT = re.compile(r"Test (\S+?) (?:with \d+ test cases )?(passed|failed|was cancelled|was skipped)\b")
DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
AREAS = [("pcb-", "PCB"), ("doc-sheet", "Schematic"), ("doc-project", "Project"), ("doc-schlib", "Library"),
         ("doc-pcblib", "Library"), ("doc-outjob", "OutJob")]


def git(*args, cwd=ROOT):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True).stdout.strip()


# ---- parsing and flags (pure, tested by tools/test_perf_check.py)

def parse(text):
    """-> ({scenario: {class, ms}}, {phase: {class, ms}}, {failed|cancelled|skipped|timing_failed: [test names]}) of one run's output.
    timing_failed: failed tests whose every recorded issue is a missed wall-time target (`elapsed < limit`, PerfBaseline.expectWithin); the rest of failed are work counts."""
    scenarios, phases = {}, {}
    verdicts = {"failed": [], "cancelled": [], "skipped": [], "timing_failed": []}
    issues = {}  # test -> [is a timing issue, ...]
    for line in text.splitlines():
        if m := ISSUE.search(line):
            issues.setdefault(m[1], []).append("Expectation failed: elapsed < limit" in m[2] or "Expectation failed: (elapsed" in m[2])
        elif m := PERF.search(line):
            (phases if m[1] == "PERF-PHASE" else scenarios)[m[2]] = {"class": m[3], "ms": float(m[4])}
        elif (m := VERDICT.search(line)) and m[2] != "passed":
            verdicts[m[2].removeprefix("was ")].append(m[1])
    verdicts["timing_failed"] = [t for t in verdicts["failed"] if issues.get(t) and all(issues[t])]
    return scenarios, phases, verdicts


def settle(verdicts):
    """[verdicts of run 1, run 2, ...] -> the merged verdicts. A test that missed its wall-time target in one run and ran green in
    another is machine load (the recorded value is the faster run too): not failed. A target missed in every run, and every work-count failure, stays."""
    out = {k: [] for k in verdicts[0]}
    for v in verdicts:
        for k in v:
            out[k] += [t for t in v[k] if t not in out[k]]
    green = {t for t in out["timing_failed"] if any(t not in {*w["failed"], *w["cancelled"], *w["skipped"]} for w in verdicts)}
    out["failed"] = [t for t in out["failed"] if t not in green]
    out["timing_failed"] = [t for t in out["timing_failed"] if t not in green]
    return out


def faster(runs):
    """[{name: {class, ms}}, ...] (one per run) -> {name: {class, ms: the fastest, runs: [every run's ms]}}."""
    out = {}
    for run in runs:
        for name, v in run.items():
            e = out.setdefault(name, {"class": v["class"], "ms": v["ms"], "runs": []})
            e["ms"] = min(e["ms"], v["ms"])
            e["runs"].append(v["ms"])
    return out


def noisy(runs):
    return len(runs) > 1 and min(runs) > 0 and (max(runs) - min(runs)) / min(runs) > 0.3


def flag(kind, base, new):
    """WARN / BETTER / '' for a class and the main and branch ms (plan Q1). Background (compile/warmup after an edit) shares the loading thresholds."""
    delta, ratio = new - base, new / base if base else float("inf")
    if kind == "interactive":
        if (delta > 30 and ratio > 1.25) or (base < 200 < new):
            return "WARN"
        if (-delta > 30 and ratio < 0.75) or (new < 200 < base):
            return "BETTER"
    else:
        if delta > 250 and ratio > 1.25:
            return "WARN"
        if -delta > 250 and ratio < 0.75:
            return "BETTER"
    return ""


def incomplete(series, nruns):
    """Scenarios that printed in fewer than nruns runs: their 'faster' is not a full measure."""
    return sorted(n for n, v in series.items() if len(v["runs"]) < nruns)


def area(name, series):
    return "App" if series == "ipad-sim" else next((a for p, a in AREAS if name.startswith(p)), "Other")


# ---- run

def package_tests(only):
    """-> (tests, expected scenario names) of the SwiftPM tests in perf-baseline.json, limited to scenarios starting with an --only prefix."""
    scenarios = json.loads(BASELINE.read_text())["scenarios"]
    picked = {n: s["test"] for n, s in scenarios.items()
              if not s["test"].startswith("SwiftiumAppTests/") and (not only or any(n.startswith(p) for p in only))}
    return sorted(set(picked.values())), sorted(picked)


def load_pair():
    return round(os.getloadavg()[0], 2)


def run(a):
    tests, expected = package_tests(a.only)
    if not tests:
        sys.exit("no scenario matches --only")
    common = git("rev-parse", "--path-format=absolute", "--git-common-dir")
    env = {**os.environ, "DEVELOPER_DIR": DEVELOPER_DIR, "SWIFTIUM_PERF_STRICT": "1"}  # runs alone (--no-parallel): wall-time targets enforced
    env.setdefault("SWIFTIUM_CORPUS", str(Path(common).parent / "resources/boards"))
    out = Path(a.out).resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    result = {"date": time.strftime("%Y-%m-%d %H:%M:%S"), "commit": git("rev-parse", "HEAD"), "branch": git("rev-parse", "--abbrev-ref", "HEAD"),
              "machine": platform.node(), "config": "debug", "load_start": load_pair(), "series": {}, "phases": {},
              "failed": [], "timing_failed": [], "cancelled": [], "skipped": [], "build_failed": False}
    if not os.environ.get("PARALAX_KIT"):
        sys.exit("perf_check: PARALAX_KIT unset: run it through the kit's run_tests.py, or as PARALAX_KIT=<kit> python3 tools/perf_check.py")
    lock = ["python3", os.environ["PARALAX_KIT"] + "/tools/agent_lock.py"]
    where = ["--package-path", str(ROOT / "SwiftiumKit"), "--scratch-path", f"/private/tmp/swiftium-scratch/{ROOT.name}"]
    cmd = lock + ["all", "--", "swift", "test", *where, "--no-parallel", "--filter", "|".join(tests)]
    runs, phase_runs, logs, verdict_runs = [], [], [], []
    # Build under one normal slot first, so the exclusive `all` lock is held only for the test runs.
    blog = out.with_name(f"{out.stem}-build.log")
    t0 = time.monotonic()
    with open(blog, "w") as f:
        build_code = subprocess.run(lock + ["build", "--", "swift", "build", "--build-tests", *where], cwd=ROOT, env=env,
                                    stdout=f, stderr=subprocess.STDOUT).returncode
    print(f"build: {time.monotonic() - t0:.0f} s wall (slot wait and build)", flush=True)
    logs.append(str(blog))
    if build_code:
        result["build_failed"] = True
    for n in (1, 2) if not build_code else ():
        log = out.with_name(f"{out.stem}-run{n}.log")
        t0 = time.monotonic()
        with open(log, "w") as f:
            code = subprocess.run(cmd, cwd=ROOT, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
        print(f"run {n}: {time.monotonic() - t0:.0f} s wall (all-lock wait and tests)", flush=True)
        s, p, v = parse(log.read_text(errors="replace"))
        runs.append(s)
        phase_runs.append(p)
        logs.append(str(log))
        verdict_runs.append(v)
        if code and not v["failed"]:
            result["build_failed"] = True
            break
    if verdict_runs:
        result.update(settle(verdict_runs))
    result["series"]["package"] = faster(runs)
    result["phases"] = faster(phase_runs)
    result["missing"] = [n for n in expected if n not in result["series"]["package"]]
    result["incomplete"] = incomplete(result["series"]["package"], len(runs))
    if a.hosted_log:
        hosted, _, _ = parse(Path(a.hosted_log).read_text(errors="replace"))
        result["series"]["ipad-sim"] = faster([hosted])
    result.update(load_end=load_pair(), logs=logs)
    out.write_text(json.dumps(result, indent=1) + "\n")
    got = result["series"]["package"]
    print(f"perf run: {len(got)} scenarios, {len(result['phases'])} phases, failed {len(result['failed'])}, cancelled {len(result['cancelled'])}, "
          f"skipped {len(result['skipped'])}, missing {len(result['missing'])}, incomplete {len(result['incomplete'])}, load {result['load_start']}->{result['load_end']}")
    for k in ("failed", "cancelled", "skipped", "missing", "incomplete"):
        if result[k]:
            print(f"  {k}: {', '.join(result[k])}")
    if result["build_failed"]:
        print("  swift test exited non-zero without a failed test (build error?)")
    print(f"result: {out}  logs: {', '.join(logs)}")
    return 1 if result["failed"] or result["build_failed"] else 0


# ---- history

def history():
    return [json.loads(l) for l in HISTORY.read_text().splitlines() if l.strip()] if HISTORY.exists() else []


def newest_base(entries, branch, machine):
    """-> {(series, scenario): entry} of the newest commit recorded for the branch on this machine."""
    rows = [e for e in entries if e["branch"] == branch and e["machine"] == machine]
    if not rows:
        return {}
    commit = rows[-1]["commit"]
    return {(e["series"], e["scenario"]): e for e in rows if e["commit"] == commit}


def compare(a):
    r = json.loads(Path(a.src).read_text())
    base = newest_base(history(), a.base, r["machine"])
    table = [("series", "scenario", "class", a.base + " ms", "branch ms", "delta %", "flag")]
    if not base:
        print(f"no {a.base} entry for machine {r['machine']}: run alone")
    else:
        ref = next(iter(base.values()))["commit"]
        behind = subprocess.run(["git", "-C", str(ROOT), "rev-list", "--count", f"{ref}..{r['commit']}"], capture_output=True, text=True).stdout.strip() or "?"
        # A WARN against an old column can be work an owner decision added since (2026-11-22): rerun the scenario on the batch's base commit.
        print(f"reference: {a.base} {ref[:8]} ({behind} commits behind {r['commit'][:8]}); before calling a WARN a regression, run the scenario on the batch's base commit")
    for series, scenarios in r["series"].items():
        for name, v in sorted(scenarios.items()):
            b = base.get((series, name))
            flags = (["NOISY"] if noisy(v["runs"]) else []) + (["INCOMPLETE"] if name in r.get("incomplete", []) and series == "package" else [])
            if not base:
                table.append((series, name, v["class"], "-", f"{v['ms']:.1f}", "-", " ".join(flags)))
            elif not b:
                table.append((series, name, v["class"], "-", f"{v['ms']:.1f}", "-", " ".join(["NEW"] + flags)))
            else:
                f = flag(v["class"], b["ms"], v["ms"])
                pct = (v["ms"] - b["ms"]) / b["ms"] * 100 if b["ms"] else 0
                table.append((series, name, v["class"], f"{b['ms']:.1f}", f"{v['ms']:.1f}", f"{pct:+.0f}", " ".join(filter(None, [f] + flags))))
    ran = set(r["series"])
    for (series, name), b in sorted(base.items()):
        if series in ran and name not in r["series"][series]:
            table.append((series, name, b["class"], f"{b['ms']:.1f}", "-", "-", "MISSING"))
    for k in ("failed", "cancelled", "skipped"):
        if r[k]:
            print(f"{k.upper()} tests: {', '.join(r[k])}")
    widths = [max(len(row[i]) for row in table) for i in range(7)]
    for row in table:
        print("  ".join(c.ljust(w) for c, w in zip(row, widths)).rstrip())
    return 0


def record(a):
    r = json.loads(Path(a.src).read_text())
    timing = r.get("timing_failed", [])
    if [t for t in r.get("failed", []) if t not in timing] or r.get("build_failed"):
        print("record refused: the result has failed work-count tests or a failed build; fix and rerun", file=sys.stderr)
        return 1
    skip = set(r.get("incomplete", [])) | set(r.get("missing", []))
    if timing:  # scenarios whose baseline test missed its wall-time target are not recorded; the note names the tests
        names = {t.split("(")[0] for t in timing}
        tests = {n: s["test"].rsplit("/", 1)[-1] for n, s in json.loads(BASELINE.read_text())["scenarios"].items()}
        skip |= {n for n, t in tests.items() if t in names}
    note = f"timing target missed: {', '.join(timing)}" if timing else ""
    if skip:
        print(f"skipped (incomplete, missing or timing target missed; not recorded): {', '.join(sorted(skip))}")
    commit, branch = a.commit or git("rev-parse", "HEAD"), a.branch
    HISTORY.parent.mkdir(parents=True, exist_ok=True)
    with open(HISTORY, "a") as f:
        for series, scenarios in r["series"].items():
            for name, v in scenarios.items():
                if series == "package" and name in skip:
                    continue
                f.write(json.dumps({"date": r["date"], "commit": commit, "branch": branch, "machine": r["machine"], "config": r["config"],
                                    "series": series, "scenario": name, "class": v["class"], "ms": v["ms"], "runs": v["runs"],
                                    "load": [r["load_start"], r["load_end"]], **({"note": note} if note else {})}) + "\n")
    TABLE.write_text(render(history(), r["machine"]))
    print(f"recorded {sum(1 for sr, sc in r['series'].items() for n in sc if not (sr == 'package' and n in skip))} scenarios at {commit[:8]} ({branch}); {TABLE}")
    return 0


def render(entries, machine):
    """resources/bench/perf.md: entries of one machine only; one row per scenario, one column per recorded main commit (newest first, last 10), cells ms + WARN/BETTER vs the older column."""
    main = [e for e in entries if e["branch"] == "main" and e["machine"] == machine]
    commits = {}  # commit -> date, in recording order
    for e in main:
        commits[e["commit"]] = e["date"]
    cols = list(commits)[-10:][::-1]
    cell = {(e["commit"], e["series"], e["scenario"]): e for e in main}
    rows = sorted({(area(e["scenario"], e["series"]), e["scenario"], e["class"], e["series"]) for e in main})
    lines = [f"Perf check history (machine {machine}; other machines stay in perf-history.jsonl): Debug timings in ms (faster of two runs) of the fixed scenario set, one column per merged main commit, newest first.",
             "Only the merger writes this file (`tools/perf_check.py record`); WARN / BETTER compare a cell with the column to its right.", "",
             "| Area | Scenario | Class | " + " | ".join(f"{c[:8]} {commits[c][:10]}" for c in cols) + " |",
             "|---|---|---|" + "---|" * len(cols)]
    for ar, name, kind, series in rows:
        cells = []
        for i, c in enumerate(cols):
            e = cell.get((c, series, name))
            prev = next((cell[(p, series, name)] for p in cols[i + 1:] if (p, series, name) in cell), None)
            cells.append("-" if not e else f"{e['ms']:.1f}" + (f" {flag(kind, prev['ms'], e['ms'])}" if prev and flag(kind, prev["ms"], e["ms"]) else ""))
        lines.append(f"| {ar} | {name} | {kind} | " + " | ".join(cells) + " |")
    notes = {e["commit"]: e["note"] for e in main if e.get("note")}
    lines += [f"- {c[:8]}: {notes[c]} (those scenarios are not recorded in this column)" for c in cols if c in notes]
    return "\n".join(lines) + "\n"


def trend(a):
    machine = a.machine or platform.node()
    print(f"machine {machine}")
    main = [e for e in history() if e["branch"] == "main" and e["machine"] == machine and (not a.scenario or e["scenario"] == a.scenario)]
    by = {}
    for e in main:
        by.setdefault((e["series"], e["scenario"]), []).append(e)
    for (series, name), rows in sorted(by.items()):
        print(f"{name} [{series}, {rows[-1]['class']}]")
        for e in rows[-20:]:
            print(f"  {e['date'][:10]}  {e['commit'][:8]}  {e['ms']:.1f} ms")
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("run")
    s.add_argument("--out", required=True)
    s.add_argument("--only", nargs="+")
    s.add_argument("--hosted-log")
    s.set_defaults(fn=run)
    s = sub.add_parser("compare")
    s.add_argument("--base", default="main")
    s.add_argument("--from", dest="src", required=True)
    s.set_defaults(fn=compare)
    s = sub.add_parser("record")
    s.add_argument("--from", dest="src", required=True)
    s.add_argument("--commit")
    s.add_argument("--branch", default="main")
    s.set_defaults(fn=record)
    s = sub.add_parser("trend")
    s.add_argument("scenario", nargs="?")
    s.add_argument("--machine", help="default: this machine")
    s.set_defaults(fn=trend)
    a = p.parse_args()
    sys.exit(a.fn(a))


if __name__ == "__main__":
    main()
