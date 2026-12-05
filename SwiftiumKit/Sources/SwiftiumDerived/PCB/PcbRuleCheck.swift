// Design rule check of Clearance and Width rules: which objects or object pairs each
// rule governs by priority, and where the saved copper breaks it. Pure over an immutable board and the scene that draws it;
// every other rule kind is reported not checked, never as zero violations. Agreement with Altium's DRC is unverified.
import CoreGraphics
import Foundation
import SwiftiumGeometry
import SwiftiumModel

public enum PcbRuleCheck {
    public enum Status: Sendable, Equatable {
        case checked
        /// Checked, but some objects, pairs or fields could not be decided: the reasons, `; `-joined.
        case partial(reason: String)
        /// Nothing was checked, and why; the rule's counts are not results.
        case notChecked(reason: String)
    }

    public struct Violation: Sendable, Equatable {
        /// What a violation names, stable across board versions (the canvas diffs markers by it, `PcbDrc` keys by it): the
        /// rule's position in the rules checked, the layer, and the one or two primitives, unordered.
        public struct Key: Hashable, Sendable {
            /// The rule's position in the rules given (`Report.results`).
            public var rule: Int
            public var layer: PcbLayer
            /// The primitives, `a <= b`; `b` nil for a Width violation.
            public var a: PrimitiveRef, b: PrimitiveRef?
            public init(rule: Int, layer: PcbLayer, _ x: PrimitiveRef, _ y: PrimitiveRef? = nil) {
                self.rule = rule; self.layer = layer
                if let y, y < x { (a, b) = (y, x) } else { (a, b) = (x, y) }
            }
            /// A polygon kind's violation (UnpouredPolygon): the polygon's slot; `a` is then `PrimitiveRef(.tracks, .max)`, no row.
            public var polygon: UInt32?
            public init(rule: Int, layer: PcbLayer, polygon: UInt32) { self.init(rule: rule, layer: layer, PrimitiveRef(.tracks, .max)); self.polygon = polygon }
            /// A net kind's violation (Length): the net's slot; `a` is then `PrimitiveRef(.tracks, .max)`, no row.
            public var net: UInt32?
            public init(rule: Int, layer: PcbLayer, net: UInt32) { self.init(rule: rule, layer: layer, PrimitiveRef(.tracks, .max)); self.net = net }
        }
        public var key: Key
        /// The rule's name.
        public var rule: String
        /// The track or arc (Width), or the two copper objects (Clearance).
        public var objects: [ObjectRef]
        public var layer: PcbLayer
        /// Ticks: the copper gap (0 when touching or overlapping), or the width. AcuteAngle: degrees (`required` too).
        public var measured: Double
        /// Ticks: the minimum gap, or the width limit broken (the minimum when `measured` is below it, else the maximum).
        public var required: Double
        /// Midpoint of the closest centreline points (Clearance), or the middle of the track or arc (Width).
        public var location: ScenePoint
        /// The objects' bounds, to frame them.
        public var bounds: SceneBounds
        /// A hole kind's object has a slot hole (`sentence` says "Slot"); a RoutingVias violation is the via hole's, not its diameter's; an UnpouredPolygon one is the shelved polygon's; a RoomDefinition one is ConfineOut's (the component is inside).
        public var slot = false
        /// A component kind's component designator (`sentence`: "Component U1 height ..."); LayerPairs: the via span ("Top Layer to Mid-Layer 2"); a net kind's net name ("Net CLK length ..."); PlaneClearance: the other region's net name.
        public var designator: String?
        /// ComponentClearance with SHOWDISTANCES: `sentence` gives the distance ("Components U1 and U2 are 4 mil apart, ...").
        public var showsDistance = false
        /// A matched kind's reference net and its length in ticks (MatchedLengths: the target, or the pair net when `slot`).
        public var reference: String?, referenceLength = 0.0
        /// A net kind's rule uses delay units (USEDELAYUNITS): `measured`, `required` and `referenceLength` are picoseconds.
        public var delay = false
        /// A saved waiver names it (`PcbDrc.isWaived`): set on the copies `Result.waived` and `PcbDrc.reportedWaived` give; never
        /// an open violation (counts, markers, the live check).
        public var waived = false
        /// The two ends of the measured length (drc-view U3, pcb-drc.md#closest-points): a gap's copper edge points,
        /// a width's two sides, a ratsnest line's ends; `a` on the first object when there are two. Nil when `measured` is not a
        /// straight length between two points of the geometry, or is 0. `hypot(b - a)` equals `measured` within `tolerance`
        /// plus `chordError`.
        public var closest: Closest?
        public struct Closest: Sendable, Equatable {
            public var a: ScenePoint, b: ScenePoint
            public init(_ a: ScenePoint, _ b: ScenePoint) { self.a = a; self.b = b }
            /// The ends `r` apart from `p` and `q` along pq, towards each other (a swept core's edge from its centreline); nil
            /// when p and q coincide.
            static func inset(_ p: ScenePoint, _ q: ScenePoint, _ r: Double, _ s: Double) -> Closest? {
                let d = hypot(q.x - p.x, q.y - p.y)
                guard d > 0 else { return nil }
                let ux = (q.x - p.x) / d, uy = (q.y - p.y) / d
                return Closest(ScenePoint(x: p.x + ux * r, y: p.y + uy * r), ScenePoint(x: q.x - ux * s, y: q.y - uy * s))
            }
        }
    }

