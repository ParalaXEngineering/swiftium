import Metal
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

private func selectionOrderFixture() -> (PCBScene, [PCBScene]) {
    let document = DocumentID(), top = SceneLayer.pcb(PcbLayer(0x0100_0001)), other = SceneLayer.pcb(PcbLayer(0x0100_0002))
    let bounds = SceneBounds(minX: -100_000, minY: -100_000, maxX: 100_000, maxY: 100_000)
    func pad(_ slot: UInt32, _ layer: SceneLayer, _ x: Double, _ size: Double, _ color: SceneColor) -> PCBSceneObject {
        .init(identity: .pcb(.init(.pads, slot)), layer: layer, geometry: .pad(center: .init(x: x, y: 0), size: .init(x: size, y: size), rotation: 0, shape: 2, cornerRadius: 0), color: color)
    }
    let native = pad(0, top, 0, 160_000, .init(red: 1, green: 0, blue: 0))
    let handles = [pad(1, .schematic, 0, 20_000, .init(red: 0, green: 0, blue: 0)), pad(2, .schematic, 50_000, 20_000, .init(red: 0, green: 0, blue: 0))]
    let schematic = pad(3, .schematic, 50_000, 30_000, .init(red: 0, green: 0, blue: 1))
    let base = PCBScene(objects: [], semanticLayers: [top, other], bounds: bounds, document: document)
    return (base, [[native], handles, [schematic]].map { PCBScene(objects: $0, semanticLayers: [top, other, .schematic], bounds: bounds, document: document) })
}

@Test(arguments: [0, 1, 2]) func orderedCGSelectionsKeepNativeHandlesVisibleAndSchematicEditsLast(current: Int) throws {
    let (base, groups) = selectionOrderFixture()
    var view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 2_000)
    view.currentLayer = current == 0 ? nil : PcbLayer(current == 1 ? 0x0100_0001 : 0x0100_0002)
    let ordered = try CoreGraphicsPCBRenderer.image(scene: base, view: view, width: 100, height: 100, dim: nil, overlay: nil, selectionScenes: groups)
    #expect(try pixel(ordered, 50, 50).prefix(3).allSatisfy { $0 < 40 })
    let blue = try pixel(ordered, 75, 50)
    #expect(blue[2] > 200 && blue[0] < 40 && blue[1] < 40)
    let combined = PCBScene(objects: groups.flatMap(\.objects), semanticLayers: base.layers + [.schematic], bounds: base.bounds, document: base.document)
    let legacy = try CoreGraphicsPCBRenderer.image(scene: base, view: view, width: 100, height: 100, dim: nil, overlay: nil, selection: combined)
    #expect(try pixel(legacy, 50, 50)[0] > 200)
}

@MainActor @Test(arguments: [0, 1, 2]) func orderedMetalSelectionsMatchCGAcrossCurrentLayers(current: Int) throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal unavailable; ordered overlay pixel parity unproven") }
    let (base, groups) = selectionOrderFixture()
    var view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 2_000)
    view.currentLayer = current == 0 ? nil : PcbLayer(current == 1 ? 0x0100_0001 : 0x0100_0002)
    let renderer = try MetalPCBRenderer(scene: base)
    let overlays = groups.map { group in let batch = MetalOverlayBatch(device: renderer.device); batch.set(group.objects); return batch }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 100, height: 100, mipmapped: false)
    descriptor.usage = [.renderTarget]; descriptor.storageMode = .shared
    let target = try #require(renderer.device.makeTexture(descriptor: descriptor))
    let frame = try renderer.draw(to: target, view: view, overlays: overlays)
    frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    let cg = try CoreGraphicsPCBRenderer.image(scene: base, view: view, width: 100, height: 100, dim: nil, overlay: nil, selectionScenes: groups)
    for x in [50, 75] {
        var value = [UInt8](repeating: 0, count: 4)
        target.getBytes(&value, bytesPerRow: 4, from: MTLRegionMake2D(x, 50, 1, 1), mipmapLevel: 0)
        value.swapAt(0, 2)
        #expect(try value == pixel(cg, x, 50))
    }
}

@MainActor @Test func generatedColdVectorGlyphEncodeTiming() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; cold vector glyph timing unmeasured") }
    let document = DocumentID()
    let objects = (0..<100).map { index in
        PCBSceneObject(identity: .schematic(SchematicNodeID(document, UInt32(index))!), layer: .schematic,
            geometry: .text(.init(anchor: .init(x: Double(index % 10) * 2_000_000, y: Double(index / 10) * 1_500_000), height: 1_000_000,
                strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "R\(index)", justification: 0)))
    }
    let scene = PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 21_000_000, maxY: 15_000_000), document: document)
    let renderer = try MetalPCBRenderer(scene: scene)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1100, height: 800, mipmapped: false)
    descriptor.usage = [.renderTarget]
    let target = try #require(renderer.device.makeTexture(descriptor: descriptor))
    let view = PCBViewState(center: .init(x: 10_000_000, y: 7_000_000), ticksPerPixel: 20_000)
    let cold = try renderer.draw(to: target, view: view); cold.commandBuffer.commit(); cold.commandBuffer.waitUntilCompleted()
    let warm = try renderer.draw(to: target, view: view); warm.commandBuffer.commit(); warm.commandBuffer.waitUntilCompleted()
    #expect(renderer.lastVectorTexts > 0)
    print("Generated100-label vector glyph encode (Debug): cold \(cold.cpuEncodeMilliseconds) ms, warm \(warm.cpuEncodeMilliseconds) ms")
}

