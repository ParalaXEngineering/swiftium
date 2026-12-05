#!/usr/bin/env python3
"""From-scratch Update PCB over the corpus: `swiftium eco-scratch --json` once per project, then the causes ranked.

  tools/eco_scratch.py --cli <swiftium binary> [--corpus DIR] [--work DIR] [--only NAME ...] [--timeout S]

Projects: every *.PrjPcb under the corpus ($SWIFTIUM_CORPUS) except private board folders
and template folders. One line per project (the CLI's text), then the ranking: refused line kinds with their message, missing
components, footprint, pad net and class differences, each with the number of projects and lines.
"""
import argparse
import json
import os
import re
from pathlib import Path
import subprocess
import sys

EXCLUDED = ("boards-private", "templates", "test_from_template")


def projects(corpus):
    found = [p for p in corpus.rglob("*") if p.suffix.lower() == ".prjpcb" and p.is_file()]
    return sorted(p for p in found if not any(part in EXCLUDED for part in p.relative_to(corpus).parts))


def rank(results):
    """Cause -> [projects, lines], most projects first."""
    causes = {}

    def add(cause, lines):
        entry = causes.setdefault(cause, [0, 0])
        entry[0] += 1
        entry[1] += lines

    for r in results:
        if r.get("skipped"):
            continue
        if r.get("error"):
            add("error: " + r["error"][:120], 1)
            continue
        if r.get("libraryFootprints") and r.get("notInLibraries"):
            add("placements whose footprint the shipped PcbLibs lack (placed from the board's own)", r["notInLibraries"])
        for f in r.get("refused", []):
            # One cause for every missing mechanical layer (the layer numbers stay in the project lines).
            add(f"refused {f['kind']}: " + re.sub(r"Mechanical \d+", "Mechanical <n>", f["reason"]), f["count"])
        if r.get("footprintsUncut"):
            add("footprints not cut from the board (no component of the name could be moved back)", len(r["footprintsUncut"]))
        for key, label in (("missingComponents", "missing components"), ("extraComponents", "extra components"),
                           ("footprintDifferences", "footprint differences")):
            if r.get(key):
                add(label, len(r[key]))
        classes = r.get("classDifferences", [])
        for label, items in (("built-in classes missing", [c for c in classes if c.endswith("(built-in)")]),
                             ("class differences", [c for c in classes if not c.endswith("(built-in)")])):
            if items:
                add(label, len(items))
        if r.get("netDifferences"):
            add("pad net differences", sum(m["pads"] for m in r["netDifferences"]))
    return sorted(causes.items(), key=lambda kv: (-kv[1][0], -kv[1][1], kv[0]))


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("--cli", required=True)
    a.add_argument("--corpus", default=os.environ.get("SWIFTIUM_CORPUS", ""))
    a.add_argument("--work", help="kept copies, one folder per project (default: temporary, removed)")
    a.add_argument("--only", nargs="*", default=[], help="project file names to run")
    a.add_argument("--timeout", type=int, default=900)
    args = a.parse_args()
    corpus = Path(args.corpus)
    if not corpus.is_dir():
        sys.exit("give --corpus or SWIFTIUM_CORPUS")
    results = []
    for i, prj in enumerate(projects(corpus)):
        if args.only and prj.name not in args.only and prj.stem not in args.only:
            continue
        command = [args.cli, "eco-scratch", str(prj), "--json"]
        if args.work:
            command += ["--work", str(Path(args.work) / f"{i:02d}-{prj.stem}")]
        try:
            run = subprocess.run(command, capture_output=True, text=True, timeout=args.timeout)
            r = json.loads(run.stdout.strip().splitlines()[-1]) if run.returncode == 0 and run.stdout.strip() else \
                {"project": prj.name, "error": f"exit {run.returncode}: {run.stderr.strip()[-300:]}"}
        except subprocess.TimeoutExpired:
            r = {"project": prj.name, "error": f"timeout after {args.timeout} s"}
        r["path"] = str(prj.relative_to(corpus))
        results.append(r)
        status = "ERROR" if r.get("error") else "SKIP" if r.get("skipped") else ("PASS" if is_pass(r) else "FAIL")
        print(f"{r['path']}: {status} ({r.get('totalMS', 0) / 1000:.1f} s)" + summary(r), flush=True)
    print("\nRanked causes (projects, lines):")
    for cause, (n, lines) in rank(results):
        print(f"  {n:2d} projects, {lines:5d} lines  {cause}")
    print(json.dumps(results), file=sys.stderr)


def is_pass(r):
    return not any(r.get(k) for k in ("error", "skipped", "refused", "missingComponents", "extraComponents", "footprintDifferences",
                                      "netDifferences", "classDifferences"))


def summary(r):
    if r.get("error") or r.get("skipped"):
        return " " + (r.get("error") or r["skipped"])
    if is_pass(r):
        return f" {r['componentsOriginal']} components, {r['padsCompared']} pads"
    parts = [f"original board {r['originalLines']} ECO lines", f"{r['componentsUpdated']}/{r['componentsOriginal']} components"]
    parts.append(f"{r.get('footprintsFromBoard', 0)} footprints cut from the board, {r.get('notInLibraries', 0)} placements not in "
                 + ("the shipped PcbLibs" if r.get("libraryFootprints") else "any PcbLib (none shipped)"))
    if r.get("librariesAdded"):
        parts.append(f"{len(r['librariesAdded'])} folder PcbLibs added")
    parts += [f"refused {f['count']} {f['kind']}: {f['reason']}" for f in r.get("refused", [])]
    if r.get("footprintDifferences"):
        parts.append(f"footprints {len(r['footprintDifferences'])}")
    if r.get("netDifferences"):
        parts.append(f"pad nets {sum(m['pads'] for m in r['netDifferences'])} of {r['padsCompared']}")
    if r.get("classDifferences"):
        parts.append(f"classes {len(r['classDifferences'])}")
    return " " + "; ".join(parts)


if __name__ == "__main__":
    main()
