import CryptoKit
import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
import SwiftiumTestSupport
@testable import SwiftiumDerived

private func scene(_ sheet: Schematic, _ theme: SchematicTheme) -> String {
    "\(SchematicSceneBuilder.build(sheet, text: TextResolver(now: Date(timeIntervalSince1970: 0)), theme: theme).objects)"
}

@Test func defaultSymbolPinsUse200MilLengthAnd100MilSpacing() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    let itemID = archive.original.order[0]
    var model = archive.original
    for y in [Int64(0), 1_000_000] {
        var pin = SchematicNode.altiumDefault(.pin)
        pin.location = .init(x: 0, y: y)
        model = try LibraryEdit.insertObject(itemID, .node(pin)).apply(to: model)
    }
    let reopened = try await EditableLibraryArchive(data: archive.preservingData(model), kind: .schematic)
    let sheet = try #require(reopened.original.items[reopened.original.order[0]]?.schematic)
    let pins = sheet.all(SchematicPin.init)
    #expect(pins.count == 2 && pins.allSatisfy { $0.length == 2_000_000 && $0.hotspot.x % 1_000_000 == 0 && $0.hotspot.y % 1_000_000 == 0 })
    #expect(pins.map(\.location.y) == [0, 1_000_000])
}

@Test func swiftiumThemeRecoloursOnlyAltiumDefaultColours() throws {
    // A default-blue line, a user-red line, a default-navy wire, a rectangle with the default fill and a user border, a sheet
    // with the default paper.
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial|AREACOLOR=16317695
    |RECORD=13|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=0|COLOR=16711680
    |RECORD=13|LOCATION.X=0|LOCATION.Y=10|CORNER.X=10|CORNER.Y=10|COLOR=255
    |RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=20|X2=10|Y2=20|COLOR=8388608
    |RECORD=14|LOCATION.X=0|LOCATION.Y=30|CORNER.X=10|CORNER.Y=40|COLOR=65280|AREACOLOR=11599871|ISSOLID=T
    """
    let doc = try SchematicDocument(data: Data(input.utf8)), ids = Array(doc.schematic.nodes.ids)
    let built = SchematicSceneBuilder.build(doc.schematic, theme: .swiftium)
    func colors(_ i: Int) -> [SceneColor] { built.objects.filter { $0.identity == .schematic(ids[i]) }.compactMap(\.color) }
    func rgb(_ v: UInt32) -> SceneColor { .init(red: Float(v >> 16 & 0xFF) / 255, green: Float(v >> 8 & 0xFF) / 255, blue: Float(v & 0xFF) / 255) }
    #expect(colors(0).first == rgb(0xFAF7F0))                         // paper
    #expect(colors(1) == [rgb(0x0A64D8)])                              // default line blue
    #expect(colors(2) == [SceneColor(red: 1, green: 0, blue: 0)])      // user red kept
    #expect(colors(3) == [rgb(0x24478F)])                              // default wire navy
    #expect(colors(4).first == rgb(0xFFF5CF))                          // default rectangle fill
    #expect(colors(4).dropFirst().allSatisfy { $0 == SceneColor(red: 0, green: 1, blue: 0) }) // user border kept
    // The model is untouched (render input only).
    #expect(doc.schematic.nodes[ids[1]]!.color == 16711680 && doc.schematic.nodes[ids[0]]!.properties["AREACOLOR"] == "16317695")
}

/// What a renderer draws, without document ids (they depend on test order).
private func digest(_ objects: [PCBSceneObject]) -> String {
    // Default text fields change SceneText's description without changing its rendering.
    let text = objects.map { "\($0.layer)|\($0.geometry)|\(String(describing: $0.color))|\($0.blendMode)" }
        .joined(separator: "\n").replacingOccurrences(of: ", underline: false", with: "").replacingOccurrences(of: ", cellHeight: false", with: "").replacingOccurrences(of: ", kerning: true", with: "")
        .replacingOccurrences(of: ", embeddedFont: nil", with: "").replacingOccurrences(of: ", strokeFont: nil", with: "")
    return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Test func altiumThemeRendersTheStoredColoursUnchanged() async throws {
    // Stored colours stay exact; K4 corrected the unspecified port outline, changing its geometry baseline.
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial|AREACOLOR=16317695|BORDERON=T|SHEETSTYLE=2
    |RECORD=13|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=0|COLOR=16711680
    |RECORD=13|LOCATION.X=0|LOCATION.Y=10|CORNER.X=10|CORNER.Y=10|COLOR=255
    |RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=20|X2=10|Y2=20|COLOR=8388608
    |RECORD=25|LOCATION.X=0|LOCATION.Y=20|TEXT=NET|COLOR=128|FONTID=1
    |RECORD=14|LOCATION.X=0|LOCATION.Y=30|CORNER.X=10|CORNER.Y=40|COLOR=128|AREACOLOR=11599871|ISSOLID=T
    |RECORD=12|LOCATION.X=50|LOCATION.Y=50|RADIUS=10|STARTANGLE=0|ENDANGLE=90|COLOR=16711680
    |RECORD=4|LOCATION.X=60|LOCATION.Y=60|TEXT=Label|COLOR=8388608|FONTID=1
    |RECORD=28|LOCATION.X=10|LOCATION.Y=70|CORNER.X=100|CORNER.Y=90|TEXT=Frame|FONTID=1|SHOWBORDER=T|ISSOLID=T|AREACOLOR=16777215
    |RECORD=17|STYLE=2|ORIENTATION=1|LOCATION.X=120|LOCATION.Y=20|TEXT=VCC|SHOWNETNAME=T|COLOR=128
    |RECORD=18|STYLE=1|LOCATION.X=120|LOCATION.Y=60|WIDTH=70|HEIGHT=10|ALIGNMENT=1|NAME=P|COLOR=128|AREACOLOR=8454143|TEXTCOLOR=128
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic
    let built = SchematicSceneBuilder.build(sheet, text: TextResolver(now: Date(timeIntervalSince1970: 0)), theme: .altium)
    #expect(built.objects.count == 79)
    #expect(digest(built.objects) == "b6d6507f1bdacc0fcfa25aee01e276c9d708b3ca46cb7970ad466c70092cdc48")
    for object in built.objects {
        guard let id = object.identity.schematic, let node = sheet.nodes[id], node.record != .sheet, let color = object.color else { continue }
        let stored = [node.color] + ["AREACOLOR", "TEXTCOLOR"].compactMap { node.properties[$0].flatMap(UInt32.init) }
        #expect(stored.contains { value in
            color == SceneColor(red: Float(value & 255) / 255, green: Float(value >> 8 & 255) / 255, blue: Float(value >> 16 & 255) / 255)
        }, "Record \(node.recordKind) keeps a stored stroke, text or fill colour")
    }
    let model = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic).original
    let symbol = try LibraryScene.build(model.items[model.order[0]]!, part: 1, displayMode: 0, theme: .altium)
    #expect(symbol.objects.count == 5)
    #expect(digest(symbol.objects) == "753db587357eb405d74bb38c71ff69d4b177ef2b1bb5e9f4f6d47e8cb71ec54f")
    for object in built.objects + symbol.objects {
        if case let .text(text) = object.geometry { #expect(text.embeddedFont == nil && text.kerning) }
    }
    #expect(scene(sheet, .swiftium) != scene(sheet, .altium))
}

@Test func savingAfterAThemedRenderWritesIdenticalBytes() async throws {
    let data = LibraryFixture.schematic()
    let archive = try await EditableLibraryArchive(data: data, kind: .schematic), model = archive.original, id = model.order[0]
    let edited = try LibraryEdit.move(id, [.node(Array(model.items[id]!.schematic!.nodes.ids)[1])], dx: 10, dy: 0).apply(to: model)
    let before = try archive.preservingData(edited)
    let themed = try LibraryScene.build(model.items[id]!, part: 1, displayMode: 0, theme: .swiftium)
    #expect(themed.objects.contains { $0.color == SchematicTheme.swiftium.defaultColor(.pin) })
    _ = try LibraryScene.build(edited.items[id]!, part: 1, displayMode: 0, theme: .swiftium)
    #expect(try archive.preservingData(model) == data)
    #expect(try archive.preservingData(edited) == before)
}


@Test func drawingTonesMatchTheSheetLevelThemeExactly() throws {
    var sheet = try SchematicDocument.newSheet().schematic
    let root = sheet.drawingOrder[0]
    for record in [SchematicRecord.pin, .line, .rectangle, .label, .textFrame, .port, .sheetSymbol, .sheetEntry, .harnessConnector, .harnessEntry, .parameter] {
        var node = SchematicNode.altiumDefault(record); node.parent = root
        if case .text = node.content { node.content = .text("Text") }
        sheet.drawingOrder.append(sheet.nodes.append(node))
    }
    let resolver = TextResolver(now: Date(timeIntervalSince1970: 0))
    let actual = SchematicSceneBuilder.build(sheet, text: resolver, theme: .swiftium)
    let expected = SchematicSceneBuilder.build(SchematicTheme.swiftium.applied(to: sheet), text: resolver, theme: .altium)
    #expect(digest(actual.objects) == digest(expected.objects))
    #expect(actual.issues.map(\.message) == expected.issues.map(\.message))
}
