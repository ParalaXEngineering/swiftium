# ECO placement (footprints, first placement, 3D bodies)

Scope: how an ECO (and `pcb place`) puts a library footprint on a board: placement rows, footprint lookup, Component added
and Footprint changed lines, records written on an empty board, 3D bodies and models, and the from-scratch sync check.
Compare, apply and the popup are in [eco-sync](eco-sync.md).

## Footprint placement

- `PcbFootprintPlacement.added` (`SwiftiumSession/Documents/PcbFootprintPlacement.swift`) turns a PcbLib footprint `Board`
  into a `BoardDelta.AddedComponent`: the component row (new `UNIQUEID`, `PATTERN` = item name, primitives locked) and its
  tracks, arcs, pads (library stack carried), vias, fills, texts and regions placed by `ComponentPlacement.placed` (the
  transform `MoveComponent` uses), plus a designator and a comment text cloned from the board's overlay texts. Label texts sit
  at the box's left edge (no metrics).
- `BoardDelta.applied` appends the component after `added`, then its rows owned by it. `PcbFootprintPlacement.slots` gives
  origins right of the outline, in rows.
- Writer (`PcbPreservingWriter+Place.swift`): appends the Components6 record, cloned from the first in-BOM Standard
  component outside a union (keys rewritten or blanked, never inserted), the Header count and a component `PrimitiveGuids`
  entry where the stream holds component entries. Standard means `COMPONENTKIND`, `COMPONENTKINDVERSION2` and
  `COMPONENTKINDVERSION3` each absent or 0 (`standardKind`). No Standard component: the record is built from
  `PcbBuiltInRecords.component`.
