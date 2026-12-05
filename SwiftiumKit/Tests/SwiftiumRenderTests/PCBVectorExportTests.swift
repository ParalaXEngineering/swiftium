import CoreGraphics
import Foundation
import ImageIO
#if canImport(PDFKit)
import PDFKit
#endif
import SwiftiumDerived
import SwiftiumModel
import Testing
import simd
@testable import SwiftiumRender

/// RealisticRenderingTests' board (100 ticks, cutout 60...90) plus a Top track, a Top pad whose hole is larger than the pad
/// (85,10), and a Top Overlay text.
private func scene() -> PCBScene {
    func pad(_ i: UInt32, _ layer: UInt32, _ x: Double, _ y: Double, _ w: Double, _ h: Double, holes: [SceneHole] = []) -> PCBSceneObject {
        PCBSceneObject(identity: PrimitiveRef(.fills, i), layer: PcbLayer(layer), geometry: .pad(center: .init(x: x, y: y), size: .init(x: w, y: h), rotation: 0, shape: 2, cornerRadius: 0), holes: holes)
    }
    let text = SceneText(anchor: .init(x: 10, y: 88), height: 8, strokeWidth: 1, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "A1")
    let objects = [pad(0, 0x0100_0001, 25, 25, 20, 20), pad(1, 0x0100_0001, 75, 30, 16, 16), pad(2, 0x0103_000A, 75, 30, 16, 16),
                   pad(3, 0x0103_0006, 30, 75, 16, 6), pad(4, 0x0100_FFFF, 50, 50, 10, 10),
                   pad(5, 0x0100_0001, 85, 10, 6, 6, holes: [.init(center: .init(x: 85, y: 10), size: .init(x: 8, y: 8), shape: 1)]),
                   PCBSceneObject(identity: PrimitiveRef(.tracks, 0), layer: PcbLayer(0x0100_0001), geometry: .track(start: .init(x: 5, y: 50), end: .init(x: 40, y: 50), width: 4)),
                   PCBSceneObject(identity: PrimitiveRef(.texts, 0), layer: PcbLayer(0x0103_0006), geometry: .text(text))]
    return PCBScene(objects: objects, layers: [0x0100_0001, 0x0100_FFFF, 0x0103_000A, 0x0103_0006].map(PcbLayer.init),
                    bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
}
private let board: [[ScenePoint]] = [[.init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100)],
                                     [.init(x: 60, y: 60), .init(x: 90, y: 60), .init(x: 90, y: 90), .init(x: 60, y: 90)]]

private final class Operators { var fills = 0, forms = 0 }
/// The page's path fills and XObject subtypes (recursively through forms), and whether its content stream scans.
private func inspect(_ data: Data) throws -> (page: CGPDFPage, fills: Int, subtypes: [String]) {
    let document = try #require(CGPDFDocument(CGDataProvider(data: data as CFData)!))
    #expect(document.numberOfPages == 1)
    let page = try #require(document.page(at: 1)), state = Operators(), table = try #require(CGPDFOperatorTableCreate())
    for op in ["f", "f*", "B", "B*"] {
        CGPDFOperatorTableSetCallback(table, op) { _, info in Unmanaged<Operators>.fromOpaque(info!).takeUnretainedValue().fills += 1 }
    }
    let scanner = CGPDFScannerCreate(CGPDFContentStreamCreateWithPage(page), table, Unmanaged.passUnretained(state).toOpaque())
    #expect(CGPDFScannerScan(scanner))
    var subtypes: [String] = []
    func walk(_ resources: CGPDFDictionaryRef) {
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return }
        CGPDFDictionaryApplyBlock(xobjects, { _, object, _ in
            var stream: CGPDFStreamRef?, name: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream, let dictionary = CGPDFStreamGetDictionary(stream),
                  CGPDFDictionaryGetName(dictionary, "Subtype", &name), let name else { return true }
            subtypes.append(String(cString: name))
            var inner: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dictionary, "Resources", &inner), let inner { walk(inner) }
            return true
        }, nil)
    }
    var resources: CGPDFDictionaryRef?
    if let dictionary = page.dictionary, CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources { walk(resources) }
    return (page, state.fills, subtypes)
}
private func pixel(_ context: CGContext, _ x: Int, _ y: Int) -> [Int] {
    let data = context.data!.assumingMemoryBound(to: UInt8.self), offset = y * context.bytesPerRow + x * 4
    return (0..<3).map { Int(data[offset + $0]) }
}

