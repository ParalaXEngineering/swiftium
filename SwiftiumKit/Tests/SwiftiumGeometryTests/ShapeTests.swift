import Foundation
import Testing
@testable import SwiftiumGeometry

func pt(_ x: Int64, _ y: Int64) -> P64 { P64(x, y) }
func bar(_ a: P64, _ b: P64, _ halfWidth: Int64 = 0) -> Shape { Shape(.segment(a, b), radius: halfWidth) }
func round(_ c: P64, radius: Int64) -> Shape { Shape(.segment(c, c), radius: radius) }
/// An axis-aligned rectangle as a counter-clockwise convex core.
func rect(_ c: P64, half h: P64) -> Shape {
    Shape(.convex([pt(c.x - h.x, c.y - h.y), pt(c.x + h.x, c.y - h.y), pt(c.x + h.x, c.y + h.y), pt(c.x - h.x, c.y + h.y)]))
}
func roundedRect(_ c: P64, half h: P64, cornerRadius r: Int64) -> Shape { Shape(rect(c, half: h &- r).core, radius: r) }
func square(_ x: Int64, _ y: Int64, _ s: Int64, ccw: Bool = true) -> [P64] {
    let p = [pt(x, y), pt(x + s, y), pt(x + s, y + s), pt(x, y + s)]
    return ccw ? p : p.reversed()
}

/// The copper of `a` and `b` is exactly `d` ticks apart: clear at `d`, closer at `d + 1`, either way round (touching at 0).
func isAt(_ a: Shape, _ b: Shape, _ d: Int64) -> Bool {
    if d == 0 { return relation(a, b, need: 0) == .overlap && relation(b, a, need: 1) == .overlap }
    return relation(a, b, need: d) == .clear && relation(a, b, need: d + 1) == .closer && relation(b, a, need: d) == .clear && relation(b, a, need: d + 1) == .closer
}

/// A rule distance in mm, rounded up to ticks as the router POC does (0.1 mm is 39371 ticks).
func ruleTicks(_ mm: Double) -> Int64 { (Int64((mm * 1e7).rounded()) * 10 + 253) / 254 }

/// Smallest n with n * n >= 2 * r * r.
func ceilSqrt2(_ r: Int64) -> Int64 {
    let target = 2 * Int128(r) * Int128(r)
    var n = Int64((Double(r) * 2.squareRoot()).rounded(.up))
    while n > 0, Int128(n - 1) * Int128(n - 1) >= target { n -= 1 }
    while Int128(n) * Int128(n) < target { n += 1 }
    return n
}

/// Deterministic generator (SplitMix64) for the random cases.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Ported from swiftium-router-poc GeometryTests

