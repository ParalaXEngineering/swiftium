import Foundation
import Testing
import SQLite3
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

/// Local SQLite writes (lane L5a): after every write the file still passes `read` and reopens as a backend.
private func reopens(_ url: URL) throws {
    _ = try ComponentCatalogReader.read(url)
    _ = try SQLiteCatalogBackend(url: url)
}
private func cells(_ backend: SQLiteCatalogBackend, _ row: Int64) async throws -> [CatalogCell]? {
    try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", predicate: .rows([row]), limit: 1)).rows.first?.cells
}
/// The refusal reason, or nil when the call succeeded or threw anything else.
private func refusal(_ body: () async throws -> Void) async -> String? {
    do { try await body(); return nil } catch let CommandError.refused(reason) { return reason } catch { return nil }
}
private func update(_ row: Int64, _ before: [CatalogCell], _ after: [CatalogCell]) -> CatalogRowChange {
    CatalogRowChange(schema: "dbo", table: "Parts", row: row, before: before, after: after)
}
private func setting(_ cells: [CatalogCell], _ index: Int, _ value: CatalogCell) -> [CatalogCell] { var cells = cells; cells[index] = value; return cells }

@Test func sqliteWriteUpdatesAndDeletesWithAMatchingPrior() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    #expect(backend.readOnlyReason == nil)
    #expect(try await backend.commit([], metadata: [:]).isEmpty)
    let seven = try #require(try await cells(backend, 7)), edited = setting(seven, 0, .text("NEW"))
    let change = update(7, seven, setting(edited, 8, .null))
    #expect(try await backend.commit([change], metadata: [:]) == [change])
    #expect(try await cells(backend, 7) == change.after)
    try reopens(url)
    let eleven = try #require(try await cells(backend, 11))
    let delete = CatalogRowChange(schema: "dbo", table: "Parts", row: 11, before: eleven, after: nil)
    #expect(try await backend.commit([delete], metadata: [:]) == [delete])
    #expect(try await backend.schema().counts == [2])
    #expect(try await cells(backend, 11) == nil)
    try reopens(url)
    // Invalid shapes refuse before any transaction.
    await #expect(throws: CommandError.self) { try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: 7, before: nil, after: nil)], metadata: [:]) }
    await #expect(throws: CommandError.self) { try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: nil, before: change.after, after: seven)], metadata: [:]) }
    await #expect(throws: CommandError.self) { try await backend.commit([update(7, change.after!, setting(seven, 8, .text("4")))], metadata: [:]) } // text in the int column
    await #expect(throws: CatalogError.self) { try await backend.commit([CatalogRowChange(schema: "dbo", table: "Nope", row: 7, before: seven, after: seven)], metadata: [:]) }
    // A cancel before BEGIN throws CancellationError and writes nothing.
    let cancelled = Task { () async throws -> [CatalogRowChange] in
        withUnsafeCurrentTask { $0?.cancel() }
        return try await backend.commit([update(7, change.after!, seven)], metadata: [:])
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(try await cells(backend, 7) == change.after)
    await backend.close()
}

/// A prior image changed by a second connection refuses the whole commit: the first, valid change is rolled back too.
@Test func sqliteWriteRefusesAPriorConflictAndRollsBack() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url), other = try SQLiteCatalogBackend(url: url)
    let seven = try #require(try await cells(backend, 7)), eleven = try #require(try await cells(backend, 11))
    _ = try await other.commit([update(7, seven, setting(seven, 1, .text("by the other window")))], metadata: [:])
    #expect(await refusal { _ = try await backend.commit([update(7, seven, setting(seven, 1, .text("mine")))], metadata: [:]) } == "Row 1 of this edit changed since it was read; reload it and try again")
    #expect(try await cells(backend, 7)?[1] == .text("by the other window"))
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Unmapped='changed' WHERE __swiftium_id=15;")
    let fifteen = setting(try #require(try await cells(other, 15)), 9, .null)
    let reason = await refusal { _ = try await backend.commit([update(11, eleven, setting(eleven, 0, .text("FIRST"))), update(15, fifteen, setting(fifteen, 0, .text("SECOND")))], metadata: [:]) }
    #expect(reason?.hasPrefix("Row 2 of this edit changed") == true)
    #expect(try await cells(backend, 11) == eleven)
    // A delete with a stale prior refuses as well.
    #expect(await refusal { _ = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: 15, before: fifteen, after: nil)], metadata: [:]) } != nil)
    #expect(try await backend.schema().counts == [3])
    try reopens(url)
}

