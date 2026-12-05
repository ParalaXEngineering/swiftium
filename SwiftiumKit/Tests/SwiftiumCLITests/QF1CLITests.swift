#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class QF1CLIMarker {}
@Suite struct QF1CLITests {
    @Test(arguments: [false, true])
    func duplicateOwnedParameterIdentitiesRefuseWithoutPublishingOrCompletingTransaction(existingOutput: Bool) async throws {
        let folder = Corpus.package.appending(path: ".build/qf1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchLib"), output = folder.appending(path: "Output.SchLib"), script = folder.appending(path: "Script.json")
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        var library = archive.original
        let itemID = library.order[0], item = try #require(library.items[itemID]), pin = try #require(item.schematic?.drawingOrder[1])
        let original = try LibraryInteraction.propertyObject(.node(pin), in: item)
        var added = try #require(original.parameters.first); added.properties["NAME"] = "Second"
        for edit in try LibraryInteraction.properties([.node(pin)], item: itemID, in: item, fields: [:], context: .init(unit: .mil),
            parameters: original.parameters + [added], parameterIndices: [0, nil]) { library = try edit.apply(to: library) }
        let bytes = try archive.preservingData(library); try bytes.write(to: input)
        if existingOutput { try bytes.write(to: output) }
        let parameters = try LibraryInteraction.propertyObject(.node(pin), in: #require(library.items[itemID])).parameters
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as? [Any])
        let steps: [[String: Any]] = [
            ["action": "properties", "item": "Symbol", "kind": "node", "slot": pin.slot, "fields": ["Name": "Changed"]],
            ["action": "undo"],
            ["action": "properties", "item": "Symbol", "kind": "node", "slot": pin.slot, "fields": ["Name": "Lost"],
             "parameters": encoded, "parameterIndices": [0, 0]]
        ]
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let result = try TestProcess.run(Bundle(for: QF1CLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["library-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status != 0)
        let failure = try #require(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
        #expect((failure["error"] as? String)?.contains("Duplicate owned parameter identities") == true)
        #expect(failure["failedStep"] as? Int == 2 && failure["saved"] as? Bool == false)
        #expect((failure["transactions"] as? [Any])?.count == 2)
        #expect(try Data(contentsOf: input) == bytes)
        #expect(FileManager.default.fileExists(atPath: output.path) == existingOutput)
        if existingOutput { #expect(try Data(contentsOf: output) == bytes) }
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: input), kind: .schematic)
        let sheet = try #require(reopened.original.items[reopened.original.order[0]]?.schematic)
        #expect(LibraryProperties.ownedParameters(sheet.drawingOrder[1], in: sheet).count == 2)
    }

    @Test func libraryPropertiesRefusesInvalidBezierAndRemovesOwnedParameters() async throws {
        let folder = Corpus.package.appending(path: ".build/qf1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchLib"), output = folder.appending(path: "Output.SchLib"), script = folder.appending(path: "Script.json")
        let original = LibraryFixture.schematic(); try original.write(to: input)
        func run(_ steps: String) throws -> TestProcess.Result {
            try Data(steps.utf8).write(to: script)
            return try TestProcess.run(Bundle(for: QF1CLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["library-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        }
        let refused = try run(#"[{"action":"convert","item":"Symbol","kind":"node","slot":3,"record":"bezier"},{"action":"properties","item":"Symbol","kind":"node","slot":6,"fields":{"Vertices":"0,0; 100,0; 200,0; 300,0; 400,0"}}]"#)
        #expect(refused.status != 0)
        #expect(refused.out.contains("Bezier needs 4 points plus 3 per additional segment"))
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let saved = try run(#"[{"action":"properties","item":"Symbol","kind":"node","slot":1,"fields":{},"parameters":[],"parameterIndices":[]}]"#)
        #expect(saved.status == 0, "\(saved.out) \(saved.err)")
        let archive = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: .schematic)
        let sheet = try #require(archive.original.items[archive.original.order[0]]?.schematic)
        #expect(LibraryProperties.ownedParameters(sheet.drawingOrder[1], in: sheet).isEmpty)
        #expect(sheet.drawingOrder.count == 5)
        #expect(try Data(contentsOf: input) == original)
    }
}
#endif
