# Projects and workspace

Scope: projects (creation entry, sheets, membership, parameters, LibPkg projects), variants, probes and Find Similar, the
workspace lifecycle (document identity, recents, save access, close) and the navigator sidebar. ERC is in
[project-erc](project-erc.md); templates in [project-templates](project-templates.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

Creation, membership, parameters, variants, compile / ERC, recents, probes and close workflows; native qualification is
separate.

## Projects and sheets

- New Project (File menu, `new-project`) opens Choose a template ([project-templates](project-templates.md#catalog-chooser-and-new-template));
  Create Project opens the creation dialog ([project-creation](project-creation.md#create-project-dialog)); a successful
  Create closes the template tab unless it has unsaved work. `createProject(in:named:)` (an empty PrjPcb) remains for tests,
  with no UI.
- Generated PrjPcb and binary sheet / library / OutJob creation use no shipped seed files. Membership, project parameters /
  defaults, annotation review and per-document undo use shared sessions. The project summary displays parameters even while
  loading.
- New Schematic Sheet (File menu, `new-sheet`) with a project in front (`newSheetProject`; a lone document's tab joins none)
  goes straight to the name dialog in that project's folder and adds the sheet to the PrjPcb.
  - The folder picker asks when no project is open, or when the project folder cannot be written yet (`newSheetFolder` tries
    a real create, since a saved folder bookmark is read-only); picking it grants write access; a pick that is not that folder
    sets the window error and opens no name dialog (`acceptsSheetFolder`; with no project any folder is accepted).
  - A busy window, a refused write or a project closed under the change sets the window error; adding to a lone document is a
    silent no-op. A refused write names the denied path (`sheetCreationMessage`, from `NSFilePathErrorKey`; `SafeWrite`'s
    staged create and folder rename errors carry the folder); the "choose that folder" advice shows only when that path is the
    picked folder. A POSIX failure outside `SafeWrite`'s folder steps carries no path and names the picked folder.
  - `SecurityScopes.hold`: a writable hold keeps the newest token and ends the prior one; read-only holds reuse any lease.
- Sidebar sheet Rename… (a found sheet's row, tree or flat list; Mac and iPad): a name prompt (`EditorShell.sheetRename`, a
  `SheetRenamePrompt` sheet built per request whose field starts at `BoardViewModel.sheetRenameProposal`, the current file name
  read at the click), then `BoardViewModel.renameSheet`:
  - Refuses an edited sheet, a parent sheet naming it with unsaved edits (save first) or unsaved project parameters
    (`isLoading` is set before the checks).
  - `ProjectFile.sheetRenameTarget` checks first: ".SchDoc" added, a taken name, another project document there, another
    project sheet with the same file name (symbols name a file only), path separators or `< > " | ? * : ;` and a leading dot
    are refused with nothing changed, the reason in the banner.
  - Moves the file (`ProjectFile.renameSheet`; a case-only rename goes through a hidden name; the file moves back if the PrjPcb
    write fails), rewrites only that section's `DocumentPath` (`ProjectDocument.renamingDocument`), reopens the project session,
    renames every sheet symbol file name naming it in the project's other sheets (`ProjectSession.symbolParents` /
    `saveRenamedSymbols`, by last path component case-insensitively, each `;` part, folder kept) and saves those parents before
    the file moves; a failed file rename saves the parents back (`rollBackSymbols`); once the PrjPcb is written the new name stays. The tab
    reopens under the new name.
  - The rename is one file-level operation like Save As, with no undo of its own (rename back = Rename again); a parent keeps
    one saved "Rename Sheet" history step.
- A project's Schematics group row offers Add Schematic…: New Schematic Sheet into that project whichever project is in front
  (`BoardViewModel.sheetTarget`, read by `newSheetProject`, cleared by the File menu's New Schematic Sheet and by
  `createSheet`).
- PartPicker queries enabled / project libraries, local catalogs and live DbLib tables, with filters, grouping / pages and
  exact row / unit identity ([catalog](catalog.md)).

### LibPkg projects

- A `.LibPkg` opens (File > Open, recents, drag and drop, `openFile`, Extract Sources) as a navigator project like a PrjPcb
  (`OpenProject.isLibraryPackage`; `isDocument` false, `isBoardProject` true for a PrjPcb only). Its tree has no Variants
  group, only its SchLib / PcbLib members under Libraries, each opening the library editor.
- Add Existing to Project / Remove from Project / a new SchLib or PcbLib join it through `ProjectFile.add` / `remove`;
  anything else is refused ("Only a SchLib or PcbLib can be added to a LibPkg"). Row menu: Compile Integrated Library, Close
  Project, Add Existing, Grant Project Save Folder.
- Compile Integrated Library (`project.compileIntLib`, File menu, the no-tab project cluster "Compile",
  `cluster-project.compileIntLib`; available when the active project is a LibPkg) runs `BoardViewModel.compileIntegratedLibrary`
  -> `ProjectSession.compileIntegratedLibrary` ([file I/O](file-io-and-formats.md#intlib-compiler)) off the main actor under
  `isLoading` into `Project Outputs for <name>/<name>.IntLib` beside the LibPkg, replacing a previous build.
- Progress: the project's bottom bar (`ProjectSelectionBar`, `EditorShell.swift`) shows a determinate bar with the current step
  (`BoardViewModel.compileProgress`, fed through an `AsyncStream` keeping only the newest step; `SelectionBar.progress`, id
  `selection-bar-progress`; only that bar reads it); its Compile cell reads "Compiling…", disabled (the cluster reads
  `BoardViewModel.isCompiling`, set at start and end only); the progress clears on success, failure and cancellation.
- Results: "Compiled N components into <path>" goes to `BoardViewModel.notice` (green, checkmark; the project summary, the
  editor strip and the canvas status bar, id `editor-notice`, dismissable; also Extract Sources' "Extracted to <folder>"), the
  compile's problems as orange warnings under it; a refusal "Cannot compile <LibPkg>: <reason>" (unsaved member library,
  missing member) to `error`. A new compile or extract clears the notice.
- PrjPcb-only features stay off for a LibPkg: Project Properties, Variant Manager, the summary's Variants and Parameters, New
  Output Job (`outputJobCreationTarget`), New Schematic Sheet joining (`newSheetProject`), the project parameters editor, ECOs.

## Variants

- The Variants table sorts by any column header (`VariantViewState.order`; variant columns by `Component[fittingText:]`,
  natural order); the Base column is every row Fitted, so it is not sortable.
- Variant create / rename / duplicate / delete: the `variant.new`, `.rename`, `.duplicate`, `.delete` toolbar commands of a
  Variants tab, with Undo, Redo and Save; the name prompt is `VariantViewState.nameAction`; the selected part's fitting
  actions are the selection bar and the row's context menu.
- Fitting, alternates and parameter variations preserve native references; cards select the same variant path used by sheet
  and BOM views. Alternate footprints do not replace PCB / 3D geometry.
- A repeated sheet: a copy tab shows only its instance's variations (the scene key includes the copy); the file view of a
  sheet placed several times shows every instance's variations.

## Probes and Find Similar

- Project-owned Nets expands saved PCB classes / pairs per board. Net / component / BOM probes and schematic Find Similar share
  physical instance identities, live text search, reusable off-main tiles and a movable criteria panel (360 pt; scope, icon
  Reset, icon Clear and match count share one row).
- A Kind rule set to Same loads only that kind, in the sheets' Design Probe search too (`similarProbeObjects(kind:)`, its last
  objects kept per compile, Kind, sheets and components in `ProjectSession.similarProbeCache`; `FindSimilar.requiredKind`: the
  other objects' properties are never built). The dialog reloads when the scope or that Kind changes
  (`FindSimilarDialog.loadKey`); each sheet's objects are kept per sheet version, compile and Kind
  (`ProjectSession.similarCache`, so Run reuses the load); Run opens only sheets with a match (an open sheet without one is
  cleared).
- A Find Similar search that meets a session compile ahead of the published snapshot keeps its spinner and stores no criteria
  key, so the publish retries; with no publish in 3 s it shows "The design changed; change a criterion to search again."
- Show in PCB uses exact identities, board ranking and a chooser, keeping versions and variant fitting.
- A component probe shows BomDoc and Variant Manager destination cards (compact preview of the real line / row, click selects
  and centres it), from the probe's own compile via `ProjectSession.probeDestinations` (rows keep the channel copy; fitting is
  the compiled variant's). A project without a BomDoc or variants, or a part neither table lists, gets a disabled card with
  the reason; a stale compile's card refuses, as do all cards while `compileRefusal` holds (the last compile failed, the
  published compile is of another variant than the selected one, or a compiled document published a version the compile has
  not read). A BOM card's line is revealed only once that tab's lines are joined with the card's compile and the line keeps
  the card's catalog identity; rows are identified by BomDoc path plus line ID.
- Link descriptions label clickable URLs; supplier names pair with part numbers.

## Workspace lifecycle

- One canonical document / session across projects and windows; selection, tools and drafts are window-local.
- A launch reopens no previous documents (no session restore); the first window only offers crash recovery (claimed before
  its first suspension) and removes the `session` defaults key at launch. A process launched with file arguments
  (`-openProject` / `-openCatalog` / `-openTemplate`) does not write recent documents (`BoardViewModel.launchOpensFiles` guards
  `RecentDocuments.remember`).
- Document identity is the symlink-resolved path (`DocumentStore.locator`): `openDocument` matches project references with it,
  so a file reached through a symlinked folder opens in its project. A project folder that is itself a symlink works too:
  `ProjectDocument` reference resolution, `ProjectSession.open` of a picked folder and the fabrication output-folder preflight
  list the resolved folder, and project dedupe / recent lookups in `BoardViewModel` compare `DocumentStore.locator`.
- Ten recents; reopening one through its bookmark (Open Recent) promotes only successful loads; missing entries stay disabled
  / removable. Recent availability and the command table (`EditorCommand.all`) are cached: rebuilt when recents, grid presets
  or activation change.
- Mac app sandbox off: `ENABLE_APP_SANDBOX = NO` for the Mac app, so macOS asks once per protected location (Documents,
  Desktop, Downloads, network volumes) and every project folder is writable; Developer ID distribution, no Mac App Store. The
  iPad stays sandboxed, so the security-scope code remains (a no-op path on the Mac).
- Save access: project folder bookmarks (`BoardViewModel.saveBookmark`) are writable when the grant allows it; a restored
  bookmark is held as a writer only when `SafeWrite.canCreateFiles` passes. Save (the `save` command, PCB board and editor
  tabs) goes through `saveNeedingAccess`: a document folder the app cannot write opens the folder picker once
  (`saveAccessFolder`, "Swiftium needs write access..."); `grantSaveAccess` refuses a pick that does not contain the folder,
  holds the pick writable, saves its bookmark and runs the save. `grantAccess` and Grant Project Save Folder hold fresh picks
  as writers; the latter saves its bookmark.
- iPad file access: every file or folder the app reads or writes outside its container comes from a system picker
  (`EditorFilePicker`: Open…, the project save folder, a new sheet or library folder, a template or catalog access, an output
  folder, an IntLib's extraction parent, a duplicated template's parent); the pick is held as a security-scoped grant and
  its bookmark is stored (read-only unless the pick was a writable folder). A save into a folder without write access asks for
  that folder once (Save access above); Grant Project Save Folder asks ahead of time. Nothing outside the picked scopes is
  reachable.
- Close Project gathers decisions before removing tabs, jobs, grants and pickers. A refused Close Project or membership change
  sets the window error.
- The shared command registry backs Mac menus, letter sequences, toolbar, cluster and iPad capsule. iPhone editing exists.
  Filesystem-synchronized folders supply Xcode membership.
- Document loading: the shared `StatusBar` strip overlays the bottom of the detail column (`ShellLoadingStrip` in
  `EditorShell.swift`, id `loading-status`, text from `BoardViewModel.loadingStatus`); it reads the state in its own body,
  changes no layout and does not remount the canvas; the shell body does not read the viewers' loading flags. A catalog
  opening on an unselected tab shows too; the 3D view keeps its own Building overlay, so the board's strip text is 2D only.
  Catalog previews and the record editor keep the `DocumentCanvas` progress overlay. Limit: it covers the lowest 28 pt of the
  selection bar.
- No project-wide transaction: annotation commits one undo transaction per sheet; a sheet refused at apply time is reported
  (with its reason, in the dialog and CLI JSON `refused`, CLI exit 1) and the other sheets still apply.
- Native saved pair names may differ from net stems; keep them rather than fabricate replacements.

## Navigator

### Row builder

- `BoardViewModel.navigatorRows(_ NavigatorState) -> NavigatorRows` (`SwiftiumEditorWorkspace/Workspace/NavigatorRows.swift`)
  builds every sidebar row in three always-present sections (libraries, templates, projects; a header shows only for non-empty
  rows, so opening the first template or DbLib inserts rows, never a section) through one `add`. The first id wins (a later
  duplicate is dropped) and the first selection tag wins (a later row with the same tag gets `opens` instead of `selection`).
- Every title and detail is one line (`\n`, `\r` become spaces; `help` keeps the full text). Notices, the DbLib table error
  text, the Retry row and the shared-library warning truncate (`lineLimit(1)`) with their full text in `.help`; loading rows
  are `progressRow` (a `.mini` spinner beside one line); the library editor's "used by" list is one List row per line.
- Row identity: a row's id is its file path, never the positional `[DocumentN]` section (`ProjectReference.rowID`,
  `SchematicSheetNode.rootID`); the flat list and the sheet tree share a root's id; one file name in two folders stays two
  rows; a sheet placed under several parents keeps one row per parent. A sheet symbol naming a file that is not a project
  document shows a red row whose menu offers Add Existing to Project. Template and free-document rows have Close. A thin
  Divider row precedes every project but the first. A template's displayed name is its manifest name.
- Used-by rows are keyed by the library's `DocumentTab` (`.usedBy(library:catalog:record)`, notices by project + path).
  `NavigatorRows.selected(_:)` maps a hidden child selection (folded parent, search, cap) to its document row.
- Reads only what open groups show (no listing or use scan from the builder; the view's `.task` hooks start them).
  `NavigatorState` (ShellState) holds the expansion sets and the query. `projects` and `tabs` are `internal(set)`.
- Navigator nets: the model loads them from the four session-installing sites (`loadNavigatorNets(of:)`, one load per distinct
  board, latest wins by request id, never reset to nil; `endProject` and `closeAll` drop the entries; a board never loaded
  shows "Reading PCB nets…"); the load keeps each board open, so after it the project's eviction runs after the grace.
- One List tag per catalog: a DbLib or IntLib opens as `DocumentTab(catalog:)`, the same value a project's reference builds;
  the reference row gets no tag while the catalog is open (`opens`); after a close the reference row stays. A close refused
  because another file or project is loading says "Wait for the current file or project update to finish, then close."; a
  close already running stays silent.

### View

- `EditorShell.sidebarList` draws only the builder's rows: three `Section`s, each a `ForEach(rows)` over one `navigatorRow`
  template (icon, one-line title, inline group count, trailing detail, status badge, net swatch, a library's Add button, a
  chevron bound to `ShellState.navigator` by `row.disclosure`; `help` is the tooltip; no DisclosureGroup).
- Selection: every tagged row is a native `List` selection (`BoardViewModel.NavigatorSelection`: project, document, library
  item and part, catalog table, smart view, record, linked item, template page). The getter answers with the row of what is
  shown; the setter does what the row did (library rows ask the canvas for the keyboard); the parent row clicked while its tab
  is shown goes Home (catalog with a Home page, template). A stored tick read by the getter and bumped by the setter makes the
  List re-read after a rejected click. The List binding (`NavigatorRows.selected`) falls back to the document row when the
  child row is not on screen. A smart view row does not toggle; the table row clears it. A record preview highlights the
  catalog row.
- A row with `opens` or an action (variant, net probe or highlight, used-by record, Show All, Retry, Grant Access) is a plain
  button. Context menus and actions go by `row.id` (project; catalog row: Close Library through `closeTab`; template; free
  document; reference and sheet: Remove from Project or Add Existing; library item; probed net: Probe Net), built when the menu
  opens. The `.task` hooks follow `row.load` (`NavigatorRow.Load`: a DbLib catalog or table group's `navigatorGroup` while open,
  keyed on `listingGeneration`; `requestUses` on the scanning row and the Retry row).
- The Projects section fold is `NavigatorState.projectsSection`; a table row reads "N records", a saved net group "title, N".
  The view never reads `catalog.summary`; `scrollTo` targets `NavigatorRow.ID`.
- macOS selected look: every row kind goes through `navigatorHighlight`: while the window is key the selected row draws an
  accent background and white text with `backgroundProminence` `.increased`, whichever view has the keyboard; grey native look
  only when the window is not key. iPad unchanged. Status colours on a selected row keep their colour.
- Limit: a shown catalog or template whose child row is folded away highlights its document row, and a click on that row sets
  nothing (unfold it first).

## Entry points

| Layer | Where |
|---|---|
| Session | `Project/ProjectSession.swift`, parameter / variant / ERC / membership APIs, `CompiledProject`, `SheetInstanceGraph`, `similarProbe`, `probeSearchIndex`, `probeDestinations` (`Project/ProbeDestinations.swift`) |
| CLI | `project` parameter / variant / ERC / close operations, `probe` (`--destinations`: BomDoc lines and Variant Manager rows, JSON `destinations`), `find-similar`, `part-search` |
| App | `Swiftium/Workspace/EditorShell.swift`, `Swiftium/Project/{ProjectProperties,VariantEditor,VariantEditingViews}.swift`, `SwiftiumKit/Sources/SwiftiumEditorWorkspace/{Workspace/{BoardViewModel,DesignProbeWorkspace,PCBComponentNavigation}.swift,Commands/EditorCommand.swift,Project/VariantEditing.swift}` |
| Debug | project / document / tab / variant selection, sidebar search and probe hooks: [GUI map](../gui-handoff.md) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

- First compile: `ProjectSession.derived` joins a running build with the same key and inputs and replaces it when the inputs change, so concurrent first requests share one build.
- Project parameter Apply: the new session holds every open board and PcbLib first and adopts the old session's finished sheet scenes (`ProjectSession.adoptScenes`); a sheet scene's key carries a token for the project values its texts read (`TextReads`), and a board scene is kept when `PCBTextContext.agrees(with:over:)` finds its board name, day, mode and read parameters unchanged (`DocumentSession.agreeingPCBScene`).
- The iOS 27 iPad simulator scene-close abort is a [pitfall](../tracking/pitfalls.md), not a bug: restored prominent scenes can abort backboardd (accepted; [GUI handoff](../gui-handoff.md#close-access-and-recovery)).

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- Deferred: [source shortcuts](../tracking/deferred.md#source-shortcuts).
- Editor A / I:
  [editor UX](../editor-ux.md); [GUI publication](../gui-handoff.md#publication-and-gestures).
