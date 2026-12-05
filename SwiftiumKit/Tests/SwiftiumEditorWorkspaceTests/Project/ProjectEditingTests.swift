import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace

@Suite @MainActor struct ProjectEditingTests {
    @Test func newProjectAndMembershipRefreshTheNavigator() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        var requested = false
        let context = CommandContext(model: model, newProject: { requested = true })
        let command = try #require(EditorCommand.all.first { $0.id == "new-project" })
        command.run(context)
        #expect(requested)
        await model.createProject(in: folder, named: "New Project")
        let project = try #require(model.projects.first)
        #expect(project.references.isEmpty)
        let file = folder.appendingPathComponent("Notes.OutJob")
        try Data("[Unknown]\r\nKeep=1\r\n".utf8).write(to: file)
        await model.changeProject(project.url, adding: file)
        #expect(model.projects.first?.references.first?.path == "Notes.OutJob")
        #expect(try ProjectDocument(contentsOf: project.url).sections.contains { $0.name == "Document1" })
        await model.changeProject(project.url, removing: "Document1")
        #expect(model.projects.first?.references.isEmpty == true)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(model.error == nil)
        _ = await model.closeAll()
    }
    @Test func dirtyClosedSheetSurvivesAddAndRefusesRemoval() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appendingPathComponent("Sheet.SchDoc"), file = folder.appendingPathComponent("Test.PrjPcb")
        try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=25|TEXT=NET|LOCATION.X=0|LOCATION.Y=0\n").write(to: sheet)
        let initial = try await ProjectFile.create(at: file)
        _ = try await ProjectFile.add(sheet, to: file, document: initial)
        let model = BoardViewModel()
        await model.openProject(file)
        let old = try #require(model.projects.first?.session), editor = try await old.sheetEditor(at: sheet.path)
        let version = await editor.current
        let label = try #require(version.document.schematic.drawingOrder.first { version.document.schematic.nodes[$0]?.record == .netLabel })
        _ = try await editor.apply([.move([label], dx: 100_000, dy: 0)], base: version.token)
        let expected = try Data(contentsOf: file)
        await model.changeProject(file, removing: "Document1")
        #expect(try Data(contentsOf: file) == expected)
        #expect(model.error != nil)
        model.error = nil
        let job = folder.appendingPathComponent("Output.OutJob")
        try Data("[Output]\r\n".utf8).write(to: job)
        await model.changeProject(file, adding: job)
        #expect(model.error == nil)
        let new = try #require(model.projects.first?.session), retained = try await new.sheetEditor(at: sheet.path)
        #expect(retained === editor)
        #expect(await retained.state().dirty)
        _ = try await retained.discard()
        _ = await model.closeAll()
    }

}


extension ProjectEditingTests {
    @Test func projectFolderGrantsUpgradeAnExistingReader() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let scopes = SecurityScopes(), reader = DocumentStore.Owner.make()
        scopes.hold(folder, for: reader)
        let model = BoardViewModel(scopes: scopes)
        model.startAccess = { _ in true }
        await model.createProject(in: folder, named: "Writable")
        #expect(scopes.isWritable(folder))
        #expect(scopes.owners(of: folder).contains(reader))
        _ = await model.closeAll()
        scopes.release(reader)

        let secondScopes = SecurityScopes(), secondReader = DocumentStore.Owner.make()
        secondScopes.hold(folder, for: secondReader)
        let reopened = BoardViewModel(scopes: secondScopes)
        reopened.startAccess = { _ in true }
        let url = folder.appendingPathComponent("Writable.PrjPcb")
        await reopened.openProject(url)
        #expect(!secondScopes.isWritable(folder))
        reopened.grantProjectSaveFolder(folder, for: url)
        #expect(secondScopes.isWritable(folder))
        #expect(secondScopes.owners(of: folder).contains(secondReader))
        _ = await reopened.closeAll()
        secondScopes.release(secondReader)
    }
}

extension ProjectEditingTests {
}

extension ProjectEditingTests {
    @Test func createdLibraryOpensWhenProjectMembershipConflicts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Changed")
        let project = try #require(model.projects.first?.url)
        var changed = try Data(contentsOf: project)
        changed.append(contentsOf: "\r\n[OwnerEdit]\r\nKeep=1\r\n".utf8)
        try changed.write(to: project)
        await model.createLibrary(in: folder, named: "Created", kind: .schematic)
        #expect(model.error?.contains("Cannot change project") == true)
        #expect(model.selectedTab?.path.hasSuffix("Created.SchLib") == true)
        let tab = try #require(model.selectedTab), editor = try #require(model.libraryViewers[tab])
        await editor.waitUntilLoaded()
        #expect(editor.error == nil)
        #expect(try Data(contentsOf: project) == changed)
        #expect(model.projects.first?.references.isEmpty == true)
        _ = await model.closeAll()
    }
}

extension ProjectEditingTests {
}


extension ProjectEditingTests {

    @Test func invalidLibraryNamesLeaveProjectAndNavigatorUntouched() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Design")
        let project = try #require(model.projects.first?.url), original = try Data(contentsOf: project)
        for name in ["CON", "nul.extra", "COM¹", "LPT²", "Bad\u{01}"] {
            await model.createLibrary(in: folder, named: name, kind: .schematic)
            #expect(model.error != nil)
            #expect(model.projects.count == 1 && model.projects.first?.references.isEmpty == true)
            #expect(model.tabs.isEmpty && model.selectedTab == nil)
            #expect(try Data(contentsOf: project) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Design.PrjPcb"])
        }
        _ = await model.closeAll()
    }
}