- Canvas Paste of a component uses the same writer ([pcb-edit-controller](pcb-edit-controller.md#paste)): an `AddedComponent`
  carrying `record` (the source's Components6 bytes, kept in `Board.placedComponentRecords`) clones it instead, nothing
  blanked, keeping its own kind; the gate refusal names it (`pastedComponentRefusal`).
- Gate `PcbDocument.savesEcoPlacements` (on by default; off: commits pass, the save refuses with "Placing or changing a
  footprint is not saved on this board.", `ecoPlacementBlocker`, also for a changed `PATTERN`; no recovery snapshot while it
  stands).
- Placed rows name the component by slot; the record lands at its ordinal (a slot burned by a discarded version makes them
  differ): the writer and `boardAsSaved` map every saved row's component index to the ordinal (`renumberingPolygons` over the component ordinal map,
  `OrdinalChanges.movedAppends`).
- A component move or flip (the placed one or any other) saves in the same save as the placement.
- A footprint row on a copper, plane or mechanical layer the board lacks refuses, except a new component's Mechanical 17-32
  layer past the board's own, which the placement adds (`PcbFootprintPlacement.lacks`). The reason names the layer ("The
  footprint uses Mechanical 20, which this board does not have", `PcbFootprintPlacement.layerRefusal`; a body too).
- CLI: `swiftium pcb place <PcbDoc> --lib <PcbLib> --footprint <name> --designator <D> [--comment <text>] [--at X,Y]
  [--rotation DEG] [--bottom] [--output PATH]` (no `--at`: the next slot).

## Placement lines

`EcoApply` applies Component added and Footprint changed lines (`SwiftiumSession/Project/EcoApply+Place.swift`).

### Compare side

`EcoDiff.parts` (Component added, by reference) and `changedParts` (Footprint changed, by PCB designator; the two may share
a name), not encoded: `nets` (pin designator to its target net, rule 8; absent = no net), and for added parts
`uniqueIDPath`, `comment` (the footprint name when empty) and `parameters` as the board stores them (comment, kind, footprint
and `Component.*` left out, `*` as empty, `=` as `{}`; every unit's parameters, the lowest unit's value first).

### Footprint lookup

`ProjectSession.ecoFootprints`, before the detached plan in `ecoEvaluate`; each name once, ignoring case:

1. Project PcbLibs in PrjPcb order through `library(at:)` (an open library's unsaved edits included).
2. The enabled installed PcbLibs (each parsed once).
3. The installed catalogs (`DocumentStore.installedCatalogs`, published by Settings > Libraries; `ProjectSession.ecoCatalog`).
4. `ProjectSession.ecoEvaluate(extraFootprints:)` names, after all of the above (a name one of them finds or calls ambiguous
   keeps that answer).

- First each placement line's own footprint path (`EcoDiff.Part.footprintPath` / `row` / `catalogKeys`, from the compile's
  `placedFootprintPath` = the current model's `MODELDATAFILE0`, `placedPart`, `placedCatalogKeys`): a part placed from an
  installed DbLib or Local SQLite catalog (a catalog key `FILE/TABLE\ITEM` names the file) takes that row's Footprint Path of
  the name (`keyedRecords` + `inspect`); else its `MODELDATAFILE0` file name, resolved under the catalog's library folder as a
  footprint reference. A path that resolves to exactly one entry wins over every other entry of the name; paths of one name's
  lines picking two entries give one reason ("the parts' footprint paths name 2 different footprints"), no guess.
- A name no path picks goes by name: a DbLib or Local SQLite catalog's footprint references whose item is the name
  (`CatalogSession.referenceUses`) resolved under its library folder, an IntLib's footprint entries of the name, gathered over
  every catalog; two different entries in one catalog or across catalogs: ambiguous ("is in catalog.sqlite, other.sqlite 2
  times").
- Loaded by `CatalogReferenceResolver.placementFootprints` (open library tab first, fingerprint check, the entry by its
  listing index so two items of one name in an IntLib stay apart, each library parsed once). Two items of the name in one
  project or installed library: a problem line.
- A catalog whose library folder is set but cannot be opened says "Library folder access needs relinking".
- Catalogs open only when a name is missing (then all of them), with the session's own owner, released after the compare; a
  cancelled evaluate stops between catalogs (a live DbLib connect is bounded by its connection timeout, default 15 s).
- Nothing loads while the board's `savesEcoPlacementsAtOpen` is off.

### Plan

`EcoApply.placement`, once before the attempts:

- Gate off: every placement line gets `ecoPlacementRefusal`; a name not found gets `EcoDiff.notFound`.
- Added parts: one `PcbFootprintPlacement.slots` call and `added(rows:avoiding:)` (rows once per footprint, UNIQUEIDs unique
  across the delta); `sourceUniqueID` = the part path (a multi-part part's highest unit, `Match.sourcePart`, as a relink line's
  `after`); comment text = the part comment; the part's schematic Type (`EcoDiff.Part.kind`; a kind with no type stays
  Standard); with `savesEcoChanges` on, `AddedComponent.parameters` (written by `applied` to `componentParameters` of the new
  slot).
- The save (any gate) adds the designator to its side's built-in class and to "Inside Board Components" when the part's box
  (pads, tracks, arcs, vias, fills; the origin for a part without them) meets the Board6 outline, else "Outside Board
  Components", last (`PcbDocument.savedClasses`; `pcb place` too; `PcbClasses.followingComponents(outline:)`, arcs read as
  chords).
- Footprint changed lines get `PcbFootprintPlacement.changed` (locked component, missing layer: the line's reason).
- Per attempt (`Context.place`) the pads take their pin's net by name (nets added in the same delta included; not on the
  board: the line's reason); a changed footprint drops the pinNet edits of the old pads it removes.
- `PcbFootprintPlacement.changed(_:to:name:nets:rows:in:)`: an `ecoFields` delta; the row keeps x, y, rotation, layer,
  designator and IDs, `pattern` = name (`changedComponents`); every owned row is removed except the designator and comment
  texts (bodies too); the new rows are placed at the origin (bottom flipped) and owned by the component; pad nets from `nets`
  (nil: the old pad's net by designator). `BoardDelta.refusal` lets an `ecoFields` delta remove and add rows of a component
  whose `PATTERN` it changes.

### Writer

- A changed `PATTERN` of any length (`changedPatternRecord`, record resized, `SOURCEFOOTPRINTLIBRARY` blanked where stored).
- A placed component's PrimitiveParameters groups (`placedParameterGroups`: the first owned component's group headers cloned
  with `PRIMITIVEID` = new `UNIQUEID`, `ID=Component#<saved ordinal>` where stored, the parameters with an empty `VARIANTGUID`).
- Both save only behind `savesEcoPlacements` (and `savesEcoChanges` for the parameters and classes). The store's detached
  board load keeps both task-local gates.

## First placement on an empty board

A save writes the records a board has no sibling for from built-in records (`AltiumFormats/PCB/PcbBuiltInRecords.swift`):

- The first Components6 record (Standard, library keys left out); designator and comment texts on the side's overlay at 60
  mil, 10 mil stroke, stroke font Default (`PcbFootprintPlacement.defaultLabel`); the first Nets6 record; the first user
  class of a kind; the Footprint / System / plain PrimitiveParameters groups and the stream itself when absent.
- `newBoard` (BoardGenerator, New PCB, `board generate`) writes 14 built-in classes and empty Components6, Nets6 and
  PrimitiveParameters. A board without Components6 / Nets6 (older New PCB) takes its parts and nets in new storages framed as
  their kind.
- A new storage (a generated board's first pads, texts, tracks) has its component, polygon and net indices renumbered to the
  saved ordinals as the kept streams are.
- A placed pad with no board pad of its form to clone (stack block, mask fields: the writer's `compatible`) clones its own
  PcbLib record: `PcbLibrary.footprint` keeps each pad's record and row in `Board.padRecords`, `PcbFootprintPlacement.rows`
  carries it (`Added.padRecord`), `BoardDelta.applied` keeps it on the new pad slot (a board value: every version, undo), and
  the Pads6 append encodes the placed row into it (header, position, sizes, mask, designator, the stack block).
- A placed framed or inverted text with no board text of its box clones its own PcbLib record as pads do
  (`Board.textRecords`, `Added.textRecord`; with no own record `framedTextRefusal`).
- A hole-only pad (every size 0 or below, a hole) and a text of height 0 encode in authoring mode.
- A component (`placedComponentRecord`) or parameter value (`editedRecord(twins:)`) Windows-1252 cannot spell is written as
  its plain form (`?` for the rest), `UNICODE__<KEY>` (UTF-16 charlist) and `UNICODE=EXISTS` (first and last token).
- Mechanical 17+: a new component's rows or bodies on Mechanical 17 or above that the board lacks add the layer:
  `BoardDelta.applied` appends Mechanical 17 up to it (at least to 32; named `Mechanical <n>`, only the used ones enabled)
  after the board's V7 rows, and the writer appends their Board6 keys (`PcbBuiltInRecords.mechanicalLayerKeys`); a record
  whose V7 rows are not Mechanical 17 up in order refuses.
- A footprint change in place refuses on a board without siblings. A flipped (bottom) placement of a pad stack with per-side
  settings refuses (`MoveComponent`).

## 3D bodies

A placed or changed footprint brings its 3D bodies and their embedded models.

- Read: `PcbLibrary.placementBodies(footprint)` (`AltiumFormats/PCB/PcbFootprintBodies.swift`, once per footprint): each body
  row with its outline, record and the embedded model its `MODELID` names (block, stored payload; a model the library does not
  embed is not carried). An open project library: `EditingSession.placementBodies(id)` (the archive's parse, no file read).
- Place: `ComponentPlacement.placed(_:bottom:)` runs the record through `placedBody` (`MoveComponent.swift`, the body rewrite
  a move and a flip use: `MODEL.2D.X/Y`, `ROTZ` plus the rotation, minus on the bottom side, `BODYPROJECTION` toggled and the
  layer byte and `V7_LAYER` moved by a flip), with the outline doubles too and values written at any length; the model
  block's `ROTZ` follows. `PcbFootprintPlacement.added(bodies:)` puts them in `AddedComponent.bodies`; `changed(bodies:)`
  removes the old bodies with the other owned rows and adds the new ones (`BoardDelta.addedBodies`). A body on a mechanical
  layer the board lacks refuses. `applied` appends each row owned by the component, its outline in the contour pool, and
  keeps the placement in `Board.placedBodies` (by body slot; every version carries it, an undo drops it).
- Write: the record with the component
  index, its twin (`placedBodyTwins`), both Header counts and `PrimitiveGuids` entries where the stream holds body entries;
  removed bodies drop from both streams (refused when the twin stream's count differs). `placedModelStreams` (in
  `structuralSideStreams`, so the writer and `verifyPreservedStreams` agree): each model ID the board lacks once, its block
  appended to Models/Data, the payload as the next Models/<n>, the Header count. Behind `savesEcoPlacements`.
- 3D before the save: `preview3DParameters` reads a placed body from its record, `input3D` a model the board lacks from the
  placed payload.

## From-scratch check

`swiftium eco-scratch <PrjPcb> [--work <dir>] [--json]` (`SwiftiumKit/Sources/swiftium/EcoScratchCommand.swift`):

- Clones the project folder (the deepest folder above the PrjPcb and every document it names) into `--work` (a removed
  temporary folder when absent); adds a new board as New PCB writes it (`BoardGenerator`, 100 x 80 mm, 4-layer starter) to
  the copy's PrjPcb with the folder's PcbLibs the PrjPcb does not list (the CLI has no installed library or catalog); runs
  `ecoEvaluate(writerCheck: true, extraFootprints:)`, `ecoApply`, saves as a new file, reopens, compares with `mainPCB`.
- Footprint source: the project's libraries first; a name none has is cut from the original board
  (`EcoScratchResult.boardFootprints`: each component's tracks, arcs, pads, vias, fills, texts but its designator and
  comment, regions, no bodies, moved back by two `footprintPlacement` transforms, R(-r)(q - o) on the top, R(r)(M(q - o)) on
  the bottom, every pad checked to come back to its place; the first component of a name wins; `footprintVariants` counts
  names whose other components differ; a bottom component whose pad stack is not flip-invariant cannot be moved back:
  `footprintsUncut`; each cut pad keeps its board record with the row those bytes hold; a cut via keeps every land).
- Output counts the footprints cut from the board and the placement lines no shipped PcbLib has (`notInLibraries`,
  `libraryFootprints` 0 when the project ships none).
- Compared: designators, footprint per designator, pad nets (`U1.3` to net, pads of components on both boards,
  case-insensitive), component and net classes (a missing built-in one tagged; members of Top / Bottom Side and Inside /
  Outside Board Components are not compared: they follow where a part sits, and the update places every part on top outside
  the outline).
- Prints PASS, SKIP (no schematic or no PcbDoc of its own) or the refused lines grouped by kind and message (subject and
  values as `<X>`, `<old>`, `<new>`, whole words), then the differences, the original board's own ECO line count (0: in sync)
  and the time.
- `tools/eco_scratch.py --cli <swiftium> [--corpus DIR] [--work DIR] [--only NAME ...] [--timeout S]` runs the PrjPcb projects
  of a corpus and ranks the causes by projects then lines.

## Limits

- Bodies come as the library was opened (an open library's unsaved body edits are not placed); a body with holes or a tail
  after its outline refuses; a model already on the board (same ID) is reused whatever its stored `ROTZ`; the
  `UniqueIDPrimitiveInformation` word for a body is taken as `ComponentBody` (a guess).
- The derived body twin has straight-edge vertices only (the library's tessellated points; round bodies stored with arc
  vertices differ).
- An appended body, as a removed one, needs the twin stream to hold as many records as ComponentBodies6 (or neither stream),
  else the save refuses with `bodyTwinAppendRefusal`.
- No `UniqueIDPrimitiveInformation` record for new pads.
- The catalog lookup searches only the catalogs enabled in Settings > Libraries, and an IntLib catalog by name only; a part's
  `MODELDATAFILE0` counts by its file name (the stored value is the saving machine's absolute path), so two library files of
  that name under one folder pick nothing (by name then); one keyed read and one row read per part placed from a catalog (no
  batching).
- With `savesEcoChanges` off a placed part has no parameters and no side class member.
- A pinNet line on a pad the new footprint adds stays listed as a problem until the reopen.
- Placed parts are top side, 0 degrees.
