#if os(macOS)
import Foundation
import AltiumContainer
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import AltiumFormats

private final class FootprintCLIMarker {}
@Test func footprintAuthoringCLIPropertiesSTEPPlacementRemovalAndUndo() async throws {
    let root = Corpus.package
    let directory = root.appending(path:".build/a4-cli-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let input = directory.appending(path:"Input.PcbLib"),script = directory.appending(path:"Steps.json"),output = directory.appending(path:"Output.PcbLib")
    try await LibraryFile.create(at:input)
    let archive = try await EditableLibraryArchive(data:Data(contentsOf:input),kind:.pcb),name = archive.original.items[archive.original.order[0]]!.name
    let step = root.appending(path:"Tests/SwiftiumSTEPTests/Fixtures/box-mm.step")
    let edits: [[String:Any]] = [
        ["action":"footprint-properties","item":name,"footprintProperties":["name":"CLI Part","description":"Authoring","height":500_000]],
        ["action":"link-step","item":"CLI Part","file":step.path,"placement":["x":1_000_000,"y":2_000_000,"standoff":100_000,"rotation":90,"rotationX":0,"rotationY":0,"rotationZ":0]],
        ["action":"body-placement","item":"CLI Part","slot":0,"placement":["x":3_000_000,"y":0,"standoff":200_000,"rotation":180,"rotationX":0,"rotationY":0,"rotationZ":0]],
        ["action":"remove-body","item":"CLI Part","slot":0], ["action":"undo"]
    ]
    try JSONSerialization.data(withJSONObject:edits).write(to:script)
    func run(_ arguments: [String]) throws -> (Int32,[String:Any]) {
        let process = try TestProcess.run(Bundle(for:FootprintCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path:"swiftium"),
            arguments+["--json"])
        let bytes = Data(process.out.utf8)
        return (process.status,try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any]))
    }
    let result = try run(["library-script",input.path,"--script",script.path,"--output",output.path])
    #expect(result.0 == 0 && (result.1["transactions"] as? [Any])?.count == 5)
    let inspect = try run(["library-inspect",output.path])
    let item = try #require((inspect.1["items"] as? [[String:Any]])?.first)
    #expect((item["footprint"] as? [String:Any])?["height"] as? Int == 500_000)
    let body = try #require((item["bodies"] as? [[String:Any]])?.first)
    #expect((body["placement"] as? [String:Any])?["x"] as? Int == 3_000_000)
    let reopened = try await EditableLibraryArchive(data:Data(contentsOf:output),kind:.pcb)
    let row = reopened.original.items[reopened.original.order[0]]!
    #expect(row.board?.bodies.count == 1 && row.height == 500_000 && row.name == "CLI Part")
    #expect(try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models").stepPayload(modelID:try #require(row.stepBodies[0]?.modelID)) == Data(contentsOf:step))
    #expect(try Data(contentsOf:input) == archive.container.data)
}
#endif
