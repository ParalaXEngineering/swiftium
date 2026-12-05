// The unary hole kinds (B3 drc-holes A1): HoleSize and MinimumAnnularRing
// on vias and holed pads. `PcbDrc.Hole` reads one object's hole and copper lands once; the full pass, `advanced`, `counted`
// and `preview` call `holes(_:in:object:_:)` for their pads and vias as they call `width` for their tracks and arcs.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of HoleSize (`MaxMinHoleSize`: the legacy alias).
    static let holeSizeKinds = ["HoleSize", "MaxMinHoleSize"]

    public struct HoleSize: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// ABSOLUTEVALUES (absent: TRUE): `low`/`high` are MINLIMIT/MAXLIMIT in ticks, else MINPERCENT/MAXPERCENT of the land.
        public let absolute: Bool
        public let low: Double, high: Double
        public let reasons: [String]
    }

    public struct AnnularRing: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// MINIMUMRING in ticks.
        public let minimum: Double
        public let reasons: [String]
    }

    public struct HoleGap: Sendable {
        public let rule: Int
        public let name: String
        let scope1: PcbQueryEvaluator.Scope, scope2: PcbQueryEvaluator.Scope
        /// GAP in ticks.
        public let gap: Double
        /// ALLOWSTACKEDMICROVIAS (absent: TRUE): two vias whose drill spans share exactly one copper layer are not checked.
        public let allowStacked: Bool
        public let reasons: [String]
    }

    struct Refusal: Error { let reason: String }

    /// The hole rules' positions and own reasons, HoleSize first, HoleToHoleClearance last.
    var holeRules: [(rule: Int, reasons: [String])] {
        holeSizes.map { ($0.rule, $0.reasons) } + rings.map { ($0.rule, $0.reasons) } + holeGaps.map { ($0.rule, $0.reasons) }
            + routingVias.map { ($0.rule, $0.reasons) }
            + unpouredPolygons.map { ($0.rule, $0.reasons) } + netLengths.map { ($0.rule, $0.reasons) } + matchedLengths.map { ($0.rule, $0.reasons) }
            + planeClearances.map { ($0.rule, $0.reasons) }
            + polygonConnects.map { ($0.rule, $0.reasons) }
            + (smdVias + smdCorners).map { ($0.rule, $0.reasons) }
            + acuteAngles.map { ($0.rule, $0.reasons) }
            + layerPairs.map { ($0.rule, $0.reasons) } + routingLayers.map { ($0.rule, $0.reasons) }
    }

    /// Parses the HoleSize, MinimumAnnularRing and HoleToHoleClearance rules as `init` parses Width: priority order, a refused rule
    /// shadows the rules below it with a reason, a scope unknown for pads or vias makes the rule (and those below) partial.
    static func holeRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String])
        -> (sizes: [HoleSize], rings: [AnnularRing], gaps: [HoleGap]) {
        func parse<V, T>(_ kinds: [String], binary: Bool = false, _ read: (PcbRules.Rule) -> Swift.Result<V, Refusal>, _ make: (Int, PcbRules.Rule, PcbQueryEvaluator.Scope, V, [String]) -> T) -> [T] {
            var shadow: String?, out: [T] = []
            for i in ordered(rules, kinds) {
                let rule = rules[i]
                var why = shadow.map { [$0] } ?? []
                func refuse(_ reason: String) {
                    refused[i] = reason
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
                }
                guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
                let values: V
                switch read(rule) {
                case .success(let v): values = v
                case .failure(let refusal): refuse(refusal.reason); continue
                }
                let one = scope(rule.scope1), all = binary ? [one, scope(rule.scope2)] : [one]
                if let invalid = all.enumerated().lazy.compactMap({ invalid($1, $0 + 1) }).first { refuse(invalid); continue }
                for (n, s) in all.enumerated() {
                    guard let unknown = unknown(s, n + 1, board), s.unknownCount(of: [.pads, .vias]) > 0 else { continue }
                    why.append(unknown)
                    if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
                }
                out.append(make(i, rule, one, values, why))
            }
            return out
        }
        let sizes = parse(holeSizeKinds, { rule -> Swift.Result<(Bool, Double, Double), Refusal> in
            let absolute: Bool
            switch PcbRuleCheck.value(rule, "ABSOLUTEVALUES")?.uppercased() {
            case nil, "TRUE": absolute = true
            case "FALSE": absolute = false
            case let other?: return .failure(Refusal(reason: "the measurement method (ABSOLUTEVALUES \(other)) is unreadable"))
            }
            let (lowKey, highKey) = absolute ? ("MINLIMIT", "MAXLIMIT") : ("MINPERCENT", "MAXPERCENT")
            func read(_ key: String) -> Double? {
                absolute ? PcbRuleCheck.ticks(PcbRuleCheck.value(rule, key)) : PcbRuleCheck.value(rule, key).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
            }
            guard let low = read(lowKey), let high = read(highKey), low >= 0, high >= 0 else { return .failure(Refusal(reason: "no readable \(lowKey) and \(highKey)")) }
            guard low <= high else { return .failure(Refusal(reason: "\(lowKey) is above \(highKey)")) }
            return .success((absolute, low, high))
        }, { i, rule, scope, v, why in HoleSize(rule: i, name: rule.name, scope: scope, absolute: v.0, low: v.1, high: v.2, reasons: why) })
        let rings = parse(["MinimumAnnularRing"], { rule -> Swift.Result<Double, Refusal> in
            guard let minimum = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "MINIMUMRING")), minimum >= 0 else { return .failure(Refusal(reason: "no readable MINIMUMRING")) }
            return .success(minimum)
        }, { i, rule, scope, minimum, why in AnnularRing(rule: i, name: rule.name, scope: scope, minimum: minimum, reasons: why) })
        // NETSCOPE is not read: holes are mechanical, every net pair is checked, one net included (Likely).
        let gaps = parse(["HoleToHoleClearance"], binary: true, { rule -> Swift.Result<(Double, Bool), Refusal> in
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "GAP")), gap >= 0 else { return .failure(Refusal(reason: "no readable GAP")) }
            switch PcbRuleCheck.value(rule, "ALLOWSTACKEDMICROVIAS")?.uppercased() {
            case nil, "TRUE": return .success((gap, true))
            case "FALSE": return .success((gap, false))
            case let other?: return .failure(Refusal(reason: "ALLOWSTACKEDMICROVIAS \(other) is unreadable"))
            }
        }, { i, rule, one, v, why in HoleGap(rule: i, name: rule.name, scope1: one, scope2: scope(rule.scope2), gap: v.0, allowStacked: v.1, reasons: why) })
        return (sizes, rings, gaps)
    }
}

