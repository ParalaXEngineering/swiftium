# Editor targets: UI session state, commands and app adapters

Scope: what the five `SwiftiumEditor*` package targets hold, the command data and canvas key router, the shell's
observation regions, and the hooks the app installs. Module rules: [architecture](../architecture.md).

## Targets

All five are in the `SwiftiumKit` product; the app imports the module it uses. Moved types are `public` with explicit
`public init`s where the app or hosted tests build them, keep their `@MainActor` isolation, and public value types
declare `Sendable` where needed (public types get no inferred conformance).

| Target | Depends on | Holds | Tests |
|---|---|---|---|
| `SwiftiumEditor` | Model, Derived, Session | `Workspace/` (`EditorSettings`, `TestSettings`, `DisplaySettings`, `DebugSelect`, `ReadableError` (`readableError`, the one error-text helper), `NetStyle`, `ObjectKindSymbol`, `ParameterPresentation`, `SimilarCriteriaPresentation`, `SelectionBarLayout`, `SelectionBarFacts`, `ShellPresentation`), `Editing/` (`CanvasEditor`, `LibraryPrimitiveDraft`, `InspectorLayout`, `InspectorValues`, `PropertyPreview`, `GridPresets`, `LibraryPlacementGuide.swift` (placement-guide extension)), `Canvas/` (`CanvasControls`, `CanvasPointer`, `PreviewRunner`, `SelectionOverlay`, `PickChoice`, `Board3DBuild`, `EditQueue`), `Commands/`, `App/Perf.swift` | `SwiftiumEditorTests` |
| `SwiftiumEditorLibrary` | `SwiftiumEditor` | `Library/` (`LibraryViewer`, `CanvasEditor.shapeKinds`/`pickKind`, `LibrarySettingsModel`, `LibraryItemClipboard`), `Catalog/` (`CatalogDraft`, `CatalogViewModel`, `CatalogPreviewViewer`, `CatalogCloseCoordinator`, `DbLibNavigator.swift`) | `SwiftiumEditorLibraryTests` |
| `SwiftiumEditorSchematic` | `SwiftiumEditor` | `SheetViewer`, `AnnotationDialog`, `TemplateAccess`, `SchematicOutputRequest` | `SwiftiumEditorSchematicTests` |
| `SwiftiumEditorPCB` | `SwiftiumEditor` | `PCB/`: `PcbViewer`, `BoardLoad`, `BoardEditController`, `PcbConstraintsModel` (`ShownRule`, `ConstraintDraft`), `PcbPropertiesDraft`/`PcbPropertiesRequest`, `StackupPage`, rule query text, finder, draft and dialog facts (`RuleDialogFacts`, `RuleDraft`), constraint, stackup, layer and impedance facts, cutaway geometry, drill table, `LayerSet`, canvas key tokens and click slop | `SwiftiumEditorPCBTests` |
| `SwiftiumEditorWorkspace` | the four above | `Workspace/` (`BoardViewModel`, `DesignProbeWorkspace`, `PCBComponentNavigation`, `RecentDocuments`, `FindSimilarDialog`, `ShellState`, `OwnedTasks`), `Commands/` (`EditorCommand`, `CommandContext`), `Project/` (`OutputsModel`, `OutputJobCreation`, `ProjectParametersDraft`, `ProjectTemplateViewModel`, variant editing, `ProjectCreation`, `ProjectFindDialog`, `BomSelection`, `BomViewState`, `BomAction`, `OutputStructurePage`), `Catalog/PartPicker`, `PCB/` (`ProbeFind`, `FabricationOutputRequest`), schematic output state | `SwiftiumEditorWorkspaceTests` |

- `BoardViewModel` (tabs, documents, close coordination, cross-selection, navigation, Net Probe state) keeps its
  name; its internal members are `public` (the app and the `@testable import SwiftiumApp` hosted tests use them).
  Cross-select lives in `BoardViewModel.crossSelections`, outside `projects`, so a PCB click that changes no highlight
  writes nothing the sidebar or the title read.
- `StackupCutawayGeometry` hit-tests on `CGPath` (`.winding`); the app draws the same path with `Path(cgPath)`.
- Judged presentation and kept in Editor: `ConstraintFacts`, `ConstraintsContent`, `StackupContent`, `RuleDialogFacts`,
  `RuleCheckFacts` (they word Session's `PcbConstraintView`/`PcbRuleCheck`, which have `constraints`/`drc` CLI
  commands). `RuleQueryText` validates only through Session's `PcbQuery`; `RuleDraft.rangeErrors` is a pre-OK check, the
  writer's `checkLimits` stays the authority.
- `ViaGroup` keeps its unprefixed name in Derived.
- Aliases kept for callers: `ImpedanceTable.Pass`/`ImpedanceFacts.Fit` = `PcbImpedanceDetail.Pass`
  (`.pass`/`.fail`/`.unknown`), `StackupEditor.Page` = `StackupPage`, `BomActions.Action` = `BomAction`,
  `SelectionBar.Display` and `EditorShell.DocumentKind` forward to the Editor facts.
