import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumFileIO
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import Testing

/// Failure injection on a DbLib publication (`SafeWrite`: `publication` counts the file's staged writes from 1, `createTemporary` starts
/// one) or on a mapping metadata commit by step name (`CatalogSession.setMetadataCheckpoint`). A `crash` keeps failing every later write
/// of either file, which leaves the disk exactly as a process death at that point (no rollback lands).
private final class FailurePlan: Sendable {
    private struct State { var counts: [String: Int] = [:]; var crashed = false; var fired = false }
    private let state = Mutex(State())
    let target: URL?, publication: Int, step: SafeWrite.Step, commit: String?, crash: Bool
    init(_ target: URL, publication: Int, step: SafeWrite.Step, crash: Bool) { self.target = target; self.publication = publication; self.step = step; commit = nil; self.crash = crash }
    init(commit: String, crash: Bool) { target = nil; publication = 0; step = .write; self.commit = commit; self.crash = crash }
    var fired: Bool { state.withLock { $0.fired } }
    func check(_ at: SafeWrite.Step, _ url: URL) throws {
        try state.withLock { state throws in
            if at == .createTemporary { state.counts[url.lastPathComponent, default: 0] += 1 }
            if state.crashed { throw POSIXError(.EIO) }
            guard url.lastPathComponent == target?.lastPathComponent, state.counts[url.lastPathComponent] == publication, at == step, !state.fired else { return }
            state.fired = true; state.crashed = crash
            throw POSIXError(.EIO)
        }
    }
    func check(commit name: String) throws {
        try state.withLock { state throws in
            if state.crashed { throw POSIXError(.EIO) }
            guard name == commit, !state.fired else { return }
            state.fired = true; state.crashed = crash
            throw POSIXError(.EIO)
        }
    }
    /// The metadata commits of `session` fail by this plan; the DbLib's publications do inside `SafeWrite.$checkpoint`.
    func install(on session: CatalogSession) async { await session.setMetadataCheckpoint { [self] in try check(commit: $0) } }
}

/// Another writer, once, just before (or, named "<step> committed", just after) a mapping metadata commit; nothing fails.
private final class Injection: Sendable {
    private let state = Mutex(false)
    let commit: String, action: @Sendable () async throws -> Void
    init(commit: String, action: @escaping @Sendable () async throws -> Void) { self.commit = commit; self.action = action }
    func install(on session: CatalogSession) async {
        await session.setMetadataCheckpoint { [self] name in
            if name == commit, state.withLock({ fired in defer { fired = true }; return !fired }) { try await action() }
        }
    }
}

/// Holds a metadata commit at its checkpoint until the test opens it.
private final class Hold: Sendable {
    private struct State { var reached = false, open = false; var waiters: [CheckedContinuation<Void, Never>] = [] }
    private let state = Mutex(State())
    var reached: Bool { state.withLock { $0.reached } }
    func wait() async {
        await withCheckedContinuation { continuation in
            let now = state.withLock { s in s.reached = true; if s.open { return true }; s.waiters.append(continuation); return false }
            if now { continuation.resume() }
        }
    }
    func open() { for waiter in state.withLock({ s in s.open = true; defer { s.waiters = [] }; return s.waiters }) { waiter.resume() } }
}

private struct BoundFixture {
    let catalog: URL, source: URL, root: URL, original: Data, store = DocumentStore()
    init() throws {
        catalog = try CatalogFixture.make(); source = try CatalogFixture.makeDbLib(for: catalog); root = catalog.deletingLastPathComponent()
        original = try Data(contentsOf: source)
    }
    func definition() throws -> DbLibDefinition { try DbLibReader.read(source) }
    /// A fresh open sees: the mapping, the marker, and the rows untouched.
    func reopened() async throws -> ComponentCatalog { await (try await CatalogSession.open(catalog)).definition() }
    /// Every row of the file, in table order.
    func rows(_ session: CatalogSession) async throws -> [[CatalogCell]] { try await session.page("", limit: 10000).rows.map(\.record.cells) }
    func reopenedRows() async throws -> [[CatalogCell]] { try await rows(CatalogSession.open(catalog)) }
    /// The DUP row as an edit of its second cell.
    func edit(_ session: CatalogSession, to value: String) async throws -> CatalogEdit {
        let row = try #require(await session.search("DUP").first)
        var cells = row.record.cells; cells[1] = .text(value)
        return .edit(key: row.record.key, prior: row.record.cells, cells: cells)
    }
    var added: DbLibCommand { .init(.addFieldMap(table: "table1", column: "Unmapped", parameter: "Remark")) }
}