extension PcbDrc {
    /// One pad's or via's hole and its copper lands, read once for every hole kind (HoleToHoleClearance reuses it).
    struct Hole {
        struct Land { let layer: PcbLayer, center: ScenePoint, size: ScenePoint, rotation: Double }
        let ref: PrimitiveRef
        /// The object's layer (Multi-Layer for vias and through-hole pads): a violation's layer when no single land decides it.
        let layer: PcbLayer
        let center: ScenePoint
        /// Ticks: the hole width (round diameter, square side, slot width) and its largest dimension (slot length, else the width).
        let width: Double, length: Double
        /// 0 round, 1 square, 2 slot; degrees counter-clockwise (pad rotation plus slot rotation).
        let shape: UInt8, rotation: Double
        let plated: Bool
        /// The copper stack positions (`board.copperLayers`) the hole crosses: a via's start..end, a pad's whole stack; nil when a
        /// via's end layer is not in the stack (`PCBPadDrill.viaSpan`).
        let span: ClosedRange<Int>?
        /// The land on each signal layer it has one on, as the scene draws it (removed and hole-only lands left out).
        let lands: [Land]
        /// What the percent mode measures against: a via's diameter, a pad's smallest land dimension; nil for a pad without lands.
        let reference: Double?

        /// Nil for SMD pads, mechanical-layer pads (`PCBPadDrill.isMechanical`, not drilled) and holeless vias.
        init?(_ ref: PrimitiveRef, in board: Board, copper: [PcbLayer]) {
            let s = Int(ref.slot), top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
            var lands: [Land] = []
            switch ref.kind {
            case .vias:
                guard board.vias.isLive(s), board.vias.columns.holeSize[s] > 0 else { return nil }
                let r = board.vias.columns.row(at: s, document: board.document)
                center = ScenePoint(x: Double(r.x), y: Double(r.y))
                layer = r.header.layer; width = Double(r.holeSize); length = width; shape = 0; rotation = 0; plated = true
                span = PCBPadDrill.viaSpan(r) { copper.firstIndex(of: $0) }
                for i in span.map { Array($0) } ?? [] where PcbRuleCheck.signal(copper[i]) {
                    let on = copper[i]
                    if on != top, on != bottom, r.landRemoved(on: on) == true { continue }
                    // Per-layer diameters (a non-simple stack mode) where saved, else the via's diameter.
                    let d = Via.slot(on).flatMap { k in r.layerDiameters.flatMap { Int(k) < $0.count && $0[Int(k)] > 0 ? $0[Int(k)] : nil } } ?? r.diameter
                    if d > 0 { lands.append(Land(layer: on, center: center, size: ScenePoint(x: Double(d), y: Double(d)), rotation: 0)) }
                }
                reference = r.diameter > 0 ? Double(r.diameter) : nil
            case .pads:
                guard board.pads.isLive(s), board.pads.columns.holeSize[s] > 0, !PCBPadDrill.isMechanical(board.pads.header.layer[s]) else { return nil }
                let r = board.pads.columns.row(at: s, document: board.document)
                let stack = r.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
                center = ScenePoint(x: Double(r.x), y: Double(r.y))
                layer = r.header.layer; plated = r.plated; shape = stack?.holeShape ?? 0
                // As the scene and the NC drill read the hole: a slot is its saved length long, never shorter than its width.
                width = Double(r.holeSize); length = shape == 2 ? Double(max(r.holeSize, stack?.slotLength ?? 0)) : width
                rotation = r.rotation + (stack?.slotRotation ?? 0)
                span = copper.isEmpty ? nil : 0...(copper.count - 1)
                let multi = r.header.layer.rawValue == 0x0103_000F
                let mask = multi ? SpatialIndex.copperMask(.pads, s, of: board, copper: copper) : nil
                for on in multi ? copper : [r.header.layer] where PcbRuleCheck.signal(on) {
                    guard case let .pad(c, size, angle, _, _)? = PcbCopper.rowGeometry(ref, on: on, of: board, copper: copper, mask: mask), size.x > 0, size.y > 0 else { continue }
                    lands.append(Land(layer: on, center: c, size: size, rotation: angle))
                }
                reference = lands.map { min($0.size.x, $0.size.y) }.min()
            default: return nil
            }
            self.ref = ref; self.lands = lands
        }

