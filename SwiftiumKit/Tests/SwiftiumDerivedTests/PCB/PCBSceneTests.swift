import Testing
import SwiftiumModel
@testable import SwiftiumDerived

@Test func sceneRetainsNativeDrillPlotterTextWithoutSuppressingMissingParameterIssues() {
    var board = Board()
    let values = ["= Calculated from tool start centre position to tool end centre position.", ".LEGEND", ".Project_Title"]
    for value in values {
        _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x0103000E)), x: 0, y: 0,
            height: 100_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: value))
    }
    let scene = PCBScene(board)
    #expect(values.allSatisfy { plotsText(scene, board, $0) })
    let failures = scene.issues.filter { $0.message.hasPrefix("Special string unresolved:") }
    #expect(failures.count == 1)
    #expect(failures.first?.object?.pcb == PrimitiveRef(.texts, 2))
}

@Test func negativePlaneSceneUsesInnermostStrictSplitElseTheLaterSavedSplit() throws {
    var board = Board()
    let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010002), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,plane,bottom].enumerated() { _ = board.layers.append(.init(layer:l,name:"L\(i)",stackPosition:i)) }
    let analog = board.nets.append(.init(name:"P1.8VA")), digital = board.nets.append(.init(name:"P1.8VD")), power = board.nets.append(.init(name:"P3.3V"))
    // FEDP saves the innermost polygon first. Neither file order nor matching any containing net decides ownership.
    for (net,half) in [(analog,Int64(200_000)),(digital,500_000),(power,1_000_000)] {
        let outline = board.shapeOutlines.append([.init(x:-half,y:-half),.init(x:half,y:-half),.init(x:half,y:half),.init(x:-half,y:half)])
        _ = board.polygons.append(.init(layer:plane,net:net,name:"",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:outline))
    }
    board.planeRules = [.init(style:"Direct"),.init(isClearance:true,clearance:100_000)]
    for (net,x) in [(analog,Int64(0)),(digital,0),(power,0),(digital,300_000),(power,300_000),(power,700_000)] {
        _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:net),x:x,y:0,diameter:150_000,holeSize:50_000,startLayer:top,endLayer:bottom))
    }
    func artwork(_ board:Board) -> PCBScene { PCBScene(board,negativePlaneArtwork:true) }
    let scene = artwork(board), objects = scene.objects.filter { $0.layer == plane }
    #expect(!scene.issues.contains { $0.message.hasPrefix("Plane ") })
    #expect(objects.map(\.identity.pcb) == [PrimitiveRef(.vias,1),PrimitiveRef(.vias,2),PrimitiveRef(.vias,4)])
    for object in objects {
        guard case let .pad(_,size,_,_,_) = object.geometry else { Issue.record("missing plane clearance"); continue }
        #expect(size.x == 250_000 && size.y == 250_000)
    }
    // Partial overlaps, coincident and touching splits: the later saved split (P3.3V) owns the centre, even if smaller.
    let ambiguousOutlines: [[ShapeVertex]] = [
        [.init(x:-100_000,y:-100_000),.init(x:300_000,y:-100_000),.init(x:300_000,y:100_000),.init(x:-100_000,y:100_000)],
        [.init(x:-200_000,y:-200_000),.init(x:200_000,y:-200_000),.init(x:200_000,y:200_000),.init(x:-200_000,y:200_000)],
        [.init(x:-100_000,y:-100_000),.init(x:200_000,y:-100_000),.init(x:200_000,y:100_000),.init(x:-100_000,y:100_000)]
    ]
    for points in ambiguousOutlines {
        var ambiguous = board
        let outline = ambiguous.shapeOutlines.append(points)
        _ = ambiguous.polygons.append(.init(layer:plane,net:power,name:"",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:outline))
        let refs = artwork(ambiguous).objects.filter { $0.layer == plane }.map(\.identity.pcb)
        #expect(refs.contains(PrimitiveRef(.vias,0)) && !refs.contains(PrimitiveRef(.vias,2)))
    }
    // Outside every split: cleared.
    _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:analog),x:2_000_000,y:0,diameter:150_000,holeSize:50_000,startLayer:top,endLayer:bottom))
    #expect(artwork(board).objects.contains { $0.layer == plane && $0.identity.pcb == PrimitiveRef(.vias,6) })
}

