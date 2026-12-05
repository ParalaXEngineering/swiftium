import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
import SwiftiumTestSupport

/// The cases every `CatalogBackend` passes. A generated Local SQLite fixture is the data; `Open` turns it into the backend under test
/// (SQLite opens it; lane L3 serves the same file through the fake TDS server), so one list of cases covers every backend.
enum CatalogBackendConformance {
    typealias Open = @Sendable (URL) async throws -> any CatalogBackend
    enum Case: String, CaseIterable, Sendable {
        case schema, search, escaping, sort, paging, groups, perGroup, distinctAndValueSets, countsOneStatement, unknownNames
    }
    /// The escaping golden strings, used as values and as column names (NUL is refused, so it is only a search text).
    static let hostile = ["a'b", "a\"b", "a]b", "a[b", "a%b", "a_b", "a\\b", "a\u{1D11E}b"]

    static func run(_ test: Case, _ open: Open) async throws {
        let url = try test == .escaping ? hostileFixture() : test == .paging ? CatalogFixture.make(extraRows: 30) : CatalogFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        if test == .sort { try CatalogFixture.execute(url, sql: "INSERT INTO Parts(__swiftium_id,MPN,Value) VALUES (200,'apple','apple'),(201,'Banana','Banana');") }
        let backend = try await open(url)
        switch test {
        case .schema:
            let schema = try await backend.schema()
            #expect(schema.tables.map(\.name) == ["Parts"] && schema.counts == [3])
            #expect(schema.metadata["catalog_id"].map { String(decoding: $0, as: UTF8.self) } == "\"\(CatalogFixture.catalogID)\"")
        case .search:
            #expect(try await ids(backend, .text("Caf", .binary, columns: [])) == [7])
            #expect(try await ids(backend, .text("caf", .binary, columns: [])).isEmpty)
            #expect(try await ids(backend, .text("cAF", .unicodeFolded, columns: [])) == [7])
            #expect(try await ids(backend, .text("dup", .unicodeFolded, columns: ["MPN"])) == [7, 11])
            #expect(try await ids(backend, .text("001", .binary, columns: ["Value"])).isEmpty)
            #expect(try await ids(backend, .text("4", .binary, columns: ["Stock"])) == [7]) // an int column searches as text
            // NULL never matches: not as text, not as the word NULL, not as an empty pattern.
            #expect(try await ids(backend, .text("NULL", .unicodeFolded, columns: [])).isEmpty)
            #expect(try await ids(backend, .text("", .unicodeFolded, columns: ["MPN"])) == [7, 11, 15]) // empty text: every row
            #expect(try await ids(backend, .anyOf(column: "MPN", values: [.text("DUP")])) == [7, 11])
            #expect(try await ids(backend, .anyOf(column: "MPN", values: [.null, .text("none")])) == [15])
            #expect(try await ids(backend, .anyOf(column: "Stock", values: [.integer(0), .integer(4)])) == [7, 15])
            #expect(try await ids(backend, .and([.text("part", .unicodeFolded, columns: []), .rows([11, 15])])) == [11])
            #expect(try await ids(backend, .rows([])).isEmpty)
        case .escaping:
            let greatest = Int64(100 + hostile.indices.max { hostile[$0].utf8.lexicographicallyPrecedes(hostile[$1].utf8) }!) // BINARY order
            for (index, name) in hostile.enumerated() {
                let row = Int64(100 + index)
                for mode in [CatalogSearchMode.binary, .unicodeFolded] {
                    #expect(try await ids(backend, .text(name, mode, columns: [name])) == [row], "\(name) \(mode)")
                    #expect(try await ids(backend, .text(name, mode, columns: [])) == [row], "\(name) \(mode) every column")
                }
                #expect(try await ids(backend, .anyOf(column: name, values: [.text(name)])) == [row])
                #expect(try await ids(backend, .all, order: CatalogOrder(column: name, descending: true)).first == greatest)
                let groups = try await backend.groups([CatalogGroupRequest(schema: "dbo", table: "Parts", columns: [name], limit: 100)])
                #expect(Set(groups[0].map(\.values)) == Set(hostile.map { [CatalogCell.text($0)] } + [[.null]]))
                #expect(Set(try await backend.distinct(schema: "dbo", table: "Parts", column: name, notIn: nil, limit: 100)) == Set(hostile.map { CatalogCell.text($0) }))
            }
            await #expect(throws: CatalogError.self) { try await ids(backend, .text("a\0b", .binary, columns: [])) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .text("a\0b", .unicodeFolded, columns: [])) }
            #expect(try await ids(backend, .text(String(repeating: "x", count: 4096), .unicodeFolded, columns: [])).isEmpty)
            #expect(try await ids(backend, .text(String(repeating: "\u{1D11E}", count: 1024), .binary, columns: [])).isEmpty)
            await #expect(throws: CatalogError.self) { try await ids(backend, .text(String(repeating: "x", count: 4097), .binary, columns: [])) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .text(String(repeating: "\u{1D11E}", count: 1024) + "x", .unicodeFolded, columns: [])) }
        case .sort:
            #expect(try await ids(backend, .all, order: CatalogOrder(column: "MPN")) == [15, 201, 7, 11, 200])
            #expect(try await ids(backend, .all, order: CatalogOrder(column: "MPN", descending: true)) == [200, 7, 11, 201, 15])
            #expect(try await ids(backend, .all, order: CatalogOrder(column: "MPN", folded: true)) == [15, 200, 201, 7, 11])
            #expect(try await ids(backend, .all, order: CatalogOrder(column: "Stock")) == [11, 200, 201, 15, 7])
            #expect(try await ids(backend, .all, order: CatalogOrder(descending: true)) == [201, 200, 15, 11, 7])
        case .paging:
            let first = try await page(backend, offset: 0, limit: 10)
            #expect(first.total == 33 && first.rows.map(\.key.row) == [7, 11, 15] + Array(16...22))
            let last = try await page(backend, offset: 30, limit: 10)
            #expect(last.total == 33 && last.rows.map(\.key.row) == [43, 44, 45])
            let before = backend.statementCount
            let past = try await page(backend, offset: 40, limit: 10)
            #expect(past.total == 33 && past.rows.isEmpty && backend.statementCount - before == 2)
            let empty = try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", predicate: .rows([]), limit: 10))
            #expect(empty.total == 0 && empty.rows.isEmpty)
            await #expect(throws: CatalogError.self) { try await page(backend, offset: 0, limit: 0) }
            await #expect(throws: CatalogError.self) { try await page(backend, offset: 0, limit: 10_001) }
            await #expect(throws: CatalogError.self) { try await page(backend, offset: -1, limit: 10) }
        case .groups:
            let groups = try await backend.groups([
                CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["Unmapped"], limit: 10),
                CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["MPN", "Stock"], limit: 10),
                CatalogGroupRequest(schema: "dbo", table: "Parts", predicate: .anyOf(column: "MPN", values: [.text("DUP")]), columns: [], limit: 10),
                CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["MPN"], limit: 1),
            ])
            #expect(Set(groups[0]) == [CatalogGroupCount(values: [.null], count: 1), .init(values: [.text("")], count: 1), .init(values: [.text("001")], count: 1)])
            #expect(Set(groups[1]) == [CatalogGroupCount(values: [.null, .integer(0)], count: 1), .init(values: [.text("DUP"), .integer(4)], count: 1), .init(values: [.text("DUP"), .null], count: 1)])
            #expect(groups[2] == [CatalogGroupCount(values: [], count: 2)])
            #expect(groups[3].count == 1)
            await #expect(throws: CatalogError.self) { try await backend.groups([CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["MPN"], limit: 0)]) }
        case .perGroup:
            let rows = try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 100, perGroup: CatalogPerGroup(columns: ["MPN"], limit: 1)))
            #expect(rows.total == 2 && rows.rows.map(\.key.row) == [7, 15])
            let descending = try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", order: CatalogOrder(descending: true), limit: 1, perGroup: CatalogPerGroup(columns: ["MPN"], limit: 1)))
            #expect(descending.total == 2 && descending.rows.map(\.key.row) == [15])
            let two = try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 100, perGroup: CatalogPerGroup(columns: ["MPN"], limit: 2)))
            #expect(two.total == 3)
        case .distinctAndValueSets:
            #expect(try await backend.distinct(schema: "dbo", table: "Parts", column: "Value", notIn: nil, limit: 100) == [.text(""), .text("Café"), .text("second")])
            #expect(try await backend.distinct(schema: "dbo", table: "Parts", column: "Stock", notIn: nil, limit: 1) == [.integer(0)])
            let values = CatalogValueSetID("Value"), stock = CatalogValueSetID("Stock")
            await #expect(throws: CatalogError.self) { try await backend.distinct(schema: "dbo", table: "Parts", column: "Value", notIn: values, limit: 100) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .inSet(column: "Value", set: values)) }
            try await backend.valueSet(values, add: [])
            try await backend.valueSet(values, add: [CatalogValueSetEntry(.text("Café")), CatalogValueSetEntry(.null)])
            #expect(try await backend.distinct(schema: "dbo", table: "Parts", column: "Value", notIn: values, limit: 100) == [.text(""), .text("second")])
            #expect(try await ids(backend, .inSet(column: "Value", set: values)) == [7])
            // The parsed-value cache of a range filter: build from distinct, then filter by number; NULL never matches.
            let numbers = try await backend.distinct(schema: "dbo", table: "Parts", column: "Stock", notIn: nil, limit: 100)
            try await backend.valueSet(stock, add: numbers.map { cell -> CatalogValueSetEntry in
                if case let .integer(n) = cell { return CatalogValueSetEntry(cell, number: Double(n)) }
                return CatalogValueSetEntry(cell)
            })
            #expect(try await backend.distinct(schema: "dbo", table: "Parts", column: "Stock", notIn: stock, limit: 100).isEmpty)
            #expect(try await ids(backend, .numberRange(column: "Stock", set: stock, atLeast: 1, atMost: nil)) == [7])
            #expect(try await ids(backend, .numberRange(column: "Stock", set: stock, atLeast: nil, atMost: 0)) == [15])
            #expect(try await ids(backend, .numberRange(column: "Stock", set: stock, atLeast: -1, atMost: 10)) == [7, 15])
            #expect(try await ids(backend, .inSet(column: "Stock", set: stock)) == [7, 15])
            #expect(try await ids(backend, .numberRange(column: "Value", set: values, atLeast: 0, atMost: nil)).isEmpty) // unparsed values have no number
            try await backend.valueSet(stock, add: [CatalogValueSetEntry(.integer(4), number: 1000)]) // present: keeps its number
            #expect(try await ids(backend, .numberRange(column: "Stock", set: stock, atLeast: 1, atMost: 5)) == [7])
        case .countsOneStatement:
            let before = backend.statementCount
            let counts = try await backend.counts([
                CatalogCountRequest(schema: "dbo", table: "Parts"),
                CatalogCountRequest(schema: "dbo", table: "Parts", predicate: .text("dup", .unicodeFolded, columns: ["MPN"])),
                CatalogCountRequest(schema: "dbo", table: "Parts", predicate: .anyOf(column: "Stock", values: [.integer(0)])),
            ])
            #expect(counts == [3, 2, 1] && backend.statementCount - before == 1)
            let groupsBefore = backend.statementCount
            let groups = try await backend.groups([CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["MPN"], limit: 10), CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["Value", "Stock"], limit: 10)])
            #expect(groups.map(\.count) == [2, 3] && backend.statementCount - groupsBefore == 1)
            let pageBefore = backend.statementCount
            _ = try await page(backend, offset: 0, limit: 2)
            #expect(backend.statementCount - pageBefore == 1)
            #expect(try await backend.counts([]).isEmpty && backend.statementCount - pageBefore == 1)
        case .unknownNames:
            await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Nope", limit: 1)) }
            await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "other", table: "Parts", limit: 1)) }
            await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "dbo", table: "parts", limit: 1)) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .all, order: CatalogOrder(column: "Nope")) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .text("x", .binary, columns: ["mpn"])) }
            await #expect(throws: CatalogError.self) { try await ids(backend, .anyOf(column: "__swiftium_id", values: [.integer(7)])) }
            await #expect(throws: CatalogError.self) { try await backend.counts([CatalogCountRequest(schema: "dbo", table: "Nope")]) }
            await #expect(throws: CatalogError.self) { try await backend.groups([CatalogGroupRequest(schema: "dbo", table: "Parts", columns: ["Nope"], limit: 1)]) }
            await #expect(throws: CatalogError.self) { try await backend.distinct(schema: "dbo", table: "Parts", column: "Nope", notIn: nil, limit: 1) }
            await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 1, perGroup: CatalogPerGroup(columns: ["Nope"], limit: 1))) }
        }
        await backend.close()
    }
    static func page(_ backend: any CatalogBackend, offset: Int, limit: Int) async throws -> CatalogRows {
        try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", offset: offset, limit: limit))
    }
    static func ids(_ backend: any CatalogBackend, _ predicate: CatalogPredicate, order: CatalogOrder = .identity) async throws -> [Int64] {
        try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", predicate: predicate, order: order, limit: 1000)).rows.map(\.key.row)
    }
    /// The base fixture plus one varchar column per hostile name and one row (100 + index) holding that name in every hostile column.
    static func hostileFixture() throws -> URL {
        let url = try CatalogFixture.make()
        func literal(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
        func identifier(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var sql = ""
        for (index, name) in hostile.enumerated() {
            sql += "ALTER TABLE Parts ADD COLUMN \(identifier(name)) TEXT;"
            sql += "UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json_object('name',\(literal(name)),'ordinal',\(11 + index),'type','varchar','max_length',255,'nullable',json('true'),'collation','SQL_Latin1_General_CP1_CI_AI','codepage',1252)) WHERE key='tables';"
        }
        for (index, value) in hostile.enumerated() {
            sql += "INSERT INTO Parts(__swiftium_id,MPN,\(hostile.map(identifier).joined(separator: ","))) VALUES (\(100 + index),'H\(index)',\(Array(repeating: literal(value), count: hostile.count).joined(separator: ",")));"
        }
        try CatalogFixture.execute(url, sql: sql)
        return url
    }
}

private let openSQLite: CatalogBackendConformance.Open = { try SQLiteCatalogBackend(url: $0) }

@Test(arguments: CatalogBackendConformance.Case.allCases) func sqliteCatalogBackendConformance(_ test: CatalogBackendConformance.Case) async throws {
    try await CatalogBackendConformance.run(test, openSQLite)
}

/// DF-1217: a merged column sorts by the first non-empty field of its group: an empty Value falls back to the MPN.
@Test func sqliteSortsByTheFirstNonEmptyColumn() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "INSERT INTO Parts(__swiftium_id,MPN,Value) VALUES (300,'zzz','');")
    let backend = try SQLiteCatalogBackend(url: url)
    // Value: 7 'Café', 11 'second', 15 '' and NULL MPN (empty), 300 '' then MPN 'zzz'.
    #expect(try await CatalogBackendConformance.ids(backend, .all, order: CatalogOrder(column: "Value")) == [15, 300, 7, 11])
    #expect(try await CatalogBackendConformance.ids(backend, .all, order: CatalogOrder(column: "Value", alternates: ["MPN"])) == [15, 7, 11, 300])
    #expect(try await CatalogBackendConformance.ids(backend, .all, order: CatalogOrder(column: "Value", descending: true, alternates: ["MPN"])) == [300, 11, 7, 15])
    await #expect(throws: CatalogError.self) { try await CatalogBackendConformance.ids(backend, .all, order: CatalogOrder(column: "Value", alternates: ["Nope"])) }
    await backend.close()
}

