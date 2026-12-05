Read-only review of `main` at `9886269a`, 2026-11-10, by a subagent of the architecture session. Evidence for [the plan](../windows-port-plan.md); line numbers describe that snapshot, not HEAD.

# Swiftium Windows port: Apple dependency inventory and seam design (everything except renderer internals)

Read-only analysis of `main` at `9886269a`, 2026-11-10. No code, build, test or git action was run.
Paths are relative to the repository root unless absolute. Line numbers are from this snapshot.

**How to read this report.** "Verified" means read or counted in the source here. "Toolchain" means a statement about the open-source Swift toolchain on Windows that comes from general knowledge and was not checked in this session: the toolchain agent must confirm each one. "Inference" is my judgement.

Counting method: non-test Swift lines per target, counted by script over `SwiftiumKit/Sources/*` and `Swiftium/*`. A file counts as "Apple-touching" when it imports an Apple-only module or uses `CGPath`, `CGImage`, `CGColor`, `CGContext`, `CGAffineTransform`, `CGFont`, `CT*`, `NSFileCoordinator` or the native security-scope calls. Files that only use `CGPoint`/`CGRect`/`CGSize`/`CGFloat` are counted as portable (Foundation provides them on Windows; toolchain).

---

## 0. Short answers

1. **The core is closer than the import list suggests.** 71% of the package's 88,727 lines sit in files with no Apple-only API. The Apple-touching files outside `SwiftiumRender`, the CLI and Bench are 40 files; the actual Apple call sites in them are roughly 400 to 600 lines (inference from the per-symbol counts in 1.2).
2. **Stage 3 did four things** (K1, K2, K5, E3 `FileAccess`). Text (K3), images/digests/LZ4/SQL transport (K4), the image handle and highlight parts of E3, and the Windows build lane (K6) are all still open.
3. **Four seam patterns coexist today.** I recommend one for platform services: a Swiftium-owned API in a low target, with the implementation chosen at compile time by a per-platform source folder (`Apple/`, `Windows/`). No runtime registration for platform services. The existing `install...()` hooks stay, but only for what they really are: shell and renderer adapters that a lower target cannot name.
4. **The port forces five real contract changes** outside the renderer (5.3): the CoreText types in Derived's public API, `CGPath` in picking and in Editor highlights, `CGImage` in Editor state, the two-way `#if os(macOS) / #else` switches in Editor targets, and the Mac-shaped key shortcut and SF Symbol names in the command catalog. Everything else is additive.
5. **Text:** stroke-font text is Swiftium's own data and code and will be identical. TrueType text (embedded or installed) goes through CoreText for shaping, metrics and outlines, and this geometry reaches Gerber, DRC, connectivity, picking and 3D. On Windows it will be close, not identical.

---

## 1. Inventory

### 1.1 Per target: size and portable share (verified by script)

| Target | Files | Lines | Apple-touching files | Lines in those files | Apple-only imports today (`ImportRatchetTests.swift:58-84`) |
|---|---|---|---|---|---|
| `AltiumContainer` | 4 | 663 | 0 | 0 | none |
| `SwiftiumModel` | 47 | 8,519 | 1 | 40 | CoreGraphics, ImageIO |
| `AltiumFormats` | 67 | 15,232 | 3 | 613 | Compression, CryptoKit |
| `SwiftiumDerived` | 48 | 13,087 | 9 | 3,303 | CoreGraphics, CoreText, CryptoKit, ImageIO, simd |
| `SwiftiumSession` | 85 | 19,525 | 10 | 5,476 | CoreText, CryptoKit, Darwin, Security (Suppliers folder only) |
| `SwiftiumFileIO` | 4 | 486 | 3 | 465 | CryptoKit, Darwin |
| `SwiftiumSQL` | 6 | 1,099 | 1 | 405 | Network, Security |
| `SwiftiumSTEP` | 1 | 204 | 1 | 204 | CryptoKit, simd, SwiftiumOCCT |
| `SwiftiumEditor` | 26 | 1,734 | 3 | 308 | CoreGraphics, os |
| `SwiftiumEditorLibrary` | 21 | 5,805 | 3 | 2,905 | CoreGraphics, os |
| `SwiftiumEditorSchematic` | 4 | 1,382 | 1 | 1,279 | CoreGraphics |
| `SwiftiumEditorPCB` | 29 | 4,793 | 3 | 1,347 | CoreGraphics |
| `SwiftiumEditorWorkspace` | 33 | 7,100 | 2 | 3,393 | CoreGraphics |
| `SwiftiumRender` | 10 | 3,212 | 9 | 3,117 | CoreGraphics, CoreText, ImageIO, Metal, QuartzCore, UniformTypeIdentifiers, simd |
| `SwiftiumBench` | 2 | 315 | 1 | 184 | CryptoKit, Darwin |
| `swiftium` (CLI) | 32 | 5,571 | 7 | 2,640 | CoreGraphics, CoreText, Darwin, Metal, PDFKit |
| `SwiftiumTestSupport` | 20 | 1,733 | 2 | 325 | Darwin, Network |
| C targets (`SwiftiumZlib`, `SwiftiumSQLite`, `SwiftiumEarcut`, `SwiftiumClipper`) | 0 Swift | | | | C/C++ only |
| **Package, without TestSupport** | 419 | **88,727** | 57 | 25,679 | **71.1% of lines are in files with no Apple-only API** |
| App `Swiftium/` | 85 | 19,794 | 79 | | SwiftUI in 74 files; AppKit/UIKit in 13; Metal/MetalKit/QuartzCore in 3; PDFKit in 1; UniformTypeIdentifiers in 16 |

The "lines in those files" column overstates the work: most of those files are large and hold one or two call sites (for example `SwiftiumSession/Documents/DocumentStore.swift`, 1,107 lines, has one `SHA256` line at `:1063`).

**Already portable as they stand** (Foundation, Synchronization, Dispatch only): `AltiumContainer` (100%), `SwiftiumModel` (99.5%: one 40-line file), `AltiumFormats` (96%), and the pure-Swift parts of `SwiftiumSQL` (5 of 6 files, including its own SHA-256, `SwiftiumSQL/SHA256Digest.swift`). Together with the portable files of the other targets that is 63,048 of 88,727 lines.

Tests are the port's oracle: 86,796 lines of package tests (`SwiftiumKit/Tests`) and 9,461 lines of hosted tests (`SwiftiumTests`). Only the package tests can run on Windows.

### 1.2 Dependency by dependency

Status legend: **F** = in the Windows toolchain's Foundation (toolchain). **F+import** = there but in a separate module, needs a conditional import. **Pkg** = an open-source Swift package exists. **Shim** = thin Swiftium API with two implementations. **Win** = a real Windows implementation must be written.

