import CoreGraphics
import Foundation
import Metal
import simd
import Testing
import SwiftiumTestSupport
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumRender

@Test func threeDCPUProjectionWorksWithoutGPUAndRejectsBadCamera() throws {
    let outline = [ShapeVertex(x:0,y:0),.init(x:10_000_000,y:0),.init(x:10_000_000,y:8_000_000),.init(x:0,y:8_000_000)]
    let scene = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    var view = PCB3DViewState(); view.reset(radius:scene.radiusMillimetres)
    let image = try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:320,height:240)
    #expect(image.width == 320 && image.height == 240)
    let png = try CoreGraphicsPCB3DRenderer.png(scene:scene,view:view,width:320,height:240)
    #expect(Array(png.prefix(8)) == [137,80,78,71,13,10,26,10])
    view.distance = .nan
    #expect(throws:PCBRenderError.self) { try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:320,height:240) }
}

@Test func threeDCPUDepthBufferResolvesAsymmetricCrossingSurfaces() throws {
    let outline = [ShapeVertex(x:0,y:0),.init(x:100,y:0),.init(x:100,y:100),.init(x:0,y:100)]
    var scene = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:10))
    scene.stack = []; scene.barrels = .init()
    var green = PCB3DMesh(vertices:[],indices:[],color:.init(red:0,green:1,blue:0),name:"green"),red = green
    func point(_ u:Double,_ v:Double,_ depth:Double) -> SIMD3<Double> { .init(10-depth,u*depth,v*depth) }
    green.vertices = [point(-1,-1,2),point(1,-1,12),point(0,1,12)]; green.indices = [0,1,2]
    green.color = .init(red:0,green:1,blue:0)
    red.vertices = [point(0.1,-0.4,8),point(0.6,-0.4,8),point(0.35,0.2,8)]; red.indices = [0,1,2]
    red.color = .init(red:1,green:0,blue:0)
    var view = PCB3DViewState(); view.yaw = 0; view.elevation = 0; view.distance = 10
    for meshes in [[green,red],[red,green]] {
        scene.meshes = meshes
        let image = try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:512,height:256)
        let data = try #require(image.dataProvider?.data) as Data
        let focal = 128/tan(Double.pi/8), y = Int(128+0.2*focal)
        let left = (y*512+Int(256+0.22*focal))*4,right = (y*512+Int(256+0.48*focal))*4
        #expect(data[left+1]>data[left])
        #expect(data[right]>data[right+1])
    }
}

@Test func threeDStackKeepsAsymmetricTopBottomCopperAndSilkInNativeXY() throws {
    let top = PcbLayer(0x01000001),bottom = PcbLayer(0x0100FFFF),topSilk = PcbLayer(0x01030006),bottomSilk = PcbLayer(0x01030007)
    var board = Board()
    for (layer,x,y) in [(top,Int64(25_000),Int64(75_000)),(bottom,75_000,25_000),(topSilk,75_000,75_000),(bottomSilk,25_000,25_000)] {
        _ = board.tracks.append(.init(header:.init(layer:layer),startX:x-4_000,startY:y,endX:x+4_000,endY:y,width:4_000))
    }
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    let span = 100_000*0.00000254, masks = Set(scene.stack.filter { $0.kind == .solderMask }.map(\.layer))
    for topFace in [true,false] {
        var view = PCB3DViewState(); view.yaw = 0; view.elevation = (topFace ? 1 : -1)*(Double.pi/2-0.01)
        view.distance = 0.6; view.targetZ = scene.thicknessMillimetres/2
        let projection = try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:512,height:512,hiddenLayers:masks)
        let bytes = try #require(projection.dataProvider?.data) as Data
        func rgb(_ x:Double,_ y:Double) -> [UInt8] {
            let worldZ = topFace ? scene.thicknessMillimetres : 0
            let relativeX = x-view.position.x,relativeZ = worldZ-view.position.z
            let depth = -relativeX*cos(view.elevation)-relativeZ*sin(view.elevation)
            let focal = 256/tan(Double.pi/8)
            let px = Int(256+y*focal/depth),py = Int(256-(-relativeX*sin(view.elevation)+relativeZ*cos(view.elevation))*focal/depth)
            return Array(bytes[(py*512+px)*4..<(py*512+px)*4+3])
        }
        func copper(_ c:[UInt8]) -> Bool { c[0] > 120 && Double(c[1]) < 0.7*Double(c[0]) } // tan dielectric is about 0.86
        let q = span/4
        // Native XY on both faces: copper and silk where drawn, bare dielectric at the other face's spots.
        #expect(copper(rgb(topFace ? -q : q,topFace ? q : -q)))
        #expect(rgb(topFace ? q : -q,topFace ? q : -q).allSatisfy { $0 > 200 })
        #expect(!copper(rgb(topFace ? q : -q,topFace ? -q : q)))
    }
}

