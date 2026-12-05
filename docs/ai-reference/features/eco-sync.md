# ECO sync (schematic to PCB)

Scope: comparing a compiled project with a board, the apply as one undo step (Session, CLI, popup), the ECO writer and its
save gates, net and class rules. Footprint placement, first placement, 3D bodies and the from-scratch check are in
[eco-placement](eco-placement.md). Net rules 1-9 are summarized under Rules.

## Compare

- `EcoDiff` and `EcoChange` (`SwiftiumKit/Sources/SwiftiumDerived/Project/EcoDiff.swift`; net rules in `EcoDiff+Nets.swift`).
  `EcoDiff.compare(_ project: CompiledProject, board: Board, footprints: Set<String>?)` returns the lines sorted by kind,
  then natural order of subject.
- A line: `kind`, `subject`, `before` (board), `after` (schematic), `reason` (nil: applicable as far as the inputs tell),
  `note`, `drops`. `problems` lists the lines with a reason; `counts` the lines per kind.
- Kinds: `componentAdded`, `componentRemoved`, `footprintChanged`, `relink`, `designator`, `comment`, `componentType`, `parameter`,
  `netAdded`, `netRenamed`, `netRemoved`, `pinNet`, `netClass`, `differentialPair`, `differentialPairClass`,
  `componentClass`; info kinds `pcbOnlyComponent`, `pcbOnlyNet` (`Kind.isInfo`, rule 7: kept, never changes).
- `CompiledProject.linked(to: PCBSide)`: the compile relinked to another board of the project (`check` cleared). The board
  side (`DocumentSession.side()`) takes the net classes of the board version (`board.classes`), not of the file as read
  (`source`), so an applied class line is not listed again.
- `CompiledProject.footprintNames`: the upper-cased footprint names the compile checked parts against (nil: no lookup).
- `ProjectSession.ecoDiff(pcb:)` (`SwiftiumSession/Project/EcoQueries.swift`): the cached Base compile against the main
  PcbDoc, or another binary PcbDoc the project references (relinked). Footprints: the compile's footprint check (project and
  installed PcbLibs), then the installed catalogs for names neither has (`ProjectSession.ecoCatalog`): a name found there
  joins the set; an ambiguous or unresolved one gets the catalog's reason.
- CLI `swiftium eco <PrjPcb> [--pcb <PcbDoc>] [--json]` (`SwiftiumKit/Sources/swiftium/EcoCommands.swift`): problem lines,
  then counts per kind; `--json` the full diff.

## Rules

### Components

- Matching: `link` (path, multi-part siblings), then `unlinkedParts` for PCB components still unmatched (a Relink line;
  ambiguous when the fallback parts are claimed by two PCB components or name two physical parts).
- Matched: designator (exact), comment (`placedComment` against the board's comment text; no line when the schematic comment
  is empty), footprint (case-insensitive, `placedFootprint`), parameters (by name, case-insensitive), Type
  (`componentType`: the part's schematic `PcbComponentKind`, `CompiledProject.Component.kind`, against the board
  component's; a stored combination that maps to no type gives no line; applied as `Component.kind`, written by
  `kindRecord`).
- Unmatched part with a footprint: Component added (one per designator). Unmatched PCB component: removed when
  `SOURCEUNIQUEID` is set (reason when locked), else PCB-only info. PCB-only means an empty `SOURCEUNIQUEID` (the model fills
  an absent `SOURCEDESIGNATOR` with the designator).
- Ambiguous fallback components (two PCB components relinked to one part, or one part per designator twice) keep their pads'
  nets and get no pinNet lines, only the ambiguous relink line; their pins do not count toward a net's pin count.
- A linked pad whose designator matches no pin of its part gets a pinNet line to no net.

### Parameters

- Compared only on components whose board copy has PrimitiveParameters; the comment, `Component Kind`, `Footprint` and
  `Component.*` vault links are not parameters here; a board value's `{}` reads as `=`.