@Test func sqliteWriteInsertReturnsTheIDAndReinsertsAnExplicitOne() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    let new: [CatalogCell] = [.text("INSERTED")] + Array(repeating: .null, count: 9)
    let inserted = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: nil, before: nil, after: new)], metadata: [:])
    let id = try #require(inserted.first?.row)
    #expect(id == 16 && inserted.first?.after == new) // AUTOINCREMENT after the fixture's 15
    #expect(try await cells(backend, id) == new)
    try reopens(url)
    _ = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: id, before: new, after: nil)], metadata: [:])
    let back = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: id, before: nil, after: new)], metadata: [:])
    #expect(back.first?.row == id)
    #expect(try await cells(backend, id) == new)
    try reopens(url)
    // Re-insert over an existing row refuses (no constraint error), and nothing of the commit stays.
    let before = try Data(contentsOf: url)
    #expect(await refusal { _ = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: nil, before: nil, after: new), CatalogRowChange(schema: "dbo", table: "Parts", row: 7, before: nil, after: new)], metadata: [:]) } == "Row 2 of this edit already exists in the catalog; reload it and try again")
    #expect(try Data(contentsOf: url) == before)
    #expect(try await backend.schema().counts == [4])
    try reopens(url)
}

@Test func sqliteWriteAddColumnChangesTableAndMetadataTogether() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    func column(_ name: String, ordinal: Int = 11, nullable: Bool = true) -> CatalogColumn {
        CatalogColumn(name: name, ordinal: ordinal, type: "varchar", max_length: -1, nullable: nullable, collation: "UTF8_DISPLAY", codepage: 65001)
    }
    let original = try Data(contentsOf: url)
    for refused in [column("NotNull", nullable: false), column("mpn"), column("__swiftium_x"), column(" Padded"), column("Early", ordinal: 10),
                    CatalogColumn(name: "Count", ordinal: 11, type: "int", max_length: 8, nullable: true, collation: nil, codepage: nil)] {
        await #expect(throws: CommandError.self) { try await backend.addColumn(schema: "dbo", table: "Parts", column: refused) }
    }
    await #expect(throws: CatalogError.self) { try await backend.addColumn(schema: "dbo", table: "Nope", column: column("Notes")) }
    #expect(try Data(contentsOf: url) == original)
    try await backend.addColumn(schema: "dbo", table: "Parts", column: column("Notes"))
    let count = CatalogColumn(name: "Count", ordinal: 12, type: "int", max_length: 4, nullable: true, collation: nil, codepage: nil)
    try await backend.addColumn(schema: "dbo", table: "Parts", column: count)
    #expect(try await backend.schema().tables[0].columns.suffix(2) == [column("Notes"), count])
    #expect(try ComponentCatalogReader.read(url).tables[0].columns.suffix(2) == [column("Notes"), count])
    #expect(try await cells(backend, 7)?.suffix(2) == [.null, .null])
    // The new columns take writes at once.
    let seven = try #require(try await cells(backend, 7))
    _ = try await backend.commit([update(7, seven, setting(setting(seven, 10, .text("note")), 11, .integer(3)))], metadata: [:])
    #expect(try await cells(backend, 7)?.suffix(2) == [.text("note"), .integer(3)])
    try reopens(url)
}

/// A file replaced under the open connection (a sync tool's rename) refuses the next write, and the new file is left as it is.
/// Reads on the old connection never see the new file: they answer from the opened one, or (Apple's SQLite, `SQLITE_IOERR_VNODE`
/// fail with an I/O error.
@Test func sqliteWriteRefusesAReplacedFile() async throws {
    let url = try CatalogFixture.make(), fresh = try CatalogFixture.make()
    defer { for u in [url, fresh] { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) } }
    try CatalogFixture.execute(fresh, sql: "UPDATE Parts SET MPN='FRESH' WHERE __swiftium_id=7;")
    let backend = try SQLiteCatalogBackend(url: url)
    let seven = try #require(try await cells(backend, 7))
    #expect(rename(fresh.path, url.path) == 0)
    #expect(await refusal { _ = try await backend.commit([update(7, seven, setting(seven, 0, .text("X")))], metadata: [:]) } == "The catalog file was replaced or moved since it was opened; reopen it")
    #expect(await refusal { try await backend.addColumn(schema: "dbo", table: "Parts", column: CatalogColumn(name: "X", ordinal: 11, type: "int", max_length: 4, nullable: true, collation: nil, codepage: nil)) } != nil)
    do { #expect(try await cells(backend, 7) == seven) } catch { #expect(error is CatalogError) }
    await backend.close()
    try reopens(url)
    #expect(try await cells(try SQLiteCatalogBackend(url: url), 7)?.first == .text("FRESH"))
}

