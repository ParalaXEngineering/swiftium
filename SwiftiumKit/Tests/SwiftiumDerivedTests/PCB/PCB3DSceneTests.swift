import AltiumContainer
import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
import SwiftiumTestSupport
@testable import SwiftiumDerived

@Test func threeDExtrusionRetainsHoleAndFaceNormals() throws {
    let outer = [ScenePoint(x:0,y:0),.init(x:10,y:0),.init(x:10,y:10),.init(x:0,y:10)]
    let hole = [ScenePoint(x:2,y:2),.init(x:4,y:2),.init(x:4,y:4),.init(x:2,y:4)]
    let mesh = try PCB3DScene.extrude([outer,hole],low:0,high:1.6,color:.init(red:0,green:1,blue:0),name:"test")
    var topArea = 0.0,bottomArea = 0.0
    for i in stride(from:0,to:mesh.indices.count,by:3) {
        let p = (0..<3).map { mesh.vertices[Int(mesh.indices[i+$0])] }
        let signed = (p[1].x-p[0].x)*(p[2].y-p[0].y)-(p[1].y-p[0].y)*(p[2].x-p[0].x)
        if p.allSatisfy({ $0.z == 1.6 }) { #expect(signed > 0); topArea += signed/2 }
        if p.allSatisfy({ $0.z == 0 }) { #expect(signed < 0); bottomArea -= signed/2 }
    }
    #expect(abs(topArea-96) < 1e-8 && abs(bottomArea-96) < 1e-8)
}

@Test func threeDBodyTopAndBottomUseLocalMillimetres() {
    var board = Board()
    let origin:Int64 = 1_000_000_000
    let contour = board.contours.append(outline:[.init(x:origin,y:origin),.init(x:origin+100_000,y:origin),.init(x:origin+100_000,y:origin+100_000),.init(x:origin,y:origin+100_000)])
    for _ in 0..<2 { _ = board.bodies.append(.init(header:.init(layer:PcbLayer(57)),contours:contour,standoffHeight:10_000,overallHeight:100_000)) }
    let outline = [ShapeVertex(x:origin-100_000,y:origin-100_000),.init(x:origin+200_000,y:origin-100_000),.init(x:origin+200_000,y:origin+200_000),.init(x:origin-100_000,y:origin+200_000)]
    let source = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:600_000,
        bodies:[0:.init(modelType:0,projection:0),1:.init(modelType:1,projection:1)]))
    #expect(source.bodyCount == 2)
    #expect(source.originTicks.x == Double(origin+50_000))
    #expect(source.meshes[0].vertices.allSatisfy { abs($0.x) <= 0.127001 && $0.z > 1.524 })
    #expect(source.meshes[1].vertices.allSatisfy { $0.z < 0 })
    #expect(source.issues.contains { $0.contains("STEP/cylinder/sphere geometry is not parsed") })
    #expect(board.bodies.columns.standoffHeight[0] == 10_000)
}

@Test func threeDCameraOrbitPanZoomAndReset() {
    var view = PCB3DViewState(); view.reset(radius:20)
    #expect(view.distance == 60)
    view.orbit(dx:Double.pi/2,dy:-Double.pi)
    #expect(view.elevation > -Double.pi/2)
    view.pan(dx:3,dy:4); view.zoom(factor:2)
    #expect(view.distance == 30 && view.targetX == 3 && view.targetY == 4)
    let p = view.position
    #expect(abs(sqrt(pow(p.x-3,2)+pow(p.y-4,2)+pow(p.z,2))-30) < 1e-8)
    view.orbit(dx:.nan,dy:0); view.zoom(factor:0); view.pan(dx:.infinity,dy:0)
    #expect(view.position == p)
    view.reset(radius:20); #expect(view.targetX == 0 && view.targetY == 0 && view.distance == 60)
}