private func boardScene(overlap: Bool = false, hole: Bool = false) -> PCBScene {
    let layer = PcbLayer(0x01000001)
    let holes: [SceneHole] = hole ? [.init(center:.init(x:0,y:0),size:.init(x:16,y:16))] : []
    var objects = [PCBSceneObject(identity:PrimitiveRef(.pads,0),layer:layer,
        geometry:.pad(center:.init(x:0,y:0),size:.init(x:40,y:40),rotation:0,shape:1,cornerRadius:0),holes:holes)]
    if overlap { objects.append(PCBSceneObject(identity:PrimitiveRef(.tracks,0),layer:layer,
        geometry:.track(start:.init(x:-30,y:0),end:.init(x:30,y:0),width:10))) }
    return PCBScene(objects:objects,layers:[layer],bounds:.init(minX:-35,minY:-20,maxX:35,maxY:20),document:DocumentID())
}
private func pixel(_ image: CGImage,_ x: Int,_ y: Int) throws -> [UInt8] {
    let data = try #require(image.dataProvider?.data)
    let pointer = try #require(CFDataGetBytePtr(data))
    let offset = y*image.bytesPerRow+x*4
    return (0..<4).map {pointer[offset+$0]}
}
@Test func quantilesUseNearestRank() {
    #expect(PCBRenderBenchmark.quantile([4,1,3,2],0.5)==2)
    #expect(PCBRenderBenchmark.quantile([4,1,3,2],0.99)==4)
}
@Test func layerOpacityAppliedOnceAcrossOverlap() throws {
    let view = PCBViewState(center:ScenePoint(x:0,y:0),ticksPerPixel:1)
    let a = try CoreGraphicsPCBRenderer.image(scene:boardScene(),view:view,width:100,height:100)
    let b = try CoreGraphicsPCBRenderer.image(scene:boardScene(overlap:true),view:view,width:100,height:100)
    #expect(try pixel(a,50,50)==pixel(b,50,50))
    #expect(try pixel(a,50,50) != pixel(a,2,2))
}
@Test func intrinsicHoleDoesNotEraseAnotherObject() throws {
    let view = PCBViewState(center:ScenePoint(x:0,y:0),ticksPerPixel:1)
    // Monochrome (masks) paints no hole colours over the cut.
    var mono = PCBRenderStyle(); mono.monochrome = true
    let hole = try CoreGraphicsPCBRenderer.image(scene:boardScene(hole:true),view:view,width:100,height:100,style:mono)
    let union = try CoreGraphicsPCBRenderer.image(scene:boardScene(overlap:true,hole:true),view:view,width:100,height:100,style:mono)
    #expect(try pixel(hole,50,50)==pixel(hole,2,2))
    #expect(try pixel(union,50,50) != pixel(union,2,2))
}
@Test func interleavedObjectsFollowDeclaredLayerOrderAndVisibility() throws {
    let red = PcbLayer(1), blue = PcbLayer(2), absent = PcbLayer(3)
    func object(_ slot: UInt32, _ layer: PcbLayer, _ color: SceneColor) -> PCBSceneObject {
        .init(identity:.pcb(.init(.pads,slot)),layer:.pcb(layer),
              geometry:.pad(center:.init(x:0,y:0),size:.init(x:40,y:40),rotation:0,shape:2,cornerRadius:0),color:color)
    }
    let scene = PCBScene(objects:[object(0,blue,.init(red:0,green:0,blue:1)),
                                  object(1,red,.init(red:1,green:0,blue:0)),
                                  object(2,blue,.init(red:0,green:1,blue:0))],
                         layers:[red,absent,blue],bounds:.empty,document:DocumentID())
    var view = PCBViewState()
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100)
    #expect(try pixel(image,50,50) == [0,0,255,255])
    view.hiddenLayers.insert(blue)
    view.hiddenLayers.insert(absent)
    let hidden = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100)
    #expect(try pixel(hidden,50,50) == [255,0,0,255])
}
/// DF-1250: a `.tint` object paints first as its own step in the layer's style colour at `tintAlpha`.
@Test func aTintObjectPaintsFirstAtTheTintAlpha() throws {
    let layer = PcbLayer(1)
    var fill = PCBSceneObject(identity:.polygon(0),layer:.pcb(layer),geometry:.track(start:.init(x:0,y:0),end:.init(x:10,y:0),width:4))
    fill.blendMode = .tint
    let line = PCBSceneObject(identity:.polygon(0),layer:.pcb(layer),geometry:.track(start:.init(x:0,y:0),end:.init(x:10,y:0),width:4))
    let scene = PCBScene(objects:[fill,line],layers:[layer],bounds:.empty,document:DocumentID())
    let style = PCBRenderStyle(), view = PCBViewState()
    let steps = CoreGraphicsPCBRenderer.paintSteps(scene:scene,view:view,style:style).steps
    guard steps.count == 2, case let .group(tintColor, tint) = steps[0], case let .group(color, rest) = steps[1] else { Issue.record("steps \(steps)"); return }
    #expect(tint == [0] && rest == [1])
    #expect(color == style.color(for:layer,in:view))
    #expect(tintColor.w == color.w * PCBSceneObject.tintAlpha && tintColor.x == color.x)
}
@Test func pngEncodesAndInvalidSizesRefused() throws {
    let scene=boardScene(),view=PCBViewState(center:ScenePoint(x:0,y:0),ticksPerPixel:1)
    let data=try CoreGraphicsPCBRenderer.png(scene:scene,view:view,width:64,height:64)
    let source=try #require(CGImageSourceCreateWithData(data as CFData,nil))
    #expect(CGImageSourceCreateImageAtIndex(source,0,nil)?.width==64)
    #expect(throws:PCBRenderError.self) {try CoreGraphicsPCBRenderer.png(scene:scene,view:view,width:0,height:64)}
}
@Test @MainActor func metalOffscreenOrExplicitlyUnavailable() throws {
    guard MetalPCBRenderer.isAvailable else {try Test.cancel("Metal GPU unavailable in this process; no GPU evidence.")}
    let scene=boardScene(),view=PCBViewState(center:ScenePoint(x:0,y:0),ticksPerPixel:1)
    let data=try PCBRendering.png(scene:scene,view:view,width:64,height:64,backend:.metal)
    #expect(!data.isEmpty)
    let report=try PCBRendering.benchmark(scene:scene,view:view,width:64,height:64,frames:4)
    #expect(report.gpuP99Milliseconds != nil)
}

@Test func cameraMapsPositiveWorldYToTopOfPNG() throws {
    let layer=PcbLayer(1)
    let scene=PCBScene(objects:[.init(identity:.init(.tracks,0),layer:layer,geometry:.track(start:.init(x:-10,y:30),end:.init(x:10,y:30),width:6))],layers:[layer],bounds:.init(minX:-10,minY:27,maxX:10,maxY:33),document:DocumentID())
    let image=try CoreGraphicsPCBRenderer.image(scene:scene,view:.init(ticksPerPixel:1),width:100,height:100)
    #expect(try pixel(image,50,20) != pixel(image,2,2))
    #expect(try pixel(image,50,80) == pixel(image,2,2))
}

@Test func disclosedPlatformTextIsVisible() throws {
    let layer=PcbLayer(1)
    let text=SceneText(anchor:.init(x:-20,y:0),height:20,strokeWidth:1,rotation:0,mirrored:false,kind:0,font:"",text:"TEST")
    let scene=PCBScene(objects:[.init(identity:.init(.texts,0),layer:layer,geometry:.text(text))],layers:[layer],bounds:.init(minX:-20,minY:0,maxX:40,maxY:20),document:DocumentID())
    let image=try CoreGraphicsPCBRenderer.image(scene:scene,view:.init(ticksPerPixel:1),width:100,height:100)
    let background=try pixel(image,2,2)
    var ink=0
    for y in 20..<55 {for x in 20..<95 {if try pixel(image,x,y) != background {ink += 1}}}
    #expect(ink>100)
}

/// Vector glyphs only when every inked glyph has an outline: an emoji keeps the whole text on the raster path; spaces do not count.
@Test func vectorTextFallsBackWhenAGlyphHasNoOutline() {
    func text(_ value: String) -> SceneText { SceneText(anchor:.init(x:0,y:0),height:400,strokeWidth:1,rotation:0,mirrored:false,kind:0,font:"",text:value) }
    #expect(text("A B").outlineMesh() != nil)
    #expect(text("A\u{1F600}").outlineMesh() == nil)
}

/// A "T" has its widest ink row at the top: guards against a vertically flipped glyph raster on either backend.
@Test @MainActor func textGlyphsAreUprightOnBothBackends() throws {
    let layer=PcbLayer(1)
    let text=SceneText(anchor:.init(x:-20,y:-20),height:40,strokeWidth:1,rotation:0,mirrored:false,kind:0,font:"",text:"T")
    let scene=PCBScene(objects:[.init(identity:.init(.texts,0),layer:layer,geometry:.text(text))],layers:[layer],bounds:.init(minX:-20,minY:-20,maxX:20,maxY:20),document:DocumentID())
    func widestRowIsInTopHalf(_ image: CGImage) throws -> Bool {
        let background=try pixel(image,2,2)
        var rows:[(y:Int,ink:Int)]=[]
        for y in 0..<100 { var ink=0; for x in 0..<100 where try pixel(image,x,y) != background { ink+=1 }; if ink>0 { rows.append((y,ink)) } }
        guard let first=rows.first, let last=rows.last, let widest=rows.max(by:{$0.ink<$1.ink}) else { return false }
        return widest.y < (first.y+last.y)/2
    }
    let view=PCBViewState(ticksPerPixel:1)
    #expect(try widestRowIsInTopHalf(CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100)))
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; glyph orientation unproven.") }
    let png=try PCBRendering.png(scene:scene,view:view,width:100,height:100,backend:.metal)
    let image=try #require(CGImageSourceCreateWithData(png as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) })
    #expect(try widestRowIsInTopHalf(image))
}

