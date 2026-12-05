#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport
import AltiumFormats
import AltiumContainer
import SwiftiumModel

private final class LibraryItemCopyCLIMarker {}
@Test func libraryScriptCopiesItemsWithinAndBetweenLibraries() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appendingPathComponent("Input.PcbLib"), source = directory.appendingPathComponent("Source.PcbLib")
    let output = directory.appendingPathComponent("Output.PcbLib"), script = directory.appendingPathComponent("Script.json")
    let bytes = LibraryFixture.pcb()
    try bytes.write(to:input); try bytes.write(to:source)
    let steps: [[String:Any]] = [["action":"duplicate-item","item":"Footprint"],
                                ["action":"copy-item","item":"Footprint","library":source.path],
                                ["action":"undo"],["action":"redo"]]
    try JSONSerialization.data(withJSONObject:steps).write(to:script)
    let process = try TestProcess.run(Bundle(for:LibraryItemCopyCLIMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftium"),
        ["library-script",input.path,"--script",script.path,"--output",output.path,"--json"])
    let data = Data(process.out.utf8)
    #expect(process.status == 0)
    let result = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    let state = try #require(result["state"] as? [String:Any])
    let items = try #require(state["items"] as? [[String:Any]])
    #expect(items.compactMap { $0["name"] as? String } == ["Footprint","Footprint Copy","Footprint Copy 2"])
    #expect(try Data(contentsOf:input) == bytes)
    #expect(try Data(contentsOf:source) == bytes)
}
@Test func libraryScriptPasteAndDuplicateForwardPartAndDisplayMode() async throws {
    let root = Corpus.package
    let directory = root.appending(path:".build/a4-cli-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.SchLib"), output = directory.appending(path:"Output.SchLib"), script = directory.appending(path:"Script.json")
    let file = try CompoundFile(data:LibraryFixture.schematic(unknown:false))
    let data = try file.rebuilt(changing:["Symbol/PinWideText":nil,"Symbol/PinPackageLength":nil])
    try data.write(to:input)
    let steps: [[String:Any]] = [
        ["action":"copy","item":"Symbol","kind":"node","slot":1],
        ["action":"paste","item":"Symbol","point":["x":2_000_000,"y":0],"part":2,"displayMode":1],
        ["action":"duplicate","item":"Symbol","kind":"node","slot":1,"point":["x":4_000_000,"y":0],"part":2,"displayMode":1]
    ]
    try JSONSerialization.data(withJSONObject:steps).write(to:script)
    let process = try TestProcess.run(Bundle(for:LibraryItemCopyCLIMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftium"),
        ["library-script",input.path,"--script",script.path,"--output",output.path,"--json"])
    let response = Data(process.out.utf8)
    #expect(process.status == 0, "\(String(decoding:response,as:UTF8.self))")
    let symbol = try SchematicLibrary(contentsOf:output).symbol(named:"Symbol",preservingRoot:true)
    let added = symbol.schematic.drawingOrder.compactMap { symbol.schematic.nodes[$0] }.filter { $0.record == .pin && [2_000_000,4_000_000].contains($0.location.x) }
    #expect(added.count == 2)
    #expect(added.allSatisfy { $0.part == 2 && $0.displayMode == 1 })
    #expect(try Data(contentsOf:input) == data)
}

#endif