@Suite struct DbLibBoundMappingTests {
    @Test func boundMappingSavesBothFilesKeepsOpaqueDataAndUndoReturnsToClean() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // Unknown JSON beside the mapping must survive; the DbLib's unknown option is in `sections` already (FieldMap `Unknown=retained=x`).
        try CatalogFixture.execute(fixture.catalog, sql: "UPDATE __swiftium_metadata SET value=json_set(value,'$.extra','kept') WHERE key='dblib';")
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        let before = await session.definition(), rows = try await fixture.rows(session), baseline = try DbLibReader.embeddedDefinition(before.dblib)
        _ = try await editor.apply([fixture.added, .init(.remapField(mapping: "fieldmap2", column: "Stock")), .init(.removeFieldMap(mapping: "fieldmap8")), .init(.setVisibleOnAdd(mapping: "fieldmap1", true))], base: await editor.current.token)
        try await session.saveMapping(editor)

        let saved = try await fixture.reopened(), state = await editor.state()
        #expect(!state.dirty)
        try DbLibReader.validate(fixture.definition(), catalog: saved)
        #expect(saved.metadata[DbLibReader.previousMappingKey] == nil)
        #expect(try await fixture.reopenedRows() == rows)
        #expect(String(decoding: saved.metadata["dblib"]!, as: UTF8.self).contains("\"extra\":\"kept\""))
        #expect(saved.dblib.sections.first { $0.name == "FieldMap1" }?.values("Options").first?.contains("Unknown=retained=x") == true)
        // Credentials stay out of the snapshot, and the session adopted the new mapping without a reopen.
        #expect(try Data(contentsOf: fixture.catalog).range(of: Data("fixture-secret".utf8)) == nil)
        let live = await session.definition()
        #expect(live.explicitMappings(schema: "dbo", table: "Parts").contains { $0.column == "Stock" && $0.parameter == "Value" })
        #expect(live.explicitMappings(schema: "dbo", table: "Parts").contains { $0.column == "Unmapped" && $0.parameter == "Remark" })

