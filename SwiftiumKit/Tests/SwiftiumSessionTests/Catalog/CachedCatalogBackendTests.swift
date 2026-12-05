import Foundation
import Synchronization
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumSQL
import SwiftiumTestSupport
import Testing

/// The session's read cache (`CachedCatalogBackend`): repeated identical reads run no backend read, every own write and Refresh drop
/// the answers, and another writer's change is found by the action probe (`data_version` on Local SQLite, the stamp statement on
/// SQL Server), per table.
@Suite struct CachedCatalogBackendTests {
    /// A live session over a stub on a fresh fixture: the stub logs every backend call.
    private func live() async throws -> (session: CatalogSession, stub: StubCatalogBackend, url: URL) {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        let (catalog, counts) = try await stub.definition()
        let session = CatalogSession(url: URL(filePath: "/stub/SQL.DbLib"), backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: .init())
        return (session, stub, url)
    }
    /// The backend reads (`rows`, `counts`, `groups`) that `body` ran; the probe is not one.
    private func reads(_ stub: StubCatalogBackend, _ body: () async throws -> Void) async throws -> [String] {
        let start = stub.calls.count
        try await body()
        return stub.calls.dropFirst(start).filter { ["rows", "counts", "groups"].contains($0) }
    }

    @Test func repeatedReadsHitAndOwnWritesAndRefreshInvalidate() async throws {
        let (session, stub, url) = try await live(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let table = await session.summary().tables[0], category = PartCategoryID(source: url, schema: table.schema, table: table.name)
        let page = { try await session.page("", schema: table.schema, table: table.name) }
        #expect(try await reads(stub) { _ = try await page() }.contains("rows"))
        // A hit runs no backend call at all, no probe either.
        let calls = stub.calls.count
        _ = try await page()
        #expect(stub.calls.count == calls)
        let row = try await page().rows[0]
        _ = try await session.inspect(row.record.key)
        #expect(try await reads(stub) { _ = try await session.inspect(row.record.key) }.isEmpty)
        _ = try await session.partQuery(.init(category: category)); _ = try await session.partCategories(source: url, text: "", filters: [:])
        #expect(try await reads(stub) { _ = try await session.partQuery(.init(category: category)) }.isEmpty)
        #expect(try await reads(stub) { _ = try await session.partCategories(source: url, text: "", filters: [:]) }.isEmpty)
        var cells = row.record.cells; cells[8] = .integer(20)
        let writes: [(String, () async throws -> Void)] = [
            ("apply", { _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells)]) }),
            ("undo", { _ = try await session.undo() }),
            ("redo", { _ = try await session.redo() }),
            // The prior image is stale: the commit refuses, and the refusal proves the cache stale too.
            ("conflict", { await #expect(throws: CommandError.self) { try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells)]) } }),
            ("addColumn", { _ = try await session.apply([.addColumn(schema: table.schema, table: table.name, name: "Checked")]) }),
            ("refresh", { try await session.refresh() }),
        ]
        for (name, write) in writes {
            _ = try await page()
            try await write()
            #expect(try await reads(stub) { _ = try await page() }.contains("rows"), "\(name)")
        }
        #expect(try await page().rows[0].record.cells[8] == .integer(20))
    }