    public struct Result: Sendable, Equatable {
        public var rule: String, kind: String
        /// The Rules6 record position (`PcbRules.Rule.index`).
        public var index: Int
        public var status: Status
        /// Clearance: object pairs the rule governs (it wins them by priority) whose bounds come within its gap.
        public var pairsTested = 0
        /// Width: tracks and arcs the rule governs.
        public var objectsTested = 0
        /// The worst `violationCap` violations (largest shortfall first); `violationCount` counts all of them.
        public var violations: [Violation] = []
        public var violationCount = 0
        /// The violations a saved waiver names (`waived` set), capped and ordered as `violations`; never in `violationCount`.
        public var waived: [Violation] = []
        public var waivedCount = 0
    }

    public struct Report: Sendable, Equatable {
        /// One result per rule, in the order the rules were given.
        public var results: [Result]
    }

    public static let violationCap = 500
    /// A gap is a violation when it falls short of the rule by more than this many ticks (40: 0.1 µm, 0.004 mil). Altium 26.1.1
    /// lists 7.995 mil under an 8 mil rule (50 ticks short), so it must stay below 50; the arc chords stay within
    /// `chordError`, a tenth of it.
    public static let tolerance = 40.0
    public static let chordError = 4.0
    /// Ticks a flattened text outline may lie off its glyphs (and the error above which copper is reported approximate).
    public static let flatness = 100.0

    /// Checks `rules` on `board` as `scene` draws it. The rules of one kind compete by ascending PRIORITY: an
    /// object or pair is governed by the first of them whose scopes match it, enabled or not, so the caller picks the set (the
    /// board's enabled rules, or a draft alone to see its own reach). A cancelled check reports every rule not checked.
    /// Since batch C the pass is `PcbDrc`'s (same decisions, same report); the copper graph is built only when a Short-Circuit,
    /// Un-Routed Net or Net Antennae rule is given (Q3; antennae read their contacts from it), which those kinds then report.
    /// `boardOutline`: the Board6 outline Board Outline Clearance measures against (`PcbDocument.boardOutline()`; empty: that kind
    /// is not checked). `unreported`: rule positions reported not checked with that reason (`PcbDrc.unreported`).
    public static func run(_ board: Board, scene: PCBScene, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil, cap: Int = violationCap,
                           boardOutline: [ShapeVertex] = [], unreported: [Int: String] = [:]) -> Report {
        state(board, scene: scene, rules: rules, evaluator: evaluator, boardOutline: boardOutline, unreported: unreported).report(cap: cap)
    }

    /// The pass `run` reports, kept: the violations `drc` lists, for the CLI's `drc waive` / `drc unwaive` (`PcbDrc.waiverEdits`).
    public static func state(_ board: Board, scene: PCBScene, rules: [PcbRules.Rule], evaluator: PcbQueryEvaluator? = nil,
                             boardOutline: [ShapeVertex] = [], unreported: [Int: String] = [:]) -> PcbDrc {
        let graph = rules.contains { r in ["ShortCircuit", "UnRoutedNet", "NetAntennae"].contains { r.kind.caseInsensitiveCompare($0) == .orderedSame } }
        var drc = PcbDrc(board, scene: scene, rules: rules, evaluator: evaluator, connectivity: graph, boardOutline: boardOutline)
        drc.unreported = unreported
        return drc
    }

