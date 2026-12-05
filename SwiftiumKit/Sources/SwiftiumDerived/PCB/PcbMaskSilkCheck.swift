// The mask and silk kinds (B3 drc-mask-silk). A1: MinimumSolderMaskSliver between the solder mask
// openings the scene draws for the viewer and the Gerber (`PCBSceneBuilder.maskObjects`: pads, vias and primitive masks; objects
// drawn on a solder layer). The full pass reads the scene's openings and keeps them (`PcbDrc.masks`); `advanced` and `preview` build
// the changed and added owners' openings alone (`PCBSceneBuilder.build(only:)`) and meet the kept ones by neighbour search.
// A2: SilkToSolderMaskClearance between the silk the scene draws on Top and Bottom Overlay
// (`PcbDrc.silk`, same structure, kept for A3 and A4) and that side's openings or the exposed copper in them (`Opening.copper`).
// A3: SilkToSilkClearance between two silk objects of one overlay (`silkPair`), through `slivers`.
// A4: SilkToBoardRegionClearance (no kind keys) of each silk object against the board region
// (`BoardRegion`: the Board6 outline less the board cutouts), gap 0 (`silkBoard`).
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of the mask and silk kinds (`PcbDrc.report`'s checked kinds).
    static let maskSilkKinds = ["MinimumSolderMaskSliver"] + silkMaskKinds + ["SilkToSilkClearance", "SilkToBoardRegionClearance"]
    /// SilkToSolderMaskClearance and its legacy RULEKIND (same ordinal 54; the saved word is kept).
    static let silkMaskKinds = ["SilkToSolderMaskClearance", "SilkscreenOverComponentPads"]

    /// A MinimumSolderMaskSliver rule, or a SilkToSilkClearance rule (`silkGaps`: same fields, the minimum gap between two silk objects).
    public struct MaskSliver: Sendable {
        public let rule: Int
        public let name: String
        let scope1: PcbQueryEvaluator.Scope, scope2: PcbQueryEvaluator.Scope
        /// MINSOLDERMASKWIDTH (SilkToSilkClearance: SILKTOSILKCLEARANCE) in ticks.
        public let minimum: Double
        public let reasons: [String]
    }

    public struct SilkMask: Sendable {
        public let rule: Int
        public let name: String
        let scope1: PcbQueryEvaluator.Scope, scope2: PcbQueryEvaluator.Scope
        /// MINSILKSCREENTOMASKGAP in ticks.
        public let gap: Double
        /// CLEARANCETOEXPOSEDCOPPER (absent: TRUE): measured to the exposed copper, else to the solder mask openings.
        public let exposed: Bool
        public let reasons: [String]
    }

    /// The mask and silk rules' positions and own reasons (`PcbDrc` waivers and statuses); `scene`: with the openings it cannot draw.
    func maskSilkRules(_ scene: PCBScene? = nil) -> [(rule: Int, reasons: [String])] {
        let undrawn = scene?.issues.first { $0.message.hasPrefix("Solder opening not drawn") }.map { ["\($0.message): those openings are not checked"] } ?? []
        return slivers.map { ($0.rule, $0.reasons + undrawn) } + silkMasks.map { ($0.rule, $0.reasons + undrawn) } + (silkGaps + silkBoards).map { ($0.rule, $0.reasons) }
    }

    /// Whether a mask and silk rule reads the silk set (`PcbDrc.silk`), and whether any reads the openings or the silk.
    var readsSilk: Bool { !silkMasks.isEmpty || !silkGaps.isEmpty || !silkBoards.isEmpty || !outlines.isEmpty }
    var readsMaskSilk: Bool { !slivers.isEmpty || readsSilk }

    /// Parses the rules of `kinds` as `holeRules` does: priority order, a refused rule (no saved fields, `read` failing, an invalid
    /// scope) shadows the rules below it with a reason, a scope with unknown matches makes the rule (and those below) partial.
    static func parseRules<V>(_ kinds: [String], binary: Bool, _ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope,
                              refused: inout [Int: String], _ read: (PcbRules.Rule) -> Swift.Result<V, Refusal>)
        -> [(rule: Int, name: String, scopes: [PcbQueryEvaluator.Scope], value: V, reasons: [String])] {
        var shadow: String?, out: [(rule: Int, name: String, scopes: [PcbQueryEvaluator.Scope], value: V, reasons: [String])] = []
        for i in ordered(rules, kinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let value: V
            switch read(rule) {
            case .success(let v): value = v
            case .failure(let refusal): refuse(refusal.reason); continue
            }
            let scopes = binary ? [scope(rule.scope1), scope(rule.scope2)] : [scope(rule.scope1)]
            if let invalid = scopes.enumerated().lazy.compactMap({ invalid($1, $0 + 1) }).first { refuse(invalid); continue }
            for (n, s) in scopes.enumerated() {
                guard let unknown = unknown(s, n + 1, board) else { continue }
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append((i, rule.name, scopes, value, why))
        }
        return out
    }

    /// MinimumSolderMaskSliver: MINSOLDERMASKWIDTH, both scopes. NETSCOPE is not read: the mask is one sheet (Likely).
    static func sliverRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [MaskSliver] {
        parseRules(["MinimumSolderMaskSliver"], binary: true, board, rules, scope: scope, refused: &refused) { rule -> Swift.Result<Double, Refusal> in
            guard let width = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "MINSOLDERMASKWIDTH")), width >= 0 else { return .failure(Refusal(reason: "no readable MINSOLDERMASKWIDTH")) }
            return .success(width)
        }.map { MaskSliver(rule: $0.rule, name: $0.name, scope1: $0.scopes[0], scope2: $0.scopes[1], minimum: $0.value, reasons: $0.reasons) }
    }

    /// SilkToSolderMaskClearance (or legacy SilkscreenOverComponentPads): MINSILKSCREENTOMASKGAP, CLEARANCETOEXPOSEDCOPPER (only
    /// FALSE measures to the openings: absent, as in the legacy records, is TRUE), both scopes.
    static func silkMaskRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [SilkMask] {
        parseRules(silkMaskKinds, binary: true, board, rules, scope: scope, refused: &refused) { rule -> Swift.Result<(Double, Bool), Refusal> in
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "MINSILKSCREENTOMASKGAP")), gap >= 0 else { return .failure(Refusal(reason: "no readable MINSILKSCREENTOMASKGAP")) }
            return .success((gap, PcbRuleCheck.value(rule, "CLEARANCETOEXPOSEDCOPPER")?.uppercased() != "FALSE"))
        }.map { SilkMask(rule: $0.rule, name: $0.name, scope1: $0.scopes[0], scope2: $0.scopes[1], gap: $0.value.0, exposed: $0.value.1, reasons: $0.reasons) }
    }

    /// SilkToSilkClearance: SILKTOSILKCLEARANCE, both scopes.
    static func silkGapRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [MaskSliver] {
        parseRules(["SilkToSilkClearance"], binary: true, board, rules, scope: scope, refused: &refused) { rule -> Swift.Result<Double, Refusal> in
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "SILKTOSILKCLEARANCE")), gap >= 0 else { return .failure(Refusal(reason: "no readable SILKTOSILKCLEARANCE")) }
            return .success(gap)
        }.map { MaskSliver(rule: $0.rule, name: $0.name, scope1: $0.scopes[0], scope2: $0.scopes[1], minimum: $0.value, reasons: $0.reasons) }
    }

    /// SilkToBoardRegionClearance: unary (scope 1, repeated as scope 2), no kind keys saved: the gap is 0 (Likely,
    /// decoupled default), the rule is read only and no key is written; Altium 26.1.1 has no such rule, so it is never created.
    static func silkBoardRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [MaskSliver] {
        parseRules(["SilkToBoardRegionClearance"], binary: false, board, rules, scope: scope, refused: &refused) { _ in .success(()) }
            .map { MaskSliver(rule: $0.rule, name: $0.name, scope1: $0.scopes[0], scope2: $0.scopes[0], minimum: 0, reasons: $0.reasons) }
    }
}