| Dependency | Where (verified) | Used for | Windows status |
|---|---|---|---|
| `CGPoint`, `CGRect`, `CGSize`, `CGFloat` | Derived 4 files/28 lines, Editor targets 17 files/136 lines, Model 1, Render 6, app 37 files/263 lines | View-space values: camera, drag points, layout metrics, bounds | **F**. Only the `import CoreGraphics` line must become conditional (36 import lines in the package outside Render). `GerberWriter.swift:2` and `PcbRuleCheck.swift:4` import CoreGraphics and use no `CG` symbol by name (they pass `.zero` to a `CGPoint` parameter). |
| `CGAffineTransform` | Outside Render: one site, `SwiftiumDerived/Scene/Picking.swift:61`. Render: 9 lines in 2 files | Pad rotation for a path | Not in Foundation on Windows (wiki appendix; toolchain). Goes away with the picking seam. |
| `CGPath` / `CGMutablePath` | Derived `Scene/Picking.swift` (10 lines: `:59-104`, `:136-153`), `Scene/SceneTextLayout.swift:9,82,516-527`; Editor `Canvas/CanvasControls.swift:145`; EditorLibrary `LibraryViewer.swift:70,445,475,561`; EditorPCB `PcbViewer.swift:405-406,790-794`, `StackupCutawayGeometry.swift:276-277`, `CanvasCamera.swift:66`; EditorSchematic `SheetViewer.swift:60,442,545-548`; Render 3 files | Exact hit test (`contains`, `intersects`, stroking, even-odd), text hit path, selection and net highlight shape, cut-away hit test | **Win / contract change.** No `CGPath` on Windows. See 5.3 B. |
| `CGImage` (as a handle) | Editor `Canvas/PickChoice.swift:12-45`; EditorPCB `PcbPropertiesDraft.swift:14-117`, `PcbViewer.swift:660-750`; EditorWorkspace `OutputsModel.swift:33,556`, `BoardViewModel.swift:23,1522,1653`; CLI 3 files; app 5 files (7 `@State` images) | Pick-chooser thumbnails, Properties previews, output layer previews, Net Probe tile cache (`ByteLRU<String, CGImage>`) | **Shim (typealias).** Editor stores and passes these, it never draws into them. See 5.3 C. |
| `CGContext`, `CGColor`, `CGColorSpace` | Model `SchematicImageData.swift:23-27`; Derived `SceneImage.swift:23-27`; Render 6 files; CLI 1; app 3 files | Bitmap for image decode; all CPU drawing and PDF | Image decode: **Shim**. Drawing/PDF: renderer agent's slice. |
| ImageIO (`CGImageSource*`) | Model `Schematic/SchematicImageData.swift:11-22`; Derived `Scene/SceneImage.swift:12-21`; Render `RenderSupport.swift:145-149` (PNG encode) | Bounded decode of PNG/JPEG/BMP (limits, EXIF refusal, thumbnail to 4096), PNG encode | **Win** (WIC decoders). Small: 2 decode sites, 1 encode site. |
| CoreText | Derived 6 files (`Scene/SceneTextLayout.swift` 541 lines, about 45 CT lines; `Schematic/SchematicTextFrame.swift:22-39`; `Schematic/SchematicOverbar.swift:26-40`; `PCB/PCBNetLabels.swift:41`; `PCB/PCBSceneBuilder.swift:391-406`; `PCB/PCB3DStack.swift:1` import only); Session `Library/LibraryProperties.swift:993`; Render 5 files/23 lines; CLI `SchematicPDF.swift:291-294` | Font creation (by name or from embedded bytes), shaping, metrics, line breaking, glyph outlines, installed-font test, family list | **Win** (DirectWrite). The largest seam. Section 6. |
| CryptoKit | 10 files, 14 lines: Formats `Catalog/ComponentCatalogWriter.swift:27`; FileIO `SafeWrite.swift:88,100`; Derived `SceneTextLayout.swift:42`; STEP `STEPModelLoader.swift:175-186`; Session `CatalogReferenceResolver.swift:103`, `DbLibConnection.swift:159`, `DocumentStore.swift:1063`, `RecoveryStore.swift:41`, `OutputJobRun.swift:672,680`; Bench `Bench.swift:85` | SHA-256 only (one-shot and streaming). No HMAC, no encryption | **Pkg** (swift-crypto, same API, new dependency) **or reuse** the pure-Swift `SwiftiumSQL/SHA256Digest.swift` (no dependency; slower on large files). |
| Network | `SwiftiumSQL/TDSTransport.swift` (405 lines; 18 `NW*` lines): `NWConnection`, a custom `NWProtocolFramer` (`:82-146`), `NWProtocolTLS` options (`:273-296`). TestSupport `CatalogTDSServer.swift` (fake server) | TCP and UDP (SQL Browser) for the read-only MS-TDS client; TLS handshake carried inside TDS packets during login | **Win** (Winsock + SChannel). See 5.2 `PlatformNet`. |
| Security | `TDSTransport.swift:298-312` (`SecTrust` evaluation, certificate fingerprint pin); `SwiftiumSession/Suppliers/SupplierCredentials.swift:56-93` (Keychain generic password) | Server trust for SQL; supplier API keys | **Win**: SChannel/CertGetCertificateChain for trust; Credential Manager or DPAPI for secrets. The credential store already has a protocol (`SupplierCredentialStore`, `:34`) and an in-memory implementation (`:45`). |
| Compression | `AltiumFormats/PCB/PcbImpedance.swift:124-125` (`COMPRESSION_ZLIB`), `AltiumFormats/Project/DraftsmanIdentity.swift:38-39` (`COMPRESSION_LZ4_RAW`) | Two bounded decodes | zlib: reuse `SwiftiumZlib` (`swiftium_inflate_raw` already exists). LZ4 raw block decode: about 50 lines of own Swift, or a library. No encoder needed. |
| `os` (signposts) | `SwiftiumEditor/App/Perf.swift:6-16`; `SwiftiumEditorLibrary/Catalog/DbLibNavigator.swift:57` (8 direct `signposter.` uses in EditorLibrary) | Instruments intervals; DEBUG work counts ride on the same `Perf` API (37 `Perf.begin/event` call sites, package and app) | **Shim, trivial.** `Perf` is already a Swiftium-owned API; the Windows body is the DEBUG counter alone (ETW later if wanted). `DbLibNavigator` should use `Perf` instead of its own signposter. |
| Darwin (POSIX file calls) | `SwiftiumFileIO/SafeWrite.swift` (414 lines, about 40 POSIX lines): `renamex_np` with `RENAME_EXCL`/`RENAME_SWAP` (`:186,213,223,341`), `open` with `O_EXLOCK` as journal lock (`:144,394`), `stat` device+inode identity (`:128-129,396-397`), `fsync` of file and directory (`:400,411`). `SwiftiumSession/Project/ProjectCreation.swift:190-196` (`open` with `O_NOFOLLOW`, `fstat`). `SwiftiumSession/Project/FabricationOutput.swift:3` imports Darwin; no POSIX call found there by grep | Durable publish (exclusive rename, swap with rollback), interrupted-write journal, symlink-safe template copy | **Win**: `ReplaceFileW` / `SetFileInformationByHandle(FileRenameInfoEx)`, `CreateFileW` share mode 0 as lock, `GetFileInformationByHandle` identity, `FlushFileBuffers`. Semantics differ; see risk R4. |
| Darwin (diagnostics) | `SwiftiumBench/Bench.swift:39-61` (`sysctlbyname`, `task_info`); CLI `MemoryCommand.swift`, `SampleProjectCommands.swift:16`, `CatalogCommands.swift`; Render `pthread_main_np` (`MetalPCBRenderer.swift:389`, `MetalPCB3DRenderer.swift:139`) | Machine name, memory footprint | Win, small, non-product. |
| `NSFileCoordinator` | Only `SwiftiumFileIO/Apple/FileCoordination.swift:10,19`; called from `SafeWrite.swift:59,71,97,300` | Coordinated read/write with Finder/iCloud | Not on Windows. Windows body is a pass-through. Already isolated. |
| Security-scoped access and bookmarks | Implementation: `SwiftiumFileIO/Apple/SecurityScopedAccess.swift` (27 lines). Callers through `SecurityScopedAccess.platform`: 73 sites in 16 files (Session 25, Editor 4, EditorLibrary 10, EditorSchematic 7, EditorWorkspace 27). **Direct native calls still outside it:** `SwiftiumSession/Project/ProjectSession.swift:912-913,920-921,1115-1116`; CLI `main.swift:530,539`; app 5 files (10 lines) | Sandbox grants and their persistence | Windows (unpackaged or full-trust) has no such grants: `start` returns false, `bookmark` encodes the path, `resolve` decodes it. Additive, but see 2.3 for the naming problem. |
| `UserDefaults` | Editor targets 8 files/34 lines (single entry point `EditorSettings.store`, `SwiftiumEditor/Workspace/EditorSettings.swift:41`; about 15 public signatures take a `UserDefaults`). App: 31 `@AppStorage` uses of 15 keys in 13 files | Preferences, recents, saved grants, table layouts | **F** (`UserDefaults` exists in the Windows Foundation; where it stores is to verify). `@AppStorage` is SwiftUI: see section 4. `CFPreferences` is not called directly; only a comment in `TestSettings.swift:12` relies on its file placement. |
| UniformTypeIdentifiers | Render `RenderSupport.swift:145` (PNG type id); app 16 files (file importer types) | File type filters | Not needed in the core. Shell-side on Windows (extension lists). |
| PDFKit | CLI `SchematicPDF.swift` (comparison tool); app `Schematic/SchematicOutputDialog.swift` (print, share) | Reading PDFs back for tests; print panel | Not needed in the core. |
| PDF writing (`CGContext` PDF) | Render `CoreGraphicsPCBRenderer.swift:18`, `PCBVectorExport.swift:56-63`; injected into Session as `OutputJobRun.PDFRenderer` by `Swiftium/Project/OutputsModel+Renderers.swift:9` and the CLI | Schematic PDF with real text, PCB vector export | **Win** (renderer agent's slice). The Session-side seam already exists and is neutral (a callback taking `SchematicOutputPage` values). |
| Synchronization (`Mutex`, `Atomic`) | 27 files, 35 lines across the package | Locks around caches and counters | Part of the Swift 6 toolchain on Windows (toolchain). No change. |
| Observation (`@Observable`) | 38 classes in the five Editor targets, 37 of them `@MainActor`; 1 in the app (`Swiftium/Schematic/SheetSetupDraft.swift:8`). No `ObservableObject`, no Combine anywhere (grep: zero hits) | UI session state | Part of the toolchain (toolchain). Section 4. |
| Dispatch | Formats `PcbRecordCut.swift:187`; Derived `PCB3DStack.swift:121,126`, `PCBSceneBuilder.swift:290,863-866`; FileIO `SafeWrite.swift:290`; Render `MetalPCBRenderer.swift:738`; SQL `TDSTransport.swift` (8 lines: semaphores, deadlines, queues); app 2 files | `concurrentPerform`, global queues, semaphores | libdispatch ships with the Windows toolchain (toolchain). No change. `DispatchSource.makeMemoryPressureSource` is app-only (`Swiftium/App/SwiftiumApp.swift:172`). |
| `simd` module | Derived `PCB/PCB3DModel.swift` (`simd_double4x4`, `simd_quatd`, `matrix_identity_double4x4`: 7 uses); STEP `STEPModelLoader.swift:3`; Render 2 files (17 uses) | 3D placement matrices | The `simd` module is Apple-only; `SIMD3`/`SIMD4` are standard library and stay. Needs a small own 4x4/quaternion value (about 60 lines) or Apple `simd` behind a typealias. |
| System zlib | `SwiftiumZlib` (C wrapper, `.linkedLibrary("z")`, `Package.swift:35`) | Inflate/deflate/CRC for compound files and XLSX | No system zlib on Windows: vendor zlib sources into the target or link a prebuilt one. Licence notice change (owner). |
| System SQLite | `SwiftiumSQLite` (C wrapper, `.linkedLibrary("sqlite3")`, `Package.swift:36`) | Catalog files | Same: vendor the SQLite amalgamation (public domain). |
| Earcut, Clipper2 (vendored C++) | `SwiftiumEarcut` (`bridge.cpp`, `earcut.hpp`), `SwiftiumClipper` (`bridge.cpp`, `clipper.engine.cpp`); both expose a plain C header; C++17 (`Package.swift:84`) | Triangulation, polygon booleans | Portable C++ behind a C ABI. **No Swift C++ interop mode is set anywhere** in `Package.swift`, which is the easy case. Should build with the toolchain's clang (toolchain). |
| OCCT | `SwiftiumOCCT.xcframework`, required (`Package.swift`: `SwiftiumSTEP` dependency and binary target); `tools/occt/Bridge.cpp` | STEP to display meshes | xcframework is Apple-only. Windows needs OCCT built for Windows plus the same bridge. The package does not build without it, so a Windows build needs it from the start (or a Windows-only stub target). Do it last. |
| `XMLParser` | Formats `PcbImpedance.swift:138-201`, `PcbStackup.swift:117-127`, `BOMWorkbook.swift:402-416`, `DraftsmanIdentity.swift:46-67` | Embedded XML in Altium files, XLSX | **F+import** (`FoundationXML`). 4 files need a conditional import. |
| `URLSession` | Session `Suppliers/SupplierClient.swift:137-207`, `DigiKeyClient.swift`, `MouserClient.swift` | DigiKey/Mouser HTTPS | **F+import** (`FoundationNetworking`). Already behind `SupplierTransport` (`SupplierClient.swift:137`). 3 files. |
| `Process` | Session `ProjectCreation.swift:214-229` (git init, macOS only); CLI `main.swift:876`; TestSupport | git init for new projects | **F**. The git lookup paths are Mac paths (`ProjectCreation.swift:202-210`): needs a Windows branch. |
| `NSRegularExpression`, formatters, `Locale`, `String(format:)`, cp125x and UTF-16LE string encodings | Formats 9 files/23 lines of `NSRegularExpression`; encodings in 37 files (45 uses of `.windowsCP1252`, 19 of `.utf16LittleEndian`, one each of CP1250/1251/1253/1254) | Parsing and text decode | **F** (toolchain; check the code page conversions first on the lane, every Altium text record depends on them). |
| `NotificationCenter.notifications(named:)` | `SwiftiumEditorWorkspace/Workspace/BoardViewModel.swift:283` | Memory-pressure relief | To verify on Windows Foundation. One site; easy to replace with an `AsyncStream`. |
| `UndoManager` | `SwiftiumEditorWorkspace/Commands/EditorCommand.swift:749` (`textUndo` hook returns one) | Undo inside a focused text field | To verify on Windows Foundation; a WinUI text box has its own undo, so the hook can return nil there. |
| `Bundle.module` / `Bundle.main` | Derived `Scene/StrokeFont.swift:18` (stroke font JSON resource); EditorWorkspace `EditorCommand.swift:753` (`ThirdPartyNotices.txt`); EditorLibrary `DbLibNavigator.swift:57` | Resources | SwiftPM resource bundles work on Windows (toolchain); the shell must ship the notices file. |
| POSIX permission bits through `FileManager` | Session 14 sites (for example `EditingSession.swift:297,330,352,365`, `ProjectFile.swift:93,101`, `CatalogSession.swift:226`), Formats 2, EditorWorkspace 1 | "Is it writable" (`mode & 0o222`), keep the mode on save, private folders `0o700` | Works differently on Windows (read-only attribute, ACLs). Not a compile problem; a behaviour check on the lane. See R4. |
| Path strings | `.path` is used 950+ times in the package; about 70 sites compare or build paths with `"/"` (for example containment checks `root.path + "/"` in `SheetSetup.swift:133,192`, `ProjectTemplate.swift:148,201`, `CatalogReferenceResolver.swift:109`; `SchematicQueries.rootID` at `:48`) | Document identity, containment (security) checks, relative references | Compiles. Behaviour on drive-letter and UNC paths, case-insensitive names and `URL.path` shape on Windows must be tested (toolchain). See R3. |

### 1.3 `#if os` and `canImport` blocks present today (verified)

Package, outside TestSupport: 19 blocks. All are `os(macOS)` versus "else = iOS"; none mention Windows.

| Site | What it switches |
|---|---|
| `SwiftiumFileIO/Apple/SecurityScopedAccess.swift:9,17` | Bookmark option pairs, macOS vs iOS |
| `SwiftiumSession/Suppliers/SupplierCredentials.swift:84` | Keychain accessibility on iOS |
| `SwiftiumSession/Project/ProjectCreation.swift:37,214` | git init is macOS-only (`Process`) |
| `SwiftiumEditor/Workspace/SelectionBarLayout.swift:6` | Bar height 132 (Mac) vs 146 (touch) |
| `SwiftiumEditor/Commands/CommandCatalog.swift:215` | "Show in Finder" vs "Open in Files" |
| `SwiftiumEditorLibrary/Catalog/CatalogViewModel.swift:17` | `hasAllFields` true on iOS |
| `SwiftiumEditorLibrary/Library/LibraryViewer.swift:186` | Handle reach 22 (touch) vs 5 (pointer) |
| `SwiftiumEditorWorkspace/Project/BomViewState.swift:14` | iOS edit mode flag |
| `SwiftiumEditorWorkspace/Workspace/BoardViewModel.swift:39,47,60,71,648,1815` | Quit state, window focus, Option key: macOS only |
| `SwiftiumEditorWorkspace/Commands/EditorCommand.swift:585,592` | Reveal in Finder vs share sheet |
| `SwiftiumBench/Bench.swift:39`, `swiftium/main.swift:873` | Diagnostics |

App: 134 `#if os` lines in 35 files (macOS vs iOS views).

**Consequence (inference):** on Windows every `#else` branch above would compile as the iPad branch: touch handle reach, "Open in Files", share sheet instead of reveal, no quit coordination, no window focus. These 12 Editor sites must become three-way, or better two named traits (`pointer` vs `touch` input, `desktop` vs `single-window` lifecycle) so they stop being OS tests. Contract change D in 5.3.

---

## 2. What stage 3 already did, and what remains

### 2.1 Done (night batch 2026-11-02, merged 2026-11-03)

| Item | What exists now (verified) |
|---|---|
| **K1** one `SafeWrite`, FileIO as its own lower target | `SwiftiumKit/Sources/SwiftiumFileIO/` (4 files, 486 lines): `SafeWrite.swift`, `FileAccess.swift`, `Apple/FileCoordination.swift`, `Apple/SecurityScopedAccess.swift`. `AltiumContainer`, `AltiumFormats` and `SwiftiumSession` depend on it (`Package.swift:33-41`). `NSFileCoordinator` left Formats and is only in `Apple/FileCoordination.swift`. |
| **K2** Derived knots | `Scene/SceneTriangulation` exists and text meshing uses it (`SceneTextLayout.swift:418-458`). Unused CoreGraphics imports removed where no CG type was used; `GerberWriter` and `Picking` kept theirs. |
| **K5** STEP/OCCT | Dropped: OCCT is required; `Package.swift` always links the binary target and stops when the xcframework is missing. |
| **E3, `FileAccess` part** | Protocol `FileAccess` (`SwiftiumFileIO/FileAccess.swift:5-13`: `start`, `stop`, `bookmark`, `resolve(quiet:)`), Apple struct `SecurityScopedAccess` (`Apple/SecurityScopedAccess.swift:4`), and `SecurityScopes` lease accounting in `SwiftiumEditor/Workspace/SecurityScopes.swift`. |
| Stage 2 hooks (not stage 3, same idea) | Eight install calls in `Swiftium/App/SwiftiumApp.swift:21-24`, and opaque renderer slots in `SwiftiumEditor/Canvas/CanvasControls.swift:15,19,200` and `Board3DBuild.swift:16-26`. |

### 2.2 Remaining from the wiki's stage 3 list (`Package-migration.md:425-435`)

| Item | State |
|---|---|
| E3: raster image handle instead of `CGImage` in Editor state | Not done. 24 lines in 5 Editor files (1.2). |
| E3: highlights as semantic contours instead of `CGPath` | Not done. `CanvasControls.highlight: CGPath?` (`CanvasControls.swift:145`) and its 4 producers. |
| E3: all scope calls through `FileAccess` | Mostly done. Three direct native pairs remain in `ProjectSession.swift:912,920,1115`; this contradicts `architecture.md:71` ("the only package code that calls the native security-scope and bookmark APIs"). Also `swiftium/main.swift:530,539`. |
| K3: text contract | Not started. Section 6. |
| K4: images, digests, LZ4, Darwin calls, SQL transport | Not started (only `NSFileCoordinator` moved). |
| K6: Linux then Windows build lane | Not started. The owner has now chosen Windows, so go to Windows directly. |

### 2.3 Is the existing pattern the right general shape? There are four patterns today

| # | Pattern | Example (verified) | Selected | Good for |
|---|---|---|---|---|
| A | **Static mutable hook, installed at app start** | `DisplaySettings.accent` (`SwiftiumEditor/Workspace/DisplaySettings.swift:13`), `Board3DBuild.loader` (`Board3DBuild.swift:20`), `PcbViewer.thumbnails` (`PcbViewer.swift:707`), `BoardViewModel.tileRenderer/focusWindow/optionHeld` (`BoardViewModel.swift:18-24`), `OutputsModel.pdfRenderer/layerRenderer` (`OutputsModel.swift:30,34`), `EditorCommand.textUndo/closeKeyWindow/revealInFinder` (`EditorCommand.swift:745-749`) | Run time, in `SwiftiumApp.init` | Things the lower target must not name: the renderer (Editor may not import Render) and the window system |
| B | **Protocol plus one concrete type named by callers** | `FileAccess` with `SecurityScopedAccess.platform` (`FileAccess.swift:19-21`). The 73 call sites write the Apple type's name, `SecurityScopedAccess.platform.start(url)`, not `FileAccess` | Compile time, by type name | Platform services in a low target |
| C | **Constructor injection for tests** | `SecurityScopes(stopAccess:)`, `TemplateAccess(start:stop:)`, `LibrarySettingsModel(stopLocationAccess:)`, `UserDefaults` store parameters, `SupplierTransport`, `SupplierCredentialStore` | Per instance | Tests; services with real alternatives |
| D | **Inline `#if os`** | 1.3 | Compile time | Two-line differences |
| (E) | Direct Apple calls in portable targets | CoreText in Derived, CryptoKit, Compression, Network, Darwin | none | nothing |

**Recommendation: one pattern for platform services, B made honest ("compile-time platform folder").**

- A Swiftium-owned API (value types and free functions or a small enum namespace; a protocol only where tests need a second implementation) declared in the low target that needs it.
- One source folder per platform inside that target: `Apple/` (the existing code, moved, unchanged) and `Windows/`. Selection is by `#if canImport(Darwin)` / `#if os(Windows)` around the whole file, which the existing `Apple/` folder convention already expects.
- Callers use a **neutral name**. For file access: a typealias `PlatformFileAccess` (or `FileAccess.platform` returning the platform's type) and replace the 73 `SecurityScopedAccess.platform` spellings mechanically. This is the only edit the existing E3 work needs.

Why not pattern A (install hooks) for platform services: (1) a service used by Derived or Formats would have to be installed by every composition root: the app, the CLI, 13 test targets and any future tool; a missed install fails at run time, in a test, on one platform. The stage 2 hooks already show the cost: tests had to grow `installTestTileRenderer()` and `installTestBoard3DLoader()` (`stage2-editor.md:276`). (2) Text shaping runs in parallel scene builds (`PCBSceneBuilder.swift:290` `concurrentPerform`); a mutable global hook there needs a lock or `nonisolated(unsafe)`, and an existential call per glyph run. (3) A compile-time choice has zero cost on Apple and cannot be wrong at run time, which is exactly the owner's "Apple unchanged" requirement.

Why keep pattern A where it is today: the hooks connect Editor state to **Render and the window system**, which Editor targets are forbidden to import. A WinUI shell installs its own. That is a composition seam, not a platform-service seam, and it is already the right shape. Keep pattern C for tests. Reduce pattern D to the traits in 5.3 D.

---

## 3. The app layer

### 3.1 Size and composition (verified counts; the split is an estimate)

`Swiftium/`: 85 files, 19,794 lines: App 385, Workspace 3,576, Schematic 712, PCB 5,981, Library 2,166, Catalog 3,381, Project 3,593.

- 74 files import SwiftUI. 12 files (510 lines) declare no view at all.
- Largest files: `Workspace/EditorShell.swift` 2,121; `PCB/MetalBoardCanvas.swift` 1,171; `PCB/RuleQueryEditor.swift` 1,002; `Library/InspectorKit.swift` 753; `Library/LibraryEditor.swift` 729; `Catalog/PartPickerView.swift` 699; `Project/OutJobEditor.swift` 652.
- View-local state the views own: 273 `@State`, 147 `Task {` launches, 51 `.onChange`, 75 `.task`.

Estimate (inference): about 16,500 lines are views and layout; about 1,550 lines are the two native canvases with their input handling (`MetalBoardCanvas.swift`, `Board3DCanvas.swift`; renderer agent's slice); about 1,700 lines are non-view logic that a second shell would have to write again.

### 3.2 Non-view logic still in the app: move it to Editor targets before the WinUI shell starts

| # | What | Where (verified) | Why WinUI would duplicate it | Size |
|---|---|---|---|---|
| 1 | **File-pick routing**: the "pending purpose" state and the dispatch of a picked URL to 11 different actions, plus the dialog's start folder, message and button label | `Workspace/EditorFilePicker.swift` (25 lines); `Workspace/EditorShell.swift:227-260` (dispatch), `:327-346` (folder/message/label), `:733-760` | Every open/choose-folder path of the product goes through it; WinUI's pickers return a path and need the same routing | about 120 lines |
| 2 | **Window start sequence**: enable recovery, publish footprint libraries, consume pending open/new requests, restore the session | `EditorShell.swift:348` onward (`startSession`) | Pure orchestration of Editor calls | about 50 lines |
| 3 | **Navigator tree**: rows for projects, free documents, sheets with channels, nets and memberships, variants, library items, catalog smart views; with expansion sets `collapsed`, `showingAll`, `expandedMemberships`, `openChannels` | `EditorShell.swift:56-60`, `:805` (`projectTree`), `:876`, `:987-1033`, `:1069-1137`, `:1208`, `:1750` | A WinUI TreeView needs a row model; today the rows exist only as SwiftUI view builders. Largest single item | 600 to 800 lines of mixed code to split |
| 4 | **Naming and confirmation flows**: New Library, New Output Job, New Sheet, add/rename/delete library item | `EditorShell.swift:27-37,75-79,123-158,503-512` | State machines held in `@State` | about 100 lines |
| 5 | **Sheet Properties draft** and its option values (an `@Observable` class in the app) | `Schematic/SheetSetupDraft.swift` (129), `Schematic/SheetOptionValues.swift` (50) | Dialog state, no view | 179 lines |
| 6 | **Menu behaviour without a window** (which command IDs open a window first) | `App/SwiftiumApp.swift:146-152` | Command semantics | 10 lines |
| 7 | **Letter popup model** (`LetterPopup`, its items) and its construction | `App/EditorCommand.swift:37-55`; `EditorShell.swift:786` | The Altium-style key menus are a core interaction | about 60 lines |
| 8 | **Net Probe tile camera** `probeView` (the Find column maps match bounds through it) | `PCB/BoardViewModel+ProbeTiles.swift:19-21`; calls `NetProbeRenderer.view` in Render | Camera math sits in Render; move it to Derived | small |
| 9 | **Recovery flow** | `App/RecoveryView.swift` (101 lines; only the `UIApplication` background task is platform) | Offer/recover/discard logic | about 50 lines |
| 10 | Colour conversions `SceneColor` to hex and back | `Library/InspectorKit.swift:208-213,313-316` | Uses `CGColor`; trivially neutral | 15 lines |
| 11 | Small values: `Workspace/SettingsPage.swift` (9), `Workspace/DocumentCanvasPlacement.swift` (15) | | | 24 lines |
| 12 | Rule query editing left in the view (caret, completion acceptance, list keys; 26 `@State`) | `PCB/RuleQueryEditor.swift` | Partly moved already (`RuleQueryText`); the rest is tied to SwiftUI `TextSelection` and will be rewritten against the WinUI text box | review case by case |

Stays app-side on purpose: `Workspace/BoardViewModel+Debug.swift` (155 lines of debug launch hooks), `Catalog/CatalogWindowLifecycle.swift` (windows), `SelectionBar.identityWidth` (font measuring).

### 3.3 Platform hooks and adapters installed at start (`Swiftium/App/SwiftiumApp.swift:21-24`, verified)

| Install call | Hook it fills | Apple body | WinUI shell must supply |
|---|---|---|---|
| `MemoryPressureSource.start()` | posts `MemoryPressure.notification` (`SwiftiumModel/ByteLRU.swift:64`) | Dispatch memory-pressure source / UIKit warning | a low-memory signal, or nothing |
| `DisplaySettings.installAccent()` | `DisplaySettings.accent` | `NSColor.controlAccentColor` | the Windows accent colour |
| `Board3DBuild.installLoader()` | `Board3DBuild.loader`, opaque `hostSlot`/`stackSlot` | `PCB3DLoader` + Metal upload | STEP loader + D3D upload |
| `PcbViewer.installThumbnails()` | `PcbViewer.thumbnails` | `NetProbeRenderer.thumbnail` (CoreGraphics) | a CPU or offscreen-GPU thumbnail |
| `BoardViewModel.installProbeTiles()` | `BoardViewModel.tileRenderer` | `NetProbeRenderer.image` | same |
| `OutputsModel.installRenderers()` | `OutputsModel.pdfRenderer`, `layerRenderer` | `CoreGraphicsPCBRenderer.pdf/image` | PDF writer and layer raster |
| `EditorCommand.installPlatform()` | `textUndo`, `closeKeyWindow`, `revealInFinder` | AppKit/UIKit | close window, "Show in Explorer" |
| `CatalogWindows.install()` (macOS) | `BoardViewModel.focusWindow`, `optionHeld`, `quitting` | `NSEvent`, `NSWindow` | window activation, Alt key state, app-close coordination |

Eight installs, fourteen hook slots. All take and return Swiftium or Foundation types except the three that return `CGImage` (thumbnails, tiles, layer images): they become neutral with the image typealias (5.3 C).

### 3.4 `ParalaXSwiftUI` (verified at `paralax-swift-ui`)

646 source lines in 8 files, all SwiftUI: `ModalShell` with `ModalButtonStyle`, `CapsuleButtonStyle`, `ModalKeyHint` (95); `ModalLayout`/`modalSizing` (150); `CommandCluster` with its layout maths `cellWidth`, `width`, `columns`, `layout` (119); `FittingRows` layout (97); `ParalaXTheme` colour tokens and glass (77); `ParalaXAction` (45); `StatusBar` (41); `InDock` (22). Swiftium uses it in 40 files: `ModalShell` at 42 sites, `modalSizing` at 41.

Windows counterpart (inference): a sibling package of WinUI controls with the same names and the same tokens: a modal shell (ContentDialog or an in-window overlay), the command cluster, the status bar, the fitting rows panel. The pure maths in it (`ModalLayout.size(in:)`, `CommandCluster.columns/layout`, `FittingRows.fit`) has no SwiftUI in its signatures and should be split into a small Foundation-only target that both UI packages import, so the two shells size dialogs and clusters identically. The colour tokens are hex pairs (`ParalaXTheme.dynamic(light,dark)`) and carry over as data.

### 3.5 WinUI shell surface (counted from the app's files and presentation calls)

Counts across the app: 42 `ModalShell` dialogs in 34 files, 41 `.sheet`, 9 `.alert`, 5 `.confirmationDialog`, 11 `.popover`, 19 context menus, 25 `Menu`, 42 `Table`, 80 text fields, 14 `.fileImporter`, 9 native view representables, 74 `.keyboardShortcut`, 746 accessibility modifier lines. 11 document tab kinds (`SwiftiumEditor/Workspace/DocumentTab.swift:11-13`), 124 commands in `CommandCatalog.swift`.

"Thin" below means the view mostly binds to an existing Editor-target model.

| Area | Screens, panels, dialogs | Editor state behind it | Thin today? |
|---|---|---|---|
| **Workspace shell** | Main window: navigator sidebar, tab strip, toolbar, document area, error strip, selection bar with command cluster, loading strip, problems popover, letter popups, frame-rate HUD. Menu bar (10 sections from `EditorCommand.Section`) and About. Dialogs: Recovery, Interrupted Save, Durable Export, Find Similar, Net Probe (Design Probe), PCB component chooser, Licences, Save-changes prompt, 3 naming prompts | `BoardViewModel`, `ShellState`, `KeyRouter`, `EditorCommand`/`CommandContext`, `SelectionBarFacts/Layout`, `ShellPresentation`, `DesignProbeWorkspace`, `FindSimilarDialog`, `RecentDocuments` | Dialogs and bars: yes. **Navigator and file-pick routing: no** (3.2 items 1 to 4) |
| **Settings** | 5 pages: Libraries, Display, Projects, Editor, Suppliers | `LibrarySettingsModel`, `EditorSettings`, `DisplaySettings` | Yes, but through `@AppStorage` (section 4) |
| **Schematic** | Sheet canvas; Annotation; Image placement; Schematic output (PDF/print); Sheet Properties; Template picker; shared Properties modal | `SheetViewer`, `AnnotationDialog`, `SchematicOutputRequest`, `TemplateAccess` | Yes, except Sheet Properties (3.2 item 5) |
| **PCB** | 2D canvas, 3D canvas, layer rail, pick chooser, object Properties, Constraint Manager, Rule editor + Rule dialog + query pane with finder and function menu, rule check block, Layer Stack editor with cut-away, Add Layer, via section, outline table, Net Probe view, Fabrication output, View export | `PcbViewer`, `CanvasControls`, `PcbConstraintsModel`, `RuleDraft`, `RuleQueryText`, `StackupContent`, `StackupCutawayGeometry`, `LayerSet`, `PcbPropertiesDraft`, `ProbeFind`, `FabricationOutputRequest` | Mostly yes; the query pane least |
| **Library** | Library editor (edit bar, selection filter, grid settings), Footprint editor, SchLib component editor, 11 inspector controls (`InspectorKit.swift`), dimension diagram and scene preview, library settings | `LibraryViewer`, `LibraryPrimitiveDraft`, `FootprintDraft`, `SchLibComponentDraft`, `InspectorLayout`, `InspectorValues`, `GridPresets` | Yes; the 11 custom controls are real WinUI control work |
| **Catalog** | Catalog browser, DbLib home, record editor with preview, inspector, footprint check, part picker with filter and group popovers, supplier enrichment panel, supplier sync sheet | `CatalogViewModel`, `CatalogDraft`, `CatalogCloseCoordinator`, `DbLibNavigator`, `PartPicker` | Yes |
| **Project and outputs** | Project summary, Project Properties (parameters, ERC options), New Project, template browser with Rules/Stackups/Vias pages, project Find/Changes, Variant editor with part variants and parameter dialog, BOM editor with column picker, Output Job editor (rows, preview, folder tree, definition, full preview), output settings, output structure, Gerber layer selection | `OutputsModel`, `ProjectParametersDraft`, `ProjectTemplateViewModel`, `ProjectCreation`, variant state, `BomSelection`, `BomViewState`, `OutputStructurePage` | Yes |

Total (inference): about 14 document views or pages, about 40 modal dialogs, 5 settings pages, 1 menu bar, about 10 popovers and choosers, 2 GPU canvases. Roughly 16,000 lines of SwiftUI to re-express in WinUI.

Two shell-wide items that are easy to miss:

- **Icons.** Editor targets carry 84 distinct SF Symbol names as strings (command icons, object kind symbols, group symbols; `DocumentTab.swift:15` says "An SF Symbol or an `sw.` icon"), and the app uses 70 more as literals (168 sites). SF Symbols are licensed for Apple platforms only, so the Windows shell needs its own glyph for each name. The names can stay as the neutral key; the Windows shell maps them (Segoe Fluent Icons or own art).
- **Key shortcuts.** `KeyShortcut.Modifiers` is `command`, `shift`, `option`, `control` with `command` as the default (`SwiftiumEditor/Commands/CommandInfo.swift:47-56`). The Windows shell maps `command` to Ctrl; the one catalog entry that uses `.control` (and the canvas's Ctrl-M) then needs a decision. Small, but it is a table the owner should see once.

---

## 4. View-model observation

**How the SwiftUI app consumes Editor state (verified).** The shell owns the root model as `@State private var model: BoardViewModel` (`EditorShell.swift:23`) and passes objects down; 26 `@Bindable` uses; bodies read properties and Observation tracks them. Sheets are driven by optional model properties (`.sheet(item: $model.annotation)` and nine similar lines at `EditorShell.swift:103-120`). The Metal canvas relies on SwiftUI's representable update: `MetalBoardCanvas.swift:699` reads properties "so SwiftUI observation redraws on selection changes". `withObservationTracking` is not called anywhere in the repository (grep: zero).

**What the Editor targets depend on (verified).**

| Question | Answer |
|---|---|
| SwiftUI property wrappers in Editor state? | None. The five targets import only Foundation, Observation, Synchronization, CoreGraphics, `os` (enforced by `SourceBoundaryTests.swift:23-39`). No `Binding` (replaced by `ShellState` in E5). |
| Combine? | None in package or app. |
| `@MainActor`? | Yes: 37 of 38 observable classes, 176 `@MainActor` annotations in the Editor targets. All UI session state assumes the main actor. |
| `UserDefaults`? | Yes, as a second state channel. `EditorSettings.store` (`EditorSettings.swift:41`) is read directly by Editor code (`DisplaySettings.palette/theme/netNames` at `DisplaySettings.swift:7-9`, unit, grids, mask defaults, snap, recents, saved grants). These values are **not observable**: the SwiftUI views learn about changes through 31 `@AppStorage` properties (15 keys), which is SwiftUI + KVO. |
| Notifications? | One: `MemoryPressure.notification` (`BoardViewModel.swift:283`). |

**What a WinUI shell needs.**

1. **An observation bridge.** `withObservationTracking { read } onChange: { ... }` works without SwiftUI: it fires once, before the change, on the mutating thread, and must be re-armed. The shell needs one small helper ("re-run this closure on the UI thread whenever what it read changes", coalesced per frame) and uses it per control or per panel, the same granularity `ShellRegion` gives SwiftUI today. Swift 6.2's `Observations` async sequence does the same job if the chosen toolchain has it (toolchain). No Editor code changes for this.
2. **The main actor must be the WinUI UI thread.** All Editor state is `@MainActor`. On Windows the main actor runs on the main dispatch queue, which must be pumped by the WinUI message loop. This is the toolchain agent's topic; from my slice it is the number one integration risk, because without it nothing in the Editor targets can be called from a click handler.
3. **Presentation by state.** The optional `Identifiable` request properties on `BoardViewModel` (annotation, findSimilar, projectFind, schematicOutput, pcbNavigation, fabricationOutput, viewExport, projectProperties, projectCreation, probe, partPicker, variantParameters) are a good fit: observe, show a dialog when non-nil, set nil on close. No change needed.
4. **Settings need a change signal that is not `@AppStorage`.** Recommended, additive: an `@Observable` settings facade in `SwiftiumEditor` (one stored revision counter bumped by a `UserDefaults.didChangeNotification` observer, or typed properties that write through to the store). The SwiftUI app keeps `@AppStorage` untouched; the WinUI shell observes the facade. Without it the Windows shell would poll or miss changes to palette, theme, unit and mask defaults.
5. **Canvas redraw.** The WinUI canvas host cannot rely on a representable update pass; it uses the bridge in (1) on `CanvasControls` (selection revision, edit revision, highlight, layer view).

---

## 5. Shim design proposal

### 5.1 Principles

1. Swiftium-owned API, no Apple type in any signature that portable code sees. Allowed in signatures: Foundation values including `CGPoint`, `CGSize`, `CGRect`, `CGFloat`, `Data`, `URL`; Swiftium values (`ScenePoint`, `SceneBounds`, `SceneColor`, `SIMD4<Float>`). Not allowed: `CGPath`, `CGImage`, `CGColor`, `CGContext`, `CGAffineTransform`, `CGFont`, `CT*`, `NW*`, `Sec*`, `MTL*`.
2. Each shim lives in the lowest existing target that needs it, in `Apple/` and `Windows/` folders (2.3). I do not recommend one big platform target for everything: text needs `SceneText` (Derived), files belong in FileIO, the TDS channel in SQL. One tiny new bottom target is justified for what several unrelated targets share (digest, perf, image handle, matrix): call it `SwiftiumPlatform`.
3. Apple side = the existing code moved into the `Apple/` file, unchanged. Each move is verified by the existing tests (2,665 package tests at the last recorded run) and by the corpus output comparisons.
4. Import hygiene: `import CoreGraphics` in portable files becomes `#if canImport(CoreGraphics) import CoreGraphics #endif` (36 lines) or is dropped where Foundation suffices on both. `ImportRatchetTests` gets a per-platform allow-list so the ratchet also guards the Windows build.

### 5.2 The shim modules

| Shim | Owner target | Swiftium API (style) | Apple side | Windows side | Callers to touch |
|---|---|---|---|---|---|
| **PlatformDigest** | new `SwiftiumPlatform` (or reuse `SwiftiumSQL/SHA256Digest.swift` moved down) | `SHA256Hasher` struct: `update(Data)`, `finalize() -> Digest`; `static func hash(Data) -> Digest`; `Digest: Hashable, Sequence<UInt8>` (so `[SHA256.Digest: X]` keys and `.map { String(format:) }` keep working) | typealias to CryptoKit's `SHA256` (zero change in behaviour and speed) | swift-crypto (owner decision) or the existing pure-Swift digest | 10 files, 14 lines; mechanical |
| **PlatformPerf** | `SwiftiumPlatform` (move `Perf` down from `SwiftiumEditor/App/Perf.swift`) | exists already: `Perf.begin/event`, `Span.end` | `OSSignposter`, unchanged | DEBUG counters only | `DbLibNavigator.swift:57` (use `Perf`); import lines |
| **PlatformImage (handle)** | `SwiftiumPlatform` | `PlatformImage` (opaque, `Sendable`), `width`, `height`, `byteCount` | `typealias PlatformImage = CGImage` | a final class owning RGBA bytes (or wrapping a WIC/D2D bitmap) | 24 lines in 5 Editor files become a rename; hooks return it |
| **PlatformImageCodec** | `SwiftiumModel` (decode is called from Model and Derived) | `RasterDecoder.decode(Data, limits) throws -> DecodedRaster` (width, height, source size, RGBA `Data`, source type); `encodePNG` stays in Render | ImageIO body moved from `SchematicImageData.swift:11-27` and `SceneImage.swift:12-27`; same limits and refusals | WIC | 2 decode sites. `SchematicImageData`'s BMP assembly (`:28-37`) and `SceneImagePixels`' cache stay as they are |
| **PlatformText** | `SwiftiumDerived` (`Scene/Text/`) | Section 6: a `TextFace` handle, `TextLine` layout result (advance, ascent, descent, ink box, per-glyph positions, string-index offsets), glyph outlines as path elements, face metrics, line breaking, `isInstalled`, `familyNames` | the current CoreText code, moved | DirectWrite | Derived 6 files; Session 2 sites; Render keeps CoreText directly in its Apple backend |
| **Picking geometry** (not a platform shim: a portable implementation) | `SwiftiumDerived/Scene` | `SceneOutline` value (rings + fill rule, or analytic capsule/arc/pad) with `contains(point, tolerance)`, `intersects(rect)`, `bounds` | keep the `CGPath` implementation behind the same functions | pure Swift + the vendored Clipper2 | `Picking.swift`; 5 Editor callers; 1 Render caller (`CoreGraphicsPCBRenderer.swift:208`) |
| **PlatformFiles: access** | `SwiftiumFileIO` (exists) | `FileAccess` as today; add the neutral accessor | `SecurityScopedAccess`, unchanged | path-token implementation, `start` returns false | rename 73 call sites; fix 3 direct pairs in `ProjectSession.swift` |
| **PlatformFiles: durable ops** | `SwiftiumFileIO` | Internal to `SafeWrite`: `exclusiveRename`, `swap`, `lockJournal`, `fileIdentity`, `sync(file/directory)`, `isWritable`, `preserveMode`, `privateDirectory`; plus `openRegularFileNoFollow` for `ProjectCreation.swift:190` | the POSIX calls, moved out of the algorithm into `Apple/DurableOps.swift` | Win32 | `SafeWrite.swift` internals (about 40 lines move); 14 permission sites in Session should route through `isWritable`/`preserveMode` |
| **PlatformFiles: coordination** | `SwiftiumFileIO` (exists) | `SafeWrite.coordinateRead/Write` as today | `NSFileCoordinator`, unchanged | pass-through | none |
| **PlatformNet (TDS channel)** | `SwiftiumSQL` | The existing `TDSChannel` surface as a protocol: `connect()`, `rawRead(_:)`, `rawWrite(_:)`, `datagram()`, `startTLS(host:trust:)`, `sendLoginOnlyTLS`, `cancel()`, with deadlines (`TDSTransport.swift:148-322`) | the `NWConnection` + framer code, moved to `Apple/` | Winsock + SChannel. SChannel works on memory buffers, which fits "TLS records inside TDS packets" more directly than the Network framer does | `TDSDriver` constructs the channel at `:360`; one factory line. `SQLServerError.tls(status)` carries an `OSStatus`: make it a neutral code + text |
| **PlatformSecrets** | `SwiftiumSession/Suppliers` (exists) | `SupplierCredentialStore` as today (`SupplierCredentials.swift:34`) | `KeychainSupplierCredentialStore`, unchanged | Credential Manager or DPAPI file | the default store's construction site |
| **PlatformHTTP** | none needed | `SupplierTransport` exists (`SupplierClient.swift:137`) | `URLSession` | `URLSession` from `FoundationNetworking` | 3 conditional imports |
| **PlatformPrefs** | none needed for storage | `UserDefaults` on both; add the observable facade of section 4 | unchanged | Foundation's `UserDefaults` | additive |
| **Compression** | `AltiumFormats` | `inflateZlib(Data, limit:)` through `SwiftiumZlib`; `decodeLZ4Raw(Data, limit:)` | may keep Apple `Compression` in `Apple/`, or use the same portable code on both | portable code | 2 files |
| **Matrix** | `SwiftiumPlatform` or `SwiftiumDerived` | `Matrix4` (Double) and a quaternion-to-matrix function | typealias to `simd_double4x4` | own 60-line struct | `PCB3DModel.swift`, `STEPModelLoader.swift`; Render converts at its edge |
| **XML** | none | conditional `import FoundationXML` | n/a | n/a | 4 files |
| **PlatformGPU** | renderer agent | The Render target stays Apple; a sibling Windows render target consumes the same `PCBScene`/`PCB3DScene` values | | | Editor's opaque slots already allow this |
| **Platform2D / PDF** | renderer agent | Session-side contract exists: `OutputJobRun.PDFRenderer`; Editor-side hooks exist (3.3) | CoreGraphics | Direct2D/WIC and a PDF writer | none in my slice |

C libraries (not shims): vendor zlib and SQLite sources for Windows inside `SwiftiumZlib` and `SwiftiumSQLite` (conditional in `Package.swift`), OCCT last.

### 5.3 Where the port forces a real contract change (not additive)

| ID | Change | Why it cannot be additive | Blast radius |
|---|---|---|---|
| **A** | **CoreText types leave Derived's public API.** `SceneText.coreTextFont(pixelHeight:) -> CTFont`, `coreTextLine(pixelHeight:) -> CTLine`, `anchorOffset(_: CTLine)` are `public` (`SceneTextLayout.swift:109-144`) and are called from Derived (4 files), Render (4 files) and nowhere else | Portable Derived code cannot mention `CTFont`. The three functions move to an Apple-only extension file that Render's Apple backend keeps using; Derived's own callers switch to `PlatformText` | **M-L.** Derived: `SceneTextLayout.swift` (reorganised, about 200 lines touched), `SchematicTextFrame.swift`, `SchematicOverbar.swift`, `PCBNetLabels.swift`, `PCBSceneBuilder.swift:391-406`. Render: unchanged on Apple. Output must stay byte-identical on Apple: the Gerber and scene tests are the guard |
| **B** | **`CGPath` leaves picking and Editor highlights.** `SceneHit.padPath` and `SceneHit.outline` return `CGPath` publicly (`Picking.swift:59,82`); `CanvasControls.highlight` is `CGPath?` (`CanvasControls.swift:145`) | No `CGPath` on Windows, and Editor targets must compile there | **M.** Derived `Picking.swift` (about 60 lines); Editor: `CanvasControls.swift:145`, `CanvasCamera.swift:66`, `PcbViewer.swift:405-406,790-794`, `SheetViewer.swift:60,442,545-548`, `LibraryViewer.swift:70,445,475,561`, `StackupCutawayGeometry.swift:276`; app `MetalBoardCanvas.swift` (reads `highlight`), `StackupCutaway.swift` (draws the path); Render `CoreGraphicsPCBRenderer.swift:208`. The wiki already planned this ("highlights become semantic contours", E3) |
| **C** | **`CGImage` leaves Editor state.** | Editor targets must compile on Windows | **S.** With `typealias PlatformImage = CGImage` on Apple it is a rename in 5 Editor files and no change in the app or Render |
| **D** | **Two-way OS switches in Editor become traits.** 12 sites (1.3) | The `#else` branch means "iPad" today | **S.** 6 files; add `EditorPlatform.input` (pointer/touch) and `.lifecycle` (desktop/single-window), or simply `#if os(macOS) \|\| os(Windows)` where the Mac behaviour is the desktop behaviour |
| **E** | **Command catalog is Mac-shaped.** Modifier names and default (`CommandInfo.swift:47-56`), "Show in Finder" title (`CommandCatalog.swift:215`), SF Symbol icon names (84 in Editor targets) | The Windows shell must map all three; the catalog data itself can stay | **S** in the package (one mapping table per shell, a third title), **M** in the Windows shell (154 icons to draw or map) |
| **F** | **`SQLServerError.tls(OSStatus)`** and other Apple error payloads surfacing in public errors | An `OSStatus` has no meaning on Windows | **S.** SQL target only |
| **G** | **`UndoManager` in a hook signature** (`EditorCommand.swift:749`) | Only if Windows Foundation lacks it (toolchain) | **S** |

Everything else in 5.2 is additive: new files beside moved code, no signature change for existing callers.

---

## 6. Text

### 6.1 Where CoreText decides geometry (verified)

All of it flows through `SceneText` in `SwiftiumDerived/Scene/SceneTextLayout.swift`.

| Function | Lines | CoreText/CG calls | Who depends on the result |
|---|---|---|---|
| `graphicsFont(_:)` | 47-53 | `CGDataProvider`, `CGFont(provider)` from embedded font bytes | every embedded-font text |
| `windowsCell(_:)` | 55-63 | `CTFontCopyTable` (OS/2 `usWinAscent + usWinDescent`), `CTFontGetUnitsPerEm` | text height scaling to Altium's cell |
| `coreTextFont(pixelHeight:)` | 110-126 | `CTFontCreateWithGraphicsFont`, `CTFontCreateWithName`, `CTFontCreateCopyWithSymbolicTraits` (bold/italic), ascent/descent, `CTFontCreateCopyWithAttributes` | everything below; Render |
| `coreTextLine(pixelHeight:)` | 128-135 | `CTLineCreateWithAttributedString`, kerning off switch, underline attribute | everything below; Render |
| `anchorOffset(_:)` | 138-144 | `CTLineGetTypographicBounds` | justification in all renderers and outlines |
| `framedLines(...)` | 149-282 | `CTFontGetCapHeight`, `CTFontGetBoundingBox`; through `frameInkBox` | PCB text frames: wrapping, row placement, and the **fabrication refusal** when layout is not evidenced |
| `inkBox()`, `frameInkBox()`, `inkLeftAligned()` | 285-309, 352-357 | `CTLineGetImageBounds`, `CTLineGetGlyphRuns`, `CTRunGetGlyphs/Positions`, `CTFontCreatePathForGlyph`, `CGPath.flattened`, `boundingBoxOfPath` | PCB TrueType placement (`PCBSceneBuilder.swift:431-436`), inverted text boxes, `PcbQueries.swift:138` |
| `canRender`, `hasEmbeddedCellMetrics`, `usesOnlyEmbeddedFace`, `isInstalled(font:)` | 311-328 | `CTFontCopyGraphicsFont`, `CFEqual`, name copies | font substitution warnings and fabrication checks (`PCBSceneBuilder.swift:391-406`) |
| `outlineGlyphs(...)`, `outlinePolygons`, `glyphPolygons`, `outlineMesh`, `limitedOutlineMesh`, `knockout` | 332-477, 511-513 | glyph runs, `CTFontCreatePathForGlyph`, `CGPath.flattened(threshold:)`, `applyWithBlock`, `CTFontGetBoundingRectsForGlyphs` | **Gerber** (`GerberWriter.swift:157-170`), DRC (`PcbRuleCheck.swift:684`), copper connectivity (`PCBCopperConnectivity.swift:253`), 3D silk (`PCB3DStack.swift:378`), inverted-text knockouts, the Metal renderer's large-text meshes (`MetalPCBRenderer.swift:936`) |
| `underlinePolygon` | 432-448 | `CTFontGetUnderlinePosition/Thickness` | underline ink |
| `hitBounds()`, `hitPath()`, `hasHitInk()` | 480-528 | `CTLineGetImageBounds`; builds a `CGPath` from the outline polygons | picking (`Picking.swift:99,195`) |

Other Derived sites: `Schematic/SchematicTextFrame.swift:22-39` (line height from ascent+descent; line breaking with `CTTypesetterSuggestLineBreak`), `Schematic/SchematicOverbar.swift:26-40` (`CTLineGetOffsetForStringIndex`, cap height), `PCB/PCBNetLabels.swift:41` (advance width for on-canvas net names, Helvetica). Session: `Library/LibraryProperties.swift:993` (`CTFontManagerCopyAvailableFontFamilyNames`).

**Not CoreText at all (verified):** PCB stroke text. `SwiftiumDerived/Scene/StrokeFont.swift` imports only Foundation (`:1`), loads the three stroke fonts (Hershey glyphs) from the bundled `Resources/StrokeFonts.json` (`:18`), and `strokeLayout`, `strokePolylines`, `strokeInkBox`, `strokeInkPolygons` (`:90-136`) are plain Swift. The scene builder emits stroke text as round-pen tracks (`GerberWriter.swift:162` comment).

### 6.2 What is cached (verified)

| Cache | Where | Key | Holds |
|---|---|---|---|
| `textHitBounds` | `SceneTextLayout.swift:12` | `SceneText` | bounds, 1 MiB LRU |
| `textHitEmpty` | `:13` | `SceneText` | Bool, 1 MiB LRU |
| `textHitPaths` | `:14` | `SceneText` | `CGPath`, 8 MiB LRU |
| `embeddedGraphicsFonts` | `:45` | `PCBEmbeddedFont` (the font bytes) | `CGFont` + evidenced-face tag from the SHA-256 of the bytes (`:20-35,42`), 16 MiB LRU |
| installed-font lookups | `PCBSceneBuilder.swift:391-392` | font name | Bool, per scene build |
| net label widths | `PCBNetLabels.swift:36-44` | string | width, per call |
| Renderer side | Render `MetalGlyphAtlas.swift` (glyph atlas keyed by `CTFont` + glyph), outline meshes in `MetalPCBRenderer` | | renderer agent's slice |

Nothing caches a `CTFont` or `CTLine`: both are rebuilt per call. The seam can therefore be stateless; the Apple implementation keeps its two native caches (`CGFont`, hit `CGPath`), the portable hit cache can hold rings instead.

### 6.3 Whose data are the fonts?

- **Stroke fonts**: Swiftium's bundled data and Swiftium's code. Identical on every platform by construction.
- **Embedded TrueType/OpenType fonts**: the bytes come from the PcbDoc (`PCBEmbeddedFont.data`), so the font is the same on both platforms. But Swiftium does **not** parse it: CoreText does (outlines, `cmap`, `hmtx`, kerning, OS/2). Swiftium reads only one table itself (OS/2, at `:55-63`), and even that through `CTFontCopyTable`.
- **Installed fonts by name** (schematic text; PCB TrueType text without an embedded face; "Helvetica" for screen-only labels at `:112`): the operating system's fonts. A Windows machine has Arial and Times New Roman (Altium's own platform), not Helvetica; a Mac substitutes the other way round today.

### 6.4 What "same output on Windows" would require

For the same font bytes, a glyph outline's control points and the design-unit advance widths are font data, so DirectWrite returns the same values as CoreText. The differences come from everything around them:

1. **Flattening.** `CGPath.flattened(threshold:)` (`:302,396`) decides the polygon vertices that go to Gerber. Direct2D's flattening picks different points for the same tolerance. Same curves, different vertices, within the tolerance (`height/2000`). Making both platforms equal would need Swiftium's own flattener on both, which changes Apple's vertices too: that conflicts with "Apple unchanged" and is not worth it.
2. **Shaping.** `CTLine` applies kerning (unless switched off at `:133`), default ligatures and fallback fonts. DirectWrite has its own shaper. For plain Latin text in one face the advances should agree to rounding; for ligatures, complex scripts and fallback (a glyph missing from the face) they can differ. The code already treats fallback as a reportable condition (`usesOnlyEmbeddedFace`, `:316-322`).
3. **Synthesised styles.** `CTFontCreateCopyWithSymbolicTraits` (`:118`) picks a real bold/italic face or none. DirectWrite resolves styles differently and can synthesise them.
4. **Metrics.** Ascent, descent, cap height, underline position, font bounding box come from font tables on both, but each API rounds and chooses between `hhea`/OS/2 values in its own way. `windowsCell` reads the OS/2 values itself, which is the robust way; the same could be done for ascent/descent.
5. **Ink bounds.** `CTLineGetImageBounds` versus DirectWrite's ink box; `frameInkBox` already prefers real path bounds (`:292-309`), which transfers.
6. **Line breaking.** `CTTypesetterSuggestLineBreak` (`SchematicTextFrame.swift:39`) versus DirectWrite's breaker: same Unicode rules in principle, different in edge cases.
7. **The evidence gates stay valid.** `framedLines` only claims an exact frame for font files whose SHA-256 is listed (`:20-35`) and for listed layouts. Those gates are about the font bytes and the layout rules, not about CoreText, so they keep protecting fabrication output on Windows. What must be re-proved on Windows is that the numbers feeding them (ink boxes, cap height) match: the existing fabrication tests and the corpus Gerber comparison are that proof.

A third option exists: one own engine on both platforms (FreeType + HarfBuzz, or an own TrueType reader). It would give identical text everywhere, but it changes Apple's output and adds dependencies. It contradicts the owner's rule and I do not recommend it.

### 6.5 Recommended seam

In `SwiftiumDerived/Scene/Text/`, three small value-level pieces, stateless, `Sendable`:

- `TextFace`: an opaque handle made from `(family name, bold, italic, size)` or from `(embedded font bytes, size)`. Queries: `ascent`, `descent`, `capHeight`, `boundingBox`, `underlinePosition/Thickness`, `windowsCell`, `resolvedName`, `isEmbeddedFace`.
- `TextLine`: the layout of one string in one face with `kerning` and `underline` flags. Results: `advance`, `ascent`, `descent`, `inkBounds`, `offset(forUTF16Index:)`, `usesOnlyRequestedFace`, and `glyphs`: for each glyph its position and its outline as path elements (move, line, quad, cubic, close) or "no outline" with ink bounds.
- Free functions: `suggestLineBreak(text, face, startUTF16, width) -> count`, `isInstalled(family)`, `installedFamilies()`, `flatten(outline, tolerance)`.

`SceneTextLayout.swift` keeps all of Swiftium's own logic (frame rules, justification, evidence gates, budgets, mirroring and rotation, contour grouping, knockouts, caches) and calls these. The Apple file holds today's CoreText lines, including `CGPath.flattened`, so Apple output does not change. The three public CoreText functions stay, Apple-only, for Render's Apple backend (contract change A).

### 6.6 The honest claim

- **Identical on Windows:** stroke-font text everywhere (display, picking, DRC, Gerber, 3D); all text content and parameter resolution; frame and justification rules.
- **Same font, near-identical geometry:** text in an embedded font. Same outlines and advances from the same bytes; flattened vertices differ within the chord tolerance; edge cases in kerning or fallback are reported, as today.
- **May differ visibly:** text in a font named but not embedded, when the two machines do not have the same font file (schematic sheets especially; Helvetica versus Arial for labels), and schematic text-frame wrapping.
- This matches the owner's existing rule ("font, advance and number-format differences are accepted when the viewer shows exactly what is exported; wrong content is a bug"): on each platform, viewer, picking and export share one engine, so viewer equals export on Windows too. A Mac and a PC may produce slightly different Gerber text polygons for TrueType text; they will not produce different stroke text.

---

## 7. Verdict

### 7.1 Required architectural changes outside the renderer, in order

Each step leaves the Apple build green and unchanged in behaviour; the existing package tests gate every step.

1. **Fix the seam pattern (small, first).** Neutral accessor for `FileAccess` and rename the 73 call sites; route the three direct pairs in `ProjectSession.swift:912,920,1115` through it; write the pattern down in `architecture.md`.
2. **Create the bottom `SwiftiumPlatform` target**: digest, `Perf`, image handle, matrix. Replace the 14 CryptoKit lines and the `os` imports. Editor targets then import no Apple-only module except CoreGraphics for value types.
3. **Editor targets compile without Apple types**: image handle rename (C), highlight and picking outline (B), OS switches to traits (D), conditional CoreGraphics imports.
4. **Text seam in Derived (A)**, the largest single piece of work. Then the image codec in Model/Derived.
5. **Formats and Session leftovers**: zlib/LZ4 decode through own code, `FoundationXML`/`FoundationNetworking` imports, credential store selection, git lookup, `SQLServerError` payload.
6. **FileIO durable ops** split into `Apple/` and algorithm; then the TDS channel protocol in SQL.
7. **Windows lane (K6)**: vendored zlib/SQLite, `Package.swift` conditionals (no Render at first; OCCT needs a Windows stub or build), per-platform import ratchet, run the package tests on Windows. Only now write the Windows bodies, target by target, bottom up, each proven by the tests of its target: Platform, FileIO, Container, Model, Formats, Derived (text last), SQL, Session, Editor targets.
8. **Move the shell logic of 3.2 into Editor targets** (file-pick router, navigator row model, start sequence, naming flows, Sheet Properties draft, letter popups), and add the observable settings facade. This can run in parallel with steps 2 to 7 because it only touches the app and Editor targets, and it also thins the SwiftUI app.
9. Then the WinUI shell and the Windows renderer (other agents' slices), and OCCT for Windows last.

### 7.2 What is already right

- **The layering.** App, Editor, Session, Derived, Formats, Model with enforced imports (`ImportRatchetTests`, `SourceBoundaryTests`). The app never imports Formats; Editor never imports SwiftUI, Render or Metal. This is the structure a second shell needs, and it is tested.
- **Editor state is shell-neutral in kind**: Observation only, no Combine, no SwiftUI wrappers, dialogs driven by optional request values, commands as data (`CommandCatalog`) plus closures, a neutral key router.
- **Scenes are plain values** (`PCBScene`, `SceneText`, `ScenePoint`, `SceneColor`), so a D3D renderer consumes the same input as Metal. The PDF and thumbnail contracts are already callbacks with neutral inputs.
- **C dependencies sit behind C headers**, with no Swift C++ interop mode. OCCT is required in the build.
- **Risky services already have a home**: one `SafeWrite`, one `FileAccess`, `NSFileCoordinator` isolated, `SupplierTransport` and `SupplierCredentialStore` as protocols, SQL with its own SHA-256 and no project dependency.
- **A large test oracle** that runs without the simulator: the stage 2 work moved the state tests to `swift test`.

### 7.3 Top risks

| # | Risk | Kind |
|---|---|---|
| R1 | **Main actor on the WinUI thread.** All 37 observable Editor classes are `@MainActor`. If the Windows toolchain cannot run the main actor on the UI thread cleanly, the Editor targets are unusable from the shell | Toolchain; to be answered before anything else |
| R2 | **Text geometry.** DirectWrite versus CoreText for TrueType text reaches Gerber, DRC and connectivity. Mitigation: the seam of 6.5, the evidence gates, and stating the claim of 6.6 up front | Verified exposure, inferred outcome |
| R3 | **Paths.** 950+ `.path` uses and about 70 slash-based comparisons, several of them containment (security) checks. Drive letters, UNC, case-insensitivity and the shape of `URL.path` on Windows need the test lane early. Session identity (`DocumentStore` canonical paths) depends on it | Verified exposure, toolchain behaviour unknown |
| R4 | **Save durability.** `renamex_np` swap/exclusive, `O_EXLOCK` journal lock, directory `fsync`, inode identity and POSIX mode bits have no one-to-one Windows equivalent (open files cannot be replaced by default; antivirus and indexers hold handles). The wiki already says not to assume equal guarantees | Verified exposure |
| R5 | **Hidden Apple imports.** On Apple, `import Foundation` also exposes CoreGraphics and Darwin, so the import ratchet cannot see every use. Only a real Windows compile finds the rest. Start the lane early, with empty bodies | Inference |
| R6 | **Foundation gaps** to confirm: `UserDefaults` storage, `UndoManager`, `NotificationCenter.notifications`, code-page string encodings, `FileManager` attribute keys, `Bundle.module` resources | Toolchain |
| R7 | **Shell size.** About 16,000 lines of SwiftUI views, 40 dialogs, 42 tables, 11 custom inspector controls, 154 icons to replace, 746 accessibility lines to re-do. This is the bulk of the port and no shim reduces it; step 8 reduces the part that is logic | Verified counts |
| R8 | **New dependencies and notices** (owner decisions): swift-crypto or the own digest, vendored zlib and SQLite, OCCT for Windows, possibly an LZ4 decoder | Process |
| R9 | **TLS for SQL Server.** The TDS login handshake is unusual; the Apple version needed a custom framer. The Windows version is new security code with certificate pinning (`TDSTransport.swift:298-312`) and needs its own tests against a real server | Verified exposure |

### 7.4 Facts versus inference in this report

- **Verified here:** every count, file list and `path:line` in sections 1 to 6; the stage 3 status; the three direct security-scope pairs left in Session; that no code calls `withObservationTracking`; that stroke text is pure Swift; that `Package.swift` sets no C++ interop mode.
- **Toolchain statements, not verified here:** everything in the "Windows status" column of 1.2, the main-actor question, the behaviour of `URL.path`, `UserDefaults`, `UndoManager`, `FoundationXML`/`FoundationNetworking` on Windows.
- **Inference:** the split of the app's lines into views and logic, the "400 to 600 Apple call-site lines" figure, blast radius grades, the DirectWrite outcome for text, and the ordering in 7.1.