- An empty or `*` schematic value transfers as an empty one. The compare tells absent from empty (`Match.parameters` /
  `transferred`): a board parameter the part lacks gives a line with `EcoChange.drops` (the apply removes it; the popup's
  remove tone); any other parameter line sets `after`, empty included.
- A multi-part part's parameters are every unit's, the lowest unit's value first (`Match.parameters`).
- The PrjPcb comparator options are not read.

### Nets

- Rules 1-9: greedy weighted assignment (ties `N = name(S)`, then natural order of `name(S)`, then of N),
  rename, split, merge, Net added, Net removed unless free pads or PCB-only components keep it (info), one target net per
  linked pad, pads read by geometry key.
- Single-pin nets: an unnamed one keeps no PCB net (it keeps a board net of exactly its name; alone on a removed PCB net it
  gets no pinNet line, netRemoved implies it); a named one (net label, port or power port) is kept or added like any net.
- After the greedy assignment an S that keeps no net (its pins on added parts only, or its pads' nets kept by heavier S) keeps
  the unkept PCB net of its name, case-insensitive; a rule-7 kept net of that name is kept by S too (`netAdded`).
- Pins of added parts count in pins(S), without a pinNet line.

### Net classes

- A sheet class missing on the board, or with members the board class lacks. A member whose net the ECO leaves off the
  board (an unnamed single-pin net, rule 6; a net label with no pin) is left out and the rest applies; a class lacking only
  such members gives no line.
- Members only the board class has are kept (no removal from a class, except a removed net, which leaves every net class
  naming it). An emptied class stays with no member.
- The board side of a compare reads the classes of the edited version (`DocumentSession.side()`: `board.classes.userNetClasses`), so an applied class line is not listed again.

### Component classes

- `CompiledProject.componentClasses`, `Match.componentClasses`: the compile generates one class per sheet instance with
  parts whose PrjPcb document has `ClassGenCCAutoEnabled=1` (`Options.componentClassSheets`, read by
  `ProjectSession.compileOptions`; a document without the key generates none), named after the sheet symbol that placed it
  (each channel copy its own symbol or Repeat name), the top sheet after its file name without extension; members are the
  physical designators of the parts placed on that instance (not below).
- A part with units on several sheets is a member of its lowest unit's sheet class only.
- With `[PrjClassGen] CompClassManualEnabled=1` a part's `ClassName` parameter puts it in that class too (unconfirmed).
- The compare: a generated class missing on the board, or whose members differ from the compile's (physical designators; a
  matched part by its designator after the ECO), gives a `componentClass` line whose `after` is the whole membership
  (members the compile does not give are removed).
- Parts not on the board (no footprint) are members, so a member whose Component added line is refused stays one too. A
  board member naming neither a board component nor a part stays and is not compared.
- Board-only classes (user ones, or generated ones whose sheet is gone) and built-in classes are never touched. Blanket and
  parameter-set component class directives are not read. Boards saved before annotation (members `F?`, `C?`) get member
  lines.

### Differential pairs

- Directives `DifferentialPair=True`, optional `DifferentialPairClassName`, on a wire's directive: the compile pairs the nets
  `<name>_P` and `<name>_N` (case-insensitive) into pair `<name>` (`CompiledProject.differentialPairs`) and gathers each pair
  class's pairs (`differentialPairClasses`).
- Compare (`EcoDiff+Nets`): a pair whose two nets are on the board after the ECO and that no board pair holds (matched by its
  two nets) gives `differentialPair` (`after` "P, N"); a board pair of its name on other nets makes it a problem line; a pair
  class missing or lacking members gives `differentialPairClass` (members only added). Board-only pairs are kept.

### Reasons from the compare

Footprint not found (when a name set is given; `EcoDiff.notFound`), ambiguous fallback, pad not in footprint, pad locked
(flags bit 0x0004 clear), component locked, a new or renamed-to name a rule-7 net keeps. The writer and save-gate reasons use
the same `reason` field.

