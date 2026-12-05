import Foundation
import SwiftiumEarcut

public enum SceneTriangulationError: Error, Sendable { case invalidContour, invalidTopology, failedCoverage }

/// Validates before admitting a mesh. Proper crossings are rejected; zero-area contacts must pass coverage validation.
public enum SceneTriangulation {
    /// Retains the source even-odd path when a validated triangle mesh cannot be made.
    public static func coverageFallback(_ contours: [[ScenePoint]]) throws -> SceneMesh {
        guard !contours.isEmpty, contours.reduce(0, { $0 + $1.count }) <= 1_000_000,
              contours.allSatisfy({ ring in
                  ring.count >= 3 && ring.allSatisfy { $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0x1p50 && abs($0.y) <= 0x1p50 }
              }) else { throw SceneTriangulationError.invalidContour }
        guard contours.contains(where: { ring in
            guard let different = ring.dropFirst().first(where: { $0 != ring[0] }) else { return false }
            return ring.contains { cross(ring[0],different,$0) != 0 }
        }) else { throw SceneTriangulationError.invalidContour }
        return SceneMesh(vertices:[],indices:[],isCoverageFallback:true)
    }
    public static func triangulate(_ input: [[ScenePoint]]) throws -> SceneMesh {
        guard input.allSatisfy({ $0.allSatisfy { $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0x1p50 && abs($0.y) <= 0x1p50 } }) else { throw SceneTriangulationError.invalidContour }
        let rings = input.map { ring -> [ScenePoint] in
            var clean: [ScenePoint] = []
            for p in ring where clean.last != p {
                // Collinear spikes have zero filled area, including retraced edges.
                while clean.count >= 2 && cross(clean[clean.count-2],clean[clean.count-1],p) == 0 { clean.removeLast() }
                if clean.last != p { clean.append(p) }
            }
            if clean.count > 1, clean.first == clean.last { clean.removeLast() }
            while clean.count >= 3 {
                if cross(clean[clean.count-2],clean.last!,clean[0]) == 0 { clean.removeLast() }
                else if cross(clean.last!,clean[0],clean[1]) == 0 { clean.removeFirst() }
                else { break }
            }
            return clean
        }
        guard !rings.isEmpty, rings.allSatisfy({ $0.count >= 3 }) else { throw SceneTriangulationError.invalidContour }
        for ring in rings {
            guard abs(area(ring)) > 0 else { throw SceneTriangulationError.invalidContour }
        }
        let vertices = rings.flatMap { $0 }
        guard vertices.count < Int(UInt32.max) else { throw SceneTriangulationError.invalidContour }
        let hasContacts = try edgeContacts(rings)
        let ringBounds = rings.map { ring in
            var bounds = SceneBounds.empty
            for point in ring { bounds.include(point) }
            return bounds
        }
        // The outer ring is tested once per hole point and per contact triangle: by y band, not edge by edge (a TI pour's
        // outer ring times its triangles was most of its triangulation).
        let outer = RingIndex(rings[0])
        for h in 1..<rings.count {
            guard rings[h].contains(where: { outer.contains($0) }) else { throw SceneTriangulationError.invalidTopology }
        }
        try forEachOverlappingBounds(Array(ringBounds.dropFirst())) { a,b in
            let h = a+1, other = b+1
            if contains(rings[h][0],in:rings[other]) || contains(rings[other][0],in:rings[h]) { throw SceneTriangulationError.invalidTopology }
        }
        let expected = abs(area(rings[0])) - rings.dropFirst().reduce(0) { $0 + abs(area($1)) }
        guard expected > 0 else { throw SceneTriangulationError.invalidContour }
        let xy = vertices.flatMap { [$0.x,$0.y] }, counts = rings.map { UInt32($0.count) }
        var count = 0
        guard let pointer = swiftium_earcut(xy,counts,rings.count,&count) else { throw SceneTriangulationError.failedCoverage }
        defer { swiftium_earcut_free(pointer) }
        let indices = Array(UnsafeBufferPointer(start:pointer,count:count))
        guard indices.count % 3 == 0, indices.allSatisfy({ Int($0) < vertices.count }) else { throw SceneTriangulationError.failedCoverage }
        var actual = 0.0
        for i in stride(from:0,to:indices.count,by:3) {
            let a = vertices[Int(indices[i])], b = vertices[Int(indices[i+1])], c = vertices[Int(indices[i+2])]
            let triangleArea = abs(cross(a,b,c))/2
            if hasContacts && triangleArea > 0 {
                let center = ScenePoint(x:(a.x+b.x+c.x)/3,y:(a.y+b.y+c.y)/3)
                guard outer.contains(center) else { throw SceneTriangulationError.failedCoverage }
                for h in 1..<rings.count {
                    let bounds = ringBounds[h]
                    if center.x < bounds.minX || center.x > bounds.maxX || center.y < bounds.minY || center.y > bounds.maxY { continue }
                    if contains(center,in:rings[h]) { throw SceneTriangulationError.failedCoverage }
                }
            }
            actual += triangleArea
        }
        guard abs(actual-expected) <= max(0.01,expected*1e-9) else { throw SceneTriangulationError.failedCoverage }
        return SceneMesh(vertices:vertices,indices:indices)
    }
    /// Whether two non-adjacent edges of `rings` meet (boundary contacts are valid); throws `invalidTopology` when two cross
    /// properly. Every pair of edges whose bounding boxes overlap (touching included) is tested. `membershipCap`: most band
    /// entries (default 8 per edge plus 1024), above it one band.
    static func edgeContacts(_ rings: [[ScenePoint]], membershipCap: Int? = nil) throws -> Bool {
        struct Edge { var a,b: ScenePoint; var ring,index,count: Int; var minX,maxX,minY,maxY: Double }
        var edges: [Edge] = []
        for (r,ring) in rings.enumerated() {
            for i in ring.indices {
                let a = ring[i], b = ring[(i+1)%ring.count]
                edges.append(Edge(a:a,b:b,ring:r,index:i,count:ring.count,minX:min(a.x,b.x),maxX:max(a.x,b.x),minY:min(a.y,b.y),maxY:max(a.y,b.y)))
            }
        }
        edges.sort { $0.minX < $1.minX }
        // One sweep per horizontal band (an edge joins every band its y range meets): a pair whose boxes overlap shares the band
        // of a common y, and the outcome (any proper crossing, else any contact) does not depend on the order or on repeats.
        // Too many memberships (long edges across many bands): one band, the single sweep. Raw buffers and `while`: a TI pour's
        // single sweep (a generic `removeAll` closure per edge) was most of its validation in Debug (0.25-0.47 s).
        var hasContacts = false
        try edges.withUnsafeBufferPointer { e in
            var lo = Double.infinity, hi = -Double.infinity, i = 0
            while i < e.count { lo = min(lo,e[i].minY); hi = max(hi,e[i].maxY); i += 1 }
            var bandCount = max(1,min(e.count/8,4096))
            let step = hi > lo ? (hi-lo)/Double(bandCount) : 1
            func band(_ y: Double) -> Int { min(bandCount-1,max(0,Int((y-lo)/step))) }
            var memberships = 0
            i = 0
            while i < e.count { memberships += band(e[i].maxY) - band(e[i].minY) + 1; i += 1 }
            if memberships > (membershipCap ?? 8*e.count + 1024) { bandCount = 1; memberships = e.count }
            // Band members in sweep order, band by band (`start[k]..<start[k+1]`).
            var start = [Int](repeating: 0, count: bandCount+1), members = [Int32](repeating: 0, count: memberships)
            i = 0
            while i < e.count { var k = band(e[i].minY); let last = band(e[i].maxY); while k <= last { start[k+1] += 1; k += 1 }; i += 1 }
            var k = 0
            while k < bandCount { start[k+1] += start[k]; k += 1 }
            var next = start
            i = 0
            while i < e.count { k = band(e[i].minY); let last = band(e[i].maxY); while k <= last { members[next[k]] = Int32(i); next[k] += 1; k += 1 }; i += 1 }
            var active = [Int32](repeating: 0, count: e.count)
            k = 0
            while k < bandCount {
                var count = 0, m = start[k]
                while m < start[k+1] {
                    let i = Int(members[m])
                    // Drops the edges ending left of this one (as the single sweep did) while testing the others against it.
                    var r = 0, w = 0
                    while r < count {
                        let j = Int(active[r]); r += 1
                        if e[j].maxX < e[i].minX { continue }
                        active[w] = Int32(j); w += 1
                        if e[i].ring == e[j].ring && (abs(e[i].index-e[j].index) == 1 || abs(e[i].index-e[j].index) == e[i].count-1) { continue }
                        if e[i].maxY < e[j].minY || e[j].maxY < e[i].minY { continue }
                        let p = e[i].a, q = e[i].b, u = e[j].a, v = e[j].b
                        if intersects(p,q,u,v) {
                            if cross(p,q,u)*cross(p,q,v) < 0 && cross(u,v,p)*cross(u,v,q) < 0 { throw SceneTriangulationError.invalidTopology }
                            hasContacts = true
                        }
                    }
                    active[w] = Int32(i); count = w+1
                    m += 1
                }
                k += 1
            }
        }
        return hasContacts
    }
    /// Broad phase only: touching boxes remain candidates for the unchanged topology predicates.
    static func forEachOverlappingBounds(_ bounds: [SceneBounds], _ visit: (Int,Int) throws -> Void) rethrows {
        let order = bounds.indices.sorted { bounds[$0].minX < bounds[$1].minX }
        var active: [Int] = []
        for i in order {
            let a = bounds[i]
            active.removeAll { bounds[$0].maxX < a.minX }
            for j in active {
                let b = bounds[j]
                if a.maxY >= b.minY && b.maxY >= a.minY { try visit(i,j) }
            }
            active.append(i)
        }
    }
    static func cross(_ a:ScenePoint,_ b:ScenePoint,_ c:ScenePoint) -> Double { (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x) }
    static func area(_ p:[ScenePoint]) -> Double { (1..<p.count-1).reduce(0) { $0 + cross(p[0],p[$1],p[$1+1])/2 } }
    static func intersects(_ a:ScenePoint,_ b:ScenePoint,_ c:ScenePoint,_ d:ScenePoint) -> Bool {
        let x = cross(a,b,c), y = cross(a,b,d), z = cross(c,d,a), w = cross(c,d,b)
        return ((x <= 0 && y >= 0) || (x >= 0 && y <= 0)) && ((z <= 0 && w >= 0) || (z >= 0 && w <= 0))
    }
    static func contains(_ p:ScenePoint,in ring:[ScenePoint]) -> Bool {
        var inside = false
        for i in ring.indices { if crosses(ring[i],ring[(i+1)%ring.count],p) { inside.toggle() } }
        return inside
    }
    /// Whether edge a-b crosses the ray from `p` towards +x (the even-odd toggle of `contains`).
    @inline(__always) static func crosses(_ a:ScenePoint,_ b:ScenePoint,_ p:ScenePoint) -> Bool {
        (a.y > p.y) != (b.y > p.y) && p.x < (b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x
    }

    /// `contains(_:in:)` for many points of one ring: its edges listed per horizontal band, so a point tests only the edges of
    /// its band. Exact: an edge toggling for `p` has min y <= p.y < max y, so it is listed in p.y's band (the band of a y is
    /// monotone in y), and parity does not depend on the order.
    struct RingIndex {
        let ring: [ScenePoint], minY: Double, maxY: Double, step: Double
        var bands: [[Int32]] = []
        /// `membershipCap`: most band entries kept (default 8 per edge plus 1024); above it `bands` stays empty and `contains` scans every edge.
        init(_ ring: [ScenePoint], membershipCap: Int? = nil) {
            self.ring = ring
            var lo = Double.infinity, hi = -Double.infinity
            for p in ring { lo = min(lo,p.y); hi = max(hi,p.y) }
            minY = lo; maxY = hi
            let count = max(1,min(ring.count/4,4096))
            step = hi > lo ? (hi-lo)/Double(count) : 1
            bands = Array(repeating: [], count: count)
            var memberships = 0
            for i in ring.indices {
                let a = ring[i].y, b = ring[(i+1)%ring.count].y
                memberships += band(max(a,b)) - band(min(a,b)) + 1
            }
            guard memberships <= (membershipCap ?? 8*ring.count + 1024) else { bands = []; return }
            for i in ring.indices {
                let a = ring[i].y, b = ring[(i+1)%ring.count].y
                for k in band(min(a,b))...band(max(a,b)) { bands[k].append(Int32(i)) }
            }
        }
        func band(_ y: Double) -> Int { min(bands.count-1,max(0,Int((y-minY)/step))) }
        func contains(_ p: ScenePoint) -> Bool {
            if bands.isEmpty { return SceneTriangulation.contains(p, in: ring) }
            // Outside [minY, maxY) no edge has an end above p.y and one at or below it.
            guard p.y >= minY, p.y < maxY else { return false }
            var inside = false
            for i in bands[band(p.y)] {
                let i = Int(i)
                if crosses(ring[i],ring[(i+1)%ring.count],p) { inside.toggle() }
            }
            return inside
        }
    }

    /// Triangulates polygons with holes. Earcut bridges every hole to the outer ring (quadratic), so polygons with many holes,
    /// or that fail, are halved along their longer side (exact integer intersections) until they pass; a piece that never does is dropped.
    static func fill(_ polygons: [[[ScenePoint]]], failed: inout Int, workLimit: Int? = nil) -> SceneMesh {
        var vertices: [ScenePoint] = [], indices: [UInt32] = []
        var remaining = workLimit ?? .max
        func add(_ polygon: [[ScenePoint]], depth: Int) {
            if workLimit != nil {
                let cost = polygon.reduce(0) { $0 + $1.count }
                guard !Task.isCancelled, cost == 0 || cost <= remaining / cost else { failed += 1; return }
                remaining -= cost * cost
            }
            if polygon.count <= 48, let mesh = try? SceneTriangulation.triangulate(polygon) {
                if workLimit != nil {
                    guard mesh.vertices.count + mesh.indices.count <= remaining else { failed += 1; return }
                    remaining -= mesh.vertices.count + mesh.indices.count
                }
                let base = UInt32(vertices.count)
                vertices += mesh.vertices; indices += mesh.indices.map { $0 + base }
                return
            }
            let b = ringBounds(polygon[0])
            guard depth < 16, b.width >= 2 || b.height >= 2 else { failed += 1; return }
            let wide = b.width >= b.height, cut = ((wide ? b.minX + b.maxX : b.minY + b.maxY) / 2).rounded()
            for half in [wide ? SceneBounds(minX: b.minX - 1, minY: b.minY - 1, maxX: cut, maxY: b.maxY + 1) : SceneBounds(minX: b.minX - 1, minY: b.minY - 1, maxX: b.maxX + 1, maxY: cut),
                         wide ? SceneBounds(minX: cut, minY: b.minY - 1, maxX: b.maxX + 1, maxY: b.maxY + 1) : SceneBounds(minX: b.minX - 1, minY: cut, maxX: b.maxX + 1, maxY: b.maxY + 1)] {
                if workLimit != nil {
                    let cost = polygon.reduce(0) { $0 + $1.count }
                    guard !Task.isCancelled, cost == 0 || cost <= remaining / cost else { failed += 1; continue }
                    remaining -= cost * cost
                }
                let rect = [ScenePoint(x: half.minX.rounded(.down), y: half.minY.rounded(.down)), .init(x: half.maxX.rounded(.up), y: half.minY.rounded(.down)),
                            .init(x: half.maxX.rounded(.up), y: half.maxY.rounded(.up)), .init(x: half.minX.rounded(.down), y: half.maxY.rounded(.up))]
                guard let pieces = PolygonBoolean.run(.intersection, PolygonBoolean.wound(polygon), [rect]) else { failed += 1; continue }
                if workLimit != nil {
                    let cost = pieces.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
                    guard !Task.isCancelled, cost <= remaining else { failed += 1; continue }
                    remaining -= cost
                }
                for piece in pieces { add(piece, depth: depth + 1) }
            }
        }
        for polygon in polygons where polygon.first.map({ $0.count >= 3 }) ?? false { add(polygon, depth: 0) }
        return SceneMesh(vertices: vertices, indices: indices)
    }
    static func ringBounds(_ ring: [ScenePoint]) -> SceneBounds { var b = SceneBounds.empty; for p in ring { b.include(p) }; return b }
}
