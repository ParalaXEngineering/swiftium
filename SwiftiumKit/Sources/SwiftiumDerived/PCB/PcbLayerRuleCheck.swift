// The unary LayerPairs and RoutingLayers kinds (B3 rules U3). LayerPairs: with ENFORCE, a blind or
// buried via whose span is no saved drill pair is a violation (`PcbDrills.ViaType.uncovered`, the Drills page's test). RoutingLayers
// a routed track or arc on a copper layer whose `<LAYER NAME>_V5` key is FALSE is a violation. Each
// object is governed by the first rule of its kind by priority whose scope 1 matches it; a decision reads only the object (and the
// board's stack), so `advanced` and `preview` decide the fresh objects again and a stack change rebuilds (`advanced` answers nil).
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words (ordinals 48 and 9).
    static let layerPairKinds = ["LayerPairs"], routingLayerKinds = ["RoutingLayers"]

    public struct LayerPair: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// ENFORCE (absent: TRUE's default; Likely).
        public let enforce: Bool
        public let reasons: [String]
    }

    public struct RoutingLayer: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// The copper layers whose key is FALSE (an absent key allows routing).
        public let forbidden: Set<PcbLayer>
        public let reasons: [String]
    }

    /// Parses both kinds, each on its own, as `routingViaRules` parses RoutingVias: priority order, a refused rule (no saved fields,
    /// an unreadable value, an invalid scope) shadows the rules below it with a reason; unknown matches make it (and those below) partial.
    static func layerRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> ([LayerPair], [RoutingLayer]) {
        func parse<T>(_ kinds: [String], _ objects: [PrimitiveKind], _ read: (PcbRules.Rule) -> Result<T, Refusal>) -> [(rule: Int, scope: PcbQueryEvaluator.Scope, value: T, reasons: [String])] {
            var shadow: String?, out: [(rule: Int, scope: PcbQueryEvaluator.Scope, value: T, reasons: [String])] = []
            for i in ordered(rules, kinds) {
                let rule = rules[i]
                var why = shadow.map { [$0] } ?? []
                func refuse(_ reason: String) {
                    refused[i] = reason
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
                }
                guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
                let value: T
                switch read(rule) {
                case .success(let v): value = v
                case .failure(let refusal): refuse(refusal.reason); continue
                }
                let one = scope(rule.scope1)
                if let invalid = invalid(one, 1) { refuse(invalid); continue }
                if let unknown = unknown(one, 1, board), one.unknownCount(of: objects) > 0 {
                    why.append(unknown)
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
                }
                out.append((i, one, value, why))
            }
            return out
        }
        let pairs = parse(layerPairKinds, [.vias]) { rule -> Result<Bool, Refusal> in
            switch PcbRuleCheck.value(rule, "ENFORCE")?.uppercased() {
            case nil, "TRUE": .success(true)
            case "FALSE": .success(false)
            case let other?: .failure(Refusal(reason: "ENFORCE \(other) is unreadable"))
            }
        }
        let routing = parse(routingLayerKinds, [.tracks, .arcs]) { rule -> Result<Set<PcbLayer>, Refusal> in
            // The old unsuffixed keys first, so a layer's `_V5` key wins (Guess). TRUE, FALSE and `Automatic` (the old keys' value,
            // allowed: Likely) on either spelling; anything else refuses the rule.
            var allowed: [PcbLayer: Bool] = [:]
            for v5 in [false, true] {
                for field in rule.native where field.key.uppercased().hasSuffix("_V5") == v5 {
                    guard let layer = PcbRuleSchema.copperLayer(ofKey: field.key) else { continue }
                    switch field.value.trimmingCharacters(in: .whitespaces).uppercased() {
                    case "TRUE", "AUTOMATIC": allowed[layer] = true
                    case "FALSE": allowed[layer] = false
                    case let other: return .failure(Refusal(reason: "\(field.key) \(other) is unreadable"))
                    }
                }
            }
            return .success(Set(allowed.filter { !$0.value }.keys))
        }
        return (pairs.map { LayerPair(rule: $0.rule, name: rules[$0.rule].name, scope: $0.scope, enforce: $0.value, reasons: $0.reasons) },
                routing.map { RoutingLayer(rule: $0.rule, name: rules[$0.rule].name, scope: $0.scope, forbidden: $0.value, reasons: $0.reasons) })
    }
}

