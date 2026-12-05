#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class SheetOptionsCLIMarker {}
@Suite struct SheetOptionsCLITests {
    @Test(arguments: [
        "|RECORD=31|SheetStyle=1|WorkspaceOrientation=01|BorderOn=T",
        "|RECORD=31|SheetStyle= 01 |WorkspaceOrientation= +01 |BorderOn=T",
        "|RECORD=31|SheetStyle= 01 |WorkspaceOrientation= 01 |UseCustomSheet=T|CustomX= 01500 |CustomX_Frac= +12345 |CustomY= 0950 |CustomY_Frac= 54321 |BorderOn=T"
    ]) func borderOnlyEditPreservesImportedSizingAndTokens(record: String) throws {
        let folder = Corpus.package.appending(path: ".build/qm-s5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json"), output = folder.appending(path: "Output.SchDoc")
        let bytes = schematicFixture([record]), document = try SchematicDocument(data: bytes)
        let before = try #require(document.schematic.nodes[document.schematic.drawingOrder[0]])
        try bytes.write(to: input)
        try Data(#"[{"action":"sheet-options","options":{"borderOn":false}}]"#.utf8).write(to: script)
        let result = try TestProcess.run(Bundle(for: SheetOptionsCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status == 0, "\(result.out)\n\(result.err)")
        let reopened = try SchematicDocument(contentsOf: output), sheet = reopened.schematic
        let source = try #require(sheet.nodes.source(of: sheet.drawingOrder[0]))
        #expect(Data(reopened.streams[Int(source.stream)].data[source.range]) == Data(schBlock(record.replacingOccurrences(of: "BorderOn=T", with: "BorderOn=F"))))
        #expect(sheet.nodes[sheet.drawingOrder[0]]?.content == before.content)
        #expect(try Data(contentsOf: input) == bytes)
    }
    @Test func sheetOptionsSaveReopenUndoAndRestoreStandardSize() throws {
        let folder = Corpus.package.appending(path: ".build/qm-s5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json")
        let bytes = try SchematicDocument.newSheet(size: .a3).originalData
        try bytes.write(to: input)
        let options: [String: Any] = ["portrait": true, "useCustomSheet": true, "customWidth": 141_968_504, "customHeight": 75_984_252,
            "xZones": 8, "yZones": 5, "marginWidth": 3_012_345, "borderOn": false, "titleBlockOn": false,
            "titleBlockStyle": 1, "referenceZonesOn": false, "referenceZoneStyle": 1, "showTemplateGraphics": true,
            "sheetColor": 16_777_215, "borderColor": 255, "displayUnit": 1]
        for mode in ["custom", "standard", "undo"] {
            let output = folder.appending(path: mode + ".SchDoc")
            var steps: [[String: Any]] = [["action": "sheet-options", "options": options]]
            if mode == "standard" { steps.append(["action": "sheet-options", "options": ["useCustomSheet": false]]) }
            if mode == "undo" { steps.append(["action": "undo"]) }
            try JSONSerialization.data(withJSONObject: steps).write(to: script)
            let result = try TestProcess.run(Bundle(for: SheetOptionsCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
                ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
            #expect(result.status == 0, "\(result.out)\n\(result.err)")
            if mode == "undo" { #expect(try Data(contentsOf: output) == bytes); continue }
            let sheet = try SchematicDocument(contentsOf: output).schematic
            let node = try #require(sheet.nodes[sheet.drawingOrder[0]])
            let fields = ["SHEETSTYLE": "1", "WORKSPACEORIENTATION": "1", "USECUSTOMSHEET": mode == "custom" ? "T" : "F",
                "CUSTOMX": "1419", "CUSTOMX_FRAC": "68504", "CUSTOMY": "759", "CUSTOMY_FRAC": "84252",
                "CUSTOMXZONES": "8", "CUSTOMYZONES": "5", "CUSTOMMARGINWIDTH": "30", "CUSTOMMARGINWIDTH_FRAC": "12345",
                "BORDERON": "F", "TITLEBLOCKON": "F", "DOCUMENTBORDERSTYLE": "1", "REFERENCEZONESON": "T", "REFERENCEZONESTYLE": "1",
                "SHOWTEMPLATEGRAPHICS": "T", "AREACOLOR": "16777215", "COLOR": "255", "DISPLAY_UNIT": "1"]
            for (key, value) in fields { #expect(node.properties[key] == value, "\(key)") }
            guard case let .sheet(width, height, _) = node.content else { Issue.record("Missing sheet"); continue }
            #expect(width == (mode == "custom" ? 141_968_504 : 111_000_000))
            #expect(height == (mode == "custom" ? 75_984_252 : 155_000_000))
        }
        #expect(try Data(contentsOf: input) == bytes)
    }
    @Test func invalidSheetOptionsDoNotPublishOutput() throws {
        let folder = Corpus.package.appending(path: ".build/qm-s5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json"), output = folder.appending(path: "Output.SchDoc")
        let bytes = try SchematicDocument.newSheet().originalData
        try bytes.write(to: input)
        try Data(#"[{"action":"sheet-options","options":{"customWidth":0}}]"#.utf8).write(to: script)
        let result = try TestProcess.run(Bundle(for: SheetOptionsCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", input.path, "--script", script.path, "--output", output.path, "--json"])
        #expect(result.status != 0)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: input) == bytes)
    }
}
#endif
