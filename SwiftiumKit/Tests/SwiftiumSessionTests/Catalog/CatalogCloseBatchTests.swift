import Foundation
import Testing
import SwiftiumModel
import SwiftiumSQL
@testable import SwiftiumSession
@testable import AltiumFormats
import SwiftiumTestSupport

private func closingFixture(_ store: DocumentStore) async throws -> (URL, DocumentStore.Owner, CatalogSession, CatalogInspection) {
    let url = try CatalogFixture.make(), owner = DocumentStore.Owner.make()
    let session = try await store.catalog(at: url, for: owner)
    return (url, owner, session, try await session.page("").rows[0])
}
/// Deletes the first row, by key and prior.
private func deleteRow(_ row: CatalogInspection) -> CatalogEdit { .delete(key: row.record.key, prior: row.record.cells) }
@Test func closeBatchRefusesSecondSessionLeaseWithoutReleasingFirst() async throws {
    let store = DocumentStore(), a = try await closingFixture(store), b = try await closingFixture(store)
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()); try? FileManager.default.removeItem(at: b.0.deletingLastPathComponent()) }
    let lease = try await b.2.acquireControl(client: "pending client")
    await #expect(throws: (any Error).self) { try await store.prepareCatalogClose(owners: [a.1, b.1]) }
    #expect(await store.catalogOwnerCount(a.0) == 1)
    #expect(await store.catalogOwnerCount(b.0) == 1)
    #expect(!(await a.2.state().closing))
    _ = try await a.2.apply([deleteRow(a.3)])
    try await b.2.releaseControl(lease)
    let ticket = try await store.prepareCatalogClose(owners: [a.1, b.1])
    await store.cancelCatalogClose(ticket)
    #expect(await store.catalogOwnerCount(a.0) == 1)
}
@Test func closeReservationsBlockRacesAndCommitEveryOwnerTogether() async throws {
    let store = DocumentStore(), a = try await closingFixture(store), b = try await closingFixture(store)
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()); try? FileManager.default.removeItem(at: b.0.deletingLastPathComponent()) }
    _ = try await a.2.apply([deleteRow(a.3)])
    _ = try await b.2.apply([deleteRow(b.3)])
    let ticket = try await store.prepareCatalogClose(owners: [a.1, b.1])
    await #expect(throws: (any Error).self) { try await a.2.undo() }
    await #expect(throws: (any Error).self) { try await b.2.acquireControl(client: "race") }
    await #expect(throws: (any Error).self) { try await store.catalog(at: a.0, for: .make()) }
    #expect(!(await store.releaseCatalog(a.1)))
    try await store.commitCatalogClose(ticket)
    #expect(await store.catalogOwnerCount(a.0) == 0)
    #expect(await store.catalogOwnerCount(b.0) == 0)
    await #expect(throws: (any Error).self) { try await a.2.undo() }
}
@Test func catalogUnknownSourceEncodingOnlyRestrictsChangedCells() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=replace(value,'1252','99999') WHERE key='tables'")
    let session = try await CatalogSession.open(url), row = try await session.page("").rows[0]
    var cells = row.record.cells; cells[8] = .integer(20)
    _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells)])
    let reopened = try await CatalogSession.open(url).inspect(row.record.key)
    #expect(reopened.record.cells[8] == .integer(20))
    #expect(reopened.record.cells[1] == row.record.cells[1])
    var changed = cells; changed[1] = .text("changed")
    await #expect(throws: (any Error).self) { try await session.apply([.edit(key: row.record.key, prior: cells, cells: changed)]) }
}
@Test func catalogNoopEditCommitsNothingAndPushesNoHistory() async throws {
    let url = try CatalogFixture.make(extraRows: 10)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url)
    let row = try await session.page("").rows[0], before = await session.state()
    let noop = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: row.record.cells)])
    #expect(noop.version == before.summary.snapshot.version && noop.changes.changed.isEmpty)
    #expect(await session.state().undoCount == 0)
}