@Test func handComputedDistances() {
    let box = rect(pt(0, 0), half: pt(2, 2))
    let cases: [(Shape, Shape, Int64)] = [
        (bar(pt(0, 0), pt(10, 0)), bar(pt(0, 5), pt(10, 5)), 5),          // parallel
        (bar(pt(0, 0), pt(10, 0)), bar(pt(13, 4), pt(20, 4)), 5),         // parallel, end to end
        (bar(pt(0, 0), pt(10, 10)), bar(pt(0, 10), pt(10, 0)), 0),        // crossing
        (bar(pt(0, 0), pt(10, 0)), bar(pt(15, 0), pt(20, 0)), 5),         // collinear
        (bar(pt(0, 0), pt(10, 0)), bar(pt(5, 0), pt(20, 0)), 0),          // collinear overlap
        (bar(pt(0, 0), pt(10, 0)), bar(pt(5, 0), pt(5, 7)), 0),           // touching
        (bar(pt(0, 0), pt(10, 0), 1), bar(pt(0, 10), pt(10, 10), 2), 7),  // half widths
        (round(pt(3, 4), radius: 0), round(pt(0, 0), radius: 0), 5),      // zero-length segments
        (round(pt(5, 5), radius: 0), bar(pt(0, 0), pt(10, 0)), 5),
        (round(pt(5, 0), radius: 0), bar(pt(0, 0), pt(10, 0)), 0),
        (round(pt(0, 0), radius: 3), round(pt(6, 8), radius: 2), 5),
        (box, bar(pt(1, 9), pt(9, 3)), 5),                                // closest to the corner (2, 2)
        (box, bar(pt(5, 6), pt(9, 6)), 5),                                // end to corner
        (box, bar(pt(-10, 7), pt(10, 7)), 5),                             // along an edge
        (box, bar(pt(-10, 0), pt(10, 0)), 0),                             // through
        (box, bar(pt(-1, 0), pt(1, 0)), 0),                               // inside
        (round(pt(0, 0), radius: 2), bar(pt(-10, 7), pt(10, 7)), 5),      // circle
        (box, rect(pt(6, 8), half: pt(1, 2)), 5),
        (box, rect(pt(3, 1), half: pt(1, 2)), 0),
        (roundedRect(pt(0, 0), half: pt(4, 4), cornerRadius: 2), round(pt(5, 6), radius: 0), 3),
        (roundedRect(pt(0, 0), half: pt(4, 4), cornerRadius: 2), round(pt(10, 0), radius: 0), 6),
        (Shape(.polygon(rings: [square(0, 0, 10)], nonZero: false)), round(pt(5, 5), radius: 0), 0),   // a point inside a region
        (Shape(.polygon(rings: [square(0, 0, 10), square(3, 3, 4)], nonZero: false)), round(pt(5, 5), radius: 0), 2),  // inside its hole
    ]
    for (k, (a, b, d)) in cases.enumerated() { #expect(isAt(a, b, d), "case \(k)") }
}

/// Real sizes: 0.15 mm tracks, 0.1 mm clearance. Exactly at the rule is legal, 1 tick closer is not.
@Test func atRuleIsLegal() {
    let hw = ruleTicks(0.075), clr = ruleTicks(0.1), long: Int64 = 1_000_000
    func atRule(_ a: Shape, _ b: (Int64) -> Shape, _ d: Int64) -> Bool {
        relation(a, b(d), need: clr) == .clear && relation(a, b(d - 1), need: clr) == .closer
    }
    let vertical = { (x: Int64) in bar(pt(x, -long), pt(x, long), hw) }
    #expect(atRule(vertical(0), vertical, 2 * hw + clr))
    // 45 degrees: offset along x by ceil(r * sqrt 2).
    #expect(atRule(bar(pt(0, 0), pt(long, long), hw), { bar(pt($0, 0), pt($0 + long, long), hw) }, ceilSqrt2(2 * hw + clr)))
    let pad = P64(ruleTicks(0.15), ruleTicks(0.3)), via = ruleTicks(0.3)
    #expect(atRule(rect(pt(0, 0), half: pad), vertical, pad.x + hw + clr))
    #expect(atRule(round(pt(0, 0), radius: via), vertical, via + hw + clr))
}

/// Random shapes at two scales: the exact predicate agrees with a Double distance wherever the Double gap to the rule is over 1 tick.
@Test func agreesWithDouble() {
    var rng = SplitMix(state: 42), checked = 0, mismatches = 0
    func v(_ p: P64) -> SIMD2<Double> { SIMD2<Double>(Double(p.x), Double(p.y)) }
    func pointToSegment(_ p: P64, _ a: P64, _ b: P64) -> Double {
        let d = v(b) - v(a), l2 = (d * d).sum()
        let t = l2 == 0 ? 0 : max(0, min(1, ((v(p) - v(a)) * d).sum() / l2))
        let g = v(p) - (v(a) + t * d)
        return (g * g).sum().squareRoot()
    }
    func edges(_ s: Shape) -> [(P64, P64)] {
        switch s.core {
        case let .segment(a, b): [(a, b)]
        case let .convex(r): r.indices.map { (r[$0], r[($0 + 1) % r.count]) }
        default: []
        }
    }
    func inside(_ p: P64, _ s: Shape) -> Bool {
        guard case let .convex(r) = s.core else { return false }
        return r.indices.allSatisfy { cross(r[$0], r[($0 + 1) % r.count], p) > 0 }
    }
    /// The gap between the swept shapes, negative inside.
    func reference(_ a: Shape, _ b: Shape) -> Double {
        let ea = edges(a), eb = edges(b)
        var core = Double.infinity
        if inside(ea[0].0, b) || inside(eb[0].0, a) { core = 0 }
        for (p, q) in ea { for (s, u) in eb {
            if segmentsCross(p, q, s, u) { core = 0 }
            core = min(core, pointToSegment(p, s, u), pointToSegment(q, s, u), pointToSegment(s, p, q), pointToSegment(u, p, q))
        } }
        return core - Double(a.radius) - Double(b.radius)
    }
    for k in 0..<30_000 {
        let scale: Int64 = k % 2 == 0 ? 1000 : 1 << 28
        func p() -> P64 { pt(.random(in: -scale...scale, using: &rng), .random(in: -scale...scale, using: &rng)) }
        func size() -> Int64 { .random(in: 0...scale / 10, using: &rng) }
        func shape() -> Shape {
            switch Int.random(in: 0..<3, using: &rng) {
            case 0: bar(p(), p(), size())
            case 1: round(p(), radius: size())
            default: rect(p(), half: pt(max(1, size()), max(1, size())))
            }
        }
        let a = shape(), b = shape(), need = size(), gap = reference(a, b)
        let expected: Relation
        if gap < -1 { expected = .overlap } else if gap - Double(need) > 1 { expected = .clear } else if gap > 1, Double(need) - gap > 1 { expected = .closer } else { continue }
        checked += 1
        if relation(a, b, need: need) != expected { mismatches += 1 }
    }
    #expect(checked > 25_000)
    #expect(mismatches == 0)
}

// MARK: - The contract's own rules

/// Exact just below 2^30 (coordinates, need, radius), `.uncertain` from 2^30 on.
@Test func exactRangeEndsAtTwoToTheThirty() {
    let big: Int64 = 1 << 30
    #expect(relation(round(pt(big - 1, 0), radius: 0), round(pt(big - 11, 0), radius: 0), need: 10) == .clear)
    #expect(relation(round(pt(big - 1, 0), radius: 0), round(pt(big - 11, 0), radius: 0), need: 11) == .closer)
    #expect(relation(round(pt(big, 0), radius: 0), round(pt(big - 10, 0), radius: 0), need: 10) == .uncertain)
    #expect(relation(round(pt(-big, 0), radius: 0), round(pt(-big + 10, 0), radius: 0), need: 10) == .uncertain)
    #expect(relation(round(pt(0, 0), radius: 0), round(pt(big - 1, 0), radius: 0), need: big - 1) == .clear)
    #expect(relation(round(pt(0, 0), radius: 0), round(pt(big - 1, 0), radius: 0), need: big) == .uncertain)
    #expect(relation(round(pt(0, 0), radius: big), round(pt(5, 0), radius: 0), need: 0) == .uncertain)
    #expect(relation(round(pt(0, 0), radius: big - 1), round(pt(5, 0), radius: 0), need: 0) == .overlap)
    #expect(relation(round(pt(0, 0), radius: 0), round(pt(5, 0), radius: 0), need: -1) == .uncertain)
    #expect(relation(Shape(.polygon(rings: [], nonZero: false)), round(pt(5, 0), radius: 0), need: 1) == .uncertain)
    #expect(relation(Shape(.polygon(rings: [square(0, 0, 10), [pt(big, 0)]], nonZero: false)), round(pt(5, 5), radius: 0), need: 1) == .uncertain)
    let (lo, hi) = Shape(.polygon(rings: [], nonZero: false)).bounds
    #expect(lo.x > hi.x)
    #expect(rect(pt(0, 0), half: pt(2, 3)).bounds == (pt(-2, -3), pt(2, 3)))
    #expect(bar(pt(0, 0), pt(10, 0), 2).bounds == (pt(-2, -2), pt(12, 2)))
    #expect(Shape(.segment(pt(0, 0), pt(10, 0)), radius: 2, error: 1).bounds == (pt(-3, -3), pt(13, 3)))
    #expect(Shape(.arc(center: pt(10, 10), radius: 5, startDegrees: 0, endDegrees: 90), radius: 1).bounds == (pt(4, 4), pt(16, 16)))
}

/// A nonzero error decides outside its band and answers `.uncertain` inside it, on both sides of the rule and around touching.
@Test func errorBandIsUncertainOnlyInside() {
    // A segment 5 ticks uncertain, a point 100 ticks away: the gap is in [95, 105].
    let fuzzy = Shape(.segment(pt(0, 0), pt(10, 0)), error: 5), probe = round(pt(5, 100), radius: 0)
    #expect(relation(fuzzy, probe, need: 95) == .clear)
    #expect(relation(fuzzy, probe, need: 96) == .uncertain)
    #expect(relation(fuzzy, probe, need: 100) == .uncertain)
    #expect(relation(fuzzy, probe, need: 105) == .uncertain)
    #expect(relation(fuzzy, probe, need: 106) == .closer)
    #expect(relation(probe, fuzzy, need: 95) == .clear && relation(probe, fuzzy, need: 106) == .closer)
    // Touching: the sweep absorbs the error (radii 100 + 5 at core distance 100 overlap by 5 >= the error) or it does not.
    #expect(relation(Shape(.segment(pt(0, 0), pt(10, 0)), radius: 100, error: 5), round(pt(5, 100), radius: 5), need: 0) == .overlap)
    #expect(relation(Shape(.segment(pt(0, 0), pt(10, 0)), radius: 99, error: 5), round(pt(5, 100), radius: 5), need: 0) == .uncertain)
    #expect(relation(Shape(.segment(pt(0, 0), pt(10, 0)), radius: 99, error: 5), round(pt(5, 100), radius: 5), need: 50) == .uncertain)
    // Two regions a tick off their contours (64.64 contours rounded): touching is uncertain, 3 ticks apart is clear, 2 is not.
    func region(_ x: Int64) -> Shape { Shape(.polygon(rings: [square(x, 0, 100)], nonZero: false), error: 1) }
    #expect(relation(region(0), region(100), need: 0) == .uncertain)
    #expect(relation(region(0), region(103), need: 0) == .clear)
    #expect(relation(region(0), region(102), need: 0) == .uncertain)
    #expect(relation(region(0), region(150), need: 48) == .clear && relation(region(0), region(150), need: 49) == .uncertain)
    #expect(relation(region(0), region(150), need: 53) == .closer && relation(region(0), region(150), need: 52) == .uncertain)
    // Deep containment proves overlap through the error; a vertex within the error of the other contour, or contours crossing with
    // nothing deeper than the error, does not (exact contours decide the same crossing).
    #expect(relation(region(0), Shape(.polygon(rings: [square(10, 10, 20)], nonZero: false), error: 1), need: 0) == .overlap)
    #expect(relation(region(0), Shape(.polygon(rings: [square(1, 10, 20)], nonZero: false), error: 1), need: 0) == .uncertain)
    #expect(relation(region(0), Shape(.polygon(rings: [square(98, 10, 20)], nonZero: false), error: 1), need: 0) == .uncertain)
    #expect(relation(Shape(.polygon(rings: [square(0, 0, 100)], nonZero: false)), Shape(.polygon(rings: [square(98, 10, 20)], nonZero: false)), need: 0) == .overlap)
}

/// An arc is its chords plus their sagitta: definite outside that band on both sides, `.uncertain` inside it.
@Test func arcChordsCarryTheirError() {
    let quarter = Shape(.arc(center: pt(0, 0), radius: 1_000_000, startDegrees: 0, endDegrees: 90))
    let probe = round(pt(1_002_000, 0), radius: 0)  // 2000 ticks past the arc's start point
    #expect(relation(quarter, probe, need: 1898) == .clear)
    #expect(relation(quarter, probe, need: 2000) == .uncertain)
    #expect(relation(quarter, probe, need: 2103) == .closer)
    #expect(relation(probe, quarter, need: 1898) == .clear && relation(probe, quarter, need: 2103) == .closer)
    // The chords stay within 100 ticks of the circle: a point on the circle at an odd angle is within the band, 200 ticks out is clear.
    let (s, c) = sinCos(degrees: 37)
    let onCircle = round(pt(Int64((1_000_000 * c).rounded()), Int64((1_000_000 * s).rounded())), radius: 0)
    let outside = round(pt(Int64((1_000_200 * c).rounded()), Int64((1_000_200 * s).rounded())), radius: 0)
    #expect(relation(quarter, onCircle, need: 0) == .uncertain)
    #expect(relation(quarter, outside, need: 0) == .clear)
    #expect(relation(Shape(.arc(center: pt(0, 0), radius: 1_000_000, startDegrees: 0, endDegrees: 90), radius: 300), onCircle, need: 0) == .overlap)
    // A full circle (end at the start) and a wrapped sweep.
    let full = Shape(.arc(center: pt(0, 0), radius: 1000, startDegrees: 0, endDegrees: 0))
    #expect(relation(full, round(pt(0, -1000 - 300), radius: 0), need: 150) == .clear && relation(full, round(pt(0, -1000 - 300), radius: 0), need: 450) == .closer)
    let wrapped = Shape(.arc(center: pt(0, 0), radius: 1000, startDegrees: 300, endDegrees: 60))
    #expect(relation(wrapped, round(pt(1500, 0), radius: 0), need: 300) == .clear)
    #expect(relation(wrapped, round(pt(-1500, 0), radius: 0), need: 300) == .clear && relation(wrapped, round(pt(-1500, 0), radius: 0), need: 2000) == .clear)
    // Chords never leave the circle, so a point exactly on the circle midway through a chord is as far as the sagitta inside.
    for degrees in stride(from: 0.0, through: 360, by: 7.5) {
        let (s, c) = sinCos(degrees: degrees)
        #expect(abs(s * s + c * c - 1) < 1e-14 && abs(s - sin(degrees * .pi / 180)) < 1e-14 && abs(c - cos(degrees * .pi / 180)) < 1e-14, "\(degrees)")
    }
    let (points, error) = chords(center: pt(0, 0), radius: 300_000_000, startDegrees: 0, endDegrees: 360)
    #expect(points.count <= 4097 && error <= 101)
    #expect(points.allSatisfy { abs((Double($0.x) * Double($0.x) + Double($0.y) * Double($0.y)).squareRoot() - 3e8) < 1 })
}

/// Containment: a pad in a pour is overlap, in the pour's hole it is clear; text glyphs are the union of their rings (nonzero).
@Test func containmentAndWinding() {
    let pour = Shape(.polygon(rings: [square(-10000, -10000, 20000), square(-2000, -2000, 4000)], nonZero: false))
    #expect(relation(rect(pt(5000, 5000), half: pt(500, 500)), pour, need: 0) == .overlap)
    #expect(relation(pour, rect(pt(5000, 5000), half: pt(500, 500)), need: 10) == .overlap)
    #expect(relation(rect(pt(0, 0), half: pt(500, 500)), pour, need: 1499) == .clear)
    #expect(relation(rect(pt(0, 0), half: pt(500, 500)), pour, need: 1501) == .closer)
    #expect(relation(rect(pt(0, 0), half: pt(500, 500)), pour, need: 1500) == .clear)
    #expect(relation(bar(pt(-5000, 0), pt(5000, 0), 10), pour, need: 0) == .overlap)   // a track through the pour
    #expect(relation(bar(pt(-1000, 0), pt(1000, 0), 10), pour, need: 989) == .clear)   // a track inside the hole
    let glyphs = Shape(.polygon(rings: [square(0, 0, 100), square(50, 0, 100), square(300, 0, 100), square(325, 25, 50, ccw: false)], nonZero: true))
    let evenOdd = Shape(.polygon(rings: [square(0, 0, 100), square(50, 0, 100), square(300, 0, 100), square(325, 25, 50, ccw: false)], nonZero: false))
    #expect(relation(round(pt(75, 50), radius: 0), glyphs, need: 0) == .overlap)   // the overlap of two glyphs
    #expect(relation(round(pt(75, 50), radius: 0), evenOdd, need: 0) == .clear)
    #expect(relation(round(pt(310, 50), radius: 0), glyphs, need: 0) == .overlap)
    #expect(relation(round(pt(350, 50), radius: 0), glyphs, need: 0) == .clear)   // the counter
    #expect(relation(round(pt(350, 50), radius: 0), glyphs, need: 25) == .clear && relation(round(pt(350, 50), radius: 0), glyphs, need: 26) == .closer)
    // Orientation does not matter for a convex core.
    #expect(isAt(Shape(.convex(square(0, 0, 10, ccw: false))), round(pt(15, 5), radius: 0), 5))
    #expect(isAt(Shape(.convex(square(0, 0, 10))), round(pt(15, 5), radius: 0), 5))
}

/// `closest` reports the gap and a point; it is never consulted by `relation`.
@Test func closestReports() {
    let (d, at) = closest(bar(pt(0, 0), pt(10, 0), 1), bar(pt(0, 10), pt(10, 10), 2))
    #expect(d == 7 && at.y == 5)
    #expect(closest(round(pt(0, 0), radius: 3), round(pt(6, 8), radius: 2)).distance == 5)
    let crossing = closest(bar(pt(0, 0), pt(10, 10)), bar(pt(0, 10), pt(10, 0)))
    #expect(crossing.distance == 0 && crossing.at == pt(5, 5))
    let pour = Shape(.polygon(rings: [square(-10000, -10000, 20000)], nonZero: false))
    let inside = closest(rect(pt(5000, 5000), half: pt(500, 500)), pour)
    #expect(inside.distance == 0 && inside.at == pt(4500, 4500))
    #expect(closest(Shape(.polygon(rings: [], nonZero: false)), pour).distance == .infinity)
    #expect(closest(round(pt(1 << 30, 0), radius: 0), pour).distance == .infinity)
}

/// The Double formula of the Derived `closest` (t = dot / length, then hypot) rounds this gap below the rule; the kernel's Int128
/// compare keeps it exactly at the rule. The point is 5n from the inside of a 3:4 segment with large, non-round coordinates.
@Test func exactWhereDoubleRoundsWrong() throws {
    let m: Int64 = 123_456_789, n: Int64 = 100_000_001
    var j: Int64 = 61_728_394
    var found: (P64, P64, P64)?
    while found == nil, j < 61_728_394 + 2000 {
        let a = pt(0, 0), b = pt(3 * m, 4 * m), p = pt(3 * j - 4 * n, 4 * j + 3 * n)
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y), length = dx * dx + dy * dy
        let t = max(0, min(1, (Double(p.x - a.x) * dx + Double(p.y - a.y) * dy) / length))
        if hypot(Double(p.x - a.x) - t * dx, Double(p.y - a.y) - t * dy) < Double(5 * n) { found = (a, b, p) }
        j += 1
    }
    let (a, b, p) = try #require(found)
    #expect(relation(bar(a, b), round(p, radius: 0), need: 5 * n) == .clear)
    #expect(relation(bar(a, b), round(p, radius: 0), need: 5 * n + 1) == .closer)
    #expect(relation(bar(a, b), round(p, radius: 0), need: 5 * n - 1) == .clear)
}