        // Undo is another transaction: the DbLib returns to its exact bytes, the snapshot to the same mapping and rows, nothing dirty.
        _ = try await editor.undo()
        try await session.saveMapping(editor)
        let undone = try await fixture.reopened(), clean = await editor.state()
        #expect(!clean.dirty && clean.undoCount == 0 && clean.redoCount == 1)
        #expect(try Data(contentsOf: fixture.source) == fixture.original)
        #expect(try DbLibReader.embeddedDefinition(undone.dblib) == baseline && undone.metadata[DbLibReader.previousMappingKey] == nil)
        #expect(try await fixture.reopenedRows() == rows && String(decoding: undone.metadata["dblib"]!, as: UTF8.self).contains("\"extra\":\"kept\""))
    }

    /// Each refusal happens before anything is written, and says why. `prepare` returns the session that saves.
    @Test func boundMappingRefusesUnsafeWritesWithNothingWritten() async throws {
        func refused(_ expected: String, prepare: (BoundFixture, CatalogSession) async throws -> CatalogSession) async throws {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let opened = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            _ = try await editor.apply([fixture.added], base: await editor.current.token)
            let session = try await prepare(fixture, opened)
            let source = try Data(contentsOf: fixture.source), catalog = try Data(contentsOf: fixture.catalog)
            do { try await session.saveMapping(editor); Issue.record("expected a refusal: \(expected)") }
            catch { #expect(String(describing: error).contains(expected), "\(error)") }
            #expect(try Data(contentsOf: fixture.source) == source)
            #expect(try Data(contentsOf: fixture.catalog) == catalog)
            for file in [fixture.source, fixture.catalog] { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        }
        try await refused("changed on disk") { fixture, session in try (fixture.original + Data("; hand edit\r\n".utf8)).write(to: fixture.source); return session }
        // Another window changed the tables: the step 1 commit refuses (`schema_version`). A row another writer changed is no conflict.
        try await refused("tables changed") { fixture, session in
            _ = try await CatalogSession.open(fixture.catalog).apply([.addColumn(schema: "dbo", table: "Parts", name: "Writer")]); return session
        }
        try await refused("read-only") { fixture, session in try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: fixture.source.path); return session }
        // Writability is read at open: SQLite keeps writing through a descriptor it already holds.
        try await refused("read-only") { fixture, _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: fixture.catalog.path); return try await CatalogSession.open(fixture.catalog)
        }
        // A DbLib that already differs from the snapshot is not repaired by editing it: `validate` refuses first.
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let source = String(decoding: fixture.original, as: UTF8.self).replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Other")
            try Data(source.utf8).write(to: fixture.source)
            let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            _ = try await editor.apply([fixture.added], base: await editor.current.token)
            await #expect(throws: LibrarySettingsError.self) { try await session.saveMapping(editor) }
            #expect(try Data(contentsOf: fixture.source) == Data(source.utf8))
        }
        // A field the snapshot does not have is refused, not written as a broken mapping.
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            _ = try await editor.apply([.init(.remapField(mapping: "fieldmap2", column: "NoSuchColumn"))], base: await editor.current.token)
            let catalog = try Data(contentsOf: fixture.catalog)
            do { try await session.saveMapping(editor); Issue.record("absent field saved") }
            catch { #expect(String(describing: error).contains("absent from the SQLite table")) }
            #expect(try Data(contentsOf: fixture.source) == fixture.original && Data(contentsOf: fixture.catalog) == catalog)
        }
    }

    /// A failure at every write of the transaction, without and with the process dying there: the recovery table of `CatalogSession.saveMapping`.
    /// Steps 1 and 3 are one SQLite commit each, failed once; the DbLib's publication fails at each of its steps.
    @Test(arguments: SafeWrite.Step.allCases) func boundMappingFailureAtEachStepNeverLeavesASilentMismatch(step: SafeWrite.Step) async throws {
        enum Writes { case snapshotFirst, dbLib, snapshotLast }
        for (write, crash) in [(Writes.snapshotFirst, false), (.snapshotFirst, true), (.dbLib, false), (.dbLib, true), (.snapshotLast, false), (.snapshotLast, true)]
        where write == .dbLib || step == SafeWrite.Step.allCases[0] {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            let before = await session.definition(), rows = try await fixture.rows(session), oldJSON = before.metadata["dblib"]!
            _ = try await editor.apply([fixture.added], base: await editor.current.token)
            let edited = await editor.current.document.originalData
            let plan = switch write {
            case .dbLib: FailurePlan(fixture.source, publication: 1, step: step, crash: crash)
            case .snapshotFirst: FailurePlan(commit: "step 1", crash: crash)
            case .snapshotLast: FailurePlan(commit: "step 3", crash: crash)
            }
            await plan.install(on: session)
            var thrown: Error?
            await SafeWrite.$checkpoint.withValue({ at, url in try plan.check(at, url) }) {
                do { try await session.saveMapping(editor) } catch { thrown = error }
            }
            #expect(plan.fired, "\(write) \(step) never ran")
            let disk = try await fixture.reopened()
            switch (write, crash) {
            case (.snapshotFirst, _):
                // Step 1 did not publish: both files as they were, and a retry works.
                #expect(thrown != nil)
                #expect(try Data(contentsOf: fixture.source) == fixture.original && disk.metadata["dblib"] == oldJSON && disk.metadata[DbLibReader.previousMappingKey] == nil)
                if !crash { try await session.saveMapping(editor); #expect(try Data(contentsOf: fixture.source) == edited) }
            case (.dbLib, false):
                // Step 2 failed, the process lives: the snapshot rolled back at once.
                #expect(thrown != nil)
                #expect(try Data(contentsOf: fixture.source) == fixture.original && disk.metadata["dblib"] == oldJSON && disk.metadata[DbLibReader.previousMappingKey] == nil)
                #expect(await session.definition().metadata == disk.metadata)
                try await session.saveMapping(editor)
                #expect(try Data(contentsOf: fixture.source) == edited)
            case (.dbLib, true):
                // Died before the DbLib: new mapping + marker, old DbLib. `validate` refuses by name until the next open repairs.
                #expect(thrown != nil)
                #expect(try Data(contentsOf: fixture.source) == fixture.original && disk.metadata[DbLibReader.previousMappingKey] == oldJSON)
                #expect(throws: LibrarySettingsError.self) { try DbLibReader.validate(try fixture.definition(), catalog: disk) }
                let next = try await CatalogSession.open(fixture.catalog)
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == .rolledBack)
                let repaired = await next.definition()
                #expect(repaired.metadata["dblib"] == oldJSON && repaired.metadata[DbLibReader.previousMappingKey] == nil)
                #expect(try await fixture.rows(next) == rows)
                try DbLibReader.validate(try fixture.definition(), catalog: try await fixture.reopened())
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == nil)
            case (.snapshotLast, _):
                // The DbLib is saved: the save succeeded, only the marker may remain; the mapping already matches, and the next open removes it.
                #expect(thrown == nil, "\(String(describing: thrown))")
                #expect(try Data(contentsOf: fixture.source) == edited)
                try DbLibReader.validate(try fixture.definition(), catalog: disk)
                #expect(disk.metadata[DbLibReader.previousMappingKey] == oldJSON)
                #expect(await session.definition().metadata[DbLibReader.previousMappingKey] == nil)
                let next = try await CatalogSession.open(fixture.catalog)
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == .finished)
                #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] == nil)
            }
        }
    }

    /// Finding 1: a DbLib changed after a repair read it stops the publication: the marker stays, and the next open decides from the new file.
    @Test func boundMappingRepairRefusesADbLibChangedBeforeItsPublication() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let edited = await editor.current.document.originalData
        let plan = FailurePlan(fixture.source, publication: 1, step: .write, crash: true)
        await plan.install(on: session)
        await SafeWrite.$checkpoint.withValue({ at, url in try plan.check(at, url) }) { try? await session.saveMapping(editor) }
        let crashed = try Data(contentsOf: fixture.catalog), next = try await CatalogSession.open(fixture.catalog)
        // Another program saves the very mapping the marker says: the repair read the old DbLib and would have rolled the snapshot back.
        await Injection(commit: "repair") { try edited.write(to: fixture.source) }.install(on: next)
        do { _ = try await next.repairInterruptedMapping(dbLib: fixture.source); Issue.record("repaired from a stale read") }
        catch { #expect(String(describing: error).contains("changed on disk")) }
        #expect(try Data(contentsOf: fixture.catalog) == crashed)
        let reopened = try await CatalogSession.open(fixture.catalog)
        #expect(try await reopened.repairInterruptedMapping(dbLib: fixture.source) == .finished)
        try DbLibReader.validate(try fixture.definition(), catalog: try await fixture.reopened())
    }

    /// Step 1 too: nothing reaches the snapshot for a DbLib that changed after the transaction read it.
    @Test func boundMappingStepOneRefusesADbLibChangedBeforeItsPublication() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let catalog = try Data(contentsOf: fixture.catalog), other = fixture.original + Data("; hand edit\r\n".utf8)
        await Injection(commit: "step 1") { try other.write(to: fixture.source) }.install(on: session)
        do { try await session.saveMapping(editor); Issue.record("saved over another writer") }
        catch { #expect(String(describing: error).contains("changed on disk")) }
        #expect(try Data(contentsOf: fixture.catalog) == catalog && Data(contentsOf: fixture.source) == other)
    }

    /// Another writer saves the very same new mapping between step 1 and the editor's save: the editor's save throws, yet the mapping is on disk.
    @Test func boundMappingSameMappingSavedByAnotherWriterIsAConflictNotAFailure() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let edited = await editor.current.document.originalData
        await Injection(commit: "step 1 committed") { try edited.write(to: fixture.source) }.install(on: session)
        var thrown: Error?
        do { try await session.saveMapping(editor) } catch { thrown = error }
        #expect(thrown is MappingConflict, "\(String(describing: thrown))")
        #expect(try Data(contentsOf: fixture.source) == edited)
        try DbLibReader.validate(try fixture.definition(), catalog: try await fixture.reopened())
    }

    /// Finding 2: another writer at step 3, of either file, before or after the cleanup commits: never a success on an unchecked file.
    /// A changed DbLib is a `MappingConflict`. Changed SQLite tables (another window adds a column) refuse this session's next commit
    /// (`schema_version`): the cleanup stays owed, and edits and mapping saves refuse until a reopen.
    @Test func boundMappingCleanupConflictIsReportedAndSavesStayRefused() async throws {
        enum Writer: CaseIterable { case sqliteBeforeCleanup, sqliteAfterCleanup, dbLibBeforeCleanup, dbLibAfterCleanup }
        for writer in Writer.allCases {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            _ = try await editor.apply([fixture.added], base: await editor.current.token)
            let edited = await editor.current.document.originalData, other = edited + Data("; hand edit\r\n".utf8), catalog = fixture.catalog
            let sqlite: @Sendable () async throws -> Void = { _ = try await CatalogSession.open(catalog).apply([.addColumn(schema: "dbo", table: "Parts", name: "Writer")]) }
            let dbLib: @Sendable () async throws -> Void = { try other.write(to: fixture.source) }
            switch writer {
            case .sqliteBeforeCleanup: await Injection(commit: "step 3", action: sqlite).install(on: session)
            case .sqliteAfterCleanup: await Injection(commit: "step 3 committed", action: sqlite).install(on: session)
            case .dbLibBeforeCleanup: await Injection(commit: "step 3", action: dbLib).install(on: session)
            case .dbLibAfterCleanup: await Injection(commit: "step 3 committed", action: dbLib).install(on: session)
            }
            var thrown: Error?
            do { try await session.saveMapping(editor) } catch { thrown = error }
            switch writer {
            case .sqliteBeforeCleanup, .sqliteAfterCleanup:
                // The DbLib is saved and unchanged: the save is complete; what the other window did surfaces at the next commit.
                #expect(thrown == nil, "\(writer) \(String(describing: thrown))")
            case .dbLibBeforeCleanup, .dbLibAfterCleanup:
                #expect(thrown is MappingConflict, "\(writer) \(String(describing: thrown))")
                // The session holds exactly what it committed and refuses to write over what it cannot confirm.
                #expect(await session.definition().metadata == (try await fixture.reopened()).metadata)
            }
            #expect(await editor.state().dirty == false)
            let edit = try await fixture.edit(session, to: "refused")
            await #expect(throws: (any Error).self) { _ = try await session.apply([edit]) }
            #expect(try await fixture.reopenedRows().allSatisfy { !$0.contains(.text("refused")) })
            // The next open decides from the files.
            let next = try await CatalogSession.open(fixture.catalog)
            switch writer {
            case .sqliteBeforeCleanup:
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == .finished)
                #expect(await next.definition().tables.first { $0.name == "Parts" }?.columns.contains { $0.name == "Writer" } == true)
            case .dbLibBeforeCleanup:
                // A comment only: the definition still matches, so the marker just clears.
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == .finished)
            case .sqliteAfterCleanup, .dbLibAfterCleanup:
                #expect(try await next.repairInterruptedMapping(dbLib: fixture.source) == nil)
            }
            try DbLibReader.validate(try fixture.definition(), catalog: await next.definition())
        }
    }

    /// Finding 3: a rollback publishes the old mapping again and keeps record history; a committed mapping change keeps it too (no row
    /// embeds the mapping).
    @Test func boundMappingRollbackAndACommittedChangeKeepRecordHistory() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await session.apply([try await fixture.edit(session, to: "edited")])
        let before = await session.state()
        #expect(before.undoCount == 1)

        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let plan = FailurePlan(fixture.source, publication: 1, step: .write, crash: false)
        await plan.install(on: session)
        await SafeWrite.$checkpoint.withValue({ at, url in try plan.check(at, url) }) { try? await session.saveMapping(editor) }
        #expect(plan.fired)
        let rolled = await session.state()
        #expect(rolled.undoCount == 1 && rolled.summary.metadata == before.summary.metadata)
        // That history still commits.
        _ = try await session.undo()
        _ = try await session.redo()

        try await session.saveMapping(editor)
        let committed = await session.state()
        #expect(committed.undoCount == 1 && committed.redoCount == 0)
        _ = try await session.undo()
        #expect(try await fixture.reopenedRows().allSatisfy { !$0.contains(.text("edited")) })
    }

    /// Finding 4: the retained text carries the file's comments through a save, credentials never; Undo and Redo restore the exact JSON.
    @Test func boundMappingKeepsRetainedTextAndUndoRestoresExactMetadata() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        let oldJSON = try #require(await session.definition().metadata["dblib"])
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        try await session.saveMapping(editor)

        let saved = try await fixture.reopened(), newJSON = try #require(saved.metadata["dblib"])
        #expect(saved.dblib.encoding == "windows-1252")
        #expect(saved.dblib.text.hasPrefix("; Synthetic Café DbLib\r\n[OutputDatabaseLinkFile]\r\n"))
        #expect(saved.dblib.text.contains("ParameterName=Remark"))
        #expect(!saved.dblib.text.contains("fixture-secret") && !saved.dblib.text.contains("ConnectionString"))
        // The file minus its credential line, hashed as the exporter hashes it.
        let file = try #require(String(data: try Data(contentsOf: fixture.source), encoding: .windowsCP1252))
        #expect(saved.dblib.text == file.split(separator: "\r\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("ConnectionString") }.joined(separator: "\r\n"))
        #expect(saved.dblib.retained_sha256 == SHA256.hash(data: saved.dblib.text.data(using: .windowsCP1252)!).map { String(format: "%02x", $0) }.joined())

        _ = try await editor.undo()
        try await session.saveMapping(editor)
        #expect(try await fixture.reopened().metadata["dblib"] == oldJSON)
        _ = try await editor.redo()
        try await session.saveMapping(editor)
        #expect(try await fixture.reopened().metadata["dblib"] == newJSON)
    }

    /// Finding 5: a failed marker removal is a complete save; the session retries before the next edit, and an edit never waits for it.
    @Test func boundMappingFailedCleanupIsRetriedBeforeTheNextEdit() async throws {
        func failedCleanup(_ fixture: BoundFixture, crash: Bool) async throws -> CatalogSession {
            let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
            _ = try await editor.apply([fixture.added], base: await editor.current.token)
            let plan = FailurePlan(commit: "step 3", crash: crash)
            await plan.install(on: session)
            try await session.saveMapping(editor)
            #expect(plan.fired)
            #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] != nil)
            return session
        }
        // The disk stays bad: the edit still lands (a retry is not its failure) and the marker stays; once the disk recovers, the next edit clears it.
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let session = try await failedCleanup(fixture, crash: true)
            _ = try await session.apply([try await fixture.edit(session, to: "edited 1")])
            #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] != nil)
            await session.setMetadataCheckpoint(nil)
            _ = try await session.apply([try await fixture.edit(session, to: "edited 2")])
            #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] == nil)
            #expect(try await fixture.reopenedRows().contains { $0.contains(.text("edited 2")) })
        }
        // The next edit is enough.
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let session = try await failedCleanup(fixture, crash: false)
            _ = try await session.apply([try await fixture.edit(session, to: "edited")])
            #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] == nil)
        }
        // A catalog opened without its DbLib cannot clear a marker: its edits land and the marker stays for the DbLib's open to repair.
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            _ = try await failedCleanup(fixture, crash: false)
            let plain = try await CatalogSession.open(fixture.catalog)
            _ = try await plain.apply([try await fixture.edit(plain, to: "edited")])
            #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] != nil)
        }
        // A copied file with a marker: its DbLib matching the new mapping just clears it; the old one rolls back; neither refuses (the test above).
        do {
            let fixture = try BoundFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            _ = try await failedCleanup(fixture, crash: false)
            let copy = fixture.root.appending(path: "copy.sqlite")
            try FileManager.default.copyItem(at: fixture.catalog, to: copy)
            let opened = try await CatalogSession.open(copy)
            #expect(try await opened.repairInterruptedMapping(dbLib: fixture.source) == .finished)
            #expect(try await CatalogSession.open(copy).definition().metadata[DbLibReader.previousMappingKey] == nil)
        }
    }

    /// The retry `repairInterruptedMapping` runs for this session's own pending marker removal is a pending action, so a close
    /// reserved meanwhile waits for it instead of closing the backend under it.
    @Test func boundMappingPendingRetryDelaysClose() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let plan = FailurePlan(commit: "step 3", crash: false)
        await plan.install(on: session)
        try await session.saveMapping(editor)
        let marker = try await fixture.reopened().metadata[DbLibReader.previousMappingKey]
        #expect(plan.fired && marker != nil)
        // The retry pauses at its checkpoint; the close reserved meanwhile completes only once the retry committed.
        let gate = Hold()
        await session.setMetadataCheckpoint { name in if name == "retry" { await gate.wait() } }
        let repair = Task { try await session.repairInterruptedMapping(dbLib: fixture.source) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !gate.reached, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let close = Task { let token = try await session.reserveClose(); await session.completeClose(token) }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        try await close.value
        #expect(try await repair.value == .finished)
        #expect(try await fixture.reopened().metadata[DbLibReader.previousMappingKey] == nil)
    }

    /// A rollback that cannot land yet: the session holds the new mapping and the marker, as committed; edits still land, and the rollback
    /// lands on the next edit once the disk recovers.
    @Test func boundMappingFailedRollbackIsRetriedBeforeTheNextEdit() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        let oldJSON = try #require(await session.definition().metadata["dblib"])
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let plan = FailurePlan(fixture.source, publication: 1, step: .write, crash: true)
        await plan.install(on: session)
        await SafeWrite.$checkpoint.withValue({ at, url in try plan.check(at, url) }) { try? await session.saveMapping(editor) }
        #expect(plan.fired)
        let crashed = try await fixture.reopened()
        #expect(crashed.metadata[DbLibReader.previousMappingKey] == oldJSON)
        #expect(await session.definition().metadata == crashed.metadata)
        await session.setMetadataCheckpoint(nil)
        _ = try await session.apply([try await fixture.edit(session, to: "edited")])
        let disk = try await fixture.reopened()
        #expect(disk.metadata["dblib"] == oldJSON && disk.metadata[DbLibReader.previousMappingKey] == nil)
        #expect(await session.definition().metadata == disk.metadata)
        #expect(try Data(contentsOf: fixture.source) == fixture.original)
    }

    @Test func boundMappingRepairRefusesAFileMatchingNeitherMapping() async throws {
        let fixture = try BoundFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog), editor = try await fixture.store.dbLibEditor(at: fixture.source)
        _ = try await editor.apply([fixture.added], base: await editor.current.token)
        let plan = FailurePlan(fixture.source, publication: 1, step: .write, crash: true)
        await plan.install(on: session)
        await SafeWrite.$checkpoint.withValue({ at, url in try plan.check(at, url) }) { try? await session.saveMapping(editor) }
        let other = String(decoding: fixture.original, as: UTF8.self).replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Other")
        try Data(other.utf8).write(to: fixture.source)
        let catalog = try Data(contentsOf: fixture.catalog), next = try await CatalogSession.open(fixture.catalog), definition = try fixture.definition()
        do { _ = try await next.repairInterruptedMapping(dbLib: fixture.source); Issue.record("repaired a stranger") }
        catch { #expect(String(describing: error).contains("matches neither")) }
        #expect(try Data(contentsOf: fixture.catalog) == catalog)
        do { try await DatabaseLibrary.validate(definition, session: next); Issue.record("validated a mismatch") }
        catch { #expect(String(describing: error).contains("interrupted")) }
    }
}