    /// The worst `cap` violations (default `violationCap`; the CLI's `--all` passes `Int.max`), kept in order while all are counted.
    struct Worst {
        var items: [Violation] = [], count = 0
        var cap = violationCap
        /// Largest shortfall first, then by location.
        static func precedes(_ a: Violation, _ b: Violation) -> Bool {
            (-abs(a.required - a.measured), a.location.x, a.location.y) < (-abs(b.required - b.measured), b.location.x, b.location.y)
        }
        /// Capped lists stay sorted by insertion; an uncapped list (`Int.max`) is appended and sorted once in `sorted`.
        mutating func add(_ v: Violation) {
            count += 1
            if cap == .max { items.append(v); return }
            if items.count == cap, items.isEmpty || !Self.precedes(v, items[items.count - 1]) { return }
            var (low, high) = (0, items.count)
            // After equal items: ties keep arrival order, as the uncapped stable sort does.
            while low < high { let mid = (low + high) / 2; if !Self.precedes(v, items[mid]) { low = mid + 1 } else { high = mid } }
            items.insert(v, at: low)
            if items.count > cap { items.removeLast() }
        }
        var sorted: [Violation] { cap == .max ? items.sorted(by: Self.precedes) : items }
    }

    // MARK: - Rule fields and scopes

    /// A saved field, ignoring key case.
    static func value(_ rule: PcbRules.Rule, _ key: String) -> String? {
        rule.native.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value.trimmingCharacters(in: .whitespaces)
    }

    static func flag(_ rule: PcbRules.Rule, _ key: String) -> Bool { value(rule, key)?.uppercased() == "TRUE" }

    /// A coord-text length (`10mil`; `0.254mm` accepted) in ticks, nil for anything else or beyond the scene's ±2^50 ticks.
    static func ticks(_ text: String?) -> Double? {
        guard let t = text?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        let value: Double? = if t.hasSuffix("mil") { Double(t.dropLast(3)).map { ($0 * 10_000).rounded() } }
            else if t.hasSuffix("mm") { Double(t.dropLast(2)).map { ($0 / 0.000_025_4).rounded() } } else { nil }
        return value.flatMap { $0.isFinite && abs($0) <= 0x1p50 ? $0 : nil }
    }

    /// Whether every split-plane polygon and its copper lie off the signal and Multi-Layer layers (`PcbRuleOracle.unknown`).
    static func splitPlanesOffSignal(_ board: Board) -> Bool {
        let p = board.polygons, checked = { (layer: PcbLayer) in signal(layer) || layer == PcbLayer(0x0103_000F) }
        let split = Set((0..<p.slotCount).filter { p.isLive($0) && p.columns.isSplitPlane[$0] }.map(UInt32.init))
        guard !split.contains(where: { checked(p.columns.layer[Int($0)]) }) else { return false }
        for kind in [PrimitiveKind.texts, .tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions] {
            let t = board.table(kind)
            for s in 0..<t.slotCount where t.isLive(s) && split.contains(t.header.polygon[s]) && checked(t.header.layer[s]) { return false }
        }
        return true
    }

    static func signal(_ layer: PcbLayer) -> Bool { layer.rawValue >> 16 == 0x0100 }
    static func isKeepout(_ board: Board, _ ref: PrimitiveRef) -> Bool { board.table(ref.kind).header.flags[Int(ref.slot)] & 0x0200 != 0 }

    /// One object a saved waiver names (kind words), as `PcbDrc.isWaived` reads a violation's objects.
    enum WaiverObject: Hashable, Sendable {
        case primitive(PrimitiveRef), polygon(UInt32), component(UInt32), net(UInt32)
        init?(_ ref: ObjectRef) {
            switch ref {
            case let .primitive(_, p): self = .primitive(p)
            case let .polygon(id): self = .polygon(id.slot)
            case let .component(id): self = .component(id.slot)
            default: return nil
            }
        }
    }