        /// The annular ring on `land`, ticks: per land axis, half the land less the hole's half extent on that axis less the hole
        /// offset on it; the smaller axis. A slot or square hole turned against the land is taken by its extent on the land axes.
        /// ponytail: axis extents, exact for the usual round, square and oval lands and holes aligned with them; a corner-to-corner
        /// distance (rectangular land around a turned slot, rounded corners) would need the kernel's outline gap.
        func ring(_ land: Land) -> Double {
            let a = land.rotation * .pi / 180, dx = land.center.x - center.x, dy = land.center.y - center.y
            let ox = abs(dx * cos(a) + dy * sin(a)), oy = abs(-dx * sin(a) + dy * cos(a))
            let (hx, hy) = extents(land)
            return min(land.size.x / 2 - hx - ox, land.size.y / 2 - hy - oy)
        }

        /// The hole's half extents on `land`'s axes.
        func extents(_ land: Land) -> (Double, Double) {
            let t = (rotation - land.rotation) * .pi / 180, (c, s) = (abs(cos(t)), abs(sin(t)))
            switch shape {
            case 1: return (width / 2 * (c + s), width / 2 * (c + s))
            case 2: let e = (length - width) / 2; return (e * c + width / 2, e * s + width / 2)
            default: return (width / 2, width / 2)
            }
        }