- `SelectionBarFacts.Display` compacts a Part / Component (`LibraryProperties.compact`) but keeps its usable
  `ComponentLink n URL` fields so `ParameterPresentation` pairs them with their Description: the Links column shows the
  description (an unpaired URL its host or file name), never the raw key.

Facts moved down from the app pages, each with a CLI command:

| Fact | Home | CLI |
|---|---|---|
| Via types of a board (span, hole, pad, counts per net, back drill, aspect ratio, plane clearance; `ViaGroup`) | Derived `PCB/PcbDrills.swift` | `swiftium stackup drills <PcbDoc> [--json]` |
| Stack facts per layer (track counts, routed pairs, mirror, asymmetry, copper/plane/dielectric neighbours, profiles using a layer) | Derived `PCB/PcbStackFacts.swift` | `swiftium stackup layers <PcbDoc> [--json]` |
| Impedance pass/fail against a profile's tolerance, the saved solve result, rules a profile drives | Session `Documents/PcbImpedanceDetail.swift` (`Pass`, `PcbImpedanceEstimate.tolerance/pass/altiumPass/drivenRules`) | `swiftium impedance <PcbDoc> [--json]` |

## Commands and keys

Command data and the canvas key state machine are in `SwiftiumEditor/Commands/` (tests in
`SwiftiumEditorTests/Commands/`); what a command does is in `SwiftiumEditorWorkspace/Commands/`.

