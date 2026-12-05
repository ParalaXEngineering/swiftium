// The board-outline and copper-graph kinds of B3 drc-outline. Dead copper (DF-1551): Altium 26.1.1 lists copper without a net under
// the Un-Routed Net rule as "Dead Copper - Net Not Assigned" (Einsy 4, its free track and via; Urukul waives 3 `Poly`
// slots under its UnRoutedNet rule). Each object is governed by the first Un-Routed Net rule whose scope matches it, a
// broken net by the first whose scope matches the net (rules U6). `deadCopper(_:in:object:_:)` reads the copper lands a pass holds (the full pass's,
// an advance's or a preview's fresh ones, the stale ones `counted` subtracts) as `holes` reads pads and vias; polygons are read
// by the full pass only (a polygon change rebuilds the state, `advanced`). Board Outline Clearance:
// every copper land against the Board6 outline and the board cutouts (`BoardEdges`), through the same four hooks. Net Antennae
// a netted track or arc whose free end runs past its last contact by more than the rule's
// tolerance, the contacts read from the copper graph's touch edges (the copper pass's), not a second scan.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// An Un-Routed Net rule: unary, scope 1 the broken net (`Scope.matches(net:)`) or the free copper object (dead copper); scope 2
    /// is preserved, not applied (Likely: Altium lists Un-Routed Net as a unary kind).
    public struct UnroutedNet: Sendable {
        public let rule: Int
        let scope: PcbQueryEvaluator.Scope
        public let reasons: [String]
    }

    /// Parses the UnRoutedNet rules (no constraint key to read) in priority order: an invalid scope refuses the rule, an unknown one
    /// makes it partial; either shadows the rules below it with a reason.
    static func unroutedRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [UnroutedNet] {
        var shadow: String?, out: [UnroutedNet] = []
        for i in ordered(rules, "UnRoutedNet") {
            let rule = rules[i], one = scope(rule.scope1)
            var why = shadow.map { [$0] } ?? []
            if let invalid = invalid(one, 1) {
                refused[i] = invalid
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
                continue
            }
            if let unknown = unknown(one, 1, board) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(UnroutedNet(rule: i, scope: one, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The Un-Routed Net rule that governs broken `net`: the first whose scope matches the net, nil for none.
    func unroutedRule(_ net: NetID) -> PcbRuleOracle.UnroutedNet? { oracle.unrouted.first { $0.scope.matches(net: net.slot) } }

    /// A polygon's violation key ref. ponytail: `PrimitiveRef` has no polygon kind; `.bodies` is never copper, never DRC-checked
    /// and never stale in `advanced`, so it stands for Polygons6 slot `s` here; a polygon kind if keys ever need real polygon refs.
    static func polygonRef(_ s: UInt32) -> PrimitiveRef { PrimitiveRef(.bodies, s) }

    /// Free copper the dead-copper part tests (Likely defaults, pcb-drc.md#dead-copper): tracks, arcs, vias, fills and regions
    /// drawn as copper, not keep-outs, not polygon pour pieces, not component copper (footprint copper, net-tie bridges); never
    /// pads or copper text. The scene already leaves out cutout regions (KIND 1) and board cutouts.
    static func freeCopper(_ land: PcbCopper.Land, _ board: Board) -> Bool {
        switch land.ref.kind {
        case .tracks, .arcs, .vias, .fills, .regions, .shapeBasedRegions:
            land.bars == nil && !land.barrel && land.polygon == .max && land.component == .max && !PcbRuleCheck.isKeepout(board, land.ref)
        default: false
        }
    }

    /// The dead-copper violations of `lands`' objects on `board`, each under the first Un-Routed Net rule whose scope matches it
    /// (`object`: the row as scopes see it, nil to skip the ref): one per object without a net (key: rule, the object's layer, its
    /// ref, nil; measured = required = 0; at the centre of its lands' bounds); a waived one is kept (`isWaived`). Every governed
    /// free copper object counts as an object tested of its rule. Nothing without the copper graph.
    func deadCopper(_ lands: some Sequence<PcbCopper.Land>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard wantsConnectivity, !oracle.unrouted.isEmpty else { return }
        var at: [PrimitiveRef: Int] = [:], dead: [(ref: PrimitiveRef, rule: Int, bounds: SceneBounds)] = []
        for land in lands where Self.freeCopper(land, board) {
            if let i = at[land.ref] { if i >= 0 { dead[i].bounds.include(land.outline.bounds) }; continue }
            guard let o = object(land.ref), let rule = oracle.unrouted.first(where: { $0.scope.matches(o) == true })?.rule else { at[land.ref] = -1; continue }
            pass.counts.objectsTested[rule] += 1
            guard land.net == nil else { at[land.ref] = -1; continue }
            at[land.ref] = dead.count
            dead.append((land.ref, rule, land.outline.bounds))
        }
        for (ref, rule, bounds) in dead {
            let layer = board.table(ref.kind).header.layer[Int(ref.slot)]
            deadCopperViolation(rule, layer, ref, .primitive(board.document, ref), bounds, &pass)
        }
    }

    private func deadCopperViolation(_ rule: Int, _ layer: PcbLayer, _ ref: PrimitiveRef, _ object: ObjectRef, _ bounds: SceneBounds, _ pass: inout Pass) {
        let key = Violation.Key(rule: rule, layer: layer, ref)
        pass.found.append((key, Violation(key: key, rule: rules[rule].name, objects: [object], layer: layer, measured: 0, required: 0,
                                          location: bounds.center, bounds: bounds)))
    }

    /// The dead-copper full pass: every stored land, then every live poured polygon (not split planes, not shelved) on a signal
    /// layer without a live net, one violation per polygon framed by its outline. `WorkCount.drcDeadCopper`: the objects tested.
    mutating func fullDeadCopper() {
        guard wantsConnectivity, !oracle.unrouted.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let evaluator = evaluator
        deadCopper(lands, in: board, object: { evaluator.object($0) }, &pass)
        let p = board.polygons.columns
        for s in 0..<board.polygons.slotCount where board.polygons.isLive(s) && !p.isSplitPlane[s] && !p.shelved[s] && PcbRuleCheck.signal(p.layer[s]) {
            guard Int(p.outline[s]) < board.shapeOutlines.count, let rule = oracle.unrouted.first(where: { $0.scope.matches(polygon: UInt32(s)) })?.rule else { continue }
            pass.counts.objectsTested[rule] += 1
            let net = p.net[s], ref = Self.polygonRef(UInt32(s))
            guard net == .max || !board.nets.isLive(Int(net)), let id = PolygonID(board.document, UInt32(s)) else { continue }
            var bounds = SceneBounds.empty
            for v in board.shapeOutlines[p.outline[s]] { bounds.include(ScenePoint(x: Double(v.x), y: Double(v.y))) }
            deadCopperViolation(rule, p.layer[s], ref, .polygon(id), bounds, &pass)
        }
        WorkCount.record(.drcDeadCopper, board.document, count: oracle.unrouted.reduce(0) { $0 + pass.counts.objectsTested[$1.rule] })
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }
}

// MARK: - Board Outline Clearance

extension PcbRuleOracle {
    /// A BoardOutlineClearance rule: unary, scope 1 the object (scope 2 and NETSCOPE are preserved, not applied).
    public struct OutlineClearance: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// GENERICCLEARANCE when present, else GAP, in ticks.
        public let gap: Double
        /// OBJECTCLEARANCES cells by object word against `OutlineEdge` ([0]) and `CutoutEdge` ([1]), either saved order; 0 (also a
        /// negative or out-of-range cell): that object kind is not checked against that edge.
        let cells: [[String: Double]]
        public let reasons: [String]
        /// The gap `kind` keeps from an outline edge or (`cutout`) a cutout edge; 0: not checked.
        func gap(_ kind: PcbCopper.Kind, cutout: Bool) -> Double { cells[cutout ? 1 : 0][kind.word] ?? gap }
    }

    /// The copper kinds a BoardOutlineClearance scope must decide.
    static let outlineKinds: [PrimitiveKind] = [.tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions, .texts]

    /// Parses the BoardOutlineClearance rules as `holeRules` parses its kinds: priority order, a refused rule shadows the rules below
    /// it, a scope unknown for copper makes the rule (and those below) partial. A present but malformed GENERICCLEARANCE refuses the
    /// rule; GAP never masks it.
    static func outlineRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [OutlineClearance] {
        var shadow: String?, out: [OutlineClearance] = []
        for i in ordered(rules, "BoardOutlineClearance") {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "GENERICCLEARANCE") ?? PcbRuleCheck.value(rule, "GAP")), gap >= 0 else {
                refuse("no readable minimum clearance (GENERICCLEARANCE or GAP)"); continue
            }
            let matrix = PcbClearanceMatrix(PcbRuleCheck.value(rule, "OBJECTCLEARANCES") ?? "")
            var cells: [[String: Double]] = [[:], [:]], bad = 0
            for c in matrix.cells {
                for (object, edge) in [(c.first, c.second), (c.second, c.first)] {
                    guard let e = ["OutlineEdge", "CutoutEdge"].firstIndex(of: edge) else { continue }
                    let valid = c.ticks >= 0 && Double(c.ticks) <= 0x1p50
                    cells[e][object] = valid ? Double(c.ticks) : 0
                    if !valid { bad += 1 }
                }
            }
            if bad > 0 { why.append("\(bad) matrix cells are negative or out of range: those objects are not checked against that edge") }
            if matrix.cells.count < matrix.entries.count { why.append("\(matrix.entries.count - matrix.cells.count) matrix entries are unreadable") }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), one.unknownCount(of: outlineKinds) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(OutlineClearance(rule: i, name: rule.name, scope: one, gap: gap, cells: cells, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The board's edges for Board Outline Clearance: the Board6 outline as ring 0 (arc vertices flattened within
    /// `PcbRuleCheck.chordError`, `PcbPour.outlineRing`), then each live board cutout region's contours as one ring (1, 2, ...;
    /// Regions6 rows, as the pour reads them), indexed by a packed tree. Empty without an outline (no cutouts read then).
    struct BoardEdges: Sendable {
        /// The Board6 outline the edges were built from (`advanced` rebuilds when the session's differs).
        let outline: [ShapeVertex]
        var segments: [(ScenePoint, ScenePoint)] = [], ring: [Int] = []
        var tree = PackedRTree([], [])
        var maxX = 0.0
        var closed: Bool { !segments.isEmpty }

        init(_ board: Board, outline: [ShapeVertex]) {
            self.outline = outline
            func add(_ points: [ScenePoint], _ id: Int) {
                guard points.count >= 3 else { return }
                for k in points.indices {
                    segments.append((points[k], points[(k + 1) % points.count])); ring.append(id); maxX = max(maxX, points[k].x)
                }
            }
            if outline.count >= 3 { add(PcbPour.outlineRing(outline, tol: PcbRuleCheck.chordError).map { ScenePoint(x: Double($0.x), y: Double($0.y)) }, 0) }
            guard closed else { return }
            let r = board.regions
            for (n, s) in board.boardCutoutRegions.sorted().enumerated() where r.isLive(Int(s)) {
                for i in r.columns.contours[Int(s)] { add(board.contours[i].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }, n + 1) }
            }
            tree = PackedRTree(segments.map { PcbDrc.box($0.0, $0.1, grow: 0) }, segments.indices.map { PrimitiveRef(.tracks, UInt32($0)) })
        }

        /// Whether `p` lies inside the outline, and inside a cutout: even-odd crossings of a ray towards +x, per ring.
        func inside(_ p: ScenePoint) -> (board: Bool, cutout: Bool) {
            var odd: [Int: Bool] = [:]
            tree.forEach(intersecting: PcbDrc.box(p, ScenePoint(x: maxX + 1, y: p.y), grow: 0)) { hit in
                let k = Int(hit.slot), (a, b) = segments[k]
                if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { odd[ring[k], default: false].toggle() }
            }
            return (odd[0] == true, odd.contains { $0.key > 0 && $0.value })
        }
    }

    /// The closest points of segments ab (first) and cd (second); the crossing point twice when they cross.
    static func closestPoints(_ a: ScenePoint, _ b: ScenePoint, _ c: ScenePoint, _ d: ScenePoint) -> (ScenePoint, ScenePoint) {
        let x = SceneTriangulation.cross(a, b, c), y = SceneTriangulation.cross(a, b, d)
        let z = SceneTriangulation.cross(c, d, a), w = SceneTriangulation.cross(c, d, b)
        if x * y < 0, z * w < 0 {
            let t = z / (z - w), p = ScenePoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
            return (p, p)
        }
        func project(_ p: ScenePoint, _ s: ScenePoint, _ e: ScenePoint) -> ScenePoint {
            let dx = e.x - s.x, dy = e.y - s.y, length = dx * dx + dy * dy
            let t = length == 0 ? 0 : max(0, min(1, ((p.x - s.x) * dx + (p.y - s.y) * dy) / length))
            return ScenePoint(x: s.x + t * dx, y: s.y + t * dy)
        }
        var best = (a, project(a, c, d))
        func consider(_ p: ScenePoint, _ q: ScenePoint) { if hypot(p.x - q.x, p.y - q.y) < hypot(best.0.x - best.1.x, best.0.y - best.1.y) { best = (p, q) } }
        consider(b, project(b, c, d)); consider(project(c, a, b), c); consider(project(d, a, b), d)
        return best
    }

    /// The Board Outline Clearance violations of `lands` on `board` (`object`: the row as scopes see it, nil skips the land). Each
    /// copper object (not keep-outs, not pour copper) is governed by the first rule whose scope 1 matches it, and counted once as an
    /// object tested unless both its cells are 0 (an object's lands come in one call: the full pass, an advance's or a preview's
    /// fresh refs, `counted`'s stale ones). One violation per object with a land below the gap (beyond `tolerance`) from the nearest
    /// outline or cutout edge: key (rule, the object's own layer, its ref, nil), measured the worst land's gap (0 crossing an edge,
    /// outside the board or in a cutout), required that edge kind's gap, location the closest copper point, bounds its violating
    /// lands'. Returns the lands near an edge (`WorkCount.drcBoardOutline`).
    @discardableResult func outlineClearance(_ lands: some Sequence<PcbCopper.Land>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        guard !oracle.outlines.isEmpty, boardEdges.closed else { return 0 }
        let edges = boardEdges, tolerance = PcbRuleCheck.tolerance
        var found: [Violation.Key: Violation] = [:], keys: [Violation.Key] = [], governing: [PrimitiveRef: (rule: Int, key: Violation.Key)?] = [:], near = 0
        // A barrel (DF-34) lies inside its via's or pad's lands: not copper to the edge. Pour copper is checked only for a collision
        // (crossing an edge, outside the board, in a cutout; not counted as an object tested): Likely, Altium
        // 26.1.1: six pours 7.576 mil from a round corner of the outline under a 7.874 mil rule are not listed; B1807: the Top polygon poured up to the board cutout's edge is, "Collision".
        for (n, land) in lands.enumerated() where land.bars == nil && !land.barrel {
            if n % 4096 == 4095, Task.isCancelled { pass.counts.cancelled = true; break }
            let owner = land.ref, pour = land.polygon != .max
            if governing[owner] == nil {
                let rule = object(land.ref).flatMap { o in oracle.outlines.firstIndex { $0.scope.matches(o) == true } }
                let layer = board.table(land.ref.kind).header.layer[Int(land.ref.slot)]
                governing[owner] = rule.map { (rule: $0, key: Violation.Key(rule: oracle.outlines[$0].rule, layer: layer, owner)) }
                if !pour, let r = rule.map({ oracle.outlines[$0] }), r.gap(land.kind, cutout: false) > 0 || r.gap(land.kind, cutout: true) > 0 { pass.counts.objectsTested[r.rule] += 1 }
            }
            guard case let (index, key)?? = governing[owner] else { continue }
            let r = oracle.outlines[index], gaps = (outline: r.gap(land.kind, cutout: false), cutout: r.gap(land.kind, cutout: true))
            guard !pass.countsOnly, gaps.outline > 0 || gaps.cutout > 0 else { continue }
            let ol = land.outline, widest = max(gaps.outline, gaps.cutout)
            // `end`: the edge point the gap is measured to (the closest points `at`-`end`), nil for a 0 gap.
            var worst: (short: Double, measured: Double, required: Double, at: ScenePoint, end: ScenePoint?)?
            func consider(_ measured: Double, _ required: Double, _ at: ScenePoint, to end: ScenePoint? = nil) {
                guard required > tolerance, measured < required - tolerance, !pour || measured <= tolerance, worst.map({ required - measured > $0.short }) ?? true else { return }
                worst = (required - measured, measured, required, at, measured > 0 ? end : nil)
            }
            func need(_ m: Int) -> Double { edges.ring[m] == 0 ? gaps.outline : gaps.cutout }
            var candidates: [Int] = []
            edges.tree.forEach(intersecting: Self.box(ol.bounds, grow: widest)) { candidates.append(Int($0.slot)) }
            if !candidates.isEmpty {
                if !pour { near += 1 }
                for e in ol.edges {
                    edges.tree.forEach(intersecting: Self.box(e.0, e.1, grow: widest + ol.radius)) { hit in
                        let m = Int(hit.slot), (p, q) = Self.closestPoints(e.0, e.1, edges.segments[m].0, edges.segments[m].1)
                        let d = hypot(q.x - p.x, q.y - p.y), s = d > 0 ? min(1, ol.radius / d) : 0
                        consider(max(0, d - ol.radius), need(m), ScenePoint(x: p.x + (q.x - p.x) * s, y: p.y + (q.y - p.y) * s), to: q)
                    }
                }
                // A filled land holding a whole cutout ring (no edge crossing it): one vertex per ring tells.
                if !ol.rings.isEmpty {
                    var seen = Set<Int>()
                    for m in candidates where edges.ring[m] > 0 && seen.insert(edges.ring[m]).inserted && ol.covers(edges.segments[m].0) {
                        consider(0, gaps.cutout, edges.segments[m].0)
                    }
                }
            }
            let (onBoard, inCutout) = edges.inside(ol.probes[0])
            if !onBoard { consider(0, gaps.outline, worst?.at ?? ol.bounds.center) } else if inCutout { consider(0, gaps.cutout, worst?.at ?? ol.bounds.center) }
            guard let w = worst else { continue }
            if var v = found[key] {
                if w.short > v.required - v.measured { (v.measured, v.required, v.location, v.closest) = (w.measured, w.required, w.at, w.end.map { Violation.Closest(w.at, $0) }) }
                v.bounds.include(ol.bounds)
                found[key] = v
            } else {
                found[key] = Violation(key: key, rule: rules[r.rule].name, objects: [.primitive(board.document, land.ref)], layer: key.layer, measured: w.measured, required: w.required, location: w.at, bounds: ol.bounds,
                                       closest: w.end.map { Violation.Closest(w.at, $0) })
                keys.append(key)
            }
        }
        for key in keys { pass.found.append((key, found[key]!)) }
        return near
    }

    /// The Board Outline Clearance full pass over every stored land (`WorkCount.drcBoardOutline`: the lands near an edge).
    mutating func fullOutlineClearance() {
        guard !oracle.outlines.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let evaluator = evaluator
        WorkCount.record(.drcBoardOutline, board.document, count: outlineClearance(lands, in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// The matrix word of a silk object: Track, Arc, Fill, Region (both region kinds), Text; nil for other kinds.
    static func silkKind(_ kind: PrimitiveKind) -> PcbCopper.Kind? {
        switch kind {
        case .tracks: .track
        case .arcs: .arc
        case .fills: .fill
        case .regions, .shapeBasedRegions: .region
        case .texts: .text
        default: nil
        }
    }

    /// A point of a kernel shape's core (a segment's start, a ring's first vertex, an arc's start): the containment probe.
    static func probe(_ shape: Shape) -> ScenePoint? {
        switch shape.core {
        case let .segment(a, _): return ScenePoint(x: Double(a.x), y: Double(a.y))
        case let .convex(ring): return ring.first.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
        case let .polygon(rings, _): return rings.first?.first.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
        case let .arc(c, r, start, _):
            let t = start * .pi / 180
            return ScenePoint(x: Double(c.x) + Double(r) * cos(t), y: Double(c.y) + Double(r) * sin(t))
        }
    }

    /// Board Outline Clearance of `refs`' silk (`silk`: an owner's silk on this version, the mask and silk kinds' set, which
    /// `readsSilk` keeps with an outline rule; `object`: the row as scopes see it). Confirmed (DM3370, Altium 26.1.1: the
    /// three objects it lists, all waived, are Bottom Overlay tracks and an arc, and they are the only overlay objects within its
    /// 0.2 mm of the outline). Each silk object is governed by the first rule whose scope 1 matches the object itself (not through its
    /// component, as the silk-to-board-region check: Urukul, Altium 26.1.1, `OnBottomLayer OR OnTopLayer` lists no Top Overlay
    /// component silk, 0 violations, though its components are on Top Layer), its word's cells as copper's
    /// (`silkKind`), and counted per overlay unless both cells are 0. One violation per object and overlay below the gap beyond the
    /// tolerance: key (rule, the overlay, its ref, nil), measured the kernel gap to the nearest edge (0 crossing it, outside the
    /// board or in a cutout), required that edge kind's gap, location the closest silk point. Not in `WorkCount.drcBoardOutline`.
    func silkOutline(_ refs: [PrimitiveRef], silk: (PrimitiveRef) -> [Opening]?, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard !oracle.outlines.isEmpty, boardEdges.closed else { return }
        let edges = boardEdges, tolerance = PcbRuleCheck.tolerance
        for (n, ref) in refs.enumerated() {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let list = silk(ref), let kind = Self.silkKind(ref.kind), let o = object(ref),
                  let r = oracle.outlines.first(where: { $0.scope.matches(o, itself: true) == true }) else { continue }
            let gaps = (outline: r.gap(kind, cutout: false), cutout: r.gap(kind, cutout: true))
            guard gaps.outline > 0 || gaps.cutout > 0 else { continue }
            for S in list {
                pass.counts.objectsTested[r.rule] += 1
                guard !pass.countsOnly else { continue }
                var worst: (short: Double, measured: Double, required: Double, at: ScenePoint, ends: Violation.Closest?)?
                func consider(_ measured: Double, _ required: Double, _ at: ScenePoint, _ ends: Violation.Closest?) {
                    guard required > tolerance, measured < required - tolerance, worst.map({ required - measured > $0.short }) ?? true else { return }
                    worst = (required - measured, measured, required, at, ends)
                }
                edges.tree.forEach(intersecting: Self.box(S.bounds, grow: max(gaps.outline, gaps.cutout))) { hit in
                    let m = Int(hit.slot), need = edges.ring[m] == 0 ? gaps.outline : gaps.cutout, (a, b) = edges.segments[m]
                    let edge = Shape(.segment(P64(Int64(a.x.rounded()), Int64(a.y.rounded())), P64(Int64(b.x.rounded()), Int64(b.y.rounded()))))
                    if need > tolerance, let g = Self.gap(S.shapes, [edge], below: need) { consider(g.0, need, g.1, g.ends) }
                }
                if let p = S.shapes.first.flatMap(Self.probe) {
                    let (onBoard, inCutout) = edges.inside(p)
                    if !onBoard { consider(0, gaps.outline, worst?.at ?? p, nil) } else if inCutout { consider(0, gaps.cutout, worst?.at ?? p, nil) }
                }
                guard let w = worst else { continue }
                let key = Violation.Key(rule: r.rule, layer: S.layer, ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: S.layer, measured: w.measured,
                                                  required: w.required, location: w.at, bounds: S.bounds, closest: w.ends)))
            }
        }
    }
}

// MARK: - Net Antennae

extension PcbRuleOracle {
    /// A NetAntennae rule: unary, scope 1 the object.
    public struct Antenna: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// NETANTENNAETOLERANCE in ticks: how far a track or arc may run past its last contact (0 when the key is absent).
        public let tolerance: Double
        public let reasons: [String]
    }

    /// Parses the NetAntennae rules as `outlineRules` parses its kind. An absent NETANTENNAETOLERANCE is 0 mil; a malformed or
    /// negative one refuses the rule.
    static func antennaRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [Antenna] {
        var shadow: String?, out: [Antenna] = []
        for i in ordered(rules, "NetAntennae") {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let text = PcbRuleCheck.value(rule, "NETANTENNAETOLERANCE"), tolerance = text == nil ? 0 : PcbRuleCheck.ticks(text)
            guard let tolerance, tolerance >= 0 else { refuse("no readable antenna tolerance (NETANTENNAETOLERANCE)"); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), one.unknownCount(of: [.tracks, .arcs]) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(Antenna(rule: i, name: rule.name, scope: one, tolerance: tolerance, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// A Net Antennae object (Likely defaults, pcb-drc.md#net-antennae): a track or arc with a net, not a keep-out, not a pour's
    /// hatch. A no-net track is dead copper (Un-Routed Net), not an antenna.
    static func antennaLand(_ land: PcbCopper.Land) -> Bool {
        (land.ref.kind == .tracks || land.ref.kind == .arcs) && land.bars == nil && !land.barrel && land.net != nil && land.polygon == .max
    }

    /// A via land Net Antennae reads: netted, not a keep-out, not a barrel.
    static func viaLand(_ land: PcbCopper.Land) -> Bool { land.ref.kind == .vias && land.bars == nil && !land.barrel && land.net != nil }

    /// Whether the graph joins `ref`'s barrel to an internal plane or a split-plane region (a plane connection is one more object).
    func planeJoined(_ ref: PrimitiveRef) -> Bool {
        guard let node = connectivity.ids[.barrel(ref)] else { return false }
        return connectivity.adjacency[node].contains { connectivity.edges[.init(node, $0)] == .plane }
    }

    /// A track or arc shorter than this (2.2 mil) is no antenna object, and a contact only when it leads on (`micro`). B1865
    /// (Likely, Altium 26.1.1): Track(1813), 2.17 mil, is not one (Altium lists Track(1812) whose end it caps);
    /// Track(5474), 2.23 mil, is (Altium lists it). Was 1 mil (0.2 mil track). A via's contacts lead on instead (B1868).
    static let microTrack = 22_000.0

    /// A track or arc under `microTrack`, or between a quarter of its width and its width long: a contact only when it leads on to
    /// other same-net copper (B1809, Likely, fitted on Altium 26.1.1: it lists the 4 mil tracks ending in dead-end
    /// tracks 0.49 to 0.69 of their width long, not the short ones; Track(7341), 0.15 of its 40 mil width, and
    /// Track(5474), 0.09, connect their neighbours; chains of short segments lead on). Still an object from `microTrack`.
    /// ponytail: a ratio fitted on seven tracks; more antennae would refine it.
    static func micro(_ l: PcbCopper.Land) -> Bool {
        guard l.ref.kind == .tracks || l.ref.kind == .arcs else { return false }
        let n = length(l), width = 2 * l.outline.radius
        return n < microTrack || n >= width / 4 && n < width
    }

    /// The stored live lands the graph's touch edges join to stored land `i` (the copper pass's contacts on its layer).
    func touchingLands(_ i: Int) -> [Int] {
        guard let node = connectivity.ids[.land(lands[i].ref, lands[i].layer)] else { return [] }
        var out: [Int] = []
        for n in connectivity.adjacency[node] {
            guard case .touch? = connectivity.edges[.init(node, n)], case let .land(ref, layer) = connectivity.infos[n].node else { continue }
            out += (landsOf[ref] ?? []).filter { live[$0] && lands[$0].layer == layer }
        }
        return out
    }

    /// The tracks and arcs (`refs` left out) whose lands touch a live land of `refs` in the graph.
    func touchingRefs(_ refs: Set<PrimitiveRef>) -> Set<PrimitiveRef> {
        guard wantsConnectivity else { return [] }
        var out = Set<PrimitiveRef>()
        for ref in refs {
            for i in connectivity.nodesOf[ref] ?? [] where connectivity.infos[i].live {
                for n in connectivity.adjacency[i] {
                    guard case .touch? = connectivity.edges[.init(i, n)], case let .land(other, _) = connectivity.infos[n].node,
                          other.kind == .tracks || other.kind == .arcs || other.kind == .vias, !refs.contains(other) else { continue }
                    out.insert(other)
                }
            }
        }
        return out
    }

    /// `refs` and the vias touching its tracks and arcs: a via's antenna result depends on whether its contact track leads on (B1868).
    func withVias(_ refs: Set<PrimitiveRef>) -> Set<PrimitiveRef> {
        refs.union(touchingRefs(refs.filter { $0.kind == .tracks || $0.kind == .arcs }).filter { $0.kind == .vias })
    }

    /// The first parameter in [0, 1] of chord ab within `reach` of segment e, nil when none. The distance is convex along the chord,
    /// so it falls up to its least value (`closestPoints`) and a bisection finds the entry. ponytail: 52 distance evaluations per
    /// edge the chord's box meets, on free ends only; a closed form (circle and offset-line hits) if a board with many antennae asks.
    static func entry(_ a: ScenePoint, _ b: ScenePoint, _ e: (ScenePoint, ScenePoint), within reach: Double) -> Double? {
        func distance(_ t: Double) -> Double {
            let p = ScenePoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
            return PcbRuleCheck.closest(p, p, e.0, e.1).0
        }
        if distance(0) <= reach { return 0 }
        let (p, q) = closestPoints(a, b, e.0, e.1), dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
        guard hypot(q.x - p.x, q.y - p.y) <= reach, length > 0 else { return nil }
        var (low, high) = (0.0, max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length)))
        guard distance(high) <= reach else { return nil }
        for _ in 0..<52 { let m = (low + high) / 2; if distance(m) <= reach { high = m } else { low = m } }
        return high
    }

    /// The free-end stubs of track or arc land `i`, the longer first (its outline edges: the centreline from start to end) against
    /// the lands `touching` it (same net only): from each free end, the centreline length to the first centreline point on one of
    /// them (the whole length when none is). Nil when both ends are connected or the arc is closed. Likely
    /// (pcb-drc.md#net-antennae): an end is connected when its round cap (the track's own radius) touches same-net copper (the end
    /// point on it, or its edge within the cap and one tick), or lies in the hole of a same-net pad with no land; one object may connect both ends
    /// (Track(3833) is covered at both ends and is not listed; Track(5474), whose ends meet one track only, is: see `antennae`). The stub is still measured along the centreline, as Altium 26.1.1 lists a 0.206 mm
    /// stub under a 0 mm tolerance.
    func stub(_ i: Int, touching: [Int], _ view: View, in board: Board, _ pass: inout Pass) -> [(length: Double, at: ScenePoint)]? {
        let path = view[i].outline.edges, capRadius = view[i].outline.radius
        let (head, tail) = (path[0].0, path[path.count - 1].1)
        // A closed arc (a full circle) has no ends.
        guard hypot(head.x - tail.x, head.y - tail.y) > 1 else { return nil }
        // The edges of land `n` whose boxes may meet `box` (its tree above 64 edges, as `gap`).
        func edges(_ n: Int, near box: BoundingBox) -> [Int] {
            guard view[n].outline.edges.count > 64 else { return Array(view[n].outline.edges.indices) }
            var found: [Int] = []
            edgeTree(n, view, &pass).forEach(intersecting: box) { found.append(Int($0.slot)) }
            return found
        }
        // The distance from `p` to land `n`'s copper when within `reach` (0 on it), else infinity.
        func distance(_ n: Int, _ p: ScenePoint, within reach: Double) -> Double {
            let o = view[n].outline
            if covers(n, o, p, view, &pass) { return 0 }
            return edges(n, near: Self.box(p, p, grow: reach)).reduce(Double.infinity) { min($0, PcbRuleCheck.closest(p, p, o.edges[$1].0, o.edges[$1].1).0) }
        }
        var joinedHead = false, joinedTail = false
        for n in touching {
            let reach = view[n].outline.radius + capRadius + 1
            joinedHead = joinedHead || distance(n, head, within: reach) <= reach
            joinedTail = joinedTail || distance(n, tail, within: reach) <= reach
        }
        // ponytail: hole-only pads are looked up in the board passed (the fork in preview), at free ends only; an index lookup if a
        // board with many free ends asks.
        if let net = view[i].net {
            joinedHead = joinedHead || holeHolds(head, net, in: board)
            joinedTail = joinedTail || holeHolds(tail, net, in: board)
        }
        func walk(_ chords: [(ScenePoint, ScenePoint)]) -> Double {
            var walked = 0.0
            for (a, b) in chords {
                var first = Double.infinity
                for n in touching {
                    // One tick of slack: a filled land's edge has radius 0, and the bisection's points land a rounding off it.
                    let o = view[n].outline, reach = o.radius + 1
                    for m in edges(n, near: Self.box(a, b, grow: reach)) { if let t = Self.entry(a, b, o.edges[m], within: reach) { first = min(first, t) } }
                }
                let length = hypot(b.x - a.x, b.y - a.y)
                if first.isFinite { return walked + first * length }
                walked += length
            }
            return walked
        }
        let from = joinedHead ? 0 : walk(path), back = joinedTail ? 0 : walk(path.reversed().map { ($0.1, $0.0) })
        guard from > 0 || back > 0 else { return nil }
        return (from >= back ? [(from, head), (back, tail)] : [(back, tail), (from, head)]).filter { $0.length > 0 }
    }

    /// Whether `p` lies in the hole of a live plated pad of `net` (any layer: a through hole spans the track's). Likely:
    /// Altium 26.1.1 joins a track to a size-0 pad by its hole (Einsy FGND pads 48, 50, 107).
    func holeHolds(_ p: ScenePoint, _ net: NetID, in board: Board) -> Bool {
        holes(in: board, refs: nil).contains { $0.net == net && hypot(p.x - $0.at.x, p.y - $0.at.y) <= $0.radius }
    }

    /// The plated holes (pads and vias with a hole; only `refs` when given) of `board`: centre, radius plus one tick, net.
    func holes(in board: Board, refs: Set<PrimitiveRef>?) -> [(at: ScenePoint, radius: Double, net: NetID?)] {
        var out: [(at: ScenePoint, radius: Double, net: NetID?)] = []
        let pads = board.pads.columns, vias = board.vias.columns
        for s in 0..<board.pads.slotCount where board.pads.isLive(s) && pads.holeSize[s] > 0 && pads.plated[s] && refs?.contains(PrimitiveRef(.pads, UInt32(s))) != false {
            out.append((ScenePoint(x: Double(pads.x[s]), y: Double(pads.y[s])), Double(pads.holeSize[s]) / 2 + 1, NetID(board.document, pads.header.net[s])))
        }
        for s in 0..<board.vias.slotCount where board.vias.isLive(s) && vias.holeSize[s] > 0 && refs?.contains(PrimitiveRef(.vias, UInt32(s))) != false {
            out.append((ScenePoint(x: Double(vias.x[s]), y: Double(vias.y[s])), Double(vias.holeSize[s]) / 2 + 1, NetID(board.document, vias.header.net[s])))
        }
        return out
    }

    /// The live tracks and arcs with an end in a plated hole of `refs` on `board` (the pads and vias an advance dropped or added): a
    /// hole-only pad has no land, so the graph does not list the tracks its hole joins.
    func holeRefs(_ refs: Set<PrimitiveRef>, in board: Board) -> Set<PrimitiveRef> {
        let spots = holes(in: board, refs: refs.filter { $0.kind == .pads || $0.kind == .vias })
        guard !spots.isEmpty else { return [] }
        var out = Set<PrimitiveRef>()
        for i in lands.indices where live[i] && Self.antennaLand(lands[i]) {
            let e = lands[i].outline.edges, ends = [e[0].0, e[e.count - 1].1]
            if spots.contains(where: { s in ends.contains { hypot($0.x - s.at.x, $0.y - s.at.y) <= s.radius } }) { out.insert(lands[i].ref) }
        }
        return out
    }

    /// The centreline length of a track or arc land in ticks.
    static func length(_ land: PcbCopper.Land) -> Double { land.outline.edges.reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } }

    /// The Net Antennae violations of `refs` (`mine`: an object's land indices in `view`; `touching`: the land indices touching land
    /// `i`, any net: filtered to the object's net here). Each netted track or arc (`antennaLand`) is governed by the first rule whose scope 1 matches it and, with `count`,
    /// counted as an object tested. One violation per object whose longer free-end stub (`stub`) exceeds the rule's tolerance
    /// (beyond `PcbRuleCheck.tolerance`): key (rule, the object's layer, its ref, nil), measured the stub, required the tolerance,
    /// at the free end, framed by the object. Returns the objects governed.
    @discardableResult func antennae(_ refs: [PrimitiveRef], lands mine: (PrimitiveRef) -> [Int], touching: (Int) -> [Int], _ view: View, in board: Board,
                                     object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, count: Bool = true, _ pass: inout Pass) -> Int {
        guard wantsConnectivity, !oracle.antennae.isEmpty else { return 0 }
        var tested = 0
        // A land's net; a pour piece takes its polygon's.
        func netOf(_ l: PcbCopper.Land) -> NetID? { l.net ?? (l.polygon == .max ? nil : NetID(board.document, board.polygons.columns.net[Int(l.polygon)])) }
        // Confirmed (Altium 26.1.1): a via whose copper meets one same-net object (a pour once) and no plane is an
        // antenna: Altium lists exactly TI's three such vias, not its 15 vias with two or three objects on one layer.
        // The tolerance does not apply (no stub).
        for (n, ref) in refs.enumerated() where ref.kind == .vias {
            if n % 4096 == 4095, Task.isCancelled { pass.counts.cancelled = true; break }
            let own = mine(ref).filter { Self.viaLand(view[$0]) }
            guard let net = own.first.flatMap({ view[$0].net }), let o = object(ref), let index = oracle.antennae.firstIndex(where: { $0.scope.matches(o) == true }) else { continue }
            let r = oracle.antennae[index]
            if count { pass.counts.objectsTested[r.rule] += 1 }
            guard !pass.countsOnly, !planeJoined(ref) else { continue }
            var met = Set<PrimitiveRef>(), bounds = SceneBounds.empty
            for i in own {
                bounds.include(view[i].outline.bounds)
                for k in touching(i) {
                    let l = view[k]
                    if l.ref == ref || l.barrel || netOf(l) != net { continue }
                    // B1868 (Likely, Altium 26.1.1): a track or arc touching no same-net copper but this via is no contact of it, at
                    // any length (OpenRex Via(244): its 2.78 mil stub inside the via; Via(184): a 0.05 mil stub on SIG1/PWR);
                    // one leading on is, however short (Via(72), Via(183): 0.26 and 0.11 mil tracks on to their track or pad).
                    if l.ref.kind == .tracks || l.ref.kind == .arcs, !touching(k).contains(where: { view[$0].ref != ref && view[$0].ref != l.ref && netOf(view[$0]) == net }) { continue }
                    met.insert(l.polygon == .max ? l.ref : Self.polygonRef(l.polygon))
                }
            }
            // B1868 (Confirmed, Via(0), Via(1)): a via meeting no same-net object is listed too.
            guard met.count <= 1 else { continue }
            let s = Int(ref.slot), layer = board.vias.header.layer[s], key = Violation.Key(rule: r.rule, layer: layer, ref)
            pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: layer, measured: 0, required: r.tolerance,
                                              location: ScenePoint(x: Double(board.vias.columns.x[s]), y: Double(board.vias.columns.y[s])), bounds: bounds)))
        }
        for (n, ref) in refs.enumerated() where ref.kind == .tracks || ref.kind == .arcs {
            if n % 4096 == 4095, Task.isCancelled { pass.counts.cancelled = true; break }
            // A track under `microTrack` (2.2 mil) is no object (Likely: between 2.17 and 2.23 mil).
            let own = mine(ref).filter { Self.antennaLand(view[$0]) && Self.length(view[$0]) >= Self.microTrack }
            guard !own.isEmpty, let o = object(ref), let index = oracle.antennae.firstIndex(where: { $0.scope.matches(o) == true }) else { continue }
            let r = oracle.antennae[index]
            tested += 1
            if count { pass.counts.objectsTested[r.rule] += 1 }
            guard !pass.countsOnly else { continue }
            var worst: [(length: Double, at: ScenePoint)] = [], bounds = SceneBounds.empty, met = Set<PrimitiveRef>(), near: [Int] = []
            for i in own {
                bounds.include(view[i].outline.bounds)
                // Confirmed: only copper of the track's net connects an end; a pour piece takes its polygon's net.
                let joined = touching(i).filter { n in
                    let l = view[n]
                    guard (l.net ?? (l.polygon == .max ? nil : NetID(board.document, board.polygons.columns.net[Int(l.polygon)]))) == view[i].net else { return false }
                    return !Self.micro(l) || touching(n).contains { k in
                        view[k].ref != view[i].ref && (view[k].net ?? (view[k].polygon == .max ? nil : NetID(board.document, board.polygons.columns.net[Int(view[k].polygon)]))) == view[i].net
                    }
                }
                near += joined
                for n in joined { met.insert(view[n].polygon == .max ? view[n].ref : Self.polygonRef(view[n].polygon)) }
                if let s = stub(i, touching: joined, view, in: board, &pass), s[0].length > worst.first?.length ?? -1 { worst = s }
            }
            // B1865 (Likely, Altium 26.1.1 Track(5474)): a track or arc whose two connected ends meet one same-net track or arc
            // only, an end in that one's cap (the 2.23 mil last segment of a run, its end in its neighbour's cap), is a dead
            // end, as a via with one object is: listed once, measured its length, at that end. Not listed by Altium: Track(3833)
            // (on Track(3832), Track(3834) at its start: two objects), tracks inside one pour only (TI Track(147893), DM3370
            // Track(12912)), micro dead ends (Track(13120)). ponytail: a track overlapping another's body (Track(1191),
            // Track(9720)) and a pad as the one object are not listed; a hole-only pad counts as a second object.
            if worst.isEmpty, met.count == 1, let one = met.first, one.kind == .tracks || one.kind == .arcs, let i = own.first, !Self.micro(view[i]),
               let net = view[i].net {
                // An end in the one's cap: nearest to its centreline at one of its two ends, off it (a parallel overlap is not).
                let e = view[i].outline.edges, ends = [e[0].0, e[e.count - 1].1], line = near.filter { view[$0].ref == one }.flatMap { view[$0].outline.edges }
                let off = ends.filter { p in
                    guard let a = line.first?.0, let b = line.last?.1 else { return false }
                    let d = line.reduce(Double.infinity) { min($0, PcbRuleCheck.closest(p, p, $1.0, $1.1).0) }
                    return d > 100 && min(hypot(p.x - a.x, p.y - a.y), hypot(p.x - b.x, p.y - b.y)) <= d + 1
                }
                if let at = off.last, hypot(ends[0].x - ends[1].x, ends[0].y - ends[1].y) > 1, !ends.contains(where: { holeHolds($0, net, in: board) }) {
                    worst = [(own.reduce(0) { $0 + Self.length(view[$1]) }, at)]
                }
            }
            // One violation per free end (Confirmed: Altium lists a track free at both ends twice): the longer end
            // keyed (rule, layer, ref, nil), the other (rule, layer, ref, ref).
            let layer = board.table(ref.kind).header.layer[Int(ref.slot)]
            for (e, w) in worst.enumerated() where w.length > r.tolerance + PcbRuleCheck.tolerance {
                let key = Violation.Key(rule: r.rule, layer: layer, ref, e == 0 ? nil : ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: layer, measured: w.length,
                                                  required: r.tolerance, location: w.at, bounds: bounds)))
            }
        }
        return tested
    }

    /// `antennae` over the stored lands and the graph's contacts (the full pass, an advance after its absorb, `counted`).
    @discardableResult func antennae(_ refs: [PrimitiveRef], in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, count: Bool = true,
                                     _ pass: inout Pass) -> Int {
        antennae(refs, lands: { (landsOf[$0] ?? []).filter { live[$0] } }, touching: touchingLands,
                 View(base: lands, extra: [], baseAdmitted: admitted, extraAdmitted: [], stride: stride), in: board, object: object, count: count, &pass)
    }

    /// The Net Antennae full pass over every stored netted track, arc and via (`WorkCount.drcAntennae`: two ends per track or arc
    /// governed; a via costs one read of its lands' graph edges and is not counted).
    mutating func fullAntennae() {
        guard wantsConnectivity, !oracle.antennae.isEmpty else { return }
        var pass = Pass(rules: rules.count), seen = Set<PrimitiveRef>()
        let refs = lands.indices.compactMap { live[$0] && (Self.antennaLand(lands[$0]) || Self.viaLand(lands[$0])) && seen.insert(lands[$0].ref).inserted ? lands[$0].ref : nil }
        let evaluator = evaluator
        WorkCount.record(.drcAntennae, board.document, count: 2 * antennae(refs, in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// The advance's antenna part, after its absorb: the fresh tracks and arcs tested and counted; the unchanged ones of `near` (whose
    /// lands touched a stale land or touch a fresh one) lose their antenna keys and are tested again, uncounted (same row, same rule).
    mutating func retestAntennae(fresh: Set<PrimitiveRef>, near: Set<PrimitiveRef>) {
        let near = near.subtracting(fresh), checked = Set(oracle.antennae.map(\.rule))
        if !near.isEmpty {
            order.removeAll { key in
                guard key.b == nil || key.b == key.a, checked.contains(key.rule), near.contains(key.a) else { return false }
                violations.removeValue(forKey: key)
                return true
            }
        }
        var pass = Pass(rules: rules.count)
        let board = board, evaluator = evaluator
        let object = { (ref: PrimitiveRef) in BoardDelta.row(ref.kind, Int(ref.slot), in: board).map { evaluator.object($0, as: ref) } }
        antennae(fresh.sorted(), in: board, object: object, &pass)
        antennae(near.sorted(), in: board, object: object, count: false, &pass)
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// `preview`'s antenna part: the fresh tracks and arcs against the lands its pass found touching them (`Pass.touches`).
    /// ponytail: committed tracks a delta heals or cuts are not re-tested in the preview, and fresh vias are not tested (their plane
    /// joins are not in the committed graph); the commit's advance tests them.
    func previewAntennae(_ fresh: Set<PrimitiveRef>, _ view: View, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        let fresh = fresh.filter { $0.kind != .vias }
        guard wantsConnectivity, !oracle.antennae.isEmpty else { return }
        var partners: [Int: [Int]] = [:], mine: [PrimitiveRef: [Int]] = [:]
        for (a, b, _) in pass.touches { partners[a, default: []].append(b); partners[b, default: []].append(a) }
        for (k, land) in view.extra.enumerated() { mine[land.ref, default: []].append(view.base.count + k) }
        // ponytail: a committed land's contacts are the committed graph's (a micro track's onward copper), the delta's removals not
        // subtracted; the commit's advance decides.
        antennae(fresh.sorted(), lands: { mine[$0] ?? [] }, touching: { (partners[$0] ?? []) + ($0 < view.base.count ? touchingLands($0) : []) }, view, in: board, object: object, &pass)
    }
}