extension PcbDrc {
    /// The board region SilkToBoardRegionClearance reads: `BoardEdges`' outline ring less its cutout rings (Clipper difference,
    /// even-odd: it clips a cutout reaching past the outline and merges overlapping ones, which the edges alone do not), as Clipper
    /// rings (outers counter-clockwise, holes clockwise), their edges packed by index. Empty without an outline or without such a
    /// rule; a cutout change is a region change, which `advanced` already rebuilds on. The rings are `BoardEdges`' (same reader).
    struct BoardRegion: Sendable {
        var rings: [[P64]] = [], edges: [(P64, P64)] = []
        var tree = PackedRTree([], [])

        init(_ boardEdges: BoardEdges, build: Bool) {
            guard build, boardEdges.closed else { return }
            // One ring per contour: a cutout region's outline and hole contours share its ring id, and a contour's segments chain
            // end to start, so a new contour starts where the id changes or a segment does not start at the previous one's end.
            var contours: [[P64]] = []
            for (k, s) in boardEdges.segments.enumerated() {
                if k == 0 || boardEdges.ring[k] != boardEdges.ring[k - 1] || s.0 != boardEdges.segments[k - 1].1 { contours.append([]) }
                contours[contours.count - 1].append(P64(Int64(s.0.x.rounded()), Int64(s.0.y.rounded())))
            }
            rings = PolygonBoolean.tree(.difference, [contours[0]], Array(contours.dropFirst()), evenOdd: true)?.rings ?? []
            for ring in rings { for i in ring.indices { edges.append((ring[i], ring[(i + 1) % ring.count])) } }
            tree = PackedRTree(edges.map { BoundingBox(minX: min($0.0.x, $0.1.x), minY: min($0.0.y, $0.1.y), maxX: max($0.0.x, $0.1.x), maxY: max($0.0.y, $0.1.y)) },
                               edges.indices.map { PrimitiveRef(.tracks, UInt32($0)) }) // the ref's slot is the edge's index
        }

        /// Whether `p` lies in the region (even-odd crossings of the edges a ray towards +x meets).
        func contains(_ p: P64) -> Bool {
            var odd = false
            tree.forEach(intersecting: BoundingBox(minX: p.x, minY: p.y, maxX: .max, maxY: p.y)) { e in
                let (a, b) = edges[Int(e.slot)]
                if (a.y > p.y) != (b.y > p.y), Double(p.x) < Double(a.x) + Double(b.x - a.x) * Double(p.y - a.y) / Double(b.y - a.y) { odd.toggle() }
            }
            return odd
        }

