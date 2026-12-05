// The unary SMD kinds (B3 rules U1): ViasUnderSMD and SMDToCorner.
// Every live SMD pad (no hole, on a signal layer, not keep-out, drawn) is governed, per kind, by the first enabled rule by priority
// whose scope 1 matches it. ViasUnderSMD: unless ALLOWED, each via whose land on the pad's layer overlaps the pad's copper is one
// violation. SMDToCorner: the first corner of each track chain leaving the pad must lie DISTANCE or more from the pad centre.
// A pad's decision reads only its row, the vias over it and its net's tracks, arcs and vias at its chain's vertices on its layer,
// so `advanced` and `preview` re-decide only the SMD pads a delta can touch (`smdTouched`).
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of the SMD kinds (ordinals 17 and 23).
    static let smdKinds = ["ViasUnderSMD", "SMDToCorner"]

    public struct SmdRule: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// ViasUnderSMD: ALLOWED (absent: FALSE, Guess). SMDToCorner: DISTANCE in ticks.
        public let allowed: Bool, distance: Double
        public let reasons: [String]
    }

    /// Parses the ViasUnderSMD and SMDToCorner rules as `routingViaRules` parses RoutingVias, each kind on its own: priority order,
    /// a refused rule (no saved fields, an unreadable ALLOWED, a missing, unreadable or negative DISTANCE, an invalid scope) shadows
    /// the rules of its kind below it with a reason; unknown pad matches make the rule (and those below) partial.
    static func smdRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> (vias: [SmdRule], corners: [SmdRule]) {
        func parse(_ kind: String, _ read: (PcbRules.Rule) -> Swift.Result<(Bool, Double), Refusal>) -> [SmdRule] {
            var shadow: String?, out: [SmdRule] = []
            for i in ordered(rules, kind) {
                let rule = rules[i]
                var why = shadow.map { [$0] } ?? []
                func refuse(_ reason: String) {
                    refused[i] = reason
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
                }
                guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
                let value: (Bool, Double)
                switch read(rule) {
                case .success(let v): value = v
                case .failure(let r): refuse(r.reason); continue
                }
                let one = scope(rule.scope1)
                if let invalid = invalid(one, 1) { refuse(invalid); continue }
                if let unknown = unknown(one, 1, board), one.unknownCount(of: [.pads]) > 0 {
                    why.append(unknown)
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
                }
                out.append(SmdRule(rule: i, name: rule.name, scope: one, allowed: value.0, distance: value.1, reasons: why))
            }
            return out
        }
        let vias = parse("ViasUnderSMD") { rule in
            switch PcbRuleCheck.value(rule, "ALLOWED")?.uppercased() {
            case nil, "FALSE": .success((false, 0))
            case "TRUE": .success((true, 0))
            case let other?: .failure(Refusal(reason: "ALLOWED \(other) is unreadable"))
            }
        }
        // a raw tick count, no unit suffix (78740 = 7.874 mil).
        let corners = parse("SMDToCorner") { rule in
            guard let text = PcbRuleCheck.value(rule, "DISTANCE"), let ticks = Int64(text.trimmingCharacters(in: .whitespaces)), ticks >= 0 else {
                return .failure(Refusal(reason: "DISTANCE is missing, unreadable or negative"))
            }
            return .success((false, Double(ticks)))
        }
        return (vias, corners)
    }
}

extension PcbDrc {
    /// The tracks and arcs filed on a layer and every via near a box (callers read the rows on their board and filter exactly; a ref
    /// may come twice; a near-search may return more).
    typealias Near = (BoundingBox, PcbLayer, (PrimitiveRef) -> Void) -> Void

    /// An SMD pad as both kinds read it: its layer, its centre (the row's position), its copper on that layer for the kernel.
    struct SmdPad { let layer: PcbLayer, center: P64, shapes: [Shape], bounds: SceneBounds }

    var checksSmd: Bool { !oracle.smdVias.isEmpty || !oracle.smdCorners.isEmpty }

