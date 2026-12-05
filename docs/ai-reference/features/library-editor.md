# Library editor

Scope: SchLib / PcbLib editing (shared model and session, app integration, the DbLib navigator and "used by", saving and
recovery). Suppliers and the component page are in [library-suppliers](library-suppliers.md); records in
[catalog-records](catalog-records.md).
<a id="status"></a>
<a id="what-exists"></a>
## What it does

Implemented for standalone SchLib/PcbLib; preserving writes and native acceptance have separate scopes.

### Shared model/session

`EditableLibrary` holds complete items with paged geometry, owned originals,
symbol units/display modes, fonts, copied-record dependencies and STEP bodies.
Qualified item/object IDs survive edits/undo; source indices and native unique IDs
are separate. Preview forks allocate privately and must not consume live slots.

`LibraryEdit` commands and `LibraryEditingSession` (generic
`EditingSession<EditableLibraryArchive>`) enforce capability/invariants before
publication, qualified ChangeSet, stale-version refusal, saved-content equality,
undo-to-clean and bounded history (100 entries, no byte cap).
At least one entry may exceed the estimate; this is not a whole-process memory
budget. Via/shape-region tables participate in retained-history estimates (B12).
Older PCB geometry sessions retain weaker defaults; catalog support does not close
all of E1.0. `LibraryInteraction`, `LibraryProperties` and shared placement/snapping
assemble the same commands for app and CLI.

Supported actions: add/rename/delete/copy/paste/duplicate items; supported primitive
add/edit/delete/move/rotate; symbol metadata/units/parameters/footprints/pin maps;
footprint properties/height and embedded STEP bodies; explicit supported pad stacks.
SchLib includes Image with BMP Storage and linked assets, font append/underline and
selection clipboard. Unknown/unsafe dependencies, side tables and unsupported
per-layer geometry still refuse. IntLib generation and edit in place go through the
IntLib compiler ([file I/O](file-io-and-formats.md)); no DbLib mapping writes or SQL
write-back. Placement onto sheets is implemented separately through Place Part.

Pin parameters (owned by a pin, own absolute location) behave like a part's parameters on a sheet: drawn unless the parameter or its pin is hidden, on its pin's part and display mode (`SchematicSceneBuilder`); a new one sits on its pin.
Properties shows a pin's parameter rows on the canvas as they are edited (a Visible toggle, an added row). Picking puts a record's
own text before its owner where both are hit (`LibraryViewer.candidates`), and a press on a selected pin's parameter selects
and drags the parameter alone (one undo step); a pin drag or turn carries its parameters (`includingOwnedDescendants`), and
a pin X/Y or Orientation edit in Properties moves them by the same offset, then turns them about the pin
(`LibraryInteraction.propertyEdits`). Tests `libraryPinParameterShowsDragsAloneAndFollowsItsPin`,
`pinParameterShowsOnItsPinsPartAndDisplayMode`.

Footprint track drags that add tracks (DF-75): `LibraryInteraction.tracks` emits each added track as
`LibraryEdit.insertObject(..., like:)` naming its source track (`TrackDrag.Result.added.like`). The session's
`materialized(_:for:)` captures the source's preserving template (`selectionSource`) in `copiedPrimitives` only when the source owns
ExtendedPrimitiveInformation (mask) entries (none: nothing registered; a SharedUnion entry is ignored, the new track does not join the union). The PcbLib writer's
copied-row path then saves the new track from the source's record bytes with a clone of each entry
at the new track's own PRIMITIVEINDEX (mask expansion included). The reshaped source keeps its entries, other entries are
renumbered onto their own primitives, untouched records stay byte-identical. A source owning CustomMaskShapes, CustomShapes or CornerRadiusChamfer
entries refuses ("custom mask or shape side-table geometry"). The registered templates (the source's and each derived track's) count in the undo-history estimate (`historyCost`).

