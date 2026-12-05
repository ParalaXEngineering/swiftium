import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
import Synchronization
@testable import SwiftiumSession

private final class RecoveryEditGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
    func waitForEntry() async -> Bool {
        await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: self.entered.wait(timeout: .now() + 30) == .success) }
        }
    }
}
private struct ForeignRecoveryDocument: Command {
    let document: SchematicDocument
    func apply(to current: SchematicDocument) -> SchematicDocument { document }
}
private struct PausedRecoveryEdit: Command {
    let gate: RecoveryEditGate
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        gate.entered.signal(); gate.finish.wait()
        return try SchematicEdit.parameters(["Title": "Recovered"]).apply(to: document)
    }
}
private actor RecoveryCaptureGate {
    var entered = false
    var arrival: CheckedContinuation<Void, Never>?, release: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true; arrival?.resume(); arrival = nil
        await withCheckedContinuation { release = $0 }
    }
    func wait() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func resume() { release?.resume(); release = nil }
}
@Suite struct RecoveryTests {
    private func folder() throws -> URL {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c4-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func sheet(_ folder: URL) throws -> URL {
        let url = folder.appending(path: "Sheet.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=Original|LOCATION.X=100|LOCATION.Y=100"]).write(to: url)
        return url
    }
    private func edit(_ editor: SheetEditingSession, text: String = "Recovered") async throws {
        let current = await editor.current, sheet = current.document.schematic
        let id = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.recordKind == 25 })
        var node = sheet.nodes[id]!; node.content = .text(text)
        _ = try await editor.apply([.replace(id, node)], base: current.token)
    }
    private func text(_ editor: SheetEditingSession) async -> [String] {
        await editor.current.document.schematic.all(SchematicNetLabel.init).map(\.text)
    }
    @Test(arguments: [false, true]) func damagedSnapshotDoesNotBlockValidRecovery(wrongIdentity: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), directory = folder.appending(path: "Recovery")
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        try await edit(project.sheetEditor(at: file.path)); try await recovery.flush()
        let valid = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let damaged = directory.appending(path: "damaged.recovery")
        let bytes = wrongIdentity ? try Data(contentsOf: valid) : Data("corrupt snapshot".utf8)
        try bytes.write(to: damaged)
        let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600))
        let candidates = try await relaunched.candidates()
        #expect(candidates.filter { !$0.damaged }.map(\.path) == [DocumentStore.locator(file.path)])
        #expect(candidates.contains { $0.damaged && $0.path == damaged.path })
        #expect(await relaunched.failures.keys.sorted() == [damaged.path])
        #expect(try Data(contentsOf: damaged) == bytes)
        let next = try await ProjectSession.open(document: file, store: DocumentStore(recovery: relaunched))
        let editor = try await next.sheetEditor(at: file.path)
        try await editor.recover(from: relaunched)
        #expect(await text(editor) == ["Recovered"])
        #expect(await editor.state().dirty)
        try await relaunched.discard(path: file.path)
        #expect(try await relaunched.candidates().allSatisfy(\.damaged))
        #expect(try Data(contentsOf: damaged) == bytes)
        await project.close(); await next.close()
    }
    @Test func corruptOwnSnapshotCanBeDiscardedAndRecoveryResumes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), directory = folder.appending(path: "Recovery")
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        try await edit(project.sheetEditor(at: file.path)); try await recovery.flush()
        let location = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let bytes = Data("damaged own snapshot".utf8); try bytes.write(to: location)
        let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600))
        let next = try await ProjectSession.open(document: file, store: DocumentStore(recovery: relaunched))
        let nextEditor = try await next.sheetEditor(at: file.path)
        let candidate = try #require(try await relaunched.candidates().first)
        #expect(candidate.damaged && candidate.path == DocumentStore.locator(file.path))
        try await relaunched.discard(path: candidate.path)
        let archived = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "damaged" })
        #expect(try Data(contentsOf: archived) == bytes)
        try await edit(nextEditor); try await relaunched.flush()
        #expect(try await relaunched.candidates().first?.damaged == false)
        await project.close(); await next.close()
    }
    @Test func terminationRelaunchRestoresDirtyContentAndFileUndoBaseline() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), original = try Data(contentsOf: file), directory = folder.appending(path: "Recovery")
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let first = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        try await edit(first.sheetEditor(at: file.path)); try await recovery.flush()
        #expect(try Data(contentsOf: file) == original)
        let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600))
        let candidate = try #require(try await relaunched.candidates().first)
        #expect(!candidate.externalChange && candidate.path == DocumentStore.locator(file.path))
        let store = DocumentStore(recovery: relaunched)
        let project = try await ProjectSession.open(document: file, store: store)
        let editor = try await project.sheetEditor(at: file.path)
        // Merely reopening or backgrounding must not remove a pending launch decision.
        try await relaunched.flush()
        #expect(try await relaunched.candidates().count == 1)
        let fileIdentity = await editor.current.document.schematic.document
        try await editor.recover(from: relaunched)
        let recoveredIdentity = await editor.current.document.schematic.document
        #expect(await text(editor) == ["Recovered"])
        #expect(await editor.state().dirty)
        #expect(await editor.state().undoCount == 1)
        let beforeForeign = await editor.current.token
        let foreign = ForeignRecoveryDocument(document: try SchematicDocument(data: original))
        await #expect(throws: CommandError.self) { try await editor.session.apply(Transaction("Foreign source", base: beforeForeign, commands: [foreign])) }
        #expect(await editor.current.token == beforeForeign)
        let undo = try await editor.undo()
        #expect(undo.changes.added.allSatisfy { $0.document == fileIdentity })
        #expect(undo.changes.removed.allSatisfy { $0.document == recoveredIdentity })
        #expect(!undo.changes.added.isEmpty && !undo.changes.removed.isEmpty)
        #expect(await text(editor) == ["Original"])
        #expect(await !editor.state().dirty)
        let copy = folder.appending(path: "Undo.SchDoc")
        try await editor.save(to: copy)
        #expect(try Data(contentsOf: copy) == original)
        _ = try await editor.redo()
        try await edit(editor, text: "Edited after recovery")
        try await relaunched.flush()
        try await editor.save()
        #expect(try await relaunched.candidates().isEmpty)
        #expect(try SchematicDocument(contentsOf: file).schematic.all(SchematicNetLabel.init).map(\.text) == ["Edited after recovery"])
        await first.close(); await project.close()
    }
    @Test func discardInvalidatesAnInFlightManualCaptureAndDebounce() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), path = DocumentStore.locator(file.path)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), gate = RecoveryCaptureGate()
        let bytes = try Data(contentsOf: file)
        await recovery.track(path) {
            await gate.pause()
            return .snapshot(.init(path: path, date: Date(), baseline: bytes, content: bytes, bookmark: nil))
        }
        await recovery.changed(path, dirty: true)
        let pending = Task { try await recovery.flush(path: path) }
        await gate.wait()
        try await recovery.discard(path: path)
        await gate.resume()
        try await pending.value
        await recovery.waitForPendingSnapshot(path: path)
        #expect(try await recovery.candidates().isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
    }
    /// DF-07: an edit made after a capture started (before the debounce wrote) must not be lost to the stale capture.
    @Test func editAfterCaptureStartedIsRecapturedNotLost() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), path = DocumentStore.locator(file.path)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), gate = RecoveryCaptureGate()
        let bytes = try Data(contentsOf: file), latest = Mutex(Data("first".utf8)), calls = Mutex(0)
        await recovery.track(path) {
            let content = latest.withLock { $0 }, call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { await gate.pause() }
            return .snapshot(.init(path: path, date: Date(), baseline: bytes, content: content, bookmark: nil))
        }
        await recovery.changed(path, dirty: true)
        let pending = Task { try await recovery.flush(path: path) }
        await gate.wait()
        latest.withLock { $0 = Data("second".utf8) }
        await recovery.changed(path, dirty: true)
        await gate.resume()
        try await pending.value
        let written = try await recovery.snapshot(path: path, baseline: bytes)
        #expect(written.content == Data("second".utf8))
        #expect(calls.withLock { $0 } == 2)
    }
    // File I/O and project compilation share the full-suite executor under load.
    @Test(.timeLimit(.minutes(3))) func debounceDiscardAndSaveRemoveSnapshots() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .milliseconds(25))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.sheetEditor(at: file.path)
        try await edit(editor)
        await recovery.waitForPendingSnapshot(path: file.path)
        #expect(await recovery.failures.isEmpty)
        #expect(try await recovery.candidates().count == 1)
        _ = try await editor.discard()
        #expect(try await recovery.candidates().isEmpty)
        try await edit(editor); try await recovery.flush()
        try await recovery.discard(path: file.path)
        #expect(try await recovery.candidates().isEmpty)
        try await editor.save()
        try await recovery.flush()
        #expect(try await recovery.candidates().isEmpty)
        await project.close()
    }
    @Test func interruptedSaveCleanupRequiresExplicitDiscardBeforeFutureSnapshots() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), directory = folder.appending(path: "Recovery")
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.sheetEditor(at: file.path)
        try await edit(editor); try await recovery.flush()
        let snapshot = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "recovery" })
        let bytes = try Data(contentsOf: snapshot)
        try await editor.save()
        try bytes.write(to: snapshot) // Termination after file publication but before recovery cleanup.
        let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600))
        let next = try await ProjectSession.open(document: file, store: DocumentStore(recovery: relaunched))
        let fresh = try await next.sheetEditor(at: file.path)
        let candidate = try #require(try await relaunched.candidates().first)
        #expect(candidate.path == DocumentStore.locator(file.path) && candidate.externalChange && !candidate.damaged)
        #expect(try Data(contentsOf: snapshot) == bytes)
        try await relaunched.discard(path: candidate.path)
        #expect(try await relaunched.candidates().isEmpty)
        try await edit(fresh, text: "Next edit"); try await relaunched.flush()
        #expect(try await relaunched.candidates().count == 1)
        #expect(try SchematicDocument(contentsOf: file).schematic.all(SchematicNetLabel.init).map(\.text) == ["Recovered"])
        await project.close(); await next.close()
    }
    @Test func externalChangeIsReportedAndRefusedWithoutOverwriting() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), original = try Data(contentsOf: file), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        try await edit(project.sheetEditor(at: file.path)); try await recovery.flush()
        let external = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=External|LOCATION.X=100|LOCATION.Y=100"])
        try external.write(to: file)
        #expect(try await recovery.candidates().first?.externalChange == true)
        let relaunched = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await relaunched.sheetEditor(at: file.path)
        await #expect(throws: (any Error).self) { try await editor.recover(from: recovery) }
        #expect(try Data(contentsOf: file) == external)
        #expect(await !editor.state().dirty)
        #expect(try await recovery.candidates().count == 1)
        // Reinstating the baseline permits recovery; a later external edit still blocks Save.
        try original.write(to: file)
        let third = try await ProjectSession.open(document: file, store: DocumentStore())
        let restored = try await third.sheetEditor(at: file.path)
        try await restored.recover(from: recovery)
        try external.write(to: file)
        await #expect(throws: (any Error).self) { try await restored.save() }
        #expect(try Data(contentsOf: file) == external)
        try await recovery.discard(path: file.path)
        #expect(try await recovery.candidates().isEmpty)
        await project.close(); await relaunched.close(); await third.close()
    }
    @Test(arguments: ["SchLib", "PcbLib"])
    func libraryRecoveryPreservesWriterAndUndoAcrossOrigins(_ ext: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Library." + ext)
        try await LibraryFile.create(at: file)
        let original = try Data(contentsOf: file), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let firstStore = DocumentStore(recovery: recovery), firstOwner = DocumentStore.Owner.make()
        let first = try await firstStore.library(at: file, for: firstOwner), initial = await first.current
        let item = try #require(initial.document.order.first)
        _ = try await first.apply([.rename(item, "Recovered")], base: initial.token)
        try await recovery.flush()
        let recoveryDirectory = await recovery.directory
        let snapshotURL = try #require(try FileManager.default.contentsOfDirectory(at: recoveryDirectory, includingPropertiesForKeys: nil).first { $0.pathExtension == "recovery" })
        let snapshotBytes = try Data(contentsOf: snapshotURL)
        let freshStore = DocumentStore(), freshOwner = DocumentStore.Owner.make()
        let fresh = try await freshStore.library(at: file, for: freshOwner)
        let fileIdentity = await fresh.current.document.document
        try await fresh.recover(from: recovery)
        #expect(await fresh.inspect().items.map(\.name) == ["Recovered"])
        #expect(await fresh.state().dirty)
        let undo = try await fresh.undo()
        #expect(undo.changes.added.filter { $0.kind == "libraryItem" }.allSatisfy { $0.document == fileIdentity })
        #expect(await !fresh.state().dirty)
        try await fresh.save(to: folder.appending(path: "Undo." + ext))
        #expect(try Data(contentsOf: folder.appending(path: "Undo." + ext)) == original)
        try snapshotBytes.write(to: snapshotURL)
        await #expect(throws: (any Error).self) { try await fresh.recover(from: recovery) }
        _ = try await fresh.redo()
        let recoveredCopy = folder.appending(path: "Recovered." + ext)
        try await fresh.save(to: recoveredCopy)
        #expect(try Data(contentsOf: recoveredCopy) == PropertyListDecoder().decode(RecoveryStore.Snapshot.self, from: snapshotBytes).content)
        _ = try await fresh.undo()
        let draft = try await fresh.newItemDraft(named: "From file baseline")
        _ = try await fresh.apply([.add(draft)], base: await fresh.current.token)
        try await fresh.save()
        #expect(try await recovery.candidates().isEmpty)
        let reopened = try await DocumentStore().library(at: file, for: .make())
        #expect(await reopened.inspect().items.count == 2)
        await firstStore.releaseLibraryOwner(firstOwner); await freshStore.releaseLibraryOwner(freshOwner)
    }
    @Test(.blocksAThread) func backgroundFlushWaitsForAnInFlightTransaction() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let store = DocumentStore(recovery: recovery), project = try await ProjectSession.open(document: file, store: store)
        let editor = try await project.sheetEditor(at: file.path), gate = RecoveryEditGate(), completed = Mutex(false)
        let transaction = Transaction("Pending edit", base: await editor.current.token, commands: [PausedRecoveryEdit(gate: gate)])
        let editing = Task { try await editor.session.apply(transaction) }
        defer { gate.finish.signal() }
        try #require(await gate.waitForEntry())
        let flush = Task { try await store.snapshotUnsavedWork(); completed.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!completed.withLock { $0 })
        gate.finish.signal()
        _ = try await editing.value; try await flush.value
        #expect(try await recovery.candidates().count == 1)
        await project.close()
    }
    @Test func recoveryKeepsUnsavedLinkedTemplateImageBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try sheet(folder), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.sheetEditor(at: file.path)
        let pixels = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jAfcAAAAASUVORK5CYII=")!
        var template = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=30|FILENAME=fresh.png|EMBEDIMAGE=F|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"])).schematic
        template.imageAssets["fresh.png"] = pixels; template.imageProblems["fresh.png"] = nil
        _ = try await editor.apply([.template(template, filename: "Template.SchDot")], base: await editor.current.token)
        try await recovery.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "fresh.png").path))
        let next = try await ProjectSession.open(document: file, store: DocumentStore())
        let fresh = try await next.sheetEditor(at: file.path)
        try await fresh.recover(from: recovery)
        #expect(await fresh.current.document.schematic.imageAssets["fresh.png"] == pixels)
        try await fresh.save()
        #expect(try Data(contentsOf: folder.appending(path: "fresh.png")) == pixels)
        #expect(try SchematicDocument(contentsOf: file).schematic.imageAssets["fresh.png"] == pixels)
        #expect(try await recovery.candidates().isEmpty)
        await project.close(); await next.close()
    }
    @Test func droppingAProjectParameterEditorKeepsItsSnapshotOnFlush() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), bytes = Data("[Design]\r\nVersion=1.0\r\n".utf8)
        try bytes.write(to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        var editor: ProjectParameterEditingSession? = .openProject(at: file, document: try ProjectDocument(data: bytes))
        await editor!.enableRecovery(recovery)
        _ = try await editor!.apply([.set(name: "Title", value: "Keep")], base: await editor!.current.token)
        try await recovery.flush()
        weak let released = editor
        editor = nil
        let deadline = ContinuousClock.now + .seconds(3)
        while released != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(released == nil)
        try await recovery.flush()
        #expect(try await recovery.candidates().count == 1)
        let reopened = ProjectParameterEditingSession.openProject(at: file, document: try ProjectDocument(data: bytes))
        try await reopened.recover(from: recovery)
        #expect(await reopened.parameterState().rows.map { [$0.name, $0.value] } == [["Title", "Keep"]])
        _ = try await reopened.discard()
        try await recovery.flush()
        #expect(try await recovery.candidates().isEmpty)
    }
    @Test func twoProjectParameterWindowsShareRecoveryBeforeTheFirstSnapshot() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), bytes = Data("[Design]\r\nVersion=1.0\r\n".utf8)
        try bytes.write(to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let document = try ProjectDocument(data: bytes)
        let first = await store.projectParameterEditor(at: file, document: document)
        _ = try await first.apply([.set(name: "Title", value: "Keep")], base: await first.current.token)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        await #expect(throws: (any Error).self) { try await first.save() }
        #expect(try await recovery.candidates().isEmpty)
        let second = await store.projectParameterEditor(at: file, document: document)
        #expect(first === second)
        try await store.snapshotUnsavedWork()
        #expect(try await recovery.candidates().count == 1)
        #expect(await second.parameterState().rows.map { [$0.name, $0.value] } == [["Title", "Keep"]])
        #expect(try Data(contentsOf: file) == bytes)
    }
    @Test func projectParameterRecoveryUsesFileBaseline() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let projectFile = folder.appending(path: "Project.PrjPcb"), bytes = Data("[Design]\r\nVersion=1.0\r\n".utf8)
        try bytes.write(to: projectFile)
        let parameters = ProjectParameterEditingSession.openProject(at: projectFile, document: try ProjectDocument(data: bytes))
        await parameters.enableRecovery(recovery)
        _ = try await parameters.apply([.set(name: "Title", value: "Recovered")], base: await parameters.current.token)
        try await recovery.flush()
        let reopened = ProjectParameterEditingSession.openProject(at: projectFile, document: try ProjectDocument(data: bytes))
        let lease = try await reopened.acquireControl(client: "Recovery test")
        try await reopened.recover(from: recovery, as: lease)
        #expect(await reopened.session.undoHistory.last?.client == "Recovery test")
        try await reopened.releaseControl(lease)
        #expect(await reopened.parameterState().rows.map { [$0.name, $0.value] } == [["Title", "Recovered"]])
        _ = try await reopened.undo(); #expect(await !reopened.state().dirty)
        _ = try await reopened.redo(); try await reopened.save()
        #expect(try await recovery.candidates().isEmpty)
    }
}

/// A catalog recovery snapshot left by an older version (catalog edits are committed at once now) is refused by the restore path
/// with the reason, and can still be discarded; the catalog file is never touched.
@Test func oldCatalogRecoveryCandidateIsRefusedAndCanBeDiscarded() async throws {
    // Under the package (no /var -> /private/var symlink): the store compares snapshot file URLs as listed.
    let url = try CatalogFixture.make(directory: Corpus.package.appending(path: ".build/c4-tests/" + UUID().uuidString)), folder = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appending(path: "Recovery"), path = DocumentStore.locator(url.path), bytes = try Data(contentsOf: url)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    try PropertyListEncoder().encode(RecoveryStore.Snapshot(path: path, date: Date(), baseline: bytes, content: bytes, bookmark: nil)).write(to: directory.appending(path: name + ".recovery"))
    let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
    #expect(try await recovery.candidates().map(\.path) == [path])
    do { try await DocumentStore(recovery: recovery).recover(at: url); Issue.record("restored an old catalog snapshot") }
    catch let CommandError.refused(reason) { #expect(reason.contains("cannot be restored. Discard it.")) }
    try await recovery.discard(path: path)
    #expect(try await recovery.candidates().isEmpty)
    #expect(try Data(contentsOf: url) == bytes)
}
