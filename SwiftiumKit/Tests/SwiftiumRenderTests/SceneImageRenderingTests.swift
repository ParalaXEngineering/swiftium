import Foundation
import CoreGraphics
import ImageIO
import Testing
import SwiftiumModel
import SwiftiumDerived
@testable import SwiftiumRender

private func whiteStyle() -> PCBRenderStyle { var style = PCBRenderStyle(); style.background = .init(1,1,1,1); return style }
private func fixture() throws -> PCBScene {
    let bytes = Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 128,0,0,128])
    let provider = CGDataProvider(data:bytes as CFData)!
    let image = CGImage(width:2,height:2,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:8,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
    let data = NSMutableData(), destination = CGImageDestinationCreateWithData(data,"public.png" as CFString,1,nil)!
    CGImageDestinationAddImage(destination,image,nil); #expect(CGImageDestinationFinalize(destination))
    let pixels = try SceneImagePixels(encoded:data as Data)
    let doc = DocumentID(), node = SchematicNodeID(doc,0)!
    let object = PCBSceneObject(identity:.schematic(node),layer:.schematic,geometry:.image(.init(pixels:pixels,center:.init(x:20,y:20),size:.init(x:40,y:40))),color:.init(red:1,green:1,blue:1))
    return PCBScene(objects:[object],semanticLayers:[.schematic],bounds:.init(minX:0,minY:0,maxX:40,maxY:40),document:doc)
}
private func rgba(_ image:CGImage,_ x:Int,_ y:Int) -> [UInt8] {
    let context = CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
    let p = context.data!.assumingMemoryBound(to:UInt8.self)+(y*image.width+x)*4
    return Array(UnsafeBufferPointer(start:p,count:4))
}
@Test func imageCGOrientationAlphaAndFlip() throws {
    let scene = try fixture(), view = PCBViewState(center:.init(x:20,y:20),ticksPerPixel:1)
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:40,height:40,style:whiteStyle())
    #expect(rgba(image,5,5) == [255,0,0,255])
    #expect(rgba(image,35,5) == [0,255,0,255])
    #expect(rgba(image,5,35) == [0,0,255,255])
    let alpha = rgba(image,35,35)
    #expect(alpha[0] == 255 && abs(Int(alpha[1])-127) <= 1 && abs(Int(alpha[2])-127) <= 1)
    var flipped = view; flipped.flipped = true
    let flip = try CoreGraphicsPCBRenderer.image(scene:scene,view:flipped,width:40,height:40)
    #expect(rgba(flip,35,5) == [255,0,0,255])
}
@Test @MainActor func imageMetalMatchesCG() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; RGBA image runtime unproven.") }
    let scene = try fixture(), renderer = try MetalPCBRenderer(scene:scene)
    let view = PCBViewState(center:.init(x:20,y:20),ticksPerPixel:1)
    let png = try renderer.png(view:view,width:40,height:40,style:whiteStyle())
    let source = CGImageSourceCreateWithData(png as CFData,nil)!, image = CGImageSourceCreateImageAtIndex(source,0,nil)!
    #expect(rgba(image,5,5) == [255,0,0,255]); #expect(rgba(image,5,35) == [0,0,255,255])
}

