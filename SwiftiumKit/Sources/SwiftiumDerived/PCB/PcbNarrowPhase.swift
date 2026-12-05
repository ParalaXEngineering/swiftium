// The narrow-phase seam of the full DRC pass (GPU DRC design G1, docs/ai-reference/features/pcb-drc.md#gpu-drc-design): the
// land pairs a full pass enumerates (`PcbDrc.fullPairs`) go to a `PcbNarrowPhase` as one `PcbNarrowBatch`; a pair it certifies
// clear is the `nil` gap without calling `gap`, every other pair runs today's `gap` on the CPU in enumeration order.
// `SoftNarrowPhase` is the certify rule in plain Swift Float32: the reference a GPU kernel must equal or be more conservative than.
import SwiftiumGeometry
import SwiftiumModel

/// Certifies pairs of a batch: one byte per pair of `batch.pairs`, 0 when certainly clear (every edge pair of the two lands is
/// the kernel's `.clear` and no probe of either lies in the other's filled area), 2 when certainly touching (only for a
/// `touchCertifiable` pair; `SoftNarrowPhase.touches`), anything else when the CPU decides. Nil: not available (no device, a
/// failed pipeline, a cancelled task); the pass then runs on the CPU with equal results.
public protocol PcbNarrowPhase: Sendable {
    func certify(_ batch: PcbNarrowBatch) -> [UInt8]?
}

/// The lands and pairs of one full pass as flat arrays a compute kernel reads as they are (`int4` = 4 `Int32`, `int2` = 2).
/// Coordinates are absolute ticks; every coordinate of a land that is not `cpuOnly` lies inside the kernel's exact range
/// (|v| < 2^30), so the difference of two fits `Int32`.
public struct PcbNarrowBatch: Sendable {
    /// Per edge, stride 4 (`int4`): x0, y0, x1, y1, every land's `Outline.ticks` in land order.
    public internal(set) var edges: [Int32] = []
    /// One bit per edge (word e >> 5, bit e & 31): the edge bounds the filled area (not a stroke).
    public internal(set) var filled: [UInt32] = []
    /// Per land, stride `landStride`: edge start, edge count, tick radius, tick error, probe start, probe count, edge tree (index
    /// into `trees`, -1 for none) and flags (`cpuOnly`, `hasArea`).
    public internal(set) var lands: [Int32] = []
    public static let landStride = 8
    /// Land flags. `cpuOnly`: a coordinate at or beyond 2^30, a radius or error outside the kernel's range, or nonzero (text)
    /// rings: no pair naming it is sent. `hasArea`: filled rings, so probes of the other land may lie inside.
    public static let cpuOnly: Int32 = 1, hasArea: Int32 = 2
    /// Probe tick vertices, stride 2 (`int2`): one per disconnected part (`Outline.probes`), each an edge's first vertex.
    public internal(set) var probes: [Int32] = []
    /// Lands above `treeMinimum` edges that a sent pair names have an edge tree, as `gap` walks one.
    public static let treeMinimum = 64, nodeSize = PackedRTree.nodeSize
    /// Per tree, stride 4: first node in `nodes`, first entry in `levels`, level count, 0. The nodes are `PackedRTree`'s, local
    /// index 0 at the first node: the leaves (one per edge, Hilbert order), then each level of parents (`nodeSize` children per
    /// parent, children of parent j of level l at `levelStart(l - 1) + j * nodeSize`), the root last. `levels` holds each
    /// level's local end (level 0 starts at 0). A depth-first walk needs a stack of 15 * (levels - 1) + 1 nodes.
    public internal(set) var trees: [Int32] = []
    /// Per node, stride 4: the box minX, minY, maxX, maxY of the edges below it (edge boxes in ticks).
    public internal(set) var nodes: [Int32] = []
    /// Parallel to the nodes (one per node): a leaf's edge index within its land, -1 for a parent.
    public internal(set) var leaves: [Int32] = []
    public internal(set) var levels: [Int32] = []
    /// Per pair, stride 4: land a, land b, C = need + rA + rB + eA + eB (the kernel's `Band.clear` of each of their edge pairs, at
    /// most `Int32.max`), flags (`touchTest`, `touchCertifiable`).
    public internal(set) var pairs: [Int32] = []
    /// Pair flags. `touchTest`: a touch test of the copper graph, else a Clearance pair (informational). `touchCertifiable`: a
    /// touch test of one net or a no-net land (`PcbDrc.mayCertifyTouch`): the phase may answer 2, certainly touching.
    public static let touchTest: Int32 = 1, touchCertifiable: Int32 = 2
    /// Per pending pair of the pass, its index among `pairs`, or -1 when not sent (a `cpuOnly` land, a need the kernel refuses).
    var slots: [Int] = []