@Test func earcutConcaveAndHoleCoverage() throws {
    func p(_ x:Double,_ y:Double) -> ScenePoint { .init(x:x,y:y) }
    let rings = [[p(0,0),p(20,0),p(20,20),p(10,15),p(0,20)], [p(2,2),p(2,4),p(4,4),p(4,2)]]
    let mesh = try SceneTriangulation.triangulate(rings)
    var area = 0.0
    for i in stride(from:0,to:mesh.indices.count,by:3) {
        area += abs(SceneTriangulation.cross(mesh.vertices[Int(mesh.indices[i])],mesh.vertices[Int(mesh.indices[i+1])],mesh.vertices[Int(mesh.indices[i+2])]))/2
    }
    #expect(abs(area - 346) < 0.0001)
}
@Test func earcutRejectsCrossedAndNestedRings() {
    func p(_ x:Double,_ y:Double) -> ScenePoint { .init(x:x,y:y) }
    let outer = [p(0,0),p(20,0),p(20,20),p(0,20)]
    #expect(throws: SceneTriangulationError.self) { try SceneTriangulation.triangulate([[p(0,0),p(20,20),p(20,0),p(0,20)]]) }
    #expect(throws: SceneTriangulationError.self) { try SceneTriangulation.triangulate([outer,[p(2,2),p(8,2),p(8,8),p(2,8)],[p(3,3),p(4,3),p(4,4),p(3,4)]]) }
}
@Test func sceneDeduplicatesRegionsAndExpandsViaSpan() {
    var board = Board()
    let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,mid,bottom].enumerated() { _ = board.layers.append(BoardLayer(layer:l,name:"L\(i)",stackPosition:i)) }
    _ = board.vias.append(Via(header:.init(layer:PcbLayer(0x0103000F)),x:0,y:0,diameter:10,holeSize:4,startLayer:top,endLayer:mid))
    let points = [ContourPoint(x:0,y:0),.init(x:20,y:0),.init(x:20,y:20),.init(x:0,y:20)]
    let range = board.contours.append(outline:points)
    let shape = board.shapeOutlines.append(points.map { ShapeVertex(x:$0.x.whole,y:$0.y.whole) })
    _ = board.regions.append(Region(header:.init(layer:top),kind:0,contours:range))
    _ = board.shapeBasedRegions.append(ShapeBasedRegion(header:.init(layer:top),kind:0,outline:shape,holes:range.upperBound..<range.upperBound))
    let scene = PCBScene(board)
    #expect(scene.objects.filter { $0.identity.kind == .vias }.count == 2)
    #expect(!scene.objects.contains { $0.layer == bottom })
    #expect(scene.objects.filter { $0.identity.kind == .regions || $0.identity.kind == .shapeBasedRegions }.count == 1)
    #expect(scene.objects.filter { $0.identity.kind == .vias }.allSatisfy { $0.holes.count == 1 })
}
@Test func sceneArcBoundsAndFit() {
    var board = Board()
    _ = board.arcs.append(Arc(header:.init(layer:PcbLayer(1)),centerX:0,centerY:0,radius:100,startAngle:0,endAngle:90,width:10))
    let scene = PCBScene(board)
    #expect(abs(scene.bounds.minX + 5) < 1e-10)
    #expect(abs(scene.bounds.maxY - 105) < 1e-10)
    var view = PCBViewState()
    view.fit(scene.bounds,width:100,height:100)
    #expect(abs(view.ticksPerPixel - 1.21) < 1e-10)
}
@Test func sceneBoundsExcludeRejectedGeometry() {
    var board = Board()
    let header = PrimitiveHeader(layer:PcbLayer(1))
    _ = board.tracks.append(Track(header:header,startX:10,startY:20,endX:30,endY:40,width:4))
    _ = board.tracks.append(Track(header:header,startX:Int64.max,startY:0,endX:Int64.max,endY:10,width:4))
    let scene = PCBScene(board)
    #expect(scene.objects.count == 1)
    #expect(scene.bounds == .init(minX:8,minY:18,maxX:32,maxY:42))
    #expect(scene.issues.contains { $0.message.hasPrefix("Geometry outside finite supported coordinate range") })
    #expect(PCBScene(Board()).bounds.isEmpty)
}

