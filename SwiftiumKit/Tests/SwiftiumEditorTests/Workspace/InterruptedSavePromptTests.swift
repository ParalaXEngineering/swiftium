import Foundation
import SwiftiumEditor
import SwiftiumSession
import Testing

/// DF-134: an open refused by an interrupted save asks the window's prompt; a choice resolves the file and runs the open
/// again, a refused choice shows why, Cancel changes nothing.
@MainActor @Suite(.serialized) struct InterruptedSavePromptTests {
    /// A project whose file-only save "crashed" after writing in place (the private folder copied as a crash leaves it), its
    /// file then torn: (file, original bytes, torn bytes, the crashed backup folder).
    private func interrupted() async throws -> (URL, Data, Data, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "df134-prompt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Project.PrjPcb"), live = folder.appending(path: "Live"), crashed = folder.appending(path: "Crashed")
        _ = try await ProjectFile.create(at: file)
        let original = try Data(contentsOf: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$checkpoint.withValue({ at, target in
                guard target.lastPathComponent == file.lastPathComponent else { return }
                if at == .createTemporary { throw POSIXError(.EACCES) }
                if at == .directorySync { try FileManager.default.copyItem(at: live, to: crashed); throw POSIXError(.EIO) }
            }) { #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(Data("[Design]\r\nSaved".utf8), to: file) } }
        }
        let torn = Data("[Design]\r\nTorn".utf8) + original.dropFirst(14)
        try torn.write(to: file)
        return (file, original, torn, crashed)
    }
    private func open(_ file: URL, backups: URL) async throws -> ProjectSession {
        try await SafeWrite.$backupDirectory.withValue(backups) { try await ProjectSession.open(file) }
    }

    @Test func aChoiceResolvesTheFileAndOpensItAgain() async throws {
        let (file, original, _, crashed) = try await interrupted()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let prompt = InterruptedSavePrompt()
        var opened: ProjectSession?
        func attempt() async {
            do { opened = try await open(file, backups: crashed) } catch { prompt.offer(error) { await attempt() } }
        }
        await attempt()
        prompt.offer(CocoaError(.fileReadNoPermission))
        let asked = try #require(prompt.request)
        #expect(asked.save.file.lastPathComponent == "Project.PrjPcb" && asked.save.backupSize == original.count && !asked.isSave && opened == nil)
        await prompt.choose(.restoreBackup)
        #expect(prompt.request == nil && prompt.error == nil && !prompt.isResolving && opened != nil)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func aRefusedChoiceShowsWhyAndCancelChangesNothing() async throws {
        let (file, _, _, crashed) = try await interrupted()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let prompt = InterruptedSavePrompt()
        var retried = false
        do { _ = try await open(file, backups: crashed) } catch { prompt.offer(error) { retried = true } }
        let edited = Data("[Design]\r\nEdited elsewhere".utf8)
        try edited.write(to: file)
        await SafeWrite.$backupDirectory.withValue(crashed) { await prompt.choose(.keepFile) }
        // The stale report is replaced by a fresh one (the file as it is now), so the next choice can apply.
        #expect(prompt.request?.save.fileSize == edited.count && prompt.error == "Project.PrjPcb changed since the interrupted save was reported; open it again" && !retried)
        prompt.cancel()
        #expect(prompt.request == nil && prompt.error == nil && !retried)
        #expect(try Data(contentsOf: file) == edited)
        await #expect(throws: InterruptedSave.self) { try await open(file, backups: crashed) }
    }

    @Test func aStaleRefusalDropsTheRequestWhenNothingIsPendingAnymore() async throws {
        let (file, original, _, crashed) = try await interrupted()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let prompt = InterruptedSavePrompt()
        var retried = false
        do { _ = try await open(file, backups: crashed) } catch { prompt.offer(error) { retried = true } }
        let stale = try #require(prompt.request?.save)
        try original.write(to: file) // put back elsewhere: the file holds the backup's bytes, nothing is pending
        _ = stale
        await SafeWrite.$backupDirectory.withValue(crashed) { await prompt.choose(.keepFile) }
        #expect(prompt.request == nil && prompt.error == nil && retried)
    }

    @Test func aSaveRefusedByThePendingDecisionIsAskedButASaveInProgressIsNot() async throws {
        let (file, original, _, crashed) = try await interrupted()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let prompt = InterruptedSavePrompt()
        // A new save of the torn file hits FileIO's own refusal, not the session's InterruptedSave.
        var refusal: Error?
        SafeWrite.$backupDirectory.withValue(crashed) { do { try SafeWrite.write(Data("[Design]\r\nNext".utf8), to: file) } catch { refusal = error } }
        #expect(refusal is SafeWrite.DecisionPending)
        prompt.offer(try #require(refusal))
        let asked = try #require(prompt.request)
        #expect(asked.isSave && asked.save.backupSize == original.count)
        prompt.cancel()
        prompt.offer(SafeWrite.SaveInProgress(file: file))
        #expect(prompt.request == nil)
    }
}
