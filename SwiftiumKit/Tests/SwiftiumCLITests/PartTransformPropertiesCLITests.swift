#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class PartTransformPropertiesCLIMarker {}
@Suite struct PartTransformPropertiesCLITests {
    @Test func inspectSheetSymbolUsesOwnedTextsAndContainingSheet() throws {
        let folder = Corpus.package.appending(path: ".build/qm-s4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Parent.SchDoc")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=15|XSIZE=100|YSIZE=100",
            "|RECORD=32|OWNERINDEX=1|TEXT=Child", "|RECORD=33|OWNERINDEX=1|TEXT=Child.SchDoc"])
        try bytes.write(to: input)
        let result = try TestProcess.run(Bundle(for: PartTransformPropertiesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["inspect", input.path, "--object", "SchematicNode(1)", "--json"])
        try #require(result.status == 0, "\(result.out)\n\(result.err)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
        let info = try #require(json["info"] as? [String: Any])
        let properties = try #require(info["properties"] as? [[String: Any]])
        for (name, value) in [("Designator", "Child"), ("File name", "Child.SchDoc"), ("Sheet", "Parent.SchDoc")] {
            #expect(properties.contains { $0["name"] as? String == name && $0["value"] as? String == value })
        }
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test(arguments: ["X", "Y", "Orientation"]) func explicitChildValueWinsAfterOwnerTransform(key: String) throws {
        let folder = Corpus.package.appending(path: ".build/qm-s5-selection-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=1|LOCATION.X=10|LOCATION.Y=10",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1|LOCATION.X=20|LOCATION.Y=20|ORIENTATION=1"])
        try bytes.write(to: input)
        for undo in [false, true] {
            let output = folder.appending(path: undo ? "Undo.SchDoc" : "Edited.SchDoc")
            var steps: [[String: Any]] = [["action": "properties", "slots": [2, 1], "fields": [key: key == "Orientation" ? "90°" : "200 mil"]]]
            if undo { steps.append(["action": "undo"]) }
            try JSONSerialization.data(withJSONObject: steps).write(to: script)
            let result = try TestProcess.run(Bundle(for: PartTransformPropertiesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
            #expect(result.status == 0, "\(result.out)\n\(result.err)")
            if undo { #expect(try Data(contentsOf: output) == bytes); continue }
            let sheet = try SchematicDocument(contentsOf: output).schematic
            for id in sheet.drawingOrder.dropFirst() {
                let node = try #require(sheet.nodes[id])
                if key == "X" { #expect(node.location.x == 2_000_000) }
                if key == "Y" { #expect(node.location.y == 2_000_000) }
                if key == "Orientation" { #expect(node.orientation == 1) }
            }
        }
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test func mixedPartAndDesignatorSelectionKeepsTransformedPosition() throws {
        let folder = Corpus.package.appending(path: ".build/qm-s4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1|LOCATION.X=100|LOCATION.Y=200"])
        try bytes.write(to: input)
        for undo in [false, true] {
            let output = folder.appending(path: undo ? "Undo.SchDoc" : "Edited.SchDoc")
            let steps = #"[{"action":"properties","slots":[2,1],"fields":{"Orientation":"90°"}}"# + (undo ? #",{"action":"undo"}]"# : "]")
            try Data(steps.utf8).write(to: script)
            let result = try TestProcess.run(Bundle(for: PartTransformPropertiesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
            #expect(result.status == 0, "\(result.out)\n\(result.err)")
            if undo { #expect(try Data(contentsOf: output) == bytes); continue }
            let sheet = try SchematicDocument(contentsOf: output).schematic
            #expect(sheet.nodes[sheet.drawingOrder[1]]?.orientation == 1)
            #expect(sheet.nodes[sheet.drawingOrder[2]]?.location == .init(x: 0, y: 10_000_000))
            #expect(sheet.nodes[sheet.drawingOrder[2]]?.orientation == 1)
        }
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test func sheetScriptPartTransformsAndSheetSymbolTexts() throws {
        let folder = Corpus.package.appending(path: ".build/qm-s4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|CURRENTPARTID=2",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1|LOCATION.X=10|LOCATION.Y=0",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=0|PINLENGTH=10|OWNERPARTID=2",
            "|RECORD=27|LOCATIONCOUNT=2|X1=20|Y1=0|X2=30|Y2=0",
            "|RECORD=15|LOCATION.X=500|XSIZE=300|YSIZE=200",
            "|RECORD=32|OWNERINDEX=5|TEXT=Child", "|RECORD=33|OWNERINDEX=5|TEXT=Child.SchDoc"])
        try bytes.write(to: input)
        for undo in [false, true] {
            let output = folder.appending(path: undo ? "Undo.SchDoc" : "Edited.SchDoc")
            let steps = #"[{"action":"properties","slots":[1],"fields":{"X":"1000 mil","Y":"500 mil","Orientation":"90°","Mirrored":"Yes","Description":"Edited"}},{"action":"properties","slots":[5],"fields":{"Designator":"Renamed","File name":"New.SchDoc"}}"# + (undo ? #",{"action":"undo"},{"action":"undo"}]"# : "]")
            try Data(steps.utf8).write(to: script)
            let result = try TestProcess.run(Bundle(for: PartTransformPropertiesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
            #expect(result.status == 0, "\(result.out)\n\(result.err)")
            let sheet = try SchematicDocument(contentsOf: output).schematic
            if undo { #expect(try Data(contentsOf: output) == bytes); continue }
            let part = try #require(sheet.nodes[sheet.drawingOrder[1]])
            #expect(part.location == .init(x: 10_000_000, y: 5_000_000) && part.orientation == 1 && part.mirrored)
            #expect(part.properties["COMPONENTDESCRIPTION"] == "Edited" && part.properties["CURRENTPARTID"] == "2")
            // Turned a quarter, then mirrored (B1813): the designator 10 right of the part goes 10 up.
            #expect(sheet.nodes[sheet.drawingOrder[2]]?.location == .init(x: 10_000_000, y: 6_000_000))
            #expect(sheet.nodes[sheet.drawingOrder[4]]?.content == .path([.init(x: 2_000_000), .init(x: 3_000_000)], closed: false))
            #expect(sheet.nodes[sheet.drawingOrder[6]]?.content == .text("Renamed"))
            #expect(sheet.nodes[sheet.drawingOrder[7]]?.content == .text("New.SchDoc"))
        }
        #expect(try Data(contentsOf: input) == bytes)
    }
}
#endif