@Test func electricalFramingExcludesSheetAnnotations() {
    let copper=PcbLayer(0x01000001), mechanical=PcbLayer(0x01020001)
    let objects:[PCBSceneObject] = [
        .init(identity:.init(.tracks,0),layer:copper,geometry:.track(start:.init(x:0,y:0),end:.init(x:10,y:0),width:2)),
        .init(identity:.init(.tracks,1),layer:mechanical,geometry:.track(start:.init(x:1000,y:0),end:.init(x:2000,y:0),width:2))]
    let scene=PCBScene(objects:objects,layers:[copper,mechanical],bounds:.init(minX:-1,minY:-1,maxX:2001,maxY:1),document:DocumentID())
    #expect(scene.electricalBounds.maxX==11)
    #expect(scene.bounds.maxX==2001)
}

@Test func displayAnglesNormalizeAndOverflowIsExplicit() throws {
    #expect(SceneAngle.rotation(-90)==270)
    let wrapped=try #require(SceneAngle.arc(start:350,end:10))
    #expect(wrapped.start==350 && wrapped.end==370)
    #expect(SceneAngle.arc(start:0,end:1e100)==nil)
    #expect(throws:PCBRenderError.self) {try renderRotation(1e100)}
    var board=Board()
    board.arcs.append(Arc(header:.init(layer:PcbLayer(0x01000001)),centerX:0,centerY:0,radius:20,startAngle:0,endAngle:1e100,width:2))
    let scene=PCBScene(board:board)
    #expect(scene.objects.isEmpty)
    #expect(scene.issues.contains {$0.message.contains("Unsupported display angle")})
}

@Test func extremeOriginsAreRefusedBeforeGPUFloatQuantization() throws {
    try validateMetalPrecision(.init(minX:40_000_000,minY:30_000_000,maxX:40_000_100,maxY:30_000_100),.init(center:.init(x:40_000_050,y:30_000_050),ticksPerPixel:1))
    #expect(throws:PCBRenderError.self) {
        try validateMetalPrecision(.init(minX:0x1p50,minY:0,maxX:0x1p50+10,maxY:10),.init(center:.init(x:0x1p50+5,y:5),ticksPerPixel:0.001))
    }
}

private func coverageScene() throws -> PCBScene {
    let p = { (x: Double,y: Double) in ScenePoint(x:x,y:y) }
    let contours = [[p(-30,-30),p(30,-30),p(30,30),p(-30,30)], [p(-10,-10),p(10,-10),p(10,10),p(-10,10)]]
    let layer=PcbLayer(0x01000001)
    var scene=boardScene(hole:true)
    scene.objects.append(.init(identity:PrimitiveRef(.regions,0),layer:layer,geometry:.polygon(contours:contours,mesh:try SceneTriangulation.coverageFallback(contours))))
    return scene
}
private func checkArtworkAndCoverage(_ render: (PCBScene, PCBViewState) throws -> CGImage) throws {
    let preview=PCBViewState()
    var artwork=preview; artwork.showDrillHoles=false
    var viaScene=boardScene(hole:true)
    viaScene.objects[0].identity = .pcb(PrimitiveRef(.vias,0))
    let viaPreview=try render(viaScene,preview), viaArtwork=try render(viaScene,artwork)
    // Preview: drills in the Via Holes and Pad Holes colours, over the cut copper (editor-ux F4).
    #expect(try pixel(viaPreview,50,50) != pixel(viaPreview,2,2) && pixel(viaPreview,50,50) != pixel(viaPreview,35,50))
    #expect(try pixel(viaArtwork,50,50) != pixel(viaArtwork,2,2))
    let pad=try render(boardScene(hole:true),preview)
    let copper=try render(boardScene(hole:true),artwork)
    #expect(try pixel(pad,50,50) != pixel(pad,2,2) && pixel(pad,50,50) != pixel(viaPreview,50,50))
    #expect(try pixel(copper,50,50) != pixel(copper,2,2))
    let contour=try render(coverageScene(),artwork)
    // Polygon hole remains clear of the region; copper pad still covers its own drill.
    #expect(try pixel(contour,50,50) != pixel(contour,2,2))
    var regionScene = try coverageScene(); regionScene.objects = [regionScene.objects.last!]
    let ringOnly=try render(regionScene,artwork)
    #expect(try pixel(ringOnly,50,50)==pixel(ringOnly,2,2))
    #expect(try pixel(ringOnly,75,50) != pixel(ringOnly,2,2))
    if case var .polygon(contours,_) = regionScene.objects[0].geometry {
        contours.append([.init(x:-4,y:-4),.init(x:4,y:-4),.init(x:4,y:4),.init(x:-4,y:4)])
        regionScene.objects[0].geometry = .polygon(contours:contours,mesh:try SceneTriangulation.coverageFallback(contours))
    }
    let nested=try render(regionScene,artwork)
    #expect(try pixel(nested,50,50) != pixel(nested,2,2))
    #expect(try pixel(nested,57,50) == pixel(nested,2,2))
    let shifted=[[ScenePoint(x:-20,y:10),.init(x:20,y:10),.init(x:20,y:35),.init(x:-20,y:35)]]
    regionScene.objects[0].geometry = .polygon(contours:shifted,mesh:try SceneTriangulation.coverageFallback(shifted))
    var flipped=artwork; flipped.flipped=true
    let shiftedImage=try render(regionScene,flipped)
    #expect(try pixel(shiftedImage,50,25) != pixel(shiftedImage,2,2))
    #expect(try pixel(shiftedImage,50,75) == pixel(shiftedImage,2,2))
}
@Test func artworkCGKeepsRegionHolesAndFillsDrillFlashes() throws {
    try checkArtworkAndCoverage { scene,view in try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100) }
}
@Test @MainActor func artworkMetalKeepsRegionHolesAndFillsDrillFlashes() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; artwork and coverage runtime unproven.") }
    try checkArtworkAndCoverage { scene,view in
        let data=try MetalPCBRenderer(scene:scene).png(view:view,width:100,height:100)
        let source=try #require(CGImageSourceCreateWithData(data as CFData,nil))
        return try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
    }
}

@Test func retainedCoverageRasterHasCorrectCameraAndCullsOffscreenPaths() throws {
    let contours=[[ScenePoint(x:-20,y:10),.init(x:20,y:10),.init(x:20,y:35),.init(x:-20,y:35)]]
    let view=PCBViewState()
    let image=try #require(try contourCoverageImage([contours],view:view,width:100,height:100))
    #expect(throws:PCBRenderError.self) { try contourCoverageImage([contours],view:view,width:100,height:100,byteBudget:1) }
    #expect(try pixel(image,50,25)[3]==255)
    #expect(try pixel(image,50,75)[3]==0)
    #expect(try contourCoverageImage([contours],view:.init(center:.init(x:1000,y:1000)),width:100,height:100)==nil)
}

@Test func schematicPainterOrderKeepsPerObjectColors() throws {
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    let scene = SemanticScene(objects:[
        .init(identity:.schematic(id),layer:.schematic,geometry:.pad(center:.init(x:0,y:0),size:.init(x:60,y:60),rotation:0,shape:2,cornerRadius:0),color:.init(red:1,green:0,blue:0)),
        .init(identity:.schematic(id),layer:.schematic,geometry:.pad(center:.init(x:0,y:0),size:.init(x:20,y:20),rotation:0,shape:2,cornerRadius:0),color:.init(red:0,green:0,blue:1))
    ],semanticLayers:[.schematic],bounds:.init(minX:-30,minY:-30,maxX:30,maxY:30),document:document)
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:.init(),width:100,height:100)
    let center = try pixel(image,50,50), outer = try pixel(image,30,50)
    #expect(center == [0,0,255,255])
    #expect(outer == [255,0,0,255])
}
@Test func schematicTextJustificationUsesTypographicAnchor() {
    let text = SceneText(anchor:.init(x:0,y:0),height:20,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"Anchor",justification:8)
    let line = textLine(text,pixelHeight:20), offset = textAnchorOffset(text,line)
    #expect(offset.x < -30 && offset.y < -10)
}

