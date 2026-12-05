import Foundation
import Testing
import SwiftiumModel
@testable import SwiftiumSession
import AltiumFormats
import SwiftiumTestSupport

private func fixtureSession(historyLimit: Int = 100) async throws -> (URL, CatalogSession) {
    let url = try CatalogFixture.make()
    return (url, try await CatalogSession.open(url, historyLimit: historyLimit))
}
private func firstRow(_ session: CatalogSession) async throws -> CatalogInspection {
    try await session.inspect(.init(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: 7))
}

/// The edit of cell `index` of `row` to `value`, by key and prior.
private func edit(_ row: CatalogInspection, _ index: Int = 1, to value: CatalogCell, from prior: [CatalogCell]? = nil) -> CatalogEdit {
    let before = prior ?? row.record.cells
    var cells = before; cells[index] = value
    return .edit(key: row.record.key, prior: before, cells: cells)
}

@Test func catalogAtomicCommandsReportInverseChanges() async throws {
    let (url, session) = try await fixtureSession()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = try await firstRow(session), key = original.record.key
    var cells = original.record.cells; cells[1] = .text("changed"); cells[8] = .integer(Int32.min)
    let edit = try await session.apply([.edit(key: key, prior: original.record.cells, cells: cells)])
    #expect(edit.changes.changed.map(\.catalogKey) == [key])
    let undo = try await session.undo()
    #expect(undo.changes.changed == edit.changes.changed)
    #expect(try await firstRow(session).record == original.record)
    _ = try await session.redo()
    // Every edit is on disk at once: a fresh session reads it.
    #expect(try await firstRow(CatalogSession.open(url)).record.cells == cells)
    _ = try await session.undo()
    #expect(try await firstRow(CatalogSession.open(url)).record == original.record)
    _ = try await session.redo()
    let add = try await session.apply([.duplicate(key: key, cells: nil)])
    #expect(add.changes.added.count == 1)
    let inverse = try await session.undo()
    #expect(inverse.changes.removed == add.changes.added)
}

@Test func catalogFailedMixedCommandsAndStaleDraftDoNotPublish() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let row = try await firstRow(session), base = await session.summary().snapshot
    var valid = row.record.cells; valid[1] = .text("changed")
    var invalid = valid; invalid[8] = .text("not int")
    await #expect(throws: (any Error).self) {
        try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: valid), .edit(key: row.record.key, prior: row.record.cells, cells: invalid)])
    }
    #expect(await session.summary().snapshot == base)
    #expect(try await firstRow(session).record == row.record)
    _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: valid)])
    // A stale prior (the row changed since it was read) refuses the whole edit.
    await #expect(throws: (any Error).self) { try await session.apply([.delete(key: row.record.key, prior: row.record.cells)]) }
    #expect(try await firstRow(session).record.cells == valid)
    let foreign = CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: row.record.key.row)
    await #expect(throws: (any Error).self) { try await session.apply([.delete(key: foreign, prior: valid)]) }
}

@Test func catalogPreservesNullEmptyLiteralNullAndRejectsSourceLimits() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let row = try await firstRow(session)
    var current = row.record.cells
    for value: CatalogCell in [.null, .text(""), .text("NULL"), .text(String(repeating: "é", count: 255))] {
        _ = try await session.apply([edit(row, to: value, from: current)])
        current[1] = value
        #expect(try await firstRow(session).record.cells[1] == value)
    }
    for text in [String(repeating: "é", count: 256), "日本", "e\u{301}"] {
        await #expect(throws: (any Error).self) { try await session.apply([edit(row, to: .text(text), from: current)]) }
    }
    #expect(try await firstRow(CatalogSession.open(url)).record.cells[1] == .text(String(repeating: "é", count: 255)))
}