@Test func imagePainterOrderAndObjectAlpha() throws {
    var scene = try fixture()
    let view = PCBViewState(center:.init(x:20,y:20),ticksPerPixel:1)
    scene.objects[0].color?.alpha = 0.5
    let faded = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:40,height:40,style:whiteStyle())
    #expect(abs(Int(rgba(faded,5,5)[1])-127) <= 1)
    scene.objects[0].color?.alpha = 1
    let corners = [ScenePoint(x:0,y:0),.init(x:40,y:0),.init(x:40,y:40),.init(x:0,y:40)]
    let cover = PCBSceneObject(identity:scene.objects[0].identity,layer:.schematic,
                              geometry:.polygon(contours:[corners],mesh:try SceneTriangulation.triangulate([corners])),color:.init(red:0,green:0,blue:0))
    scene.objects.append(cover)
    #expect(rgba(try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:40,height:40),5,5) == [0,0,0,255])
    scene.objects.reverse()
    #expect(rgba(try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:40,height:40),5,5) == [255,0,0,255])
    if case .image(let value) = scene.objects[1].geometry {
        scene.objects[1].geometry = .image(.init(pixels:value.pixels,center:value.center,size:value.size,rotation:90))
    }
    #expect(rgba(try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:40,height:40),5,35) == [255,0,0,255])
}
@Test func netProbeTileDimsTheRestAndFramesTheNet() throws {
    let doc = DocumentID(), layer = PcbLayer(0x01000001)
    func track(_ slot: UInt32, y: Double) -> PCBSceneObject {
        PCBSceneObject(identity: PrimitiveRef(.tracks, slot), layer: layer, geometry: .track(start: .init(x: 0, y: y), end: .init(x: 100, y: y), width: 10))
    }
    let scene = PCBScene(objects: [track(0, y: 30), track(1, y: 70)], layers: [layer], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: doc)
    let view = NetProbeRenderer.view(BoundingBox(minX: 0, minY: 0, maxX: 100, maxY: 100), width: 100, height: 100, padding: 0, minimumSpan: 0)
    #expect(view.center.x == 50 && view.center.y == 50 && view.ticksPerPixel == 1)
    let image = try NetProbeRenderer.image(scene: scene, highlight: [.pcb(PrimitiveRef(.tracks, 0))], layer: layer, view: view, width: 100, height: 100)
    // Image rows run top down, world y up: the net (y 30) is row 70, the dimmed track (y 70) row 30.
    func brightness(_ p: [UInt8]) -> Int { Int(p[0]) + Int(p[1]) + Int(p[2]) }
    let net = brightness(rgba(image, 50, 70)), other = brightness(rgba(image, 50, 30))
    #expect(net > 2 * other)
}

/// QV-B 6: a sheet tile beyond the sheet's edge is the theme's paper, not the PCB background faded to grey.
@Test func netProbeSheetTileIsPaperBeyondTheSheet() throws {
    let scene = PCBScene(objects: [], semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
    let view = NetProbeRenderer.view(BoundingBox(minX: 0, minY: 0, maxX: 100, maxY: 100), width: 100, height: 100, padding: 0, minimumSpan: 0)
    let image = try NetProbeRenderer.image(scene: scene, highlight: [], layer: nil, view: view, width: 100, height: 100)
    #expect(Array(rgba(image, 5, 5).prefix(3)) == [255, 255, 255])
}

/// PCB tiles: a net's pad smaller than a pixel still shows (`padSize`), in a strong colour on a blue layer (Bottom); a plane
/// layer's split plane is filled as the net's copper with the other nets' lands cut out as clearances.
@Test func netProbeTilesShowTinyPadsAndFillPlanes() throws {
    let doc = DocumentID(), layer = PcbLayer(0x0100FFFF)
    let pad = PCBSceneObject(identity: PrimitiveRef(.pads, 0), layer: layer, geometry: .pad(center: .init(x: 20, y: 20), size: .init(x: 0.5, y: 0.5), rotation: 0, shape: 1, cornerRadius: 0))
    let via = PCBSceneObject(identity: PrimitiveRef(.vias, 0), layer: layer, geometry: .pad(center: .init(x: 70, y: 70), size: .init(x: 12, y: 12), rotation: 0, shape: 1, cornerRadius: 0))
    let scene = PCBScene(objects: [pad, via], layers: [layer], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: doc)
    let view = NetProbeRenderer.view(BoundingBox(minX: 0, minY: 0, maxX: 100, maxY: 100), width: 100, height: 100, padding: 0, minimumSpan: 0)
    let net: Set<SceneIdentity> = [.pcb(PrimitiveRef(.pads, 0))]
    // Rows run top down, world y up: the pad (y 20) is row 80, the via (y 70) row 30.
    let tile = try NetProbeRenderer.image(scene: scene, highlight: net, layer: layer, view: view, width: 100, height: 100)
    #expect(rgba(tile, 21, 80).prefix(3).allSatisfy { $0 > 190 } && rgba(tile, 50, 50).prefix(3).allSatisfy { $0 < 40 })
    let plane = try NetProbeRenderer.image(scene: scene, highlight: net, layer: layer, view: view, width: 100, height: 100,
                                           planes: [[.init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100)]])
    #expect(rgba(plane, 50, 50).prefix(3).allSatisfy { $0 > 190 } && rgba(plane, 70, 30).prefix(3).allSatisfy { $0 < 40 })
}

