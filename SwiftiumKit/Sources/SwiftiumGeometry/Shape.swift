// SwiftiumGeometry: exact geometry in ticks for DRC, picking and routing (C4, docs/ai-reference/plans/pcb-editor-contracts.md).
// A leaf target that imports nothing: SIMD2 and Int128 are in the standard library; trigonometry for arcs is the series below.

/// A point in ticks (1 tick = 1/10,000 mil = 2.54 nm).
public typealias P64 = SIMD2<Int64>

/// Copper, a hole or a probe: a core swept by `radius`, with `error` ticks of slack when the core only approximates the real
/// boundary (a rounded fractional contour, a flattened glyph; an arc's chords add their own sagitta inside the kernel).
public struct Shape: Sendable, Hashable {
    public enum Core: Sendable, Hashable {
        /// A track, a round or oval pad; a point (both ends equal) is a circle once swept.
        case segment(P64, P64)
        /// A rotated rectangle or an octagon, counter-clockwise (either orientation reads the same).
        case convex([P64])
        /// Degrees counter-clockwise from +x; an end at or before the start (modulo 360) sweeps the full circle.
        case arc(center: P64, radius: Int64, startDegrees: Double, endDegrees: Double)
        /// A region, a pour piece or a text's glyphs: filled rings, even-odd unless `nonZero`.
        case polygon(rings: [[P64]], nonZero: Bool)
    }
    public var core: Core
    /// Grown by, >= 0.
    public var radius: Int64
    /// How far the core may be off the real boundary; 0 = exact.
    public var error: Int64

    public init(_ core: Core, radius: Int64 = 0, error: Int64 = 0) {
        self.core = core
        self.radius = radius
        self.error = error
    }

    /// The core's box grown by `radius + error` (an arc's box is its whole circle's); min above max for a core without vertices.
    public var bounds: (min: P64, max: P64) {
        let grow = P64(repeating: radius &+ error)
        if case let .arc(c, r, _, _) = core { return (c &- P64(repeating: r) &- grow, c &+ P64(repeating: r) &+ grow) }
        var lo = P64(repeating: .max), hi = P64(repeating: .min)
        for p in vertices(core) { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        return lo.x > hi.x ? (lo, hi) : (lo &- grow, hi &+ grow)
    }
}

/// `overlap`: the shapes share area (touching included); `closer`: 0 < gap < need; `clear`: gap >= need and > 0.
public enum Relation: Sendable, Equatable { case overlap, closer, clear, uncertain }

/// Exact (Int128, no square root) for segment, convex and polygon cores when every coordinate, `need`, radius and error is under
/// 2^30 ticks (2.7 m); arcs and a nonzero error decide outside the error band (overlap only when the sweep absorbs the error or a
/// vertex lies deeper inside the other shape than the error) and answer `.uncertain` inside it; beyond 2^30 `.uncertain`. Never a
/// wrong definite answer, and never a call to `closest`.
public func relation(_ a: Shape, _ b: Shape, need: Int64) -> Relation {
    // Two swept segments (the DRC's edge pairs): no arrays.
    if case let .segment(p, q) = a.core, case let .segment(s, u) = b.core {
        guard inRange(p), inRange(q), inRange(s), inRange(u), let band = Band(need: need, a, b, chordError: 0) else { return .uncertain }
        var flags = Flags(band: band)
        flags.add(p, q, s, u)
        return flags.verdict(contained: false)
    }
    return relation(Prepared(a, indexed: false), Prepared(b, indexed: false), need: need)
}

/// A shape flattened to edges once, with an edge index (`EdgeIndex`) above 64 edges: hold one for a shape that meets many others
/// (a pour against every land near it). `relation` on prepared shapes answers exactly as on the plain ones; with an index, an edge
/// of the other shape visits only the indexed edges near it, so a pad against a large pour, or two large pours, are not O(n * m).
public struct Prepared: Sendable {
    public let shape: Shape
    let exact: Bool
    let flat: Flat
    let box: Box
    let index: EdgeIndex?

    public init(_ shape: Shape) { self.init(shape, indexed: true) }

