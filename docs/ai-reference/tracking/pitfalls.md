# Contributor pitfalls

Scope: concrete traps met while changing Swiftium and the check that prevents each. Add a new trap under its area.
[AGENTS.md](../../../AGENTS.md) owns the rules; [features](../README.md#features) own behaviour. Corpus and format-byte traps stay in the private notes.

## Authority and preservation

- Carry version/incarnation/instance provenance through eviction/reopen and recheck after awaits: stale derivations look current.
- Reserve close, drain accepted queues and keep canonical authority through replace/rollback: actors reenter across `await`.
- Version drafts/callbacks with stable IDs/post-queue tokens and keep state on refusal (another window can reindex).
- Prepare parsing/scenes/glyphs/edits off-main and measure the first encode (deferred work can still freeze interaction).
- Lower shared fill/scene helpers; keep ProjectSession-dependent execution in Session, because folder-to-target splits create Scene-PCB/3D and Session-OutJob cycles.
- Hold the actual grant URLs/roles and dirty live grants; request folder authority explicitly (a picked file grants no siblings).
- Keep stage/verify/sync/backup/rollback/conflict guards and close-before-discard, because file-only saves/recovery have narrower durability. [I/O](../features/file-io-and-formats.md).
- Never retain raw credential text/hashes: use sanitized provenance, memory credentials and scoped explicit trust, because hashes are password oracles. No arbitrary SQL/UserWhere. [SQL](../references/sql-client.md).
- Serialize interleaving lease/reconcile work FIFO on the `@MainActor` model; per-await generation counters leave a new window each review round (`LibrarySettingsModel`).
- Compare board rows with `PcbDocument.samePrimitives` in a session's `sameEdits`; stream-only equality hides primitive edits (nothing publishes, the session never turns dirty).
- `PcbDocument.verifyPreservedStreams` also collects pads whose resolved stack differs from the opened one: a Rounded Rectangle shape/radius lives in `Board.padStacks` (sub-block 6) and leaves the Pad row unchanged.
- Compare a reopened saved board with `document.boardAsSaved()`, not `editor.board()`: a track removal renumbers Dimensions6 references in the file while the live board keeps the old ordinals.

## Test runs

- Keep Exact/Partial/Not checked and unknownCount/reasons distinct: unknown geometry/data is not zero/empty/pass.
- Read raw exits/completion/bundles, watchdog ownership and exact index scope; runner PASS markers are not evidence. Read `BUILD SUCCEEDED` and the test-run line in the raw log, not "no compile errors" from an `-only-testing` run.
- Make real edits in publication checks: identity transactions create no version, dirty state or undo. Two lanes green alone can fail stacked (shared versions, refusal flags, publish counters): a brief touching shared session state names the other lane's tests.
- Verify a fix on the reported symptom and platform, not a proxy. Perf gates also need the large board.
- A "pre-existing", "flake" or "load timeout" claim needs the race found first and the same run on main with the same command and env (`run_tests.py baseline`). A test failing alone but passing in full runs is a shared-load/ordering race until proven otherwise. A work count (scene slots, `release.scene`, view-body count) that differs under load is nondeterminism, a bug, never a flake: make it deterministic or measure after a settled state.
- Perf: a WARN is a regression only against the scenario run on the batch's base commit, not the history column. Measure or raise a baseline only on the rebased tip after every pending train touching those scenarios. `perf_check record` records under `--branch` (default `main`): pass it only for a non-main branch.
- `swiftium bench` defaults `--history` to `<resources>/bench/history.jsonl` (the parent of `SWIFTIUM_CORPUS` when it is named `boards`, else the relative `resources/bench`): pass `--history /private/tmp/<agent>/history.jsonl`.
- One hosted test per simulator (a reinstall kills another host). Hosted tests run on the iPad simulator only. While the owner works, no Mac app launch or UI automation.
- The runner never boots a simulator: the master boots an iPad first. After an Xcode update `simctl boot` can fail with exit 53: `killall com.apple.CoreSimulator.CoreSimulatorService`, then boot; a warm `--scratch-path` keeps the old SDK path (subprocess tests exit 72): use a fresh one.
- Run the iOS 27 scene-close test (`foregroundScenesCloseThroughShellContext`) alone with `SWIFTIUM_SCENE_TESTS=1`; uninstall first (**deletes simulator data**): restored prominent scenes can abort backboardd (accepted). The full run skips it there.
- Never block a cooperative thread on work queued to `DispatchQueue.global` (`DispatchGroup.wait` after `async`): under full-suite load every worker blocks and the queued work starves. Use `DispatchQueue.concurrentPerform` (or `ClaimedJobs`); `sample <pid>` finds it. Run full suites at default parallelism before READY.
- Timing: a Swift Testing `.timeLimit` starts before the `.blocksAThread` slot wait, so under load a test fails at exactly its limit and passes alone. Waits are hang guards (60-120 s, minutes for `.blocksAThread` suites), never speed bounds; fix a flake with a settle/wait, never a raised limit. Pin and move the project clock in tests that cross a minute key. A work-count phase ending at `waitUntilLoaded`/commit does not wait for queries its publish starts (repour badges, live check): derive them between phases or turn them off. A work-count phase also waits for the constraints model's open-time pour warm-up (`pourEngineWarmed()`). Load-flaky tests (rerun alone): list in the private doc.
- A hung swift test looks RUNNING to `run_tests.py wait` (log frozen, 0 % CPU); `run_tests.py stop` leaves `swiftpm-testing-helper` holding the build slot (agents cannot kill an orphan: ask the owner via the master). Check the log mtime; read `<log>.exit` before calling a hosted run dead. Never stop a run queued behind another agent's run in the same scratch path (it reaps that agent's helper).
- Swift Testing: read `Test run with N tests in M suites passed`, not `Executed 0 tests` (XCTest only). Filter as `-only-testing:SwiftiumAppTests/<Suite>`, `<func>()` for free `@Test` functions (no `()` if parameterized); a file name or wrong form silently runs nothing (the runner prints `NO TESTS MATCHED`).
- Build error `recursive expansion of macro 'require'/'expect'`: the expression inside fails to type-check; split it into local `let`s.
- Run `swift test`/`run_tests.py` with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (Command Line Tools lack the Swift Testing macro plugin: `TestingMacros` not found).
- Without xcodebuild, typecheck `Swiftium/` with `swiftc -typecheck` against the SwiftPM scratch modules plus `-Xcc -fmodule-map-file=` for SQLite/Zlib/Earcut/Clipper/OCCT; test files also need `-F <Xcode>/Platforms/MacOSX.platform/Developer/Library/Frameworks -plugin-path <toolchain>/usr/lib/swift/host/plugins/testing -enable-testing`.
- Reuse bounded Dispatch peers/concurrent `TestProcess` capture and release gates on cancellation/exit, because cooperative waits and pipe drains deadlock.
- Run test discovery before adding nested `AGENTS.md`/`Package.swift`, because `Corpus.repo`/`package` stop at the first matching ancestor.
- `swift test` fails CodeSign `.xctest` "invalid or unsupported format for signature" in `.cstemp`: delete `<bundle>.xctest/Contents/MacOS/*.cstemp` under the scratch `out/Products/Debug` and rerun.
- macOS `grep -E '.{0,600}'` fails (maximum repetition exceeds 255): use `grep -o` with `.{0,200}` or `rg`.
- Tag blocking hooks `.blocksAThread`: at most `max(1, cores / 4)` cases, one parked thread per case, GCD pause waits, because semaphores exhaust cooperative workers.
- `agent_lock.py sim all -- ...` takes the sim lock first, then waits for all build slots: kill a stale queued one before iPad runs. A copied release `swiftium` CLI needs `<scratch>/release/SwiftiumKit_SwiftiumDerived.bundle` beside it.
- Single-quote container-relative simctl launch paths (`-openTemplate '~/Documents/X.PrjTpl'`, `-openProject`, `-openCatalog`): an unquoted `~` is the host home. macOS has no `timeout` (use `perl -e 'alarm N; exec @ARGV' cmd`); its `sed -i` needs a backup suffix.
- While a merger tip run is going, lanes run focused filters only: merger plus two lane suites overload the machine and cut the merger run at its time limits (rerun failures alone).
- Disk: stale `/private/tmp/swiftium-scratch` and `swiftium-dd` lane folders fill the volume (ld errno 28). Each lane lists its folders at its end for the owner. Trial runs: `--out /tmp/...`, not `/private/tmp/...` (`ViaTemplates.contained` refuses a missing file under the /private form).

