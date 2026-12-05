import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import Synchronization
import SwiftiumEditor
import SwiftiumEditorSchematic
@testable import SwiftiumEditorWorkspace
import SwiftiumFileIO

@Suite(.serialized) @MainActor struct SheetSetupAppTests {
    /// B518: the message blamed the picked folder for any denied path. The write error now names the denied folder, the message that path.
    @Test func permissionMessageNamesTheDeniedPath() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        var failure: NSError?
        do { try SafeWrite.write(Data([1]), to: folder.appending(path: "A.SchDoc"), replacing: false) } catch { failure = error as NSError }
        let error = try #require(failure)
        #expect(SafeWrite.permissionDenied(error) && error.userInfo[NSFilePathErrorKey] as? String == folder.path)
        #expect(BoardViewModel.sheetCreationMessage(error, folder: folder).contains("choose that folder"))
        let inner = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [NSFilePathErrorKey: folder.appending(path: "img").path])
        let message = BoardViewModel.sheetCreationMessage(inner, folder: folder)
        #expect(message.contains(folder.appending(path: "img").path) && !message.contains("choose that folder"))
    }
    @Test func linkedTemplateFolderGrantSurvivesRelaunchAndGatesSiblingReads() throws {
        let suite = UserDefaults.testSuite("TemplateAccess-"), defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { UserDefaults.removeSuite(suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Own.SchDot"), logo = folder.appending(path: "logo.png")
        var source = try SchematicDocument.newSheet()
        let image = SchematicNode(recordKind: 30, content: .image(corner: .init(x: 100_000, y: 100_000)), properties: ["FILENAME":"logo.png","EMBEDIMAGE":"F"])
        source = try SchematicEdit.add(image).apply(to: source)
        try source.preservingData(source.schematic).write(to: url)
        try Data([1,2,3]).write(to: logo)
        let priorDefault = Data("previous default bookmark".utf8)
        defaults.set(priorDefault, forKey: EditorSettings.templateKey)
        let boundary = TemplateSandboxBoundary()
        #expect(throws: (any Error).self) {
            _ = try TemplateAccess(folder.appending(path: "Missing.SchDot"), store: defaults, start: boundary.start, stop: boundary.stop, readDirectory: boundary.readDirectory)
        }
        #expect(boundary.active.withLock { $0.isEmpty })
        var access: TemplateAccess? = try TemplateAccess(url, store: defaults, start: boundary.start, stop: boundary.stop, readDirectory: boundary.readDirectory)
        #expect(access?.needsFolder == true)
        // The injected sandbox enforces file grants separately from folder grants, even for temporary fixtures.
        #expect(throws: (any Error).self) { try boundary.read(logo) }
        #expect(throws: (any Error).self) { try access?.grant(folder.deletingLastPathComponent()) }
        #expect(access?.needsFolder == true && defaults.data(forKey: EditorSettings.templateKey) == priorDefault)
        access = nil // Cancel retains the prior default and creates no folder grant.
        #expect(boundary.active.withLock { $0.isEmpty })
        #expect(defaults.data(forKey: EditorSettings.templateKey) == priorDefault)
        boundary.denied.withLock { $0 = DocumentStore.locator(folder.path) }
        access = try TemplateAccess(url, store: defaults, start: boundary.start, stop: boundary.stop, readDirectory: boundary.readDirectory)
        #expect(throws: (any Error).self) { try access?.grant(folder) }
        #expect(access?.needsFolder == true && defaults.data(forKey: EditorSettings.templateKey) == priorDefault)
        #expect(throws: (any Error).self) { try boundary.read(logo) }
        boundary.denied.withLock { $0 = nil }
        try access?.grant(folder)
        try EditorSettings.setTemplate(url, store: defaults)
        #expect(try boundary.read(logo) == Data([1,2,3]))
        access = nil
        #expect(throws: (any Error).self) { try boundary.read(logo) }
        let reopened = UserDefaults(suiteName: suite)!
        boundary.denied.withLock { $0 = DocumentStore.locator(folder.path) }
        var deniedRestore: TemplateAccess? = try TemplateAccess(try #require(try EditorSettings.template(store: reopened)), store: reopened, start: boundary.start, stop: boundary.stop, readDirectory: boundary.readDirectory)
        #expect(deniedRestore?.needsFolder == true)
        #expect(throws: (any Error).self) { try boundary.read(logo) }
        deniedRestore = nil
        boundary.denied.withLock { $0 = nil }
        let restored = try TemplateAccess(try #require(try EditorSettings.template(store: reopened)), store: reopened, start: boundary.start, stop: boundary.stop, readDirectory: boundary.readDirectory)
        #expect(!restored.needsFolder)
        #expect(try boundary.read(logo) == Data([1,2,3]))
        withExtendedLifetime(restored) {}
        // App-contained files remain valid when Foundation reports no security scope is needed.
        let accessible = try TemplateAccess(url, store: UserDefaults(suiteName: suite + "-accessible")!, start: { _ in false })
        defer { UserDefaults.removeSuite(suite + "-accessible") }
        try accessible.grant(folder)
        #expect(!accessible.needsFolder)
    }
    @Test func templateBookmarkPersistsAndNoneClearsIt() throws {
        let suite = UserDefaults.testSuite("SheetSetup-"), defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.removeSuite(suite) }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".SchDot")
        try SchematicDocument.newSheet().originalData.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try EditorSettings.template(store: defaults) == nil)
        try EditorSettings.setTemplate(url, store: defaults)
        let reopened = UserDefaults(suiteName: suite)!
        #expect(try EditorSettings.template(store: reopened)?.standardizedFileURL == url.standardizedFileURL)
        #expect(throws: (any Error).self) { try EditorSettings.setTemplate(url.deletingPathExtension().appendingPathExtension("txt"), store: defaults) }
        try EditorSettings.setTemplate(nil, store: defaults)
        #expect(try EditorSettings.template(store: reopened) == nil)
        defaults.set(Data([1,2,3]), forKey: EditorSettings.templateKey)
        #expect(throws: (any Error).self) { try EditorSettings.template(store: defaults) }
    }
    @Test(.isolatedSettings) func sheetCreationOpensStandaloneAndAttachesToProjectWithoutReplacingFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let templateURL = folder.appending(path: "Template.SchDot")
        var template = try SchematicDocument.newSheet(size: .a2)
        template = try SchematicEdit.parameters(["Title":"Default title"]).apply(to: template)
        try template.preservingData(template.schematic).write(to: templateURL)
        let prior = EditorSettings.store.data(forKey: EditorSettings.templateKey)
        defer { EditorSettings.store.set(prior, forKey: EditorSettings.templateKey) }
        try EditorSettings.setTemplate(templateURL)
        let model = BoardViewModel()
        var requested = false
        try #require(EditorCommand.all.first { $0.id == "new-sheet" }).run(CommandContext(model: model, newSheet: { requested = true }))
        #expect(requested)
        await model.createSheet(in: folder, named: "Standalone")
        #expect(model.error == nil && model.selectedTab?.path.hasSuffix("Standalone.SchDoc") == true)
        let standalone = folder.appending(path: "Standalone.SchDoc"), bytes = try Data(contentsOf: standalone)
        let created = try SchematicDocument(contentsOf: standalone).schematic
        #expect(created.nodes[created.drawingOrder[0]]?.properties["TEMPLATEFILENAME"] == templateURL.lastPathComponent)
        #expect(created.nodes[created.drawingOrder[0]]?.properties["SHEETSTYLE"] == "2")
        let templateRecord = try #require(created.drawingOrder.compactMap { created.nodes[$0] }.first { $0.record == .template })
        #expect(templateRecord.properties["FILENAME"] == templateURL.lastPathComponent)
        await model.createSheet(in: folder, named: "Standalone")
        let unchanged = try Data(contentsOf: standalone)
        #expect(model.error != nil && unchanged == bytes)
        _ = await model.closeAll()
        #expect(model.selectedTab == nil && model.tabs.isEmpty && model.viewers.isEmpty)
        await model.createProject(in: folder, named: "Design")
        try EditorSettings.setTemplate(nil)
        await model.createSheet(in: folder, named: "InProject", size: .letter)
        #expect(model.error == nil)
        #expect(model.projects.first(where: { !$0.isDocument })?.references.contains { $0.path == "InProject.SchDoc" } == true)
        let tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
        for _ in 0..<400 where viewer.isLoading { try await Task.sleep(for: .milliseconds(25)) }
        try #require(!viewer.isLoading)
        #expect(viewer.isEditable)
        #expect(viewer.document?.nodes[viewer.document!.drawingOrder[0]]?.properties["SHEETSTYLE"] == "10")
        viewer.editingSheet = true
        #expect(model.closeTab(tab) == nil && model.tabs.contains(tab))
        viewer.editingSheet = false
        _ = await model.closeAll()
    }
    @Test(.isolatedSettings) func sheetCreationFromLoneDocumentDoesNotAttachToBackgroundProject() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prior = EditorSettings.store.data(forKey: EditorSettings.templateKey)
        defer { EditorSettings.store.set(prior, forKey: EditorSettings.templateKey) }
        try EditorSettings.setTemplate(nil)
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Background")
        let project = folder.appending(path: "Background.PrjPcb"), bytes = try Data(contentsOf: project)
        let lone = folder.appending(path: "Lone.SchDoc")
        try await SheetFile.create(at: lone)
        await model.openDocument(lone)
        try #require(model.projects.first { $0.url == model.selectedTab?.project }?.isDocument == true)
        await model.createSheet(in: folder, named: "NewLone")
        #expect(model.error == nil && model.selectedTab?.path.hasSuffix("NewLone.SchDoc") == true)
        #expect(try Data(contentsOf: project) == bytes)
        #expect(model.projects.first { $0.url == project }?.references.isEmpty == true)
        await model.createProject(in: folder, named: "Foreground")
        await model.createSheet(in: folder, named: "ForegroundSheet")
        #expect(model.projects.first { $0.url.lastPathComponent == "Foreground.PrjPcb" }?.references.contains { $0.path == "ForegroundSheet.SchDoc" } == true)
        _ = await model.closeAll()
    }
    /// B1820: a Schematics group's Add Schematic joins that project, not the one in front; the target is used once.
    @Test(.isolatedSettings) func addSchematicFromAGroupJoinsThatProjectNotTheForegroundOne() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        let (a, b) = (folder.appending(path: "A"), folder.appending(path: "B"))
        for f in [a, b] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        try EditorSettings.setTemplate(nil)
        let model = BoardViewModel()
        await model.createProject(in: a, named: "First"); await model.createProject(in: b, named: "Second")
        let first = try #require(model.projects.first { $0.url.lastPathComponent == "First.PrjPcb" }?.url)
        let second = try #require(model.projects.first { $0.url.lastPathComponent == "Second.PrjPcb" }?.url)
        #expect(model.newSheetProject == second)
        model.sheetTarget = first
        let target = try #require(model.newSheetFolder)
        #expect(model.newSheetProject == first && target.path == first.deletingLastPathComponent().path && model.acceptsSheetFolder(target))
        await model.createSheet(in: target, named: "Grouped")
        #expect(model.error == nil && model.sheetTarget == nil)
        #expect(model.projects.first { $0.url == first }?.references.contains { $0.path == "Grouped.SchDoc" } == true)
        #expect(model.projects.first { $0.url == second }?.references.isEmpty == true)
        _ = await model.closeAll()
    }
    /// B1819: Rename from the sidebar renames the file, the project entry and the parent's sheet symbol (saved with it),
    /// reopens the renamed sheet's tab, and refuses a taken name without changing anything.
    @Test(.isolatedSettings) func renameSheetRenamesTheFileTheProjectEntryAndTheSymbolsNamingIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try EditorSettings.setTemplate(nil)
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Design")
        let project = try #require(model.projects.first?.url), dir = project.deletingLastPathComponent()
        let top = dir.appending(path: "Top.SchDoc"), child = dir.appending(path: "Child.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=15|LOCATION.X=100|LOCATION.Y=500|XSIZE=100|YSIZE=100", "|RECORD=32|OWNERINDEX=1|TEXT=Child",
                              "|RECORD=33|OWNERINDEX=1|TEXT=Child.SchDoc"]).write(to: top)
        try await SheetFile.create(at: child)
        await model.changeProject(project, adding: top); await model.changeProject(project, adding: child)
        let reference = try #require(model.projects.first?.references.first { $0.path == "Child.SchDoc" })
        model.open(try #require(DocumentTab(project: project, reference: reference)))
        // R2a: a parent with unsaved edits of its own refuses the rename before anything changes.
        let session0 = try #require(model.projects.first?.session), parentEditor = try await session0.sheetEditor(at: top.path)
        let version = await parentEditor.current, schematic = version.document.schematic
        let label = try #require(schematic.drawingOrder.compactMap { schematic.nodes[$0] }.first { $0.record == .sheetName })
        var edited = label; edited.content = .text("Kid"); edited.properties["TEXT"] = "Kid"
        let labelID = try #require(schematic.drawingOrder.first { schematic.nodes[$0]?.record == .sheetName })
        _ = try await parentEditor.apply([.replace(labelID, edited)], base: version.token, label: "Edit")
        let before = try Data(contentsOf: project)
        #expect(model.sheetRenameProposal(section: reference.section, in: project) == "Child")
        await model.renameSheet(section: reference.section, in: project, to: "Power")
        let after = try Data(contentsOf: project)
        #expect(model.error != nil && FileManager.default.fileExists(atPath: child.path) && after == before)
        _ = try await parentEditor.undo()
        model.error = nil
        await model.renameSheet(section: reference.section, in: project, to: "Power")
        #expect(model.error == nil)
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "Power.SchDoc").path) && !FileManager.default.fileExists(atPath: child.path))
        #expect(model.projects.first?.references.contains { $0.path == "Power.SchDoc" && $0.status == .found } == true)
        // B1886: a second Rename… proposes the current name, not an empty one.
        #expect(model.sheetRenameProposal(section: reference.section, in: project) == "Power")
        #expect(model.selectedTab?.path.hasSuffix("Power.SchDoc") == true && !model.tabs.contains { $0.path.hasSuffix("Child.SchDoc") })
        let session = try #require(model.projects.first?.session), editor = try await session.sheetEditor(at: top.path)
        let sheet = await editor.current.document.schematic
        #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .sheetFileName }?.content == .text("Power.SchDoc"))
        // The parent is saved with the rename: clean, and the file on disk names the new sheet.
        #expect(await editor.state().dirty == false)
        #expect(try Data(contentsOf: top).range(of: Data("Power.SchDoc".utf8)) != nil)
        let bytes = try Data(contentsOf: project)
        await model.renameSheet(section: reference.section, in: project, to: "Top")
        let unchanged = try Data(contentsOf: project)
        #expect(model.error != nil && unchanged == bytes && FileManager.default.fileExists(atPath: dir.appending(path: "Power.SchDoc").path))
        _ = await model.closeAll()
    }
    @Test(.isolatedSettings) func newSheetGoesToTheFolderOfTheProjectItJoins() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        try EditorSettings.setTemplate(nil)
        let model = BoardViewModel()
        // No project: the folder picker asks.
        #expect(model.newSheetFolder == nil)
        await model.createProject(in: folder, named: "Design")
        let project = try #require(model.projects.first?.url)
        #expect(model.newSheetProject == project)
        let target = try #require(model.newSheetFolder)
        #expect(target.path == project.deletingLastPathComponent().path)
        // The picker accepts only the project folder while a project is in front.
        #expect(model.acceptsSheetFolder(target) && !model.acceptsSheetFolder(folder.appending(path: "Other")))
        await model.createSheet(in: target, named: "test")
        #expect(model.error == nil)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "test.SchDoc").path))
        #expect(model.projects.first { $0.url == project }?.references.contains { $0.path == "test.SchDoc" } == true)
        #expect(try String(decoding: Data(contentsOf: project), as: UTF8.self).contains("test.SchDoc"))
        #expect(model.selectedTab?.path.hasSuffix("test.SchDoc") == true)
        // A probe leaves nothing behind, and the refusal to overwrite stays.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".swiftium-") })
        await model.createSheet(in: target, named: "test")
        #expect(model.error != nil)
        // A project folder that cannot be written: the picker asks, and a create that gets there anyway says why.
        model.error = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect(model.newSheetProject == project && model.newSheetFolder == nil)
        await model.createSheet(in: folder, named: "ReadOnly")
        #expect(model.error?.contains("no write access") == true)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ReadOnly.SchDoc").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        // A lone document's tab joins nothing, so it asks too.
        let lone = folder.appending(path: "Lone.SchDoc")
        try await SheetFile.create(at: lone)
        await model.openDocument(lone)
        try #require(model.projects.first { $0.url == model.selectedTab?.project }?.isDocument == true)
        #expect(model.newSheetProject == nil && model.newSheetFolder == nil && model.acceptsSheetFolder(folder.appending(path: "Other")))
        _ = await model.closeAll()
    }
    @Test(.isolatedSettings) func refusedCreationsAndMembershipChangesReport() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try EditorSettings.setTemplate(nil)
        let model = BoardViewModel()
        model.isLoading = true
        await model.createSheet(in: folder, named: "Busy")
        #expect(model.error?.contains("Wait") == true)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Busy.SchDoc").path))
        model.error = nil
        await model.createLibrary(in: folder, named: "Busy", kind: .schematic)
        #expect(model.error?.contains("Wait") == true)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Busy.SchLib").path))
        model.isLoading = false
        model.error = nil
        // A project closed under the change is reported; the file stays out of it.
        let lone = folder.appending(path: "Lone.SchDoc")
        await model.changeProjectWhileLoading(folder.appending(path: "Closed.PrjPcb"), adding: lone)
        #expect(model.error?.contains("no longer open") == true)
        model.error = nil
        // A lone document has no project file to change: a silent no-op by design.
        try await SheetFile.create(at: lone)
        await model.openDocument(lone)
        let document = try #require(model.selectedTab?.project)
        await model.changeProjectWhileLoading(document, adding: lone)
        #expect(model.error == nil)
        _ = await model.closeAll()
    }
    @Test func sheetCreationHoldsDocumentActionsAndPreservesConflictedProject() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Design")
        let project = try #require(model.projects.first?.url)
        var changed = try Data(contentsOf: project); changed.append(contentsOf: "\r\n[OwnerEdit]\r\nKeep=1\r\n".utf8)
        try changed.write(to: project)
        let gate = SheetCreationGate()
        model.beforeOpening = { url in if url.lastPathComponent == "Created.SchDoc" { await gate.pause() } }
        defer { gate.resume() }
        let creation = Task { await model.createSheet(in: folder, named: "Created") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !gate.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(gate.entered)
        #expect(model.isLoading)
        await model.createSheet(in: folder, named: "Overlapping")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Overlapping.SchDoc").path))
        #expect(!(await model.closeAll()))
        gate.resume(); await creation.value
        #expect(model.error?.contains("Cannot change project") == true)
        #expect(model.selectedTab?.path.hasSuffix("Created.SchDoc") == true)
        #expect(model.projects.first?.references.isEmpty == true)
        #expect(try Data(contentsOf: project) == changed)
        model.beforeOpening = nil
        _ = await model.closeAll()
    }

}

private final class TemplateSandboxBoundary: Sendable {
    let active = Mutex<Set<String>>([])
    let denied = Mutex<String?>(nil)
    func start(_ url: URL) -> Bool {
        let path = DocumentStore.locator(url.path)
        guard denied.withLock({ $0 != path }) else { return false }
        _ = active.withLock { $0.insert(path) }; return true
    }
    func readDirectory(_ url: URL) throws {
        guard active.withLock({ $0.contains(DocumentStore.locator(url.path)) }) else { throw CocoaError(.fileReadNoPermission) }
        _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
    }
    func stop(_ url: URL) { _ = active.withLock { $0.remove(DocumentStore.locator(url.path)) } }
    func read(_ url: URL) throws -> Data {
        let path = DocumentStore.locator(url.path)
        guard active.withLock({ grants in grants.contains { path == $0 || path.hasPrefix($0 + "/") } }) else { throw CocoaError(.fileReadNoPermission) }
        return try Data(contentsOf: url)
    }
}


@MainActor private final class SheetCreationGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}