    init(_ shape: Shape, indexed: Bool) {
        self.shape = shape
        exact = inRange(shape.core)
        flat = exact ? Flat(shape.core) : Flat()  // an arc beyond 2^30 is never flattened
        box = Box(flat.edges)
        index = indexed && flat.edges.count > 64 ? EdgeIndex(flat.edges) : nil
    }
}

/// `relation` on shapes flattened once; the same answer as on `a.shape` and `b.shape`.
public func relation(_ a: Prepared, _ b: Prepared, need: Int64) -> Relation {
    guard a.exact, b.exact else { return .uncertain }
    let fa = a.flat, fb = b.flat
    guard !fa.edges.isEmpty, !fb.edges.isEmpty, let band = Band(need: need, a.shape, b.shape, chordError: fa.chordError + fb.chordError) else { return .uncertain }
    let ba = a.box, bb = b.box
    if ba.gap(bb) > band.clear { return .clear }
    let contained = fa.probes.contains { isInside($0, b) } || fb.probes.contains { isInside($0, a) }
    var flags = Flags(band: band)
    // The pairs visited are exactly those whose edge boxes lie within the clear threshold (an edge farther than that from the
    // other core's box is farther from each of its edges); the flags only accumulate, so the visiting order does not matter and
    // the walk may stop once a pair proves overlap.
    if let index = b.index, a.index == nil || fa.edges.count <= fb.edges.count {
        for (p, q) in fa.edges where !flags.leOverlap {
            let box = Box(p, q)
            guard box.gap(bb) <= band.clear else { continue }
            index.forEach(near: box, within: band.clear) { flags.add(p, q, fb.edges[$0].0, fb.edges[$0].1) }
        }
    } else if let index = a.index {
        for (s, u) in fb.edges where !flags.leOverlap {
            let box = Box(s, u)
            guard box.gap(ba) <= band.clear else { continue }
            index.forEach(near: box, within: band.clear) { flags.add(fa.edges[$0].0, fa.edges[$0].1, s, u) }
        }
    } else {
        // Two small or unindexed shapes: only edges within the clear threshold of the other core's box can matter (a pour against
        // a pad keeps a handful of edges), then their pairs.
        let ea = fa.edges.filter { Box($0.0, $0.1).gap(bb) <= band.clear }, eb = fb.edges.filter { Box($0.0, $0.1).gap(ba) <= band.clear }
        for (p, q) in ea {
            let box = Box(p, q)
            for (s, u) in eb where box.gap(Box(s, u)) <= band.clear { flags.add(p, q, s, u) }
        }
    }
    return flags.verdict(contained: contained)
}

/// Reporting only (the violation value and marker), never a decision: the gap between the swept shapes in Double, 0 when they
/// overlap, and the midpoint of the closest core points (the contained vertex, or the crossing). Infinite when a shape has no
/// vertices or lies beyond 2^30.
public func closest(_ a: Shape, _ b: Shape) -> (distance: Double, at: P64) {
    // Two swept segments (the DRC's edge pairs): no arrays; the same answer as the general path below.
    if case let .segment(p, q) = a.core, case let .segment(s, u) = b.core {
        guard inRange(p), inRange(q), inRange(s), inRange(u) else { return (.infinity, P64(0, 0)) }
        let (d, m) = closestPoints(p, q, s, u)
        return (max(0, d - Double(a.radius) - Double(b.radius)), m)
    }
    return closest(flat: a, b)
}

/// `closest` through the edges, whatever the cores (the segment pair's path is checked against it).
func closest(flat a: Shape, _ b: Shape) -> (distance: Double, at: P64) {
    guard inRange(a.core), inRange(b.core) else { return (.infinity, P64(0, 0)) }
    let fa = Flat(a.core), fb = Flat(b.core)
    guard !fa.edges.isEmpty, !fb.edges.isEmpty else { return (.infinity, P64(0, 0)) }
    if let p = fa.probes.first(where: { isInside($0, fb) }) ?? fb.probes.first(where: { isInside($0, fa) }) { return (0, p) }
    var best = Double.infinity, at = P64(0, 0)
    for (p, q) in fa.edges {
        for (s, u) in fb.edges {
            let (d, m) = closestPoints(p, q, s, u)
            if d < best { best = d; at = m }
        }
    }
    return (max(0, best - Double(a.radius) - Double(b.radius)), at)
}

// MARK: - Exact arithmetic

/// Coordinates, sizes and `need` below this are exact: products stay inside Int128.
let budget: Int64 = 1 << 30

func inRange(_ p: P64) -> Bool { p.x > -budget && p.x < budget && p.y > -budget && p.y < budget }

func inRange(_ core: Shape.Core) -> Bool {
    switch core {
    case let .segment(a, b): inRange(a) && inRange(b)
    case let .convex(ring): ring.allSatisfy(inRange)
    case let .polygon(rings, _): rings.allSatisfy { $0.allSatisfy(inRange) }
    case let .arc(c, r, start, end):
        r >= 0 && r < budget && start.isFinite && end.isFinite && inRange(c) && inRange(c &- P64(repeating: r)) && inRange(c &+ P64(repeating: r))
    }
}

func vertices(_ core: Shape.Core) -> [P64] {
    switch core {
    case let .segment(a, b): [a, b]
    case let .convex(ring): ring
    case let .polygon(rings, _): Array(rings.joined())
    case .arc: []  // `bounds` reads an arc's circle; `relation` and `closest` read its chords
    }
}

/// (a - o) x (b - o) and (a - o) . (b - o).
func cross(_ o: P64, _ a: P64, _ b: P64) -> Int128 {
    (Int128(a.x) - Int128(o.x)) * (Int128(b.y) - Int128(o.y)) - (Int128(a.y) - Int128(o.y)) * (Int128(b.x) - Int128(o.x))
}
func dot(_ o: P64, _ a: P64, _ b: P64) -> Int128 {
    (Int128(a.x) - Int128(o.x)) * (Int128(b.x) - Int128(o.x)) + (Int128(a.y) - Int128(o.y)) * (Int128(b.y) - Int128(o.y))
}

/// Proper crossing: each segment strictly separates the ends of the other. Touching and collinear overlap are left to the point
/// distances (an end lies on the other segment, distance 0).
func segmentsCross(_ a: P64, _ b: P64, _ c: P64, _ d: P64) -> Bool {
    cross(a, b, c).signum() * cross(a, b, d).signum() < 0 && cross(c, d, a).signum() * cross(c, d, b).signum() < 0
}

/// The squared distance from `p` to the segment ab as num / den, exact (den = 1 at an end, the squared length inside).
func squaredDistance(_ p: P64, _ a: P64, _ b: P64) -> (num: Int128, den: Int128) {
    let t = dot(a, p, b), l2 = dot(a, b, b)
    if t <= 0 { return (dot(a, p, p), 1) }
    if t >= l2 { return (dot(b, p, p), 1) }
    let c = cross(a, b, p)
    return (c * c, l2)
}

struct Box {
    var lo, hi: P64
    init(_ a: P64, _ b: P64) { lo = pointwiseMin(a, b); hi = pointwiseMax(a, b) }
    init(_ edges: [(P64, P64)]) {
        lo = P64(repeating: .max); hi = P64(repeating: .min)
        for (a, b) in edges { lo = pointwiseMin(lo, pointwiseMin(a, b)); hi = pointwiseMax(hi, pointwiseMax(a, b)) }
    }
    /// A lower bound of the distance between anything inside the two boxes; 0 when they meet.
    func gap(_ o: Box) -> Int64 { max(0, o.lo.x - hi.x, lo.x - o.hi.x, o.lo.y - hi.y, lo.y - o.hi.y) }
}

/// A static box tree over a shape's edges, built once: each node splits its edges at the median along the longer side of its box,
/// down to leaves of at most 8. `forEach` visits every edge whose box lies within `reach` of a query box (a node's box holds its
/// edges' boxes, so a node beyond `reach` holds none to visit).
struct EdgeIndex {
    /// Pre-order: a node's first child is the next node; `right` is the second, -1 for a leaf (edges `start..<end` of `order`).
    struct Node { var box: Box; var start, end, right: Int }
    private(set) var nodes: [Node] = []
    /// Edge numbers in leaf order, and their boxes.
    private(set) var order: [Int] = [], boxes: [Box] = []

