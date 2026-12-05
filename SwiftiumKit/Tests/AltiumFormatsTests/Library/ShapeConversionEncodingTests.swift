import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

private let nativeConversionShapes: [(Int, String)] = [
    (5, "einsy-rambo/design/Power-SMPS.SchDoc"),
    (6, "einsy-rambo/design/Motor-E.SchDoc"),
    (6, "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/FTDIProgrammer.SchDoc"),
    (7, "einsy-rambo/design/Connectors.SchDoc"),
    (8, "einsy-rambo/design/Motor-E.SchDoc"),
    (9, "einsy-rambo/design/USB-Serial.SchDoc"),
    (10, "fixtures/design/a3ng7n_Altium-Schematic-Parser/Audio_Service.SchDoc"),
    (11, "fixtures/design/a3ng7n_Altium-Schematic-Parser/Audio_Service.SchDoc"),
    (12, "einsy-rambo/design/Motor-E.SchDoc"),
    (13, "einsy-rambo/design/Motor-E.SchDoc"),
    (14, "einsy-rambo/design/Motor-E.SchDoc")
]
/// Compare native key order, coordinate encoding and style/fill fields without storing private record bytes in fixtures.
@Test(arguments: nativeConversionShapes)
func shapeConversionEncodingMatchesNativeGraphics(_ sample: (Int, String)) async throws {
    let url = Corpus.root.appending(path: sample.1)
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native graphics corpus missing: \(sample.1)") }
    let document = try SchematicDocument(contentsOf: url)
    let candidates = document.schematic.drawingOrder.filter { document.schematic.nodes[$0]?.recordKind == sample.0 }
    let id = try #require(candidates.first { document.schematic.nodes[$0]?.properties["STARTLINESHAPE"] != nil } ?? candidates.first)
    let node = document.schematic.nodes[id]!, source = try #require(document.schematic.nodes.source(of: id))
    let native = Data(document.streams[Int(source.stream)].data[source.range])
    // Altium has old five-point Beziers too. Encoding preserves them; converting them is explicitly refused.
    let encoded = try schematicGraphicsRecord(symbolProperties(node))
    func keys(_ record: Data) -> [String] {
        String(decoding: record.dropFirst(4).dropLast(), as: UTF8.self).split(separator: "|").compactMap {
            $0.split(separator: "=", maxSplits: 1).first.map { String($0).uppercased() }
        }
    }
    let observedKeys = keys(native), savedKeys = keys(encoded), common = Set(observedKeys).intersection(savedKeys)
    #expect(observedKeys.filter(common.contains) == savedKeys.filter(common.contains))
    #expect(encoded[3] == 0 && encoded[4] == 124 && encoded.last == 0)
    let length = encoded.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
    #expect(length == encoded.count - 4)
    let properties = SchematicDocument.properties(Data(encoded.dropFirst(4)))
    for key in observedKeys where key == "RECORD" || key == "COLOR" || key == "AREACOLOR" || key == "LINEWIDTH" || key.hasPrefix("CORNER") || key.hasPrefix("RADIUS") || key.hasPrefix("SECONDARYRADIUS") {
        #expect(properties[key] == node.properties[key])
    }
    #expect(!properties.contains { $0.key.hasSuffix("_FRAC") && $0.value == "0" })
    if [5, 9, 12].contains(sample.0) { #expect(properties["LINESTYLE"] == nil && properties["LINESTYLEEXT"] == nil) }
    let back = try SchematicDocument.decode(kind: sample.0, p: properties)
    #expect(back.content == node.content && back.color == node.color && back.areaColor == node.areaColor)

    // Exercise the actual remove/insert and both writers against this native kind's record layout.
    var leaf = node
    if sample.0 == 5, case let .path(points, _) = leaf.content { leaf.content = .path(Array(points.prefix(4)), closed: false) }
    let other: [Int: SchematicRecord] = [5: .polyline, 6: .bezier, 7: .polyline, 8: .arc, 9: .arc, 10: .rectangle, 11: .arc, 12: .ellipticalArc, 13: .polyline, 14: .roundRectangle]
    let from = try leaf.converted(to: other[sample.0]!), draft = try from.converted(to: node.record!)
    let empty = try SchematicDocument.newSheet()
    var sheet = empty.schematic, sourceNode = from
    sourceNode.parent = sheet.drawingOrder[0]
    let old = sheet.nodes.append(sourceNode); sheet.drawingOrder.append(old)
    try sheet.convert(old, to: draft)
    let savedSheet = try SchematicDocument(data: empty.preservingData(sheet))
    let sheetID = savedSheet.schematic.drawingOrder[1], sheetSource = try #require(savedSheet.schematic.nodes.source(of: sheetID))
    let sheetBlock = Data(savedSheet.streams[Int(sheetSource.stream)].data[sheetSource.range])
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic), item = archive.original.order[0]
    sourceNode.parent = nil
    var library = try LibraryEdit.insertObject(item, .node(sourceNode)).apply(to: archive.original)
    // The component's implementation list stays last (B213), so the inserted object is the last non-list record.
    let librarySheet = library.items[item]!.schematic!
    #expect(librarySheet.nodes[librarySheet.drawingOrder.last!]?.record == .implementationList)
    let libraryID = try #require(librarySheet.drawingOrder.last { librarySheet.nodes[$0]?.record != .implementationList })
    library = try LibraryEdit.convertObject(item, libraryID, draft).apply(to: library)
    let bytes = try archive.preservingData(library); try await archive.verify(bytes, against: library)
    let symbol = try SchematicLibrary(data: bytes).symbol(named: "Symbol", preservingRoot: true)
    let last = try #require(symbol.schematic.drawingOrder.last { symbol.schematic.nodes[$0]?.record != .implementationList }), librarySource = try #require(symbol.schematic.nodes.source(of: last))
    let libraryBlock = Data(symbol.streams[Int(librarySource.stream)].data[librarySource.range])
    for block in [sheetBlock, libraryBlock] {
        let written = keys(block), shared = Set(observedKeys).intersection(written)
        #expect(observedKeys.filter(shared.contains) == written.filter(shared.contains))
        #expect(block[3] == 0 && block.last == 0)
        let properties = SchematicDocument.properties(Data(block.dropFirst(4)))
        #expect(properties["RECORD"] == String(sample.0))
        #expect(!properties.contains { $0.key.hasSuffix("_FRAC") && $0.value == "0" })
    }
    #expect(savedSheet.schematic.nodes[sheetID]?.content == draft.content && symbol.schematic.nodes[last]?.content == draft.content)
}