    public var pairCount: Int { pairs.count / 4 }

    /// The batch of `count` lands (`outline(i)`: land i's) and the pending pairs of a pass, `limit` the `gap` limit of each.
    init(count: Int, outline: (Int) -> PcbRuleCheck.Outline, pairs pending: [(a: Int, b: Int, limit: Double, flags: Int32)]) {
        let budget: Int64 = 1 << 30, L = Self.landStride
        func inRange(_ v: Int64) -> Bool { v > -budget && v < budget }
        lands.reserveCapacity(count * L)
        for i in 0..<count {
            let o = outline(i), start = edges.count / 4
            var only = o.nonzero || !(0..<budget).contains(o.tickRadius) || !(0..<budget).contains(o.tickError)
            for (k, (p, q)) in o.ticks.enumerated() {
                let e = start + k
                if e >> 5 == filled.count { filled.append(0) }
                if o.filled[k] { filled[e >> 5] |= 1 << UInt32(e & 31) }
                guard !only, inRange(p.x), inRange(p.y), inRange(q.x), inRange(q.y) else { only = true; edges += [0, 0, 0, 0]; continue }
                edges += [Int32(p.x), Int32(p.y), Int32(q.x), Int32(q.y)]
            }
            let probeStart = probes.count / 2
            for p in o.probes {
                let x = p.x.rounded(), y = p.y.rounded()
                guard !only, abs(x) < Double(budget), abs(y) < Double(budget) else { only = true; continue }
                probes += [Int32(x), Int32(y)]
            }
            lands += [Int32(start), Int32(o.ticks.count), only ? 0 : Int32(o.tickRadius), only ? 0 : Int32(o.tickError),
                      Int32(probeStart), Int32(probes.count / 2 - probeStart), -1, (only ? Self.cpuOnly : 0) | (o.rings.isEmpty ? 0 : Self.hasArea)]
        }
        var wantsTree = [Bool](repeating: false, count: count)
        slots.reserveCapacity(pending.count)
        for p in pending {
            // `gap`'s need, and the kernel's `Band` range for it.
            let need = (p.limit - PcbRuleCheck.tolerance).rounded()
            guard lands[p.a * L + 7] & Self.cpuOnly == 0, lands[p.b * L + 7] & Self.cpuOnly == 0, need >= 0, need < Double(budget) else { slots.append(-1); continue }
            let c = Int64(need) + Int64(lands[p.a * L + 2]) + Int64(lands[p.b * L + 2]) + Int64(lands[p.a * L + 3]) + Int64(lands[p.b * L + 3])
            guard c <= Int64(Int32.max) else { slots.append(-1); continue }
            slots.append(pairs.count / 4)
            pairs += [Int32(p.a), Int32(p.b), Int32(c), p.flags]
            for i in [p.a, p.b] where lands[i * L + 1] > Int32(Self.treeMinimum) { wantsTree[i] = true }
        }
        for i in 0..<count where wantsTree[i] {
            let start = Int(lands[i * L]), n = Int(lands[i * L + 1])
            let boxes = (0..<n).map { k in
                let e = 4 * (start + k)
                return BoundingBox(minX: Int64(min(edges[e], edges[e + 2])), minY: Int64(min(edges[e + 1], edges[e + 3])),
                                   maxX: Int64(max(edges[e], edges[e + 2])), maxY: Int64(max(edges[e + 1], edges[e + 3])))
            }
            // ponytail: PrimitiveRef carries the edge index, as `PcbDrc.edgeTree` does.
            let tree = PackedRTree(boxes, (0..<n).map { PrimitiveRef(.tracks, UInt32($0)) })
            lands[i * L + 6] = Int32(trees.count / 4)
            trees += [Int32(nodes.count / 4), Int32(levels.count), Int32(tree.levelEnds.count), 0]
            for (k, b) in tree.boxes.enumerated() {
                nodes += [Int32(b.minX), Int32(b.minY), Int32(b.maxX), Int32(b.maxY)]
                leaves.append(k < n ? Int32(tree.refs[k].slot) : -1)
            }
            levels += tree.levelEnds.map { Int32($0) }
        }
    }
}