    init(_ edges: [(P64, P64)]) {
        var items = edges.indices.map { (box: Box(edges[$0].0, edges[$0].1), edge: $0) }
        nodes.reserveCapacity(2 * edges.count / 8 + 1)
        build(&items, 0, items.count)
        order = items.map(\.edge); boxes = items.map(\.box)
    }

    @discardableResult private mutating func build(_ items: inout [(box: Box, edge: Int)], _ start: Int, _ end: Int) -> Int {
        var box = items[start].box
        for i in start + 1..<end { box.lo = pointwiseMin(box.lo, items[i].box.lo); box.hi = pointwiseMax(box.hi, items[i].box.hi) }
        let me = nodes.count
        nodes.append(Node(box: box, start: start, end: end, right: -1))
        guard end - start > 8 else { return me }
        let wide = box.hi.x - box.lo.x >= box.hi.y - box.lo.y
        items[start..<end].sort { wide ? $0.box.lo.x &+ $0.box.hi.x < $1.box.lo.x &+ $1.box.hi.x : $0.box.lo.y &+ $0.box.hi.y < $1.box.lo.y &+ $1.box.hi.y }
        let mid = (start + end) / 2
        build(&items, start, mid)
        nodes[me].right = build(&items, mid, end)
        return me
    }

    func forEach(near query: Box, within reach: Int64, _ body: (Int) -> Void) {
        func walk(_ n: Int) {
            let node = nodes[n]
            guard node.box.gap(query) <= reach else { return }
            guard node.right >= 0 else {
                for i in node.start..<node.end where boxes[i].gap(query) <= reach { body(order[i]) }
                return
            }
            walk(n + 1)
            walk(node.right)
        }
        walk(0)
    }
}

/// The distances that decide, from the radii and the summed error e: core distance d <= overlap (r - e) is overlap, d <= touch
/// (r + e) may be, d < closer (need + r - e) is closer, d < clear (need + r + e) is not clear; depth is e itself (a vertex inside the
/// other shape deeper than e proves overlap). Nil when an input is negative or beyond the exact range.
struct Band {
    let overlap, touch, closer, clear, depth: Int64