/// The realistic PDF is paths and transparency groups only, and draws what the raster draws: the same composition top and
/// flipped bottom, the mask tint once over overlapping objects, a hole larger than its pad cutting only the pad.
@Test func realisticVectorPDFIsPathsAndMatchesTheRaster() throws {
    var style = PCBRenderStyle(palette: .realistic); style.board = board
    for flipped in [false, true] {
        let view = PCBViewState(center: .init(x: 50, y: 50), ticksPerPixel: 1, flipped: flipped)
        let data = try CoreGraphicsPCBRenderer.vector(.pdf, scene: scene(), view: view, width: 120, height: 120, style: style)
        #expect(data.count > 0 && data.count < 64_000)
        let (page, fills, subtypes) = try inspect(data)
        #expect(page.getBoxRect(.mediaBox) == CGRect(x: 0, y: 0, width: 120, height: 120))
        #expect(fills > 0 && !subtypes.contains("Image"))
        #if canImport(PDFKit)
        #expect(PDFDocument(data: data)?.pageCount == 1)
        #endif
        let raster = try CoreGraphicsPCBRenderer.image(scene: scene(), view: view, width: 120, height: 120, style: style)
        let a = try bitmapContext(width: 120, height: 120), b = try bitmapContext(width: 120, height: 120)
        a.draw(raster, in: CGRect(x: 0, y: 0, width: 120, height: 120)); b.drawPDFPage(page)
        // Screen x = 10 + x, y = 110 - y (flipped mirrors x): substrate, copper under the mask, gold opening, silk, cutout, the
        // hole larger than its pad, substrate beside it, outside, the track.
        for (x, y) in [(60, 100), (35, 85), (85, 80), (40, 35), (85, 35), (95, 100), (98, 100), (101, 100), (4, 4), (30, 60)] {
            let sx = flipped ? 119 - x : x
            #expect(zip(pixel(a, sx, y), pixel(b, sx, y)).allSatisfy { abs($0 - $1) <= 4 }, "flipped \(flipped) (\(sx),\(y)): \(pixel(a, sx, y)) != \(pixel(b, sx, y))")
        }
        // Everywhere but anti-aliased edges.
        let differing = (0..<120).flatMap { y in (0..<120).filter { x in zip(pixel(a, x, y), pixel(b, x, y)).contains { abs($0 - $1) > 24 } } }.count
        #expect(differing < 120 * 120 / 50, "flipped \(flipped): \(differing) pixels differ")
    }
    // The Altium palettes (no composition) export too, their translucent layers as transparency groups (forms).
    let data = try CoreGraphicsPCBRenderer.vector(.pdf, scene: scene(), view: .init(center: .init(x: 50, y: 50), ticksPerPixel: 1), width: 120, height: 120, style: .init())
    let altium = try inspect(data)
    #expect(altium.fills > 0 && !altium.subtypes.contains("Image") && altium.subtypes.contains("Form"), "\(altium.subtypes)")
}