        /// The ring's two ends on `land` (drc-view U3): on the axis `ring` takes, through the hole centre, from the hole's extent to
        /// the land's edge on the offset side; their distance is `ring(land)`. Nil when the ring is not positive.
        func ringEnds(_ land: Land) -> Violation.Closest? {
            let a = land.rotation * .pi / 180, (hx, hy) = extents(land)
            let ends = [(cos(a), sin(a), land.size.x / 2, hx), (-sin(a), cos(a), land.size.y / 2, hy)].map { ux, uy, half, h in
                let d = (center.x - land.center.x) * ux + (center.y - land.center.y) * uy, side: Double = d < 0 ? -1 : 1
                func at(_ t: Double) -> ScenePoint { ScenePoint(x: center.x + t * ux, y: center.y + t * uy) }
                return (half - h - abs(d), at(side * h), at(side * half - d))
            }
            let m = ends[1].0 < ends[0].0 ? ends[1] : ends[0]
            return m.0 > 0 ? Violation.Closest(m.1, m.2) : nil
        }

        /// The two ends of the hole's width (across its axis) or, `along`, of its length, through its centre.
        func span(along: Bool) -> Violation.Closest {
            let a = rotation * .pi / 180, (ux, uy) = along ? (cos(a), sin(a)) : (-sin(a), cos(a)), h = (along ? length : width) / 2
            return Violation.Closest(ScenePoint(x: center.x - ux * h, y: center.y - uy * h), ScenePoint(x: center.x + ux * h, y: center.y + uy * h))
        }

        /// The hole alone (a turned square reaches half its diagonal): the HoleToHoleClearance neighbour search and pair count.
        var drill: SceneBounds {
            let r = shape == 1 ? width * 0.5.squareRoot() : length / 2
            return SceneBounds(minX: center.x - r, minY: center.y - r, maxX: center.x + r, maxY: center.y + r)
        }

        /// The hole for the kernel, in whole ticks: a circle, a stadium along `rotation`, a square turned with it.
        var outline: Shape {
            let a = rotation * .pi / 180, (c, s) = (cos(a), sin(a))
            func p(_ x: Double, _ y: Double) -> P64 { P64(Int64((center.x + x * c - y * s).rounded()), Int64((center.y + x * s + y * c).rounded())) }
            let h = width / 2, e = shape == 2 ? (length - width) / 2 : 0
            return shape == 1 ? Shape(.convex([p(-h, -h), p(h, -h), p(h, h), p(-h, h)])) : Shape(.segment(p(-e, 0), p(e, 0)), radius: Int64(h.rounded()))
        }

        /// The hole and its lands, to frame a violation.
        var bounds: SceneBounds {
            var b = SceneBounds.empty
            b.include(ScenePoint(x: center.x - length / 2, y: center.y - length / 2)); b.include(ScenePoint(x: center.x + length / 2, y: center.y + length / 2))
            for land in lands {
                let a = land.rotation * .pi / 180, (c, s) = (abs(cos(a)), abs(sin(a)))
                let ex = c * land.size.x / 2 + s * land.size.y / 2, ey = s * land.size.x / 2 + c * land.size.y / 2
                b.include(ScenePoint(x: land.center.x - ex, y: land.center.y - ey)); b.include(ScenePoint(x: land.center.x + ex, y: land.center.y + ey))
            }
            return b
        }
    }

