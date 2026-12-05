import Testing
import SwiftiumModel
@testable import SwiftiumDerived

private struct TopologyRandom {
    var state: UInt64 = 17
    mutating func next(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(limit))
    }
}

@Test func holeBroadPhaseMatchesBruteForceIncludingContacts() throws {
    var random = TopologyRandom()
    for _ in 0..<100 {
        var bounds: [SceneBounds] = []
        for _ in 0..<128 {
            let x = Double(random.next(50)), y = Double(random.next(50))
            bounds.append(.init(minX:x,minY:y,maxX:x+Double(random.next(10)),maxY:y+Double(random.next(10))))
        }
        var expected: Set<Int> = [], actual: Set<Int> = []
        for i in bounds.indices { for j in 0..<i {
            let a = bounds[i], b = bounds[j]
            if max(a.minX,b.minX) <= min(a.maxX,b.maxX), max(a.minY,b.minY) <= min(a.maxY,b.maxY) {
                expected.insert(j*bounds.count+i)
            }
        } }
        SceneTriangulation.forEachOverlappingBounds(bounds) { i,j in
            #expect(actual.insert(min(i,j)*bounds.count+max(i,j)).inserted)
        }
        #expect(actual == expected)
    }
    enum Stop: Error { case reached }
    let same = SceneBounds(minX:0,minY:0,maxX:1,maxY:1)
    #expect(throws:Stop.self) {
        try SceneTriangulation.forEachOverlappingBounds([same,same]) { _,_ in throw Stop.reached }
    }
}

@Test func randomRectangularHoleTopologyMatchesIndependentOracle() throws {
    func ring(_ box:SceneBounds) -> [ScenePoint] {
        [.init(x:box.minX,y:box.minY),.init(x:box.maxX,y:box.minY),
         .init(x:box.maxX,y:box.maxY),.init(x:box.minX,y:box.maxY)]
    }
    let outer = SceneBounds(minX:0,minY:0,maxX:200,maxY:200)
    var random = TopologyRandom()
    for sample in 0..<100 {
        var holes: [SceneBounds] = []
        for i in 0..<16 {
            let x = Double(10+(i%4)*40+random.next(10))
            let y = Double(10+(i/4)*40+random.next(10))
            holes.append(.init(minX:x,minY:y,maxX:x+Double(2+random.next(10)),maxY:y+Double(2+random.next(10))))
        }
        if sample % 3 == 1 {
            let a = holes[0]
            holes[1] = .init(minX:a.minX+0.25,minY:a.minY+0.25,maxX:a.maxX-0.25,maxY:a.maxY-0.25)
        } else if sample % 3 == 2 {
            let a = holes[0]
            holes[1] = .init(minX:a.minX+0.25,minY:a.minY+0.25,maxX:a.maxX+0.25,maxY:a.maxY+0.25)
        }
        // For strictly interior rectangles without contacts, positive box overlap is invalid topology.
        let overlaps = holes.indices.contains { i in
            (0..<i).contains { j in
                max(holes[i].minX,holes[j].minX) < min(holes[i].maxX,holes[j].maxX) &&
                max(holes[i].minY,holes[j].minY) < min(holes[i].maxY,holes[j].maxY)
            }
        }
        let contours = [ring(outer)] + holes.map(ring)
        if overlaps {
            #expect(throws:SceneTriangulationError.self) { try SceneTriangulation.triangulate(contours) }
        } else {
            let mesh = try SceneTriangulation.triangulate(contours)
            var area = 0.0
            for i in stride(from:0,to:mesh.indices.count,by:3) {
                let a = mesh.vertices[Int(mesh.indices[i])], b = mesh.vertices[Int(mesh.indices[i+1])], c = mesh.vertices[Int(mesh.indices[i+2])]
                area += abs(a.x*(b.y-c.y)+b.x*(c.y-a.y)+c.x*(a.y-b.y))/2
            }
            #expect(abs(area - (40_000-holes.reduce(0) { $0+$1.width*$1.height })) < 1e-7)
        }
    }
}

