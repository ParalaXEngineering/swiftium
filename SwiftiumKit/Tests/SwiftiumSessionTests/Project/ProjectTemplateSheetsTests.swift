import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import Testing

@Suite struct ProjectTemplateSheetsTests {
    func template() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "T.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        return url
    }
    func remove(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func sheets(_ url: URL) throws -> [ProjectTemplate.Sheet] { try ProjectTemplate.load(from: url).schematic.sheets }
    func refuses(_ fragment: String, _ body: () async throws -> Void) async {
        do { try await body(); Issue.record("expected a refusal containing \(fragment)") } catch { #expect("\(error)".contains(fragment), "\(error)") }
    }
    /// A SchDoc of a given size written outside the template.
    func schDoc(_ size: SchematicSheetSize, in folder: URL, named name: String = "Pick.SchDoc") throws -> URL {
        let document = try SchematicDocument.newSheet(size: size), file = folder.deletingLastPathComponent().appending(path: name)
        try document.preservingData(document.schematic).write(to: file)
        return file
    }
    func hiddenKind(_ file: URL) throws -> String? {
        let sheet = try SchematicDocument(data: Data(contentsOf: file)).schematic
        return sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .parameter && $0.properties["NAME"] == ProjectTemplate.sheetKindParameter }
            .map { node in #expect(node.hidden); return node.properties["TEXT"] ?? "" }
    }

    @Test func editsAddMoveRenameKindSizeTemplateRemove() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.addSheet(name: "Power", in: url)
        try await ProjectTemplate.addSheet(name: "Mech", kind: "mechanical", size: .a3, template: "Templates/M.SchDot", in: url)
        try await ProjectTemplate.addSheet(name: "Cover", kind: "cover", at: 1, in: url)
        try await ProjectTemplate.addSheet(name: "Hn", kind: "harness", in: url)
        #expect(try sheets(url).map(\.name) == ["Top", "Cover", "Power", "Mech", "Hn"])
        #expect(try sheets(url).map(\.role) == [.root, .function, .function, .mechanical, .interfaces])
        #expect(try sheets(url)[3].size == .a3 && sheets(url)[3].template == "Templates/M.SchDot")
        #expect(try ProjectTemplate.load(from: url).version == 2)
        try ProjectTemplate.moveSheet(from: 4, to: 1, in: url)
        #expect(try sheets(url).map(\.name) == ["Top", "Hn", "Cover", "Power", "Mech"])
        try ProjectTemplate.renameSheet("power", to: "Supply", in: url)
        try ProjectTemplate.setSheetKind("Supply", "block", in: url)
        try ProjectTemplate.setSheetSize("Supply", .a2, in: url)
        try ProjectTemplate.setSheetTemplate("Supply", "Templates/S.SchDot", in: url)
        let supply = try sheets(url)[3]
        #expect(supply.name == "Supply" && supply.kind == "block" && supply.size == .a2 && supply.template == "Templates/S.SchDot")
        try ProjectTemplate.setSheetKind("Supply", nil, in: url)
        try ProjectTemplate.setSheetSize("Supply", nil, in: url)
        try ProjectTemplate.removeSheet("Mech", in: url)
        #expect(try sheets(url).map(\.name) == ["Top", "Hn", "Cover", "Supply"] && sheets(url)[3].kind == nil && sheets(url)[3].size == nil)
    }

    @Test func previewDrawsContentOrANewSheetWithItsSheetTemplate() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.addSheet(name: "Power", in: url)
        let plain = try ProjectTemplate.previewSheet(sheets(url)[1], in: ProjectTemplate.load(from: url), folder: url).drawingOrder.count
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME", size: .a3)), fileName: "ACME", in: url)
        let template = try ProjectTemplate.load(from: url)
        #expect(try ProjectTemplate.previewSheet(template.schematic.sheets[1], in: template, folder: url).drawingOrder.count > plain)
        let pick = try schDoc(.a3, in: url)
        try await ProjectTemplate.addSheet(name: "Mech", content: pick, in: url)
        let withContent = try ProjectTemplate.load(from: url), sheet = withContent.schematic.sheets[2]
        let drawn = try ProjectTemplate.previewSheet(sheet, in: withContent, folder: url).drawingOrder.count
        #expect(drawn > (try SchematicDocument(data: Data(contentsOf: pick)).schematic.drawingOrder.count))
    }

    @Test func rootRulesDuplicatesAndBadNamesAreRefused() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.addSheet(name: "Power", in: url)
        let before = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        await refuses("root") { try ProjectTemplate.removeSheet("Top", in: url) }
        await refuses("root") { try ProjectTemplate.setSheetKind("Top", "block", in: url) }
        await refuses("root") { try ProjectTemplate.moveSheet(from: 0, to: 1, in: url) }
        await refuses("root") { try ProjectTemplate.moveSheet(from: 1, to: 0, in: url) }
        await refuses("root") { try await ProjectTemplate.addSheet(name: "X", at: 0, in: url) }
        await refuses("already") { try await ProjectTemplate.addSheet(name: "POWER", in: url) }
        await refuses("already") { try ProjectTemplate.renameSheet("Power", to: "top", in: url) }
        await refuses("Windows-compatible") { try await ProjectTemplate.addSheet(name: "a/b", in: url) }
        await refuses("Not a sheet") { try ProjectTemplate.removeSheet("Nope", in: url) }
        await refuses("must be relative") { try ProjectTemplate.setSheetTemplate("Power", "../x.SchDot", in: url) }
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == before)
        try ProjectTemplate.renameSheet("Top", to: "Main", in: url)
        #expect(try sheets(url)[0].name == "Main" && sheets(url)[0].role == .root)
    }

    @Test func v1ManifestKeepsUnknownKeysAndBecomesV2() async throws {
        let url = try template(); defer { remove(url) }
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
        object["version"] = 1; object["x-owner"] = "keep"
        try JSONSerialization.data(withJSONObject: object).write(to: url.appending(path: ProjectTemplate.manifestName))
        try await ProjectTemplate.addSheet(name: "Power", in: url)
        let after = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
        #expect(after["x-owner"] as? String == "keep" && after["version"] as? Int == 2)
    }

    @Test func contentIsCopiedCheckedAndCreatesTheSheetWithKindAndSize() async throws {
        let url = try template(); defer { remove(url) }
        let pick = try schDoc(.a3, in: url)
        try await ProjectTemplate.addSheet(name: "Block", kind: "block", content: pick, in: url)
        try await ProjectTemplate.addSheet(name: "Empty", kind: "cover", size: .a2, in: url)
        try await ProjectTemplate.addSheet(name: "Plain", in: url)
        #expect(try sheets(url)[1].content == "Sheets/Block.SchDoc")
        #expect(try Data(contentsOf: url.appending(path: "Sheets/Block.SchDoc")) == Data(contentsOf: pick))
        #expect(try await ProjectTemplate.check(folder: url).allSatisfy { $0.severity != .error })
        // Created project: content copied, kind parameter on every kinded sheet, size override on the empty one.
        let parent = url.deletingLastPathComponent().appending(path: "out")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let options = try ProjectTemplate.load(from: url).defaultOptions(named: "Demo")
        let project = try await ProjectTemplate.createProject(from: url, in: parent, options: options).project.deletingLastPathComponent()
        #expect(try hiddenKind(project.appending(path: "[0] Top.SchDoc")) == "top")
        #expect(try hiddenKind(project.appending(path: "[B] Block.SchDoc")) == "block")
        #expect(try hiddenKind(project.appending(path: "[A] Empty.SchDoc")) == "cover")
        #expect(try hiddenKind(project.appending(path: "[1] Plain.SchDoc")) == nil)
        func style(_ name: String) throws -> String? {
            let sheet = try SchematicDocument(data: Data(contentsOf: project.appending(path: name))).schematic
            return sheet.nodes[sheet.drawingOrder[0]]?.properties["SHEETSTYLE"]
        }
        #expect(try style("[B] Block.SchDoc") == String(SchematicSheetSize.a3.style) && style("[A] Empty.SchDoc") == String(SchematicSheetSize.a2.style))
        // Content cleared: the sheet is empty again; the missing file is reported when the copy is gone.
        try ProjectTemplate.setSheetContent("Block", nil, in: url)
        #expect(try sheets(url)[1].content == nil)
        try ProjectTemplate.setSheetContent("Block", pick, in: url)
        try FileManager.default.removeItem(at: url.appending(path: "Sheets/Block.SchDoc"))
        #expect(try await ProjectTemplate.check(folder: url).contains { $0.severity == .error && $0.path == "Sheets/Block.SchDoc" })
        await refuses("SchDoc") { try await ProjectTemplate.addSheet(name: "Bad", content: url.appending(path: ProjectTemplate.manifestName), in: url) }
    }

    @Test func renameMovesContentAndAnotherSheetsContentIsNeverOverwritten() async throws {
        let url = try template(); defer { remove(url) }
        let a3 = try schDoc(.a3, in: url), a2 = try schDoc(.a2, in: url, named: "Other.SchDoc")
        try await ProjectTemplate.addSheet(name: "Cover", content: a3, in: url)
        try ProjectTemplate.renameSheet("cover", to: "Title", in: url)
        #expect(try sheets(url)[1].content == "Sheets/Title.SchDoc")
        #expect(try Data(contentsOf: url.appending(path: "Sheets/Title.SchDoc")) == Data(contentsOf: a3))
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Sheets/Cover.SchDoc").path))
        // A new Cover gets its own file; setting it never touches Title's.
        try await ProjectTemplate.addSheet(name: "Cover", in: url)
        try ProjectTemplate.setSheetContent("cover", a2, in: url)
        #expect(try sheets(url)[2].content == "Sheets/Cover.SchDoc")
        #expect(try Data(contentsOf: url.appending(path: "Sheets/Title.SchDoc")) == Data(contentsOf: a3))
        // Renaming onto an existing content file is refused and leaves both files and the manifest as they were.
        try ProjectTemplate.renameSheet("Cover", to: "Spare", in: url)
        try FileManager.default.copyItem(at: a2, to: url.appending(path: "Sheets/Taken.SchDoc"))
        let before = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        await refuses("already exists") { try ProjectTemplate.renameSheet("Spare", to: "Taken", in: url) }
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == before)
        #expect(FileManager.default.fileExists(atPath: url.appending(path: "Sheets/Spare.SchDoc").path))
        // A hand-written manifest pointing two sheets at one file: content on the second is refused.
        try await ProjectTemplate.addSheet(name: "Shared", in: url)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
        var schematic = try #require(object["schematic"] as? [String: Any]), list = try #require(schematic["sheets"] as? [[String: Any]])
        list[1]["content"] = "Sheets/Shared.SchDoc"; schematic["sheets"] = list; object["schematic"] = schematic
        try JSONSerialization.data(withJSONObject: object).write(to: url.appending(path: ProjectTemplate.manifestName))
        await refuses("another sheet") { try ProjectTemplate.setSheetContent("Shared", a3, in: url) }
    }

    @Test func kindsAreCheckedAndAnEmptySheetListIsRefused() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.addSheet(name: "Power", in: url)
        for bad in ["", "a|b", "a\0b", "top", "Top"] {
            await refuses("kind") { try await ProjectTemplate.addSheet(name: "X", kind: bad, in: url) }
            await refuses("kind") { try ProjectTemplate.setSheetKind("Power", bad, in: url) }
        }
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
        var schematic = try #require(object["schematic"] as? [String: Any])
        schematic["sheets"] = [[String: Any]](); object["schematic"] = schematic
        try JSONSerialization.data(withJSONObject: object).write(to: url.appending(path: ProjectTemplate.manifestName))
        await refuses("no root sheet") { try await ProjectTemplate.addSheet(name: "X", in: url) }
        await refuses("no root sheet") { try ProjectTemplate.moveSheet(from: 1, to: 1, in: url) }
    }
}
