#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

private final class SheetParameterDeletionCLIMarker {}
@Test(arguments: ["delete", "remove"]) func sheetScriptParameterDeletionAndRemovalUndoExactly(action: String) throws {
    let folder = Corpus.package.appending(path: ".build/qb2-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json")
    let original = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=10k|ISHIDDEN=F"])
    try original.write(to: input)
    for undo in [false, true] {
        let output = folder.appending(path: undo ? "Undone.SchDoc" : "Edited.SchDoc")
        try Data((undo ? #"[{"action":"\#(action)","slots":[2]},{"action":"undo"}]"# : #"[{"action":"\#(action)","slots":[2]}]"#).utf8).write(to: script)
        let result = try TestProcess.run(Bundle(for: SheetParameterDeletionCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status == 0, "\(result.out)\n\(result.err)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
        #expect((json["transactions"] as? [Any])?.count == (undo ? 2 : 1))
        let reopened = try SchematicDocument(contentsOf: output).schematic
        if action == "remove", !undo {
            #expect(reopened.all(SchematicParameter.init).isEmpty && reopened.nodes.count == 2)
        } else {
            let parameter = try #require(reopened.all(SchematicParameter.init).first)
            #expect(parameter.name == "Value" && parameter.value == "10k" && parameter.hidden == !undo)
            #expect(reopened.nodes.count == 3)
        }
        if undo { #expect(try Data(contentsOf: output) == original) }
    }
    #expect(try Data(contentsOf: input) == original)
}
#endif
