import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
import Testing

@Suite struct SchematicNoteTests {
    @Test(arguments: [false, true]) func foldedPaperAndCollapsedIcon(collapsed: Bool) throws {
        let data = schematicFixture(["|RECORD=31", "|RECORD=209|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|AREACOLOR=6740479|COLOR=255|ISSOLID=T|SHOWBORDER=T|TEXT=Visible note|FONTID=1|TEXTMARGIN=5|COLLAPSED=\(collapsed ? "T" : "F")"])
        let sheet = try SchematicDocument(data: data).schematic
        let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .note })
        let scene = SchematicSceneBuilder.build(sheet), objects = scene.objects.filter { $0.identity == .schematic(id) }
        let polygons = objects.compactMap { object -> [ScenePoint]? in
            if case let .polygon(contours, _) = object.geometry { return contours.first }; return nil
        }
        #expect(!scene.issues.contains { $0.object == .schematic(id) })
        if collapsed {
            #expect(polygons == [[.init(x:10_100_000,y:29_500_000),.init(x:10_500_000,y:29_500_000),.init(x:10_300_000,y:29_800_000)]])
            #expect(objects.count == 4)
            #expect(SchematicPicker.candidates(scene,sheet:sheet,at:.init(x:10_300_000,y:29_600_000),tolerance:0) == [id])
            #expect(SchematicPicker.candidates(scene,sheet:sheet,at:.init(x:20_000_000,y:20_000_000),tolerance:0).isEmpty)
        } else {
            #expect(polygons == [[.init(x:10_000_000,y:10_000_000),.init(x:30_000_000,y:10_000_000),.init(x:30_000_000,y:29_000_000),.init(x:29_000_000,y:30_000_000),.init(x:10_000_000,y:30_000_000)],
                                 [.init(x:29_000_000,y:30_000_000),.init(x:29_000_000,y:29_000_000),.init(x:30_000_000,y:29_000_000)]])
            let fills = objects.filter { if case .polygon = $0.geometry { true } else { false } }
            let expected: [SceneColor] = [.init(red:1,green:217.0/255,blue:102.0/255),.init(red:242.0/255,green:234.0/255,blue:211.0/255)]
            #expect(fills.map(\.color) == expected)
            #expect(objects.contains { if case let .text(t) = $0.geometry { t.text == "Visible note" } else { false } })
            for point in [ScenePoint(x:20_000_000,y:20_000_000),.init(x:29_900_000,y:29_900_000),.init(x:29_200_000,y:29_200_000)] {
                #expect(SchematicPicker.candidates(scene,sheet:sheet,at:point,tolerance:0) == [id])
            }
            let border = objects.filter { if case .track = $0.geometry { true } else { false } }
            #expect(border.count == 8 && border.prefix(5).allSatisfy { $0.color == .init(red:1,green:0,blue:0) })
            let grey = SceneColor(red:191.0/255,green:191.0/255,blue:191.0/255)
            #expect(border.suffix(3).allSatisfy { $0.color == grey })
        }
        #expect(objects.contains { if case .text = $0.geometry { true } else { false } } == !collapsed)
        let reopened = try SchematicDocument(data:data).schematic
        #expect(reopened.drawingOrder.compactMap { reopened.nodes[$0] }.first { $0.record == .note }?.properties["COLLAPSED"] == (collapsed ? "T" : "F"))
    }

    @Test func smallAndReversedNotesKeepValidFoldGeometry() throws {
        for (a,b) in [("100","104"),("104","100")] {
            let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=209|LOCATION.X=\(a)|LOCATION.Y=\(a)|CORNER.X=\(b)|CORNER.Y=\(b)|ISSOLID=T|SHOWBORDER=T"])).schematic
            let scene = SchematicSceneBuilder.build(sheet)
            #expect(!scene.issues.contains { $0.message.contains("Invalid schematic fill") })
            let folds = scene.objects.compactMap { object -> [ScenePoint]? in
                if case let .polygon(contours, _) = object.geometry, contours.first?.count == 3 { return contours.first }; return nil
            }
            #expect(folds == [[.init(x:10_200_000,y:10_400_000),.init(x:10_200_000,y:10_200_000),.init(x:10_400_000,y:10_200_000)]])
        }
    }

    @Test func rightAlignedTextReservesTheFoldBeforeDrawingGlyphs() throws {
        let sheet = try SchematicDocument(data:schematicFixture(["|RECORD=31", "|RECORD=209|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|ISSOLID=T|FONTID=1|TEXTMARGIN=5|ALIGNMENT=2|WORDWRAP=T|CLIPTORECT=T|TEXT=Right aligned first line~1Lower full width"])).schematic
        let scene = SchematicSceneBuilder.build(sheet)
        let texts = scene.objects.compactMap { object -> SceneText? in
            if case let .text(text) = object.geometry { return text }; return nil
        }
        #expect(texts.map(\.text) == ["Right aligned first line", "Lower full width"])
        #expect(texts.map(\.anchor.x) == [28_500_000,29_500_000])
        #expect(texts.allSatisfy { $0.justification == 8 })
        let firstText = try #require(scene.objects.firstIndex { if case .text = $0.geometry { true } else { false } })
        #expect(scene.objects[firstText...].allSatisfy { if case .text = $0.geometry { true } else { false } })
        #expect(!scene.issues.contains { $0.object != nil })
    }

    @Test func nativeCollapsedKeyHidesTextWithoutChangingTheRecord() throws {
        #if os(iOS)
        try Test.cancel("Native note corpus is not bundled on iOS")
        #else
        let url = Corpus.root.appending(path:"oak-dm3370-rae/design/PCB/DM3370_PCIE_CLK.SchDoc")
        guard FileManager.default.isReadableFile(atPath:url.path) else { try Test.cancel("Native collapsed note unavailable") }
        let data = try Data(contentsOf:url), doc = try SchematicDocument(data:data)
        let id = try #require(doc.schematic.drawingOrder.first { doc.schematic.nodes[$0]?.record == .note && doc.schematic.nodes[$0]?.properties["COLLAPSED"] == "T" })
        let scene = SchematicSceneBuilder.build(doc.schematic), objects = scene.objects.filter { $0.identity == .schematic(id) }
        #expect(objects.count == 4)
        #expect(!objects.contains { if case .text = $0.geometry { true } else { false } })
        #expect(try doc.preservingData(doc.schematic) == data)
        #expect(try Data(contentsOf:url) == data)
        #endif
    }
}