## Tests and build

- Test fixtures: never return a value and its mutation in one tuple (`(board, board.nets.append(a))` copies `board` first).
- PCB edit tests on `PcbPrimitiveFixture.board` refuse with `unsupported(record edit on Tracks6/Data)` unless built with `headers: true` (structural splices need the `X6/Header` record-count streams). V7 run layers are `0x0100_0000 + byte`: byte 32 is `0x0100_0020`, not Via Bottom `0x0100FFFF`.
- Test paths: macOS temp dirs are `/var/folders` symlinks to `/private/var`; `openDocument` and folder listings compare realpath forms: use a symlink-free folder (cachesDirectory), never rebuild children from the caller URL.
- End every test `UserDefaults(suiteName:)` suite with `UserDefaults.removeSuite(_:)` (or use `TestSettings`); `run_tests.py` prints PREFS LEAK otherwise.
- Generated SQLite fixtures use STRICT tables (untyped columns accept values the reader must refuse).
- Fake TDS servers must send what a real SQL Server sends (ENVCHANGE 8/9/10/17 for BEGIN/COMMIT/ROLLBACK inside a batch); green fake-server tests can miss a decode failure.
- Keychain on macOS: `kSecUseDataProtectionKeychain` needs an entitlement the unsigned app lacks (-34018): use the login keychain.
- A `@TaskLocal` set with `withValue` in a test is false inside `Task.detached` (`ProjectSession.open`, pcbEditor load, `EditingSession` verify): capture the gate per opened document (`PcbDocument.savesPolygonEditsAtOpen`) and test through the archive.
- SwiftPM tests run in the machine locale (fr_BE: `0,15`), hosted tests pin en_US: keep en_US-text tests hosted or pass an explicit locale; move only locale-free tests to package targets.
- Move a hosted test to a package target only if it uses no app type (`BoardCanvasView`, `PcbDocument` via app helpers, hosted-window traits): grep first.
- Put module imports outside `#if os(macOS)` blocks; after moving a type, grep files that only infer it (`MemberImportVisibility` needs the import there too) and run a macOS build-for-testing once per move phase.
- The hosted iPad build can fail where the Mac build passed (`.buttonStyle(.link)` is macOS-only: use `.borderless`); grep the app diff for macOS-only API.
- Hosted iPad tests cannot find an identifier inside a SwiftUI ScrollView (one leaf, no accessibility children; List rows and non-scroll content work): press through ScrollView content in a `SwiftiumUITests` scenario and dump the tree on timeout. Build `UIWindow(windowScene:)` from the foreground scene and `layoutIfNeeded` in the wait; `UIWindow(frame:)` has no scene and later rootView updates never reach the representable.
- Debug (-Onone, non-WMO) runs generic `Column` subscripts/`store`, `for i in buffer.indices`/zip/closures unspecialized per element; `@inline(always)` helps only within the file. Hot loops over big arrays: `withUnsafeBufferPointer` plus `while i < n`; concrete constrained overloads per element type (`Table.swift`). A `subscript` getter returning a large struct (`PcbCopper.Land`) copies it per access: use a `_read` borrow and pass big values as parameters.
- Debug stack overflow: `swiftpm-testing-helper` dies with signal 10 (no failure line) when code recurses per link over a long And/Or chain (Debug frames about 10 KB, test stack 512 KB). Walk the chain in a loop (`Compiler.chain`); check `~/Library/Logs/DiagnosticReports/swiftpm-testing-helper-*.ips`.
- Long geometry searches over big polygons (pour max-deviation, 100k vertices): offset the previous survivor by the step, never the full trial distance; set a tolerance and a cap.
- Two coders building in one worktree need separate `--scratch-path`s (one shared path blocks both). A Release test build (`swift build --build-tests -c release`) is a coder check when a test reads `WorkCount`/`PerfBaseline`: they are `#if DEBUG` only.
- Debug `swift test` SIGBUS "Thread stack size exceeded" with shallow depth: a value type grew inline (Debug keeps a slot per copy; Swift Testing task stack 512 KB). Box state copy-on-write; `PcbDrcTests.stateStaysAFewWords` bounds it. `CutStream.bytes` is a slice: `subdata(in: 0..<n)` traps, use `Data(stream.bytes)` first.
- Any rename or signature change of a public API needs the Mac app build in the coder round ("no app file changed" is an assumption).

