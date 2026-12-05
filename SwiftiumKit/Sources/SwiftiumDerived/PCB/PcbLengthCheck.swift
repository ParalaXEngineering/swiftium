// The net length kinds (B3 drc-lengths). A1, Length:, unary on nets. A live net with at least one
// routed track or arc is governed by the first enabled rule by priority whose scope 1 matches the net (`Scope.matches(net:)`);
// it breaks the rule when its routed length is below MINLIMIT (absent: 0) or above MAXLIMIT (absent: no maximum). The routed
// length is the sum over the net's live routed rows (`NetRoute`): track centre lines and arcs (radius x sweep) on signal layers,
// and each via's span through the layer stack (`viaSpan`); pour pieces, keep-outs, teardrops and pads add nothing. A net of exactly two pads
// whose rows join them is measured along its shortest pad-to-pad path instead (`routeMeasure`). The full pass buckets the
// routed rows by net once and keeps them in the state (`PcbDrc.netRoutes`, also what the matched-length and pair kinds read), so
// `advanced` and `preview` move only their changed rows and re-decide only those rows' nets.
// A2, MatchedLengths:, unary on nets, highest priority wins (owner decision 2026-11-26, not's
// every-rule exception). A rule's group is the routed nets whose first matching rule by priority it is (groups are disjoint);
// its members are the other nets (CHECKOTHERS) and the saved differential pairs of the group as one member each, of their longer net's length (CHECKDIFFPAIRVSDIFFPAIR); a member shorter than the target
// (the longest member, or the TARGETSOURCENAME net) by more than TOLERANCE breaks it, and so does, with CHECKNETSINDIFFPAIR, a
// pair's shorter net farther than TOLERANCE from its partner. The state keeps each group (`PcbDrc.matchedGroups`): an advance or
// preview re-decides only the groups holding a net whose route moved, each whole.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of Length (`MaxMinLength`: the legacy alias).
    static let lengthKinds = ["Length", "MaxMinLength"]

    public struct NetLength: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// Ticks: MINLIMIT (absent: 0) and MAXLIMIT (absent: nil, no maximum); with `delay` picoseconds: MINDELAY and MAXDELAY.
        public let low: Double, high: Double?
        /// USEDELAYUNITS: the net's propagation delay (`PcbDrc.layerDelays`) is checked, not its length.
        public let delay: Bool
        public let reasons: [String]
    }

    /// Parses the Length rules as `routingViaRules` parses RoutingVias: priority order; a refused rule (no saved fields, an
    /// unreadable or negative limit, the minimum above the maximum, an invalid scope) shadows the rules below it with a reason;
    /// a partial scope (xSignal keywords among them) makes the rule and those below partial. USEDELAYUNITS reads MINDELAY and
    /// MAXDELAY (picoseconds as plain reals, as DELAYTOLERANCE: Likely) in place of MINLIMIT and MAXLIMIT.
    static func lengthRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [NetLength] {
        var shadow: String?, out: [NetLength] = []
        for i in ordered(rules, lengthKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let delay = PcbRuleCheck.flag(rule, "USEDELAYUNITS"), keys = delay ? ["MINDELAY", "MAXDELAY"] : ["MINLIMIT", "MAXLIMIT"]
            var limits: [Double?] = [], bad: String?
            for key in keys {
                guard let text = PcbRuleCheck.value(rule, key) else { limits.append(nil); continue }
                guard let v = delay ? Double(text.trimmingCharacters(in: .whitespaces)) : PcbRuleCheck.ticks(text), v >= 0 else { bad = "\(key) is unreadable or negative"; break }
                limits.append(v)
            }
            if bad == nil, let low = limits[0], let high = limits[1], low > high { bad = "\(keys[0]) is above \(keys[1])" }
            if let bad { refuse(bad); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(NetLength(rule: i, name: rule.name, scope: one, low: limits[0] ?? 0, high: limits[1], delay: delay, reasons: why))
        }
        return out
    }

    /// The RULEKIND word of MatchedLengths (names no legacy alias).
    static let matchedLengthKinds = ["MatchedLengths"]

    public struct MatchedLength: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// Ticks: TOLERANCE (absent: 1000 mil's default); with `delay` picoseconds: DELAYTOLERANCE (absent: 1).
        public let tolerance: Double
        /// USEDELAYUNITS: the members' propagation delays are compared, not their lengths.
        public let delay: Bool
        /// CHECKOTHERS (absent TRUE), CHECKDIFFPAIRVSDIFFPAIR (absent TRUE), CHECKNETSINDIFFPAIR (absent FALSE).
        let others: Bool, pairs: Bool, withinPairs: Bool
        /// CHECKXSIGNALS (absent FALSE): the group comparison runs over the scope's xSignals, never over nets (Likely, Altium
        /// 26.1.1: LimeSDR's six net-class rules save it with CHECKOTHERS and report 0 where the nets spread up to 78 mil
        /// beyond the tolerance, the board saving no xSignal; DM3370's XSIG-IMU, the same flags, reports its xSignals).
        let xSignals: Bool
        /// TARGETSOURCENAME, nil when absent or empty.
        let target: String?
        public let reasons: [String]
    }

    /// Parses the MatchedLengths rules as `parseRules` does (highest priority wins, owner decision 2026-11-26): a refused rule (no
    /// saved fields, a flag neither TRUE nor FALSE, an unreadable or negative TOLERANCE or DELAYTOLERANCE, an invalid scope)
    /// shadows the rules below it with a reason; a partial scope (xSignal keywords among them) makes the rule and those below
    /// partial; partly unreadable pairs make each rule partial. USEDELAYUNITS reads DELAYTOLERANCE (picoseconds: Confirmed, the
    /// DM3370 report names `Delay Tolerance=20ps` for a saved 20.000000) in place of TOLERANCE.
    static func matchedLengthRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [MatchedLength] {
        let pairs = board.classes.pairsIncomplete ? ["differential pairs are partly unreadable: nets of unread pairs are matched as other nets"] : []
        let n = board.classes.xSignals.count
        // ponytail: any saved xSignal leaves an xSignal group partial (which xSignals a net scope holds is not decided).
        let xSignals = n == 0 ? [] : ["the group compares xSignals (CHECKXSIGNALS) and the board saves \(n): xSignal (pin-to-pin) lengths are not computed, the group is not compared"]
        return parseRules(matchedLengthKinds, binary: false, board, rules, scope: scope, refused: &refused) { rule -> Swift.Result<(Double, String?), Refusal> in
            let flags = ["USEDELAYUNITS", "CHECKNETSINDIFFPAIR", "CHECKDIFFPAIRVSDIFFPAIR", "CHECKOTHERS", "CHECKXSIGNALS"]
            if let bad = flags.first(where: { PcbRuleCheck.value(rule, $0).map { !["TRUE", "FALSE"].contains($0.uppercased()) } == true }) {
                return .failure(Refusal(reason: "\(bad) is neither TRUE nor FALSE"))
            }
            let delay = PcbRuleCheck.flag(rule, "USEDELAYUNITS"), key = delay ? "DELAYTOLERANCE" : "TOLERANCE"
            var tolerance = delay ? 1.0 : 1000.0 * 10_000
            if let text = PcbRuleCheck.value(rule, key) {
                guard let v = delay ? Double(text.trimmingCharacters(in: .whitespaces)) : PcbRuleCheck.ticks(text), v >= 0 else { return .failure(Refusal(reason: "\(key) is unreadable or negative")) }
                tolerance = v
            }
            return .success((tolerance, PcbRuleCheck.value(rule, "TARGETSOURCENAME").flatMap { $0.isEmpty ? nil : $0 }))
        }.map { p in
            let rule = rules[p.rule]
            func bool(_ key: String, _ absent: Bool) -> Bool { PcbRuleCheck.value(rule, key).map { $0.uppercased() == "TRUE" } ?? absent }
            let x = bool("CHECKXSIGNALS", false)
            return MatchedLength(rule: p.rule, name: p.name, scope: p.scopes[0], tolerance: p.value.0, delay: PcbRuleCheck.flag(rule, "USEDELAYUNITS"), others: bool("CHECKOTHERS", true),
                                 pairs: bool("CHECKDIFFPAIRVSDIFFPAIR", true), withinPairs: bool("CHECKNETSINDIFFPAIR", false), xSignals: x, target: p.value.1,
                                 reasons: p.reasons + pairs + (x ? xSignals : []))
        }
    }
}

