// The unary UnpouredPolygon kind (B3 drc-run U2): "Modified Polygon". Every live polygon on a signal layer
// is governed by the first enabled rule by priority whose scope 1 matches it; it breaks the rule when it is shelved (unless
// ALLOWSHELVED) or, not shelved, when its record marks the pour not current (`Polygon.pourStale`; unless ALLOWUNPOURED or
// ALLOWMODIFIED). Its pieces do not decide it: a polygon with no piece and no state key is an empty pour (Altium 26.1.1 reports none
// of TI's 4), and via2's saved violation names its COPPERINVALIDATE polygon, copper and all. A pour moved, reshaped or given other
// fill settings in the session is marked stale too (`BoardDelta.applied`), and a landed repour clears the mark (`PcbEditingSession.land`,
// the writer then stores the record poured). The verdict reads the polygon row only,
// and a polygon row that changes rebuilds the state (`advanced` answers nil), so `advanced` and `preview` have nothing to re-decide.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND word of UnpouredPolygon (ordinal 62).
    static let unpouredPolygonKinds = ["UnpouredPolygon"]

    public struct UnpouredPolygon: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// ALLOWUNPOURED or ALLOWMODIFIED TRUE: a modified (stale) polygon is allowed. ALLOWSHELVED TRUE: a shelved one is.
        public let allowsUnpoured: Bool, allowsShelved: Bool
        public let reasons: [String]
    }

    /// Parses the UnpouredPolygon rules as `routingViaRules` parses RoutingVias: priority order; a refused rule (no saved fields, an
    /// ALLOW key other than TRUE or FALSE, an invalid scope) shadows the rules below it with a reason; a partial scope makes the
    /// rule (and those below) partial.
    static func unpouredPolygonRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [UnpouredPolygon] {
        var shadow: String?, out: [UnpouredPolygon] = []
        for i in ordered(rules, unpouredPolygonKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            var flags: [Bool] = [], bad: String?
            for key in ["ALLOWUNPOURED", "ALLOWMODIFIED", "ALLOWSHELVED"] {
                switch PcbRuleCheck.value(rule, key)?.uppercased() {
                case nil, "FALSE": flags.append(false)
                case "TRUE": flags.append(true)
                case let other?: bad = "\(key) \(other) is unreadable"
                }
                if bad != nil { break }
            }
            if let bad { refuse(bad); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            // ponytail: any unknown match makes the rule partial (the scope keeps no per-polygon unknowns); count them per polygon
            // if a corpus scope is partial for primitives only.
            if let unknown = unknown(one, 1, board) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(UnpouredPolygon(rule: i, name: rule.name, scope: one, allowsUnpoured: flags[0] || flags[1], allowsShelved: flags[2], reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The tables whose rows are a polygon's poured copper (`PcbCopper`'s unpoured test).
    static let pieceKinds: [PrimitiveKind] = [.tracks, .arcs, .regions, .shapeBasedRegions]

    /// The UnpouredPolygon violation of polygon `slot` on `board` under rule `r`, nil when clean: shelved wins over modified (one
    /// violation per polygon; `Violation.slot` says shelved). Location the outline's top-left corner (as the repour badge), bounds
    /// its vertices.
    func polygonViolation(_ slot: UInt32, _ r: PcbRuleOracle.UnpouredPolygon, in board: Board) -> (key: Violation.Key, violation: Violation)? {
        let p = board.polygons.columns, s = Int(slot), shelved = p.shelved[s]
        guard shelved ? !r.allowsShelved : p.pourStale[s] && !r.allowsUnpoured, let id = PolygonID(board.document, slot) else { return nil }
        // ponytail: the vertices' box, arc bulges left out; the outline's arc extents if a frame ever cuts one off.
        var bounds = SceneBounds.empty
        if Int(p.outline[s]) < board.shapeOutlines.count { for v in board.shapeOutlines[p.outline[s]] { bounds.include(ScenePoint(x: Double(v.x), y: Double(v.y))) } }
        let location = bounds.minX <= bounds.maxX ? ScenePoint(x: bounds.minX, y: bounds.maxY) : ScenePoint(x: 0, y: 0)
        let key = Violation.Key(rule: r.rule, layer: p.layer[s], polygon: slot)
        return (key, Violation(key: key, rule: r.name, objects: [.polygon(id)], layer: p.layer[s], measured: 0, required: 0, location: location, bounds: bounds, slot: shelved))
    }

    /// The UnpouredPolygon full pass: every live polygon read once (`WorkCount.drcPolygons`), those on signal layers governed by the
    /// first rule whose scope 1 matches them (`objectsTested`). Nothing without such a rule.
    mutating func fullPolygons() {
        guard !oracle.unpouredPolygons.isEmpty else { return }
        let p = board.polygons
        var pass = Pass(rules: rules.count), read = 0
        for s in 0..<p.slotCount where p.isLive(s) {
            read += 1
            guard PcbRuleCheck.signal(p.columns.layer[s]), let r = oracle.unpouredPolygons.first(where: { $0.scope.matches(polygon: UInt32(s)) }) else { continue }
            pass.counts.objectsTested[r.rule] += 1
            if let found = polygonViolation(UInt32(s), r, in: board) { pass.found.append(found) }
        }
        WorkCount.record(.drcPolygons, board.document, count: read)
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// Per polygon slot, the pieces `fresh` (rows of `new`) add less those `stale` (rows of `old`) take away: the polygons a piece
    /// row's old or new header names, each once (0 for a piece changed within its polygon).
    static func pieceChanges(stale: Set<PrimitiveRef>, in old: Board, fresh: Set<PrimitiveRef>, in new: Board) -> [UInt32: Int] {
        var change: [UInt32: Int] = [:]
        for (refs, board, sign) in [(stale, old, -1), (fresh, new, 1)] {
            for ref in refs where Self.pieceKinds.contains(ref.kind) {
                let t = board.table(ref.kind), s = Int(ref.slot)
                guard s < t.slotCount, t.isLive(s), case let polygon = t.header.polygon[s], polygon != .max else { continue }
                change[polygon, default: 0] += sign
            }
        }
        return change
    }

    /// `advanced`'s hook for the copper's unpoured count (`PcbCopper.unpoured`): the piece counts of the polygons the stale and
    /// fresh piece rows name move, and a stale polygon that gains its first piece or loses its last moves the count.
    mutating func advancePolygons(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, from old: Board) {
        guard copperFlags != nil else { return }
        for (slot, n) in Self.pieceChanges(stale: stale, in: old, fresh: fresh, in: board) {
            let was = polygonPieces[slot] ?? 0
            polygonPieces[slot] = was + n
            if (was == 0) != (was + n == 0), PcbCopper.pourable(board, slot) { copperUnpoured += was == 0 ? -1 : 1 }
        }
    }
}