@Test func threeDOrthographicTopViewDecodesFlipsAndZoomsAboutThePointer() throws {
    // Older camera JSON has no orthographic key: it decodes as perspective; the flag round-trips.
    var view = PCB3DViewState(); view.reset(radius:20); view.pan(dx:3,dy:4)
    var legacy = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(view)) as? [String:Any])
    #expect(legacy.removeValue(forKey:"orthographic") as? Bool == false)
    #expect(try JSONDecoder().decode(PCB3DViewState.self,from:JSONSerialization.data(withJSONObject:legacy)) == view)
    view.topView(bottom:false)
    #expect(try JSONDecoder().decode(PCB3DViewState.self,from:JSONEncoder().encode(view)) == view)
    // Top: +X right, +Y up, looking down; bottom (its flip): X mirrored, Y up, looking up; distance and target kept.
    func near(_ a:SIMD3<Double>,_ b:SIMD3<Double>) -> Bool { ((a-b)*(a-b)).sum() < 1e-20 }
    #expect(view.orthographic && view.elevation == .pi/2 && view.distance == 60 && view.targetX == 3 && view.targetY == 4)
    #expect(near(view.basis.right,[1,0,0]) && near(view.basis.up,[0,1,0]) && near(view.basis.forward,[0,0,-1]))
    let bottom = view.flipped
    #expect(bottom.orthographic && bottom.elevation == -.pi/2 && bottom.showsBottom && bottom.distance == 60 && bottom.targetY == 4)
    #expect(near(bottom.basis.right,[-1,0,0]) && near(bottom.basis.up,[0,1,0]) && near(bottom.basis.forward,[0,0,1]))
    #expect(bottom.flipped == view)
    // Orbiting tilts away (still orthographic) and flips as a half turn; off restores the default angles of the side shown.
    var tilted = view; tilted.orbit(dx:0,dy:-0.2)
    #expect(tilted.orthographic && tilted.flipped.elevation == -tilted.elevation)
    var off = bottom; off.setOrthographic(false)
    var expected = PCB3DViewState().flipped; expected.distance = 60; expected.targetX = 3; expected.targetY = 4
    #expect(off == expected)
    off.setOrthographic(true); #expect(off == bottom)
    // Pointer zoom keeps the board point under the pointer (parallel rays).
    let (w,h,x,y) = (400.0,300.0,100.0,50.0), f = min(w,h)/2/tan(Double.pi/8)
    func screen(_ v:PCB3DViewState,_ p:SIMD3<Double>) -> SIMD2<Double> {
        let r = p-v.position,(s,u,_) = v.basis
        return [w/2+(r*s).sum()*f/v.distance,h/2-(r*u).sum()*f/v.distance]
    }
    let anchor = SIMD3(3+(x-w/2)*60/f,4+(h/2-y)*60/f,0)
    var zoomed = view; zoomed.zoom(factor:2,x:x,y:y,width:w,height:h)
    let before = screen(view,anchor),after = screen(zoomed,anchor)
    #expect(zoomed.distance == 30 && abs(before.x-x) < 1e-9 && abs(after.x-x) < 1e-6 && abs(after.y-y) < 1e-6 && zoomed.targetX != 3)
    // Shallow elevation, pointer at the bottom edge: the offset parallel ray meets the board plane behind the eye point (t < 0),
    // and still zooms about that point.
    var shallow = view; shallow.orbit(dx:0,dy:-1.5)
    let (s,u,fwd) = shallow.basis, k = tan(Double.pi/8)/min(w,h), offset = s*((2*x-w)*k)+u*((h-2*h)*k)
    let eye = shallow.position+offset*shallow.distance, hit = eye+fwd*((0-eye.z)/fwd.z)
    #expect((0-eye.z)/fwd.z < 0)
    var shallowZoomed = shallow; shallowZoomed.zoom(factor:2,x:x,y:h,width:w,height:h)
    let beforeHit = screen(shallow,hit),afterHit = screen(shallowZoomed,hit)
    #expect(abs(beforeHit.y-h) < 1e-6 && abs(afterHit.x-x) < 1e-6 && abs(afterHit.y-h) < 1e-6)
}

@Test func pinchKeepsTheBoardPointUnderTheMovingCentre() {
    let (w,h) = (400.0,300.0), k = tan(Double.pi/8)/min(w,h)
    func screen(_ v:PCB3DViewState,_ p:SIMD3<Double>) -> SIMD2<Double> {
        let r = p-v.position,(s,u,f) = v.basis,d = v.orthographic ? v.distance : (r*f).sum()
        return [w/2+(r*s).sum()/d/(2*k),h/2-(r*u).sum()/d/(2*k)]
    }
    for orthographic in [false,true] {
        var start = PCB3DViewState(); start.reset(radius:20); start.pan(dx:3,dy:4); start.orthographic = orthographic
        let (from,to) = ((x:150.0,y:120.0),(x:210.0,y:90.0))
        // The board point under `from` at the start.
        let (s,u,f) = start.basis, offset = s*((2*from.x-w)*k)+u*((h-2*from.y)*k)
        let eye = orthographic ? start.position+offset*start.distance : start.position, ray = orthographic ? f : f+offset
        let anchor = eye+ray*((0-eye.z)/ray.z)
        var pinched = start; pinched.pinch(factor:1.7,from:from,to:to,width:w,height:h)
        let end = screen(pinched,anchor)
        #expect(abs(pinched.distance-start.distance/1.7) < 1e-9 && abs(end.x-to.x) < 1e-6 && abs(end.y-to.y) < 1e-6)
        // Factor 1 is a pure pan: the distance stays and the anchor follows the centre.
        var pan = start; pan.pinch(factor:1,from:from,to:to,width:w,height:h)
        let panned = screen(pan,anchor)
        #expect(pan.distance == start.distance && abs(panned.x-to.x) < 1e-6 && abs(panned.y-to.y) < 1e-6)
        for bad in [(Double.nan,1.0),(1.0,.infinity),(0.0,1.0)] {
            var unchanged = start; unchanged.pinch(factor:bad.0,from:from,to:(x:bad.1,y:1),width:w,height:h)
            #expect(unchanged == start)
        }
    }
}