@Test func schematicSourceHeightUsesFontCellRatherThanEm() {
    for name in ["Times New Roman","Arial","FontThatDoesNotExist"] {
        for bold in [false,true] {
            let text = SceneText(anchor:.init(x:123,y:456),height:72,strokeWidth:0,rotation:0,
                mirrored:false,kind:1,font:name,text:"Åg 中文",justification:6,bold:bold)
            let font = text.coreTextFont(pixelHeight:72)
            #expect(abs(CTFontGetAscent(font)+CTFontGetDescent(font)-72) < 0.00001)
            #expect(CTLineGetTypographicBounds(text.coreTextLine(pixelHeight:72),nil,nil,nil).isFinite)
            #expect(text.anchor == ScenePoint(x:123,y:456))
        }
    }
    let pcb = SceneText(anchor:.init(x:0,y:0),height:72,strokeWidth:0,rotation:0,
                        mirrored:false,kind:1,font:"Arial",text:"PCB")
    #expect(CTFontGetSize(pcb.coreTextFont(pixelHeight:72)) == 72)
}

@Test func schematicTextSourceClipLimitsPixelsAndCharacterCells() throws {
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    var text = SceneText(anchor:.init(x:-20,y:20),height:24,strokeWidth:0,rotation:0,
                         mirrored:false,kind:1,font:"Arial",text:"MMMM",justification:6)
    text.clipBounds = .init(minX:0,minY:-12,maxX:12,maxY:0)
    let scene = SemanticScene(objects:[.init(identity:.schematic(id),layer:.schematic,
        geometry:.text(text),color:.init(red:1,green:1,blue:1))],semanticLayers:[.schematic],bounds:.empty,document:document)
    var style = PCBRenderStyle(); style.background = .init(0,0,0,1)
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:.init(),width:100,height:100,style:style)
    var ink = 0
    for y in 0..<100 { for x in 0..<100 where try pixel(image,x,y)[0] > 0 {
        ink += 1
        #expect((30..<42).contains(x) && (30..<42).contains(y))
    } }
    #expect(ink > 0)
    let cells = renderedTextCharacters(text)
    #expect(cells.count == 1)
    #expect(cells.allSatisfy { $0.1.minX >= -20 && $0.1.maxX <= -8 && $0.1.minY >= 8 && $0.1.maxY <= 20 })
}

@Test func schematicDirectDrawingMatchesPCBGeometryOrientation() throws {
    let document = DocumentID(), id = SchematicNodeID(document,0)!, layer = PcbLayer(1)
    let geometry = SceneGeometry.track(start:.init(x:-20,y:25),end:.init(x:10,y:25),width:4)
    let pcb = PCBScene(objects:[.init(identity:.init(.tracks,0),layer:layer,geometry:geometry)],layers:[layer],bounds:.empty,document:document)
    let schematic = SemanticScene(objects:[.init(identity:.schematic(id),layer:.schematic,geometry:geometry,color:.init(red:1,green:1,blue:1))],semanticLayers:[.schematic],bounds:.empty,document:document)
    var style = PCBRenderStyle(); style.monochrome = true; style.opacity = 1; style.background = .init(0,0,0,1)
    let a = try CoreGraphicsPCBRenderer.image(scene:pcb,view:.init(),width:100,height:100,style:style)
    let b = try CoreGraphicsPCBRenderer.image(scene:schematic,view:.init(),width:100,height:100,style:style)
    #expect(try pixel(a,45,25) == pixel(b,45,25))
    #expect(try pixel(a,45,75) == pixel(b,45,75))
    #expect(try pixel(b,45,25) != pixel(b,45,75))
}

@Test func metalOpaquePainterPlanPreservesOrderAndBoundsMaskExceptions() throws {
    let document = DocumentID()
    func object(_ slot: UInt32,_ color: SceneColor) -> PCBSceneObject {
        .init(identity:.schematic(SchematicNodeID(document,slot)!),layer:.schematic,
              geometry:.pad(center:.init(x:0,y:0),size:.init(x:20,y:10),rotation:0,shape:2,cornerRadius:0),color:color)
    }
    let red = object(0,.init(red:1,green:0,blue:0))
    let blue = object(1,.init(red:0,green:0,blue:1,alpha:0.5))
    let green = object(2,.init(red:0,green:1,blue:0))
    let objects = [red,blue,green,red]
    let plan = metalPaintingPlan(objects)
    #expect(plan == [.init(indices:0..<1,direct:true),.init(indices:1..<2,direct:false),.init(indices:2..<4,direct:true)])
    #expect(plan.flatMap { Array($0.indices) }.map { objects[$0].identity } == objects.map(\.identity))
    // Independent source-over interior reference: red followed by half-opacity blue is purple.
    let colors = plan.flatMap { Array($0.indices) }.prefix(2).map { objects[$0].color!.rgba }
    let result = colors.reduce(SIMD4<Float>(0,0,0,1)) { dst, src in
        .init(src.x*src.w+dst.x*(1-src.w),src.y*src.w+dst.y*(1-src.w),src.z*src.w+dst.z*(1-src.w),1)
    }
    #expect(result == SIMD4<Float>(0.5,0,0.5,1))
    #expect(metalScissor(metalObjectBounds(blue),view:.init(),width:100,height:100) == .init(x:38,y:43,width:24,height:14))
    #expect(metalScissor(metalObjectBounds(blue),view:.init(center:.init(x:1000,y:0)),width:100,height:100) == nil)
    let opaque = metalPaintingPlan(Array(repeating:red,count:2347))
    #expect(opaque == [.init(indices:0..<2347,direct:true)]) // One target pass plus clear, formerly 4,695 passes.
    var fallback = red
    fallback.geometry = .polygon(contours:[],mesh:.init(vertices:[],indices:[],isCoverageFallback:true))
    #expect(!metalUsesDirectPainting(fallback))
    #expect(!metalUsesDirectPainting(boardScene().objects[0]))
    var invalid = red; invalid.color?.alpha = .nan
    #expect(throws:PCBRenderError.self) { try validateMetalObject(invalid) }
    #expect(MemoryLayout<SIMD4<Float>>.stride == 16)
}

@Test @MainActor func metalOrderedColorsOrExplicitlyUnavailable() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; ordered GPU compositing remains unproven.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    let objects: [PCBSceneObject] = [
        .init(identity:.schematic(id),layer:.schematic,geometry:.pad(center:.init(x:0,y:0),size:.init(x:60,y:60),rotation:0,shape:2,cornerRadius:0),color:.init(red:1,green:0,blue:0)),
        .init(identity:.schematic(id),layer:.schematic,geometry:.pad(center:.init(x:0,y:0),size:.init(x:20,y:20),rotation:0,shape:2,cornerRadius:0),color:.init(red:0,green:0,blue:1,alpha:0.5))
    ]
    let scene = SemanticScene(objects:objects,semanticLayers:[.schematic],bounds:.init(minX:-30,minY:-30,maxX:30,maxY:30),document:document)
    let data = try MetalPCBRenderer(scene:scene).png(view:.init(),width:100,height:100)
    let source = try #require(CGImageSourceCreateWithData(data as CFData,nil)), image = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
    let center = try pixel(image,50,50), outer = try pixel(image,30,50)
    // PNG GPU readback is BGRA on little-endian hosts; compare red/blue symmetrically.
    #expect(abs(Int(center[0])-128) <= 1 && center[1] == 0 && abs(Int(center[2])-128) <= 1 && center[3] == 255)
    #expect(outer[1] == 0 && max(outer[0],outer[2]) == 255 && min(outer[0],outer[2]) == 0)
}