extension PcbDrc {
    /// One net's live routed rows and what the length kinds read of them.
    public struct NetRoute: Sendable, Equatable {
        /// Live tracks and arcs on signal layers and vias of the net; pour pieces (a live polygon in the header) and keep-outs left out.
        public internal(set) var rows: Set<PrimitiveRef> = []
        /// Ticks: the rows' lengths, each rounded to a whole tick (advances then add and subtract exactly).
        public internal(set) var length = 0.0
        /// Tracks and arcs among `rows` (a net without any is not tested).
        public internal(set) var wires = 0
        /// Vias among `rows` whose span is unreadable (they add 0, the rule is partial).
        public internal(set) var spanless = 0
        /// Femtoseconds: the rows' propagation delays (`PcbDrc.layerDelays`), each rounded to a whole femtosecond.
        public internal(set) var delayFs = 0.0
        /// Rows among `rows` without a delay (a layer the stack gives none, a via without a span: they add 0, a delay rule is partial).
        public internal(set) var delayless = 0
        /// Picoseconds: `delayFs`.
        public var delay: Double { delayFs / 1000 }

        mutating func insert(_ ref: PrimitiveRef, _ length: Double?, _ delay: Double? = nil) { if rows.insert(ref).inserted { tally(ref, length, delay, 1) } }
        mutating func remove(_ ref: PrimitiveRef, _ length: Double?, _ delay: Double? = nil) { if rows.remove(ref) != nil { tally(ref, length, delay, -1) } }
        private mutating func tally(_ ref: PrimitiveRef, _ l: Double?, _ d: Double?, _ sign: Int) {
            length += Double(sign) * (l ?? 0)
            delayFs += Double(sign) * (d ?? 0)
            if d == nil { delayless += sign }
            if ref.kind != .vias { wires += sign } else if l == nil { spanless += sign }
        }
    }