    /// The HoleSize and MinimumAnnularRing checks of `refs`' pads and vias on `board` (`object`: the row as scopes see it, nil to
    /// skip the ref). Returns the holed objects read (`WorkCount.drcHoles` of a full pass). Nothing without a hole rule.
    @discardableResult func holes(_ refs: some Sequence<PrimitiveRef>, in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) -> Int {
        guard !oracle.holeSizes.isEmpty || !oracle.rings.isEmpty else { return 0 }
        let copper = board.copperLayers, tolerance = PcbRuleCheck.tolerance
        var holed = 0
        for (n, ref) in refs.enumerated() where ref.kind == .pads || ref.kind == .vias {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            // A keep-out pad or via is not a drilled object (Likely, as Width skips keep-out tracks).
            guard !PcbRuleCheck.isKeepout(board, ref), let hole = Hole(ref, in: board, copper: copper), let object = object(ref) else { continue }
            holed += 1
            func report(_ rule: Int, _ name: String, _ layer: PcbLayer, _ measured: Double, _ required: Double, _ ends: @autoclosure () -> Violation.Closest?) {
                let key = Violation.Key(rule: rule, layer: layer, ref)
                pass.found.append((key, Violation(key: key, rule: name, objects: [.primitive(board.document, ref)], layer: layer, measured: measured,
                                                  required: required, location: hole.center, bounds: hole.bounds, slot: hole.shape == 2,
                                                  closest: measured > 0 ? ends() : nil)))
            }
            if let r = oracle.holeSizes.first(where: { $0.scope.matches(object, itself: true) == true }) {
                pass.counts.objectsTested[r.rule] += 1
                // Absolute: the minimum against the width, the maximum against the largest dimension (Likely). Percent: the width
                // against the land (Guess); a pad without lands is counted, not measured.
                let land = r.absolute ? 1 : hole.reference.map { $0 / 100 }
                if let land {
                    let (low, high, big) = (r.low * land, r.high * land, r.absolute ? hole.length : hole.width)
                    if hole.width < low - tolerance { report(r.rule, r.name, hole.layer, hole.width, low, hole.span(along: false)) }
                    else if big > high + tolerance { report(r.rule, r.name, hole.layer, big, high, hole.span(along: r.absolute)) }
                }
            }
            // drc-view U4 (a real board, Altium 2026-09-28 report 0 on 12 such mounting holes): an unplated pad's land no bigger than its
            // hole (land = hole) is no copper ring, so it is not measured; a plated pad's stays measured.
            let ringed = hole.plated ? hole.lands : hole.lands.filter { min($0.size.x, $0.size.y) > hole.width + tolerance }
            if let r = oracle.rings.first(where: { $0.scope.matches(object, itself: true) == true }), !ringed.isEmpty {
                pass.counts.objectsTested[r.rule] += 1
                let rings = ringed.map(hole.ring)
                let i = rings.indices.min { rings[$0] < rings[$1] }!
                if rings[i] < r.minimum - tolerance {
                    let layer = rings.count > 1 && rings.allSatisfy({ $0 - rings[i] < 0.5 }) ? hole.layer : ringed[i].layer
                    report(r.rule, r.name, layer, rings[i], r.minimum, hole.ringEnds(ringed[i]))
                }
            }
        }
        return holed
    }