@Test func metalOpacityBoundariesAreExplicit() throws {
    var style = PCBRenderStyle()
    style.opacity = 0; try validateMetalStyle(style)
    style.opacity = 1; try validateMetalStyle(style)
    for value in [Double.nan,Double.infinity,-0.1,1.1] {
        style.opacity = value
        #expect(throws:PCBRenderError.self) { try validateMetalStyle(style) }
    }
    style.opacity = 1; style.background.x = .nan
    #expect(throws:PCBRenderError.self) { try validateMetalStyle(style) }
    let document = DocumentID()
    var object = PCBSceneObject(identity:.schematic(SchematicNodeID(document,0)!),layer:.schematic,
        geometry:.track(start:.init(x:0,y:0),end:.init(x:10,y:0),width:2),color:.init(red:1,green:0,blue:0,alpha:0))
    try validateMetalObject(object)
    #expect(!metalUsesDirectPainting(object))
    for value in [Float.nan,Float.infinity,-0.1,1.1] {
        object.color?.alpha = value
        #expect(throws:PCBRenderError.self) { try validateMetalObject(object) }
    }
}

@Test func octagonalPadMatchesQuarterShortSideChamfer() throws {
    let layer = PcbLayer(0x01000001)
    let geometry = SceneGeometry.pad(center:.init(x:0,y:0),size:.init(x:200,y:160),rotation:0,shape:3,cornerRadius:0)
    let object = PCBSceneObject(identity:PrimitiveRef(.pads,0),layer:layer,geometry:geometry)
    let scene = PCBScene(objects:[object],layers:[layer],bounds:.init(minX:-100,minY:-80,maxX:100,maxY:80),document:DocumentID())
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:.init(center:.init(x:0,y:0),ticksPerPixel:1),width:240,height:200)
    let foreground = try pixel(image,120,100), background = try pixel(image,0,0)
    // The 2 x 1.6 mm OpenRex Gerber octagon has 0.4 mm chamfers on both axes.
    for y in stride(from:5,to:195,by:10) {
        for x in stride(from:5,to:235,by:10) {
            let dx = abs(Double(x)+0.5-120), dy = abs(Double(y)+0.5-100)
            if abs(dx+dy-140) < 2 { continue } // Exclude antialiased diagonal boundary samples.
            let inside = dx < 100 && dy < 80 && dx+dy < 140
            #expect(try pixel(image,x,y) == (inside ? foreground : background))
        }
    }
    let corners = geometry.boundsCorners
    #expect(Set(corners) == Set([ScenePoint(x:-60,y:-80),.init(x:60,y:-80),.init(x:100,y:-40),.init(x:100,y:40),.init(x:60,y:80),.init(x:-60,y:80),.init(x:-100,y:40),.init(x:-100,y:-40)]))
}

@Test func schematicFontFamilyAndTraitsReachCoreText() throws {
    let normal = SceneText(anchor:.init(x:0,y:0),height:20,strokeWidth:0,rotation:0,mirrored:false,
                           kind:1,font:"Times New Roman",text:"Wide",justification:0)
    var bold = normal; bold.bold = true
    let normalLine = textLine(normal,pixelHeight:20), boldLine = textLine(bold,pixelHeight:20)
    let normalRuns = CTLineGetGlyphRuns(normalLine) as! [CTRun]
    let boldRuns = CTLineGetGlyphRuns(boldLine) as! [CTRun]
    let font = (CTRunGetAttributes(normalRuns[0]) as NSDictionary)[kCTFontAttributeName] as! CTFont
    let boldFont = (CTRunGetAttributes(boldRuns[0]) as NSDictionary)[kCTFontAttributeName] as! CTFont
    #expect((CTFontCopyFamilyName(font) as String).contains("Times"))
    #expect(CTFontGetSymbolicTraits(boldFont).contains(.boldTrait))
    #expect(renderedTextCharacters(normal).map(\.0).joined() == "Wide")
    var pcb = normal; pcb.justification = nil
    let pcbFont = ((CTRunGetAttributes((CTLineGetGlyphRuns(textLine(pcb,pixelHeight:20)) as! [CTRun])[0]) as NSDictionary)[kCTFontAttributeName] as! CTFont)
    #expect((CTFontCopyFamilyName(pcbFont) as String).contains("Times"))
    pcb.kind = 0
    let strokeFont = ((CTRunGetAttributes((CTLineGetGlyphRuns(textLine(pcb,pixelHeight:20)) as! [CTRun])[0]) as NSDictionary)[kCTFontAttributeName] as! CTFont)
    #expect((CTFontCopyFamilyName(strokeFont) as String).contains("Helvetica"))
}

private func darkenFillScene() -> SemanticScene {
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    func rect(_ size:Double,_ color:SceneColor) -> PCBSceneObject {
        .init(identity:.schematic(id),layer:.schematic,
              geometry:.pad(center:.init(x:0,y:0),size:.init(x:size,y:size),rotation:0,shape:2,cornerRadius:0),color:color)
    }
    var fill = rect(60,.init(red:1,green:1,blue:176.0/255))
    fill.blendMode = .darken
    return SemanticScene(objects:[rect(80,.init(red:1,green:252.0/255,blue:248.0/255)),
        rect(20,.init(red:0,green:0,blue:0)),fill,
        rect(6,.init(red:1,green:0,blue:0))],semanticLayers:[.schematic],bounds:.init(minX:-40,minY:-40,maxX:40,maxY:40),document:document)
}

@Test func schematicDarkenFillPreservesUnderlyingInkAndFollowingNormalPaint() throws {
    let image = try CoreGraphicsPCBRenderer.image(scene:darkenFillScene(),view:.init(),width:100,height:100)
    #expect(try pixel(image,30,50) == [255,252,176,255])
    #expect(try pixel(image,42,50) == [0,0,0,255])
    #expect(try pixel(image,50,50) == [255,0,0,255])
}

@Test @MainActor func metalDarkenFillOrExplicitlyUnavailable() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; Darken GPU compositing remains unproven.") }
    let data = try MetalPCBRenderer(scene:darkenFillScene()).png(view:.init(),width:100,height:100)
    let source = try #require(CGImageSourceCreateWithData(data as CFData,nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
    let yellow = try pixel(image,30,50)
    #expect(yellow[1] == 252 && Set([yellow[0],yellow[2]]) == Set([UInt8(255),176]))
    #expect(try pixel(image,42,50) == [0,0,0,255])
    let red = try pixel(image,50,50)
    #expect(red[1] == 0 && max(red[0],red[2]) == 255 && min(red[0],red[2]) == 0)
}

@Test func schematicDarkenCompositingUsesUnpremultipliedColorsWithPartialAlpha() throws {
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    for backdropAlpha:Float in [0,0.5,1] {
        var object = PCBSceneObject(identity:.schematic(id),layer:.schematic,
            geometry:.pad(center:.init(x:0,y:0),size:.init(x:40,y:40),rotation:0,shape:2,cornerRadius:0),
            color:.init(red:0.8,green:0.2,blue:0.6,alpha:0.5))
        object.blendMode = .darken
        let scene = SemanticScene(objects:[object],semanticLayers:[.schematic],bounds:.empty,document:document)
        var style = PCBRenderStyle(); style.background = .init(0.4,0.7,0.3,backdropAlpha)
        let actual = try pixel(CoreGraphicsPCBRenderer.image(scene:scene,view:.init(),width:60,height:60,style:style),30,30)
        let source:[Double] = [0.8,0.2,0.6], backdrop:[Double] = [0.4,0.7,0.3], ad = Double(backdropAlpha)
        // PDF blend formula: source contribution includes uncovered backdrop, then source-over composition.
        let expected = zip(source,backdrop).map { cs,cd in ((1-0.5)*ad*cd+0.5*((1-ad)*cs+ad*min(cs,cd)))*255 }
            + [(0.5+ad*(1-0.5))*255]
        #expect(zip(actual,expected).allSatisfy { abs(Double($0)-$1) <= 2 })
    }
}