/// A plane tile with real drilled lands: the net's via keeps its ring in the plane colour, its drill in the Via Holes colour
/// (editor-ux F4); another net's via is a solid dark clearance, its drill showing no plane either.
@Test func netProbePlaneTilesShowDrillsAndSolidClearances() throws {
    let doc = DocumentID(), layer = PcbLayer(0x01010001)
    func via(_ slot: UInt32, x: Double) -> PCBSceneObject {
        PCBSceneObject(identity: PrimitiveRef(.vias, slot), layer: layer, geometry: .pad(center: .init(x: x, y: 50), size: .init(x: 20, y: 20), rotation: 0, shape: 1, cornerRadius: 0),
                       holes: [.init(center: .init(x: x, y: 50), size: .init(x: 8, y: 8))])
    }
    let scene = PCBScene(objects: [via(0, x: 30), via(1, x: 70)], layers: [layer], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: doc)
    let view = NetProbeRenderer.view(BoundingBox(minX: 0, minY: 0, maxX: 100, maxY: 100), width: 100, height: 100, padding: 0, minimumSpan: 0)
    let tile = try NetProbeRenderer.image(scene: scene, highlight: [.pcb(PrimitiveRef(.vias, 0))], layer: layer, view: view, width: 100, height: 100,
                                          planes: [[.init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100)]])
    // Internal Plane 1 is Altium green, lifted toward white.
    func bright(_ x: Int, _ y: Int) -> Bool { rgba(tile, x, y).prefix(3).allSatisfy { $0 > 120 } }
    func dark(_ x: Int, _ y: Int) -> Bool { rgba(tile, x, y).prefix(3).allSatisfy { $0 < 40 } }
    #expect(bright(50, 20) && bright(37, 50))   // plane, the net's ring
    let hole = PCBPalette.altium.color(for: PCBViewState.viaHoles) * 255
    #expect(zip(rgba(tile, 30, 50).prefix(3), [hole.x, hole.y, hole.z]).allSatisfy { abs(Float($0) - $1) <= 1 })   // its drill
    #expect(dark(70, 50) && dark(77, 50))   // the other via's drill and clearance
}

@Test func componentProbeTilesIncludeSilkAndMechanicalArtwork() throws {
    let top = PcbLayer(0x01000001), silk = PcbLayer(0x01020001), mechanical = PcbLayer(0x01030001)
    let box = BoundingBox(minX: 0, minY: 0, maxX: 100, maxY: 100)
    let objects = [(silk, 30.0), (mechanical, 70.0)].enumerated().map { i, value in
        PCBSceneObject(identity: PrimitiveRef(.tracks, UInt32(i)), layer: value.0,
                       geometry: .track(start: .init(x: 0, y: value.1), end: .init(x: 100, y: value.1), width: 10))
    }
    let scene = PCBScene(objects: objects, layers: [top, silk, mechanical],
                         bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
    let view = NetProbeRenderer.view(box, width: 100, height: 100, padding: 0, minimumSpan: 0)
    let selected = Set(objects.map(\.identity))
    let component = try NetProbeRenderer.image(scene: scene, highlight: selected, layer: top, view: view, width: 100, height: 100, componentArtwork: true)
    let net = try NetProbeRenderer.image(scene: scene, highlight: selected, layer: top, view: view, width: 100, height: 100)
    for y in [30, 70] {
        #expect(rgba(component, 50, y).prefix(3).allSatisfy { $0 > 120 })
        #expect(rgba(net, 50, y).prefix(3).allSatisfy { $0 < 40 })
    }
}