@MainActor @Test func threeDSTEPInstancesShareMetalGeometryBuffers() throws {
    var board = Board()
    let contour = board.contours.append(outline:[.init(x:0,y:0),.init(x:100_000,y:0),.init(x:0,y:100_000)])
    for _ in 0..<2 { _ = board.bodies.append(.init(header:.init(layer:PcbLayer(57)),contours:contour,standoffHeight:0,overallHeight:100_000)) }
    let mesh = PCB3DModelGeometry(vertices:[SIMD3(0,0,0),SIMD3(1,0,0),SIMD3(0,1,0)],
        normals:[SIMD3(0,0,1),SIMD3(0,0,1),SIMD3(0,0,1)],indices:[0,1,2])
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    #expect(mesh.missingFaceCount == 0 && mesh.degenerateFaceCount == 0)
    let source = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:100_000,bodies:[
        0:.init(modelType:1,projection:0,modelID:"same",placement:.init(xTicks:100_000,yTicks:100_000)),
        1:.init(modelType:1,projection:0,modelID:"same",placement:.init(xTicks:500_000,yTicks:500_000))]),models:["same":mesh])
    #expect(source.models.count == 2 && source.models[0].transform.columns.3.x != source.models[1].transform.columns.3.x)
    #expect(source.models.allSatisfy { !$0.bottom })
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let renderer = try MetalPCB3DRenderer(scene:source)
    #expect(renderer.uniqueGeometryCount == 1)
    #expect(renderer.instanceGroups.map(\.count) == [2])
    var camera = PCB3DViewState(); camera.reset(radius:source.radiusMillimetres)
    #expect(try renderer.png(frame:.init(view:camera),width:64,height:64).count > 0)
    #expect(try CoreGraphicsPCB3DRenderer.png(scene:source,view:camera,width:64,height:64).count > 0)
    // A Not Fitted body disappears in place (instance list only, geometry kept) and comes back.
    var frame = PCB3DFrame(view:camera); frame.hiddenBodies = [1]
    _ = try renderer.image(frame:frame,width:64,height:64)
    #expect(renderer.instanceGroups.map(\.count) == [1] && renderer.uniqueGeometryCount == 1)
    frame.hiddenBodies = [0, 1]
    _ = try renderer.image(frame:frame,width:64,height:64)
    #expect(renderer.instanceGroups.isEmpty)
    frame.hiddenBodies = []
    _ = try renderer.image(frame:frame,width:64,height:64)
    #expect(renderer.instanceGroups.map(\.count) == [2])
}

