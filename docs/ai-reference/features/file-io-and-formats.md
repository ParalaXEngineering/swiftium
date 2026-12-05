# File I/O, preservation and format boundaries

Scope: which Altium file types Swiftium reads and writes, the reader/writer layering, byte preservation, the IntLib
compiler/extractor/in-place editor, and save publication (`SafeWrite`). 

<a id="status"></a>
<a id="what-exists"></a>
## File types

| File type | Read | Write |
|---|---|---|
| SchDoc (binary) | full | generated creation; preserving supported edits |
| SchDoc (ASCII) | view and original bytes only | never |
| SchLib, PcbLib (binary) | full | generated creation; preserving supported edits |
| PrjPcb | full | generated creation; preserving supported edits |
| PcbDoc (binary) | full | generated creation (`PcbDocument.newBoard`, [template-boards](template-boards.md#generated-boards)); preserving edits through one writer (`PcbDocument.savePreserving`): primitives, components (add, remove, move, flip, parameters), nets, classes, polygons and pour, board shape, rules and stack ([PE-L](pcb-constraints.md), [PE-R](pcb-rule-editor.md)), schematic ECO ([eco-sync](eco-sync.md)) and footprint placement ([eco-placement](eco-placement.md)) |
| PcbDoc (ASCII) | read subset (below) | unchanged save only |
| OutJob | full | generated single-group job; preserving output/group/media/source/profile edits |
| IntLib | full | compiled anew from SchLib/PcbLib sources or a LibPkg; edited in place through its embedded libraries (recompiled); never field by field |
| LibPkg | as a project | `ProjectFile.add`/`remove` (SchLib or PcbLib members only) |
| PvLib | via templates of a project template | via templates (`AltiumFormats/Library/PadViaLibrary.swift`) |
| BomDoc | full | preserving edits (currency, production quantity, manual solutions and default solution per line) through the editing session and `bom set` ([bom](bom.md)); never created |
| DbLib | full | preserving edits of the field mapping, connection and table settings through the editing session and `dblib-edit`, or a new copy with `--output` ([library-settings-and-db](library-settings-and-db.md)); never created |
| PCBDwf | identity only (bounded native chunks or raw XML) | never; no Draftsman drawing |

Other secondary formats have no user feature.
CLI: `preserve` takes SchDoc and binary/ASCII PcbDoc; `rebuild` takes any OLE file.

### ASCII PcbDoc read subset

- A record ends at a line break followed by `|RECORD=` or `RECORD=`, so multiline TEXT survives; a TEXT holding a line
  that starts with `RECORD=`/`|RECORD=` is split there (no rule tells them apart).
- ComponentBody imports only the header (layer, component, net), one plain outline contour, `STANDOFFHEIGHT` and
  `OVERALLHEIGHT`, so body count and ownership match the binary twin. Outline arcs read as chords (an approximation
  problem); MODELID, model name/checksum, placement/rotation, colour, opacity and texture are not imported (ASCII 3D is
  unsupported).
- Rounded-rect pads use base shape 1 plus the pad stack, as binary. Shape names are case-insensitive;
  `TOP`/`MID`/`BOTSHAPE=ROUNDEDRECTANGLE` build per-layer rounded stacks. The `pads` dump adds `effectiveShape` from the
  scene's top-layer resolution (null when the stack removes the top layer).
- ASCII has no rule dump.
- `ProjectSession.pcbEditor(at:)` (and so `pcb(at:)`/`board(at:)`) refuses an existing non-compound file with
  `NotABinaryBoard` before the store starts a load, so a failed binary load never blocks the tab's `asciiPcb(at:)` request
  for the same path.

## Layering and bytes

- Formats (`AltiumFormats`) owns native readers/writers; Container (`AltiumContainer`) owns CFB; Model values/IDs;
  Derived scenes/connectivity; Render consumes scenes; Session orchestrates workflows.
- FileIO (`SwiftiumKit/Sources/SwiftiumFileIO`) is the lower target that owns the one `SafeWrite`; Session re-exports it
  (`SwiftiumSession/FileIOExport.swift`) so Session clients need no extra import. The app never imports `AltiumFormats`.
- Exact Int64 ticks/fractions and opaque bytes, key spelling/order, missing versus explicit fields, twin representations,
  native UIDs/indices and dependent side tables survive or trigger a refusal.
- A schematic or library `|KEY=value|` record with a duplicate key reads the first value (`SchematicDocument.properties`
  and the SchLib pin side text); a `%UTF8%` twin beats its ANSI key in either order; an edit of a duplicated key rewrites
  every occurrence.
- CFB rebuilds preserve untouched streams; generated profiles ship no Altium seeds. Changed bytes are checked
  independently and re-opened before publication.

## IntLib extract

- `IntegratedLibrary.extraction(baseName:)` plans Extract Sources: every `SchLib`/`PCBLib`/`PCB3DLib`/`MDL`/`CKT` stream
  (storage, then stream number) unwrapped under the 256 MiB cap, named after the basename of its LibCrossRef source path
  (`\` or `/`), else `<base>_<storage>_<stream>` (also for an empty, `.`/`..`, control-character or `:` basename); a
  case-insensitive clash takes ` (n)`.
- Plus a minimal `<base>.LibPkg`: `[Design] Version=1.0`, `[Document<n>] DocumentPath=` for the libraries only, LF, UTF-8
  BOM only when not ASCII.
- `LibraryExtraction.extract(_:to:)` (`SwiftiumSession/Library/LibraryExtraction.swift`) refuses an existing output
  folder, stages a sibling folder, reopens every SchLib/PcbLib there (failure: nothing published, stage removed) and
  publishes it exclusively (`SafeWrite.publishDirectory`). It returns the written files (stream, bytes, item count), the
  LibPkg URL and `opens`, the file the app opens next (the LibPkg, as a project; nil when no library was extracted).
- CLI `swiftium extract <IntLib> --out <new-directory> [--json]` (failure: exit 1). App: Extract Sources on an IntLib tab
  ([catalog](catalog-records.md#integrated-library-extract-sources)).
- Limits: MDL/CKT files are not listed in the LibPkg; no recompile.

## IntLib compiler

`IntegratedLibraryCompiler` (`AltiumFormats/Library/IntegratedLibraryCompiler.swift`) writes a new CFB
(`CompoundFile.creating`) from ordered SchLib and PcbLib bytes, each with a source-path string.

| Stream | Content |
|---|---|
| `Version.Txt` | the fixed version marker |
| `SchLib/<n>.schlib`, `PCBLib/<n>.pcblib` | the sources byte-exact in a compressed envelope |
| `LibCrossRef.Txt`, `Parameters   .bin` | compressed the same way, derived from the libraries only |

- Components in word-sort order of LibRef (punctuation and non-ASCII letters by code point, `ponytail:`); PartCount =
  header `PARTCOUNT<i>` - 1 (at least 1).
- One PCBLIB entry per implementation whose footprint is in a PcbLib (first PcbLib holding the name wins,
  case-insensitive); an unresolved one is a problem line, no entry; non-current alternatives are kept.
- Component records from the symbol: its owner-0 `RECORD=41` parameters, then `Library Reference`, `Designator` = LibRef,
  `Component Kind`/`Component Type`, `Pin Count` = `ALLPINCOUNT` or the display-mode-0 pins, `Description`, `Footprint` =
  current PCBLIB implementation. A symbol without Comment gets no Comment.
- Model and footprint-tail records from the footprint: `Description`, `Height` without `mil`, `Pad Count` = pad records;
  keys in word-sort order; tail = one record per distinct PCBLIB name in word-sort order.
- Text is precomposed (NFC; names before sorting and footprint matching too) and written in Windows-1252 when it fits.
  Otherwise LibCrossRef strings are UTF-8 (also a 1252 spelling that would read back as other UTF-8), read back UTF-8
  first by `IntegratedLibrary` (`nameBlock(utf8:)`), and a parameter value is a `%UTF8%Key=<UTF-8>|||Key=<1252, ? for the rest>`
  twin. Over 255 bytes (written) and a parameter key outside Windows-1252 are refused with an error naming the item,
  never truncated.
- Other implementations (SIM, SI, ...) and missing footprints are problem lines (returned, not thrown).
- Carried streams (`carrying:` an original `IntegratedLibrary`, the edit-in-place hook): every stream outside the three
  index streams and the `SchLib`/`PCBLib` storages (`MDL`, `CKT`, `PCB3DLib`, unknown roots) is copied byte-exact with its
  envelope; the non-PCBLIB entries and parameter records of a component whose LibRef still exists are copied verbatim (in
  implementation order, unmatched ones last), plus its `Simulation`/`Signal Integrity` keys; the empty-record run before
  the tail keeps its count. Nothing is parsed: there is no simulation support.
- `sources(of:)` returns an IntLib's own embedded libraries as sources. `compile(libPkg:)` resolves a LibPkg's
  `[Document<n>] DocumentPath` members through `ProjectDocument.resolveDocuments` (SchLib/PcbLib in package order,
  absolute path as source path; other kinds are problem lines; a missing or ambiguous member is an error).
- `verify(_:components:)` reads the output back (component count, every symbol/model path names a stream, every embedded
  SchLib/PcbLib reopens); compile runs it before returning.
- Progress: `compile(libPkg:progress:)` and `compile(schematicLibraries:pcbLibraries:carrying:progress:)` take an optional
  `@Sendable (fraction, step)` handler called on the compiling thread: "Reading <members>" 0.05 (LibPkg only),
  "Component i of n: <name>" from 0.1 to 0.85, "Writing LibCrossRef, Parameters and libraries" 0.85, "Verifying: reopening
  the new IntLib" 0.95; `LibraryCompilation.compile` adds "Compiled n components" 1 once published. Nil (the CLI, edit in
  place) changes nothing.
- Session: `LibraryCompilation.compile(_:to:replacing:progress:)` (`SwiftiumSession/Library/LibraryCompilation.swift`)
  compiles off the caller's actor, creates the output folder and saves staged (`saveStaged`) with the read-back on the
  staged bytes. Default output `LibraryCompilation.defaultOutput` = `Project Outputs for <LibPkg base name>/<LibPkg base name>.IntLib`
  beside the LibPkg; the LibPkg's own output-path setting is not read (`ponytail:`).
- `ProjectSession.compileIntegratedLibrary()` (a LibPkg project only) refuses while an open member library has unsaved
  edits ("Save <file> before compiling the integrated library": the compiler reads saved files), then compiles into the
  default output, replacing a previous build atomically.
- CLI `swiftium compile-intlib <LibPkg> --out <new.IntLib> [--json]` calls `LibraryCompilation.compile` with
  `replacing: false` (an existing output is refused) and prints components, embedded libraries and problems.
- LibPkg project: `ProjectSession.open` reads a `.LibPkg` like a PrjPcb (`ProjectDocument`, `reopened()` too);
  `ProjectFile.add`/`remove` write it; `create` makes PrjPcbs only. App: [project and workspace](project-and-workspace.md).
- Limits: `Component Kind` names beyond `Standard` and the `Created`/`Available Preview Images` model keys of old stock
  libraries are not reproduced; a LibPkg's `[SearchPath<n>]` model folders are not read.

## IntLib edit in place

`EmbeddedLibrary` in `SwiftiumSession/Library/LibraryCompilation.swift`.

- An embedded SchLib/PcbLib opens as an ordinary library document: `materialize(_:stream:store:)` writes the stream's
  library bytes to a private cache file `<Caches>/Swiftium/Embedded Libraries/<IntLib path>/<stream, / as #>/<IntLib name>[ n].SchLib|PcbLib`
  (`file(for:stream:)`; n = the stream number when not 0), unless the store already holds a session on that file (its
  state wins).
- The path names the IntLib and the stream (`container(of:)`), so the document identity is IntLib path + stream, one
  session per pair (the store's locator), recovery included. `LibraryEditingSession.open` of such a file records the
  IntLib's fingerprint (`EditingSession.embed`).
- The session's `diskBytes` stay the library bytes (undo-to-clean, recovery baseline); its in-place save and
  `preflightSave` check and write the IntLib instead of the cache file.
- Conflict check: the IntLib's current bytes must be the ones it last read or wrote, or the last bytes an embedded save of
  this process wrote to that IntLib (a sibling stream's save: two libraries of one IntLib saved in turn keep both
  changes), with its own stream still equal to its `diskBytes`; anything else is "changed on disk" (refused, nothing
  written).
- Then, off the actor, `recompiled(_:stream:library:)`: a baseline compile of the unedited
  `IntegratedLibraryCompiler.sources(of:)` carrying the original must rebuild its inflated LibCrossRef and Parameters
  exactly, else "cannot be recompiled exactly; use Save As or Extract Sources" (the compile regenerates both for every
  component, so an IntLib it cannot reproduce would lose fields everywhere).
- Then the sources with the stream replaced (`Source.stream` names each source's stream), `compile(...carrying:)` of the
  original (LibCrossRef source paths, MDL/CKT/PCB3DLib and unknown streams, SIM/SI entries and the empty-record run kept),
  refused when it reports a problem the baseline did not (a footprint in no PcbLib would drop its model link).
- Read back: the same stream paths (a renumbering is refused), the stream equal to the saved library, every other
  embedded library equal after inflate and every other stream byte-exact. `saveStaged` (permissions kept, reread equal)
  replaces the IntLib; the cache file is rewritten, the fingerprint recorded and `DocumentStore.announceChange(of:)`
  tells the IntLib's catalog tab to re-list.
- Save As writes a standalone SchLib/PcbLib (the export path, the IntLib untouched).
- Limits: the IntLib grant is held by the library tab that Edit opened (`BoardViewModel.editOriginalLibrary`); after a
  relaunch a recovered embedded library needs the IntLib reachable again (reopen it). Grant Save Folder on such a tab names
  the cache folder, not the IntLib's. The baseline compile runs on every in-place save (twice the compile time; not
  cached). A cache-file write that fails after the IntLib was saved (`try?` in `LibraryEditingSession`'s embedded save)
  leaves the cache file different from the session's baseline: a later crash recovery of that library is refused
  (fail-safe, no data loss: the IntLib holds the save).

## Save publication

- `SafeWrite` stages, verifies and synchronizes the file and directories, then replaces where authority permits.
  File-only security grants can require a synchronized private backup plus in-place overwrite, with rollback and
  failure injection.
- The in-place write keeps a locked, synchronized journal naming the destination beside its backup (old bytes) and stage
  (new bytes) until it is decided; a failed rollback keeps all three and the user is prompted to restore.
- `SafeWrite.interruptedWrite(at:)` runs inside a coordinated read of the destination (a writer that journals waits for
  it, so the scan never precedes the write). It cleans up silently when the file holds the old or the new bytes (or the
  backup is gone) and ignores a missing file or a missing backup folder; only a confirmed absent file counts as missing,
  any other read failure (backup, journal, folder, file) throws and keeps every recovery file.
- A journal records the destination's path and device/inode and matches either, so a renamed file is still found; when it
  recorded an identity and a different file now sits at the path, the path does not match (the journal stays for the
  moved file).
- A matching journal still locked by its writer is not absence: the inspection and `resolve` throw
  `SafeWrite.SaveInProgress` ("A save of <file> is in progress; try again.", no waiting, so no lock cycles); a locked
  journal naming another file is skipped.
- Every Session open of a file this writer can save (sheets, boards, libraries, catalogs, DbLibs, OutJobs, projects)
  refuses with `InterruptedSave` ("An interrupted save left <file> different from its backup. Restore the backup or keep
  the file as it is.").
- `SafeWrite.readChecked` returns owned bytes (never mapped) read inside the same coordinated access; `SafeWrite.withChecked`
  runs any reads of the URL inside it (DocumentStore, DbLib, OutJob, project opens and the standalone `StackupFile.read`
  use them; the catalog open and DbLib's size-checked URL pass run their fingerprints and reads inside one `withChecked`).
- Every publication (`Stage.commit`, atomic and in place) refuses with `SafeWrite.DecisionPending` while an undecided
  journal names the destination; Session maps it to `InterruptedSave` on every project, catalog, stackup and document save
  through `InterruptedSave(_ error:)` (public, failable: recognizes `InterruptedSave` and `DecisionPending`, nil
  otherwise), so a save never buries the backup. Only `resolve` clears a journal.
- `InterruptedSave.resolve(_:)` (CLI `recover-save <file> --restore-backup|--keep-file`) restores the backup in place and
  verifies it, or keeps the file; it refuses when the file changed since the report. CLI verbs that parse a project
  (`project`, `variant`, `outjob --project`, `library` project listing) read through `checkedProject` and print the
  refusal with the `recover-save` command.
- App: each window's `InterruptedSavePrompt` (SwiftiumEditor, owned by `BoardViewModel`) collects refused opens and saves
  (project, lone document and tab loads, project compile and navigator reads, libraries, catalogs, DbLibs, OutJobs,
  boards, File > Save, close saves and quit; `offer` maps both the session's `InterruptedSave` and FileIO's
  `DecisionPending`, while `SaveInProgress` stays a plain message). It asks one file at a time in the `Interrupted Save`
  sheet (`InterruptedSaveSheet`, IDs `interrupted-save-sheet`, `interrupted-save-restore`, `interrupted-save-keep`,
  `interrupted-save-cancel`, `interrupted-save-error`): Restore Backup or Keep File resolves with the file's scope held,
  then runs again the refused opens that supplied a retry (project, tab, editor, catalog and DbLib opens; project
  hierarchy, compile and navigator reads are not retried, and a save asks the user to save again); a refusal shows its
  reason; Cancel changes nothing. Nothing is restored silently.
- CLI and app keep separate private folders; each owns its journals and backups and prompts for its own. The CLI never
  saves in place (`SafeWrite.disableInPlaceFallback()` at startup: a save whose folder cannot be written refuses with
  `SafeWrite.InPlaceDisabled`, keeping the permission error as cause, and creates nothing in the private folder) and
  clears what it owns for a file after a successful checked load (a journal whose file holds the old or new bytes is
  discarded with its backup and stage).
- Each `SafeWrite` commit runs in one `NSFileCoordinator` write (`SafeWrite.coordinateWrite`,
  `SwiftiumFileIO/Apple/FileCoordination.swift`): coordinated writers (Finder, iCloud, other apps' file presenters) wait
  from the rollback-source capture through the callers' final destination checks (EditingSession and ProjectFile repeat
  them inside the publication), publication and rollback.
- On a volume without `renamex_np` exclusive/swap renames (exFAT, FAT32, some SMB) a save refuses with the POSIX error;
  there is no non-atomic fallback (a three-rename swap can lose a folder on a crash).
- Immutable byte baselines and fingerprints guard conflicts. Generated exclusive creation keeps the report files when a
  later project attachment fails. Linked image staging/authorization takes part in save, recovery and history.
- Limits: uncoordinated writers can still race the final check/rename. Read-only URL readers that cannot lead to a save
  (`PcbDocument.load(url:)`, the CLI's direct reads, template folder listings) are not checked. Mapped baselines do not
  establish filesystem or iOS safety. No universal atomicity, CAS, native grant/renewal, exFAT/FAT32 or power-loss promise.

## Platform and dependencies

- macOS/iOS Apple silicon: CoreGraphics/Metal/CoreText, Foundation/Network/Security, system zlib/SQLite and the approved
  Earcut/Clipper2/OCCT.
- Package code reaches security-scoped access and bookmarks only through FileIO's `FileAccess` (Apple
  `SecurityScopedAccess`); the app's `RecoveryView` and view-only file importers call the native APIs.
- Debt: Model image conversion imports CoreGraphics/ImageIO; Session exposes some format types.
- SQL TLS runs on a Network.framework TDS framer (TLS 1.2-1.3).
- A Windows/Linux split must keep these contracts and replace platform services explicitly; no port exists.

## Entry points

- `SwiftiumKit/Sources/{AltiumFormats,AltiumContainer,SwiftiumModel,SwiftiumSession}`; lower
  `SwiftiumKit/Sources/SwiftiumFileIO/SafeWrite.swift`.
- CLI: inspection, preserve, render, generated creation and shared editing scripts; JSON capability refusals.
- App consumers go through Session. [Module rules](../architecture.md#modules-and-boundaries),
  [GUI source table](../gui-handoff.md#source-entry-points); no file-I/O-only debug hook.

<a id="limits-and-known-bugs"></a>
<a id="deferred"></a>
## Contracts and open items

- Open work: [deferred](../tracking/deferred.md); open bugs: [known bugs](../tracking/known-bugs.md).