| Type | Holds |
|---|---|
| `CommandInfo` | One command's data: id, title, icon, `Section` (menu title and canvas letter), `KeyShortcut`, letter sequence, submenu, and the derived `accelerator`, `popup`, `submenuLetter`. `CommandInfo.icon(for: PlacementTool)` is the Place glyph beside the crosshair (`CanvasControls.show` calls it). |
| `KeyShortcut` | A menu key equivalent without SwiftUI (`Character`, `"\r"` for Return, and command/shift/option/control). The app maps it to `KeyboardShortcut` in one extension (`Swiftium/App/EditorCommand.swift`). |
| `CommandCatalog` | Every static table entry in table order, per section, with an id lookup (a dictionary built once); place tools as `PlaceCommand` (tool, schematic/sheet limits, info); factories for the generated entries: `arrange(SelectionArrangement)`, `recentOpen`/`recentRemove`, `gridStep(unit, value:, title:)` (the app formats the title from `GridPresets`). Cluster menus and the selection bar's More are built by the app with `CommandInfo`'s init. |
| `EditorCommand.LaunchIntent` | Window-launch commands (File > Open, recent, new library/project/sheet with no editor window) go through the one mailbox `EditorCommand.pendingLaunch` (last set wins); `EditorShell.startSession` takes it once. |
| `LetterSequence` | The letter popup state machine, generic over `CommandInfoProviding` (`CommandInfo` and the app's `EditorCommand` conform). |
| `KeyRouter` | `@MainActor @Observable`: owns the `LetterSequence`; `press(key, commands, at:, enabled:)` takes a neutral canvas key token and returns whether it was consumed (every key while a popup is open) and the command to run. It writes its state only when it changes, so a key that changes nothing does not invalidate observers. |

- App side: `EditorCommand` = `CommandInfo` + closures; table entries name their catalog id (`.init("open", isEnabled: ...)`,
  a missing id stops at `preconditionFailure`).
- `ShellState` (`@MainActor @Observable`) holds the Layer Stack page, the Constraint Manager's `ConstraintsState` and the
  window's `KeyRouter`; `CommandContext.shell` carries it. `CommandContext.stackSelection` reads and writes the Layer
  Stack tab's `PcbConstraintsModel` (`selectedLayer`, `selectLayer`); its readers also need `shell?.stackPage`, so a
  shell-less context has no stack rows. `view3D` is `Bool?` with `setView3D(_:)`.
- `EditorShell.canvasKey` only builds the context and runs the router's command. The NSEvent/UIKey to token conversion
  (`BoardCanvasView.canvasKey`) stays in the PCB canvas; `LetterPopup` and the `canvasKey`/`letterPopups`/`editorContext`
  environment keys are SwiftUI plumbing in the app, as is the debug `openSequence` replay.
- The menu bar's `CommandItems` and grid check read `EditorCommand.commands(in:)`, a per-section slice cached with the
  command tables (no `Perf` event); `commands.all` counts only shell and test lookups.
- `rotate`: available and enabled through `CanvasEditor.canRotate` (default `canChangeSelection`); a board answers it
  apart ([pcb-editing](pcb-editing.md) "Delete, Rotate, Copy, Cut and Paste on the edit queue").

## Shell observation regions

`EditorShell.body` (`Swiftium/Workspace/EditorShell.swift`) holds only the split view, the sheets, alerts and importer,
the focused command context and the rare-state `onChange`/`task` modifiers. Every region that reads per-action state is
its own small view, so Observation charges its reads to that view: `ShellRegion` (a body running a view-builder closure:
the sidebar list, the detail column, the main area with its environment and `onChange` modifiers, the error strip, the
selection bar, the Mac `CatalogWindowBridge`), `ShellToolbar` (the same for `ToolbarContent`), `ShellTitle`,
`ShellPickerSheets` and `ShellTabStrip` (the tab chips with their own hover state).

## Library preview and scene keys

- `LibraryViewer.updatePreview()` skips a call whose key (draft identity, `LibraryPrimitiveDraft.edits`, document
  version, part, display mode, theme, solder and paste mask defaults) equals the last built one; `redraw(pcb:)` also
  calls it after rebuilding the scene for a matching Settings change.
- `LibraryPrimitiveDraft.edit(_:_:)` marks the key touched but assigns `fields` only when the text differs, so an iOS
  text field writing its unchanged text back on focus rebuilds no preview; a replaced draft's `onEdit` is cleared. The
  library Properties text and number bindings (`Swiftium/Library/LibraryEditor.swift` `text(_:)`, `numericText(_:)`) skip
  a write equal to the shown value, so a focus write-back does not mark a mixed multi-selection field touched. A mixed
  field's text returned to `""` is not an edit: `LibraryPrimitiveDraft.edit` drops its mark, or, after a `refresh()`
  applied the typed value, restores each object's original (`mixedAtOpen`). Limit: a mixed text field cannot be cleared
  explicitly.
- `canvas.selection` (`Swiftium/PCB/MetalBoardCanvas.swift` `refreshSelection()`) counts calls that pass the no-change
  guard and update the selection overlay or grid, not drawn frames. On a scene install `BoardCanvasView` (`show()`
  simulator fallback, `install()`, `useFallback()`) resets the selection and edit keys (`install()` the grid key too)
  before `rebuildNetOverlay(replacingScene:)`.

## App adapters

Installed once in `SwiftiumApp.init`; without them package tests see no window and no renderer.

| Hook (package default) | App side |
|---|---|
| `BoardViewModel.quitting` (false), `focusWindow` (no-op), `optionHeld` (false) | `CatalogWindows.install()` (macOS); `CatalogWindows.quitting` forwards to `BoardViewModel.quitting` |
| `BoardViewModel.tileRenderer` (nil: no tile image) | `BoardViewModel.installProbeTiles()` (`Swiftium/PCB/BoardViewModel+ProbeTiles.swift`: `NetProbeRenderer`, `probeView`). The tile cache (`ByteLRU<String, CGImage>`) stays in the package. |
| `OutputsModel.pdfRenderer` (throws "No PDF renderer installed"), `layerRenderer` (nil) | `OutputsModel.installRenderers()` (`Swiftium/Project/OutputsModel+Renderers.swift`: `CoreGraphicsPCBRenderer`) |
| `EditorCommand.textUndo` (nil), `closeKeyWindow`, `revealInFinder` (no-op) | `EditorCommand.installPlatform()` (`Swiftium/App/EditorCommand.swift`, which keeps the SwiftUI plumbing: `canvasKey`, letter popups, focused value, `KeyboardShortcut` mapping) |

Stay in the app: `CatalogWindows`, recovery's `UIApplication` background task (`Swiftium/App/RecoveryView.swift`), the
debug launch hooks (`Swiftium/Workspace/BoardViewModel+Debug.swift`) and every view.

**Finder open (macOS).** `FinderOpen` (`CatalogWindowLifecycle.swift`) is fed by
`CatalogApplicationDelegate.application(_:open:)` and `.onOpenURL` (the same URL within 1 s counts once), runs
`BoardViewModel.openFileWhenIdle` (waits up to 15 s for idle, else sets `error`) in the main window, `drain`s after
`startSession`, and opens a window when none exists after 1 s. Log category "Open"
(`log stream --predicate 'category == "Open"'`).

## Schematic click index

`SchematicPicker.Index` (Derived `Scene/Picking.swift`) is a uniform grid over the boxes `SceneHit.near` tests (text: its
hit bounds): about one cell per object, at most about 512 cells per side; objects covering more than 64 cells (page
frame, long wires) and non-finite boxes sit in one always-visited list. A query, widened by one cell on each side,
returns the scene indices whose box may lie within the tolerance of a point, ascending, and `candidates(..., index:)`
runs its loop body on those only, so the result equals the linear scan. `SheetViewer` builds the index on the first
click that needs it and drops it when `scene` changes; the press check (`onRectangleBegin`), the gesture start
(`beginGesture`) and the pick (`onPick`) share it. The build is one synchronous pass on the main actor. `rectangle`,
`net` and the CLI pick keep the linear scan.

## Tests

Package tests mirror the targets (`SwiftiumEditor*Tests`); a package `.isolatedSettings` trait
(`Workspace/IsolatedSettings.swift`) gives each test a private settings store and runs those tests one at a time.
Hosted `SwiftiumAppTests` keep only tests that render a view or window or use app-only API. Test selection, work counts
and the hosted/package split are kept in the private notes.