    /// Nil for anything but a live SMD pad (no hole, a signal layer, not keep-out) the scene draws on its layer.
    static func smdPad(_ ref: PrimitiveRef, in board: Board) -> SmdPad? {
        let s = Int(ref.slot)
        guard ref.kind == .pads, s < board.pads.slotCount, board.pads.isLive(s), board.pads.columns.holeSize[s] == 0, case let layer = board.pads.header.layer[s],
              PcbRuleCheck.signal(layer), !PcbRuleCheck.isKeepout(board, ref), let geometry = PcbCopper.rowGeometry(ref, on: layer, of: board),
              let outline = PcbRuleCheck.Outline(geometry) else { return nil }
        return SmdPad(layer: layer, center: P64(board.pads.columns.x[s], board.pads.columns.y[s]), shapes: PcbCopper.shapes(geometry, outline), bounds: outline.bounds)
    }

    /// "U1-3" (a free pad: "Free-3"), as the query `Name` reads a pad.
    static func padName(_ ref: PrimitiveRef, in board: Board) -> String {
        let s = Int(ref.slot), c = board.pads.header.component[s]
        return (c != .max && board.components.isLive(Int(c)) ? board.components.columns.designator[Int(c)] : "Free") + "-" + board.pads.columns.designator[s]
    }

    /// Touching included; the kernel's uncertain band decided by the closest distance.
    static func overlaps(_ a: Shape, _ b: Shape) -> Bool {
        switch SwiftiumGeometry.relation(a, b, need: 1) {
        case .overlap: true
        case .uncertain: SwiftiumGeometry.closest(a, b).distance <= 0
        default: false
        }
    }

    /// The SMD kinds' check of `pads` on `board` (`object`: the row as scopes see it; `near`: tracks, arcs and vias around a box).
    /// `count`: add each governed pad to its rule's objects tested. Returns the SMD pads read (`WorkCount.drcSmd` of a full pass).
    @discardableResult func smd(_ pads: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, near: Near,
                                count: Bool = true, _ pass: inout Pass) -> Int {
        guard checksSmd else { return 0 }
        var read = 0
        for (n, ref) in pads.enumerated() where ref.kind == .pads {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let pad = Self.smdPad(ref, in: board), let o = object(ref) else { continue }
            read += 1
            let vias = oracle.smdVias.first { $0.scope.matches(o, itself: true) == true }
            let corner = oracle.smdCorners.first { $0.scope.matches(o, itself: true) == true }
            if count {
                if let vias { pass.counts.objectsTested[vias.rule] += 1 }
                if let corner { pass.counts.objectsTested[corner.rule] += 1 }
            }
            guard !pass.countsOnly else { continue }
            if let vias, !vias.allowed { viasUnder(ref, pad, vias, in: board, near: near, &pass) }
            if let corner { corners(ref, pad, corner, in: board, near: near, &pass) }
        }
        return read
    }