@Test @MainActor func metalDarkenPartialAlphaOrExplicitlyUnavailable() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; partial-alpha Darken GPU compositing remains unproven.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    for ad:Float in [0,0.5,1] {
        var object = PCBSceneObject(identity:.schematic(id),layer:.schematic,
            geometry:.pad(center:.init(x:0,y:0),size:.init(x:40,y:40),rotation:0,shape:2,cornerRadius:0),
            color:.init(red:0.8,green:0.2,blue:0.6,alpha:0.5))
        object.blendMode = .darken
        let scene = SemanticScene(objects:[object],semanticLayers:[.schematic],bounds:.empty,document:document)
        var style = PCBRenderStyle(); style.background = .init(0.4,0.7,0.3,ad)
        let data = try MetalPCBRenderer(scene:scene).png(view:.init(),width:60,height:60,style:style)
        let source = try #require(CGImageSourceCreateWithData(data as CFData,nil))
        let actual = try pixel(try #require(CGImageSourceCreateImageAtIndex(source,0,nil)),30,30)
        let opacity = Double(ad), alpha = 0.5+opacity*(1-0.5)
        // The decoded PNG is straight (unpremultiplied) RGBA, not the renderer's premultiplied BGRA: the premultiplied
        // expectation (same formula as Core Graphics above) is divided by its alpha.
        let expected = zip([0.8,0.2,0.6],[0.4,0.7,0.3]).map { cs,cd in
            ((1-0.5)*opacity*cd+0.5*((1-opacity)*cs+opacity*min(cs,cd)))/alpha*255
        } + [alpha*255]
        #expect(zip(actual,expected).allSatisfy { abs(Double($0)-$1) <= 2 })
    }
}

/// Only the grid chunks a view shows are encoded: a 64 x 64 pad array on one layer, zoomed onto one corner, encodes a small
/// part of it and draws it like the full view does there; contour coverage is kept across a pan within its zoom band.
@Test @MainActor func metalEncodesOnlyOnScreenChunksAndKeepsCoveragePerZoomBand() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; culling unproven.") }
    let layer = PcbLayer(0x01000001)
    let pads = (0..<4096).map { i in
        PCBSceneObject(identity:PrimitiveRef(.pads,UInt32(i)),layer:layer,geometry:.pad(center:.init(x:Double(i % 64)*100,y:Double(i / 64)*100),size:.init(x:60,y:60),rotation:0,shape:2,cornerRadius:0))
    }
    let scene = PCBScene(objects:pads,layers:[layer],bounds:.init(minX:-50,minY:-50,maxX:6350,maxY:6350),document:DocumentID())
    let renderer = try MetalPCBRenderer(scene:scene)
    var all = PCBViewState(); all.fit(scene.bounds,width:640,height:640)
    let full = try renderer.png(view:all,width:640,height:640)
    #expect(renderer.lastEncodedItems == 4096)
    // An 80-pixel view centred on full-view pixel (80, 560), near the pad array's lower left corner.
    let corner = PCBViewState(center:all.worldPoint(at:.init(x:80,y:560),width:640,height:640),ticksPerPixel:all.ticksPerPixel)
    let part = try renderer.png(view:corner,width:80,height:80)
    #expect(renderer.lastEncodedItems > 0 && renderer.lastEncodedItems < 4096 / 8)
    // Drawn alone it equals the same pixels of the full view.
    func image(_ data: Data) throws -> CGImage { try #require(CGImageSourceCreateWithData(data as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) }) }
    let a = try image(full), b = try image(part)
    #expect(try (0..<80).allSatisfy { y in try (0..<80).allSatisfy { x in try pixel(b,x,y) == pixel(a,x+40,y+520) } })
    // Contour coverage: rasterized once for a view, reused after a small pan, redone at another zoom band.
    let coverage = try MetalPCBRenderer(scene:coverageScene())
    var view = PCBViewState(); view.showDrillHoles = false
    _ = try coverage.png(view:view,width:100,height:100)
    let kept = try #require(coverage.coverageCache.values.first?.texture)
    view.center.x += 5
    _ = try coverage.png(view:view,width:100,height:100)
    #expect(coverage.coverageCache.values.first?.texture === kept)
    view.ticksPerPixel *= 0.5
    _ = try coverage.png(view:view,width:100,height:100)
    #expect(coverage.coverageCache.values.first?.texture !== kept)
}

/// Contour coverage stays within the frame's 128 MiB: two fallback layers at 3840 x 2160 and 1 tick/px still draw (each
/// overscans only when the rest of the frame keeps room for viewport-sized rasters), and ten layers shown one at a time keep
/// at most `coverageCacheLimit` bytes (least recently used dropped).
@Test @MainActor func metalContourCoverageStaysWithinItsBudgets() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable.") }
    func scene(_ count: Int) throws -> PCBScene {
        let square = [[ScenePoint(x:-5_000,y:-5_000),.init(x:5_000,y:-5_000),.init(x:5_000,y:5_000),.init(x:-5_000,y:5_000)]]
        let layers = (0..<count).map { PcbLayer(0x01000001 + UInt32($0)) }
        let objects = try layers.enumerated().map { i, layer in
            PCBSceneObject(identity:PrimitiveRef(.regions,UInt32(i)),layer:layer,geometry:.polygon(contours:square,mesh:try SceneTriangulation.coverageFallback(square)))
        }
        return PCBScene(objects:objects,layers:layers,bounds:.init(minX:-5_000,minY:-5_000,maxX:5_000,maxY:5_000),document:DocumentID())
    }
    let two = try MetalPCBRenderer(scene:scene(2))
    let target = try two.makeTarget(width:3840,height:2160)
    let frame = try two.draw(to:target,view:.init(center:.init(x:0,y:0),ticksPerPixel:1))
    frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    #expect(frame.commandBuffer.status == .completed && two.coverageCacheBytes <= 128 * 1024 * 1024 && two.coverageCache.count == 2)
    // Far from the origin at a fine scale: the viewport fallback is exactly the frame size (4096 x 4096 each, 128 MiB together).
    func far(_ count: Int) throws -> PCBScene {
        let c = 123_456_789.0, square = [[ScenePoint(x:c-1_000,y:c-1_000),.init(x:c+1_000,y:c-1_000),.init(x:c+1_000,y:c+1_000),.init(x:c-1_000,y:c+1_000)]]
        let layers = (0..<count).map { PcbLayer(0x01000001 + UInt32($0)) }
        let objects = try layers.enumerated().map { i, layer in
            PCBSceneObject(identity:PrimitiveRef(.regions,UInt32(i)),layer:layer,geometry:.polygon(contours:square,mesh:try SceneTriangulation.coverageFallback(square)))
        }
        return PCBScene(objects:objects,layers:layers,bounds:.init(minX:c-1_000,minY:c-1_000,maxX:c+1_000,maxY:c+1_000),document:DocumentID())
    }
    let distant = try MetalPCBRenderer(scene:far(2)), big = try distant.makeTarget(width:4096,height:4096)
    let deep = try distant.draw(to:big,view:.init(center:.init(x:123_456_789,y:123_456_789),ticksPerPixel:0.3))
    deep.commandBuffer.commit(); deep.commandBuffer.waitUntilCompleted()
    #expect(deep.commandBuffer.status == .completed && distant.coverageCache.values.allSatisfy { $0.texture?.width == 4096 && $0.texture?.height == 4096 })
    let ten = try scene(10), renderer = try MetalPCBRenderer(scene:ten)
    let small = try renderer.makeTarget(width:2000,height:1500)
    for shown in ten.layers.compactMap(\.pcb) {
        var view = PCBViewState(center:.init(x:0,y:0),ticksPerPixel:1)
        view.hiddenLayers = Set(ten.layers.compactMap(\.pcb)).subtracting([shown])
        let result = try renderer.draw(to:small,view:view)
        result.commandBuffer.commit(); result.commandBuffer.waitUntilCompleted()
        #expect(renderer.coverageCacheBytes <= MetalPCBRenderer.coverageCacheLimit)
    }
    #expect(renderer.coverageCache.count < 10)
}