    /// Another connection's commit moves `data_version`: a hit still serves the cache, with no probe statement; the next action
    /// probe drops the table's answers and moves its revision (the version stays), so the next read is fresh.
    @Test func anExternalSQLiteCommitIsSeenAtTheNextActionProbe() async throws {
        let (session, stub, url) = try await live(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let table = await session.summary().tables[0], key = CatalogTableKey(schema: table.schema, table: table.name)
        let page = { try await session.page("", schema: table.schema, table: table.name) }
        #expect(!(await session.probeChanges([key])))
        _ = try await page()
        let before = await session.state(), calls = stub.calls.count
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 77")
        #expect(try await page().rows.allSatisfy { $0.record.cells[8] != .integer(77) } && stub.calls.count == calls)
        #expect(await session.probeChanges([key]) && stub.calls.dropFirst(calls) == ["changeStamp"])
        let after = await session.state()
        #expect(after.summary.snapshot == before.summary.snapshot && after.tableRevisions == [before.tableRevisions[0] + 1])
        let fresh = try await page()
        #expect(!fresh.rows.isEmpty && fresh.rows.allSatisfy { $0.record.cells[8] == .integer(77) })
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 78")
        let changed = await session.probeChanges(), again = await session.probeChanges()
        #expect(changed && !again)
    }

    /// Place Part's rows are built once per table snapshot (plan A2): an external change the probe finds, an own write and a Refresh
    /// each make the next query read the new rows, never the old snapshot's.
    @Test func placePartRowsFollowEveryNewSnapshot() async throws {
        let (session, _, url) = try await live(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let table = await session.summary().tables[0], key = CatalogTableKey(schema: table.schema, table: table.name)
        let category = PartCategoryID(source: url, schema: table.schema, table: table.name)
        let stocks = { Set(try await session.partQuery(.init(category: category)).tree.rows.map { $0.cells["Stock"] ?? .null }) }
        #expect(!(await session.probeChanges([key])))
        #expect(try await stocks() != [.integer(77)])
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 77")
        #expect(try await stocks() != [.integer(77)])
        #expect(await session.probeChanges([key]))
        #expect(try await stocks() == [.integer(77)])
        let record = try await session.inspect(try #require(try await session.partQuery(.init(category: category)).tree.rows.first?.record)).record
        var cells = record.cells; cells[8] = .integer(20)
        _ = try await session.apply([.edit(key: record.key, prior: record.cells, cells: cells)])
        #expect(try await stocks() == [.integer(77), .integer(20)])
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 78")
        try await session.refresh()
        #expect(try await stocks() == [.integer(78)])
    }

    /// PB1 review: an own commit leaves the stamps unknown, so another writer's change after it is found by the next action probe
    /// (a SQL Server stamp moves with our write too: the probe cannot tell them apart, so it reports the table once more); the
    /// same for a table read before its first stamp. The page then reads the new rows.
    @Test func anExternalChangeAfterAnOwnCommitOrBeforeTheFirstStampIsSeen() async throws {
        let (session, _, url) = try await live(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let table = await session.summary().tables[0], key = CatalogTableKey(schema: table.schema, table: table.name)
        let page = { try await session.page("", schema: table.schema, table: table.name) }
        _ = try await page()
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 70")
        #expect(await session.probeChanges([key]))
        #expect(try await page().rows.allSatisfy { $0.record.cells[8] == .integer(70) })
        #expect(!(await session.probeChanges([key])))
        let fresh = try await page().rows[0]
        var cells = fresh.record.cells; cells[8] = .integer(20)
        _ = try await session.apply([.edit(key: fresh.record.key, prior: fresh.record.cells, cells: cells)])
        _ = try await page()
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 71")
        let before = await session.state()
        #expect(await session.probeChanges([key]))
        #expect(await session.state().tableRevisions == [before.tableRevisions[0] + 1])
        #expect(try await page().rows.allSatisfy { $0.record.cells[8] == .integer(71) })
        #expect(!(await session.probeChanges([key])))
    }

    /// The app becoming active right after a read still sees a DbLib edited in Altium (no time window).
    @Test func theActivationProbeOnSQLiteHasNoWindow() async throws {
        let (session, _, url) = try await live(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let table = await session.summary().tables[0]
        #expect(!(await session.probeChanges(throttled: true)))
        _ = try await session.page("", schema: table.schema, table: table.name)
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 79")
        #expect(await session.probeChanges(throttled: true))
    }

    /// A hit is served at once, with no probe; `probe` finds a change and only a reload reads again; counts and distinct values come
    /// from the snapshot. A failed load is never kept.
    @Test func hitsRunNoProbeErrorsAndUncachedCalls() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cached = CachedCatalogBackend(stub), request = CatalogRowRequest(schema: "dbo", table: "Parts", limit: 50), parts = CatalogTableKey(schema: "dbo", table: "Parts")
        #expect(try await cached.probe([parts]).isEmpty)
        _ = try await cached.rows(request)
        let start = stub.calls.count
        _ = try await cached.rows(request)
        try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock = 5")
        // Until the next action probe the hit is served as cached (the documented staleness), without a probe.
        let stale = try await cached.rows(request).rows.first?.cells[8]
        #expect(stale != .integer(5) && stub.calls.count == start)
        let generation = cached.generation(schema: "dbo", table: "Parts")
        #expect(try await cached.probe([parts]) == [parts] && cached.generation(schema: "dbo", table: "Parts") == generation + 1)
        #expect(try await cached.rows(request).rows.first?.cells[8] == .integer(5))
        let total = try await cached.counts([.init(schema: "dbo", table: "Parts")])
        _ = try await cached.distinct(schema: "dbo", table: "Parts", column: "MPN", notIn: nil, limit: 10)
        #expect(stub.calls.dropFirst(start) == ["changeStamp", "rows"])
        let fresh = CachedCatalogBackend(stub)
        // A known stamp: the load reads no stamp first, so the failure hits its rows.
        _ = try await fresh.probe([parts])
        stub.failNext(CatalogError.invalid("boom"))
        await #expect(throws: CatalogError.self) { try await fresh.counts([.init(schema: "dbo", table: "Parts")]) }
        let again = stub.calls.count
        #expect(try await fresh.counts([.init(schema: "dbo", table: "Parts")]) == total && stub.calls.dropFirst(again) == ["rows"])
    }

    /// A probe that finds one table changed drops that table's answers only (and an answer over both tables); the other table's
    /// answers stay and its generation does not move.
    @Test func aChangedTableDropsOnlyItsAnswers() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let backend = GatedStampBackend(stub), cached = CachedCatalogBackend(backend)
        let a = CatalogTableKey(schema: "dbo", table: "A"), b = CatalogTableKey(schema: "dbo", table: "B")
        #expect(try await cached.probe([a, b]).isEmpty)
        let onA = [CatalogCountRequest(schema: "dbo", table: "A")], onB = [CatalogCountRequest(schema: "dbo", table: "B")], both = onA + onB
        for request in [onA, onB, both] { _ = try await cached.counts(request) }
        let stored = stub.calls.count
        for request in [onA, onB, both] { _ = try await cached.counts(request) }
        let hits = stub.calls.count == stored, generationB = cached.generation(schema: "dbo", table: "B")
        backend.state.withLock { $0.tables["A", default: 0] += 1 }
        #expect(try await cached.probe([a, b]) == [a])
        let start = stub.calls.count
        _ = try await cached.counts(onB)
        #expect(hits && stub.calls.count == start && cached.generation(schema: "dbo", table: "B") == generationB)
        // A is read again (its snapshot), once for both requests.
        _ = try await cached.counts(onA); _ = try await cached.counts(both)
        #expect(stub.calls.dropFirst(start) == ["rows"])
    }

    /// Another writer adds a row with a new value between two identical range queries: the cached answer shows until the next
    /// action probe, which bumps the table's generation, so the next query tops up its set and finds the row; the next (cached) too.
    @Test func aRangeFilterSeesAnotherWritersNewValue() async throws {
        let url = try CatalogFixture.makePartQuery(directory: Corpus.package.appending(path: ".build/n3-fixtures/" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let session = try await CatalogSession.open(url)
        let query = PartQuery(category: .init(source: url, schema: "dbo", table: "Parts"), filters: ["Value": [.atLeast(1000)]])
        let keys = { Set(try await session.partQuery(query).tree.rows.map(\.key)) }
        #expect(!(await session.probeChanges()))
        #expect(try await !keys().contains("NEW"))
        // The second identical query skips its top-up: the set is current.
        #expect(try await !keys().contains("NEW"))
        try CatalogFixture.execute(url, sql: "INSERT INTO Parts(MPN, Value) VALUES ('NEW', '999k')")
        #expect(try await !keys().contains("NEW"))
        #expect(await session.probeChanges())
        #expect(try await keys().contains("NEW"))
        #expect(try await keys().contains("NEW"))
    }

    /// A lost connection keeps the snapshot, a server error drops the probed tables. Value sets live in memory and drop nothing.
    @Test func failedProbesAndValueSets() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cached = CachedCatalogBackend(stub), request = CatalogRowRequest(schema: "dbo", table: "Parts", limit: 50), parts = CatalogTableKey(schema: "dbo", table: "Parts")
        let generation = { cached.generation(schema: "dbo", table: "Parts") }
        _ = try await cached.rows(request)
        let before = generation()
        stub.failNext(SQLServerError.transport)
        await #expect(throws: SQLServerError.self) { try await cached.probe([parts]) }
        let start = stub.calls.count
        _ = try await cached.rows(request)
        #expect(generation() == before && stub.calls.count == start)
        stub.failNext(SQLServerError.server(number: 8184, message: "checksum"))
        await #expect(throws: SQLServerError.self) { try await cached.probe([parts]) }
        #expect(generation() == before + 1)
        _ = try await cached.rows(request)
        #expect(stub.calls.dropFirst(start) == ["changeStamp", "rows"])
        let set = CatalogValueSetID("test")
        try await cached.valueSet(set, add: [])
        #expect(generation() == before + 1)
        try await cached.valueSet(set, add: [.init(.text("1k"), number: 1000)])
        #expect(generation() == before + 1)
    }

    /// A probe in flight while this session commits (a SQL Server stamp moves with our own write): it reports nothing and its stamp is
    /// not kept; the write left the stamp unknown, so the next probe reports the table once (it cannot tell our write from another's).
    @Test func aProbeRacingAnOwnCommitIsDiscarded() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let backend = GatedStampBackend(stub), cached = CachedCatalogBackend(backend), parts = [CatalogTableKey(schema: "dbo", table: "Parts")]
        #expect(try await cached.probe(parts).isEmpty)
        backend.state.withLock { $0.hold = true }
        let racing = Task { try await cached.probe(parts) }
        let deadline = ContinuousClock.now + .seconds(10)
        while backend.state.withLock({ $0.gate == nil }), ContinuousClock.now < deadline { await Task.yield() }
        _ = try await cached.commit([], metadata: [:])
        backend.state.withLock { $0.gate?.resume(); $0.gate = nil; $0.hold = false }
        #expect(try await racing.value.isEmpty)
        #expect(try await cached.probe(parts) == Set(parts))
        #expect(try await cached.probe(parts).isEmpty)
    }

    /// Local SQLite: `data_version` ignores this connection's own commits, so an own write leaves the stamps known and the next probe finds nothing.
    @Test func anOwnWriteKeepsSQLiteStampsKnown() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cached = CachedCatalogBackend(stub), parts = [CatalogTableKey(schema: "dbo", table: "Parts")]
        #expect(try await cached.probe(parts).isEmpty)
        _ = try await cached.commit([], metadata: [:])
        #expect(try await cached.probe(parts).isEmpty)
    }

    /// An idle probe (the app becoming active) starting while another probe runs skips; a plain one still probes.
    @Test func anIdleProbeSkipsWhileAnotherRuns() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let backend = GatedStampBackend(stub), cached = CachedCatalogBackend(backend), parts = [CatalogTableKey(schema: "dbo", table: "Parts")]
        backend.state.withLock { $0.hold = true }
        let first = Task { try await cached.probe(parts) }
        let deadline = ContinuousClock.now + .seconds(10)
        while backend.state.withLock({ $0.gate == nil }), ContinuousClock.now < deadline { await Task.yield() }
        let start = stub.calls.count
        #expect(try await cached.probe(parts, idle: true).isEmpty)
        #expect(stub.calls.count == start)
        backend.state.withLock { $0.gate?.resume(); $0.gate = nil; $0.hold = false }
        _ = try await first.value
    }

    /// SQL Server: Place Part probes every enabled table in one statement, the Records page its table only; a repeated Place Part
    /// refresh is 0 statements (`part-query-refresh-cached`). Another writer's change to Parts: probing Extras alone finds nothing
    /// and publishes nothing; probing both drops Parts' answers only and moves Parts' revision only (a Records page on Extras does
    /// not query again, Place Part does: it follows every revision); the version stays.
    @Test func sqlServerProbeAndCachedPartQuery() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), options = DatabaseConnectionOptions(encryption: .allowUnencrypted)
        let connected = try await SQLServerCatalogBackend.connect(url, options: options)
        defer { Task { await connected.backend.close() } }
        let session = CatalogSession(url: url, backend: connected.backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options)
        let extras = CatalogTableKey(schema: "dbo", table: "Extras")
        // Place Part open: the first stamps, one statement for both tables.
        #expect(!(await session.probeChanges()))
        #expect(server.queries.last == "SELECT 0, COUNT_BIG(*), CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT) FROM [dbo].[Parts] AS [r] UNION ALL "
            + "SELECT 1, COUNT_BIG(*), CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT) FROM [dbo].[Extras] AS [r]")
        let query = PartQuery(category: .init(source: url, schema: "dbo", table: "Parts"))
        _ = try await session.partQuery(query)
        _ = try await session.page("", schema: "dbo", table: "Extras")
        let before = server.queries.count, start = ContinuousClock.now
        _ = try await session.partQuery(query)
        PerfBaseline.check("part-query-refresh-cached", .interactive, ContinuousClock.now - start, ["catalog.statements": server.queries.count - before])
        #expect(server.queries.count == before)
        let state = await session.state(), updates = await session.publications()
        server.changeTable("Parts")
        // The Records page on Extras: its table only.
        #expect(!(await session.probeChanges([extras])))
        #expect(server.queries.last == "SELECT 0, COUNT_BIG(*), CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT) FROM [dbo].[Extras] AS [r]")
        #expect(await session.probeChanges() && server.queries.count == before + 2)
        var published: CatalogState?
        for await update in updates { published = update; break }
        #expect(published?.tableRevisions == [state.tableRevisions[0] + 1, state.tableRevisions[1]])
        #expect(published?.summary.snapshot == state.summary.snapshot)
        // Extras' answers stay; Parts' are gone: the same Place Part refresh reads again.
        _ = try await session.page("", schema: "dbo", table: "Extras")
        #expect(server.queries.count == before + 2)
        _ = try await session.partQuery(query)
        #expect(server.queries.count > before + 2)
    }

    /// An own write on a SQL Server-like backend (its stamp moves with our commit): the next read loads the table once, with a stamp
    /// read first, so the next probe finds nothing and the read after it is a hit (one reload per own edit, not two).
    @Test func anOwnWriteCostsOneReload() async throws {
        let url = try CatalogFixture.make(), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let backend = GatedStampBackend(stub), cached = CachedCatalogBackend(backend), parts = [CatalogTableKey(schema: "dbo", table: "Parts")]
        let request = CatalogRowRequest(schema: "dbo", table: "Parts", limit: 50)
        // A table loaded before its first probe keeps the stamp read with it: the probe is silent and drops nothing.
        _ = try await cached.rows(request)
        #expect(try await cached.probe(parts).isEmpty)
        let start = stub.calls.count
        // The backend ignores the change; it only moves the stamp, as SQL Server's own commit does.
        _ = try await cached.commit([.init(schema: "dbo", table: "Parts", row: nil, before: nil, after: nil)], metadata: [:])
        _ = try await cached.rows(request)
        #expect(try await cached.probe(parts).isEmpty)
        _ = try await cached.rows(request)
        #expect(stub.calls.dropFirst(start).filter { $0 == "rows" }.count == 1)
    }

    /// SQL Server delivers decimal, money, float and bigint as text: they sort by value (not "10" before "9"), and its CI_AI collation
    /// folds accents and Unicode case; Local SQLite folds ASCII only. Groups past their limit are the first by value.
    @Test func sqlServerNumbersSortByValueAndFoldingFollowsTheBase() async throws {
        let url = try CatalogFixture.make(extraRows: 20), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let typed = CachedCatalogBackend(TextStockBackend(stub)), plain = CachedCatalogBackend(stub)
        let byStock = CatalogRowRequest(schema: "dbo", table: "Parts", order: .init(column: "Stock", descending: false, folded: true), limit: 100)
        let stocks = try await typed.rows(byStock).rows.map { $0.cells[8] }
        #expect(stocks.first == .null && stocks.dropFirst().map { Int($0.text ?? "") ?? -1 } == [0, 4] + Array(16...35))
        let cafe = CatalogRowRequest(schema: "dbo", table: "Parts", predicate: .text("CAFE", .unicodeFolded, columns: []), limit: 10)
        let folded = (try await typed.rows(cafe).total, try await plain.rows(cafe).total)
        #expect(folded.0 == 1 && folded.1 == 0)
        let groups = try await plain.groups([.init(schema: "dbo", table: "Parts", columns: ["Stock"], limit: 3)])
        #expect(groups.first?.map(\.values) == [[.null], [.integer(0)], [.integer(4)]])
        // The SQL Server backend declares its typed columns: the test server's Parts.Value is a decimal.
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = FileManager.default.temporaryDirectory.appending(path: "sql-types-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let connected = try await SQLServerCatalogBackend.connect(try server.makeDbLib(in: root), options: DatabaseConnectionOptions(encryption: .allowUnencrypted))
        defer { Task { await connected.backend.close() } }
        #expect(connected.backend.numericColumns(schema: "dbo", table: "Parts") == ["Value"] && connected.backend.foldsUnicode)
    }

    /// Owner 2026-11-22: a table of about 10,000 rows is read once; the Records search and sort and a Place Part filter then run in
    /// memory from its snapshot, with no backend call, and fast (a generous Debug bound).
    @Test func searchSortAndFilterOnTenThousandRowsRunInMemory() async throws {
        let url = try CatalogFixture.make(extraRows: 10_000), stub = try StubCatalogBackend(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (catalog, counts) = try await stub.definition()
        let session = CatalogSession(url: URL(filePath: "/stub/SQL.DbLib"), backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: .init())
        let table = await session.summary().tables[0], category = PartCategoryID(source: url, schema: table.schema, table: table.name)
        var start = ContinuousClock.now
        let all = try await session.page("", schema: table.schema, table: table.name, mode: .unicodeFolded, limit: .max)
        print("catalog.snapshot.load: \(start.duration(to: .now)) (\(all.total) rows)")
        #expect(all.total >= 10_000 && all.shown == all.total && all.nextOffset == nil)
        let calls = stub.calls.count, statements = stub.statementCount
        start = ContinuousClock.now
        let found = try await session.page("part-99", schema: table.schema, table: table.name, mode: .unicodeFolded, limit: .max)
        let search = start.duration(to: .now); start = .now
        let sorted = try await session.page("", schema: table.schema, table: table.name, mode: .unicodeFolded,
                                            sort: .init(column: "Stock", direction: .descending, mode: .unicodeFolded), limit: .max)
        let sort = start.duration(to: .now); start = .now
        let filtered = try await session.partQuery(.init(category: category, text: "PART-99", filters: ["Stock": [.atLeast(5000)]]))
        let filter = start.duration(to: .now)
        print("catalog.memory: search \(search), sort \(sort), Place Part filter \(filter)")
        // Type-ahead: each keystroke's Records page (every match, inspected) and Place Part query (with a range filter), timed.
        var keystrokes: [String] = []
        for typed in ["p", "pa", "par", "part", "part-", "part-9", "part-99", "part-999"] {
            start = .now
            _ = try await session.page(typed, schema: table.schema, table: table.name, mode: .unicodeFolded, limit: .max)
            let records = start.duration(to: .now); start = .now
            _ = try await session.partQuery(.init(category: category, text: typed, filters: ["Stock": [.atLeast(5000)]]))
            keystrokes.append("\(typed): records \(records), place part \(start.duration(to: .now))")
        }
        print("catalog.keystrokes:\n  " + keystrokes.joined(separator: "\n  "))
        #expect(stub.calls.count == calls && stub.statementCount == statements)
        // PART-99, PART-990...999, PART-9900...9999 (ASCII folded, as SQLite LIKE).
        #expect(found.total == 111 && found.rows.allSatisfy { $0.record.cells[0].text?.hasPrefix("PART-99") == true })
        #expect(sorted.total == all.total && sorted.rows.first?.record.cells[8] == .integer(Int32(all.total + 12)))
        #expect(filtered.total == 100 && filtered.tree.rows.count == 100)
        #expect(filtered.tree.rows.allSatisfy { if case let .integer(stock)? = $0.cells["Stock"] { stock >= 5000 } else { false } })
        #expect(search + sort + filter < .seconds(3))
    }
}

/// The stub's Parts as SQL Server would deliver a decimal Stock: text cells, declared numeric; Unicode folding (CI_AI).
private final class TextStockBackend: CatalogBackend {
    let stub: StubCatalogBackend
    init(_ stub: StubCatalogBackend) { self.stub = stub }
    var statementCount: Int { stub.statementCount }
    var foldsUnicode: Bool { true }
    func numericColumns(schema: String, table: String) -> Set<String> { ["Stock"] }
    func columns(schema: String, table: String) -> [String]? { stub.columns(schema: schema, table: table) }
    func schema() async throws -> CatalogBackendSchema { try await stub.schema() }
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows {
        let found = try await stub.rows(request)
        return CatalogRows(rows: found.rows.map { record in
            var cells = record.cells
            if case let .integer(stock) = cells[8] { cells[8] = .text(String(stock)) }
            return CatalogRecord(key: record.key, cells: cells)
        }, total: found.total)
    }
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] { try await stub.counts(requests) }
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { try await stub.groups(requests) }
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        try await stub.distinct(schema: schema, table: table, column: column, notIn: notIn, limit: limit)
    }
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws { try await stub.valueSet(id, add: add) }
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] { try await stub.commit(changes, metadata: metadata) }
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws { try await stub.addColumn(schema: schema, table: table, column: column) }
    func close() async { await stub.close() }
}