@Test func threeDReadOnlySourceMetadataUsesIndependentlyWrittenFixture() async throws {
    func le(_ value:Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    let boardText = "|VX0=0mil|VY0=0mil|KIND0=0|VX1=100mil|VY1=0mil|KIND1=0|VX2=100mil|VY2=100mil|KIND2=0|VX3=0mil|VY3=100mil|KIND3=0|LAYER1NAME=Top|LAYER32NAME=Bottom|LAYER57NAME=Mechanical1|LAYER1COPTHICK=1mil|LAYER1DIELHEIGHT=60mil|LAYER1NEXT=32|LAYER32COPTHICK=1mil|LAYER32NEXT=0"
    let bodyText = "|V7_LAYER=MECHANICAL1|STANDOFFHEIGHT=1mil|OVERALLHEIGHT=10mil|MODEL.MODELTYPE=1|BODYPROJECTION=1|BODYCOLOR3D=255"
    let header:[UInt8] = [57,12,0]+Array(repeating:255,count:10)+Array(repeating:0,count:5)
    let points:[Double] = [10000,10000,20000,10000,20000,20000,10000,20000]
    let plain = header+le(bodyText.utf8.count+1)+Array(bodyText.utf8)+[0]+le(4)+points.flatMap { value -> [UInt8] in
        let bits = value.bitPattern; return (0..<8).map { UInt8(truncatingIfNeeded:bits >> (8*$0)) }
    }
    let bytes = TestCFB([("Board6/Data",le(boardText.utf8.count+1)+Array(boardText.utf8)+[0]),("ComponentBodies6/Data",[12]+le(plain.count)+plain)]).bytes
    let document = try await PcbDocument(data:Data(bytes))
    let parameters = document.preview3DParameters()
    #expect(parameters.outline.count == 4 && parameters.outline[2].x == 1_000_000)
    #expect(parameters.thicknessTicks == 620_000)
    #expect(parameters.bodies[0]?.projection == 1 && parameters.bodies[0]?.modelType == 1)
    let scene = PCB3DScene.build(board:document.board,parameters:parameters)
    #expect(scene.bodyCount == 1 && scene.meshes.count == 1)
    #expect(scene.meshes[0].vertices.allSatisfy { $0.z < 0 })
    #expect(document.source.container.data == Data(bytes))
}

@Test func threeDOutlineArcCanTraverseEitherSavedEndpoint() throws {
    let vertices = [ShapeVertex(x:100,y:0,isArc:true,radius:100,startAngle:0,endAngle:90),.init(x:0,y:100),.init(x:0,y:0)]
    let a = try PCB3DScene.outlinePoints(vertices)
    #expect(a.count > 3 && a[1].x < 100 && a[1].y > 0)
    let reverse = [ShapeVertex(x:0,y:100,isArc:true,radius:100,startAngle:0,endAngle:90),.init(x:100,y:0),.init(x:0,y:0)]
    let b = try PCB3DScene.outlinePoints(reverse)
    #expect(b.count == a.count && b[1].x > 0 && b[1].y < 100)
}

@Test func threeDBlindAndThroughViasBothReachTheStack() {
    var board = Board()
    let top = PcbLayer(0x01000001),middle = PcbLayer(0x01000002),bottom = PcbLayer(0x0100FFFF)
    for (i,layer) in [top,middle,bottom].enumerated() { _ = board.layers.append(.init(layer:layer,name:"Copper",stackPosition:i)) }
    _ = board.vias.append(.init(header:.init(layer:top),x:300_000,y:300_000,diameter:100_000,holeSize:50_000,startLayer:top,endLayer:bottom))
    _ = board.vias.append(.init(header:.init(layer:top),x:700_000,y:700_000,diameter:100_000,holeSize:50_000,startLayer:top,endLayer:middle))
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:600_000))
    #expect(scene.drillHoleCount == 2 && scene.meshes.isEmpty && scene.barrels.primitives.count == 2)
}