/// A sort saved before `alternates` still decodes.
@Test func catalogSortDecodesWithoutAlternates() throws {
    let old = Data(#"{"column":"Supplier 1","direction":"ascending","mode":"binary"}"#.utf8)
    #expect(try JSONDecoder().decode(CatalogSort.self, from: old) == CatalogSort(column: "Supplier 1"))
}

private let backendTimingCatalog = ProcessInfo.processInfo.environment["SWIFTIUM_TIMING_CATALOG"]
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_TIMING"] == "1" && backendTimingCatalog != nil, "run with SWIFTIUM_TIMING=1 and SWIFTIUM_TIMING_CATALOG=<path>"))
func catalogBackendTiming() async throws {
    let source = URL(filePath: try #require(backendTimingCatalog))
    let root = FileManager.default.temporaryDirectory.appending(path: "backend-timing-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let catalog = root.appending(path: source.lastPathComponent)
    try FileManager.default.copyItem(at: source, to: catalog)
    let backend = try await PhaseTiming.measure("backend.open") { try SQLiteCatalogBackend(url: catalog) }
    let schema = try await PhaseTiming.measure("backend.counts") { try await backend.schema() }
    let table = schema.tables[try #require(schema.counts.indices.max { schema.counts[$0] < schema.counts[$1] })] // the largest table
    let request = CatalogRowRequest(schema: table.schema, table: table.name, limit: 200)
    _ = try await PhaseTiming.measure("backend.page.first") { try await backend.rows(request) }
    var search = request
    search.predicate = .text("10k", .unicodeFolded, columns: [])
    _ = try await PhaseTiming.measure("backend.page.search") { try await backend.rows(search) }
    var sort = request
    sort.order = CatalogOrder(column: table.columns[0].name, descending: true, folded: true)
    _ = try await PhaseTiming.measure("backend.page.sort") { try await backend.rows(sort) }
    PhaseTiming.note("backend.rows", schema.counts.reduce(0, +))
    await backend.close()
}