    init?(need: Int64, _ a: Shape, _ b: Shape, chordError: Int64) {
        guard (0..<budget).contains(need), (0..<budget).contains(a.radius), (0..<budget).contains(b.radius),
              (0..<budget).contains(a.error), (0..<budget).contains(b.error), chordError < budget else { return nil }
        let r = a.radius + b.radius, e = a.error + b.error + chordError
        clear = need + r + e
        // (clear^2) * (squared edge length < 2^63) must fit Int128.
        guard clear < 1 << 32 else { return nil }
        overlap = r - e; touch = r + e; closer = need + r - e; depth = e
    }
}

/// What the edge pairs seen so far say against a band.
struct Flags {
    let band: Band
    var leDepth = false, leOverlap = false, leTouch = false, ltCloser = false, ltClear = false

    /// A squared distance num / den.
    mutating func add(_ num: Int128, _ den: Int128) {
        func le(_ t: Int64) -> Bool { t >= 0 && num <= Int128(t) * Int128(t) * den }
        func lt(_ t: Int64) -> Bool { t > 0 && num < Int128(t) * Int128(t) * den }
        guard le(band.clear) else { return }
        if lt(band.clear) { ltClear = true }
        if le(band.touch) { leTouch = true }
        if le(band.depth) { leDepth = true }
        if le(band.overlap) { leOverlap = true }
        if lt(band.closer) { ltCloser = true }
    }

    mutating func add(_ p: P64, _ q: P64, _ s: P64, _ u: P64) {
        if segmentsCross(p, q, s, u) { add(0, 1); return }
        var d = squaredDistance(p, s, u); add(d.num, d.den)
        d = squaredDistance(q, s, u); add(d.num, d.den)
        d = squaredDistance(s, p, q); add(d.num, d.den)
        d = squaredDistance(u, p, q); add(d.num, d.den)
    }

    func verdict(contained: Bool) -> Relation {
        if contained && !leDepth { return .overlap }
        if leOverlap { return .overlap }
        if contained { return .uncertain }
        if !ltClear && !leTouch { return .clear }
        if !leTouch && ltCloser { return .closer }
        return .uncertain
    }
}

// MARK: - Cores as edges

/// A core as edges: a stroke (an open chain, nothing filled) or filled rings, with one probe vertex per connected part and the
/// sagitta of an arc's chords.
struct Flat {
    var edges: [(P64, P64)] = []
    var probes: [P64] = []
    var filled = false, nonZero = false
    var chordError: Int64 = 0

