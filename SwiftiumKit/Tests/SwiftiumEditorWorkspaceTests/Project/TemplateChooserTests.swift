import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumSession
import Testing

/// New Project's Choose a template (template-workflow S1), New Template (S2) and the remembered folders (plan 3.2).
@Suite @MainActor struct TemplateChooserTests {
    private func fixture() throws -> (root: URL, model: BoardViewModel) {
        let root = URL(filePath: DocumentStore.locator(FileManager.default.temporaryDirectory.appending(path: "chooser-\(UUID().uuidString)").path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        model.builtInTemplates = root.appending(path: "BuiltIns")
        return (root, model)
    }
    private func path(_ url: URL?) -> String? { url.map { DocumentStore.locator($0.path) } }

    @Test(.isolatedSettings) func theChooserSelectsSwiftiumDefaultThenTheLastUsedAndRefusesABrokenTemplate() async throws {
        let (root, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // First launch: built-ins written and listed, no folder, Swiftium Default selected.
        await model.beginNewProject()
        var chooser = try #require(model.templateChooser)
        #expect(chooser.builtIns.map(\.name) == ["Swiftium Default", "Empty"] && chooser.mine.isEmpty && chooser.folder == .none && chooser.error == nil)
        #expect(chooser.selected?.builtIn == .swiftiumDefault && chooser.canCreate)
        // An old Starter.PrjTpl as the last-used template: listed under My templates and selected.
        let old = root.appending(path: "Old/Starter.PrjTpl")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: old)
        EditorSettings.store.set(try SecurityScopedAccess.platform.bookmark(old, writable: false), forKey: BoardViewModel.templateBookmarkKey)
        model.templateChooser = nil
        await model.beginNewProject()
        chooser = try #require(model.templateChooser)
        #expect(chooser.mine.map(\.name) == ["Starter"] && chooser.selection?.path == path(old) && chooser.mine.allSatisfy(chooser.isLastUsed))
        // Create Project opens it on Home and the dialog over it; Change… closes that tab and shows the chooser again.
        await model.createFromChooser()
        let creation = try #require(model.projectCreation)
        #expect(model.templateChooser == nil && creation.closesTemplate && creation.template.name == "Starter" && creation.location == nil)
        #expect(model.templates.count == 1 && model.templates.values.first?.page == .home)
        model.endProjectCreation()
        await model.beginNewProject()
        #expect(model.projectCreation == nil && model.templates.isEmpty && model.templateChooser != nil)
        // The last-used one no longer loads: it is not listed and Swiftium Default is selected again.
        try FileManager.default.removeItem(at: old.appending(path: ProjectTemplate.manifestName))
        model.templateChooser = nil
        await model.beginNewProject()
        chooser = try #require(model.templateChooser)
        #expect(chooser.mine.isEmpty && chooser.selected?.builtIn == .swiftiumDefault)
        // A broken template in the folder is a row with its reason; Create is refused.
        let folder = root.appending(path: "Mine")
        try FileManager.default.createDirectory(at: folder.appending(path: "Broken.PrjTpl"), withIntermediateDirectories: true)
        await model.setTemplatesFolder(folder)
        let broken = try #require(chooser.mine.first)
        guard case .found(let found) = chooser.folder else { Issue.record("folder: \(chooser.folder)"); return }
        #expect(path(found) == path(folder) && broken.template == nil && broken.error != nil)
        chooser.selection = broken.url
        #expect(!chooser.canCreate)
        await model.createFromChooser()
        #expect(model.templates.isEmpty && model.projectCreation == nil)
        // The folder goes missing: shown as missing with its path.
        try FileManager.default.removeItem(at: folder)
        await model.beginNewProject()
        guard case .missing(let missing) = chooser.folder else { Issue.record("folder: \(chooser.folder)"); return }
        #expect(missing.hasSuffix("/Mine") && chooser.mine.isEmpty)
    }

    @Test(.isolatedSettings) func newTemplateIsWrittenToTheFolderOpenedAndRemembersTheFolderAndTheLastParent() async throws {
        let (root, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Templates"), parent = root.appending(path: "Projects")
        for url in [folder, parent] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        #expect(BoardViewModel.templateNameIssue(" ", in: folder) != nil && BoardViewModel.templateNameIssue("a/b", in: folder) != nil)
        for bad in ["CON", "a|b", "name.", ".hidden"] { #expect(BoardViewModel.templateNameIssue(bad, in: folder)?.contains("Windows-compatible") == true, "\(bad)") }
        await model.beginNewProject()
        #expect(await model.newTemplate(name: "ParalaX", from: .swiftiumDefault, in: folder) == nil)
        let written = folder.appending(path: "ParalaX.PrjTpl")
        let template = try ProjectTemplate.load(from: written)
        #expect(template.name == "ParalaX" && template.schematic.sheets.count == 8)
        let shown = try #require(model.selectedTab.flatMap { model.templates[$0] })
        #expect(shown.url.path == path(written) && shown.page == .home && model.templateChooser == nil)
        #expect(path(try EditorSettings.folder(forKey: EditorSettings.templatesFolderKey)) == path(folder))
        // The name is now taken there; without "Remembered" another folder is not stored.
        #expect(BoardViewModel.templateNameIssue("ParalaX", in: folder)?.contains("already exists") == true)
        #expect(await model.newTemplate(name: "ParalaX", from: .empty, in: folder)?.contains("already exists") == true)
        let other = root.appending(path: "Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(await model.newTemplate(name: "Scratch", from: .empty, in: other, remember: false) == nil)
        #expect(path(try EditorSettings.folder(forKey: EditorSettings.templatesFolderKey)) == path(folder))
        // The chooser lists the folder's template, selected as the last used.
        await model.beginNewProject()
        let chooser = try #require(model.templateChooser)
        #expect(chooser.mine.map(\.name) == ["ParalaX", "Scratch"] && chooser.selected?.name == "Scratch")
        chooser.selection = chooser.mine.first?.url
        await model.createFromChooser()
        // Create Project stores its parent; the next dialog starts there.
        let creation = try #require(model.projectCreation)
        #expect(creation.location == nil)
        creation.location = parent; creation.options.name = "Demo"
        await model.createProject(creation)
        let lastParent = try EditorSettings.folder(forKey: EditorSettings.lastProjectParentKey)
        #expect(creation.error == nil && path(lastParent) == path(parent))
        await model.openTemplate(written)
        model.beginProjectCreation()
        #expect(path(model.projectCreation?.location) == path(parent))
        #expect(await model.closeAll())
    }
}