@Test func catalogUTF8SpellingIsLiteralThroughEditReopenAndUndo() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=replace(value,'1252','65001') WHERE key='tables'")
    let session = try await CatalogSession.open(url), row = try await firstRow(session)
    _ = try await session.apply([edit(row, to: .text("é"))])
    let first = try await firstRow(session)
    _ = try await session.apply([edit(first, to: .text("e\u{301}"))])
    #expect(try await firstRow(session).record.cells[1] == .text("e\u{301}"))
    _ = try await session.undo()
    #expect(try await firstRow(session).record.cells[1] == .text("é"))
    _ = try await session.redo()
    #expect(try await firstRow(CatalogSession.open(url)).record.cells[1] == .text("e\u{301}"))
}

@Test func catalogHistoryStaysBoundedAcross120EditUndoCycles() async throws {
    let (url, session) = try await fixtureSession(historyLimit: 8)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let row = try await firstRow(session)
    let clock = ContinuousClock.now
    for index in 0..<120 {
        _ = try await session.apply([edit(row, to: .text("edit-\(index)"))])
        _ = try await session.undo()
    }
    var prior = row.record.cells
    for index in 0..<30 {
        _ = try await session.apply([edit(row, to: .text("retain-\(index)"), from: prior)])
        prior[1] = .text("retain-\(index)")
    }
    let state = await session.state()
    #expect(state.undoCount == 8); #expect(state.trimmedHistory == 22)
    print("DB4 generated 120 edit/undo +30 history edits: \(clock.duration(to: .now))")
}

@Test func catalogDurableAllocationSurvivesDeleteUndoBranchAndReopen() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let row = try await firstRow(session), key = row.record.key
    let first = try #require(try await session.apply([.duplicate(key: key, cells: nil)]).changes.added.first?.catalogKey)
    _ = try await session.undo()
    let second = try #require(try await session.apply([.duplicate(key: key, cells: nil)]).changes.added.first?.catalogKey)
    #expect(second.row > first.row)
    _ = try await session.apply([.delete(key: second, prior: try await session.inspect(second).record.cells)])
    let reopened = try await CatalogSession.open(url)
    let third = try #require(try await reopened.apply([.duplicate(key: key, cells: nil)]).changes.added.first?.catalogKey)
    #expect(third.row > second.row)
}

@Test func catalogAllocationAndSearchSurviveRejectedRetryAddAndUndo() async throws {
    let url = try CatalogFixture.make(directory: Corpus.package.appending(path: ".build/n3-fixtures/" + UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url), row = try await firstRow(session)
    var invalid = row.record.cells; invalid[8] = .text("not int")
    for _ in 0..<2 {
        await #expect(throws: (any Error).self) {
            try await session.apply([.duplicate(key: row.record.key, cells: nil), .edit(key: row.record.key, prior: row.record.cells, cells: invalid)])
        }
        #expect(try await session.search("CAF", mode: .unicodeFolded).count == 1)
    }
    let duplicate = try await session.apply([.duplicate(key: row.record.key, cells: nil)])
    #expect(try #require(duplicate.changes.added.first?.catalogKey).row > row.record.key.row)
    #expect(try await session.search("CAF", mode: .unicodeFolded).count == 2)
    _ = try await session.undo()
    for _ in 0..<2 {
        _ = try await session.apply([.add(schema: "dbo", table: "Parts", cells: row.record.cells)])
        #expect(try await session.search("CAF", mode: .unicodeFolded).count == 2)
        _ = try await session.undo()
        #expect(try await session.search("CAF", mode: .unicodeFolded).count == 1)
    }
}

@Test func catalogAssociationCommandsUseOnlyExistingMappedSlots() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let row = try await firstRow(session), key = row.record.key
    _ = try await session.apply([.association(key: key, prior: row.record.cells, kind: .footprint, index: 2, path: .text("new.PcbLib"), item: .text("new"))])
    let edited = try await firstRow(session)
    #expect(edited.record.cells[6...7] == [.text("new.PcbLib"), .text("new")])
    #expect(edited.references.first { $0.kind == .footprint && $0.index == 2 }?.path == "new.PcbLib")
    await #expect(throws: (any Error).self) {
        try await session.apply([.association(key: key, prior: edited.record.cells, kind: .footprint, index: 99, path: .text("x"), item: .text("x"))])
    }
    _ = try await session.undo(); #expect(try await firstRow(session).record == row.record)
}

