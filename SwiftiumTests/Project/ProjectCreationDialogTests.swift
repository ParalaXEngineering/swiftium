import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumSession
import Testing
@testable import SwiftiumApp

/// Create Project from a template tab (start-page S2): the dialog's draft, plan and write.
@Suite @MainActor struct ProjectCreationDialogTests {
    private func starter() throws -> (root: URL, template: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let template = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: template)
        return (root, template)
    }



    #if os(macOS)
    /// Decides whether the git option stays on the Mac: `/usr/bin/git` must run from the sandboxed app host.
    @Test(.isolatedSettings) func gitInitWorksFromTheSandboxedApp() async throws {
        let (root, url) = try starter()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        await model.openTemplate(url)
        model.beginProjectCreation(location: root)
        let creation = try #require(model.projectCreation)
        creation.options.name = "Versioned"; creation.options.gitInit = true; creation.openTopSheet = false
        await model.createProject(creation)
        #expect(creation.error == nil)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Versioned/.git/HEAD").path))
        _ = await model.closeAll()
    }
    #endif
}
