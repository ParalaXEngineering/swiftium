import CoreGraphics
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)

/// A through-hole pad (x -30, hole 10), a via (x 0, hole 8) and an SMD pad on Top (x 30), each 20 wide.
private func board() -> PCBScene {
    var board = Board()
    for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let shape = PadShape(shape: 1, sizeX: 20, sizeY: 20)
    board.pads.append(Pad(header: .init(layer: PCBViewState.multiLayer), designator: "1", x: -30, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 10, rotation: 0, plated: true, stackMode: 0))
    board.vias.append(Via(header: .init(layer: PCBViewState.multiLayer), x: 0, y: 0, diameter: 20, holeSize: 8, startLayer: top, endLayer: bottom))
    board.pads.append(Pad(header: .init(layer: top), designator: "2", x: 30, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 0, rotation: 0, plated: false, stackMode: 0))
    return PCBScene(board)
}

private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
    let context = try bitmapContext(width: image.width, height: image.height)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = try #require(context.data).assumingMemoryBound(to: UInt8.self), offset = y * context.bytesPerRow + x * 4
    return (0..<3).map { Int(data[offset + $0]) }
}

/// Editor-ux F4, as Altium: a through-hole pad and a via in the Multi-Layer colour, their holes in the Pad Holes and Via Holes
/// colours, an SMD pad in its layer's; both palettes, Core Graphics and Metal.
@Test @MainActor func throughHolePadsAndHolesTakeTheMultiLayerAndHoleColours() throws {
    let scene = board()
    for palette in PCBPalette.allCases {
        var style = PCBRenderStyle(palette: palette); style.opacity = 1
        func expected(_ layer: PcbLayer) -> [Int] { let c = palette.color(for: layer) * 255; return [c.x, c.y, c.z].map { Int($0.rounded()) } }
        var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: .init(ticksPerPixel: 1), width: 100, height: 40, style: style)]
        if MetalPCBRenderer.isAvailable {
            let png = try MetalPCBRenderer(scene: scene).png(view: .init(ticksPerPixel: 1), width: 100, height: 40, style: style)
            let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
            images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        for image in images {
            // Pad ring, pad hole, via ring, via hole, SMD pad.
            let samples = try [(12, 20), (20, 20), (43, 20), (50, 20), (80, 20)].map { try rgb(image, $0.0, $0.1) }
            let wanted = [PCBViewState.multiLayer, PCBViewState.padHoles, PCBViewState.multiLayer, PCBViewState.viaHoles, top].map(expected)
            for (got, want) in zip(samples, wanted) { #expect(zip(got, want).allSatisfy { abs($0 - $1) <= 1 }, "\(palette): \(got) != \(want)") }
        }
    }
    // Drill holes hidden (artwork): the pad is solid copper.
    let image = try CoreGraphicsPCBRenderer.image(scene: scene, view: .init(ticksPerPixel: 1, showDrillHoles: false), width: 100, height: 40)
    #expect(try rgb(image, 20, 20) == rgb(image, 12, 20))
}

/// A pad with a hole and no copper (a mounting hole) still shows its hole in the Pad Holes colour, in both renderers.
@Test @MainActor func aPadWithoutCopperStillShowsItsHole() throws {
    var board = Board()
    for (i, layer) in [top, bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let none = PadShape(shape: 1, sizeX: 0, sizeY: 0)
    board.pads.append(Pad(header: .init(layer: PCBViewState.multiLayer), designator: "", x: 0, y: 0, top: none, middle: none, bottom: none,
                          holeSize: 20, rotation: 0, plated: false, stackMode: 0))
    let scene = PCBScene(board)
    #expect(scene.objects.isEmpty && scene.drillOnly.count == 1 && scene.bounds.width == 20)
    var style = PCBRenderStyle(); style.opacity = 1
    let c = style.palette.color(for: PCBViewState.padHoles) * 255, want = [c.x, c.y, c.z].map { Int($0.rounded()) }
    var images = [try CoreGraphicsPCBRenderer.image(scene: scene, view: .init(ticksPerPixel: 1), width: 40, height: 40, style: style)]
    if MetalPCBRenderer.isAvailable {
        let png = try MetalPCBRenderer(scene: scene).png(view: .init(ticksPerPixel: 1), width: 40, height: 40, style: style)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    for image in images { #expect(zip(try rgb(image, 20, 20), want).allSatisfy { abs($0 - $1) <= 1 }) }
}
