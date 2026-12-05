# Schematic editing

Scope: editing a binary SchDoc (placement, drags, wiring, clipboard, Properties, Show in Library, Update from Library,
Sheet Entry/Port sync) and the sheet edit commit path. Viewing is in [schematic-viewing](schematic-viewing.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- Generated binary SchDoc creation and preserving structural editing; an ASCII SchDoc opens read-only.
- Shared `SchematicEdit` / `SheetEditing`: electrical and graphic placement, parts, images, font append and underline,
  shapes and safe conversions, clipboard, owned parameters and child texts, sheet options and templates.
- Generated geometry defaults to 100 mil; imported geometry is not rescaled.
- Canvas Delete hides displayed component parameters; Properties, Parameter Manager and script `remove` remove supported
  records permanently with exact undo. Part rotation and flip move owned descendants.

## Entry points

| Layer | Where |
|---|---|
| Session | `Schematic/SheetEditing.swift`, `SheetInteraction.swift`, `SchematicSheetOptions.swift`, `SheetPlacement`, `PlacementSequence`, `PlacementSnap`, shared arrangement and property APIs |
| Editor | `SheetViewer` (`SwiftiumKit/Sources/SwiftiumEditorSchematic/Schematic/SheetViewer.swift`; the Mac Option-hover probe reads `optionHeld`, set by `BoardViewModel.open`), `SwiftiumKit/Sources/SwiftiumEditor/Editing/{LibraryPrimitiveDraft,InspectorLayout}.swift`, `Swiftium/Library/InspectorKit.swift` |
| CLI | `sheet-script` actions `place`, `place-part`, `update-from-library`, `convert`, `properties`, `handles`, `drag-handle`, `arrange`, `image`, `image-file`, `remove`, `sheet-options`; consecutive compatible nonempty `group` steps make one transaction |
| Debug | `-placeScript`, `-placeImage`, `-select`, `-properties` ([hooks](../gui-handoff.md#debug-launch-arguments)) |

## Visible grid

- `CanvasGridKey`, shared by every canvas: lines at the snap spacing times a power of ten (the finest at least 8 points
  apart), so every drawn line is a snap-grid line from the origin; every tenth line is darker.
- A snap grid change on a sheet sets its visible grid too (`SheetViewer.grid`); a sheet's own `VISIBLEGRIDSIZE` applies on
  load and whenever the document's snap grid changes (template, undo, redo).

## Multi-part components

- A placed instance carries every part's records and draws those of its `CURRENTPARTID` (and `DISPLAYMODE`); its
  designator shows the part letter (U1A; the stored text has no letter).
- Place Part chooses Part A..N (`PlacingPart.part`). While the Part tool repeats, each click places the next part, Part A
  after the last (`PlacingPart.next`, `SheetViewer.place(_ points:)`; the floating preview shows it); a Tab-typed designator
  counts on only on that wrap (U1A, U1B, U2A; `U?` stays for annotation).
- Properties of a placed part with stored `PARTCOUNT - 1 > 1` offers Part (and Display mode when `DISPLAYMODECOUNT > 1`;
  `LibraryProperties.Builder.placedPart`): sets only the content's part and mode, one undo step, saved as `CURRENTPARTID`,
  wires untouched; a part the symbol lacks is refused (`invalidArgument`).
- The selection bar leaves Part out for one part; a multi-selection of parts with the same part count offers it (one edit for
  all). The SchLib editor keeps its own child Part / Display mode.
- CLI `sheet-script` `properties` uses the same specs (`"Part": "Part B"`).

## Interaction

### Drags and previews

- Templates, numbering (zero-padding, `U?` unchanged), snaps, turns and handle / connected drags prepare a private preview
  and commit once. The selection box and handles follow the preview during the drag (`SheetViewer.gestureOverlay`).
- Space during a drag adds a quarter turn about the grab point (`SheetViewer.gestureTurns`: the drag's edits then `.rotate`,
  previewed after the drag step in `SheetPreview.build`, committed after the prepared drag, `SheetInteraction.prepared`);
  wires are not rubber-banded to the turned pins.
- The sheet preview is built off the main actor by `PreviewRunner` (`SheetViewer.show`, input read when its run starts); it
  draws fills as the scene does (`MetalOverlayBatch` keeps a polygon that opens a run).
- A sheet symbol or harness connector handle drag keeps its entries' distance from the top and pulls entries a smaller box
  leaves beyond its bottom or right edge back to the last position inside, in the same transaction
  (`SheetInteraction.pulledEntries`).
- Sheet drag preserves compiled connections and refuses splits; Option detaches supported geometry.
- A drag carries a power port standing on a moved part's pin with the part, as a net label there goes (`SheetDrag.init`
  adds it to the moved records; its wires follow as the pin's do, one transaction). A power port on a pin that stays does
  not move.
- Bezier input is quadratic clicks stored as cubic 4+3n points, with smooth continuation and explicit finish / cancel.
- Alignment, distribution and Measure use shared exact checks.
- Previews of a channel copy draw its physical designators (C8A; `SchematicProjectContext.designators`).

### Lone sheet and harness entries

An existing sheet or harness entry selected without its sheet symbol or harness connector moves, drags, deletes, copies and
pastes as one transaction.

- Move: the entry goes to the symbol's edge nearest its moved point (`Schematic.movedEntry`, `place(on:at:)`: `SIDE`,
  `DISTANCEFROMTOP`, `_FRAC1`), sliding along its side or onto another, clamped to the side.
- Drag: `Schematic.dragSteps` splits a drag into one-offset `SheetDrag` steps (the other records by the drag offset first,
  then each lone entry by its own slide; a wire from a moved record stretches from the staying entry, then follows its slide;
  its own selected wire keeps connecting segments to both ends). `SheetInteraction.drag` returns one `.drag` edit per step
  (the viewer prepares the first one's graph, the rest preview and commit after it in the same transaction);
  `SchematicEdit.drag` applies the steps in order, each checked by `kept`.
- Rotating or mirroring a lone entry is refused.
- Copy carries the entry's point (`SchematicSelection`); paste puts it on the last drawn sheet symbol (harness entry: harness
  connector) within 100 mil of the paste point, on its nearest edge, else refuses (`Schematic.insert`).

### Bus entry drags

- Net hover reach: `max(5 mil, 4 view points)` (`CanvasControls.hoverTicksPerPoint`, set by the canvas before each hover;
  `SheetViewer.hoverReach`).
- A dragged bus entry may hold several wire groups at its wire end: `SheetDrag.kept` maps single-group records first, then
  checks every group of each multi-group entry against that map.
- A drag that moves a bus entry is refused with "This drag would join two nets at the bus entry" when its result puts two old
  geometry groups into one, counting moved net labels (sliding an entry off a crossing of two wires of different groups, or
  onto another net's wire). Wire drags without an entry may still join nets. The sheet shows the reason
  (`SheetViewer.perform` uses `readableError`).
- Conservative: groups already one net by name are refused too (the compiler's case-insensitive, scope-aware net identity is
  not used); a label moved with an entry onto another net is refused although it renames.
- Accepted gap: a destination wire with no pin, namer or other record that normalization merges into the entry's wire is not
  counted (joins only a memberless floating wire; no compiled net changes).
- A diagonal foot is the nearest whole-tick point exactly on the segment (gcd lattice, `Int128` arithmetic), else the
  nearer end; each line at a junction gets its own foot. Coordinates at or beyond +-2^62 ticks keep the start point and find
  no cut (no trap).

### Properties modal

- Tab edits defaults and incomplete placement; Properties shows mixed values, read-only reasons, font controls, the actual
  geometry preview and Image Choose… replacement.
- On open it focuses the object's name field (Mac only; iPad never autofocuses): a net label's text, a pin's or part's
  designator, a placing part's designator text, a port's, power port's or sheet entry's name, else the first typed field
  (`LibraryPrimitiveDraft.firstFocus`). The Mac field editor selects the focused text, so typing overwrites it.

### Wiring rules

`SchematicEdit` / `normalizeWiring`, run by every sheet command at the joints it touched only:

- A vertex or end meeting a line of its kind partway splits it; two collinear alike ends meeting alone (no pin) merge.
- A joint of three or more connections with an end, vertex or pin on it gets a junction; an unlocked junction no joint
  needs goes.
- Wires count pins. Buses and signal harnesses follow the same rules without pins (a harness connector's primary point and
  entries are not pins); harness T joints get no junction. Kinds never split, merge or count toward a junction with each other.
- Junction step: one `end(for:)` scan per call finds where new junctions go (the next ones go right after the first; new
  junctions by joint just before the first Additional record); junctions that go are dropped in one batched pass at the end
  of the call. Guard: `WorkCount.junctionOrderScans` (at most 2 per call).

### Edit serialization

- Every sheet edit, Undo/Redo and save runs on the tab's `EditQueue` (`SheetViewer.queue`) in arrival order: `perform`
  (also the app's Sheet Setup), placements, drags, Delete, arrange and rotate, Cut's delete, a draft's Apply and Image
  Choose… (queued whole).
- Undo/Redo is queued, never dropped: one sent during a Cut runs after it (its `draft == nil`, editable and not-reserved
  checks run when it starts). Exception: an Undo/Redo arriving while a draft is open, also one being applied, is dropped at
  arrival (the Apply's placement queues behind it, so running it would undo the previous transaction before the object is
  placed).
- A sheet reload (compile, version) keeps the last save failure (`SheetViewer.saveFailure`, with the interrupted-save offer) until a save
  succeeds or it is dismissed; any other error clears.
- `isMutating` is `queue.isBusy` (a count). `editsApplied()` drains the queue; `BoardViewModel` (tab removal,
  `settleSheets`, project membership changes) drains through it. The sheet never closes its queue: a closed tab's queued
  edit still applies.

### Clipboard

- Copy, Cut and Paste share a process-wide `EditorClipboard<SchematicSelection>` (`SheetViewer.clipboardQueue`, a FIFO chain
  plus a pending-operation count that keeps Paste enabled). Duplicate stays in-process.
- Copy and Cut also write the system pasteboard (`SheetViewer.systemPasteboard`, installed by the app; nil in tests and the
  CLI), type `engineering.paralax.swiftium.schematic-selection` (`SchematicSelection.pasteboardType`, Swiftium only): a
  blank-sheet SchDoc with the selection at its anchor (`pasteboardData()`, encoded off the main actor inside the queue),
  decoded by `init(pasteboardData:)` (non-sheet roots in drawing order).
- Paste uses the pasteboard only when its change count is not the one this process wrote or read last, else the in-process
  clipboard. A payload that does not decode shows the reason and pastes nothing. Enablement checks the type only.
- Linked (non-embedded) images carry no bytes in the payload: another process refuses such a paste.
- A sheet or harness entry copied without its symbol goes on a carrier sheet symbol or harness connector of its own in the
  payload (`SchematicSelection.carrierKey`, left edge through the entry's point), dropped by `init(pasteboardData:)`, so it
  decodes as the in-process copy (the first drawn record stays the anchor).
- For other apps the same pasteboard item carries `com.adobe.pdf` and `public.png`: `SheetInteraction.clip` keeps the shown
  scene's objects of the copied records and what they own; the app's `Pasteboard.render`
  (`CoreGraphicsPCBRenderer.schematicClip`) draws them as the schematic PDF export does (white page, colours, fonts, line
  widths, 1:1) on a page of their bounds plus 100 mil each side, and as a 300 dpi PNG whose longest side is at most 4096
  pixels; both built off the main actor inside the clipboard queue. A selection the Swiftium payload cannot carry still gets
  the PDF and PNG.
- Mac type order: Swiftium, PNG, PDF (`SheetViewer.pasteboardOrder` in SwiftiumEditorSchematic, written by the app's
  `SheetViewer.write(_:to:)`): `NSImage(pasteboard:)` (read by Chromium-based apps) takes the first image type, and the PNG
  has no DPI tag, so its point size is its pixel size; an app asking for PDF by type still gets the vector page. No SVG
  flavour. On iOS the types are one `UIPasteboard` item.

### Floating paste

- Turns as a placed part does: Space a quarter turn counterclockwise, Shift+Space clockwise, X a mirror, Y a mirror and a
  half turn, about the copy's anchor (`SchematicSelection.turned`, mirror first; `SheetViewer.canTurnPlacement` is true while
  `pasted` floats). A copy holding a sheet symbol, a harness connector or an entry without its box refuses the turn with its
  reason and floats on unturned.
- Shift+Space (`routeCorner`) also turns any sheet or library placement clockwise (hint "Shift+Space turn back").
- Tab opens the floating copy's Properties (`SheetViewer.toggleEditing`; `canToggleEditing` true while `pasted` floats):
  the copy becomes a sheet of its own (`SchematicSelection.editingSheet`: a blank sheet's root first, its font table the
  copy's; held in `pasteSheet`); one top record opens its own page, several the multi-object page; the canvas preview shows
  the edits on the floating copy. Apply runs the draft's edits on that sheet and floats the result
  (`SchematicSelection(editing:anchor:)`, anchor and a typed designator kept); Esc keeps the copy as it was; the next click
  places it. Image Choose… is hidden there. A part placement's Tab edits the part being placed. The PCB's floating paste has
  its own Tab ([pcb-editing](pcb-editing.md)).

## Show in Library

Tools > Show in Library (`showInLibrary`, `BoardViewModel.showInLibrary`) opens a placed part's library source on it.

- One implementation for every entry point: menu bar, sheet and PCB canvas context menus (Mac right-click, iPad long-press,
  `CanvasControls.libraryShow`), the BOM rows' menu (`BomAction.library`), a sheet part's Properties footer button (edits
  apply first, as Done; `library-show-in-library`).
- The part: the one selected sheet part; the first part of the first selected BOM line (`bomSheetTabs`; on a BOM tab the
  command is always available, so the command list and toolbar never observe the BOM selection; no resolvable line gives one
  banner line); or the selected PCB component's first part (`schematicTarget`, with `footprint`).
- `ProjectSession.librarySource(sheet:part:footprint:)` (Session `Schematic/ShowInLibrary.swift`) finds the source as Update
  from Library does (`SOURCELIBRARYNAME` among the project's SchLib, PcbLib, IntLib and DbLib references, then Settings >
  Libraries): a SchLib symbol by library reference (a PCB component: its current footprint in the project's or installed
  PcbLibs), an IntLib row by design item ID (else library reference) in `Components`, a DbLib or SQLite row by table and
  design item ID (`LibrarySource`).
- An installed library opens through `LibrarySettingsModel.open` (grants, Local SQLite), a project one as a file or catalog
  tab. A SchLib / PcbLib tab then shows the item (`showLibraryItem`, shared with Edit Original); a catalog tab its row's
  component page (`CatalogViewModel.reveal`, Records > Edit's page; an IntLib's is read-only).
- Not found (no source recorded, library missing, symbol or footprint gone, row deleted, server down): one banner line
  "Show in Library: ..." naming it.

## Update from Library

`ProjectSession.updateFromLibrary(sheet:components:libraries:base:as:)` (`Schematic/SheetLibraryUpdate.swift`) rebuilds the
selected parts from their source, one transaction per sheet (one undo step, `SchematicEdit.updatePart`).

### Source and what is kept

- Source: the part's `SOURCELIBRARYNAME` file name (ignoring case) among the given files, the project's SchLib / IntLib
  references, then Settings > Libraries (`DocumentStore.installedCatalogs`): a SchLib / IntLib symbol named as `LIBREFERENCE`,
  or the DbLib / catalog row of `DATABASETABLENAME` whose key is `DESIGNITEMID` (`CatalogSession.keyedRecords`), prepared as
  Place Part does (`PartCatalog.prepare`, showing the part's own part).
- The other parts of a selected multi-part component (same designator, source library and `LIBREFERENCE`; not `U?` ones)
  update with it in the same transaction.
- Kept: the part record (slot, drawing-order place) with every key but the library's (`Schematic.libraryKeys`:
  `DESIGNITEMID`, `COMPONENTDESCRIPTION`, `PARTCOUNT`, `DISPLAYMODECOUNT`, `SOURCELIBRARYNAME`, `DATABASETABLENAME`,
  `ALLPINCOUNT`, `DESIGNATORPREFIX`; plus `CUSTOMDISPLAYMODENAME<i>` and the content keys `LIBREFERENCE`, `CURRENTPARTID`,
  `DISPLAYMODE`), so `UNIQUEID`, location, orientation, mirror,
  locks, colour overrides, show hidden pins / fields, `COMPONENTKIND` (set by the Type picker: [bom](bom.md)), `ALIASLIST`,
  vault links and unknown keys stay; part, display mode (if the symbol still has it), the designator record, the current
  footprint (if the library still has one of that name), a pin's `UNIQUEID` by number, part and display mode.
- Parameters: one the library has keeps its sheet record (place, font, visibility) with the library's value; one only the
  sheet has stays; one only the library has is never added (the DbLib Add/Update modes are read, not decoded; Place Part
  adds it); one whose DbLib field is emptied is cleared (listed "old -> none"). Graphics, pins and models come from the
  library.
- Part transforms are turn-then-mirror everywhere: a mirrored part is rebuilt turned by `ORIENTATION` first, then mirrored
  (`SchematicNode.transform` `.component`: a mirror keeps `ORIENTATION`, a turn of a mirrored part counts it back;
  `SchematicEdit.place` turns, then mirrors; the Properties panel's Orientation / Mirrored edits turn, then mirror).
- A DbLib field mapped to a plain `Description` parameter (not `[Description]`) is placed as a parameter.
- Refused whole, every reason listed: no source library recorded, library not found or unreadable, a SchLib (read through
  its open session) with unsaved edits ("Save <library> first.", as Duplicate), item missing or ambiguous, the symbol no
  longer has the part.
- Notes: pins of the shown part and display mode whose hot spot moved, went or came (wires stay; the wiring rules run).

### Plan and change list

- `updateFromLibraryPlan(sheet:components:libraries:)` returns a `LibraryUpdatePlan`: the sheet's version token, the
  prepared edits, per part a change list from `Schematic.updatedPart`: description, design item ID, parameter value old ->
  new, current footprint, model added / removed (`MODELTYPE` + `MODELNAME`, every model), graphics changed, per pin (by number
  + part + display mode) name, electrical type, hidden flag, length and orientation, pins of the shown part and mode moved /
  gone / new; parameters only the sheet has are listed as kept. An update never adds a parameter the sheet lacks (Place Part
  adds); a mapped database field emptied since the placement is listed "old -> none" and applied (`SchematicEdit.place(keepEmpty:)`;
  Place Part skips empty fields).
- Graphics changed counts records other than designator, parameters, pins and models that differ by kind, part, mode,
  place, shape, colour, area colour, line width / style, solid / transparent, hidden, orientation, justification. One
  geometry compares in one form: a rectangle's corners as min/max, arc angles modulo 360 to 1e-3 and a sweep of 360 or more
  as 0..360, a text's mirrored flag ignored (compare only; written records keep the transform's form).
- The list is lossy and never blocks: a part with no listed change has empty `changes` and the plan still applies.
- Project-wide: the plan covers every part with the same code on every sheet of the project (`ProjectSession.sheets`; a lone
  sheet is a one-file project). Same code: same source library file name and `LIBREFERENCE` (case ignored) for a SchLib /
  IntLib source; same `DATABASETABLENAME` (case ignored) and `DESIGNITEMID` for a DbLib / catalog source (the keys
  `libraryChoice(for:in:)` looks up). Each source loads once per project, each item is prepared once per code and part number.
- `LibraryUpdatePlan.sheets`: per sheet with parts to update (the selection's sheet first) its version token, prepared edits
  and per-part change lists; refusals stay whole (parts on other sheets after their sheet file name).
- `updateFromLibrary(_ plan:as:)` applies as Sheet sync does: refused with `LibraryUpdatePlan.staleRefusal` when any listed
  sheet changed since the plan or is read-only; with several sheets each sheet's edits pass `capability` before any applies;
  one undo step per sheet; a failure after an earlier sheet applied names the sheets updated. The one-call
  `updateFromLibrary(sheet:...)` is plan + apply (`base`: the selection's sheet version) and skips nothing. Other open sheet
  tabs refresh by following their session's publications (`SheetViewer.follow`).

### Review model

- `Schematic.updatedPart(_:from:skipping:)` returns structured `changes` (`LibraryUpdateChange`, Encodable): `id`
  `libraryReference` (a DbLib row can change it), `description`, `designItemID`, `models`, `parameter:<NAME uppercased>`;
  `kind` identity / parameter; `title`; `old` (the sheet's values); `new`; `lines` (for `models` the footprint line and one per
  model added / removed); plus `drawing` info lines (graphics, pin name / type / hidden / length / orientation; not choosable;
  pins moved / gone / new stay `notes`); sheet-only parameters stay info (`kept`). `Part.changes` (the CLI `changes`) is every
  change's lines, the drawing lines and the notes.
- `LibraryUpdatePlan.components`: one per code (first seen first, the selection's first): `id` (the code), `name` (library
  reference, or design item ID for a DbLib row), `library` (source file name), `instances` (sheet path + designator, one per
  designator per sheet, a multi-part component once; `U?` parts each), merged `changes` (old values without repeats, lines
  unioned), `drawing` (with the notes), `kept`; previews of the first part: `before` (`Schematic.partFragment`, with the
  sheet's font table) and `after` (`updatedPart(...).fragment`, fonts remapped into the library table), both drawn by
  `SchematicSceneBuilder.build(_:fonts:theme:)`; `footprintBefore` / `footprintAfter` (nil without one), each resolved best
  effort to a `(CatalogLibraryEntry, CatalogReferenceResolver)` for `CatalogPreviewViewer.load(_:resolver:)` (IntLib by name in
  its listing; DbLib / catalog through the source's resolver; SchLib in the project's PcbLib references); unresolved: `issue`,
  never a refusal. The resolvers read files only (no `DocumentStore` owner).
- `updateFromLibrary(_ plan:skipping:as:)` (component id -> skipped change ids) builds the edits at apply time
  (`SchematicEdit.updatePart(_:_:skipping:)`, no library read; plan keeps `Sheet.updates`). Skipped: library reference,
  description and design item ID keep the sheet's value; a parameter keeps its sheet record and value; `models` keeps the
  sheet's implementation records whole. Graphics and pins always come from the library (everything skipped = "Update
  Drawings Only").

### Review UI

- Sheet canvas context menu (`CanvasControls.libraryUpdate`) "Update from Library" for selected parts under an idle Select
  tool (`SheetViewer.updateSelectionFromLibrary`) computes the plan through the sheet's queue and hands it to
  `SheetViewer.reviewLibraryUpdate`, which `BoardViewModel` sets to open `BoardViewModel.libraryUpdate =
  LibraryUpdateReview(plan:viewer:)` (Workspace `Schematic/LibraryUpdateReview.swift`), shown by `EditorShell` as
  `LibraryUpdateReviewView` (app `Schematic/`, `ModalShell`; a plan with no listed change opens it too).
- Header "Update from Library", subtitle the component's name, library and "N parts on M sheets". Left: one row per
  `plan.components` entry (name, library file, "N parts", "no listed change"; first selected; compact width stacks the list
  above). Right: symbol before / after, then footprint before / after (or its `issue`), each a `BeforeAfterView` (app
  `Workspace/`: title, two sides of scene, revision, `CanvasControls`, error, progress, placeholder, caption, drawn by
  `LibraryItemPreview` without Edit); then changes under "Identity" and "Parameters" with checkboxes (checked on open): title,
  old values struck (joined ", ") -> new; info rows without checkbox: "kept: only the sheet has it", "always from the
  library"; Select all / Select none.
- Footer: "N of M changes selected", "Undo restores each sheet (one undo step per sheet)", Cancel (Esc) and "Apply N
  Changes", or "Update Drawings Only" with none checked (Return): `LibraryUpdateReview.apply()` runs
  `SheetViewer.applyLibraryUpdate(_:skipping:)` (queued) with the unchecked ids, then closes.
- The model builds each component's two symbol scenes once off the main actor (`SchematicSceneBuilder.build` +
  `CatalogPreviewViewer.framed`, cached; each pane its own `CanvasControls`), loads the footprints in two
  `CatalogPreviewViewer`s on selection (cancelled on change); `close()` cancels them. A checkbox is view state only. A Settings
  > Display theme change does not redraw an open review.
- Notes, refusals and a stale plan show in the sheet's error banner. Ids: `library-update-component-<index>`,
  `library-update-change-<change id>`, `library-update-apply`, `library-update-cancel`.

### CLI

`sheet-script` action `update-from-library` (one sheet opened as a lone document, so it covers that sheet only; no
project-level CLI applies a multi-sheet transaction): `slots`, optional `library` file searched first; `notes` in the result;
`"preview": true` returns `changes` per part and `components` (id, name, library, instances, changes with ids, drawing, kept;
no previews) and leaves the sheet unchanged (with `--output` the script still saves the unchanged document there);
`"skip": {"<component id>": ["<change id>", ...]}` plans then calls `updateFromLibrary(_:skipping:)` (a map, since a library
reference or parameter name can hold a slash).

### Update All From Libraries

- Design menu "Update All From Libraries…" (`updateAllFromLibraries`, icon `arrow.triangle.2.circlepath`; Mac Design menu and
  iPad Design command items from the table's `.design` section; no canvas letters). Available when the active project
  (`textProject`) has sheets; enabled (`BoardViewModel.canUpdateAllFromLibraries`, cached state only) when its published
  compiled project has components, no review, annotation or project find is open and no open tab of the project has a draft,
  sheet setup, mutation, paste or non-select tool (`canApplyProjectText`).
- `ProjectSession.updateAllFromLibrariesPlan(libraries:)` shares the plan body (`libraryUpdatePlan(selection:libraries:)`)
  seeded with every placed part with a source on every project sheet; runs on the session actor.
- Skip policy: a part with no source recorded, library not found or unreadable, item missing or refusing (ambiguous, part
  gone) stays and is listed in `LibraryUpdatePlan.skipped` (`<sheet file>: <designator>: <reason>`), shown under "SKIPPED"
  below the component list. A SchLib with unsaved edits still refuses whole; nothing to update refuses ("Nothing to update:
  ..." with the skipped lines).
- A database library whose server fails to connect, at load or at a part (`DatabaseConnectionError`, `SQLServerError`,
  `SQLServerCatalogError`; a file or parse error of one row keeps its per-part reason), is marked down: its parts skip the
  query and the plan lists one line `<lib>: server unreachable (N parts)` (a skip project-wide, a refusal for a selection).
- The review opens at once on the click (`LibraryUpdateReview(apply:)`, state `.scanning`: spinner "Checking libraries…" and
  Cancel); `finish(_:)` moves it to `.review`, or `.upToDate` ("Everything is up to date", or "Everything else is up to date"
  above the SKIPPED lines; Close only); `fail(_:)` to `.failed` (message in the modal, Close). The selection path keeps
  `init(plan:viewer:)`.
- Apply rechecks the guards through `sheetEdit`, then `updateFromLibrary(_:skipping:as:)` (one "Update from Library" undo
  step per sheet); open tabs follow the publications; pin notes and refusals go to `BoardViewModel.error`.

### Limits

- Every project sheet is opened and scanned per plan (as Annotate); a same-code part added to an unlisted sheet after the
  plan is not caught by the stale check.
- A pin moved in the library leaves wires at its old end unconnected (reported only).
- DbLib rows are found by exact key in the recorded table only.
- The change list does not compare graphic records' property dictionaries or fonts, other part record keys (`libraryKeys`
  beyond description and design item ID), pin keys outside name / type / hidden / length / orientation (symbols, swap
  groups, description), model data (pin maps, data files, description), or pins moved / gone / new outside the shown part
  and mode (each such change is still applied).

## Synchronize Sheet Entries and Ports

`Schematic/SheetSync.swift`, both directions.

- `SheetSync.differences` matches a sheet symbol's entries (record 16) with the child sheet's ports (record 18) by name, case
  ignored, and lists entries without a port, ports without an entry and pairs whose `IOTYPE` differs.
- `SheetSync.edits` turns checked rows into one edit list per sheet:
  - Entry -> Port adds the missing port (`altiumDefault(.port)`, 500 mil, style 3) in a column 1000 mil inside the child's
    left edge (right edge for an output), 200 mil below the lowest port whose span crosses that column, the next column
    inwards (1000 mil apart) once it would pass the 1000 mil bottom margin; or renames and retypes every port of that name.
  - Port -> Entry adds the missing entry (`altiumDefault(.sheetEntry)`, `place(on:side:distance:)`) on the symbol's left side
    (right for an output), 100 mil below the lowest entry there, the symbol growing down when too short (refused when it has
    bottom-side entries); or renames and retypes the entry.
  - An unmatched entry paired with an unmatched port is a rename either way. `IOTYPE` is copied as stored. A port named twice
    is refused.
- `ProjectSession.sheetSyncPlan(sheet:symbol:child:)` / `synchronizeSheet(_:_:)`: version tokens bind Apply to the listed
  sheets, both edit lists pass `capability` before either applies, then one undo step per changed sheet (parent first; a
  child refusal after the parent applied says so).
- UI: `syncSheetEntries` (Design menu only; enabled as Annotate) opens `SheetSyncDialog` (`SwiftiumEditorSchematic`) /
  `SheetSyncDialogView` (app): rows with a checkbox, a direction picker for type differences and pairs, a port picker on
  entry-only rows (a port paired with one row is not offered to another). A failed Apply keeps the list; a stale plan
  (`SheetSyncPlan.staleRefusal` or a stale version) refreshes it with the reason; Refresh reloads it.
- Limits: harness entries match like plain entries (no harness type check); a name with several ports of different types
  compares the first; ports are placed without checking for objects already in the column; a sheet symbol naming its own
  sheet is refused.

## Compile and writes

- Hierarchy / Repeat, compile / ERC, search / replace, annotation and variants are shared project operations.
- Compilation waits 300 ms after edits and is held during gestures; a failed compilation leaves stale last-good results.
- Fonts append without renumbering old entries; image edits rebuild Storage / header counts, with linked assets in history
  and recovery. Source definitions and opaque dependencies stay preserved or refused. See
  [session/save contract](session-and-control.md).

### Edit commit check

- A sheet session validates each edit with `SchematicDocument.checkWritable(_:editing:)` (`AltiumFormats/Schematic/SchematicDocumentWriter.swift`, called from `SheetEditing.swift`) against the previous published version. When the edit keeps every existing record's liveness, owner and kind, the drawing order (added
  records inserted anywhere), the images and the copied records, only changed and added records are encoded
  (`Table.slotsThatMayDiffer(from:growing:)`), plus kept records whose stored `OWNERINDEX` gets longer or is newly written;
  order checks run only when records were added.
- Whole check: any other edit (including one that changes or adds a kind 30 record), a damaged sheet, a stream with trailing
  bytes after its last record, or a FileHeader / Additional stream with no complete record.
- `normalizeWiring(comparedTo:)` takes the touched records from `slotsThatMayDiffer` (whole-page compare only as fallback) and
  returns at once when no changed record among them, before or after, is a wire, bus, signal harness, pin or junction; the
  library geometry diff and history cost walk the same slots.
- The renderer patch reuses unchanged groups of a sheet scene whose texts only moved ([pcb-editing](pcb-editing.md)
  "Renderer reuse"). Open: the reload (scene rebuild of the whole sheet) and the drag commit are over target.

## Status bar

A sheet or library tab has the bottom status bar (`CanvasStatusBar`, [editor UX](../editor-ux.md) row Status bar) in place
of a canvas pill and error strip: cursor, grid, zoom and the one current message (sheet or library `error`, red, cleared
after 8 to 20 s by its length unless raised again, on Dismiss, or by the next successful edit, undo / redo or save).

<a id="limits-and-known-bugs"></a>
## Contracts and limits

- ERC checks without a known Altium TypeN key stay Warning.
- Precise fractional joint handling, opaque ObjectDefinitions, unsupported pin / child structures and some field semantics
  stay refused.
- Images: 16 MiB input / decoded BMP, 8192-pixel side, 16 MP; transparency flattens white; EXIF rotation refuses; no PDF /
  SVG import. Linked asset conflicts refuse; no universal atomicity.
- A linked image placed from a picked file gets a unique file name (`stem-8hex.ext`, `SheetImage.template(uniqueName:)`);
  linked images are published before the sheet bytes. The editing session records the unique-named files its saves newly
  created (an existing identical file is reused, never owned) and deletes them when a failed or cancelled save leaves them
  unpublished, or after a later save whose document no longer references them (undo, delete); other files are never deleted
  and no other sheets are scanned. Ownership lives in the open session (a closed and reopened sheet leaves its files alone);
  Save a Copy gives up ownership of the files the copy references.

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- Deferred: [planned work](../tracking/deferred.md#planned-work-and-qualification),
  [source shortcuts](../tracking/deferred.md#source-shortcuts).
- Editor contracts: [editor UX](../editor-ux.md#d-tools).
