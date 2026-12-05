# Windows port preparation (plan)

Status: blocked on the owner's Windows build host decision (a GitHub Actions Windows runner or remote access to the
owner's Windows machine; nothing cross-compiles from macOS). Estimates are in batches (one 8-12 hour agent-team run, at
most four lanes, plus or minus 50 %). Evidence: read-only reviews of `main` at `9886269a` in
[windows-port/](windows-port/) (Apple dependency inventory, renderer and canvas, Windows toolchain research and its
verification); line numbers there describe that snapshot.

Decision D10: only the seams that also serve the editor are built before the shell decision. The shell technology
(WinUI in Swift, WinUI in C# over a C interface, or Qt) is decided after the spikes W1-W3. Windows GPU and text, if
ported: Direct3D 11 and DirectWrite.

### W-shared: built now, inside the phases above

Overlay batch and hide mask (Phase 2), `CanvasPointer` out of `BoardCanvasView` (3a), kernel shapes replacing `CGPath` in
picking (1b). No other port seam is built before the shell decision: seams without a Windows build to exercise them drift.

### W-spikes: decide the shell (about 1.5 batches, after a Windows build host exists)

| Spike | Content | Size |
|---|---|---|
| W1 core | Package (no Render, no OCCT), CLI and package tests on Windows: vendored zlib and SQLite, conditional imports, empty bodies for text and images. Finds the Apple APIs hidden behind `import Foundation`. | 0.5 to 1 batch |
| W2 WinUI in Swift | Generated bindings for Windows App SDK 2.x including `SwapChainPanel`, tree, table, tabs, dialogs, menus; own message loop draining the main run loop; one `@MainActor @Observable` object driving a control; Direct3D 11 clear in the panel. Build time and binary size recorded. | 0.5 batch |
| W3 WinUI in C# (recommended beside W2, owner undecided) | The same window in C# calling a Swift DLL through a C interface (`@c` exports): one coarse facade (commands in, snapshots out, one change callback), the panel handed to Swift. Verified 2026-11-10: no Swift-to-C# generator works on Windows, and the built-in `@MainActor` does not run inside a .NET host. The `UIActor` alias below avoids the built-in main queue, so the main actor is no longer the reason to rank this second; the spike proves the alias. | 0.5 batch |
| W1b `UIActor` | `typealias UIActor = MainActor` accepted as an attribute (checkable on the Mac); on Windows a global actor whose executor posts each job to the host UI queue, with one `@UIActor @Observable` object updated after a background `await`. Part of W2 and W3. | inside W2/W3 |

Qt is not a spike: its Swift bridge is paused and QML-only, and Widgets would need hand-written C++ interop
([windows-verification](windows-port/windows-verification.md#7-qt-shell)).

Owner decision after W1-W3: shell technology, or no port. Prerequisite owner decision: the Windows build host (a GitHub Actions
Windows runner or remote access to the owner's Windows machine); nothing cross-compiles from macOS.

### W-port, only if decided

| Step | Content | Batches |
|---|---|---|
| 1 | Seams on Apple: `SwiftiumPlatform` (digest, perf, image handle, matrix), Editor targets free of Apple types (`CGImage` alias, OS switches to traits), text service in Derived (CoreText moved behind it), renderer split into scene plan, frame plan and Metal executor, vector sink. Apple output identical (digest, pixel, Gerber tests). | 3 to 4 |
| 2 | Shell logic out of the SwiftUI app (navigator row model, file-pick routing, start sequence, naming flows, Sheet Properties draft, letter popups) and the observable settings facade. Parallel with step 1. | 1 |
| 3 | Windows bodies bottom up (FileIO durable ops, image, digest, text with DirectWrite, SQL channel with Winsock and SChannel, secrets), each proven by its target's package tests on Windows. Builds are slower there (10 to 20 minute clean builds reported with bindings). | 4 to 6 |
| 4 | Direct3D 11 executor (HLSL twin of the 130 MSL lines, Darken by target copy), `SwapChainPanel` host, pointer and keyboard adapters, own PDF writer. | 2 to 3 |
| 5 | The shell: about 14 document views, 40 dialogs, 42 tables, 11 inspector controls, 154 icons, a twin of `ParalaXSwiftUI`. Every screen needs an owner visual check on Windows. | 6 to 10 |
| 6 | OCCT for Windows (x64, behind the C bridge), packaging, signing, CI. | 2 to 3 |
| | **Total if decided** | **18 to 27**, dominated by the shell and the owner's Windows checks |

### Two cuts, the C# shell and the `UIActor` alias

Nothing here is decided; it records what was measured and recommended.

**Measured on `main` at `c84aefd1`.** Package sources: about 90,000 lines, no import of SwiftUI, AppKit or UIKit. App
(`Swiftium/`): 19,800 lines in 85 files. Editor targets: 38 `@Observable` types, about 500 public `async` declarations, no
C export. Apple libraries imported by package files: CoreGraphics 37, CoreText 13, CryptoKit 10, Darwin 8, Metal 5, ImageIO 3,
`os` 3, Network 2, Security 2. Main thread ties: about 185 `@MainActor` labels and 5 `MainActor.run`-style calls; no
`DispatchQueue.main`, `RunLoop.main` or `Thread.isMainThread`.

**Two cuts.** The view/model cut (above the package) is done, but it is a Swift cut: a Swift client uses it directly, a C#
client needs a C interface. The platform cut (below the package) is the shim: the model itself needs glyph outlines, a
renderer for the CLI exports, digests, sockets and secrets. A DLL is the same package built for Windows, so the shell
language does not change the platform cut. Metal and CoreText are in the package by design: the CLI renders, viewer and
export share one renderer, and text on copper is geometry. `CGPoint`, `CGRect` and `CGFloat` come with Foundation on Windows;
`CGPath`, `CGContext` and `CGImage` do not.

**Shell in Swift or in C#.** The view is rewritten in both. C# adds a facade and proxies and removes the dependence on
WinUI bindings for Swift; it also brings XAML tooling and far more examples for the agents. The facade is coarse
(commands in, snapshots out, one change callback), not a wrap of the Swift API; the render plan already crosses as plain
buffers. The same facade is the control and MCP surface of P5.5/P5.6. Logic left in the app (`EditorShell.swift`, 2,121
lines) would be rewritten in C#, so step 2 comes first in that case.

**`UIActor`.** The package says `@UIActor` instead of `@MainActor`. On Apple `typealias UIActor = MainActor`: no change in
behaviour. On Windows `UIActor` is a `@globalActor` whose custom serial executor (custom actor executors, Swift 5.9) hands
each job to the host UI queue, in a Swift or a C# shell alike. Not yet checked: the alias accepted as an attribute, and the
pairing with the WinUI dispatcher (spike W1b). The rename is done only at the go decision.

**Swift-side work.**

| Part | Batches | Needs a Windows host |
|---|---|---|
| Apple half of the shim: step 1 plus the `UIActor` rename | 3 to 4 | no |
| Logic out of the app: step 2, parallel with the row above | 1 | no |
| C interface for a C# shell (estimate, not in the steps above) | 1 to 2 | to test it |
| Windows half of the shim: steps 3 and 4 | 6 to 9 | yes |

**Value on Apple.** Pays without a port: step 2 (package tests instead of UI tests), the render plan as data (checked
without a GPU; the editor needs the overlay and hide mask anyway), text behind one service, the C interface (control, MCP,
AI). Pure port cost: the `UIActor` rename, the digest, image, matrix and perf wrappers, the whole Windows half, and the
lasting rule that new code goes through the services. About half of the Mac-only work pays on Apple. Step 1 is a refactor
of the renderer and the text code; the digest, pixel and Gerber tests guard it.

**Order (recommended).** The PCB editor first; only the spikes run in parallel, once a Windows host exists. Reasons: the
renderer split and the editor rewrite the same files (`MetalPCBRenderer.swift`, the canvas), and a service with one body
is a guess at what Windows needs. An import freeze for Metal, CoreText, ImageIO, Network and Security was proposed and
**dropped by the owner (2026-11-11)**: without the shim behind it, it yields list edits or one-off wrappers. It comes with
step 1 of the port, once the neutral services exist.

## Risks

| Step | Risk | Action |
|---|---|---|
| W2 | Bindings stall or need heavy patching | W3 is the fallback; nothing below the Editor targets depends on the choice |
| W-port 3 | DirectWrite returns cubic outlines only, hinting undocumented; TLS for TDS 7.x travels inside PRELOGIN packets | Compare against degree-raised CoreText outlines fetched at the em size; port the SChannel buffer loop of the open-source `schannel` crate (as tiberius uses it) into the C shim |