@Test func repeatedPoursShareMeshesWithoutSharingIdentityOrStaleGeometry() throws {
    var board = Board.synthetic(SyntheticScale(primitives:1000,pourPoints:3200))
    let scene = PCBScene(board)
    let pours = scene.objects.filter { $0.identity.kind == .regions }
    #expect(pours.count == 50)
    #expect(Set(pours.map(\.identity)).count == 50)
    #expect(Set(pours.map(\.layer)).count == 50)
    guard case let .polygon(firstContours,first) = try #require(pours.first).geometry else { Issue.record("Expected polygon"); return }
    for pour in pours.dropFirst() {
        guard case let .polygon(contours,mesh) = pour.geometry else { Issue.record("Expected polygon"); continue }
        #expect(contours == firstContours)
        first.vertices.withUnsafeBufferPointer { a in mesh.vertices.withUnsafeBufferPointer { b in #expect(a.baseAddress == b.baseAddress) } }
        first.indices.withUnsafeBufferPointer { a in mesh.indices.withUnsafeBufferPointer { b in #expect(a.baseAddress == b.baseAddress) } }
    }
    let changed = board.contours.append(outline:[.init(x:0,y:0),.init(x:20,y:0),.init(x:0,y:20)])
    let firstID = try #require(board.regions.ids.first(where: { _ in true }))
    var region = try #require(board.regions[firstID])
    region.contours = changed
    try board.regions.update(firstID,to:region)
    let rebuilt = PCBScene(board)
    let added = try #require(rebuilt.objects.first { $0.identity == pours[0].identity })
    guard case let .polygon(contours,mesh) = added.geometry else { Issue.record("Expected changed polygon"); return }
    #expect(contours.count == 1 && mesh.vertices.count == 3 && mesh.indices.count == 3)
    #expect(scene.objects.filter { $0.identity.kind == .regions }.count == 50)
}

/// A tall zigzag ring whose long edges span every band: the band index, the index over its membership cap (a scan) and
/// the plain `contains` agree on every point.
@Test func ringIndexAgreesWithScanWhenMembershipCapIsHit() {
    var ring: [ScenePoint] = []
    for i in 0..<20 { ring += [ScenePoint(x: Double(i * 10), y: 0), ScenePoint(x: Double(i * 10 + 5), y: 10_000)] }
    ring += [ScenePoint(x: 195, y: 20_000), ScenePoint(x: 0, y: 20_000)]
    let banded = SceneTriangulation.RingIndex(ring), capped = SceneTriangulation.RingIndex(ring, membershipCap: 10)
    #expect(!banded.bands.isEmpty && capped.bands.isEmpty)
    var random = TopologyRandom()
    for _ in 0..<2_000 {
        let p = ScenePoint(x: Double(random.next(2_200)) / 10 - 5, y: Double(random.next(21_000)) - 500)
        let expected = SceneTriangulation.contains(p, in: ring)
        #expect(banded.contains(p) == expected && capped.contains(p) == expected)
    }
}

@Test func bandedEdgeSweepMatchesEveryPairIncludingTheOneBandFallback() {
    enum Outcome: Hashable { case crossing, contacts(Bool) }
    func run(_ rings: [[ScenePoint]], cap: Int?) -> Outcome {
        do { return .contacts(try SceneTriangulation.edgeContacts(rings, membershipCap: cap)) } catch { return .crossing }
    }
    var random = TopologyRandom()
    var seen: [Outcome: Int] = [:]
    for sample in 0..<400 {
        // Small integer grids: random rings (mostly crossing, collinear runs) or rectangles on a 5-tick lattice that touch,
        // overlap or stay apart; tall edges span several bands.
        let rings = sample % 2 == 0 ? (0..<(1 + random.next(4))).map { _ in
            (0..<(3 + random.next(18))).map { _ in ScenePoint(x: Double(random.next(30)), y: Double(random.next(random.next(2) == 0 ? 6 : 60))) }
        } : (0..<(2 + random.next(8))).map { _ in
            let x = Double(5 * random.next(8)), y = Double(5 * random.next(12)), w = Double(5 * (1 + random.next(2))), h = Double(5 * (1 + random.next(6)))
            return [ScenePoint(x: x, y: y), .init(x: x + w, y: y), .init(x: x + w, y: y + h), .init(x: x, y: y + h)]
        }
        let edges = rings.enumerated().flatMap { r, ring in ring.indices.map { (r: r, i: $0, a: ring[$0], b: ring[($0 + 1) % ring.count], n: ring.count) } }
        var expected = Outcome.contacts(false)
        for x in edges.indices {
            for y in edges.indices where y < x {
                let e = edges[x], f = edges[y]
                if e.r == f.r && (abs(e.i - f.i) == 1 || abs(e.i - f.i) == e.n - 1) { continue }
                // Boxes first, as the sweep: `intersects` also holds for disjoint collinear edges.
                guard max(e.a.x, e.b.x) >= min(f.a.x, f.b.x), max(f.a.x, f.b.x) >= min(e.a.x, e.b.x), max(e.a.y, e.b.y) >= min(f.a.y, f.b.y),
                      max(f.a.y, f.b.y) >= min(e.a.y, e.b.y), SceneTriangulation.intersects(e.a, e.b, f.a, f.b) else { continue }
                let c = SceneTriangulation.cross
                if c(e.a, e.b, f.a) * c(e.a, e.b, f.b) < 0 && c(f.a, f.b, e.a) * c(f.a, f.b, e.b) < 0 { expected = .crossing } else if expected != .crossing { expected = .contacts(true) }
            }
        }
        #expect(run(rings, cap: nil) == expected && run(rings, cap: 0) == expected)
        seen[expected, default: 0] += 1
    }
    #expect(seen.count == 3, "every outcome sampled: \(seen)")
}