    /// The hole kinds' full pass over every pad and via (`WorkCount.drcHoles`: the holed objects read; `drcHolePairs`: the hole
    /// pairs HoleToHoleClearance met; advances do not count).
    mutating func fullHoles() {
        guard !oracle.holeSizes.isEmpty || !oracle.rings.isEmpty || !oracle.holeGaps.isEmpty else { return }
        var pass = Pass(rules: rules.count)
        let (pads, vias) = (board.pads, board.vias), evaluator = evaluator, board = board
        let refs = (0..<pads.slotCount).filter { pads.isLive($0) }.map { PrimitiveRef(.pads, UInt32($0)) }
            + (0..<vias.slotCount).filter { vias.isLive($0) }.map { PrimitiveRef(.vias, UInt32($0)) }
        if !oracle.holeSizes.isEmpty || !oracle.rings.isEmpty {
            WorkCount.record(.drcHoles, board.document, count: holes(refs, in: board, object: { evaluator.object($0) }, &pass))
        }
        if !oracle.holeGaps.isEmpty {
            let copper = board.copperLayers, drills = refs.compactMap { ref in Hole(ref, in: board, copper: copper).map { (ref, $0.drill) } }
            // ponytail: PrimitiveRef carries the holed object itself; each hole is read again by `holePairs` (once per object).
            let tree = PackedRTree(drills.map { Self.box($0.1, grow: 0) }, drills.map(\.0))
            WorkCount.record(.drcHolePairs, board.document, count: holePairs(drills.map(\.0), in: board, object: { evaluator.object($0) },
                                                                             near: { tree.forEach(intersecting: $0, $1) }, &pass))
        }
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// The kernel's closest boundary points of two shapes (`closestEnds`) as a violation's closest points.
    static func shapeEnds(_ x: Shape, _ y: Shape) -> Violation.Closest? {
        closestEnds(x, y).map { Violation.Closest(ScenePoint(x: $0.0.x, y: $0.0.y), ScenePoint(x: $0.1.x, y: $0.1.y)) }
    }

    /// The pads and vias `index` files near a box, then `extra` (a preview's refs the committed index does not place yet).
    static func holed(_ index: SpatialIndex, plus extra: [PrimitiveRef] = []) -> (BoundingBox, (PrimitiveRef) -> Void) -> Void {
        let layers = index.layers
        return { box, body in
            for layer in layers { index.forEach(on: layer, intersecting: box) { if $0.kind == .pads || $0.kind == .vias { body($0) } } }
            extra.forEach(body)
        }
    }

    /// The HoleToHoleClearance check of `refs`' holes on `board` (`object`: the row as scopes see it): each against the pads and
    /// vias `near` lists around its hole grown by the largest GAP, a pair of two `refs` once. A pair is governed by the first rule
    /// whose scopes match it either way round; checked when the drill spans share a copper layer (a nil span is the whole stack;
    /// two vias sharing exactly one are stacked: skipped under ALLOWSTACKEDMICROVIAS), counted when the holes come within its GAP.
    /// Returns the pairs met (both holes read).
    @discardableResult func holePairs(_ refs: [PrimitiveRef], in board: Board, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?,
                                      near: (BoundingBox, (PrimitiveRef) -> Void) -> Void, _ pass: inout Pass) -> Int {
        guard let reach = oracle.holeGaps.map(\.gap).max() else { return 0 }
        let copper = board.copperLayers, tolerance = PcbRuleCheck.tolerance, multi = PcbLayer(0x0103_000F), whole = 0...max(0, copper.count - 1)
        var read: [PrimitiveRef: (hole: Hole, object: PcbQueryEvaluator.Object)?] = [:]
        func hole(_ ref: PrimitiveRef) -> (hole: Hole, object: PcbQueryEvaluator.Object)? {
            if let h = read[ref] { return h }
            // A keep-out pad or via is not a drilled object (as `holes`).
            let h = PcbRuleCheck.isKeepout(board, ref) ? nil : Hole(ref, in: board, copper: copper).flatMap { h in object(ref).map { (h, $0) } }
            read[ref] = h
            return h
        }
        let mine = Set(refs)
        var met = 0
        for (n, a) in refs.enumerated() where a.kind == .pads || a.kind == .vias {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let A = hole(a) else { continue }
            var others = Set<PrimitiveRef>()
            near(Self.box(A.hole.drill, grow: reach)) { b in if b != a, !mine.contains(b) || a < b { others.insert(b) } }
            for b in others.sorted() {
                guard let B = hole(b) else { continue }
                met += 1
                let (p, q) = (A.hole.span ?? whole, B.hole.span ?? whole)
                let shared = min(p.upperBound, q.upperBound) - max(p.lowerBound, q.lowerBound) + 1
                func matched(_ s: PcbQueryEvaluator.Scope, _ o: PcbQueryEvaluator.Object) -> Bool { s.matches(o) == true }
                guard shared > 0, let r = oracle.holeGaps.first(where: { r in
                    matched(r.scope1, A.object) && matched(r.scope2, B.object) || matched(r.scope1, B.object) && matched(r.scope2, A.object)
                }), !(r.allowStacked && shared == 1 && a.kind == .vias && b.kind == .vias), A.hole.drill.overlaps(B.hole.drill, grow: r.gap) else { continue }
                pass.counts.pairsTested[r.rule] += 1
                guard !pass.countsOnly, r.gap > tolerance else { continue }
                // Measured in the key's order, so a live pass meets the same value and marker as a full one.
                let key = Violation.Key(rule: r.rule, layer: multi, a, b), (P, Q) = key.a == a ? (A.hole, B.hole) : (B.hole, A.hole)
                let (x, y) = (P.outline, Q.outline), verdict = relation(x, y, need: Int64((r.gap - tolerance).rounded()))
                guard verdict != .clear else { continue }
                let (d, at) = SwiftiumGeometry.closest(x, y)
                if verdict == .uncertain, d >= r.gap - tolerance { continue }
                var frame = P.bounds
                frame.include(Q.bounds)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, P.ref), .primitive(board.document, Q.ref)], layer: multi,
                                                  measured: d, required: r.gap, location: ScenePoint(x: Double(at.x), y: Double(at.y)), bounds: frame,
                                                  closest: d > 0 ? Self.shapeEnds(x, y) : nil)))
            }
        }
        return met
    }
}