// MARK: - Prepared shapes and the edge index (DF-761), the segment pair's closest (DF-762)

/// A star-shaped ring of `n` vertices around `c` (radii in `r`), counter-clockwise; rounding may fold tiny ones, which is fine:
/// both paths must agree on any ring.
private func star(_ c: P64, _ n: Int, _ r: ClosedRange<Int64>, _ rng: inout SplitMix) -> [P64] {
    (0..<n).map { i in
        let (s, co) = sinCos(degrees: 360 * Double(i) / Double(n)), d = Double(Int64.random(in: r, using: &rng))
        return pt(c.x + Int64((d * co).rounded()), c.y + Int64((d * s).rounded()))
    }
}

/// A random shape near `c` of about `scale` ticks: a segment, a rectangle, an arc, a ring of up to `edges` edges (log-uniform from
/// a ring with holes or two rings; a radius and an error on some.
private func randomShape(_ c: P64, _ scale: Int64, edges: Int, _ rng: inout SplitMix) -> Shape {
    func n() -> Int { Int(exp(Double.random(in: log(4)...log(Double(edges)), using: &rng))) }
    func p() -> P64 { pt(c.x + .random(in: -scale...scale, using: &rng), c.y + .random(in: -scale...scale, using: &rng)) }
    let radius = Bool.random(using: &rng) ? 0 : Int64.random(in: 0...scale / 20, using: &rng)
    let error = Int.random(in: 0..<4, using: &rng) == 0 ? Int64.random(in: 1...max(1, scale / 50), using: &rng) : 0
    let core: Shape.Core
    switch Int.random(in: 0..<6, using: &rng) {
    case 0: core = .segment(p(), Bool.random(using: &rng) ? c : p())
    case 1: core = rect(c, half: pt(.random(in: 1...scale, using: &rng), .random(in: 1...scale, using: &rng))).core
    case 2: core = .arc(center: c, radius: .random(in: 0...scale, using: &rng), startDegrees: .random(in: -360...360, using: &rng), endDegrees: .random(in: -360...360, using: &rng))
    case 3: core = .polygon(rings: [star(c, n(), scale / 4...scale, &rng)], nonZero: Bool.random(using: &rng))
    case 4:
        let holes = (0..<Int.random(in: 1...3, using: &rng)).map { _ in star(pt(c.x + .random(in: -scale / 3...scale / 3, using: &rng), c.y), max(3, n() / 4), scale / 20...scale / 6, &rng) }
        core = .polygon(rings: [star(c, n(), scale / 2...scale, &rng)] + holes, nonZero: Bool.random(using: &rng))
    default: core = .polygon(rings: [star(p(), n(), scale / 8...scale / 2, &rng), star(p(), n(), scale / 8...scale / 2, &rng)], nonZero: false)
    }
    return Shape(core, radius: radius, error: error)
}

