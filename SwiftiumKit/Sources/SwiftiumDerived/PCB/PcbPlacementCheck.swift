// The placement kinds (B3 drc-placement): Height (A1) per component and ComponentClearance (A2) per component pair.
// A component is tested as an object of its own (`PcbQueryEvaluator.Scope.matches(component:in:)`); a violation is keyed through a
// stand-in primitive the component owns (its first body, else its lowest row) and names the component. The full pass, `advanced`
// and `preview` call `placement` for the components their refs belong to; the components' rows and shapes are kept on the state
// (`PlacementCache`, built by the full pass, patched by `advanced`), so a live check never scans the primitive tables.
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND words of Height (`MaxMinHeight`: the legacy alias).
    static let heightKinds = ["Height", "MaxMinHeight"]
    static let componentClearanceKinds = ["ComponentClearance"]

    /// A checked ComponentClearance rule: GAP and VERTICALGAP in ticks (`vertical` nil: the 100000 mil "infinite" sentinel or
    /// above, the vertical separation is ignored), SHOWDISTANCES, DONOTCHECKWITHOUT3DBODY (`bodiesOnly`).
    public struct ComponentGap: Sendable {
        public let rule: Int
        public let name: String
        let scope1, scope2: PcbQueryEvaluator.Scope
        public let gap: Double, vertical: Double?
        public let showDistances: Bool, bodiesOnly: Bool
        public let reasons: [String]
    }

    /// Whether a placement rule is checked, and each one's position with its parse reasons (`PcbDrc` reasons and statuses).
    var placementChecked: Bool { !heights.isEmpty || !componentGaps.isEmpty }
    var placementRules: [(rule: Int, reasons: [String])] { heights.map { ($0.rule, $0.reasons) } + componentGaps.map { ($0.rule, $0.reasons) } + rooms.map { ($0.rule, $0.reasons) } }

    /// Parses the ComponentClearance rules as `heightRules`, binary: a refused rule (no saved fields, a missing or unreadable GAP or
    /// VERTICALGAP, a COLLISIONCHECKMODE that is no integer, an invalid scope) shadows the rules below it; a scope unknown for some
    /// component makes the rule (and those below) partial. COLLISIONCHECKMODE is read only (every value checks the bodies).
    static func componentGapRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [ComponentGap] {
        var shadow: String?, out: [ComponentGap] = []
        let c = board.components
        for i in ordered(rules, componentClearanceKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            guard let gap = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "GAP")), let vertical = PcbRuleCheck.ticks(PcbRuleCheck.value(rule, "VERTICALGAP")) else {
                refuse("no readable GAP and VERTICALGAP"); continue
            }
            if let mode = PcbRuleCheck.value(rule, "COLLISIONCHECKMODE"), Int(mode) == nil { refuse("COLLISIONCHECKMODE \(mode) is unreadable"); continue }
            let one = scope(rule.scope1), two = scope(rule.scope2)
            if let invalid = invalid(one, 1) ?? invalid(two, 2) { refuse(invalid); continue }
            for (n, s) in [one, two].enumerated() {
                guard let unknown = unknown(s, n + 1, board), (0..<c.slotCount).contains(where: { c.isLive($0) && s.matches(component: UInt32($0), in: board) == nil }) else { continue }
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(ComponentGap(rule: i, name: rule.name, scope1: one, scope2: two, gap: gap, vertical: vertical >= 1e9 ? nil : vertical,
                                    showDistances: PcbRuleCheck.flag(rule, "SHOWDISTANCES"), bodiesOnly: PcbRuleCheck.flag(rule, "DONOTCHECKWITHOUT3DBODY"), reasons: why))
        }
        return out
    }

    public struct Height: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// MINHEIGHT, PREFHEIGHT and MAXHEIGHT in ticks; PREFHEIGHT is read and validated, never a violation (placement only).
        public let low: Double, preferred: Double, high: Double
        public let reasons: [String]
    }

    /// Parses the Height rules as `holeRules` parses the hole kinds: priority order, a refused rule (no saved fields, a missing or
    /// unreadable key, a negative MAXHEIGHT, MINHEIGHT above MAXHEIGHT, PREFHEIGHT outside them, an invalid scope) shadows the rules
    /// below it with a reason; a scope unknown for some component makes the rule (and those below) partial.
    static func heightRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [Height] {
        var shadow: String?, out: [Height] = []
        for i in ordered(rules, heightKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let read = ["MINHEIGHT", "PREFHEIGHT", "MAXHEIGHT"].map { PcbRuleCheck.ticks(PcbRuleCheck.value(rule, $0)) }
            guard let low = read[0], let preferred = read[1], let high = read[2] else { refuse("no readable MINHEIGHT, PREFHEIGHT and MAXHEIGHT"); continue }
            guard high >= 0 else { refuse("MAXHEIGHT is negative"); continue }
            guard low <= high else { refuse("MINHEIGHT is above MAXHEIGHT"); continue }
            guard low <= preferred, preferred <= high else { refuse("PREFHEIGHT is outside MINHEIGHT to MAXHEIGHT"); continue }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            let c = board.components
            if let unknown = unknown(one, 1, board), (0..<c.slotCount).contains(where: { c.isLive($0) && one.matches(component: UInt32($0), in: board) == nil }) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(Height(rule: i, name: rule.name, scope: one, low: low, preferred: preferred, high: high, reasons: why))
        }
        return out
    }
}