extension PcbDrc {
    /// The LayerPairs check of `refs`' vias and the RoutingLayers check of their tracks and arcs on `board` (`object`: the row as
    /// scopes see it, nil to skip the ref). LayerPairs: a live via, not keep-out; a via whose span end is not a copper row of the
    /// board's layer stack is not tested and counted in `invalidCount` (the report's partial reason). RoutingLayers: a live track or
    /// arc on a copper layer one of the 32 V5 keys names, not keep-out, not a pour piece, not a component's. One violation per
    /// object, measured and required 0. Returns the objects read (`WorkCount.drcLayers` of a full pass).
    @discardableResult func layerRules(_ refs: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        let pairs = oracle.layerPairs, routing = oracle.routingLayers
        guard !pairs.isEmpty || !routing.isEmpty else { return 0 }
        // The Drills page's reading of the stack: its copper rows and saved drill pairs.
        let drills = pairs.isEmpty ? nil : PcbDrills(stack: board.layerStack, groups: [], rules: [])
        let copper = drills?.stack.layers.filter(\.kind.isCopper) ?? []
        var read = 0
        for (n, ref) in refs.enumerated() {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            let s = Int(ref.slot)
            if ref.kind == .vias, let drills {
                guard board.vias.isLive(s), !PcbRuleCheck.isKeepout(board, ref) else { continue }
                read += 1
                guard let object = object(ref), let r = pairs.first(where: { $0.scope.matches(object, itself: true) == true }) else { continue }
                let c = board.vias.columns, g = ViaGroup(start: c.startLayer[s].rawValue, end: c.endLayer[s].rawValue, hole: 0, diameter: 0)
                let kind = PcbDrills.kind(start: g.start, end: g.end, copper: copper)
                if r.enforce, kind == .unknown { pass.counts.invalidCount[r.rule] += 1; continue }
                pass.counts.objectsTested[r.rule] += 1
                guard r.enforce, PcbDrills.ViaType(group: g, kind: kind, pair: drills.pairs.firstIndex { PcbDrills.covers($0.low, $0.high, g) }).uncovered else { continue }
                let multi = PcbLayer(0x0103_000F), center = ScenePoint(x: Double(c.x[s]), y: Double(c.y[s])), radius = Double(c.diameter[s]) / 2
                let key = Violation.Key(rule: r.rule, layer: multi, ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: multi, measured: 0, required: 0, location: center,
                                                  bounds: SceneBounds(minX: center.x - radius, minY: center.y - radius, maxX: center.x + radius, maxY: center.y + radius),
                                                  designator: "\(Board.standardLayerName(c.startLayer[s])) to \(Board.standardLayerName(c.endLayer[s]))")))
            } else if ref.kind == .tracks || ref.kind == .arcs, !routing.isEmpty {
                let table = board.table(ref.kind), h = table.header
                // ponytail: copper layers beyond the 32 V5 ids are not governed (no sample saves a key for them).
                guard s < table.slotCount, table.isLive(s), PcbRuleCheck.copperKey(h.layer[s]) != nil, h.flags[s] & 0x0200 == 0,
                      !board.polygons.isLive(Int(h.polygon[s])), !board.components.isLive(Int(h.component[s])) else { continue }
                read += 1
                guard let object = object(ref), let r = routing.first(where: { $0.scope.matches(object, itself: true) == true }) else { continue }
                pass.counts.objectsTested[r.rule] += 1
                let layer = h.layer[s]
                guard r.forbidden.contains(layer) else { continue }
                let (at, frame) = Self.middle(ref, in: board)
                let key = Violation.Key(rule: r.rule, layer: layer, ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: layer, measured: 0, required: 0, location: at, bounds: frame)))
            }
        }
        return read
    }

    /// A track's or arc's middle (the arc's at half its sweep) and its centreline's bounds.
    static func middle(_ ref: PrimitiveRef, in board: Board) -> (ScenePoint, SceneBounds) {
        let s = Int(ref.slot)
        var frame = SceneBounds.empty
        if ref.kind == .tracks {
            let (a, b) = Self.ends(board, s)
            frame.include(ScenePoint(x: Double(a.x), y: Double(a.y))); frame.include(ScenePoint(x: Double(b.x), y: Double(b.y)))
            return (ScenePoint(x: Double(a.x + b.x) / 2, y: Double(a.y + b.y) / 2), frame)
        }
        let c = board.arcs.columns, r = Double(c.radius[s])
        var sweep = (c.endAngle[s] - c.startAngle[s]).truncatingRemainder(dividingBy: 360)
        if sweep <= 0 { sweep += 360 }
        let middle = (c.startAngle[s] + sweep / 2) * .pi / 180
        for p in Self.arcEnds(board, s) { frame.include(ScenePoint(x: Double(p.x), y: Double(p.y))) }
        let at = ScenePoint(x: Double(c.centerX[s]) + r * cos(middle), y: Double(c.centerY[s]) + r * sin(middle))
        frame.include(at)
        return (at, frame)
    }

    /// Both kinds' full pass over every via (LayerPairs) and every track and arc (RoutingLayers) (`WorkCount.drcLayers`: the objects
    /// read; advances do not count). Nothing without such a rule.
    mutating func fullLayers() {
        guard !oracle.layerPairs.isEmpty || !oracle.routingLayers.isEmpty else { return }
        var pass = Pass(rules: rules.count), refs: [PrimitiveRef] = []
        let board = board, evaluator = evaluator
        for kind in (oracle.layerPairs.isEmpty ? [] : [PrimitiveKind.vias]) + (oracle.routingLayers.isEmpty ? [] : [.tracks, .arcs]) {
            let table = board.table(kind)
            for s in 0..<table.slotCount where table.isLive(s) { refs.append(PrimitiveRef(kind, UInt32(s))) }
        }
        WorkCount.record(.drcLayers, board.document, count: layerRules(refs, in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }
}