/// The SVG has the same groups: a viewBox page, paths only (no image for a scene without images), the mask tint and the
/// translucent Altium layers as group opacity, the oversized hole subtracted from its pad.
@Test func vectorSVGIsParsablePathsWithGroupOpacity() throws {
    final class Collector: NSObject, XMLParserDelegate {
        var elements: [(String, [String: String])] = []
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) { elements.append((name, attributes)) }
    }
    var style = PCBRenderStyle(palette: .realistic); style.board = board
    for (style, flipped) in [(style, false), (style, true), (PCBRenderStyle(), false)] {
        let data = try CoreGraphicsPCBRenderer.vector(.svg, scene: scene(), view: .init(center: .init(x: 50, y: 50), ticksPerPixel: 1, flipped: flipped), width: 120, height: 120, style: style)
        #expect(data.count > 0 && data.count < 64_000)
        let parser = XMLParser(data: data), collector = Collector(); parser.delegate = collector
        #expect(parser.parse())
        let root = try #require(collector.elements.first)
        #expect(root.0 == "svg" && root.1["viewBox"] == "0 0 120 120")
        // Top: substrate, tint, 4 copper, opening, silk pad and text, hole; bottom: substrate, tint, pad, hole; Altium: the 9 objects.
        let paths = collector.elements.filter { $0.0 == "path" }.count
        #expect(paths == (style.board == nil ? 9 : flipped ? 4 : 10) && !collector.elements.contains { $0.0 == "image" }, "\(paths) paths")
        let opacities = collector.elements.filter { $0.0 == "g" }.compactMap { $0.1["opacity"] }
        #expect(opacities.contains(style.palette == .realistic ? SVGWriter.number(Double(PCBMaterialColor.maskAlpha)) : "0.75"))
    }
    // The pad minus its larger hole is empty inside the hole and nothing outside the pad, under either fill rule.
    let pad = scene().objects[5], outline = try #require(try sceneOutline(pad, view: .init()))
    let cut = outline.path.subtracting(try #require(outline.holes), using: .evenOdd)
    for rule in [CGPathFillRule.evenOdd, .winding] { #expect(!cut.contains(.init(x: 85, y: 10), using: rule) && !cut.contains(.init(x: 88.5, y: 10), using: rule)) }
    #expect(SVGWriter.number(-0.0004) == "0" && SVGWriter.number(1.2346) == "1.235" && SVGWriter.number(-2.5) == "-2.5" && SVGWriter.number(0.05) == "0.05")
    // Large finite values format without trapping.
    #expect(SVGWriter.number(1e300).hasPrefix("1000000000") && SVGWriter.number(-Double.greatestFiniteMagnitude).hasPrefix("-17976931") && SVGWriter.number(.infinity) == "0")
}

/// The 1:1 page: 72 points per inch around the bounds plus 5 mm, side kept; past 200 inches it refuses.
@Test func vectorPageIsPhysicalScaleWithMargin() throws {
    let inch = 10_000_000.0
    var view = PCBViewState(); view.flipped = true
    let page = try CoreGraphicsPCBRenderer.vectorPage(fitting: .init(minX: 0, minY: 0, maxX: 2 * inch, maxY: inch), view: view)
    let margin = 5 / 25.4 * 72
    #expect(abs(page.width - (144 + 2 * margin)) < 1e-9 && abs(page.height - (72 + 2 * margin)) < 1e-9)
    #expect(page.view.flipped && page.view.center == ScenePoint(x: inch, y: inch / 2) && abs(page.view.ticksPerPixel * 72 - inch) < 1e-6)
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCBRenderer.vectorPage(fitting: .init(minX: 0, minY: 0, maxX: 201 * inch, maxY: inch), view: view) }
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCBRenderer.vectorPage(fitting: .empty, view: view) }
    let schematic = PCBScene(objects: [], semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 1, maxY: 1), document: DocumentID())
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCBRenderer.vector(.pdf, scene: schematic, view: .init(), width: 10, height: 10, style: .init()) }
}