/// DF-880: a trigger added by another connection after the open refuses the next write before it can fire; a schema change that
/// keeps the shape (a trigger added and dropped again) is adopted, and other tables refuse.
@Test func sqliteWriteRechecksTheSchemaAfterAnotherWriter() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    let seven = try #require(try await cells(backend, 7)), change = update(7, seven, setting(seven, 0, .text("X")))
    try CatalogFixture.execute(url, sql: "CREATE TRIGGER t AFTER UPDATE ON Parts BEGIN INSERT INTO __swiftium_metadata VALUES ('fired', '1'); END;")
    #expect(await refusal { _ = try await backend.commit([change], metadata: [:]) }?.hasPrefix("The catalog would no longer open") == true)
    #expect(throws: (any Error).self) { try CatalogFixture.metadata("fired", of: url) }
    #expect(try await cells(backend, 7) == seven)
    try CatalogFixture.execute(url, sql: "DROP TRIGGER t;")
    #expect(try await backend.commit([change], metadata: [:]) == [change])
    try reopens(url)
    try CatalogFixture.execute(url, sql: "ALTER TABLE Parts ADD COLUMN Extra TEXT; UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json_object('name','Extra','ordinal',11,'type','varchar','max_length',255,'nullable',json('true'),'collation','SQL_Latin1_General_CP1_CI_AI','codepage',1252)) WHERE key='tables';")
    #expect(await refusal { _ = try await backend.commit([update(7, change.after!, seven)], metadata: [:]) } == "The catalog's tables changed in another window or process; reopen it")
    try reopens(url)
}

@Test func sqliteWriteOpensReadOnlyWithoutFolderAccess() async throws {
    let url = try CatalogFixture.make(), folder = url.deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }
    let backend = try SQLiteCatalogBackend(url: url)
    let reason = try #require(backend.readOnlyReason)
    #expect(reason == "The catalog folder is not writable: grant the folder to edit the catalog")
    #expect(try await backend.schema().counts == [3])
    // Value sets live in a TEMP table: a read-only catalog still builds them.
    let values = CatalogValueSetID("MPN")
    try await backend.valueSet(values, add: [CatalogValueSetEntry(.text("NEW"))])
    #expect(try await backend.counts([CatalogCountRequest(schema: "dbo", table: "Parts", predicate: .inSet(column: "MPN", set: values))]) == [0])
    let seven = try #require(try await cells(backend, 7))
    #expect(await refusal { _ = try await backend.commit([update(7, seven, setting(seven, 0, .text("X")))], metadata: [:]) } == reason)
    #expect(await refusal { _ = try await backend.commit([], metadata: ["note": Data("1".utf8)]) } == reason)
    #expect(await refusal { try await backend.addColumn(schema: "dbo", table: "Parts", column: CatalogColumn(name: "X", ordinal: 11, type: "int", max_length: 4, nullable: true, collation: nil, codepage: nil)) } == reason)
    _ = try ComponentCatalogReader.read(url)
}

/// A folder that stops being writable after the open (a grant the open's `access()` did not see) fails the first write with the
/// reason, not an I/O error.
@Test func sqliteWriteMapsAnUnwritableFolderToTheReason() async throws {
    let url = try CatalogFixture.make(), folder = url.deletingLastPathComponent()
    let backend = try SQLiteCatalogBackend(url: url)
    #expect(backend.readOnlyReason == nil)
    let seven = try #require(try await cells(backend, 7))
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }
    #expect(await refusal { _ = try await backend.commit([update(7, seven, setting(seven, 0, .text("X")))], metadata: [:]) }?.hasPrefix("The catalog could not be written") == true)
}

/// READONLY and CANTOPEN (extended codes too) give the grant reason; an IOERR keeps SQLite's own message.
@Test func sqliteWriteFailureReasonKeepsAnIOErrorMessage() {
    let grant = "The catalog could not be written: grant the folder to edit the catalog"
    #expect(Connection.writeFailureReason(SQLITE_READONLY, message: "x") == grant)
    #expect(Connection.writeFailureReason(SQLITE_CANTOPEN | (1 << 8), message: "x") == grant)
    let io = Connection.writeFailureReason(SQLITE_IOERR | (10 << 8), message: "disk I/O error")
    #expect(io?.contains("disk I/O error") == true && io != grant)
    #expect(Connection.writeFailureReason(SQLITE_CONSTRAINT, message: "x") == nil)
}

/// DF-940/946: a metadata row another connection wrote after the open is seen by `schema()` (what `CatalogSession.refresh` reads) and kept
/// by a later commit of another key.
@Test func sqliteSchemaSeesMetadataWrittenByAnotherConnection() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    #expect(try await backend.schema().metadata["note"] == nil)
    try CatalogFixture.execute(url, sql: "INSERT INTO __swiftium_metadata(key,value) VALUES ('note','\"other\"');")
    #expect(try await backend.schema().metadata["note"] == Data("\"other\"".utf8))
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value='\"newer\"' WHERE key='note';")
    _ = try await backend.commit([], metadata: ["other": Data("1".utf8)])
    #expect(try await backend.schema().metadata["note"] == Data("\"newer\"".utf8))
}

