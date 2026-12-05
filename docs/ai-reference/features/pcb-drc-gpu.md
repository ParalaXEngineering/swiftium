# PCB rule check: GPU narrow phase

Scope: the opt-in GPU path of the full DRC pass (Clearance narrow phase and the copper-graph touch test), its precision rule, module placement and fallback. The CPU DRC is the default and is unchanged by it. Core check: [pcb-drc](pcb-drc.md).

<a id="gpu-drc-design"></a>
## What runs where

| Part | Where | Why |
|---|---|---|
| Clearance narrow phase (`gap` edge pairs + probes) | GPU certifies, CPU decides the rest | most tested pairs are all clear |
| Touch test of the copper graph (`touch`) | GPU certifies clear pairs and certainly touching same-net or no-net pairs | a two-net contact point is the CPU's; a certified touch's point is not computed |
| Width | CPU | two compares per object; the cost is the scope match |
| Graph (union-find, islands, ratsnest, shorts) | CPU | pointer-chasing |
| Oracle, scopes, priorities, matrix cells, waivers, net ties, keep-out bars, the B319 and same-net exemptions, the diff-pair Width exemption, pours | CPU | rule logic; pours are never a GPU feature |
| Hole, outline, placement, mask/silk, length, plane, layer kinds, barrels | CPU | CPU checks; barrel pairs never reach the batch |
| Live `advanced` / `preview` | CPU | too few pairs per edit |

- Scene build, broad phase, oracle, Width, graph and report stay on the CPU. The CPU keeps enumerating candidates (the order of `found` and `touches` makes results equal).
- The full pass is three steps in `PcbDrc`: enumerate (`test` up to its `gap` call, every count and oracle decision as on the CPU, recording pending pairs in order), certify (one GPU batch), finish (in enumeration order: a certified pair is the `nil` gap without calling it; any other pair calls `gap` and the tail of `test`).
- A full pass batches above `PcbDrc.narrowPhaseMinimum` (4,096) pending pairs; `advanced` / `preview` never batch. `Pass.pending` nil is the CPU path; with a phase, `test` / `touch` record pending pairs and `fullPairs` finishes them in order, polling cancellation every 1,024. Work counts `gpuPairs` (sent) and `gpuFallback` (pending pairs `gap` decided) are recorded only when a batch ran.

## Batch layout