/// Spins until `condition` holds; throws after 10 s instead of hanging the run.
private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CatalogError.invalid("timed out waiting: \(what)") }
        await Task.yield()
    }
}
private actor PendingCatalogAction {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
// Two loads each allow 15 seconds for login and each of three queries, plus scheduling under suite load.
@Test(.timeLimit(.minutes(3))) func liveCatalogRetirementRejectsRefreshBeforePoolReopen() async throws {
    let server = try await CatalogTDSServer.start(); defer { server.close() }
    let root = Corpus.package.appending(path: ".build/n6-retirement/" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try server.makeDbLib(in: root)
    let options = DatabaseConnectionOptions(encryption: .allowUnencrypted, timeout: 15)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let session = try await store.catalog(at: url, for: owner, connectionOptions: options)
    let snapshot = await session.summary().snapshot
    let (entries, entered) = AsyncStream<Void>.makeStream(), (releases, release) = AsyncStream<Void>.makeStream()
    // Finishing releases retirement even if an assertion throws or the test is cancelled while awaiting entry.
    defer { release.finish() }
    await session.setActionCheckpoint { name in
        if name == "retire" {
            entered.yield(()); entered.finish()
            _ = await releases.first(where: { true })
        }
    }
    let close = Task { defer { entered.finish() }; return await store.releaseCatalog(owner) }
    try #require(await entries.first(where: { true }) != nil)
    await #expect(throws: DatabaseConnectionError.self) { try await session.refresh() }
    release.finish()
    #expect(await close.value)
    #expect(await store.catalogOwnerCount(url) == 0)
    #expect(await session.summary().snapshot == snapshot)
    await #expect(throws: DatabaseConnectionError.self) { try await session.refresh() }
    let nextOwner = DocumentStore.Owner.make(), otherOwner = DocumentStore.Owner.make()
    let reopened = try await store.catalog(at: url, for: nextOwner, connectionOptions: options)
    #expect(reopened !== session)
    #expect(try await store.catalog(at: url, for: otherOwner, connectionOptions: options) === reopened)
    #expect(server.queries.count == 4)
    #expect(await store.releaseCatalog(nextOwner))
    #expect(await store.releaseCatalog(otherOwner))
}
/// A batch reservation waits for an action in flight (never cancelled), refusing new edits meanwhile; it then reserves, or refuses
/// the lease the action left behind.
@Test(arguments: ["undo", "redo", "apply", "control"])
func pendingInnerCatalogActionsDelayBatchReservation(action: String) async throws {
    let store = DocumentStore(), a = try await closingFixture(store), gate = PendingCatalogAction()
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()) }
    _ = try await a.2.apply([deleteRow(a.3)])
    if action == "redo" { _ = try await a.2.undo() }
    await a.2.setActionCheckpoint { name in if name == action { await gate.wait() } }
    let pending = Task { () throws -> ControlLease? in
        switch action {
        case "undo": _ = try await a.2.undo()
        case "redo": _ = try await a.2.redo()
        case "control": return try await a.2.acquireControl(client: "pending")
        default: _ = try await a.2.apply([])
        }
        return nil
    }
    try await eventually("\(action) entered") { await gate.entered }
    let close = Task { try await store.prepareCatalogClose(owners: [a.1]) }
    try await eventually("close reserving") { await a.2.state().closing }
    await #expect(throws: CatalogError.self) { try await a.2.apply([]) }
    await gate.release()
    let lease = try await pending.value
    if let lease {
        await #expect(throws: (any Error).self) { try await close.value }
        try await a.2.releaseControl(lease)
    } else {
        await store.cancelCatalogClose(try await close.value)
    }
    #expect(await store.catalogOwnerCount(a.0) == 1)
    await a.2.setActionCheckpoint(nil)
    _ = try await a.2.apply([])
}
@Test func copiedUndefinedSourceTextSurvivesUnrelatedEditAndDuplicate() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Unmapped='legacy\u{81}' WHERE __swiftium_id=7")
    let session = try await CatalogSession.open(url), row = try await session.page("").rows[0]
    var cells = row.record.cells; cells[8] = .integer(14)
    _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells), .duplicate(key: row.record.key, cells: nil)])
    let reread = try await CatalogSession.open(url)
    #expect(await reread.summary().counts == [4])
    #expect(try await reread.inspect(row.record.key).record.cells[9] == .text("legacy\u{81}"))
}
@Test func legacyTransactionResultStillDecodesWithoutChangeSet() throws {
    let result = try JSONDecoder().decode(TransactionResult.self, from: Data(#"{"label":"old","version":2}"#.utf8))
    #expect(result.version == VersionToken(2) && result.changes == ChangeSet())
}
@Test func catalogEditThroughSymlinkPreservesSymlinkAndTargetsCanonicalFile() async throws {
    let url = try CatalogFixture.make(), link = url.deletingLastPathComponent().appending(path: "linked.sqlite")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    let session = try await CatalogSession.open(link), row = try await session.page("").rows[0]
    _ = try await session.apply([deleteRow(row)])
    #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    #expect(try await CatalogSession.open(url).summary().counts == [2])
}

@Test func failedSharedLoadCannotRemoveEntryReservedByAnotherOwnersBatch() async throws {
    let store = DocumentStore(), a = try await closingFixture(store), gate = PendingCatalogAction()
    let broken = a.0.deletingLastPathComponent().appending(path: "broken.sqlite"), b = DocumentStore.Owner.make()
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()) }
    try Data("broken".utf8).write(to: broken)
    _ = try await a.2.apply([deleteRow(a.3)])
    await store.setCatalogLoadCheckpoint { await gate.wait() }
    let first = Task { try await store.catalog(at: broken, for: a.1) }
    while !(await gate.entered) { await Task.yield() }
    let second = Task { try await store.catalog(at: broken, for: b) }
    while await store.catalogOwnerCount(broken) != 2 { await Task.yield() }
    let ticket = try await store.prepareCatalogClose(owners: [a.1])
    await gate.release(); _ = await first.result; _ = await second.result
    #expect(await store.catalogOwnerCount(broken) == 2)
    try await store.commitCatalogClose(ticket)
    #expect(await store.catalogOwnerCount(broken) == 1)
    #expect(await store.releaseCatalog(b))
}
@Test func nonBatchCoownerReleaseWaitsThroughCommitThenCloses() async throws {
    let store = DocumentStore(), a = try await closingFixture(store), gate = PendingCatalogAction(), b = DocumentStore.Owner.make()
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()) }
    let sharedURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: sharedURL.deletingLastPathComponent()) }
    let shared = try await store.catalog(at: sharedURL, for: a.1)
    _ = try await store.catalog(at: sharedURL, for: b)
    let row = try await shared.page("").rows[0]
    _ = try await shared.apply([deleteRow(row)])
    await a.2.setCloseCompletionCheckpoint { await gate.wait() }
    let ticket = try await store.prepareCatalogClose(owners: [a.1])
    let commit = Task { try await store.commitCatalogClose(ticket) }
    while !(await gate.entered) { await Task.yield() }
    let departure = Task { await store.releaseCatalog(b) }
    while !(await store.catalogIsClosing(b)) { await Task.yield() }
    #expect(await store.catalogOwnerCount(sharedURL) == 2)
    await store.cancelCatalogClose(ticket) // Cannot undo a commit already completing.
    await gate.release(); try await commit.value
    // Every edit is already on disk, so the last owner closes at once.
    #expect(await departure.value)
    #expect(await store.catalogOwnerCount(sharedURL) == 0)
}
@Test func nonBatchAbandonWaitsThenRetainsControlledOrphanAndItsGrant() async throws {
    let store = DocumentStore(), a = try await closingFixture(store), b = DocumentStore.Owner.make(), probe = BatchGrantProbe()
    defer { try? FileManager.default.removeItem(at: a.0.deletingLastPathComponent()) }
    _ = try await store.catalog(at: a.0, for: b)
    let lease = try await a.2.acquireControl(client: "orphan")
    let ticket = try await store.prepareCatalogClose(owners: [a.1])
    let abandoned = Task { await store.abandonCatalog(b) { await probe.release() } }
    while await store.catalogBatchWaiterCount(a.0) == 0 { await Task.yield() }
    #expect(await store.catalogOwnerCount(a.0) == 2)
    try await store.commitCatalogClose(ticket); await abandoned.value
    #expect(await store.hasOrphanedCatalogWork())
    #expect(!(await probe.released))
    try await a.2.releaseControl(lease)
    let c = DocumentStore.Owner.make()
    #expect(try await store.catalog(at: a.0, for: c) === a.2)
    let closing = try await store.prepareCatalogClose(owners: [c])
    try await store.commitCatalogClose(closing)
    #expect(await probe.released)
}

private actor BatchGrantProbe { var released = false; func release() { released = true } }