/// A cancelled 3D build or snapshot upload stops: the renderer and `prepare` (geometry all cached) throw in a cancelled task,
/// and the stack upload stops between rows once cancelled.
@Test func threeDBuildsAndUploadsStopWhenCancelled() async throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    #expect(scene.stack.count > 1)
    let renderer = try await Task.detached { try MetalPCB3DRenderer(scene:scene) }.value
    let upload = await renderer.upload
    let cancelled = Task.detached {
        withUnsafeCurrentTask { $0?.cancel() }
        do { _ = try MetalPCB3DRenderer(scene:scene); return "built" } catch is CancellationError {}
        do { _ = try MetalPCB3DRenderer.prepare(scene, after:upload, device:device); return "prepared" } catch is CancellationError {}
        return "cancelled"
    }
    #expect(try await cancelled.value == "cancelled")
    var rows = 0, copy = scene
    #expect(throws: CancellationError.self) { _ = try PCB3DStackBuffers(releasing:&copy, device:device, cancelled: { rows += 1; return rows > 1 }) }
    #expect(rows == 2)
}

/// Hidden bodies leave out their saved envelopes too, on both backends.
@MainActor @Test func threeDHidesNotFittedEnvelopes() throws {
    var board = Board()
    let contour = board.contours.append(outline:[.init(x:200_000,y:200_000),.init(x:800_000,y:200_000),.init(x:800_000,y:800_000),.init(x:200_000,y:800_000)])
    _ = board.bodies.append(.init(header:.init(layer:PcbLayer(57)),contours:contour,standoffHeight:0,overallHeight:2_000_000))
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:100_000,bodies:[0:.init(modelType:0,projection:0)]))
    #expect(scene.meshes.map(\.bodySlot) == [0])
    var view = PCB3DViewState(); view.reset(radius:scene.radiusMillimetres)
    let shown = try CoreGraphicsPCB3DRenderer.png(scene:scene,view:view,width:64,height:64)
    #expect(try shown != CoreGraphicsPCB3DRenderer.png(scene:scene,view:view,width:64,height:64,hiddenBodies:[0]))
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let renderer = try MetalPCB3DRenderer(scene:scene)
    var frame = PCB3DFrame(view:view)
    let metal = try renderer.png(frame:frame,width:64,height:64)
    frame.hiddenBodies = [0]
    #expect(try metal != renderer.png(frame:frame,width:64,height:64))
}

@MainActor @Test func threeDSTEPColoursGroupMaterialsRespectOverridesAndReachCPUPixels() throws {
    var board = Board()
    let contour = board.contours.append(outline:[.init(x:0,y:0),.init(x:100_000,y:0),.init(x:0,y:100_000)])
    for _ in 0..<3 { _ = board.bodies.append(.init(header:.init(layer:PcbLayer(57)),contours:contour,standoffHeight:0,overallHeight:100_000)) }
    let red = SceneColor(red:0.8,green:0.2,blue:0.1,alpha:0.5)
    let mesh = PCB3DModelGeometry(vertices:[SIMD3(0,0,0),SIMD3(1,0,0),SIMD3(0,1,0),SIMD3(2,0,0),SIMD3(3,0,0),SIMD3(2,1,0),SIMD3(4,0,0),SIMD3(5,0,0),SIMD3(4,1,0)],
        normals:Array(repeating:SIMD3(0,0,1),count:9),indices:Array(0..<9),materials:[
            .init(indices:0..<3,color:red),.init(indices:3..<6,color:nil),.init(indices:6..<9,color:red)])
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    var source = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:100_000,bodies:[
        0:.init(modelType:1,projection:0,colorBGR:0x00FF00,modelID:"same",placement:.init(xTicks:500_000,yTicks:500_000)),
        1:.init(modelType:1,projection:0,colorBGR:0xFF0000,opacity:0.4,modelID:"same",placement:.init(xTicks:500_000,yTicks:1_500_000)),
        2:.init(modelType:1,projection:0,colorBGR:0xFF0000,overrideColor:true,opacity:0.4,modelID:"same",placement:.init(xTicks:500_000,yTicks:2_500_000))]),models:["same":mesh])
    #expect(source.issues.contains { $0.contains("CPU diagnostic projections approximate") })
    // Imported colours keep their alpha times the body opacity; unstyled faces and overrides use the body colour.
    #expect(source.models[0].surfaceColor(red) == red)
    #expect(abs(source.models[1].surfaceColor(red).alpha-0.2) < 0.00001)
    #expect(source.models[1].surfaceColor(nil) == SceneColor(red:0,green:0,blue:1,alpha:0.4))
    #expect(source.models[2].surfaceColor(red) == SceneColor(red:0,green:0,blue:1,alpha:0.4))
    if MetalPCB3DRenderer.isAvailable {
        // Opaque material ranges are instanced across bodies; translucent ones draw per body so they sort back to front;
        // the override draws the whole mesh.
        let groups = try MetalPCB3DRenderer(scene:source).instanceGroups.map { "\($0.indices) \($0.count) \($0.translucent)" }
        #expect(groups == ["0..<3 1 true","3..<6 1 false","6..<9 1 true","0..<3 1 true","3..<6 1 true","6..<9 1 true","0..<9 1 true"])
    }
    source.meshes = []; source.stack = []; source.barrels = .init(); source.models = Array(source.models.prefix(1))
    var view = PCB3DViewState(); view.yaw = 0; view.elevation = .pi/2; view.distance = 12; view.targetX = 2.5
    let image = try CoreGraphicsPCB3DRenderer.image(scene:source,view:view,width:256,height:256)
    #expect(image.colorSpace?.name == CGColorSpace.sRGB)
    let bytes = try #require(image.dataProvider?.data) as Data
    let shade = 0.45+0.55*0.8660254
    let expectedRed = [UInt8(0.8*shade*255),UInt8(0.2*shade*255),UInt8(0.1*shade*255)]
    #expect(stride(from:0,to:bytes.count,by:4).contains { Array(bytes[$0..<$0+3]) == expectedRed })
    #expect(stride(from:0,to:bytes.count,by:4).contains { bytes[$0] == 0 && bytes[$0+1] == UInt8(shade*255) && bytes[$0+2] == 0 })
}