## Git and worktrees

- A shell variable in `git -C $VAR` resolves against the main checkout and commit_check refuses it as "on main": use the literal path, stage and commit in separate calls; `git commit -F $VAR` is refused the same way (literal path to the message file).
- A background session pins to the first worktree it enters, even via read-only `cd`: `git -C`, absolute paths, never `cd`. `isolation: "worktree"` worktrees can start on a stale commit: check `git -C <wt> log -1` before the brief.
- `git apply --unidiff-zero` (-U0) lands a hunk by line number and can fall inside the other side's function: read each applied hunk with `git diff -U3`.
- A worktree-isolated agent's Bash is refused when the harness cannot prove the command stays in the worktree (heredocs, text naming git or the incident-log path in a compound command, `git -C <main checkout>`, `eval`, a variable or `$(...)` as operand of `python3`/`sed`/`find`/`awk`/`swiftium`): one plain command per call, literal absolute paths, Write/Edit for file content and scripts.
- `<kit>/tools/doc_lint.py` reads any table line whose first cell is a `B<n>`/`DF-<n>`/`AV-X-<n>` ID as a new tracking row ("outside the assigned ranges"): in feature docs put a non-ID column first.
- A pending entry names an existing target section and the target's column count: copy the header row of the target table.
- A coder never runs `git commit`; a runner's command is `cd <worktree> && python3 "<kit>/tools/run_tests.py" ...` (subagent cwd resets to the main checkout, so STATE shows main's head).

