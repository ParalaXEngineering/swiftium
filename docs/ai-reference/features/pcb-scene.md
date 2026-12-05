# PCB scene reload and edit latency

Scope: how a PCB tab gets the next board version after an edit, undo or redo without rebuilding the scene (scene patch, picker reuse, dynamic spatial index, board delta), changed object IDs, kernel picking, writer preflight cost, and the board's last view. Edit work counts: [pcb-editing](pcb-editing.md#work-counts).

## Scene patch

<a id="scene-patch"></a>
### Pads changed in place

- `PCBSceneBuilder.patch` (`SwiftiumDerived/PCB/PCBSceneBuilder.swift`) patches pad rows changed in place: the changed pads are built again with `build(only:)` with their mask and paste openings (`maskObjects(pads:)` in `PCBMaskResolver.swift`), and spliced in by identity and layer as for vias.
- A changed pad's own pad stack (a Properties size edit stores it, `PcbProperties.store`) is built with it: `Board.samePadStacks(as:apartFrom:)` (`SpatialIndex.swift`) accepts changed stacks no unchanged pad uses, a grown list whose appended stacks only changed or added pads use, or the shrunk list of its undo (DF-751; it reads live pad slots only, as an undone append leaves dead gap slots that keep the appended stack index). Shared by the scene patch, the index patch and the picker's mask check.
- Full build instead when a changed pad changes layer, owning component or hole presence (the `.Pad_Count` and `.Hole_Count` special strings read them), has a 0 x 0 land before or after (the B93 summary issue lists those pads), has a custom mask shape entry, or changes a stack another pad uses; and for issues or drill-only objects naming the pad, knockout layers, layer runs that do not match.

<a id="structural-patch"></a>
### Adds, removes and layer moves