@MainActor @Test func threeDRejectsIncompleteAndNonfiniteMaterialRanges() throws {
    let mesh = PCB3DModelGeometry(vertices:[SIMD3(0,0,0),SIMD3(1,0,0),SIMD3(0,1,0)],normals:Array(repeating:SIMD3(0,0,1),count:3),indices:[0,1,2])
    var source = PCB3DScene.build(board:Board(),parameters:.init())
    for materials in [[PCB3DModelMaterial(indices:1..<3,color:nil)], [.init(indices:0..<3,color:.init(red:.nan,green:0,blue:0))]] {
        let invalid = PCB3DModelGeometry(vertices:mesh.vertices,normals:mesh.normals,indices:mesh.indices,materials:materials)
        source.models = [.init(geometry:invalid,transform:matrix_identity_double4x4,color:.init(red:1,green:1,blue:1),name:"invalid")]
        #expect(throws:PCBRenderError.self) { try MetalPCB3DRenderer(scene:source) }
        #expect(throws:PCBRenderError.self) { try CoreGraphicsPCB3DRenderer.image(scene:source,view:.init(),width:32,height:32) }
    }
}

@Test func threeDMaskCoversCopperExceptResolvedOpeningsAndSilkStaysOnTop() throws {
    var board = Board()
    let top = PcbLayer(0x01000001), silk = PcbLayer(0x01030006)
    let shape = PadShape(shape:2,sizeX:20_000,sizeY:20_000)
    _ = board.pads.append(.init(header:.init(layer:top),designator:"1",x:25_000,y:75_000,
        top:shape,middle:shape,bottom:shape,holeSize:0,rotation:0,plated:true,stackMode:0,
        mask:.init(solder:-5_000,solderMode:2)))
    _ = board.tracks.append(.init(header:.init(layer:top),startX:70_000,startY:25_000,endX:80_000,endY:25_000,width:5_000))
    _ = board.tracks.append(.init(header:.init(layer:silk),startX:70_000,startY:75_000,endX:80_000,endY:75_000,width:5_000))
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    // Looking straight down with +X right and +Y up; the board is 0.254 mm square.
    var view = PCB3DViewState(); view.yaw = -.pi/2; view.elevation = .pi/2-0.0001; view.distance = 0.5; view.targetZ = scene.thicknessMillimetres
    let image = try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:512,height:512)
    let bytes = try #require(image.dataProvider?.data) as Data
    let focal = 256/tan(Double.pi/8)
    func rgb(_ x:Double,_ y:Double) -> [UInt8] {
        let px = Int(256+(x-50_000)*0.00000254*focal/0.5), py = Int(256-(y-50_000)*0.00000254*focal/0.5)
        return Array(bytes[(py*512+px)*4..<(py*512+px)*4+3])
    }
    #expect(rgb(25_000,75_000)[0] > 150)                        // copper inside the shrunk opening
    #expect(rgb(17_000,75_000)[1] > rgb(17_000,75_000)[0])      // pad edge under the mask
    #expect(rgb(75_000,25_000)[1] > rgb(75_000,25_000)[0])      // track under the mask
    #expect(rgb(75_000,75_000).allSatisfy { $0 > 200 })         // silk above the mask
}

