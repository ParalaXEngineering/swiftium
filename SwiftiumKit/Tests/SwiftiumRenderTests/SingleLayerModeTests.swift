import CoreGraphics
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

/// A Top fill (red) at x -30...10 and a Bottom fill (blue) at x -10...30: Bottom paints later (painter order), so it covers
/// the overlap unless Top is the current layer.
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)

@Test @MainActor func pcbNetLabelsFollowTheMultiLayerEyeAndSingleLayerMode() throws {
    func label(_ x: Double, multi: Bool) -> PCBSceneObject {
        var object = PCBSceneObject(identity: .init(.pads, multi ? 0 : 1), layer: top,
                                    geometry: .text(.init(anchor: .init(x: x, y: 0), height: 12, strokeWidth: 0, rotation: 0,
                                                          mirrored: false, kind: 0, font: "", text: "NET", justification: 4)))
        object.multiLayer = multi; object.color = .init(red: 1, green: 1, blue: 1)
        return object
    }
    let scene = PCBScene(objects: [label(-25, multi: true), label(25, multi: false)], layers: [top],
                         bounds: .init(minX: -50, minY: -50, maxX: 50, maxY: 50), document: DocumentID())
    let metal = MetalPCBRenderer.isAvailable ? try MetalPCBRenderer(scene: scene, objectColors: true) : nil
    print("PCB_NET_LABEL_RENDER_BACKENDS coreGraphics=true metal=\(metal != nil)")
    for unit in [1.0, 0.2] {
        var view = PCBViewState(ticksPerPixel: unit)
        for state in 0..<3 {
            view.currentLayer = bottom; view.singleLayer = state == 1 ? .hideOthers : .off
            view.hiddenLayers = state == 2 ? [PCBViewState.multiLayer] : []
            let size = Int(100/unit)
            var style = PCBRenderStyle(); style.objectColors = true
            var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: size, height: size, style: style)]
            if let metal {
                let png = try metal.png(view: view, width: size, height: size, style: style)
                let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
                images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
            }
            for image in images {
                let context = try bitmapContext(width: size, height: size)
                context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
                let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
                var counts = [0, 0]
                for y in 0..<size { for x in 0..<size {
                    let i = y*context.bytesPerRow+x*4
                    if Int(bytes[i])+Int(bytes[i+1])+Int(bytes[i+2]) > 30 { counts[x < size/2 ? 0 : 1] += 1 }
                } }
                #expect((counts[0] > 0) == (state != 2))
                #expect((counts[1] > 0) == (state != 1))
            }
        }
    }
}

private let scene = PCBScene(objects: [
    PCBSceneObject(identity: PrimitiveRef(.fills, 0), layer: top, geometry: .pad(center: .init(x: -10, y: 0), size: .init(x: 40, y: 40), rotation: 0, shape: 2, cornerRadius: 0)),
    PCBSceneObject(identity: PrimitiveRef(.fills, 1), layer: bottom, geometry: .pad(center: .init(x: 10, y: 0), size: .init(x: 40, y: 40), rotation: 0, shape: 2, cornerRadius: 0)),
], layers: [top, bottom], bounds: .init(minX: -30, minY: -20, maxX: 30, maxY: 20), document: DocumentID())

/// RGBA of a pixel, any image drawn into a plain RGBA bitmap first.
private func rgba(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
    let context = try bitmapContext(width: image.width, height: image.height)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = try #require(context.data).assumingMemoryBound(to: UInt8.self), offset = y * context.bytesPerRow + x * 4
    return (0..<4).map { Int(data[offset + $0]) }
}

/// The pixels left of the overlap (Top only), in it and right of it (Bottom only) for each renderer.
@MainActor private func samples(_ view: PCBViewState) throws -> [[[Int]]] {
    var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100)]
    if MetalPCBRenderer.isAvailable {
        let png = try MetalPCBRenderer(scene: scene).png(view: view, width: 100, height: 100)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    return try images.map { image in try [25, 50, 75].map { try rgba(image, $0, 50) } }
}

