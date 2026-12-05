import Foundation
import SwiftiumDerived
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

@Suite @MainActor struct ProjectCloseTests {
    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(25)) }
        try #require(done())
    }
    private func fixture(_ folder: URL, name: String, model: BoardViewModel) async throws -> BoardViewModel.OpenProject {
        let project = folder.appending(path: name + ".PrjPcb")
        var document = try await ProjectFile.create(at: project, parameters: [])
        for suffix in ["A", "B"] {
            let sheet = folder.appending(path: name + suffix + ".SchDoc")
            try await SheetFile.create(at: sheet)
            document = try await ProjectFile.add(sheet, to: project, document: document)
        }
        await model.openProject(project)
        let opened = try #require(model.projects.first { $0.url == project })
        for reference in opened.references {
            if let tab = DocumentTab(project: project, reference: reference) { model.open(tab) }
        }
        try await wait { model.tabs.filter { $0.project == project }.allSatisfy { model.viewers[$0]?.document != nil && model.viewers[$0]?.scene != nil && model.viewers[$0]?.isCurrent == true } }
        return opened
    }
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    @Test(.isolatedSettings) func cleanProjectClosesTabsSessionAndScopes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let scopes = SecurityScopes(stopAccess: { _ in }), store = DocumentStore()
        let model = BoardViewModel(scopes: scopes, store: store)
        let project = try await fixture(folder, name: "P", model: model)
        scopes.hold(folder, for: project.session.owner)
        model.showProjectProperties(project.url)
        model.choosePart()
        #expect(model.partPicker != nil)
        await model.closeProject(project.url)
        #expect(model.projects.isEmpty && model.tabs.isEmpty && model.selectedTab == nil)
        #expect(model.viewers.isEmpty && model.partPicker == nil && model.projectProperties == nil)
        #expect(model.accessNeeded.isEmpty && scopes.owners(of: folder).isEmpty)
        #expect(await project.session.isClosed)
        for sheet in project.session.sheets { #expect(await store.isOpen(sheet.path, onlyFor: [project.session.owner]) == false) }
    }
    /// A refused Close or membership change says so in the window's alert, never nothing.
    @Test(.isolatedSettings) func busyCloseAndMembershipChangeReportInsteadOfDoingNothing() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(stopAccess: { _ in }), store: DocumentStore())
        let project = try await fixture(folder, name: "P", model: model)
        model.isLoading = true; model.error = nil
        await model.closeProject(project.url)
        #expect(model.error != nil && model.projects.count == 1)
        model.error = nil
        await model.changeProject(project.url, removing: project.references[0].section)
        #expect(model.error != nil && model.projects[0].references.count == 2)
        model.isLoading = false
    }
    @Test(.isolatedSettings) func folderAccessReopeningBlocksCloseUntilBothSessionOwnersCanRelease() async throws {
        let folder = try folder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        EditorSettings.store.set("NO", forKey: "accessPrompt")
        let file = folder.appending(path: "P.PrjPcb")
        _ = try await ProjectFile.create(at: file, parameters: [])
        let scopes = SecurityScopes(stopAccess: { _ in }), model = BoardViewModel(scopes: scopes, store: DocumentStore())
        // Listing is refused while the known project file remains readable, as with a file-only sandbox grant.
        try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: folder.path)
        await model.openProject(file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let original = try #require(model.projects.first?.session)
        try #require(model.accessNeeded[file]?.path == folder.path)
        let tab = DocumentTab(variantsOf: file)
        model.open(tab)
        scopes.hold(folder, for: original.owner)
        model.startAccess = { _ in true }
        model.setColor(SceneColor(red: 0, green: 1, blue: 0), forGroup: "D[0..1]", in: file)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var entered = false
        model.beforeOpening = { _ in entered = true; for await _ in gate.stream { break } }
        let granting = Task { await model.grantAccess(folder, for: file) }
        try await wait { entered }
        #expect(model.isLoading && scopes.owners(of: folder).count == 2)
        let command = try #require(EditorCommand.all.first { $0.id == "closeProject" })
        #expect(!command.isEnabled(CommandContext(model: model)))
        await model.closeProject(file)
        #expect(model.projects.first?.session === original && model.tabs == [tab])
        #expect(await original.isClosed == false)
        gate.continuation.finish(); await granting.value
        model.beforeOpening = nil
        let replacement = try #require(model.projects.first?.session)
        #expect(replacement !== original && replacement.readable && !model.isLoading)
        #expect(await original.isClosed)
        #expect(model.groupColor("D[0..1]", in: file) == SceneColor(red: 0, green: 1, blue: 0))
        #expect(scopes.owners(of: folder) == [replacement.owner] && model.accessNeeded.isEmpty)
        await model.closeProject(file)
        #expect(model.projects.isEmpty && model.tabs.isEmpty && model.selectedTab == nil)
        #expect(await replacement.isClosed)
        #expect(scopes.owners(of: folder).isEmpty)
    }
    @Test(.isolatedSettings, arguments: ["cancel", "discard", "save"]) func dirtySheetsGatherDecisionsBeforeClosing(_ decision: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        let project = try await fixture(folder, name: "P", model: model), tabs = model.tabs
        let originals = try tabs.map { try Data(contentsOf: URL(filePath: $0.path)) }
        for tab in tabs {
            let viewer = try #require(model.viewers[tab])
            #expect(await viewer.perform([.parameters(["Changed": "yes"])], label: "Parameters"))
        }
        let closing = Task { await model.closeProject(project.url) }
        defer { model.closePrompt?.finish(.cancel); model.closePrompt = nil }
        for index in tabs.indices {
            try await wait { model.closePrompt != nil }
            #expect(model.tabs == tabs && model.projects.count == 1)
            #expect(!model.acceptsDocumentActions)
            #expect(await model.closeAll() == false)
            let answer: CatalogCloseCoordinator.Decision = decision == "save" ? .save : decision == "cancel" && index == tabs.count - 1 ? .cancel : .discard
            model.closePrompt?.finish(answer); model.closePrompt = nil
        }
        await closing.value
        if decision == "cancel" {
            #expect(model.tabs == tabs && model.projects.count == 1)
            #expect(await project.session.isClosed == false)
            for tab in tabs { #expect(try await project.session.sheetEditor(at: tab.path).state().dirty == true) }
            let retry = Task { await model.closeProject(project.url) }
            for _ in tabs {
                try await wait { model.closePrompt != nil }
                model.closePrompt?.finish(.discard); model.closePrompt = nil
            }
            await retry.value
        }
        #expect(model.projects.isEmpty && model.tabs.isEmpty && model.selectedTab == nil)
        #expect(await project.session.isClosed)
        for (index, tab) in tabs.enumerated() {
            let data = try Data(contentsOf: URL(filePath: tab.path))
            #expect(decision == "save" ? data != originals[index] : data == originals[index])
        }
    }
    @Test(.isolatedSettings) func dirtySheetWithClosedTabsStillAsksBeforeProjectCloses() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        let project = try await fixture(folder, name: "P", model: model)
        let tab = try #require(model.tabs.first), viewer = try #require(model.viewers[tab])
        let original = try Data(contentsOf: URL(filePath: tab.path))
        #expect(await viewer.perform([.parameters(["Changed": "yes"])], label: "Parameters"))
        for tab in model.tabs { await model.closeTab(tab)?.value }
        #expect(model.tabs.isEmpty && model.projects.count == 1 && model.closePrompt == nil)
        let closing = Task { await model.closeProject(project.url) }
        defer { model.closePrompt?.finish(.cancel); model.closePrompt = nil }
        try await wait { model.closePrompt != nil }
        model.closePrompt?.finish(.discard); model.closePrompt = nil
        await closing.value
        #expect(model.projects.isEmpty && model.tabs.isEmpty && model.selectedTab == nil)
        #expect(await project.session.isClosed)
        #expect(try Data(contentsOf: URL(filePath: tab.path)) == original)
    }
    @Test(.isolatedSettings) func closeCommandTargetsSelectionAndLeavesOtherProjectOpen() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), context = CommandContext(model: model)
        let command = try #require(EditorCommand.all.first { $0.id == "closeProject" })
        #expect(!command.isEnabled(nil) && !command.isEnabled(context) && command.info.shortcut == nil)
        let first = try await fixture(folder, name: "First", model: model)
        let firstTabs = model.tabs
        let second = try await fixture(folder, name: "Second", model: model)
        model.selectedTab = firstTabs[0]
        #expect(model.projectToClose == first.url && command.isEnabled(context))
        model.navigatorSelection = .project(second.url)
        #expect(model.projectToClose == second.url)
        command.run(context)
        try await wait { model.projects.count == 1 && model.acceptsDocumentActions }
        #expect(await second.session.isClosed)
        #expect(model.projects.map(\.url) == [first.url] && model.tabs == firstTabs)
        #expect(model.selectedTab == firstTabs.last && model.projectToClose == first.url)
        #expect(await first.session.isClosed == false)
        await model.closeProject(first.url)
        #expect(!command.isEnabled(context))
    }
}