On-demand items (DF-351): a library tab opens lazily
(`EditableLibraryArchive(..., loading: .names)`, `DocumentStore.library(..., lazily:)`,
`ProjectSession.library(..., lazily:)`): items are stubs (`EditableLibraryItem.isLoaded == false`: name, description,
storage, directory issue); an item is parsed when the viewer shows it, into the archive cache
(`loadedItem`, `originalItem`, `baseline`; IDs stable). Model edits on a stub refuse. The session's
`materialized(_:for:)` swaps in the parsed items an edit touches (`LibraryEdit.itemID`) in the same transaction, and
`unmaterialized` (`restubbed`) puts back every item equal to its parsed original, so a no-op edit publishes nothing and
undo returns to clean. The writer keeps stubs byte for byte (moved storages too) with their stored PARTCOUNT, TOC pad count
and height; SchLib WEIGHT is the stored value plus the loaded items' differences. Paths that need every item load them (cached): Find Similar over the whole library (`loadedLibrary`), a save that
changes embedded images (`loadedForImages`), SchLib recovery assets and a SchLib saved outside its folder (linked images).
The project compile footprint check loads each stub (parsed once, shared with the cache), so a malformed footprint gives the eager open's issue. It also reads the enabled installed PcbLibs (DF-92,
`DocumentStore.installedPcbLibraries`, set by `LibrarySettingsModel` at start and after each settings change, or by
`compile --library-settings`): directory names only (`.names`, never tabs), cached per file path, size and
modification date, each identity a compile input; an unreadable or unavailable one adds an issue "Installed PCB library <path> not checked: ...". The footprint check is skipped only when the project has no PcbLib references and none are published; otherwise a footprint in neither gives "... is missing from project and installed PCB libraries". A part with no footprint is a BOM-only part and gives nothing. A republication or a changed file identity makes an in-flight compile stale (retried). CLI, recovery, creation and copy archives stay eager.

Edit commit (DF-352): `LibraryViewer.perform` runs no `capability` preflight; `apply`
materializes, applies, validates and runs the archive's writer check and asset check before publishing, and a refusal
publishes nothing (no version, history or dirty state). Test: `libraryWriterRefusalPublishesNothing`
(`SwiftiumEditorWorkspaceTests/Library/LibraryEditingTests.swift`).

PcbLib storage naming (B59): a new or renamed footprint saves under the storage its
name spells, allocated after deletions and moves (swaps work; the old storage's streams
move unchanged). A short name whose storage another remaining entry holds is refused;
a name over 31 units may take a suffixed storage. `SectionKeys` holds only names over
31 units or untouched pre-existing aliases, no identity entries (`savedStorages`, `pcbSectionKeys`). SchLib `IndexInSheet` is omitted at 0 (B58).
PcbLib footprint names and descriptions outside Windows-1252 (Ω, Č, CJK) save, created or renamed: text is normalised (NFC), the storage name derives from the plain name, and two footprints whose plain names match (case-insensitive) refuse the save naming both. Lookups by name (`PcbLibrary.footprint(named:)`, the IntLib compiler) use the decoded name. Encoding details: library-editor.

SchLib pin Functions (DF-1777): the pin properties show a pin's defined functions read-only as "Functions" (`LibraryProperties`); the stream is never re-encoded (editing Functions is not supported).

