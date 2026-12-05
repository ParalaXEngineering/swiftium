import Foundation
import Testing
import SwiftiumModel
@testable import SwiftiumDerived

@Test func manufacturingUnusedLandsRequireLocalSameNetCopper() {
    var board = Board()
    let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,mid,bottom].enumerated() { _ = board.layers.append(.init(layer:l,name:"L\(i)",stackPosition:i)) }
    let net = board.nets.append(.init(name:"GND")), other = board.nets.append(.init(name:"VCC"))
    for x: Int64 in [0,10000,20000,30000] {
        _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:net),x:x,y:0,diameter:2000,holeSize:1000,startLayer:top,endLayer:bottom))
    }
    _ = board.tracks.append(.init(header:.init(layer:mid,net:net),startX:0,startY:0,endX:4000,endY:0,width:500))
    _ = board.tracks.append(.init(header:.init(layer:mid,net:other),startX:10000,startY:0,endX:14000,endY:0,width:500))
    // A tiny route entirely inside the drill void is not a land connection.
    _ = board.tracks.append(.init(header:.init(layer:mid,net:net),startX:20000,startY:0,endX:20100,endY:0,width:100))
    _ = board.tracks.append(.init(header:.init(layer:mid,flags:0x020C,net:net),startX:30000,startY:0,endX:34000,endY:0,width:500))
    let preview = PCBScene(board), artwork = PCBScene(board,includeUnconnectedMidLayerPads:false)
    #expect(preview.objects.filter { $0.identity.kind == .vias }.count == 12)
    #expect(artwork.objects.filter { $0.identity.kind == .vias && $0.layer == mid }.map { $0.identity.pcb!.slot } == [0])
    #expect(artwork.objects.filter { $0.identity.kind == .vias && !($0.layer == mid) }.count == 8)
}

@Test func manufacturingCopperContactRespectsPolygonHolesAndBoundaries() throws {
    let layer = PcbLayer(0x01000002)
    func box(_ x:Double,_ y:Double,_ width:Double,_ height:Double) -> [ScenePoint] {
        [.init(x:x,y:y),.init(x:x+width,y:y),.init(x:x+width,y:y+height),.init(x:x,y:y+height)]
    }
    func shape(_ geometry:SceneGeometry) throws -> PCBManufacturingConnectivity.Shape {
        try #require(PCBManufacturingConnectivity.shape(.init(identity:.init(.pads,0),layer:layer,geometry:geometry)))
    }
    let region = try shape(.polygon(contours:[box(-10000,-10000,20000,20000),box(-2000,-2000,4000,4000)],mesh:.init(vertices:[],indices:[])))
    let inVoid = try shape(.pad(center:.init(x:0,y:0),size:.init(x:1000,y:1000),rotation:0,shape:2,cornerRadius:0))
    let crossed = try shape(.pad(center:.init(x:2000,y:0),size:.init(x:1000,y:1000),rotation:45,shape:2,cornerRadius:0))
    #expect(PCBManufacturingConnectivity.touches(inVoid,region) == false)
    #expect(PCBManufacturingConnectivity.touches(crossed,region) == true)
    let tangent = try shape(.pad(center:.init(x:1000,y:0),size:.init(x:1000,y:1000),rotation:0,shape:2,cornerRadius:0))
    #expect(PCBManufacturingConnectivity.touches(inVoid,tangent) == true)
    let separated = try shape(.pad(center:.init(x:1001,y:0),size:.init(x:1000,y:1000),rotation:0,shape:2,cornerRadius:0))
    #expect(PCBManufacturingConnectivity.touches(inVoid,separated) == false)
}

@Test func manufacturingUnknownContactIsRetainedAndReported() {
    let d = DocumentID(), net = NetID(d,0), mid = PcbLayer(0x01000002)
    let land = PCBSceneObject(identity:.init(.vias,0),layer:mid,net:net,geometry:.pad(center:.init(x:0,y:0),size:.init(x:1000,y:1000),rotation:0,shape:1,cornerRadius:0))
    let arc = PCBSceneObject(identity:.init(.arcs,0),layer:mid,net:net,geometry:.arc(center:.init(x:0,y:0),radius:500,startAngle:0,endAngle:360,width:100))
    var issues: [SceneIssue] = []
    #expect(PCBManufacturingConnectivity.excludingUnusedLands([land,arc],issues:&issues).count == 2)
    #expect(issues.count == 1)
}

