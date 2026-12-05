# GUI handoff: current wiring and acceptance

Scope: app-to-Session wiring, source entry points, lifecycle, debug launch arguments, iPad captures and element ids.
[Editor UX](editor-ux.md): interactions; [architecture](architecture.md): boundaries; usage: the user help (docs/user/).

## Feature contracts

[Features](README.md#features) own behavior/APIs/refusals/qualification. A binary PcbDoc is
inspection, the board editor and supported constraints (ASCII: inspection only); ASCII SchDoc/BomDoc are inspection; an IntLib is a read-only catalog tab (records and component page) whose
embedded items edit through their embedded library ([file I/O](features/file-io-and-formats.md) "IntLib edit in place").
OutJob supports structural authoring and executable profiles.

## Source entry points

Paths: App `Swiftium/`, Kit `SwiftiumKit/Sources/`.

| Responsibility | Source |
|---|---|
| Entry / command registry / canvas protocol | `App/{SwiftiumApp,EditorCommand}.swift`; command data and key router `SwiftiumKit/Sources/SwiftiumEditor/Commands/`; commands, `CommandContext` and shell view state `SwiftiumKit/Sources/SwiftiumEditorWorkspace/{Commands,Workspace}/`; `CanvasEditor`: `SwiftiumKit/Sources/SwiftiumEditor/Editing/CanvasEditor.swift` |
| Shell, navigator, toolbar, capsule / selection bar | `Workspace/{EditorShell,SelectionBar}.swift`; `EditorCommand.cluster` |
| Lifecycle / probes | `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Workspace/{BoardViewModel,DesignProbeWorkspace,FindSimilarDialog}.swift`; app `Workspace/MatchModeControl.swift` |
| Sheet / library adapters | `SwiftiumKit/Sources/SwiftiumEditorSchematic/Schematic/SheetViewer.swift`, `SwiftiumKit/Sources/SwiftiumEditorLibrary/Library/LibraryViewer.swift`; app `Library/LibraryEditor.swift` |
| Properties | `SwiftiumKit/Sources/SwiftiumEditor/Editing/{LibraryPrimitiveDraft,InspectorLayout}.swift`; app `Library/{InspectorKit,PropertyDimensionDiagram}.swift` |
| PCB Properties modal | `PCB/PcbObjectProperties.swift`; ids `pcb-component-properties` (component), `pcb-object-properties` (other objects, selections); opened by the `properties` command (Tab) |
| PCB / layers / 2D / 3D | `PCB/{PcbViewer,PcbObjectProperties,LayerRail,MetalBoardCanvas,Board3DCanvas}.swift` |
| Constraints / rules / draft Test | `PCB/{ConstraintManager,RuleDialog,RuleEditor,RuleQueryEditor,RuleCheckBlock}.swift`; `SwiftiumEditorPCB/PCB/{PcbConstraintsModel,RuleDraft}.swift` (model, draft check); Session `Documents/{PcbConstraints,PcbEditing}.swift` |
| Libraries/catalog | `Library/LibrarySettingsView.swift`; `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Library/LibrarySettingsModel+Workspace.swift` (the model itself: `SwiftiumKit/Sources/SwiftiumEditorLibrary/Library/LibrarySettingsModel.swift`); `Catalog/CatalogBrowser.swift` (its `CatalogViewModel`, `CatalogCloseCoordinator` and `DbLibNavigator` models: `SwiftiumKit/Sources/SwiftiumEditorLibrary/Catalog/`) |
| Catalog component pages | `Catalog/{ComponentPage,ComponentRail,ComponentPicker,LibraryColumnBrowser,ComponentBatchPage,ComponentSeriesPage,AddComponentSheet,SupplierViews,SupplierModelSuggestions}.swift`; [library editor](features/library-editor.md#suppliers-and-the-component-page). Ids (`-x` takes the group's prefix): toolbar record group `catalog-add`, `-importSupplier`, `-edit`, `-duplicate`, `-delete`, `-syncSuppliers`, `catalog-undo`, `-redo`; records context menu `catalog-open`, `-duplicate`, `-delete`, `-sync`; `selection-bar`, `cluster-catalog.open`, `-add`, `-importSupplier`, `-duplicate`, `-delete`, `-syncSuppliers`, IntLib tab `-editSymbol`, `-editFootprint`, `-extractSources`, `catalog-edit-library`; LibPkg project bar `cluster-project.compileIntLib`, `selection-bar-progress`. 6a: `component-page`, `-rail`, `-identity`, `-back` (window toolbar item, 6a and 6b), `-symbol`, `-footprint-<slot>`, `-symbol-change`, `-footprint-change[-<slot>]`, `-pins-pads`, `-rail-link-<n>`, `-row-<column>`, `-row-toggle-<column>`, `-row-pick-<column>`, `-store-<row id>`, `-store-<row id>-split`, `-attributes-more`, `-link-<n>`, `-link-up-<n>`, `-link-down-<n>`, `-link-remove-<n>`, `-link-add`, `-link-add-confirm`, `-document-<n>`, `-document-add`, `-document-add-confirm`, `-error-dismiss`; bottom bar `cluster-component.apply`, `-discard`, `-addSeries`, `-suggestMapping`, `-stop`; picker `component-picker`, `component-picker-search`, `component-picker-more`, `component-picker-cancel`, `component-picker-use`, `component-picker-back`, `component-picker-preview`, `component-picker-issue`, `component-picker-folder-<folder>`, `component-picker-file-<path>`, `component-picker-row-<item>`. AI: `-suggestions-band`, `-accept-all`, `-check-band`, `-finding-<column>`; 6b the same with the prefix `component-batch-` (`-check-values` = Compare Suppliers, `-suggestions-band`, `-accept-all`, `-check-band`). 6b: `component-batch` (Back is the window toolbar's `component-back`), `-order`, `-search`, `-columns`, `-map-fields`, `-progress`, `-stop`, `-table`, `-detail`, `-choice-<n>`, `-other-reference`, `-other-search`, `-add-document-sheet`, `-picker` (6a's explorer ids), `-use`, `-link-search`, `-link-<n>`, `-link-commit`; bottom bar `selection-bar` with `cluster-batch.apply`, `-suggestMapping`, `-setSymbol`, `-setFootprint`, `-addLink`, `-addDocument`. Add Component (also Import, on "From a supplier"): `add-component`, `-source`, `-query`, `-provider`, `-search`, `-result-<n>`, `-add-<n>`, `-open-<n>`, `-series-<n>`, `-scratch-instead`, `-paste-list`, `-list`, `-list-count`, `-list-back`, `-list-review`, `-continue`, `-cancel`; series page `component-series`, `-back`, `-progress`, `-stop`, `-shared`, `-varying`, `-group-<n>`, `-message`, `-table`, `-tick-<id>`, `-open-<id>`, `-key-<id>`, `-detail`, `-settings`, `-settings-button`, `-settings-sheet`, `-table-name`, `-key-prefix`, `-key-start`, `-key-preview`, `-template`, `-example`, `-unknown`, `-map-fields`, `-symbol`, `-footprint` (check lines `-symbol-check`, `-footprint-check`), `-summary`, `-cancel`, `-create`; Place Part footer `part-picker-add` ("Not in the library? Add…"), row pill `part-just-added`; record editor Models `record-editor-check-<title>`, `record-editor-check-note`; 6b's mapping step `supplier-field-step` (rows `supplier-field-<field>`, `supplier-field-conflict`, `supplier-field-error`, `supplier-field-cancel`, `supplier-field-confirm`, `supplier-parameter-<name>` or `supplier-parameter-<transform>-<name>`, `supplier-parameter-transform-<same suffix>`, `supplier-parameter-add-<same suffix>`). |
| Project / variants / BOM | `Project/{ProjectProperties,VariantEditor,BomEditor}.swift`; `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Project/VariantEditing.swift` |
| Project template tab | `Project/{ProjectTemplateBrowser,ProjectTemplate*Page}.swift`; bottom bar = `SelectionBar` with `SwiftiumEditorWorkspace/Project/ProjectTemplateBar.swift` (`selectionInfo`, `barCommands`, `barRequest`); ids `selection-bar`, `cluster-template-<action>` (e.g. `cluster-template-sheet-rename`); canvas `template-preview-canvas`, Boards `template-board-add` opens `GenerateBoardSheet`; full list in [project templates](features/project-templates.md) |
| Outputs/settings | `Project/{OutJobEditor,OutputsModel,OutputSettingsView,GerberLayerSelectionView}.swift`; Session `Project/OutputJobRun.swift` |
| Output/recovery dialogs | `Schematic/SchematicOutputDialog.swift`, `PCB/FabricationOutputDialog.swift`, `App/RecoveryView.swift` |
| PCB reveal / parameters | `Workspace/ChipFlow.swift`; `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Workspace/PCBComponentNavigation.swift`; `SwiftiumKit/Sources/SwiftiumEditor/Workspace/ParameterPresentation.swift` |
| Documents/history | `SwiftiumSession/Documents/{DocumentStore,DocumentSession,EditingSession,RecoveryStore}.swift` |
| Compile/queries | Session `Project/ProjectSession.swift`, `Search/SimilarProbe.swift`; Derived `Project/{CompiledProject,ObjectProbe}.swift`, `Schematic/SheetInstanceGraph.swift` |
| Edits/drafts | Session `Schematic/{SheetEditing,SheetInteraction}.swift`, `Library/{LibraryInteraction,LibraryProperties}.swift` |
| Writers / lower file access | `AltiumFormats/`; separate target at `SwiftiumFileIO/` |

No App Formats import/re-export. Hosted tests use app + TestSupport. Use `rg --files` for names.

## Publication and gestures

DocumentStore pools canonical files, retaining picked grants separately. ProjectSession
publishes versioned compile/scene/output values. Capture base versions, reject late/
cancelled work and keep the previous renderer visible. View state stays local.
Previews allocate privately; one accepted gesture/property set publishes once. Image
Choose… commits the draft then replaces content in a separate undo step. Text,
parameters and assets must survive preview/clipboard/catalog/save/recovery alike.

Cancel tab loads on close/reload (`tableLoads`, `cancellableDetached`, `OwnedTasks`).
Shared builds cancel for newer inputs, not a closing consumer; idle eviction is 30 s
unless another owner holds the document. Per-tab 3D follows the displayed 2D version;
OCCT cancellation starts at its first progress callback. Compile debounces 300 ms,
held during gestures; failures keep the last good result marked stale. Identity is
instance/document-qualified, never a net-list index. Variant overlays never mutate
base text; 2D PCB stays unchanged, 3D hides not-fitted bodies but keeps copper.
CLI `--variant` requires `--project`; [project/workspace](features/project-and-workspace.md)
owns text precedence/variant contracts.

## Close, access and recovery

Retain sessions, leases, close reservations and grants through Save/Discard/Cancel;
drain accepted queued edits first. Include sheet/library/catalog/project/compiler
holders; route iPad close to its originating scene (PCB qualification B39).
Single-file access grants no siblings; assets/staging/library roots may need a folder
grant. DbLib Open does not enable/register it. Registry remove/disable does not revoke
dirty live scopes. Catalog aliases/raw SQLite share history/content, with local drafts.
SafeWrite stages/verifies/syncs, with backup/in-place fallback for file-only grants.
Debounced recovery can lose work since the last capture on forced termination; no
global filesystem transaction, disk watch, CAS or universal power-loss guarantee.
Exact refusals: [session/control](features/session-and-control.md).

iPad UI scenarios (`SwiftiumUITests/ScreenshotTests.swift`, the only iPad UI check, run on an iPad simulator; some scenarios skip without their input files; run commands and inputs:). A just-added navigator row opens its context menu on the second press, not the first (simulator timing); the selection bar's Properties is `cluster-properties`
(the capsule holds creation/history/mode commands only).

Known pitfall ([pitfalls](tracking/pitfalls.md#test-runs)): the iOS 27 iPad simulator skips `foregroundScenesCloseThroughShellContext` in full
runs (backboardd abort); devices/other runtimes run it. Run alone, report beside the
full run and first clear any restored prominent scene from a killed run. **Uninstall deletes all simulator app documents,
settings and recovery snapshots**; copy needed data or use a disposable simulator.
The runner hook blocks `simctl uninstall` (changing that is an owner decision), so a runner runs the test without the uninstall
line below; a backboardd abort from a restored prominent scene is then not confirmed from a clean state (report it as such, not as an app bug).
Xcodebuild reinstalls (uninstall line: owner or disposable simulator only):

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl uninstall <iPad-UUID> engineering.paralax.SwiftiumPreview
TEST_RUNNER_SWIFTIUM_SCENE_TESTS=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftium.xcodeproj -scheme Swiftium -destination 'platform=iOS Simulator,id=<iPad-UUID>' -only-testing:'SwiftiumAppTests/foregroundScenesCloseThroughShellContext()' -collect-test-diagnostics never test
```

DbLib navigator timing tests are package tests skipped unless `SWIFTIUM_TIMING=1` (run commands:).

Read `~/Library/Logs/DiagnosticReports/backboardd-*.ips` when a host is killed.

## Visual remarks and captures

Properties: [editor UX](editor-ux.md#c-properties-and-status). Icon `Swiftium/Resources/AppIcon.icon`;
EDA symbols are separate. Debug hooks require disposable copies/private outputs. “Rendered frame” accessibility covers Metal and
simulator CG completion. The BOM first display is measured on the iPad simulator ([bom](features/bom.md)). Toolbar/Place captures, full-load recovery
and native focus/keyboard routing stay open. Do not automate/launch Mac while the
owner uses it. AGENTS owns delivery/capture workflow.
`tools/capture_ui.py <simulator-udid> [output-dir]` boots an available iPad simulator, runs the `ScreenshotTests` scenario `testCapturePCB` through `xcodebuild test` and exports its four PNG attachments (`01_board`, `02_pan_zoom`, `03_layer_hidden`, `04_controls`) into a new directory (it refuses an existing one); the Mac capture script is tools/capture-mac.sh.

## Mac website captures

`tools/capture-mac.sh [capture-dir]` runs `MacCaptureTests.testCaptureMacShots` (`SwiftiumUITests/MacCaptureTests.swift`) on the Mac (kills a running Swiftium, clears its saved window state) and exports `01-start-page.png`, `02-schematic.png`, `03-pcb-2d.png`, `04-pcb-3d.png`, `05-library.png` and the ten user-help images (`getting-started-1` ... `projects-and-templates-1`, see [help captures](../dev/help-captures.md)) into tools/captures/macos (git-ignored, made by the script; window at 2x; on this Mac the window fills the screen, 3456x1980). The test launches the app once per shot on the open-hardware LimeSDR-USB 1v4 copy in `<capture-dir>/limesdr-usb-1v4` (env `SWIFTIUM_CAPTURE_DIR`, default `$TMPDIR/swiftium-mac-check`) with the debug launch arguments below and `-recentDocuments "<>"` (an empty recent list, so no private project shows; the stored list is untouched); never run it on a real project or the corpus. Run it from a quiet Mac (a non-key window swallows clicks).

## Debug launch arguments

`EditorSettings.store` (isolated in tests); lists use plist syntax `'("A","B")'`.

- `UITEST_PCB_DEMO`: generated ASCII project, PCB tab open.
- `-openProject <path|list>` (last project); `-openDocument <name|list>`, also `Variants`, `Layer Stack`, `Design Rules` (first PCB); `-selectVariant`, `-selectTab`. A launch with file arguments does not write recents.
  No launch reopens previous documents.
- `-select kind:name` or a list (`*` = first): sheet `part|sheet|power|port|netlabel|wire|bus|
  busentry|harness|harnessentry|signalharness|designator|parameter|pin|sheetentry|junction|noerc|
  text|textframe|note|rectangle|roundrect|arc|ellipticalarc|ellipse|pie|line|polyline|polygon|
  bezier|image|parameterset|blanket` (SheetViewer `DebugSelect`); PCB `part|track|arc|via|fill|pad|text|dimension` (track/arc/via/fill by net name, `via:#<n>` Via(n) of any kind; `pad:<designator>` the first pad of that component, `text:<text>` the first non-designator/comment text; `dimension:<slot>` the Dimensions6 record at that slot; `*` = first),
  `layer` (stackup; also selects the Layers cut-away slab), `rule` (rules), `part` (variants), `bom` (designator). `-properties YES -propertiesTab <name>` (on a PCB tab: the object modal, editable for tracks, arcs, vias, fills, pads, texts, components and dimensions).
- Libraries: `-libraryItem <name> [-libraryPart n]`, `-librarySelect <kind>` (`*` suffix: all of kind), `-librarySelectAll YES`, `-libraryProperties YES`, `-libraryCursor 'x,y'` (mil; a
  leading `-` needs a quoted plist string `'"-120,40"'`), `-gridEditor YES`.
- `-placeScript 'a;b;…'` (points in mil), library: `new <item>`, `tool <Tool raw>`, `click|hover|
  press x,y`, `end`, `esc`, `tab`, `focus`, `select <kind>`, `set <field>=<text>`, `drag dx,dy`,
  `release`; sheet (after `-select`): `tool`, `click`, `hover`, `end`, `esc`, `zoom <f>`, `tab`,
  `set`, `drag`, `release`, `wait` (until drawn; `wait <ms>` pauses, also in library). `-placeImage YES|<file>` chooses/preloads Image.
- Profiling (repeatable runs): `-placeRepeat n` repeats `-placeScript`; `-pcbClicks 'x,y;x,y'` (mil) [`-pcbClickRepeat n`, `-pcbClickDelay ms`=300]
  clicks on the selected PCB tab through the canvas pick handler (a multi-object hit opens no chooser); `-pcbCommit 'Field=value'` (e.g. `Diameter=30mil`)
  commits that Properties edit on the `-select` objects of the PCB tab as Done does, then undoes it, repeated by `-pcbClickRepeat`/`-pcbClickDelay`; it never saves (use a disposable copy; Properties edits only, deletes are `pcb delete` and the canvas Delete command); `-tabCycle n [-tabCycleDelay ms]`=500 selects each open tab in order, n rounds.
  Instruments Points of Interest (`engineering.paralax.Swiftium`, `Perf`): `library.scene|preview|properties`, `canvas.renderer` (+ event `.reused`), `canvas.selection`,
  `sheet.pick|press`, `pcb.pick|select`, `crossSelect`, `project.publish`, `tab.select`, `shell.key`, `pcb.commit` (`-pcbCommit`), `key.frame`/`commit.frame` (key press or hook commit to the next presented Mac Metal frame; ends discarded after 5 s without a frame or at the next action; frames encoded before the action do not end it, and `commit.frame` is held while the async commit runs and re-armed when it returns, so frames encoded while it ran do not end it (a frame of the old scene encoded after that could still end it if the scene rebuild has not landed); profile with one board window); body-count events `shell.body|toolbar`, `commands.all|cluster`, `library.body`, `bom.editor.body`, `bom.selection.body|content|prepared|presented|detailed`, `catalog.browser|table|inspector|inspector.bar`; catalog selection intervals `catalog.inspect|resolve` (Debug builds also tally every `Perf` name: `Perf.counts()`).
- PCB: `-currentLayer <name>`, `-singleLayerMode 1|2|3`, `-hideLayers <list>`, `-centre U7-1`,
  `-pick U7-1 [-pickChoice <title prefix>]` (without `-pickChoice` the chooser opens: `pick-chooser`, rows `pick-row-<index>`
  with a kind/name/layer accessibility label; Mac and iPad share the popover); 3D `-show3D YES -camera3D 'orbitX,orbitY,zoom,panX,panY'
  -explode3D 0…1 -hide3DRows <list> -ortho3D YES` (Orthographic Top View: the top preset, then `-camera3D`, then the flip to the side 2D shows).
  `-exportView YES` opens Export View as PDF/SVG once the PCB has loaded (2D, or 3D with `-show3D`/`-ortho3D`).
  `-layerSets <plist data>` presets layer sets. Toolbar `pcb-flip` (Flip Board, on when flipped, 2D and 3D), `pcb-ortho3D`
  (Orthographic Top View, 3D only); selection cluster `cluster-connectedCopper` (Tab's next level, for touch).
- Shell: `-openSequence <keys>` (canvas letters, e.g. `P`, `G`), `-touchMenu YES`, `-sidebarCollapsed
  <list>`, `-sidebarSearch <text>`, `-accessPrompt NO`, `-showLayers|-showProblems|-findSimilar YES`,
  `-problemsScroll YES`, `-variantsDiff YES`, `-bomFilter <text>`, `-probeNet <net> [-probeTap
  <tile>] [-probeDelay s]`, `-probePart <ref>` or a list (cards: `probe-destination-bom-<BomDoc file>-<line>`, `probe-destination-variant-<row id>`, `…-unavailable`; `-selectVariant` needs `-openDocument Variants` and sufficient `-probeDelay` for compile), `-highlightNet <net>`, `-netColor 'NET:RRGGBB'`.
- Settings/catalog: `-showLibrarySettings|-showDisplaySettings|-showEditorSettings YES`,
  `-librarySettingsPath <json> [-librarySettingsSelect <uuid>]`, `-openCatalog <path>
  -catalogTable -catalogSearch -catalogSelect <row> -catalogLibraryRoot <dir> -catalogComponent <key>`.
  `-catalogBacking <catalog.sqlite>`: binds that Local SQLite to an `-openCatalog` `.dblib` (no Libraries settings entry needed).
  `-catalogComponent <key>`: opens the component page (6a) of the record whose key cell is `<key>` once the page has loaded (waits up to 5 s for the row); ids `component-page`, `component-rail`, `cluster-component.apply`. `-catalogPage` ignores `Component`. There is no hook for the batch page (6b).
  `-dbLibRename <fieldmap>` (for example `fieldmap2`): opens Home's inline rename for that mapping of an `-openCatalog` `.dblib`; editable only when unbound (no `-catalogBacking`).
  `-catalogPage <Home|Records>`: page of the opened DbLib tab (Records needs a bound Local SQLite).
  `-showFrameRate YES`: FPS HUD.
- Project template: `-openTemplate <folder.PrjTpl>` (`~` expands) `-templatePage <home|sheetTemplate|sheets|library|boards|stackups|vias|rules|outputs>`.
  `-templateCreate 1` opens the Create Project dialog on the opened template tab; `-templateCreateLocation <folder>` (`~` expands) preselects its location.
  `-templateStackup <index>` selects a stackup row when `-templatePage stackups` is set.
  `-templateHelper 1` opens the title block helper (with `-templatePage sheetTemplate`); `-templateFabPicker 1` opens the fab profile picker (`-templatePage stackups`); `-templateAddSheet 1` opens + Sheet (`-templatePage sheets`).
  `-templateVia <index>` selects a via row (file order) when `-templatePage vias` is set; `-templateViaEdit 1` opens the edit sheet on the selected via (by default the default or first one).
- Layer Stack: `-stackupPage <Layers|Impedances|Drills>` (also `Drill Pairs`), `-stackupView <3D|Section|1:1>` (read when created), `-stackupVia <Through|Blind|Buried|span such as "L1 – L2">` (Drills type).
  Cut-away IDs: `stack-cutaway-mode`, `stack-cutaway-layer-<row>`, `stack-cutaway-thin`; Layers summary `stack-symmetry`.
  Impedances (PE7): `-select layer:<name>` picks the profile row, `-select profile:<name>` the profile; rows `impedance-row-<row>`,
  columns `impedance-columns`, menu `impedance-profile-menu`, note `impedance-note`. Drills (PE8): rows `via-type-<kind>-<span>`,
  pairs `drill-pair-<i>`, `back-drill`, `drills-note`. Selection bar `CommandContext.stackInfo`; clusters: `cluster-stack.solveWidth`, `cluster-stack.solveGap`, `cluster-stack.nextLayer`,
  `cluster-profile.constraints` (Rules), `cluster-stack.showVias`, Layers `cluster-stack.addAbove`, `cluster-stack.addBelow`,
  `cluster-stack.deleteLayer` (sheet `add-layer-kind`, `add-layer-name`, `add-layer-add`, `add-layer-cancel`, `add-layer-refusal`,
  `add-layer-progress`; delete `delete-layer-confirm`; progress `layer-work`); Show Vias on Board's PCB bar reads "Vias … · Back to stack".
- Rule editor (PE-R): with `-openDocument "Design Rules" -constraintsPage "By Rule" -select rule:<name>`,
  `-editRule YES`; `-ruleMenu functions|matrix|netFinder|tag` (`tag`: first tag/details); `-ruleTest YES|board|show` = Test/Show on Board/Show; `-ruleType <text>` types in pane A `rule-query-A` and opens completion. Read-only
  query: `rule-query-text-<badge>`, the token box `rule-chips-<badge>`; `-select rule:*` picks the first rule by name (once loaded). Finder rows `rule-finder-row-<name>`, `rule-finder-insert`, `rule-finder-insert-or`,
  `rule-finder-refusal`; Function rows `rule-function-<keyword>`; selected tag `rule-tag-info-<badge>`, red-tag lines
  `rule-tag-issue-<badge>`, partial note `rule-count-note-<badge>`. `-openProject` expands `~`; use a disposable `~/Documents/…` simulator copy.

Booted iPad capture: install scheme `Swiftium`, run
`ScreenshotTests/testRotateLandscape` once (simctl cannot rotate), then launch/capture.
Keep test/capture derived-data separate from plain builds; use private paths and
disposable projects. `~/Documents/…` is app-container-relative and survives path changes.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl launch <iPad-UUID> engineering.paralax.SwiftiumPreview -openProject <disposable-project-path>
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun simctl io <iPad-UUID> screenshot <private-output-path.png>
```

## Status bar ids

`canvas-status` (cursor, grid and zoom button), `editor-error` (red message), `editor-error-dismiss`, `route-status` (route hint) all live in `CanvasStatusBar` on sheet, library and board tabs; other tabs keep the error strip with `editor-error` and its dismiss button. The live check shows as the bar's spinner text and trailing count (no element of its own).