@Test func sqliteWriteSetsAndDeletesMetadata() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    _ = try await backend.commit([], metadata: ["note": Data("\"kept\"".utf8)])
    #expect(try await backend.schema().metadata["note"] == Data("\"kept\"".utf8))
    #expect(try ComponentCatalogReader.read(url).metadata["note"] == Data("\"kept\"".utf8))
    try reopens(url)
    _ = try await backend.commit([], metadata: ["note": nil])
    #expect(try await backend.schema().metadata["note"] == nil)
    #expect(try ComponentCatalogReader.read(url).metadata["note"] == nil)
    let original = try Data(contentsOf: url)
    for key in ["format", "catalog_id", "tables"] { #expect(await refusal { _ = try await backend.commit([], metadata: [key: Data("1".utf8)]) } != nil) }
    await #expect(throws: CommandError.self) { try await backend.commit([], metadata: ["note": Data("not json".utf8)]) }
    // A value the reader refuses rolls the whole commit back, row changes included.
    let seven = try #require(try await cells(backend, 7))
    #expect(await refusal { _ = try await backend.commit([update(7, seven, setting(seven, 0, .text("X")))], metadata: ["dblib": Data("{}".utf8)]) }?.hasPrefix("The catalog would no longer open") == true)
    #expect(try Data(contentsOf: url) == original)
    #expect(try await cells(backend, 7) == seven)
    try reopens(url)
}

/// A prior image over 160 columns stays within SQLite's expression depth limit (100): the terms are a balanced tree.
@Test func sqliteWriteWideTablePriorImage() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let backend = try SQLiteCatalogBackend(url: url)
    for index in 1...150 {
        try await backend.addColumn(schema: "dbo", table: "Parts", column: CatalogColumn(name: "Wide\(index)", ordinal: 10 + index, type: "varchar", max_length: 255, nullable: true, collation: "SQL_Latin1_General_CP1_CI_AI", codepage: 1252))
    }
    let seven = try #require(try await cells(backend, 7)), after = seven.map { $0 == .null ? CatalogCell.text("w") : $0 }
    #expect(seven.count == 160)
    _ = try await backend.commit([update(7, seven, after)], metadata: [:])
    _ = try await backend.commit([CatalogRowChange(schema: "dbo", table: "Parts", row: 7, before: after, after: nil)], metadata: [:])
    #expect(try await backend.schema().counts == [2])
    try reopens(url)
}

/// A commit past `fileBytes` fails and rolls back: the file is byte-identical and still reopens.
@Test func sqliteWriteStopsAtTheFileGrowthCap() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var limits = SQLiteCatalogBackend.defaultLimits
    let original = try Data(contentsOf: url)
    limits.fileBytes = original.count
    let backend = try SQLiteCatalogBackend(url: url, limits: limits)
    let seven = try #require(try await cells(backend, 7))
    let rows = (0..<400).map { i in CatalogRowChange(schema: "dbo", table: "Parts", row: nil, before: nil, after: setting(setting(seven, 0, .text("G\(i)")), 1, .text(String(repeating: "x", count: 200)))) }
    #expect(await refusal { _ = try await backend.commit(rows, metadata: [:]) } == "The catalog would grow past its size limit; nothing was changed")
    #expect(try Data(contentsOf: url) == original)
    #expect(try await backend.schema().counts == [3])
    try reopens(url)
}

/// The prior-image check is BINARY even when a column declares a NOCASE collation: a prior differing only in case is a conflict.
@Test func sqliteWritePriorImageIgnoresTheColumnCollation() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: """
        CREATE TABLE P2(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT,"MPN" TEXT COLLATE NOCASE,"Value" TEXT,"SymbolPath" TEXT,"Symbol" TEXT,"FootprintPath" TEXT,"Footprint" TEXT,"AlternatePath" TEXT,"Alternate" TEXT,"Stock" INTEGER,"Unmapped" TEXT) STRICT;
        INSERT INTO P2 SELECT * FROM Parts; DROP TABLE Parts; ALTER TABLE P2 RENAME TO Parts;
        """)
    let backend = try SQLiteCatalogBackend(url: url)
    let seven = try #require(try await cells(backend, 7))
    let wrongCase = setting(seven, 0, .text("dup"))
    #expect(await refusal { _ = try await backend.commit([update(7, wrongCase, setting(seven, 1, .text("X")))], metadata: [:]) }?.contains("changed since it was read") == true)
    let change = update(7, seven, setting(seven, 1, .text("X")))
    #expect(try await backend.commit([change], metadata: [:]) == [change])
}