## Board delta and writer

- `BoardDelta` carries `addedNets` (added net i takes Nets6 slot `slotCount + i`, so rows of the same delta may name it),
  `renamedNets`, `removedNets` (`applied` refuses one any row or polygon still names: `removedNetReferenced`),
  `changedComponents`, `componentParameters` (whole set per component, empty clears) and `classes` (whole value). Nets first,
  then the primitive rows.
- `BoardDelta.applied` moves rows naming an added net's `slotCount + i` to the slot the append took when the document's slot
  counter has run past `slotCount` (any delta tried or undone on the document; the plan's checks are such tries).
  `LibraryPrimitive.boardHeader` is public in SwiftiumDerived for it.
- ECO field path (`BoardDelta.isEcoFieldChange`, `PcbEditing.swift`): the one exception to `rowRefusal`'s component and lock
  rules, only in a delta with `ecoFields` set (the ECO apply's): a component child or locked row whose only change is its
  net, or a component's designator or comment text whose only change is its text, passes. Pour pieces never pass; any other
  field change of a component child refuses.
- Writer (`AltiumFormats/PCB/PcbPreservingWriter+Eco.swift`), gated by `PcbDocument.savesEcoChanges` (a task local, on by
  default, read once per opened board: `savesEcoChangesAtOpen`; off: `ecoChangeRefusal`, "Net, class, parameter and source
  link edits are not saved on this board."):
  - Nets6 `NAME` of another length (a same-length rename saves with the gate off; with the gate on any rename passes
    `netRefusal`), Nets6 append (a sibling record cloned, `NAME` set) and removal with every stored net index renumbered
    (`renumberingNets`; Polygons6 `NET`; the reopen board via `boardAsSaved`).
  - `PrimitiveGuids` net entries (one per Nets6 record, `netsKind`) follow removals and appends, Header count following
    (`structuralSideStreams`).
  - Polygons6 `RESTORENET` follows a rename and is emptied when it names a removed net, gate on or off; refused beside a
    polygon edit in the same save (the stream is rewritten whole).
  - Classes6 member edits and appended classes, cloned from the last user class of the kind (never an auto-generated one; no
    user class of the kind refuses; a board with no Classes6 refuses with `noClassTableRefusal`); the producer gives the
    `UNIQUEID` (`PcbClasses.uniqueID(forNewClass:kind:avoiding:)`, derived from kind and name, rehashed past existing ids);
    the writer refuses a new class without one.
  - DifferentialPairs6 net names and appended pairs (below); PrimitiveParameters value edits, removals and appends within a
    component's group (`COUNT` follows; `PrimitiveParameters/Header` counts groups); Components6 `SOURCEUNIQUEID` of another
    length (record resized). `editedRecord` is the one property-record rewrite.
  - Differential pairs: an appended pair clones the last DifferentialPairs6 pair record, else the built-in one
    (`PcbBuiltInRecords.differentialPair`); a board with no stream gets it with its Header; a board whose PrimitiveGuids holds
    pair entries refuses an added pair; a new pair takes `PcbClasses.uniqueID(forNewClass:kind: "Pair")`; the pair class
    appends to Classes6 KIND 6 as other classes.
  - Refusals (`netRefusal`): a rule scope naming a renamed or removed net, a class or pair still naming an old name, a
    removal with a polygon edit in the same save, a removal on a board whose side streams name net objects (`ID=Net`,
    `KIND=Net`), a kept Connections6 line of a removed net, a component without a parameter group, a class removal or
    rename, a pair removed or renamed.
  - With an unsaved component move or flip they save in the same save (the net renumber runs over the move's bytes; class
    edits compose onto a flip's Classes6 bytes, `movedClasses`).
- Commit check: `checkWritable`, run by `PcbEdit.delta` through `PcbConstraintArchive.checked` (the archive's own `check` is
  empty), runs the same code as the save.
- The store's detached board load keeps the caller's task-local gates.

## Apply

- `SwiftiumSession/Project/EcoApply.swift`: `ProjectSession.ecoEvaluate(pcb:writerCheck:)` (off the actor, nothing
  changed) returns an `EcoPlan`: every compare line, the applicable ones with reason nil, and one `BoardDelta` that passes
  evaluate's check on the compared version. `ecoApply(_:as:)` commits it on the board's editor as one transaction ("Update
  PCB", one undo step; `staleVersion` when the board moved since the plan).
- Check tiers: evaluate runs no writer check by default: `refusal`, `applied` and `PcbDocument.ecoCheck` (the writer's ECO
  rules `ecoRefusal` and the side streams an ECO save rewrites, without the record encoders, renumber walks and container
  checks). `writerCheck: true` (the CLI) runs the full commit check on each attempt. Apply commits through the full commit
  check (`PcbEdit.delta`); when it refuses what evaluate passed, nothing is committed, the plan is made again on the same
  version with the writer check and thrown as `EcoReplanned` (`ProjectSession.replan` keeps `EcoPlan.parts`,
  `changedParts`, `footprints`); `EcoModel` shows that plan (`reevaluated`, state ready) for another press.
- `PcbEcoFacts`: what the ECO checks read of the opened board alone (`netsNamedByName`, `parameterGroupRefusals`,
  `connectionLineRefusals`), built once per opened board and shared by its versions (a Mutex held while the facts build).
  `ecoCheck` checks parameter edits against `parameterGroupRefusals` instead of rewriting PrimitiveParameters, so a
  component with no record to copy or a record the encoder refuses is found at apply. The net-object scan of a net removal
  (`namesNetObjects`) is a byte search.

### Plan (`EcoApply.plan`)

Lines to delta per kind:

- Nets: renames first, then adds at slot `slotCount + i`, removals with every row on the net as a no-net `changed` row; pin
  nets; relinks.
- Designators: the owned designator text, else `SOURCEDESIGNATOR`; the save renames it in place in the built-in side and
  Inside / Outside Board classes; user classes keep the old name (`PcbDocument.savedClasses`).
- Comments: the owned comment text. Parameters: `=` stored as `{}`.
- Net class members: added only; a removed net leaves every net class naming it in the same delta (line note "Leaves net
  class C").
- Component class members: the line's `after` is the whole membership (members it lacks are dropped, kept ones keep their
  order; the writer rewrites the `M0..` tokens).
- Differential pairs and their classes: after the net classes, gated by `savesEcoChanges`.
- Placement lines (Component added, Footprint changed): group `[componentAdded, footprintChanged]` after the net groups,
  before the component lines ([eco-placement](eco-placement.md)).
- Component removed lines: group before the placements; remove the component with every row it owns
  (`BoardDelta.rows(ofComponents:in:)`, one scan per attempt; a `changed` row of a removed row is dropped).

Pre-screen (`EcoApply.prescreen`, no writer check) gives the writer's cheap refusals:

- Gate off (`PcbDocument.savesEcoChangesAtOpen`): every gated line gets `ecoChangeRefusal`.
- Parameter lines of a component whose groups refuse (`PcbDocument.parameterGroupRefusals`).
- A renamed or removed net that a rule scope (a quoted name, `'X'` or `"X"`, any case; refused, not rewritten) or a by-name
  place names (`netReferenceRefusal(net:gone:classes:namedByName:)`; for a removal only differential pairs as `classes`).
  Rename A->B plus add A counts A as gone for the by-name check (stricter than the writer).
- A removed net a Connections6 line names (`PcbDocument.connectionLineRefusals`, the writer's `renumberingNets` sentence),
  whatever the gate.
- Component removals: behind `PcbDocument.savesComponentRemovalsAtOpen` (off: `EcoApply.componentRemovalRefusal`, and the
  delta holds no removal); a board whose side streams refuse every removal (`PcbDocument.componentRemovalStreamRefusal`, the
  writer's `componentRemovalCheck`: a ShapeBasedComponentBodies6 not one per body, an unknown PrimitiveGuids type id of a
  removed kind, an `ID=<Kind>#n` parameter group) gives that reason before any check; a locked component keeps the compare's
  reason.
- Removals and placements in one save: the writer refuses a save whose Components6 removes and appends
  (`placedWithRemovalRefusal`) only while `savesComponentRemoveAndPlace` (on by default) was off at open
  (`PcbDocument.savesComponentRemoveAndPlaceAtOpen`). Then the pre-screen reads `PcbDocument.componentRecordChanges` and lets
  removals win: with a removal line applicable or a removal standing unsaved, Component added lines get
  `placementWithRemovalRefusal`; with a placed component standing unsaved, removal lines get `removalWithPlacementRefusal`;
  Footprint changed lines are not concerned. A save lifts both with no reopen (the session rebases on the saved file). With
  the gate on, one plan applies and saves removals and placements together.

Then the whole delta is checked (`refusal`, `applied`, `ecoCheck`, or with `writerCheck` `PcbConstraintArchive.checked`); on a
refusal, kind group by kind group, a refusing group's lines (a component's parameter lines together) are halved in order
(`EcoApply.halving`: a passing half kept in one check, a refusing one halved down to one unit; k refusals among n lines cost
about 2k log n checks); each refusal becomes the line's reason.

### Copper re-net

A pin line's pads take the free copper of their old net with them.

- `PCBCopperConnectivity.islands(ofPads:in:)` (SwiftiumDerived, once per plan in `Context`) floods from each pad over the
  tracks, arcs, vias and fills of its net with no component and no pour, by the fabrication check's contact (`shape`,
  `PCBManufacturingConnectivity.touches`) per copper layer and through vias; only those nets' rows are built
  (`PCBSceneBuilder.build(only:)`). A pad is an end. The flood buckets each net's lands in a uniform grid (median land size)
  and stops on cancellation (remaining islands `unread`).
- `Context.renetCopper`, after every pad edit of the delta, moves the island to the line's net (no net too) when every pad
  it reaches ends on that net in the delta. When it reaches a pad left on another net (or removed), a pour piece, footprint
  copper, a region or a via through an internal plane of the old net, or a contact is uncertain (either shape cannot be
  built, the touch test is unsure, or an undrawn copper row of the net lies within reach: `Island.uncertain`), all of it
  stays and the line gets `EcoChange.note` ("Its tracks and vias stay on GND: they also reach U2.3 on GND", "...: uncertain
  contact with pad 2"; "go to no net" when the same delta removes the old net).
- A pad drawing no land or with no shape is `unread`: nothing moves, note "Copper not checked: pad shape unreadable".
- Notes show under the ready row (`EcoChangeList.Row.note`) and in `--json`. Same delta, one undo step.

### CLI apply

`swiftium eco <PrjPcb> [--pcb <PcbDoc>] --apply --output <new PcbDoc> [--json]`: evaluates, applies, saves the board as the
new file (an existing file or the board itself refused, never in place); prints the problem lines, then applied counts per
kind (`--json`: `saved`, `applied`, `problems`). Problem lines are not errors (exit 0). The CLI runs with the gate on
(the default), so gated lines apply too. The text output prints no notes (`--json` does).

## Popup

- `SwiftiumEditorPCB/PCB/EcoModel.swift` (`@MainActor @Observable`; states evaluating, ready, applying, done, failed): starts
  `ecoEvaluate` when created; `list` (an `EcoChangeList` built once whenever `plan` is set); `grouping` (by kind, by
  component) and `onlyBlocked`, bound by the sheet; `sections` = `list.sections(grouping, onlyBlocked:)`; `canApply` false
  when the plan's delta is empty; `apply()` = one `ecoApply`; `staleVersion` evaluates again and leaves the new list for
  another press (`reevaluated`); `cancel()`. "Apply N of M" counts N from `EcoModel.applicableCount` (`plan.applied`).
- `SwiftiumDerived/Project/EcoChangeList.swift` (pure, Sendable): one `Row` per plan line (id = its index):
  - Tag and tone: New / Rename / Remove for nets; Move / Connect / Disconnect for pins (a Disconnect's new value "no net");
    New / Remove / Footprint / Relink for components; Designator / Comment / Type (`componentType`) / Value (parameter named Value, case-insensitive)
    / Parameter (add or remove tone when it only adds or drops); New / Members for classes, New / Nets for differential pairs; Kept (info) for `pcbOnly*`.
  - Old and new value (nil when empty); state ready, blocked(reason), waiting(on:reason:), info; `note`. A line waits only
    when it is a pin line whose new net is a blocked Net added line (case-insensitive); every other blocked line shows its own
    reason. A class line with an empty board side reads New.
  - `Row.subject` is nil when the subject equals the new value (a new net). `total` (non-info lines), `applicable` (ready
    lines), `blocked`.
  - Sections by kind: Nets, Pin connections, Components, Parameters, Classes, Only on the board (kept); empty ones omitted,
    rows in plan order, Parameters and the kept section start collapsed. By component: one section per designator (a pin's
    before the first `.`, a parameter's before the first space, else the subject; a designator rename under the board
    designator) in natural order, then Nets (net and `pcbOnlyNet` lines) and Classes. Each section: count, blocked, waiting,
    header flag ("N blocked, M waiting"); `onlyBlocked` keeps blocked and waiting rows and drops empty sections.
  - `EcoChangeList.csv`: one line per row in plan order, `kind,object,action,old,new,status,message` (the CLI's kind names,
    the tag, ready / blocked / waiting / info, the text under the row; RFC 4180 quoting, CRLF).
- `SwiftiumEditorWorkspace/PCB/EcoRequest.swift`: `BoardViewModel.eco`, `beginEco(_ board:)` opens the board's tab (or
  brings it forward) and shows the sheet.
- `Swiftium/PCB/EcoSheet.swift` draws the list: spinner while evaluating; "Everything can be applied" (`eco-clean`) when
  nothing is blocked; a segmented By kind / By component (`eco-grouping`) and "Show only blocked" (`eco-only-blocked`, a
  checkbox on Mac, a switch on iPad); one bordered `DisclosureGroup` per section (`eco-section-<title>`, inside
  `eco-changes`; not a native List). A row: the tag as a tinted pill, monospaced subject (once when it equals the new
  value), old value struck through, arrow, new value green; an added line shows only the new value, a removed line only the
  removed value; a changed class member or pair net list shows only the items removed and added (the CSV keeps the full
  lists); trailing green checkmark (ready) or red mark (blocked), none for waiting and kept rows; the note under it in red
  (blocked) or secondary (waiting: "Needs <net> above"; by component "Needs the new net <net>: <reason>"). No summary chips, no footer hint, no per-line choice, no validate step.
  Cancel and "Apply N of M" (`eco-apply`). After `EcoReplanned` it says "The board changed; the list is new."
  (`reevaluated` reused).
- "Export List…" (`eco-export`, toolbar row) saves the whole list, whatever the filter, through `fileExporter` (CSV, default
  name "ECO <board>").
- Menu: the command table's Design section (`CommandCatalog.design`: `eco.update` D U, `eco.import` D I;
  `EditorCommand.design(_ context:)` builds them per tab, not cached with the table): Mac and iPad menus (`CommandItems`
  `.design`), the D letter popup (`EditorShell.keyCommands`). Design > Import Changes From <project> on a board tab (D I);
  Design > Update PCB Document <file> per binary PcbDoc of the selected tab's project (D U with one board; several: listed
  without a letter, a click picks; none: one disabled item). No capsule button. `EditorCommand.all` has no `eco.*` entries.
- The navigator's project row context menu ends with the same entries (`EditorShell.menuItems`:
  `EditorCommand.design(boards:)` on `BoardViewModel.ecoBoards(of:)`, the one filter `ecoBoards(_:_:cache:)` the Design menu
  uses). `ecoBoards` reads each board's header once per path, cached in `BoardViewModel.compoundBoards` (false cached too,
  for the app run: a board whose header read failed, or saved from ASCII to binary while open or outside the app, stays
  unlisted until restart).
- The model calls `ecoEvaluate` and `ecoApply` on the session, not through the board's `EditQueue`: the editor checks the
  apply's base version before and after its awaits, so a canvas edit and the apply never both land on one version; the loser
  is refused as stale (a canvas commit via `PcbConstraintsModel.commit(label:build:)` gets `staleBase`; the popup evaluates
  again). Never lost.

## Limits

- Net renames and removals refuse (gate on or off) where the writer does not rewrite a net by name: a design rule scope, an
  internal plane, a differential-pair routing entry, a union entry ("Net GND names
  an internal plane"); a quoted class or component of the net's name refuses too.
- A net removal refuses while a kept Connections6 line or a polygon, body or shape-based region names the removed net, even
  one owned by a component the same update removes (the line applies on the next run); most real removals refuse until that
  is handled.
- Every check of the plan takes slots from the document's counter, so the committed version may hold dead net slots before
  the added nets: the writer renumbers net indices as for a removal (`netOrdinals`: appended net i at ordinal kept + i),
  refuses a polygon edit in the same save, and the reopen checks compare every row's net by name (`keepsNetsByName`). With an
  unsaved polygon edit, an ECO that adds nets can pass the first evaluate and be refused at apply ("Save the polygon edit
  before adding or removing a net"; a save lifts it; the refusal keys on `netOrdinals` in `PcbPreservingWriter+Eco.swift`).
- Evaluate does not run the writer's record encoders, renumber walks or container checks: a refusal only they find shows at
  apply as a re-planned popup (`EcoReplanned`), one press later.
- Copper re-net: pours keep their net (an island touching a pour piece of the old net stays whole); footprint copper,
  regions and copper text do not move; a no-net pad moving onto a net takes no copper; an uncertain contact keeps the island
  whole; an undrawn non-pad copper row of the net (invalid track, arc or via) keeps every island of the net with copper
  (`ponytail:` whole-board box); every internal plane of the old net keeps a via island, whatever the via's span. The
  islands' scene is built again by the re-plan after a commit refusal.
- Component removal: saves only where the canvas Delete saves. The pre-screen counts a resolvable removal line as applying:
  when the commit check then refuses it, the Component added lines still wait that run; an unsaved canvas Delete with the
  removal gate off also makes them wait. The removed designator stays in its user component classes in the session, as the
  canvas Delete; the save drops it from every component class.
- Parameters on a component with several PrimitiveParameters groups (a `VARIANTGUID=System` group holding the vault link
  `Component.ItemGUID/RevisionGUID/VaultGUID` before the default group; the reader merges them): a value is edited and a
  parameter removed in the group storing it; an added one goes to the first default-variant group. A `NAME` stored twice
  for a component refuses.
- Component classes: a board class the compile no longer generates is kept; a PrjPcb document without
  `ClassGenCCAutoEnabled` generates none.
- Direction is schematic to PCB only: no back-annotation, no rooms. A part's footprint is the name the schematic part carries,
  found in the project's PcbLibs or the installed catalogs: none found is a problem line, never a guess. New parts land
  grouped right of the outline ([eco-placement](eco-placement.md)). PCB-only components (empty `SOURCEUNIQUEID`) and their
  nets are only listed, never removed. A pad matching no pin of its part gets no net (a pinNet line to none). After a net
  split, each pad that changes net takes its free copper island (Copper re-net); copper not reached stays on the old net.