extension PcbRuleCheck {
    /// Whether rules of `kind` test one object (Width and the hole kinds: "Objects tested"), not pairs.
    public static func unary(_ kind: String) -> Bool {
        (["Width", "MinimumAnnularRing", "BoardOutlineClearance", "NetAntennae", "SilkToBoardRegionClearance"] + PcbRuleOracle.holeSizeKinds + PcbRuleOracle.heightKinds + PcbRuleOracle.routingViaKinds + PcbRuleOracle.unpouredPolygonKinds + PcbRuleOracle.lengthKinds + PcbRuleOracle.matchedLengthKinds + PcbRuleOracle.diffPairKinds + PcbRuleOracle.planeClearanceKinds + PcbRuleOracle.polygonConnectKinds + PcbRuleOracle.smdKinds + PcbRuleOracle.acuteAngleKinds + PcbRuleOracle.layerPairKinds + PcbRuleOracle.routingLayerKinds + PcbRuleOracle.roomKinds).contains { $0.caseInsensitiveCompare(kind) == .orderedSame }
    }

    /// One violation in words, lengths in mil (rounded to 0.001): "Hole 8 mil is below the 10 mil minimum" ("Slot" for a slot).
    public static func sentence(_ v: Violation, kind: String) -> String {
        // Length and MatchedLengths in delay units (`v.delay`): picoseconds rounded to 0.001, not ticks.
        func mil(_ ticks: Double) -> String {
            let m = v.delay ? (ticks * 1000).rounded() / 1000 : (ticks / 10).rounded() / 1000
            return (m == m.rounded() ? String(Int(m)) : String(m)) + (v.delay ? " ps" : " mil")
        }
        func degrees(_ d: Double) -> String { let m = (d * 100).rounded() / 100; return m == m.rounded() ? String(Int(m)) : String(m) }
        let limit = v.measured < v.required ? "is below the \(mil(v.required)) minimum" : "is above the \(mil(v.required)) maximum"
        switch kind.lowercased() {
        case "clearance": return "Gap \(mil(v.measured)), required \(mil(v.required))"
        case "width": return "Width \(mil(v.measured)) \(limit)"
        case "holesize", "maxminholesize": return "\(v.slot ? "Slot" : "Hole") \(mil(v.measured)) \(limit)"
        case "minimumannularring": return "Annular ring \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)"
        case "routingvias", "routingviastyle": return "Via \(v.slot ? "hole" : "diameter") \(mil(v.measured)) \(limit)"
        case "viasundersmd": return "Via under SMD pad \(v.designator ?? "") on \(Board.standardLayerName(v.layer))"
        case "smdtocorner": return "Corner \(mil(v.measured)) from SMD pad \(v.designator ?? "") is below the \(mil(v.required)) minimum"
        // Measured and required in degrees (rounded to 0.01), not ticks (`PcbAcuteAngleCheck.swift`).
        case "acuteangle": return "Track corner of \(degrees(v.measured)) degrees on \(Board.standardLayerName(v.layer)) is below the \(degrees(v.required)) degree minimum"
        case "layerpairs": return "Via from \(v.designator ?? "") uses no defined drill pair"
        case "routinglayers": return "\(v.key.a.kind == .arcs ? "Arc" : "Track") on \(Board.standardLayerName(v.layer)) is on a layer this rule does not allow for routing"
        case "unpouredpolygon": return "Polygon on \(Board.standardLayerName(v.layer)) \(v.slot ? "is shelved" : "needs a repour")"
        case "length", "maxminlength": return "Net \(v.designator ?? "") \(v.delay ? "delay" : "length") \(mil(v.measured)) \(limit)"
        case "matchedlengths": return "Net \(v.designator ?? "") \(v.delay ? "delay" : "length") \(mil(v.measured)) " + (v.slot ? "differs from its pair net \(v.reference ?? "") (\(mil(v.referenceLength))) by more than the \(mil(abs(v.referenceLength - v.required))) tolerance" : "is \(mil(abs(v.measured - v.referenceLength))) \(v.measured < v.referenceLength ? "shorter" : "longer") than \(v.reference ?? "") (\(mil(v.referenceLength))), beyond the \(mil(abs(v.referenceLength - v.required))) tolerance")
        case "diffpairsrouting", "differentialpairsrouting": return "Differential pair \(v.designator ?? "") " + (v.key.net != nil ? "uncoupled length \(mil(v.measured)) \(limit)" : v.key.b != nil ? "gap \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)" : "\(v.key.a.kind == .arcs ? "arc" : "track") width \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)")
        // `designator`: the other region's net name (`PcbPlaneCheck.swift`).
        case "planeclearance", "powerplaneclearance": return "Hole is \(mil(v.measured)) from \(v.designator.map { "\($0) plane copper" } ?? "no-net plane copper") on \(Board.standardLayerName(v.layer)), below the \(mil(v.required)) plane clearance"
        // `designator`: what failed (`PcbPolygonConnectCheck.swift`); measured / required: entries, or the gap or entry width.
        case "polygonconnect":
            switch v.designator {
            case "direct": return "Direct connection to the polygon; the rule asks Relief"
            case "relief": return "Relief connection to the polygon; the rule asks Direct"
            case "connected": return "Connected to the polygon; the rule asks No Connect"
            case "entries": return "Relief has \(Int(v.measured)) of \(Int(v.required)) entries"
            case "gap": return "Relief air gap \(mil(v.measured)) is below the \(mil(v.required)) rule"
            default: return "Relief entry \(mil(v.measured)) is below the \(mil(v.required)) conductor width"
            }
        case "holetoholeclearance": return "Holes \(mil(v.measured)) apart, \(mil(v.required)) required"
        case "height", "maxminheight": return "Component \(v.designator ?? "") height \(mil(v.measured)) \(limit)"
        case "roomdefinition": return "Component \(v.designator ?? "") is \(v.slot ? "inside" : "outside") room \(v.rule)"
        case "componentclearance": return "Components \(v.designator ?? "") " + (v.showsDistance ? "are \(mil(v.measured)) apart, below" : "are closer than") + " the \(mil(v.required)) clearance"
        case "minimumsoldermasksliver": return "Solder mask sliver \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)"
        case "silktosoldermaskclearance", "silkscreenovercomponentpads": return "Silk to solder mask clearance \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)"
        case "silktosilkclearance": return "Silk to silk clearance \(mil(v.measured)) on \(Board.standardLayerName(v.layer)) \(limit)"
        case "silktoboardregionclearance": return "Silk on \(Board.standardLayerName(v.layer)) extends \(mil(v.measured)) outside the board region"
        case "shortcircuit": return "Short circuit"
        // Measured 0: crossing an edge, outside the board or in a cutout (`PcbOutlineCheck.swift`).
        case "boardoutlineclearance": return v.measured == 0 ? "Copper is outside the board shape" : "Board outline clearance \(mil(v.measured)) \(limit)"
        // Measured: the free end's stub, required: the rule's tolerance (`PcbOutlineCheck.swift`).
        // Measured: the surface path (`PcbCreepageCheck.swift`), required: the rule's distance.
        case "creepage": return "Creepage \(mil(v.measured)) on \(Board.standardLayerName(v.layer)), required \(mil(v.required))"
        case "netantennae": return "Net antenna: \(mil(v.measured)) free end, tolerance \(mil(v.required))"
        // One object: dead copper (`PcbOutlineCheck.swift`), Altium's "Dead Copper - Net Not Assigned".
        case "unroutednet": return v.key.b == nil ? "Dead copper - Net Not Assigned: \(v.objects.first?.description ?? "")" : "Un-routed connection \(mil(v.measured)) long"
        default: return "\(mil(v.measured)), required \(mil(v.required))"
        }
    }
}
