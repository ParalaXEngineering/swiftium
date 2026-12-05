import Foundation
import Synchronization
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct PartQueryTests {
    private func fixture(extraRows: Int = 0) throws -> URL {
        try CatalogFixture.makePartQuery(extraRows: extraRows, directory: Corpus.package.appending(path: ".build/n3-fixtures/" + UUID().uuidString))
    }
    /// A live session over `backend` (what a SQL Server DbLib binds), defined by `stub`'s fixture file.
    private func live(_ backend: any CatalogBackend, _ stub: StubCatalogBackend) async throws -> CatalogSession {
        let (catalog, counts) = try await stub.definition()
        return CatalogSession(url: URL(filePath: "/stub/SQL.DbLib"), backend: backend, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: .init())
    }
    /// `count` more Parts rows with distinct values, in one INSERT ... SELECT: "x<n>" every 7th (no number), else "<n/10>.<n%10>k".
    private func bulk(_ url: URL, count: Int) throws {
        try CatalogFixture.execute(url, sql: "WITH RECURSIVE counter(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM counter WHERE n<\(count)) "
            + "INSERT INTO Parts(MPN, Value, Unmapped) SELECT 'R'||n, CASE WHEN n%7=0 THEN 'x'||n ELSE (n/10)||'.'||(n%10)||'k' END, 'bulk' FROM counter;")
    }
    /// The bulk rows whose value parses within `range`, parsed here (the fixture's own values are outside every range used with it).
    private func expected(_ count: Int, _ range: ClosedRange<Double>) -> Int {
        (1...count).count(where: { n in parseEngineeringValue(n % 7 == 0 ? "x\(n)" : "\(n / 10).\(n % 10)k").map { range.contains($0.number) } == true })
    }
    private let parts = { (url: URL) in PartCategoryID(source: url, schema: "dbo", table: "Parts") }
    /// `part-query-refresh` work counts (plan, Performance targets): the Local SQLite backend under the planner, then a live session.
    @Test func refreshStatementCounts() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let definition = try await CatalogSession.open(url).definition(), category = parts(url)
        let local = try SQLiteCatalogBackend(url: url), cache = PartBackendCache(), stub = try StubCatalogBackend(url: url), session = try await live(stub, stub)
        // The session's table snapshots (`CachedCatalogBackend`): the categories read each table's stamp, then the table whole once
        // (one statement each here: two tables of under 5,000 rows); every query after that runs in memory, with no statement.
        let sides: [(any CatalogBackend, (PartQuery) async throws -> PartQueryResult, () async throws -> [PartCategory],
                     facet: (PartQuery, String) async throws -> PartFacet, cached: Bool)] = [
            (local, { try await PartBackendQuery.query($0, definition: definition, backend: local, cache: cache) },
             { try await PartBackendQuery.categories(source: url, text: "", filters: [:], definition: definition, backend: local, cache: cache) },
             { try await PartBackendQuery.facet($0, column: $1, definition: definition, backend: local, cache: cache) }, false),
            (stub, { try await session.partQuery($0) }, { try await session.partCategories(source: url, text: "", filters: [:]) },
             { try await session.partFacet($0, column: $1) }, true)]
        for (backend, query, categories, facet, cached) in sides {
            func cost(_ body: () async throws -> Void) async throws -> Int { let start = backend.statementCount; try await body(); return backend.statementCount - start }
            #expect(try await cost { _ = try await categories() } == (cached ? 4 : 1))
            let refreshStart = ContinuousClock.now
            let plain = try await cost { _ = try await query(.init(category: category)) }
            PerfBaseline.check("part-query-refresh", .interactive, ContinuousClock.now - refreshStart, ["catalog.statements": plain])
            #expect(plain == (cached ? 0 : 2))
            #expect(try await cost { _ = try await query(.init(category: category, grouping: ["Unmapped"])) } == (cached ? 0 : 2))
            // The "(empty)" leaf merges NULL (2 rows) and '' (1 row), all three shown.
            var paged: PartQueryResult?
            #expect(try await cost { paged = try await query(.init(category: category, grouping: ["Unmapped"])) } == (cached ? 0 : 2))
            let empty = paged?.tree.groups.first { $0.value == "(empty)" }
            #expect(empty?.count == 3 && empty?.rows.count == 3 && paged?.facets.isEmpty == true)
            // A facet is one column on demand: one statement on a bare backend; "(empty)" merges NULL and '' there too.
            var unmapped: PartFacet?
            let facetStart = ContinuousClock.now
            let facetCost = try await cost { unmapped = try await facet(.init(category: category, grouping: ["Unmapped"]), "Unmapped") }
            PerfBaseline.check("part-facet", .interactive, ContinuousClock.now - facetStart, ["catalog.statements": facetCost])
            #expect(facetCost == (cached ? 0 : 1) && unmapped?.values.first { $0.value == "(empty)" }?.count == 3)
            // First use builds the cache (create, distinct, BEGIN / INSERT / COMMIT); later queries top it up with one statement.
            let range = PartQuery(category: category, filters: ["Value": [.atLeast(1000)]])
            #expect(try await cost { _ = try await query(range) } == (cached ? 0 : 7))
            #expect(try await cost { _ = try await query(range) } == (cached ? 0 : 3))
            // A new "In project" set is filled once (create, BEGIN / INSERT / COMMIT); the same keys again add nothing.
            let placed = PartQuery(category: category, onlyInProject: [.init(table: "Parts", designItemID: "A"), .init(table: "Parts", designItemID: "Z")])
            #expect(try await cost { _ = try await query(placed) } == (cached ? 0 : 6))
            #expect(try await cost { _ = try await query(placed) } == (cached ? 0 : 2))
        }
        await local.close()
    }
    /// Owner 2026-11-22 (no paging): every leaf holds all its rows, in one query.
    @Test func everyLeafHoldsAllItsRows() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try bulk(url, count: 300)
        let session = try await CatalogSession.open(url), category = parts(url)
        let wide = try await session.partQuery(.init(category: category, grouping: ["Value"]))
        #expect(wide.tree.groups.count > 1 && wide.tree.groups.allSatisfy { $0.rows.count == $0.count && $0.remaining == 0 })
        let first = try await session.partQuery(.init(category: category, grouping: ["Unmapped"]))
        let bulkLeaf = try #require(first.tree.groups.first { $0.value == "bulk" })
        #expect(bulkLeaf.count == 300 && Set(bulkLeaf.rows.map(\.id)).count == 300 && bulkLeaf.remaining == 0)
    }
    /// A range filter over 100,000 distinct values: the first use builds the parsed-value cache, a later query costs one top-up statement.
    @Test func rangeFilterOverAHundredThousandValues() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try bulk(url, count: 100_000)
        let stub = try StubCatalogBackend(url: url), session = try await live(stub, stub)
        let start = ContinuousClock.now
        let first = try await session.partQuery(.init(category: parts(url), filters: ["Value": [.atLeast(1e6), .atMost(2e6)]]))
        print("part.range.build: \(start.duration(to: .now)) (first range query, 100,007 distinct values)")
        #expect(first.total == expected(100_000, 1e6...2e6) && first.total > 8000)
        let calls = stub.calls.count, statements = stub.statementCount, again = ContinuousClock.now
        let second = try await session.partQuery(.init(category: parts(url), filters: ["Value": [.atLeast(5e6), .atMost(6e6)]]))
        print("part.range.topUp: \(again.duration(to: .now))")
        let topUp = stub.calls.dropFirst(calls)
        #expect(second.total == expected(100_000, 5e6...6e6) && second.total > 8000)
        // The table's snapshot answers everything in memory, the range set included: no backend call at all.
        #expect(topUp.isEmpty && stub.statementCount == statements)
        // After a Refresh the table is read again (whole, in 5,000-row chunks) and the set topped up in memory.
        try await session.refresh()
        let refreshed = stub.calls.count
        _ = try await session.partQuery(.init(category: parts(url), filters: ["Value": [.atLeast(5e6), .atMost(6e6)]]))
        #expect(stub.calls.dropFirst(refreshed).allSatisfy { $0 == "rows" || $0 == "changeStamp" } && stub.calls.dropFirst(refreshed).contains("rows"))
    }
    /// "In project" with 10,000 placed keys: one value set, exactly the placed rows.
    @Test func tenThousandProjectKeys() async throws {
        let url = try fixture(extraRows: 20_000), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await CatalogSession.open(url)
        let placed = Set((16..<10_016).map { PartProjectKey(table: "Parts", designItemID: "PART-\($0)") })
        let start = ContinuousClock.now
        let result = try await session.partQuery(.init(category: parts(url), onlyInProject: placed, pages: [.init(limit: 10_000)]))
        print("part.project: \(start.duration(to: .now)) (10,000 placed keys of 20,008 rows)")
        #expect(result.total == 10_000 && Set(result.tree.rows.map { PartProjectKey(table: "Parts", designItemID: $0.key) }) == placed)
    }
    /// A build cut short after its first 50,000-value batch (cancelled after the first in-memory `valueSet` with values) resumes on
    /// the next query: only the missing values are listed and stored. A backend that stores nothing ends the build at the first
    /// batch with nothing new (no endless top-up). The query runs over the table snapshot (`CachedCatalogBackend`) behind the cut.
    @Test func aCancelledRangeBuildResumes() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try bulk(url, count: 60_000)
        let definition = try await CatalogSession.open(url).definition(), stub = try StubCatalogBackend(url: url)
        let backend = InterruptedBackend(CachedCatalogBackend(stub)), cache = PartBackendCache()
        let query = PartQuery(category: parts(url), filters: ["Value": [.atLeast(1e6), .atMost(2e6)]])
        let run: @Sendable (InterruptedBackend) async throws -> PartQueryResult = { try await PartBackendQuery.query(query, definition: definition, backend: $0, cache: cache) }
        backend.state.withLock { $0.interrupt = true }
        let cut = Task { try await run(backend) }
        await #expect(throws: CancellationError.self) { try await cut.value }
        #expect(backend.state.withLock { $0.calls } == ["valueSet", "distinct", "valueSet"] && backend.state.withLock { $0.added } == 50_000)
        #expect(try await run(backend).total == expected(60_000, 1e6...2e6))
        // A full build: 2 distinct batches and 60,007 values (the fixture's 7 included); the resume lists and stores the 10,007 left.
        let resumed = backend.state.withLock { $0.calls.dropFirst(3) }
        #expect(resumed.count(where: { $0 == "distinct" }) == 1 && resumed.count(where: { $0 == "valueSet" }) == 1 && backend.state.withLock { $0.added } == 60_007)
        let refusing = InterruptedBackend(CachedCatalogBackend(try StubCatalogBackend(url: url)), refuse: true)
        #expect(try await PartBackendQuery.query(query, definition: definition, backend: refusing, cache: PartBackendCache()).total == 0)
        #expect(refusing.state.withLock { $0.calls }.count(where: { $0 == "distinct" }) == 2)
    }
    @Test func exactValuesKeepDistinctUTF8Spellings() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let composed = "\u{00e9}", decomposed = "e\u{0301}"
        try CatalogFixture.execute(url, sql: """
        UPDATE __swiftium_metadata SET value=replace(value,'1252','65001') WHERE key='tables';
        DELETE FROM Parts WHERE __swiftium_id NOT IN (7,11);
        UPDATE Parts SET MPN='\(composed)', Unmapped='\(composed)' WHERE __swiftium_id=7;
        UPDATE Parts SET MPN='\(decomposed)', Unmapped='\(decomposed)' WHERE __swiftium_id=11;
        """)
        let dblib = try CatalogFixture.makeDbLib(for: url), session = try await CatalogSession.open(url)
        let sources: [PartCatalogSource] = [.database(dblib, session, nil)]
        let category = PartCategoryID(source: dblib, schema: "dbo", table: "Parts")
        #expect(PartFilter.anyOf([composed]) != .anyOf([decomposed]))
        let categories = try await PartCatalog.categories(filters: ["MPN": [.anyOf([composed])]], in: sources)
        #expect(categories[0].matching == 1)
        for spelling in [composed, decomposed] {
            let filtered = try await PartCatalog.query(.init(category: category, filters: ["MPN": [.anyOf([spelling])]]), in: sources)
            #expect(filtered.total == 1 && filtered.tree.rows[0].key.utf8.elementsEqual(spelling.utf8))
            #expect(filtered.tree.rows[0].refusal == nil)
            let project = try await PartCatalog.query(.init(category: category, onlyInProject: [.init(table: "Parts", designItemID: spelling)]), in: sources)
            #expect(project.total == 1 && project.tree.rows[0].key.utf8.elementsEqual(spelling.utf8))
        }
        #expect(Set([PartProjectKey(table: "Parts", designItemID: composed), .init(table: "Parts", designItemID: decomposed)]).count == 2)
        #expect(Set([PartProjectKey(table: composed, designItemID: "A"), .init(table: decomposed, designItemID: "A")]).count == 2)
        // No text: SQLite LIKE does not fold "é" to the decomposed spelling (owner Q5); both rows stay in the grouped query.
        var query = PartQuery(category: category, grouping: ["Unmapped", "MPN"], sort: .init(column: "MPN"))
        let grouped = try await PartCatalog.query(query, in: sources)
        #expect(grouped.total == 2 && grouped.tree.groups.count == 2)
        for spelling in [composed, decomposed] {
            let group = try #require(grouped.tree.groups.first { $0.value?.utf8.elementsEqual(spelling.utf8) == true })
            let leaf = try #require(group.groups.first)
            #expect(group.count == 1 && leaf.count == 1)
            #expect(leaf.rows.count == 1)
            for column in ["MPN", "Unmapped"] {
                let facet = try await PartCatalog.facet(query, column: column, in: sources)
                #expect(facet.values.count == 2)
                #expect(facet.values.first { $0.value.utf8.elementsEqual(spelling.utf8) }?.count == 1)
            }
        }
        query.grouping = []
        let sorted = try await PartCatalog.query(query, in: sources)
        #expect(sorted.tree.rows.map { CatalogCell.text($0.key) } == [.text(decomposed), .text(composed)])
    }
    @Test func categoriesFiltersFacetsGroupsAndPages() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dblib = try CatalogFixture.makeDbLib(for: url), session = try await CatalogSession.open(url)
        let sources: [PartCatalogSource] = [.database(dblib, session, nil)]
        let categories = try await PartCatalog.categories(text: "10K", filters: ["Stock": [.atLeast(16)]], in: sources)
        #expect(categories.map(\.name) == ["Parts", "BOM_CON"])
        #expect(categories.map(\.total) == [8, 1] && categories.map(\.matching) == [1, 1])
        #expect(categories[0].library == "SQL.DbLib")
        let category = categories[0].id
        var query = PartQuery(category: category, filters: ["Value": [.atLeast(2000), .atMost(10000)], "Stock": [.atLeast(20)]],
                              grouping: ["Unmapped", "Stock"], sort: .init(column: "Value"))
        let result = try await PartCatalog.query(query, in: sources)
        #expect(result.total == 2)
        #expect(result.columns.map(\.name) == ["MPN", "Unmapped", "Value", "Stock", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate"])
        #expect(result.columns[0].isKey && result.columns[1].parameter == "[Description]")
        #expect(result.columns.dropFirst(4).allSatisfy { $0.isReserved })
        let leaf = try #require(result.tree.groups.first?.groups.first)
        #expect(leaf.path == ["resistor", "25"] && leaf.count == 2 && leaf.rows.count == 2 && leaf.rows.last?.key == "Z")
        #expect(leaf.offset == 0 && leaf.remaining == 0)
        #expect(result.facets.isEmpty)
        let valueFacet = try await PartCatalog.facet(query, column: "Value", in: sources)
        #expect(Set(valueFacet.values.map(\.value)) == ["2k", "100nF", "4K7"])
        let stockFacet = try await PartCatalog.facet(query, column: "Stock", in: sources)
        #expect(Dictionary(uniqueKeysWithValues: stockFacet.values.map { ($0.value, $0.count) }) == ["16": 1, "25": 2])
        // The text and "In project" apply to every facet; the column's own filter does not.
        let texted = try await PartCatalog.facet(.init(category: category, text: "capacitor", filters: ["Unmapped": [.anyOf(["resistor"])]]), column: "Unmapped", in: sources)
        #expect(texted.values.map(\.value) == ["capacitor"] && texted.values.first?.count == 2 && !texted.truncated)
        let placedFacet = try await PartCatalog.facet(.init(category: category, onlyInProject: [.init(table: "Parts", designItemID: "A")]), column: "Unmapped", in: sources)
        #expect(placedFacet.values.map(\.value) == ["capacitor"] && placedFacet.values.first?.count == 1)
        query.filters = ["Unmapped": [.anyOf(["resistor"])]]; query.grouping = []
        query.sort = .init(column: "Value", direction: .descending)
        let sorted = try await PartCatalog.query(query, in: sources)
        // Database collation order, not natural order (owner Q7).
        #expect(sorted.tree.rows.map { $0.cells["Value"] } == [.text("4K7"), .text("2k"), .text("10k")])
        let capacitors = try await PartCatalog.query(.init(category: category, filters: ["Value": [.atLeast(1e-7), .atMost(1e-7)]]), in: sources)
        #expect(Set(capacitors.tree.rows.map(\.key)) == ["A", "B"])
        query.filters = ["MPN": [.anyOf(["(empty)"])]]
        let empty = try await PartCatalog.query(query, in: sources)
        #expect(empty.total == 2 && empty.tree.rows.allSatisfy { $0.refusal == "This row has no value in its key column MPN." })
        query.filters = [:]; query.onlyInProject = [.init(table: "Parts", designItemID: "A")]
        #expect(try await PartCatalog.query(query, in: sources).tree.rows.map(\.key) == ["A"])
        query.onlyInProject = []
        #expect(try await PartCatalog.query(query, in: sources).total == 0)
        query.onlyInProject = nil; query.grouping = ["Unmapped", "Stock", "Value"]
        let three = try await PartCatalog.query(query, in: sources)
        #expect(three.tree.groups.flatMap(\.groups).flatMap(\.groups).reduce(0) { $0 + $1.count } == 8)
        #expect(three.tree.groups.flatMap(\.groups).flatMap(\.groups).allSatisfy { $0.rows.count == $0.count && $0.remaining == 0 })
        query.grouping = ["Stock", "Value", "Unmapped", "MPN"]
        await #expect(throws: (any Error).self) { try await PartCatalog.query(query, in: sources) }
        query.grouping = []; query.sort = .init(column: "missing")
        await #expect(throws: (any Error).self) { try await PartCatalog.query(query, in: sources) }
    }
    @Test func refusalsMatchBothPlacementPaths() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dblib = try CatalogFixture.makeDbLib(for: url), session = try await CatalogSession.open(url)
        let sources: [PartCatalogSource] = [.database(dblib, session, nil)]
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(unknown: false), kind: .schematic)
        let item = try #require(archive.original.items[archive.original.order[0]])
        for category in try await PartCatalog.categories(in: sources) {
            let result = try await PartCatalog.query(.init(category: category.id), in: sources)
            for row in result.tree.rows where row.refusal != nil {
                let reason = try #require(row.refusal)
                if category.name == "BOM_CON" {
                    #expect(reason == "Table BOM_CON has no key field in SQL.DbLib. A table needs one unique key column to store the part's Design Item ID.")
                } else if row.key == "DUP" { #expect(reason == "Key 'DUP' is used by 2 rows of Parts; keys must be unique.") }
                else { #expect(reason == "This row has no value in its key column MPN.") }
                let inspection = try await session.inspect(try #require(row.record))
                #expect(inspection.placementRefusal(library: "SQL.DbLib") == reason)
                do { _ = try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: inspection); Issue.record("Placed refused row") }
                catch CommandError.refused(let message) { #expect(message == reason) }
                do { _ = try await PartCatalog.prepare(row, category: category.id, in: sources); Issue.record("Prepared refused row") }
                catch { #expect(String(describing: error).contains(reason)) }
                let old = try #require(try await PartCatalog.search("", in: sources).first { $0.id == row.id })
                do { _ = try await PartCatalog.prepare(old); Issue.record("Old picker prepared refused row") }
                catch { #expect(String(describing: error).contains(reason)) }
            }
        }
    }
    @Test func facetsCapPagingAndFoldedWorkingEdits() async throws {
        let url = try fixture(extraRows: 225), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await CatalogSession.open(url), category = PartCategoryID(source: url, schema: "dbo", table: "Parts")
        let sources: [PartCatalogSource] = [.database(url, session, nil)]
        let result = try await PartCatalog.query(.init(category: category), in: sources)
        #expect(result.total == 233 && result.tree.rows.count == 233 && result.tree.remaining == 0)
        let mpn = try await PartCatalog.facet(.init(category: category), column: "MPN", in: sources)
        #expect(mpn.truncated && mpn.values.count == 200)
        // The 200 shown are the first 201 by bytes in natural order (`CachedCatalogBackend.smallest`, not a sort of all 233).
        let firstBytes = Set(result.tree.rows.map { $0.cells["MPN"] ?? .null }).sorted { TableSnapshot.compare($0, $1, folded: false) < 0 }.prefix(201)
        #expect(mpn.values.map(\.value) == Array(Set(firstBytes.map(\.partValue)).sorted { PartQuery.order($0, $1) == .orderedAscending }.prefix(200)))
        await #expect(throws: (any Error).self) { try await PartCatalog.facet(.init(category: category), column: "missing", in: sources) }
        // Every edit is on disk at once, so Place Part sees it.
        // "DéCOUPLING": SQLite LIKE folds ASCII case only, not the accent (owner Q5).
        let record = try await session.inspect(try #require(result.tree.rows.first?.record))
        var cells = record.record.cells; cells[1] = .text("Découpling"); cells[0] = .text("unique")
        _ = try await session.apply([.edit(key: record.record.key, prior: record.record.cells, cells: cells)])
        let updated = try await PartCatalog.query(.init(category: category, text: "DéCOUPLING"), in: sources)
        #expect(updated.total == 1 && updated.tree.rows[0].refusal == nil)
        #expect(try await PartCatalog.search("DéCOUPLING", in: sources).map(\.id) == updated.tree.rows.map(\.id))
        _ = try await session.undo()
        #expect(try await PartCatalog.query(.init(category: category, text: "DéCOUPLING"), in: sources).total == 0)
        _ = try await session.redo()
        #expect(try await PartCatalog.query(.init(category: category, text: "DéCOUPLING"), in: sources).total == 1)
        _ = try await session.apply([.duplicate(key: record.record.key, cells: nil)])
        let duplicate = try await PartCatalog.query(.init(category: category, text: "DéCOUPLING"), in: sources)
        #expect(duplicate.total == 2 && duplicate.tree.rows.allSatisfy { $0.refusal == "Key 'unique' is used by 2 rows of Parts; keys must be unique." })
        let added = try await session.inspect(try #require(duplicate.tree.rows.last?.record))
        _ = try await session.apply([.delete(key: added.record.key, prior: added.record.cells)])
        #expect(try await session.partQuery(.init(category: category, text: "DéCOUPLING")).total == 1)
        #expect(try await session.search("DéCOUPLING", mode: .unicodeFolded).count == 1)
        // The backend refuses NUL in search text (plan, Search): the old combined-key probe cannot be asked.
        await #expect(throws: CatalogError.self) { try await session.search("unique\0DéCOUPLING", mode: .unicodeFolded) }
    }
    @Test func libraryCategoriesExposeNameAndDescription() async throws {
        let url = try fixture(), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = folder.appending(path: "Parts.SchLib")
        try LibraryFixture.schematic(unknown: false).write(to: library)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let session = try await store.library(at: library, for: owner)
        let sources: [PartCatalogSource] = [.library(library, session)]
        let category = try #require(try await PartCatalog.categories(text: "SYMBOL", in: sources).first)
        #expect(category.total == 1 && category.matching == 1)
        let result = try await PartCatalog.query(.init(category: category.id, filters: ["Name": [.anyOf(["Symbol"])]]), in: sources)
        #expect(result.columns.map(\.name) == ["Name", "Description"] && result.total == 1)
        let row = try #require(result.tree.rows.first)
        #expect(try await PartCatalog.prepare(row, category: category.id, in: sources).item.name == "Symbol")
        await store.releaseLibraryOwner(owner)
    }
    @Test func generatedResistorQueryPrintsTiming() async throws {
        let url = try fixture(extraRows: 4671), folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await CatalogSession.open(url)
        let query = PartQuery(category: .init(source: url, schema: "dbo", table: "Parts"), text: "10k", grouping: ["Unmapped", "Stock"])
        let start = ContinuousClock.now
        let result = try await session.partQuery(query)
        print("N3 generated 4679-row query: \(start.duration(to: .now))")
        #expect(result.total == 4672 && result.tree.groups.first?.count == 4672)
        #expect(result.tree.groups.first?.groups.reduce(0) { $0 + $1.count } == 4672)
    }
    @Test func ownerResistorQueryPrintsTiming() async throws {
        let root = Corpus.libraries.appending(path: "ParalaX")
        let url = root.appending(path: "Swiftium/import-2026-10-17/catalog.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Owner catalog unavailable; generated query fixture runs separately") }
        let session = try await CatalogSession.open(url)
        let query = PartQuery(category: .init(source: root.appending(path: "SQL.DbLib"), schema: "dbo", table: "PAS_RESC"),
                              text: "10k", grouping: ["_Tolerance", "Case"])
        let start = ContinuousClock.now
        let result = try await session.partQuery(query)
        print("N3 owner PAS_RESC query: \(start.duration(to: .now)), \(result.total) matches")
        #expect(result.total > 0)
    }

}

/// A backend that can cut a range build short (`interrupt`: cancels the calling task after the next value-set batch) or store no value
/// at all (`refuse`, as a backend refusing every value would); `added` counts the values stored, `calls` the value-set calls.
private final class InterruptedBackend: CatalogBackend {
    let base: any CatalogBackend, refuse: Bool
    let state = Mutex((interrupt: false, added: 0, calls: [String]()))
    init(_ base: any CatalogBackend, refuse: Bool = false) { self.base = base; self.refuse = refuse }
    var statementCount: Int { base.statementCount }
    func columns(schema: String, table: String) -> [String]? { base.columns(schema: schema, table: table) }
    func schema() async throws -> CatalogBackendSchema { try await base.schema() }
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows { try await base.rows(request) }
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] { try await base.counts(requests) }
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { try await base.groups(requests) }
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        state.withLock { $0.calls.append("distinct") }
        return try await base.distinct(schema: schema, table: table, column: column, notIn: notIn, limit: limit)
    }
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws {
        try await base.valueSet(id, add: refuse ? [] : add)
        let cut = state.withLock { s in
            defer { if !add.isEmpty { s.interrupt = false } }
            s.calls.append("valueSet"); s.added += refuse ? 0 : add.count
            return s.interrupt && !add.isEmpty
        }
        if cut { withUnsafeCurrentTask { $0?.cancel() } }
    }
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] { try await base.commit(changes, metadata: metadata) }
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws { try await base.addColumn(schema: schema, table: table, column: column) }
    func close() async { await base.close() }
}

@Test func partQueryOrdersEngineeringValuesByMagnitude() {
    let values = ["2k", "10k", "2n", "4k7", "100", "2.2u", "1M", "4k"]
    #expect(values.sorted { PartQuery.order($0, $1) == .orderedAscending } == ["2n", "2.2u", "100", "2k", "4k", "4k7", "10k", "1M"])
}

@Test func partQueryOrderEdgeCases() {
    func sorted(_ values: [String]) -> [String] { values.sorted { PartQuery.order($0, $1) == .orderedAscending } }
    // Any leading number counts: part numbers and package codes read as their leading number; equal magnitudes fall back to text.
    #expect(sorted(["2N2222", "10", "1N4148", "1N4007", "1.5"]) == ["1N4007", "1N4148", "1.5", "2N2222", "10"])
    #expect(sorted(["1206", "0805", "0402"]) == ["0402", "0805", "1206"])
    // A decimal comma reads as a point.
    #expect(sorted(["2", "1,5", "1.2"]) == ["1.2", "1,5", "2"])
    // Text without a leading number sorts after the numbers, case-insensitively.
    #expect(sorted(["beta", "10k", "Alpha", "2n"]) == ["2n", "10k", "Alpha", "beta"])
    #expect(PartQuery.order("2n", "2k") == .orderedAscending)
    // 4k7 and 4.7k are one magnitude: the text decides, so the order is total and stable.
    #expect(PartQuery.order("4k7", "4.7k") == .orderedDescending)
    #expect(PartQuery.order("4.7k", "4k7") == .orderedAscending)
    #expect(PartQuery.order("4k7", "4k7") == .orderedSame)
    #expect(sorted([" 2 nF", "-1", "100R", "4R7", "1.5 M"]) == ["-1", " 2 nF", "4R7", "100R", "1.5 M"])
}