    /// Picoseconds per tick of each copper row of `stack`, by V7 layer id, and of a via's span (key 0). A row's delay is the
    /// PROPAGATION_SPEED of the first enabled saved trace solution on it (the impedance profiles in saved order) when positive:
    /// the value is nanoseconds per inch (Likely: on DM3370, 0.145562 on Top and 0.178729 on PWR give Altium's five
    /// within-pair delay differences within 0.06 ps). Else from the stack's dielectric constants: a stripline (copper rows on
    /// both sides) has the thickness-weighted mean Er of the dielectric rows up to the next copper rows; an outer row a
    /// microstrip, Er_eff = (Er + 1) / 2 + (Er - 1) / (2 sqrt 13) (Hammerstad-Jensen at a track width equal to the height),
    /// Er the weighted mean of its inner dielectric rows; delay sqrt(Er_eff) / c. A row with neither has no entry. A via's
    /// span adds span / c (Guess: the DM3370 xSignal differences fit about 5.1 to 5.7 ps per 1.6 mm via; 5.3 is span / c).
    /// ponytail: one delay per layer (Altium's profile speeds also depend on the width and the profile a net is routed with).
    static func layerDelays(_ stack: PcbLayerStack) -> [UInt32: Double] {
        let vacuum = 2.54e-6 / 0.299_792_458 // picoseconds per tick at c
        var out: [UInt32: Double] = [0: vacuum]
        let rows = stack.layers, copper = rows.indices.filter { rows[$0].kind.isCopper }
        for (k, i) in copper.enumerated() {
            guard let id = rows[i].layerID else { continue }
            func er(_ range: Range<Int>) -> (Double, Double)? {
                var t = 0.0, sum = 0.0
                for row in rows[range] where [.core, .prepreg, .dielectric].contains(row.kind) {
                    guard let h = row.thicknessTicks, let e = row.dielectricConstant else { return nil }
                    t += Double(h); sum += Double(h) * e
                }
                return t > 0 ? (sum, t) : nil
            }
            let above = k > 0 ? er(copper[k - 1] + 1..<i) : nil, below = k + 1 < copper.count ? er(i + 1..<copper[k + 1]) : nil
            var eff: Double?
            if let a = above, let b = below { eff = (a.0 + b.0) / (a.1 + b.1) }
            else if let one = above ?? below { let e = one.0 / one.1; eff = (e + 1) / 2 + (e - 1) / (2 * 13.0.squareRoot()) }
            if let eff { out[id] = eff.squareRoot() * vacuum }
        }
        var saved = Set<UInt32>()
        for s in stack.impedanceProfiles.flatMap(\.solutions) where s.enabled == true {
            guard let id = s.layer?.rawValue, let speed = s.propagationSpeed.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), speed > 0,
                  saved.insert(id).inserted else { continue }
            out[id] = speed * 1e-4 // ns per inch: 1000 ps per 10^7 ticks
        }
        return out
    }

    static let routeKinds: [PrimitiveKind] = [.tracks, .arcs, .vias]

    /// Ticks: a via's span from its start copper row to its end copper row of `stack`, both included (the saved thicknesses);
    /// nil when an end is not in the stack or a row in between has no thickness.
    static func viaSpan(_ start: PcbLayer, _ end: PcbLayer, stack: [PcbLayerStack.Layer]) -> Double? {
        guard let i = stack.firstIndex(where: { $0.layerID == start.rawValue }), let j = stack.firstIndex(where: { $0.layerID == end.rawValue }) else { return nil }
        var sum: Int64 = 0
        for row in stack[min(i, j)...max(i, j)] { guard let t = row.thicknessTicks else { return nil }; sum += t }
        return Double(sum)
    }

    /// The net slot, length (whole ticks; nil for a via without a readable span) and delay (whole femtoseconds from `delays`,
    /// `layerDelays`; nil without one) of routed row `ref` of `board`, nil when the row is dead, netless, a keep-out, a pour
    /// piece, or a track or arc off the signal layers; 0 and 0 for a teardrop (`isTeardrop`).
    static func routedLength(_ ref: PrimitiveRef, in board: Board, stack: [PcbLayerStack.Layer], delays: [UInt32: Double] = [:]) -> (net: UInt32, length: Double?, delay: Double?)? {
        let t = board.table(ref.kind), s = Int(ref.slot), h = t.header
        guard routeKinds.contains(ref.kind), s < t.slotCount, t.isLive(s), case let net = h.net[s], board.nets.isLive(Int(net)),
              !PcbRuleCheck.isKeepout(board, ref), !board.polygons.isLive(Int(h.polygon[s])) else { return nil }
        let length: Double?, rate: Double?
        switch ref.kind {
        case .tracks:
            guard PcbRuleCheck.signal(h.layer[s]) else { return nil }
            let c = board.tracks.columns
            (length, rate) = (hypot(Double(c.endX[s] - c.startX[s]), Double(c.endY[s] - c.startY[s])).rounded(), delays[h.layer[s].rawValue])
        case .arcs:
            guard PcbRuleCheck.signal(h.layer[s]) else { return nil }
            let c = board.arcs.columns
            var sweep = (c.endAngle[s] - c.startAngle[s]).truncatingRemainder(dividingBy: 360)
            if sweep <= 0 { sweep += 360 }
            (length, rate) = ((Double(c.radius[s]) * sweep * .pi / 180).rounded(), delays[h.layer[s].rawValue])
        default:
            let c = board.vias.columns
            (length, rate) = (viaSpan(c.startLayer[s], c.endLayer[s], stack: stack)?.rounded(), delays[0])
        }
        if isTeardrop(ref, in: board) { return (net, 0, 0) }
        return (net, length, length.flatMap { l in rate.map { (l * $0 * 1000).rounded() } })
    }

    /// Whether routed row `ref` of `board` is a teardrop track or arc (flags1 bit 0x10; Likely on arcs: on
    /// uTCA_MCH_PCB3 its 6,860 flagged arcs run tangent from a track into a via or pad land, in pairs). Teardrop copper is no
    /// routing: it stays a row of its net (objects, pair widths) and adds no length or delay.
    static func isTeardrop(_ ref: PrimitiveRef, in board: Board) -> Bool {
        ref.kind != .vias && board.table(ref.kind).header.flags[Int(ref.slot)] & 0x0010 != 0
    }

    /// The live pads of each live net of `board`, by net slot (slot order).
    static func netPads(_ board: Board) -> [UInt32: [Int]] {
        var out: [UInt32: [Int]] = [:]
        let h = board.pads.header
        for s in 0..<board.pads.slotCount where board.pads.isLive(s) && board.nets.isLive(Int(h.net[s])) { out[h.net[s], default: []].append(s) }
        return out
    }

    /// Ticks: two row ends this close touch (arc ends are computed from the centre, radius and angles).
    static let joinTolerance = 5_000.0

    /// Ticks and picoseconds: the shortest routed path of `route` on `board` between pads `a` and `b`, each row weighing its
    /// `routedLength` (whole, as `NetRoute` sums it); nil when no chain of touching rows joins them. Teardrop rows
    /// (`isTeardrop`) take no part. Ends touch within `joinTolerance`: track and arc ends on one layer, a via's centre with any
    /// end. Only when no such path joins the pads, an end anywhere inside a via's land on its layer (the layer's diameter / 2
    /// plus the tolerance) joins it too: tracks ending off-centre (uTCA's DDR nets). Not first: DM3370's RXB and TXC run short
    /// chains inside their via lands on to the centre, and joining at the land edge skipped them (the pairs 0.57 ps apart,
    /// Altium finds them matched). A pad holds the rows with an end at its centre on its layer (a drilled pad: any layer), else
    /// those with an end inside its largest size box (rotated): copper inside a land or a via land still counts, as in the sum
    /// (DM3370's two-pad USB pairs stay within 0.05 ps of Altium).
    /// ponytail: O(rows^2) touch tests and Dijkstra, fine for the two-pad nets it serves; a grid if such a net carries thousands of rows.
    /// ponytail: the land pass may skip copper inside a via land, joins a via on every layer (span and removed lands not
    /// read); read them if a blind via shortcuts a path.
    static func padPath(_ route: NetRoute, _ a: Int, _ b: Int, in board: Board, stack: [PcbLayerStack.Layer], delays: [UInt32: Double]) -> (length: Double, delay: Double)? {
        struct End { let x, y: Double; let layer: UInt32?; var via = -1 } // a via: no layer (all), its slot
        let refs = route.rows.sorted().filter { !isTeardrop($0, in: board) }
        var ends: [[End]] = [], weight: [(length: Double, delay: Double)] = []
        for ref in refs {
            let s = Int(ref.slot), m = routedLength(ref, in: board, stack: stack, delays: delays)
            weight.append((m?.length ?? 0, m?.delay ?? 0))
            switch ref.kind {
            case .tracks:
                let c = board.tracks.columns, l = board.tracks.header.layer[s].rawValue
                ends.append([End(x: Double(c.startX[s]), y: Double(c.startY[s]), layer: l), End(x: Double(c.endX[s]), y: Double(c.endY[s]), layer: l)])
            case .arcs:
                let c = board.arcs.columns, l = board.arcs.header.layer[s].rawValue, r = Double(c.radius[s])
                ends.append([c.startAngle[s], c.endAngle[s]].map { t in
                    End(x: Double(c.centerX[s]) + r * cos(t * .pi / 180), y: Double(c.centerY[s]) + r * sin(t * .pi / 180), layer: l)
                })
            default:
                ends.append([End(x: Double(board.vias.columns.x[s]), y: Double(board.vias.columns.y[s]), layer: nil, via: s)])
            }
        }
        let v = board.vias.columns
        func land(_ s: Int, _ layer: UInt32) -> Double {
            Double(Via.slot(PcbLayer(layer)).flatMap { k in v.layerDiameters[s].flatMap { Int(k) < $0.count && $0[Int(k)] > 0 ? $0[Int(k)] : nil } } ?? v.diameter[s]) / 2
        }
        func touch(_ e: End, _ f: End, lands: Bool) -> Bool {
            let d = hypot(e.x - f.x, e.y - f.y)
            switch (e.layer, f.layer) {
            case let (l?, m?): return l == m && d <= joinTolerance
            case let (l?, nil): return d <= (lands ? land(f.via, l) : 0) + joinTolerance
            case let (nil, m?): return d <= (lands ? land(e.via, m) : 0) + joinTolerance
            case (nil, nil): return d <= joinTolerance
            }
        }
        let c = board.pads.columns, n = refs.count
        func held(_ p: Int) -> [Int] {
            let layered = (0..<n).map { i in ends[i].filter { e in e.layer.map { c.holeSize[p] > 0 || board.pads.header.layer[p].rawValue == $0 } ?? true } }
            let centre = (0..<n).filter { layered[$0].contains { hypot($0.x - Double(c.x[p]), $0.y - Double(c.y[p])) <= joinTolerance } }
            if !centre.isEmpty { return centre }
            let w = Double(max(c.top[p].sizeX, c.middle[p].sizeX, c.bottom[p].sizeX)), h = Double(max(c.top[p].sizeY, c.middle[p].sizeY, c.bottom[p].sizeY))
            let t = -c.rotation[p] * .pi / 180
            return (0..<n).filter { layered[$0].contains { e in
                let dx = e.x - Double(c.x[p]), dy = e.y - Double(c.y[p])
                return abs(dx * cos(t) - dy * sin(t)) <= w / 2 + joinTolerance && abs(dx * sin(t) + dy * cos(t)) <= h / 2 + joinTolerance
            } }
        }
        // Dijkstra over the rows, each row a node weighing its length; the rows pad `a` holds start, one `b` holds ends.
        let first = held(a), last = Set(held(b))
        func search(lands: Bool) -> (length: Double, delay: Double)? {
            var dist = Array(repeating: Double.infinity, count: n), delay = Array(repeating: 0.0, count: n), done = Array(repeating: false, count: n)
            for i in first { (dist[i], delay[i]) = weight[i] }
            while let i = (0..<n).filter({ !done[$0] && dist[$0] < .infinity }).min(by: { dist[$0] < dist[$1] }) {
                if last.contains(i) { return (dist[i], delay[i] / 1000) }
                done[i] = true
                for j in 0..<n where !done[j] && dist[i] + weight[j].length < dist[j] && ends[i].contains(where: { e in ends[j].contains { touch(e, $0, lands: lands) } }) {
                    (dist[j], delay[j]) = (dist[i] + weight[j].length, delay[i] + weight[j].delay)
                }
            }
            return nil
        }
        return search(lands: false) ?? search(lands: true)
    }

    /// The length kinds' measure of a net with its route on `board`, ticks and picoseconds: a net of exactly two live pads whose
    /// rows join them along its shortest pad-to-pad routed path (`padPath`; Likely, Altium 26.1.1: DM3370's RXC_P and
    /// TXB_P keep redundant copper beside the path, a chamfer chain under its arcs, a parallel stub, and Altium finds their pairs
    /// matched), any other net (or one whose rows do not join its pads) the sum of its rows (`NetRoute`). The pads and delays
    /// are read on the first call.
    func routeMeasure(in board: Board) -> (UInt32, NetRoute) -> (length: Double, delay: Double) {
        var pads: [UInt32: [Int]]?, delays: [UInt32: Double] = [:]
        let oracle = oracle, stack = board.layerStack.layers
        return { net, route in
            if pads == nil { pads = Self.netPads(board); delays = Self.delays(oracle, board) }
            guard let two = pads?[net], two.count == 2, let path = Self.padPath(route, two[0], two[1], in: board, stack: stack, delays: delays) else { return (route.length, route.delay) }
            return path
        }
    }

    /// The middle of routed row `ref` of `board` and its box (a track's or arc's swept outline, a via's land).
    static func routeGeometry(_ ref: PrimitiveRef, in board: Board) -> (middle: ScenePoint, frame: SceneBounds) {
        let s = Int(ref.slot)
        var frame = SceneBounds.empty
        switch ref.kind {
        case .tracks:
            let t = board.tracks.columns
            let (a, b) = (ScenePoint(x: Double(t.startX[s]), y: Double(t.startY[s])), ScenePoint(x: Double(t.endX[s]), y: Double(t.endY[s])))
            for p in SceneGeometry.track(start: a, end: b, width: Double(t.width[s])).boundsCorners { frame.include(p) }
            return (ScenePoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), frame)
        case .arcs:
            let c = board.arcs.columns
            let (center, radius) = (ScenePoint(x: Double(c.centerX[s]), y: Double(c.centerY[s])), Double(c.radius[s]))
            for p in SceneGeometry.arc(center: center, radius: radius, startAngle: c.startAngle[s], endAngle: c.endAngle[s], width: Double(c.width[s])).boundsCorners { frame.include(p) }
            var sweep = (c.endAngle[s] - c.startAngle[s]).truncatingRemainder(dividingBy: 360)
            if sweep <= 0 { sweep += 360 }
            let middle = (c.startAngle[s] + sweep / 2) * .pi / 180
            return (ScenePoint(x: center.x + radius * cos(middle), y: center.y + radius * sin(middle)), frame)
        default:
            let c = board.vias.columns, center = ScenePoint(x: Double(c.x[s]), y: Double(c.y[s])), r = Double(c.diameter[s]) / 2
            frame.include(ScenePoint(x: center.x - r, y: center.y - r)); frame.include(ScenePoint(x: center.x + r, y: center.y + r))
            return (center, frame)
        }
    }

    /// The position in `oracle.netLengths` of the rule governing `net` with `route`: nil without a routed track or arc, or when
    /// no rule's scope 1 matches the net.
    func lengthRule(_ net: UInt32, _ route: NetRoute?) -> Int? {
        guard let route, route.wires > 0 else { return nil }
        return oracle.netLengths.firstIndex { $0.scope.matches(net: net) }
    }

    /// The Length violation of `net` with `route` under rule `r` on `board`, measured by `measure` (`routeMeasure`), nil when
    /// clean: Multi-Layer, keyed by the net, its routed rows as objects (slot order), located at the middle of its first row
    /// (tracks, arcs, vias), framed by all of them.
    func lengthViolation(_ net: UInt32, _ route: NetRoute, _ r: PcbRuleOracle.NetLength, in board: Board, _ measure: (UInt32, NetRoute) -> (length: Double, delay: Double)) -> (key: Violation.Key, violation: Violation)? {
        let m = measure(net, route), required: Double, measured = r.delay ? m.delay : m.length, slack = r.delay ? Self.delaySlack : PcbRuleCheck.tolerance
        if measured < r.low - slack { required = r.low }
        else if let high = r.high, measured > high + slack { required = high }
        else { return nil }
        guard var found = netViolation(net, route, rule: r.rule, name: r.name, measured: measured, required: required, in: board) else { return nil }
        found.violation.delay = r.delay
        return found
    }

    /// Picoseconds: the delay kinds' comparison tolerance (the femtosecond rounding of each row).
    static let delaySlack = 0.001

    /// A net kind's violation of `net` with `route` (Length, MatchedLengths): Multi-Layer, keyed by the net, its routed rows as
    /// objects (slot order), located at the middle of its first row, framed by all of them; nil for a route without rows.
    func netViolation(_ net: UInt32, _ route: NetRoute, rule: Int, name: String, measured: Double, required: Double, in board: Board) -> (key: Violation.Key, violation: Violation)? {
        let rows = route.rows.sorted(), multi = PcbLayer(0x0103_000F)
        guard let first = rows.first else { return nil }
        var bounds = SceneBounds.empty
        for ref in rows { let f = Self.routeGeometry(ref, in: board).frame; bounds.include(ScenePoint(x: f.minX, y: f.minY)); bounds.include(ScenePoint(x: f.maxX, y: f.maxY)) }
        let key = Violation.Key(rule: rule, layer: multi, net: net)
        var v = Violation(key: key, rule: name, objects: rows.map { .primitive(board.document, $0) }, layer: multi, measured: measured, required: required,
                          location: Self.routeGeometry(first, in: board).middle, bounds: bounds)
        v.designator = board.nets.columns.name[Int(net)]
        return (key, v)
    }

    /// The Length full pass: the live routed rows bucketed by net once (`netRoutes`; `WorkCount.drcNetLengths`: the rows
    /// bucketed), every routed net decided under its governing rule (`objectsTested`), then each MatchedLengths group. Nothing
    /// without a Length or MatchedLengths rule.
    mutating func fullLengths() {
        guard !oracle.netLengths.isEmpty || !oracle.matchedLengths.isEmpty || !oracle.diffPairs.isEmpty else { return }
        let stack = board.layerStack.layers, delays = Self.delays(oracle, board)
        var routes: [UInt32: NetRoute] = [:], read = 0
        for kind in Self.routeKinds {
            let t = board.table(kind)
            for s in 0..<t.slotCount where t.isLive(s) {
                let ref = PrimitiveRef(kind, UInt32(s))
                guard let (net, length, delay) = Self.routedLength(ref, in: board, stack: stack, delays: delays) else { continue }
                read += 1
                routes[net, default: NetRoute()].insert(ref, length, delay)
            }
        }
        var pass = Pass(rules: rules.count)
        let measure = routeMeasure(in: board)
        for (net, route) in routes.sorted(by: { $0.key < $1.key }) {
            guard let n = lengthRule(net, route) else { continue }
            pass.counts.objectsTested[oracle.netLengths[n].rule] += 1
            if let found = lengthViolation(net, route, oracle.netLengths[n], in: board, measure) { pass.found.append(found) }
        }
        netRoutes = routes
        if !oracle.matchedLengths.isEmpty {
            let slots = Dictionary((0..<board.nets.slotCount).filter { board.nets.isLive($0) }.map { (board.nets.columns.name[$0].lowercased(), UInt32($0)) }) { a, _ in a }
            for pair in board.classes.differentialPairs {
                guard let p = slots[pair.positiveNet.lowercased()], let n = slots[pair.negativeNet.lowercased()], p != n else { continue }
                pairPartner[p] = n; pairPartner[n] = p
            }
            matchedGroups = Array(repeating: [], count: oracle.matchedLengths.count)
            for (net, route) in routes { if let m = matchedRule(net, route) { matchedGroups[m].insert(net) } }
            for (m, r) in oracle.matchedLengths.enumerated() {
                pass.counts.objectsTested[r.rule] += matchedGroups[m].count
                pass.found += matchedViolations(r, matchedGroups[m], { routes[$0] ?? NetRoute() }, in: board, measure)
            }
        }
        fullDiffPairs(routes, &pass)
        WorkCount.record(.drcNetLengths, board.document, count: read)
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// The routes of the nets the routed rows `stale` (of `old`) and `fresh` (of `new`) name, those moved out of and these into
    /// them, starting from `base`; and the same nets' routes in `base` (nil: none). Each net once. A stale or fresh pad names
    /// its routed net too, its route unchanged (the pad may join or leave a two-pad net's path, `routeMeasure`).
    static func movedRoutes(_ base: [UInt32: NetRoute], stale: Set<PrimitiveRef>, in old: Board, fresh: Set<PrimitiveRef>, in new: Board, delays: [UInt32: Double] = [:])
        -> (after: [UInt32: NetRoute], before: [UInt32: NetRoute?]) {
        var after: [UInt32: NetRoute] = [:], before: [UInt32: NetRoute?] = [:]
        for (refs, board, adds) in [(stale, old, false), (fresh, new, true)] {
            let stack = board.layerStack.layers
            for ref in refs.sorted() where ref.kind == .pads {
                let s = Int(ref.slot)
                guard s < board.pads.slotCount, board.pads.isLive(s), case let net = board.pads.header.net[s], before[net] == nil, let route = base[net] else { continue }
                before[net] = .some(route); after[net] = route
            }
            for ref in refs.sorted() where routeKinds.contains(ref.kind) {
                guard let (net, length, delay) = routedLength(ref, in: board, stack: stack, delays: delays) else { continue }
                if before[net] == nil { before[net] = .some(base[net]); after[net] = base[net] ?? NetRoute() }
                if adds { after[net]!.insert(ref, length, delay) } else { after[net]!.remove(ref, length, delay) }
            }
        }
        return (after, before)
    }

    /// `layerDelays` of `board`'s stack when a Length or MatchedLengths rule of `oracle` uses delay units, else none (the
    /// impedance profiles stay undecoded).
    static func delays(_ oracle: PcbRuleOracle, _ board: Board) -> [UInt32: Double] {
        oracle.netLengths.contains(where: \.delay) || oracle.matchedLengths.contains(where: \.delay) ? layerDelays(board.layerStack) : [:]
    }

    /// `advanced`'s hook: the nets the stale and fresh routed rows name get their routes moved and are decided again on this
    /// state's (new) board; a net gaining its first or losing its last track or arc moves the objects tested.
    mutating func advanceLengths(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, from old: Board) {
        guard !oracle.netLengths.isEmpty || !oracle.matchedLengths.isEmpty || !oracle.diffPairs.isEmpty else { return }
        let (after, before) = Self.movedRoutes(netRoutes, stale: stale, in: old, fresh: fresh, in: board, delays: Self.delays(oracle, board))
        let multi = PcbLayer(0x0103_000F), measure = routeMeasure(in: board)
        var gone = Set<Violation.Key>()
        for (net, now) in after.sorted(by: { $0.key < $1.key }) {
            netRoutes[net] = now.rows.isEmpty ? nil : now
            let was = lengthRule(net, before[net] ?? nil), rule = lengthRule(net, now)
            if let was { counts.objectsTested[oracle.netLengths[was].rule] -= 1 }
            if let rule { counts.objectsTested[oracle.netLengths[rule].rule] += 1 }
            let found = rule.flatMap { lengthViolation(net, now, oracle.netLengths[$0], in: board, measure) }
            if let was, case let key = Violation.Key(rule: oracle.netLengths[was].rule, layer: multi, net: net), key != found?.key,
               violations.removeValue(forKey: key) != nil { gone.insert(key) }
            if let found, violations.updateValue(found.violation, forKey: found.key) == nil { order.append(found.key) }
        }
        // MatchedLengths: each group holding a moved net before or after is decided again whole (its target may move).
        for (m, r) in oracle.matchedLengths.enumerated() {
            let old = matchedGroups[m]
            guard let group = movedGroup(old, after, m) else { continue }
            matchedGroups[m] = group
            counts.objectsTested[r.rule] += group.count - old.count
            let found = matchedViolations(r, group, { self.netRoutes[$0] ?? NetRoute() }, in: board, measure)
            let keep = Set(found.map(\.key))
            for net in old {
                let key = Violation.Key(rule: r.rule, layer: multi, net: net)
                if !keep.contains(key), violations.removeValue(forKey: key) != nil { gone.insert(key) }
            }
            for (key, v) in found where violations.updateValue(v, forKey: key) == nil { order.append(key) }
        }
        if !gone.isEmpty { order.removeAll { gone.contains($0) } }
        advanceDiffPairs(after.keys)
    }

    /// `preview`'s hook: the violations of the nets the delta's routed rows name, and of the MatchedLengths groups holding them,
    /// from the committed routes plus the delta's rows, on `fork`.
    func previewLengths(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, in fork: Board, _ pass: inout Pass) {
        guard !oracle.netLengths.isEmpty || !oracle.matchedLengths.isEmpty || !oracle.diffPairs.isEmpty else { return }
        let after = Self.movedRoutes(netRoutes, stale: stale, in: board, fresh: fresh, in: fork, delays: Self.delays(oracle, board)).after
        let measure = routeMeasure(in: fork)
        for (net, route) in after.sorted(by: { $0.key < $1.key }) {
            guard let n = lengthRule(net, route), let found = lengthViolation(net, route, oracle.netLengths[n], in: fork, measure) else { continue }
            pass.found.append(found)
        }
        for (m, r) in oracle.matchedLengths.enumerated() {
            guard let group = movedGroup(matchedGroups[m], after, m) else { continue }
            pass.found += matchedViolations(r, group, { after[$0] ?? self.netRoutes[$0] ?? NetRoute() }, in: fork, measure)
        }
        previewDiffPairs(after, in: fork, &pass)
    }

    /// The position in `oracle.matchedLengths` of the rule whose group holds `net` with `route` (the first whose scope 1 matches
    /// it, as `lengthRule`): nil without a routed track or arc, or when no rule's scope 1 matches the net.
    func matchedRule(_ net: UInt32, _ route: NetRoute?) -> Int? {
        guard let route, route.wires > 0 else { return nil }
        return oracle.matchedLengths.firstIndex { $0.scope.matches(net: net) }
    }

    /// Group `old` of rule `m` with the moved nets' routes `after`: nil when no moved net was or becomes a member (nothing to decide).
    func movedGroup(_ old: Set<UInt32>, _ after: [UInt32: NetRoute], _ m: Int) -> Set<UInt32>? {
        var group = old, touched = false
        for (net, route) in after {
            let member = matchedRule(net, route) == m
            if member || old.contains(net) { touched = true }
            if member { group.insert(net) } else { group.remove(net) }
        }
        return touched ? group : nil
    }

    /// The MatchedLengths violations of rule `r` over `group`, lengths from `route`, on `board`, one per net (the larger shortfall
    /// when the group and the within-pair comparison both fail). Members: the other nets (CHECKOTHERS) and each pair of the group,
    /// its two nets both members, as one member of its longer net's length (CHECKDIFFPAIRVSDIFFPAIR); with two members or more,
    /// each is compared with the target (the TARGETSOURCENAME group net, else the longest member, ties to the lowest net slot).
    /// A short pair member names its shorter net. CHECKNETSINDIFFPAIR compares each pair's nets whatever the member count.
    func matchedViolations(_ r: PcbRuleOracle.MatchedLength, _ group: Set<UInt32>, _ route: (UInt32) -> NetRoute, in board: Board,
                           _ measure: (UInt32, NetRoute) -> (length: Double, delay: Double)) -> [(key: Violation.Key, violation: Violation)] {
        let nets = group.sorted(), measured = Dictionary(uniqueKeysWithValues: nets.map { ($0, measure($0, route($0))) })
        func length(_ net: UInt32) -> Double { measured[net].map { r.delay ? $0.delay : $0.length } ?? 0 }
        func name(_ net: UInt32) -> String { board.nets.columns.name[Int(net)] }
        var pairs: [(long: UInt32, short: UInt32)] = [], others: [UInt32] = []
        for n in nets {
            guard let p = pairPartner[n], group.contains(p) else { others.append(n); continue }
            if n < p { pairs.append(length(p) > length(n) ? (p, n) : (n, p)) }
        }
        let members = r.xSignals ? [] : (r.others ? others.map { (long: $0, short: $0) } : []) + (r.pairs ? pairs : [])
        var worst: [UInt32: Violation] = [:]
        func add(_ net: UInt32, required: Double, against ref: UInt32, pair: Bool) {
            let measured = length(net)
            guard var v = netViolation(net, route(net), rule: r.rule, name: r.name, measured: measured, required: required, in: board)?.violation else { return }
            v.reference = name(ref); v.referenceLength = length(ref); v.slot = pair; v.delay = r.delay
            if let w = worst[net], abs(w.required - w.measured) >= abs(required - measured) { return }
            worst[net] = v
        }
        let slack = r.tolerance + (r.delay ? Self.delaySlack : PcbRuleCheck.tolerance)
        if members.count >= 2 {
            let named = r.target.flatMap { t in nets.first { name($0).caseInsensitiveCompare(t) == .orderedSame } }
            let ref = named ?? members.map(\.long).max { (length($0), $1) < (length($1), $0) }!
            let target = length(ref)
            for m in members {
                if length(m.long) < target - slack { add(m.short, required: target - r.tolerance, against: ref, pair: false) }
                else if named != nil, length(m.long) > target + slack { add(m.long, required: target + r.tolerance, against: ref, pair: false) }
            }
        }
        if r.withinPairs {
            for p in pairs where length(p.long) - length(p.short) > slack { add(p.short, required: length(p.long) - r.tolerance, against: p.long, pair: true) }
        }
        return worst.keys.sorted().compactMap { net in worst[net].map { ($0.key, $0) } }
    }

    /// A MatchedLengths rule's own partial reasons from the live group: a TARGETSOURCENAME that is not a group net, vias of the
    /// group whose span is unreadable.
    func matchedReasons(_ m: Int) -> [String] {
        let r = oracle.matchedLengths[m], group = matchedGroups.indices.contains(m) ? matchedGroups[m] : []
        var why: [String] = []
        if let t = r.target, !group.contains(where: { board.nets.columns.name[Int($0)].caseInsensitiveCompare(t) == .orderedSame }) {
            why.append("the target \(t) is not a routed net of the group: the longest member is the target")
        }
        let n = group.reduce(0) { $0 + (netRoutes[$1]?.spanless ?? 0) }
        if n > 0 { why.append("\(n) vias of governed nets have no readable drill span: their length is not counted") }
        let d = r.delay ? group.reduce(0) { $0 + (netRoutes[$1]?.delayless ?? 0) } : 0
        if d > 0 { why.append("\(d) routed rows of governed nets have no delay (a layer without a stack delay): their delay is not counted") }
        return why
    }

    /// A Length rule's own partial reason from the live routes: vias of the nets it governs whose span is unreadable.
    func lengthReasons(_ r: PcbRuleOracle.NetLength) -> [String] {
        var n = 0, d = 0
        for (net, route) in netRoutes where route.spanless > 0 || r.delay && route.delayless > 0 {
            guard lengthRule(net, route).map({ oracle.netLengths[$0].rule == r.rule }) == true else { continue }
            n += route.spanless; d += r.delay ? route.delayless : 0
        }
        return (n == 0 ? [] : ["\(n) vias of governed nets have no readable drill span: their length is not counted"])
            + (d == 0 ? [] : ["\(d) routed rows of governed nets have no delay (a layer without a stack delay): their delay is not counted"])
    }
}
