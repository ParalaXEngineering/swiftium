#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport

private final class QMS3PropertiesCLIMarker {}
@Test func qmS3ElectricalPropertiesCLIUsesSharedSchema() throws {
    let folder = Corpus.package.appending(path: ".build/qm-s3-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try SchematicDocument.newSheet()
    var sheet = source.schematic
    func add(_ record: SchematicRecord, owner: SchematicNodeID? = nil) -> SchematicNodeID {
        var node = SchematicNode.altiumDefault(record, offSheet: record == .powerPort)
        node.parent = owner ?? sheet.drawingOrder[0]
        if record == .component { node.content = .component(currentPart: 1, displayMode: 0, reference: "Symbol") }
        if [.sheetSymbol, .harnessConnector].contains(record) { node.content = .rectangle(.init(x: 10_000_000, y: -3_000_000)) }
        let id = sheet.nodes.append(node); sheet.drawingOrder.append(id); return id
    }
    _ = add(.port); _ = add(.powerPort); _ = add(.junction); _ = add(.parameterSet)
    let owner = add(.component)
    _ = add(.parameter, owner: owner); _ = add(.designator, owner: owner)
    let symbol = add(.sheetSymbol); _ = add(.sheetEntry, owner: symbol)
    let harness = add(.harnessConnector); _ = add(.harnessEntry, owner: harness)
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), script = folder.appending(path: "Script.json")
    try source.preservingData(sheet).write(to: input)
    let opened = try SchematicDocument(contentsOf: input).schematic
    let fields: [SchematicRecord: [String: String]] = [
        .port: ["Autosize": "Yes", "Border width": "Medium", "Harness type": "SPI"], .powerPort: ["Style": "Right"],
        .junction: ["Size": "Large", "Locked": "Yes"], .parameterSet: ["Style": "Tiny", "Orientation": "90°"],
        .parameter: ["Auto position": "No"], .designator: ["Auto position": "No"],
        .sheetEntry: ["Side": "Top", "Distance from top": "800.0001 mil", "Style": "Left & Right", "Arrow kind": "Triangle", "Text style": "Prefix", "Font size": "18", "Fill color": "#123456", "Text color": "#654321", "Harness type": "SPI"],
        .harnessEntry: ["Side": "Bottom", "Distance from top": "900 mil", "Text style": "Prefix", "Font": "Arial 14 Bold", "Fill color": "#123456", "Text color": "#654321", "Harness type": "SPI"]]
    let steps: [[String: Any]] = opened.drawingOrder.compactMap { id in
        guard let record = opened.nodes[id]?.record, let fields = fields[record] else { return nil }
        return ["action": "properties", "slots": [id.slot], "fields": fields]
    }
    try JSONSerialization.data(withJSONObject: steps).write(to: script)
    let result = try TestProcess.run(Bundle(for: QMS3PropertiesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
    #expect(result.status == 0, "\(result.out) \(result.err)")
    let back = try SchematicDocument(contentsOf: output).schematic
    func node(_ record: SchematicRecord) throws -> SchematicNode { try #require(back.drawingOrder.compactMap { back.nodes[$0] }.first { $0.record == record }) }
    #expect(try node(.port).properties["AUTOSIZE"] == "T" && node(.port).properties["BORDERWIDTH"] == "2")
    #expect(try node(.powerPort).content == .power(name: "OffSheet", style: 1))
    #expect(try node(.junction).content == .junction(size: 3) && node(.junction).properties["LOCKED"] == "T")
    #expect(try node(.parameterSet).orientation == 1 && node(.parameterSet).properties["STYLE"] == "1")
    #expect(try node(.parameter).properties["NOTAUTOPOSITION"] == "T" && node(.designator).properties["NOTAUTOPOSITION"] == "T")
    #expect(try node(.sheetEntry).properties["ARROWKIND"] == "Triangle")
    #expect(SchematicObjects(back).sheetSymbols.first?.entries.first?.distance == 8_000_001)
    #expect(SchematicObjects(back).harnessConnectors.first?.entries.first?.distance == 9_000_000)
    for record in [SchematicRecord.sheetEntry, .harnessEntry] {
        let entry = try node(record)
        #expect(entry.properties["TEXTSTYLE"] == "Prefix" && entry.properties["HARNESSTYPE"] == "SPI")
        #expect(entry.properties["TEXTCOLOR"] == "2179941" && entry.properties["AREACOLOR"] == "5649426")
        #expect(Int(entry.properties["TEXTFONTID"] ?? "0") ?? 0 > 1)
    }
}
#endif
