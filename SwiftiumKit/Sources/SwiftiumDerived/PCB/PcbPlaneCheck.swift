// The unary PlaneClearance kind (drc-planes U1): (Power Plane Clearance). A hole not connected to the plane
// copper around it gets the plane artwork's clearance flash (hole + 2 x CLEARANCE), so it meets the rule by construction:
// tested, never failing. A plated hole joined to a split-plane region of its net (`Planes.join`) has no flash: every other region of
// another net on that plane must keep CLEARANCE from the hole edge. `PcbDrc.Hole` reads the hole.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of PlaneClearance (`PowerPlaneClearance`: the legacy alias).
    static let planeClearanceKinds = ["PlaneClearance", "PowerPlaneClearance"]

    public struct PlaneClearance: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// CLEARANCE in ticks.
        public let clearance: Double
        public let reasons: [String]
    }

    /// Parses the PlaneClearance rules as `routingViaRules` parses RoutingVias: priority order, a refused rule (no saved fields,
    /// CLEARANCE missing, unreadable or negative) shadows the rules below it, a scope unknown for pads or vias makes the rule
    /// partial. NETSCOPE is not read (a `DifferentNets` PlaneClearance still applies).
    static func planeClearanceRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [PlaneClearance] {
        var shadow: String?, out: [PlaneClearance] = []
        for i in ordered(rules, planeClearanceKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            guard let text = PcbRuleCheck.value(rule, "CLEARANCE") else { refuse("no saved CLEARANCE"); continue }
            guard let clearance = PcbRuleCheck.ticks(text), clearance >= 0 else { refuse("CLEARANCE is unreadable or negative"); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), one.unknownCount(of: [.pads, .vias]) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(PlaneClearance(rule: i, name: rule.name, scope: one, clearance: clearance, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// The PlaneClearance check of `refs`' pads and vias on `board` (`object`: the row as scopes see it, nil to skip the ref). A
    /// holed object (not keep-out, not mechanical) whose drill span crosses an internal plane is tested under the first rule whose
    /// scope matches it. On each plane where it is joined to a split-plane region (plated, of the region's net, not NoConnect),
    /// the other regions whose net differs (no-net ones included) are measured: a region not holding the hole centre from its
    /// saved outline, a region holding it (an ancestor by nesting) from the owner region's outline. One violation per (hole,
    /// plane): the closest such copper below CLEARANCE. Returns the holes tested (`WorkCount.drcPlaneHoles` of a full pass).
    @discardableResult func planeHoles(_ refs: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        guard !oracle.planeClearances.isEmpty, !planes.positions.isEmpty else { return 0 }
        let copper = board.copperLayers, tolerance = PcbRuleCheck.tolerance, whole = 0...max(0, copper.count - 1)
        let planeLayers = planes.positions.sorted { $0.key.rawValue < $1.key.rawValue }
        func ticks(_ ring: [ScenePoint]) -> [P64] { ring.map { P64(Int64($0.x.rounded()), Int64($0.y.rounded())) } }
        var tested = 0
        for (n, ref) in refs.enumerated() where ref.kind == .pads || ref.kind == .vias {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard !PcbRuleCheck.isKeepout(board, ref), let hole = Hole(ref, in: board, copper: copper) else { continue }
            let span = hole.span ?? whole, layers = planeLayers.filter { span.contains($0.value) }.map(\.key)
            guard !layers.isEmpty, let object = object(ref), let r = oracle.planeClearances.first(where: { $0.scope.matches(object, itself: true) == true }) else { continue }
            tested += 1
            pass.counts.objectsTested[r.rule] += 1
            let s = Int(ref.slot), via = ref.kind == .vias
            // A via whose span leaves the stack joins no plane in the copper graph (`PcbDrc.node`): not joined here either.
            guard hole.plated, hole.span != nil, r.clearance > tolerance,
                  let net = NetID(board.document, via ? board.vias.header.net[s] : board.pads.header.net[s]),
                  !planes.clears(ref.kind, { via ? board.vias.columns.row(at: s, document: board.document).header : board.pads.columns.row(at: s, document: board.document).header }, board: board)
            else { continue }
            let drill = hole.outline, c = hole.center
            for layer in layers {
                guard let owner = planes.join(layer, net, c), owner >= 0, let list = planes.regions[layer] else { continue }
                var worst: (d: Double, at: P64, net: NetID?, other: Shape)?
                for (j, region) in list.enumerated() where j != owner && region.net != net {
                    let b = region.bounds
                    let inside = c.x >= b.minX && c.x <= b.maxX && c.y >= b.minY && c.y <= b.maxY && SceneTriangulation.contains(c, in: region.ring)
                    guard inside || hole.drill.overlaps(b, grow: r.clearance) else { continue }
                    // Inside: the region's copper starts at the owner's outline (even-odd: the region less the owner).
                    let other = Shape(.polygon(rings: inside ? [ticks(region.ring), ticks(list[owner].ring)] : [ticks(region.ring)], nonZero: false))
                    let (d, at) = SwiftiumGeometry.closest(drill, other)
                    if d < r.clearance - tolerance, d < worst?.d ?? .infinity { worst = (d, at, region.net, other) }
                }
                guard let worst else { continue }
                let key = Violation.Key(rule: r.rule, layer: layer, ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: layer, measured: worst.d, required: r.clearance,
                                                  location: Self.edgePoint(hole, toward: worst.at, overlapping: worst.d == 0), bounds: hole.drill,
                                                  designator: worst.net.map { board.nets.columns.name[Int($0.slot)] },
                                                  closest: worst.d > 0 ? Self.shapeEnds(drill, worst.other) : nil)))
            }
        }
        return tested
    }

    /// The point of `hole`'s edge facing `at` (the midpoint of the closest core points `closest` gives): out from the core point
    /// nearest `at` by half the hole width. `at` itself when overlapping, or for a square hole.
    /// ponytail: the core point is `at` projected on the slot axis, exact for round holes; a slot's is a few ticks off at an angle.
    static func edgePoint(_ hole: Hole, toward at: P64, overlapping: Bool) -> ScenePoint {
        let p = ScenePoint(x: Double(at.x), y: Double(at.y))
        guard !overlapping, hole.shape != 1 else { return p }
        let a = hole.rotation * .pi / 180, (ux, uy) = (cos(a), sin(a)), e = hole.shape == 2 ? (hole.length - hole.width) / 2 : 0
        let t = max(-e, min(e, (p.x - hole.center.x) * ux + (p.y - hole.center.y) * uy))
        let core = ScenePoint(x: hole.center.x + t * ux, y: hole.center.y + t * uy), dx = p.x - core.x, dy = p.y - core.y, len = (dx * dx + dy * dy).squareRoot()
        return len > 0 ? ScenePoint(x: core.x + dx / len * hole.width / 2, y: core.y + dy / len * hole.width / 2) : p
    }

    /// The PlaneClearance full pass over every pad and via (`WorkCount.drcPlaneHoles`: the holes tested; advances do not count).
    mutating func fullPlaneHoles() {
        guard !oracle.planeClearances.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let (pads, vias) = (board.pads, board.vias), evaluator = evaluator, board = board
        let refs = (0..<pads.slotCount).filter { pads.isLive($0) }.map { PrimitiveRef(.pads, UInt32($0)) }
            + (0..<vias.slotCount).filter { vias.isLive($0) }.map { PrimitiveRef(.vias, UInt32($0)) }
        WorkCount.record(.drcPlaneHoles, board.document, count: planeHoles(refs, in: board, object: { evaluator.object($0) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }
}