    init() {}

    init(_ core: Shape.Core) {
        switch core {
        case let .segment(a, b): edges = [(a, b)]; probes = [a]
        case let .convex(ring): add(rings: [ring], nonZero: false)
        case let .polygon(rings, nonZero): add(rings: rings, nonZero: nonZero)
        case let .arc(c, r, start, end):
            let (points, error) = chords(center: c, radius: r, startDegrees: start, endDegrees: end)
            edges = Array(zip(points, points.dropFirst())); probes = [points[0]]; chordError = error
        }
    }

    private mutating func add(rings: [[P64]], nonZero: Bool) {
        filled = true; self.nonZero = nonZero
        for ring in rings where !ring.isEmpty {
            probes.append(ring[0])
            for i in ring.indices { edges.append((ring[i], ring[(i + 1) % ring.count])) }
        }
    }
}

/// Whether `p` lies in the filled area (even-odd, or nonzero winding): the crossings of a ray towards +x, exact.
func isInside(_ p: P64, _ f: Flat) -> Bool {
    guard f.filled else { return false }
    var winding = 0, crossings = 0
    for (a, b) in f.edges { ray(p, a, b, &winding, &crossings) }
    return f.nonZero ? winding != 0 : crossings & 1 == 1
}

/// `isInside` through the shape's edge index when it has one: an edge the ray crosses spans `p.y` and reaches right of `p.x`, so
/// its box meets the ray's (the coordinates are under 2^30).
func isInside(_ p: P64, _ s: Prepared) -> Bool {
    guard let index = s.index else { return isInside(p, s.flat) }
    guard s.flat.filled else { return false }
    var winding = 0, crossings = 0
    index.forEach(near: Box(p, P64(budget, p.y)), within: 0) { ray(p, s.flat.edges[$0].0, s.flat.edges[$0].1, &winding, &crossings) }
    return s.flat.nonZero ? winding != 0 : crossings & 1 == 1
}

/// One edge ab against the ray from `p` towards +x.
private func ray(_ p: P64, _ a: P64, _ b: P64, _ winding: inout Int, _ crossings: inout Int) {
    guard (a.y > p.y) != (b.y > p.y) else { return }
    // p.x < the edge's x at p.y, the division carried over to the other side with its sign.
    let lhs = (Int128(p.x) - Int128(a.x)) * (Int128(b.y) - Int128(a.y)), rhs = (Int128(b.x) - Int128(a.x)) * (Int128(p.y) - Int128(a.y))
    if b.y > a.y ? lhs < rhs : lhs > rhs { winding += b.y > a.y ? 1 : -1; crossings += 1 }
}

/// The arc as chords inside it: at most 4096, each with a sagitta of at most 100 ticks below that cap (as the scene draws arcs).
/// Returns the chord points rounded to ticks and the error they carry: the sagitta plus one tick of rounding.
func chords(center c: P64, radius r: Int64, startDegrees: Double, endDegrees: Double) -> (points: [P64], error: Int64) {
    var sweep = (endDegrees - startDegrees).truncatingRemainder(dividingBy: 360)
    if sweep <= 0 { sweep += 360 }
    let rd = Double(r)
    // A chord of half-angle h has sagitta r (1 - cos h) <= r h^2 / 2, so h = sqrt(200 / r) keeps it under 100 ticks.
    let step = r > 200 ? 2 * (200 / rd).squareRoot() : .pi / 2
    let n = Int(min(4096, max(1, (sweep * .pi / 180 / step).rounded(.up))))
    let sagitta = rd * (1 - sinCos(degrees: sweep / Double(n) / 2).cos)
    let points = (0...n).map { i in
        let (s, co) = sinCos(degrees: startDegrees + sweep * Double(i) / Double(n))
        return P64(c.x + Int64((rd * co).rounded()), c.y + Int64((rd * s).rounded()))
    }
    return (points, Int64(sagitta.rounded(.up)) + 1)
}

/// sin and cos of `degrees`. The standard library has no trigonometry and this target imports nothing: the angle is reduced to one
/// octant and the Taylor series run to the 15th power (error under 1e-15, far below the one-tick rounding of the chords).
func sinCos(degrees: Double) -> (sin: Double, cos: Double) {
    guard degrees.isFinite else { return (0, 1) }
    var d = degrees.truncatingRemainder(dividingBy: 360)
    if d < 0 { d += 360 }
    let quadrant = min(Int(d / 90), 3)
    var r = d - Double(quadrant) * 90
    let mirrored = r > 45
    if mirrored { r = 90 - r }
    let x = r * .pi / 180, x2 = x * x
    let s = x * (1 - x2 / 6 * (1 - x2 / 20 * (1 - x2 / 42 * (1 - x2 / 72 * (1 - x2 / 110 * (1 - x2 / 156 * (1 - x2 / 210)))))))
    let c = 1 - x2 / 2 * (1 - x2 / 12 * (1 - x2 / 30 * (1 - x2 / 56 * (1 - x2 / 90 * (1 - x2 / 132 * (1 - x2 / 182))))))
    let (sn, cs) = mirrored ? (c, s) : (s, c)
    switch quadrant {
    case 1: return (cs, -sn)
    case 2: return (-sn, -cs)
    case 3: return (-cs, sn)
    default: return (sn, cs)
    }
}

// MARK: - Reporting

/// The distance between segments pq and su and the midpoint of their closest points (the crossing when they cross), in Double.
func closestPoints(_ p: P64, _ q: P64, _ s: P64, _ u: P64) -> (Double, P64) {
    let (d, x, y) = closestPair(p, q, s, u), at = (x + y) / 2
    return (d, P64(Int64(at.x.rounded()), Int64(at.y.rounded())))
}

/// The distance between segments pq and su and their closest points (on pq, on su), in Double; the crossing twice when they cross.
func closestPair(_ p: P64, _ q: P64, _ s: P64, _ u: P64) -> (Double, SIMD2<Double>, SIMD2<Double>) {
    func v(_ a: P64) -> SIMD2<Double> { SIMD2<Double>(Double(a.x), Double(a.y)) }
    if segmentsCross(p, q, s, u) {
        let z = Double(cross(s, u, p)), w = Double(cross(s, u, q)), t = z / (z - w), c = v(p) + t * (v(q) - v(p))
        return (0, c, c)
    }
    var best = (Double.infinity, SIMD2<Double>(0, 0), SIMD2<Double>(0, 0))
    func consider(_ a: P64, _ b: P64, _ c: P64, first: Bool) {
        let pa = v(a), d = v(c) - v(b), l2 = (d * d).sum()
        let t = l2 == 0 ? 0 : max(0, min(1, ((pa - v(b)) * d).sum() / l2))
        let on = v(b) + t * d, gap = pa - on, distance = (gap * gap).sum().squareRoot()
        if distance < best.0 { best = first ? (distance, pa, on) : (distance, on, pa) }
    }
    consider(p, s, u, first: true); consider(q, s, u, first: true); consider(s, p, q, first: false); consider(u, p, q, first: false)
    return best
}

/// Reporting only (drc-view U3): the closest points of the swept shapes' boundaries, `a`'s then `b`'s, in Double: the closest core
/// points (`closest`'s edge pair) moved by each radius towards the other, so their distance is `closest`'s. Nil when the shapes
/// overlap or touch, a shape has no vertices or lies beyond 2^30. Brute force over the edge pairs, as `closest(flat:)`.
public func closestEnds(_ a: Shape, _ b: Shape) -> (SIMD2<Double>, SIMD2<Double>)? {
    guard inRange(a.core), inRange(b.core) else { return nil }
    let fa = Flat(a.core), fb = Flat(b.core)
    guard !fa.edges.isEmpty, !fb.edges.isEmpty, !fa.probes.contains(where: { isInside($0, fb) }), !fb.probes.contains(where: { isInside($0, fa) }) else { return nil }
    var best = (Double.infinity, SIMD2<Double>(0, 0), SIMD2<Double>(0, 0))
    for (p, q) in fa.edges { for (s, u) in fb.edges { let c = closestPair(p, q, s, u); if c.0 < best.0 { best = c } } }
    let (ra, rb) = (Double(a.radius), Double(b.radius))
    guard best.0 > ra + rb else { return nil }
    let toward = (best.2 - best.1) / best.0
    return (best.1 + toward * ra, best.2 - toward * rb)
}
