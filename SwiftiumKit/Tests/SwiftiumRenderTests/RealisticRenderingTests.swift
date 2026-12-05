import CoreGraphics
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

/// A 100-tick board with a cutout at 60...90: a Top pad under the mask (25,25), a Top pad with its solder mask opening (75,30),
/// a Top Overlay bar (30,75), a Bottom pad (50,50).
private func scene() -> PCBScene {
    func pad(_ i: UInt32, _ layer: UInt32, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> PCBSceneObject {
        PCBSceneObject(identity: PrimitiveRef(.fills, i), layer: PcbLayer(layer), geometry: .pad(center: .init(x: x, y: y), size: .init(x: w, y: h), rotation: 0, shape: 2, cornerRadius: 0))
    }
    let objects = [pad(0, 0x0100_0001, 25, 25, 20, 20), pad(1, 0x0100_0001, 75, 30, 16, 16), pad(2, 0x0103_000A, 75, 30, 16, 16),
                   pad(3, 0x0103_0006, 30, 75, 16, 6), pad(4, 0x0100_FFFF, 50, 50, 10, 10)]
    return PCBScene(objects: objects, layers: [0x0100_0001, 0x0100_FFFF, 0x0103_000A, 0x0103_0006].map(PcbLayer.init),
                    bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
}
private let board: [[ScenePoint]] = [[.init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100)],
                                     [.init(x: 60, y: 60), .init(x: 90, y: 60), .init(x: 90, y: 90), .init(x: 60, y: 90)]]

private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
    let context = try bitmapContext(width: image.width, height: image.height)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = try #require(context.data).assumingMemoryBound(to: UInt8.self), offset = y * context.bytesPerRow + x * 4
    return (0..<3).map { Int(data[offset + $0]) }
}
@MainActor private func images(_ view: PCBViewState, _ style: PCBRenderStyle) throws -> [CGImage] {
    var images = [try CoreGraphicsPCBRenderer.image(scene: scene(), view: view, width: 120, height: 120, style: style)]
    if MetalPCBRenderer.isAvailable {
        let png = try MetalPCBRenderer(scene: scene()).png(view: view, width: 120, height: 120, style: style)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        images.append(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
    }
    return images
}

/// The realistic palette with a board composes the near side in both renderers: substrate and copper under the mask tint,
/// gold openings, white overlay, background in the cutout and around the board; flipped, the bottom side.
@Test @MainActor func realisticPaletteComposesTheNearSideOverTheBoard() throws {
    let palette = PCBPalette.realistic, tint = PCBPalette.maskTint
    var style = PCBRenderStyle(palette: palette); style.board = board
    func bytes(_ c: SIMD3<Float>) -> [Int] { [c.x, c.y, c.z].map { Int(($0 * 255).rounded()) } }
    func masked(_ c: SIMD3<Float>) -> [Int] { bytes(SIMD3(tint.x, tint.y, tint.z) * tint.w + c * (1 - tint.w)) }
    let s = PCBPalette.substrate, substrate = masked(SIMD3(s.x, s.y, s.z)), copper = masked(palette.color(for: PcbLayer(0x0100_0001)))
    let background = bytes(SIMD3(palette.background.x, palette.background.y, palette.background.z))
    // Screen x = 60 + (x - 50), y = 60 - (y - 50); flipped mirrors x.
    let top: [((Int, Int), [Int])] = [((60, 100), substrate), ((35, 85), copper), ((60, 60), substrate),
                                      ((85, 80), bytes(palette.color(for: PcbLayer(0x0103_000A)))), ((40, 35), bytes(palette.color(for: PcbLayer(0x0103_0006)))),
                                      ((85, 35), background), ((4, 4), background)]
    let bottom: [((Int, Int), [Int])] = [((60, 60), copper), ((85, 85), substrate), ((35, 35), background), ((116, 4), background)]
    for (flipped, samples) in [(false, top), (true, bottom)] {
        let found = try images(.init(center: .init(x: 50, y: 50), ticksPerPixel: 1, flipped: flipped), style)
        for image in found {
            for ((x, y), want) in samples {
                let got = try rgb(image, x, y)
                #expect(zip(got, want).allSatisfy { abs($0 - $1) <= 3 }, "flipped \(flipped) (\(x),\(y)): \(got) != \(want)")
            }
        }
        if found.count == 2 { for ((x, y), _) in samples { #expect(zip(try rgb(found[0], x, y), try rgb(found[1], x, y)).allSatisfy { abs($0 - $1) <= 3 }) } }
    }
    // A board shape changes nothing for the Altium palettes.
    for palette in [PCBPalette.altium, .altiumSoft] {
        let plain = PCBRenderStyle(palette: palette)
        var boarded = plain; boarded.board = board
        let view = PCBViewState(center: .init(x: 50, y: 50), ticksPerPixel: 1)
        #expect(try CoreGraphicsPCBRenderer.png(scene: scene(), view: view, width: 120, height: 120, style: plain)
                == CoreGraphicsPCBRenderer.png(scene: scene(), view: view, width: 120, height: 120, style: boarded))
        if MetalPCBRenderer.isAvailable {
            let metal = try MetalPCBRenderer(scene: scene())
            #expect(try metal.png(view: view, width: 120, height: 120, style: plain) == metal.png(view: view, width: 120, height: 120, style: boarded))
        }
    }
}