/// Metal keeps native XY: a pad left of and above the centre renders there, not mirrored.
@MainActor @Test func metalThreeDKeepsCopperUnderItsBoardPosition() throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    var board = Board()
    let shape = PadShape(shape:2,sizeX:20_000,sizeY:20_000)
    _ = board.pads.append(.init(header:.init(layer:PcbLayer(0x01000001)),designator:"1",x:25_000,y:75_000,
        top:shape,middle:shape,bottom:shape,holeSize:0,rotation:0,plated:true,stackMode:0))
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    var view = PCB3DViewState(); view.yaw = -.pi/2; view.elevation = .pi/2-0.0001; view.distance = 0.5; view.targetZ = scene.thicknessMillimetres
    let masks = Set(scene.stack.filter { $0.kind == .solderMask }.map(\.layer))
    let image = try MetalPCB3DRenderer(scene:scene).image(frame:.init(view:view,hiddenLayers:masks),width:256,height:256)
    let bytes = try #require(image.dataProvider?.data) as Data
    func copper(_ x:Int,_ y:Int) -> Bool { Double(bytes[(y*256+x)*4+1]) < 0.7*Double(bytes[(y*256+x)*4]) } // row 0 is the image top
    // 0.0635 mm off centre at 0.5 mm distance: 39 px of the 309 px focal length.
    #expect(copper(89,89))
    #expect(!copper(89,167))
}

/// Explode moves rows apart in the shader: the top copper rises with no mesh change.
@MainActor @Test func metalThreeDExplodeSeparatesRowsWithoutRebuild() throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    var board = Board()
    _ = board.tracks.append(.init(header:.init(layer:PcbLayer(0x01000001)),startX:10_000,startY:50_000,endX:90_000,endY:50_000,width:20_000))
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    #expect(scene.explodeGapMillimetres > 0)
    let renderer = try MetalPCB3DRenderer(scene:scene)
    var view = PCB3DViewState(); view.yaw = -.pi/2; view.elevation = 0; view.distance = 1; view.targetZ = scene.thicknessMillimetres/2
    func copperRows(_ explode: Double) throws -> [Int] {
        let bytes = try #require(try renderer.image(frame:.init(view:view,explode:explode),width:128,height:128).dataProvider?.data) as Data
        return (0..<128).filter { y in Double(bytes[(y*128+64)*4+1]) < 0.7*Double(bytes[(y*128+64)*4]) }
    }
    let assembled = try copperRows(0), exploded = try copperRows(1)
    #expect(!assembled.isEmpty && !exploded.isEmpty)
    #expect(exploded.min()! < assembled.min()!) // higher on screen
}