    /// The object sets of `rule`'s saved waivers, unordered, and why some cannot be applied: an unreadable
    /// record (an unreadable rule index may be this rule's), or a kind word no violation names. `Board` (index 0, Board Outline
    /// Clearance's board-and-object pairs, DM3370) is the board itself, implied by every violation of its rule: left out of the set.
    static func waivers(_ board: Board, _ rule: PcbRules.Rule) -> (Set<Set<WaiverObject>>, [String]) {
        // Urukul: `PolyRegion` indexes ShapeBasedRegions6 (Altium 26.1.1 waives Pad-PolyRegion pairs reported here), `Poly`
        // Polygons6 (dead copper). DM3370: `Net` Nets6 (MatchedLengths net pairs). Text, Fill, Region, Polygon, Component: Likely,
        // by analogy (silk objects, polygon and placement kinds), not seen.
        let primitives: [String: PrimitiveKind] = ["Track": .tracks, "Arc": .arcs, "Pad": .pads, "Via": .vias, "PolyRegion": .shapeBasedRegions,
                                                   "Text": .texts, "Fill": .fills, "Region": .regions]
        func object(_ o: PCBWaivedViolation.Object) -> WaiverObject?? {
            if let kind = primitives[o.kind] { return .primitive(PrimitiveRef(kind, o.index)) }
            switch o.kind {
            case "Board": return .some(nil)
            case "Poly", "Polygon": return .polygon(o.index)
            case "Component": return .component(o.index)
            case "Net": return .net(o.index)
            default: return nil
            }
        }
        var sets = Set<Set<WaiverObject>>(), unreadable = 0, other: [String: Int] = [:]
        for w in board.waivedViolations where w.rule == nil || w.rule == rule.index {
            guard w.rule != nil, let objects = w.objects else { unreadable += 1; continue }
            let named = objects.map(object)
            guard named.allSatisfy({ $0 != nil }) else { other[objects.map(\.kind).joined(separator: "-"), default: 0] += 1; continue }
            sets.insert(Set(named.compactMap { $0 ?? nil }))
        }
        var why: [String] = []
        if unreadable > 0 { why.append("\(unreadable) saved waivers are unreadable: violations they may waive are reported") }
        if !other.isEmpty {
            why.append("\(other.values.reduce(0, +)) saved waivers name objects not checked as such and are not applied (\(other.keys.sorted().joined(separator: ", ")))")
        }
        return (sets, why)
    }

    // MARK: - Width

    /// `<CU>` of per-layer width keys: TOPLAYER, MIDLAYER1…30 (V7 ids 0x0100_0002…), BOTTOMLAYER.
    static func copperKey(_ layer: PcbLayer) -> String? {
        switch layer.rawValue {
        case 0x0100_0001: "TOPLAYER"
        case 0x0100_FFFF: "BOTTOMLAYER"
        case 0x0100_0002...0x0100_001F: "MIDLAYER\(layer.rawValue - 0x0100_0001)"
        default: nil
        }
    }

    // MARK: - Geometry

    /// Copper as segments swept by `radius` (tracks, arc chords, round and oval pads, a rounded rectangle's core edges) around
    /// an optional filled area (polygons, rectangles, octagons, that core), in ticks. Exact for straight edges, circles and
    /// ovals; arcs follow chords within 100 ticks (0.254 µm) of the curve, as the scene tessellates them. The Double edges feed
    /// the trees, the containment probes and the reported values; the whole-tick `ticks` feed the kernel's decisions.
    struct Outline {
        var edges: [(ScenePoint, ScenePoint)]
        /// `edges` in whole ticks: the kernel (`SwiftiumGeometry.relation`) decides each edge pair the trees find.
        var ticks: [(P64, P64)]
        var radius: Double
        /// Filled rings, even-odd (nonzero winding for text, whose glyphs overlap); empty for strokes.
        var rings: [[ScenePoint]]
        /// Per edge: whether it bounds the filled area (not a stroke).
        var filled: [Bool]
        var nonzero = false
        var bounds: SceneBounds
        /// One point of every disconnected part (a stroke's start, a ring's first vertex): containment tests each.
        var probes: [ScenePoint]
        /// Ticks the chords may lie inside an arc; above `tolerance` when the segment cap was reached.
        var error = 0.0
        /// One tick when a coordinate was rounded for `ticks` (a rotated pad, a fractional region contour); 0 when the scene
        /// coordinates were whole ticks already. The radius rounding is added in `tickError`, from the merged radius.
        var slack: Int64
        /// The sweep radius and the error the kernel reads, in whole ticks (radius rounded up; error = arc error + coordinate
        /// slack + one tick when the radius was rounded up).
        var tickRadius: Int64 { Int64(radius.rounded(.up)) }
        var tickError: Int64 { Int64(error.rounded(.up)) + slack + (radius != radius.rounded() ? 1 : 0) }