@Test func catalogBoundaryRejectsNullInRequiredColumnWithoutMutating() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(await session.tables())) as? [[String: Any]])
    var columns = try #require(json[0]["columns"] as? [[String: Any]])
    columns[1]["nullable"] = false; json[0]["columns"] = columns
    let table = try #require(JSONDecoder().decode([CatalogTable].self, from: JSONSerialization.data(withJSONObject: json)).first)
    let row = try await firstRow(session)
    var invalid = row.record.cells; invalid[1] = .null
    #expect(throws: (any Error).self) { try ComponentCatalog.validate(invalid, table: table, prior: row.record.cells) }
    #expect(try await firstRow(session).record == row.record)
}

@Test func varcharMaxStillHasABoundedRecordLength() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_set(value,'$[0].columns[1].max_length',-1) WHERE key='tables'")
    let session = try await CatalogSession.open(url), row = try await firstRow(session), before = await session.summary().snapshot
    await #expect(throws: (any Error).self) { try await session.apply([edit(row, to: .text(String(repeating: "a", count: 16 * 1024 * 1024)))]) }
    #expect(await session.summary().snapshot == before)
    #expect(try await firstRow(session).record == row.record)
}

@Test func customFileEnvelopeIsUsedForEditAndReopen() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let handle = try FileHandle(forWritingTo: url); try handle.truncate(atOffset: 65 * 1024 * 1024); try handle.close()
    var limits = ComponentCatalogReader.Limits(); limits.fileBytes = 80 * 1024 * 1024
    let session = try await CatalogSession.open(url, limits: limits), row = try await firstRow(session)
    _ = try await session.apply([edit(row, to: .text("custom envelope"))])
    #expect(try await firstRow(CatalogSession.open(url, limits: limits)).record.cells[1] == .text("custom envelope"))
}

@Test func addColumnWidensRowsRefusesBadNamesAndUndoStopsAtIt() async throws {
    let url = try CatalogFixture.make(extraRows: 3), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = await session.definition(), base = await session.summary().snapshot, before = try await firstRow(session)
    let parameters = before.mapped.map(\.parameter)
    #expect(CatalogRoles.missingLifecycleColumns(parameters: parameters) == ["Lifecycle", "Lifecycle Checked"])
    for name in ["", "  ", "Lifecycle ", "mpn", "a\u{1}b", "__swiftium_x", "sqlite_x", String(repeating: "x", count: 129)] {
        await #expect(throws: (any Error).self) { try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: name)]) }
    }
    await #expect(throws: (any Error).self) { try await session.apply([.addColumn(schema: "dbo", table: "Missing", name: "Lifecycle")]) }
    #expect(await session.summary().snapshot == base)

    _ = try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle")])
    let widened = await session.definition(), column = try #require(widened.tables[0].columns.last)
    #expect(column.name == "Lifecycle" && column.type == "varchar" && column.nullable && column.ordinal == 11)
    #expect(widened.columnTotal == original.columnTotal + 1)
    let rows = try await session.page("", table: "Parts", limit: 100).rows
    #expect(rows.allSatisfy { $0.record.cells.count == 11 && $0.record.cells[10] == .null })
    #expect(try await session.search("CAF", mode: .unicodeFolded).count == 1)
    let row = try await firstRow(session)
    #expect(row.mapped.contains { $0.column == "Lifecycle" && $0.isImplicit && $0.value == .null })
    #expect(CatalogRoles.missingLifecycleColumns(parameters: row.mapped.map(\.parameter)) == ["Lifecycle Checked"])
    // The new column takes text in the edit that follows; its own NULLs pass the width/type checks.
    _ = try await session.apply([edit(row, 10, to: .text("Active"))])
    #expect(try await session.search("active", mode: .unicodeFolded).count == 1)
    // The column is a history barrier: the edit undoes, the column stays.
    _ = try await session.undo()
    #expect(try await firstRow(session).record == row.record)
    await #expect(throws: CommandError.self) { try await session.undo() }
    #expect(await session.definition().tables == widened.tables)
    _ = try await session.redo()
    let reopened = try await CatalogSession.open(url)
    #expect(await reopened.definition().tables == widened.tables)
    #expect(try await firstRow(reopened).record.cells[10] == .text("Active"))
}

