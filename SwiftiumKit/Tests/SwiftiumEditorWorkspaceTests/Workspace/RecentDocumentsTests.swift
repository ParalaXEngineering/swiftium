import SwiftiumEditorPCB
import CoreGraphics
import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic

@MainActor @Suite struct RecentDocumentsTests {
    @Test(.isolatedSettings) func standaloneBomAndOutJobRestoreStoredInspectionWithoutProjectActions() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bom = folder.appending(path: "Parts.BomDoc"), jobURL = folder.appending(path: "Build.OutJob")
        let bomBytes = Data("|RECORD=BOM|CURRENCY=EUR\n|RECORD=CatalogItem|UNIQUEID=R|DESCRIPTION=First line\nSecond line|NOTE=Keep me\n".utf8)
        let jobBytes = Data((OutputJobFixture.text() + "\n[OutputGroup2]\nName=Other group\nVariantName=Other\nOutputMedium1=Archive\nOutputMedium1_Type=GeneratedFiles\nOutputType1=Gerber\nOutputName1=Other output\nOutputDocumentPath1=Other.PcbDoc\nRawSetting=Keep me\n").utf8)
        try bomBytes.write(to: bom); try jobBytes.write(to: jobURL)
        model.startAccess = { _ in true }
        await model.openFile(bom)
        let bomTab = try #require(model.selectedTab), table = try #require(model.boms[bomTab] ?? nil).get()
        #expect(!table.hasProjectContext && table.lines[0].item.note == "Keep me")
        model.bomSelection.ids = [table.lines[0].id]
        #expect(EditorCommand.cluster(CommandContext(model: model)).isEmpty)
        await model.openFile(jobURL)
        let jobTab = try #require(model.selectedTab), job = try #require(model.outputInspections[jobTab] ?? nil).get()
        #expect(job.groups.count == 2 && job.groups[1].outputs[0].documentPath == "Other.PcbDoc")
        #expect(job.sections.last?.value("RawSetting") == "Keep me")
        #expect(model.outputs.isEmpty && model.projects.allSatisfy { $0.isDocument && $0.variantMatrix == nil })
        #expect(!model.projectScopes.owners(of: bom).isEmpty && !model.projectScopes.owners(of: jobURL).isEmpty)
        #expect(RecentDocuments.entries.map(\.path).contains(bom.path) && RecentDocuments.entries.map(\.path).contains(jobURL.path))
        #expect(await model.closeAll())
        #expect(model.projectScopes.owners(of: bom).isEmpty && model.projectScopes.owners(of: jobURL).isEmpty)
        let restored = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        restored.startAccess = { _ in true }
        // Open Recent, oldest first: the most recent entry is the job.
        for entry in RecentDocuments.entries.reversed() { await restored.openRecent(entry) }
        #expect(restored.error == nil && restored.tabs == [bomTab, jobTab] && restored.selectedTab == jobTab)
        #expect(restored.outputInspections.count == 1 && restored.boms.count == 1 && restored.outputs.isEmpty)
        #expect(try Data(contentsOf: bom) == bomBytes)
        #expect(try Data(contentsOf: jobURL) == jobBytes)
        #expect(await restored.closeAll())
    }

    // A resolved bookmark names /private/var/... where the temporary folder says /var/...: paths compare with symlinks resolved.
    @Test(.isolatedSettings) func openCloseAndReopenGeneratedProjectAndFreeDocument() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "Recent.PrjPcb")
        _ = try await ProjectFile.create(at: project)
        await model.openFile(project)
        let entry = try #require(RecentDocuments.entries.first)
        #expect(entry.kind == .project && entry.name == "Recent.PrjPcb" && entry.isAvailable)
        #expect(await model.closeAll())
        #expect(model.projects.isEmpty && model.tabs.isEmpty)
        EditorCommand.recentCommand(entry).run(CommandContext(model: model))
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.projects.isEmpty || model.isLoading) && model.error == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.projects.map { $0.url.resolvingSymlinksInPath() } == [project.resolvingSymlinksInPath()] && model.error == nil)
        #expect(RecentDocuments.entries.count == 1)
        #expect(await model.closeAll())

        let library = folder.appending(path: "Recent.SchLib")
        try LibraryFixture.schematic().write(to: library)
        await model.openFile(library)
        await model.libraryViewers.values.first?.waitUntilLoaded()
        let document = try #require(RecentDocuments.entries.first)
        #expect(document.kind == .document && document.path == library.path)
        #expect(await model.closeAll())
        await model.openRecent(document)
        await model.libraryViewers.values.first?.waitUntilLoaded()
        #expect(model.tabs.first.map { URL(filePath: $0.path).resolvingSymlinksInPath().path } == library.resolvingSymlinksInPath().path && model.error == nil)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func folderBookmarkReopensTheNamedProjectAndLeasesTheGrant() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "Z.PrjPcb")
        _ = try await ProjectFile.create(at: project)
        await model.openFile(URL(filePath: folder.path, directoryHint: .isDirectory))
        let entry = try #require(RecentDocuments.entries.first)
        #expect(entry.path == folder.path && entry.project == "Z.PrjPcb")
        #expect(await model.closeAll())
        _ = try await ProjectFile.create(at: folder.appending(path: "A.PrjPcb"))
        model.startAccess = { _ in true }
        let grant = try #require(entry.resolved())
        var held = false
        model.beforeOpening = { _ in held = !model.projectScopes.owners(of: grant).isEmpty }
        await model.openRecent(entry)
        #expect(held && model.projects.map { $0.url.resolvingSymlinksInPath() } == [project.resolvingSymlinksInPath()] && model.error == nil)
        #expect(RecentDocuments.entries.count == 1 && RecentDocuments.entries.first?.project == "Z.PrjPcb")
        #expect(await model.closeAll())
    }

    private func fixture() throws -> (URL, BoardViewModel) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "q5-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore()))
    }

    @Test(.isolatedSettings) func successfulCatalogOpenIsRecentButAFailedLoadIsNot() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = try CatalogFixture.make(directory: folder)
        await model.openFile(catalog)
        let entry = try #require(RecentDocuments.entries.first)
        #expect(entry.kind == .catalog && entry.path == catalog.path)
        #expect(await model.closeAll())
        await model.openRecent(entry)
        #expect(model.catalogs.count == 1 && model.catalogs.values.first?.error == nil)
        #expect(RecentDocuments.entries.count == 1)
        #expect(await model.closeAll())
        let recent = RecentDocuments.entries
        let bad = folder.appending(path: "broken.sqlite")
        try Data("broken".utf8).write(to: bad)
        await model.openFile(bad)
        #expect(RecentDocuments.entries == recent)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings, arguments: ["SchLib", "PcbLib", "SchDoc", "PcbDoc", "BomDoc", "OutJob"])
    func successfulDocumentLoadsRememberBookmarks(ext: String) async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Recent." + ext)
        switch ext {
        case "SchLib", "PcbLib": try await LibraryFile.create(at: file)
        case "SchDoc": try await SheetFile.create(at: file)
        case "BomDoc": try Data("|RECORD=BOM|CURRENCY=EUR\n|RECORD=CatalogItem|UNIQUEID=R|DESCRIPTION=Stored part\n".utf8).write(to: file)
        case "OutJob": try Data(OutputJobFixture.text().utf8).write(to: file)
        default: try PCBViewerFixture.board().write(to: file)
        }
        model.startAccess = { _ in true }
        await model.openFile(file)
        let entry = try #require(RecentDocuments.entries.first)
        #expect(entry.kind == .document && entry.path == file.path && entry.isAvailable)
        #expect(!model.projectScopes.owners(of: file).isEmpty)
        #expect(await model.closeAll())
        await model.openRecent(entry)
        #expect(model.error == nil && RecentDocuments.entries.count == 1)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings, arguments: ["SchLib", "PcbLib", "SchDoc", "PcbDoc"])
    func failedDocumentLoadsDoNotEvictOrPromoteRecents(ext: String) async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<10 {
            let project = folder.appending(path: "\(index).PrjPcb")
            _ = try await ProjectFile.create(at: project)
            RecentDocuments.remember(project, name: project.lastPathComponent, kind: .project)
        }
        let recent = RecentDocuments.entries
        #expect(recent.count == 10)
        let bad = folder.appending(path: "broken." + ext)
        try Data("broken".utf8).write(to: bad)
        model.startAccess = { _ in true }
        await model.openFile(bad)
        #expect(RecentDocuments.entries == recent)
        let tab = try #require(model.tabs.first { $0.path == bad.path })
        #expect(model.libraryViewers[tab]?.error != nil || model.viewers[tab]?.error != nil || model.pcbViewers[tab]?.error != nil)

        // An older recent can become corrupt after a successful open; selecting its failed tab must not promote it.
        RecentDocuments.remember(bad, name: bad.lastPathComponent, kind: .document)
        let entry = try #require(RecentDocuments.entries.first)
        RecentDocuments.remember(folder.appending(path: "9.PrjPcb"), name: "9.PrjPcb", kind: .project)
        let before = RecentDocuments.entries
        await model.openFile(bad)
        #expect(RecentDocuments.entries == before)
        #expect(await model.closeAll())
        await model.openRecent(entry)
        #expect(RecentDocuments.entries == before && model.error != nil)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func deduplicatesStandardizedPathsCapsAtTenAndClearIsLast() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb")
        _ = try await ProjectFile.create(at: project)
        await model.openFile(project)
        let bookmark = try #require(RecentDocuments.entries.first?.bookmark)
        for index in 0..<12 {
            RecentDocuments.remember(folder.appending(path: "\(index).PrjPcb"), name: "\(index)", kind: .project, bookmark: bookmark)
        }
        #expect(RecentDocuments.entries.count == 10 && RecentDocuments.entries.first?.name == "11" && RecentDocuments.entries.last?.name == "2")
        let alias = URL(filePath: folder.path + "/./9.PrjPcb")
        RecentDocuments.remember(alias, name: "9 again", kind: .project, bookmark: bookmark)
        #expect(RecentDocuments.entries.count == 10 && RecentDocuments.entries.first?.name == "9 again")
        #expect(RecentDocuments.entries.filter { $0.path == alias.standardizedFileURL.path }.count == 1)
        let commands = EditorCommand.all.filter { $0.submenu == "Open Recent" }
        let clear = try #require(commands.last)
        #expect(clear.id == "recent-clear" && clear.isEnabled(nil))
        clear.run(CommandContext(model: model))
        #expect(RecentDocuments.entries.isEmpty)
        #expect(EditorCommand.all.last { $0.submenu == "Open Recent" }?.isEnabled(nil) == false)
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func missingAndUnresolvableEntriesStayDisabledAndCanBeRemoved() async throws {
        let (folder, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Gone.PrjPcb")
        _ = try await ProjectFile.create(at: file)
        await model.openFile(file)
        #expect(await model.closeAll())
        try FileManager.default.removeItem(at: file)
        RecentDocuments.refresh()
        let entry = try #require(RecentDocuments.entries.first)
        let context = CommandContext(model: model), command = EditorCommand.recentCommand(entry)
        #expect(!entry.isAvailable && command.title == "Gone.PrjPcb (not found)" && !command.isEnabled(context))
        await model.openRecent(entry)
        #expect(model.projects.isEmpty && RecentDocuments.entries.count == 1 && model.error != nil)
        let remove = try #require(EditorCommand.all.first { $0.id == "recent-remove:" + entry.id })
        remove.run(context)
        #expect(RecentDocuments.entries.isEmpty)
        RecentDocuments.remember(file, name: "Broken", kind: .project, bookmark: Data([0]))
        let broken = try #require(RecentDocuments.entries.first)
        #expect(!broken.isAvailable && !EditorCommand.recentCommand(broken).isEnabled(nil))
        RecentDocuments.clear()
    }

}
