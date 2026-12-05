# PCB copper pour engine (DF-1410)

Scope: the polygon boolean/offset bridge, the polygon pour fields, the `PcbPour` engine (solid and hatched), delta B and how the writer saves a repoured pour. Session API, editor scheduler, commands and CLI: [pcb-pour-session](pcb-pour-session.md).

<a id="status"></a>
## What it does

- Swiftium rebuilds every pour with its own engine, however far that is from the stored copper: what Swiftium shows and exports must be coherent; a difference from Altium's copper is an engine work item.
- Solid, hatched (45Degree, 90Degree, Horizontal, Vertical) and None-style pours are rebuilt; delta B replaces the pour's owned pieces; the writer saves them by default behind the polygon-edit gate (`savesPolygonEdits`, default on).
- An edit repours the pours it made stale in the background, joined to the edit's undo step; Tools > Polygon Pours > Repour Selected / Repour All; CLI `pcb repour` ([pcb-pour-session](pcb-pour-session.md)).
- Relief spokes: a spoke stays inside its own pad's air gap and is made only when, within one spoke width past that gap, it reaches pour copper; no stub ending on clearance or nothing, no spoke into a neighbour pad's gap (`PcbPour.pour`, the candidates pass after the scan).
- A polygon delete patches the scene, index and picker (DF-1460, [pcb-scene](pcb-scene.md#structural-patch)).

## Sub-areas

| Anchor | Where |
|---|---|
| <a id="r2c"></a>Session API, undo join, rebase, repoured set, engine per version, CLI | [pcb-pour-session](pcb-pour-session.md#r2c) |
| <a id="r2d"></a>Editor scheduler, declined pours, commands, status, setting | [pcb-pour-session](pcb-pour-session.md#r2d) |
| <a id="r3c"></a>Work counter and perf scenarios | [pcb-pour-session](pcb-pour-session.md#r3c) |

<a id="r1"></a>
## Polygon operations (Clipper2)

- Clipper2 2.0.1, vendored unmodified in `SwiftiumKit/Sources/SwiftiumClipper/` (file list and SHA-256 in its `PROVENANCE.md`), `clipper.engine.cpp` and `clipper.offset.cpp`.
- C bridge (`include/SwiftiumClipper.h`, `bridge.cpp`), flat x,y Int64 tick arrays with per-ring counts:
  - `swiftium_clipper_boolean`: intersection, union, difference, xor (op 3); even-odd or non-zero fill. The PolyTree result is flattened: outer, its holes, then the islands inside those holes as outers again, recursively. `fill | 2` asks Clipper's flat output instead (outers positive, holes negative, no PolyTree). Gerber, scenes and 3D use it through `PolygonBoolean.run`.
  - `swiftium_clipper_offset`: round joins; closed polygons, or open paths with round or butt ends; delta and arc tolerance in ticks. It clamps a positive arc tolerance to at least `|delta| * 1e-6` (a far smaller one makes Clipper's steps per turn overflow); 0 means Clipper's default.
  - Both return 0 on a coordinate outside Clipper2's range (`|v| > INT64_MAX >> 2`), a bad argument or any failure, and catch every C++ exception. Results are `malloc`'d and freed with `swiftium_clipper_free`.
- Swift wrapper `PolygonBoolean` (`SwiftiumDerived/Scene/PolygonBoolean.swift`), public, `Sendable`, pure functions on `[[P64]]` rings in ticks (nil where the bridge returns 0):
  - `tree(_:_:_:evenOdd:)` returns `Tree`: `rings` plus `holes` flags in the flattened order (outers counter-clockwise, holes clockwise), with `area` (outers minus holes) and `islandCount`; `tree(..., nested: false)` the flat output.
  - `offset(_:by:arcTolerance:)` for closed rings; `offset(openPaths:by:end:arcTolerance:)` with `End.round` or `.butt`. Output rings are oriented: read them non-zero, or pass them through `tree(.union, ...)` for hole flags.
  - `area(_:)`: signed shoelace area, positive counter-clockwise. `flat` fills one reserved array.
  - The internal `run` (`ScenePoint` rings) goes through `tree`.
- Windows: Clipper2 is plain C++17 with no platform code; the C bridge avoids Swift C++ interop and MSVC ABI questions (Swift imports `SwiftiumClipper` as a C module). Not built on Windows until spike W1 of [windows-port-plan](../plans/windows-port-plan.md).

<a id="r2a"></a>
## Pour fields

- `Polygon.pour` (`SwiftiumModel/PCB/Board.swift`) is a `PolygonPour`, one column of `PolygonColumns` (its concrete `Column` subscript in `Table.swift`, as the Debug read gate wants); each field is nil when the record omits its key. Parsed by `PcbImport.polygonPour` (keys 10...22 of `polygonKeys`): `REMOVENECKS`, `NECKWIDTHTHRESHOLD`, `NECKWIDTHFROMRULE`, `REMOVEISLANDSBYAREA`, `AREATHRESHOLD` (ticks², 2.5e11 = 2500 mil²), `REMOVEDEAD`, `ARCRESOLUTION`, `POUROVER`, `POUROVERSTYLE` (Int), `OBEYPOLYGONCUTOUT`, `GRIDSIZE`, `MINPRIMLENGTH`, `USEOCTAGONS`. Lengths in ticks. ASCII boards get an all-nil `PolygonPour` (read-only, no repour).
- Editable in Properties, written where the record stores the key ([polygon fields](pcb-editing-shapes.md#polygon-fields)): `HATCHSTYLE`, `TRACKWIDTH`, `GRIDSIZE`, `POUROVER`/`POUROVERSTYLE`, `REMOVEDEAD`, `REMOVEISLANDSBYAREA`/`AREATHRESHOLD`, `REMOVENECKS`/`NECKWIDTHTHRESHOLD`. Read-only (the writer's row check refuses them): `NECKWIDTHFROMRULE`, `ARCRESOLUTION`, `OBEYPOLYGONCUTOUT`, `MINPRIMLENGTH`, `USEOCTAGONS`. An edited setting lists the pour in `needsRepour`, so the repour after modification rebuilds it in the edit's undo step.
- Pour-over pairs: the editor writes `POUROVER=TRUE` with `POUROVERSTYLE=1` only (the only true pairing stored). Style 1 pours over all same-net copper; styles 0 and 2 clear same-net tracks and arcs by the Clearance rule (same-net polygons stay poured over; the 0/1/2 meaning is open).
- Draft repour in the Polygon modal: the Properties well repours the polygon as the draft sets it, never landed: `EditingState.pourDraft` applies the draft (`PcbProperties.setPolygon`) on a private board copy (nil when no pour setting changes, so the stored copper is drawn); the engine is the session's engine of the listed version, else `EditingState.pourEngine(oracle:)` (one copper scene, the same construction as `repour(_:at:)`), and `PcbPour.on(_:)` runs it on each draft board (valid because a draft changes only polygon rows). The rebuild runs detached at utility priority; the next edit cancels it. Pieces are drawn by `PcbPour.sceneObjects` through `PcbViewer.pourPreview()`; nothing is published, no delta is built, no undo step touched. Details: [polygon fields](pcb-editing-shapes.md#polygon-fields).

## Engine (`PcbPour`)

- `SwiftiumDerived/PCB/PcbPour.swift`. `Sendable`, pure, no global state, no Session or Editor import.
- `init(_:copper:oracle:boardOutline:)` prepares once per board: lands and their boxes (canonical order: ref, then layer), each pour's stored pieces, PolygonConnect rules by priority (scopes on `oracle.evaluator`; per land kind an advanced-mode rule's `SMDPAD.`, `THPAD.`, `VIA.` keys, else the plain ones; shared with the DRC's Polygon Connect), the board-edge pull-back (the first BoardOutlineClearance gap, at least `edgeFloor` 8.67 mil), region and board cutouts. `boardOutline` is the Board6 outline (`PcbDocument.preview3DParameters().outline`; the `Board` model does not hold it); empty leaves the pour unclipped.
- `rebuild(_:arcTolerance:)` (default 0.1 mil) returns `Result`: `.pieces([Piece])` (outer ring plus holes, ticks; a track piece has `width`), `.refused(Reason)` or `.cancelled`. `Task.isCancelled` is checked after the outline, every 1,024 lands of the scan, after the difference, relief, neck and island stages, and per tile.
- Steps (`pour`):
  1. Outline flattened and clipped to the board outline shrunk by the pull-back.
  2. Obstacles: other-net lands within the largest clearance or air gap (+1 mil) of the outline box, grown by kernel radius plus `PcbRuleOracle.required` with the pour's own piece (a stand-in land when unpoured; the pour's own land judged on its fresh row when one is held); keep-outs barring other copper (0x04; a keep-out saving 0 bars nothing); an unplated pad's hole where its land does not cover it (`PcbCopper.cuts`, grown by the Clearance gap of the `Hole` word, B1806); region cutouts `KIND=1`; board cutouts grown by the pull-back (B1807); other-net pours' stored pieces with a lower `POURINDEX`; with `POUROVERSTYLE` 0 (and 2), same-net tracks and arcs as other-net copper (the Clearance gap asked without the net; no dead-copper anchor).
  3. Same-net pads and vias by the first matching PolygonConnect: Direct, NoConnect (cleared by the air gap), Relief (void = pad grown by the air gap, minus spokes of the conductor width, 2 or 4 entries, 45 or 90 degrees, turned with a pad).
  4. `REMOVENECKS` opening at `NECKWIDTHTHRESHOLD`, `REMOVEISLANDSBYAREA` under `AREATHRESHOLD`, `REMOVEDEAD` islands with no same-net anchor point (point-in-island test only on anchors inside the island's box).
- Clearance exactness: every obstacle approximation contains the exact grown shape. `PcbPour.grown` grows by the gap + `tol` (+ the shape's own `error`): Clipper's round joins and ends put their vertices on the radius circle and the chords cut up to `tol` inside it; a flattened arc track adds its centreline chords' `tol` on top. Relief air gaps and NoConnect go through it; spokes are conductors. The board-edge inset shrinks by the gap + `tol` (+ `tol` more when the outline has an arc: a concave arc's chords lie outside the board). The pour's own rule admission is computed once per pour before the scan. `grown` cuts another pour's stored copper polygon above 256 vertices to the scanned pour's box grown by d + 2 tol + 1 mil before offsetting (only the scan's other-net obstacle call passes the box; exact inside the box, only rounding differs).
- Refusals (`Reason`, each with a `sentence`; `PcbPour.refusal(of:)` decides the row-only ones without an engine): not live, not a signal layer (a real split plane sits on an internal plane layer and is refused here), split plane, shelved, a `HATCHSTYLE` other than Solid, 45Degree, 90Degree, Horizontal, Vertical, None (`.hatched`, also a hatched pour with no positive track width or grid size), outline under three points, a PolygonConnect style other than Direct, Relief, NoConnect (missing = Relief), Clipper refusing a coordinate, a hole that finds no merged island (`.geometry`). No-net pours of many small pieces repour solid.
- `compare(_:with:)`: area(rebuilt XOR stored) / area(stored) and both island counts, for the corpus tests.
- Approximate: the board edge and unmodelled objects (Keep-Out layer objects are not obstacles); `POUROVERSTYLE` 0 and 2 clear same-net tracks and arcs only, not same-net fills or regions; relief spoke length and whether spokes enter the pad; dead copper by point-in-island rather than connectivity; an outline arc whose ends match neither edge stays a straight edge. `PcbRepour`'s box test is separate.

<a id="r3a"></a>
### Tiling and threads

- `tiled`: the difference, reliefs and neck opening (`local`) only look as far as the neck width, so a pour is cut into a k by k grid, k = ceil(sqrt(obstacles / 200)) (`obstaclesPerTile`), at most side / (4 margin). Each tile runs on its window (the tile grown by margin = neck width + 2 arc tolerance + 1 mil, with the obstacles, voids and spokes whose box meets the window), then is clipped back to the tile. k = 1 is the plain path.
- Merge without a whole-copper boolean: an island that does not reach a seam is final. The outers of those that do are unioned without their holes (Clipper's flat output); `PcbPour.islands(flat:)` gives each hole to the outer whose box holds the hole's box, or when several do, to the smallest outer holding its first vertex; a hole whose box more than one outer's box holds (an island inside another's hole) makes the flat placement decline and the pour takes the PolyTree path.
- Tiles run through `DispatchQueue.concurrentPerform` on min(tiles, `activeProcessorCount - 1`) threads pulling tile indices from an `Atomic`; results go into a `Mutex` in tile order, so output does not depend on scheduling.
- Cancellation: only the caller's thread sees the task, so its `checkCancel` (before each tile it takes, and between a tile's stages) sets a stop flag; other threads finish their current tile and take no new one. Also checked after the tiles, the merge and islands. The seam union is the longest call that cannot be cancelled.
- Spokes stage: the probe `(spoke ∩ band) ∩ area` skips the `∩ area` call when the probe's box meets no area edge box and its corner is inside the area; `near` reads a uniform bucket grid (indices sorted, then the exact box test).
- Seams can move a vertex by one tick of Clipper rounding (bounded by a 1e-6-of-area drift test).
- Limits: the scan and grow stage is serial and the largest stage on tiled pours. The scheduler's pours and one pour's tiles share the CPU without a common limit (each tile run takes up to `activeProcessorCount - 1` threads); a process-wide thread budget was measured and not kept (it starved tiles or gained nothing).
- Measurement: `SWIFTIUM_POUR_STAGES=1` prints one `POUR-STAGES` line per pour over 50 ms (`Stages`). `SWIFTIUM_POUR_GRID=n` forces an n by n grid (1: the plain path); tests set `grid`.

<a id="r3b"></a>
### Hatched pours

- `PcbPour.rebuild`, `tracks`: styles as stored, case-insensitive (`hatchAngles`): `45Degree` (+45 and −45 degree lines), `90Degree` (0 and 90), `Horizontal`, `Vertical`, `None` (outline tracks only); any other style refuses `.hatched`, as does a track width ≤ 0 or (with lines) a `GRIDSIZE` ≤ 0 or absent.
- R = the solid copper of the same pipeline (rules, reliefs, necks, islands, tiles). R' = R inset by half the track width plus the arc tolerance. One track per edge of every R' ring (outers and holes); lines `GRIDSIZE` apart centre to centre, phase from the board origin, clipped to R' by a Swift scanline (even-odd crossings). Tracks shorter than `MINPRIMLENGTH` are dropped. Each is a `Piece` with `width` = `TRACKWIDTH` and `outer` its two ends; region pieces keep `width` 0.
- Spoke tracks (DF-1686): a relief spoke R keeps that is not wider than the track width + 4 x the arc tolerance vanishes in the inset, so `pour` hands its centre line (hatched pours only) and `tracks` adds one track per such spoke at its own width (`RELIEFCONDUCTORWIDTH`), after the hatch tracks, never dropped by `MINPRIMLENGTH`; added only when its round-ended stroke grown by the arc tolerance lies in R, its pad or its air gap (cut to the pour area, less other copper's clearance): the rest must vanish in an opening of 20 ticks (`grow(rest, -20, tol)` empty), so its end cap never reaches another net's clearance.
- Swiftium's own choices (`ponytail:` comment in `PcbPour.tracks`): grid phase and origin, boundary tracks, pad surrounds (`USEOCTAGONS` arcs or octagons not modelled: ring edges as Clipper cuts them), `MINPRIMLENGTH`, the spoke track's ends (from the pad centre to half the track width plus the arc tolerance past the air gap), track order and record flags.
- Limits: no neck or island options of their own (the solid ones apply to R), no arc records, no octagon surrounds. A repour that rebuilds no piece, solid or hatched, is not landed (nothing appended, so the writer refuses: the landing reports it unsaveable, `pcb repour` throws). A kept spoke track is a same-net stub that joins no hatch track when the copper in front of it is narrower than `TRACKWIDTH` + 2 tol; other copper whose clearance edge sits just short of a spoke track's end cap drops that track; the pad then depends on its other spokes.

<a id="r2b"></a>
## Delta B

- `PcbPour.delta(_:pieces:on:)` (`PcbPour.swift`), pure, nil for a dead pour.
- `removed`: every live region whose header polygon is the pour (`BoardDelta.applied` removes the ShapeBasedRegion twin at the same slot with it, DF-754), and every live track, arc and fill whose header polygon is the pour (a hatched pour's pieces, or the tracks of a pour poured solid again after a style change).
- `added`: one `.region` row per region piece (outer ring then holes in ticks, header polygon = the pour, the pour's layer and net, kind 0, the header flags of a stored piece: the pour's own first, else another pour's on its layer, else any pour's, else the header default; `like` = that piece; `applied` appends the straight-edged twin), and one `.track` row per track piece (header polygon = the pour, its layer and net, the flags of the pour's first owned track, else the header default; `like` = that track).
- `BoardDelta.applied` (`BoardDelta.swift`) keeps a region or track `like` removed in the same delta as the appended rows' source record (`removedToo`), so the writer clones the pour's own old piece.
- `PcbPour.stores`: the rebuild equals the pour's stored rows (same region rows in slot order and same track rows, header, kind, contours and ends, no arcs or fills; the engine is deterministic), so the delta adds nothing for that pour.

## Writer (`PcbPreservingWriter.swift`)

- `repouredPolygons`: the live polygon slots owning a region or track appended since the open.
- Gate: `polygonEditBlocker` counts a repoured pour as a polygon edit, so with `savesPolygonEditsAtOpen` off the save refuses with `polygonEditRefusal` and the commit check and recovery snapshot skip the version, as for a move.
- Twin rule: an appended piece of a repoured (live) pour and a removed piece of it pass `pourPieceRefusal`; an appended piece of a dead polygon refuses, and pieces removed with nothing appended refuse (unless the polygon moved or was deleted, DF-1253). An opened owned piece (region, track, arc or fill) of a repoured pour still live beside the new ones refuses `pourPieceRefusal`. A removed owned track, arc or fill of a live pour that is not moved, reshaped, deleted or repoured refuses, as a removed region piece does. A free track add or remove is unchanged.
- Template: when a pour is repoured, opened pour pieces become eligible clone sources and `sameLayer` matches pieces with pieces and free regions with free regions, so a new piece clones its `like` (the pour's removed piece: its property block with `ARCRESOLUTION`, its layer byte) through `structuralTemplate`, and a free region never clones a piece. Template candidates are built once per table pass (`templateSiblings`: the lowest rank's first sibling in slot order). Regions6 and ShapeBasedRegions6 records are appended by the structural rules, Tracks6 appends carry the polygon index at offset 5 of the header; the Header counts and side streams (`PrimitiveGuids`) follow.
- `SUBPOLYINDEX` of a repoured pour's new pieces is numbered 0..n−1 in slot order (`numbered`, same value for a region and its twin).
- `POURED`: a moved or reshaped polygon that is also repoured keeps `POURED` as stored; a moved one without new pieces writes FALSE. A repour without a move leaves the Polygons6 record untouched. A landed repour clears the session's stale mark ([pcb-drc-kinds](pcb-drc-kinds.md#polygon-kinds)).
- Verifiers: `verifyPreservedStreams` compares the region streams by the ordinal map (removed pieces dropped, appended records after the kept ones, every kept record byte for byte), every other stream byte for byte; a repoured and moved polygon's record keeps its POURED token whole (`repouredRanges`, `polygonTokens(unpoured: false)`); `verifySaved` compares the reopen.
- Limit: a repour that leaves no copper (all pieces removed, none added) is not told from an unpour and refuses unless the polygon moved.
