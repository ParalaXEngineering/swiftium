#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport

private final class QMS2SchemaCLIMarker {}
@Test func qmS2SchemaCLIUsesSharedPropertiesForAllThreeFormats() async throws {
    let folder = Corpus.package.appending(path: ".build/qm-s2-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func run(_ command: String, _ input: URL, _ steps: String, _ output: URL) throws {
        let script = folder.appending(path: "Script.json")
        try Data(steps.utf8).write(to: script)
        let result = try TestProcess.run(Bundle(for: QMS2SchemaCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            [command, input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status == 0, "\(result.out) \(result.err)")
    }
    let source = try SchematicDocument.newSheet()
    var sheet = source.schematic, pin = SchematicNode.altiumDefault(.pin)
    var component = SchematicNode(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "Symbol")); component.parent = sheet.drawingOrder[0]
    let parent = sheet.nodes.append(component); sheet.drawingOrder.append(parent)
    pin.parent = parent; sheet.drawingOrder.append(sheet.nodes.append(pin))
    let schdoc = folder.appending(path: "Input.SchDoc"), savedSheet = folder.appending(path: "Output.SchDoc")
    try source.preservingData(sheet).write(to: schdoc)
    try run("sheet-script", schdoc, #"[{"action":"properties","slots":[2],"fields":{"Pin swap ID":"2"}}]"#, savedSheet)
    let reopenedSheet = try SchematicDocument(contentsOf: savedSheet).schematic
    #expect(reopenedSheet.nodes[reopenedSheet.drawingOrder[2]]?.properties["SWAPIDPIN"] == "2")
    let schlib = folder.appending(path: "Input.SchLib"), savedSymbol = folder.appending(path: "Output.SchLib")
    try LibraryFixture.schematic().write(to: schlib)
    try run("library-script", schlib, #"[{"action":"properties","item":"Symbol","kind":"node","slot":1,"fields":{"Pin swap ID":"3"}},{"action":"properties","item":"Symbol","kind":"node","slot":3,"fields":{"Line style":"Dash Dotted"}}]"#, savedSymbol)
    let symbol = try SchematicLibrary(contentsOf: savedSymbol).symbol(named: "Symbol", preservingRoot: true).schematic
    #expect(symbol.nodes[symbol.drawingOrder[1]]?.properties["SWAPIDGROUP"] == "3")
    #expect(symbol.nodes[symbol.drawingOrder[3]]?.lineStyle == 3)
    let pcblib = folder.appending(path: "Input.PcbLib"), savedFootprint = folder.appending(path: "Output.PcbLib")
    try LibraryFixture.pcb().write(to: pcblib)
    try run("library-script", pcblib, #"[{"action":"properties","item":"Footprint","kind":"track","slot":0,"fields":{"Locked":"Yes","Keepout":"Yes"}},{"action":"place","item":"Footprint","tool":"fill","points":[{"x":0,"y":0},{"x":1000000,"y":1000000}]},{"action":"properties","item":"Footprint","kind":"fill","slot":0,"fields":{"Width":"400 mil","Height":"300 mil"}}]"#, savedFootprint)
    let board = try await PcbLibrary(contentsOf: savedFootprint).footprint(named: "Footprint").board
    #expect(board.tracks.ids.first(where: { _ in true }).flatMap { board.tracks[$0] }?.header.flags == 0x0208)
    let fill = try #require(board.fills.ids.first(where: { _ in true }).flatMap { board.fills[$0] })
    #expect(fill.x2 - fill.x1 == 4_000_000 && fill.y2 - fill.y1 == 3_000_000)
}
#endif