        init(stroke points: [ScenePoint], radius: Double) {
            edges = points.count == 1 ? [(points[0], points[0])] : Array(zip(points, points.dropFirst()))
            self.radius = radius; rings = []; probes = [points[0]]; filled = edges.map { _ in false }
            bounds = Self.bounds(points, radius)
            (ticks, slack) = Self.ticks(edges)
        }

        init(area rings: [[ScenePoint]], radius: Double) {
            self.rings = rings; self.radius = radius; probes = rings.map { $0[0] }
            edges = rings.flatMap { ring in ring.indices.map { (ring[$0], ring[($0 + 1) % ring.count]) } }
            bounds = Self.bounds(rings.flatMap { $0 }, radius)
            filled = edges.map { _ in true }
            (ticks, slack) = Self.ticks(edges)
        }

        /// Adds the strokes (one pen width per text) or filled rings of another part of the same object.
        mutating func merge(_ other: Outline) {
            edges += other.edges; filled += other.filled; nonzero = nonzero || other.nonzero; rings += other.rings; probes += other.probes; radius = max(radius, other.radius); error = max(error, other.error)
            ticks += other.ticks; slack = max(slack, other.slack)
            bounds.include(other.bounds)
        }

        /// The edges rounded to whole ticks, and one tick of slack when a coordinate was not whole. A value
        /// beyond Int64 lands on 2^62, which the kernel answers `.uncertain`.
        private static func ticks(_ edges: [(ScenePoint, ScenePoint)]) -> ([(P64, P64)], Int64) {
            var rounded = false
            func tick(_ v: Double) -> Int64 {
                let r = v.rounded()
                if r != v { rounded = true }
                return Int64(exactly: r) ?? (v > 0 ? 1 << 62 : -(1 << 62))
            }
            let ticks = edges.map { (P64(tick($0.0.x), tick($0.0.y)), P64(tick($0.1.x), tick($0.1.y))) }
            return (ticks, rounded ? 1 : 0)
        }

