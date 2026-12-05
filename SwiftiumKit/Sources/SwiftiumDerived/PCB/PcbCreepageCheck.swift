// Creepage (lane creepage; RULEKIND `Creepage`, ordinal 65, binary; line 503): the shortest distance along
// the board surface between copper of two nets on one copper layer, going around the outside of the board outline, the board
// cutouts and the unplated holes. Corpus 0; the distance key CHECKDISTANCE is Confirmed. The full pass,
// `advanced`, `counted` and `preview` call `creepage(...)` for their lands as they call `outlineClearance`.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of Creepage.
    static let creepageKinds = ["Creepage"]

    /// A Creepage rule: binary, a pair is governed by the first rule in priority whose scope 1 matches one land and scope 2 the
    /// other (either order).
    public struct Creepage: Sendable {
        public let rule: Int
        public let name: String
        let scope1: PcbQueryEvaluator.Scope, scope2: PcbQueryEvaluator.Scope
        /// CHECKDISTANCE (Confirmed: Altium's key), else DISTANCE, else GAP (older Swiftium guesses), in ticks:
        /// coord-text (`10mil`) or a bare 1/10000 mil number (as SMDToCorner).
        public let distance: Double
        /// APPLYTOPOLYGONPOUR (absent: FALSE, Altium's dialog default "Apply To Polygon Pour" unchecked; the key name
        /// a Guess): only TRUE checks poured polygon pieces.
        public let pours: Bool
        /// IGNOREINTERNALLAYERS (absent: TRUE, Altium's dialog default "Ignore Internal Layers" checked; the key name a
        /// Guess): only FALSE checks the inner copper layers too.
        public let outerOnly: Bool
        public let reasons: [String]
    }

    /// Parses the Creepage rules as `outlineRules` parses its kind: priority order, a refused rule shadows the rules below it, a
    /// scope unknown for copper makes the rule (and those below) partial. The first present of CHECKDISTANCE, DISTANCE, GAP is the
    /// distance; present but malformed, it refuses the rule (a later key never masks it). VOLTAGE is kept raw, not read.
    static func creepageRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [Creepage] {
        var shadow: String?, out: [Creepage] = []
        for i in ordered(rules, creepageKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let text = PcbRuleCheck.value(rule, "CHECKDISTANCE") ?? PcbRuleCheck.value(rule, "DISTANCE") ?? PcbRuleCheck.value(rule, "GAP")
            guard let distance = PcbRuleCheck.ticks(text) ?? text.flatMap({ Int64($0) }).map(Double.init), distance >= 0, distance <= 0x1p50 else {
                refuse("no readable creepage distance (CHECKDISTANCE, DISTANCE or GAP)"); continue
            }
            let one = scope(rule.scope1), two = scope(rule.scope2)
            if let invalid = invalid(one, 1) ?? invalid(two, 2) { refuse(invalid); continue }
            for (n, s) in [one, two].enumerated() {
                guard let unknown = unknown(s, n + 1, board), s.unknownCount(of: outlineKinds) > 0 else { continue }
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(Creepage(rule: i, name: rule.name, scope1: one, scope2: two, distance: distance,
                                pours: PcbRuleCheck.flag(rule, "APPLYTOPOLYGONPOUR"),
                                outerOnly: PcbRuleCheck.value(rule, "IGNOREINTERNALLAYERS")?.uppercased() != "FALSE", reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// What a creepage path goes around, empty without a board outline (then the straight gap is the creepage): ring 0 the Board6
    /// outline (flattened as `BoardEdges` flattens it), whose outside is blocked; then each live board cutout contour and each
    /// live unplated pad hole (round and slot flattened within `PcbRuleCheck.chordError`, vertices on the circle; a square by its
    /// corners), whose inside is blocked. Plated holes are copper, not obstacles. Built once per state: `advanced` rebuilds when
    /// the outline, the cutouts or an unplated-hole pad change.
    struct CreepageObstacles: Sendable {
        var rings: [[ScenePoint]] = []
        /// Per edge: its ring and its first vertex (the edge runs to the next vertex of the ring).
        var edges: [(ring: Int, k: Int)] = []
        var tree = PackedRTree([], [])
        var maxX = 0.0
        var isEmpty: Bool { rings.isEmpty }

        init() {}

        init(_ board: Board, outline: [ShapeVertex]) {
            guard outline.count >= 3 else { return }
            var list = [PcbPour.outlineRing(outline, tol: PcbRuleCheck.chordError).map { ScenePoint(x: Double($0.x), y: Double($0.y)) }]
            guard list[0].count >= 3 else { return }
            let r = board.regions
            for s in board.boardCutoutRegions.sorted() where r.isLive(Int(s)) {
                for i in r.columns.contours[Int(s)] { list.append(board.contours[i].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }) }
            }
            let copper = board.copperLayers, pads = board.pads.columns
            for s in 0..<board.pads.slotCount where board.pads.isLive(s) && pads.holeSize[s] > 0 && !pads.plated[s] {
                let ref = PrimitiveRef(.pads, UInt32(s))
                guard !PcbRuleCheck.isKeepout(board, ref), let hole = Hole(ref, in: board, copper: copper) else { continue }
                list.append(Self.ring(hole))
            }
            rings = list.filter { $0.count >= 3 }
            for (n, ring) in rings.enumerated() { for k in ring.indices { edges.append((n, k)); maxX = max(maxX, ring[k].x) } }
            tree = PackedRTree(edges.indices.map { let (a, b) = segment($0); return PcbDrc.box(a, b, grow: 0) }, edges.indices.map { PrimitiveRef(.tracks, UInt32($0)) })
        }

        /// A hole as a ring: a square by its corners, a circle or stadium by points on its arcs within `chordError`.
        static func ring(_ hole: Hole) -> [ScenePoint] {
            let a = hole.rotation * .pi / 180, (c, s) = (cos(a), sin(a)), h = hole.width / 2
            func p(_ x: Double, _ y: Double) -> ScenePoint { ScenePoint(x: hole.center.x + x * c - y * s, y: hole.center.y + x * s + y * c) }
            if hole.shape == 1 { return [p(-h, -h), p(h, -h), p(h, h), p(-h, h)] }
            let e = hole.shape == 2 ? (hole.length - hole.width) / 2 : 0
            let step = h > PcbRuleCheck.chordError ? 2 * acos(1 - PcbRuleCheck.chordError / h) : .pi / 2
            let n = max(4, Int((Double.pi / step).rounded(.up)))
            var out: [ScenePoint] = []
            // A circle's two halves share their end points: each half stops one step short.
            for (cx, from) in [(e, -Double.pi / 2), (-e, Double.pi / 2)] {
                for k in 0...(e > 0 ? n : n - 1) { let t = from + .pi * Double(k) / Double(n); out.append(p(cx + h * cos(t), h * sin(t))) }
            }
            return out
        }

        func segment(_ m: Int) -> (ScenePoint, ScenePoint) {
            let (r, k) = edges[m], ring = rings[r]
            return (ring[k], ring[(k + 1) % ring.count])
        }

        /// Whether `p` is blocked: outside the outline or inside another ring. A point on an edge (within half a tick) is free:
        /// touching an obstacle is allowed, crossing its inside is not.
        func blocks(_ p: ScenePoint) -> Bool {
            var onEdge = false
            tree.forEach(intersecting: PcbDrc.box(p, p, grow: 1)) { hit in
                let (a, b) = segment(Int(hit.slot))
                if PcbRuleCheck.closest(p, p, a, b).0 <= 0.5 { onEdge = true }
            }
            if onEdge { return false }
            var odd: [Int: Bool] = [:]
            tree.forEach(intersecting: PcbDrc.box(p, ScenePoint(x: maxX + 1, y: p.y), grow: 0)) { hit in
                let (a, b) = segment(Int(hit.slot))
                if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { odd[edges[Int(hit.slot)].ring, default: false].toggle() }
            }
            return odd[0] != true || odd.contains { $0.key > 0 && $0.value }
        }

        /// The side of `c` from line ab: 0 within half a tick of it.
        static func side(_ a: ScenePoint, _ b: ScenePoint, _ c: ScenePoint) -> Int {
            let d = SceneTriangulation.cross(a, b, c), length = hypot(b.x - a.x, b.y - a.y)
            return abs(d) <= 0.5 * length ? 0 : d > 0 ? 1 : -1
        }

        /// Whether segment pq crosses an obstacle's inside: a proper crossing of an edge, or a piece between the obstacle vertices
        /// lying on it whose middle is blocked.
        func blocked(_ p: ScenePoint, _ q: ScenePoint) -> Bool {
            guard !rings.isEmpty else { return false }
            let dx = q.x - p.x, dy = q.y - p.y, length2 = dx * dx + dy * dy
            var cuts: [Double] = [0, 1], crossed = false
            tree.forEach(intersecting: PcbDrc.box(p, q, grow: 1)) { hit in
                guard !crossed else { return }
                let (a, b) = segment(Int(hit.slot))
                if Self.side(p, q, a) * Self.side(p, q, b) < 0 && Self.side(a, b, p) * Self.side(a, b, q) < 0 { crossed = true; return }
                for v in [a, b] where length2 > 0 {
                    let t = ((v.x - p.x) * dx + (v.y - p.y) * dy) / length2
                    if t > 0, t < 1, PcbRuleCheck.closest(v, v, p, q).0 <= 0.5 { cuts.append(t) }
                }
            }
            if crossed { return true }
            cuts.sort()
            for (s, t) in zip(cuts, cuts.dropFirst()) where t - s > 1e-12 {
                let m = (s + t) / 2
                if blocks(ScenePoint(x: p.x + m * dx, y: p.y + m * dy)) { return true }
            }
            return false
        }

        /// Whether the line from vertex k of ring r towards `w` keeps both its ring neighbours on one side (a shortest path bends
        /// only at such a vertex, on such lines: the bitangent rule of the reduced visibility graph).
        func tangent(_ r: Int, _ k: Int, toward w: ScenePoint) -> Bool {
            let ring = rings[r], v = ring[k]
            guard hypot(w.x - v.x, w.y - v.y) > 0.5 else { return true }
            return Self.side(v, w, ring[(k + ring.count - 1) % ring.count]) * Self.side(v, w, ring[(k + 1) % ring.count]) >= 0
        }
    }

    /// The largest distance a Creepage rule asks for: the pair search radius.
    var creepageReach: Double { oracle.creepage.map(\.distance).max() ?? 0 }

    /// A creepage land: copper on a signal layer, not a keep-out, not a barrel (DF-34: an advance builds barrels only with a
    /// Clearance rule, so they are left out everywhere).
    static func creepageLand(_ land: PcbCopper.Land) -> Bool { land.bars == nil && !land.barrel && PcbRuleCheck.signal(land.layer) }

    /// A land's net; a pour piece takes its polygon's.
    static func creepageNet(_ land: PcbCopper.Land, _ board: Board) -> NetID? {
        land.net ?? (land.polygon == .max ? nil : NetID(board.document, board.polygons.columns.net[Int(land.polygon)]))
    }

    /// One pass's creepage bookkeeping: the scope bits per ref, the worst violation per key in first-met order, the straight gaps
    /// computed (`WorkCount.drcCreepage` of a full pass).
    struct CreepageScratch {
        var bits: [PrimitiveRef: [UInt8]] = [:]
        var found: [Violation.Key: Violation] = [:], keys: [Violation.Key] = []
        var measured = 0
        func flush(into pass: inout Pass) { for key in keys { pass.found.append((key, found[key]!)) } }
    }

    /// The Creepage test of lands `a` and `b` of `view` (`object`: a row as scopes see it on `board`). The pair is two creepage lands
    /// on one layer of two nets (net against no net included; two no-net lands are no pair), governed by the first rule whose scopes
    /// match it either way round (a land matches through its polygon too), on an outer layer unless IGNOREINTERNALLAYERS=FALSE, no pour
    /// piece unless APPLYTOPOLYGONPOUR=TRUE. Measured in scene order (`sceneOrder`), so a live pass meets the value a full one does:
    /// the straight gap first (`gap`; pairs tested: below the distance), then the path around the obstacles (`creepagePath`). One
    /// violation per object pair and layer, the worst land pair's: key (rule, layer, a, b), required the distance, location the
    /// path's start on the first object (the gap's marker for a straight path), bounds both lands. Net ties exempt as
    /// Clearance; a two-object waiver marks it waived (`PcbDrc.isWaived`).
    func creepagePair(_ a: Int, _ b: Int, _ view: View, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ scratch: inout CreepageScratch, _ pass: inout Pass) {
        let (x, y) = (view[a], view[b])
        guard !pass.counts.cancelled, x.ref != y.ref, x.layer == y.layer, Self.creepageLand(x), Self.creepageLand(y) else { return }
        let (nx, ny) = (Self.creepageNet(x, board), Self.creepageNet(y, board))
        guard nx != nil || ny != nil, nx != ny else { return }
        func bits(_ land: PcbCopper.Land) -> [UInt8] {
            if let known = scratch.bits[land.ref] { return known }
            let o = object(land.ref)
            func matches(_ s: PcbQueryEvaluator.Scope) -> Bool { o.map { s.matches($0) == true } == true || land.polygon != .max && s.matches(polygon: land.polygon) }
            let found = oracle.creepage.map { UInt8(matches($0.scope1) ? 1 : 0) | UInt8(matches($0.scope2) ? 2 : 0) }
            scratch.bits[land.ref] = found
            return found
        }
        let (bx, by) = (bits(x), bits(y))
        guard let w = oracle.creepage.indices.first(where: { bx[$0] & 1 != 0 && by[$0] & 2 != 0 || by[$0] & 1 != 0 && bx[$0] & 2 != 0 }) else { return }
        let r = oracle.creepage[w], outer = x.layer == PcbLayer(0x0100_0001) || x.layer == PcbLayer(0x0100_FFFF)
        guard !r.outerOnly || outer, r.pours || x.polygon == .max && y.polygon == .max, r.distance > PcbRuleCheck.tolerance,
              x.outline.bounds.overlaps(y.outline.bounds, grow: r.distance) else { return }
        let (i, j) = Self.sceneOrder(x, y).0.ref == x.ref ? (a, b) : (b, a)
        scratch.measured += 1
        guard let (g, at, edges) = gap(i, j, below: r.distance, view, &pass) else { return }
        pass.counts.pairsTested[r.rule] += 1
        guard !pass.countsOnly, !tieExempt(x, y), !tieExempt(y, x) else { return }
        let (measured, start, end) = g == 0 ? (0, at, nil) : creepagePath(i, j, gap: g, marker: at, limit: r.distance, view, &pass)
        guard measured < r.distance - PcbRuleCheck.tolerance else { return }
        let (P, Q) = (view[i], view[j])
        // A straight path only: the unblocked gap's copper ends, or the free straight pair's; a path around obstacles has none.
        let ends = measured == 0 ? nil : end.map { Violation.Closest(start, $0) } ?? (measured == g ? edges.flatMap { Self.copperEnds(P.outline, Q.outline, $0) } : nil)
        var frame = P.outline.bounds
        frame.include(Q.outline.bounds)
        let key = Violation.Key(rule: r.rule, layer: P.layer, P.ref, Q.ref)
        if var old = scratch.found[key] {
            old.bounds.include(frame)
            if measured < old.measured { (old.measured, old.location, old.closest) = (measured, start, ends) }
            scratch.found[key] = old
            return
        }
        scratch.found[key] = Violation(key: key, rule: r.name, objects: [.primitive(board.document, P.ref), .primitive(board.document, Q.ref)], layer: P.layer,
                                       measured: measured, required: r.distance, location: start, bounds: frame, closest: ends)
        scratch.keys.append(key)
    }

    /// The closest copper points of lands i and j (centreline closest points moved out by each sweep radius), searched within
    /// `reach` of each other. With `free`: the closest pair of every edge pair within `reach` is a candidate and the nearest one
    /// `free` accepts wins (nil for none, or when both lands are one swept edge: their closest pair is then the only candidate).
    func closestCopper(_ i: Int, _ j: Int, within reach: Double, _ view: View, _ pass: inout Pass, free: ((ScenePoint, ScenePoint) -> Bool)? = nil) -> (ScenePoint, ScenePoint)? {
        let (A, B) = (view[i].outline, view[j].outline), grow = reach + A.radius + B.radius + 1
        if free != nil && A.edges.count < 2 && B.edges.count < 2 { return nil }
        let tree = B.edges.count > 64 ? edgeTree(j, view, &pass) : nil, frame = Self.box(B.bounds, grow: grow)
        var best = Double.infinity, out: (ScenePoint, ScenePoint)?, all: [(Double, ScenePoint, ScenePoint)] = []
        for e in A.edges {
            let near = Self.box(e.0, e.1, grow: grow)
            guard near.intersects(frame) else { continue }
            func visit(_ m: Int) {
                let (p, q) = Self.closestPoints(e.0, e.1, B.edges[m].0, B.edges[m].1), d = hypot(q.x - p.x, q.y - p.y)
                guard free == nil ? d < best : d - A.radius - B.radius < reach else { return }
                best = d
                let s = d > 0 ? 1 / d : 0
                out = (ScenePoint(x: p.x + (q.x - p.x) * A.radius * s, y: p.y + (q.y - p.y) * A.radius * s),
                       ScenePoint(x: q.x - (q.x - p.x) * B.radius * s, y: q.y - (q.y - p.y) * B.radius * s))
                if free != nil { all.append((d, out!.0, out!.1)) }
            }
            if let tree { tree.forEach(intersecting: near) { visit(Int($0.slot)) } } else { for m in B.edges.indices { visit(m) } }
        }
        guard let free else { return out }
        return all.sorted { $0.0 < $1.0 }.first { free($0.1, $0.2) }.map { ($0.1, $0.2) }
    }

    /// The distance from `v` to land i's copper within `reach` (0 inside its filled area) and the copper point it is measured to;
    /// nil beyond `reach`. With `free`: each edge's own closest copper point within `reach` is a candidate and the nearest one
    /// `free` accepts wins (nil for none, or for one swept edge: its closest point is then the only candidate).
    func toCopper(_ i: Int, _ v: ScenePoint, within reach: Double, _ view: View, _ pass: inout Pass, free: ((ScenePoint) -> Bool)? = nil) -> (Double, ScenePoint)? {
        let o = view[i].outline
        if covers(i, o, v, view, &pass) { return (0, v) }
        if free != nil && o.edges.count < 2 { return nil }
        var best = Double.infinity, at = v, all: [(Double, ScenePoint)] = []
        func visit(_ m: Int) {
            let (c, _) = Self.closestPoints(o.edges[m].0, o.edges[m].1, v, v), d = hypot(v.x - c.x, v.y - c.y)
            if d < best { best = d; at = c }
            if free != nil && d - o.radius <= reach { all.append((d, c)) }
        }
        if o.edges.count > 64 {
            edgeTree(i, view, &pass).forEach(intersecting: Self.box(v, v, grow: reach + o.radius)) { visit(Int($0.slot)) }
        } else {
            for m in o.edges.indices { visit(m) }
        }
        func copper(_ d: Double, _ at: ScenePoint) -> (Double, ScenePoint) {
            let s = d > 0 ? min(1, o.radius / d) : 0
            return (max(0, d - o.radius), ScenePoint(x: at.x + (v.x - at.x) * s, y: at.y + (v.y - at.y) * s))
        }
        guard let free else { return best - o.radius <= reach ? copper(best, at) : nil }
        return all.sorted { $0.0 < $1.0 }.lazy.map(copper).first { free($0.1) }
    }

    /// The creepage of lands i and j whose straight gap is `gap` (> 0, below `limit`), and where it starts on land i: the gap (at
    /// `marker`) when there is no obstacle or the segment between their closest copper points crosses none; else the shortest of
    /// the nearest free straight segment between the lands' edges and the path through the obstacle vertices within the pair's
    /// box grown by `limit` (a dense Dijkstra over the bitangent visibility edges, pruned by the straight distances to both
    /// lands); infinity when no path is shorter than `limit` (less `tolerance`). A leg from a land to a vertex starts at the
    /// land's closest copper point, or when that leg is blocked or not tangent, at the nearest free tangent one of each edge's
    /// closest copper points: a swept edge is convex, so its shortest free leg starts at its closest point or grazes another
    /// obstacle vertex, a path the search has through that vertex (the straight segment likewise).
    /// ponytail: circles are flattened within `chordError`; O(vertices²) tangent tests per blocked pair, plus O(edges) leg
    /// candidates per blocked leg (a pour piece's edges within reach). A swept leg search if a board shows the cost.
    func creepagePath(_ i: Int, _ j: Int, gap: Double, marker: ScenePoint, limit: Double, _ view: View, _ pass: inout Pass) -> (Double, ScenePoint, ScenePoint?) {
        let obstacles = creepageObstacles
        guard !obstacles.isEmpty, let (p, q) = closestCopper(i, j, within: gap + 1, view, &pass), obstacles.blocked(p, q) else { return (gap, marker, nil) }
        var frame = view[i].outline.bounds
        frame.include(view[j].outline.bounds)
        let tolerance = PcbRuleCheck.tolerance
        // `end`: the far end when the shortest path is one free straight segment (the closest points, drc-view U3).
        var best = limit - tolerance, start: ScenePoint?, end: ScenePoint?
        if let (a, b) = closestCopper(i, j, within: limit, view, &pass, free: { !obstacles.blocked($0, $1) }), hypot(b.x - a.x, b.y - a.y) < best {
            best = hypot(b.x - a.x, b.y - a.y); start = a; end = b
        }
        var nodes: [(ring: Int, k: Int, at: ScenePoint, toA: Double, fromA: ScenePoint, toB: Double, intoB: ScenePoint)] = []
        var seen = Set<Int>()
        obstacles.tree.forEach(intersecting: Self.box(frame, grow: limit)) { seen.insert(Int($0.slot)) }
        for m in seen.sorted() {
            let (r, k) = obstacles.edges[m], v = obstacles.rings[r][k]
            guard let (da, ca) = toCopper(i, v, within: limit, view, &pass), da < limit - tolerance,
                  let (db, cb) = toCopper(j, v, within: limit - da, view, &pass), da + db < limit - tolerance else { continue }
            nodes.append((r, k, v, da, ca, db, cb))
        }
        let n = nodes.count
        var dist = [Double](repeating: .infinity, count: n), origin = [Int](repeating: -1, count: n), done = [Bool](repeating: false, count: n)
        for v in 0..<n {
            let V = nodes[v]
            func free(_ s: ScenePoint) -> Bool { obstacles.tangent(V.ring, V.k, toward: s) && !obstacles.blocked(s, V.at) }
            if free(V.fromA) {
                dist[v] = V.toA; origin[v] = v
            } else if let (d, s) = toCopper(i, V.at, within: best - V.toB, view, &pass, free: free) {
                dist[v] = d; origin[v] = v; nodes[v].fromA = s
            }
        }
        while true {
            if Task.isCancelled { pass.counts.cancelled = true; break }
            var u = -1
            for v in 0..<n where !done[v] && dist[v] + nodes[v].toB < best && (u < 0 || dist[v] < dist[u]) { u = v }
            guard u >= 0 else { break }
            done[u] = true
            let U = nodes[u]
            func free(_ s: ScenePoint) -> Bool { obstacles.tangent(U.ring, U.k, toward: s) && !obstacles.blocked(U.at, s) }
            if free(U.intoB) {
                best = dist[u] + U.toB; start = nodes[origin[u]].fromA; end = nil
            } else if let (d, _) = toCopper(j, U.at, within: best - dist[u], view, &pass, free: free), dist[u] + d < best {
                best = dist[u] + d; start = nodes[origin[u]].fromA; end = nil
            }
            for v in 0..<n where !done[v] {
                let V = nodes[v], d = dist[u] + hypot(V.at.x - U.at.x, V.at.y - U.at.y)
                guard d < dist[v], d + V.toB < best, obstacles.tangent(U.ring, U.k, toward: V.at), obstacles.tangent(V.ring, V.k, toward: U.at),
                      !obstacles.blocked(U.at, V.at) else { continue }
                dist[v] = d; origin[v] = origin[u]
            }
        }
        return start.map { (best, $0, end) } ?? (.infinity, marker, nil)
    }

    /// The Creepage full pass: every live creepage land pair on one layer whose bounds come within the largest distance, each once
    /// (`WorkCount.drcCreepage`: the straight gaps computed).
    mutating func fullCreepage() {
        guard !oracle.creepage.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        WorkCount.record(.drcCreepage, board.document, count: creepageFull(&pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    private func creepageFull(_ pass: inout Pass) -> Int {
        var scratch = CreepageScratch()
        let view = View(base: lands, extra: [], baseAdmitted: admitted, extraAdmitted: [], stride: stride), reach = creepageReach, evaluator = evaluator
        let members = lands.indices.filter { live[$0] && Self.creepageLand(lands[$0]) }
        let byLayer = Dictionary(grouping: members) { lands[$0].layer }
        layers: for layer in byLayer.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let list = byLayer[layer]!
            // ponytail: PrimitiveRef carries the land index, as in `fullPairs`.
            let tree = PackedRTree(list.map { Self.box(lands[$0].outline.bounds, grow: 0) }, list.map { PrimitiveRef(.tracks, UInt32($0)) })
            for a in list {
                if pass.counts.cancelled || Task.isCancelled { pass.counts.cancelled = true; break layers }
                tree.forEach(intersecting: Self.box(lands[a].outline.bounds, grow: reach)) { hit in
                    if Int(hit.slot) > a { creepagePair(a, Int(hit.slot), view, in: board, object: { evaluator.object($0) }, &scratch, &pass) }
                }
            }
        }
        scratch.flush(into: &pass)
        return scratch.measured
    }

    /// The view's extra lands (an advance's or a preview's fresh ones, `counted`'s stale ones) against their committed neighbours
    /// (`index` within the largest distance, the lands of `stale` refs left out) and against each other, each pair once.
    func creepage(_ view: View, stale: Set<PrimitiveRef>, index: SpatialIndex, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard !oracle.creepage.isEmpty else { return }
        var scratch = CreepageScratch()
        let base = view.base.count, reach = creepageReach
        for k in view.extra.indices {
            if pass.counts.cancelled || Task.isCancelled { pass.counts.cancelled = true; return }
            let a = base + k, A = view[a]
            guard Self.creepageLand(A) else { continue }
            var near = Set<Int>()
            index.forEachCopper(on: A.layer, intersecting: Self.box(A.outline.bounds, grow: reach)) { ref in
                guard ref != A.ref, !stale.contains(ref) else { return }
                // Committed lands only: the extra ones meet below (an advance has already stored them).
                for b in landsOf[ref] ?? [] where b < base && live[b] && lands[b].layer == A.layer { near.insert(b) }
            }
            for b in near.sorted() { creepagePair(a, b, view, in: board, object: object, &scratch, &pass) }
            for m in view.extra.indices where m > k && view[base + m].layer == A.layer && A.outline.bounds.overlaps(view[base + m].outline.bounds, grow: reach) {
                creepagePair(a, base + m, view, in: board, object: object, &scratch, &pass)
            }
        }
        scratch.flush(into: &pass)
    }

    /// Whether a delta from `old` to `new` touches an unplated hole (a removed or changed pad's old row, a changed or added pad's
    /// new row): the creepage obstacles change, the state is rebuilt.
    static func touchesUnplatedHole(_ slots: [PrimitiveKind: SlotChanges], from old: Board, to new: Board) -> Bool {
        guard let c = slots[.pads] else { return false }
        func unplated(_ b: Board, _ s: Int) -> Bool { b.pads.isLive(s) && b.pads.columns.holeSize[s] > 0 && !b.pads.columns.plated[s] }
        return (c.removed + c.changed).contains { unplated(old, $0) } || c.live.contains { unplated(new, $0) }
    }
}
