#!/usr/bin/env python3
"""Swiftium's own doc checks, run by the kit's doc_lint.py (config `doc_lint.commands`).

  tools/doc_checks.py [--staged]

Findings (`path:line: problem`, exit 1):
- a test file (`*Tests.swift`) reads a DEBUG-only WorkCount/PerfBaseline member outside `#if DEBUG` (the Release test
  build fails); --staged: added lines of staged test files, else every line of every tracked test file;
- --staged: a row ID added to a staged `docs/` .md that already exists in the base branch's ledger or waiting-native file
  (the kit checks only the `tracking` files); an ID removed from one staged doc and added to another is a move.
Warnings (stderr, exit unchanged), --staged only: a new launch argument or accessibilityIdentifier in staged app or
package Swift that no staged features doc and no gui-handoff.md names.
"""
from collections import Counter
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
ID_FILES = ["docs/ai-reference/private/tracking/altium-validation-ledger.md", "docs/ai-reference/private/tracking/waiting-native.md"]
LAUNCH = re.compile(r'"(-[a-zA-Z][A-Za-z0-9]+)"')
IDENT = re.compile(r'accessibilityIdentifier\("([^"]+)"\)')
ROW_ID = re.compile(r'id="((?:b|df-|av-[a-z]+-)\d+)"|^\|\s*(B\d+|DF-\d+|AV-[A-Z]+-\d+)\s*\|', re.I)
# Members that exist only in DEBUG (WorkCount.swift, PerfBaseline.swift): `record`, `track(_:along:)`, `Kind`,
# `PerfBaseline.check/line/expectWithin/enforcesTimings` build in Release too.
DEBUG_READ = re.compile(r"WorkCount\.(\$?redirect|untrack|reset|counts?)\b|WorkCount\.track\((?![^)]*along:)|PerfBaseline\.work\(")


def git(*args):
    done = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True)
    return done.stdout if done.returncode == 0 else ""


def diff_lines(path, sign):
    return [l[1:] for l in git("diff", "--cached", "-U0", "--", path).splitlines() if l.startswith(sign) and not l.startswith(sign * 3)]


def added_numbers(path):
    """1-based line numbers of the staged file's added lines."""
    numbers, line = set(), 0
    for l in git("diff", "--cached", "-U0", "--", path).splitlines():
        if l.startswith("@@"):
            line = int(re.search(r"\+(\d+)", l).group(1))
        elif l.startswith("+") and not l.startswith("+++"):
            numbers.add(line)
            line += 1
    return numbers


def unguarded_debug_reads(text, numbers=None):
    """Line numbers (in `numbers`, all when None) that use a DEBUG-only member outside an `#if DEBUG`/`#elseif DEBUG` branch."""
    stack, out = [], []  # one flag per open #if: is the current branch DEBUG-only
    for n, line in enumerate(text.splitlines(), 1):
        d = re.match(r"\s*#(if|elseif|else|endif)\b(.*)", line)
        if d:
            kind, cond = d.groups()
            debug = bool(re.search(r"(?<!!)\bDEBUG\b", cond))
            if kind == "if":
                stack.append(debug)
            elif stack:
                if kind == "endif":
                    stack.pop()
                else:  # ponytail: #else is never DEBUG (an `#if !DEBUG ... #else` reads as unguarded); fine until tests use that shape
                    stack[-1] = debug
        elif (numbers is None or n in numbers) and not any(stack) and DEBUG_READ.search(line.split("//")[0]):
            out.append(n)
    return out


def base_branch():
    try:
        return (json.loads((ROOT / ".claude/paralax.json").read_text()).get("protected_branches") or ["main"])[0]
    except (OSError, ValueError):
        return "main"


def row_ids(lines):
    return [(m.group(1) or m.group(2)).upper() for l in lines for m in ROW_ID.finditer(l)]


def check(staged):
    fails, warns = [], []
    files = git("diff", "--cached", "--name-only", "--diff-filter=ACMR").splitlines() if staged else git("ls-files").splitlines()
    for p in files:
        if p.endswith("Tests.swift"):
            text = git("show", f":{p}") if staged else (ROOT / p).read_text(errors="replace") if (ROOT / p).exists() else ""
            fails += [f"{p}:{n}: DEBUG-only WorkCount/PerfBaseline read outside #if DEBUG (Release test build fails)"
                      for n in unguarded_debug_reads(text, added_numbers(p) if staged else None)]
    if not staged:
        return fails, warns
    docs = [p for p in files if p.startswith("docs/ai-reference/features/") and p.endswith(".md")]
    doc_text = "\n".join(git("show", f":{p}") for p in docs)
    handoff = ROOT / "docs/ai-reference/gui-handoff.md"
    doc_text += handoff.read_text(errors="replace") if handoff.exists() else ""
    for p in files:
        if p.endswith(".swift") and p.startswith(("Swiftium/", "SwiftiumKit/Sources/")) and "Tests/" not in p:
            for line in diff_lines(p, "+"):
                names = IDENT.findall(line) + (LAUNCH.findall(line) if re.search(r"arguments|CommandLine", line, re.I) else [])
                warns += [f"{p}: WARN {n} not found in features docs or gui-handoff.md" for n in names if n not in doc_text]
    md = [p for p in files if p.startswith("docs/") and p.endswith(".md")]
    gone = Counter(i for p in md for i in row_ids(diff_lines(p, "-")))
    base = base_branch()
    on_base = set(row_ids("\n".join(git("show", f"{base}:{p}") for p in ID_FILES).splitlines()))
    seen = set()
    for p in md:
        for row_id in row_ids(diff_lines(p, "+")):
            if gone[row_id]:
                gone[row_id] -= 1
            elif row_id in on_base and (row_id, p) not in seen:
                seen.add((row_id, p))
                fails.append(f"{p}:1: {row_id} already exists on {base}")
    return fails, warns


def main(argv):
    fails, warns = check("--staged" in argv)
    if warns:
        print("\n".join(warns), file=sys.stderr)
    if fails:
        print("\n".join(fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
