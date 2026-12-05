<!-- paralax:shared:start -->
## ParalaX shared rules

- **Owner's global rules** (`~/.claude/CLAUDE.md`): never install anything system-wide without explicit
  consent; no new dependency without the owner.
- **Branches and commits:** work on the branch the repo's own part names (a feature branch by default), never
  commit on a protected branch. One commit per unit of work, its docs in the same commit, with the trailers
  the repo requires. Never push a protected branch, never force-push, never merge: the merger or the owner
  merges.
- **Visual checks are the owner's:** never launch the app, take screenshots or drive its UI, unless the
  repo's own part says otherwise.
- **Ponytail mode:** shortest correct diff; a `ponytail:` comment on every deliberate shortcut with a known
  ceiling. No emoji in code. Code, docs and commits in English (the product's UI language is per repo).
- **Kit tools:** `<kit>/tools/...` paths in this repo's docs: `<kit>` is the `paralax kit root:` line of the
  session context.
- **Prerequisites:** ponytail, caveman (local mode only) and graphify are set up. Ask
  `graphify query "<question>"` before grepping; run `graphify update .` after code changes.
- **Files hold current state; git holds history:** no dates, incident stories or "was / used to / since"
  wording in docs, agent files, skills, tracking files or code comments. A rule's reason is one timeless line.
- **Docs:** `AGENTS.md` is the index; one reference file per area, under 500 lines, facts not narrative,
  exact identifiers, each fact stated once at the level that owns it. The dev manual holds only facts the AI
  doc also holds. Tracking files list open items only; a closed item is deleted and its ID never reused.
  Every change updates its doc in the same commit.
- **Bug protocol:** reproduce or locate the root cause first, grep every caller of the code you change, fix
  it once where all callers route through, add the smallest test that fails without the fix, then update the
  docs.
- **Done checklist:** builds for every platform the product ships; the focused tests pass (quote the result
  line, never paraphrase a pass); docs updated; no stray files or debug output; `git status` shows only the
  intended paths.
<!-- paralax:shared:end -->

# Swiftium

Native Swift electronics design app that reads and writes Altium Designer files: macOS 15, iPadOS/iOS 18, Apple
silicon; no Windows/Linux port claim. The repo owns the app (`Swiftium/`), the package `SwiftiumKit/` (core targets,
Editor targets, the `swiftium` CLI) and the repo tools (`tools/`). Licence MPL-2.0 with a DCO (`LICENSE`,
`CONTRIBUTING.md`). Open work: [plans](docs/ai-reference/plans/README.md).

## Rules every change follows

Procedure: the kit's `<kit>/docs/workflow.md` plus Swiftium's additions in
[workflow.md](docs/ai-reference/workflow.md); explicit session instructions override both.

- **Docs.** The AI doc is this file and `docs/ai-reference/`. The human docs live in the repo: the dev manual in
  docs/dev/ and the user help in docs/user/, both derived from the AI doc. The owner's private notes (tests and corpus,
  comparisons with Altium, byte-level format facts) live in `docs/ai-reference/private/`, which the public repo
  leaves out: a public file never links into it and may name such a file in plain text with "(private doc)".
- **Branches.** Protected branches `0.1.X`, `0.2.X`, `main` (config `protected_branches`). `0.1.X` is the main branch
  lanes start from and merge into; a `0.2.X` (layouter) batch passes `--base 0.2.X` and runs from a checkout on `0.2.X`.
  Work on `feat/<feature>`. Never push: the owner pushes. The master's merger fast-forwards the main branch after the
  merge-tip checks; the owner merges everything else.
- **Commits.** Each carries the session's `Co-Authored-By` line and a DCO sign-off (`git commit -s`, the owner's git
  identity; config `require_trailers`). A Swift change carries its `docs/ai-reference/` change (config `companions`).
- **Device checks.** Agents run every iPad/simulator check (the owner has no iPad); owner checks are Mac or Altium only.
- **Mac screenshots.** Agents may launch and drive the Mac app only through tools/capture-mac.sh (website and help
  captures), and only when the owner is away or gives a go: it moves the real cursor.