    /// ViasUnderSMD: one violation per via whose land on the pad's layer overlaps the pad (keyed by both, the pad listed first),
    /// at the via centre. A via without a hole, a keep-out via or one with no land there (span, removed land) is not one.
    func viasUnder(_ ref: PrimitiveRef, _ pad: SmdPad, _ r: PcbRuleOracle.SmdRule, in board: Board, near: Near, _ pass: inout Pass) {
        let copper = board.copperLayers
        var found = Set<PrimitiveRef>()
        near(Self.box(pad.bounds, grow: 0), pad.layer) { if $0.kind == .vias { found.insert($0) } }
        for via in found.sorted() {
            guard !PcbRuleCheck.isKeepout(board, via), let hole = Hole(via, in: board, copper: copper), let land = hole.lands.first(where: { $0.layer == pad.layer }) else { continue }
            let c = P64(Int64(land.center.x.rounded()), Int64(land.center.y.rounded())), disc = Shape(.segment(c, c), radius: Int64((land.size.x / 2).rounded()))
            guard pad.shapes.contains(where: { Self.overlaps($0, disc) }) else { continue }
            var frame = pad.bounds
            frame.include(hole.bounds)
            let key = Violation.Key(rule: r.rule, layer: pad.layer, ref, via)
            pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref), .primitive(board.document, via)], layer: pad.layer,
                                              measured: 0, required: 0, location: hole.center, bounds: frame, designator: Self.padName(ref, in: board))))
        }
    }

    /// SMDToCorner (Guess): each live routed track of the pad's net on its layer (not keep-out, not a pour piece) with exactly one
    /// end inside the pad's copper starts a chain at its other end; a collinear continuation at an exactly shared endpoint keeps
    /// walking; the first vertex where an arc of the net ends, three or more tracks meet or the direction changes is the corner.
    /// A chain that ends, loops, or meets a via of the net centred on a vertex (it leaves the layer) is clean. Measured from the
    /// pad's row position; one violation per (pad, first track) below DISTANCE less the tolerance, at the corner.
    /// ponytail: exact tick equality at endpoints; a T-junction in the middle of a track is not a corner, nor an arc end a tick off.
    func corners(_ ref: PrimitiveRef, _ pad: SmdPad, _ r: PcbRuleOracle.SmdRule, in board: Board, near: Near, _ pass: inout Pass) {
        let net = board.pads.header.net[Int(ref.slot)], layer = pad.layer, copper = board.copperLayers, position = copper.firstIndex(of: layer)
        let t = board.tracks, a = board.arcs, v = board.vias
        func routed(_ h: HeaderColumns, _ s: Int) -> Bool { Self.routed(h, s, layer: layer, net: net) }
        func track(_ s: Int) -> Bool { s < t.slotCount && t.isLive(s) && routed(t.header, s) }
        func ends(_ s: Int) -> (P64, P64) { Self.ends(board, s) }
        /// What meets `p` on the pad's layer besides track `from`: the routed tracks ending there, an arc of the net ending there,
        /// a via of the net centred there that crosses the layer.
        func meeting(_ p: P64, except from: Int) -> (tracks: Set<Int>, arc: Bool, via: Bool) {
            var tracks = Set<Int>(), arc = false, via = false
            near(Self.box(p), layer) { o in
                let s = Int(o.slot)
                switch o.kind {
                case .tracks where s != from && track(s): let (x, y) = ends(s); if x == p || y == p { tracks.insert(s) }
                case .arcs where s < a.slotCount && a.isLive(s) && routed(a.header, s): if Self.arcEnds(board, s).contains(p) { arc = true }
                case .vias where s < v.slotCount && v.isLive(s) && v.header.net[s] == net && v.columns.x[s] == p.x && v.columns.y[s] == p.y:
                    if let position, Hole(o, in: board, copper: copper)?.span?.contains(position) == true { via = true }
                default: break
                }
            }
            return (tracks, arc, via)
        }
        func inside(_ p: P64) -> Bool { pad.shapes.contains { Self.overlaps($0, Shape(.segment(p, p))) } }
        var starts = Set<Int>()
        near(Self.box(pad.bounds, grow: 0), layer) { if $0.kind == .tracks, track(Int($0.slot)) { starts.insert(Int($0.slot)) } }
        for first in starts.sorted() {
            let (p, q) = ends(first), (inP, inQ) = (inside(p), inside(q))
            guard inP != inQ else { continue }
            var (previous, current, along) = inP ? (p, q, first) : (q, p, first)
            var corner: P64?, seen: Set<Int> = [first]
            while true {
                let m = meeting(current, except: along)
                if m.via { break }
                if m.arc || m.tracks.count >= 2 { corner = current; break }
                guard let next = m.tracks.first, seen.insert(next).inserted else { break }
                let (x, y) = ends(next), far = x == current ? y : x
                let (d1, d2) = (current &- previous, far &- current)
                let cross = Int128(d1.x) * Int128(d2.y) - Int128(d1.y) * Int128(d2.x), dot = Int128(d1.x) * Int128(d2.x) + Int128(d1.y) * Int128(d2.y)
                guard cross == 0, dot > 0 else { corner = current; break }
                (previous, current, along) = (current, far, next)
            }
            let start = PrimitiveRef(.tracks, UInt32(first))
            guard let corner, case let (dx, dy) = (Double(corner.x - pad.center.x), Double(corner.y - pad.center.y)), case let measured = (dx * dx + dy * dy).squareRoot(),
                  measured < r.distance - PcbRuleCheck.tolerance else { continue }
            let at = ScenePoint(x: Double(corner.x), y: Double(corner.y))
            var frame = pad.bounds
            frame.include(at)
            let key = Violation.Key(rule: r.rule, layer: layer, ref, start)
            pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref), .primitive(board.document, start)], layer: layer,
                                              measured: measured, required: r.distance, location: at, bounds: frame, designator: Self.padName(ref, in: board),
                                              closest: measured > 0 ? Violation.Closest(ScenePoint(x: Double(pad.center.x), y: Double(pad.center.y)), at) : nil)))
        }
    }

    /// The SMD kinds' full pass over every pad, the tracks, arcs and vias packed once for the near-search (`WorkCount.drcSmd`: the
    /// SMD pads read; advances do not count). Nothing without such a rule.
    mutating func fullSmd() {
        guard checksSmd else { return }
        var pass = Pass(rules: rules.count), boxes: [BoundingBox] = [], refs: [PrimitiveRef] = []
        let board = board, evaluator = evaluator
        for kind in [PrimitiveKind.tracks, .arcs, .vias] {
            let table = board.table(kind), bounds = PrimitiveBounds.reader(kind, of: board)
            for s in 0..<table.slotCount where table.isLive(s) { boxes.append(bounds(s)); refs.append(PrimitiveRef(kind, UInt32(s))) }
        }
        let tree = PackedRTree(boxes, refs), pads = (0..<board.pads.slotCount).filter { board.pads.isLive($0) }.map { PrimitiveRef(.pads, UInt32($0)) }
        WorkCount.record(.drcSmd, board.document, count: smd(pads, in: board, object: { evaluator.object($0) }, near: { box, _, body in tree.forEach(intersecting: box, body) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// The live near-search: `index` on the layer, every via it files near the box, then `extra` (a preview's refs the committed
    /// index does not place yet).
    static func nearby(_ index: SpatialIndex, plus extra: [PrimitiveRef] = []) -> Near {
        { box, layer, body in
            index.forEach(on: layer, intersecting: box) { if $0.kind == .tracks || $0.kind == .arcs || $0.kind == .vias { body($0) } }
            index.forEachMasked(intersecting: box) { if $0.kind == .vias { body($0) } }
            extra.forEach(body)
        }
    }

    /// An SMDToCorner object (the caller checks liveness): a row of `net` on `layer`, not keep-out, not a pour piece.
    static func routed(_ h: HeaderColumns, _ s: Int, layer: PcbLayer, net: UInt32) -> Bool {
        h.layer[s] == layer && h.net[s] == net && h.polygon[s] == .max && h.flags[s] & 0x0200 == 0
    }
    static func ends(_ board: Board, _ s: Int) -> (P64, P64) {
        let c = board.tracks.columns
        return (P64(c.startX[s], c.startY[s]), P64(c.endX[s], c.endY[s]))
    }
    static func arcEnds(_ board: Board, _ s: Int) -> [P64] {
        let c = board.arcs.columns, r = Double(c.radius[s])
        return [c.startAngle[s], c.endAngle[s]].map { d in
            P64(Int64((Double(c.centerX[s]) + r * cos(d * .pi / 180)).rounded()), Int64((Double(c.centerY[s]) + r * sin(d * .pi / 180)).rounded()))
        }
    }
    static func box(_ p: P64) -> BoundingBox { BoundingBox(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y) }

    /// The SMD pads `index` files on `layer` (net `net`) whose SMDToCorner chain on `board` can reach `p`: from `p`, back along the
    /// routed tracks ending there (those `index` files plus `extra`) through every vertex where exactly two meet in line (a chain
    /// goes on only there), the pads filed at each vertex reached. A superset: a vertex with an arc end or a via is walked through.
    static func chainPads(to p: P64, layer: PcbLayer, net: UInt32, on board: Board, index: SpatialIndex, extra: Set<PrimitiveRef>, into pads: inout Set<PrimitiveRef>) {
        let t = board.tracks
        func meeting(_ v: P64) -> [P64] {
            var far: [Int: P64] = [:]
            func visit(_ ref: PrimitiveRef) {
                let s = Int(ref.slot)
                guard ref.kind == .tracks, s < t.slotCount, t.isLive(s), routed(t.header, s, layer: layer, net: net) else { return }
                let (a, b) = ends(board, s)
                if a == v { far[s] = b } else if b == v { far[s] = a }
            }
            index.forEach(on: layer, intersecting: box(v), visit)
            extra.forEach(visit)
            return Array(far.values)
        }
        var todo = [p], seen: Set<P64> = [p]
        while let v = todo.popLast() {
            index.forEach(on: layer, intersecting: box(v)) { r in
                let s = Int(r.slot)
                if r.kind == .pads, s < board.pads.slotCount, board.pads.header.net[s] == net { pads.insert(r) }
            }
            let next = meeting(v)
            if v != p {
                guard next.count == 2, case let (d1, d2) = (v &- next[0], next[1] &- v),
                      Int128(d1.x) * Int128(d2.y) == Int128(d1.y) * Int128(d2.x), Int128(d1.x) * Int128(d2.x) + Int128(d1.y) * Int128(d2.y) > 0 else { continue }
            }
            for w in next where seen.insert(w).inserted { todo.append(w) }
        }
    }

    /// The SMD pads whose decision a delta can change (`stale` rows of `old`, `fresh` rows of `new`, `index` filing `new`'s
    /// unchanged pads): its own pads; under a ViasUnderSMD rule the pads `index` files over its vias' old and new copper; under an
    /// SMDToCorner rule the pads whose chain can reach an end of its tracks and arcs or the centre of its vias, old or new
    /// (`chainPads`, each walked on its own board: a decision reads only the tracks, arcs and vias at its chain's vertices).
    func smdTouched(stale: Set<PrimitiveRef>, in old: Board, fresh: Set<PrimitiveRef>, in new: Board, index: SpatialIndex) -> [PrimitiveRef] {
        guard checksSmd else { return [] }
        var pads = Set<PrimitiveRef>()
        let layers = index.layers, corners = !oracle.smdCorners.isEmpty
        for (refs, board) in [(stale, old), (fresh, new)] {
            let copper = board.copperLayers
            func chain(_ p: P64, _ layer: PcbLayer, _ net: UInt32) { Self.chainPads(to: p, layer: layer, net: net, on: board, index: index, extra: refs, into: &pads) }
            for ref in refs {
                let table = board.table(ref.kind), s = Int(ref.slot)
                guard s < table.slotCount, table.isLive(s) else { continue }
                let net = table.header.net[s]
                switch ref.kind {
                case .pads: pads.insert(ref)
                case .tracks where corners: let (a, b) = Self.ends(board, s); chain(a, table.header.layer[s], net); chain(b, table.header.layer[s], net)
                case .arcs where corners: for p in Self.arcEnds(board, s) { chain(p, table.header.layer[s], net) }
                case .vias:
                    let hole = Hole(ref, in: board, copper: copper), c = P64(board.vias.columns.x[s], board.vias.columns.y[s])
                    if corners, let span = hole?.span { for i in span where i < copper.count { chain(c, copper[i], net) } }
                    guard !oracle.smdVias.isEmpty, let hole else { continue }
                    let box = Self.box(hole.bounds, grow: 0)
                    for layer in layers { index.forEach(on: layer, intersecting: box) { if $0.kind == .pads { pads.insert($0) } } }
                default: break
                }
            }
        }
        return pads.sorted()
    }

    /// `advanced`'s SMD part, before its absorb: the touched pads lose their SMD violations and are decided again on this state's
    /// (new) board; only the fresh ones count (`counted` took the stale ones away).
    mutating func advanceSmd(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, from old: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard checksSmd, let index else { return }
        let pads = smdTouched(stale: stale, in: old, fresh: fresh, in: board, index: index)
        guard !pads.isEmpty else { return }
        let touched = Set(pads), checked = Set((oracle.smdVias + oracle.smdCorners).map(\.rule))
        order.removeAll { key in
            guard checked.contains(key.rule), touched.contains(key.a) || key.b.map(touched.contains) == true else { return false }
            violations.removeValue(forKey: key)
            return true
        }
        let near = Self.nearby(index), board = board
        smd(pads.filter(fresh.contains), in: board, object: object, near: near, &pass)
        smd(pads.filter { !fresh.contains($0) }, in: board, object: object, near: near, count: false, &pass)
    }

    /// `preview`'s SMD part: the touched pads decided on `fork` against `index` (the committed one) and the delta's fresh refs.
    func previewSmd(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, in fork: Board, index: SpatialIndex, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard checksSmd else { return }
        let pads = smdTouched(stale: stale, in: board, fresh: fresh, in: fork, index: index)
        smd(pads, in: fork, object: object, near: Self.nearby(index, plus: fresh.sorted()), count: false, &pass)
    }
}
