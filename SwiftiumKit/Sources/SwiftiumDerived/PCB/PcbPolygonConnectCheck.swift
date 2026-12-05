// The PolygonConnect kind (drc-planes U2): (Polygon Connect Style). A pad or via land whose centre lies in a
// live, unshelved, solid pour of its layer and net with saved poured copper is governed, per such pour, by the first rule whose
// scopes take the land and the pour in either order (`PcbPour.ConnectRule`: the pour engine's own reading and lookup). The saved
// copper alone is measured, never a repour: the land's outline grown by half the air gap is sampled for coverage by the pour's
// pieces (`covers`), so a fully covered contour is a Direct connection, covered runs are relief entries (each run's length its
// width) and none is no connection (clean under every style, not tested); the contour just inside the air gap fully covered means
// the void is too small. A Direct rule fails only on a relief-shaped connection (two or more entries, each at most twice the width).
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND word of PolygonConnect (ordinal 20).
    static let polygonConnectKinds = ["PolygonConnect"]

    public struct PolygonConnect: Sendable {
        public let rule: Int
        public let name: String
        let connect: PcbPour.ConnectRule
        public let reasons: [String]
    }

    /// Parses the PolygonConnect rules as `planeClearanceRules` parses PlaneClearance: priority order; a refused rule (no saved
    /// fields, `connectRefusal`, an invalid scope) shadows the rules below it, an unknown scope match makes the rule (and those
    /// below) partial. Hatched pours are not measured: every rule names their count.
    static func polygonConnectRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [PolygonConnect] {
        var shadow: String?, out: [PolygonConnect] = []
        let p = board.polygons
        let hatched = (0..<p.slotCount).count { s in
            guard p.isLive(s), let id = PolygonID(board.document, UInt32(s)), let row = p[id] else { return false }
            return PcbRuleCheck.signal(row.layer) && !row.isSplitPlane && !row.shelved && row.hatchStyle.lowercased() != "solid"
        }
        for i in ordered(rules, polygonConnectKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            if let bad = connectRefusal(rule) { refuse(bad); continue }
            let one = scope(rule.scope1), two = scope(rule.scope2)
            if let invalid = invalid(one, 1) ?? invalid(two, 2) { refuse(invalid); continue }
            let unknown = [unknown(one, 1, board), unknown(two, 2, board)].compactMap { $0 }
            why += unknown
            if !unknown.isEmpty, shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            if hatched > 0 { why.append("\(hatched) hatched polygons are not checked for Polygon Connect") }
            out.append(PolygonConnect(rule: i, name: rule.name, connect: PcbPour.ConnectRule(rule, scope: scope), reasons: why))
        }
        return out
    }

    /// Why rule `r` cannot be measured, per land kind (its prefixed keys, else the plain ones): a CONNECTSTYLE other than Relief,
    /// Direct or NoConnect (the pour refuses it too), an unreadable or negative width or gap, RELIEFENTRIES not a whole number of
    /// at least 1, or a Relief air gap at or under twice the margin (`PcbDrc.connectMargin`), which no contour can measure.
    static func connectRefusal(_ r: PcbRules.Rule) -> String? {
        for kind in [PcbCopper.Kind.smdPad, .thPad, .via] {
            func value(_ key: String) -> String? { PcbPour.ConnectRule.value(r, kind, key) }
            let style = value("CONNECTSTYLE")
            guard ["relief", "direct", "noconnect"].contains(style?.lowercased() ?? "relief") else { return "CONNECTSTYLE \(style ?? "") is not modelled" }
            for key in ["RELIEFCONDUCTORWIDTH", "AIRGAPWIDTH"] {
                if let text = value(key), (PcbRuleCheck.ticks(text) ?? -1) < 0 { return "\(key) is unreadable or negative" }
            }
            if let text = value("RELIEFENTRIES"), (Int(text) ?? 0) < 1 { return "RELIEFENTRIES \(text) is not a whole number of at least 1" }
            if (style?.lowercased() ?? "relief") == "relief", (PcbRuleCheck.ticks(value("AIRGAPWIDTH")) ?? 0) <= 2 * PcbDrc.connectMargin {
                return "AIRGAPWIDTH is too small to measure a relief"
            }
        }
        return nil
    }
}