- **Shared UI** (sheets, modals, tokens, command clusters) comes from the `paralax-swift-ui` package (module
  `ParalaXSwiftUI`); never copy it into the app.
- **Owner-only work** goes to [owner-queue](docs/ai-reference/tracking/owner-queue.md).
- **Debugging.** Grep [pitfalls](docs/ai-reference/tracking/pitfalls.md) and the incident log
  (`python3 "<kit>/tools/incident.py" path`) first; log solved non-obvious problems (`incident.py incident`) and owner
  corrections (`incident.py correction`) at once.
- **Clean room.** Never read `.refs/` or copyleft implementation code (approved OCCT included): use Swiftium's specs,
  public API contracts and independently observed files and exports. Keep licence notices and relink materials.
- **Private data.** Never commit anything under `resources/`, the device corpus, private design
  pixels, credentials, database dumps or access bookmarks (config `forbidden_paths`). Preserve unrelated owner
  changes. No sudo.
- **Swift.** Swift 6 strict concurrency and `MemberImportVisibility`. Heavy parsing, scene building and edit
  preparation stay off the main actor.
- **API first.** Shared Session actions and queries with CLI/JSON adapters and focused checks. Exact ticks/fractions and
  document-qualified IDs are authoritative (not source indices or native unique IDs). UI is view state, not a second
  model. A gesture previews privately (no live IDs consumed) and commits one transaction. Refuse unsafe writes; keep
  opaque data, conflict checks, undo-to-clean and recovery.
- **Control.** One controller per canonical document. App-attached control/MCP stays unavailable until the banner, log,
  revoke and follow UI exists; headless scripts use leases.
- **Boundaries.** The app never imports `AltiumFormats`; Derived never depends on Formats; Render depends only on Model
  and Derived; the `SwiftiumEditor*` targets never import SwiftUI/AppKit/UIKit/Metal/QuartzCore, Formats or Render, and
  the CLI never imports them. Do not grow the boundary debt (Model's CoreGraphics/ImageIO, Session's exposed format
  types). Details and enforcing tests: [architecture](docs/ai-reference/architecture.md).
- **Acceptance.** Only the owner closes owner items. Compilation and a reopen by Swiftium's own reader never prove
  native Altium or hardware acceptance; missing coverage is never a pass.

## Repository layout

Whether a file is public is decided by where it sits; the public export leaves out `resources/`, every `private/`
folder and `.claude/`.

- `docs/ai-reference/`, `docs/dev/`, `docs/user/`: public docs; `docs/ai-reference/private/`: private docs.
- Tests that need private data (private boards, comparison files, private tools) sit in a `private/` subfolder of their test
  folder: SwiftPM and Xcode still build them, the export drops them. A helper a public test uses stays in a public file.
- `tools/`: tools a contributor without private data can run usefully. `tools/private/`: tools that read Altium outputs,
  private boards or private specs (the oracles and comparers, the export below).
- `resources/` (never exported; fully git-ignored): `boards/` public boards (`tools/fetch_samples.py` writes
  here; `SWIFTIUM_CORPUS` default), the owner's own data folders, and `bench/` (perf and bench history).