/// The certify rule in Float32 (pcb-drc.md#gpu-drc-design, item 4), on the CPU: an edge pair is certified clear when its box gap
/// (exact) exceeds C, or when it provably does not cross and its Float32 core distance d~ > C + delta, delta = 16 u max(M, C) + 2
/// ticks (u = 2^-24, M the larger side of the four endpoints' box). |d~ - d| <= 11.4 u M (each point-to-segment distance: 4 u |w|
/// from the cross product, 4 u d from the length, square root and division, case slips under 6 u M), and C's own rounding
/// under 2 u C, so d~ > C + delta gives d > C = `Band.clear`: the kernel answers `.clear`. A probe is outside when its ray towards
/// +x crosses the filled tick edges an even number of times, y compared exactly and each side test filtered
/// (|cross~| > 8 u (|a1 b2| + |a2 b1|), else the pair goes to the CPU).
public struct SoftNarrowPhase: PcbNarrowPhase {
    public init() {}

    static let u: Float = 0x1p-24

    public func certify(_ batch: PcbNarrowBatch) -> [UInt8]? {
        var out = [UInt8](repeating: 1, count: batch.pairCount), stack: [Int] = []
        var i = 0
        while i < batch.pairCount {  // `while`: Debug iterates ranges through generic witnesses
            if i % 1024 == 1023, Task.isCancelled { return nil }
            if batch.pairs[4 * i + 3] & PcbNarrowBatch.touchCertifiable != 0, Self.touches(pair: i, batch, &stack) { out[i] = 2 }
            else if Self.clear(pair: i, batch, &stack) { out[i] = 0 }
            i += 1
        }
        return out
    }

    /// Pair `i` of `batch` is certainly clear.
    static func clear(pair i: Int, _ batch: PcbNarrowBatch, _ stack: inout [Int]) -> Bool {
        let L = PcbNarrowBatch.landStride, lands = batch.lands, edges = batch.edges
        let a = Int(batch.pairs[4 * i]), b = Int(batch.pairs[4 * i + 1]), c = batch.pairs[4 * i + 2]
        guard !mayCover(a, probesOf: b, batch, &stack), !mayCover(b, probesOf: a, batch, &stack) else { return false }
        let (small, big) = lands[a * L + 1] <= lands[b * L + 1] ? (a, b) : (b, a)
        let smallStart = Int(lands[small * L]), smallCount = Int(lands[small * L + 1])
        let bigStart = Int(lands[big * L]), bigCount = Int(lands[big * L + 1]), tree = Int(lands[big * L + 6])
        var k = 0
        while k < smallCount {
            let e = 4 * (smallStart + k)
            let px = edges[e], py = edges[e + 1], qx = edges[e + 2], qy = edges[e + 3]
            let lo = (min(px, qx), min(py, qy)), hi = (max(px, qx), max(py, qy))
            func pair(_ m: Int) -> Bool {
                let f = 4 * (bigStart + m)
                return clear(px, py, qx, qy, edges[f], edges[f + 1], edges[f + 2], edges[f + 3], c: c)
            }
            if tree >= 0, bigCount > PcbNarrowBatch.treeMinimum {
                let near = walk(tree, batch, &stack, { b in max(b.0 - hi.0, lo.0 - b.2, b.1 - hi.1, lo.1 - b.3) <= c }, pair)
                if !near { return false }
            } else {
                var m = 0
                while m < bigCount { if !pair(m) { return false }; m += 1 }
            }
            k += 1
        }
        return true
    }

