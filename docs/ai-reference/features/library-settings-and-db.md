# Libraries settings and database sources

Scope: the Libraries registry (DbLib, SchLib, PcbLib, IntLib and diagnostic SQLite sources), grants and bookmarks,
installed PcbLibs for the compile, DbLib definitions and their mapping editor (the DbLib Home page), Local SQLite binding,
live SQL Server connection policy and the Edit Connection sheet. Records, Place Part and the live session's rows are in
[catalog](catalog.md); the wire protocol in [sql-client](../references/sql-client.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- Settings registers sources; enabled sources feed Place Part. File Open only inspects / opens: it never registers, enables
  or connects a DbLib. Configure can create a disabled registration and select Local SQLite, Library Root and Catalog Folder.
  Binding is Swiftium-local; the DbLib is unchanged.
- Place Part path: registry (enabled source + grants) -> a manual SQLite binding validates its exact mapping and uses a
  pooled editable catalog; otherwise a live SQL Server session (every table read into memory after connect, reloads on change) -> geometry resolved from
  SchLib / PcbLib or IntLib (embedded libraries are edited in place: [file I/O](file-io-and-formats.md)).
- Live SQL Server reads (no offline cache: an unreachable server is a failed status) and compatible manual SQLite bindings.
  A live DbLib tab binds the store's pooled live session (`DocumentStore.catalog(at:for:connectionOptions:)`, shared with
  Settings and Place Part): its Records page browses and edits the server. A live DbLib tab edits records like a Local SQLite tab: each edit, undo
  and redo is one committed server transaction (`CatalogSession.apply`). Mapping saves go through `withMappingLock(live:)`.
- A live DbLib connects only when something asks for its session: opening its tab (`CatalogViewModel.connectLive`; it needs a
  registered, enabled live registration, else the tab shows the DbLib editor Home), loading Place Part's enabled sources
  (`PartCatalog.load`) or a CLI live verb. Settings and Test Connection probe (login and column discovery) without a
  pooled session. The registry file is `Application Support/Swiftium/libraries.json` ([session-and-control](session-and-control.md)).

## Entry points