import AltiumFormats
import SwiftiumTestSupport

@Test(.serialized, arguments: Reference.all)
func sceneCorpus(_ reference: Reference) async throws {
    let document = try await PcbDocument(contentsOf: Corpus.file(reference))
    let scene = PCBScene(document.board)
    #expect(!scene.objects.isEmpty)
    #expect(!scene.bounds.isEmpty)
    #expect(scene.bounds.minX.isFinite && scene.bounds.maxX.isFinite)
    let rejected = scene.issues.filter { $0.message.hasPrefix("Contour rejected") }
    print("SCENE \(reference.id): objects=\(scene.objects.count) issues=\(scene.issues.count) rejected=\(rejected.count)")
    for issue in rejected.prefix(3) { print("SCENE \(reference.id): \(issue.object?.description ?? "") \(issue.message)") }
    #expect(rejected.isEmpty)
}

@Test func sceneCameraRoundTripsAndZoomAnchors() {
    var view = PCBViewState(center:.init(x:400,y:600),ticksPerPixel:2,flipped:true)
    let pixel = ScenePoint(x:20,y:30)
    let world = view.worldPoint(at:pixel,width:500,height:300)
    #expect(view.screenPoint(at:world,width:500,height:300) == pixel)
    view.zoom(factor:4,at:pixel,width:500,height:300)
    #expect(view.worldPoint(at:pixel,width:500,height:300) == world)
    let before = view
    view.zoom(factor:.nan,at:pixel,width:500,height:300)
    #expect(view.ticksPerPixel == before.ticksPerPixel)
}

import Foundation
@Test func sceneEntireBinaryCorpus() async throws {
    guard ProcessInfo.processInfo.environment["SWIFTIUM_SCENE_FULL_CORPUS"] == "1" else { try Test.cancel("Full scene corpus scan is opt-in; set SWIFTIUM_SCENE_FULL_CORPUS=1") }
    let files = sceneCorpusFiles()
    var count = 0, rejected = 0, meshes = 0, objects = 0, approximations = 0, coverageFallbacks = 0
    var rejectionReasons: [String:Int] = [:]
    for url in files where url.pathExtension.lowercased() == "pcbdoc" {
        let data = try Data(contentsOf:url)
        guard data.starts(with:[0xD0,0xCF,0x11,0xE0]) else { continue }
        let document = try await PcbDocument(data:data)
        let scene = PCBScene(document.board)
        let failures = scene.issues.filter { $0.message.hasPrefix("Contour rejected") }
        count += 1; rejected += failures.count; objects += scene.objects.count
        approximations += scene.issues.filter { $0.message.hasPrefix("Approximation:") }.count
        for failure in failures { rejectionReasons[failure.message,default:0] += 1 }
        meshes += scene.objects.filter { if case let .polygon(_,mesh) = $0.geometry { !mesh.isCoverageFallback } else { false } }.count
        coverageFallbacks += scene.objects.filter { if case let .polygon(_,mesh) = $0.geometry { mesh.isCoverageFallback } else { false } }.count
        print("FULLSCENE \(url.lastPathComponent): objects=\(scene.objects.count) rejected=\(failures.count)")
        #expect(failures.isEmpty, "No saved contour may disappear: \(url.lastPathComponent)")
        #expect(scene.bounds.isEmpty || (scene.bounds.minX.isFinite && scene.bounds.maxX.isFinite))
    }
    print("FULLSCENE TOTAL boards=\(count) objects=\(objects) meshes=\(meshes) rejected=\(rejected) coverageFallbacks=\(coverageFallbacks) approximations=\(approximations)")
    print("FULLSCENE REASONS \(rejectionReasons)")
    #expect(count > 0)
}

private func sceneCorpusFiles() -> [URL] {
    Corpus.files()
}

