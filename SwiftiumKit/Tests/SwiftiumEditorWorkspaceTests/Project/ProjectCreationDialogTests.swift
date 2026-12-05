import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumSession
import Testing

/// Create Project from a template tab (start-page S2): the dialog's draft, plan and write.
@Suite @MainActor struct ProjectCreationDialogTests {
    private func starter() throws -> (root: URL, template: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let template = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: template)
        return (root, template)
    }

    @Test(.isolatedSettings) func theDialogStartsFromTheTemplateDefaultsAndABadNameDisablesCreate() async throws {
        let (root, url) = try starter()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        let template = try #require(await model.openTemplate(url))
        try #require(EditorCommand.all.first { $0.id == "template.create-project" }).run(CommandContext(model: model))
        let creation = try #require(model.projectCreation)
        #expect(creation.folder == template.url && creation.options.name == "Untitled" && creation.options.stackup == nil && creation.options.board == nil)
        #expect(creation.location == nil && creation.openTopSheet && !creation.options.gitInit && creation.stackups.isEmpty && creation.boards.isEmpty)
        #expect(try creation.plan.get() == ["Untitled.PrjPcb", "[0] Top.SchDoc", "Libraries/Untitled.SchLib", "Libraries/Untitled.PcbLib"])
        // No location yet, then a valid draft, then a bad name: Create follows, with the plan's reason.
        #expect(!creation.canCreate)
        creation.location = root
        #expect(creation.canCreate)
        creation.options.name = "Bad/Name"
        #expect(!creation.canCreate)
        guard case .failure(let error) = creation.plan else { Issue.record("a bad name must refuse the plan"); return }
        #expect(error.localizedDescription.contains("Windows-compatible"))
        // An included default stackup is preselected; a non-included one is not offered.
        var manifest = try ProjectTemplate.load(from: url)
        manifest.stackups = [.init(path: "Stackups/2-layer.stackup", include: false), .init(path: "Stackups/4-layer.stackup", isDefault: true)]
        let starred = ProjectCreation(template: manifest, folder: url)
        #expect(starred.options.stackup == "Stackups/4-layer.stackup" && starred.stackups.map(\.path) == ["Stackups/4-layer.stackup"])
        #expect(try starred.plan.get().contains("Stackups/4-layer.stackup"))
        // Closing the template tab dismisses its dialog (which holds no grant until Create).
        model.closeTab(DocumentTab(template: template.url))
        #expect(model.projectCreation == nil)
    }

    @Test(.isolatedSettings) func createWritesTheProjectOpensItWithItsTopSheetAndASecondOneIsRefused() async throws {
        let (root, url) = try starter()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appending(path: "Projects")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes, store: DocumentStore())
        model.startAccess = { _ in true }
        await model.openTemplate(url)
        let templateTab = try #require(model.selectedTab)
        model.beginProjectCreation(location: parent)
        let creation = try #require(model.projectCreation)
        creation.options.name = "Demo"
        await model.createProject(creation)
        // The template tab and its row close once the project is open; the selection ends on the new sheet.
        #expect(!model.tabs.contains(templateTab) && model.templates[templateTab] == nil)
        let file = parent.appending(path: "Demo/Demo.PrjPcb")
        #expect(creation.error == nil && !creation.busy && model.projectCreation == nil && model.error == nil)
        let project = try #require(model.projects.first { $0.url.lastPathComponent == "Demo.PrjPcb" })
        #expect(model.selectedTab?.kind == .schematic && model.selectedTab?.project == project.url && model.selectedTab?.file == "[0] Top.SchDoc")
        #expect(!scopes.owners(of: parent).isEmpty)
        // The same name again: refused inside the dialog, which stays open; the first project is untouched.
        let bytes = try Data(contentsOf: file)
        await model.openTemplate(url)
        model.beginProjectCreation(location: parent)
        let second = try #require(model.projectCreation)
        second.options.name = "Demo"
        await model.createProject(second)
        #expect(second.error?.contains("already exists") == true && model.projectCreation === second && !second.busy)
        #expect(try Data(contentsOf: file) == bytes && model.projects.count == 1)
        // Without "Open the top sheet" the project opens with no sheet tab.
        second.options.name = "Other"; second.openTopSheet = false
        await model.createProject(second)
        let other = try #require(model.projects.first { $0.url.lastPathComponent == "Other.PrjPcb" })
        #expect(second.error == nil && model.projectCreation == nil && !model.tabs.contains { $0.project == other.url })
        _ = await model.closeAll()
    }

    @Test(.isolatedSettings) func unsavedTemplateWorkKeepsTheTabOpenAfterCreate() async throws {
        let (root, url) = try starter()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appending(path: "Projects")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        let template = try #require(await model.openTemplate(url))
        let templateTab = try #require(model.selectedTab)
        template.beginViaDraft(nil)
        #expect(template.hasUnsavedWork)
        model.beginProjectCreation(location: parent)
        let creation = try #require(model.projectCreation)
        await model.createProject(creation)
        #expect(creation.error == nil && model.projects.count == 1 && model.tabs.contains(templateTab) && model.templates[templateTab] === template)
        _ = await model.closeAll()
    }

    #if os(macOS)
    #endif

    @Test func thePlanGroupsIntoRowsAndEveryPathStaysVisible() {
        let paths = ["Demo.PrjPcb", "Top.SchDoc", "Power.SchDoc", "Templates/A4.SchDot", "Libraries/Demo.SchLib", "Libraries/Demo.PcbLib",
                     "Board.PcbDoc", "Stackups/4-layer.stackup", "Rules/a.RUL", "Rules/b.RUL", "vias.json", "Job.OutJob", ".git/"]
        let groups = PlanGroup.groups(paths)
        #expect(groups.map(\.kind) == [.project, .sheets, .library, .board, .rules, .vias, .other, .git])
        #expect(groups[1].title == "Top.SchDoc, Power.SchDoc" && groups[1].detail == "Templates/A4.SchDot")
        #expect(groups[3].title == "Board.PcbDoc" && groups[3].detail == "Stackups/4-layer.stackup")
        #expect(groups[4].title == "2 rule files" && groups[4].detail == "Rules/a.RUL, Rules/b.RUL")
        #expect(groups[2].detail == "Libraries/Demo.SchLib, Libraries/Demo.PcbLib" && groups[7].detail == ".git/")
        // A stackup without a board keeps its own row.
        #expect(PlanGroup.groups(["Demo.PrjPcb", "Stackups/x.stackup"]).map(\.kind) == [.project, .stackup])
    }
}