@Test func undoCannotGoPastAnAddColumnAndLaterEditsUndoAndRedo() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url)
    _ = try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle")])
    let wide = await session.definition()
    await #expect(throws: (any Error).self) { try await session.undo() }
    #expect(await session.definition().tables == wide.tables)
    let row = try await firstRow(session)
    _ = try await session.apply([edit(row, 10, to: .text("Active"))])
    _ = try await session.undo()
    _ = try await session.redo()
    #expect(try await firstRow(CatalogSession.open(url)).record.cells[10] == .text("Active"))
}

@Test func racingUndosAndAnEditPastAnAddColumnNeverNarrowTheModel() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url)
    _ = try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle")])
    let wide = await session.definition().columnTotal, row = try await firstRow(session)
    _ = try await session.apply([edit(row, 10, to: .text("Active"))])
    async let first: Void = { _ = try? await session.undo() }()
    async let second: Void = { _ = try? await session.undo() }()
    async let third: Void = { _ = try? await session.apply([edit(row, 10, to: .text("Active"))]) }()
    _ = await (first, second, third)
    #expect(await session.definition().columnTotal == wide)
}

private actor SlotHold {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

/// An apply (and a refresh) queued behind an `addColumn` on another table runs on the fresh definition: T1 keeps its new column.
@Test func anApplyAndARefreshQueuedBehindAnAddColumnKeepTheNewColumn() async throws {
    let url = try CatalogFixture.makePartQuery()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url), hold = SlotHold(), catalog = UUID(uuidString: CatalogFixture.catalogID)!
    let narrow = await session.definition().columnTotal
    let other = try await session.inspect(.init(catalog: catalog, schema: "dbo", table: "BOM_CON", row: 7))
    await session.setActionCheckpoint { if $0 == "addColumn" { await hold.wait() } }
    let add = Task { try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle")]) }
    while !(await hold.entered) { await Task.yield() }
    let queued = Task { try await session.apply([edit(other, to: .text("queued"))]) }
    let refreshing = Task { try await session.refresh() }
    // ponytail: the queued apply has read the old definition once it passes its checkpoint; no hook says when, so wait a moment.
    try await Task.sleep(for: .milliseconds(300))
    await hold.release()
    _ = try await add.value; _ = try await queued.value; try await refreshing.value
    #expect(await session.definition().columnTotal == narrow + 1)
    let row = try await firstRow(session)
    #expect(row.record.cells.count == other.record.cells.count + 1)
    _ = try await session.apply([edit(row, to: .text("after"))])
    #expect(try await firstRow(session).record.cells[1] == .text("after"))
    _ = try await session.page("", limit: 5)
}

/// No byte bound: every group stays up to the step limit.
@Test func noByteTrimKeepsEveryUndoGroup() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url), row = try await firstRow(session)
    _ = try await session.apply([edit(row, to: .text("one"))])
    _ = try await session.apply([edit(row, to: .text("two"), from: edit1(row))])
    #expect(await session.state().undoCount == 2)
}
private func edit1(_ row: CatalogInspection) -> [CatalogCell] { var cells = row.record.cells; cells[1] = .text("one"); return cells }

private func row(_ session: CatalogSession, _ id: Int64) async throws -> CatalogInspection {
    try await session.inspect(.init(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: id))
}
private func stacks(_ session: CatalogSession) async -> [Int] { let state = await session.state(); return [state.undoCount, state.redoCount] }