extension PcbDrc {
    /// One component as the placement kinds read it: its stand-in row, tallest body, bodies (outline ring in board coordinates,
    /// standoff and overall height above its side), the box its other rows draw on copper and Multi-Layer (with a saved HEIGHT the
    /// overlay too) when it has no body (the footprint fallback; keep-outs and texts left out), and its bounds (bodies, else footprint).
    struct PlacedComponent: Sendable {
        struct Solid: Sendable { var ring: [ScenePoint], low: Double, high: Double, bounds: SceneBounds }
        var standIn: PrimitiveRef, body: Int64 = 0
        var bodies: [Solid] = []
        var footprint = SceneBounds.empty
        var bounds: SceneBounds { bodies.isEmpty ? footprint : bodies.reduce(into: .empty) { $0.include($1.bounds) } }
        /// The component's height: its tallest body when above 0, else `saved` (Components6 HEIGHT), as Altium measures it
        /// (LimeSDR IC25: HEIGHT 433 mil, body 59 mil, no violation under a 105 mil maximum).
        func height(saved: Int64) -> Double { Double(body > 0 ? body : max(0, saved)) }
    }

    /// The placement kinds' component rows (one counting sort of every table's component column per full pass, dead rows filtered
    /// on read), the live rows of the components an advance re-read, and every live component's shape on the state's board.
    struct PlacementCache: Sendable {
        var rows: PCBPicker.OwnerRows?
        var patched: [UInt32: [PrimitiveRef]] = [:]
        var shapes: [UInt32: PlacedComponent] = [:]
        /// The free bodies (ComponentBodies6 rows no component owns: Urukul's "Panel" and "7579" STEP bodies) by body slot.
        var free: [UInt32: PlacedComponent.Solid] = [:]

        func rows(of c: UInt32) -> [PrimitiveRef] { patched[c] ?? rows.map { Array($0[c]) } ?? [] }

        /// `components` re-read on `board`, a later version or a fork of the cached one: their rows are their cached rows and
        /// `refs` that `board` holds live under them; their shapes are rebuilt, and the free bodies among `refs` re-read.
        mutating func reread(_ components: Set<UInt32>, _ refs: Set<PrimitiveRef>, on board: Board) {
            rereadRows(components, refs, on: board)
            for c in components { shapes[c] = nil }
            let fresh = PcbDrc.shapes(of: components, rows: { rows(of: $0) }, in: board)
            shapes.merge(fresh) { $1 }
            for ref in refs where ref.kind == .bodies { free[ref.slot] = PcbDrc.freeBody(Int(ref.slot), in: board) }
        }