extension PcbDrc {
    /// m: how far inside the air gap the void must reach (the pour engine's arc tolerance, 0.1 mil).
    static let connectMargin = 1_000.0
    /// The contour gap of a Direct or NoConnect rule saving no AIRGAPWIDTH (or 0), and the conductor width of a rule saving no
    /// RELIEFCONDUCTORWIDTH (or 0): 10 mil.
    static let connectDefault = 100_000.0
    /// How far outside the land the connection's kind is read (1 mil; half the gap when smaller).
    static let connectNear = 10_000.0
    /// The longest sample step along a contour (2 mil); a Relief rule's is at most half its conductor width.
    static let connectStep = 20_000.0
    /// The land kinds PolygonConnect governs.
    static let connectKinds: Set<PcbCopper.Kind> = [.smdPad, .thPad, .via]

    /// A pour PolygonConnect governs lands in: live, on a signal layer, not a split plane, not shelved, Solid, with a net.
    struct ConnectPour { let slot: UInt32, layer: PcbLayer, net: NetID, ring: [P64], lo: P64, hi: P64 }

    /// The governing pours of `board` (those in `only` when given: the others' outline rings are not built).
    static func connectPours(_ board: Board, only: Set<UInt32>? = nil) -> [ConnectPour] {
        let p = board.polygons
        return (0..<p.slotCount).compactMap { s -> ConnectPour? in
            guard only?.contains(UInt32(s)) ?? true, p.isLive(s), let id = PolygonID(board.document, UInt32(s)), let row = p[id], let net = row.net, PcbRuleCheck.signal(row.layer), !row.isSplitPlane,
                  !row.shelved, row.hatchStyle.lowercased() == "solid", Int(row.outline) < board.shapeOutlines.count else { return nil }
            let ring = PcbPour.outlineRing(Array(board.shapeOutlines[row.outline]), tol: connectMargin)
            guard ring.count >= 3 else { return nil }
            let (lo, hi) = PcbPour.bounds(ring)
            return ConnectPour(slot: UInt32(s), layer: row.layer, net: net, ring: ring, lo: lo, hi: hi)
        }
    }

    /// View indices of the live poured pieces of `pours` (live lands of kind Poly, not of `stale` refs), by polygon slot, among
    /// the view indices `among` (ascending) when given, else the whole view.
    func connectPieces(_ view: View, _ pours: [ConnectPour], stale: Set<PrimitiveRef>, among: [Int]? = nil) -> [UInt32: [Int]] {
        let slots = Set(pours.map(\.slot)), live = live  // a local: `live` in the `where` clause's autoclosure copied the state per land
        var out: [UInt32: [Int]] = [:]
        func take(_ i: Int) {
            guard view[i].kind == .poly, slots.contains(view[i].polygon), i >= view.base.count || live[i] && !stale.contains(view[i].ref) else { return }
            out[view[i].polygon, default: []].append(i)
        }
        if let among { among.forEach(take) } else { (0..<view.count).forEach(take) }
        return out
    }

    /// The land's centre: its box's middle.
    static func connectCenter(_ l: PcbCopper.Land) -> ScenePoint {
        let b = l.outline.bounds
        return ScenePoint(x: (b.minX + b.maxX) / 2, y: (b.minY + b.maxY) / 2)
    }