/// One transaction per apply: the last change's prior is stale (another connection changed row 11), so row 7's edit is not on disk either.
@Test func aMultiRowApplyWhoseLastChangeConflictsLeavesTheFileUnchanged() async throws {
    let (url, session) = try await fixtureSession()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let seven = try await row(session, 7), eleven = try await row(session, 11)
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Value='other writer' WHERE __swiftium_id=11;")
    await #expect(throws: CommandError.self) { try await session.apply([edit(seven, to: .text("mine")), edit(eleven, to: .text("mine"))]) }
    let fresh = try await CatalogSession.open(url)
    let freshSeven = try await row(fresh, 7), freshEleven = try await row(fresh, 11)
    #expect(freshSeven.record == seven.record && freshEleven.record.cells[1] == .text("other writer"))
    #expect(await stacks(session) == [0, 0])
}

/// Undo and redo are committed transactions; another connection's change to the row refuses them with both stacks unchanged.
/// `addColumn` then clears both stacks, commits at once and a reopen sees the column.
@Test func undoAndRedoRefuseOnConflictKeepBothStacksAndAddColumnClearsThem() async throws {
    let (url, session) = try await fixtureSession()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    _ = try await session.apply([edit(try await row(session, 7), to: .text("mine"))])
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock=99 WHERE __swiftium_id=7;")
    await #expect(throws: CommandError.self) { try await session.undo() }
    #expect(await stacks(session) == [1, 0])
    #expect(try await row(CatalogSession.open(url), 7).record.cells[1] == .text("mine"))
    _ = try await session.apply([edit(try await row(session, 11), to: .text("mine"))])
    _ = try await session.undo()
    #expect(try await row(CatalogSession.open(url), 11).record.cells[1] == .text("second"))
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock=98 WHERE __swiftium_id=11;")
    await #expect(throws: CommandError.self) { try await session.redo() }
    #expect(await stacks(session) == [1, 1])
    _ = try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Notes")])
    #expect(await stacks(session) == [0, 0])
    #expect(try await CatalogSession.open(url).definition().tables[0].columns.last?.name == "Notes")
}

/// A key is never reused: undoing a delete re-inserts the same `__swiftium_id`; an add after a delete gets a fresh one, across reopen too.
@Test func undoOfADeleteKeepsTheKeyAndAddsAfterADeleteGetFreshKeys() async throws {
    let (url, session) = try await fixtureSession()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let seven = try await row(session, 7)
    _ = try await session.apply([.delete(key: seven.record.key, prior: seven.record.cells)])
    let undo = try await session.undo()
    let restored = try await row(CatalogSession.open(url), 7)
    #expect(undo.changes.added.map(\.catalogKey) == [seven.record.key] && restored.record == seven.record)
    let last = try await row(session, 15)
    _ = try await session.apply([.delete(key: last.record.key, prior: last.record.cells)])
    let added = try #require(try await session.apply([.add(schema: "dbo", table: "Parts", cells: last.record.cells)]).changes.added.first?.catalogKey)
    #expect(added.row > 15)
    _ = try await session.apply([.delete(key: added, prior: last.record.cells)])
    let reopened = try await CatalogSession.open(url)
    let again = try #require(try await reopened.apply([.add(schema: "dbo", table: "Parts", cells: last.record.cells)]).changes.added.first?.catalogKey)
    #expect(again.row > added.row)
}

/// A page continuation from before a commit or a refresh is refused.
@Test func aPageContinuationAfterACommitOrARefreshIsStale() async throws {
    let (url, session) = try await fixtureSession()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func refused(_ snapshot: CatalogSnapshot) async -> Bool {
        do { _ = try await session.page("", offset: 1, limit: 1, expectedSnapshot: snapshot); return false }
        catch { return String(describing: error).contains("stale catalog page snapshot") }
    }
    let first = try await session.page("", limit: 1)
    #expect(first.nextOffset == 1)
    #expect(await !refused(first.snapshot))
    _ = try await session.apply([edit(try await row(session, 7), to: .text("mine"))])
    #expect(await refused(first.snapshot))
    let second = try await session.page("", limit: 1)
    try await session.refresh()
    #expect(await refused(second.snapshot))
}