    /// Visits the leaves of tree `t` whose boxes pass `test` (minX, minY, maxX, maxY), depth first, until `leaf` answers false;
    /// false when it did.
    static func walk(_ t: Int, _ batch: PcbNarrowBatch, _ stack: inout [Int], _ test: ((Int32, Int32, Int32, Int32)) -> Bool, _ leaf: (Int) -> Bool) -> Bool {
        let first = Int(batch.trees[4 * t]), levelStart = Int(batch.trees[4 * t + 1]), top = Int(batch.trees[4 * t + 2]) - 1
        func end(_ l: Int) -> Int { Int(batch.levels[levelStart + l]) }
        func begin(_ l: Int) -> Int { l == 0 ? 0 : end(l - 1) }
        stack.removeAll(keepingCapacity: true)
        var n = begin(top)
        while n < end(top) { stack.append(n); stack.append(top); n += 1 }
        while let level = stack.popLast(), let node = stack.popLast() {
            let g = first + node, box = (batch.nodes[4 * g], batch.nodes[4 * g + 1], batch.nodes[4 * g + 2], batch.nodes[4 * g + 3])
            guard test(box) else { continue }
            if level == 0 { if !leaf(Int(batch.leaves[g])) { return false }; continue }
            let child = begin(level - 1) + (node - begin(level)) * PcbNarrowBatch.nodeSize
            var k = child
            while k < min(child + PcbNarrowBatch.nodeSize, end(level - 1)) { stack.append(k); stack.append(level - 1); k += 1 }
        }
        return true
    }

    /// Whether a probe of land `other` may lie in land `a`'s filled area: inside, or a side test too close to call.
    static func mayCover(_ a: Int, probesOf other: Int, _ batch: PcbNarrowBatch, _ stack: inout [Int]) -> Bool {
        let L = PcbNarrowBatch.landStride, lands = batch.lands
        guard lands[a * L + 7] & PcbNarrowBatch.hasArea != 0 else { return false }
        var p = Int(lands[other * L + 4])
        while p < Int(lands[other * L + 4] + lands[other * L + 5]) {
            if parity(a, batch.probes[2 * p], batch.probes[2 * p + 1], batch, &stack) != 0 { return true }
            p += 1
        }
        return false
    }

    /// The ray towards +x of (x, y) across land `a`'s filled tick edges: 1 odd (inside), 0 even, -1 when a side test is too
    /// close to call.
    static func parity(_ a: Int, _ x: Int32, _ y: Int32, _ batch: PcbNarrowBatch, _ stack: inout [Int]) -> Int {
        let L = PcbNarrowBatch.landStride, lands = batch.lands, edges = batch.edges
        let start = Int(lands[a * L]), count = Int(lands[a * L + 1]), tree = Int(lands[a * L + 6])
        var odd = false
        /// Crosses edge m (toggles `odd`); false when its side test is too close to call.
        func edge(_ m: Int) -> Bool {
            let e = start + m
            guard batch.filled[e >> 5] & 1 << UInt32(e & 31) != 0 else { return true }
            let x0 = edges[4 * e], y0 = edges[4 * e + 1], x1 = edges[4 * e + 2], y1 = edges[4 * e + 3]
            guard (y0 > y) != (y1 > y) else { return true }
            let s = side(x0, y0, x1, y1, x, y)
            if s == 0 { return false }
            if (s > 0) == (y1 > y0) { odd.toggle() }
            return true
        }
        if tree >= 0, count > PcbNarrowBatch.treeMinimum {
            if !walk(tree, batch, &stack, { b in b.1 <= y && b.3 >= y && b.2 >= x }, edge) { return -1 }
        } else {
            var m = 0
            while m < count { if !edge(m) { return -1 }; m += 1 }
        }
        return odd ? 1 : 0
    }

    // MARK: - Certified touches (Q2)

    /// Pair `i` of `batch` certainly touches: `gap(..., below: tolerance + 1)` would answer 0. Either a probe of one land lies
    /// certainly inside the other's filled area (`surelyCovers`: `gap`'s probe test finds a probe inside), or an edge pair is
    /// certainly within the kernel's `Band.overlap` = rA + rB - eA - eB (`overlap`: `relation` answers `.overlap`, `gap` 0).
    static func touches(pair i: Int, _ batch: PcbNarrowBatch, _ stack: inout [Int]) -> Bool {
        let L = PcbNarrowBatch.landStride, lands = batch.lands, edges = batch.edges
        let a = Int(batch.pairs[4 * i]), b = Int(batch.pairs[4 * i + 1])
        if surelyCovers(a, probesOf: b, batch, &stack) || surelyCovers(b, probesOf: a, batch, &stack) { return true }
        // Sent pairs have rA + rB + eA + eB <= C <= Int32.max: no overflow.
        let o = lands[a * L + 2] + lands[b * L + 2] - (lands[a * L + 3] + lands[b * L + 3])
        guard o >= 0 else { return false }
        let (small, big) = lands[a * L + 1] <= lands[b * L + 1] ? (a, b) : (b, a)
        let smallStart = Int(lands[small * L]), smallCount = Int(lands[small * L + 1])
        let bigStart = Int(lands[big * L]), bigCount = Int(lands[big * L + 1]), tree = Int(lands[big * L + 6])
        var k = 0
        while k < smallCount {
            let e = 4 * (smallStart + k)
            let px = edges[e], py = edges[e + 1], qx = edges[e + 2], qy = edges[e + 3]
            let lo = (min(px, qx), min(py, qy)), hi = (max(px, qx), max(py, qy))
            var found = false
            func pair(_ m: Int) -> Bool {
                let f = 4 * (bigStart + m)
                if overlap(px, py, qx, qy, edges[f], edges[f + 1], edges[f + 2], edges[f + 3], o: o) { found = true; return false }
                return true
            }
            if tree >= 0, bigCount > PcbNarrowBatch.treeMinimum {
                _ = walk(tree, batch, &stack, { b in max(b.0 - hi.0, lo.0 - b.2, b.1 - hi.1, lo.1 - b.3) <= o }, pair)
            } else {
                var m = 0
                while m < bigCount, pair(m) { m += 1 }
            }
            if found { return true }
            k += 1
        }
        return false
    }