/// B1891: board Copy's picture is one vector page of the copied objects' 1:1 page (bounds plus 5 mm) and a 300 dpi PNG of it,
/// capped at `maxPixels`; nothing copied refuses.
@Test func pcbClipIsOneVectorPageAndAPNG() throws {
    let inch = 10_000_000.0
    let track = PCBSceneObject(identity: PrimitiveRef(.tracks, 0), layer: PcbLayer(0x0100_0001), geometry: .track(start: .init(x: 0, y: 0), end: .init(x: inch, y: 0), width: 0))
    let scene = PCBScene(objects: [track], layers: [PcbLayer(0x0100_0001)], bounds: .init(minX: 0, minY: 0, maxX: inch, maxY: 0), document: DocumentID())
    let clip = try CoreGraphicsPCBRenderer.pcbClip(scene, view: .init(), style: .init())
    let (page, _, subtypes) = try inspect(clip.pdf), margin = 5 / 25.4 * 72
    #expect(abs(page.getBoxRect(.mediaBox).width - (72 + 2 * margin)) < 0.01 && abs(page.getBoxRect(.mediaBox).height - 2 * margin) < 0.01 && !subtypes.contains("Image"))
    func size(_ png: Data) throws -> (Int, Int) {
        let image = try #require(CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        return (image.width, image.height)
    }
    #expect(try size(clip.png) == (Int(((72 + 2 * margin) * 300 / 72).rounded()), Int((2 * margin * 300 / 72).rounded())))
    #expect(try size(CoreGraphicsPCBRenderer.pcbClip(scene, view: .init(), style: .init(), maxPixels: 100).png).0 == 100)
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCBRenderer.pcbClip(PCBScene(objects: [], layers: [], bounds: .empty, document: DocumentID()), view: .init(), style: .init()) }
}

/// The hybrid 3D page (PCB3DRenderingTests' two-track board): the board is the 2D composition where the raster projection puts the
/// same rows, top and bottom (mirrored) and under a quarter turn of the camera; the stack meshes are not used, and perspective and
/// hidden dielectric rows are refused.
@Test func orthographicThreeDVectorPaintsTheBoardWhereTheRasterDoes() throws {
    var board = Board()
    for (layer,y) in [(PcbLayer(0x01000001),Int64(75_000)),(PcbLayer(0x0100FFFF),25_000)] {
        _ = board.tracks.append(.init(header:.init(layer:layer),startX:65_000,startY:y,endX:85_000,endY:y,width:20_000))
    }
    let parameters = PCB3DParameters(outline:[ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)],thicknessTicks:10_000)
    let scene = PCB3DScene.build(board:board,parameters:parameters)
    var bare = scene; for i in bare.stack.indices { bare.stack[i].mesh = .init() }; bare.barrels = .init()
    let masks = Set(scene.stack.filter { $0.kind == .solderMask }.map(\.layer))
    var view = PCB3DViewState(); view.distance = 0.5; view.targetX = 0.127; view.targetY = 0.127; view.targetZ = scene.thicknessMillimetres/2
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCB3DRenderer.vector(.pdf,scene:scene,board:board,parameters:parameters,view:view,width:256,height:128) }
    let dielectric = try #require(scene.stack.first { $0.kind == .dielectric || $0.kind == .prepreg })
    view.topView(bottom:false)
    #expect(throws: PCBRenderError.self) { try CoreGraphicsPCB3DRenderer.vector(.pdf,scene:scene,board:board,parameters:parameters,view:view,width:256,height:128,hiddenLayers:[dielectric.layer]) }
    for (bottom,turn) in [(false,0.0),(true,0),(false,.pi/2),(true,.pi/2)] {
        view.topView(bottom:bottom); view.yaw += turn
        func vector(_ format:PCBVectorFormat,_ scene:PCB3DScene) throws -> Data {
            try CoreGraphicsPCB3DRenderer.vector(format,scene:scene,board:board,parameters:parameters,view:view,width:256,height:128,hiddenLayers:masks)
        }
        let (page, _, subtypes) = try inspect(try vector(.pdf,scene))
        #expect(page.getBoxRect(.mediaBox) == CGRect(x:0,y:0,width:256,height:128) && !subtypes.contains("Image"))
        let raster = try CoreGraphicsPCB3DRenderer.image(scene:scene,view:view,width:256,height:128,hiddenLayers:masks)
        let a = try bitmapContext(width:256,height:128), b = try bitmapContext(width:256,height:128)
        a.draw(raster,in:CGRect(x:0,y:0,width:256,height:128)); b.drawPDFPage(page)
        // Masks hidden (no mask tint over the 2D copper): the near copper track shows at the same pixels, not mirrored.
        func copper(_ c: [Int]) -> Bool { c[0] > 90 && Double(c[1]) < 0.75*Double(c[0]) }
        let pixels = (0..<128).flatMap { y in (0..<256).map { x in (copper(pixel(a,x,y)),copper(pixel(b,x,y))) } }
        let shown = pixels.filter(\.0).count, disagree = pixels.filter { $0.0 != $0.1 }.count
        #expect(shown > 150 && disagree < shown/5, "\(bottom) \(turn): \(disagree) of \(shown) copper pixels disagree")
        let svg = try vector(.svg,scene)
        #expect(XMLParser(data:svg).parse() && String(decoding:svg,as:UTF8.self).contains("viewBox=\"0 0 256 128\"") && !String(decoding:svg,as:UTF8.self).contains("<image"))
        #expect(try svg == vector(.svg,bare) && bodyPaths(svg).isEmpty)
    }
}

