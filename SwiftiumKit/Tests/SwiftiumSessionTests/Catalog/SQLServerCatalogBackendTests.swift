import Foundation
import Testing
@testable import SwiftiumSession
import SwiftiumModel
import SwiftiumSQL
import SwiftiumTestSupport

/// The fake server answers by statement shape and never evaluates SQL: these tests check the statements sent and the decoding.
@Suite struct SQLServerCatalogBackendTests {
    let partA: [CatalogCell] = [.text("A"), .text("10.25"), .text("part.SchLib"), .text("Symbol"), .integer(3)]
    let parts = CatalogRowRequest(schema: "dbo", table: "Parts", limit: 50)
    func connect(_ server: CatalogTDSServer) async throws -> (SQLServerCatalogBackend, ComponentCatalog, DatabaseConnectionStatus, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-backend-" + UUID().uuidString)
        let url = try server.makeDbLib(in: root)
        let (backend, catalog, _, status) = try await SQLServerCatalogBackend.connect(url, options: .init(encryption: .allowUnencrypted))
        return (backend, catalog, status, root)
    }

    /// A live session on `server`; `extrasKey` maps that Extras column as the table's DbLib key.
    func live(_ server: CatalogTDSServer, extrasKey: String? = nil) async throws -> (session: CatalogSession, backend: SQLServerCatalogBackend, root: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-backend-" + UUID().uuidString)
        let url = try server.makeDbLib(in: root), options = DatabaseConnectionOptions(encryption: .allowUnencrypted)
        if let extrasKey {
            let handle = try FileHandle(forWritingTo: url); try handle.seekToEnd()
            try handle.write(contentsOf: Data("[FieldMap5]\nOptions=FieldName=Extras.\(extrasKey)|TableNameOnly=Extras|FieldNameOnly=\(extrasKey)|FieldType=0|ParameterName=\(extrasKey)|\n".utf8)); try handle.close()
        }
        let connected = try await SQLServerCatalogBackend.connect(url, options: options)
        return (CatalogSession(url: url, backend: connected.backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options), connected.backend, root)
    }