- Swift tests reach these folders through `Corpus`, all under `Corpus.resources`: the parent of `SWIFTIUM_CORPUS` when that folder is named `boards`
  (a worktree run sets it to the main checkout's `resources/boards`), else `<repo>/resources`. `perf_check.py` and
  `swiftium bench` resolve `bench/` the same way.
- `python3 tools/private/export_public.py <empty dest>` copies `git ls-files` minus those private paths into `<dest>` and
  runs `tools/private/public_guard.py` over it (comparison-run ids and wording, comparison-file references, `spec NN` pointers,
  links into private folders, private board names and hosts; proven false positives in `tools/private/public_guard_allow.txt`).
  It exits non-zero on any hit: run it before every publication.

## Build and test commands

Prefix every Swift/Xcode invocation with the developer path. From the root:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path SwiftiumKit
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=macOS' build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=iOS Simulator,id=<iPad-UUID>' -only-testing:SwiftiumAppTests -collect-test-diagnostics never test
python3 tools/test_ios_bench.py
```

- Agents run them through `python3 "<kit>/tools/run_tests.py"`, one warm
  `--scratch-path /private/tmp/swiftium-scratch/<feature>` per worktree; the quick tier is each line of
  `python3 "<kit>/tools/test_map.py" --changed`. macOS is build-only: hosted tests run on the iPad simulator.
- Schemes: `Swiftium` Debug (without `-only-testing` also the UI tests), `Swiftium Benchmarks` Release without debugger,
  `Swiftium Release` the Release app (tests Debug). Physical signing needs the owner's account; never change bundle IDs
  to evade it.
- OCCT is required: the build needs the ignored SwiftiumKit/Vendor/SwiftiumOCCT.xcframework (`python3 tools/build_occt.py`,
  Python 3.12+, no system install; `tools/occt/README.md`); `Package.swift` stops with that command when it is missing.
  A worktree links the main checkout's copy (`docs/ai-reference/workflow.md`, Worktree setup).
- Version: `MARKETING_VERSION` (6 configs in `Swiftium.xcodeproj`) and `SwiftiumVersion.number` (`SwiftiumModel`, the CLI's
  `--version`) hold the release number and must match; a release bumps both and sets `SwiftiumVersion.commit`. The app's About
  shows the bundle version and the build's git hash (`SwiftiumGitHash`, stamped by the "Stamp git hash" run-script phase).
- Release: the owner runs `tools/private/release.sh <version>` (bump commit, sign, notarize, zip; it prints the `gh release` command); the public tree is synced with
  `tools/private/export_public.py --sync <checkout>`; `CHANGELOG.md` is public. Agents never run either past `--dry-run`, never tag or push
  (procedure: release, private doc).
- CLI: `swift build -c release --show-bin-path` in `SwiftiumKit/`. Render uses `--output`, not `--png`.
- Corpus-gated tests cancel without `SWIFTIUM_CORPUS`; missing ordinary fixtures cancel with a reason.
- Debug launch arguments and simulator captures: [gui-handoff](docs/ai-reference/gui-handoff.md#debug-launch-arguments);
  edit hooks run on disposable copies only.

## Read next

| File | Read when |
|---|---|
| [docs/ai-reference/README.md](docs/ai-reference/README.md) | Always: the index of feature, reference and tracking files. |
| [architecture.md](docs/ai-reference/architecture.md) | Adding a feature or a dependency: modules, pipelines, where code goes. |
| [workflow.md](docs/ai-reference/workflow.md) | Running lanes, tests, merges or perf checks in this repo. |
| [editor-ux.md](docs/ai-reference/editor-ux.md) | Changing any interaction, command placement, Properties or tool behaviour. |
| [gui-handoff.md](docs/ai-reference/gui-handoff.md) | Wiring app views to Session, adding debug launch hooks, iPad captures. |
| [tracking/pitfalls.md](docs/ai-reference/tracking/pitfalls.md) | Before debugging or touching tests, writers, geometry or UI identities. |
| [tracking/limitations.md](docs/ai-reference/tracking/limitations.md) | Before raising a limitation or out-of-scope item: listed ones are not raised again. |
| [tracking/known-bugs.md](docs/ai-reference/tracking/known-bugs.md) | Picking or filing a bug (IDs, next free ID). |
| [tracking/deferred.md](docs/ai-reference/tracking/deferred.md) | Filing technical debt or an owner check (DF IDs). |
| [tracking/owner-queue.md](docs/ai-reference/tracking/owner-queue.md) | Handing the owner a step only the owner can do. |
| [plans/README.md](docs/ai-reference/plans/README.md) | Choosing or planning open work. |