@Test func earcutAcceptsVertexContactsAndZeroAreaSpikes() throws {
    func p(_ x:Double,_ y:Double) -> ScenePoint { .init(x:x,y:y) }
    let cases: [([[ScenePoint]],Double)] = [
        ([[p(0,0),p(10,0),p(10,10),p(0,10),p(0,0),p(-10,0),p(-10,-10),p(0,-10)]],200),
        ([[p(0,0),p(10,0),p(10,10),p(5,10),p(5,15),p(5,10),p(0,10)]],100),
        ([[p(0,0),p(20,0),p(20,20),p(0,20)],[p(0,0),p(4,2),p(2,4)]],394),
        ([[p(0,0),p(20,0),p(20,20),p(0,20)],[p(0,2),p(2,2),p(2,4),p(0,4)]],396),
        ([[p(0,0),p(20,0),p(20,20),p(0,20)],[p(0,10),p(4,8),p(4,12)]],392)
    ]
    for (rings,expected) in cases {
        let mesh = try SceneTriangulation.triangulate(rings)
        let actual = stride(from:0,to:mesh.indices.count,by:3).reduce(0.0) { sum,i in
            sum + abs(SceneTriangulation.cross(mesh.vertices[Int(mesh.indices[i])],mesh.vertices[Int(mesh.indices[i+1])],mesh.vertices[Int(mesh.indices[i+2])]))/2
        }
        #expect(abs(actual-expected) < 1e-8)
        // Independent grid sampling catches duplicate coverage and filled holes.
        for x in -20..<40 { for y in -20..<40 {
            let point = p(Double(x)/2+0.123,Double(y)/2+0.217)
            let covered = stride(from:0,to:mesh.indices.count,by:3).filter { i in
                let a = mesh.vertices[Int(mesh.indices[i])], b = mesh.vertices[Int(mesh.indices[i+1])], c = mesh.vertices[Int(mesh.indices[i+2])]
                let signs = [SceneTriangulation.cross(a,b,point),SceneTriangulation.cross(b,c,point),SceneTriangulation.cross(c,a,point)]
                return signs.allSatisfy { $0 > 0 } || signs.allSatisfy { $0 < 0 }
            }.count
            let expectedCoverage = rings.reduce(false) { $0 != SceneTriangulation.contains(point,in:$1) }
            #expect(covered == (expectedCoverage ? 1 : 0))
        } }
    }
}

@Test func shapeArcFallbackUsesDocumentedEndVertex() throws {
    let start = ShapeVertex(x:10000,y:0)
    let end = ShapeVertex(x:0,y:10000,isArc:true,centerX:0,centerY:0,radius:10000,startAngle:0,endAngle:90)
    let vertices = [start,end,ShapeVertex(x:0,y:0),start]
    let outline = try PCBSceneBuilder.approximateShapeOutline(vertices)
    #expect(outline.count > vertices.count)
    #expect(outline[1].x < 10000 && outline[1].y > 0)
    for i in 0..<outline.count-3 {
        let a = outline[i], b = outline[i+1]
        #expect(10000-hypot((a.x+b.x)/2,(a.y+b.y)/2) <= 100.000001)
    }
    var board = Board()
    let shape = board.shapeOutlines.append(vertices)
    _ = board.shapeBasedRegions.append(ShapeBasedRegion(header:.init(layer:PcbLayer(1)),kind:0,outline:shape,holes:0..<0))
    let scene = PCBScene(board)
    #expect(scene.objects.count == 1)
    #expect(scene.issues.isEmpty || !scene.issues.contains { $0.object?.pcb?.kind == .shapeBasedRegions }) // the documented convention draws without a warning
    var invalid = vertices
    invalid[1].radius = 100
    #expect(throws: SceneTriangulationError.self) { try PCBSceneBuilder.approximateShapeOutline(invalid) }
}

@Test func retainedCoverageAllowsCrossingsAndRejectsDamagedPaths() throws {
    func p(_ x:Double,_ y:Double) -> ScenePoint { .init(x:x,y:y) }
    let bowtie=[[p(0,0),p(20,20),p(20,0),p(0,20)]]
    #expect(try SceneTriangulation.coverageFallback(bowtie).isCoverageFallback)
    #expect(throws:SceneTriangulationError.self) { try SceneTriangulation.coverageFallback([[p(0,0),p(1,1),p(2,2)]]) }
    #expect(throws:SceneTriangulationError.self) { try SceneTriangulation.coverageFallback([[p(0,0),p(.infinity,1),p(2,0)]]) }
}