        /// The distance from `p` to the region's boundary and the offset from `p` to its nearest boundary point (every edge: called
        /// for silk near or outside the region only).
        func distance(_ p: P64) -> (Double, dx: Double, dy: Double) {
            var best = (Double.infinity, dx: 0.0, dy: 0.0)
            for (a, b) in edges {
                let (dx, dy) = (Double(b.x - a.x), Double(b.y - a.y)), (px, py) = (Double(p.x - a.x), Double(p.y - a.y)), l2 = dx * dx + dy * dy
                let t = l2 > 0 ? max(0, min(1, (px * dx + py * dy) / l2)) : 0
                let d = hypot(px - t * dx, py - t * dy)
                if d < best.0 { best = (d, t * dx - px, t * dy - py) }
            }
            return best
        }

        /// How far `shapes` (one silk object, `box` its bounds grown by the tolerance) reach outside the region and a point there,
        /// when it is more than the tolerance; nil inside, touching or within it. Decided on the exact Clipper difference D (silk
        /// less region): the reach is the largest of the swept ends' (a segment or arc core end's radius plus its signed distance to
        /// the boundary: exact at a straight edge) and of D's vertices and edge midpoints; D thicker than twice the tolerance (a
        /// silk object spanning a whole cutout, whose D touches the boundary only) is outside too.
        /// ponytail: the reach is a lower bound when it lies inside D away from those points, and an upper bound near a cutout's
        /// corner; the decision differs from the exact depth only within twice the tolerance.
        /// `ends`: the point and its nearest boundary point (the reach measured between them), nil for a reach of 0.
        func outside(_ shapes: [Shape], box: BoundingBox) -> (Double, ScenePoint, ends: Violation.Closest?)? {
            var near = false
            tree.forEach(intersecting: box) { _ in near = true }
            if !near, let p = shapes.first.flatMap({ vertices($0).first }), contains(p) { return nil }
            guard let d = PolygonBoolean.tree(.difference, Self.rings(shapes), rings), !d.rings.isEmpty else { return nil }
            var best = (reach: -Double.infinity, at: ScenePoint(x: 0, y: 0), to: ScenePoint(x: 0, y: 0))
            func consider(_ reach: Double, _ at: ScenePoint, _ to: ScenePoint) { if reach > best.reach { best = (reach, at, to) } }
            for s in shapes where s.radius > 0 {
                switch s.core {
                case .segment, .arc:
                    // The swept end's farthest point: `radius` from the core end, away from the region (towards its nearest boundary
                    // point from inside).
                    for p in vertices(s) {
                        let (g, dx, dy) = distance(p), r = Double(s.radius), inside = contains(p), unit = g > 0 ? (inside ? r : -r) / g : 0
                        consider(r + (inside ? -g : g), ScenePoint(x: Double(p.x) + dx * unit, y: Double(p.y) + dy * unit), ScenePoint(x: Double(p.x) + dx, y: Double(p.y) + dy))
                    }
                default: break
                }
            }
            for ring in d.rings {
                for (i, a) in ring.enumerated() {
                    for p in [a, (a &+ ring[(i + 1) % ring.count]) / 2] {
                        let (g, dx, dy) = distance(p)
                        consider(g, ScenePoint(x: Double(p.x), y: Double(p.y)), ScenePoint(x: Double(p.x) + dx, y: Double(p.y) + dy))
                    }
                }
            }
            let tolerance = PcbRuleCheck.tolerance
            guard best.reach > tolerance || PolygonBoolean.offset(d.rings, by: -tolerance, arcTolerance: 10)?.isEmpty == false else { return nil }
            // A swept end on the boundary (no direction to it) has no ends.
            return (max(best.reach, 0), best.at, best.reach > 0 && best.at != best.to ? Violation.Closest(best.at, best.to) : nil)
        }

        /// A segment's ends, an arc's start and end, a ring's vertices.
        func vertices(_ s: Shape) -> [P64] {
            switch s.core {
            case let .segment(a, b): return [a, b]
            case let .convex(ring): return ring
            case let .polygon(rings, _): return Array(rings.joined())
            case let .arc(c, r, s0, s1):
                return [s0, s1].map { a in P64(c.x + Int64((Double(r) * cos(a * .pi / 180)).rounded()), c.y + Int64((Double(r) * sin(a * .pi / 180)).rounded())) }
            }
        }

        /// Kernel shapes as Clipper rings read non-zero (round ends and joins, chords within 10 ticks of the arc).
        static func rings(_ shapes: [Shape]) -> [[P64]] {
            shapes.flatMap { s -> [[P64]] in
                let r = Double(s.radius)
                switch s.core {
                case let .segment(a, b): return r > 0 ? PolygonBoolean.offset(openPaths: [a == b ? [a] : [a, b]], by: r, end: .round, arcTolerance: 10) ?? [] : []
                case let .arc(c, radius, s0, s1):
                    var sweep = (s1 - s0).truncatingRemainder(dividingBy: 360)
                    if sweep <= 0 { sweep += 360 }
                    let start = s0 * .pi / 180, rr = Double(radius)
                    let path = [P64(c.x + Int64((rr * cos(start)).rounded()), c.y + Int64((rr * sin(start)).rounded()))]
                        + PcbPour.arcPoints(cx: Double(c.x), cy: Double(c.y), r: rr, start: start, sweep: sweep * .pi / 180, tol: 10)
                    return r > 0 ? PolygonBoolean.offset(openPaths: [path], by: r, end: .round, arcTolerance: 10) ?? [] : []
                case let .convex(ring):
                    let wound = PolygonBoolean.area(ring) < 0 ? Array(ring.reversed()) : ring
                    return r > 0 ? PolygonBoolean.offset([wound], by: r, arcTolerance: 10) ?? [] : [wound]
                case let .polygon(rings, nonZero):
                    let normal = PolygonBoolean.tree(.union, rings, evenOdd: !nonZero)?.rings ?? []
                    return r > 0 ? PolygonBoolean.offset(normal, by: r, arcTolerance: 10) ?? [] : normal
                }
            }
        }
    }

