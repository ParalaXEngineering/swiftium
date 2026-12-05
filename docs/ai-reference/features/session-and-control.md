# Document sessions, history and external control

Scope: canonical document ownership, versioned edits, undo/save/recovery, headless control leases and the script API.

<a id="status"></a>
<a id="what-exists"></a>
## What it does

Shared document ownership, versioned edits, undo/save/recovery and headless leases implemented; app-attached control/MCP remains unavailable.

### Authoritative documents and transactions
DocumentStore pools by canonical file and actual held grants, sharing content/history across windows/projects/
previews while selection/camera/tools/modal drafts stay local. DocumentSession and EditingSession capture base
versions; stale edits refuse, previews allocate privately, one accepted gesture/group publishes one transaction.
Document-qualified IDs, native UIDs and source slots are distinct. Modern sheet/library/catalog ChangeSet,
invariants and saved-content equality support undo-to-clean; history keeps 100 entries, no byte cap,
with at least one possibly larger entry, not a whole-process memory budget. Format-owned public type leakage is debt.

### Publication and lifecycle
Long derivations run detached with provenance/generation checks; obsolete work does not install. Cancelling a
viewer discards its answer, not another viewer’s shared build. A newer input invalidates shared work; cancelled
waiters exit promptly. Viewer/table tasks are owned/cancellable; 30-second eviction grace preserves active owners.
Close reserves canonical sessions and drains accepted queued edits before Save/Discard/Cancel, releasing owners/
scopes only after successful decisions. Cancel Close restores editing/publication; retirement and disposal differ.
A board's edits, undo, redo and saves queue on one `EditQueue` (`SwiftiumEditor/Canvas/EditQueue.swift`,
FIFO, a close refuses new work and cancels only the last
queued edit, `drain` lands the rest; `running`/`isBusy` count queued tasks until each ends). The sheet
is on it too (`SheetViewer.queue`, schematic-editing), the library editor too (`LibraryViewer.queue`,
library-editor "Edit serialization"; `CatalogCloseCoordinator.prepare` drains every library queue until none is busy).
Catalog aliases share content but not window state. Cross-document operations have no global transaction.