@Test func inconsistentShapeArcsKeepLabelledEndpointAndHoleCoverage() {
    var board = Board()
    let shape = board.shapeOutlines.append([ShapeVertex(x:0,y:0),ShapeVertex(x:10000,y:0,isArc:true,radius:1),ShapeVertex(x:10000,y:10000),ShapeVertex(x:0,y:10000)])
    _ = board.contours.append([ContourPoint(x:FractionalCoord(1000),y:FractionalCoord(1000)),ContourPoint(x:FractionalCoord(2000),y:FractionalCoord(1000)),ContourPoint(x:FractionalCoord(1000),y:FractionalCoord(2000))])
    board.shapeBasedRegions.append(ShapeBasedRegion(header:.init(layer:PcbLayer(0x01000001)),kind:0,outline:shape,holes:0..<1))
    let scene = PCBScene(board)
    #expect(scene.objects.count == 1)
    #expect(scene.issues.contains { $0.message == "Shape-region arcs with inconsistent parameters drawn as straight chords" })
    if case .polygon(let contours, _) = scene.objects.first?.geometry { #expect(contours.count == 2) }
    else { Issue.record("Expected retained polygon and hole") }
}

@Test func sceneHoleOnlyPadsHaveNoCopperAperture() {
    var board = Board()
    let empty = PadShape(shape:1,sizeX:0,sizeY:0)
    var pad = Pad(header:.init(layer:PcbLayer(0x0103000F)),designator:"H",x:10,y:20,
                  top:empty,middle:empty,bottom:empty,holeSize:10,rotation:0,plated:false,stackMode:0)
    _ = board.pads.append(pad)
    var scene = PCBScene(board)
    #expect(scene.objects.isEmpty)
    #expect(!scene.issues.contains { $0.message.contains("pad shape") })
    // A negative non-plated land is hole-only (Einsy J19, Altium 26.1.1); a plated one stays unsupported.
    pad.top.sizeX = -1
    _ = board.pads.append(pad)
    scene = PCBScene(board)
    #expect(scene.objects.isEmpty && !scene.issues.contains { $0.message.contains("pad shape") })
    pad.plated = true
    _ = board.pads.append(pad)
    scene = PCBScene(board)
    #expect(scene.issues.contains { $0.message.contains("pad shape") })
}
/// B35: a via land removed on an inner layer (Vias6 @209) is not drawn there, kept lands are; Top and Bottom always keep theirs (mask
/// openings), a via without a saved map draws every land, and a buried via with every land removed keeps its hole as drill-only
/// (with its net).
@Test func sceneLeavesOutRemovedInnerViaLands() {
    var board = Board()
    let top = PcbLayer(0x01000001), mid1 = PcbLayer(0x01000002), mid2 = PcbLayer(0x01000003), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,mid1,mid2,bottom].enumerated() { _ = board.layers.append(BoardLayer(layer:l,name:"L\(i)",stackPosition:i)) }
    let net = board.nets.append(Net(name:"N"))
    func via(_ removed: UInt32?, _ start: PcbLayer = top, _ end: PcbLayer = bottom) {
        _ = board.vias.append(Via(header:.init(layer:PcbLayer(0x0103000F),net:net),x:0,y:0,diameter:10,holeSize:4,startLayer:start,endLayer:end,removedLands:removed))
    }
    via(1 << 0 | 1 << 1 | 1 << 31); via(nil); via(1 << 1 | 1 << 2, mid1, mid2)
    let scene = PCBScene(board)
    func layers(_ slot: UInt32) -> [PcbLayer] { scene.objects.filter { $0.identity.pcb == PrimitiveRef(.vias, slot) }.map(\.layer.pcb!).sorted { $0.rawValue < $1.rawValue } }
    #expect(layers(0) == [top, mid2, bottom])
    #expect(layers(1) == [top, mid1, mid2, bottom])
    #expect(layers(2).isEmpty && scene.drillOnly.map(\.identity.pcb) == [PrimitiveRef(.vias, 2)] && scene.drillOnly.first?.holes.count == 1)
    #expect(scene.drillOnly.first?.net == net && scene.objects.filter { $0.identity.pcb?.kind == .vias }.allSatisfy { $0.net == net })
}

