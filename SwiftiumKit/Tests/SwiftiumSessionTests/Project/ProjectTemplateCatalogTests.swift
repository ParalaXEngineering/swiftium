import Foundation
import SwiftiumSession
import Testing

@Suite struct ProjectTemplateCatalogTests {
    @Test func listsBuiltInsAndFolderTemplatesIgnoringOtherFilesAndReportsABadTemplate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let builtIns = root.appending(path: "BuiltIns"), folder = root.appending(path: "Mine")
        // Before they are written the built-ins are rows with a reason, never dropped.
        #expect(ProjectTemplateCatalog.builtIns(in: builtIns).allSatisfy { $0.template == nil && $0.error != nil })
        try await ProjectTemplate.ensureBuiltIns(in: builtIns)
        let rows = ProjectTemplateCatalog.builtIns(in: builtIns)
        #expect(rows.map(\.builtIn) == [.swiftiumDefault, .empty] && rows.map(\.name) == ["Swiftium Default", "Empty"] && rows.map(\.pages) == [8, 1])
        #expect(rows.allSatisfy { $0.error == nil && $0.modified != nil })
        #expect(rows.map(\.defaultBoard) == ["Boards/80x60.PcbDoc", nil])

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: folder.appending(path: "ParalaX.PrjTpl"))
        try await ProjectTemplate.writeBuiltIn(.swiftiumDefault, to: folder.appending(path: "acme.PrjTpl"))
        try FileManager.default.createDirectory(at: folder.appending(path: "Broken.PrjTpl"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appending(path: "Broken.PrjTpl/template.json"))
        try FileManager.default.createDirectory(at: folder.appending(path: "Nested/Inner.PrjTpl"), withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "notes.PrjTpl"))
        try Data().write(to: folder.appending(path: "readme.txt"))
        let mine = try ProjectTemplateCatalog.templates(in: folder)
        // By displayed name: acme.PrjTpl is a copy of Swiftium Default and keeps its manifest name.
        #expect(mine.map(\.url.lastPathComponent) == ["Broken.PrjTpl", "ParalaX.PrjTpl", "acme.PrjTpl"])
        #expect(mine.allSatisfy { $0.builtIn == nil })
        let broken = try #require(mine.first { $0.url.lastPathComponent == "Broken.PrjTpl" })
        #expect(broken.template == nil && broken.name == "Broken" && broken.error?.contains("not a JSON object") == true)
        #expect(mine[1].name == "Starter" && mine[1].pages == 1 && mine[2].name == "Swiftium Default" && mine[2].pages == 8)
        #expect(throws: (any Error).self) { try ProjectTemplateCatalog.templates(in: root.appending(path: "Gone")) }
    }
}