        /// `reread`'s rows alone (RoomDefinition reads no shape).
        mutating func rereadRows(_ components: Set<UInt32>, _ refs: Set<PrimitiveRef>, on board: Board) {
            var candidates = Dictionary(uniqueKeysWithValues: components.map { ($0, Set(rows(of: $0))) })
            for ref in refs {
                let table = board.table(ref.kind)
                if table.isLive(Int(ref.slot)), components.contains(table.header.component[Int(ref.slot)]) { candidates[table.header.component[Int(ref.slot)]]?.insert(ref) }
            }
            for (c, list) in candidates { patched[c] = PcbDrc.live(list.sorted(), of: c, in: board) }
        }
    }

    /// The refs of `rows` live on `board` under component `c`.
    static func live(_ rows: [PrimitiveRef], of c: UInt32, in board: Board) -> [PrimitiveRef] {
        rows.filter { let t = board.table($0.kind); return t.isLive(Int($0.slot)) && t.header.component[Int($0.slot)] == c }
    }

    /// Body row `s`'s solid: its outline extruded between its heights; nil without an outline.
    static func solid(_ s: Int, in board: Board) -> PlacedComponent.Solid? {
        let b = board.bodies.columns
        guard !b.contours[s].isEmpty else { return nil }
        let ring = board.contours[b.contours[s].lowerBound].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }
        return ring.isEmpty ? nil : .init(ring: ring, low: Double(b.standoffHeight[s]), high: Double(b.overallHeight[s]), bounds: ring.reduce(into: .empty) { $0.include($1) })
    }

    /// Body row `s`'s solid when it is live and free (no component owns it) on `board`.
    static func freeBody(_ s: Int, in board: Board) -> PlacedComponent.Solid? {
        board.bodies.isLive(s) && board.bodies.header.component[s] == .max ? solid(s, in: board) : nil
    }

    /// The slots of the free bodies among `refs` on `board`.
    static func freeBodies(_ refs: some Sequence<PrimitiveRef>, in board: Board) -> Set<UInt32> {
        Set(refs.lazy.filter { $0.kind == .bodies && board.bodies.isLive(Int($0.slot)) && board.bodies.header.component[Int($0.slot)] == .max }.map(\.slot))
    }

    /// The shapes of the live `components` owning a row (`rows`: in `PrimitiveKind` then slot order) on `board`. The footprint boxes
    /// of the components without a body come from one scene build of their rows. ponytail: a body is its outline's projection
    /// extruded between its heights, no 3D mesh (pcb-drc.md, Placement kinds).
    static func shapes(of components: some Sequence<UInt32>, rows: (UInt32) -> [PrimitiveRef], in board: Board) -> [UInt32: PlacedComponent] {
        let b = board.bodies.columns
        var out: [UInt32: PlacedComponent] = [:], bare = Set<PrimitiveRef>()
        for c in components where board.components.isLive(Int(c)) {
            let list = live(rows(c), of: c, in: board)
            guard let first = list.first else { continue }
            var p = PlacedComponent(standIn: list.first { $0.kind == .bodies } ?? first)
            for ref in list where ref.kind == .bodies {
                p.body = max(p.body, b.overallHeight[Int(ref.slot)])
                if let solid = solid(Int(ref.slot), in: board) { p.bodies.append(solid) }
            }
            // A keep-out is no solid (Urukul FTG4's Bottom Layer keep-out region reaches R143's body: Altium reports no pair).
            if p.bodies.isEmpty { bare.formUnion(list.lazy.filter { $0.kind != .texts && $0.kind != .bodies && !PcbRuleCheck.isKeepout(board, $0) }) }
            out[c] = p
        }
        // Copper and Multi-Layer; with a saved HEIGHT the overlay too (Urukul WASHER4-9 and TP0-TP10: Altium reports them through
        // their overlay outlines). Without HEIGHT an overlay outline is no solid (LimeSDR LEDS2, a light-pipe standoff whose overlay
        // outline covers the LED LED2 under it: Altium reports no clearance violation).
        // Mechanical layers are left out: adding them changed no Urukul violation or pair tested.
        for object in PCBScene.objects(of: bare, in: board, text: .init()) {
            guard case .pcb(let ref) = object.identity, case .pcb(let layer) = object.layer else { continue }
            let c = board.table(ref.kind).header.component[Int(ref.slot)], overlay = layer.rawValue == 0x0103_0006 || layer.rawValue == 0x0103_0007
            guard PcbRuleCheck.signal(layer) || layer.rawValue == 0x0103_000F || overlay && board.components.columns.height[Int(c)] > 0 else { continue }
            object.geometry.include(into: &out[c]!.footprint)
        }
        return out
    }

    /// The XY distance between the closed outlines `a` and `b` and the midpoint of their closest points: 0 where edges cross or one
    /// outline holds the other. ponytail: every edge pair, O(n·m) per body pair (body outlines hold tens of points).
    /// `ends`: the closest points, on `a` then on `b` (nil at 0).
    static func ringGap(_ a: [ScenePoint], _ b: [ScenePoint]) -> (distance: Double, at: ScenePoint, ends: Violation.Closest?) {
        func cross(_ o: ScenePoint, _ p: ScenePoint, _ q: ScenePoint) -> Double { (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x) }
        if let p = a.first, SceneTriangulation.contains(p, in: b) { return (0, p, nil) }
        if let q = b.first, SceneTriangulation.contains(q, in: a) { return (0, q, nil) }
        var best = (distance: Double.infinity, at: ScenePoint(x: 0, y: 0), ends: Violation.Closest?.none)
        // `onA`: p lies on ring a (c on b), else on b.
        func consider(_ p: ScenePoint, _ s: ScenePoint, _ e: ScenePoint, onA: Bool) {
            let dx = e.x - s.x, dy = e.y - s.y, length = dx * dx + dy * dy
            let u = length == 0 ? 0 : max(0, min(1, ((p.x - s.x) * dx + (p.y - s.y) * dy) / length))
            let c = ScenePoint(x: s.x + u * dx, y: s.y + u * dy), d = hypot(p.x - c.x, p.y - c.y)
            if d < best.distance { best = (d, ScenePoint(x: (p.x + c.x) / 2, y: (p.y + c.y) / 2), d > 0 ? (onA ? Violation.Closest(p, c) : Violation.Closest(c, p)) : nil) }
        }
        for i in a.indices {
            let p0 = a[i], p1 = a[(i + 1) % a.count]
            for j in b.indices {
                let q0 = b[j], q1 = b[(j + 1) % b.count], d0 = cross(q0, q1, p0), d1 = cross(q0, q1, p1)
                if d0 * d1 < 0, cross(p0, p1, q0) * cross(p0, p1, q1) < 0 {
                    let t = d0 / (d0 - d1)
                    return (0, ScenePoint(x: p0.x + t * (p1.x - p0.x), y: p0.y + t * (p1.y - p0.y)), nil)
                }
                consider(p0, q0, q1, onA: true); consider(q0, p0, p1, onA: false)
            }
        }
        return best
    }

    /// Whether the interiors of the closed outlines `a` and `b` overlap (their intersection has an area; whole ticks).
    static func overlap(_ a: [ScenePoint], _ b: [ScenePoint]) -> Bool {
        func ring(_ r: [ScenePoint]) -> [P64] { r.map { P64(Int64($0.x.rounded()), Int64($0.y.rounded())) } }
        return (PolygonBoolean.tree(.intersection, [ring(a)], [ring(b)], evenOdd: true)?.area ?? 0) > 0
    }

    /// The live components owning the live rows of `refs` on `board`.
    static func owners(_ refs: some Sequence<PrimitiveRef>, in board: Board) -> Set<UInt32> {
        var out = Set<UInt32>()
        for ref in refs {
            let table = board.table(ref.kind)
            guard table.isLive(Int(ref.slot)) else { continue }
            let c = table.header.component[Int(ref.slot)]
            if board.components.isLive(Int(c)) { out.insert(c) }
        }
        return out
    }

    /// The placement check of `components` (nil: every live one) on `board`, `cache` its components' rows and shapes. Height: the
    /// first Height rule whose scope 1 matches the component itself governs it; the height is its tallest body when above 0, else
    /// Components6 HEIGHT, else 0 (`PlacedComponent.height`). ComponentClearance: `componentGaps`. A component owning no row is read, not tested (no stand-in to
    /// key it). `bodies`: the free bodies a live check tests again (a full pass tests every one). Returns the components read
    /// (`WorkCount.drcPlacement` of a full pass; free bodies are not counted).
    @discardableResult func placement(_ components: Set<UInt32>?, bodies: Set<UInt32> = [], in board: Board, _ cache: PlacementCache, _ pass: inout Pass) -> Int {
        guard oracle.placementChecked else { return 0 }
        let table = board.components, tolerance = PcbRuleCheck.tolerance, shapes = cache.shapes
        var read = 0, broken: [(slot: UInt32, rule: PcbRuleOracle.Height, measured: Double, required: Double, standIn: PrimitiveRef)] = []
        for (n, s) in (components.map { $0.sorted() } ?? (0..<table.slotCount).map(UInt32.init)).enumerated() where table.isLive(Int(s)) {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            read += 1
            guard let o = shapes[s], let r = oracle.heights.first(where: { $0.scope.matches(component: s, in: board) == true }) else { continue }
            pass.counts.objectsTested[r.rule] += 1
            let height = o.height(saved: table.columns.height[Int(s)])
            if height < r.low - tolerance { broken.append((s, r, height, r.low, o.standIn)) }
            else if height > r.high + tolerance { broken.append((s, r, height, r.high, o.standIn)) }
        }
        componentGaps(components, bodies: bodies, in: board, cache, &pass)
        guard !pass.countsOnly, !broken.isEmpty else { return read }
        // The violating components' frames: their origin and every row the scene draws for them, one build.
        var frames: [UInt32: SceneBounds] = [:]
        for object in PCBScene.objects(of: Set(broken.flatMap { Self.live(cache.rows(of: $0.slot), of: $0.slot, in: board) }), in: board, text: .init()) {
            guard case .pcb(let ref) = object.identity else { continue }
            object.geometry.include(into: &frames[board.table(ref.kind).header.component[Int(ref.slot)], default: .empty])
        }
        for b in broken {
            let s = Int(b.slot), layer = table.columns.layer[s], origin = ScenePoint(x: Double(table.columns.x[s]), y: Double(table.columns.y[s]))
            var frame = frames[b.slot] ?? .empty
            frame.include(origin)
            let key = Violation.Key(rule: b.rule.rule, layer: layer, b.standIn)
            pass.found.append((key, Violation(key: key, rule: b.rule.name, objects: ComponentID(board.document, b.slot).map { [.component($0)] } ?? [], layer: layer,
                                              measured: b.measured, required: b.required, location: origin, bounds: frame, designator: table.columns.designator[s])))
        }
        return read
    }

    /// The ComponentClearance check of the pairs holding a component of `components` (nil: every pair) on `board`. Only components
    /// on the same side pair; the pair is governed by the first rule (ascending priority) whose scope 1 matches one and scope 2 the
    /// other. Its shapes are the components' bodies, else (DONOTCHECKWITHOUT3DBODY FALSE) the footprint box (`shapes`) from 0 to its height
    /// (pcb-drc.md, Placement kinds); a pair is tested when the boxes come within the largest GAP. It breaks the rule when two solids are less than GAP
    /// apart in XY (0 overlapping) or collide (interiors overlap: GAP 0) and, unless VERTICALGAP is infinite, are less than VERTICALGAP
    /// apart vertically or their heights overlap or touch (VERTICALGAP 0); a negative GAP passes every pair (pcb-drc.md, Placement kinds). Broad phase: the full pass sweeps the boxes sorted by left edge; a live check tests
    /// its components against every shape box (O(changed x components), a few thousand box tests on the large board).
    /// A free body (`cache.free`) pairs with the top-side components (BODYPROJECTION is not read; Urukul's are 0, the top): the
    /// rule's scopes match it as a primitive (`All` does, `InComponent` does not); free bodies never pair with each other (Urukul:
    /// no Panel-7579 line). `bodies`: the free bodies a live check tests against every component.
    func componentGaps(_ components: Set<UInt32>?, bodies: Set<UInt32>, in board: Board, _ cache: PlacementCache, _ pass: inout Pass) {
        let gaps = oracle.componentGaps, shapes = cache.shapes
        guard let widest = gaps.map(\.gap).max() else { return }
        let tolerance = PcbRuleCheck.tolerance, reach = max(0, widest) + tolerance, table = board.components
        var matched: [UInt32: [(Bool, Bool)]] = [:], freeMatched: [UInt32: [(Bool, Bool)]] = [:]
        func scopes(_ c: UInt32) -> [(Bool, Bool)] {
            if let m = matched[c] { return m }
            let m = gaps.map { ($0.scope1.matches(component: c, in: board) == true, $0.scope2.matches(component: c, in: board) == true) }
            matched[c] = m
            return m
        }
        func freeScopes(_ f: UInt32) -> [(Bool, Bool)] {
            if let m = freeMatched[f] { return m }
            // As a would-be row (its kind and layer, no groups): the same answer for a body the committed board does not hold.
            let layer = board.bodies.header.layer[Int(f)]
            func free(_ s: PcbQueryEvaluator.Scope) -> Bool { s.matches(kind: .bodies, layer: layer, net: nil, component: nil, polygon: nil, itself: true) == true }
            let m = gaps.map { (free($0.scope1), free($0.scope2)) }
            freeMatched[f] = m
            return m
        }
        func solids(_ c: UInt32, _ p: PlacedComponent) -> [PlacedComponent.Solid] {
            guard p.bodies.isEmpty else { return p.bodies }
            let f = p.footprint
            return f.isEmpty ? [] : [.init(ring: [ScenePoint(x: f.minX, y: f.minY), ScenePoint(x: f.maxX, y: f.minY), ScenePoint(x: f.maxX, y: f.maxY), ScenePoint(x: f.minX, y: f.maxY)],
                                           low: 0, high: p.height(saved: table.columns.height[Int(c)]), bounds: f)]
        }
        func apart(_ a: SceneBounds, _ b: SceneBounds) -> Double { hypot(max(0, a.minX - b.maxX, b.minX - a.maxX), max(0, a.minY - b.maxY, b.minY - a.maxY)) }
        // The governing rule of a pair with these scope results, counted; nil when none governs or it skips the pair.
        func governing(_ x: [(Bool, Bool)], _ y: [(Bool, Bool)], bodies: Bool) -> PcbRuleOracle.ComponentGap? {
            guard let rule = gaps.indices.first(where: { x[$0].0 && y[$0].1 || y[$0].0 && x[$0].1 }).map({ gaps[$0] }), !rule.bodiesOnly || bodies else { return nil }
            pass.counts.pairsTested[rule.rule] += 1
            return rule
        }
        // The pair's breaking measure under `rule` (nil: it passes, or only counting).
        func closest(_ P: [PlacedComponent.Solid], _ Q: [PlacedComponent.Solid], _ rule: PcbRuleOracle.ComponentGap) -> (distance: Double, at: ScenePoint, ends: Violation.Closest?)? {
            let limit = rule.gap - tolerance
            guard !pass.countsOnly, rule.gap > -tolerance else { return nil }
            var best: (distance: Double, at: ScenePoint, ends: Violation.Closest?)?
            for p in P {
                for q in Q where apart(p.bounds, q.bounds) < max(limit, tolerance) {
                    // A collision (the heights overlap, touching counts: a bodiless 0-height box on the board collides) breaks any
                    // VERTICALGAP; else the separation must be below it.
                    let separation = max(q.low - p.high, p.low - q.high)
                    if let vertical = rule.vertical, separation > tolerance, separation >= vertical - tolerance { continue }
                    let d = Self.ringGap(p.ring, q.ring)
                    if d.distance < min(limit, best?.distance ?? .infinity) { best = d }
                    // A collision breaks GAP 0: the outlines' interiors overlap (touching outlines do not).
                    else if best == nil, d.distance <= tolerance, Self.overlap(p.ring, q.ring) { best = d }
                }
            }
            return best
        }
        func report(_ rule: PcbRuleOracle.ComponentGap, _ layer: PcbLayer, _ a: PrimitiveRef, _ b: PrimitiveRef, _ frame: SceneBounds, objects: [ObjectRef], designator: String,
                    _ best: (distance: Double, at: ScenePoint, ends: Violation.Closest?)) {
            let key = Violation.Key(rule: rule.rule, layer: layer, a, b)
            pass.found.append((key, Violation(key: key, rule: rule.name, objects: objects, layer: layer, measured: best.distance, required: rule.gap, location: best.at,
                                              bounds: frame, designator: designator, showsDistance: rule.showDistances, closest: best.ends)))
        }
        // `a` < `b`, both live with a shape.
        func test(_ a: UInt32, _ A: PlacedComponent, _ b: UInt32, _ B: PlacedComponent) {
            let layer = table.columns.layer[Int(a)]
            guard layer == table.columns.layer[Int(b)], apart(A.bounds, B.bounds) <= reach,
                  let rule = governing(scopes(a), scopes(b), bodies: !A.bodies.isEmpty && !B.bodies.isEmpty), let best = closest(solids(a, A), solids(b, B), rule) else { return }
            var frame = A.bounds
            frame.include(B.bounds)
            report(rule, layer, A.standIn, B.standIn, frame, objects: [a, b].compactMap { ComponentID(board.document, $0).map(ObjectRef.component) },
                   designator: "\(table.columns.designator[Int(a)]) and \(table.columns.designator[Int(b)])", best)
        }
        // Component `c` (live with a shape) against free body `f`: keyed by the component's stand-in then the body row, objects the
        // component and the body, "J2 and a free 3D body".
        let topSide = PcbLayer(0x0100_0001)
        func testFree(_ c: UInt32, _ C: PlacedComponent, _ f: UInt32, _ F: PlacedComponent.Solid) {
            guard table.columns.layer[Int(c)] == topSide, apart(C.bounds, F.bounds) <= reach,
                  let rule = governing(scopes(c), freeScopes(f), bodies: !C.bodies.isEmpty), let best = closest(solids(c, C), [F], rule) else { return }
            var frame = C.bounds
            frame.include(F.bounds)
            let body = PrimitiveRef(.bodies, f)
            report(rule, topSide, C.standIn, body, frame, objects: (ComponentID(board.document, c).map { [ObjectRef.component($0)] } ?? []) + [.primitive(board.document, body)],
                   designator: "\(table.columns.designator[Int(c)]) and a free 3D body", best)
        }
        // ponytail: every free body against every component, O(free x components); a board holds a handful (Urukul 6).
        let free = cache.free.keys.sorted()
        if let components {
            let all = shapes.keys.sorted()
            for a in components.sorted() {
                guard table.isLive(Int(a)), let A = shapes[a] else { continue }
                for b in all where b != a && (b > a || !components.contains(b)) && table.isLive(Int(b)) {
                    let B = shapes[b]!
                    if a < b { test(a, A, b, B) } else { test(b, B, a, A) }
                }
                for f in free where !bodies.contains(f) { testFree(a, A, f, cache.free[f]!) }
            }
            for f in bodies.sorted() {
                guard let F = cache.free[f] else { continue }
                for c in all where table.isLive(Int(c)) { testFree(c, shapes[c]!, f, F) }
            }
            return
        }
        for f in free {
            for c in shapes.keys.sorted() where table.isLive(Int(c)) { testFree(c, shapes[c]!, f, cache.free[f]!) }
        }
        let sorted = shapes.filter { table.isLive(Int($0.key)) && !$0.value.bounds.isEmpty }.map { ($0.key, $0.value, $0.value.bounds) }.sorted { ($0.2.minX, $0.0) < ($1.2.minX, $1.0) }
        for i in sorted.indices {
            if i % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; return }
            for j in sorted.indices.dropFirst(i + 1) {
                guard sorted[j].2.minX <= sorted[i].2.maxX + reach else { break }
                let (p, q) = sorted[i].0 < sorted[j].0 ? (sorted[i], sorted[j]) : (sorted[j], sorted[i])
                test(p.0, p.1, q.0, q.1)
            }
        }
    }

    /// The placement kinds' full pass over every component (`WorkCount.drcPlacement`: the components read; advances do not count):
    /// builds the state's `placed` cache (the rows of every component, one counting sort, and their shapes).
    mutating func fullPlacement() {
        guard oracle.placementChecked else { return }
        let rows = PCBPicker.OwnerRows(PrimitiveKind.allCases.map { board.table($0).header.component }, owners: board.components.slotCount)
        placed = PlacementCache(rows: rows)
        placed.shapes = Self.shapes(of: (0..<board.components.slotCount).lazy.map(UInt32.init), rows: { Array(rows[$0]) }, in: board)
        if !oracle.componentGaps.isEmpty {
            for s in 0..<board.bodies.slotCount { placed.free[UInt32(s)] = Self.freeBody(s, in: board) }
        }
        var pass = Pass(rules: rules.count)
        WorkCount.record(.drcPlacement, board.document, count: placement(nil, in: board, placed, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// `advanced`: the components owning `refs` (stale, fresh and changed body rows) on `old` or on this board, and the free bodies
    /// among them, are checked again:
    /// what they counted on `old` subtracted (DF-840), their entries dropped (keyed by a row they own on `old`), their rows and
    /// shapes re-read, the new entries added to `pass`. Component rows never change here (`advanced` rebuilds then).
    mutating func advancePlacement(from old: Board, _ refs: Set<PrimitiveRef>, _ pass: inout Pass) {
        guard oracle.placementChecked else { return }
        let components = Self.owners(refs, in: old).union(Self.owners(refs, in: board))
        let free = Self.freeBodies(refs, in: old).union(Self.freeBodies(refs, in: board))
        guard !components.isEmpty || !free.isEmpty else { return }
        var before = Pass(rules: rules.count)
        before.countsOnly = true
        placement(components, bodies: free, in: old, placed, &before)
        counts.add(before.counts, sign: -1)
        let mine = Set(oracle.placementRules.map(\.rule))
        func owned(_ ref: PrimitiveRef?) -> Bool {
            guard let ref else { return false }
            let table = old.table(ref.kind)
            return table.isLive(Int(ref.slot)) && (components.contains(table.header.component[Int(ref.slot)]) || ref.kind == .bodies && free.contains(ref.slot))
        }
        order.removeAll { key in
            guard mine.contains(key.rule), owned(key.a) || owned(key.b) else { return false }
            violations.removeValue(forKey: key)
            return true
        }
        placed.reread(components, refs, on: board)
        placement(components, bodies: free, in: board, placed, &pass)
    }

    /// `preview`: the components owning `refs` before or after `delta` and those it changes, and the free bodies among `refs`,
    /// re-read and checked on `fork`. A component the delta places is not (its scope result is unknown on the committed board).
    func previewPlacement(_ delta: BoardDelta, _ refs: Set<PrimitiveRef>, fork: Board, _ pass: inout Pass) {
        guard oracle.placementChecked else { return }
        let components = Self.owners(refs, in: board).union(Self.owners(refs, in: fork)).union(delta.changedComponents.keys)
        let free = Self.freeBodies(refs, in: fork)
        guard !components.isEmpty || !free.isEmpty else { return }
        var local = placed
        local.reread(components, refs, on: fork)
        placement(components, bodies: free, in: fork, local, &pass)
    }
}
