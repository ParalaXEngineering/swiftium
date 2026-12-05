import AltiumFormats
import Darwin
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite(.serialized) struct SaveDurabilityTests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/i1/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func snapshot(_ recovery: RecoveryStore) async throws -> (URL, Data, RecoveryStore.Snapshot) {
        let directory = await recovery.directory
        let url = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "recovery" })
        let bytes = try Data(contentsOf: url)
        return (url, bytes, try PropertyListDecoder().decode(RecoveryStore.Snapshot.self, from: bytes))
    }
    private func exercise<A>(_ editor: EditingSession<A>, recovery: RecoveryStore, step: SafeWrite.Step, fileOnly: Bool = false) async throws {
        let url = await editor.backingURL, original = try Data(contentsOf: url)
        await editor.enableRecovery(recovery); try await recovery.flush()
        let (location, captured, snapshot) = try await snapshot(recovery)
        let parent = url.deletingLastPathComponent(), names = try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
        try await SafeWrite.$backupDirectory.withValue(parent.appending(path: "PrivateBackup")) {
            await SafeWrite.$checkpoint.withValue({ at, target in
                guard target == url else { return }
                if fileOnly && at == .createTemporary { throw POSIXError(.EACCES) }
                if at == step { throw POSIXError(.EIO) }
            }) {
                await #expect(throws: POSIXError(.EIO)) { try await editor.save() }
            }
            #expect(try Data(contentsOf: url) == original)
            let failed = await editor.state()
            #expect(failed.dirty && !failed.saving)
            #expect(try Data(contentsOf: location) == captured)
            if fileOnly { #expect(try FileManager.default.contentsOfDirectory(atPath: parent.appending(path: "PrivateBackup").path).isEmpty) }
            else { #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() == names) }
            try await SafeWrite.$checkpoint.withValue({ at, target in
                if fileOnly && target == url && at == .createTemporary { throw POSIXError(.EACCES) }
            }) { try await editor.save() }
        }
        #expect(try Data(contentsOf: url) == snapshot.content)
        #expect(await !editor.state().dirty)
        #expect(try await recovery.candidates().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).allSatisfy { !$0.hasPrefix(".swiftium-") })
    }

    @Test(arguments: ["SchDoc", "SchLib", "PcbLib", "PrjPcb"], SafeWrite.Step.allCases)
    func documentFailuresRetainOriginalDirtyStateAndSnapshot(kind: String, step: SafeWrite.Step) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Document." + kind), recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        switch kind {
        case "SchDoc":
            try await SheetFile.create(at: file, size: .a4)
            let project = try await ProjectSession.open(document: file, store: DocumentStore())
            let editor = try await project.sheetEditor(at: file.path)
            _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
            try await exercise(editor, recovery: recovery, step: step)
            #expect(try SchematicDocument(contentsOf: file).preservingData() == Data(contentsOf: file))
            await project.close()
        case "PrjPcb":
            let document = try await ProjectFile.create(at: file)
            let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
            _ = try await editor.apply([.set(name: "Title", value: "Durable")], base: await editor.current.token)
            try await exercise(editor, recovery: recovery, step: step)
            #expect(try ProjectDocument(data: Data(contentsOf: file)).parameters["TITLE"] == "Durable")
        default:
            try await LibraryFile.create(at: file)
            let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
            let current = await editor.current
            _ = try await editor.apply([.rename(current.document.order[0], "Durable")], base: current.token)
            try await exercise(editor, recovery: recovery, step: step)
            let reopened = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: kind == "SchLib" ? .schematic : .pcb)
            #expect(reopened.original.items[reopened.original.order[0]]?.name == "Durable")
            await store.releaseLibraryOwner(owner)
        }
    }

    @Test(arguments: [SafeWrite.Step.write, .sync, .replace, .directorySync])
    func fileOnlyGrantUsesPrivateBackupAndRetainsSnapshotOnFailure(step: SafeWrite.Step) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "File.PrjPcb"), document = try await ProjectFile.create(at: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        _ = try await editor.apply([.set(name: "Title", value: "File grant")], base: await editor.current.token)
        try await exercise(editor, recovery: RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)), step: step, fileOnly: true)
        #expect(try ProjectDocument(data: Data(contentsOf: file)).parameters["TITLE"] == "File grant")
    }

    @Test(.blocksAThread) func recoveryScanDuringDirectorySyncRetainsSnapshotUntilDurableSave() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "File.PrjPcb"), document = try await ProjectFile.create(at: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        let original = try Data(contentsOf: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        _ = try await editor.apply([.set(name: "Title", value: "Pending sync")], base: await editor.current.token)
        await editor.enableRecovery(recovery); try await recovery.flush()
        let (location, bytes, snapshot) = try await snapshot(recovery)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let saving = Task {
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if target == file && step == .directorySync {
                    entered.signal(); _ = finish.wait(timeout: .now() + 10)
                    throw POSIXError(.EIO)
                }
            }) { try await editor.save() }
        }
        do {
            let paused = await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 10) == .success) }
            }
            try #require(paused)
            #expect(try Data(contentsOf: file) == snapshot.content)
            #expect(await editor.state().dirty)
            for store in [recovery, RecoveryStore(directory: await recovery.directory)] {
                let candidate = try #require(try await store.candidates().first)
                #expect(candidate.path == file.path && candidate.externalChange && !candidate.damaged)
                #expect(try Data(contentsOf: location) == bytes)
            }
        } catch { finish.signal(); _ = await saving.result; throw error }
        finish.signal()
        await #expect(throws: POSIXError(.EIO)) { try await saving.value }
        #expect(try Data(contentsOf: file) == original && Data(contentsOf: location) == bytes)
        let failed = await editor.state()
        #expect(failed.dirty && !failed.saving)
        #expect(try await recovery.candidates().first?.externalChange == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == names)
        try await editor.save()
        #expect(try Data(contentsOf: file) == snapshot.content)
        #expect(try ProjectDocument(data: Data(contentsOf: file)).parameters["TITLE"] == "Pending sync")
        #expect(await !editor.state().dirty)
        #expect(try await recovery.candidates().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: location.path))
    }

    @Test(arguments: SafeWrite.Step.allCases)
    func recoverySnapshotFailureKeepsPreviousSnapshot(step: SafeWrite.Step) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "File.PrjPcb"), document = try await ProjectFile.create(at: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        await editor.enableRecovery(recovery)
        _ = try await editor.apply([.set(name: "Title", value: "First")], base: await editor.current.token)
        try await recovery.flush(); let (location, bytes, _) = try await snapshot(recovery)
        _ = try await editor.apply([.set(name: "Title", value: "Second")], base: await editor.current.token)
        await SafeWrite.$checkpoint.withValue({ at, target in if target == location && at == step { throw POSIXError(.EIO) } }) {
            await #expect(throws: POSIXError(.EIO)) { try await recovery.flush() }
        }
        #expect(try Data(contentsOf: location) == bytes)
        #expect(await editor.state().dirty)
        let directory = await recovery.directory
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
    }

    @Test(arguments: SafeWrite.Step.allCases)
    func failedNewFilePublicationLeavesNoDestinationOrStage(step: SafeWrite.Step) throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "New.SchDoc")
        try SafeWrite.$checkpoint.withValue({ at, _ in if at == step { throw POSIXError(.EIO) } }) {
            #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(Data([1, 2, 3]), to: file, replacing: false) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test(arguments: [SafeWrite.Step.replace, .directorySync])
    func repeatedSavesWithoutHardLinksKeepRollbackAndRecovery(step: SafeWrite.Step) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "File.PrjPcb"), document = try await ProjectFile.create(at: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        try await SafeWrite.$beforeBackupLink.withValue({ _ in throw POSIXError(.ENOTSUP) }) {
            for title in ["First", "Second"] {
                _ = try await editor.apply([.set(name: "Title", value: title)], base: await editor.current.token)
                try await exercise(editor, recovery: recovery, step: step)
                #expect(try ProjectDocument(data: Data(contentsOf: file)).parameters["TITLE"] == title)
            }
        }
    }

    @Test(arguments: [false, true])
    func replacementKeepsOriginalAttributesAndRefusesExistingExports(withoutHardLinks: Bool) throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Document"), original = Data("original".utf8), saved = Data("saved".utf8)
        try SafeWrite.write(original, to: file, replacing: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let value = Array("retained".utf8)
        #expect(value.withUnsafeBytes { setxattr(file.path, "com.swiftium.durability", $0.baseAddress, $0.count, 0, 0) } == 0)
        try SafeWrite.$beforeBackupLink.withValue({ _ in if withoutHardLinks { throw POSIXError(.ENOTSUP) } }) {
            try SafeWrite.write(saved, to: file)
        }
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640)
        var reread = [UInt8](repeating: 0, count: value.count)
        #expect(reread.withUnsafeMutableBytes { getxattr(file.path, "com.swiftium.durability", $0.baseAddress, $0.count, 0, 0) } == value.count)
        #expect(reread == value)
        #expect(throws: (any Error).self) { try SafeWrite.write(original, to: file, replacing: false) }
        #expect(try Data(contentsOf: file) == saved)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Document"])
    }

    /// DF-147: another writer's change after the save's verification but inside the coordination window is refused.
    @Test func changeInsideTheCoordinationWindowIsRefused() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Document.SchDoc")
        try await SheetFile.create(at: file, size: .a4)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        let other = Data("other writer".utf8)
        await SafeWrite.$checkpoint.withValue({ step, target in
            if step == .replace && target == file { try? other.write(to: file) }
        }) {
            await #expect(throws: CommandError.refused(reason: "The file changed during save")) { try await editor.save() }
        }
        #expect(try Data(contentsOf: file) == other)
        await project.close()
    }

    /// A symlinked picked path retargeted inside the coordination window is refused and the old target stays unchanged.
    @Test func retargetInsideTheCoordinationWindowIsRefused() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Document.SchDoc"), moved = folder.appending(path: "Moved.SchDoc"), alias = folder.appending(path: "Alias.SchDoc")
        try await SheetFile.create(at: file, size: .a4)
        try FileManager.default.copyItem(at: file, to: moved)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let project = try await ProjectSession.open(document: alias, store: DocumentStore())
        let editor = try await project.sheetEditor(at: alias.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        let before = try Data(contentsOf: file), movedBefore = try Data(contentsOf: moved)
        await SafeWrite.$checkpoint.withValue({ step, target in
            if step == .replace {
                try? FileManager.default.removeItem(at: alias)
                try? FileManager.default.createSymbolicLink(at: alias, withDestinationURL: moved)
            }
        }) {
            await #expect(throws: CommandError.refused(reason: "Save destination target changed during save")) { try await editor.save() }
        }
        #expect(try Data(contentsOf: file) == before)
        #expect(try Data(contentsOf: moved) == movedBefore)
        await project.close()
    }
}