/// A cancelled build stops the GPU upload before the first row and keeps the scene's meshes.
@Test func threeDStackUploadStopsWhenCancelled() throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    var scene = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:10_000))
    #expect(throws:CancellationError.self) { try PCB3DStackBuffers(releasing:&scene,device:device,cancelled:{ true }) }
    #expect(scene.stack.contains { !$0.mesh.indices.isEmpty })
    _ = try PCB3DStackBuffers(releasing:&scene,device:device)
    #expect(scene.stack.allSatisfy { $0.mesh.indices.isEmpty })
}

/// Net highlight in 3D: emphasized nets keep their colour (white highlight, magenta override), everything else is dimmed.
@MainActor @Test func metalThreeDDimsOffNetAndColoursEmphasizedNets() throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    var board = Board()
    let top = PcbLayer(0x01000001), nets = (0..<3).map { board.nets.append(.init(name:"N\($0)")) }
    for (n, y) in zip(nets, [20_000, 50_000, 80_000] as [Int64]) {
        _ = board.tracks.append(.init(header:.init(layer:top,net:n),startX:10_000,startY:y,endX:90_000,endY:y,width:15_000))
    }
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    var view = PCB3DViewState(); view.yaw = -.pi/2; view.elevation = .pi/2-0.0001; view.distance = 0.6; view.targetZ = scene.thicknessMillimetres
    let renderer = try MetalPCB3DRenderer(scene:scene), masks = Set(scene.stack.filter { $0.kind == .solderMask }.map(\.layer))
    func pixels(_ frame: PCB3DFrame) throws -> (Int, Int) -> [Int] {
        let bytes = try #require(try renderer.image(frame:frame,width:128,height:128).dataProvider?.data) as Data
        return { x, y in (0..<3).map { Int(bytes[(y*128+x)*4+$0]) } }
    }
    let plain = try pixels(.init(view:view,hiddenLayers:masks))
    var frame = PCB3DFrame(view:view,hiddenLayers:masks); frame.dimmed = true
    frame.netColors = [.init(1,1,1,1), .zero, .init(1,0,1,1)] // N0 highlighted, N2 overridden
    let lit = try pixels(frame)
    // Image rows: N2 (y 80,000) at 44, N1 at 64, N0 at 80; the board between tracks (row 72) is dielectric.
    let (n0, n1, n2, board_) = ((64, 80), (64, 64), (64, 44), (64, 72))
    #expect(lit(n0.0, n0.1).allSatisfy { $0 > 200 })
    #expect(lit(n2.0, n2.1)[1] < 60 && lit(n2.0, n2.1)[0] > 200 && lit(n2.0, n2.1)[2] > 200)
    #expect(lit(n1.0, n1.1).max()! < plain(n1.0, n1.1).max()! / 2 && lit(board_.0, board_.1).max()! < plain(board_.0, board_.1).max()! / 2)
}

/// Editor-ux I6: a pinch or trackpad zoom in 3D keeps the board point under an off-centre pointer where it is on screen (the
/// renderer's own projection is the oracle).
@MainActor @Test func threeDZoomKeepsTheBoardPointUnderThePointer() {
    var view = PCB3DViewState(); view.reset(radius:20)
    let width = 800.0,height = 500.0
    func screen(_ v: PCB3DViewState) -> SIMD2<Double> {
        let c = SIMD4<Double>(MetalPCB3DRenderer.viewProjection(v,width:width,height:height)*SIMD4<Float>(7,-4,0,1))
        return .init((c.x/c.w+1)*width/2,(1-c.y/c.w)*height/2)
    }
    let pointer = screen(view)
    view.zoom(factor:2,x:pointer.x,y:pointer.y,width:width,height:height)
    #expect(view.distance == 30 && view.targetX != 0)
    #expect(simd_distance(screen(view),pointer) < 0.01)
}