| Buffer (shared storage, one per full pass) | Layout |
|---|---|
| Edges | structure of arrays over every land's `Outline.ticks`, in land order: `int4` (x0, y0, x1, y1) as `int32` (exact), one bit per edge for `filled` |
| Per land | `edgeStart`, `edgeCount` (`uint32`), `tickRadius`, `tickError` (`int32`), probe range into a probe buffer (`int2`), flags `cpuOnly` (a coordinate at or beyond 2^30, radius or error beyond the kernel's range, nonzero (TrueType) glyph rings) and `hasArea` |
| Edge trees | for lands above 64 edges: the land's `PackedRTree` boxes (node size 16, flat levels) as `int4`, walked with a stack |
| Pairs | 16 bytes: land a, land b (`uint32`), `C = need + rA + rB + eA + eB` (`int32`; a pair whose `Band` would be nil, or C ≥ 2^31, is not sent), flags (`touchTest` 1, `touchCertifiable` 2) |
| Result | one byte per pair: 0 certainly clear, 1 needs the CPU, 2 certainly touching (eligible pairs only) |

- `PcbNarrowBatch` (`SwiftiumDerived/PCB/PcbNarrowPhase.swift`) holds flat `[Int32]` arrays with strides in the source: `edges`, `filled` bits, `lands` stride 8, `probes`, `trees`/`nodes`/`leaves`/`levels` (`PackedRTree`'s layout), `pairs` int4 (a, b, C, flags).
- One command buffer per pass, split at 2^20 pairs; `waitUntilCompleted` on the pass's detached task (off the main actor).

## Precision: the GPU only skips a pair the CPU would skip

Apple GPUs have no FP64 and no Int128: integer inputs, decision in Float32 with a proven margin.

1. Coordinates are sent as `int32` absolute ticks; per edge pair every endpoint is translated by the small edge's first endpoint in `int32` (exact), then converted to Float32 (u = 2^-24).
2. The GPU computes the core distance d~ between the two segments (four point-to-segment distances) and M, the larger side of the four endpoints' box. Bound: |d~ − d| ≤ 11.4·u·M per point distance.
3. An edge pair is certified clear when d~ > C + delta with delta = 16·u·max(M, C) + 2 ticks. Then d > C, and since C is the kernel's `Band.clear` and need ≥ 0, also d > `Band.touch`: the kernel answers `.clear`, which `gap`'s `visit` ignores. delta is 3 ticks at M = 2^20 (2.7 mm), 6 at 2^22, 66 at 2^26 (170 mm): copper drawn at the limit (margin 40) falls back once M passes about 2^24.3 (50 mm). The constant 16 is the property test's to guard.
4. An edge pair whose exact box gap exceeds C is certified without arithmetic; a proper crossing is ruled out first (boxes apart, a point segment, or one segment's two side tests certain and equal, filter 8u(|a1 b2| + |a2 b1|)), else the pair needs the CPU.
5. A pair is certified only when every edge pair scanned is certified clear and no probe lies inside the other land's filled area. Containment: a probe outside the other land's bounds is outside (exact); otherwise the crossing count on the tick edges with the y comparisons in `int32` (exact) and the side test as a Float32 orientation with its own filter (|cross~| > 8·u·(|a||b|), else the CPU). Certified clear edge pairs put the probe more than C ≥ eA + eB from the boundary, so the Double ray test (`covers`) gives the same answer.
6. Everything inside a band goes back by construction because C holds it: arc chords within `chordError` (4 ticks), glyph flattening up to `flatness` (100 ticks), rotated pads and fractional contours (`slack`), radii rounded up (`tickError`), the 40-tick `tolerance` in `need`. Every `.uncertain` edge pair has d < C + e and is not certified.
7. The CPU reports every violation's `measured`, `location`, `bounds`, every two-net touch's contact point and every count, so result set, values, points, counts, statuses and reasons equal the CPU DRC's. The GPU never says "violating". A wrong bound would show as a missing violation: the property test targets it.
8. Metal compiles without fast math. The Metal stack bound is 15·(levels − 1) + 1; a kernel that overflows its stack answers 1.

Not built: a per-edge result bit letting the CPU fallback skip a small-outline edge row whose partners were all certified clear.

## Certified touches

- Eligibility (static, CPU, at batch build: `PcbDrc.mayCertifyTouch`): a touch-only pending pair (`rule < 0`, from `touch`) whose lands are on one net or where either has no net; flag `touchCertifiable`. The finish loop re-checks it before taking an answer 2. Answer 2 is tried first.
- The CPU's touch is `gap(a, b, below: tolerance + 1) == 0`: need 1; 0 when a probe of one land is inside the other's filled area (`covers`), or an edge pair's `relation` is `.overlap` (d ≤ `Band.overlap` = rA + rB − eA − eB, needs that ≥ 0; a proper crossing is d = 0). The GPU certifies a sufficient condition of either:
  - edge pair (`SoftNarrowPhase.overlap`, kernel `overlapEdges`), o = rA + rB − eA − eB ≥ 0 (`int32`, no overflow since sent pairs have rA + rB + eA + eB ≤ C ≤ `Int32.max`): a proper crossing both side-test pairs prove with the filter (signs certain), so d = 0 ≤ o; or d~ + delta < o~ with delta = 16u max(M, o) + 2, which gives d < o.
  - probe (`surelyCovers`, kernel `surelyCovers` with `Margin`): a probe tick vertex with odd parity in the other's filled tick edges (every side test certain), and every filled edge farther than 16u M + 4 ticks by Float32 distance (edges whose box lies more than 64 ticks away are farther by the box, exact). The exact distance to every edge then exceeds 4 ticks; the CPU's Double probe and edges are within 1.42 ticks of the tick values, so the parity is the same.
- Not-computed point: `PcbConnectivity.Edge.touch(layer:at: ScenePoint?)` and `Pass.touches` carry `nil`; the finish loop appends `(a, b, nil)` in the pair's enumeration place, so `absorb` connects in the CPU's order: union-find, roots, `members` order, islands and adjacency are the CPU's.
- Readers of the point: `PcbConnectivity.shorts()` reads an edge between two different non-nil nets only (asserts a non-nil point in Debug; `Short.at` is optional); `PcbDrc.shortViolation` (from `absorb` and `preview`) returns before the point for a pair that is not two nets; `preview` computes its own points (never batched). Session, the app, Render and the CLI read no touch point.
- Live advance: a land's net changes only with its row, which `advanced` drops (`connectivity.remove`) and re-tests on the CPU with computed points; a net table, rule, class or component change is a full pass. So a not-computed edge never joins two different nets.

## Modules

| Piece | Target | Rule it keeps |
|---|---|---|
| `PcbNarrowPhase` protocol (`certify(_ batch: PcbNarrowBatch) -> [UInt8]?`, nil = not available, CPU), `PcbNarrowBatch`, the enumerate/certify/finish split, `PcbDrc.init(..., narrowPhase:)` defaulting to the process-wide `PcbDrc.narrowPhase` (nil) | SwiftiumDerived (`PcbDrc.swift`, `PcbNarrowPhase.swift`) | Derived imports no Metal; nil is the CPU path |
| `SoftNarrowPhase` (public): a Swift Float32 port of the certify rule, same delta; `SoftNarrowPhase.clear(_:_:c:)` is the edge rule; `SoftNarrowPhase.touches` = the kernel's `touchPair` | SwiftiumDerived | reference for equality tests, not a product path (slower than the CPU in Debug) |
| `MetalNarrowPhase`: `make()` (one instance per process on the default device, nil without one or when the kernel does not build); `certify` thread-safe (own buffers and command buffers per call). Kernel as a source string (`device.makeLibrary(source:)`, pipeline cached per device as `MetalPCBRenderer.pipelines(for:)` does), `MTLCompileOptions.mathMode = .safe`, `mathFloatingPointFunctions = .precise`, `#pragma METAL fp math_mode(safe)` and `fp contract(off)`, `precise::sqrt`; operation for operation `SoftNarrowPhase` (same box rejects, crossing filter, four point distances, delta, probe ray parity, tree walk); one thread per pair; a tree walk past its 96-entry stack (node and level packed in one `uint`) answers 1 | SwiftiumRender (`MetalNarrowPhase.swift`) | Render depends only on Model/Derived; runtime-compiled because SwiftPM's command-line build compiles no `.metal` resources |
| Setting `EditorSettings.GpuFeature` (`case drc`, title "DRC on GPU"), key `gpuFeatures` in `EditorSettings.store` (string array, default empty = CPU; unknown strings ignored and kept) | SwiftiumEditor (`Workspace/EditorSettings.swift`) | Editor targets import no Metal |
| UI: a "GPU" section listing `GpuFeature.allCases` as toggles | app, Settings > Editor (`EditorSettingsView`; Mac Settings window, iPad Settings sheet) | disabled with footnote "No Metal device" when `MetalPCBRenderer.isAvailable` is false |
| `EditorSettings.applyGpuFeatures()` sets `PcbDrc.narrowPhase` (`Mutex<(any PcbNarrowPhase)?>` in Derived) to `MetalNarrowPhase.make()` when `drc` is on, in `SwiftiumApp.init` and on each toggle; `checkRules`, `checkDraft` (both through `PcbRuleCheck.run`) and the live full pass (`PcbDrc(_:copper:rules:index:)`) read it when a pass starts | app (`Swiftium/Workspace/DisplaySettings.swift`), Derived, Session | Session imports no Render; ponytail: one global, safe because both engines give equal results, so a toggle mid-pass needs no invalidation |
| CLI `drc --gpu` sets the same global before the check | `SwiftiumKit/Sources/swiftium/DrcCommands.swift` | the CLI imports Render, never Editor; text adds `(GPU)` to `checked in`; JSON unchanged |

- Fallback: no device, a failed library or pipeline, a command buffer error, a non-completed buffer or a cancelled task make `certify` return nil and the pass runs on the CPU, silently and with equal results.
- The results card shows no engine (the CLI text does).
- Routability (every copper against a routed track) would reuse the same edge arrays with a GPU broad phase (uniform grid per layer) and this kernel.

## CPU pair path

- The pair path reads lands in place: `PcbDrc.View.subscript` is a `_read` borrow, `gap` hands both outlines borrowed to a private `gap(a, A, b, B)` whose edge loop is a nested `sweep(small, big, bigIndex)`, and `covers` takes the outline instead of copying it per probe.
- The DRC's own scenes skip earcut: `PCBScene(board, ..., triangulates: false)` / `PCBSceneBuilder.build(triangulates:)`, used only by `checkRules`, `checkDraft` and the live check's full pass (`PcbLiveCheck`); canvas, artwork, Gerber and 3D scenes keep `true`. Triangulation still decides two things the DRC reads: whether a pour is an object or a "Contour rejected" issue (with `triangulates` false a polygon `coverageFallback` admits is kept with an empty mesh, as the full build keeps it; any other takes the full path), and the text knockout's even-odd branch (`mesh.isCoverageFallback`; an empty unmeshed polygon runs `triangulate` there to learn it).
