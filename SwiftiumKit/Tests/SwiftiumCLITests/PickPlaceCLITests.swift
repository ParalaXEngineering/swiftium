#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumSession
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport

private final class PickPlaceCLIMarker {}
@Suite struct PickPlaceCLITests {
    private func run(_ args: [String]) throws -> TestProcess.Result {
        try TestProcess.run(Bundle(for: PickPlaceCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), args)
    }
    private func fixture(projectComments: Bool = false, componentDamage: String? = nil) throws -> URL {
        let folder = Corpus.package.appending(path: ".build/pickplace-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> (8 * $0)) } + Array(text.utf8) + [0]
        }
        func text(_ owner: UInt16) -> [UInt8] {
            func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
            var p = [UInt8](repeating: 0, count: 44); p[0] = 1
            p.replaceSubrange(3..<7, with: [255, 255, 255, 255])
            p[7] = UInt8(truncatingIfNeeded: owner); p[8] = UInt8(truncatingIfNeeded: owner >> 8)
            p.replaceSubrange(9..<13, with: [255, 255, 255, 255])
            p.replaceSubrange(21..<25, with: le(100_000)); p.replaceSubrange(36..<40, with: le(10_000))
            return [5] + le(p.count) + p + le(9) + [8] + Array(".Comment".utf8)
        }
        let parameters = projectComments ? props("|ID=Component#0|COUNT=1") + props("|NAME=Comment|VALUE=.Value")
            + props("|ID=Component#1|COUNT=1") + props("|NAME=Comment|VALUE=.Board_Name") : []
        var components =
            props("|LAYER=TOP|X=100mil|Y=-200mil|ROTATION=-90|SOURCEDESIGNATOR=R1|SOURCEUNIQUEID=\\PART0001|PATTERN=R0603")
            + props("|LAYER=BOTTOM|X=50mil|Y=25mil|ROTATION=450.1254|SOURCEDESIGNATOR=R2|SOURCEUNIQUEID=\\PART0002|PATTERN=R0402")
            + props("|LAYER=TOP|SOURCEDESIGNATOR=R3|COMPONENTKINDVERSION2=5")
        if let componentDamage {
            components = props("|LAYER=TOP|SOURCEDESIGNATOR=R1|" + (componentDamage == "framing" ? "X=100mil" : componentDamage))
                + (componentDamage == "framing" ? [1] : [])
        }
        try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top Layer")), ("Components6/Data", components),
            ("PrimitiveParameters/Data", parameters), ("Texts6/Data", projectComments ? text(0) + text(1) : [])]).bytes)
            .write(to: folder.appending(path: "B.PcbDoc"))
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
            "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=3|TEXT=R2"]).write(to: folder.appending(path: "A.SchDoc"))
        try Data(("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.PcbDoc\n[Parameter1]\nName=Value\nValue=10k\n"
            + "[ProjectVariant1]\nDescription=Lite\nVariationCount=1\nVariation1=Designator=R2|UniqueId=\\PART0002|Kind=1\n").utf8)
            .write(to: folder.appending(path: "P.PrjPcb"))
        return folder
    }

    @Test func projectCommentsMatchRenderedProjectValuesAndBoardName() async throws {
        let folder = try fixture(projectComments: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), project = folder.appending(path: "P.PrjPcb")
        let session = try await ProjectSession.open(project, store: DocumentStore())
        do {
            let table = try await session.pickPlaceTable(at: board.path)
            let rendered = try await session.pcbScene(at: board.path).scene.textLines.map(\.text)
            #expect(rendered == ["10k", "B.PcbDoc"])
            #expect(table.rows.map(\.comment) == rendered)
            let result = try run(["pickplace", board.path, "--project", project.path])
            try #require(result.status == 0, "\(result.err)")
            #expect(Data(result.out.utf8) == (try table.csv()))
            #expect(result.out.contains("\"R1\",\"10k\",") && result.out.contains("\"R2\",\"B.PcbDoc\","))
            let standalone = try run(["pickplace", board.path])
            #expect(standalone.status == 0 && standalone.out.contains("\"R2\",\"B.PcbDoc\","))
            await session.close()
        } catch { await session.close(); throw error }
    }

    @Test func standaloneAndVariantCSVMatchSessionAndParseIndependently() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), project = folder.appending(path: "P.PrjPcb"), output = folder.appending(path: "Lite.csv")
        let original = try Data(contentsOf: board)
        let standalone = try run(["pickplace", board.path, "--units", "mil"])
        try #require(standalone.status == 0, "\(standalone.err)")
        #expect(standalone.out.contains("\"R1\",\"\",\"TopLayer\",\"R0603\",\"100.000\",\"-200.000\",\"270\",\"\"\r\n"))
        #expect(standalone.out.contains("\"R2\",\"\",\"BottomLayer\",\"R0402\",\"50.000\",\"25.000\",\"90.125\",\"\"\r\n"))
        #expect(!standalone.out.contains("\"R3\""))
        let result = try run(["pickplace", board.path, "--project", project.path, "--variant", "Lite", "--output", output.path])
        try #require(result.status == 0, "\(result.err)")
        let session = try await ProjectSession.open(project, store: DocumentStore())
        let expected: Data
        do { expected = try await session.pickPlaceTable(at: board.path, variant: "Lite").csv(); await session.close() }
        catch { await session.close(); throw error }
        #expect(try Data(contentsOf: output) == expected)
        let csv = try TestProcess.run(URL(filePath: "/usr/bin/python3"), ["-c",
            "import csv,json,sys; print(json.dumps(list(csv.reader(open(sys.argv[1], encoding='utf-8', newline='')))))", output.path])
        try #require(csv.status == 0, "\(csv.err)")
        let rows = try JSONDecoder().decode([[String]].self, from: Data(csv.out.utf8))
        #expect(rows == [PickPlace.defaultColumns.map { $0.hasSuffix("-X") || $0.hasSuffix("-Y") ? $0 + "(mm)" : $0 }, ["R1", "", "TopLayer", "R0603", "2.5400", "-5.0800", "270", ""]])
        #expect(try Data(contentsOf: board) == original)
        #expect(try await PcbDocument(contentsOf: board).board.components.count == 3)
    }

    @Test(arguments: ["P.PrjPcb", "A.SchDoc", "B.PcbDoc", "project-link", "member-link", "folder-link"])
    func refusesProjectMemberAndSymlinkDestinations(destination: String) async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), project = folder.appending(path: "P.PrjPcb")
        let sources = try ["P.PrjPcb", "A.SchDoc", "B.PcbDoc"].map { name in (folder.appending(path: name), try Data(contentsOf: folder.appending(path: name))) }
        var output = folder.appending(path: destination)
        if destination.hasSuffix("-link") {
            let target = destination == "project-link" ? project : destination == "member-link" ? board : folder
            try FileManager.default.createSymbolicLink(at: output, withDestinationURL: target)
            if destination == "folder-link" { output = output.appending(path: "A.SchDoc") }
        }
        let result = try run(["pickplace", board.path, "--project", project.path, "--output", output.path])
        #expect(result.status != 0 && result.err.contains("overwrite a source"))
        for (url, bytes) in sources { #expect(try Data(contentsOf: url) == bytes) }
        #expect(try ProjectDocument(contentsOf: project).problems.isEmpty)
        #expect(try await PcbDocument(contentsOf: board).board.components.count == 3)
    }

    @Test func invalidOptionsAndExistingOutputPublishNothing() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), project = folder.appending(path: "P.PrjPcb"), output = folder.appending(path: "out.csv")
        for args in [["--units", "inches"], ["--variant", "Lite"], ["--project", project.path, "--variant", "Missing"]] {
            #expect(try run(["pickplace", board.path, "--output", output.path] + args).status != 0)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        let original = Data("owner data".utf8); try original.write(to: output)
        #expect(try run(["pickplace", board.path, "--output", output.path]).status != 0)
        #expect(try Data(contentsOf: output) == original)
        let input = try Data(contentsOf: board)
        #expect(try run(["pickplace", board.path, "--output", board.path]).status != 0)
        #expect(try Data(contentsOf: board) == input)
    }

    @Test(arguments: ["X=bad", "Y=bad", "ROTATION=bad", "framing"])
    func damagedComponentsPublishNoCSV(damage: String) throws {
        let folder = try fixture(componentDamage: damage)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), output = folder.appending(path: "out.csv")
        let original = try Data(contentsOf: board)
        for context in [[], ["--project", folder.appending(path: "P.PrjPcb").path]] {
            let stdout = try run(["pickplace", board.path] + context)
            #expect(stdout.status != 0 && stdout.out.isEmpty)
            #expect(stdout.err.contains("Components6/Data"))
            let file = try run(["pickplace", board.path, "--output", output.path] + context)
            #expect(file.status != 0 && file.out.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try Data(contentsOf: board) == original)
    }
}
#endif