    /// The SilkToBoardRegionClearance check of `refs`' silk (`silk`: an owner's silk on this version; `object`: the row as scopes
    /// see it): each silk object governed by the first rule whose scope 1 matches its owner, counted, a violation when it reaches
    /// outside the board region by more than the tolerance (`BoardRegion.outside`). Nothing without a board region.
    func silkBoard(_ refs: [PrimitiveRef], silk: (PrimitiveRef) -> [Opening]?, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard !oracle.silkBoards.isEmpty, !boardRegion.rings.isEmpty else { return }
        for (n, ref) in refs.enumerated() {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let list = silk(ref), let x = object(ref), let r = oracle.silkBoards.first(where: { $0.scope1.matches(x, itself: true) == true }) else { continue }
            for S in list {
                pass.counts.objectsTested[r.rule] += 1
                guard !pass.countsOnly,
                      let (d, at, ends) = boardRegion.outside(S.shapes, box: Self.box(S.bounds, grow: PcbRuleCheck.tolerance)) else { continue }
                let key = Violation.Key(rule: r.rule, layer: S.layer, ref)
                pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, ref)], layer: S.layer, measured: d, required: 0,
                                                  location: at, bounds: S.bounds, closest: ends)))
            }
        }
    }

    /// One owner's solder mask opening on one solder layer: the scene's objects of that owner there, as kernel shapes (the silk set
    /// holds one owner's silk on one overlay alike).
    struct Opening: Sendable {
        let layer: PcbLayer
        var shapes: [Shape]
        var bounds: SceneBounds
        /// The exposed copper (`openings(copper: true)`): the owner's copper on the side's outer layer when it lies within the
        /// opening's bounds; nil: the opening itself. ponytail: exact for a pad, via or track opening grown (copper inside)
        /// or shrunk (opening inside: nil) on simple shapes; other copper in the opening and partial overlaps are not clipped.
        var copper: [Shape]? = nil
    }

    /// The openings the sliver kind reads, by owner: the full pass's packed per solder layer, the owners filed since (`replace`)
    /// scanned linearly; `of` is the truth, a tree leaf of a removed or re-filed owner only a candidate.
    struct MaskOpenings: Sendable {
        var of: [PrimitiveRef: [Opening]] = [:]
        var trees: [PcbLayer: PackedRTree] = [:]
        var added = Set<PrimitiveRef>()
        var count: Int { of.values.reduce(0) { $0 + $1.count } }

        init(_ of: [PrimitiveRef: [Opening]] = [:]) { self.of = of; pack() }

        mutating func pack() {
            var leaves: [PcbLayer: (boxes: [BoundingBox], refs: [PrimitiveRef])] = [:]
            for (ref, list) in of { for o in list { leaves[o.layer, default: ([], [])].boxes.append(PcbDrc.box(o.bounds, grow: 0)); leaves[o.layer]!.refs.append(ref) } }
            trees = leaves.mapValues { PackedRTree($0.boxes, $0.refs) }
            added = []
        }

        /// Drops `stale` owners' openings and files `fresh` ones' (a live advance).
        mutating func replace(_ stale: Set<PrimitiveRef>, with fresh: [PrimitiveRef: [Opening]]) {
            for ref in stale { of[ref] = nil; added.remove(ref) }
            for (ref, list) in fresh { of[ref] = list; added.insert(ref) }
            // ponytail: the filed owners are scanned per query, repacked past 4,096; a dynamic tree if long sessions show it.
            if added.count > 4_096 { pack() }
        }

        /// The owners with an opening on `layer` whose box may meet `box` (a ref may come twice).
        func near(_ layer: PcbLayer, _ box: BoundingBox, _ body: (PrimitiveRef) -> Void) {
            trees[layer]?.forEach(intersecting: box) { if of[$0] != nil { body($0) } }
            for ref in added where of[ref]?.contains(where: { $0.layer == layer && PcbDrc.box($0.bounds, grow: 0).intersects(box) }) == true { body(ref) }
        }
    }

    /// Top Solder and Bottom Solder; Top Overlay and Bottom Overlay (V7 ids).
    static let solder: Set<UInt32> = [0x0103_000A, 0x0103_000B], overlays: Set<UInt32> = [0x0103_0006, 0x0103_0007]

    /// The objects among scene `objects` on `layers` (the solder mask openings by default; `overlays`: the silk), by owner and layer;
    /// keep-outs and objects without an outline (glyphs without outlines, images) are left out. `copper`: each opening gets its
    /// owner's exposed copper (`Opening.copper`) from the owner's objects on that side's outer copper layer.
    static func openings(_ objects: [PCBSceneObject], in board: Board, layers: Set<UInt32> = solder, copper: Bool = false) -> [PrimitiveRef: [Opening]] {
        func scan(_ wanted: (PcbLayer, PrimitiveRef) -> Bool) -> [PrimitiveRef: [Opening]] {
            var out: [PrimitiveRef: [Opening]] = [:]
            // Through the buffer: an element read from the array copies the whole object in Debug.
            objects.withUnsafeBufferPointer { objects in
                var i = -1 // `while`: Debug iterates a range through generic witnesses
                while i + 1 < objects.count {
                    i += 1
                    guard let layer = objects[i].layer.pcb, let ref = objects[i].identity.pcb, wanted(layer, ref),
                          !PcbRuleCheck.isKeepout(board, ref), let outline = PcbRuleCheck.Outline(objects[i].geometry) else { continue }
                    let shapes = PcbCopper.shapes(objects[i].geometry, outline)
                    if let k = out[ref]?.firstIndex(where: { $0.layer == layer }) { out[ref]![k].shapes += shapes; out[ref]![k].bounds.include(outline.bounds) }
                    else { out[ref, default: []].append(Opening(layer: layer, shapes: shapes, bounds: outline.bounds)) }
                }
            }
            return out
        }
        var out = scan { layer, _ in layers.contains(layer.rawValue) }
        guard copper else { return out }
        let lands = scan { layer, ref in (layer.rawValue == 0x0100_0001 || layer.rawValue == 0x0100_FFFF) && out[ref] != nil }
        for (ref, list) in out {
            for (k, o) in list.enumerated() {
                let outer = PcbLayer(o.layer.rawValue == 0x0103_000A ? 0x0100_0001 : 0x0100_FFFF)
                guard let land = lands[ref]?.first(where: { $0.layer == outer }) else { continue }
                // One tick of slack: an opening of expansion 0 is the copper itself.
                let (a, b) = (o.bounds, land.bounds)
                if b.minX >= a.minX - 1, b.minY >= a.minY - 1, b.maxX <= a.maxX + 1, b.maxY <= a.maxY + 1 { out[ref]![k].copper = land.shapes }
            }
        }
        return out
    }

    /// The openings (and with `silk`, the silk) of `refs` alone on `board`, as the full scene draws them: their objects built from
    /// the rows (`build(only:)`, which leaves out a primitive mask's opening when no pad or via is built: added here as the full
    /// build adds it). `copper` as `openings(_:in:layers:copper:)`.
    static func openings(of refs: Set<PrimitiveRef>, in board: Board, text: PCBTextContext, copper: Bool = false, silk: Bool = false)
        -> (openings: [PrimitiveRef: [Opening]], silk: [PrimitiveRef: [Opening]]) {
        guard !refs.isEmpty else { return ([:], [:]) }
        let built = PCBSceneBuilder.build(board, text: text, only: Dictionary(grouping: refs, by: \.kind).mapValues { $0.map { Int($0.slot) }.sorted() })
        var objects = built.objects
        if !board.primitiveMasks.isEmpty, !refs.contains(where: { $0.kind == .pads || $0.kind == .vias }) {
            objects += PCBSceneBuilder.primitiveMaskObjects(board, copper: built.objects, skip: { _, _ in })
        }
        return (openings(objects, in: board, copper: copper), silk ? openings(objects, in: board, layers: overlays) : [:])
    }

    /// The gap between two openings when it is above the tolerance and below `need` ticks; nil when they touch or overlap (one
    /// opening, no sliver; a gap within `PcbRuleCheck.tolerance` touches: LimeSDR's kissing pad and via openings measure 1 to 4
    /// ticks inside the kernel's band) or stand `need` or more apart. The kernel decides each shape pair, `closest` reports; inside
    /// the band the reported value decides (as `holePairs`).
    static func sliver(_ P: Opening, _ Q: Opening, below need: Double) -> (Double, ScenePoint, ends: Violation.Closest?)? {
        guard let g = gap(P.shapes, Q.shapes, below: need), g.0 > PcbRuleCheck.tolerance else { return nil }
        return g
    }

    /// The gap between two shape sets and the midpoint of its closest points when it is below `need` ticks, 0 (at the contained
    /// vertex or the crossing) when they overlap; nil when they stand `need` or more apart. `ends`: the closest points of a gap
    /// above 0 (`shapeEnds` of the closest shape pair).
    static func gap(_ P: [Shape], _ Q: [Shape], below need: Double) -> (Double, ScenePoint, ends: Violation.Closest?)? {
        let limit = Int64(need.rounded())
        var best: (distance: Double, at: P64, x: Int, y: Int)?
        for (i, x) in P.enumerated() {
            for (j, y) in Q.enumerated() {
                let verdict = SwiftiumGeometry.relation(x, y, need: limit)
                guard verdict != .clear else { continue }
                let c = SwiftiumGeometry.closest(x, y)
                if verdict == .overlap { return (0, ScenePoint(x: Double(c.at.x), y: Double(c.at.y)), nil) }
                if verdict == .uncertain, c.distance >= need { continue }
                if c.distance < best?.distance ?? .infinity { best = (c.distance, c.at, i, j) }
            }
        }
        return best.map { ($0.distance, ScenePoint(x: Double($0.at.x), y: Double($0.at.y)), $0.distance > 0 ? Self.shapeEnds(P[$0.x], Q[$0.y]) : nil) }
    }

    /// The MinimumSolderMaskSliver check of `refs`' openings (`opening`: an owner's openings on this version; `object`: the row as
    /// scopes see it): each against the openings `near` lists on its layer around it grown by the largest minimum, a pair of two
    /// `refs` once, the pairs `pair` admits (`maskPair`). A pair is governed by the first rule whose scopes match it either way round,
    /// counted when the openings' boxes come within its minimum, a violation when their gap is above 0 and short of it by more than the
    /// tolerance. `silk`: SilkToSilkClearance instead, over the silk (`opening`, `near`): the rules `oracle.silkGaps`, the pairs
    /// `silkPair`, overlapping silk measured 0.
    func slivers(_ refs: [PrimitiveRef], silk: Bool = false, pair: @escaping (PrimitiveRef, PrimitiveRef) -> Bool, opening: (PrimitiveRef) -> [Opening]?,
                 object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, near: (PcbLayer, BoundingBox, (PrimitiveRef) -> Void) -> Void, _ pass: inout Pass) {
        let rules = silk ? oracle.silkGaps : oracle.slivers
        guard let reach = rules.map(\.minimum).max() else { return }
        let tolerance = PcbRuleCheck.tolerance, mine = Set(refs)
        var objects: [PrimitiveRef: PcbQueryEvaluator.Object?] = [:]
        func scoped(_ ref: PrimitiveRef) -> PcbQueryEvaluator.Object? {
            if let o = objects[ref] { return o }
            let o = object(ref)
            objects[ref] = o
            return o
        }
        func matched(_ s: PcbQueryEvaluator.Scope, _ o: PcbQueryEvaluator.Object) -> Bool { s.matches(o) == true }
        for (n, a) in refs.enumerated() {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            guard let own = opening(a), let x = scoped(a) else { continue }
            for A in own {
                var others = Set<PrimitiveRef>()
                near(A.layer, Self.box(A.bounds, grow: reach)) { b in if b != a, !mine.contains(b) || a < b, pair(a, b) { others.insert(b) } }
                for b in others.sorted() {
                    guard let B = opening(b)?.first(where: { $0.layer == A.layer }), let y = scoped(b),
                          let r = rules.first(where: { r in matched(r.scope1, x) && matched(r.scope2, y) || matched(r.scope1, y) && matched(r.scope2, x) }),
                          A.bounds.overlaps(B.bounds, grow: r.minimum) else { continue }
                    pass.counts.pairsTested[r.rule] += 1
                    guard !pass.countsOnly, r.minimum > tolerance else { continue }
                    // Measured in the key's order, so a live pass meets the same value and marker as a full one.
                    let key = Violation.Key(rule: r.rule, layer: A.layer, a, b), (P, Q) = key.a == a ? (A, B) : (B, A)
                    guard let (d, at, ends) = silk ? Self.gap(P.shapes, Q.shapes, below: r.minimum - tolerance) : Self.sliver(P, Q, below: r.minimum - tolerance) else { continue }
                    var frame = P.bounds
                    frame.include(Q.bounds)
                    pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, key.a), .primitive(board.document, key.b!)],
                                                      layer: A.layer, measured: d, required: r.minimum, location: at, bounds: frame, closest: ends)))
                }
            }
        }
    }

    /// Whether two silk owners are a SilkToSilkClearance pair ("Silk Text to Any Silk Object"): a text (designator,
    /// comment, free text) against any other silk, its own component's included; two non-text objects never (DM3370, Altium 26.1.1:
    /// only text pairs reported, component outlines touching other silk not).
    static func silkPair(_ a: PrimitiveRef, _ b: PrimitiveRef) -> Bool {
        a != b && (a.kind == .texts || b.kind == .texts)
    }

    /// Whether two opening owners on `board` are a MinimumSolderMaskSliver pair: every pair but two openings of one component on one
    /// net (Likely: DM3370, Altium 26.1.1, does not report J11's shield pads SH1 to SH6, GND, 0.008 mm apart, and reports R195-1 and
    /// U8-26, GND too, 0.024 mm). Free primitives and vias have no component; owners without a net are paired.
    static func maskPair(_ a: PrimitiveRef, _ b: PrimitiveRef, in board: Board) -> Bool {
        let (s, t) = (board.table(a.kind).header, board.table(b.kind).header), (i, j) = (Int(a.slot), Int(b.slot))
        return s.component[i] == .max || s.component[i] != t.component[j] || s.net[i] == .max || s.net[i] != t.net[j]
    }

    /// The solder layer on an overlay's side, and the overlay on a solder layer's side.
    static func facing(_ layer: PcbLayer) -> PcbLayer {
        switch layer.rawValue {
        case 0x0103_0006: PcbLayer(0x0103_000A)
        case 0x0103_0007: PcbLayer(0x0103_000B)
        case 0x0103_000A: PcbLayer(0x0103_0006)
        default: PcbLayer(0x0103_0007)
        }
    }

    /// The SilkToSolderMaskClearance check (`silk`, `mask`: an owner's silk and openings on this version; `object`: the row as scopes
    /// see it): `silkRefs`' silk against the openings `nearMask` lists on that side around it grown by the largest gap, then
    /// `maskRefs`' openings against the silk `nearSilk` lists that is not `silkRefs'` (met from the silk side): each pair once. A
    /// pair is governed by the first rule whose scopes match it either way round, counted when the boxes come within its gap, a
    /// violation when the gap to the opening (CLEARANCETOEXPOSEDCOPPER: to its exposed copper; 0 when they overlap) is short of the
    /// rule by more than the tolerance. A component's silk against its own pads is checked.
    func silkMasks(silk silkRefs: [PrimitiveRef], mask maskRefs: [PrimitiveRef], silk: (PrimitiveRef) -> [Opening]?, mask: (PrimitiveRef) -> [Opening]?,
                   object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, nearSilk: (PcbLayer, BoundingBox, (PrimitiveRef) -> Void) -> Void,
                   nearMask: (PcbLayer, BoundingBox, (PrimitiveRef) -> Void) -> Void, _ pass: inout Pass) {
        guard let reach = oracle.silkMasks.map(\.gap).max() else { return }
        let tolerance = PcbRuleCheck.tolerance, mine = Set(silkRefs)
        var objects: [PrimitiveRef: PcbQueryEvaluator.Object?] = [:]
        func scoped(_ ref: PrimitiveRef) -> PcbQueryEvaluator.Object? {
            if let o = objects[ref] { return o }
            let o = object(ref)
            objects[ref] = o
            return o
        }
        func matched(_ s: PcbQueryEvaluator.Scope, _ o: PcbQueryEvaluator.Object) -> Bool { s.matches(o) == true }
        func check(_ s: PrimitiveRef, _ S: Opening, _ m: PrimitiveRef, _ M: Opening) {
            guard s != m, let x = scoped(s), let y = scoped(m),
                  let r = oracle.silkMasks.first(where: { r in matched(r.scope1, x) && matched(r.scope2, y) || matched(r.scope1, y) && matched(r.scope2, x) }),
                  S.bounds.overlaps(M.bounds, grow: r.gap) else { return }
            pass.counts.pairsTested[r.rule] += 1
            guard !pass.countsOnly, r.gap > tolerance else { return }
            // Measured in the key's order, so a live pass meets the same value and marker as a full one.
            let key = Violation.Key(rule: r.rule, layer: S.layer, s, m), target = r.exposed ? M.copper ?? M.shapes : M.shapes
            let (P, Q) = key.a == s ? (S.shapes, target) : (target, S.shapes)
            guard let (d, at, ends) = Self.gap(P, Q, below: r.gap - tolerance) else { return }
            var frame = S.bounds
            frame.include(M.bounds)
            pass.found.append((key, Violation(key: key, rule: r.name, objects: [.primitive(board.document, key.a), .primitive(board.document, key.b!)],
                                              layer: S.layer, measured: d, required: r.gap, location: at, bounds: frame, closest: ends)))
        }
        for (n, s) in silkRefs.enumerated() {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; return }
            for S in silk(s) ?? [] {
                let side = Self.facing(S.layer)
                var others = Set<PrimitiveRef>()
                nearMask(side, Self.box(S.bounds, grow: reach)) { others.insert($0) }
                for m in others.sorted() { if let M = mask(m)?.first(where: { $0.layer == side }) { check(s, S, m, M) } }
            }
        }
        for (n, m) in maskRefs.enumerated() {
            if n % 1024 == 0, Task.isCancelled { pass.counts.cancelled = true; return }
            for M in mask(m) ?? [] {
                let side = Self.facing(M.layer)
                var others = Set<PrimitiveRef>()
                nearSilk(side, Self.box(M.bounds, grow: reach)) { if !mine.contains($0) { others.insert($0) } }
                for s in others.sorted() { if let S = silk(s)?.first(where: { $0.layer == side }) { check(s, S, m, M) } }
            }
        }
    }

    /// The mask and silk kinds' full pass over the scene's openings and silk, kept for the live advance (`WorkCount.drcMaskSlivers`:
    /// the openings read with a sliver rule; `drcSilkMask`: the silk read with a silk to mask rule; `drcSilkPairs`: the silk read
    /// with a silk to silk rule; `drcSilkBoard`: the silk read with a silk to board region rule and a board region; advances do not count).
    mutating func fullMaskSilk(_ scene: PCBScene) {
        guard oracle.readsMaskSilk else { return }
        if !oracle.slivers.isEmpty || !oracle.silkMasks.isEmpty { masks = MaskOpenings(Self.openings(scene.objects, in: board, copper: oracle.silkMasks.contains(where: \.exposed))) }
        if !oracle.slivers.isEmpty { WorkCount.record(.drcMaskSlivers, board.document, count: masks.count) }
        if oracle.readsSilk { silk = MaskOpenings(Self.openings(scene.objects, in: board, layers: Self.overlays)) }
        if !oracle.silkMasks.isEmpty { WorkCount.record(.drcSilkMask, board.document, count: silk.count) }
        if !oracle.silkGaps.isEmpty { WorkCount.record(.drcSilkPairs, board.document, count: silk.count) }
        if !oracle.silkBoards.isEmpty, !boardRegion.rings.isEmpty { WorkCount.record(.drcSilkBoard, board.document, count: silk.count) }
        var pass = Pass(rules: rules.count)
        let masks = masks, silk = silk, evaluator = evaluator, board = board
        let object = { (ref: PrimitiveRef) in evaluator.object(ref) }
        slivers(masks.of.keys.sorted(), pair: { Self.maskPair($0, $1, in: board) }, opening: { masks.of[$0] }, object: object, near: masks.near, &pass)
        silkMasks(silk: silk.of.keys.sorted(), mask: [], silk: { silk.of[$0] }, mask: { masks.of[$0] }, object: object, nearSilk: silk.near, nearMask: masks.near, &pass)
        slivers(silk.of.keys.sorted(), silk: true, pair: Self.silkPair, opening: { silk.of[$0] }, object: object, near: silk.near, &pass)
        silkBoard(silk.of.keys.sorted(), silk: { silk.of[$0] }, object: object, &pass)
        silkOutline(silk.of.keys.sorted(), silk: { silk.of[$0] }, object: object, &pass)
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// `advanced`'s mask and silk step on the new `board`: the stale owners' openings and silk dropped, the fresh ones' built and
    /// filed, then checked against the kept ones (their old violations went with `drop`).
    mutating func advanceMaskSilk(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, text: PCBTextContext, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        guard oracle.readsMaskSilk else { return }
        let new = Self.openings(of: fresh, in: board, text: text, copper: oracle.silkMasks.contains(where: \.exposed), silk: oracle.readsSilk)
        masks.replace(stale, with: new.openings)
        silk.replace(stale, with: new.silk)
        let masks = masks, silk = silk, board = board
        slivers(new.openings.keys.sorted(), pair: { Self.maskPair($0, $1, in: board) }, opening: { masks.of[$0] }, object: object, near: masks.near, &pass)
        silkMasks(silk: new.silk.keys.sorted(), mask: new.openings.keys.sorted(), silk: { silk.of[$0] }, mask: { masks.of[$0] }, object: object,
                  nearSilk: silk.near, nearMask: masks.near, &pass)
        slivers(new.silk.keys.sorted(), silk: true, pair: Self.silkPair, opening: { silk.of[$0] }, object: object, near: silk.near, &pass)
        silkBoard(new.silk.keys.sorted(), silk: { new.silk[$0] }, object: object, &pass)
        silkOutline(new.silk.keys.sorted(), silk: { new.silk[$0] }, object: object, &pass)
    }

    /// `counted`'s mask and silk step: the pairs `stale` owners' openings and silk counted on this version.
    func countMaskSilk(_ stale: [PrimitiveRef], object: (PrimitiveRef) -> PcbQueryEvaluator.Object?, _ pass: inout Pass) {
        slivers(stale, pair: { Self.maskPair($0, $1, in: board) }, opening: { masks.of[$0] }, object: object, near: masks.near, &pass)
        silkMasks(silk: stale, mask: stale, silk: { silk.of[$0] }, mask: { masks.of[$0] }, object: object, nearSilk: silk.near, nearMask: masks.near, &pass)
        slivers(stale, silk: true, pair: Self.silkPair, opening: { silk.of[$0] }, object: object, near: silk.near, &pass)
        silkBoard(stale, silk: { silk.of[$0] }, object: object, &pass)
        silkOutline(stale, silk: { silk.of[$0] }, object: object, &pass)
    }

    /// `preview`'s mask and silk step on `fork`: the fresh owners' openings and silk against the kept ones less the stale owners',
    /// nothing stored.
    func previewMaskSilk(stale: Set<PrimitiveRef>, fresh: Set<PrimitiveRef>, in fork: Board, text: PCBTextContext, object: (PrimitiveRef) -> PcbQueryEvaluator.Object?,
                         _ pass: inout Pass) {
        guard oracle.readsMaskSilk else { return }
        let new = Self.openings(of: fresh, in: fork, text: text, copper: oracle.silkMasks.contains(where: \.exposed), silk: oracle.readsSilk)
        func lookup(_ kept: MaskOpenings, _ new: [PrimitiveRef: [Opening]]) -> (PrimitiveRef) -> [Opening]? { { new[$0] ?? (stale.contains($0) ? nil : kept.of[$0]) } }
        func near(_ kept: MaskOpenings, _ new: [PrimitiveRef: [Opening]]) -> (PcbLayer, BoundingBox, (PrimitiveRef) -> Void) -> Void {
            { layer, box, body in
                kept.near(layer, box) { if !stale.contains($0), new[$0] == nil { body($0) } }
                for (ref, list) in new where list.contains(where: { $0.layer == layer && Self.box($0.bounds, grow: 0).intersects(box) }) { body(ref) }
            }
        }
        slivers(new.openings.keys.sorted(), pair: { Self.maskPair($0, $1, in: fork) }, opening: lookup(masks, new.openings), object: object, near: near(masks, new.openings), &pass)
        silkMasks(silk: new.silk.keys.sorted(), mask: new.openings.keys.sorted(), silk: lookup(silk, new.silk), mask: lookup(masks, new.openings), object: object,
                  nearSilk: near(silk, new.silk), nearMask: near(masks, new.openings), &pass)
        slivers(new.silk.keys.sorted(), silk: true, pair: Self.silkPair, opening: lookup(silk, new.silk), object: object, near: near(silk, new.silk), &pass)
        // ponytail: the committed board region; a dragged board cutout region is measured on commit (a full pass).
        silkBoard(new.silk.keys.sorted(), silk: { new.silk[$0] }, object: object, &pass)
        silkOutline(new.silk.keys.sorted(), silk: { new.silk[$0] }, object: object, &pass)
    }
}