@Test func manufacturingSavedPourInheritsItsPolygonNet() {
    var board = Board()
    let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,mid,bottom].enumerated() { _ = board.layers.append(.init(layer:l,name:"L\(i)",stackPosition:i)) }
    let net = board.nets.append(.init(name:"GND"))
    let points = [ShapeVertex(x:0,y:-10000),.init(x:10000,y:-10000),.init(x:10000,y:10000),.init(x:0,y:10000)]
    let outline = board.shapeOutlines.append(points)
    let polygon = board.polygons.append(.init(layer:mid,net:net,name:"GND",isSplitPlane:false,hatchStyle:"Solid",trackWidth:0,shelved:false,outline:outline))
    let contours = board.contours.append(outline:points.map { .init(x:$0.x,y:$0.y) })
    _ = board.regions.append(.init(header:.init(layer:mid,polygon:polygon),kind:0,contours:contours))
    _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:net),x:0,y:0,diameter:2000,holeSize:1000,startLayer:top,endLayer:bottom))
    let scene = PCBScene(board,includeUnconnectedMidLayerPads:false)
    #expect(scene.objects.filter { $0.layer == mid && $0.identity.kind == .vias }.count == 1)
    #expect(scene.objects.first { $0.identity.kind == .regions }?.net == net)
}

/// The edge prefilter in `touches` (edges outside the other ring's bounds plus tolerance skipped) answers exactly as the plain
/// all-edges-against-all-edges test did, on seeded jagged pours, holes, pads and tracks near, on and across their edges.
@Test func manufacturingContactEdgePrefilterMatchesAllEdges() throws {
    typealias C = PCBManufacturingConnectivity
    func reference(_ a: C.Shape, _ b: C.Shape) -> Bool? {
        func inside(_ p: ScenePoint, _ shape: C.Shape) -> Bool {
            var result = false
            for ring in shape.rings where SceneTriangulation.contains(p, in: ring) { result.toggle() }
            return result
        }
        if a.rings.contains(where: { inside($0[0], b) }) || b.rings.contains(where: { inside($0[0], a) }) { return true }
        let tolerance = a.error + b.error
        var near = false
        for ar in a.rings { for i in ar.indices {
            let p = ar[i], q = ar[(i + 1) % ar.count]
            for br in b.rings { for j in br.indices {
                let r = br[j], s = br[(j + 1) % br.count]
                if max(p.x, q.x) >= min(r.x, s.x), max(r.x, s.x) >= min(p.x, q.x), max(p.y, q.y) >= min(r.y, s.y), max(r.y, s.y) >= min(p.y, q.y),
                   SceneTriangulation.intersects(p, q, r, s) { return true }
                if min(C.distance(p, r, s), C.distance(q, r, s), C.distance(r, p, q), C.distance(s, p, q)) <= tolerance { near = true }
            } }
        } }
        return near ? nil : false
    }
    var random = SplitMix64(state: 0x5EED)
    func jagged(_ cx: Double, _ cy: Double, _ radius: Double, _ count: Int) -> [ScenePoint] {
        (0..<count).map { k in
            let t = Double(k) / Double(count) * 2 * .pi, r = radius * Double.random(in: 0.6...1, using: &random)
            return ScenePoint(x: (cx + r * cos(t)).rounded(), y: (cy + r * sin(t)).rounded())
        }
    }
    func shape(_ geometry: SceneGeometry) throws -> C.Shape {
        try #require(C.shape(.init(identity: .init(.pads, 0), layer: PcbLayer(0x0100_0001), geometry: geometry)))
    }
    var answers: [Bool?: Int] = [:]
    for _ in 0..<60 {
        let pour = try shape(.polygon(contours: [jagged(0, 0, 50_000, 400), jagged(Double.random(in: -5_000...5_000, using: &random), 0, 15_000, 120)],
                                      mesh: .init(vertices: [], indices: [])))
        for _ in 0..<40 {
            let x = Double.random(in: -60_000...60_000, using: &random).rounded(), y = Double.random(in: -60_000...60_000, using: &random).rounded()
            let other: C.Shape
            switch Int.random(in: 0..<3, using: &random) {
            case 0: other = try shape(.pad(center: .init(x: x, y: y), size: .init(x: 3_000, y: 2_000), rotation: Double.random(in: 0..<90, using: &random), shape: 1, cornerRadius: 0))
            case 1: other = try shape(.pad(center: .init(x: x, y: y), size: .init(x: 2_500, y: 2_500), rotation: 0, shape: 2, cornerRadius: 0))
            default: other = try shape(.track(start: .init(x: x, y: y), end: .init(x: x + 20_000, y: y - 7_000), width: 600))
            }
            let expected = reference(other, pour)
            #expect(C.touches(other, pour) == expected && C.touches(pour, other) == reference(pour, other))
            answers[expected, default: 0] += 1
        }
    }
    // The samples cover all three answers.
    #expect(answers.count == 3)
}