        init?(_ geometry: SceneGeometry) {
            let tolerance = PcbRuleCheck.flatness
            switch geometry {
            case let .track(a, b, width): self.init(stroke: [a, b], radius: width / 2)
            case let .arc(c, r, start, end, width):
                var sweep = (end - start).truncatingRemainder(dividingBy: 360)
                if sweep <= 0 { sweep += 360 }
                let step = r > PcbRuleCheck.chordError ? 2 * acos(1 - PcbRuleCheck.chordError / r) : .pi / 2
                let n = Int(min(4096, max(1, (sweep * .pi / 180 / step).rounded(.up))))
                self.init(stroke: (0...n).map { i in
                    let a = (start + sweep * Double(i) / Double(n)) * .pi / 180
                    return ScenePoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                }, radius: width / 2)
                error = r * (1 - cos(sweep * .pi / 180 / Double(n) / 2))
            case let .pad(c, size, rotation, shape, corner):
                guard size.x > 0, size.y > 0 else { return nil }
                let small = min(size.x, size.y), a = rotation * .pi / 180
                /// A circle or stadium along the long axis.
                func oval() -> Outline {
                    let half = (max(size.x, size.y) - small) / 2, along = size.x >= size.y ? a : a + .pi / 2
                    let d = ScenePoint(x: half * cos(along), y: half * sin(along))
                    return Outline(stroke: half == 0 ? [c] : [ScenePoint(x: c.x - d.x, y: c.y - d.y), ScenePoint(x: c.x + d.x, y: c.y + d.y)], radius: small / 2)
                }
                switch shape {
                case 1: self = oval()
                case 2, 3:
                    guard let ring = PCBManufacturingConnectivity.pad(c, size, rotation, shape, 0) else { return nil }
                    self.init(area: [ring], radius: 0)
                case 9:
                    let r = min(corner, small / 2)
                    if r >= small / 2 - 0.5 { self = oval(); return }
                    guard let core = PCBManufacturingConnectivity.pad(c, ScenePoint(x: size.x - 2 * max(0, r), y: size.y - 2 * max(0, r)), rotation, 2, 0) else { return nil }
                    self.init(area: [core], radius: max(0, r))
                default: return nil
                }
            case let .polygon(contours, _):
                let rings = contours.filter { $0.count >= 3 }
                guard !rings.isEmpty else { return nil }
                self.init(area: rings, radius: 0)
            case let .text(line):
                // One outline per text line, flattened as the Gerber draw does (within `tolerance`). Outer contours run
                // counter-clockwise and their holes clockwise, so nonzero winding is the union of the glyphs.
                let glyphs = line.outlineGlyphs(offset: .zero, flatness: max(2000, line.height / tolerance))
                let rings = glyphs.polygons.flatMap { polygon in
                    polygon.enumerated().filter { $0.element.count >= 3 }.map { k, ring in
                        (SceneTriangulation.area(ring) > 0) == (k == 0) ? ring : Array(ring.reversed())
                    }
                }
                guard glyphs.complete, !rings.isEmpty else { return nil }
                self.init(area: rings, radius: 0)
                nonzero = true
                error = max(1, line.height / max(2000, line.height / tolerance))
            case .image: return nil
            }
        }

        private static func bounds(_ points: [ScenePoint], _ radius: Double) -> SceneBounds {
            var b = SceneBounds.empty
            for p in points { b.include(p) }
            return SceneBounds(minX: b.minX - radius, minY: b.minY - radius, maxX: b.maxX + radius, maxY: b.maxY + radius)
        }

        /// Whether `p` lies in the filled area.
        func covers(_ p: ScenePoint) -> Bool {
            guard !rings.isEmpty, p.x >= bounds.minX, p.x <= bounds.maxX, p.y >= bounds.minY, p.y <= bounds.maxY else { return false }
            var winding = 0, crossings = 0
            for k in edges.indices {
                let c = crossing(k, p)
                winding += c; crossings += c & 1
            }
            return nonzero ? winding != 0 : crossings % 2 == 1
        }

        /// Edge `k`'s signed crossing of a ray from `p` towards +x: 0 for a stroke edge or a miss, else +1 (upward) or -1.
        func crossing(_ k: Int, _ p: ScenePoint) -> Int {
            let (a, b) = edges[k]
            guard filled[k], (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x else { return 0 }
            return b.y > a.y ? 1 : -1
        }
    }

    /// The distance between segments ab and cd, and the midpoint of their closest points.
    static func closest(_ a: ScenePoint, _ b: ScenePoint, _ c: ScenePoint, _ d: ScenePoint) -> (Double, ScenePoint) {
        let x = SceneTriangulation.cross(a, b, c), y = SceneTriangulation.cross(a, b, d)
        let z = SceneTriangulation.cross(c, d, a), w = SceneTriangulation.cross(c, d, b)
        if x * y < 0, z * w < 0 {
            let t = z / (z - w)
            return (0, ScenePoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y)))
        }
        var best = Double.infinity, at = a
        func consider(_ p: ScenePoint, _ s: ScenePoint, _ e: ScenePoint) {
            let dx = e.x - s.x, dy = e.y - s.y, length = dx * dx + dy * dy
            let t = length == 0 ? 0 : max(0, min(1, ((p.x - s.x) * dx + (p.y - s.y) * dy) / length))
            let q = ScenePoint(x: s.x + t * dx, y: s.y + t * dy), distance = hypot(p.x - q.x, p.y - q.y)
            if distance < best { best = distance; at = ScenePoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2) }
        }
        consider(a, c, d); consider(b, c, d); consider(c, a, b); consider(d, a, b)
        return (best, at)
    }
}
