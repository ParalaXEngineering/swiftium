# API

Swiftium has three public surfaces: the Session API inside `SwiftiumKit` (what the app, the CLI and tests call), the
`swiftium` CLI, and the JSON editing scripts the CLI runs. They share one implementation: a capability exists once, as
a Session action or query, with the CLI and the GUI as adapters over it.

- [Session API](#session-api)
- [CLI](#cli)
- [Script API](#script-api)
- [Generated reference](#generated-reference)

## Session API

All under `SwiftiumKit/Sources/SwiftiumSession/`. Session publishes immutable versions and results; heavy work runs off
the main actor.

| Type | Role |
|---|---|
| `DocumentStore` | Pools one session per canonical file (symlink-resolved path plus the grants actually held), shared by every window, project and preview. `catalog(at:for:)` opens catalogs. |
| `DocumentSession`, `EditingSession` | One document's versions, edits, undo/redo (100 entries), save and the control log. Edits carry the base version they were made on; a stale edit refuses. |
| `ControlAuthority`, `ControlLease` | Who may mutate a document: the local user or one headless lease holder. Viewing stays free. |
| `ProjectSession` | A project: members, compile, sheet and PCB scenes (`sheetScene`, `pcbScene`), probes, Find Similar, ECO (`ecoDiff`, `ecoEvaluate`, `ecoApply`), annotation, Update from Library, IntLib compile. |
| `PcbEditingSession` | A board's edits, commit check, repour (`repour(_:at:)`) and pour engine per version. |
| `CatalogSession` | A Local SQLite or live SQL Server catalog: pages, search, inspect, one transaction per edit, history. |
| `PartCatalog` | The Place Part query planner over enabled sources. |
| `DatabaseLibrary` | DbLib definitions, validation of a SQLite binding, `connect` and `probe` of a live server. |
| `LibraryRegistry` | The Libraries settings registry (sources, roles, enabled state). |
| `LibraryCompilation`, `LibraryExtraction` | IntLib compile from a LibPkg and Extract Sources. |
| `OutputJobEditingSession`, `OutputJobRun` | OutJob authoring and the staged, verified output run. |
| `ProjectCreation` | `plan(_:)` and `createProject(from:in:options:)` from a `.PrjTpl`. |
| `RecoveryStore` | Debounced private recovery snapshots. |
| `InterruptedSave`, `SafeWrite` | The save journal decision and the one file writer (re-exported from `SwiftiumFileIO`). |
| `SupplierClient` (`DigiKeyClient`, `MouserClient`) | Supplier search and part lookup. |

Rules every caller follows: document-qualified IDs and exact ticks or fractions are authoritative (never source indices
or native unique IDs); previews run on private forks and consume no live IDs; one accepted gesture is one transaction;
unsafe writes refuse with a reason. Details: [session and control](../ai-reference/features/session-and-control.md).

## CLI

The `swiftium` binary (`SwiftiumKit/Sources/swiftium/main.swift` and the `*Commands.swift` files). Most verbs take
`--json` for machine output. Edits save in place only when the command says so; most take `--output <new file>`.

There is no `--help`; the one global flag is `--version`. A missing or unknown verb, an unknown option or a missing file prints the full
usage text to stderr and exits 64; exit 1 is a command error (also a `bench` regression), 0 is success. The usage text in
`main.swift` is the complete flag reference, and the `verbs` table next to the dispatch lists every verb. The supplier
keys come from `SWIFTIUM_DIGIKEY_CLIENT_ID`, `SWIFTIUM_DIGIKEY_CLIENT_SECRET` and `SWIFTIUM_MOUSER_API_KEY`, else the
Keychain. The verbs by area are in [session and control](../ai-reference/features/session-and-control.md#cli-surface).

| Area | Commands |
|---|---|
| Inspection and render | `info`, `dump`, `pick`, `connected --seed <ids> --level 1\|2`, `render ... --output <png\|pdf\|svg>`, `render-bench`, `scene3d`, `probe`, `find-similar` |
| Files | `preserve` (SchDoc, PcbDoc), `rebuild` (any compound file), `extract <IntLib> --out <dir>`, `compile-intlib <LibPkg> --out <IntLib>`, `recover-save <file> --restore-backup\|--keep-file` |
| Projects | `project` (parameters, variants, ERC, close), `variant`, `compile <PrjPcb> --erc`, `--variant` (needs `--project`) |
| Schematic and library scripts | `sheet-script`, `library-script` |
| PCB editing | `pcb fields`, `pcb set`, `pcb place`, `pcb add`, `pcb delete`, `pcb move`, `pcb repour`, `move --component` |
| Rules and constraints | `rules` (`set`, `add`, `delete`, `priority`, `query parse\|keywords\|eval`, `schema`, `set --matrix`), `constraints`, `stackup` (`set`, `add-layer`, `remove-layer`, `move-layer`, `drills`, `layers`, `read`, `extract`, `starter`, `edit`), `impedance` |
| Rule checking | `drc <PcbDoc> [--rule NAME] [--all] [--gpu] [--json]`, `drc waive\|unwaive` |
| ECO | `eco <PrjPcb> [--pcb <PcbDoc>]`, `eco ... --apply --output <new PcbDoc>`, `eco-scratch` |
| Outputs | `outjob` (inspection, generators, create, plan, set, layers, outputs, media, run, preview, check), `netlist`, `gerber`, `pickplace`, `pcb export-step <PcbDoc> --output <step>`, `bom`, `bom set` |
| Catalogs | `catalog-tables`, `catalog-search`, `catalog-script --script`, `catalog-check --root`, `catalog-alter-sql`, `part-search`, `dblib`, `dblib-edit`, `dblib-connect --trust` |
| Templates and boards | `template` (list, check, create, builtin, duplicate, stackup, rules, sheets, vias, fab, library, import-project, sheet-template), `board generate` |
| Benchmarks | `bench` |

Feature docs hold each verb's flags and refusals; the CLI never runs in place without an explicit save, and it never
falls back to an in-place overwrite when a folder cannot be written.

## Script API

`sheet-script`, `library-script` and `catalog-script` run a JSON script of steps against one document under a control
lease. The step schemas are the same values the GUI's gestures build (`SwiftiumKit/Sources/swiftium/LibraryEditingCommands.swift`
for the sheet and library scripts).

| GUI action | Shared API | Script step |
|---|---|---|
| Sheet placement | `SheetPlacement`, `SchematicEdit` | `place` (record or tool), `place-part`, `wire` |
| Library geometry | `LibraryPlacement` | `place` (tool, item, points or point); orthogonal `wire` |
| Remembered template, Tab, turns | `PlacementSequence`, `partTurns` | `placement-template`, `place defaults:true`, `turn-placement` (quarter turns, flip) |
| Snaps | `PlacementSnap`, `ObjectSnap.nearest` | `snap.grid` or a bare grid; `enabled:false` for whole ticks; object snaps to pads, vias, vertices, arcs |
| Drag, Properties, pad stack, arrange, images | `LibraryInteraction`, `SheetInteraction`, `LibraryProperties`, `SelectionProperties` | `drag`, `drag-handle`, `properties`, `pad-stack`, `arrange`, `image`, `image-file` |
| Other sheet actions | `SheetEditing` | `update-from-library`, `convert`, `handles`, `remove`, `sheet-options` |
| One transaction | Session command arrays | consecutive compatible nonempty `group` steps |

Coordinates and grids are exact ticks (10,000 per mil). Without a snap or grid the input is kept; an explicit snap
defaults to 100 mil. Sheets snap to the grid only; object snaps target footprint placement. Placement templates and
turns change no document; the finished object commits under the lease. A step the GUI would refuse (capability, save,
undo) refuses the same way.

## Generated reference

There is no generated symbol reference: the repository has no DocC catalog. The references are the AI doc
(`docs/ai-reference/`), this manual and the source.
