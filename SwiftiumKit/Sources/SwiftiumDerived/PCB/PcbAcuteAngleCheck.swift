// The unary AcuteAngle kind (B3 rules U2). Every live track (and arc, unless the governing rule
// has CHECKTRACKSONLY) on a signal layer, not keep-out, not a pour piece, is governed by the first enabled rule by priority whose
// scope 1 matches it. A joint is two such objects of one net and layer sharing an end exactly; its included angle, seen from the
// shared point (collinear continuation = 180), must not be below MINIMUM of the highest-priority rule governing either object.
// A joint's decision reads only its two objects, so `advanced` drops the joints of the stale objects (`drop`) and decides those
// of the fresh ones at their new ends; `preview` decides the fresh ones on the fork.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND word of the AcuteAngle kind (ordinal 21).
    static let acuteAngleKinds = ["AcuteAngle"]

    public struct AcuteAngle: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// MINIMUM in degrees; CHECKTRACKSONLY (absent: FALSE).
        public let minimum: Double, tracksOnly: Bool
        public let reasons: [String]
    }

    /// Parses the AcuteAngle rules as `smdRules` parses its kinds: priority order, a refused rule (no saved fields, a missing or
    /// unreadable MINIMUM or one outside 0...180 degrees, an unreadable CHECKTRACKSONLY, an invalid scope) shadows the rules below
    /// it with a reason; unknown track or arc matches make the rule (and those below) partial.
    static func acuteAngleRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [AcuteAngle] {
        var shadow: String?, out: [AcuteAngle] = []
        for i in ordered(rules, "AcuteAngle") {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            // A Delphi exponent real (`5.00000000000000E+0001`), read as `PcbProperties.double` reads float-text. MINIMUMANGLE (the
            // S1 spelling, unobserved) only without MINIMUM (Guess).
            guard let text = PcbRuleCheck.value(rule, "MINIMUM") ?? PcbRuleCheck.value(rule, "MINIMUMANGLE"), let minimum = Double(text), (0...180).contains(minimum) else {
                refuse("MINIMUM is missing, unreadable or outside 0 to 180 degrees"); continue
            }
            let tracksOnly: Bool
            switch PcbRuleCheck.value(rule, "CHECKTRACKSONLY")?.uppercased() {
            case nil, "FALSE": tracksOnly = false
            case "TRUE": tracksOnly = true
            case let other?: refuse("CHECKTRACKSONLY \(other) is unreadable"); continue
            }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), one.unknownCount(of: [.tracks, .arcs]) > 0 {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(AcuteAngle(rule: i, name: rule.name, scope: one, minimum: minimum, tracksOnly: tracksOnly, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// ponytail: a fixed 0.01 degree tolerance (tick rounding of a drawn angle stays far below it); a rule field if one is needed.
    static let angleTolerance = 0.01

    /// An AcuteAngle object's layer, net and ends, each with the direction leaving it along the object (an arc: its tangent there,
    /// counterclockwise from the start angle); nil for anything but a live track or arc on a signal layer, not keep-out, not a pour
    /// piece. A zero-length track has no end (it forms no joint).
    static func angleEnds(_ ref: PrimitiveRef, in board: Board) -> (layer: PcbLayer, net: UInt32, ends: [(at: P64, along: SIMD2<Double>)])? {
        guard ref.kind == .tracks || ref.kind == .arcs else { return nil }
        let table = board.table(ref.kind), s = Int(ref.slot), h = table.header
        guard s < table.slotCount, table.isLive(s), PcbRuleCheck.signal(h.layer[s]), h.polygon[s] == .max, h.flags[s] & 0x0200 == 0 else { return nil }
        if ref.kind == .tracks {
            let (a, b) = Self.ends(board, s)
            guard a != b else { return (h.layer[s], h.net[s], []) }
            let d = SIMD2(Double(b.x - a.x), Double(b.y - a.y))
            return (h.layer[s], h.net[s], [(a, d), (b, -d)])
        }
        let c = board.arcs.columns, p = Self.arcEnds(board, s), start = c.startAngle[s] * .pi / 180, end = c.endAngle[s] * .pi / 180
        return (h.layer[s], h.net[s], [(p[0], SIMD2(-sin(start), cos(start))), (p[1], SIMD2(sin(end), -cos(end)))])
    }

    /// The angle between two directions leaving one point, in degrees (0...180).
    static func angle(_ u: SIMD2<Double>, _ v: SIMD2<Double>) -> Double {
        atan2(abs(u.x * v.y - u.y * v.x), u.x * v.x + u.y * v.y) * 180 / .pi
    }

    /// The AcuteAngle check of the joints of `refs` on `board` (`object`: the row as scopes see it; `near`: tracks and arcs around a
    /// box). `count`: add each governed object to its rule's objects tested. A joint (each pair once, its smallest angle when the
    /// two share both ends) is checked when either object is governed, under the higher-priority rule of the two; a rule with
    /// CHECKTRACKSONLY governs no arc and skips an arc's joints. One violation per joint below MINIMUM less the tolerance, keyed by
    /// both objects, at the shared point, measured and required in degrees. Returns the ends read (`WorkCount.drcAngles`).
    /// ponytail: exact tick equality at ends; a track ending in the middle of another track (a T without a shared vertex) forms no joint.
    @discardableResult func acuteAngles(_ refs: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, near: Near,
                                        count: Bool = true, _ pass: inout Pass) -> Int {
        guard !oracle.acuteAngles.isEmpty else { return 0 }
        let rules = oracle.acuteAngles
        var read = 0, governing: [PrimitiveRef: Int?] = [:], decided = Set<[PrimitiveRef]>()
        func govern(_ ref: PrimitiveRef) -> Int? {
            if let known = governing[ref] { return known }
            let i = object(ref).flatMap { o in rules.firstIndex { $0.scope.matches(o, itself: true) == true } }
            let g = i.flatMap { ref.kind == .arcs && rules[$0].tracksOnly ? nil : $0 }
            governing[ref] = g
            return g
        }
        for (n, ref) in refs.enumerated() {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let mine = Self.angleEnds(ref, in: board) else { continue }
            read += mine.ends.count
            if count, let g = govern(ref) { pass.counts.objectsTested[rules[g].rule] += 1 }
            guard !pass.countsOnly else { continue }
            var others = Set<PrimitiveRef>()
            for end in mine.ends { near(Self.box(end.at), mine.layer) { if $0 != ref, $0.kind == .tracks || $0.kind == .arcs { others.insert($0) } } }
            for other in others.sorted() where decided.insert(ref < other ? [ref, other] : [other, ref]).inserted {
                guard let theirs = Self.angleEnds(other, in: board), theirs.layer == mine.layer, theirs.net == mine.net else { continue }
                var best: (angle: Double, at: P64)?
                for e in mine.ends { for f in theirs.ends where e.at == f.at { let a = Self.angle(e.along, f.along); if a < best?.angle ?? .infinity { best = (a, e.at) } } }
                guard let best, let g = [govern(ref), govern(other)].compactMap({ $0 }).min(), case let r = rules[g],
                      !(r.tracksOnly && (ref.kind == .arcs || other.kind == .arcs)), best.angle < r.minimum - Self.angleTolerance else { continue }
                let key = Violation.Key(rule: r.rule, layer: mine.layer, ref, other)
                var frame = SceneBounds.empty
                for p in mine.ends + theirs.ends { frame.include(ScenePoint(x: Double(p.at.x), y: Double(p.at.y))) }
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, key.a), .primitive(board.document, key.b ?? other)], layer: mine.layer,
                                                  measured: best.angle, required: r.minimum, location: ScenePoint(x: Double(best.at.x), y: Double(best.at.y)), bounds: frame)))
            }
        }
        return read
    }

    /// The AcuteAngle full pass over every track and arc, packed once for the near-search (`WorkCount.drcAngles`: the ends read;
    /// advances do not count). Nothing without such a rule.
    mutating func fullAngles() {
        guard !oracle.acuteAngles.isEmpty else { return }
        var pass = Pass(rules: rules.count), boxes: [BoundingBox] = [], refs: [PrimitiveRef] = []
        let board = board, evaluator = evaluator
        for kind in [PrimitiveKind.tracks, .arcs] {
            let table = board.table(kind), bounds = PrimitiveBounds.reader(kind, of: board)
            for s in 0..<table.slotCount where table.isLive(s) { boxes.append(bounds(s)); refs.append(PrimitiveRef(kind, UInt32(s))) }
        }
        let tree = PackedRTree(boxes, refs)
        WorkCount.record(.drcAngles, board.document, count: acuteAngles(refs, in: board, object: { evaluator.object($0) }, near: { box, _, body in tree.forEach(intersecting: box, body) }, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }
}