/// Pours are triangulated concurrently; each object must equal a direct serial triangulation, in slot order.
@Test func concurrentPourTriangulationMatchesSerialAndSharesIdenticalPours() throws {
    var board = Board()
    func ring(_ x: Int64, _ size: Int64) -> [ContourPoint] {
        var r = [(0, 0), (size, 0), (size, size / 2), (size / 2, size / 2 + 40), (0, size)].map { ContourPoint(x: FractionalCoord($0.0 + x), y: FractionalCoord($0.1)) }
        r.append(r[0]); return r
    }
    var expected: [[[ScenePoint]]] = []
    for (i, x) in [Int64(0), 0, 5_000, 9_000, 0, 13_000, 20_000].enumerated() {
        let outer = ring(x, 1000 + Int64(i % 2) * 500)
        let hole = outer.map { ContourPoint(x: FractionalCoord(Int64($0.x.doubleValue) / 2 + x / 2 + 100), y: FractionalCoord(Int64($0.y.doubleValue) / 4 + 100)) }
        let withHole = i == 3
        let range = board.contours.append(outline: outer, holes: withHole ? [hole] : [])
        _ = board.regions.append(.init(header: .init(layer: PcbLayer(i % 2 == 0 ? 0x01000001 : 0x0100FFFF)), kind: 0, contours: range))
        expected.append(range.map { board.contours[$0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } })
    }
    // A degenerate (collinear) pour that fails triangulation, and an inverted text knockout, in the same scene.
    let bad = board.contours.append(outline: [ContourPoint(x: FractionalCoord(0), y: FractionalCoord(0)), ContourPoint(x: FractionalCoord(500), y: FractionalCoord(0)), ContourPoint(x: FractionalCoord(900), y: FractionalCoord(0)), ContourPoint(x: FractionalCoord(0), y: FractionalCoord(0))], holes: [])
    _ = board.regions.append(.init(header: .init(layer: PcbLayer(0x01000001)), kind: 0, contours: bad))
    _ = board.layers.append(.init(layer: PcbLayer(0x01000001), name: "Top", stackPosition: 0))
    _ = board.layers.append(.init(layer: PcbLayer(0x0100FFFF), name: "Bottom", stackPosition: 1))
    _ = board.texts.append(PcbText(header: .init(layer: PcbLayer(0x01030006)), x: 200_000, y: 200_000, height: 200_000, strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 1,
                                   font: "Arial", text: "8", frame: nil, inverted: .init(margin: 20_000, width: 300_000, height: 260_000)))
    let scene = PCBSceneBuilder.build(board, text: .init())
    let serial = PCBSceneBuilder.build(board, text: .init(), parallelPours: false)
    #expect(!scene.issues.isEmpty && !scene.textKnockouts.isEmpty)
    #expect(scene.objects == serial.objects && scene.issues.map { "\($0.message)|\(String(describing: $0.object))" } == serial.issues.map { "\($0.message)|\(String(describing: $0.object))" } && String(describing: scene.layers) == String(describing: serial.layers) && scene.bounds == serial.bounds
            && scene.drillOnly == serial.drillOnly && scene.textKnockouts == serial.textKnockouts && scene.strokeLines == serial.strokeLines)
    #expect(scene.objects.filter { $0.identity.pcb?.kind == .regions }.count >= 7)
    for object in scene.objects where object.identity.pcb?.kind == .regions && object.identity.pcb!.slot < 7 {
        let contours = expected[Int(object.identity.pcb!.slot)]
        guard case let .polygon(c, mesh) = object.geometry else { Issue.record("not a polygon"); continue }
        #expect(c == contours)
        #expect(mesh == (try SceneTriangulation.triangulate(contours)))
    }
    // A scene for the DRC alone (`triangulates: false`) is the drawn scene without meshes: the rejected pour's issue, a
    // self-crossing pour per layer (coverage fallback), and a text knockout clipping the top pours (reads the fallback flag).
    // A pentagram: even-odd (the fallback's union) leaves its centre empty, nonzero fills it.
    let star = [0, 2, 4, 1, 3, 0].map { k in
        let a = Double.pi / 2 + Double(k) * 2 * Double.pi / 5
        return ContourPoint(x: FractionalCoord(30_000 + Int64((1000 * cos(a)).rounded())), y: FractionalCoord(1000 + Int64((1000 * sin(a)).rounded())))
    }
    for layer in [PcbLayer(0x01000001), PcbLayer(0x0100FFFF)] {
        _ = board.regions.append(.init(header: .init(layer: layer), kind: 0, contours: board.contours.append(outline: star, holes: [])))
    }
    _ = board.texts.append(PcbText(header: .init(layer: PcbLayer(0x01000001)), x: 400, y: 200, height: 600, strokeWidth: 60, rotation: 0, mirrored: false, kind: 1,
                                   font: "Arial", text: "8", frame: nil, inverted: .init(margin: 100, width: 900, height: 800)))
    func unmeshed(_ s: PCBScene) -> [PCBSceneObject] {
        s.objects.map { o in
            guard case let .polygon(c, _) = o.geometry else { return o }
            var o = o; o.geometry = .polygon(contours: c, mesh: SceneMesh(vertices: [], indices: [])); return o
        }
    }
    let drawn = PCBSceneBuilder.build(board, text: .init()), drc = PCBSceneBuilder.build(board, text: .init(), triangulates: false)
    #expect(drawn.textKnockouts.count == 2 && drawn.objects.contains { if case let .polygon(_, m) = $0.geometry { m.isCoverageFallback } else { false } })
    #expect(unmeshed(drawn) == unmeshed(drc) && drawn.issues.map { "\($0.message)|\(String(describing: $0.object))" } == drc.issues.map { "\($0.message)|\(String(describing: $0.object))" }
            && drawn.bounds == drc.bounds && drawn.drillOnly == drc.drillOnly && drawn.textKnockouts == drc.textKnockouts && drawn.strokeLines == drc.strokeLines)
    #expect(drc.objects.contains { if case let .polygon(_, m) = $0.geometry { m.indices.isEmpty && !m.isCoverageFallback } else { false } })
}

