#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

private final class BinaryPinClipboardCLIMarker {}

@Test func libraryClipboardCLIPastesBinaryPinAcrossDifferingFontTables() async throws {
    let sourceURL = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
    guard FileManager.default.fileExists(atPath: sourceURL.path) else { try Test.cancel("Native binary pin library unavailable") }
    let sourceBytes = try Data(contentsOf: sourceURL)
    let sourceArchive = try await EditableLibraryArchive(data: sourceBytes, kind: .schematic)
    let sourceID = try #require(sourceArchive.original.order.first { id in
        sourceArchive.original.items[id]?.schematic?.drawingOrder.contains { sourceArchive.original.items[id]?.schematic?.nodes[$0]?.record == .pin } == true
    })
    let source = try #require(sourceArchive.original.items[sourceID]), sheet = try #require(source.schematic)
    let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin }), node = try #require(sheet.nodes[pin])
    let snapshot = try sourceArchive.selectionSource(item: sourceID, in: sourceArchive.original, objects: [.node(pin)])
    let raw = try #require(snapshot.copiedPrimitives[.node(pin)]?.bytes)
    #expect(raw[3] == 1)
    let directory = Corpus.package.appending(path: ".build/binary-pin-clipboard-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    for face in ["Times New Roman", "Arial"] {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var target = archive.original
        let targetID = target.order[0]
        var item = target.items[targetID]!
        item.fonts = [SchematicFont(name: face)]
        try target.items.update(targetID, to: item)
        let input = directory.appending(path: "Input-\(face).SchLib"), output = directory.appending(path: "Output-\(face).SchLib")
        let script = directory.appending(path: "Script.json"), inputBytes = try archive.preservingData(target)
        try inputBytes.write(to: input)
        let steps: [[String: Any]] = [
            ["action": "copy", "library": sourceURL.path, "item": source.name, "kind": "node", "slot": pin.slot],
            ["action": "paste", "item": item.name, "point": ["x": node.location.x, "y": node.location.y],
             "grid": 1, "part": node.part, "displayMode": node.displayMode]
        ]
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let process = try TestProcess.run(Bundle(for: BinaryPinClipboardCLIMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftium"),
            ["library-script", input.path, "--script", script.path, "--output", output.path, "--json"], mergeStandardError: true)
        let result = Data(process.out.utf8)
        #expect(process.status == 0, "\(String(decoding: result, as: UTF8.self))")
        guard process.status == 0 else { continue }
        let reopened = try SchematicLibrary(contentsOf: output).symbol(named: item.name, preservingRoot: true)
        // The implementation list stays the last record (B213); the pasted pin is the last record before it.
        let savedID = try #require(reopened.schematic.drawingOrder.last { reopened.schematic.nodes[$0]?.record != .implementationList }), saved = try #require(reopened.schematic.nodes[savedID])
        #expect(reopened.schematic.nodes[reopened.schematic.drawingOrder.last!]?.record == .implementationList)
        #expect(saved.record == .pin && saved.font == node.font)
        let record = try #require(reopened.schematic.nodes.source(of: savedID))
        #expect(Data(reopened.streams[Int(record.stream)].data[record.range]) == raw)
        #expect(try Data(contentsOf: input) == inputBytes)
    }
    #expect(try Data(contentsOf: sourceURL) == sourceBytes)
}
#endif
