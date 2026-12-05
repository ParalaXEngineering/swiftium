import Foundation
import SwiftiumGeometry
import SwiftiumModel

/// Output-job land removal uses local copper contact, never ratsnest lines or a shared net alone.
enum PCBManufacturingConnectivity {
    struct Shape {
        /// Filled rings, even-odd; `kernel` follows every change (`PCBCopperConnectivity.merged` appends glyph rings).
        var rings: [[ScenePoint]] { didSet { kernel = Self.kernel(rings, error) } }
        var error: Double { didSet { kernel = Self.kernel(rings, error) } }
        var ringBounds: [SceneBounds]
        var bounds: SceneBounds
        /// The rings in whole ticks for the kernel, with `error` plus one tick when a coordinate was rounded; flattened and indexed
        /// once, not on every `touches`.
        private(set) var kernel: Prepared

        init(rings: [[ScenePoint]], error: Double, ringBounds: [SceneBounds], bounds: SceneBounds) {
            self.rings = rings; self.error = error; self.ringBounds = ringBounds; self.bounds = bounds
            kernel = Self.kernel(rings, error)
        }

        static func kernel(_ rings: [[ScenePoint]], _ error: Double) -> Prepared {
            var rounded = false
            func tick(_ v: Double) -> Int64 {
                let r = v.rounded()
                if r != v { rounded = true }
                return Int64(exactly: r) ?? (v > 0 ? 1 << 62 : -(1 << 62))  // beyond Int64: the kernel answers `.uncertain`
            }
            let ticks = rings.map { $0.map { P64(tick($0.x), tick($0.y)) } }
            return Prepared(.init(.polygon(rings: ticks, nonZero: false), error: Int64(error.rounded(.up)) + (rounded ? 1 : 0)))
        }
    }

    static func excludingUnusedLands(_ objects: [PCBSceneObject], issues: inout [SceneIssue]) -> [PCBSceneObject] {
        let indices = objects.indices.filter { (0x01000002...0x0100001F).contains(objects[$0].layer.rawValue) }
        let byLayer = Dictionary(grouping:indices,by:{ objects[$0].layer })
        var shapes: [Int:Shape] = [:], bounds: [Int:SceneBounds] = [:]
        for i in indices {
            var box = SceneBounds.empty
            for p in objects[i].geometry.boundsCorners { box.include(p) }
            bounds[i] = box
            shapes[i] = shape(objects[i])
        }
        var removed = Set<Int>(), uncertain = false
        for i in indices where objects[i].identity.kind == .pads || objects[i].identity.kind == .vias {
            let land = objects[i]
            // Unassigned copper cannot establish an electrical connection.
            guard let net = land.net else { removed.insert(i); continue }
            guard let a = shapes[i] else { uncertain = true; continue }
            // A definite contact anywhere decides; an undecidable candidate only matters when none is found.
            var connected = false, maybe = false
            for j in byLayer[land.layer] ?? [] where i != j && objects[j].net == net {
                guard overlaps(bounds[i]!,bounds[j]!) else { continue }
                guard let b = shapes[j] else { maybe = true; continue }
                if let contact = touches(a,b) { if contact { connected = true; break } } else { maybe = true }
            }
            if !connected { if maybe { uncertain = true } else { removed.insert(i) } }
        }
        if uncertain { issues.append(.init(message:"Manufacturing land removal retained uncertain contacts: unsupported geometry or curved boundary within 0.508 micrometres.")) }
        return objects.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
    }

    static func overlaps(_ a:SceneBounds,_ b:SceneBounds) -> Bool {
        a.minX <= b.maxX && b.minX <= a.maxX && a.minY <= b.maxY && b.minY <= a.maxY
    }

    static func shape(_ object: PCBSceneObject) -> Shape? {
        var rings: [[ScenePoint]], error = 0.0
        switch object.geometry {
        case let .polygon(contours,_): rings = contours
        case let .pad(center,size,angle,kind,radius):
            guard let ring = pad(center,size,angle,kind,radius) else { return nil }
            rings = [ring]; if kind == 1 || kind == 9 { error = 100 }
        case let .track(a,b,width):
            let center = ScenePoint(x:(a.x+b.x)/2,y:(a.y+b.y)/2)
            guard let ring = pad(center,.init(x:hypot(b.x-a.x,b.y-a.y)+width,y:width),atan2(b.y-a.y,b.x-a.x)*180 / .pi,1,0) else { return nil }
            rings = [ring]; error = 100
        case .arc, .text, .image: return nil
        }
        for hole in object.holes {
            guard [0,1,2].contains(hole.shape) else { return nil }
            guard let ring = pad(hole.center,hole.size,hole.rotation,hole.shape == 1 ? 2 : 1,0) else { return nil }
            rings.append(ring); if hole.shape != 1 { error = 100 }
        }
        guard rings.allSatisfy({ $0.count >= 3 }) else { return nil }
        var bounds = SceneBounds.empty
        for p in object.geometry.boundsCorners { bounds.include(p) }
        let ringBounds = rings.map { ring in
            var box = SceneBounds.empty; for point in ring { box.include(point) }; return box
        }
        return Shape(rings:rings,error:error,ringBounds:ringBounds,bounds:bounds)
    }