/// The indexed path (a prepared shape above 64 edges) answers exactly as the quadratic one, either way round and against an
/// unindexed prepared shape; so does the indexed containment test. Near and far pairs, 4 to 2,000 edges, holes, arcs, errors,
/// vertices on both sides of 2^30.
@Test func preparedRelationEqualsThePlainOne() {
    var rng = SplitMix(state: 761)
    var indexed = 0, seen: [Relation: Int] = [:]
    for k in 0..<2000 {
        let scale: Int64 = [20_000, 1_000_000, 40_000_000][k % 3]
        let base = k % 10 == 0 ? pt(budget - scale / 2, -budget + scale / 2) : pt(.random(in: -100_000_000...100_000_000, using: &rng), .random(in: -100_000_000...100_000_000, using: &rng))
        let a = randomShape(base, scale, edges: 2000, &rng)
        let near = pt(base.x + .random(in: -2 * scale...2 * scale, using: &rng), base.y + .random(in: -2 * scale...2 * scale, using: &rng))
        // Big against big every 100th pair (the quadratic reference is slow in Debug), big against small otherwise.
        let b = randomShape(near, scale / Int64.random(in: 1...8, using: &rng), edges: k % 100 == 0 ? 2000 : 100, &rng)
        let pa = Prepared(a), pb = Prepared(b)
        if pa.index != nil || pb.index != nil { indexed += 1 }
        let need = [0, Int64.random(in: 0...scale / 10, using: &rng), Int64.random(in: 0...scale, using: &rng)][k % 3]
        let plain = relation(a, b, need: need)
        seen[plain, default: 0] += 1
        #expect(relation(pa, pb, need: need) == plain, "pair \(k), need \(need)")
        #expect(relation(pb, pa, need: need) == plain, "pair \(k) reversed, need \(need)")
        #expect(relation(Prepared(a, indexed: false), pb, need: need) == plain, "pair \(k), a unindexed")
        #expect(relation(pb, Prepared(a, indexed: false), need: need) == plain, "pair \(k), a unindexed, reversed")
        for s in [pa, pb] where s.index != nil {
            for _ in 0..<4 {
                let q = pt(near.x + .random(in: -2 * scale...2 * scale, using: &rng), near.y + .random(in: -2 * scale...2 * scale, using: &rng))
                if inRange(q) { #expect(isInside(q, s) == isInside(q, s.flat), "pair \(k), point \(q)") }
            }
        }
    }
    #expect(indexed > 400, "indexed pairs \(indexed)")
    #expect(Set(seen.keys) == [.overlap, .closer, .clear, .uncertain], "\(seen)")
}

/// The segment pair's `closest` (no arrays; the DRC asks it per edge pair) equals the general path through the edges: the same
/// value and point, including points, coincident and crossing segments, radii and coordinates on both sides of 2^30.
@Test func segmentClosestEqualsTheGeneralPath() {
    var rng = SplitMix(state: 762)
    for k in 0..<5000 {
        let scale: Int64 = [10, 10_000, 10_000_000][k % 3]
        let base = k % 10 == 0 ? pt(budget - scale, budget - scale) : pt(.random(in: -1_000_000...1_000_000, using: &rng), 0)
        func p() -> P64 { pt(base.x + .random(in: -scale...scale, using: &rng), base.y + .random(in: -scale...scale, using: &rng)) }
        let a0 = p(), b0 = p()
        let a = bar(a0, k % 7 == 0 ? a0 : p(), .random(in: 0...scale, using: &rng)), b = bar(b0, k % 5 == 0 ? a0 : p(), .random(in: 0...scale, using: &rng))
        let fast = closest(a, b), general = closest(flat: a, b)
        #expect(fast.distance == general.distance && fast.at == general.at, "pair \(k): \(fast) against \(general)")
    }
}
