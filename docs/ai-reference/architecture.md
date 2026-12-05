# Architecture: where a feature belongs

Scope: module dependencies and boundaries, the read, edit and scene pipelines, and where new code goes.

Dependency authority: [`SwiftiumKit/Package.swift`](../../SwiftiumKit/Package.swift); app linkage in
[`Swiftium.xcodeproj/project.pbxproj`](../../Swiftium.xcodeproj/project.pbxproj).
[Feature contracts](README.md#features) own supported subsets, refusals and checks. macOS 15 / iOS-iPadOS 18, Apple silicon; no Windows/Linux portability claim.
Toolchain: swift-tools-version 6.0 (`SwiftiumKit/Package.swift`), `SWIFT_VERSION = 6.0`, `MACOSX_DEPLOYMENT_TARGET = 15.0`, `IPHONEOS_DEPLOYMENT_TARGET = 18.0`, project last upgraded for Xcode 27 (`LastUpgradeCheck = 2700`, `objectVersion = 90`). Signing is automatic with the team set on the app target; the Mac app target has `ENABLE_APP_SANDBOX = NO`. No DocC catalog or generated API reference exists; the AI doc and the dev manual are the references.

## Modules and boundaries

The `SwiftiumKit` product packages every core and Editor target; the App links it once.

Edges (`X > Y` = X depends on Y): App > SwiftiumKit (links once); EditorWorkspace > EditorLibrary, EditorSchematic, EditorPCB > SwiftiumEditor > Model, Derived, Session; AltiumFormats > Model, AltiumContainer, Zlib, SQLite, FileIO; Derived > Model, Geometry, Earcut, Clipper; Render > Model, Derived; Session > Model, Formats, Container, Derived, FileIO, SQL; STEP > Model, Derived, OCCT; CLI `swiftium` > Session, Formats, Derived, Render, STEP, Bench; SwiftiumPreview > Formats, Derived, Render, used by the Quick Look extensions.

Quick Look pages (`QuickLookPages`): no fixed widths, CSS grid `repeat(auto-fill,minmax(200px,1fr))`, square images (480 px; a lone item 1200 px at `100vh`); panel 1200x900; light only.

Fixture dependencies do not authorize production edges; hosted tests never use a second combined product.

Import ratchet: `SwiftiumSessionTests/ImportRatchetTests.swift` lists each package source target's imports and fails when one is added (adding needs an owner-approved edit; custom-path targets are listed by hand). `SourceBoundaryTests` bars the five `Sources/SwiftiumEditor*` targets from SwiftUI, AppKit, UIKit, Metal, MetalKit, QuartzCore, AltiumFormats, Render, and checks the CLI imports none of them.

| Boundary | Contract |
|---|---|
| App → Formats | **Forbidden import** (recursive `SourceBoundaryTests.swift` checks imports/re-exports). Use Session queries/actions. |
| Derived → Formats | **Forbidden**; Derived consumes Model values, Geometry, Earcut, Clipper. |
| Geometry | `Sources/SwiftiumGeometry/Shape.swift`: exact tick kernel (`P64`, `Shape`, `relation`, `closest`); leaf with **no imports**, knows no rule or tolerance. Fed by Derived adapters (`PcbRuleCheck.Outline`/`gap`, `PCBManufacturingConnectivity.touches`). [pcb-drc](features/pcb-drc.md#kernel-swiftiumgeometry). |
| Render | Project deps **only Model and Derived**. |
| Session / FileIO | Session orchestrates documents, versions, control, queries, writes. `SwiftiumFileIO` holds the one `SafeWrite` and `FileAccess`; Session re-exports it. `SwiftiumFileIO/Apple/SecurityScopedAccess.swift` is the only package code calling native security-scope/bookmark APIs; `SecurityScopes` (Editor) adds lease accounting. App `RecoveryView` and view-only importer scopes still call native APIs. |
| SQL | Independent MS-TDS 7.4 client (reads, and typed writes checked against a prior image) (Foundation/Network/Security only); Session's Catalog integrates it. [SQL contract](references/sql-client.md). |
| STEP / OCCT | STEP reads give tessellated display meshes, not editable CAD; the one writer is `SwiftiumSTEP` `STEPModelLoader.writeBoard` (whole-board AP214 assembly, CLI `pcb export-step`, the OutJob ExportSTEP output through the injected `OutputJobRun.STEPWriter`, as the PDF renderer, so Session never links SwiftiumSTEP). Use the approved binary; never inspect OCCT implementation. OCCT is required: `Package.swift` always links the binary target and stops with the `tools/build_occt.py` message when `Vendor/SwiftiumOCCT.xcframework` is missing. |
| Editor targets | Human-UI session state (drafts, presentation, interaction), not document facts. `SwiftiumEditor` holds settings/drafts, `CommandInfo`/`CommandCatalog`/`KeyShortcut`, `KeyRouter`, `SecurityScopes`, `Perf`, `DocumentTab`, `DisplaySettings`, `NetStyle`, `objectKindSymbol`, and `Editing/` types (`CanvasEditor`, `GridPresets`, `InspectorLayout`, `InspectorValues.swift`, `PropertyPreview`). Library/Schematic/PCB depend on `SwiftiumEditor` only; Workspace on all four. What the CLI should answer goes to Derived/Session with a CLI command. Moved types are `public` with explicit `public init`. [editor-targets](features/editor-targets.md). |
| Editor canvas base | `SwiftiumEditor/Canvas/`: `CanvasControls`, `CanvasPointer`, `PreviewRunner`, `SelectionOverlay`, `PickChoice`/`PickThumbnails`, UI-free `Board3DBuild`, `EditQueue` (one canvas's edits in order; `closed` refuses, `drain()` waits, `close()` also cancels the last; every editor uses it). Apple-only parts stay app adapters beside `MetalBoardCanvas`; hooks installed once in `SwiftiumApp.init`: `Board3DBuild.installLoader()`, `DisplaySettings.installAccent()`, `PcbViewer.installThumbnails()` (without them: "no 3D loader", Altium-green accent, no pick thumbnails). `PcbConstraintsModel`, `PcbViewer`, `BoardLoad` are in `SwiftiumEditorPCB`. |
| Editor library, schematic, catalog | `LibraryViewer`, `LibraryItemClipboard`, `LibrarySettingsModel` in `SwiftiumEditorLibrary`; `SheetViewer` in `SwiftiumEditorSchematic`; `CatalogViewModel`, `CatalogPreviewViewer`, `CatalogCloseCoordinator`, `DbLibNavigator.swift` in `SwiftiumEditorLibrary/Catalog`; catalog views stay in the app. |
| Editor workspace | `BoardViewModel`, `EditorCommand`/`CommandContext`, `OutputsModel`, `PartPicker`, `RecentDocuments`, `DesignProbeWorkspace`, `ShellState`. App hooks installed once in `SwiftiumApp.init`: `CatalogWindows.install()`, `BoardViewModel.installProbeTiles()`, `OutputsModel.installRenderers()`, `EditorCommand.installPlatform()` (without them a package test has no window or renderer). Recovery task and debug hooks (`Workspace/BoardViewModel+Debug.swift`) stay in the app. [editor-targets](features/editor-targets.md#app-adapters). |
| Existing debt | Model image conversion uses CoreGraphics/ImageIO; Session exposes some Formats types. Do not expand either. |

Parse/build/prepare off the main actor; publish immutable results to UI. A new dependency needs an owner decision. Approved shipped dependencies: system zlib and SQLite, Earcut (ISC), Clipper2 2.0.1 (BSL-1.0), OCCT 7.9.2 (LGPL with exception); keep their notices, build and relink materials ([file I/O](features/file-io-and-formats.md)). Swiftium is MPL-2.0 with a DCO (root `LICENSE`, `CONTRIBUTING.md`: new files carry the MPL notice); every dependency is listed in root `THIRD-PARTY-NOTICES.md` and the app's `Swiftium/Resources/ThirdPartyNotices.txt`.

## Bytes, display and outputs

Session owns opening and versioned derived caches; App and CLI are clients.

Flow: bytes → FileIO read + grants → AltiumContainer → Formats cut/decode/link (keeping original streams and opaque bytes) → Model → Session versions + `ProjectSession` → Derived (connectivity, compiled project, `PCBScene`/`SheetScene`) → Render → screen, CLI image/PDF. Every write ends in `SafeWrite` (stage, verify, publish).

| Path | Entry points (under `SwiftiumKit/Sources/`) |
|---|---|
| PCB read | `AltiumFormats/PCB/{PcbDocument,PcbRecordCut,PcbImport}.swift` fills `SwiftiumModel/PCB/Board.swift`, keeping source ranges/diagnostics. |
| Scene publication | `SwiftiumSession/Project/ProjectSession.swift` (`sheetScene`, `pcbScene`, `snapshot`); `Documents/DocumentSession.swift`. |
| Fabrication | `Project/FabricationOutput.swift` → `AltiumFormats/PCB/PCBFabrication.swift` (validation) → `SwiftiumDerived/PCB/PCBFabrication.swift` → `GerberWriter.swift`. |
| BOM/netlist | `Project/ProjectOutputs.swift`; `Project/OutputJobRun.swift` picks formats and publishes. |
| PDF | `Project/SchematicOutput.swift`; `OutputJobRun.PDFRenderer` is injected by `OutputsModel` or `SwiftiumKit/Sources/swiftium/OutJobCommands.swift`. Session does not depend on Render. |

Exports freeze current session values (including unsaved edits) and are separate files; preserving writes keep opaque bytes and refuse unsafe changes. Fabrication refuses only what a file cannot hold (import errors, invalid name/origin, missing outline, unencodable coordinates, corrupt source); a scene issue becomes a warning. See [outputs](features/outjob-and-outputs.md), [PCB viewing](features/pcb-viewing.md).

## Edit transaction and authority

Flow: `DocumentStore` (canonical document + grants) → one `EditingSession`/`DocumentSession` controller; `ControlAuthority` admits the local user or one `ControlLease` (headless CLI). A gesture/Properties draft captures a base version and previews on a private fork with isolated IDs (cancel = no history change). Accept = one shared session action: prepare off actor, recheck version/authority/cancellation at publication; refusal keeps a recoverable draft; success publishes one immutable version + one undo entry, then a generation-checked derived rebuild (old scene stays visible) and a debounced private `RecoveryStore` snapshot. Save: reauthorize, check destination/disk conflicts, `EditingArchive.savedData` → Formats preserving writer + verification → SafeWrite.

Key files: `Documents/{DocumentStore,DocumentSession,EditingSession,RecoveryStore,PcbEditing}.swift` (`ControlAuthority`/`ControlLease` in `DocumentSession.swift`), `Schematic/{SheetPreview,SheetInteraction,SheetEditing}.swift`, `Library/LibraryInteraction.swift`, `AltiumFormats/PCB/PcbPreservingWriter.swift`. App-attached external control/MCP stays unavailable until banner/log/revoke/follow UI exists.

IDs are document-qualified; exact ticks/fractions are authoritative; previews consume no live IDs. Leases, closing reservations and destination grants survive suspension; recheck authorization at final publication, including save/rollback. Close drains queued edits before Save/Discard/Cancel. See [session/control](features/session-and-control.md), [GUI lifecycle](gui-handoff.md#close-access-and-recovery).

Limits: forced termination can lose the latest work. SafeWrite's file-only fallback uses a private backup/in-place overwrite; no universal filesystem CAS, disk watch, multi-document transaction or power-loss guarantee. Refusal and cancellation must preserve existing files/history.

## Board edits

- Every board tool produces one `BoardDelta` (changed rows, added rows with an optional template row, removed ids); preview, commit and every derived structure consume it, and ECO sync is one more producer.
- The board editor reuses the footprint editor's machinery (`TrackDrag`, `PlacementSequence`, private preview, one transaction per gesture) through its own controller in `SwiftiumEditorPCB` (`BoardEditController`).
- Commit runs a capability check built from the writer's own record encoders; the full writer and its verification run at save and in the background. A file is never written unless both pass.
- Online DRC runs at commit (optionally on a drag pause, latest wins, off the main actor); only the drag geometry is drawn every frame.

## PCB scene pipeline

Flow: Formats `PcbImport` → Model `Board`; with Session `PCBTextContext` and mask defaults → Derived `PCBSceneBuilder.build` (text via `TextResolver.resolveLines`, masks via `PCBSceneBuilder` (`PCBMaskResolver.swift`), `PCBPlaneArtwork` for fabrication negative-plane lands) → `PCBScene` (objects, layers, bounds, `SceneIssue`) → `PcbViewer`/`MetalBoardCanvas`, `PcbRuleCheck` (supported copper checks), `PCBFabrication` (warnings; refusal only for unwritable input).

Viewer and fabrication share the builder with different artwork/plane options. A file opens with its saved pour pieces; an edit that makes a pour stale repours it with Swiftium's own engine ([pcb-pour](features/pcb-pour.md)), and the viewer and fabrication outputs draw the pieces of the shown version. `PCBScene.swift` owns scene values, `PCBSceneBuilder.swift` primitive interpretation (`PCBMaskResolver.swift` extends it). `TextResolver` (`SwiftiumDerived/Schematic/`) also resolves PCB text. Missing parameters keep only the affected line with its warning; malformed/cyclic expressions stay blocking. Native mixed-line semantics are unqualified. Unknown query/DRC semantics are partial/not checked, never exact zero.

## Where to add X

Source under `SwiftiumKit/Sources/`, tests `<Module>Tests/` under `SwiftiumKit/Tests/`, app `Swiftium/` (hosted tests `SwiftiumTests/`). Extend existing entry points; update the records.

| Add | Change here | Check to add |
|---|---|---|
| Altium record | `AltiumFormats/{PCB,Schematic,Library,Project}/` decoder/cutter + preserving writer; Model value only for understood fields; format spec with confidence. | Generated-byte decode, malformed/truncated record, opaque-byte preservation. |
| PCB primitive behavior | `SwiftiumModel/PCB/` → `SwiftiumDerived/PCB/PCBSceneBuilder.swift`; Formats importer only for new bytes. | `PCBSceneTests`, picking/DRC, `GerberTests`. |
| Export | Shared `SwiftiumSession/Project/` query/runner; Derived serializer or Formats workbook writer; inject rendering callback; App dialog and CLI both call it. | `FabricationOutputTests` or `OutputJobRunTests` + CLI parity; failure/cancel publishes no partial set. |
| GUI panel | Views in `Swiftium/{Workspace,Schematic,PCB,Library,Catalog,Project}/`; UI-free state in the matching `SwiftiumEditor*` target; commands in `SwiftiumEditorWorkspace/Commands/EditorCommand.swift` (plumbing `Swiftium/App/EditorCommand.swift`), routing `Workspace/EditorShell.swift`; Session API first. Modals: ParalaXSwiftUI `ModalShell`/`modalSizing` (`ModalShell(icon:)` in `Workspace/SwiftiumIcon.swift`). PCB Properties `PCB/PcbObjectProperties.swift`, picks `PCB/PickChooser.swift`, Tab traversal `SwiftiumDerived/PCB/PCBCopperConnectivity.swift`. | Hosted `SwiftiumTests/` check; `SourceBoundaryTests`; booted iPad captures per AGENTS. |
| CLI command | `SwiftiumKit/Sources/swiftium/main.swift` + `*Commands.swift`; shared Session action, no parallel code. | `SwiftiumCLITests`: JSON parity, invalid/stale inputs, lease/refusal. |
| Rule kind | `AltiumFormats/PCB/PcbRules.swift`, Model `PcbRuleSchema{,Catalog}.swift`/`PcbStackRules.swift`, `PcbConstraintWriter.swift`; Derived `PcbQueryEvaluator.swift`/`PcbRuleCheck.swift` for supported semantics; App `PCB/RuleEditor.swift`. | `PcbRuleSchemaTests`, `PcbConstraintWriterTests`, `PcbRuleCheckTests`, `PcbConstraintsTests`; unmapped fields read-only, unevaluated kinds not checked. |

Model owns values; Derived computations; Session orchestration; app folders hold UI/adapters. Build/check commands: [AGENTS](../../AGENTS.md#build-and-test-commands).
