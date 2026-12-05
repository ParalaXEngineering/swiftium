import Foundation
import CoreGraphics
import CoreText
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumRender

@Suite struct UnderlineRenderingTests {
    @Test(arguments: [SchematicRecord.label, .textFrame])
    func schematicUnderlineReachesRasterAndVectorGeometry(record: SchematicRecord) throws {
        var sheet = Schematic()
        let header = SchematicNode(recordKind: 31, content: .sheet(width: 20_000_000, height: 10_000_000,
            fonts: [.init(name: "Helvetica", size: 10, underline: true)]))
        sheet.drawingOrder.append(sheet.nodes.append(header))
        var node = SchematicNode.altiumDefault(record); node.location = .init(x: 2_000_000, y: 2_000_000)
        node.content = .text("TEST"); node.color = 0
        if record == .textFrame { node.properties["CORNER.X"] = "100"; node.properties["CORNER.Y"] = "60" }
        let id = sheet.nodes.append(node); sheet.drawingOrder.append(id)
        let scene = SchematicSceneBuilder.build(sheet, excludingSheet: true)
        let labels = scene.objects.compactMap { object -> SceneText? in
            if object.identity.schematic == id, case let .text(text) = object.geometry { return text }; return nil
        }
        let text = try #require(labels.first)
        #expect(labels.allSatisfy { $0.underline })
        var plain = text; plain.underline = false
        let outlined = try #require(text.outlineMesh()), plainOutline = try #require(plain.outlineMesh())
        #expect(outlined.rings.count == plainOutline.rings.count + 1)
        let underline = try #require(outlined.rings.last)
        let width = CTLineGetTypographicBounds(text.coreTextLine(pixelHeight: text.height), nil, nil, nil)
        #expect(abs((underline.map(\.x).max()! - underline.map(\.x).min()!) - width) < 1)
        let object = PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .text(text), color: .init(red: 0, green: 0, blue: 0))
        var drawing = PCBScene(objects: [object], semanticLayers: [.schematic], bounds: scene.bounds, document: sheet.document)
        let view = PCBViewState(center: .init(x: 7_000_000, y: 4_000_000), ticksPerPixel: 25_000)
        var style = PCBRenderStyle(); style.background = .init(1, 1, 1, 1)
        let underlined = try CoreGraphicsPCBRenderer.png(scene: drawing, view: view, width: 600, height: 400, style: style)
        drawing.objects[0].geometry = .text(plain)
        let regular = try CoreGraphicsPCBRenderer.png(scene: drawing, view: view, width: 600, height: 400, style: style)
        #expect(underlined != regular)
        var clipped = text
        clipped.clipBounds = .init(minX: 0, minY: 0, maxX: 1_000_000, maxY: 1_000_000)
        let clippedOutline = try #require(clipped.outlineMesh())
        #expect(clippedOutline.rings.flatMap { $0 }.allSatisfy { $0.x >= clipped.anchor.x && $0.x <= clipped.anchor.x + 1_000_000 })
    }
}

@Test @MainActor func underlineMetalRasterAndVectorZoomsRenderDecoration() throws {
    guard MetalPCBRenderer.isAvailable else { try Test.cancel("Metal GPU unavailable; underline runtime unproven") }
    let document = DocumentID(), id = SchematicNodeID(document, 0)!
    let text = SceneText(anchor: .init(x: 0, y: 0), height: 40, strokeWidth: 0, rotation: 0,
        mirrored: false, kind: 1, font: "Helvetica", text: "TT", justification: 1, underline: true)
    let object = PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .text(text), color: .init(red: 0, green: 0, blue: 0))
    var scene = PCBScene(objects: [object], semanticLayers: [.schematic], bounds: .init(minX: -100, minY: -50, maxX: 100, maxY: 50), document: document)
    let underlined = try MetalPCBRenderer(scene: scene)
    var plain = text; plain.underline = false; scene.objects[0].geometry = .text(plain)
    let regular = try MetalPCBRenderer(scene: scene)
    var style = PCBRenderStyle(); style.background = .init(1, 1, 1, 1)
    for scale in [1.0, 0.1] {
        let view = PCBViewState(center: .init(x: 0, y: 15), ticksPerPixel: scale)
        #expect(try underlined.png(view: view, width: 800, height: 800, style: style) != regular.png(view: view, width: 800, height: 800, style: style))
    }
}
