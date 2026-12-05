#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class NoERCCLIMarker {}
@Suite struct NoERCCLITests {
    @Test(arguments: [["SEU_UNC,SEO_UNC"], ["\"SEU_UNC\""], ["UNSUPPORTED"]])
    func invalidArraysRefuseWithoutWriting(codes: [String]) throws {
        let folder = Corpus.package.appending(path: ".build/q1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "S.SchDoc"), output = folder.appending(path: "Edited.SchDoc"), script = folder.appending(path: "Steps.json")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=22|SUPPRESSALL=F"])
        try bytes.write(to: input)
        try JSONSerialization.data(withJSONObject: [["action": "properties", "slots": [1], "fields": ["Connection pairs": codes]]]).write(to: script)
        let result = try TestProcess.run(Bundle(for: NoERCCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status != 0)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: input) == bytes)
    }
    @Test func propertiesAcceptSuppressionArraysAndReopen() throws {
        let folder = Corpus.package.appending(path: ".build/q1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "S.SchDoc"), output = folder.appending(path: "Edited.SchDoc"), script = folder.appending(path: "Steps.json")
        try schematicFixture(["|RECORD=31", "|RECORD=22|SYMBOL=Thin Cross|SUPPRESSALL=T|ISACTIVE=T|ERRORKINDSETTOSUPPRESS=\"Future rule\"|CONNECTIONPAIRSTOSUPPRESS=FUTURE_PAIR"]).write(to: input)
        let steps: [[String: Any]] = [["action": "properties", "slots": [1], "fields": ["Symbol": "Checkbox", "Active": "No", "Suppress": "Specific violations", "Suppressed violations": ["Nets with no driving source", "Nets with only one pin"], "Connection pairs": ["SEU_UNC"]]]]
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let result = try TestProcess.run(Bundle(for: NoERCCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status == 0, "\(result.out) \(result.err)")
        let reopened = try SchematicDocument(contentsOf: output), node = try #require(reopened.schematic.nodes[reopened.schematic.drawingOrder[1]])
        #expect(node.properties["SYMBOL"] == "Checkbox" && node.properties["ISACTIVE"] == "F" && node.properties["SUPPRESSALL"] == "F")
        #expect(node.properties["ERRORKINDSETTOSUPPRESS"] == "\"Future rule\",\"Nets with no driving source\",\"Nets with only one pin\"")
        #expect(node.properties["CONNECTIONPAIRSTOSUPPRESS"] == "FUTURE_PAIR,SEU_UNC")
    }
}
#endif