    /// Decides the pad and via lands among `candidates` (view indices) in every pour that governs them (only those in `only`
    /// when given), on `board`: `objectsTested` per (land, pour), a violation per failing pair (none when counting only;
    /// a waived one is kept, `PcbDrc.isWaived`). The pours' pieces are looked for among the view indices `among` when given (every piece near the candidates),
    /// else in the whole view. Returns the pairs tested (`WorkCount.drcPolygonConnect` of a full pass).
    @discardableResult func polygonConnect(_ candidates: some Sequence<Int>, _ view: View, stale: Set<PrimitiveRef>, in board: Board, only: Set<UInt32>? = nil,
                                           among: [Int]? = nil, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        let pours = Self.connectPours(board, only: only)
        guard !pours.isEmpty else { return 0 }
        // ponytail: PrimitiveRef carries the view index (PackedRTree's payload type), as the edge trees do.
        let pieces = connectPieces(view, pours, stale: stale, among: among).mapValues { m in PackedRTree(m.map { Self.box(view[$0].outline.bounds, grow: 0) }, m.map { PrimitiveRef(.tracks, UInt32($0)) }) }
        var tested = 0
        let nets = Set(pours.map(\.net))
        for (n, i) in candidates.enumerated() {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            // Read in place (`view[i]` borrowed) before the land is copied: most candidates are not pads or vias of a pour's net.
            guard Self.connectKinds.contains(view[i].kind), let net = view[i].net, nets.contains(net), !view[i].barrel, view[i].bars == nil else { continue }
            let l = view[i]
            let c = Self.connectCenter(l), p = P64(Int64(c.x.rounded()), Int64(c.y.rounded()))
            var o: PcbQueryEvaluator.Object??
            for pour in pours where pour.layer == l.layer && pour.net == net {
                guard let tree = pieces[pour.slot], p.x >= pour.lo.x, p.x <= pour.hi.x, p.y >= pour.lo.y, p.y <= pour.hi.y, PcbPour.contains([pour.ring], p) else { continue }
                if o == nil { o = object(l.ref) }
                guard let object = o ?? nil, let r = oracle.polygonConnects.first(where: { $0.connect.takes(object, pour: pour.slot) }) else { continue }
                let m = connectViolation(i, pour, r, view, pieces: tree, in: board, &pass)
                guard m.touching else { continue }
                tested += 1
                pass.counts.objectsTested[r.rule] += 1
                guard !pass.countsOnly, let found = m.found else { continue }
                pass.found.append(found)
            }
        }
        return tested
    }