/// A tab's renderer is built off the main actor (the app's `RendererBuild`), then drawn on it; a cancelled build throws.
@Test func metalRendererBuildsOffTheMainActorAndCancels() async throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable.") }
    let renderer = try await Task.detached { try MetalPCBRenderer(scene:boardScene()) }.value
    #expect(!renderer.builtOnMainThread)
    let png = try await MainActor.run { try renderer.png(view:.init(center:.init(x:0,y:0),ticksPerPixel:1),width:100,height:100) }
    #expect(!png.isEmpty)
    let cancelled = Task.detached {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try MetalPCBRenderer(scene:boardScene())
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
}

@Test @MainActor func metalBatchesSameColorSchematicRunsIntoInstancedDraws() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    func track(_ y: Double, _ red: Float) -> PCBSceneObject {
        PCBSceneObject(identity:.schematic(id),layer:.schematic,geometry:.track(start:.init(x:-20,y:y),end:.init(x:20,y:y),width:2),color:.init(red:red,green:0,blue:0))
    }
    // 100 black tracks, one red track, 100 more: three runs, so three instanced draws instead of 201.
    let objects = (0..<100).map { track(Double($0), 0) } + [track(0, 1)] + (0..<100).map { track(Double($0), 0) }
    let renderer = try MetalPCBRenderer(scene:SemanticScene(objects:objects,semanticLayers:[.schematic],bounds:.empty,document:document))
    _ = try renderer.png(view:.init(),width:40,height:40)
    #expect(renderer.lastDrawCalls == 3)
}
@Test func netHighlightDimsOffNetAndPaintsOverlayColoursPerObject() throws {
    let layer = PcbLayer(1)
    func pad(_ slot: UInt32, _ x: Double, _ color: SceneColor? = nil) -> PCBSceneObject {
        var o = PCBSceneObject(identity: .init(.pads, slot), layer: layer, geometry: .pad(center: .init(x: x, y: 0), size: .init(x: 20, y: 20), rotation: 0, shape: 2, cornerRadius: 0))
        o.color = color; return o
    }
    let bounds = SceneBounds(minX: -50, minY: -50, maxX: 50, maxY: 50)
    let scene = PCBScene(objects: [pad(0, -30), pad(1, 0), pad(2, 30)], layers: [layer], bounds: bounds, document: DocumentID())
    // Highlight (white) and override (magenta) on the same layer: each keeps its own colour.
    let overlay = PCBScene(objects: [pad(1, 0, .init(red: 1, green: 1, blue: 1)), pad(2, 30, .init(red: 1, green: 0, blue: 1))],
                           layers: [layer], bounds: bounds, document: scene.document)
    let view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 1), bg = PCBRenderStyle().background
    let plain = try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100)
    let image = try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100, dim: .init(bg.x, bg.y, bg.z, 0.75), overlay: overlay)
    let off = try pixel(image, 20, 50), lit = try pixel(plain, 20, 50)
    #expect(off.prefix(3).max()! < lit.prefix(3).max()! / 2 && off[3] == 255)
    #expect(try pixel(image, 50, 50) == [255, 255, 255, 255] && pixel(image, 80, 50) == [255, 0, 255, 255])
}
@Test func schematicOverlayLinesHaveMinimumWidthAndDarkenHaloKeepsInk() throws {
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    func object(_ geometry: SceneGeometry, _ color: SceneColor) -> PCBSceneObject { PCBSceneObject(identity:.schematic(id),layer:.schematic,geometry:geometry,color:color) }
    let bounds = SceneBounds(minX: -50, minY: -50, maxX: 50, maxY: 50)
    let wire = object(.track(start:.init(x:-40,y:0),end:.init(x:40,y:0),width:0.2),.init(red:0,green:0,blue:0.5))
    let crossing = object(.track(start:.init(x:20,y:-40),end:.init(x:20,y:40),width:2),.init(red:0,green:0,blue:0))
    let scene = SemanticScene(objects:[object(.polygon(contours:[[.init(x:-50,y:-50),.init(x:50,y:-50),.init(x:50,y:50),.init(x:-50,y:50)]],mesh:try SceneTriangulation.triangulate([[.init(x:-50,y:-50),.init(x:50,y:-50),.init(x:50,y:50),.init(x:-50,y:50)]])),.init(red:1,green:1,blue:1)),crossing,wire],
                              semanticLayers:[.schematic],bounds:bounds,document:document)
    // The override halo (pale, Darken) under the wire, then the wire again in its own colour, at least 3 px wide.
    var halo = object(.track(start:.init(x:-40,y:0),end:.init(x:40,y:0),width:20),.init(red:1,green:0.5,blue:0.5)); halo.blendMode = .darken
    let overlay = SemanticScene(objects:[halo,wire],semanticLayers:[.schematic],bounds:bounds,document:document)
    let view = PCBViewState(center:.init(x:0,y:0),ticksPerPixel:1)
    let image = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100,dim:nil,overlay:overlay,overlayMinimumLineWidth:3)
    #expect(try pixel(image,10,49) == [0,0,128,255] && pixel(image,10,50) == [0,0,128,255]) // the wire, 3 px wide and solid
    #expect(try pixel(image,10,45) == [255,128,128,255]) // halo over white
    #expect(try pixel(image,70,45).prefix(3).max()! < 40) // the crossing wire stays black under the halo
    let thin = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:100,height:100,dim:nil,overlay:SemanticScene(objects:[wire],semanticLayers:[.schematic],bounds:bounds,document:document))
    #expect(try pixel(thin,10,49)[0] > 200) // without the minimum: a faint hairline
}
/// The canvas path of a schematic colour override: the base sheet renderer, then an `objectColors` overlay renderer holding
/// Darken halos (two segments, one merged run, as a real wire) and the wire again, drawn into the same target.
@MainActor @Test func metalOverlayDarkenHaloColoursTheSheet() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; overlay Darken halo unproven.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    func object(_ geometry: SceneGeometry, _ color: SceneColor) -> PCBSceneObject { PCBSceneObject(identity:.schematic(id),layer:.schematic,geometry:geometry,color:color) }
    let bounds = SceneBounds(minX: -50, minY: -50, maxX: 50, maxY: 50)
    let square: [ScenePoint] = [.init(x:-50,y:-50),.init(x:50,y:-50),.init(x:50,y:50),.init(x:-50,y:50)]
    let wire = object(.track(start:.init(x:-40,y:0),end:.init(x:40,y:0),width:0.2),.init(red:0,green:0,blue:0.5))
    let crossing = object(.track(start:.init(x:20,y:-40),end:.init(x:20,y:40),width:2),.init(red:0,green:0,blue:0))
    let scene = SemanticScene(objects:[object(.polygon(contours:[square],mesh:try SceneTriangulation.triangulate([square])),.init(red:1,green:1,blue:1)),crossing,wire],
                              semanticLayers:[.schematic],bounds:bounds,document:document)
    func halo(_ a: Double, _ b: Double) -> PCBSceneObject {
        var h = object(.track(start:.init(x:a,y:0),end:.init(x:b,y:0),width:20),.init(red:1,green:0.5,blue:0.5)); h.blendMode = .darken; return h
    }
    let overlayScene = SemanticScene(objects:[halo(-40,0),halo(0,40),wire],semanticLayers:[.schematic],bounds:bounds,document:document)
    let renderer = try MetalPCBRenderer(scene:scene)
    let overlay = try MetalPCBRenderer(scene:overlayScene,device:renderer.device,objectColors:true,textPreparation:.interactive)
    let target = try renderer.makeTarget(width:100,height:100)
    let frame = try renderer.draw(to:target,view:.init(center:.init(x:0,y:0),ticksPerPixel:1),overlay:overlay,overlayMinimumLineWidth:3)
    frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    func rgba(_ x: Int, _ y: Int) -> [Int] {
        var value = [UInt8](repeating: 0, count: 4)
        target.getBytes(&value, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return [Int(value[2]), Int(value[1]), Int(value[0]), Int(value[3])]
    }
    #expect(zip(rgba(10,45), [255,128,128,255]).allSatisfy { abs($0 - $1) <= 2 }, "halo over white: \(rgba(10,45))")
    #expect(zip(rgba(30,45), [255,128,128,255]).allSatisfy { abs($0 - $1) <= 2 }, "second segment: \(rgba(30,45))")
    #expect(rgba(10,50).prefix(3).max()! <= 130 && rgba(10,50)[0] < 10, "the wire on top: \(rgba(10,50))")
    #expect(rgba(70,45).prefix(3).max()! < 40, "the crossing wire stays black under the halo: \(rgba(70,45))")
}
@Test @MainActor func metalZoomedTextIsVectorGlyphsNotTextures() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; vector text unproven.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    let label = SceneText(anchor:.init(x:0,y:0),height:1_000_000,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"O",justification:4)
    let scene = SemanticScene(objects:[PCBSceneObject(identity:.schematic(id),layer:.schematic,geometry:.text(label),color:.init(red:0,green:0,blue:0))],
                              semanticLayers:[.schematic],bounds:.init(minX:-1_000_000,minY:-1_000_000,maxX:1_000_000,maxY:1_000_000),document:document)
    var style = PCBRenderStyle(); style.background = .init(1,1,1,1)
    let renderer = try MetalPCBRenderer(scene:scene)
    // Normal zoom (text about 10 px): the glyph texture.
    _ = try renderer.png(view:.init(center:.init(x:0,y:0),ticksPerPixel:100_000),width:64,height:64,style:style)
    #expect(renderer.lastTextureTexts == 1 && renderer.lastVectorTexts == 0)
    // 50x: no texture sampling, glyph outlines; the ring of the O matches Core Graphics, sharp (no blurred band).
    let view = PCBViewState(center:.init(x:0,y:0),ticksPerPixel:2_000)
    let metal = try renderer.png(view:view,width:400,height:400,style:style)
    #expect(renderer.lastTextureTexts == 0 && renderer.lastVectorTexts == 1)
    let a = try #require(CGImageSourceCreateWithData(metal as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) })
    let b = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:400,height:400,style:style)
    func gray(_ image: CGImage) throws -> [UInt8] { try (0..<400).map { try pixel(image,$0,200)[1] } }
    let row = try gray(a), reference = try gray(b)
    #expect(zip(row,reference).filter { abs(Int($0) - Int($1)) > 64 }.count <= 8) // each edge within a pixel
    #expect(row.filter { $0 > 40 && $0 < 215 }.count <= 8) // four edges crossed, each at most two grey pixels
}

