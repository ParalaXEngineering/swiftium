# How we work: Swiftium additions to the kit workflow

Scope: what Swiftium adds to the kit's `<kit>/docs/workflow.md` (rules, team, lanes, runs, merge flow, usage limits,
learning loop, batch end). [AGENTS.md](../../AGENTS.md) holds the rules every change follows; explicit session
instructions override both.

## Where the setup lives

| What | Where |
|---|---|
| Rules, memory | [AGENTS.md](../../AGENTS.md), `~/.claude/CLAUDE.md`, project memory |
| Kit config | `.claude/paralax.json` (`"kit": 2`; keys in `<kit>/docs/paralax-json.md`); the plugin `paralax@paralax-kit` registers every hook, `.claude/settings.json` only registers the marketplace and enables `paralax@paralax-kit` and `ponytail@ponytail` |
| Repo tools the kit calls | `tools/test_map.py` (`test_map.command`), `tools/doc_checks.py` (`doc_lint.commands`; its test `tools/test_doc_checks.py`) |
| Other repo tools | `tools/perf_check.py run\|compare\|record\|trend` |
| Kit tools from repo scripts | `$PARALAX_KIT/tools/<tool>` (`run_tests.py` exports it; `tools/perf_check.py` takes its locks that way) |
| Job folder `<job>` | `python3 "<kit>/tools/paralax_config.py" --job-dir` (`$CLAUDE_JOB_DIR`, else `<git common dir>/paralax-job`); reports `<job>/<agent>/report.md` |
| Worktrees | `.claude/worktrees/<feature>` |
| Human docs | docs/dev/ (dev manual), docs/user/ (user help) |
| Owner queue | [tracking/owner-queue.md](tracking/owner-queue.md) |

## Rules

Numbered as the Swiftium rules other docs cite; the kit's rules cover the numbers not listed.

4. **Commits.** Plans (`docs/ai-reference/plans/`) are committed directly on the main branch in the main checkout; the
   commit check allows a protected-branch commit only when every staged path is under that folder (config
   `protected_allowed_paths`).
5. **Visual and device checks.** Agents run every iPad/simulator check; owner checks are Mac or Altium only; an
   iPad-only bug is acceptable. Small UI fixes: fix the code, skip long tests; the owner tests.
6. **Tests.** A lane is ready to merge when every unit is committed with its quick-tier set and verifier PASS, the Mac
   app builds and `python3 "<kit>/tools/doc_lint.py" --staged` passes. The merge-tip run, by the merger: the heavy tier
   (each line of `python3 "<kit>/tools/test_map.py" --changed --full` through `run_tests.py start`), full SwiftPM with the
   corpus, `perf_check`, the Release test build, Mac and iOS builds, and hosted iPad `SwiftiumAppTests` only when the
   train touches app or UI code (`Swiftium/`, `SwiftiumEditor*`, SwiftUI views). Work counts are hard gates; a failure
   goes back to the lane. `test_map.py` also prints the Release test build for a change touching `WorkCount`,
   `PerfBaseline` or `#if DEBUG` files; `tools/doc_checks.py` refuses tests reading DEBUG-only counters outside
   `#if DEBUG`. Coders compile their own work (SwiftPM through `run_tests.py`; Mac app `xcodebuild ... build`, no tests,
   no iOS destination; config `role_limits` enforces it). Hosted tests and the simulator are the runner's,
   `platform=iOS Simulator,id=<iPad-UUID>` only (`run_tests.py` refuses `test` on macOS). Worktrees run focused tests (no
   corpus copy).
7. Every functionality updates its `features/<feature>.md` and, through its pending file, ledger rows for anything not
   confirmed in native Altium, known bugs and deferrals.
