// The unary RoutingVias kind (B3 drc-run U1):. Every via with a hole is tested against the first enabled
// rule by priority whose scope matches it: its smallest land against MINWIDTH, its largest against MAXWIDTH, its hole against
// MINHOLEWIDTH and MAXHOLEWIDTH. The preferred WIDTH and HOLEWIDTH are for the router and are not checked. `PcbDrc.Hole` reads the via.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of RoutingVias (`RoutingViaStyle`: the legacy alias).
    static let routingViaKinds = ["RoutingVias", "RoutingViaStyle"]

    public struct RoutingVia: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// Ticks: the via diameter limits (MINWIDTH, MAXWIDTH) and the hole limits (MINHOLEWIDTH, MAXHOLEWIDTH); nil when not saved.
        public let lowDiameter: Double?, highDiameter: Double?, lowHole: Double?, highHole: Double?
        public let reasons: [String]
    }

    /// Parses the RoutingVias rules as `holeRules` parses the hole kinds: priority order, a refused rule (an unreadable or negative
    /// limit, a minimum above its maximum) shadows the rules below it with a reason, a scope unknown for vias makes the rule partial.
    static func routingViaRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [RoutingVia] {
        var shadow: String?, out: [RoutingVia] = []
        for i in ordered(rules, routingViaKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            var limits: [Double?] = []
            var bad: String?
            for key in ["MINWIDTH", "MAXWIDTH", "MINHOLEWIDTH", "MAXHOLEWIDTH"] {
                guard let text = PcbRuleCheck.value(rule, key) else { limits.append(nil); continue }
                guard let ticks = PcbRuleCheck.ticks(text), ticks >= 0 else { bad = "\(key) is unreadable or negative"; break }
                limits.append(ticks)
            }
            if bad == nil, limits.allSatisfy({ $0 == nil }) { bad = "no readable MINWIDTH, MAXWIDTH, MINHOLEWIDTH or MAXHOLEWIDTH" }
            if bad == nil, let low = limits[0], let high = limits[1], low > high { bad = "MINWIDTH is above MAXWIDTH" }
            if bad == nil, let low = limits[2], let high = limits[3], low > high { bad = "MINHOLEWIDTH is above MAXHOLEWIDTH" }
            if let bad { refuse(bad); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), one.unknownCount(of: [.vias]) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            // ponytail: VIASTYLE and the via templates are not read; template mode still checks the limits saved with it.
            if PcbRuleCheck.flag(rule, "USEVIATEMPLATES") { why.append("via templates are not compared") }
            out.append(RoutingVia(rule: i, name: rule.name, scope: one, lowDiameter: limits[0], highDiameter: limits[1], lowHole: limits[2], highHole: limits[3], reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The RoutingVias check of `refs`' vias on `board` (`object`: the row as scopes see it, nil to skip the ref). One violation per
    /// via: the largest deviation of the four comparisons. Returns the vias read (`WorkCount.drcVias` of a full pass). Nothing
    /// without a RoutingVias rule.
    @discardableResult func routingVias(_ refs: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        guard !oracle.routingVias.isEmpty else { return 0 }
        let copper = board.copperLayers, tolerance = PcbRuleCheck.tolerance, multi = PcbLayer(0x0103_000F)
        var vias = 0
        for (n, ref) in refs.enumerated() where ref.kind == .vias {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            // A keep-out via is not a drilled object (as `holes`).
            guard !PcbRuleCheck.isKeepout(board, ref), let via = Hole(ref, in: board, copper: copper), let object = object(ref),
                  let r = oracle.routingVias.first(where: { $0.scope.matches(object, itself: true) == true }) else { continue }
            vias += 1
            pass.counts.objectsTested[r.rule] += 1
            // (deviation, measured, required, the hole broke it)
            var worst: (Double, Double, Double, Bool)?
            func test(_ measured: Double?, below low: Double?, above high: Double?, hole: Bool) {
                guard let measured else { return }
                var found: (Double, Double)?
                if let low, measured < low - tolerance { found = (low - measured, low) }
                else if let high, measured > high + tolerance { found = (measured - high, high) }
                if let (deviation, limit) = found, deviation > worst?.0 ?? 0 { worst = (deviation, measured, limit, hole) }
            }
            let diameters = via.lands.map(\.size.x)
            test(diameters.min(), below: r.lowDiameter, above: nil, hole: false)
            test(diameters.max(), below: nil, above: r.highDiameter, hole: false)
            test(via.width, below: r.lowHole, above: r.highHole, hole: true)
            guard let (_, measured, required, hole) = worst else { continue }
            let key = Violation.Key(rule: r.rule, layer: multi, ref), c = via.center, h = measured / 2
            // The broken diameter, across the centre along x (a via's hole and lands are round).
            pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: multi, measured: measured,
                                              required: required, location: via.center, bounds: via.bounds, slot: hole,
                                              closest: h > 0 ? Violation.Closest(ScenePoint(x: c.x - h, y: c.y), ScenePoint(x: c.x + h, y: c.y)) : nil)))
        }
        return vias
    }

    /// The RoutingVias full pass over every via (`WorkCount.drcVias`: the vias read; advances do not count).
    mutating func fullVias() {
        guard !oracle.routingVias.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let vias = board.vias, evaluator = evaluator, board = board
        let refs = (0..<vias.slotCount).filter { vias.isLive($0) }.map { PrimitiveRef(.vias, UInt32($0)) }
        WorkCount.record(.drcVias, board.document, count: routingVias(refs, in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }
}