@Test func threeDDrillsSurviveMissingAndRemovedCopper() throws {
    var board = Board()
    let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
    for (i,layer) in [top,bottom].enumerated() { _ = board.layers.append(.init(layer:layer,name:"Copper",stackPosition:i)) }
    board.padStacks.append(.init(innerSizeX:[],innerSizeY:[],innerShape:[],holeShape:2,slotLength:150_000,
        slotRotation:30,offsetX:[],offsetY:[],roundedRectangle:false,alternativeShape:[],cornerRadius:[],
        removed:Array(repeating:true,count:32),entries:[]))
    for (i,x) in [300_000,700_000].enumerated() {
        let shape = PadShape(shape:1,sizeX:i == 0 ? 0 : 200_000,sizeY:i == 0 ? 0 : 200_000)
        _ = board.pads.append(.init(header:.init(layer:PcbLayer(0x0103000F)),designator:"",x:Int64(x),y:500_000,
            top:shape,middle:shape,bottom:shape,holeSize:50_000,rotation:15,plated:false,stackMode:0,stack:i == 0 ? nil : 0))
    }
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:600_000))
    #expect(scene.stack.allSatisfy { $0.mesh.primitives.allSatisfy { $0.ref.kind != .pads } })
    #expect(scene.drillHoleCount == 2 && scene.meshes.isEmpty && scene.barrels.indices.isEmpty)
    let core = try #require(scene.stack.first { $0.kind == .dielectric })
    var area = 0.0
    for i in stride(from:0,to:core.mesh.indices.count,by:3) {
        let p = (0..<3).map { core.mesh.vertices[Int(core.mesh.indices[i+$0])] }
        if p.allSatisfy({ $0.z == Float(core.low) }) {
            area += Double(abs((p[1].x-p[0].x)*(p[2].y-p[0].y)-(p[1].y-p[0].y)*(p[2].x-p[0].x)))/2
        }
    }
    // Board minus the round drill and the rotated slot (both unplated), as sampled by the stack builder.
    let holes = [SceneHole(center:.init(x:0,y:0),size:.init(x:50_000,y:50_000)),.init(center:.init(x:0,y:0),size:.init(x:150_000,y:50_000),rotation:45,shape:2)]
    let expected = 2.54*2.54 - holes.reduce(0) { $0 + abs(SceneTriangulation.area(PCB3DStackBuilder.ring($1)))*0.00000254*0.00000254 }
    #expect(abs(area-expected) < 0.0001)
}

/// A self-crossing outline (the fabrication profile writes it as saved) fills both lobes in 3D, not the bounding rectangle.
@Test func threeDSelfCrossingOutlineDrawsTheSavedLobes() throws {
    var board = Board()
    for (i,layer) in [PcbLayer(0x01000001),PcbLayer(0x0100FFFF)].enumerated() { _ = board.layers.append(.init(layer:layer,name:"Copper",stackPosition:i)) }
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:1_000_000),.init(x:1_000_000,y:0),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:600_000))
    #expect(scene.issues.contains { $0.hasPrefix("Board outline rejected:") })
    #expect(!scene.issues.contains { $0.contains("rectangular bounds") })
    let core = try #require(scene.stack.first { $0.kind == .dielectric })
    var area = 0.0
    for i in stride(from:0,to:core.mesh.indices.count,by:3) {
        let p = (0..<3).map { core.mesh.vertices[Int(core.mesh.indices[i+$0])] }
        if p.allSatisfy({ $0.z == Float(core.low) }) {
            area += Double(abs((p[1].x-p[0].x)*(p[2].y-p[0].y)-(p[1].y-p[0].y)*(p[2].x-p[0].x)))/2
        }
    }
    #expect(abs(area-2.54*2.54/2) < 0.0001) // two triangles of a quarter square each
}

@Test func openRexThreeDIncludesEveryProductionDrill() async throws {
    let url = Corpus.refs.appending(path:"imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath:url.path) else {
        try Test.cancel("Optional OpenRex V1I1 reference absent under SWIFTIUM_REFS")
    }
    let document = try await PcbDocument(contentsOf:url)
    let scene = PCB3DScene.build(board:document.board,parameters:document.preview3DParameters())
    // Author's production drill export: 2,509 circular holes and seven slots.
    #expect(scene.drillHoleCount == 2_516)
    #expect(!scene.issues.contains { $0.contains("Substrate with drills rejected") })
}