8. **Tracking IDs.** "Next free ID" in `tracking/known-bugs.md` and `tracking/deferred.md`. Out-of-scope (owner won't-do)
   items live only in [limitations](tracking/limitations.md#out-of-scope-owner-decisions).
9. **Comparison with Altium output** is prepared and read by the owner; its files stay outside the tracked tree.
11. **What agents read:** the UI guide is [editor-ux.md](editor-ux.md).

## Team and lanes

- At most four lanes at once. A lane that needs another lane's code waits for that merge or holds both units (no
  stacked branches).
- Doc-only or test-infrastructure lanes may have a Sonnet coordinator. Perf fixes get at most 2 passes per item.
- Each coder building in a shared worktree gets its own `--scratch-path`.
- Report files: append through Bash one line per call (`printf '%s\n' '<line>' >> <path>`). The master writes each
  decision into the brief file too, and checks `report.md` exists after an agent returns (else takes the returned text).
- Brief templates name the report as `<job>/<agent>/report.md` and the answers as `<job>/<agent>/answers.md`, with the
  literal absolute job path.

**Worktree setup (master)**, from the main checkout on the main branch (the first `protected_branches` entry):

```sh
git worktree add .claude/worktrees/<feature> -b feat/<feature> <main branch>
mkdir -p .claude/worktrees/<feature>/SwiftiumKit/Vendor
ln -sfn "$PWD/SwiftiumKit/Vendor/SwiftiumOCCT.xcframework" .claude/worktrees/<feature>/SwiftiumKit/Vendor/SwiftiumOCCT.xcframework
```

## Runs and build folders

- Absolute worktree paths for `xcodebuild -project` and `swift --package-path`. Move phases also run one macOS
  `build-for-testing`.
- One booted iPad simulator (lock slot `sim`) and two build slots (config `lock_slots`). One warm cache per worktree:
  SwiftPM `--scratch-path /private/tmp/swiftium-scratch/<feature>`, runner `/private/tmp/swiftium-dd/<feature>-test|capture`;
  a changed test selection reruns with `test-without-building`. The runner never uninstalls the app
  ([gui-handoff](gui-handoff.md#close-access-and-recovery)).
- Restricted SwiftPM (no sandbox access to the module cache): `CLANG_MODULE_CACHE_PATH=$PWD/.build/module-cache`, build
  with `--disable-sandbox --build-tests`, test with `--disable-sandbox --skip-build --filter <suite>`; the app sandbox is
  unchanged.
- `df -h /private/tmp` at each heartbeat; warn the owner below 100 GB free. Only the owner deletes build folders or runs
  `lane_clean.py` (not even `--dry-run`); at batch end list the removable folders for the owner.

## Merge flow additions

- Ready lanes of a batch merge together on `batch/<date>`.
- The merger's Release test build, through `run_tests.py start`:
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --build-tests -c release -Xswiftc -enable-testing --package-path <abs worktree>/SwiftiumKit --scratch-path /private/tmp/swiftium-scratch/<feature>-release`;
  then the perf column in `resources/bench/` (untracked data, no commit) before `merge --ff-only`.

## Performance

Measured in **Debug**, never in the Release bench target. 
- **Work counts** (hard gate): DEBUG-only counters in the lowest module doing the work, checked through
  `PerfBaseline.check` against `tools/perf-baseline.json`; a perf test that only prints counts is a gate gap. A
  timing-dependent gate gets a deterministic setup; the runner reruns a failed perf test alone once and reports the
  failure rate.
- **Time** (advisory): `PERF <scenario> class=<interactive|loading|background> ms=<value>`. Interactive actions (edit,
  click, selection, key, tab switch) aim at **200 ms or less**; loading shows a spinner; background work after an edit
  uses the loading thresholds.
- **When perf runs:** only when the branch changes code on a perf scenario's path (`test_map.py --perf-needed`, or
  Formats, Derived, Render, Session edit/scene code, the canvases); the master says why in one line. On the path but
  unable to run: merge only on the owner's word (night: recorded default); note `perf column missing: <reason>`.
- **Perf check:** `tools/perf_check.py run --out <file> [--hosted-log <iPad log>]` through
  `python3 "<kit>/tools/run_tests.py" start --no-lock` (it takes its own locks through `$PARALAX_KIT`). Flags (to the
  owner, never blocking): failed or cancelled perf tests, `WARN` rows (interactive +25 % and +30 ms, loading +25 % and
  +250 ms against the main branch), interactive actions over 200 ms, noisy runs, missing scenarios. The merger records
  the result after the rebase (`perf_check.py record --branch main`: `resources/bench/perf.md`, `resources/bench/perf-history.jsonl`;
  `perf_check.py trend`); a failed work count or build refuses the record. A number measured under load is not a
  verdict: rerun on a quiet machine.
- **Baseline:** lowering a value is recorded at merge; raising one needs the owner's OK.

## Learning loop additions

- Curation promotes owner UI rules into the [editor contract](editor-ux.md) and other preferences into
  [pitfalls](tracking/pitfalls.md#owner-preferences).
- **Doc size:** each curate run the doctor measures the base reading list (`AGENTS.md`, this file, `tracking/pitfalls.md`,
  `editor-ux.md`, `architecture.md`) and the feature docs (`git ls-files docs/ai-reference/features | xargs wc -w`) and
  proposes a compaction when the base list passes 15000 words, or a feature doc passes 15000 words or grows 30 %. A compaction is a `coder-opus` whole-file read before
  cutting, in plain English; dense contract docs shrink only by moving content (owner call).

## Batch end additions

- Step 2 also updates the private validation notes.
- Step 3: the dev manual (docs/dev/) and user help (docs/user/) on behaviour change.
- Step 4, the batch report: counts from the triage tool (`--from <sha> --to <sha> [--tokens <dir> --since <time>]`)
  (the kit's `batch_report.py` table plus "Limitations (rows added)"), per triage category (Bugs, Technical debt,
  Reference runs, Owner checks); every owner check; the triage workbook through
  the workbook tool (sheets Bugs and Owner checks by the tool, Next batch by hand; done rows removed, new rows
  marked; an Owner checks row is one localized check with where to click, what to see, effort and a proposal; technical
  debt and reference runs stay in the tracking files); the doctor's token findings. A deferred item the owner should
  schedule goes on the Next batch sheet as one plain line saying where it is planned.