Shape-based footprint regions (DF-72): a region whose record also saves its outline as text keys moves, turns and
is copied and pasted (mirrored while the paste floats too); the PcbLib writer carries the stored (or copied template's) text
contour to the written outline through `PcbRecordCodec.textOutlineCarried`, as the PcbDoc writer does (pcb-editing, Region
outline). An outline reshape, or a text contour that differs from its saved outline, is refused at save.

Space, X and Y during a move drag (U5): `canTurnPlacement` holds during a move (not a handle drag), so the canvas
keys run `turnPlacement`: Space adds a quarter turn, X toggles a left-right mirror and negates the turn, Y is X and a half turn
(as the board's floating paste, DF-1500). `updateGesture` applies the move, then `LibraryEdit.mirror` about the pointer (x reflected, arc sweep (180 - end, 180 - start), pad/fill/text rotation negated, text mirror flag toggled, region rings exact in fixed point, symbol record by `SchematicTransform.mirror`; a pad with a per-layer stack refuses), then `.rotate` about the pointer; previewed at once, one "Move primitives" step. A whole track drag turns its carried
tracks by `TrackDrag.drag(..., turn:)` about the press and the rest by `.rotate`; a mirror keeps the rigid edits when the drag
reshapes no track outside the selection, else it is refused (`mirrorFollowersRefusal`; an Option drag mirrors).

Vias (`LibraryPrimitive.via`, script kind `via`): insert, edit, move, rotate (centre only) and delete keep every opaque byte; the per-layer lands and stack entries follow the diameter. New vias use `Via.altiumDefault` (50/28 mil, Top-Bottom on Multi-Layer). Refused: nets, a layer other than Multi-Layer, hole >= land, an inverted or non-copper span, per-layer diameters, mask/paste edits outside the supported mask. Span choices come from `Board.copperLayers`. Manual solder-mask properties show separate **Top expansion** and **Bottom expansion** fields when a back value is stored, else one **Solder expansion**; rule mode exposes no manual expansion field. Solder-from-hole and top/bottom tenting remain supported.

Region layer: a plain region (`KIND=0`) offers the Layer choice of tracks and fills (`LibraryProperties`, one or several selected, one undoable transaction); a cutout region shows its layer read-only ("A cutout region keeps its layer"). Refused: a layer the format cannot name (signal Mid-Layer 31+, "Region layer has no saved layer byte"), a cutout ("Only a plain region (not a cutout) can change layer"), a record that cannot hold the new layer; the PcbDoc structural save of a shape region still refuses a layer change ("Region layer change"). Moved back, the record is the opened one byte for byte. Byte layout: library-editor.

### App integration

`LibraryViewer` adapts the shared session; it lives with `FootprintDraft`, `SchLibComponentDraft` and
`LibraryItemClipboard` in `SwiftiumKit/Sources/SwiftiumEditorLibrary/Library/`. `LibraryPrimitiveDraft`, `GridPresets`,
the `CanvasEditor` protocol and `InspectorValues.swift` are in `SwiftiumKit/Sources/SwiftiumEditor/Editing/`, with the
placement-sequence extension in `LibraryPlacementGuide.swift`;
`CanvasEditor.chooseImage` lives with `SheetViewer` in `SwiftiumEditorSchematic`.
The Properties modal's logic is there too (kind toggle `CanvasEditor.shapeKinds`/`pickKind`, numeric field text in `LibraryPrimitiveDraft`, `InspectorValues.swift`, `PropertyDimensionGuide` (`PropertyPreview.swift`, same folder), `LibrarySettingsModel.groupedFingerprint`); `LibraryEditBar`, `InspectorDial`, `PropertyDimensionDiagram` and `LibrarySettingsView` call them.
A click selects as on sheets and boards (`LibraryViewer.ranked` into `PickSpot`: on ink at once, the chooser for a near miss on several, a double-click on several lists them; [editor-ux](../editor-ux.md) click rule); presses and drags keep `candidates` (exact hits first; in a symbol the front-most inked first, so a press grabs what a click selects).
`Swiftium/Library/LibraryEditor.swift` hosts canvas and Properties. Items live in the navigator, selection facts/status in
the fixed bottom bar; Properties is a modal with live preview and multiple-object
mixed values. Tab during placement edits the remembered template: the primitive plus, for a
parameter-owning symbol record, its Parameters rows (`LibraryViewer.templateParameters`). Each placed
object gets a copy as owned children (`LibraryEdit.insertOwned`, one transaction and one undo; Esc drops the edit). A
footprint pad template is the pad primitive only: a placed pad has no per-layer stack. One completed
gesture publishes once; cancel publishes nothing. Image Choose… is present.

Canvas refresh: while edit mode or a move hides objects, the canvas hides them with the renderer's hide mask (`CanvasControls.hidden`, set from `LibraryViewer.hidden`): no scene revision and no renderer build; Esc with an unchanged scene clears the mask. "Loading library geometry" (`LibraryViewer.showsLoading`) shows while the file loads or the requested item/part/display mode has no installed drawing (`CanvasControls.installedRevision`); a same-item rebuild keeps the drawing, a scene-build error clears it.

Edit-mode preview: a footprint's edit overlay builds only the edited objects plus inverted texts, through `LibraryScene.objects(_:in:)`, synchronously (G5); a symbol builds whole. A repeat `updatePreview()` with the same key (draft identity, `LibraryPrimitiveDraft.edits`, document version, part, display mode, theme, solder and paste mask defaults) builds nothing; a Settings redraw (`redraw(pcb:)`) refreshes it. Limits: the overlay can clear one frame before the new item's first frame is presented; building the reduced copy still walks the item's tables on the main actor; superseded well renders run to completion and are discarded; a newly opened well shows its background for the first render. A footprint track grab (`TrackDrag.footprint(_:scene:)`) takes the drawn scene (`currentScene`) instead of building one (DF-90). The Properties well (`PropertyScenePreview`) renders in a detached task and keeps the last image meanwhile.

Properties dismiss (B126): `LibraryViewer`'s `draft` didSet keeps the ending draft's overlay and `CanvasEditor.draftPreview(for:)` returns it while that draft is no longer the live one, so the well does not flash `PropertyDimensionDiagram`. Canvas: Esc reinstalls the pre-Tab renderer in the same update; Done keeps the hidden scene and overlay until the committed scene's renderer is installed.

iPad Tab: no autofocus on iOS (`LibraryEditBar.autofocuses`, also the vertex table's `autofocus`): the modal opens
without a focused field and the user taps a field to type (the first `UITextField` focus cost about 600 ms); macOS keeps the first-field focus. `footprintTabAndEscWork()` prints `PERF-PHASE` marks and is gated on work counts: Esc `commands.cluster` limit 1 (B275); `ShellWorkHost.measure` settles (bounded, 20 rounds of 40 ms) until no `Perf` counter moves before the measured window. Check:
`theIOSPropertiesModalDoesNotAutofocus`; `testLibraryEditModeKeyboard` (UI test; `LIBRARY_UI_FILE` naming a generated PcbLib, host paths work) taps the first field, types, Tab applies and the canvas regains the keyboard, Tab re-enters edit mode, Cancel drops the edit. Down/Up between fields is not asserted (B326, iPad only, an [approved limitation](../tracking/limitations.md#not-supported)).

Only the draft in the well (B126): `CanvasEditor.draftPreview(for:)` returns
`[PCBSceneObject]?`: `LibraryViewer` returns only the overlay built for that draft (empty before it is
built, while settling, or while a value does not parse) and nil, the dimension diagram, only when the
object as opened drew nothing (decided once per draft); `LibraryEditBar.preview` shows the diagram only
for nil and an empty well for `[]`. The canvas keeps its last valid overlay for an unparsable value
(G5). `SheetViewer` keeps its transient fallback (marked `ponytail:`). Check:
`propertiesWellKeepsTheDrawingAfterEscAndDone` (never the original bounds; `[]` for an unparsable value;
Esc/Done keep the drawing).

Mixed multi-selection text (B210): a mixed field typed into and
deleted back to `""` writes nothing, also after a choice or flag `refresh()` applied the typed
value (each object gets its original back, other pending edits are kept;
`MultiObjectEditingTests.mixedTextClearedAfterRefreshRestoresEachOriginal`). Limit: a mixed text field cannot be
cleared explicitly.

Canonical files share history/content across windows/catalog previews. Edit Original
opens a resolved standalone library; on an IntLib's embedded item it opens that embedded
library as an ordinary library tab (same editor, undo, dirty marker, close prompt,
recovery; Save recompiles the IntLib in place, Save As writes a standalone library;
[file I/O](file-io-and-formats.md) "IntLib edit in place"). File Open does
not register/enable a source. Registry permissions and live session grants stay
separate. A tab's selection/draft/tool stays local.

Close gathers decisions and saves before discard/releasing owners/grants. Queued library placement/drag tasks drain before reservation (B18); B16 native scene-close qualification remains separate.

### DbLib navigator and "used by"

Session: `CatalogSession.referenceUses()` (`SwiftiumSession/Catalog/CatalogSession.swift`) returns each distinct stored
symbol/footprint reference (kind, path and item as written; empty or non-text path/item skipped) with its records
(record key, natural key text, bound MPN), over every table in record order, scanning an immutable snapshot off the
session actor (stops when cancelled). CLI: `catalog-tables --json` adds `references`.
The "used by" index (`CatalogUseIndex.fileName`) keys a folder-only or bare-name reference as `<item>.SchLib` (footprint: `.PcbLib`), the resolver's fallback rule.
The app loads it off the main actor only when asked (`CatalogViewModel.requestUses`: a library editor shows an item while a catalog is open) and indexes it there (`CatalogUseIndex`: use counts per file name and item; no records). An item's records load lazily when shown (`requestUsers(of:kind:file:)`, at most 200 per item via `referenceRecords`, once; `useRecords`, `usersLoaded`); a content change drops them (the shown item asks again) and reloads the index once loaded or failed (`referenceUses`, `useIndex`). A failed fetch is kept per item (`usersErrors`, `usesFailed(of:kind:file:)`; a cancelled or stale fetch sets none), a failed scan as `usesError`: "used by" shows a "Could not find the components using this … Retry" row (`library-used-by-retry`). R1: with every group closed the navigator scans, lists, resolves and counts nothing; collapsing the catalog row cancels unfinished listings and table loads below it (finished ones stay). Timing guards (package tests, only with `SWIFTIUM_TIMING=1`, DF-243): `dbLibNavigatorBaselineTiming`, `dbLibNavigatorGroupsLoadOnlyWhenOpened`, `libraryListingScalesLinearlyWith2000Items` (2000-item listing under 2 s; `CompoundFile` indexes streams by CFB name identity at open, first duplicate wins).

Navigator under a `.dblib` row (`Swiftium/Workspace/EditorShell.swift`, model in `SwiftiumKit/Sources/SwiftiumEditorLibrary/Catalog/DbLibNavigator.swift`; Instruments: `OSSignposter` category `Catalog`, `CatalogViewModel.signposter`, intervals "DbLib uses", "DbLib table records", "DbLib listing", "Record selection", "Record resolution"): tables with snapshot record counts (`dblib-nav-table-<name>`; a click opens Records on it), each a drop-down closed by default (disclosure a sibling button, "Expand/Collapse <table> records") whose opening loads the table's first page off the main actor (`loadRecords(of:)`, `tableRecords`; 200 rows, `dblib-nav-record-<key>`, a click reveals the record; a hint when the table holds more). There is no Linked Libraries group (R11). Record lists show 20 rows, then Show All (`capped`). Every group's open/close goes through `CatalogViewModel.navigatorGroup(_:open:)`. One load task per group (`navigatorLoads`, "table:<schema>.<name>"; per-item users fetches live apart in `usersTasks`, which collapsing never cancels): reopening replaces it, closing cancels an unfinished one (finished results stay); close cancels and awaits all; each load checks cancellation before its read and before publishing. A table page is kept per content snapshot (a content change clears `tableRecords`; a load publishes only for the snapshot it started on; reopening with a page kept loads nothing). Smart-view rows (`smartViewRows`) are cached in the model. Group keys sit in the sidebar's `collapsed` set while open, so `-sidebarCollapsed` can open them (`catalog.table.<tab path>/<schema>.<table>`). Table counts and smart views stay eager (they read the summary and the loaded page). Smart view End of life (`dblib-smart-eol`, only when a Lifecycle role is bound; Lifecycle NRND, Last Time Buy or Obsolete, trimmed, case-insensitive) opens Records filtered to those rows of the loaded page (`CatalogViewModel.smartView`/`visibleRows`, no second query); the line `catalog-smart-view` states the count and clears it; the table row clears it too. There is no Broken links smart view: the records list marks each record of the loaded page with a broken link by a red cross only (`xmark.circle.fill` at the start of the Key cell, `catalog-broken-link`, help = the broken links, `CatalogViewModel.brokenLinkRecords`, `brokenLinkHelp(for:)`); no red row tint.

Library editor navigator: under the shown item a "Components using this symbol/footprint" header row (`library-used-by`)
is followed by one row per record of every open catalog whose stored reference names that item in a file of the same name
(both case-insensitive, like the resolver's filename fallback), with key and MPN; a click opens the catalog tab, searches
the record's key and, once that page loads, selects the row by `CatalogRecordKey` (`CatalogViewModel.reveal`); when the page does not hold it (over 200 matches for the key text), the status line says it is
not on the loaded page. More than one record adds a "Shared by n components: edits change all of them" row
(`library-shared-warning`, truncated with the full text as its help). Whole-catalog, not page-scoped; while an open catalog's uses load, the list shows a "Finding components using
this symbol/footprint…" progress row.

Broken-link rule (per record): `CatalogResolution.brokenLinks` (Session) is the one rule for
the records list's cross, the Home summary count, the red table tags and the combination check's record status.
A symbol reference is broken unless it resolves (an empty one never does). An empty footprint (no path and no item) is never
broken, in any slot (a record without footprints is a BOM-only part). Non-empty footprint
references are broken only when none of the record's footprints resolves; once one resolves, the others get no red tag.

Limits: "No 3D model" is omitted (no listing or preview field says whether a footprint has a 3D body). Smart views and
their counts cover the loaded page (200 rows) only. Same-named library files in two folders share their uses. Reveal searches
the record's key text (empty for a keyless record) and selects by `CatalogRecordKey` when that page holds it; otherwise
it reports the record is not on the loaded page. Row layout only by screenshots. Screenshots: `-openCatalog <x.DbLib> -catalogBacking <catalog.sqlite> -catalogLibraryRoot <folder>` (DEBUG launch arguments, [gui-handoff](../gui-handoff.md#debug-launch-arguments)).

### Combination check

The per-record check (symbol pins against footprint pads: ok / review / error, pad matrix, suggested footprint applied as one `CatalogEdit`) runs on the component pages, not in a modal: the 6a rail shows each slot's check line ("Check passes: n pins <-> m pads" or the first reason) and the Pins and pads matrix, the pickers check every candidate ("n pins fit the footprint", "fails: <reason>", "passes p of n" for several records), 6b shows the check line per record ([Component page](library-suppliers.md#component-page-6a) and [Component batch](library-suppliers.md#component-batch-6b) below). Backed by the Session query `CatalogCompatibility` and CLI `catalog-check`. Rules, scope and limits: [catalog combination check](catalog-records.md#combination-check).

<a id="suppliers-and-the-component-page"></a>
### Suppliers and the component page

Supplier clients, import, the component page (6a), multi mode and the batch page (6b): [library-suppliers](library-suppliers.md).

### Saving and recovery

Writers preserve opaque data and verify reopening before publication. Shared conflict, grant, synchronized save and rollback limits: [file I/O](file-io-and-formats.md).

Debounced recovery includes images/explicit same-filename replacements; cache-only rereads stay outside history. [Session/recovery](session-and-control.md) owns loss/close limits; linked publication refuses unrelated conflicts.

Edit serialization: every library edit, Undo/Redo and save runs on the tab's `EditQueue` (`LibraryViewer.queue`) in arrival order: `perform` (Delete, Rotate, Arrange, setProperty, Rename, component and footprint drafts), placements, the paste click (placed on what earlier edits left), drag ends, Copy/Cut/Duplicate's read and Cut's delete, a selected object's Apply, Image Choose… and New Item (queued whole) and Save. An edit arriving while another runs is queued, not refused; queued work re-checks the tab when it runs (closed, reserved for a close, saving, item issue). Selection edits read the item and the pivot when they run (the objects are the arrival selection; one gone or a tab that moved on: nothing happens), so a Shape or Rotate sent behind a drag keeps the drag (`librarySelectionEditsSentDuringAMoveReadTheMovedObject`). `isMutating` is `queue.isBusy`; `canEdit` still needs an idle queue, so drafts and drags start, and the menus enable Undo/Redo, only on a settled tab. `editsApplied()` drains the queue; `CatalogCloseCoordinator.prepare` drains every library queue until none is busy, then reserves. Placements and drags hold the tab weakly (a dropped tab adds nothing). Save is enabled while `dirty` or while an edit is queued (the save queues behind it; `librarySaveIsEnabledWhileAnEditIsQueued`). Copy/Cut/Duplicate enter the tab's queue at arrival; only the shared clipboard write (and Duplicate's paste mode) waits in the static chain (`EditorClipboard<LibrarySelection>`), so the tab's edit order is arrival order whatever another tab's clipboard is doing.
## Entry points

Session: `LibraryFile.create`, `LibraryEditingSession`, `LibraryEdit`, `LibraryInteraction`
and `LibraryProperties`. Editor: `SwiftiumKit/Sources/SwiftiumEditorLibrary/Library/LibraryViewer.swift`; app: `Swiftium/Library/LibraryEditor.swift`.
Debug: `-libraryItem`, `-libraryPart`, `-librarySelect`, `-librarySelectAll`,
`-libraryProperties`, `-libraryCursor`, `-placeScript`; [syntax](../gui-handoff.md#debug-launch-arguments).
Component pages (catalog): Editor `SwiftiumKit/Sources/SwiftiumEditorLibrary/Catalog/` (`ComponentDetail.swift`, `ComponentLibraryBrowser.swift`, `ComponentBatch.swift`, `ComponentSuppliers.swift`, `SupplierSync.swift`, `SupplierValueCheck.swift`, `CatalogViewModel.openComponent`); app `Swiftium/Catalog/` (`ComponentPage.swift`, `ComponentRail.swift`, `ComponentPicker.swift`, `ComponentBatchPage.swift`, `SupplierViews.swift`); debug hook `-catalogComponent <key>`; [Suppliers and the component page](#suppliers-and-the-component-page).
CLI:

```sh
swiftium library-new <new-file.SchLib-or-PcbLib> --json
swiftium library-inspect <file> --json
swiftium library-script <file> --script <steps.json> --output <new-copy> --json
swiftium supplier-search --provider digikey|mouser (--mpn X | --keyword X) [--limit 10] [--json]
```

`supplier-search` reads `SWIFTIUM_DIGIKEY_CLIENT_ID`/`SWIFTIUM_DIGIKEY_CLIENT_SECRET` or `SWIFTIUM_MOUSER_API_KEY`
first, then the login keychain (reading an item the app saved may show the macOS keychain access prompt). JSON is
the parts only, never credentials.

Use the shared JSON step schema in
`SwiftiumKit/Sources/swiftium/LibraryEditingCommands.swift`. `place`, typed edits,
item/component/body actions, clipboard, `properties`, `drag`, `drag-handle`,
`arrange`, `pad-stack`, `image` and `image-file` keep capability checks.
Compatible consecutive nonempty `group` steps publish one transaction. Script
coordinates are exact ticks; explicit grid/snap uses the shared APIs. In-place
`save` occurs once, last, and cannot accompany `--output` (fresh copy only).
Failure JSON carries failedStep/completed transactions/saved. No implicit save.

<a id="limits-and-known-bugs"></a>
## Contracts and limits

Unsupported side tables, custom/dual geometry, managed or multi-file links and unsafe stack changes refuse.
RA2 restricts non-simple vias: native stack metadata and scalar diameter remain read-only;
source-backed copies/moves retain raw records. The broader via prose above describes simple vias.
A copied item's retained baseline (`LibraryItemCopy`, kept until the destination closes) holds only that item's storage, plus `Library/Models` when it has STEP bodies, when a body record names a model (`footprintModelIDs`: the readers' property splitting and `UNICODE__`/`%UTF8%` decoding from offset 27) or any source model ID occurs in its streams, or when `Library/Models/Data` cannot be parsed (`copyKeepsModelsForUndecodableBody`, `unparseableModelMetadataIsKeptAndRefused`; `LibraryItemCopyRetentionTests`). An item with STEP bodies still keeps the library's whole models stream (limit). Pasting such a footprint into another library carries every model the same rule finds for its raw body records (B130) under its source ID with the source `Library/Models/Data` block as-is, while decoded STEP bodies get new IDs and generated metadata; an identical model already under that ID is reused, a different one or an unparseable source models stream makes the save refuse ("Conflicting embedded model identity"; `crossLibraryPasteCarriesModelOfUndecodableBody`).
On iPad the footprint editor's Tab presents edit mode as a sheet.

<a id="tests"></a>
- Linked STEP outline (approved limitation): Link STEP measures the model off the main actor (`STEPModelLoader.footprintOutline`: the mesh vertices tilted with the body's X/Y rotation as `PCB3DModelInstance.placement` does, then their board-plane bounds); the new body's 2D contour is that rectangle turned by its Z rotations and placed (`FootprintSTEPBody.placedOutline`); the 100 mil square stays the fallback. Done is disabled and Link STEP ignores clicks while a measurement runs. Every body's contour follows a placement edit (turned about the body origin by the 2D+Z rotation change, then moved), stored and copied bodies too: the PcbLib writer rewrites a stored record's outline points (unchanged points byte-identical) and save verification compares them. An X/Y tilt change re-measures the outline from the body's model (`FootprintEdit.retilts`, `STEPModelLoader.outlining(_:step:)`): Footprint Properties Done reads it off the main actor first, the CLI `body-placement` step does the same; a stored body's model comes from `Library/Models` of the library it was read or copied from (`LibraryEditingSession.stepPayload`). Undo restores the previous contour and measurement. Limits: a model the reader refuses (or a build without OCCT) keeps the contour moved by the Z turn only; bodies linked before the outline measurement keep the 100 mil square until their tilt changes.


<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items

[Deferred](../tracking/deferred.md) holds no library-editor row. IntLib names outside Windows-1252 compile (DF-17): [IntLib compiler](file-io-and-formats.md#intlib-compiler).
Component pages: [Limits of the component pages](library-suppliers.md#limits-of-the-component-pages).

Contracts: [editor contracts](../editor-ux.md).