/// Small text samples one mipmapped glyph atlas: a run of same-colour labels is one instanced draw, each distinct glyph is
/// rasterized once, the result has Core Graphics' ink (no aliased, dropped strokes), and a text frame's clip holds on Metal.
@Test @MainActor func metalSmallTextUsesTheMipmappedGlyphAtlas() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; glyph atlas unproven.") }
    let document = DocumentID(), id = SchematicNodeID(document,0)!
    let labels = (0..<100).map { i in
        PCBSceneObject(identity:.schematic(id),layer:.schematic,geometry:.text(SceneText(anchor:.init(x:Double(i % 10)*60-300,y:Double(i / 10)*20-100),height:10,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"R\(i % 10)",justification:0)),color:.init(red:0,green:0,blue:0))
    }
    let scene = SemanticScene(objects:labels,semanticLayers:[.schematic],bounds:.init(minX:-300,minY:-100,maxX:300,maxY:100),document:document)
    let renderer = try MetalPCBRenderer(scene:scene)
    let atlas = try #require(renderer.atlas)
    #expect(atlas.textureType == .type2DArray && atlas.pixelFormat == .r8Unorm && atlas.mipmapLevelCount == GlyphAtlasBuilder.levels && atlas.arrayLength == 1)
    var style = PCBRenderStyle(); style.background = .init(1,1,1,1)
    let view = PCBViewState(center:.init(x:0,y:0),ticksPerPixel:1)
    let png = try renderer.png(view:view,width:640,height:220,style:style)
    #expect(renderer.lastDrawCalls == 1 && renderer.lastTextureTexts == 100 && renderer.lastVectorTexts == 0)
    func ink(_ image: CGImage) throws -> Int { try (0..<220).reduce(0) { sum, y in try (0..<640).reduce(sum) { $0 + 255 - Int(try pixel(image,$1,y)[1]) } } }
    let metal = try ink(try #require(CGImageSourceCreateWithData(png as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) }))
    let cg = try ink(CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:640,height:220,style:style))
    #expect(abs(Double(metal - cg)) < 0.15 * Double(cg))
    // Text frame clip (as `schematicTextSourceClipLimitsPixelsAndCharacterCells`): ink only inside the clip, on Metal too.
    var text = SceneText(anchor:.init(x:-20,y:20),height:24,strokeWidth:0,rotation:0,mirrored:false,kind:1,font:"Arial",text:"MMMM",justification:6)
    text.clipBounds = .init(minX:0,minY:-12,maxX:12,maxY:0)
    let clipped = SemanticScene(objects:[.init(identity:.schematic(id),layer:.schematic,geometry:.text(text),color:.init(red:1,green:1,blue:1))],semanticLayers:[.schematic],bounds:.empty,document:document)
    var dark = PCBRenderStyle(); dark.background = .init(0,0,0,1)
    let clip = try MetalPCBRenderer(scene:clipped).png(view:.init(),width:100,height:100,style:dark)
    let image = try #require(CGImageSourceCreateWithData(clip as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) })
    var inked = 0
    for y in 0..<100 { for x in 0..<100 where try pixel(image,x,y)[0] > 8 {
        inked += 1
        #expect((29..<43).contains(x) && (29..<43).contains(y))
    } }
    #expect(inked > 0)
}

/// A very long text (Urukul CTRL_LOGIC's licence text frame, once wider than a 4096-pixel per-text texture) builds and
/// draws on both backends: Metal draws it from glyph atlas cells.
@Test @MainActor func anOversizedTextDoesNotFailTheCanvas() throws {
    let layer=PcbLayer(1), words=String(repeating:"Open Hardware licensed under the CERN OHL. ",count:12)
    let text=SceneText(anchor:.init(x:0,y:0),height:40,strokeWidth:1,rotation:0,mirrored:false,kind:0,font:"",text:words)
    let scene=PCBScene(objects:[.init(identity:.init(.texts,0),layer:layer,geometry:.text(text))],layers:[layer],bounds:.init(minX:0,minY:0,maxX:12_000,maxY:40),document:DocumentID())
    var view=PCBViewState(); view.fit(scene.bounds,width:400,height:100)
    let cg=try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:400,height:100)
    #expect(try (0..<400).contains { x in try pixel(cg,x,50) != pixel(cg,0,0) })
    guard MetalPCBRenderer.isAvailable else { return }
    let png=try PCBRendering.png(scene:scene,view:view,width:400,height:100,backend:.metal)
    let image=try #require(CGImageSourceCreateWithData(png as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) })
    #expect(try (0..<400).contains { x in try pixel(image,x,50) != pixel(image,0,0) })
}