| Surface | Entry |
|---|---|
| Session | `LibraryRegistry`; `DatabaseLibrary.definition(at:)`, `validate(_:session:)`, `connect(_:options:)`, `probe`; `DocumentStore.catalog` |
| Source | `SwiftiumKit/Sources/SwiftiumSession/Catalog/`; registry types under Session |
| GUI | `SwiftiumKit/Sources/SwiftiumEditorLibrary/Library/LibrarySettingsModel.swift` (the registry model, UI-free), `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Library/LibrarySettingsModel+Workspace.swift` (its `BoardViewModel` opens: `openPickedDbLib`, `open(_:in:)`), `Swiftium/Library/LibrarySettingsView.swift`; grants through `SecurityScopes` (`SwiftiumEditor/Workspace`); native Mac Settings, iPad / iPhone sheet; Place Part; DbLib home `Swiftium/Catalog/DbLibHome.swift` |
| CLI | `dblib FILE [--catalog FILE] --json`; `dblib-edit FILE [--rename-parameter FIELDMAP=NAME] [--visible FIELDMAP=true\|false] [--enable TABLE=true\|false] [--key TABLE=FIELDMAP] [--remap-field FIELDMAP=COLUMN] [--add-field-map TABLE=COLUMN=PARAMETER] [--remove-field-map FIELDMAP] [--connection server\|port\|database\|user=VALUE] [--catalog FILE] [--output PATH] [--json]` (section-name targets, one transaction; `--connection` is one `setConnection` edit applied last; the password is never a command-line value and is kept; it does not check Libraries settings or a Local SQLite binding, so callers must not edit a bound source); `libraries SETTINGS --action add\|enable\|disable\|remove\|location\|clear-location\|resolve-all\|connection --id UUID`; `--enabled-only`; `compile --library-settings <settings.json>` (the file must exist) |
| Debug | `-librarySettingsPath`, `-showLibrarySettings YES`, `-librarySettingsSelect`; `-openCatalog <dblib> -catalogPage Home\|Records`; `-dbLibRename <fieldmap>`; [hooks](../gui-handoff.md#debug-launch-arguments) |

## Registry

- `LibraryRegistry` persists versioned private config (`libraries.json`, version 1) and stable IDs. `libraries(enabledOnly:)`,
  `library(at:)`, add / remove / setEnabled / setLocation / clearLocation and actor-coherent `resolveLocations` share the roles
  source / catalog / libraryRoot / catalogFolder. Public JSON contains paths and objects; bookmarks stay private. Clear
  source refuses; clear catalog also clears catalogFolder while keeping ID and enabled state. Disable / remove / disconnect
  neither deletes files nor revokes dirty live grants. Failed or conflicted mutations keep old settings. No cross-process CAS
  or registry power-loss guarantee; headless callers need isolated configs.
- Each entry has an optional `supplierFields` {supplier field or parameter name: column, "" = Don't map}
  ([library-editor](library-editor.md)); older readers keep every entry, but an older build rewriting the file drops the
  mapping. `mergeSupplierFields(changes, undecided:, at:)` merges in one actor turn and returns the result. The entry also
  has an optional `naming` (convention, micro, kilo; absent = Automatic and defaults; [catalog](catalog.md) Naming
  conventions). Credentials are not in this file.
- `OldCatalogSnapshots.removeOnce()` (SwiftiumSession, called from `SwiftiumApp.init`) deletes
  `Application Support/Swiftium/Catalogs/*.sqlite` and their `-wal` / `-shm` / `-journal` files once (UserDefaults flag
  `oldCatalogSnapshotsRemoved`), returns the removed names and the app logs one line each (os Logger, category Catalog; the
  package imports no `os`); never follows symlinks, skips other files and removes the folder only when it is then empty.

## Grants and bookmarks

- Through `FileAccess` (`SwiftiumFileIO/FileAccess.swift`, `SecurityScopedAccess`): on macOS read-only bookmarks except the
  catalog folder, output folders and grants, and the recovery bookmarks (iOS bookmarks take no options); resolution
  `.withoutUI` / `.withoutMounting` for registry locations. A stale saved output grant is renewed when it is started.
- `SecurityScopes` keys leases by the resolved path, so a folder held through a symlinked path (`/var` and `/private/var`, a
  symlinked library folder) is the same grant under every spelling.
- `templateFiles()` leases each library root it starts (one `SecurityScopes` owner per library) and stops it when the library
  is disabled, removed or relinked, a listing no longer finds it, or the settings model goes. Every listing (lease updates
  and scan), the mutation part of a change and a reload run one at a time in FIFO order on the model; a cancelled listing
  returns nothing; every change or reload ends by releasing any lease its settings no longer justify (a disabled or removed
  library, a cleared or moved root, all of them when the configuration cannot be read; a root that merely fails to resolve
  keeps its lease).
- Fresh picked grants prevail over broken saved ones. Retain held URLs and stronger writable grants when a read-only root
  equals the save folder. A file grant gives no sibling authority; a standalone IntLib is file-only. Best-effort bookmark
  renewal cannot make a usable URL unusable if persistence fails. Resolve / list may renew cache and trigger Reload Settings
  elsewhere.
- Manual bindings with unresolved bookmarks require Local SQLite relink; Place Part must not switch them to live SQL.
  Missing / incompatible catalogs still show mappings and diagnoses, including empty tables.

## Installed PcbLibs for the compile

- `publishFootprintLibraries()` (every window, before it opens a project, in `EditorShell.startSession`; a lease is recorded
  only when access started, else retried at the next publication) and every change or reload give
  `catalogStore.setInstalledPcbLibraries` the enabled PcbLibs' resolved sources, held per library (`footprintLeases`, kept
  while it stays enabled at the same path, released when disabled, removed or relinked; the compile's reader starts its own
  scope on each file for its stat and read, so a release cannot cut an in-flight read).
- An unreadable or invalid settings file keeps the last publication and leases (a missing one publishes none); a source that
  does not resolve is published as unavailable (the compile adds an issue). Publishing does not request a recompile.
- Project search paths are not read: installed libraries are the source. The compile reads their footprint names only
  ([library editor](library-editor.md)).

## Opening DbLib tabs

- A navigator click on a DbLib / IntLib reference (`BoardViewModel.open(_:)`) selects an open, not-closing catalog tab
  synchronously; an idle sessionless DbLib tab then also retries through the File Open safe close / reopen; any other tab is
  not reconnected. A tab that is not open runs the File Open path.
- A source-access failure before tab creation opens no tab, keeps the previous selection and shows in `BoardViewModel.error`
  (editor banner or project summary); unreadable library settings still open and select the DbLib tab with the settings issue
  as its connection issue; load failures show on the new selected tab. A close refused while reopening selects the kept tab,
  which shows the reason.
- `withLocations` tries a fresh source (a pick, or the clicked plain path) first and falls back to the saved source grant when
  it is missing or unreadable; "Source library access is unavailable" means neither is readable.
- Retries are not coalesced or cancelled: repeated clicks can queue several reopens of a failed tab, and a retry that finishes
  after the user selected another tab selects the catalog again.
- Idle sessionless tabs can retry after repair (file open or navigator click); live work requires safe close / reopen before
  rebind. DbLib aliases and raw SQLite pool by canonical working file, sharing content and history, with separate displayed
  source identity and window-local drafts.

## DbLib definition and mapping writer

- `definition(at:)` reads bounded UTF-8 / BOM or CP1252 metadata; malformed or control-newline input refuses. Exact snapshot
  mapping compatibility is checked before binding. In-process comparison data is fuller than JSON: JSON omits connections,
  credentials, filters and search paths and cannot round-trip the definition. Custom SQL never executes; no SQL write-back or
  automatic source repair. A live-SQL session's mapping is the one read at its connect.
- Mapping writer (`DbLibEdit` / `DbLibCommand`, `DbLibEditingSession`): rename a parameter, set `VisibleOnAdd`, set a table's
  `Enabled`, choose a table's key field (that mapping's `FieldType` becomes 0, the table's other key mappings 1), remap a field
  (`remapField`: only the `FieldName` and `FieldNameOnly` values change), add a field map (`addFieldMap`), remove one
  (`removeFieldMap`: its header-to-last-entry bytes go and later headers renumber, comments stay), set the connection
  (`setConnection`, below). Every other byte stays as read; each edit is verified by reopening.
- A missing pair or line is inserted only when the edit leaves its default (`VisibleOnAdd=True`, `Enabled=False`; asking for
  the missing default is refused as a no-op), by a guessed placement: `VisibleOnAdd` right after `ParameterName`, `Enabled`
  right after `TableName`. An added `[FieldMapN]` goes after the last field map (or the last table), N = highest + 1, on the
  file's line end.
- New names are printable ASCII without `|`, `=`, `[`, `]` or edge spaces; non-ASCII is refused. Reserved bracketed parameters
  are neither renamed nor made the key, though they may be remapped and removed. Refused: removing the key mapping, a column
  or parameter already used in the table, an unknown bracketed name, an unnumbered `[FieldMap]`. Add, Remove and Update modes
  are read-only.
- A tab with a configured Local SQLite that it has not bound refuses every edit: configured means a Libraries `catalog`
  location for this source, its bookmark resolvable or not, re-read from the registry
  (`LibrarySettingsModel.localBindingConfigured`) at open and before every apply, Save and close Save; unreadable settings
  refuse too. Such a tab joins an orphaned editor holding unsaved edits (never creates one) so close can Discard. The binding
  check runs just before each edit, undo, redo and save and is not serialized with binding changes made at the same instant
  in another window.

### Bound mapping saves

The snapshot embeds the mapping and `DatabaseLibrary.validate` requires both to agree, so `CatalogSession.saveMapping`
changes both in one transaction:

1. Publish the snapshot with the new mapping plus marker `dblib_previous` = the old JSON.
2. Publish the DbLib.
3. Remove the marker.

- Each publication is atomic through `SafeWrite`; each snapshot publication first re-reads the DbLib and refuses if its bytes
  changed.
- The snapshot's `encoding` is kept; `text` and `retained_sha256` derive from the published bytes by the exporter's rule, so
  comments survive, but the BOM, `[Connection]` and credential keys are left out and credential-like comments are dropped.
  Undo and redo restore the exact JSON while the session lives (`mappingVersions`); after a reopen, returning to old bytes
  derives anew. Only a committed mapping change clears the catalog's record undo history.
- Next open (`repairInterruptedMapping(dbLib:)`, shown as `MappingRepair.notice`): crash before (1) leaves both old (the edit
  is lost); after (1) (DbLib old, snapshot new plus marker) the snapshot returns byte-exact to the old JSON and the user is
  told it was not saved; after (2) (both new plus marker) the marker goes and the user is told it finished; a DbLib matching
  neither refuses and writes nothing; a DbLib changing during repair refuses and keeps the marker. A marker in a copied file
  follows the same table by the DbLib it opens with.
- In-process: a DbLib changed before a publication refuses, nothing published. A failed (2) rolls back with the same version
  and history; if the rollback fails too, the disk holds new plus marker, the rollback is retried and saves refuse until it
  lands. A failed (3) still completes; removal is retried before the next apply, save, `saveMapping` or repair; Save refuses
  while it remains. Another writer by the end, including one saving the same new mapping first, gives `MappingConflict`: the
  editor is not reverted and the session refuses edits and saves until reopened.
- Also refused, with reasons: DbLib or snapshot changed on disk, either file read-only, a field absent from the snapshot, a
  DbLib already differing, an open record draft or delete / sync, a binding moved in Settings or not connected, undefined
  cp1252 bytes or an unknown encoding label.
- Limits: no cross-file lock, so a writer between the final check and the rename is unguarded and the next open decides; a
  real process kill is untested (crashes are simulated); another window's tab can flash the unsaved-edits refusal during a
  transaction; toggles lag on a large catalog (three snapshot copies, full re-read). No native round trip of an edited file is
  claimed.

## DbLib Home page

The default page of a `.dblib` tab (`dblib-home`). Home and Records are reached through the sidebar (at compact width also by the `dblib-page-switch` picker); a sidebar table
click and a reference preview go to Records (the preview has its own Records button). The record commands
`catalog.add|edit|duplicate|delete` and their toolbar group exist on Records only (`EditorCommand.catalogEditable` requires
`visiblePage == .records`). State: `CatalogViewModel.browserPage` / `visiblePage` / `browserPages`.

### Layout

- Regular width: a fixed 330 left pane of cards, a mapping pane with its own header and an edge-to-edge table (each pane
  scrolls), and a summary strip across the bottom; compact width stacks them in one scroll view. The table's header band
  spans the grid and only the Parameter column takes spare width; a table wider than the pane scrolls sideways
  (`ViewThatFits`).
- Cards: Connection (source name, Local SQLite file name, server and database while a live status has them, access, state,
  Last test row; `dblib-configure` when unbound; Edit), Tables used (Enabled flag with its toggle `dblib-table-enabled-<table>`,
  record count from the bound snapshot, matched by name and by schema when the DbLib names one; Home's table is the one bound
  to `tableIndex`, shared with the sidebar and Records, and a click sets it; labels are schema-qualified when the DbLib names a
  schema), Model search paths (`LibrarySearchPath`, `SearchSubDirectories`). The card's footnote states that modes are
  read-only, or shows the refusal (`dblib-edit-refusal`) on a bound or configured tab.
- "Field mapping · table" for the current table only (`dblib-mappings`): database field, SQL column type from the bound
  snapshot (the table's schema-qualified match, or a dash), parameter control tinted for the key (`FieldType=0`, "Record key
  · parameter"), Symbol Ref (`[Library Ref]`) and Footprint Ref n (`[Footprint Ref <n>]`), Visible (`VisibleOnAdd`, default No;
  `dblib-visible-<fieldmap>`, a checkbox on macOS, a switch on iOS); other values show as raw text. "No DbLib table matches
  this SQLite table" when the selected snapshot table has no DbLib table.
- With a bound snapshot the mapping lists every snapshot column in table order: mapped columns as above, other columns as a
  dimmed line with the SQL type and "Not mapped · implicit: <column>" (`dblib-implicit-<column>`; same-name implicit
  mapping, as `CatalogPrepared` / the record header; the row-id column is not exposed) with Map… (`dblib-map-<column>`), no
  Visible control; explicit rows naming no snapshot column follow. Unbound tabs list explicit rows only.
- Summary `dblib-summary`: tables used of all, records of the matched tables, mapped fields of the current table ("9 of 11",
  or "9 explicit" without a snapshot; implicit same-name mappings are not counted), connection state, format (read and write
  or read only), broken links of the loaded page (symbol and footprint counted separately, per record: an empty footprint
  association (no path and no item, any slot) is a BOM-only part and never counted; non-empty footprints count only when none
  of the record's footprints resolves; an empty symbol is broken; first affected record key; "Not checked" until the page is
  resolved against a granted library folder), distinct symbol / footprint references of the loaded page. Broken-link and
  reference counts are page-scoped only.

### Editing

- Each mapped parameter chip is a menu with a chevron (`dblib-param-<fieldmap>`): Rename Parameter… (inline,
  `dblib-rename-field`), Use as Key Field (absent on the current key), Database Field picker, Remove Mapping. Add Mapping
  (`dblib-add-mapping`; inline fields `dblib-field-field`, `dblib-field-parameter`). Reserved parameters are typed, with no
  pick list.
- Inline edits one at a time: Return commits, Escape cancels, focus loss commits a changed non-empty value on a table row,
  changing table or scope cancels; the Add Mapping row commits on Return or Add only. No alerts.
- Each gesture is one `apply` on the shown version (an inline edit's version is the one shown when it began, so a change in
  another window meanwhile is a stale refusal); refusals show on Home (`operationError`). Home, the sidebar tables and the
  summary reread the editor's state and definition as one snapshot (`DbLibEditingSession.stateAndDefinition`, parsed on the
  editor's actor) after every apply, undo, redo, save or publication.
- Every DbLib tab (unbound, live, bound) saves each gesture, undo and redo at once (`CatalogViewModel.saveMapping`: the DbLib
  file through `EditingSession.save`, published atomically by `SafeWrite`; on a bound tab `CatalogSession.saveMapping`); a
  failed save reverts the gesture and says why ("The mapping was not changed: …"). No mapping Save: the tab's Undo / Redo
  route to the editor (`CatalogViewModel.undoEdit` / `redoEdit`). Home Undo / Redo is the mapping's; Records' Undo / Redo on a
  bound or live tab are the records'. Records have no Save (each edit commits).
- An editor is left dirty only when a failed save's revert fails too: then the tab and window show edited and close asks
  Save / Discard / Cancel.
- Shared editor per DbLib (`DocumentStore.dbLibEditor(at:for:)`, holders are tab owners in the store). A close reserves in
  one store turn (`reserveDbLibClose`): the editors only its tabs hold are reserved and asked Save / Discard / Cancel once (a
  quit asks once for several windows), the others keep their holders until `commitDbLibClose` / `cancelDbLibClose`; a second
  close of another holder meanwhile refuses ("closing in another window; try again") and an open waits, then joins or gets a
  fresh editor, never one being closed. Discard writes nothing. A tab that goes away without a close (`releaseDbLibEditors`)
  drops a clean editor nobody holds and keeps unsaved edits for the next open; quit warns about them
  (`hasOrphanedEditingWork`). A reopen joins that editor on the bound Local SQLite path too (read-only; close offers Discard,
  Save refuses with the bound reason).
- DbLib editors have no recovery snapshots (a snapshot would copy the connection string to disk), so unsaved mapping edits do
  not survive a crash.
- Folder Access menu (window toolbar): Grant Save Folder… (`dblib-grant-folder`, the one item for the DbLib and the catalog
  folder) grants write access when a saved Libraries bookmark is read-only; Grant or Change Library Folder.
- Copy to (`dblib-copy-to`, result line `dblib-copy-result`, `dbLibCopyPlan`, the array form of `editDbLib`): copies the
  current table's explicit mappings to another DbLib table as `addFieldMap` commands, plus `setVisibleOnAdd` where the source
  is visible, in one `apply` and one bound save (one Undo step). Skipped with a reason, never refused as a whole: a column or
  parameter the target already uses (every entry, case-insensitive, as `refuseUsed`), a column the target's known fields
  lack, a name the writer refuses. A target table name the writer refuses skips every row. The source's key is copied as a
  plain mapping; the target keeps its own key.

### Toolbar actions

`DbLibHomeActions`, a `ControlGroup` in the window toolbar of every non-integrated DbLib tab; each writes a one-line result
under the toolbar (`CatalogViewModel.actionResult`, cleared when the next action starts):

- Test Connection (`dblib-test-connection`, `CatalogViewModel.testDbLibConnection`; result in the card's Last test row, never
  replacing State): a bound tab succeeds only when Libraries still binds this same file and it is readable; a registered
  enabled live DbLib is probed (`DatabaseLibrary.probe`: the TDS login and the `INFORMATION_SCHEMA.COLUMNS` discovery of the
  enabled tables only, through the column mapping `load` uses (`discoveredTables`); no row read, nothing written, the tab's
  session, State and Settings' statuses untouched; names the server, database, table count and encryption, or the failure's
  status text; the probe's tables are not kept); anything else says no connection is configured.
- Refresh Tables (`dblib-refresh`, `refreshDbLibHome`): rereads the binding and the editor's state, refreshes a live tab's
  session (`CatalogSession.refresh`: the counts again, one statement; a live tab whose connection failed reopens through the
  shell's safe close / reopen; without the shell it says to reopen it), reruns the loaded page unless a search is pending. An
  external change to the bound SQLite is not picked up (reopen).
- Verify Links (`dblib-verify-links`, `verifyLinks`): drops the resolver's cache and resolves the loaded page again; asks for
  the library folder when none is granted; disabled without a loaded page.

### Edit Connection

- The Connection card's Edit (`dblib-edit-connection`) opens `DbLibConnectionSheet` (`ModalShell`): Server (`Data Source`
  without its port: host or host\instance, a `tcp:` prefix kept), Port (empty = none, 1433), Database, User, Password (a
  `SecureField`, empty keeps the saved one; the password is never read out of the file). The fields are the DbLib's own
  `[DatabaseLinks] ConnectionString` (`DbLibText.connectionFields`), not Libraries settings.
- Test (`dblib-connection-test`, `CatalogViewModel.testDbLibConnection(_:)`) probes the edited bytes unsaved
  (`DatabaseLibrary.probe(data:)`), leaving out a certificate pin of another endpoint.
- Save (`dblib-connection-save`, `saveDbLibConnection`) is one `DbLibEdit.setConnection` gesture through the DbLib editor
  (one Undo step, saved at once; on a bound tab with its snapshot, whose mapping holds no connection key). Libraries then
  forgets its held session and status for the DbLib and drops a pin of another endpoint (`LibrarySettingsModel.connectionEdited`,
  as a Source relink); a tab with no Local SQLite reopens through the shell (`dbLibConnectionEdited` makes
  `BoardViewModel.open` / `openCatalog` close and reopen it even with a session).
- The writer replaces only the value of the key the reader uses per field (`Data Source` / `Server` / `Address`, `Initial
  Catalog` / `Database`, `User ID` / `UID`, `Password` / `PWD`) and appends a missing one; other keys and bytes stay. A value
  with `;`, a leading quote or brace or edge spaces is double-quoted (inner quotes doubled). Refused: an unchanged connection,
  a repeated key, non-printable-ASCII values (the DbLib's encoding is unknown), an empty server / database / user, `,` or `;`
  in Server, a port with a named instance (`SQLServerEndpoint` takes host,port or host\instance), a port outside 1-65535.
  Writer and `DbLibCommand.verified` read the result back (the live reader's endpoint, database and user). Changes report
  `connectionstring` as `(hidden)`.
- Limit (`ponytail:`): another owner still holding the pooled live session (Place Part, an ECO lookup) keeps the old
  connection until it closes.

<a id="limits-and-known-bugs"></a>
<a id="sourcebinding-lifecycle"></a>
<a id="registryaccess-api"></a>
<a id="n6-connection-policy"></a>
<a id="component-database-scope-and-authority"></a>
<a id="authority-and-boundaries"></a>
<a id="editingsession-contracts"></a>
<a id="n6-live-dblib"></a>
## Connection policy and contracts

- Registry connection options: encryption `required` (including old entries) or `allowUnencrypted`, optional SHA-256 pin
  plus endpoint (lowercase host / instance, port, exact database). `setConnectionOptions` reads the granted DbLib and
  validates fingerprint / scope without persisting credentials. Source relink clears approval; changed endpoints refuse
  before connection; legacy unscoped pins are ignored. One-shot pins bind at connect and keep that scope on refresh. CLI
  `--trust` absent clears approval; `--allow-unencrypted` sets that policy.
- Credentials are read from `[DatabaseLinks] ConnectionString` on every connect / refresh, stay in memory and never enter the
  registry, statuses, errors or any file other than the DbLib itself (only the Edit Connection sheet writes them there).
  Providers: SQLOLEDB(.1), MSOLEDBSQL, SQLNCLI variants, MSDASQL with an explicit SQL Server driver (no DSN); others refuse.
  Windows auth refuses with "Windows authentication is not supported; use a SQL Server login in the DbLib".
  TrustServerCertificate never authorizes accept-all: system trust or an explicit leaf pin is required.
- Live loads use fixed INFORMATION_SCHEMA / quoted SELECTs sequentially, without bootstrap SERIALIZABLE cross-table
  consistency; UserWhere is ignored with a diagnostic. No cache fallback: every failure (transport, timeout, login,
  certificate, encryption, schema) is the failed status, and a live tab then opens on Home only.
- Local SQLite edits affect only the working copy. SQL collation is metadata, not local search equivalence. Keep
  duplicate / missing key and missing / ambiguous / unsupported geometry diagnostics; identity is catalog UUID / schema /
  table / persisted row ID. Preview is not electrical compatibility proof. Do not invent supplier, lifecycle or project values
  from mockups.
- Catalog close gathers all decisions and saves before discard or grant release. Recovery is debounced; drafts and
  post-capture work can be lost. Shared save / rollback limits: [file I/O](file-io-and-formats.md).
- System SQLite is approved. Logical export can block SQL writers and is not
  disaster recovery. Network export requires explicit authorization. Never commit private exports, credentials, bookmarks or
  pixels.
- Debug and Release set `ENABLE_OUTGOING_NETWORK_CONNECTIONS = YES`; sandboxed Mac connection qualification stays open.
  Connection / status and encryption UI limits: [editor contracts](../editor-ux.md#q-l1m-p1).
- Not available: a search field on Home, used-by projects, revision, latency, split symbol / footprint / 3D
  search rows, repository row.

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- [Known bugs](../tracking/known-bugs.md#status-index); [DF-16/18/19 and source shortcuts](../tracking/deferred.md).
- Interchange / API: [catalog](catalog-backends.md#component-database-interchange-v1);
  [library editor](library-editor.md).
