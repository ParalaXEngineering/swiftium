# Template document (app)

Scope: a `.PrjTpl` open as a workspace tab: open and grants, navigator, pages, the shared page views and bottom bar, each
page's state and edits, the template unit, commands, debug hooks and identifiers. Session APIs: [project-templates](project-templates.md),
[project-creation](project-creation.md), [template-sheet-content](template-sheet-content.md), [template-boards](template-boards.md).

<a id="template-document"></a>
## Open, tab and grants

- `BoardViewModel.openFile` routes a `.prjtpl` path (before the folder-as-project branch) to `openTemplate`: one
  `DocumentTab(template:)` (kind `.template`) with a `ProjectTemplateViewModel` in `templates`, selected on Home; the folder
  is read and checked off the main actor (`ProjectTemplate.load` then `check(in:)`). Reopening selects the open tab (a failed
  one reloads); a failed load keeps the tab with its error on Home. Only the latest load of an open tab publishes (a
  generation counter). A successful open records the template as last used (bookmark `lastProjectTemplate`) only if its tab
  is still open and no newer template open started meanwhile in any window. Not in Open Recent.
- The window title of a selected template tab is the template's name (`BoardViewModel.windowTitle`).
- Grants: `openTemplate` starts the picked URL's access and leases it to the template's owner, shared over the folder;
  `closeTab`, Close All and the window's deinit call the model's `close()`, which releases it and stops any load from
  publishing. Each load leases the folder for its own read, so a close mid-read ends access only when the read finishes.
  Duplicate leases the picked parent and the source's grant for the write; the copy's tab keeps the parent through its own
  lease.
- Every template edit (sheet, library, stackup, rule, via, board, unit, sheet template, fab profile) shares one busy state
  (`stackupBusy`; `ruleBusy` reads it): one edit at a time, run detached under a folder lease, then reload; a second edit
  while one runs is refused ("Another edit is running"). `ProjectTemplateViewModel.editRules(error:)` (takes the error's key
  path; default `ruleError`) is the one single-edit path. A Session refusal shows verbatim in red on the page.
- Built-in templates show the banner `template-builtin-banner` ("Built-in template. Duplicate it to edit.", with
  `template-builtin-duplicate` = the Duplicate Template command) above every page.

## Navigator and pages

- A "Project Templates" section above Projects lists open template tabs (collapse key `template.<path>`); children Home;
  Schematic (Sheet Template, Default Sheets); Library; Board (Board Templates, Stackups, Vias); Rules; Outputs, with counts
  (groups collapse by `template.Schematic.<path>`, `template.Board.<path>`; the Vias count is the number of vias in the file).
  A child row opens or selects the tab and sets its page.
- Home (`Project/ProjectTemplateBrowser.swift`): the error, the last check's issues ("Template check", `template-issues`) and
  8 cards (Sheet template, Library, Vias, Default sheets, Stackups, Board templates, Rules, Outputs; a DbLib shows "connection
  not checked" and never connects; a read error replaces a card's rows; Rules: "N rules" or the read error, "<merged> rules ·
  <duplicates> duplicates" and Show rules, which opens the Rules page; excluded entries dimmed, the default starred; tiles show
  Done or Not set). Card button ids `template-home-<card>-action` (sheets, boards, rules; Show rules
  `template-home-rules-result`).
