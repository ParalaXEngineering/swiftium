#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class PCBViewerCLIMarker {}
func pcbViewerCLI(_ arguments: [String]) throws -> (Int32, Data) {
    let process = try TestProcess.run(Bundle(for: PCBViewerCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        arguments)
    let data = Data(process.out.utf8)
    return (process.status, data)
}

@Suite struct PCBViewerCLITests {
    @Test(arguments: ["project", "member", "project-link", "member-link", "folder-link", "board"])
    func scene3dRefusesProjectAndMemberAliases(destination: String) async throws {
        let folder = Corpus.package.appending(path: ".build/l1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "B.PcbDoc"), project = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "A.SchDoc")
        try PCBViewerFixture.board().write(to: board)
        try schematicFixture(["|RECORD=31"]).write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.PcbDoc\n".utf8).write(to: project)
        let sources = try [project, sheet, board].map { ($0, try Data(contentsOf: $0)) }
        let target = destination == "board" ? board : destination.hasPrefix("project") ? project : sheet
        var output = target
        if destination.hasSuffix("-link") {
            let link = folder.appending(path: "alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination == "folder-link" ? folder : target)
            output = destination == "folder-link" ? link.appending(path: sheet.lastPathComponent) : link
        }
        #expect(try pcbViewerCLI(["scene3d", board.path, "--project", project.path, "--output", output.path, "--width", "32", "--height", "32"]).0 != 0)
        for (url, bytes) in sources { #expect(try Data(contentsOf: url) == bytes) }
        #expect(try ProjectDocument(contentsOf: project).problems.isEmpty)
        #expect(try SchematicDocument(contentsOf: sheet).problems.isEmpty)
        #expect(try await PcbDocument(contentsOf: board).board.components.count == 1)
    }

    @Test func pcbTextInspectRenderAndThreeDUseSharedViewerFacts() async throws {
        let folder = Corpus.package.appending(path: ".build/i8-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "Board.PcbDoc"), project = folder.appending(path: "Project.PrjPcb")
        let bytes = PCBViewerFixture.board(); try bytes.write(to: board)
        try Data("[Design]\n[Document1]\nDocumentPath=Board.PcbDoc\n[Parameter1]\nName=Revision\nValue=CLI revision\n".utf8).write(to: project)
        func json(_ arguments: [String]) throws -> [String: Any] {
            let result = try pcbViewerCLI(arguments + ["--json"])
            try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            return try #require(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
        }
        #expect(try pcbViewerCLI(["text", board.path, "--project", project.path, "--variant", "Unknown"]).0 != 0)
        let text = try json(["text", board.path, "--project", project.path])
        let texts = try #require(text["texts"] as? [[String: Any]])
        for (raw, value) in [(".Designator", "U1"), (".Comment", "Controller"), (".Layer_Name", "Top Layer"),
                             (".Board_Name", "Board.PcbDoc"), (".Revision", "CLI revision"), (".Maker", "Müller")] {
            #expect(texts.first { $0["raw"] as? String == raw }?["resolved"] as? String == value)
        }
        let inspection = try json(["inspect", board.path, "--object", "Component(0)", "--project", project.path])
        let info = try #require(inspection["info"] as? [String: Any]), parameters = try #require(info["parameters"] as? [[String: Any]])
        #expect(parameters.first { $0["name"] as? String == "Maker" }?["value"] as? String == "Müller")
        let rendering = try json(["render", board.path, "--project", project.path, "--backend", "cg", "--width", "64", "--height", "64", "--output", folder.appending(path: "Board.png").path])
        #expect((rendering["objects"] as? Int ?? 0) >= 7)
        let scene = try json(["scene3d", board.path, "--project", project.path])
        let issues = try #require(scene["issues"] as? [String])
        #expect(!issues.contains { $0.contains("without its holes") || $0.contains("cutouts are unsupported") })
        let ortho = try #require(try json(["scene3d", board.path, "--ortho", "bottom"])["camera"] as? [String: Any])
        #expect(ortho["orthographic"] as? Bool == true && ortho["elevation"] as? Double == -.pi / 2 && scene["camera"].flatMap { $0 as? [String: Any] }?["orthographic"] as? Bool == false)
        #expect(try pcbViewerCLI(["scene3d", board.path, "--ortho", "side"]).0 != 0)
        #expect(try Data(contentsOf: board) == bytes)
    }

    /// `--palette realistic` fits the view to the board rings; `--mono` drops the composition and fits the scene bounds.
    @Test func realisticFitsTheBoardRingsAndMonoTheSceneBounds() throws {
        let folder = Corpus.package.appending(path: ".build/e3-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "Board.PcbDoc"); try PCBViewerFixture.board().write(to: board)
        func fit(_ extra: [String]) throws -> (ticks: Double, center: [String: Any], scene: [String: Any]) {
            let out = folder.appending(path: UUID().uuidString + ".png").path
            let result = try pcbViewerCLI(["render", board.path, "--backend", "cg", "--width", "200", "--height", "200", "--output", out, "--json"] + extra)
            #expect(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            let json = try #require(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
            return (try #require(json["ticksPerPixel"] as? Double), try #require(json["center"] as? [String: Any]), try #require(json["sceneBounds"] as? [String: Any]))
        }
        let plain = try fit([]), realistic = try fit(["--palette", "realistic"]), mono = try fit(["--palette", "realistic", "--mono"])
        func number(_ dictionary: [String: Any], _ key: String) throws -> Double { try #require((dictionary[key] as? NSNumber)?.doubleValue) }
        // Mono fits the scene bounds: their centre, and ticksPerPixel = largest side / 200 px * 1.1.
        let s = plain.scene, sceneWidth = try number(s, "maxX") - number(s, "minX"), sceneHeight = try number(s, "maxY") - number(s, "minY")
        let sceneCenter = (x: try (number(s, "minX") + number(s, "maxX")) / 2, y: try (number(s, "minY") + number(s, "maxY")) / 2)
        for run in [plain, mono] {
            #expect(try abs(number(run.center, "x") - sceneCenter.x) < 1 && abs(number(run.center, "y") - sceneCenter.y) < 1, "centre of the scene bounds")
            #expect(abs(run.ticks - max(1, max(sceneWidth, sceneHeight) / 200 * 1.1)) < 1)
        }
        // Realistic fits the fixture's board outline (0...10 000 000 ticks square), which differs from the scene bounds (texts, cutouts).
        #expect(try abs(number(realistic.center, "x") - 5_000_000) < 1 && abs(number(realistic.center, "y") - 5_000_000) < 1, "centre of the board rings")
        #expect(abs(realistic.ticks - 55_000) < 1, "10 000 000 ticks / 200 px * 1.1")
        #expect(try abs(sceneCenter.x - 5_000_000) > 1 || abs(sceneCenter.y - 5_000_000) > 1 || abs(sceneWidth - 10_000_000) > 1, "the fixture's scene bounds differ from its rings")
    }

    /// `render --output x.pdf|x.svg` writes a 1:1 vector page (either side) and refuses the raster sizing options; `scene3d
    /// --output x.pdf|x.svg` needs `--ortho` and no `--metal`.
    @Test func renderAndScene3DWriteVectorPages() throws {
        let folder = Corpus.package.appending(path: ".build/e3-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = folder.appending(path: "Board.PcbDoc"); try PCBViewerFixture.board().write(to: board)
        func out(_ name: String) -> String { folder.appending(path: name).path }
        for (name, side) in [("top.pdf", "top"), ("bottom.pdf", "bottom"), ("top.svg", "top")] {
            let result = try pcbViewerCLI(["render", board.path, "--palette", "realistic", "--side", side, "--output", out(name), "--json"])
            #expect(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            let data = try Data(contentsOf: URL(filePath: out(name)))
            #expect(name.hasSuffix(".pdf") ? data.starts(with: Data("%PDF".utf8)) : String(decoding: data, as: UTF8.self).contains("<svg"))
        }
        #expect(try Data(contentsOf: URL(filePath: out("top.pdf"))) != Data(contentsOf: URL(filePath: out("bottom.pdf"))))
        #expect(try pcbViewerCLI(["render", board.path, "--side", "bottom", "--backend", "cg", "--width", "64", "--height", "64", "--output", out("b.png")]).0 == 0)
        for refused in [["--width", "64"], ["--zoom", "2"], ["--pixel-mm", "0.1"], ["--center-mm", "1,1"]] {
            #expect(try pcbViewerCLI(["render", board.path, "--output", out("refused.pdf")] + refused).0 != 0)
        }
        #expect(try pcbViewerCLI(["render", board.path, "--side", "left", "--output", out("refused.png")]).0 != 0)
        #expect(!FileManager.default.fileExists(atPath: out("refused.pdf")))
        #expect(try pcbViewerCLI(["scene3d", board.path, "--ortho", "top", "--output", out("3d.svg")]).0 == 0)
        #expect(String(decoding: try Data(contentsOf: URL(filePath: out("3d.svg"))), as: UTF8.self).contains("<path "))
        #expect(try pcbViewerCLI(["scene3d", board.path, "--output", out("3d.pdf")]).0 != 0)
        #expect(try pcbViewerCLI(["scene3d", board.path, "--ortho", "top", "--metal", "--output", out("3d.pdf")]).0 != 0)
        #expect(try pcbViewerCLI(["scene3d", board.path, "--ortho", "top", "--orbit", "0.1,0.1", "--output", out("3d.pdf")]).0 != 0)
        #expect(try pcbViewerCLI(["scene3d", board.path, "--ortho", "top", "--explode", "0.5", "--output", out("3d.pdf")]).0 != 0)
    }
}
#endif