/// DF-134: an interrupted file-only (in-place) save is decided by the user, never restored silently.
@Suite(.serialized) struct InterruptedSaveTests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/df134/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    /// A file-only save of `saved` over `file` "crashes" after writing in place: the private folder at that moment (journal,
    /// backup, stage) is copied to the returned folder, as a crash would leave it; the live save then rolls back.
    private func crash(saving saved: Data, over file: URL) throws -> URL {
        let parent = file.deletingLastPathComponent(), live = parent.appending(path: "Live"), crashed = parent.appending(path: "Crashed")
        let original = try Data(contentsOf: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$checkpoint.withValue({ at, target in
                guard target == file else { return }
                if at == .createTemporary { throw POSIXError(.EACCES) }
                if at == .directorySync { try FileManager.default.copyItem(at: live, to: crashed); throw POSIXError(.EIO) }
            }) {
                #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(saved, to: file) }
            }
        }
        #expect(try Data(contentsOf: file) == original && FileManager.default.contentsOfDirectory(atPath: live.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).map { URL(filePath: $0).pathExtension }.sorted() == ["backup", "journal", "tmp"])
        return crashed
    }
    private func inspect(_ file: URL, in crashed: URL) throws -> SafeWrite.InterruptedWrite? {
        try SafeWrite.$backupDirectory.withValue(crashed) { try SafeWrite.interruptedWrite(at: file) }
    }

    @Test(arguments: ["finished", "untouched", "torn"])
    func onlyAFileHoldingNeitherVersionIsPending(left: String) throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), original = Data("original bytes".utf8), saved = Data("saved".utf8)
        try original.write(to: file)
        let crashed = try crash(saving: saved, over: file)
        let bytes = ["finished": saved, "untouched": original, "torn": Data("savednal bytes".utf8)][left]!
        try bytes.write(to: file)
        let names = try FileManager.default.contentsOfDirectory(atPath: crashed.path).sorted()
        let pending = try inspect(file, in: crashed)
        #expect(try Data(contentsOf: file) == bytes)
        if left == "torn" {
            #expect(pending?.fileSize == bytes.count && pending?.backupSize == original.count && pending?.date != nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).sorted() == names)
            #expect(try inspect(file, in: crashed) == pending)
        } else {
            #expect(try pending == nil && FileManager.default.contentsOfDirectory(atPath: crashed.path).isEmpty)
        }
    }

    @Test func aMissingFileLeavesTheJournal() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc")
        try Data("original bytes".utf8).write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        let journal = try #require(try FileManager.default.contentsOfDirectory(at: crashed, includingPropertiesForKeys: nil).first { $0.pathExtension == "journal" })
        try Data("edited elsewhere".utf8).write(to: file)
        _ = journal
        try FileManager.default.moveItem(at: file, to: folder.appending(path: "Moved"))
        #expect(try inspect(file, in: crashed) == nil)
        try FileManager.default.moveItem(at: folder.appending(path: "Moved"), to: file)
        #expect(try inspect(file, in: crashed) != nil)
    }

    @Test func aLiveWriterOfAMatchingJournalRefusesTransiently() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), moved = folder.appending(path: "Moved.SchDoc")
        try Data("original bytes".utf8).write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        let journal = try #require(try FileManager.default.contentsOfDirectory(at: crashed, includingPropertiesForKeys: nil).first { $0.pathExtension == "journal" })
        try Data("edited elsewhere".utf8).write(to: file)
        let lock = open(journal.path, O_RDONLY | O_EXLOCK)
        try #require(lock >= 0)
        defer { close(lock) }
        #expect(throws: SafeWrite.SaveInProgress(file: file)) { try inspect(file, in: crashed) }
        // The same file under another path (moved) is matched by identity; an unrelated file is not.
        try FileManager.default.moveItem(at: file, to: moved)
        #expect(throws: SafeWrite.SaveInProgress(file: moved)) { try inspect(moved, in: crashed) }
        #expect(try inspect(folder.appending(path: "Other.SchDoc"), in: crashed) == nil)
    }

    @Test func aDifferentFileAtAMovedFilesOldPathNeverDecidesItsJournal() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), moved = folder.appending(path: "Moved.SchDoc")
        let original = Data("original bytes".utf8)
        try original.write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try Data("savednal bytes".utf8).write(to: file)
        try FileManager.default.moveItem(at: file, to: moved)
        // A new file at the old path holds the old bytes: it must not discard the moved file's journal and backup.
        try original.write(to: file)
        #expect(try inspect(file, in: crashed) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).count == 3)
        #expect(try inspect(moved, in: crashed)?.fileSize == 14)
    }

    @Test func standaloneStackupReadRefusesAPendingDecisionAndTheHelperMapsIt() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Stack.stackup")
        try Data("original bytes".utf8).write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try Data("savednal bytes".utf8).write(to: file)
        let refusal = try #require(throws: InterruptedSave.self) { try SafeWrite.$backupDirectory.withValue(crashed) { try StackupFile.read(file) } }
        #expect(refusal.file == file)
        let pending = try #require(try inspect(file, in: crashed))
        #expect(InterruptedSave(SafeWrite.DecisionPending(write: pending)) == refusal)
        #expect(InterruptedSave(refusal) == refusal)
        #expect(InterruptedSave(CocoaError(.fileReadUnknown)) == nil)
    }

    @Test(arguments: [InterruptedSave.Choice.restoreBackup, .keepFile])
    func projectOpenRefusesUntilTheUserDecides(choice: InterruptedSave.Choice) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb")
        _ = try await ProjectFile.create(at: file)
        let original = try Data(contentsOf: file), torn = Data("[Design]\r\nTorn".utf8) + original.dropFirst(14)
        let crashed = try crash(saving: Data("[Design]\r\nSaved".utf8), over: file)
        try torn.write(to: file)
        let refusal = try await SafeWrite.$backupDirectory.withValue(crashed) {
            try await #require(throws: InterruptedSave.self) { try await ProjectSession.open(file) }
        }
        #expect(refusal.description == "An interrupted save left Project.PrjPcb different from its backup. Restore the backup or keep the file as it is.")
        try await refusal.resolve(choice)
        #expect(try Data(contentsOf: file) == (choice == .restoreBackup ? original : torn))
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).isEmpty)
        if choice == .restoreBackup { _ = try await SafeWrite.$backupDirectory.withValue(crashed) { try await ProjectSession.open(file) } }
    }

    @Test func aFileChangedAfterTheReportRefusesTheDecision() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), original = Data("original bytes".utf8)
        try original.write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try Data("savednal bytes".utf8).write(to: file)
        let pending = InterruptedSave(pending: try #require(try inspect(file, in: crashed)))
        try Data("edited after the report".utf8).write(to: file)
        await #expect(throws: CommandError.refused(reason: "Doc.SchDoc changed since the interrupted save was reported; open it again")) {
            try await pending.resolve(.restoreBackup)
        }
        #expect(try Data(contentsOf: file) == Data("edited after the report".utf8))
        #expect(try await SafeWrite.$backupDirectory.withValue(crashed) { try await InterruptedSave.resolve(at: file, .restoreBackup) })
        #expect(try Data(contentsOf: file) == original && FileManager.default.contentsOfDirectory(atPath: crashed.path).isEmpty)
    }

    /// A failed rollback keeps the journal, backup and stage; the next inspection finds the finished write and cleans up. A file
    /// changed since is an undecided write: a later save refuses with the pending decision (the backup is never buried) until
    /// `resolve` clears it.
    @Test(arguments: [false, true]) func aFailedRollbackKeepsAllThreeCopies(saveAgain: Bool) throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), live = folder.appending(path: "Live"), saved = Data("saved".utf8)
        try Data("original bytes".utf8).write(to: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$beforeRollback.withValue({ _ in throw POSIXError(.ENOSPC) }) {
                SafeWrite.$checkpoint.withValue({ at, target in
                    if target == file, at == .createTemporary { throw POSIXError(.EACCES) }
                    if target == file, at == .directorySync { throw POSIXError(.EIO) }
                }) {
                    #expect(throws: POSIXError(.ENOSPC)) { try SafeWrite.write(saved, to: file) }
                }
            }
        }
        #expect(try Data(contentsOf: file) == saved)
        #expect(try FileManager.default.contentsOfDirectory(atPath: live.path).map { URL(filePath: $0).pathExtension }.sorted() == ["backup", "journal", "tmp"])
        if saveAgain {
            try Data("torn".utf8).write(to: file)
            try SafeWrite.$backupDirectory.withValue(live) {
                try SafeWrite.$checkpoint.withValue({ at, target in if target == file, at == .createTemporary { throw POSIXError(.EACCES) } }) {
                    #expect(throws: SafeWrite.DecisionPending.self) { try SafeWrite.write(Data("saved again".utf8), to: file) }
                }
            }
            #expect(try Data(contentsOf: file) == Data("torn".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: live.path).map { URL(filePath: $0).pathExtension }.sorted() == ["backup", "journal", "tmp"])
        } else {
            #expect(try inspect(file, in: live) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: live.path).isEmpty)
        }
    }

    /// Atomic and in-place saves both refuse while a decision is pending, and succeed once the user decided.
    @Test(arguments: [false, true]) func aSaveRefusesWhileADecisionIsPending(inPlace: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), original = Data("original bytes".utf8)
        try original.write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        let torn = Data("savednal bytes".utf8), next = Data("next".utf8)
        try torn.write(to: file)
        func save() throws {
            try SafeWrite.$backupDirectory.withValue(crashed) {
                try SafeWrite.$checkpoint.withValue({ at, target in if inPlace, target == file, at == .createTemporary { throw POSIXError(.EACCES) } }) {
                    try SafeWrite.write(next, to: file)
                }
            }
        }
        #expect(throws: SafeWrite.DecisionPending.self) { try save() }
        #expect(try Data(contentsOf: file) == torn)
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).map { URL(filePath: $0).pathExtension }.sorted() == ["backup", "journal", "tmp"])
        #expect(try await SafeWrite.$backupDirectory.withValue(crashed) { try await InterruptedSave.resolve(at: file, .keepFile) })
        try save()
        #expect(try Data(contentsOf: file) == next)
    }

    /// A failed in-place save whose rollback also fails leaves a torn file and the journal: the editor's next save reports the
    /// pending decision, not "file changed on disk".
    @Test func anEditorSaveAfterAFailedRollbackReportsThePendingDecision() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), live = folder.appending(path: "Live")
        try await SheetFile.create(at: file, size: .a4)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path)
        _ = try await editor.apply([.size(.a3)], base: await editor.current.token)
        await SafeWrite.$backupDirectory.withValue(live) {
            await SafeWrite.$beforeRollback.withValue({ _ in throw POSIXError(.ENOSPC) }) {
                await SafeWrite.$checkpoint.withValue({ at, target in
                    if target == file, at == .createTemporary { throw POSIXError(.EACCES) }
                    if target == file, at == .directorySync { throw POSIXError(.EIO) }
                }) { await #expect(throws: (any Error).self) { try await editor.save() } }
            }
            try? Data("torn".utf8).write(to: file)
            await #expect(throws: InterruptedSave.self) { try await editor.save() }
            await #expect(throws: InterruptedSave.self) { try await editor.preflightSave() }
        }
        #expect(try Data(contentsOf: file) == Data("torn".utf8))
        await project.close()
    }

    @Test func aBackupThatCannotBeReadKeepsEveryFileAndThrows() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc")
        try Data("original bytes".utf8).write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try Data("savednal bytes".utf8).write(to: file)
        let backup = try #require(try FileManager.default.contentsOfDirectory(at: crashed, includingPropertiesForKeys: nil).first { $0.pathExtension == "backup" })
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: backup.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path) }
        #expect(throws: (any Error).self) { try inspect(file, in: crashed) }
        #expect(throws: (any Error).self) { try SafeWrite.$backupDirectory.withValue(crashed) { try SafeWrite.readChecked(file) } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).map { URL(filePath: $0).pathExtension }.sorted() == ["backup", "journal", "tmp"])
    }

    @Test func aRenamedFileIsStillFoundByItsIdentity() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), renamed = folder.appending(path: "Renamed.SchDoc")
        try Data("original bytes".utf8).write(to: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try Data("savednal bytes".utf8).write(to: file)
        try FileManager.default.moveItem(at: file, to: renamed)
        #expect(try inspect(renamed, in: crashed)?.fileSize == 14)
        #expect(try inspect(folder.appending(path: "Other.SchDoc"), in: crashed) == nil)
    }

    @Test(arguments: ["SchDoc", "SchLib", "OutJob", "catalog"])
    func documentOpensRefuseAPendingDecision(kind: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let store = DocumentStore()
        let file: URL
        switch kind {
        case "SchDoc": file = folder.appending(path: "Sheet.SchDoc"); try await SheetFile.create(at: file, size: .a4)
        case "SchLib": file = folder.appending(path: "Parts.SchLib"); try await LibraryFile.create(at: file)
        case "OutJob": file = folder.appending(path: "Out.OutJob"); _ = try await OutputJobFile.create(at: file, store: store)
        default: file = try CatalogFixture.make(directory: folder)
        }
        let original = try Data(contentsOf: file)
        let crashed = try crash(saving: Data("saved".utf8), over: file)
        try (Data("saved".utf8) + original.dropFirst(5) + Data("!".utf8)).write(to: file)
        await SafeWrite.$backupDirectory.withValue(crashed) {
            await #expect(throws: InterruptedSave.self) {
                switch kind {
                case "SchDoc":
                    let project = try await ProjectSession.open(document: file, store: store)
                    defer { Task { await project.close() } }
                    _ = try await project.sheetEditor(at: file.path)
                case "SchLib": _ = try await store.library(at: file, for: .make())
                case "OutJob": _ = try await OutputJobEditingSession.open(at: file)
                default: _ = try await CatalogSession.open(file)
                }
            }
        }
    }
}