    /// Two edits of one row in one apply fold into one change (the second continues the first); a second edit not starting
    /// from the first one's result refuses before anything is sent; edits folded back to the row as read write nothing. An interrupted
    /// commit the server saved goes on the undo stack and publishes a new version. A DATE column refuses text that is not yyyy-mm-dd
    /// before the server sees it.
    @Test func editsOfOneRowFoldAndASavedInterruptionIsHistory() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (session, backend, root) = try await live(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let row = try await session.page("", table: "Parts").rows[0].record
        var once = partA; once[1] = .text("1.50")
        var twice = once; twice[4] = .integer(4)
        try await session.apply([.edit(key: row.key, prior: partA, cells: once), .edit(key: row.key, prior: once, cells: twice)])
        #expect(server.writes.count == 1 && server.writes[0].contains("SET [Value] = N'1.50', [Stock] = 4 FROM"))
        await #expect(throws: CommandError.self) { try await session.apply([.edit(key: row.key, prior: twice, cells: once), .edit(key: row.key, prior: partA, cells: twice)]) }
        try await session.apply([.edit(key: row.key, prior: twice, cells: once), .edit(key: row.key, prior: once, cells: twice)])
        let folded = await session.state()
        #expect(server.writes.count == 1 && folded.undoCount == 1)
        var prior = partA; prior[1] = .text("9.99")
        let before = await session.summary().snapshot
        server.dropNext()
        await #expect(throws: SQLServerCatalogError.commitInterrupted(saved: true)) { try await session.apply([.edit(key: row.key, prior: prior, cells: partA)]) }
        let state = await session.state()
        #expect(state.undoCount == 2 && state.summary.snapshot.version != before.version && server.writes.count == 2)
        try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle Checked")])
        await #expect(throws: CommandError.invalidArgument("Lifecycle Checked: expected a date as yyyy-mm-dd")) {
            try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: partA + [.null], after: partA + [.text("soon")])], metadata: [:])
        }
        #expect(server.writes.count == 2)
    }

    /// DF-948, DF-949: a computed DbLib key comes back the same, so undo of a delete is not refused; when the table's identity is not
    /// the key, the undo's result says the row has a new identity value (the CLI prints it, the app's status line shows it); redo of
    /// an undone add is refused when the identity is the key.
    @Test func identityNoticeAndComputedKeyEdges() async throws {
        let server = try await CatalogTDSServer.start(readOnlyColumns: true); defer { server.close() }
        let (session, backend, root) = try await live(server, extrasKey: "Total"); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        #expect(!backend.generatesKey(schema: "dbo", table: "Extras") && backend.identityColumn(schema: "dbo", table: "Extras") == "ID" && backend.identityColumn(schema: "dbo", table: "Parts") == nil)
        let extra = try await backend.rows(.init(schema: "dbo", table: "Extras", limit: 10)).rows[0]
        try await session.apply([.delete(key: extra.key, prior: extra.cells)])
        let undone = try await session.undo()
        #expect(undone.notice == "The re-inserted record has a new Extras.ID value" && server.writes.count == 2 && server.writes[1].contains("INSERT INTO [dbo].[Extras]"))
        #expect(try await session.redo().notice == nil)
        let part = try await backend.rows(parts).rows[0]
        try await session.apply([.delete(key: part.key, prior: part.cells)])
        #expect(try await session.undo().notice == nil)
        let keyed = try await CatalogTDSServer.start(readOnlyColumns: true); defer { keyed.close() }
        let (other, otherBackend, otherRoot) = try await live(keyed, extrasKey: "ID"); defer { try? FileManager.default.removeItem(at: otherRoot) }
        defer { Task { await otherBackend.close() } }
        try await other.apply([.add(schema: "dbo", table: "Extras", cells: [.integer(0), .text("new"), .integer(0), .text("0")])])
        try await other.undo()
        do { try await other.redo(); Issue.record("redid an identity-key add") }
        catch let CommandError.refused(reason) { #expect(reason.hasPrefix("Redo would re-insert the added Extras record")) }
        let state = await other.state()
        #expect((state.undoCount, state.redoCount) == (0, 1) && keyed.writes.count == 2)
    }

    /// 229 (no permission on the object) and 1088 (ALTER TABLE without the permission) both surface as `.permission`.
    @Test func permissionErrorsMapToPermission() {
        for number in [229, 1088] { #expect(SQLServerCatalogBackend.mapped(SQLServerError.server(number: number, message: "m")) as? SQLServerCatalogError == .permission("m")) }
        #expect(SQLServerCatalogBackend.mapped(SQLServerError.server(number: 50000, message: "m")) is SQLServerError)
    }

    @Test func connectIsDiscoveryPlusOneCountAndWritesNothing() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, catalog, status, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        #expect(server.queries.count == 2 && backend.statementCount == 2 && server.logins == 1)
        #expect(server.queries[0].contains("COLUMNPROPERTY") && server.queries[0].contains("N'Parts'") && server.queries[0].contains("N'Extras'") && !server.queries[0].contains("Disabled"))
        #expect(server.queries[1] == "SELECT 0, COUNT_BIG(*) FROM [dbo].[Parts] AS [r] UNION ALL SELECT 1, COUNT_BIG(*) FROM [dbo].[Extras] AS [r]")
        guard case let .connected(_, database, _, tables, rows, encrypted) = status else { Issue.record("not connected"); return }
        #expect(database == "parts" && tables == 2 && rows == 3 && !encrypted)
        #expect(catalog.tables.map(\.name) == ["Parts", "Extras"] && catalog.metadata["live_source"] == nil)
        #expect(catalog.tables[0].columns[0].codepage == 65001 && catalog.tables[0].columns[2].codepage == 1252 && catalog.tables[0].columns[4].type == "int"
                && catalog.tables[0].columns.dropFirst().map(\.sourceType) == ["decimal", "varchar", "nvarchar", "int"])
        // The backend has no disk path: the DbLib folder holds only the DbLib (the cache path is gone with the offline cache).
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["SQL.DbLib"])
        #expect(try await backend.schema().counts == [2, 1] && server.queries.count == 3)
    }

    /// A keyed page is two statements: the rows, then one table-wide count of its keys that the session's inspections reuse.
    @Test func aPageIsTwoStatementsAndHandlesAreStable() async throws {
        let server = try await CatalogTDSServer.start(extrasRows: 2); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let page = try await backend.rows(parts)
        let bin2 = " COLLATE Latin1_General_100_BIN2"
        #expect(server.queries.count == 4 && server.queries[2] == "SELECT [r].[MPN], [r].[Value], [r].[SymbolPath], [r].[Symbol], [r].[Stock], COUNT_BIG(*) OVER () FROM [dbo].[Parts] AS [r]"
            + " ORDER BY [r].[MPN]\(bin2) ASC, [r].[Value] ASC, [r].[SymbolPath]\(bin2) ASC, [r].[Symbol]\(bin2) ASC, [r].[Stock] ASC OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY")
        // Plan C3: the table's repeated keys, table-wide, no IN list of the page's keys; keys absent count 1.
        #expect(server.queries[3] == "SELECT * FROM (SELECT TOP (1000000) 0 AS [o], CAST([r].[MPN] AS NVARCHAR(4000))\(bin2) AS [v1], COUNT_BIG(*) AS [n] FROM [dbo].[Parts] AS [r]"
            + " GROUP BY CAST([r].[MPN] AS NVARCHAR(4000))\(bin2) HAVING COUNT_BIG(*) > 1) AS [g0]")
        #expect(page.total == 2 && page.rows.map(\.cells) == [partA, [.text("B"), .null, .text("part.SchLib"), .text("Symbol"), .null]] && page.duplicateKeyCounts == [:])
        let again = try await backend.rows(.init(schema: "dbo", table: "Parts", order: .init(column: "Value", descending: true), offset: 50, limit: 10))
        #expect(again.rows.map(\.key.row) == page.rows.map(\.key.row) && Set(page.rows.map(\.key.row)).count == 2)
        #expect(server.queries[4].contains("ORDER BY [r].[Value] DESC, [r].[MPN]\(bin2) ASC, [r].[SymbolPath]") && server.queries[4].contains("OFFSET 50 ROWS FETCH NEXT 10 ROWS ONLY"))
        let one = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([page.rows[0].key.row]), limit: 10))
        #expect(server.queries.count == 7 && server.queries[6].contains("WHERE (CAST([r].[MPN] AS NVARCHAR(4000))\(bin2) = N'A') ORDER BY") && one.duplicateKeyCounts == nil)
        // Keyless identical rows: distinct handles, the same ones on the next read.
        let extras = CatalogRowRequest(schema: "dbo", table: "Extras", limit: 10)
        let first = try await backend.rows(extras).rows.map(\.key.row), second = try await backend.rows(extras).rows.map(\.key.row)
        #expect(first.count == 2 && Set(first).count == 2 && first == second)
        await #expect(throws: CatalogError.self) { try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .text("a\0", .binary, columns: []), limit: 10)) }
        _ = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .text("10", .unicodeFolded, columns: []), limit: 10))
        let search = server.queries[server.queries.count - 2]
        #expect(search.contains("[r].[MPN] AS NVARCHAR(MAX)) COLLATE Latin1_General_100_CI_AI LIKE N'%10%'") && !search.contains("[r].[Value] AS NVARCHAR(MAX)"))
        // DF-1217: a merged column's order is the first non-empty field of its group (text columns only), on every statement of the page.
        _ = try await backend.rows(.init(schema: "dbo", table: "Parts", order: .init(column: "MPN", descending: true, alternates: ["SymbolPath", "Stock"]), limit: 10))
        #expect(server.queries[server.queries.count - 2].contains("ORDER BY COALESCE(NULLIF([r].[MPN], N'')\(bin2), NULLIF([r].[SymbolPath], N'')\(bin2)) DESC, [r].[Value] ASC"))
        // A load hands the keys it read once (`duplicateKeys`, one statement) to each chunk: no count statement of its own.
        let sent = server.queries.count
        #expect(try await backend.duplicateKeys(schema: "dbo", table: "Parts") == [:] && server.queries.count == sent + 1)
        _ = try await backend.rows(.init(schema: "dbo", table: "Parts", limit: 50, duplicateKeys: [:]))
        #expect(server.queries.count == sent + 2 && !server.queries[sent + 1].contains("COUNT_BIG(*) AS [n]"))
    }

    /// A key the table holds twice gets image handles on every page, so the two rows never share one; the page carries the
    /// counts. An insert beside an identical row binds the newest match of the read-back, not the oldest.
    @Test func aRepeatedKeyAcrossPagesNeverSharesAHandleAndAnInsertBindsTheNewestTwin() async throws {
        let server = try await CatalogTDSServer.start(partKeys: ("A", "A"), readOnlyColumns: true, extrasRows: 2); defer { server.close() }
        server.honourPaging()
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let first = try await backend.rows(.init(schema: "dbo", table: "Parts", limit: 1)), second = try await backend.rows(.init(schema: "dbo", table: "Parts", offset: 1, limit: 1))
        #expect(first.rows.count == 1 && second.rows.count == 1 && first.total == 2 && first.duplicateKeyCounts == [.text("A"): 2])
        #expect(first.rows[0].key != second.rows[0].key && first.rows[0].cells[1] == .text("10.25") && second.rows[0].cells[1] == .null)
        for row in first.rows + second.rows {
            let one = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([row.key.row]), limit: 10))
            #expect(one.rows.map(\.key) == [row.key] && one.rows.map(\.cells) == [row.cells])
        }
        let insert = CatalogRowChange(schema: "dbo", table: "Extras", row: nil, before: nil, after: [.integer(0), .text("unmapped table"), .integer(0), .text("0")])
        let committed = try await backend.commit([insert], metadata: [:])
        #expect(committed.count == 1 && committed[0].after?[0] == .integer(8))
    }

    /// A float (or date, GUID, money) column and a text over 4,000 units are in the prior image as their own type, not as a BIN2
    /// text key; the exact columns keep the BIN2 form.
    @Test func typedColumnsAreInThePriorImage() async throws {
        let server = try await CatalogTDSServer.start(keyType: "float"); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let row = try await backend.rows(parts).rows[0]
        var after = partA; after[1] = .text("1.50")
        _ = try await backend.commit([.init(schema: "dbo", table: "Parts", row: row.key.row, before: partA, after: after)], metadata: [:])
        #expect(server.writes.count == 1 && server.writes[0].contains("WHERE ([r].[MPN] = CAST(N'A' AS FLOAT) AND CAST([r].[Value] AS NVARCHAR(4000)) COLLATE Latin1_General_100_BIN2 = N'10.25' AND "))
        var long = partA; long[3] = .text(String(repeating: "s", count: 4001))
        _ = try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: long, after: partA)], metadata: [:])
        #expect(server.writes[1].contains("AND CAST([r].[Symbol] AS NVARCHAR(MAX)) COLLATE Latin1_General_100_BIN2 = N'sss"))
    }

    /// After a drop every change is re-read with typed matches (a keyless row by its typed columns: a decimal typed `1.5`
    /// matches the server's `1.50`); verdicts that disagree, or a deleted row with identical twins, leave the outcome unknown.
    @Test func aDropDuringACommitReReadsEveryChange() async throws {
        let server = try await CatalogTDSServer.start(extrasRows: 2, keyType: "float"); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        var a = partA; a[1] = .text("1.5")
        let partB: [CatalogCell] = [.text("B"), .null, .text("part.SchLib"), .text("Symbol"), .null]
        var b = partB; b[1] = .text("2")
        let start = server.queries.count
        server.dropNext()
        await #expect(throws: SQLServerCatalogError.commitInterrupted(saved: false)) {
            try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: partA, after: a), .init(schema: "dbo", table: "Parts", row: nil, before: partB, after: b)], metadata: [:])
        }
        let reads = Array(server.queries.dropFirst(start + 1))
        #expect(reads.count == 2 && reads.allSatisfy { $0.hasPrefix("SELECT [r].[MPN]") } && reads[0].contains("[r].[MPN] = CAST(N'A' AS FLOAT) AND [r].[Value] = CAST(N'1.5' AS DECIMAL(38,19)) AND ")
            && reads[1].contains("[r].[MPN] = CAST(N'B' AS FLOAT) AND [r].[Value] = CAST(N'2' AS DECIMAL(38,19))"))
        // Two identical keyless rows were read (occurrences 0 and 1): the row still showing after a delete may be the twin.
        let extras = try await backend.rows(.init(schema: "dbo", table: "Extras", limit: 10)).rows
        server.dropNext()
        await #expect(throws: SQLServerCatalogError.commitInterrupted(saved: nil)) {
            try await backend.commit([.init(schema: "dbo", table: "Extras", row: extras[0].key.row, before: extras[0].cells, after: nil)], metadata: [:])
        }
    }

    @Test func anEditIsOneCheckedBatchAndAConflictKeepsTheConnection() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let row = try await backend.rows(parts).rows[0]
        var after = partA; after[1] = .text("1.50")
        let edit = CatalogRowChange(schema: "dbo", table: "Parts", row: row.key.row, before: partA, after: after)
        let start = server.queries.count
        let editStart = ContinuousClock.now
        let committed = try await backend.commit([edit], metadata: [:])
        PerfBaseline.check("catalog-edit", .interactive, ContinuousClock.now - editStart, ["catalog.transactions": server.writes.count, "catalog.statements": server.queries.count - start])
        #expect(server.writes.count == 1 && server.queries.count == start + 2 && committed.map(\.row) == [row.key.row])
        let key = { (name: String, value: String) in "CAST([r].[\(name)] AS NVARCHAR(4000)) COLLATE Latin1_General_100_BIN2 = N'\(value)'" }
        #expect(server.writes[0].contains("UPDATE TOP (1) [r] SET [Value] = N'1.50' FROM [dbo].[Parts] AS [r] WHERE (\(key("MPN", "A")) AND \(key("Value", "10.25")) AND "))
        #expect(server.writes[0].contains(key("Stock", "3")) && server.writes[0].contains("IF @@ROWCOUNT <> 1"))
        server.conflictNext(change: 0)
        await #expect(throws: CommandError.self) { try await backend.commit([edit], metadata: [:]) }
        #expect(try await backend.rows(parts).rows.count == 2 && server.logins == 1 && server.writes.count == 2)
        await #expect(throws: CommandError.self) { try await backend.commit([edit], metadata: ["tables": Data()]) }
        #expect(server.writes.count == 2)
    }

    @Test func identityComputedAndRowversionAreNeverWritten() async throws {
        let server = try await CatalogTDSServer.start(readOnlyColumns: true); defer { server.close() }
        let (backend, catalog, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        #expect(catalog.tables[1].columns.map(\.name) == ["ID", "Title", "Total", "Version"])
        let page = try await backend.rows(.init(schema: "dbo", table: "Extras", limit: 10))
        #expect(server.queries.last!.hasPrefix("SELECT [r].[ID], [r].[Title], [r].[Total], CAST([r].[Version] AS BIGINT), COUNT_BIG(*) OVER () FROM [dbo].[Extras]"))
        let before = page.rows[0].cells
        #expect(before == [.integer(7), .text("unmapped table"), .integer(9), .text("1234")])
        let update = CatalogRowChange(schema: "dbo", table: "Extras", row: page.rows[0].key.row, before: before, after: [.integer(8), .text("renamed"), .integer(1), .text("1")])
        let insert = CatalogRowChange(schema: "dbo", table: "Extras", row: nil, before: nil, after: [.integer(1), .text("new"), .integer(2), .text("5")])
        let committed = try await backend.commit([update, insert], metadata: [:])
        #expect(server.writes.count == 1 && committed.count == 2 && committed.allSatisfy { $0.row != nil } && committed[1].row != committed[0].row)
        let batch = server.writes[0]
        #expect(batch.contains("UPDATE TOP (1) [r] SET [Title] = N'renamed' FROM [dbo].[Extras]") && batch.contains("CAST([r].[Version] AS BIGINT) = 1234"))
        #expect(batch.contains("INSERT INTO [dbo].[Extras] ([Title]) VALUES (N'new');"))
        #expect(!batch.contains("[ID] =") && !batch.contains("[Total] =") && !batch.contains("[Version] ="))
    }

    /// Q16 on a live session: undoing a delete re-inserts the row (new identity); when the identity is the DbLib key (Extras.ID here)
    /// the undo is refused with the reason and both stacks stay. Q17: Add column types lifecycle columns by name.
    @Test func undoOfADeleteRefusesWhenTheIdentityIsTheDbLibKeyAndAddColumnTypesByName() async throws {
        let server = try await CatalogTDSServer.start(readOnlyColumns: true); defer { server.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-backend-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), options = DatabaseConnectionOptions(encryption: .allowUnencrypted)
        let handle = try FileHandle(forWritingTo: url); try handle.seekToEnd()
        try handle.write(contentsOf: Data("[FieldMap5]\nOptions=FieldName=Extras.ID|TableNameOnly=Extras|FieldNameOnly=ID|FieldType=0|ParameterName=ID|\n".utf8)); try handle.close()
        let connected = try await SQLServerCatalogBackend.connect(url, options: options)
        defer { Task { await connected.backend.close() } }
        #expect(connected.backend.generatesKey(schema: "dbo", table: "Extras") && !connected.backend.generatesKey(schema: "dbo", table: "Parts"))
        let session = CatalogSession(url: url, backend: connected.backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options)
        let extra = try await connected.backend.rows(.init(schema: "dbo", table: "Extras", limit: 10)).rows[0], part = try await connected.backend.rows(parts).rows[1]
        try await session.apply([.delete(key: extra.key, prior: extra.cells)])
        try await session.apply([.delete(key: part.key, prior: part.cells)])
        // The Parts key is not an identity: its undo re-inserts.
        try await session.undo()
        #expect(server.writes.count == 3 && server.writes[2].contains("INSERT INTO [dbo].[Parts]"))
        let before = await session.state()
        do { try await session.undo(); Issue.record("undid an identity-key delete") }
        catch let CommandError.refused(reason) { #expect(reason.contains("Design Item IDs would no longer match")) }
        let after = await session.state()
        #expect(server.writes.count == 3 && (before.undoCount, before.redoCount) == (1, 1) && (after.undoCount, after.redoCount) == (1, 1))
        try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle")])
        try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Lifecycle Checked")])
        try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: "Voltage")])
        let altered = server.queries.filter { $0.hasPrefix("ALTER TABLE") }
        #expect(altered == ["ALTER TABLE [dbo].[Parts] ADD [Lifecycle] NVARCHAR(32) NULL", "ALTER TABLE [dbo].[Parts] ADD [Lifecycle Checked] DATE NULL", "ALTER TABLE [dbo].[Parts] ADD [Voltage] NVARCHAR(255) NULL"])
        let state = await session.state()
        #expect(state.undoCount == 0 && state.redoCount == 0 && state.summary.tables[0].columns.suffix(3).map(\.name) == ["Lifecycle", "Lifecycle Checked", "Voltage"])
        #expect(state.summary.tables[0].columns.suffix(3).map(\.sourceType) == ["nvarchar", "date", "nvarchar"]) // what discovery reads back, so a refresh keeps the shape and the history
    }

    @Test func aDropDuringAReadReconnectsOnce() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        server.dropNext()
        #expect(try await backend.rows(parts).rows.count == 2)
        #expect(server.logins == 2 && server.queries.count == 5 && server.queries[2] == server.queries[3])
    }

    @Test func aDropDuringACommitIsNeverRetriedAndReportsTheOutcome() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        var after = partA; after[1] = .text("1.50")
        server.dropNext()
        await #expect(throws: SQLServerCatalogError.commitInterrupted(saved: false)) {
            try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: partA, after: after)], metadata: [:])
        }
        #expect(server.writes.count == 1 && server.logins == 2 && !server.queries.last!.hasPrefix("SET NOCOUNT ON"))
        // The re-read shows the after image and no longer the prior one: saved.
        var prior = partA; prior[1] = .text("9.99")
        server.dropNext()
        await #expect(throws: SQLServerCatalogError.commitInterrupted(saved: true)) {
            try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: prior, after: partA)], metadata: [:])
        }
        #expect(server.writes.count == 2 && server.logins == 3)
    }

    @Test func cancelledQueuedReadsAreNeverSent() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let start = server.queries.count, request = parts
        await backend.acquire()
        let stale = (0..<19).map { _ in Task { try await backend.rows(request) } }
        for task in stale { task.cancel() }
        let latest = Task { try await backend.rows(request) }
        let deadline = ContinuousClock.now + .seconds(10)
        while backend.queued < 20, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(backend.queued == 20)
        backend.release()
        for task in stale { await #expect(throws: CancellationError.self) { try await task.value } }
        #expect(try await latest.value.rows.count == 2)
        #expect(server.queries.count == start + 2 && server.logins == 1)
    }

    /// A read queued behind a refresh that adds a column runs with the new shape: six cells, and its keyless handle resolves (no trap).
    @Test func aReadQueuedBehindARefreshUsesTheNewShape() async throws {
        let server = try await CatalogTDSServer.start(partKeys: ("A", "A")); defer { server.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-backend-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let (backend, _, _, _) = try await SQLServerCatalogBackend.connect(url, options: .init(encryption: .allowUnencrypted))
        defer { Task { await backend.close() } }
        await backend.acquire()
        server.addNoteColumn()
        let refresh = Task { try await backend.rediscover(url) }
        let deadline = ContinuousClock.now + .seconds(10)
        while backend.queued < 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let read = Task { try await backend.rows(parts) }
        while backend.queued < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        backend.release()
        _ = try await refresh.value
        let page = try await read.value
        #expect(page.rows.count == 2 && page.rows.allSatisfy { $0.cells.count == 6 })
        let one = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([page.rows[1].key.row]), limit: 1))
        #expect(one.rows.map(\.key) == [page.rows[1].key])
    }

    /// A `.rows` request hands back the handles it asked for: a row whose key repeats, and the second of two identical keyless rows.
    @Test func rowsByHandleReturnTheRequestedHandles() async throws {
        let server = try await CatalogTDSServer.start(partKeys: ("A", "A"), extrasRows: 2); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let page = try await backend.rows(parts)
        #expect(page.rows.count == 2 && Set(page.rows.map(\.key.row)).count == 2)
        for row in page.rows {
            let one = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([row.key.row]), limit: 1))
            #expect(one.rows.map(\.key) == [row.key] && one.rows.map(\.cells) == [row.cells])
        }
        let extras = try await backend.rows(.init(schema: "dbo", table: "Extras", limit: 10)).rows
        #expect(extras.count == 2 && extras[0].key != extras[1].key)
        let second = try await backend.rows(.init(schema: "dbo", table: "Extras", predicate: .rows([extras[1].key.row]), limit: 1))
        #expect(second.rows.map(\.key) == [extras[1].key])
        let both = try await backend.rows(.init(schema: "dbo", table: "Extras", predicate: .rows([extras[1].key.row, extras[0].key.row]), limit: 10))
        #expect(both.rows.map(\.key) == extras.map(\.key))
    }

    @Test func aKeyEditKeepsTheHandleAndAFloatKeyIsKeyless() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let row = try await backend.rows(parts).rows[0]
        var after = partA; after[0] = .text("Z")
        server.renameFirstKey("Z")
        let committed = try await backend.commit([.init(schema: "dbo", table: "Parts", row: row.key.row, before: partA, after: after)], metadata: [:])
        #expect(committed.map(\.row) == [row.key.row])
        let again = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([row.key.row]), limit: 1))
        #expect(again.rows.map(\.key) == [row.key] && again.rows.first?.cells.first == .text("Z"))
        // A float key never equals its display text under BIN2: the table is keyless, handles go by the exact columns.
        let floats = try await CatalogTDSServer.start(keyType: "float"); defer { floats.close() }
        let (other, _, _, otherRoot) = try await connect(floats); defer { try? FileManager.default.removeItem(at: otherRoot) }
        defer { Task { await other.close() } }
        let page = try await other.rows(parts)
        let one = try await other.rows(.init(schema: "dbo", table: "Parts", predicate: .rows([page.rows[0].key.row]), limit: 1))
        #expect(one.rows.map(\.key) == [page.rows[0].key] && one.rows.map(\.cells) == [page.rows[0].cells])
    }

    @Test func aDeadConnectionWhoseLoginFailsSendsNoBatch() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        var after = partA; after[1] = .text("1.50")
        server.dropNext(); server.failNextLogin()
        _ = try? await backend.rows(parts)
        // The connection is gone and the next login fails: the commit is refused as a plain error, not as an interrupted save.
        server.failNextLogin()
        do { _ = try await backend.commit([.init(schema: "dbo", table: "Parts", row: nil, before: partA, after: after)], metadata: [:]); Issue.record("Committed") }
        catch { #expect(error is DatabaseConnectionError && !(error is SQLServerCatalogError)) }
        #expect(server.writes.isEmpty)
    }

    /// Place Part on a live session: the exact statements the builders send for a flat query with text and a range filter, then a
    /// grouped query with one explicit leaf page (the fake answers by shape, so only the statements are checked).
    @Test func placePartStatementsAreGolden() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-backend-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), options = DatabaseConnectionOptions(encryption: .allowUnencrypted)
        let connected = try await SQLServerCatalogBackend.connect(url, options: options)
        defer { Task { await connected.backend.close() } }
        let session = CatalogSession(url: url, backend: connected.backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options)
        let category = PartCategoryID(source: url, schema: "dbo", table: "Parts")
        // Place Part open: the probe, then the first query; the query itself never probes, so one stamp. (A load finishing while
        // the probe runs is dropped by it, so the probe goes first here: that race costs one more load, never a lost change.)
        var start = server.queries.count
        _ = await session.probeChanges()
        _ = try await session.partQuery(.init(category: category, text: "10", filters: ["Value": [.atLeast(1), .atMost(100)]]))
        let isStamp = { (q: String) in q.contains("CHECKSUM_AGG") }
        #expect(server.queries.dropFirst(start).filter(isStamp).count == 1)
        let flat = server.queries.dropFirst(start).filter { !isStamp($0) }
        start = server.queries.count
        _ = try await session.partQuery(.init(category: category, grouping: ["Symbol"], sort: .init(column: "MPN"), pages: [.init(path: ["A"], limit: 10)]))
        let grouped = Array(server.queries.dropFirst(start))
        let bin2 = " COLLATE Latin1_General_100_BIN2"
        let key = { (column: String) in "CAST([r].[\(column)] AS NVARCHAR(4000))\(bin2)" }
        let order = "[r].[MPN]\(bin2) ASC, [r].[Value] ASC, [r].[SymbolPath]\(bin2) ASC, [r].[Symbol]\(bin2) ASC, [r].[Stock] ASC"
        let fields = "[r].[MPN], [r].[Value], [r].[SymbolPath], [r].[Symbol], [r].[Stock]", select = "SELECT \(fields), COUNT_BIG(*) OVER () FROM "
        // Owner 2026-11-22: the table is read whole once (one chunk here) after its repeated keys, table-wide in one statement (the
        // backend's handles, plan C3); the text, range filter, facets and rows then run in memory. The grouped query runs no
        // statement at all.
        let repeated = "SELECT * FROM (SELECT TOP (1000000) 0 AS [o], \(key("MPN")) AS [v1], COUNT_BIG(*) AS [n] FROM [dbo].[Parts] AS [r] GROUP BY \(key("MPN")) HAVING COUNT_BIG(*) > 1) AS [g0]"
        #expect(flat.count == 2 && flat.last == select + "[dbo].[Parts] AS [r] ORDER BY \(order) OFFSET 0 ROWS FETCH NEXT 1000 ROWS ONLY")
        #expect(flat.count == 2 && flat.first == repeated)
        #expect(grouped.isEmpty)
    }

    @Test func aValueSetIsRebuiltAfterAReconnect() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let (backend, _, _, root) = try await connect(server); defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await backend.close() } }
        let set = CatalogValueSetID("placed")
        try await backend.valueSet(set, add: [.init(.text("10k"), number: 10_000), .init(.null)])
        server.dropNext()
        _ = try await backend.rows(.init(schema: "dbo", table: "Parts", predicate: .inSet(column: "Value", set: set), limit: 10))
        let sent = Array(server.queries.dropFirst(2))
        #expect(sent.count == 7 && server.logins == 2)
        #expect(sent[0].hasPrefix("CREATE TABLE [#swiftium_1]") && sent[3] == sent[0] && sent[1] == "SET NOCOUNT ON; INSERT INTO [#swiftium_1] ([value], [number]) VALUES (N'10k', 10000);" && sent[4] == sent[1])
        #expect(sent[2] == sent[5] && sent[5].contains("EXISTS (SELECT 1 FROM [#swiftium_1] AS [v]"))
    }
}