    /// Whether a probe of land `other` lies certainly inside land `a`'s filled area: odd parity with every side test certain, and
    /// every filled edge farther than 16 u M + 4 ticks (Float32, M the larger side of the probe's and the edge's box; edges whose
    /// box lies more than 64 ticks away are farther by the box). Then the exact distance exceeds 4 ticks, more than the 1.42 the
    /// Double probe and the Double edges (each coordinate within half a tick of its tick value) can move, so `PcbDrc.covers`
    /// (the Double ray test) finds it inside too: the parity of a ray cannot change while the point stays off the boundary.
    static func surelyCovers(_ a: Int, probesOf other: Int, _ batch: PcbNarrowBatch, _ stack: inout [Int]) -> Bool {
        let L = PcbNarrowBatch.landStride, lands = batch.lands, edges = batch.edges
        guard lands[a * L + 7] & PcbNarrowBatch.hasArea != 0 else { return false }
        let start = Int(lands[a * L]), count = Int(lands[a * L + 1]), tree = Int(lands[a * L + 6])
        var p = Int(lands[other * L + 4])
        while p < Int(lands[other * L + 4] + lands[other * L + 5]) {
            let x = batch.probes[2 * p], y = batch.probes[2 * p + 1]
            func far(_ m: Int) -> Bool {
                let e = start + m
                guard batch.filled[e >> 5] & 1 << UInt32(e & 31) != 0 else { return true }
                let x0 = edges[4 * e], y0 = edges[4 * e + 1], x1 = edges[4 * e + 2], y1 = edges[4 * e + 3]
                let side = max(max(x0, x1, x) - min(x0, x1, x), max(y0, y1, y) - min(y0, y1, y))
                return distance(x, y, x0, y0, x1, y1) > 16 * u * Float(side) + 4
            }
            if parity(a, x, y, batch, &stack) == 1 {
                if tree >= 0, count > PcbNarrowBatch.treeMinimum {
                    if walk(tree, batch, &stack, { b in max(b.0 - x, x - b.2, b.1 - y, y - b.3) <= 64 }, far) { return true }
                } else {
                    var m = 0
                    while m < count, far(m) { m += 1 }
                    if m == count { return true }
                }
            }
            p += 1
        }
        return false
    }

    /// The touch rule on two `int4` edges: the kernel's `relation` of the two swept segments whose radii less errors sum to
    /// `o` >= 0 is certainly `.overlap`. A proper crossing both side-test pairs prove (distance 0 <= o), or d~ + delta < o with
    /// delta = 16 u max(M, o) + 2 as in `clear`: d <= d~ + 11.4 u M < o, so one point distance is at most `Band.overlap`.
    public static func overlap(_ e: SIMD4<Int32>, _ f: SIMD4<Int32>, o: Int32) -> Bool {
        overlap(e.x, e.y, e.z, e.w, f.x, f.y, f.z, f.w, o: o)
    }