/// A flagged cutout hides a ShapeBasedRegions6 record only when it is its pair, not merely at the same slot.
@Test func cutoutFlagDoesNotHideAnUnrelatedRegionAtTheSameSlot() {
    var board = Board()
    let header = PrimitiveHeader(layer: PcbLayer(0x01000001))
    func square(_ x: Int64) -> [ShapeVertex] { [.init(x: x, y: 0), .init(x: x + 100_000, y: 0), .init(x: x + 100_000, y: 100_000), .init(x: x, y: 100_000)] }
    var ring = square(0).map { ContourPoint(x: FractionalCoord($0.x), y: FractionalCoord($0.y)) }
    ring.append(ring[0])
    _ = board.regions.append(.init(header: header, kind: 0, contours: board.contours.append(outline: ring)))
    let far = square(500_000)
    let outline = board.shapeOutlines.append(far + [far[0], far[0]])
    _ = board.shapeBasedRegions.append(.init(header: header, kind: 0, outline: outline, holes: 0..<0))
    board.boardCutoutRegions = [0]
    let drawn = PCBScene(board).objects.filter { $0.layer.rawValue == 0x01000001 }
    #expect(drawn.count == 1 && drawn.first?.identity.pcb?.kind == .shapeBasedRegions)
}

/// A cutout flagged on only one of the paired Regions6 / ShapeBasedRegions6 records suppresses both drawings.
@Test func cutoutFlagOnEitherPairedRecordSuppressesBoth() {
    for flagOnRegion in [true, false] {
        var board = Board()
        let header = PrimitiveHeader(layer: PcbLayer(0x01000001))
        let corners: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 100_000, y: 0), .init(x: 100_000, y: 100_000), .init(x: 0, y: 100_000)]
        var ring = corners.map { ContourPoint(x: FractionalCoord($0.x), y: FractionalCoord($0.y)) }
        ring.append(ring[0])
        _ = board.regions.append(.init(header: header, kind: 0, contours: board.contours.append(outline: ring)))
        let outline = board.shapeOutlines.append(corners + [corners[0], corners[0]])
        _ = board.shapeBasedRegions.append(.init(header: header, kind: 0, outline: outline, holes: 0..<0))
        #expect(PCBScene(board).objects.contains { $0.layer.rawValue == 0x01000001 })
        if flagOnRegion { board.boardCutoutRegions = [0] } else { board.boardCutoutShapeRegions = [0] }
        #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x01000001 })
    }
}