@Test func threeDSourceOutlineReadsWhitespaceExponentAngles() async throws {
    func le(_ value:Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    let text = "|VX0=10mil|VY0=0mil|KIND0=1|CX0=0mil|CY0=0mil|R0=10mil|SA0= 0.00000000000000E+0000|EA0= 9.00000000000000E+0001|VX1=0mil|VY1=10mil|KIND1=0|VX2=0mil|VY2=0mil|KIND2=0"
    let document = try await PcbDocument(data:Data(TestCFB([("Board6/Data",le(text.utf8.count+1)+Array(text.utf8)+[0])]).bytes))
    let parameters = document.preview3DParameters()
    #expect(parameters.outline[0].startAngle == 0 && parameters.outline[0].endAngle == 90)
    let scene = PCB3DScene.build(board:document.board,parameters:parameters)
    #expect(!scene.stack.isEmpty)
    #expect(!scene.issues.contains { $0.contains("outline rejected") || $0.contains("rectangular bounds") })
}

@Test func threeDOverlappingDrillsUniteIntoOneHole() {
    var board = Board()
    let top = PcbLayer(0x01000001),bottom = PcbLayer(0x0100FFFF)
    for (i,layer) in [top,bottom].enumerated() { _ = board.layers.append(.init(layer:layer,name:"Copper",stackPosition:i)) }
    for x:Int64 in [500_000,510_000] {
        _ = board.vias.append(.init(header:.init(layer:top),x:x,y:500_000,diameter:100_000,holeSize:50_000,startLayer:top,endLayer:bottom))
    }
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:600_000))
    #expect(scene.drillHoleCount == 2 && scene.barrels.primitives.count == 2)
    #expect(!scene.issues.contains { $0.contains("failed") || $0.contains("omitted") })
}

@Test func threeDOutlineRejectsOverflowingAngleDifference() {
    let vertices = [ShapeVertex(x:100,y:0,isArc:true,radius:100,startAngle:1e308,endAngle:-1e308),.init(x:0,y:100),.init(x:0,y:0)]
    #expect(throws:SceneTriangulationError.self) { try PCB3DScene.outlinePoints(vertices) }
}

@Test func threeDTriangulationBroadPhaseKeepsTouchingAndNestedChecks() throws {
    func square(_ x:Double,_ y:Double,_ side:Double) -> [ScenePoint] { [.init(x:x,y:y),.init(x:x+side,y:y),.init(x:x+side,y:y+side),.init(x:x,y:y+side)] }
    let outer = square(0,0,20)
    let disjoint = try SceneTriangulation.triangulate([outer,square(2,2,2),square(8,8,2)])
    let touching = try SceneTriangulation.triangulate([outer,square(2,2,2),square(4,4,2)])
    for mesh in [disjoint,touching] {
        var area = 0.0
        for i in stride(from:0,to:mesh.indices.count,by:3) { area += abs(SceneTriangulation.cross(mesh.vertices[Int(mesh.indices[i])],mesh.vertices[Int(mesh.indices[i+1])],mesh.vertices[Int(mesh.indices[i+2])]))/2 }
        #expect(abs(area-392)<1e-8)
    }
    #expect(throws:SceneTriangulationError.self) { try SceneTriangulation.triangulate([outer,square(2,2,8),square(4,4,2)]) }
    #expect(throws:SceneTriangulationError.self) { try SceneTriangulation.triangulate([outer,square(2,2,2),square(2,2,2)]) }
}

/// The realistic 2D view's board: `bare`'s outline then the cutout as a hole ring; nil without a saved outline.
@Test func boardRingsAreTheOutlineAndCutoutsTheStackUses() throws {
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    var parameters = PCB3DParameters(outline:outline,thicknessTicks:600_000)
    parameters.cutouts = [[[ContourPoint(x:400_000,y:400_000),ContourPoint(x:600_000,y:400_000),ContourPoint(x:600_000,y:600_000),ContourPoint(x:400_000,y:600_000)]]]
    let rings = try #require(PCB3DScene.boardRings(parameters))
    #expect(rings.count == 2 && rings.map { abs(SceneTriangulation.area($0)) } == [1e12, 4e10])
    var bounds = SceneBounds.empty
    for p in rings[0] { bounds.include(p) }
    #expect(PCB3DScene.bare(board:Board(),parameters:parameters).originTicks == bounds.center)
    #expect(PCB3DScene.boardRings(.init(outline:[],thicknessTicks:600_000)) == nil)
}