@Test @MainActor func theCurrentLayerPaintsOnTop() throws {
    var view = PCBViewState(ticksPerPixel: 1)
    for (left, overlap, _) in try samples(view).map({ ($0[0], $0[1], $0[2]) }) {
        #expect(left[0] > left[2] && overlap[2] > overlap[0])
    }
    view.currentLayer = top
    for overlap in try samples(view).map({ $0[1] }) { #expect(overlap[0] > overlap[2]) }
}

@Test @MainActor func singleLayerModesHideGreyOrMonochromeTheOtherLayers() throws {
    var view = PCBViewState(ticksPerPixel: 1)
    view.currentLayer = top
    let normal = try samples(view)
    view.singleLayer = .hideOthers
    for (left, overlap, right) in try samples(view).map({ ($0[0], $0[1], $0[2]) }) {
        #expect(left == normal[0][0] && overlap == left && right[0] + right[1] + right[2] == 0)
    }
    view.singleLayer = .greyOthers
    for (left, overlap, right) in try samples(view).map({ ($0[0], $0[1], $0[2]) }) {
        #expect(left == normal[0][0] && overlap[0] > overlap[1] && right[0] == right[1] && right[1] == right[2] && right[0] > 0)
    }
    view.singleLayer = .monochromeOthers
    let mono = try samples(view)
    for right in mono.map({ $0[2] }) { #expect(right[0] == right[1] && right[1] == right[2] && abs(right[0] - 67) <= 2) }
    // Monochrome draws every other layer in the same grey; grey keeps each layer's own level.
    #expect(PCBRenderStyle().color(for: bottom, in: view) == PCBRenderStyle().color(for: PcbLayer(0x0103_0006), in: view))
    view.singleLayer = .greyOthers
    #expect(PCBRenderStyle().color(for: bottom, in: view) != PCBRenderStyle().color(for: PcbLayer(0x0103_0006), in: view))
    // Multi-Layer stays as it is, and the mode needs a current layer.
    #expect(PCBRenderStyle().color(for: PCBViewState.multiLayer, in: view) == PCBRenderStyle().color(for: PCBViewState.multiLayer))
    view.currentLayer = nil
    #expect(PCBRenderStyle().color(for: bottom, in: view) == PCBRenderStyle().color(for: bottom) && view.shows(bottom))
}

@Test func singleLayerModeCyclesAndHidesOnlyInHideOthers() {
    #expect(SingleLayerMode.allCases.map(\.next) == [.hideOthers, .greyOthers, .monochromeOthers, .off])
    var view = PCBViewState(hiddenLayers: [top])
    view.currentLayer = bottom
    #expect(!view.shows(top) && view.shows(bottom) && view.shows(PcbLayer(0x0103_0006)))
    view.singleLayer = .hideOthers
    #expect(view.shows(bottom) && view.shows(PCBViewState.multiLayer) && !view.shows(PcbLayer(0x0103_0006)))
}

/// A through-hole pad (Multi-Layer, drilled) at the origin and a Top track off to the right: the builder puts the pad on each
/// copper layer, and it keeps its Multi-Layer membership there.
@Test @MainActor func multiLayerPadsAndViasStayInSingleLayerModeAndFollowTheMultiLayerEye() throws {
    var board = Board()
    for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let shape = PadShape(shape: 1, sizeX: 30, sizeY: 30), overlay = PcbLayer(0x0100_0021)
    board.pads.append(Pad(header: .init(layer: PCBViewState.multiLayer), designator: "1", x: -20, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 10, rotation: 0, plated: true, stackMode: 0))
    board.vias.append(Via(header: .init(layer: PCBViewState.multiLayer), x: 20, y: 0, diameter: 20, holeSize: 8, startLayer: top, endLayer: bottom))
    board.tracks.append(Track(header: .init(layer: top), startX: 0, startY: -40, endX: 0, endY: 40, width: 6))
    let scene = PCBScene(board)
    #expect(scene.objects.filter(\.multiLayer).count == 4)
    #expect(scene.objects.filter { $0.identity.kind == .tracks }.allSatisfy { !$0.multiLayer })
    @MainActor func pixels(_ view: PCBViewState) throws -> [[[Int]]] {
        var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100)]
        if MetalPCBRenderer.isAvailable {
            let png = try MetalPCBRenderer(scene: scene).png(view: view, width: 100, height: 100)
            let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
            images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        // Pad ring, via ring, track.
        return try images.map { image in try [(36, 50), (62, 50), (50, 20)].map { try rgba(image, $0.0, $0.1) } }
    }
    func lit(_ p: [Int]) -> Bool { p[0] + p[1] + p[2] > 0 }
    var view = PCBViewState(ticksPerPixel: 1)
    view.currentLayer = overlay; view.singleLayer = .hideOthers
    // Overlay current, others hidden: the pad and via stay (Multi-Layer counts as current), the Top track goes.
    for p in try pixels(view) { #expect(lit(p[0]) && lit(p[1]) && !lit(p[2])) }
    let pad = try #require(scene.objects.first { $0.identity.kind == .pads })
    #expect(view.shows(pad) && !view.shows(top))
    // The Multi-Layer eye hides them on every copper layer, and only them.
    view.singleLayer = .off; view.hiddenLayers = [PCBViewState.multiLayer]
    for p in try pixels(view) { #expect(!lit(p[0]) && !lit(p[1]) && lit(p[2])) }
    #expect(!view.shows(pad) && view.shows(top))
}

/// Showing one copper layer alone (CLI `--layer`, a probe tile) keeps Multi-Layer, even when Multi-Layer is a scene layer of its
/// own (TI TMDS62LEVM has ~40 Multi-Layer regions): its through-hole pad and via land on that layer and its region is drawn there,
/// as Altium plots Multi-Layer on every copper layer. A Bottom track is hidden.
@Test @MainActor func showingOneCopperLayerKeepsTheMultiLayerObjects() throws {
    var board = Board()
    for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let shape = PadShape(shape: 1, sizeX: 30, sizeY: 30), multi = PCBViewState.multiLayer, overlay = PcbLayer(0x0103_0006)
    board.pads.append(Pad(header: .init(layer: multi), designator: "1", x: -20, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 10, rotation: 0, plated: true, stackMode: 0))
    board.vias.append(Via(header: .init(layer: multi), x: 20, y: 0, diameter: 20, holeSize: 8, startLayer: top, endLayer: bottom))
    let square = board.contours.append(outline: [ContourPoint(x: -10, y: 25), ContourPoint(x: 10, y: 25), ContourPoint(x: 10, y: 40), ContourPoint(x: -10, y: 40)])
    board.regions.append(Region(header: .init(layer: multi), kind: 0, contours: square))
    board.tracks.append(Track(header: .init(layer: bottom), startX: 0, startY: -40, endX: 0, endY: -25, width: 6))
    let scene = PCBScene(board), layers = scene.layers.compactMap(\.pcb)
    #expect(layers.contains(multi))
    var view = PCBViewState(ticksPerPixel: 1)
    view.hiddenLayers = PCBViewState.hiddenLayers(showingOnly: [top], of: layers, copper: board.copperLayers)
    var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100)]
    if MetalPCBRenderer.isAvailable {
        let png = try MetalPCBRenderer(scene: scene).png(view: view, width: 100, height: 100)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    func lit(_ p: [Int]) -> Bool { p[0] + p[1] + p[2] > 0 }
    for image in images {
        // Pad ring, via ring, region, Bottom track.
        let p = try [(36, 50), (62, 50), (50, 18), (50, 82)].map { try rgba(image, $0.0, $0.1) }
        #expect(lit(p[0]) && lit(p[1]) && lit(p[2]) && !lit(p[3]))
    }
    // A non-copper layer alone hides Multi-Layer (Altium plots no Multi-Layer region on an overlay).
    #expect(PCBViewState.hiddenLayers(showingOnly: [overlay], of: layers + [overlay], copper: board.copperLayers) == Set(layers))
}