/// A SQL Server-like stamp (it moves with every commit, our own too) whose read can be held (`hold`) after it was taken.
private final class GatedStampBackend: CatalogBackend {
    let stub: StubCatalogBackend
    /// `tables`: another writer's changes per table name, added to that table's stamp.
    let state = Mutex<(commits: Int64, tables: [String: Int64], hold: Bool, gate: CheckedContinuation<Void, Never>?)>((0, [:], false, nil))
    init(_ stub: StubCatalogBackend) { self.stub = stub }
    var statementCount: Int { stub.statementCount }
    /// Any table name reads the stub's Parts.
    func columns(schema: String, table: String) -> [String]? { stub.columns(schema: "dbo", table: "Parts") }
    func schema() async throws -> CatalogBackendSchema { try await stub.schema() }
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows {
        var parts = request; parts.schema = "dbo"; parts.table = "Parts"
        return try await stub.rows(parts)
    }
    /// Any table name counts the stub's Parts.
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] { try await stub.counts(requests.map { _ in .init(schema: "dbo", table: "Parts") }) }
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { try await stub.groups(requests) }
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        try await stub.distinct(schema: schema, table: table, column: column, notIn: notIn, limit: limit)
    }
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws { try await stub.valueSet(id, add: add) }
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] { state.withLock { $0.commits += 1 }; return [] }
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws { try await stub.addColumn(schema: schema, table: table, column: column) }
    func close() async { await stub.close() }
    func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] {
        let (commits, changes, hold) = state.withLock { ($0.commits, $0.tables, $0.hold) }
        if hold { await withCheckedContinuation { continuation in state.withLock { $0.gate = continuation } } }
        return Dictionary(uniqueKeysWithValues: tables.map { ($0, [commits + changes[$0.table, default: 0]]) })
    }
}