    /// Land `i` in `pour` under rule `r`: whether pour copper touches it (only then is it tested) and its violation, nil when it
    /// meets the rule (the checks in the order of the feature doc).
    func connectViolation(_ i: Int, _ pour: ConnectPour, _ r: PcbRuleOracle.PolygonConnect, _ view: View, pieces: PackedRTree, in board: Board,
                          _ pass: inout Pass) -> (touching: Bool, found: (key: Violation.Key, violation: Violation)?) {
        let l = view[i]
        guard let style = r.connect.styles[l.kind], let id = PolygonID(board.document, pour.slot) else { return (false, nil) }
        let asked = style.style?.lowercased() ?? "relief", relief = asked == "relief"
        let g = relief || style.gap > 0 ? style.gap : Self.connectDefault, w = style.width > 0 ? style.width : Self.connectDefault
        let (hull, radius) = Self.connectHull(l.shapes)
        guard !hull.isEmpty else { return (false, nil) }
        let step = min(Self.connectStep, w / 2)
        // The connection's kind is read just outside the land (`connectNear`), where only copper poured onto it can be: other
        // objects' clearance cut-outs reach that close only below the pour's own clearance.
        let d0 = min(Self.connectNear, g / 2)
        // Every contour lies within the farthest one's box (the gap for Relief, half of it otherwise).
        let xs = hull.map(\.x), ys = hull.map(\.y), e = radius + (relief ? g : g / 2) + 1
        let box = SceneBounds(minX: xs.min()! - e, minY: ys.min()! - e, maxX: xs.max()! + e, maxY: ys.max()! + e)
        let centre = ScenePoint(x: xs.reduce(0, +) / Double(xs.count), y: ys.reduce(0, +) / Double(ys.count))  // inside the hull: every contour is convex around it
        let walk = connectWalk(pieces, box: box, anchor: Contour(hull, radius + d0).point(0), view, &pass)
        /// The coverage profile of the contour at distance `d` outside the land.
        func profile(_ d: Double) -> (direct: Bool, any: Bool, runs: [Double]) { connectProfile(Contour(hull, radius + d), centre: centre, step: step, walk, view, &pass) }
        let touch = profile(d0)
        // No pour copper touching the land: clean under every style (an unconnected land is Un-Routed Net's concern), not tested.
        guard touch.any else { return (false, nil) }
        var code: String?, measured = 0.0, required = 0.0
        /// The distance between `lo` (not fully covered) and `hi` (fully) at which the contour becomes fully covered.
        func gap(_ lo: Double, _ hi: Double) -> Double {
            var (lo, hi) = (lo, hi)
            while hi - lo > 10 { let m = (lo + hi) / 2; if profile(m).direct { hi = m } else { lo = m } }
            return hi
        }
        switch asked {
        case "noconnect": code = "connected"
        case "direct":
            // Relief-shaped only: at least two entries at half the gap, each at most twice the conductor width. A land the pour
            // reaches on one side, or on several with wide runs, is clean.
            if !touch.direct {
                let far = profile(g / 2)
                if far.runs.count >= 2, far.runs.allSatisfy({ $0 <= 2 * w }) { code = "relief" }
            }
        default:
            if touch.direct { code = "direct" } else {
                // Entries and their widths at half the air gap.
                let far = profile(g / 2)
                if far.direct { (code, measured, required) = ("gap", gap(d0, g / 2), g) }
                else if far.runs.count < style.entries { (code, measured, required) = ("entries", Double(far.runs.count), Double(style.entries)) }
                else if profile(g - Self.connectMargin).direct { (code, measured, required) = ("gap", gap(g / 2, g - Self.connectMargin), g) }
                else if let narrowest = far.runs.min(), narrowest < style.width - PcbRuleCheck.tolerance { (code, measured, required) = ("width", narrowest, style.width) }
            }
        }
        guard let code else { return (true, nil) }
        var key = Violation.Key(rule: r.rule, layer: l.layer, l.ref)
        key.polygon = pour.slot
        let b = l.outline.bounds
        return (true, (key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, l.ref), .polygon(id)], layer: l.layer, measured: measured,
                                      required: required, location: Self.connectCenter(l), bounds: b.grown(g), designator: code)))
    }

    /// The convex hull (counter-clockwise) of the land's shape cores and their largest sweep radius: the land grown by d is the
    /// hull's offset by radius + d (exact for a round, oval, rectangular, rounded or octagonal pad and a via).
    /// ponytail: a custom (concave) pad is taken as its hull; an arc core as its centre (no pad has one).
    static func connectHull(_ shapes: [Shape]) -> (hull: [ScenePoint], radius: Double) {
        var points: [ScenePoint] = []
        for s in shapes {
            switch s.core {
            case let .segment(a, b): points += [a, b].map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            case let .convex(p): points += p.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            case let .polygon(rings, _): points += rings.joined().map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            case let .arc(c, _, _, _): points.append(ScenePoint(x: Double(c.x), y: Double(c.y)))
            }
        }
        points.sort { ($0.x, $0.y) < ($1.x, $1.y) }
        func cross(_ o: ScenePoint, _ a: ScenePoint, _ b: ScenePoint) -> Double { (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        var lower: [ScenePoint] = [], upper: [ScenePoint] = []
        for p in points {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in points.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        let hull = points.count < 2 || points.first == points.last ? Array(points.prefix(1)) : Array(lower.dropLast() + upper.dropLast())
        return (hull, Double(shapes.map(\.radius).max() ?? 0))
    }

    /// A closed contour at distance r around a convex hull, by arc length: an arc round each vertex, a line along each edge.
    struct Contour {
        struct Part { var line: Bool, c: ScenePoint, r: Double, a0: Double, to: ScenePoint }
        var parts: [Part] = [], ends: [Double] = []
        var length: Double { ends.last ?? 0 }

        init(_ hull: [ScenePoint], _ r: Double) {
            func add(_ part: Part, _ length: Double) { parts.append(part); ends.append(length + (ends.last ?? 0)) }
            let n = hull.count
            guard n > 1 else {
                if let c = hull.first { add(Part(line: false, c: c, r: r, a0: 0, to: c), 2 * .pi * r) }
                return
            }
            // The outward normal's angle of the counter-clockwise edge a -> b.
            func normal(_ a: ScenePoint, _ b: ScenePoint) -> Double { atan2(-(b.x - a.x), b.y - a.y) }
            for k in 0..<n {
                let p = hull[(k + n - 1) % n], v = hull[k], q = hull[(k + 1) % n]
                let a0 = normal(p, v), a1 = normal(v, q)
                var sweep = (a1 - a0).truncatingRemainder(dividingBy: 2 * .pi)
                if sweep < 0 { sweep += 2 * .pi }
                add(Part(line: false, c: v, r: r, a0: a0, to: v), sweep * r)
                let o = ScenePoint(x: r * cos(a1), y: r * sin(a1))
                add(Part(line: true, c: ScenePoint(x: v.x + o.x, y: v.y + o.y), r: 0, a0: 0, to: ScenePoint(x: q.x + o.x, y: q.y + o.y)), hypot(q.x - v.x, q.y - v.y))
            }
        }

        /// The point at arc length `t` (any real: taken modulo the length).
        func point(_ t: Double) -> ScenePoint {
            let length = length
            var t = t.truncatingRemainder(dividingBy: length)
            if t < 0 { t += length }
            var k = 0
            while k < ends.count - 1, ends[k] <= t { k += 1 }
            let start = k > 0 ? ends[k - 1] : 0, part = parts[k], u = t - start
            if part.line {
                let f = ends[k] > start ? u / (ends[k] - start) : 0
                return ScenePoint(x: part.c.x + (part.to.x - part.c.x) * f, y: part.c.y + (part.to.y - part.c.y) * f)
            }
            let a = part.a0 + u / part.r
            return ScenePoint(x: part.c.x + part.r * cos(a), y: part.c.y + part.r * sin(a))
        }
    }

    /// Whether `p` lies in the copper of any of the pieces `near`: a filled area (`covers`) or within the sweep radius of an edge
    /// (a track piece; edges found by their tree).
    func connectCovers(_ p: ScenePoint, _ near: [Int], _ view: View, _ pass: inout Pass) -> Bool {
        for j in near {
            if covers(j, view[j].outline, p, view, &pass) { return true }
            let r = view[j].outline.radius
            guard r > 0, view[j].outline.bounds.overlaps(SceneBounds(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y), grow: 0) else { continue }
            var hit = false
            edgeTree(j, view, &pass).forEach(intersecting: Self.box(p, p, grow: r)) { e in
                guard !hit else { return }
                let (a, b) = view[j].outline.edges[Int(e.slot)], d = (x: b.x - a.x, y: b.y - a.y), len = d.x * d.x + d.y * d.y
                let t = len > 0 ? max(0, min(1, ((p.x - a.x) * d.x + (p.y - a.y) * d.y) / len)) : 0
                hit = hypot(p.x - a.x - t * d.x, p.y - a.y - t * d.y) <= r
            }
            if hit { return true }
        }
        return false
    }

    /// The pour pieces near one land, ready for contour walks: region pieces (filled rings, no sweep, even-odd) with their filled
    /// edges in the land's measuring box and their containment at `anchor` (one `covers` each, the only ray casts of the land);
    /// other pieces (swept tracks and arcs) are tested per point (`connectCovers`), kept only when their edges reach the box.
    struct ConnectWalk { var anchor: ScenePoint, inside: [Bool] = [], edges: [[(ScenePoint, ScenePoint)]] = [], swept: [Int] = [] }

    func connectWalk(_ pieces: PackedRTree, box: SceneBounds, anchor: ScenePoint, _ view: View, _ pass: inout Pass) -> ConnectWalk {
        var walk = ConnectWalk(anchor: anchor)
        pieces.forEach(intersecting: Self.box(box, grow: 0)) { ref in
            let j = Int(ref.slot), o = view[j].outline
            var edges: [(ScenePoint, ScenePoint)] = [], hit = false
            if o.radius == 0, !o.nonzero, !o.rings.isEmpty {
                edgeTree(j, view, &pass).forEach(intersecting: Self.box(box, grow: 0)) { e in if o.filled[Int(e.slot)] { edges.append(o.edges[Int(e.slot)]) } }
                walk.edges.append(edges)
                walk.inside.append(connectInside(j, o, anchor, view, &pass))
            } else {
                edgeTree(j, view, &pass).forEach(intersecting: Self.box(box, grow: o.radius)) { _ in hit = true }
                if hit || o.covers(anchor) { walk.swept.append(j) }
            }
        }
        return walk
    }

    /// `covers` for an even-odd area without sweep, the ray cast towards the nearest side of the outline's box (`covers` casts
    /// towards +x, across the whole pour: most of the stage on a board-wide plane).
    func connectInside(_ j: Int, _ o: PcbRuleCheck.Outline, _ p: ScenePoint, _ view: View, _ pass: inout Pass) -> Bool {
        let b = o.bounds
        guard p.x >= b.minX, p.x <= b.maxX, p.y >= b.minY, p.y <= b.maxY else { return false }
        guard o.edges.count > 64 else { return o.covers(p) }
        let d = [b.maxX - p.x, p.x - b.minX, b.maxY - p.y, p.y - b.minY], side = d.indices.min { d[$0] < d[$1] }!
        let to = [ScenePoint(x: b.maxX, y: p.y), ScenePoint(x: b.minX, y: p.y), ScenePoint(x: p.x, y: b.maxY), ScenePoint(x: p.x, y: b.minY)][side]
        var odd = false
        edgeTree(j, view, &pass).forEach(intersecting: Self.box(p, to, grow: 0)) { e in
            let k = Int(e.slot)
            guard o.filled[k] else { return }
            let (a, c) = o.edges[k]
            if side < 2 {
                guard (a.y > p.y) != (c.y > p.y) else { return }
                let x = (c.x - a.x) * (p.y - a.y) / (c.y - a.y) + a.x
                if side == 0 ? p.x < x : p.x > x { odd.toggle() }
            } else {
                guard (a.x > p.x) != (c.x > p.x) else { return }
                let y = (c.y - a.y) * (p.x - a.x) / (c.x - a.x) + a.y
                if side == 2 ? p.y < y : p.y > y { odd.toggle() }
            }
        }
        return odd
    }

    /// Whether segment pq crosses an odd number of `edges` (a point on a line counts on its non-positive side, alike on every
    /// chord, so the parity does not depend on the path).
    static func connectOdd(_ edges: [(ScenePoint, ScenePoint)], _ p: ScenePoint, _ q: ScenePoint) -> Bool {
        let (lx, hx, ly, hy) = (min(p.x, q.x), max(p.x, q.x), min(p.y, q.y), max(p.y, q.y))
        var odd = false
        for (a, b) in edges where max(a.x, b.x) >= lx && min(a.x, b.x) <= hx && max(a.y, b.y) >= ly && min(a.y, b.y) <= hy && connectCross(a, b, p, q) { odd.toggle() }
        return odd
    }

    /// Whether segments ab and pq cross (`connectOdd`'s side rule).
    static func connectCross(_ a: ScenePoint, _ b: ScenePoint, _ p: ScenePoint, _ q: ScenePoint) -> Bool {
        (SceneTriangulation.cross(a, b, p) > 0) != (SceneTriangulation.cross(a, b, q) > 0) && (SceneTriangulation.cross(p, q, a) > 0) != (SceneTriangulation.cross(p, q, b) > 0)
    }

    /// Contour `c` (inside the walk's box, convex around `centre`) sampled at most `step` apart: every sample covered (`direct`),
    /// any covered, and the covered runs' lengths, each end found by bisection along the contour to 5 ticks. A region piece's
    /// containment at a point is that at a known point flipped once per piece edge the chord between them crosses: from the anchor
    /// to the first sample (every edge), then sample to sample, where chord k (sample k to the next) stays in its angular sector
    /// about `centre`, so only the edges whose angular span meets that sector are tested (each edge once per sector it spans).
    /// Without any edge in the box the coverage is uniform: one sample decides.
    func connectProfile(_ c: Contour, centre o: ScenePoint, step: Double, _ walk: ConnectWalk, _ view: View, _ pass: inout Pass) -> (direct: Bool, any: Bool, runs: [Double]) {
        guard c.length > 0, !walk.inside.isEmpty || !walk.swept.isEmpty else { return (false, false, []) }
        let w = walk.edges.count, edges = walk.edges, swept = walk.swept
        let uniform = swept.isEmpty && edges.allSatisfy(\.isEmpty)
        let n = uniform ? 1 : max(8, Int((c.length / step).rounded(.up))), dt = c.length / Double(n)
        let pts = (0..<n).map { c.point(Double($0) * dt) }
        let a0 = atan2(pts[0].y - o.y, pts[0].x - o.x)
        /// The angle of p about the centre, counter-clockwise from sample 0, in [0, 2 pi).
        func angle(_ p: ScenePoint) -> Double {
            let a = (atan2(p.y - o.y, p.x - o.x) - a0).truncatingRemainder(dividingBy: 2 * .pi)
            return a < 0 ? a + 2 * .pi : a
        }
        let starts = pts.map(angle), sorted = zip(starts, starts.dropFirst()).allSatisfy { $0 <= $1 }
        // flip[k * w + j]: chord k crosses piece j's edges an odd number of times; near[k]: the edges (piece, index) spanning its sector.
        var flip = [Bool](repeating: false, count: n * w), near = [[(Int, Int)]](repeating: [], count: n)
        for j in 0..<w {
            for (e, (a, b)) in edges[j].enumerated() {
                var lo = angle(a), span = angle(b) - lo
                if span > .pi { span -= 2 * .pi } else if span < -.pi { span += 2 * .pi }
                if span < 0 { lo += span; span = -span; if lo < 0 { lo += 2 * .pi } }
                // An edge passing about the centre (or a contour not sorted by angle) meets every sector.
                let all = !sorted || span > .pi - 1e-6 || hypot(a.x - o.x, a.y - o.y) < 1 || hypot(b.x - o.x, b.y - o.y) < 1
                var (l, h) = (0, n)  // the first start above lo
                while l < h { let m = (l + h) / 2; if starts[m] > lo { h = m } else { l = m + 1 } }
                var i = all ? 0 : l - 2  // one sector of margin before the one holding lo
                for _ in 0..<n {
                    let m = (i % n + n) % n
                    if !all, starts[m] + 2 * .pi * Double(i < 0 ? -1 : i / n) > lo + span + 1e-9 { break }
                    near[m].append((j, e))
                    if Self.connectCross(a, b, pts[m], pts[(m + 1) % n]) { flip[m * w + j].toggle() }
                    i += 1
                }
            }
        }
        var ins = [Bool](repeating: false, count: n * w), s = [Bool](repeating: false, count: n)
        for j in 0..<w { ins[j] = walk.inside[j] != Self.connectOdd(edges[j], walk.anchor, pts[0]) }
        for k in 0..<n {
            if k > 0 { for j in 0..<w { ins[k * w + j] = ins[(k - 1) * w + j] != flip[(k - 1) * w + j] } }
            // Not `a || connectCovers(...)`: the autoclosure captures self, a copy of the whole state per call in Debug.
            s[k] = ins[k * w..<(k + 1) * w].contains(true)
            if !s[k], !swept.isEmpty { s[k] = connectCovers(pts[k], swept, view, &pass) }
        }
        if !s.contains(false) { return (true, true, []) }
        if !s.contains(true) { return (false, false, []) }
        var probe = [Bool](repeating: false, count: w)
        /// The arc length of the coverage change between sample k and the next (k any integer: taken modulo n for the sample).
        func edge(_ k: Int) -> Double {
            let m = (k % n + n) % n, left = s[m]
            var (a, b) = (Double(k) * dt, Double(k + 1) * dt)
            while b - a > 5 {
                let t = (a + b) / 2, q = c.point(t)
                for j in 0..<w { probe[j] = ins[m * w + j] }
                for (j, e) in near[m] where Self.connectCross(edges[j][e].0, edges[j][e].1, pts[m], q) { probe[j].toggle() }
                var on = probe.contains(true)
                if !on, !swept.isEmpty { on = connectCovers(q, swept, view, &pass) }
                if on == left { a = t } else { b = t }
            }
            return (a + b) / 2
        }
        var runs: [Double] = []
        for k in 0..<n where s[k] && !s[(k + n - 1) % n] {
            var e = k
            while s[(e + 1) % n] { e += 1 }
            runs.append(edge(e) - edge(k - 1))
        }
        return (false, true, runs)
    }

    /// The PolygonConnect full pass over every stored land (`WorkCount.drcPolygonConnect`: the (land, pour) pairs measured).
    mutating func fullPolygonConnect() {
        guard !oracle.polygonConnects.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let view = View(base: lands, extra: [], baseAdmitted: admitted, extraAdmitted: [], stride: stride), evaluator = evaluator
        WorkCount.record(.drcPolygonConnect, board.document, count: polygonConnect(lands.indices.filter { live[$0] }, view, stale: [], in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, view)
    }

    /// `advanced`'s hook, on the advanced state (lands stored, stale ones dropped): the pairs of the stale refs' lands and of the
    /// pours whose pieces changed are uncounted as `old` counted them, those pours' violations dropped, and the fresh refs' lands
    /// and every land of those pours decided again.
    mutating func advancePolygonConnect(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, from old: PcbDrc) {
        guard !oracle.polygonConnects.isEmpty else { return }
        let touched = Set(Self.pieceChanges(stale: stale, in: old.board, fresh: fresh, in: board).keys)
        let barrels = stale.union(fresh).contains { $0.kind == .pads || $0.kind == .vias }
        guard barrels || !touched.isEmpty else { return }
        func rows(_ b: Board) -> (PrimitiveRef) -> PcbQueryEvaluator.Object? {
            { [evaluator] ref in BoardDelta.row(ref.kind, Int(ref.slot), in: b).map { evaluator.object($0, as: ref) } }
        }
        func run(_ s: PcbDrc, _ refs: Set<PrimitiveRef>, _ pass: inout Pass) -> View {
            let view = View(base: s.lands, extra: [], baseAdmitted: s.admitted, extraAdmitted: [], stride: s.stride), live = s.lands.indices.filter { s.live[$0] }
            if barrels { s.polygonConnect(live.filter { refs.contains(s.lands[$0].ref) }, view, stale: [], in: s.board, object: rows(s.board), &pass) }
            if !touched.isEmpty { s.polygonConnect(live.filter { !refs.contains(s.lands[$0].ref) }, view, stale: [], in: s.board, only: touched, object: rows(s.board), &pass) }
            return view
        }
        var before = Pass(rules: rules.count)
        before.countsOnly = true
        _ = run(old, stale, &before)
        counts.add(before.counts, sign: -1)
        let mine = Set(oracle.polygonConnects.map(\.rule))
        order.removeAll { k in
            guard mine.contains(k.rule), let p = k.polygon, touched.contains(p) else { return false }
            violations.removeValue(forKey: k)
            return true
        }
        var after = Pass(rules: rules.count)
        let view = run(self, fresh, &after)
        absorb(after, view)
    }

    /// `preview`'s hook: the violations of the delta's pad and via lands (`view.extra`) and of every land of the pours whose pieces
    /// the delta changes, on `fork`, less those equal to a committed one (a pour's unchanged lands). The pours the delta edits
    /// (`BoardDelta.editedPolygons`: a reshaped, moved or removed polygon) are left out, as the live check leaves a stale pour's markers: unpoured
    /// until their repour, as their pieces go with the edit; their lands are decided on commit (a polygon row change rebuilds
    /// the state). So a drag of a pour's outline reports fewer violations than its commit, and does work bounded by the delta: the
    /// delta's lands are decided against the pours of their layers and nets with the pieces near them (`index`, the committed
    /// version's, within the largest measuring reach). `WorkCount.drcConnectPours`: the pours whose every land is decided again.
    func previewPolygonConnect(_ delta: BoardDelta, stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, _ view: View, in fork: Board, index: SpatialIndex,
                               object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard !oracle.polygonConnects.isEmpty else { return }
        let touched = Set(Self.pieceChanges(stale: stale, in: board, fresh: fresh, in: fork).keys).subtracting(delta.editedPolygons)
        let lands = (view.base.count..<view.count).filter { Self.connectKinds.contains(view[$0].kind) && view[$0].net != nil }
        guard !touched.isEmpty || !lands.isEmpty else { return }
        var sub = Pass(rules: rules.count)
        if !lands.isEmpty {
            // The pours of the lands' layers and nets, and the pieces within the farthest contour any rule measures.
            let layers = Set(lands.map { view[$0].layer }), nets = Set(lands.compactMap { view[$0].net }), p = fork.polygons
            let pours = Set((0..<p.slotCount).compactMap { s -> UInt32? in
                guard p.isLive(s), let id = PolygonID(fork.document, UInt32(s)), let row = p[id], layers.contains(row.layer), let net = row.net, nets.contains(net) else { return nil }
                return UInt32(s)
            })
            if !pours.isEmpty {
                let reach = max(Self.connectDefault, oracle.polygonConnects.flatMap { $0.connect.styles.values.map(\.gap) }.max() ?? 0) + Self.connectMargin
                var near = Set((view.base.count..<view.count).filter { view[$0].kind == .poly })
                for i in lands {
                    index.forEachCopper(on: view[i].layer, intersecting: Self.box(view[i].outline.bounds, grow: reach)) { ref in near.formUnion(landsOf[ref] ?? []) }
                }
                polygonConnect(lands, view, stale: stale, in: fork, only: pours, among: near.sorted(), object: object, &sub)
            }
        }
        if !touched.isEmpty {
            // ponytail: a piece edited alone (not its polygon) decides its pour's every land per preview; rare, counted.
            WorkCount.record(.drcConnectPours, board.document, count: touched.count)
            polygonConnect(view.base.indices.filter { live[$0] && !stale.contains(view[$0].ref) }, view, stale: stale, in: fork, only: touched, object: object, &sub)
        }
        pass.found += sub.found.filter { violations[$0.key] != $0.violation }
    }
}

private extension SceneBounds {
    func grown(_ d: Double) -> SceneBounds { SceneBounds(minX: minX - d, minY: minY - d, maxX: maxX + d, maxY: maxY + d) }
}