## Agents and briefs

- One coordinator per worktree, one named owner per branch: never message an agent you are replacing except "retired, end your turn" (a stopped agent wakes on a message). No new tool calls over one heartbeat counts as stopped; give each generation its own report directory; check `git log` before committing in a restarted worktree. `TaskStop` on a coordinator teammate may not stop it.
- Notifications are unreliable (notices lag; a master compaction ends SubagentHandback; a coordinator teammate's sub-agents lose their parent link): never wait on one (an agent that ends its turn "waiting for a background notification" idles for hours: run builds and tests in the foreground); write the report before optional work and append after each result; a lost verdict is in `~/.claude/projects/<proj>/<session>/subagents/agent-*.jsonl`. A coordinator blocked on a foreground sub-agent reads no messages (STOP/SOFT/HOLD included): bound sub-agent scopes and run `"<kit>/tools/usage.sh"` before every Agent call. A master HOLD names the unit and phase: check `git log` and the report path.
- Usage `resets_at` can pass while utilization keeps rising: act on utilization; after SOFT a required pre-merge verifier still runs. When `agent_guard` blocks a coordinator command (`git rebase`) ask the master, never route around it via another role.
- `<kit>/tools/run_tests.py` logs to the job folder (`python3 "<kit>/tools/paralax_config.py" --job-dir`): a run started under another `CLAUDE_JOB_DIR` is not seen by `last-pass`; set it the same in every shell or leave it unset everywhere.
- A `swift test` without `SWIFTIUM_CORPUS` cancels the corpus-gated tests and never counts for `last-pass`: set it on every lane run that should count.
- `resources/bench/perf.md` columns come from each lane's branch before rebase (compare `git merge-base`). No Release Mac app build or share copy at batch end. Python tooling uses tools/.venv only.
- Batch state and reports live in the job folder (`<job>/<agent>/report.md`), never only in `/private/tmp` (wiped at boot). Sub-agent names carry a lane-unique prefix (report folders are keyed by name).
- A SendMessage to an agent blocked in a long foreground call (merger test run) is not delivered: also write every instruction to `<job>/<agent>/answers.md` and put "re-read answers.md after each long run" in the brief.
- A late master instruction to a running verifier is not applied: late checks go to a new verifier or a fix round.
- A fix the master or a verifier asked for is never listed as a Low: do it or report it as blocked.
- Coders cannot run iOS builds or simulator tests (`agent_guard`): a `runner` does, for before/after counts on a detached snapshot worktree of main plus the diff (`.claude/worktrees/<lane>-before`).
- A coordinator stays active while its own coder/verifier agents run: ending the turn makes verifier handbacks fail ("spawning agent no longer running") and the lane stalls until the master relays.

## Writers and formats

- Preserve ASCII PCB `startsRecord` boundaries (break + `|RECORD=`/`RECORD=`); no heuristics, because multiline TEXT can contain bars.
- Add every new decoded record field to its preserving writer (or normalize it on edit): post-save verification compares whole rows and refuses fields the writer drops.
- A structural save that resizes a record in place must not also `replaceSubrange` the same stream first (`CutStream.editingRecords` then copies kept records over shifted bytes); pass the edits as `replacing: [ordinal: Data]`.
- No per-entry linear lookups over container streams/storages (`CompoundFile.stream`, SchLib/PcbLib header-to-storage match at 2000 items): build a dictionary index at init.
- `URL.resourceValues` caches size/modification date in the URL instance: after rewriting a file read identity with `FileManager.attributesOfItem` or `removeAllCachedResourceValues`.
- Deleting a PCB scene issue can change DRC status (`PcbRuleCheck` marks copper approximate from any scene issue on the object): grep `PcbRuleCheck`/`PCBFabrication` consumers and tests first.
- Parenthesize a comparison joined after a badged And/Or when a term ends: Pascal precedence reads `IsVia and Width = 1` as `(IsVia and Width) = 1`. Or-chain non-variadic OnLayer and refuse apostrophe names.
- Rewrite length suffixes only in the draft as its term ends, never loaded or badged text, so unedited saved queries stay byte-exact.
- SQL: a "show only if not validated" guard must be `validated.map { !$0.contains(col) } ?? false`; `validated?.contains(col) ?? true` is inverted.
- A model's `liveCheck`/`repourPours`/`ruleOracle` must await the open task of `start()` (answering nil during open leaves the PCB status at "Checking rules...").
- Supplier "Unknown" lifecycle never overwrites a known value; written only when Lifecycle is empty. Leading-dot parameter values (`.1uF`) display literally. Typing in a mixed field then deleting back to empty and Done must not delete values.

## PCB geometry and scenes

- Apply via removal maps once in `PCBSceneBuilder`; Top/Bottom removal stays a scene issue/DRC partial, but export follows the viewer and never refuses on it.
- Join PCB routes at free ends, not by contact: tracks meeting in one pad touch each other.
- A scene/`SpatialIndex` patch must not require `old.padStacks == board.padStacks` (use `Board.samePadStacks(as:apartFrom:)`). A patch that refuses a row class (Texts) falls back to a 10-45 s full rebuild on a large board: patch by per-(identity, layer) runs and reuse renderer groups by content.
- Keep embedded font bytes/style document-local in `SceneText`/cache/CTFont atlas keys; never register globally or fall back after a corrupt decode.

## UI, queries and identities

- **No live updates inside an `NSMenu.popUp`.** Its tracking loop stalls main-actor Tasks, thumbnails and Metal frames. Use an `NSPopover` hosting SwiftUI when rows need async content or the canvas must redraw meanwhile.
- A SwiftUI sheet keeps rendering during its dismiss animation: never read live viewer state (`controls.editOverlay`) in sheet content; snapshot by draft id (`draftPreview(for:)`).
- Join qualified IDs/NULL/empty/literal NULL with sorted pages and effective snapshot values; display names/net stems can alias parts.
- Check compile refusal/path/document/variant before navigation; clear joins on close/reload; session-local editsPending (version tokens restart at 1). Sibling grid lists need distinct row IDs; filter common summary parameters explicitly. Cache parse/completion per text version (catalogue `.evaluable` is not runtime support; trust result partiality); filter off-main keyed by text/caret.
- Apply text, then focus, then a text-keyed deferred/retried caret; drop retries on user selection, use pre-edit ranges, badge only to the insertion caret. Return means empty selection plus one newline.
- Dropdowns: give content room/popovers and container accessibility `.contain` (offset overlays miss taps; container IDs hide child IDs). Custom cells set foregroundStyle and keep unedited exact grid values. Read task-local capture settings in view initialization; constrain detail HStacks vertically. Reveal variants once after layout; launch via stable Documents paths.
- Order commands sharing a canvas `sequence` (PCB copper Tab before Properties) and gate the earlier one by `isAvailable`: `LetterSequence` runs the first available match. The Mac sends Shift-Tab as back-tab `\u{19}`.
- Never scan the whole board inside a per-object fact (`ObjectInfo.pcb`) or a command `isAvailable`/`isEnabled`: both run per selected object, many times per render. Compute board-wide facts once per version (`PCBPicker.layerChoices`/`polygonPieces`) and memoise per version and selection (`PcbViewer.selectionInfo`).
- Setting `selectionKey`/`editRevision` after a call that reaches `requestFrame` double-counts (the simulator fallback draws inline): reset state keys before `rebuildNetOverlay`; menu views read the uncounted `EditorCommand.commands(in:)`.

## Owner preferences

- GPU: used where it gains; pours stay on the CPU; chosen in Settings ([pcb-drc](../features/pcb-drc.md)).
- Measure performance on the owner's real board sizes (schematic drag under 100 ms, not hard; loading may spin). Fix the code, never raise a work-count limit (an incremental patch replacing a full rebuild may raise a count, e.g. scenePatch 0 to 1). Large-board open: real speedups first; lazy loading behind a spinner only per slice, last resort, with a reason.
- Viewer and outputs agree; an export that differs from the viewer is fixed. A gap that changes results (DRC, ERC, outputs) is a bug, never a limitation.
- No compatibility work for old formats (CFB v4, cp1252 literals) or untested Windows name ordering. Multi-channel naming is a future feature, not a limitation. New ERC checks default to Warning; an absent Type59 (Nets with only one pin) is Warning; a single-pin net named by a label or port is created and kept on the PCB by ECO.
- Wrap-up mode: running lanes finish their step, commit tested work and merge; no new lanes or scope. A lane commits nothing after READY or once the merger starts.
- Every fact moved down into a package module gets a CLI command. Mockups are examples only: adapt to existing contracts (`ModalShell`, commit model; information elements stay, kit workflow rule 5). "Add to the plan, don't code" means edit the plan only; "mark as a feature" means record as planned, not build: ask when unsure.
- Wire joints have no tolerance (snap/magnetic grid). Installed libraries are the primary source for footprint-name checks. The schematic/library object chooser reuses the PCB chooser GUI as is. Private vendor APIs (JLCPCB parts data): never fetch; ask the owner for a browser HAR export. Do not store template provenance in created projects.
- Retest only what a change can break (no perf check without perf-scenario code; no full hosted suite at merge without code conflicts or shared-infrastructure changes).