- Tracks, arcs, fills, pads, vias and texts added, removed or moved to another layer patch: a run whose primitive lost its objects on a layer is replaced by nothing; a primitive without objects on a layer before (an added row, a layer change, a stroke text that gained its first line) gets a new run where the full build places it, found by binary search over the scene's order (layer id, then `emissionRank`: parts in order, each by slot; then the mask openings: custom shapes, outer-copper candidates (pads, then vias), hole-only pads, primitive-mask openings), never a scan. A new layer is added to `scene.layers`, an emptied one dropped.
- Fallbacks (nil = full build): a scene text reads `.Track_Count`, `.Pad_Count` or `.Hole_Count` and a row of the counted kind was added or removed (`textReads`); an added or removed pad with a 0 x 0 land or a custom mask shape entry; an added or removed comment or inverted text; a track, arc or fill with a primitive mask.
- The lineage's `runs` carry an empty range for a new run and a count of 0 for a removal, ascending (a new run at a replaced run's start sorts before it; two new runs at one place order by layer, then rank); `changed` holds every touched primitive.
- Regions and shape regions patch the same way (a polygon edit's removed pieces, a repour's appended ones): a change to either of a slot's region pair builds both again; a masked region falls back. Unpoured polygons' runs rank `(7, 1 << 31 | slot)`.
- Polygon delete, its undo and redo patch: the model keeps a deleted polygon's slot dead (no slot moves, no row's polygon field changes), so the polygon is live in one version only and its run goes or comes; refused when a live row of the version where it is dead names it. The spatial index never reads polygons (pieces are rows, under `patchLimit`); the picker's `polygonPieces` drops the deleted polygon's count with its last piece.
- One-pass splice: `patch` builds the new object array in one pass (reserve, then per edit in ascending order the untouched slice before it and the edit's objects, then the tail); the ranges are sorted and disjoint and an empty range at a run's start sorts first. `PCBPicker.patchedObjects` splices its object lists in one pass too.
- After a large-board polygon repour through the constraints model, the viewer's load publishes one scene patch and no full scene (gated). With the viewer's live check on, each published version also costs a full scene and land pass (`pcbLiveCheckBuilder`).

### Renderer

- `MetalPCBRenderer.patchedGroups` places a run with no old objects and drops one with no new ones, so a scene patched across an add or a remove renders by lineage. The renderer patches a pad run's objects in place (DF-225); a pad Properties reload without lineage takes its compare path.
- A polygon run (an unpoured polygon's tint fill and outline) splits by `blendMode` into its layer's tint group and the other group, each patched from its part; the tint group is built or dropped when the runs bring the layer's first fill or take its last.

<a id="changed-ids"></a>
## Changed object IDs

- `PCBScene.changedIdentities(since:)` (`SwiftiumDerived/PCB/PCBScene.swift`): the primitives that changed between a scene shown earlier and this one. Empty for the same build; else the union of each patch's changed primitives along the `PCBSceneLineage.base` chain (`PCBSceneLineage.changed`: every changed track, arc, fill, pad, via, region, shape region and text row of that patch, drawn or not, and `.polygon(slot)` for each polygon whose unpoured drawing it rebuilt, DF-1460); nil when the lineage does not join the two scenes (a full build, an intermediate patched scene no longer alive, or a scene whose objects changed after it was built): any object may have changed.
- `runs` (the replaced object ranges the renderer uses) are a separate field. Changes the patch ignores (component bodies) or refuses (polygon fields other than the outline, components, nets, layers) are not in the set: they go through a full build (nil) or are not drawn in 2D. Per-object redraw and DRC propagation build on this set.
- Model-level changes: `Board.changedSlots(from:)`.

<a id="picker-reuse"></a>
<a id="structural-picker"></a>
## Picker reuse

- `PCBPicker.init` (`SwiftiumDerived/Scene/Picking.swift`) reuses the previous picker's per-primitive object lists for a scene patched from its scene, and its `footprints` and `slack` when the changed tracks, arcs, fills, pads and vias keep their component (`grownShapes`). Growing shapes: the unions and maximum take the new shapes in. Shrinking: a component whose footprint shrinks on a layer gets all its footprints again from its own objects; a pad's or via's reach that shrinks keeps the slack when the old reach was below it. A free primitive other than a pad or via counts in neither.
- Otherwise (component change, a shrinking reach that equalled the slack, missing lists) the picker scans every scene object (WorkCount `pickerScan`). In a scan (and a fresh picker) slack and footprints run in four chunks on helper threads, merged by max and bounds union, while the calling thread counts and orders the objects.
- Across added and removed rows (pour pieces too: `polygonPieces` takes the previous counts with the added and removed pieces): kept when an added row's layer is already in the plain layer menu and a removed row's layer still holds an index entry (else facts rebuilt). A dimension's or polygon's run only shifts the patched object lists. Lists grow to the new slot counts and shrink back once an undone append's run left its slot empty; `grownShapes` treats an added primitive as growing shapes and a removed one as a shrink (a removed owned primitive recomputes its component's footprints; a removed pad or via whose reach was the slack scans).
- Limits: a row added on a layer the menus did not list, or a removed pad or via that reached as far as the opening slack, rebuilds the picker's facts by a scan.

<a id="net-highlight"></a>
## Net highlight

`PcbViewer.resolveNets` (`SwiftiumEditorPCB/PCB/PcbViewer.swift`) scans the scene once through its buffer and keeps the lit, recoloured objects (images left out); `applyOverlay` publishes them as `controls.netOverlayObjects` when there are some, net colours are not suppressed and no component or primitive selection is overlaid (else nil: the canvas scans), so `MetalBoardCanvas` builds the overlay renderer from them without its own scan. `netColors` keeps its meaning for its other users.

<a id="move-writer"></a>
## Component move: one writer run (DF-226)

- `MoveComponent` (`AltiumFormats/PCB/MoveComponent.swift`) is `moved(_:)` (the move and every refusal, no writer run) plus `apply(to:)` (`moved` and one writer run on the result, refusing "cannot preserve this move: ..."; a zero move returns the document without a run).
- `PcbPrimitiveEdit` (commit, capability, preflight) uses `moved`; its final `PcbConstraintArchive.patched` is the one run. The Properties preview's drawing (`PcbEditingState.edited`) uses `moved`, and its refusal comes from the preflight, so a move only the writer refuses is drawn and then refused. CLI `pcb move` and a direct `Transaction([MoveComponent])` use `apply` (the CLI save runs the writer again).
- Only the result is checked, not the input board: an input whose problem the move removes (a coordinate out of range moved back into range) is accepted when the writer accepts and verifies the result.

<a id="preflight"></a>
## Writer preflight cost

- `PcbDocument.preservingData` (`AltiumFormats/PCB/PcbPreservingWriter.swift`) on its row-wise path (an edited table with no structural change, off under `encodingAll`, dependent streams and an outline plan) compares and encodes only the slots `Table.slotsThatMayDiffer` lists (the whole table when nil), as `samePrimitives` does; other paths encode whole tables. Pads whose pad stack was edited are always encoded (`padSlotsWithEditedStacks`), so the row-wise path stays on for a stack edit; the unreferenced-stack check runs only when the stacks differ.
- `verifyPreservedStreams` collects edited records from the same candidate slots and compares records with `memcmp`.
- The CFB rebuild (`AltiumContainer/Rebuild.swift`) writes whole sector chains and little-endian fields in place; wide text entries are written in place. The writer check (`PcbDocument.verifiedPreservingData`) parses the output once: the verify reads the rebuild's checked reread (`CompoundFile.rebuiltFile(changing:)`, `patched(streams:)`); the CFB parser walks regular-sector chains without per-sector closures.
- Document fingerprint: `Fingerprint` (`DocumentStore.swift`), CryptoKit SHA-256.

## Structural contracts C1 to C3

Signatures: contracts C1 to C3, as frozen; additive growth listed below.

Contract marks used across the PCB feature docs (a signature changes only with its consumers):

| Mark | Seam | Home |
|---|---|---|
| C1 | `BoardDelta` (`SwiftiumDerived/PCB/BoardDelta.swift`) | below |
| C2 | Changed-slot report, `samePrimitives`, `Board.forked()` | below |
| C3 | Dynamic `SpatialIndex` | below |
| C4 | Geometry kernel `relation` (`SwiftiumGeometry/Shape.swift`) | [pcb-drc](pcb-drc.md) |
| C5 | Record codec shared with the library writer (`AltiumFormats/PCB/PcbRecordCodec.swift`) | [pcb-structural-writer](pcb-structural-writer.md) |
| C6 | Overlay batch, hide mask, pixel-sized objects (`SwiftiumRender/MetalOverlayBatch.swift`) | [pcb-viewing](pcb-viewing.md) |
| C7 | Editing seams: `PcbEdit.delta`, `PreviewRunner`, `CanvasPointer`, `RouteGraph.window`, `PcbCopper`, `PcbRuleOracle`, `PcbDrc`, `PcbConnectivity`, needs-repour | [pcb-edit-controller](pcb-edit-controller.md), [pcb-placement-tools](pcb-placement-tools.md), [pcb-drc-live](pcb-drc-live.md) |

<a id="board-delta"></a>
### `BoardDelta` (C1)

- `SwiftiumDerived/PCB/BoardDelta.swift`: `changed` (new row, same slot, same kind), `added` (`Added(row, like:, stack:)`, appended in order; `stack`: a pad's own new pad stack), `removed`; `touched` names the changed and removed refs and every `like`.
- `applied(to:)` removes, then changes (ascending refs), then appends in `added` order and returns `added[i]`'s ref as `refs[i]`; on `Board.forked()` the appends take private slots.
- Refusals (`CommandError.invalidArgument`, input board untouched): a touched ref dead in the board, a changed ref or a `like` whose kind differs from its row, a `.node` row, a header whose net, polygon or component names another document, an added pad naming no stack, a region add or removal on a board whose two region tables differ in slots.
- Twin rule (DF-754): an added region appends its `ShapeBasedRegion` twin at the same slot (straight edges plus the closing copy, the region's holes, no layer byte: the writer stores its template's); a removed region or shape region removes both twins.
- A pad with `stack` appends the stack, then the pad naming it (DF-751); it patches the scene and index like any added pad. `init?(from:to:)` (C2) carries no stack: its added pads name the new version's stack indices.
- A region change appends its contours to the pool and keeps the saved layer byte; a text change keeps the saved record's `shortRecord`, an appended text gets a full record (as `LibraryPrimitive.store`).
- Not the delta's job: locked, pour-piece and component-child refusals (structural commands, [pcb-structural-writer](pcb-structural-writer.md)) and component moves (`MoveComponent`).

<a id="slot-changes"></a>
### Changed-slot report (C2)

- `Board.changedSlots(from:)` (`SpatialIndex.swift`) returns `[PrimitiveKind: SlotChanges]` (`changed`, `added`, `removed`, ascending slots; kinds without a change left out; `live` = changed + added), nil only for a reparse. It runs `Table.slotsThatMayDiffer(growing: true)` on whichever version has more slots, so an undo of an append reports the appended slots as removed.
- `Board.forked()` (`SwiftiumModel/PCB/Board.swift`) forks all 13 tables; `EditableLibrary.forked` calls it.
- `PcbDocument.samePrimitives` compares the candidates of either direction and counts a slot that exists on one side only and is dead there as equal: add then delete, and add then undo, are clean (`primitivesEdited` false).

<a id="dynamic-index"></a>
### Dynamic `SpatialIndex` (C3)

- Each layer keeps its packed R-tree plus an overlay: a `removed` set filtered in `forEach` and an `added` list of boxes scanned linearly (ponytail: a dynamic R-tree only if profiles ask). The patch removes removed rows, adds added ones, and treats a changed box or layer as removal plus addition; a ref filed again after a removal (an undone delete) keeps its stale leaf filtered and lives in `added`.
- A layer whose overlay passes 1024 entries is repacked (`PackedRTree(boxes, refs)` from live leaves and additions). `layers` lists only layers with a live entry.
- Nil (full build): another document, a reparse, a changed pad stack other than the changed pads' own, a changed copper stack (`Board.copperLayers`), a changed contour or shape-outline pool, more than 4096 changed rows (changed + added + removed).
- `forEachCopper(on:intersecting:)`: the entries filed under the layer plus the Multi-Layer pads and vias whose copper reaches it, from one `UInt64` mask per such entry by copper stack position (`copperMask`: a via's span minus its removed inner lands, nothing for a span absent from the stack; a pad's stack minus removed layers, hole-only and undrawable shapes, `padDrawn`, the same tests in the same order as the scene builder's part 1). A masked entry counts by its copper alone wherever it is filed; on a layer outside the stack only the plain entries. Masks are kept through the patch.
- Limits: a changed layer stack rebuilds the index; a via filed under a layer other than Multi-Layer is still masked by its span.

### Additive API beyond the frozen signatures

`SlotChanges.isEmpty`, `.count`, `.live`; `SpatialIndex.repackAt`, `.patchLimit` (internal constants), `SpatialIndex.copperMask` and `padDrawn` (internal, shared with the scene patch's rank); `PackedRTree.forEachLeaf` (internal); `PCBSceneBuilder.emissionRank` (internal).

<a id="picking-kernel"></a>
## Picking on the kernel

- `SceneHit.hits`, `intersects` (crossing; `enclosing` stays a box test) and `inHole` (`SwiftiumDerived/Scene/Picking.swift`) decide tracks, arcs, pads, polygons and drill holes with `SwiftiumGeometry.relation` (contract C4) through `SceneHit.decide`; text and images keep their `CGPath` and bounds; `padPath` / `outline` stay drawing code. Callers: `TrackDrag`, `PCBCopperConnectivity`, `PCBNetLabels`, `LibraryViewer`, `SheetViewer`, `PcbViewer`.
- Shapes: track = segment swept by half its width; arc = kernel arc swept by half its width (a zero sweep stays Double); pad as `padPath` draws it (round and slot a segment along the long axis swept by half the short side, rectangle and octagon their corners, rounded rectangle its inset rectangle swept by the corner radius; a radius above half the short side stays Double); hole = its pad shape (round, square, slot); polygon = its rings, even-odd; rings whose box lies farther from the probe than `need` + 4 ticks are left out (none left is a miss with no shape built).
- Band: scene Doubles become ticks as `PcbRuleCheck.Outline.ticks` does: one tick of error per shape once a coordinate was rounded (rotated pads, fractional contours), one more once a radius was rounded up; the click point always carries one tick (a point on a boundary goes to the Double test). Where the Double test reads a CG path, CG's Bezier curves add 0.1 % of the curve radius plus the tolerance, plus one tick: pads and holes always, tracks and arcs in rectangle crossing.
- Answers. Point: `need` = the tolerance's whole ticks + 1; `.overlap` hits, `.clear` misses, `.closer` / `.uncertain` run the Double test (`approximateHits`). Rectangle: a convex shape, `need` 0: `.overlap` crosses, `.clear` does not, else `CGPath.intersects`; a rectangle wholly inside a drill misses. Hole: `.overlap` inside, `.clear` outside, else the hole's path.
- Kernel picks equal the Double test except where CG was wrong: CG's `intersects` misses a zero-size box deep inside copper at board coordinates around 3e7–7e7 ticks; the kernel crosses it.
<a id="picking-cost"></a>
- Cost (DF-801): a point pick on a track, arc or polygon first runs the Double test (`SceneHit.clearHits`); only when its distance lies within the kernel's band of the hit boundary (|distance − (half width + t)| ≤ band; a polygon's nearest edge against t) do `decide` and then the Double test run. The band is `decide`'s budget for a point: the click's tick, two rounding ticks, the tick `need` stands above t, and an arc's chord error (at most 100 ticks of sagitta, more at the 4096-chord cap, plus two); outside it the kernel can only agree. Everything but tracks, arcs and polygons always uses the kernel path. `hits(..., alwaysKernel: true)` forces the kernel.
- Limits: CG fills no area for a polygon ring under three points, so crossing skips such rings (the point test keeps measuring their edges); a collinear ring of three or more points has kernel edges but no CG area (no scene builds one). The 0.1 % curve slack is an observed bound of CG's circle approximation, checked up to 60 mil pads.

## Large-board open

- The large-board open target is gated in Debug.
- In load the scene build is the critical path; the spatial index (mostly the serial per-kind slot scan in `SpatialIndex.init`, then per-layer `PackedRTree` builds) runs beside it, then `PCBPicker.init`. Parallelising the index frees CPU only; a concurrent scene build showed no load gain.

## Last view

- A board tab opens on the file's last 2D view (view state, never written; Board6 is saved preserved). `Board.readView` (PcbProperties) reads `CFG2D.CURRENTLAYER`, `VP.LX`/`LY`/`HX`/`HY` (ticks, same frame as the scene) and top-level `TOGGLELAYERS` (legacy layers 1–82; Mechanical 17+ and Mid 31+ stay shown).
- On the first publish `PcbViewer` hides the file's hidden layers the board has (not when that is all of them) and sets `CanvasControls.fileViewport` when it has a positive size and overlaps the scene; the canvas's first fit (`fit` 0) frames it whole at its aspect; Fit frames the board. Reloads keep the user's layers.
- Limit: the zoom percent counts from the first fit, so it reads 100 % on the file's view until the next Fit.
