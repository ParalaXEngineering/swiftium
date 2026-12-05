import Foundation
import SwiftiumClipper
import SwiftiumGeometry

/// Exact integer polygon booleans and offsets (Clipper2). The public API works on Int64 tick rings; `run` is the
/// scene-side form on `ScenePoint` rings, rounded to whole ticks.
public enum PolygonBoolean {
    public enum Operation: Int32, Sendable { case intersection = 0, union, difference, xor }
    /// Ends of open paths in `offset(openPaths:)`.
    public enum End: Int32, Sendable { case round = 1, butt }

    /// Clipper's PolyTree flattened: each outer ring, then its holes, then the islands inside those holes as outers
    /// again, recursively. Outers are counter-clockwise, holes clockwise.
    public struct Tree: Sendable, Equatable {
        public var rings: [[P64]]
        public var holes: [Bool]
        /// Filled area in ticks²: outers minus holes.
        public var area: Double { zip(rings, holes).reduce(0) { $0 + ($1.1 ? -1 : 1) * abs(PolygonBoolean.area($1.0)) } }
        /// Number of outers (filled islands).
        public var islandCount: Int { holes.count(where: { !$0 }) }
    }

    /// Nil when a coordinate is outside Clipper2's range (|v| > Int64.max >> 2) or Clipper fails.
    /// Non-zero fill unless `evenOdd`; give outers and holes opposite windings. `nested: false` skips Clipper's PolyTree: the
    /// same rings and hole flags, but holes are not placed after their outers (G4: a third of a large union's cost).
    public static func tree(_ operation: Operation, _ subject: [[P64]], _ clip: [[P64]] = [], evenOdd: Bool = false, nested: Bool = true) -> Tree? {
        let s = flat(subject), c = flat(clip)
        var xy: UnsafeMutablePointer<Int64>?, counts: UnsafeMutablePointer<UInt32>?, holes: UnsafeMutablePointer<UInt8>?, n = 0
        guard swiftium_clipper_boolean(operation.rawValue, (evenOdd ? 0 : 1) | (nested ? 0 : 2), s.xy, s.counts, s.counts.count, c.xy, c.counts, c.counts.count,
                                       &xy, &counts, &holes, &n) == 1, let xy, let counts, let holes else { return nil }
        defer { swiftium_clipper_free(xy); swiftium_clipper_free(counts); swiftium_clipper_free(holes) }
        return Tree(rings: unpack(xy, counts, n), holes: (0..<n).map { holes[$0] != 0 })
    }

    /// Closed rings grown (`delta` > 0) or shrunk by `delta` ticks with round joins; `arcTolerance` is the max chord
    /// deviation in ticks (0: Clipper's default, |delta| / 500). Output oriented, read non-zero. Nil as in `tree`.
    public static func offset(_ rings: [[P64]], by delta: Double, arcTolerance: Double) -> [[P64]]? {
        offset(0, rings, delta, arcTolerance)
    }

    /// Open paths widened to `delta` ticks on each side (stroke width 2 `delta`) with round joins and `end` caps.
    public static func offset(openPaths: [[P64]], by delta: Double, end: End, arcTolerance: Double) -> [[P64]]? {
        offset(end.rawValue, openPaths, delta, arcTolerance)
    }

    /// Signed shoelace area in ticks², positive counter-clockwise.
    public static func area(_ ring: [P64]) -> Double {
        guard ring.count > 2 else { return 0 }
        var sum = 0.0, j = ring.count - 1
        for i in ring.indices { sum += (Double(ring[j].x) - Double(ring[i].x)) * (Double(ring[j].y) + Double(ring[i].y)); j = i }
        return sum / 2
    }

    private static func offset(_ end: Int32, _ rings: [[P64]], _ delta: Double, _ arcTolerance: Double) -> [[P64]]? {
        let p = flat(rings)
        var xy: UnsafeMutablePointer<Int64>?, counts: UnsafeMutablePointer<UInt32>?, n = 0
        guard swiftium_clipper_offset(end, delta, arcTolerance, p.xy, p.counts, p.counts.count, &xy, &counts, &n) == 1,
              let xy, let counts else { return nil }
        defer { swiftium_clipper_free(xy); swiftium_clipper_free(counts) }
        return unpack(xy, counts, n)
    }

    private static func flat(_ rings: [[P64]]) -> (xy: [Int64], counts: [UInt32]) {
        var xy: [Int64] = []
        xy.reserveCapacity(2 * rings.reduce(0) { $0 + $1.count })
        for ring in rings { for p in ring { xy.append(p.x); xy.append(p.y) } }
        return (xy, rings.map { UInt32($0.count) })
    }

    private static func unpack(_ xy: UnsafeMutablePointer<Int64>, _ counts: UnsafeMutablePointer<UInt32>, _ n: Int) -> [[P64]] {
        var rings: [[P64]] = [], offset = 0
        rings.reserveCapacity(n)
        for r in 0..<n {
            rings.append((offset..<offset + Int(counts[r])).map { P64(xy[2 * $0], xy[2 * $0 + 1]) })
            offset += Int(counts[r])
        }
        return rings
    }

    /// Result polygons as `[outer] + holes`. Non-zero fill unions overlapping input; give outers and holes opposite windings.
    static func run(_ operation: Operation, _ subject: [[ScenePoint]], _ clip: [[ScenePoint]] = [], evenOdd: Bool = false) -> [[[ScenePoint]]]? {
        func ticks(_ rings: [[ScenePoint]]) -> [[P64]] {
            rings.filter { $0.count >= 3 }.map { $0.map { P64(Int64($0.x.rounded()), Int64($0.y.rounded())) } }
        }
        guard subject.allSatisfy({ $0.allSatisfy { abs($0.x) < 0x1p60 && abs($0.y) < 0x1p60 } }),
              clip.allSatisfy({ $0.allSatisfy { abs($0.x) < 0x1p60 && abs($0.y) < 0x1p60 } }),
              let tree = tree(operation, ticks(subject), ticks(clip), evenOdd: evenOdd) else { return nil }
        var polygons: [[[ScenePoint]]] = []
        for (ring, hole) in zip(tree.rings, tree.holes) {
            let points = ring.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            if !hole || polygons.isEmpty { polygons.append([points]) } else { polygons[polygons.count - 1].append(points) }
        }
        return polygons
    }

    /// `rings` as one polygon for non-zero fill: the first ring counter-clockwise, the rest clockwise.
    static func wound(_ rings: [[ScenePoint]]) -> [[ScenePoint]] {
        rings.enumerated().map { i, ring in (SceneTriangulation.area(ring) > 0) == (i == 0) ? ring : ring.reversed() }
    }
}