/// A scene image on a PCB layer is part of the layer mask: its alpha cuts the group colour (opaque black paints the colour,
/// transparent leaves the background). The PDF and SVG draw the tinted copy, so the PDF matches the raster.
@Test func imageOnAPCBLayerIsTintedLikeTheRasterMask() throws {
    let bytes = Data([0,0,0,255, 0,0,0,0])
    let image = CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let png = NSMutableData(), destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
    var object = PCBSceneObject(identity: PrimitiveRef(.fills, 0), layer: PcbLayer(0x0100_0001), geometry: .image(.init(pixels: try SceneImagePixels(encoded: png as Data), center: .init(x: 50, y: 50), size: .init(x: 80, y: 40))))
    object.color = .init(red: 1, green: 0, blue: 0)
    let scene = PCBScene(objects: [object], layers: [PcbLayer(0x0100_0001)], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
    let view = PCBViewState(center: .init(x: 50, y: 50), ticksPerPixel: 1), style = PCBRenderStyle()
    let a = try bitmapContext(width: 100, height: 100), b = try bitmapContext(width: 100, height: 100)
    a.draw(try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100, style: style), in: CGRect(x: 0, y: 0, width: 100, height: 100))
    let pdf = try CoreGraphicsPCBRenderer.vector(.pdf, scene: scene, view: view, width: 100, height: 100, style: style)
    let page = try #require(CGPDFDocument(CGDataProvider(data: pdf as CFData)!)?.page(at: 1))
    b.drawPDFPage(page)
    let left = pixel(a, 30, 50)
    #expect(left != pixel(a, 70, 50))
    for (x, y) in [(30, 50), (70, 50), (5, 5)] { #expect(zip(pixel(a, x, y), pixel(b, x, y)).allSatisfy { abs($0 - $1) <= 4 }, "(\(x),\(y)): \(pixel(a, x, y)) != \(pixel(b, x, y))") }
    let svg = String(decoding: try CoreGraphicsPCBRenderer.vector(.svg, scene: scene, view: view, width: 100, height: 100, style: style), as: UTF8.self)
    let encoded = try #require(svg.components(separatedBy: "href=\"data:image/png;base64,").dropFirst().first?.components(separatedBy: "\"").first)
    let decoded = try #require(Data(base64Encoded: encoded))
    let tinted = try #require(CGImageSourceCreateWithData(decoded as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    let c = try bitmapContext(width: 2, height: 1); c.draw(tinted, in: CGRect(x: 0, y: 0, width: 2, height: 1))
    #expect(pixel(c, 0, 0) == left && c.data!.assumingMemoryBound(to: UInt8.self)[7] == 0)
}

/// Bodies on the hybrid page (PCB3DModelInstance cubes, top face red, bottom face blue, on the top side): back faces culled and
/// side walls edge-on, so the top view shows one path, the red top face, also under a mirroring placement (it turns the winding); the
/// bottom view shows none (behind the board). A translucent body is one group path with its alpha; the triangle limit counts the kept
/// body triangles only; a tilted camera is refused.
@Test func threeDVectorBodiesAreMergedFrontFacesInFrontOfTheBoard() throws {
    let parameters = PCB3DParameters(outline:[ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)],thicknessTicks:10_000)
    let empty = PCB3DScene.build(board:Board(),parameters:parameters), t = empty.thicknessMillimetres
    func cube() -> PCB3DModelGeometry {
        let quads: [[UInt32]] = [[4,5,7,6],[0,2,3,1],[0,1,5,4],[2,6,7,3],[0,4,6,2],[1,3,7,5]]
        let colors: [SceneColor?] = [.init(red:1,green:0,blue:0),.init(red:0,green:0,blue:1),nil,nil,nil,nil]
        return PCB3DModelGeometry(vertices:(0..<8).map { i in 0.1*SIMD3(Double(i & 1),Double(i >> 1 & 1),Double(i >> 2 & 1)) },normals:[],
            indices:quads.flatMap { q in [q[0],q[1],q[2],q[0],q[2],q[3]] },
            materials:colors.indices.map { .init(indices:$0*6..<$0*6+6,color:colors[$0]) })
    }
    var placed = matrix_identity_double4x4; placed.columns.3 = SIMD4(-0.05,-0.05,t,1)
    var mirrored = simd_double4x4(diagonal:SIMD4(-1,1,1,1)); mirrored.columns.3 = SIMD4(0.05,-0.05,t,1)
    var view = PCB3DViewState(); view.topView(bottom:false); view.distance = 0.5; view.targetZ = t/2
    func paths(_ bodies:[PCB3DModelInstance] = [],meshes:[PCB3DMesh] = [],bottom:Bool = false,limit:Int = CoreGraphicsPCB3DRenderer.vectorTriangleLimit,camera:PCB3DViewState? = nil) throws -> [String] {
        var scene = empty; scene.models = bodies; scene.meshes = meshes
        var v = view; v.topView(bottom:bottom)
        return bodyPaths(try CoreGraphicsPCB3DRenderer.vector(.svg,scene:scene,board:Board(),parameters:parameters,view:camera ?? v,width:256,height:128,hiddenLayers:[],hiddenBodies:[],limit:limit))
    }
    let gray = SceneColor(red:0.5,green:0.5,blue:0.5)
    for transform in [placed,mirrored] {
        let body = PCB3DModelInstance(geometry:cube(),transform:transform,color:gray,name:"Cube",bodySlot:0)
        let top = try paths([body])
        // One loop of 4 corners in the lit red (0.45+0.55*0.866 of 255 = 236).
        #expect(top.count == 1 && top.first?.contains("fill=\"#ec0000\" stroke=\"#ec0000\"") == true && top.first?.components(separatedBy:"L").count == 4, "\(top)")
        #expect(try paths([body],bottom:true).isEmpty)
        #expect(throws: PCBRenderError.self) { try paths([body],limit:1) }
    }
    // The stack's triangles do not count.
    #expect(empty.stack.reduce(0) { $0+$1.mesh.triangleCount } > 2)
    #expect(try paths([PCB3DModelInstance(geometry:cube(),transform:placed,color:gray,name:"Cube")],limit:2).count == 1)
    // Two overlapping translucent triangles facing up: one path (two loops), so the overlap does not darken.
    let film = PCB3DMesh(vertices:[SIMD3(-0.05,-0.05,t+0.01),SIMD3(0.05,-0.05,t+0.01),SIMD3(0,0.05,t+0.01),SIMD3(-0.05,0.05,t+0.01),SIMD3(0,-0.05,t+0.01),SIMD3(0.05,0.05,t+0.01)],
                         indices:[0,1,2,3,4,5],color:.init(red:0,green:1,blue:0,alpha:0.5),name:"Film",bodySlot:1)
    let translucent = try paths(meshes:[film])
    #expect(translucent.count == 1 && translucent.first?.contains("fill-opacity=\"0.5\"") == true && translucent.first?.components(separatedBy:"Z").count == 3, "\(translucent)")
    var tilted = view; tilted.orbit(dx:0,dy:-0.2)
    #expect(tilted.orthographic && !tilted.isStraightOrthographic && view.isStraightOrthographic)
    #expect(throws: PCBRenderError.self) { try paths(camera:tilted) }
}
/// Bodies are ordered globally by depth, not body by body: B's top (nearer) covers A's low face although A has the nearest vertex
/// overall; a face crossing the board mid-plane is drawn only in front of it.
@Test func threeDVectorBodiesSortByDepthAndClipAtTheMidPlane() throws {
    let parameters = PCB3DParameters(outline:[ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)],thicknessTicks:10_000)
    var scene = PCB3DScene.build(board:Board(),parameters:parameters); let t = scene.thicknessMillimetres
    var view = PCB3DViewState(); view.topView(bottom:false); view.distance = 0.5; view.targetZ = t/2
    func triangle(_ points:[(Double,Double,Double)],_ color:SceneColor,slot:UInt32) -> PCB3DMesh {
        PCB3DMesh(vertices:points.map { SIMD3($0.0,$0.1,$0.2) },indices:points.indices.map(UInt32.init),color:color,name:"Face",bodySlot:slot)
    }
    func page(_ format:PCBVectorFormat) throws -> Data {
        try CoreGraphicsPCB3DRenderer.vector(format,scene:scene,board:Board(),parameters:parameters,view:view,width:256,height:128)
    }
    let low:[(Double,Double,Double)] = [(-0.05,-0.05,t+0.01),(0.05,-0.05,t+0.01),(0,0.05,t+0.01)]
    scene.meshes = [triangle(low+[(0.07,0,t+0.2),(0.12,0,t+0.2),(0.1,0.04,t+0.2)],.init(red:1,green:0,blue:0),slot:0),
                    triangle(low.map { ($0.0,$0.1,t+0.05) },.init(red:0,green:1,blue:0),slot:1)]
    let context = try bitmapContext(width:256,height:128)
    context.drawPDFPage(try #require(CGPDFDocument(CGDataProvider(data:try page(.pdf) as CFData)!)?.page(at:1)))
    let centre = pixel(context,128,64)
    #expect(centre[1] > 200 && centre[0] < 50,"\(centre)")
    // A triangle from 0.1 mm above the mid-plane (y -0.1) to 0.1 mm below it (y 0.1): only y <= 0 is drawn, screen y >= 64.
    scene.meshes = [triangle([(-0.1,-0.1,t/2+0.1),(0.1,-0.1,t/2+0.1),(0,0.1,t/2-0.1)],.init(red:1,green:1,blue:1),slot:0)]
    let path = try #require(bodyPaths(try page(.svg)).first)
    let numbers = (path.components(separatedBy:" d=\"").last ?? "").components(separatedBy:CharacterSet(charactersIn:"0123456789.-").inverted).compactMap(Double.init)
    #expect(numbers.count >= 6 && stride(from:1,to:numbers.count,by:2).allSatisfy { numbers[$0] >= 63.9 },"\(path)")
}
/// Without a valid outline the board is the artwork's bounds rectangle (as `PCB3DScene.bare`): the substrate still paints.
@Test func threeDVectorWithoutAnOutlineStillPaintsTheSubstrate() throws {
    var board = Board()
    _ = board.tracks.append(.init(header:.init(layer:PcbLayer(0x01000001)),startX:10_000,startY:50_000,endX:90_000,endY:50_000,width:20_000))
    _ = board.tracks.append(.init(header:.init(layer:PcbLayer(0x01000001)),startX:10_000,startY:10_000,endX:90_000,endY:10_000,width:20_000))
    let parameters = PCB3DParameters(thicknessTicks:10_000)
    #expect(PCB3DScene.boardRings(parameters) == nil)
    let scene = PCB3DScene.build(board:board,parameters:parameters)
    var view = PCB3DViewState(); view.topView(bottom:false); view.distance = 0.5; view.targetZ = scene.thicknessMillimetres/2
    let data = try CoreGraphicsPCB3DRenderer.vector(.pdf,scene:scene,board:board,parameters:parameters,view:view,width:256,height:128)
    let context = try bitmapContext(width:256,height:128)
    context.drawPDFPage(try #require(CGPDFDocument(CGDataProvider(data:data as CFData)!)?.page(at:1)))
    // Between the two tracks: substrate, not the page background (18).
    let c = pixel(context,128,64)
    #expect(c != [18,18,18],"\(c)")
}
/// Two disconnected same-colour faces on one sloped plane (one far, one near) are ordered separately against another body's face.
@Test func threeDVectorSplitsDisconnectedFacesOfOneGroupByDepth() throws {
    let parameters = PCB3DParameters(outline:[ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)],thicknessTicks:10_000)
    var scene = PCB3DScene.build(board:Board(),parameters:parameters); let t = scene.thicknessMillimetres
    var view = PCB3DViewState(); view.topView(bottom:false); view.distance = 0.5; view.targetZ = t/2
    func triangle(_ points:[(Double,Double,Double)],_ color:SceneColor,slot:UInt32) -> PCB3DMesh {
        PCB3DMesh(vertices:points.map { SIMD3($0.0,$0.1,$0.2) },indices:points.indices.map(UInt32.init),color:color,name:"Face",bodySlot:slot)
    }
    // Plane z = t+0.2+2x: the left piece (x -0.12...-0.04) is behind body 1's flat face at z = t+0.2, the right one (0.04...0.12) in
    // front of it; their mean (the group's) depth ties with it. The face covers y 0 for |x| < 0.17.
    func piece(_ x:Double) -> [(Double,Double,Double)] { [(x,0.04,t+0.2+2*x),(x+0.04,-0.04,t+0.2+2*x+0.08),(x+0.08,0.04,t+0.2+2*x+0.16)] }
    scene.meshes = [triangle(piece(-0.12)+piece(0.04),.init(red:1,green:0,blue:0),slot:0),
                    triangle([(-0.2,-0.03,t+0.2),(0.2,-0.03,t+0.2),(0,0.2,t+0.2)],.init(red:0,green:1,blue:0),slot:1)]
    let data = try CoreGraphicsPCB3DRenderer.vector(.pdf,scene:scene,board:Board(),parameters:parameters,view:view,width:256,height:128)
    let context = try bitmapContext(width:256,height:128)
    context.drawPDFPage(try #require(CGPDFDocument(CGDataProvider(data:data as CFData)!)?.page(at:1)))
    // 64/tan(pi/8)/0.5 = ~309 pt/mm: the pieces' centres (+-0.08,0) are at x 103 and 153, y 64.
    let left = pixel(context,103,64),right = pixel(context,153,64)
    #expect(left[1] > 200 && left[0] < 50,"left \(left)")
    #expect(right[0] > 100 && right[1] < 50,"right \(right)")
}
/// The body groups of a 3D vector SVG: the paths after the 2D board.
private func bodyPaths(_ svg: Data) -> [String] {
    Array(String(decoding: svg, as: UTF8.self).components(separatedBy: "<g stroke-width=\"0.25\" stroke-linejoin=\"round\">").last!.components(separatedBy: "<path ").dropFirst())
}