    static func overlap(_ px: Int32, _ py: Int32, _ qx: Int32, _ qy: Int32, _ sx: Int32, _ sy: Int32, _ tx: Int32, _ ty: Int32, o: Int32) -> Bool {
        let gap = max(min(sx, tx) - max(px, qx), min(px, qx) - max(sx, tx), min(sy, ty) - max(py, qy), min(py, qy) - max(sy, ty))
        if gap > o { return false }
        if gap <= 0, px != qx || py != qy, sx != tx || sy != ty {
            let o1 = side(px, py, qx, qy, sx, sy), o2 = side(px, py, qx, qy, tx, ty)
            if o1 != 0, o2 != 0, (o1 > 0) != (o2 > 0) {
                let o3 = side(sx, sy, tx, ty, px, py), o4 = side(sx, sy, tx, ty, qx, qy)
                if o3 != 0, o4 != 0, (o3 > 0) != (o4 > 0) { return true }
            }
        }
        let m = max(max(px, qx, sx, tx) - min(px, qx, sx, tx), max(py, qy, sy, ty) - min(py, qy, sy, ty))
        let d = min(distance(px, py, sx, sy, tx, ty), distance(qx, qy, sx, sy, tx, ty), distance(sx, sy, px, py, qx, qy), distance(tx, ty, px, py, qx, qy))
        let limit = Float(o), delta = 16 * u * max(Float(m), limit) + 2
        return d + delta < limit
    }

    /// The edge rule on two `int4` edges (x0, y0, x1, y1): the kernel's `relation` of the two swept segments with radii, errors
    /// and need summing to `c` is certainly `.clear`.
    public static func clear(_ e: SIMD4<Int32>, _ f: SIMD4<Int32>, c: Int32) -> Bool {
        clear(e.x, e.y, e.z, e.w, f.x, f.y, f.z, f.w, c: c)
    }

    static func clear(_ px: Int32, _ py: Int32, _ qx: Int32, _ qy: Int32, _ sx: Int32, _ sy: Int32, _ tx: Int32, _ ty: Int32, c: Int32) -> Bool {
        let gap = max(min(sx, tx) - max(px, qx), min(px, qx) - max(sx, tx), min(sy, ty) - max(py, qy), min(py, qy) - max(sy, ty))
        if gap > c { return true }
        // A proper crossing is distance 0, which the four point distances miss: rule it out first.
        if gap <= 0, px != qx || py != qy, sx != tx || sy != ty {
            let o1 = side(px, py, qx, qy, sx, sy), o2 = side(px, py, qx, qy, tx, ty)
            if o1 == 0 || o2 == 0 || (o1 > 0) != (o2 > 0) {
                let o3 = side(sx, sy, tx, ty, px, py), o4 = side(sx, sy, tx, ty, qx, qy)
                if o3 == 0 || o4 == 0 || (o3 > 0) != (o4 > 0) { return false }
            }
        }
        let m = max(max(px, qx, sx, tx) - min(px, qx, sx, tx), max(py, qy, sy, ty) - min(py, qy, sy, ty))
        let d = min(distance(px, py, sx, sy, tx, ty), distance(qx, qy, sx, sy, tx, ty), distance(sx, sy, px, py, qx, qy), distance(tx, ty, px, py, qx, qy))
        let limit = Float(c), delta = 16 * u * max(Float(m), limit) + 2
        return d > limit + delta
    }

    /// (a - o) x (b - o) in Float32 when its sign is certain, else 0.
    static func side(_ ox: Int32, _ oy: Int32, _ ax: Int32, _ ay: Int32, _ bx: Int32, _ by: Int32) -> Float {
        let l = Float(ax - ox) * Float(by - oy), r = Float(ay - oy) * Float(bx - ox), x = l - r
        return abs(x) > 8 * u * (abs(l) + abs(r)) ? x : 0
    }

    /// The distance from (x, y) to the segment a b in Float32: an end when the projection falls before it (each end tested
    /// from its own side), else the cross product over the length.
    static func distance(_ x: Int32, _ y: Int32, _ ax: Int32, _ ay: Int32, _ bx: Int32, _ by: Int32) -> Float {
        let vx = Float(bx - ax), vy = Float(by - ay), wx = Float(x - ax), wy = Float(y - ay)
        if wx * vx + wy * vy <= 0 { return (wx * wx + wy * wy).squareRoot() }
        let zx = Float(x - bx), zy = Float(y - by)
        if zx * vx + zy * vy >= 0 { return (zx * zx + zy * zy).squareRoot() }
        return abs(vx * wy - vy * wx) / (vx * vx + vy * vy).squareRoot()
    }
}