### External control and recovery
One controller per canonical document, local UI or one external client. Headless scripts acquire leases before
mutation, log commands/results and group consecutive compatible nonempty steps into one undo transaction.
Revoke must prevent both next command and suspended final publication. Viewing remains free. App-attached clients
need persistent banner, command log, take-back/revoke/follow-client viewport UI and separate viewport first.
Private debounced recovery captures sheets/libraries/projects/catalogs/OutJobs, includes linked image content and
identity reservations, and supports Recover/Discard. A flush whose capture an edit overtook captures again
(manual flush only); an edit during a timer-driven capture
reschedules the capture a full debounce later, so a crash in that window, a failed capture or write, and UI drafts not yet
committed to the session can still lose the latest edit.
An interrupted file-only save makes opens refuse with `InterruptedSave` until `InterruptedSave.resolve(.restoreBackup|.keepFile)` (`Documents/InterruptedSave.swift`, CLI `recover-save`).
Saving durability and platform assumptions are in [file I/O](file-io-and-formats.md#save-publication).

## Entry points

`SwiftiumKit/Sources/SwiftiumSession/Documents/{DocumentStore,DocumentSession,EditingSession,RecoveryStore}.swift`,
project control/writes, catalog and project editor facades. CLI `sheet-script`, `library-script`, `catalog-script`,
project and output/PCB command adapters expose JSON and the same capabilities. In-place script save is explicit,
last/once where required; no implicit save. App `BoardViewModel`, `OwnedTasks`, `EditorCommand`, close coordinators
and `RecoveryView`. Debug access/restore/project hooks in [GUI handoff](../gui-handoff.md).

<a id="limits-and-known-bugs"></a>
## Contracts and limits

Full-load recovery is not checked. No cross-process lease/CAS, project-wide atomic edit, synchronous every-draft recovery, disk watcher or universal
power-loss guarantee. App-attached MCP is not enabled by the existing headless lease implementation. `DocumentSession.log` keeps the last 1000 control commands with their JSON results (`logLimit`). One project parameter editor per visited project stays until the store closes: editor history is limited to 100 entries (no byte cap); output-job editors are released with their project.

## CLI surface

`swiftium <verb> <file> [options]` (`SwiftiumKit/Sources/swiftium/main.swift`: `usage` text at line 11, the `verbs` table at line 1402, the dispatch at line 1479). There is no `--help`; the one global flag is `swiftium --version` (prints `swiftium <number> (<commit>)` from `SwiftiumVersion`, exit 0): a missing or unknown verb, an unknown option or a missing file prints the whole `usage` to stderr and exits 64. Exit codes: 0 success, 1 error (also a `bench` regression), 64 usage error. `--json` is accepted by most verbs and prints the machine-readable form. `SafeWrite.disableInPlaceFallback()` runs first, so the CLI never writes in place. Environment: `SWIFTIUM_DIGIKEY_CLIENT_ID`, `SWIFTIUM_DIGIKEY_CLIENT_SECRET`, `SWIFTIUM_MOUSER_API_KEY` (else the Keychain).

| Area | Verbs |
|---|---|
| File facts | `info`, `stats`, `dump`, `query`, `preserve`, `rebuild`, `move`, `bench`, `synth`, `memory`, `render-bench` |
| Render and pick | `render`, `scene3d`, `pick`, `inspect`, `connected`, `measure`, `text`, `schematic-colors`, `compare-schematic-pdf` |
| Project | `project` (create, add, remove, list, `erc`, `param`, `close`), `resolve`, `hierarchy`, `nets`, `compile`, `netlist`, `variant`, `variants`, `params`, `annotate`, `find`, `replace`, `find-similar`, `probe` |
| Schematic and library files | `sheet-new`, `sheet-script`, `sheet-template`, `library-new`, `library-inspect`, `library-script`, `list`, `extract`, `compile-intlib` |
| PCB | `pcb` (fields, set, add, delete, move, place, repour, export-step, and more), `board`, `stackup`, `impedance`, `rules`, `constraints`, `drc`, `eco`, `eco-scratch`, `gerber`, `pickplace` |
| Outputs | `export-pdf`, `outjob`, `bom` |
| Templates | `template` (list, check, create, vias, fab, library, import-project, sheet-template), `sample-project` |
| Catalogs and libraries | `dblib`, `dblib-edit`, `dblib-connect`, `libraries`, `catalog-script`, `catalog-tables`, `catalog-search`, `catalog-inspect`, `catalog-resolve`, `catalog-check`, `catalog-alter-sql`, `part-search`, `supplier-search` |
| Recovery | `recovery`, `recover-save` |

## Where Swiftium's own data lives

`SupportFolder.url` (`SwiftiumKit/Sources/SwiftiumFileIO/SupportFolder.swift`) is the one root: `~/Library/Application Support/Swiftium` (inside the app container on iPad). Under it: `Recovery/` (`RecoveryStore.applicationSupport`, `SwiftiumSession/Documents/RecoveryStore.swift:25`), `SaveBackups/` (`SafeWrite`), `Outputs/<job digest>.json` (output-job run cache), and `libraries.json` (the library registry, `LibrarySettingsModel.swift:43`). A test host or a process with `SWIFTIUM_TEST_SUPPORT` set uses a temp folder instead, so tests never touch the real one. The CLI `recovery` and `--recovery-dir` take an explicit folder.

<a id="tests"></a>
## Tests to extend


<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items

App-attached control UI then MCP: [plans](../plans/README.md#not-scheduled). Every new write adds native reopen and
semantic ledger rows in the same batch. Related: [GUI publication and close](../gui-handoff.md),
[editor rules](../editor-ux.md#rules), [file I/O](file-io-and-formats.md#save-publication).

## Script API parity

Shared schemas: CLI `SwiftiumKit/Sources/swiftium/LibraryEditingCommands.swift` (both scripts), Session placement/interaction/properties; [schematic](schematic-editing.md), [library](library-editor.md), [GUI wiring](../gui-handoff.md). API action routes:

| GUI | Shared API | Script step |
|---|---|---|
| Sheet placement | SheetPlacement/SchematicEdit | sheet-script place(record or tool), place-part, wire; source schemas list supported kinds/fields |
| Library geometry | LibraryPlacement | library-script place(tool,item,points/point); wire orthogonal |
| Remember/Tab/turn | PlacementSequence.defaultPoints/draftPoints, rememberedTemplate/transformedTemplate, partTurns | placement-template value; place defaults:true; turn-placement quarterTurns/flip (X flip, Y flip+2 turns, Space 1) |
| Snaps | PlacementSnap.grid/points/anchors/point, ObjectSnap.nearest | snap.grid or bare grid; enabled:false whole ticks; objects pads/vias/vertices/arcs, ticksPerPoint/reach default 5pt |
| Drag/Properties/stack/arrange/images | LibraryInteraction/SheetInteraction/TrackDrag/SheetDrag, LibraryProperties/SelectionProperties, LibraryEdit.replacePadStack, shared arrange, SheetImage/replaceImage | drag/drag-handle, properties, library pad-stack, arrange, image/image-file |
| One transaction | Session command arrays | Consecutive compatible nonempty group steps |

Coordinates/grid exact ticks (10,000/mil). No snap/grid preserves input; explicit snap defaults 100mil. Sheets grid-only, object targets footprint placement. Templates last script; library numbering per item/tool; suffix zero-padding kept, unnumbered/U? unchanged, text starts sequence. Typed library value overrides template incl. numbers/layers. Templates/turns do not edit; finished object uses leased transaction. The current schema is authoritative, with the same capability, save and undo refusals as the GUI.
