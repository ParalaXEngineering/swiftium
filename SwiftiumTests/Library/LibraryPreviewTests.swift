import CoreGraphics
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp

private func pixels(_ image: CGImage?) -> Data? { image?.dataProvider?.data as Data? }
/// The preview well renders off the main actor: the same pixels as a main-actor render of the same objects.
@MainActor @Test func propertyPreviewRendersTheSamePixelsOffTheMainActor() async throws {
    let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 1_100_000)
    let pad = Pad(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 300_000, rotation: 0, plated: true, stackMode: 0)
    let objects = try LibraryScene.preview(.pad(pad), kind: .pcb).objects
    let main = try #require(pixels(PropertyScenePreview.image(objects, paper: nil, opacity: 0.75, width: 456, height: 220, scale: 2)))
    let palette = DisplaySettings.palette
    let detached = await Task.detached { pixels(PropertyScenePreview.image(objects, paper: nil, opacity: 0.75, width: 456, height: 220, scale: 2, palette: palette)) }.value
    #expect(detached == main)
}