- Home summary = the bottom bar information, 8 rows (`ProjectTemplateViewModel.homeSummary`) and Units: A new project will
  contain ("N sheets · 1 board" or "no board"), Default stackup (name · thickness), Rules ("<merged> from <N> files"), Vias ("N
  types · <default> by default"), Referenced files, Component database, Modified (template.json date), Template structure
  (Valid / N problems). No "Used by" (created projects keep no template information).

<a id="page-views"></a>
## Page views

Every page but Home is the browser's `pageShell`: error lines, the page's list column (the `ProjectTemplate*Page` structs
are only that column and own the page's sheets, pickers and `barRequest` handling) and its detail, the app's real document
view on the template's data:

| Page | Detail view |
|---|---|
| Sheet Template, Default Sheets, Board Templates | `TemplateCanvas` (`Swiftium/Project/ProjectTemplateBrowser.swift`): the document tabs' `DocumentCanvas` (Metal) on `ProjectTemplateViewModel.previewScene`, read-only; Board Templates adds the layer rail (`.layerRail`) on the scene's layers named as in the file (`previewLayerNames`, else `LayerRail.standardName`). One `TemplateCanvas`, never unmounted between the three pages. |
| Stackups | `StackupEditor` (the Layer Stack tab's view), editable, on the selected `.stackup` (`ProjectTemplateStackupDetail`) |
| Vias | `StackupCutaway(stack:selection:mode:unit:via:)` on the drawn stackup (`ProjectTemplateViaDetail`) |
| Rules | `ConstraintManager` (the Design Rules tab's view), read-only, on the selected `.RUL` (`ProjectTemplateRuleDetail`) |
| Outputs | `OutJobEditor` (the Outputs tab's view) on the selected job, editable, nothing generated (`ProjectTemplateOutputDetail`) |
| Library | the link detail (`ProjectTemplateLibraryDetail`) |

- Detail buttons that need a page's presenter go through `barRequest` (`locateImage`, `sheetTemplateHelper`,
  `importSheetTemplate`, `chooseLibraryFile`).
- Prepared ahead: after each load the browser runs `loadPreview`, `readRules` and `openOutputJobs` (`.task(id: revision)`),
  each the selected item first. While the selected item is not ready the window bar's subtitle ends in "Loading…"
  (`pageLoading`).
- Preview loader (`ProjectTemplateViewModel.loadPreview`): `previews` holds every canvas item's last build by item
  (`sheetTemplate:<path>:<missing images>`, `sheets:<index>:<name>`, `boards:<path>`) with the `modified` stamp and a unique
  revision. `previewKey` (`PreviewKey`: item and stamp) is the page's selection; nil on other pages, with no or an unreadable
  sheet template or board. `previewScene`, `previewError`, `previewLayerNames`, `previewRevision` read the selected item's
  build: an item not built yet has none (the canvas shows its background, never the previous item:
  `previewDrawsAnotherItem`); the same item shows its previous build while an edit's rebuild runs (`previewLoading`). Builds
  run detached within a folder lease: a board through `ProjectTemplate.board(at:in:)` then `PCBScene(board)`; Sheet Template on
  each report's `sheet`, Default Sheets on `ProjectTemplate.previewSheet(_:in:folder:)` (the content SchDoc or a new sheet of
  the sheet's size, then its sheet template; nothing written), both through `SchematicSceneBuilder.build(_:sourceName:theme:)`
  (no project, so `=Name` strings resolve as on a lone sheet; theme = `DisplaySettings.theme`). A newer load's stamp stops a
  run; a build in flight still publishes. The Default Sheets canvas always draws a sheet once the template is loaded.
- Canvas: `TemplateCanvas` passes `DocumentCanvas(keepsCanvas: true)`: one `BoardCanvasView`, mounted even with no scene,
  whose `show` keeps the drawn renderer until the new one is installed; a scene of another document (also a rebuild of the
  same item) takes a fresh camera and fit at install (`BoardCanvasView.adopt`; `previewControls.fitAll` is set once at init).
  The browser starts every built item's renderer ahead (`prepareRenderers` into `CanvasControls.preparedRenderers` by
  revision; `start` / `show` install a prepared build). An item's message (no sheet template with Generate / Import,
  unreadable file, no sheets, no board, the build's error `template-preview-error`) covers the canvas. The item's Measure is
  cancelled on item change. The canvas takes the keyboard when it mounts.
- Zoom: the canvas's own; a click picks nothing (no editor attached; every `CanvasControls` pick, edit and rectangle callback
  is nil). View menu Zoom In / Out / Fit act on it (`CommandContext.controls` returns
  `ProjectTemplateViewModel.shownCanvasControls` = `previewControls` while `previewKey` and `previewScene` are set); the bar has
  no Zoom menu. Measure and Units work on those pages (on iPad the canvas capsule shows Measure); measuring has no snap
  anchors.
- Page pickers are the window toolbar's (`EditorShell.tabViews`), shared with document tabs: Layers / Impedances / Drills
  (`stackup-page`) and the 3D / Section / 1:1 cut-away (`stack-cutaway-mode`) on the Stackups page when the selected file reads
  (`EditorShell.stackViews`); the cut-away picker alone on the Vias page while a via is drawn, bound to the shell's
  `stackPage` and `stackCutaway`; By Object / By Rule (`constraints-page`) on the Rules page on a readable file
  (`EditorShell.constraintsPage`), bound to the template's `ruleConstraints` (starts on By Rule).
- Limits: Board Templates canvas uses `PCBScene(board)` without the Settings mask defaults or a board / project
  special-string context; template sheet previews do not redraw when the schematic theme changes (until another item or an
  edit).

## Bottom bar

- Every template page, Home included, has the common bottom bar (`SelectionBar` through `EditorShell.selectionBar`): the
  information is `ProjectTemplateViewModel.selectionInfo` (kind, title, subtitle, the item's facts in Properties, the page's
  facts in a second column titled Template, `SelectionBarFacts.secondTitle`); the right-end cluster is
  `EditorCommand.cluster`, which returns `ProjectTemplateViewModel.barCommands` on a template tab
  (`SwiftiumEditorWorkspace/Project/ProjectTemplateBar.swift`; past six cells the More menu holds the rest).
- Commands that need a page presentation (title block helper, file importers, inline rename, delete confirmation) set
  `barRequest`; the page handles it in `.onChange(of: model.barRequest)` and clears it.
- Cluster per page: Home: Units. Sheet Template: Edit in Helper, Add or Replace… (Generate… / Import…), Remove. Default
  Sheets: Rename, Kind, Size, Template, Content (Copy a .SchDoc… / Clear), Move Up, Move Down, Remove (Kind and Remove not on
  the root). Library: Mode (Link / Copy), Remove. Boards: Open the PcbDoc. Stackups: Duplicate, Import from a PcbDoc, and the
  layer / profile / symmetry commands (below). Vias: Edit, Duplicate, Delete (asks to confirm). Rules: Export .RUL. Outputs:
  none.
- Information columns: `SelectionBar` (`Swiftium/Workspace/SelectionBar.swift`) wraps its columns (`infoColumns`) in
  `ViewThatFits`: side by side when they all fit whole, otherwise the narrow bar's presentation (one column, its header a menu
  of every column, `folded`); no column is cut; no per-page rule. The information is plain text (no check colours).
- Nothing selected on a page: `selectionInfo` returns kind "Template page", the page title, a pluralised count line ("0
  links", "1 stackup", "2 stackups") and the page facts as the Template column (`sheetFacts`, `librarySummary`,
  `boardSummary`, `stackupSummary`, `viaSummary`, `outputSummary`). Only no template loaded returns nil (No Selection).

## Default Sheets page

`Project/ProjectTemplateSheetsPage.swift` (`template-sheets-page`; no model state beyond a local row selection,
`model.sheetSelection` drives the canvas):

- Table "Default sheets" ("Created in this order in every new project"): number and name (`template-sheet-row-<index>`
  selects), template (the sheet's own, else the schematic's; else the sheet size) and Content. Drag reorder
  (`template-sheet:<index>`, root fixed), inline rename (commits only on Return; click-away or Escape drops it; `renaming`
  stays stale after a reorder), Kind chip menu (None, Cover, Block diagram, Harness, Mechanical, Revision, Classes; an unknown
  stored kind shows "Custom: x"; the root shows a locked Top), Size, Template (`Templates/*.SchDot`), Content (Empty / file /
  "<file> missing" on a red row), + Sheet (`AddSheetSheet`).
- Sheet edits report into `sheetError`. Create Project is not disabled for a missing content file; the row is red and the
  Check reports it.
- Bar: Created as (from `sheetFileNames`), Kind, Size, Sheet template, Content, Root; page facts Sheets, Kinds, Content, Sheet
  templates, Check ("No conflict", else the duplicate-name, root-sheet and sheet-name messages of the last check, picked by
  message prefix in the view).

## Library page

`ProjectTemplateLibraryPage`: links list; + Link (From Libraries settings: the enabled `LibrarySettingsModel.shared` entries
of a template library kind, used with `SecurityScopedAccess` at the registered path; Choose file... through
`.fileImporter`); "Create a library local to the project"; link details (Link / Copy segmented, the DbLib relative-database
note, Remove). `libraryLinks` (`ProjectTemplate.libraryStatus`) is read with the template; `libraryRows` gives name, kind and
status ("Found", "Missing", a DbLib "Found; connection not checked"); `librarySummary`: Links, Copied, Linked, Local
library. Edits report into `libraryError`. A sandboxed copy of a file the app has no grant for fails with the Session's read
error.

<a id="stackups-page"></a>
## Stackups page

`Project/ProjectTemplateStackupsPage.swift`; state and actions in `ProjectTemplateViewModel`.

- Left: "Stackups" with the "+ Stackup" menu (2-, 4-, 6-layer starter; "Fab profile…"), "Stackups/ folder · N files", every
  entry (included or not) under "Rigid" and "Flex and rigid-flex" (several substacks; an empty group is omitted): include
  box, a side-view glyph (one bar per copper, core and prepreg layer), file base name, total thickness or the read error in
  red, a star on the default. No entries: "No stackups in this template." with + Stackup and Import.
- Each file is read with `StackupFile.read` inside the tab's load (same detached task, folder lease and generation); a file
  the check reports missing, unreadable or outside the folder (`Issue.isFileAccess`) is not read and shows the check's
  message; other check errors on the entry (an excluded default) still read it. Include, the star (sets the default, or
  clears it on the default) and the adds (name prompt, starter names unique-suffixed) run the Session edits; a picked
  PcbDoc's access is started for its read; an added entry is selected; a refusal shows as `template-stackup-error`. The star
  acts on the loaded page's view, so a default another process changed since the load is cleared too.
- Right: the selected entry in `StackupEditor` as a standalone `.stackup` tab shows it, filling the column, editable
  (`StackupFileDetail` keeps one `StackupFileEditor` per file, `editor: any StackupEditing`), no profile or drill rules, the
  file's spans as the stack's drill pairs on Drills, the template unit (`fixedUnit`), a fresh view per file.
  `StackupContent.isStackupFile` gives Drills the file wording ("The file saves no drill pair/process", pairs from the file's
  spans, via types need a board's vias). An unreadable file shows its error instead.
- Template column facts of the selection bar: Stackups count, Included and the default, Selection layers and thickness, Symmetry ("Symmetric" or the
  `asymmetry` text in orange), Format, Import. Name, layers, thickness and what the file supplies are the selection bar's.
- `StackupEditing` protocol (`SwiftiumEditorPCB/PCB/StackupEditing.swift`: the calls the view makes; `PcbConstraintsModel`
  conforms for board tabs; `StackupFileEditor` is the file backend, edits queued in commit order). Each committed field is one
  write of the `.stackup` (`StackupFile.edit`: read, apply `StackupText.apply(PcbConstraintEdit)` from
  `AltiumFormats/PCB/StackupTextEdit.swift`, one staged write only when the bytes change, refused when the file changed on
  disk), run by `ProjectTemplateViewModel.editStackupFile` within the template folder lease, then the tab reloads its row and
  summary.
- Edits: names, thickness, material, Dk, Df and dielectric type on Layers; profile target and tolerance and per-layer width and
  gap on Impedances; Add Profile / Remove Profile (`stack.addProfile` / `stack.removeProfile` from
  `ProjectTemplateViewModel.stackupProfileCommands`, the board's `AddProfileSheet` and confirmation, one write each); Add Layer
  Above / Below, Delete Layer, Move Layer Up / Down (`stack.addAbove`, `stack.addBelow`, `stack.deleteLayer`, `stack.moveUp`,
  `stack.moveDown` from `ProjectTemplateViewModel.stackupLayerCommands` with `StackupLayerFacts` refusals; the board's
  `AddLayerSheet` (kind, optional name; `StackupEditing.addStackLayer`) and confirmation (`StackupFileEditor.confirmDelete`);
  one write each; the new layer is selected, a delete selects the surviving copper neighbour, a move keeps the selection on
  the layer; `StackupFileEditor.moveLayer`).
- Only the edited values change (same keys and order, every other entry byte-identical; lengths in the saved unit, Dk / Df
  with the saved decimals), except that an edit of a line's solve inputs drops that line's saved solver results
  (`IMPEDANCEERROR`, `_ELECTRICPARAMS_*`; widths, gaps and line types stay).
- Move Layer swaps the two copper `LAYER_V8_` rows with their keys. Add Layer writes default rows in the shape (keys, order)
  of the file's neighbour rows: a signal named the lowest free `Layer <n>` (a plane keeps the standard name),
  `COPTHICK` / `$LSM$Thickness` `1.378mil` in the row's unit, `$LSM$Weight` `1oz` and `$LSM$Material` `CF-004` where the copied
  row saves them; a prepreg `Dielectric <n>` (lowest free name; `DIELTYPE=2`, `TYPEID` prepreg, `PP-006`, `2.8mil`, Dk 4.1,
  Df 0.02 in each saved key with the saved decimals); new GUIDs; the copied rows' `$LSM$Material.*` details are dropped.
- An add between an impedance line and its reference is allowed: the line keeps its layer and reference GUIDs and width, its
  solve dropped; Swiftium's estimate refuses it ("The reference skips the copper layer X") until its reference changes; the
  editor shows the board's notice (`StackupFileEditor.notice`).
- Symmetry (`stack.symmetry`, "Symmetry", checked when the file's `LAYERSUBSTACK_V8_<i>SYMMETRIC` / master `SYMMETRIC` is
  True) sets every such key the file saves (none added: a file without one refuses on); on is refused while the stack is not
  symmetric ("The stack is not symmetric: <a> and <b> differ in <x>."); an edit that breaks symmetry sets them False in the
  same write; a lock on an already asymmetric stack is left as saved.
- Profile enabled (Impedances page's profile Enabled checkbox and per-line On column, `PcbConstraintEdit.profileEnabled`): a
  `.stackup` has no enabled flag and keeps only enabled lines: disabling removes the profile's `TRACEIMPEDANCE_V8_` lines
  (all, or the one layer's) and renumbers the remaining lines from 0, each keeping its keys and order; the
  `IMPEDANCEPROFILE_V8_` block stays. Enabling a line the file has changes nothing; a layer (or a whole profile) without a line
  is refused, nothing written ("A .stackup keeps no line for a disabled layer (<name>); a new line needs a solved width, so it
  is not added here. ..."): `AltiumFormats` has no impedance solver.
- Refused, nothing written, reason shown (`template-stackup-edit-error`): rigid-flex (several substacks, also the view's
  `stackRefusal` banner), per-substack `$LSM$` overrides, `$LSM$Material.*` keys, disagreeing twins, duplicate keys, stale
  references, copper weight, rules; for Add / Delete / Move Layer also the board's refusals (top or bottom layer, no
  dielectric to copy or take, a name taken, 30 Mid-Layers / 16 planes, a via span ending on the layer or not thru, an
  impedance line on, referenced to or across the layer, each naming what).
- CLI: `swiftium stackup edit FILE.stackup [--layer-name OLD=NEW]... [--thickness|--dk|--df LAYER=V]... [--profile P [--target
  OHM] [--tolerance PCT] [--layer L] [--enabled on|off]] [--add-layer ANCHOR[:below][:plane][=NAME]] [--remove-layer L]
  [--move-layer L=up|down] [--symmetric on|off] [--out NEW.stackup] [--json]` runs the same `StackupFile.edit` (layers added
  or removed after the field edits, names last, the target after the tolerance, symmetry after the other edits; `--out` writes
  a new file through `StackupFile.write`, refused when it exists; a saved value writes nothing); `impedance add|remove
  FILE.stackup`.
- Limits: no undo; copper weight is not edited; most material edits on Altium-saved stackups are refused (`$LSM$Material.*`); a
  profile retarget renames an automatic profile name and does not update template rule files; two fields of one layer
  committed before the reload can be refused as a stale reference (the reason shows, nothing is lost); re-enabling a removed
  impedance line needs a board (V9 keeps the line) or a native editor.

<a id="boards-page"></a>
## Board Templates page

`Project/ProjectTemplateBoardsPage.swift`; state in `SwiftiumEditorWorkspace/Project/ProjectTemplateBoards.swift` (`boardPage`
on `ProjectTemplateViewModel`); Session `SwiftiumSession/Project/ProjectTemplateBoards.swift`.

- The tab's load reads every board entry's PcbDoc (`ProjectTemplate.readBoards`; a file the check reports missing or
  unreadable shows the check's message). Rows "By size" and "By standard" (a size equal to a `BoardGenerator.Standard` spec
  within 0.1 mm, either orientation). Bar: File, Outline, Holes, Layers, Source, Check, Layers used; Open the PcbDoc
  (`BoardViewModel.openFile`).
- "+ Board" (`template-board-add`) opens `GenerateBoardSheet`: Size | Standard; width x height, corner radius, holes
  (`holePreset`: None, M2, M2.5, M3, M4, Custom; `setHolePreset` fills diameter from `BoardGenerator.holePresets` and inset =
  diameter + 1; None clears both; default M3 = 3.2 / 4; Size mode only), edge margin, Templates layer (default on), fab profile,
  file name (default the standard or "WxH" from the typed text, unique-suffixed), Will write. Create runs
  `ProjectTemplate.addBoard` detached under the folder lease, reloads and selects it; Create closes the sheet, a refusal stays
  in it (`template-board-error`).
- Form (`BoardForm`): `fab` (nil = None; Eurocircuits; JLCPCB), `fabClass` (Eurocircuits 6C, 6D, 8D, 8E; JLCPCB one
  "Standard", `FabProfile.named` maps it to `standard-2L` on 2 layers), `layers` (`setFab` goes back to 4 when the new fab lacks
  the count), `thickness` (default first; a layer change keeps an offered thickness, else takes the first), `buildUp`
  (`effectiveBuildUp` drops a pick no longer offered), `templatesLayer`, `unit` (set by each load; a change converts the typed
  lengths; `options()` parses them in the unit and rounds to 1 µm (`BoardForm.millimetres`); a decimal comma is accepted only
  where the locale uses it; a field that does not parse: "<Field> is not a length: <text>").
- Will write: `willWrite` = `Boards/<file>.PcbDoc` then each `fabProfilePlan` item with `new`, `exists` or `exists, moved
  first`. `refreshFabPlan` reads the manifest and the via library off the main actor (`.task(id:)`, and `addBoard` after the
  reload; no folder lease); a stale answer is dropped by `planKey`; the old plan stays shown until the read ends.
- Warning: `thicknessWarning` (amber, Create stays allowed) when the thickness exceeds `rules.maxThickness` (reached only by
  tests); a layer count the fab has no build-up for shows an amber line and an empty plan (Create then writes the board
  without a fab). `addBoard` passes `(profile, layers, thickness)` as `fab:`.
- Summary "New boards use" = what Create would use, not the selected board's own stack.
- Limits: a free-form outline's facts read as its bounding box with the largest arc as corner radius; Holes counts every pad
  with a hole, footprint pads included; the fab item names in "Will write", the stackup tags and Session via refusals stay in
  mm; a stackup refusal from `addFabProfile` shows as `String(describing:)`.

## Fab profile picker

`FabProfilePicker.swift`, a sheet from the Stackups add menu "Fab profile…" and the Rules page "+ Fab profile"; Workspace
`ProjectTemplateViewModel.addFabProfile` / `isFabProfileAdded`.

- `isFabProfileAdded` = a rule entry and a stackup entry carry the profile's `fab` / `profile` tags (the via is not checked;
  the layers / thickness / build-up overload uses the build-up's tag). Add is disabled for an added row and while
  `stackupBusy`. `addFabProfile` takes the single-edit slot (`editStackups`, or `editRules` with `onRules`), reloads; a refusal
  shows on the page it opened from.
- Footer "Values from the fab's published tables; keep a margin above them." Label (`template-fab-picker-label`): "Other
  rules sourced from the fab's tables." (or the Assumed sentence), then "Altium defaults: <keys> (the fab publishes no
  value)." for values with provenance `.altiumDefault`. The orange tint marks assumed values or a derived build-up.

<a id="outputs-page"></a>
## Outputs page

`Project/ProjectTemplateOutputsPage.swift`; state in `SwiftiumEditorWorkspace/Project/ProjectTemplateOutputs.swift`
(`outputPage`); Session `SwiftiumSession/Project/ProjectTemplateOutputs.swift`.

- The tab's load parses every output entry's `.OutJob` (`ProjectTemplate.readOutputs`, `OutputJob(contentsOf:)`; a file the
  check reports missing or unreadable shows the check's message, a parse failure its error). Rows: include box, name, "N
  outputs" or the read error in red.
- Centre: a note (`template-output-note`: edits are saved to the template's file; generation is off because a template has no
  sources, variants or output folder), then `OutJobEditor(model:variants: [], ercErrors: nil)` on
  `ProjectTemplateViewModel.outputsModel(_:store:)`: the file opened as a lone-document project (`ProjectSession.open(document:)`)
  under its own `OutputsModel(tab:project:)`, the editor from `DocumentStore.shared` (one per canonical file), opened ahead for
  every readable job by `openOutputJobs` into `outputJobs` and kept while the tab is open (stopped at `close` or when the entry
  leaves the manifest).
- Edits are saved in place under the folder's lease once queued edits land (`saveOutputJob`, `OutputsModel.saveIfDirty`), then
  the tab reloads; a clean job writes nothing; a refused save shows "Cannot save <file>: <reason>". Grant Access, Choose
  Folder, Generate, Generate All and the folder commands are off (`OutJobEditor(canChooseFolder: false)`).
- Summary: Outputs ("N active jobs of M"), Copied at creation (= included jobs).
- Limits: the autosave refuses a second edit while a save runs; the shared editor is cached per path, so it is stale after an
  outside change and can autosave a job already dirty from another window; `interruptedSave` is not wired; an edit pending
  when the tab closes is saved after `close()` and may be refused; source and layer pickers list no documents; undo / redo are
  not reachable.

<a id="vias-page"></a>
## Vias page

`Project/ProjectTemplateViasPage.swift`; state in `SwiftiumEditorWorkspace/Project/ProjectTemplateVias.swift` (`viaPage`).

- The tab's load reads `ProjectTemplate.readVias` in the same detached task, folder lease and generation as the stackups (a
  `vias.json` is shown through its in-memory conversion; nothing written until the first via edit). Format shows "converted to
  .PvLib at the first edit; drops <name> (blind or buried), ..." for a vias.json.
- Left: rows in file order under "Through", "In pad", then "Pads (read only)"; red (incompatible) or orange (warning) dot when
  any included stackup reports it; default star (sets or clears the default). Duplicate (a copy named "<name>_2", the first
  free number, never the default; `duplicateVia`) and Edit. No file: "No via templates in this template." with + Via; a read
  error replaces the list.
- Centre: the via drawn by the Drills cut-away through the drawn stackup (the chosen one, else the default, else the first
  included): overlay `ProjectTemplateViewModel.viaOverlay(_:in:unit:)` (a pure `StackupCutawayGeometry.ViaOverlay`; hole and pad
  in mm). The mode is the toolbar's cut-away picker; a click on a compatibility row picks the drawn stackup. A via whose span
  the stack lacks shows its compatibility message instead (one above the aspect ratio limit is still drawn); no stackup: "No
  stackup to draw the via in.". The cut-away draws the barrel and the two end pads only.
- Right: compatibility per included stackup (none: "No included stackups in this template.").
- Edit sheet (`ModalShell`; + Via starts a through via, drill 0.30 mm, pad 0.60 mm): Name (read-only: the dynamic name of the
  typed size, or the via's own name), Description, Drill, Pad, Tenting, Remove unused pads, Plane anti-pad (empty = rule
  default), Via in pad, IPC-4761 type; lengths typed in the template unit, stored in mm. Save runs `addVia`, or
  `updateVia(named:in:_:)` with only the fields changed in the sheet (an unchanged length text keeps its stored value; fields
  changed on disk meanwhile are kept); Delete (confirmed). The sheet edits the top pad only (CLI `--middle-pad` /
  `--bottom-pad`). After a save the page reloads and selects the saved via (only when that reload published and no other via
  was chosen meanwhile); row actions resolve the via by name. A new via or a duplicate whose name is taken gets `<name>_2`; a
  dynamic name that collides is refused ("Duplicate template name"). Refusals stay in the sheet (`template-via-form-error`) or
  show as `template-via-error`; a save while another edit runs or after the tab closed is refused, never treated as saved.
- Limits: the star toggles from the loaded page, so a default changed by another writer since the load can be cleared; a
  rename that removes the selected via while the user selects another can select the renamed via.

<a id="rules-page"></a>
## Rules page

`Project/ProjectTemplateRulesPage.swift`; state in `ProjectTemplateViewModel`, report from `readRules` inside the tab's load.

- Left: "Files, highest priority first", one row per manifest entry: drag handle (drop on a row moves the entry; context menu
  and VoiceOver Move Up / Move Down), include box, "N rules" or the read error in red, the 1-based priority; excluded rows
  dimmed. "+ .RUL File", "Import from a PcbDoc" (name prompt, unique-suffixed), "+ Fab profile". A row press selects the file
  (`ruleSelection`, kept across reloads). No entries: "No rule files in this template.".
- Right: the selected file in `ConstraintManager`, read-only (`editor: nil`), on `ConstraintsContent(view:
  PcbConstraintView(rules: <the file's rules>, classes: none, stack: <the default stackup's stack, else an empty one>, nets:
  []), profiles: [], classCount: 0, pairCount: 0)`, read by `ProjectTemplateViewModel.readRules()` (every file, the selected
  first, `RuleFile.read` detached under a folder lease, into `ruleContents` by path; again after every published load; keyed on
  `revision`: the previous read is shown meanwhile, and an unreadable file is not read again).
- Export writes the merged rules to "<template name> Rules.RUL" in a picked folder (exclusive write, folder grant leased);
  disabled while an included file has a read error (`exportRules` refuses with "Cannot export: <file> could not be read") and
  when the merge failed.
- Limits: the page shows one file, not the merge, and no merge error (Home's Rules card does; the CLI `template rules list`
  prints the merge rows); its Design Rules view shows values in the app unit (`ConstraintManager` has no fixed unit); no
  toolbar search on template tabs.

## Template unit

- One template-wide unit (`unit` key); Vias, Stackups and Boards show every length in it; Rules, Default Sheets and Sheet
  Template show none. The template's generated boards display it (`ProjectTemplate.addBoard` sets `BoardGenerator.Options.unit`);
  boards already in a template are not rewritten when the unit changes.
- Workspace (`ProjectTemplateViewModel.swift`, "Unit"): `unit` (mm when absent), `setUnit(_:)` (through `editRules`, refusal
  in `unitError`, then reload), and the one formatter: `length(mm, unit)` ("0.3 mm", "11.81 mil"; mm up to 4 decimals, mil up
  to 2; current locale, no grouping; `LengthUnit` is Codable), `number(mm, unit)`, `millimetres(text, unit)` (a number in
  `unit` or text naming mm / mil, to 0.1 µm, nil when not a length). `viaSizes(via, unit)`, `StackupRow.unit` and
  `BoardRow.unit` carry it to the row texts. The embedded `StackupEditor` takes `fixedUnit` = the template unit (nil elsewhere:
  the app unit setting).
- Home's Units menu, mm | mils (cluster `template-units`, disabled on a built-in and while an edit runs; refusal
  `template-units-error`).

## Commands

`EditorCommand`, File menu and window toolbar, only on a template tab:

- `template.check` (re-reads and checks, switches to Home), `template.duplicate` (folder pick; `duplicateTemplate(_:into:)`
  writes `<Name> Copy.PrjTpl` with `ProjectTemplate.duplicate` and opens the copy; a refusal shows on the source's Home),
  `template.create-project` (enabled once loaded; [project-creation](project-creation.md#create-project-dialog)).
- Share (`template-share`) is a `ShareLink` on the template folder.

## Debug hooks

`-openTemplate <folder.PrjTpl>` (`~` expands), `-templatePage <home|sheetTemplate|sheets|library|boards|stackups|vias|rules|outputs>`
(with `stackups`, `-templateStackup <index>` selects that row, 0-based, manifest order; with `vias`, `-templateVia <index>`
(0-based, file order) and `-templateViaEdit 1` opens the edit sheet on the selected via, by default the default or first);
`-templateCreate 1` opens the Create Project dialog, `-templateCreateLocation <folder>` preselects its location. Screenshot
hooks `-templateHelper`, `-templateFabPicker`, `-templateAddSheet`: [gui-handoff](../gui-handoff.md).

## Accessibility identifiers

| Area | Identifiers |
|---|---|
| Settings | `settings-templates-folder` |
| New template | `new-template-create`, `new-template-dialog`, `new-template-folder`, `new-template-name`, `new-template-remember`, `new-template-start` |
| Chooser | `template-chooser`, `template-chooser-change-folder`, `template-chooser-choose-folder`, `template-chooser-create`, `template-chooser-edit`, `template-chooser-new`, `template-chooser-open`, `template-chooser-row-<name>` |
| Create Project | [project-creation](project-creation.md#create-project-dialog) |
| Tab | navigator rows `template-nav-<page>`, main area `template-browser-<page>`, `template-builtin-banner`, `template-builtin-duplicate`, `template-error`, `template-issues`, `template-home-<id>-action`, `template-home-rules-result`, `template-units-error`; toolbar `template-check`, `template-duplicate`, `template-create-project`, `template-share` |
| Canvas and details | `template-preview-canvas`, `template-preview-error`, `template-rule-detail`, `template-stackup-detail`, `template-via-drawing` (label names the via and stackup), `template-output-detail`, `template-board-detail` |
| Bottom bar | `selection-bar`; cluster cells `cluster-<command id>`: `cluster-template-units` (items `template-units-mm`, `-mil`), `-sheet-template-edit/-add/-remove/-duplicate/-used-by` (items `template-sheet-template-generate`, `-import`, `-kind-<kind>`, `-include`), `-sheet-rename/-kind/-size/-template/-content/-move-up/-move-down/-remove`, `-library-mode/-remove`, `-board-open`, `-stackup-duplicate/-import`, `-via-edit/-duplicate/-delete`, `-rule-export` (each after `cluster-template`) |
| Sheet Template | `template-sheet-template-add`, `-error`, `-generate`, `-import`, `-row-<file name>`, `-missing-logo`, `-locate`, `-fonts`, `-unreadable`, `title-block-zoom` |
| Title block helper | `title-block-cancel`, `-company`, `-error`, `-field-<field>`, `-font`, `-logo-choose`, `-logo-clear`, `-name`, `-orientation`, `-save`, `-size` |
| Default Sheets | `template-sheets-page`, `template-sheet-add`, `-row-<i>`, `-kind-<name>`, `-size-<i>`, `-template-<i>`, `-content-<i>`, `-rename-field`, `-error`, `-form`, `-form-name/-add/-error` (each after `template-sheet`) |
| Library | `template-library-page`, `-add`, `-add-empty`, `-empty`, `-error`, `-local`, `-mode`, `-note`, `-remove`, `-row-<file>` (after `template-library`) |
| Boards | `template-boards-page`, `template-board-row-<i>`, `-add`, `-create`, `-detail`, `-open`, `-form`, `-error`, `-mode`, `-standard`, `-width`, `-height`, `-radius`, `-hole-diameter`, `-hole-inset`, `-hole-preset`, `-margin`, `-name`, `-templates-layer`, `-fab`, `-fab-class`, `-fab-layers`, `-fab-thickness`, `-fab-buildup`, `-fab-warning`, `-will-write` (after `template-board`) |
| Stackups | `template-stackup-row-<index>` (manifest order), `-include-<index>` ("Include <name>", On / Off), `-default-<index>` ("Make <name> the default", value "default" on the default), `-add`, `-add-fab`, `-import`, `-duplicate`, `-detail`, `-error`, `-edit-error` (after `template-stackup`) |
| Fab picker | `template-fab-picker-fab`, `-row-<profile tag>`, `-layers`, `-thickness`, `-buildup`, `-add`, `-cancel`, `-label` (after `template-fab-picker`) |
| Rules | `template-rule-row-<index>`, `-include-<index>`, `-add`, `-add-fab`, `-import`, `-export`, `-detail`, `-error` (after `template-rule`) |
| Vias | `template-via-row-<index>` (file order), `-include-<index>`, `-default-<index>`, `-add`, `-duplicate`, `-edit`, `-drawing`, `-compat-<n>`, `-error`; sheet `template-via-form`, `-form-name`, `-form-description`, `-form-save`, `-form-delete`, `-form-error` |
| Outputs | `template-outputs-page`, `template-output-row-<i>`, `template-output-detail`, `template-output-note` |