    static func pad(_ center:ScenePoint,_ size:ScenePoint,_ angle:Double,_ kind:UInt8,_ radius:Double) -> [ScenePoint]? {
        guard size.x > 0,size.y > 0,[1,2,3,9].contains(kind) else { return nil }
        let x = size.x/2, y = size.y/2
        var points: [ScenePoint] = []
        if kind == 3 {
            let cut = min(size.x,size.y)/4
            points = [.init(x:-x+cut,y:-y),.init(x:x-cut,y:-y),.init(x:x,y:-y+cut),.init(x:x,y:y-cut),.init(x:x-cut,y:y),.init(x:-x+cut,y:y),.init(x:-x,y:y-cut),.init(x:-x,y:-y+cut)]
        } else {
            let r = kind == 1 ? min(x,y) : kind == 9 ? max(0,min(radius,min(x,y))) : 0
            let count = r == 0 ? 1 : max(1,Int(ceil((.pi/2) / (2*acos(max(-1,1-min(100,r)/r))))))
            guard count <= 4096 else { return nil }
            for (cx,cy,start) in [(x-r,y-r,0.0),(-x+r,y-r,90.0),(-x+r,-y+r,180.0),(x-r,-y+r,270.0)] {
                for i in 0...count {
                    let t = (start + 90*Double(i)/Double(count)) * .pi/180
                    let p = ScenePoint(x:cx+r*cos(t),y:cy+r*sin(t))
                    if points.last != p { points.append(p) }
                }
            }
        }
        let a = angle * .pi/180
        return points.map { .init(x:center.x+$0.x*cos(a)-$0.y*sin(a),y:center.y+$0.x*sin(a)+$0.y*cos(a)) }
    }

    /// nil is a bounded uncertain contact, retained rather than silently disconnecting a land. The kernel decides exactly outside
    /// the chord and rounding band of the two shapes; inside it the Double test keeps today's answer.
    static func touches(_ a:Shape,_ b:Shape) -> Bool? {
        switch relation(a.kernel, b.kernel, need: 0) {
        case .overlap: return true
        case .clear: return false
        case .closer, .uncertain: return approximateTouches(a, b)
        }
    }

    /// ponytail: today's Double test, kept for the pairs inside the kernel's band (a chord polygon crossing or touching another
    /// contour decides there as before, within `error` of a contact it answers nil).
    static func approximateTouches(_ a:Shape,_ b:Shape) -> Bool? {
        func inside(_ p:ScenePoint,_ shape:Shape) -> Bool {
            var result = false
            for (ring,box) in zip(shape.rings,shape.ringBounds) where p.x >= box.minX && p.x <= box.maxX && p.y >= box.minY && p.y <= box.maxY {
                if SceneTriangulation.contains(p,in:ring) { result.toggle() }
            }
            return result
        }
        if a.rings.contains(where:{ inside($0[0],b) }) || b.rings.contains(where:{ inside($0[0],a) }) { return true }
        let tolerance = a.error+b.error
        var near = false
        // Only edges within the other ring's bounds plus the tolerance can pass the per-pair test below (the other ring's edges
        // lie inside its bounds), so each side keeps those first: a pour's edges against a pad are a handful, not all of them.
        func edges(_ ring:[ScenePoint],near box:SceneBounds) -> [(ScenePoint,ScenePoint)] {
            ring.indices.compactMap { i in
                let p = ring[i], q = ring[(i+1)%ring.count]
                return max(p.x,q.x)+tolerance < box.minX || box.maxX+tolerance < min(p.x,q.x) || max(p.y,q.y)+tolerance < box.minY || box.maxY+tolerance < min(p.y,q.y) ? nil : (p,q)
            }
        }
        for (ar,abox) in zip(a.rings,a.ringBounds) { for (br,bbox) in zip(b.rings,b.ringBounds) {
            if abox.maxX+tolerance < bbox.minX || bbox.maxX+tolerance < abox.minX || abox.maxY+tolerance < bbox.minY || bbox.maxY+tolerance < abox.minY { continue }
            let bEdges = edges(br,near:abox)
            guard !bEdges.isEmpty else { continue }
            for (p,q) in edges(ar,near:bbox) { for (r,s) in bEdges {
                if max(p.x,q.x)+tolerance < min(r.x,s.x) || max(r.x,s.x)+tolerance < min(p.x,q.x) || max(p.y,q.y)+tolerance < min(r.y,s.y) || max(r.y,s.y)+tolerance < min(p.y,q.y) { continue }
                if max(p.x,q.x) >= min(r.x,s.x), max(r.x,s.x) >= min(p.x,q.x), max(p.y,q.y) >= min(r.y,s.y), max(r.y,s.y) >= min(p.y,q.y), SceneTriangulation.intersects(p,q,r,s) { return true }
                if min(distance(p,r,s),distance(q,r,s),distance(r,p,q),distance(s,p,q)) <= tolerance { near = true }
            } }
        } }
        return near ? nil : false
    }

    static func distance(_ p:ScenePoint,_ a:ScenePoint,_ b:ScenePoint) -> Double {
        let dx = b.x-a.x, dy = b.y-a.y, length = dx*dx+dy*dy
        let t = length == 0 ? 0 : max(0,min(1,((p.x-a.x)*dx+(p.y-a.y)*dy)/length))
        return hypot(p.x-a.x-t*dx,p.y-a.y-t*dy)
    }
}
