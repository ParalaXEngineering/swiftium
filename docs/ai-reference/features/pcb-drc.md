# PCB rule checking and draft Test

Scope: the rule check (`PcbRuleCheck`, `PcbDrc`): entry points, Clearance/Width contracts, keep-outs, waivers, barrels and cuts, Rules To Check, priority, closest points, the geometry kernel, copper lands and the rule oracle. Live checks: [pcb-drc-live](pcb-drc-live.md). Per-kind checks: [pcb-drc-kinds](pcb-drc-kinds.md). GPU narrow phase: [pcb-drc-gpu](pcb-drc-gpu.md). Violations view: [pcb-drc-view](pcb-drc-view.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- Clearance and Width share the PCB scene and the three-valued query evaluator.
- 29 rule kinds are checked (`PcbDrc.report`'s `checked` set plus the copper-graph kinds; legacy spellings `MaxMinHoleSize`, `MaxMinHeight`, `RoutingViaStyle`, `MaxMinLength`, `DifferentialPairsRouting`, `PowerPlaneClearance`, `SilkscreenOverComponentPads` count with their kind): Clearance and Width plus the further kinds ([pcb-drc-kinds](pcb-drc-kinds.md)): Short-Circuit and Un-Routed Net from the copper graph when such rules are given; HoleSize, MinimumAnnularRing, HoleToHoleClearance; BoardOutlineClearance and Net Antennae; Height and ComponentClearance; RoutingVias; UnpouredPolygon; ViasUnderSMD and SMDToCorner; AcuteAngle; LayerPairs and RoutingLayers; RoomDefinition; MinimumSolderMaskSliver, SilkToSolderMaskClearance, SilkToSilkClearance, SilkToBoardRegionClearance; Length, MatchedLengths, DiffPairsRouting; PlaneClearance; PolygonConnect; Creepage. Other kinds are **Not checked**.
- Draft Test checks unsaved rule values against enabled competing rules of its kind at one board version, with priorities as OK would apply.
- Real-board diagnostics stay partial where stated; agreement with Altium is per kind, never general DRC equivalence.

## Sub-areas

| Anchor | Where |
|---|---|
| <a id="live-checks"></a><a id="live-checks-d"></a>Live checks (advance, preview, markers, ratsnest, Design Rule Check command) | [pcb-drc-live](pcb-drc-live.md) |
| <a id="gpu-drc-design"></a>GPU narrow phase | [pcb-drc-gpu](pcb-drc-gpu.md) |
| <a id="hole-kinds"></a><a id="dead-copper"></a><a id="board-outline-clearance"></a><a id="net-antennae"></a>Hole, dead copper, Board Outline Clearance, Net Antennae | [pcb-drc-kinds](pcb-drc-kinds.md) |
| <a id="placement-kinds"></a><a id="routing-via-kinds"></a><a id="polygon-kinds"></a><a id="mask-silk-kinds"></a>Placement, routing via, polygon, mask and silk kinds | [pcb-drc-kinds](pcb-drc-kinds.md) |
| <a id="length-kinds"></a><a id="diff-pairs-routing"></a><a id="plane-kinds"></a><a id="polygon-connect"></a><a id="creepage"></a>Length, MatchedLengths, DiffPairsRouting, plane, Polygon Connect, Creepage | [pcb-drc-kinds2](pcb-drc-kinds2.md) |
| <a id="smd-kinds"></a><a id="acute-angle"></a><a id="layer-kinds"></a><a id="room-definition"></a>SMD, acute angle, layer, room definition | [pcb-drc-kinds2](pcb-drc-kinds2.md) |

## Entry points

| Surface | Entry |
|---|---|
| Derived | `SwiftiumKit/Sources/SwiftiumDerived/PCB/PcbRuleCheck.swift` (`run` on `PcbDrc.swift`, the keyed state with `advanced`/`preview`; `PcbConnectivity.swift`, the copper graph), `PcbNarrowPhase.swift` (the full pass's narrow-phase seam, [GPU](pcb-drc-gpu.md)); `Violation.closest` ([closest points](#closest-points)) |
| Render | `SwiftiumKit/Sources/SwiftiumRender/MetalNarrowPhase.swift`: `MetalNarrowPhase.make()` (nil without a device), the GPU `PcbNarrowPhase` |
| Session | PCB `checkRules(_:)`, `checkDraft(_:)`; `PcbRuleCheck.competing` (`SwiftiumSession/Documents/PcbEditing.swift`); `liveCheck()` (`PcbLiveCheck.swift`, one `PcbDrc` per version) |
| Editor | `EditorSettings.GpuFeature` (`drc`), `gpuFeatures(_:)` / `setGpuFeature(_:enabled:store:)`, key `gpuFeatures` |
| CLI | `drc FILE [--rule NAME] [--json] [--all] [--gpu]` (keeps the worst 500 details per rule, text shows 20, JSON the kept ones; `--all` keeps and prints every detail, worst first; `--gpu`: Metal narrow phase, text `checked in ... (GPU)`, JSON unchanged; JSON `closestMil` when `Violation.closest` is set). `drc waive\|unwaive` ([waivers](#waivers)) |
| App | Settings > Editor "GPU" section (`EditorSettingsView`, `Swiftium/Workspace/DisplaySettingsView.swift`); `EditorSettings.applyGpuFeatures()` (`Swiftium/Workspace/DisplaySettings.swift`) sets `PcbDrc.narrowPhase` at launch (`SwiftiumApp.init`) and on toggle |
| GUI | Results view `Swiftium/PCB/RuleCheckBlock.swift`; `RuleDraft.checkedRule()` and `PcbConstraintsModel.check(_:)` in `SwiftiumEditorPCB/PCB/RuleDraft.swift`; Test Cmd-T (150 ms debounce, cancellable), Show on Board (button `rule-test-board`, count capsule `rule-violation-count`; `ViolationMarker` rings, pills on the worst 100, `CanvasControls.violationMarkers`; `BoardViewModel.showRuleViolations`) |
| Debug | `-ruleTest YES\|board\|show`; [hooks](../gui-handoff.md#debug-launch-arguments) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

| Check | Exact/partial boundary |
|---|---|
| Clearance | Scene copper / R-tree. Touching copper of one net is connected, not a gap; so are touching or overlapping no-net tracks, arcs and texts (never a keep-out, never no-net pads/vias/fills/regions of different components; B319). Touching no-net copper of one component, any kinds, is connected; another component's stays reported. Two no-net tracks or arcs are never checked, touching or not (B319), nor a no-net pad and a no-net track or arc (B1443). Arcs within 4 ticks (`chordError`), else partial with the actual chord error. Highest-priority pair winner, NETSCOPE Different/Any/Same and ignore-footprint pad-to-pad. Matrix zero = governed but unchecked; negative/out-of-range unchecked with a reason. |
| Width | Scope = the primitives the query matches itself, not the group expansion (a Top component's Bottom tracks are not governed through it). A track or arc on a net of a saved differential pair is never Width-checked, whatever the DiffPairsRouting rules (B324; partly unreadable pairs make the result partial); an enabled DiffPairsRouting rule checks those widths per layer ([DiffPairsRouting](pcb-drc-kinds2.md#diffpairsrouting)). Per-layer `<CU>` limits, else global. Malformed layer limits, connected-copper mode (`CHECKCONNECTEDCOPPER=TRUE` or unreadable), substacks / profile widths are partial; an absent `CHECKCONNECTEDCOPPER` is the individual check, as `FALSE`. A scope unknown only for objects Width never checks (a pad's or component's `Width`) leaves the result exact. |
| Planes | Internal plane layers are not Clearance- or Width-checked and do not make the result partial (planes have Power Plane Clearance). A scope unknown only by `InPolygon` (split-plane membership) is exact when every split plane and its copper lie on plane layers; a split plane on a signal or Multi-Layer layer keeps it partial. |
| Unsupported geometry/scope | Partial, never a clean zero: unknown scope, unpoured polygons, approximated / partly drawn copper, keep-outs whose restrictions are unknown (an unreadable region value, or a keep-out drawn in the editor), texts whose glyphs lack outlines (emoji, bitmaps), vias without a removed-land map, plated holes at removed inner lands without a readable hole. No-net copper differs from every net and other no-net copper, except the never-checked pairs above. |
| Keep-outs | See [keep-outs](#keep-outs). |
| Waivers | See [waivers](#waivers). |
| Short-Circuit, Un-Routed Net | From the copper graph ([pcb-drc-live](pcb-drc-live.md)): every touching pair of two nets (ties and waivers exempted; an `ALLOWED=TRUE` rule makes the pair no violation), one entry per missing ratsnest line; a broken net under the first Un-Routed Net rule by priority whose scope 1 matches the net, dead copper under the first whose scope 1 matches the object, scope 2 not applied ([priority](#rule-priority)). Partial for split-plane regions (the artwork's centre ownership rule, DF-846), split planes without a usable region, unreadable plane nets, unpoured or undrawn copper, broken nets above the ratsnest cap. Checked only when a rule of the kind is given. |
| Results | Full violation count, worst 500 kept and displayed (the card reads "500 of N shown" when capped; CLI `--all` returns every detail, `PcbRuleCheck.run(cap:)`; DF-36; no paging in the UI), cancellable. Every violation carries a `Violation.Key` (rule position, layer, unordered primitives). The card shows tested pairs/objects, Exact/Partial/Not checked, reasons, an Altium-unverified note; stale after draft/board changes. Show on Board marks the worst 500 (nothing dimmed, net colours off, 2D), frames first (wins over the net frame); a new board version drops the markers. |

<a id="keep-outs"></a>
### Keep-outs

- A track, arc, fill or region on the Keep-Out Layer is a keep-out on every signal layer (B1442), barring all kinds unless it saves restrictions, with no partial reason; the live advance meets them through the index's Keep-Out Layer.
- A keep-out on a signal layer (the keep-out flag) is checked as copper without a net: its saved net is ignored, so it clears copper of every net, its own footprint's pads included; two keep-outs are never tested against each other.
- A keep-out meets only the object kinds its saved restriction bits bar (`Board.keepoutRestrictions`, read by `PcbImport.keepoutRestrictions`): via, track/arc, other copper (fill, region, pour), SMD pad, through-hole pad. A value the importer finds absent is stored as known and bars all kinds, no partial reason. A saved 0 bars nothing, except on the Keep-Out Layer, which bars all kinds; pours also ignore it. A keep-out with no stored value (unreadable region value, or drawn in the editor) bars all kinds but leaves the result partial ("those keep-outs save no restrictions").
- The net-tie exemption never applies to a keep-out. Rule scopes see a keep-out without a net (`netlessKeepouts`: one saved on GND does not match `InNet('GND')`).

<a id="waivers"></a>
### Waivers

- Saved waivers (`WaivedViolations`; `Board.waivedViolations`, read by `PcbImport.waivedViolations`) apply to every rule kind: a violation whose rule has a waiver naming exactly its objects (either order) is waived; the same objects under another rule stay open.
- Waived violations are kept and marked, never dropped (they stay in `PcbDrc.violations`; `PcbDrc.isWaived` sorts them where read): `report` puts them in `Result.waived` / `waivedCount` (`Violation.waived` set), never in `violationCount` or `violations`; `reportedViolations` (canvas markers, live count, status bar) and `preview` leave them out; `reportedWaived` feeds the sidebar's Show filter; CLI `drc --json` adds `waivedCount` and a `waived` array per rule, the text "· N waived".
- Kind words (`PcbRuleCheck.waivers`, `WaiverObject`): `Track`, `Arc`, `Pad`, `Via`, `PolyRegion` (ShapeBasedRegions6), `Text`, `Fill`, `Region` name primitives; `Poly` and `Polygon` a Polygons6 slot; `Component` a Components6 slot; `Net` a Nets6 slot; `Board` (index 0) is the board itself, implied by its rule's violations and left out of the set.
- A violation matches by its listed objects (component pair, polygon of dead copper and Board Outline Clearance, pad and polygon of PolygonConnect), by its key's primitives, by its net (Length, MatchedLengths) or polygon (UnpouredPolygon), and for MatchedLengths also by its net with its reference net. Only an unreadable record or an unknown kind word leaves the rule partial with the reason.
- Rule delete (`PcbDocument.applying`: the Rules tab and CLI `rules delete`) renumbers `RULEINDEX` in `WaivedViolations` and every `T<Kind>Violation` stream: records of the deleted rule are dropped, later positions move down, other bytes stay; refused when a stream does not cut cleanly, its `Header` count differs from its records, or a record has no single readable `RULEINDEX`.
- Writing: `PcbConstraintEdit.waive` / `.unwaive` through `PcbDocument.applying` (alone in a call; `PcbWaiverWriter.swift`) append one record or remove the first saved record of the rule naming the same objects, into `constraintStreams` (`WaivedViolations/Data` and its `Header` count; other bytes identical; a board without the stream gets it created; undo and redo restore the versions). `PcbDrc.waiver(for:author:at:)` (`PcbWaiver.swift`) builds the record in the forms the read side matches, each probed through `isWaived`; `waivers(of:)` gives the records an Unwaive removes; `waiverEdits(_:author:comment:at:)` is the one Waive / Unwaive for app and CLI; `violations(rule:objects:waived:)` finds a violation by rule name and the object ids `drc --json` prints.
- CLI `drc waive|unwaive <PcbDoc> --rule <name> --objects <id,id> [--comment C] [--author A] [--output <copy>] [--json]` runs the pass `drc` reports (`PcbRuleCheck.state`: enabled rules, batch Rules To Check, the file name for special strings) and saves through `editPcb` (lease, preserving save); refused when no open (waive) or waived (unwaive) violation of that rule names exactly those objects, or "No saved waiver form names this violation's objects."; `--author` defaults to `NSFullUserName()`; `--json` prints `waiverRecords`.
- Waiver edits save with component moves; a rule delete after a Waive renumbers the new record too; a structural save (rows removed) renumbers its `PRIM<i>INDEX` (`structuralSideStreams` reads the edited bytes, which win over `constraintStreams`; a drawn row's waiver names its saved ordinal after the kept rows, `renumber`); a waiver of a row drawn and deleted before the save is not saved (`withoutDeadWaivers`). UI: [pcb-drc-view](pcb-drc-view.md).

### Removed inner lands

- Binary `Vias6` keeps one byte per copper slot (nil if the record is too short); ASCII REMOVEDPADS requires `SerializeLayerHash.Version=2,ClassName=TLayerToBoolean`. Unknown / malformed / empty / doubled-equals entries mean no map (unknown); an absent key means an empty map. Writers refuse map changes.
- The shared scene omits removed inner lands everywhere (2D / 3D / picking / connectivity / Gerber / DRC) and always keeps Top/Bottom. An outer removal bit keeps the land drawn and DRC checks it exactly. A nil map draws full lands. A copperless buried via stays drill-only and pickable.

<a id="barrels"></a>
### Plated barrels at removed inner lands

- On every inner signal layer of its drill span where a via's land is removed (`Via.landRemoved`) or a plated Multi-Layer pad's stack removes it (`PadStack.removed`), the plated barrel is Clearance copper (`PcbCopper.barrels`, `Land.barrel`): the hole as `PcbDrc.Hole` reads it (round, slot as a stadium, square turned with the pad; finished size, plating ignored), the object's net and component, matrix word `Hole` (the `Hole` cells of the Clearance matrix: `Track-Hole`, `Hole-Hole`, ...; a missing cell takes the scalar gap), keep-out bits Via or TH pad.
- Tested against the layer's other copper exactly as a land (scopes, priority, matrix cells, NETSCOPE, net ties, waivers, keep-outs); same-net touching copper is connected. Pour copper (polygon pieces and polygon-owned regions, tracks, arcs) is never paired with a barrel: a pour clears the via by its own clearance (`PcbDrc.test`). Keep-out pads or vias have none.
- A barrel is no graph node (ponytail): other-net copper touching it is a Clearance violation at gap 0, not a Short-Circuit, and it changes no Un-Routed Net.
- Reasons: "N plated holes at removed inner lands have no readable hole or drill span: they are not checked on those layers" (a via whose end layer is not in the stack); "N vias save no removed-land map and are checked with full lands on inner layers".
- Built by the live full pass (`wholeCopper()`, shared with the pour engine's full build, DF-1426; `PcbPour.init` skips barrel lands); other builds take none (`PcbCopper(..., barrels: false)`, the default). Board Outline Clearance, dead copper and Net Antennae skip barrel lands.
- Work: barrels are not `drcLands`; `WorkCount.drcBarrels` counts them where built (full pass; an advance or a preview only with a Clearance rule); their pairs never go to the narrow phase (left out of the batch and of `gpuFallback`, decided in enumeration order, so CPU and GPU reports stay equal). Live: a moved via or pad rebuilds its barrels; a moved land meets nearby barrels through `SpatialIndex.forEachMasked`.

<a id="cuts"></a>
### Cuts (B1806, B1807)

- An unplated pad's hole on each signal layer of its drill span where its land does not cover it (word `Hole`) and a board cutout region's contours on every signal layer (word `Region`; a cutout Region with a live ShapeBasedRegion twin takes the twin's ref, which the scopes know) are `Land.cut` lands (`PcbCopper.cuts`, built with the barrels): no graph node, no dead copper, not counted in `drcLands` or `drcBarrels`.
- They pair with every copper, pour copper included, never with a barrel or another cut; a cut touching copper of a net is also a Short-Circuit under the pair's Short-Circuit rule. The pour clears both ([pcb-pour](pcb-pour.md)).

### Net ties

- Components6 COMPONENTKIND 3/4 decodes read-only; the writer refuses a change.
- Exempt only copper belonging to a tie against its own tie or a net of its pads (pad records even if undrawn). Unrelated nets stay checked. The exemption applies to every Clearance rule and does not make the check partial.

<a id="rules-to-check"></a>
## Rules To Check

- Only rule kinds listed in the board's design rule checker options are reported: one list for the batch DRC (Tools > Design Rule Check) and one for the online DRC, each a list of rule-kind ordinals. `PcbImport.rulesToCheck` reads both into `Board.rulesToCheck` (`PcbRulesToCheck`, Model; a non-integer token is dropped; nil for an absent stream or key). Read only: no UI changes them and the stream is never rewritten.
- Filtered: only what is reported. `board.rulesToCheck.off(_:online:)` gives the positions of rules whose kind ordinal the list leaves out (a kind with no known ordinal is never left out; an absent list leaves nothing out) into `PcbDrc.unreported`. The state still checks every enabled rule and its oracle keeps them all; `report` gives those rules `.notChecked(reason:)` with no violations; `reportedViolations` and `preview` leave their violations out. Pours and repours never read the lists.
- Batch: `checkRules()` with no rules given (CLI `drc`) and `fullLiveCheck` (Tools > Design Rule Check) use `RULESETTOCHECK`; reason "off in the board's Rules To Check". A rule asked for (`checkRules([rule])`, `drc --rule`, the rule editor's Test) is always checked.
- Live: the live builder uses `ONLINERULESETTOCHECK`; an empty list reports no violation at all.
- Shown (sidebar, markers): the published state's `reportedViolations`: after an edit the live state (online list); after Tools > Design Rule Check the full pass (batch list) until the next publish.
- Without the stream or key: every enabled rule, on both paths.

<a id="rule-priority"></a>
## Rule priority

- Higher priority wins, for every kind, no exception. The higher priority is the lower `PRIORITY` number (1 highest).
- Each kind's parse function takes its rules by ascending `PRIORITY`, then stream position (`PcbRuleOracle.ordered`), so the Rules6 stream order never decides.
- An object (unary kinds), a pair (binary kinds: the first rule whose scopes match it in either order) or a joint (AcuteAngle, by its tracks) is governed by the first rule whose scope matches it; a refused rule, or one with unknown scope matches, shadows the rules below it with a reason.
- Un-Routed Net applies it per net and per dead-copper object; MatchedLengths puts a net in the group of the first matching rule only.

<a id="closest-points"></a>
## Closest points

- `PcbRuleCheck.Violation.closest: Closest?` (`a`, `b`: `ScenePoint`s in ticks) holds the two ends of the measured length, for the canvas gap dimension. `a` lies on the first object when there are two.
- Invariant: `hypot(b - a)` equals `measured` within `PcbRuleCheck.tolerance` plus `chordError`; nil when `measured` is 0 (touching, overlapping, crossing) or is not one straight length between two points of the geometry.
- Computed when a violation is recorded, never per tested pair (Clearance: `gap` sweeps the two lands in scene order whichever land the pass meets first, so tied edge pairs pick the same pair in a full pass and in `advanced`); the CPU full pass, `advanced`, `preview` and the GPU fallback all go through `gap` and `clearance`, so the points are identical.
- With points: Clearance (closest centreline points of the closest edge pair moved by each half width towards the other); Width (across the track at its middle, radial on an arc); Un-Routed Net (the ratsnest line's pad centres); Board Outline Clearance; HoleSize (across the hole, a slot's length along it); MinimumAnnularRing (on the axis `ring` takes, hole extent to land edge); HoleToHoleClearance, PlaneClearance, MinimumSolderMaskSliver, SilkToSolderMaskClearance, SilkscreenOverComponentPads, SilkToSilkClearance (`SwiftiumGeometry.closestEnds`); SilkToBoardRegionClearance (the reach's point and its nearest boundary point; nil when a swept end lies on the boundary); ComponentClearance (`ringGap`'s closest points); Creepage when the path is one straight segment; SMDToCorner (pad position to the corner); RoutingVias (broken diameter or hole across the via centre along x); DiffPairsRouting width (as Width).
- Nil: Short-Circuit, dead copper, ViasUnderSMD, LayerPairs, RoutingLayers, RoomDefinition, UnpouredPolygon (measured 0); Net Antennae (a stub length); Length, MatchedLengths; Creepage around obstacles (a path); PolygonConnect (bisection offset, entry count, run width); AcuteAngle (degrees); Height.
- CLI `swiftium drc --json` writes `closestMil` (`[[ax, ay], [bx, by]]`, mil rounded to 0.001) when set.

<a id="kernel-swiftiumgeometry"></a>
## Kernel (SwiftiumGeometry)

- The geometric decisions come from the leaf package target `SwiftiumKit/Sources/SwiftiumGeometry/Shape.swift` (contract C4; no imports: `SIMD2<Int64>` ticks, `Int128` products). `relation(a, b, need:)` answers `.overlap` (shared area, touching included), `.closer` (0 < gap < need), `.clear` (gap ≥ need and > 0) or `.uncertain`; `closest(a, b)` is Double and only reports a value and a point; `relation` never calls it.
- Exact: segment, convex and polygon cores whose coordinates, `need`, radii and errors are all under 2^30 ticks (2.7 m); squared distances compared as Int128 rationals (no square root), containment by an exact ray test (even-odd, or nonzero for text glyphs). Anything at or beyond 2^30, a negative input, an empty core or a summed threshold at or beyond 2^32 answers `.uncertain`. Never a wrong definite answer.
- Error band: a shape's `error` e (plus, for an arc core, the chord sagitta, at most 4 ticks below the 4096-chord cap, and one tick of rounding) widens every threshold on both sides; with r the two radii summed and d the exact core distance: overlap when d ≤ r − e, or a vertex lies inside the other shape deeper than e; clear when d ≥ need + r + e and d > r + e; closer when r + e < d < need + r − e; `.uncertain` in between.
- Adapters (Derived): `PcbRuleCheck.Outline` keeps Double edges for the R-trees, containment probes and reported values, and carries the same edges in whole ticks (`ticks`; `slack` 1 when a coordinate was rounded; `tickError` = chord or glyph error + slack + 1 when the radius was rounded up). `gap` asks the kernel per edge pair the trees find, as segment cores with `need = limit - tolerance` (the 40-tick tolerance stays the Derived constant), and aggregates: any `.overlap` pair is a 0 gap at the kernel's `closest` point; otherwise any `.uncertain` pair (inside a band: arc chords, texts, rounded contours or pads) keeps the Double decision for the whole pair, so counts do not move with the band; otherwise a `.closer` pair reports the kernel's `closest` value and point; all `.clear` is no violation.
- Containment probes (`covers`, DF-760) stay the Double ray test with the edge tree. `PCBManufacturingConnectivity.touches` asks the kernel on the whole polygon shapes (`need: 0`, chord error 100 for round shapes): `.overlap` is contact, `.clear` none; inside the band the Double test answers.
- Prepared shapes and edge index (DF-761): `Prepared(shape)` flattens a shape to edges once and, above 64 edges, builds an `EdgeIndex` (static box tree, median split along the longer side, leaves of at most 8 edges). `relation(Prepared, Prepared, need:)` visits only indexed edges whose boxes lie within the clear threshold, stops at the first overlap, and runs the containment probes through the index; every answer equals the quadratic path. `relation(Shape, Shape)` keeps the unindexed path, so a one-off caller pays no index build. `PCBManufacturingConnectivity.Shape.kernel` is a `Prepared` (once per land); `PcbRepour` keeps plain shapes. The kernel's `bounds` is the core box grown by radius + error (an arc's is its circle's).
- Per-pair cost (DF-762): `closest` on two segment cores answers `closestPoints` directly (same value and point as the general path). `gap` takes the minimum of `closest` over its non-clear edge pairs; the strict `<` keeps the first of equal pairs, so markers do not move.
- Decisions differ from a pure Double path only outside the bands: a touching same-net pair whose Double gap is a rounding sliver above 0 is `.overlap` (connected); a `.closer` pair's value and marker come from the whole-tick edges (within one tick of the Double value for rotated pads).

<a id="copper-and-oracle"></a>
## Copper lands and rule oracle

`PcbRuleCheck.run` is the copper plus the oracle (contract C7 rows `PcbCopper`, `PcbRuleOracle`).

- `PcbCopper`: one `Land` per scene copper object on a signal layer: ref, layer, net (none for a keep-out), live polygon and component slots, `Kind` (integer codes Track, Arc, SMDPad, THPad, Via, Fill, Poly, Region, Text; `word` the matrix word, `bit` the keep-out restriction bit), keep-out `bars`, kernel `shapes` and the internal `Outline` the gap test reads. With `barrels` (the rule check) it adds the plated barrels after every scene land.
- `reasons` holds the copper partial reasons: unpoured polygons ("N polygons on signal layers have no saved poured copper (outline only)", stale polygons (`Polygon.pourStale`) with no piece, not shelved; a polygon with no piece and no stale mark is an empty pour), glyphs without outlines, undrawable or approximate copper, keep-outs without restrictions, vias without removed-land maps, plated holes without a readable hole.
- The scene decides which lands exist; tracks, arcs, fills, vias and pads take `rowGeometry` (geometry from the row; Multi-Layer reach by `SpatialIndex.copperMask`; nil for per-layer via diameters, unreached layers, invalid sizes or angles) when it equals the scene object's geometry, else the scene's. Regions, pours and text take the scene polygons. Shapes: an arc core for arcs, a segment per stroke edge, convex rings for pads, polygon rings for regions and glyphs (`nonZero`).
- `PcbQueryEvaluator.scope(text)` (per-object scope test): compiles once, evaluates every candidate once (status and unknown count as `match`); `matches(ref)` (`itself`: `matchedPrimitives`), `matches(polygon:)` and `matches(object)` (`netless` re-evaluates the own candidate without its net) decide one object by its own result and its groups'. A hypothetical primitive (`matches(kind:layer:net:component:polygon:)`) is evaluated only when the scope reads no row; otherwise unknown (nil) unless a group matched.
- `WithinRoom(names)` (`PcbQueryEvaluator` "Rooms"): the rooms are the board's saved RoomDefinition rules named (wildcards; an absent name matches nothing, exact; an unreadable outline leaves the objects outside the readable rooms unknown). A candidate is within when its bounding box lies inside a room outline (boundary allowed, 0.5 mil tolerance), on any layer (the room's LAYER is its components' side, not a filter). Box: a pad or via its centre; a track its centreline ends and an arc its full circle, without width; a fill its rotated corners; a region, body or polygon its outline vertices; a text its anchor; a component its primitives other than texts and bodies; nets never. Rooms come from `board.rules`, not the rules handed to `PcbRuleOracle` (a draft room outline is read once saved).
- `PcbRuleOracle` (`PcbRuleOracle.swift`): Clearance and Width rules parsed once in priority order, scopes compiled once per distinct text, the matrix cells as a 9 x 9 table by kind code (string cells stay for `reach`). `admission(land)` gives the scope bits per Clearance rule; `required(a, b)` the governing rule and gap, or `zeroCell`, `invalidCell`, `ignoredPads`, `ungoverned` (first match); `width(net:layer:)` the Width rule and per-layer limits for a free track (`exact` false when a higher scope was unknown for it; the DiffPairsRouting claim is not applied). `tolerance` stays in `PcbRuleCheck`.
- Would-be rows (DF-802): `PcbQueryEvaluator.object(_ row: LibraryPrimitive, as:netless:)` builds a candidate from a would-be row: the header gives kind, layer and groups (this board's), the row what row-reading keywords ask (`Width`/`TrackWidth`/`ArcRadius`/`Hole*`/`ViaDiameter`/`PadXSize_*`, `Name` of a pad, `IsSMTPin`/`IsThruPin`, `IsDesignator`/`IsComment`). `PcbRuleOracle.admission(_:row:)` and `width(_ row:as:)` use it, so a `TrackWidth`-style scope decides a changed or new track and `exact` stays true; `width(net:layer:)` without a row gives `exact: false` behind a row-reading scope.
- Stack depth (DF-800): a binary chain (`A or B or ...`, nested one level per link by the parser) is walked in a loop by the compiler (`Compiler.chain`), by `rowFree` and by `PcbQuery.unknownKeywords`, so stack depth does not grow with chain length. Depth still grows with parenthesis and `Not` nesting and with each operator switch on one chain; the other query tree walkers (`PcbQuery.terms`, `normalizingLengthSuffixes`, `RuleFile`, `RuleQueryText`, `Node.description`) recurse per link, off the DRC path.

## Open items

[DF list](../tracking/deferred.md), [known bugs](../tracking/known-bugs.md#status-index), rule editor deferred items: [pcb-rule-editor](pcb-rule-editor.md#deferred).