/// Orthographic Top View (lane E e2): straight down with +X right and +Y up as 2D, the bottom mirrored in X as Flip Board; the
/// shorter side spans 2 * distance * tan(pi/8) mm at every depth; the far face stays hidden; Metal draws where the CPU does, and
/// its perspective keeps the eye-direction look-at.
@MainActor @Test func threeDOrthographicTopAndBottomMatch2DOrientationAndScale() throws {
    var board = Board()
    for (layer,y) in [(PcbLayer(0x01000001),Int64(75_000)),(PcbLayer(0x0100FFFF),25_000)] {
        _ = board.tracks.append(.init(header:.init(layer:layer),startX:65_000,startY:y,endX:85_000,endY:y,width:20_000))
    }
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
    let masks = Set(scene.stack.filter { $0.kind == .solderMask }.map(\.layer))
    // Tracks at +X (0.0635 mm), top at +Y, bottom at -Y, 0.1016 mm long with round ends; 512 x 256 px at 0.5 mm distance.
    let scale = 256/(2*0.5*tan(Double.pi/8)), offset = 0.0635*scale, left = 256+0.0127*scale, right = 256+0.1143*scale
    func columns(_ image: CGImage, row: Int) throws -> [Int] {
        let bytes = try #require(image.dataProvider?.data) as Data
        return (0..<512).filter { x in let i = (row*512+x)*4; return bytes[i] > 120 && Double(bytes[i+1]) < 0.7*Double(bytes[i]) }
    }
    var top = PCB3DViewState(); top.distance = 0.5; top.targetZ = scene.thicknessMillimetres/2; top.topView(bottom:false)
    let bottom = top.flipped, up = Int(128-offset), down = Int(128+offset)
    let cpu = try [top,bottom].map { try CoreGraphicsPCB3DRenderer.image(scene:scene,view:$0,width:512,height:256,hiddenLayers:masks) }
    let topRow = try columns(cpu[0],row:up), bottomRow = try columns(cpu[1],row:down)
    let (a,b) = (Double(try #require(topRow.first)),Double(try #require(topRow.last)+1))
    let (c,d) = (Double(try #require(bottomRow.first)),Double(try #require(bottomRow.last)+1))
    #expect(abs(a-left) <= 1 && abs(b-right) <= 1 && abs(c-(512-right)) <= 1 && abs(d-(512-left)) <= 1)
    #expect(try columns(cpu[0],row:down).isEmpty && topRow.allSatisfy { $0 > 256 })
    #expect(try columns(cpu[1],row:up).isEmpty)

    var view = PCB3DViewState(); view.reset(radius:20); view.orbit(dx:0.4,dy:-0.9); view.pan(dx:3,dy:-2)
    let eye = view.position, f = simd_normalize(SIMD3(view.targetX,view.targetY,view.targetZ)-eye)
    let s = simd_normalize(simd_cross(f,SIMD3(0,0,1))), u = simd_cross(s,f), focal = 250/tan(Double.pi/8)
    for p in [SIMD3(7.0,-4,0),SIMD3(-5,6,1.6)] {
        let c = SIMD4<Double>(MetalPCB3DRenderer.viewProjection(view,width:800,height:500)*SIMD4<Float>(SIMD3<Float>(p),1)), r = p-eye
        let screen = SIMD2((c.x/c.w+1)*400,(1-c.y/c.w)*250)
        #expect(simd_distance(screen,SIMD2(400+simd_dot(r,s)*focal/simd_dot(r,f),250-simd_dot(r,u)*focal/simd_dot(r,f))) < 0.05)
    }

    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let renderer = try MetalPCB3DRenderer(scene:scene)
    let gpu = try [top,bottom].map { try renderer.image(frame:.init(view:$0,hiddenLayers:masks),width:512,height:256) }
    for (i,(row,hidden)) in [(up,down),(down,up)].enumerated() {
        let drawn = try columns(gpu[i],row:row), expected = [topRow,bottomRow][i]
        #expect(abs((drawn.first ?? -9)-(expected.first ?? 0)) <= 1 && abs((drawn.last ?? -9)-(expected.last ?? 0)) <= 1)
        #expect(try columns(gpu[i],row:hidden).isEmpty)
    }
}