extension ProjectEditingTests {
    @Test(.isolatedSettings) func newLibrariesJoinTheProjectAndOpenTheirEditors() async throws {
        let temp = FileManager.default.temporaryDirectory
        let real = temp.appendingPathComponent(UUID().uuidString), folder = temp.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: real) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Design")
        var requested: [EditableLibrary.Kind] = []
        let context = CommandContext(model: model, newLibrary: { requested.append($0) })
        for id in ["new-schlib", "new-pcblib"] { try #require(EditorCommand.all.first { $0.id == id }).run(context) }
        #expect(requested == [.schematic, .pcb])
        await model.createLibrary(in: folder, named: "Symbols", kind: .schematic)
        #expect(model.error == nil)
        #expect(model.selectedTab?.kind == .library)
        let symbolTab = try #require(model.selectedTab)
        let symbolEditor = try #require(model.libraryViewers[symbolTab])
        await symbolEditor.waitUntilLoaded()
        #expect(symbolEditor.error == nil)
        #expect(symbolEditor.editState?.library.order.count == 1)
        await model.createLibrary(in: folder, named: "Footprints", kind: .pcb)
        #expect(model.error == nil)
        #expect(model.projects.count == 1)
        #expect(model.projects.first?.references.count == 2)
        #expect(model.selectedTab?.path.hasSuffix("Footprints.PcbLib") == true)
        let footprintTab = try #require(model.selectedTab)
        let footprintEditor = try #require(model.libraryViewers[footprintTab])
        await footprintEditor.waitUntilLoaded()
        #expect(footprintEditor.error == nil)
        await footprintEditor.addItem(named: "Second")
        #expect(await footprintEditor.save())
        let before = try Data(contentsOf: folder.appendingPathComponent("Symbols.SchLib"))
        await model.createLibrary(in: folder, named: "Symbols", kind: .schematic)
        #expect(model.error != nil)
        #expect(try Data(contentsOf: folder.appendingPathComponent("Symbols.SchLib")) == before)
        _ = await model.closeAll()
    }

    @Test(.isolatedSettings) func libraryCreationReservesDocumentActionsUntilAttachedAndOpened() async throws {
        let temp = FileManager.default.temporaryDirectory
        let real = temp.appendingPathComponent(UUID().uuidString), folder = temp.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: real) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Design")
        let project = try #require(model.projects.first?.url)
        let other = folder.appendingPathComponent("Other.PrjPcb")
        _ = try await ProjectFile.create(at: other)
        let job = folder.appendingPathComponent("Output.OutJob")
        try Data("[Output]\r\n".utf8).write(to: job)
        let otherLibrary = folder.appendingPathComponent("Other.SchLib")
        try await LibraryFile.create(at: otherLibrary)
        let gate = LibraryCreationGate()
        model.beforeOpening = { url in
            if url.lastPathComponent == "Created.SchLib" { await gate.pause() }
        }
        defer { gate.resume() }
        let creation = Task { await model.createLibrary(in: folder, named: "Created", kind: .schematic) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !gate.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(gate.entered)
        #expect(model.isLoading)
        await model.openProject(other)
        await model.openDocument(otherLibrary)
        #expect(model.tabs.isEmpty && model.selectedTab == nil)
        await model.changeProject(project, adding: job)
        #expect(model.error != nil)  // A refused change says so.
        model.error = nil
        #expect(!(await model.closeAll()))
        #expect(model.error != nil)  // A refused close says why.
        model.error = nil
        #expect(model.projects.count == 1)
        #expect(model.projects.first?.references.isEmpty == true)
        gate.resume()
        await creation.value
        #expect(!model.isLoading)
        #expect(model.error == nil)
        #expect(model.projects.count == 1)
        #expect(model.projects.first?.references.map(\.path) == ["Created.SchLib"])
        #expect(model.selectedTab?.project == project)
        #expect(model.selectedTab?.path.hasSuffix("Created.SchLib") == true)
        model.beforeOpening = nil
        _ = await model.closeAll()
    }
}

@MainActor private final class LibraryCreationGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

extension ProjectEditingTests {
    @Test(.isolatedSettings) func theSameProjectThroughASymlinkedFolderIsOneProject() async throws {
        let temp = FileManager.default.temporaryDirectory
        let real = temp.appendingPathComponent(UUID().uuidString), link = temp.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: link); try? FileManager.default.removeItem(at: real) }
        let model = BoardViewModel()
        await model.createProject(in: real, named: "Design")
        await model.openProject(link.appendingPathComponent("Design.PrjPcb"))
        #expect(model.projects.count == 1)
        _ = await model.closeAll()
    }
}

extension ProjectEditingTests {
    /// Save in a folder the app cannot write asks for it once, refuses a pick that does not contain it, then saves.
    @Test func saveAsksForAnUnwritableFolderThenSaves() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path); try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes())
        model.startAccess = { _ in true }
        await model.createProject(in: folder, named: "Access")
        await model.createSheet(in: folder, named: "Sheet")
        #expect(model.selectedTab?.path.hasSuffix("Sheet.SchDoc") == true)
        var saves = 0
        model.saveNeedingAccess { saves += 1 }
        #expect(saves == 1 && model.saveAccessFolder == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        model.saveNeedingAccess { saves += 1 }
        #expect(saves == 1)
        #expect(model.saveAccessFolder.map { DocumentStore.locator($0.path) } == DocumentStore.locator(folder.path))
        model.grantSaveAccess(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        #expect(saves == 1 && model.saveAccessFolder == nil && model.error?.contains("containing it") == true)

        model.saveNeedingAccess { saves += 1 }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        model.grantSaveAccess(folder)
        #expect(saves == 2 && model.saveAccessFolder == nil)
        _ = await model.closeAll()
    }
}
