// The differential pair kind (B3 drc-lengths A3). DiffPairsRouting:, unary on saved differential
// pairs. A pair (`classes.differentialPairs`, both nets resolved by name, case-insensitive) is governed by the first enabled rule by
// priority whose scope 1 matches both its nets. Its rows are the pair nets' tracks and arcs of `PcbDrc.netRoutes` (signal layers,
// pour and keep-out rows already left out; vias take no part). Each row's width is checked against its layer's
// `<CU>_MINWIDTH`/`<CU>_MAXWIDTH` (a missing key reads 15 mil) of the first rule whose scope holds the row's net with the pair
// keywords read as False (else the pair's rule), reported under the pair's rule. The gap range and MAXUNCOUPLEDLENGTH are read, not
// reported (Altium's batch DRC reported only widths on LimeSDR, OpenRex, uTCA and Urukul). `advanced` and `preview` re-decide only
// the pairs whose net routes moved, each pair whole.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of DiffPairsRouting (`DifferentialPairsRouting`: the name also gives it).
    static let diffPairKinds = ["DiffPairsRouting", "DifferentialPairsRouting"]

    public struct DiffPairRouting: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// Scope 1 with the pair keywords read as False: which nets' tracks take this rule's widths (Altium resolves a track's rule
        /// as a primitive's, and a pair keyword holds pair objects, not tracks).
        let tracks: PcbQueryEvaluator.Scope
        /// Ticks: MAXUNCOUPLEDLENGTH (read, not reported).
        public let maxUncoupled: Double
        /// Per copper layer (raw value): the width limits, a missing `<CU>_MINWIDTH`/`<CU>_MAXWIDTH` read as `defaultWidth`.
        let layers: [UInt32: (low: Double, high: Double)]
        public let reasons: [String]

        public func widths(on layer: PcbLayer) -> (low: Double, high: Double) { layers[layer.rawValue] ?? (Self.defaultWidth, Self.defaultWidth) }

        /// Ticks: a missing width key (Likely, uTCA_MCH_PCB3: its two rules save no width key, Altium 26 heads them Width
        /// Min=Max=0.381 mm and reports the pair tracks against it; Urukul saves 6.3 mil maxima on four layers only and is headed Max=0.381 mm).
        static let defaultWidth = 150_000.0
    }

    /// The copper layers names `<CU>` keys for: Top, Mid 1-30, Bottom.
    static let copperKeyLayers = [PcbLayer(0x0100_0001)] + (0x0100_0002...0x0100_001F).map { PcbLayer(UInt32($0)) } + [PcbLayer(0x0100_FFFF)]

    /// Parses the DiffPairsRouting rules as `lengthRules` parses Length: priority order; a refused rule (no saved fields, MINLIMIT,
    /// MAXLIMIT or MAXUNCOUPLEDLENGTH missing, unreadable or negative, a per-layer limit unreadable or negative, a minimum above its
    /// maximum, an invalid scope) shadows the rules below it with a reason; a partial scope makes the rule and those below partial;
    /// substack keys and IMPEDANCEPROFILEDRIVEN make the rule partial with Width's words (the saved limits are still checked).
    static func diffPairRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [DiffPairRouting] {
        var shadow: String?, out: [DiffPairRouting] = []
        for i in ordered(rules, diffPairKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let fields = Dictionary(rule.native.map { ($0.key.uppercased(), $0.value.trimmingCharacters(in: .whitespaces)) }) { a, _ in a }
            var global: [Double] = [], bad: String?
            for key in ["MINLIMIT", "MAXLIMIT", "MAXUNCOUPLEDLENGTH"] {
                guard let ticks = PcbRuleCheck.ticks(fields[key]), ticks >= 0 else { bad = "\(key) is missing, unreadable or negative"; break }
                global.append(ticks)
            }
            if bad == nil, global[0] > global[1] { bad = "MINLIMIT is above MAXLIMIT" }
            var layers: [UInt32: (low: Double, high: Double)] = [:]
            if bad == nil {
                outer: for layer in copperKeyLayers {
                    let cu = PcbRuleCheck.copperKey(layer)!
                    var limits: [Double?] = []
                    for key in ["MINWIDTH", "MAXWIDTH", "MINGAP", "MAXGAP"] {
                        guard let text = fields[cu + "_" + key] else { limits.append(nil); continue }
                        guard let ticks = PcbRuleCheck.ticks(text), ticks >= 0 else { bad = "\(cu)_\(key) is unreadable or negative"; break outer }
                        limits.append(ticks)
                    }
                    let (minGap, maxGap) = (limits[2] ?? global[0], limits[3] ?? global[1])
                    if let low = limits[0], let high = limits[1], low > high { bad = "\(cu)_MINWIDTH is above \(cu)_MAXWIDTH"; break }
                    if minGap > maxGap { bad = "the minimum gap is above the maximum gap on \(cu)"; break }
                    layers[layer.rawValue] = (limits[0] ?? DiffPairRouting.defaultWidth, limits[1] ?? DiffPairRouting.defaultWidth)
                }
            }
            if let bad { refuse(bad); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            if fields.keys.contains(where: { key in ["MINWIDTH", "MAXWIDTH", "MINGAP", "MAXGAP"].contains { PcbRuleSchema.matches("<CU>_{guid}_" + $0, key) } }) {
                why.append("substack widths are not resolved: the layer keys without a substack are used")
            }
            if fields["IMPEDANCEPROFILEDRIVEN"]?.uppercased() == "TRUE" { why.append("impedance-profile widths are not resolved: the saved limits are used") }
            // ponytail: a text rewrite (a quoted ')' inside a pair name would cut it short); an AST rewrite if such names appear.
            let plain = rule.scope1.replacingOccurrences(of: #"(?i)\bIn(DifferentialPair(Class)?\s*\([^)]*\)|AnyDifferentialPair\b(\s*\(\s*\))?)"#, with: "False", options: .regularExpression)
            out.append(DiffPairRouting(rule: i, name: rule.name, scope: one, tracks: plain == rule.scope1 ? one : scope(plain), maxUncoupled: global[2], layers: layers,
                                       reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The saved differential pairs resolved on the board (nets and classes are R5 guards: they never change in a live state),
    /// each pair's governing DiffPairsRouting rule and its live violation keys.
    public struct DiffPairs: Sendable {
        public struct Pair: Sendable, Equatable {
            public let name: String
            public let positive: UInt32, negative: UInt32
            /// The governing rule's position in `oracle.diffPairs`; nil when none governs the pair.
            public let rule: Int?
        }
        public internal(set) var pairs: [Pair] = []
        /// Pair positions by net slot.
        var ofNet: [UInt32: [Int]] = [:]
        /// Each pair's violation keys in the state.
        var keys: [[Violation.Key]] = []
        /// Every DiffPairsRouting rule's shared partial reasons (pairs naming a missing net, partly unreadable pairs).
        var reasons: [String] = []
    }

    /// One track or arc of a pair net as the pair check reads it: a track from `a` to `b` (`length` apart), or an arc around `a`.
    struct PairRow {
        let ref: PrimitiveRef, layer: PcbLayer, width: Double, length: Double
        let a: ScenePoint, b: ScenePoint
        let frame: SceneBounds
        var arc: Bool { ref.kind == .arcs }
    }

    /// Two points `length` apart centred on `at`, across `row` there (its normal; radial on an arc) (drc-view U3: a width's two sides).
    static func across(_ row: PairRow, at: ScenePoint, _ length: Double) -> Violation.Closest? {
        let n: ScenePoint
        if row.arc {
            let d = hypot(at.x - row.a.x, at.y - row.a.y)
            guard d > 0 else { return nil }
            n = ScenePoint(x: (at.x - row.a.x) / d, y: (at.y - row.a.y) / d)
        } else {
            guard row.length > 0 else { return nil }
            n = ScenePoint(x: -(row.b.y - row.a.y) / row.length, y: (row.b.x - row.a.x) / row.length)
        }
        let h = length / 2
        return Violation.Closest(ScenePoint(x: at.x - n.x * h, y: at.y - n.y * h), ScenePoint(x: at.x + n.x * h, y: at.y + n.y * h))
    }

    static func pairRow(_ ref: PrimitiveRef, in board: Board) -> PairRow? {
        let s = Int(ref.slot), frame = routeGeometry(ref, in: board).frame
        switch ref.kind {
        case .tracks:
            let t = board.tracks.columns
            let (a, b) = (ScenePoint(x: Double(t.startX[s]), y: Double(t.startY[s])), ScenePoint(x: Double(t.endX[s]), y: Double(t.endY[s])))
            return PairRow(ref: ref, layer: t.header.layer[s], width: Double(t.width[s]), length: hypot(b.x - a.x, b.y - a.y), a: a, b: b, frame: frame)
        case .arcs:
            let c = board.arcs.columns, center = ScenePoint(x: Double(c.centerX[s]), y: Double(c.centerY[s]))
            return PairRow(ref: ref, layer: c.header.layer[s], width: Double(c.width[s]), length: 0, a: center, b: center, frame: frame)
        default: return nil
        }
    }

    /// The pair kind's part of the full pass (`fullLengths`): the saved pairs resolved, each governed by the first rule whose scope 1
    /// matches both nets (`objectsTested`), and decided on `routes` (rows only: `WorkCount.drcDiffPairs` stays 0, no row pairs).
    mutating func fullDiffPairs(_ routes: [UInt32: NetRoute], _ pass: inout Pass) {
        guard !oracle.diffPairs.isEmpty else { return }
        let slots = Dictionary((0..<board.nets.slotCount).filter { board.nets.isLive($0) }.map { (board.nets.columns.name[$0].lowercased(), UInt32($0)) }) { a, _ in a }
        var state = DiffPairs(), missing = 0
        for pair in board.classes.differentialPairs {
            guard let p = slots[pair.positiveNet.lowercased()], let n = slots[pair.negativeNet.lowercased()] else { missing += 1; continue }
            guard p != n else { continue }
            let rule = oracle.diffPairs.firstIndex { $0.scope.matches(net: p) && $0.scope.matches(net: n) }
            state.ofNet[p, default: []].append(state.pairs.count); state.ofNet[n, default: []].append(state.pairs.count)
            state.pairs.append(.init(name: pair.name, positive: p, negative: n, rule: rule))
        }
        if missing > 0 { state.reasons.append("\(missing) differential pairs name a net the board lacks: they are not tested") }
        if board.classes.pairsIncomplete { state.reasons.append("differential pairs are partly unreadable: unread pairs are not tested") }
        state.keys = state.pairs.map { _ in [] }
        diffPairs = state
        for (i, pair) in state.pairs.enumerated() {
            guard let r = pair.rule else { continue }
            pass.counts.objectsTested[oracle.diffPairs[r].rule] += 1
            let found = pairViolations(i, rows: { routes[$0]?.rows ?? [] }, in: board)
            diffPairs.keys[i] = found.map(\.key)
            pass.found += found
        }
    }

    /// `advanceLengths`' part: the pairs of the `moved` nets (their routes already moved in `netRoutes`) decided again whole on
    /// this state's board: their old keys dropped, the new ones added.
    mutating func advanceDiffPairs(_ moved: some Sequence<UInt32>) {
        guard !oracle.diffPairs.isEmpty else { return }
        var gone = Set<Violation.Key>()
        for i in Set(moved.flatMap { diffPairs.ofNet[$0] ?? [] }).sorted() {
            let found = pairViolations(i, rows: { self.netRoutes[$0]?.rows ?? [] }, in: board), keep = Set(found.map(\.key))
            for key in diffPairs.keys[i] where !keep.contains(key) { if violations.removeValue(forKey: key) != nil { gone.insert(key) } }
            for (key, v) in found where violations.updateValue(v, forKey: key) == nil { order.append(key) }
            diffPairs.keys[i] = found.map(\.key)
        }
        if !gone.isEmpty { order.removeAll { gone.contains($0) } }
    }

    /// `previewLengths`' part: the violations of the pairs of the nets in `after` (the committed routes moved by the delta), on `fork`.
    func previewDiffPairs(_ after: [UInt32: NetRoute], in fork: Board, _ pass: inout Pass) {
        guard !oracle.diffPairs.isEmpty else { return }
        for i in Set(after.keys.flatMap { diffPairs.ofNet[$0] ?? [] }).sorted() {
            pass.found += pairViolations(i, rows: { after[$0]?.rows ?? self.netRoutes[$0]?.rows ?? [] }, in: fork)
        }
    }

    /// Pair `i`'s violations under its governing rule on `board` (none without one), its nets' routed rows from `rows`.
    func pairViolations(_ i: Int, rows: (UInt32) -> Set<PrimitiveRef>, in board: Board) -> [(key: Violation.Key, violation: Violation)] {
        let pair = diffPairs.pairs[i]
        guard let r = pair.rule.map({ oracle.diffPairs[$0] }) else { return [] }
        func wires(_ net: UInt32) -> [PairRow] { rows(net).filter { $0.kind != .vias }.sorted().compactMap { Self.pairRow($0, in: board) } }
        var found: [(key: Violation.Key, violation: Violation)] = []
        // Width (Likely, OpenRex: Altium 26.1.1 reported all 3,591 pair tracks against the All rule's 15 mil under their
        // InDifferentialPairClass rules; uTCA: 493 against the unsaved 15 mil): each row against the layer's limits of the first
        // rule whose `tracks` scope holds its net, else the pair's rule; no tolerance, as Width; reported under the pair's rule.
        func widthRule(_ net: UInt32) -> PcbRuleOracle.DiffPairRouting { oracle.diffPairs.first { $0.tracks.matches(net: net) } ?? r }
        for net in [pair.positive, pair.negative] {
            let limits = widthRule(net)
            for row in wires(net) {
                let (low, high) = limits.widths(on: row.layer)
                guard row.width < low || row.width > high else { continue }
                let key = Violation.Key(rule: r.rule, layer: row.layer, row.ref), middle = Self.routeGeometry(row.ref, in: board).middle
                var v = Violation(key: key, rule: r.name, objects: [.primitive(board.document, row.ref)], layer: row.layer, measured: row.width,
                                  required: row.width < low ? low : high, location: middle, bounds: row.frame,
                                  closest: row.width > 0 ? Self.across(row, at: middle, row.width) : nil)
                v.designator = pair.name
                found.append((key, v))
            }
        }
        // No gap and no uncoupled length (Likely): every Altium 26 report heads the kind "Uncoupled Length using the Gap Constraints"
        // (the gap range decides coupling) and none reported either: LimeSDR (21 pairs above MAXUNCOUPLEDLENGTH 0.2 mm), OpenRex (9),
        // Urukul (13 coupled rows below its 0.15 mm minimum gap), only widths.
        return found
    }
}
