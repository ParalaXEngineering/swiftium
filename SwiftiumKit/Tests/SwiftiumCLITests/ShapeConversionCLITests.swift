#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

private final class ShapeConversionCLIMarker {}
@Test func shapeConversionCLIHandlesSheetsAndLibraries() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appending(path: "convert.json")
    let empty = try SchematicDocument.newSheet()
    var sheet = empty.schematic
    var rectangle = SchematicNode(recordKind: 14, content: .rectangle(.init(x: 20_000_000, y: 10_000_000)), properties: ["UNIQUEID": "SHEETUID"])
    rectangle.parent = sheet.drawingOrder[0]; sheet.drawingOrder.append(sheet.nodes.append(rectangle))
    let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc")
    try empty.preservingData(sheet).write(to: input)
    func run(_ command: String, _ input: URL, _ steps: String, _ output: URL? = nil) throws -> TestProcess.Result {
        try Data(steps.utf8).write(to: script)
        return try TestProcess.run(Bundle(for: ShapeConversionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            [command, input.path, "--script", script.path, "--json"] + (output.map { ["--output", $0.path] } ?? []))
    }
    let original = try Data(contentsOf: input)
    let result = try run("sheet-script", input, #"[{"action":"convert","slots":[1],"record":"roundRectangle","grid":600000},{"action":"undo"},{"action":"redo"}]"#, output)
    #expect(result.status == 0, "\(result.out) \(result.err)")
    let saved = try SchematicDocument(contentsOf: output).schematic
    #expect(saved.nodes[saved.drawingOrder[1]]?.record == .roundRectangle)
    #expect(saved.nodes[saved.drawingOrder[1]]?[coordinate: "CORNERXRADIUS"] == 1_200_000)
    #expect(saved.nodes[saved.drawingOrder[1]]?.uniqueID == "SHEETUID")
    #expect(try Data(contentsOf: input) == original)
    #expect(try run("sheet-script", input, #"[{"action":"convert","slots":[1],"record":"arc"}]"#).status != 0)
    #expect(try run("sheet-script", input, #"[{"action":"convert","slots":[1],"record":"roundRectangle","grid":0}]"#).status != 0)
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic), item = archive.original.order[0]
    rectangle.parent = nil; rectangle.properties["UNIQUEID"] = "LIBUIDXX"
    let model = try LibraryEdit.insertObject(item, .node(rectangle)).apply(to: archive.original)
    let library = folder.appending(path: "Input.SchLib"), converted = folder.appending(path: "Output.SchLib")
    try archive.preservingData(model).write(to: library)
    let before = model.items[item]!.schematic!, slot = try #require(before.drawingOrder.last { before.nodes[$0]?.record == .rectangle }).slot
    let libraryResult = try run("library-script", library, """
    [{"action":"convert","item":"Symbol","kind":"node","slot":\(slot),"record":"roundRectangle","group":"Shape"},
     {"action":"undo"},{"action":"redo"}]
    """, converted)
    #expect(libraryResult.status == 0, "\(libraryResult.out) \(libraryResult.err)")
    let symbol = try SchematicLibrary(contentsOf: converted).symbol(named: "Symbol", preservingRoot: true).schematic
    let node = try #require(symbol.drawingOrder.compactMap { symbol.nodes[$0] }.first { $0.uniqueID == "LIBUIDXX" })
    #expect(node.record == .roundRectangle && node[coordinate: "CORNERXRADIUS"] == 1_000_000)
    #expect(try run("library-script", library, "[{\"action\":\"convert\",\"item\":\"Symbol\",\"kind\":\"node\",\"slot\":\(slot),\"record\":\"ellipse\"}]").status != 0)
}
#endif
