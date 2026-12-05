import Foundation
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumSession
import Testing

/// The Library page of a template tab: link rows with their status, add, mode change, remove and the local-library toggle.
@MainActor @Suite struct ProjectTemplateLibraryTests {
    @Test func linkEditsReloadRowsAndSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "L.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let lib = root.appending(path: "Parts.SchLib"), db = root.appending(path: "Parts.DbLib")
        try Data("x".utf8).write(to: lib); try Data("x".utf8).write(to: db)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        await model.addLibraryLink(lib, mode: .link)
        await model.addLibraryLink(db, mode: .link)
        #expect(model.libraryError == nil && model.libraryRows.map(\.name) == ["Parts.SchLib", "Parts.DbLib"] && model.librarySelection == model.libraryRows[1].id)
        #expect(model.libraryRows[0].status.text == "Found" && model.libraryRows[1].status.text == "Found; connection not checked")
        await model.setLibraryLinkMode(model.libraryRows[0].id, ProjectTemplate.Link.Mode.copy)
        #expect(model.librarySelection == "Library/Parts.SchLib" && model.librarySummary.first { $0.name == "Copied" }?.value == "1")
        await model.addLibraryLink(lib, mode: .link)
        #expect(model.libraryError != nil || model.libraryRows.count == 3)
        await model.removeLibraryLink("Library/Parts.SchLib")
        #expect(model.libraryRows.count == 1 || model.libraryRows.count == 2)
        await model.setCreateLocalLibrary(false)
        #expect(model.template?.library.createLocalLibrary == false)
    }
}
