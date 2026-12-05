import Foundation
import Synchronization
import SwiftiumModel

/// A Local SQLite catalog as a `CatalogBackend`: every read is one SQL statement on one long-lived connection.
///
/// Open: `ComponentCatalogReader.open(writable: true)` (file and header guards, defensive mode, `trusted_schema=OFF`, statement limits,
/// a work budget that stops on cancellation, `busy_timeout` 5 s, no held transaction) and `checkSchema`, the same schema rules as `read`
/// without its rows. Bounds per statement: the instruction budget and 64 MiB of decoded values. Identifiers: only tables and columns of
/// the opened schema, quoted; values: bound parameters only. Records carry the catalog ID of the metadata and `__swiftium_id`.
public final class SQLiteCatalogBackend: CatalogBackend, Sendable {
    public let catalogID: UUID
    let work: WorkBudget
    let engine: Mutex<SQLiteCatalogEngine>
    /// `read`'s limits with a 64 MiB decoded-byte cap, applied per statement.
    public static var defaultLimits: ComponentCatalogReader.Limits {
        var limits = ComponentCatalogReader.Limits()
        limits.decodedBytes = 64 * 1024 * 1024
        return limits
    }
    public init(url: URL, limits: ComponentCatalogReader.Limits = SQLiteCatalogBackend.defaultLimits) throws {
        let connection = try ComponentCatalogReader.open(url, limits: limits, writable: true)
        let opened = try SQLiteOpenState(url, connection) // before checkSchema: a later schema change is caught at the next write (+Write)
        let checked = try ComponentCatalogReader.checkSchema(connection)
        catalogID = checked.catalogID; work = connection.budget
        engine = Mutex(SQLiteCatalogEngine(connection: connection, catalogID: checked.catalogID, tables: checked.tables, metadata: checked.metadata))
        engine.withLock { $0.opened = opened }
    }
    /// Progress-handler calls on the connection (DF-882 test hook).
    public var progressSteps: Int { work.steps.load(ordering: .relaxed) }
    public var statementCount: Int { engine.withLock { $0.connection?.statements ?? 0 } }
    public func columns(schema: String, table: String) -> [String]? { engine.withLock { try? $0.table(schema, table) }?.columns.map(\.name) }
    public func schema() async throws -> CatalogBackendSchema { try engine.withLock { try $0.schema() } }
    public func rows(_ request: CatalogRowRequest) async throws -> CatalogRows { try engine.withLock { try $0.rows(request) } }
    public func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] { try engine.withLock { try $0.counts(requests) } }
    public func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { try engine.withLock { try $0.groups(requests) } }
    public func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        try engine.withLock { try $0.distinct(schema: schema, table: table, column: column, notIn: notIn, limit: limit) }
    }
    public func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws { try engine.withLock { try $0.valueSet(id, add: add) } }
    public func close() async { engine.withLock { $0.connection = nil } }
    public var stampsIgnoreOwnWrites: Bool { true }
    /// `PRAGMA data_version` for every table: it moves when another connection commits, never for this one's own commits (one statement).
    public func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] {
        guard !tables.isEmpty else { return [:] }
        let version = try engine.withLock { try SQLiteCatalogEngine.pragmaInt(try $0.live(), "data_version") }
        return Dictionary(tables.map { ($0, [version]) }, uniquingKeysWith: { a, _ in a })
    }
}

/// The connection and the opened schema, only ever touched under the backend's lock. `+Write` (lane L5a) extends it.
final class SQLiteCatalogEngine {
    var connection: Connection?
    let catalogID: UUID
    var tables: [CatalogTable]
    var metadata: [String: Data]
    /// Temporary tables of the value sets, by caller handle: `swiftium_set_<n>`, so no caller text reaches SQL.
    var sets: [CatalogValueSetID: String] = [:]
    var opened: SQLiteOpenState?
    init(connection: Connection, catalogID: UUID, tables: [CatalogTable], metadata: [String: Data]) {
        self.connection = connection; self.catalogID = catalogID; self.tables = tables; self.metadata = metadata
    }
    static let maxValues = 10_000

    func schema() throws -> CatalogBackendSchema {
        try refreshMetadataIfChanged()
        return CatalogBackendSchema(tables: tables, counts: try counts(tables.map { CatalogCountRequest(schema: $0.schema, table: $0.name) }), metadata: metadata)
    }
    func rows(_ request: CatalogRowRequest) throws -> CatalogRows {
        let connection = try live()
        guard (1...Self.maxValues).contains(request.limit), request.offset >= 0 else { throw CatalogError.limit("page") }
        let table = try self.table(request.schema, request.table)
        let names = [quote("__swiftium_id")] + table.columns.map { quote($0.name) }
        var binds: [SQLiteCell] = []
        let filter = try condition(request.predicate, table, &binds)
        let source = "FROM \(quote(table.name)) AS t WHERE " + filter
        let inner = try order(request.order, table, "t."), outer = try order(request.order, table, "s.")
        let base: String
        if let group = request.perGroup {
            guard group.limit >= 1, !group.columns.isEmpty else { throw CatalogError.limit("rows per group") }
            let partition = try group.columns.map { try column(table, $0) }.joined(separator: ", ")
            base = "SELECT " + names.map { "s." + $0 }.joined(separator: ", ") + ", COUNT(*) OVER () FROM (SELECT " + names.map { "t." + $0 }.joined(separator: ", ")
                + ", ROW_NUMBER() OVER (PARTITION BY \(partition) ORDER BY \(inner)) AS \"__swiftium_rank\" \(source)) AS s"
                + " WHERE s.\"__swiftium_rank\" <= ? ORDER BY " + outer
            binds.append(.integer(Int64(group.limit)))
        } else {
            base = "SELECT " + names.map { "t." + $0 }.joined(separator: ", ") + ", COUNT(*) OVER () \(source) ORDER BY " + inner
        }
        let raw = try connection.query(base + " LIMIT ? OFFSET ?", binds + [.integer(Int64(request.limit)), .integer(Int64(request.offset))])
        let records = try raw.map { row -> CatalogRecord in
            guard row.count == names.count + 1, case let .integer(id) = row[0], id > 0 else { throw CatalogError.invalid("row ID") }
            return CatalogRecord(key: .init(catalog: catalogID, schema: table.schema, table: table.name, row: id), cells: try ComponentCatalogReader.cells(table.columns, row.dropFirst().dropLast()))
        }
        if let total = raw.first?.last?.integer { return CatalogRows(rows: records, total: Int(total)) }
        // An empty page past the end: one more statement for the total (a first empty page is 0).
        guard request.offset > 0 else { return CatalogRows(rows: [], total: 0) }
        guard let total = try connection.query("SELECT COUNT(*) FROM (\(base))", binds).first?.first?.integer else { throw CatalogError.invalid("row count") }
        return CatalogRows(rows: [], total: Int(total))
    }
    /// One statement: a scalar `COUNT(*)` subquery per request (not `UNION ALL`, whose SQLite limit is 500 members).
    func counts(_ requests: [CatalogCountRequest]) throws -> [Int] {
        guard !requests.isEmpty else { return [] }
        let connection = try live()
        guard requests.count <= 1000 else { throw CatalogError.limit("count requests") }
        var binds: [SQLiteCell] = []
        let parts = try requests.map { request -> String in
            let table = try self.table(request.schema, request.table)
            let filter = try condition(request.predicate, table, &binds)
            return "(SELECT COUNT(*) FROM \(quote(table.name)) AS t WHERE \(filter))"
        }
        let raw = try connection.query("SELECT " + parts.joined(separator: ", "), binds)
        guard raw.count == 1, raw[0].count == requests.count else { throw CatalogError.invalid("counts") }
        return try raw[0].map { guard let n = $0.integer else { throw CatalogError.invalid("counts") }; return Int(n) }
    }
    /// One statement: a `UNION ALL` of one `GROUP BY` per request, each tagged with its index and padded with NULLs to the widest.
    func groups(_ requests: [CatalogGroupRequest]) throws -> [[CatalogGroupCount]] {
        guard !requests.isEmpty else { return [] }
        let connection = try live()
        guard requests.count <= 500 else { throw CatalogError.limit("group requests") } // SQLITE_LIMIT_COMPOUND_SELECT
        let width = requests.map(\.columns.count).max() ?? 0
        var binds: [SQLiteCell] = [], columns: [[CatalogColumn]] = []
        let parts = try requests.enumerated().map { index, request -> String in
            guard (1...Self.maxValues).contains(request.limit) else { throw CatalogError.limit("groups") }
            let table = try self.table(request.schema, request.table)
            let names = try request.columns.map { try column(table, $0) }
            columns.append(request.columns.map { name in table.columns.first { $0.name == name }! })
            let filter = try condition(request.predicate, table, &binds)
            var sql = "SELECT * FROM (SELECT " + (["\(index)"] + names + Array(repeating: "NULL", count: width - names.count) + ["COUNT(*)"]).joined(separator: ", ")
                + " FROM \(quote(table.name)) AS t WHERE " + filter
            if !names.isEmpty { sql += " GROUP BY " + names.joined(separator: ", ") + " ORDER BY " + names.joined(separator: ", ") }
            binds.append(.integer(Int64(request.limit)))
            return sql + " LIMIT ?)"
        }
        var result = Array(repeating: [CatalogGroupCount](), count: requests.count)
        for row in try connection.query(parts.joined(separator: " UNION ALL "), binds) {
            guard row.count == width + 2, let tag = row[0].integer, let index = Int(exactly: tag), result.indices.contains(index), let count = row[width + 1].integer else { throw CatalogError.invalid("group row") }
            let values = try zip(columns[index], row[1...]).map { try ComponentCatalogReader.cell($0, $1) }
            result[index].append(CatalogGroupCount(values: values, count: Int(count)))
        }
        return result
    }
    func distinct(schema: String, table name: String, column: String, notIn: CatalogValueSetID?, limit: Int) throws -> [CatalogCell] {
        let connection = try live()
        guard (1...50_000).contains(limit) else { throw CatalogError.limit("distinct") }
        let table = try self.table(schema, name), c = try self.column(table, column)
        let described = table.columns.first { $0.name == column }!
        var sql = "SELECT DISTINCT \(c) FROM \(quote(table.name)) AS t WHERE \(c) IS NOT NULL"
        if let notIn {
            let cache = quote(try set(notIn))
            sql += " AND NOT EXISTS (SELECT 1 FROM temp.\(cache) AS c WHERE c.value = CAST(\(c) AS TEXT))"
        }
        return try connection.query(sql + " ORDER BY \(c) LIMIT ?", [.integer(Int64(limit))]).map { row in
            guard row.count == 1 else { throw CatalogError.invalid("distinct") }
            return try ComponentCatalogReader.cell(described, row[0])
        }
    }
    /// `CREATE TEMP TABLE` on first use (in memory, never the file), then one transaction with one prepared insert of 500 rows per step
    /// (1,000 parameters, under SQLite's 32,766). One step per row, each row its own two-cell array, cost 0.054 s Debug per 50,000
    /// values, 0.027 s now; SQLite's own insert is about 0.01 s (DF-937).
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) throws {
        let connection = try live()
        let name: String
        if let known = sets[id] { name = known } else {
            name = "swiftium_set_\(sets.count + 1)"
            // WITHOUT ROWID: a probe by value is one b-tree search that also holds `number` (a rowid table adds a second search per row).
            _ = try connection.query("CREATE TEMP TABLE \(quote(name))(value TEXT PRIMARY KEY NOT NULL, number REAL) WITHOUT ROWID")
            sets[id] = name
        }
        var flat: [SQLiteCell] = []
        flat.reserveCapacity(add.count * 2)
        for entry in add {
            switch entry.value {
            case .null: continue
            case let .text(s): flat.append(.text(s))
            case let .integer(n): flat.append(.text(String(n))) // CAST(int AS TEXT) spelling
            }
            flat.append(entry.number.map { .real($0) } ?? .null)
        }
        guard !flat.isEmpty else { return }
        // The last chunk repeats its last row up to the statement's width; OR IGNORE drops the copies.
        let width = min(1000, flat.count)
        let chunks = stride(from: 0, to: flat.count, by: width).map { start in
            var chunk = Array(flat[start..<min(start + width, flat.count)])
            while chunk.count < width { chunk += chunk.suffix(2) }
            return chunk
        }
        _ = try connection.query("BEGIN")
        do {
            let values = Array(repeating: "(?, ?)", count: width / 2).joined(separator: ", ")
            try connection.run("INSERT OR IGNORE INTO temp.\(quote(name))(value, number) VALUES " + values, rows: chunks)
            _ = try connection.query("COMMIT")
        } catch { connection.rollback(); throw error }
    }

    func live() throws -> Connection {
        guard let connection else { throw CatalogError.invalid("catalog backend is closed") }
        return connection
    }
    func table(_ schema: String, _ name: String) throws -> CatalogTable {
        guard let table = tables.first(where: { $0.schema == schema && $0.name == name }) else { throw CatalogError.invalid("unknown table \(schema).\(name)") }
        return table
    }
    /// A column of the opened schema, qualified with the table alias `t` (a subquery's own names never capture it).
    func column(_ table: CatalogTable, _ name: String) throws -> String {
        guard table.columns.contains(where: { $0.name == name }) else { throw CatalogError.invalid("unknown column \(name) in \(table.schema).\(table.name)") }
        return "t." + quote(name)
    }
    func set(_ id: CatalogValueSetID) throws -> String {
        guard let name = sets[id] else { throw CatalogError.invalid("value set \(id.name) is not built") }
        return name
    }
    func quote(_ name: String) -> String { ComponentCatalogReader.quote(name) }
    func order(_ order: CatalogOrder, _ table: CatalogTable, _ alias: String) throws -> String {
        let identity = alias + quote("__swiftium_id")
        guard let name = order.column else { return identity + (order.descending ? " DESC" : "") }
        _ = try column(table, name)
        for other in order.alternates { _ = try column(table, other) }
        let key = order.alternates.isEmpty ? alias + quote(name)
            : "COALESCE(" + ([name] + order.alternates).map { "NULLIF(" + alias + quote($0) + ", '')" }.joined(separator: ", ") + ")"
        return key + (order.folded ? " COLLATE NOCASE" : "") + (order.descending ? " DESC" : "") + ", " + identity
    }
    func condition(_ predicate: CatalogPredicate, _ table: CatalogTable, _ binds: inout [SQLiteCell]) throws -> String {
        switch predicate {
        case .all: return "1"
        case let .text(text, mode, columns):
            guard !text.contains("\0") else { throw CatalogError.invalid("search text contains NUL") }
            guard text.utf8.count <= 4096 else { throw CatalogError.limit("search text") }
            guard !text.isEmpty else { return "1" }
            let pattern = mode == .binary ? text : "%" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
            return Self.balanced(try (columns.isEmpty ? table.columns.map(\.name) : columns).map { name in
                let c = try column(table, name)
                binds.append(.text(pattern))
                return mode == .binary ? "instr(\(c), ?) > 0" : "\(c) LIKE ? ESCAPE '\\'"
            }, "OR")
        case let .anyOf(name, values):
            guard values.count <= Self.maxValues else { throw CatalogError.limit("anyOf values") }
            let c = try column(table, name), known = values.filter { $0 != .null }
            var terms: [String] = []
            // IN applies the column's affinity and BINARY collation; NULL needs IS.
            if !known.isEmpty {
                terms.append("\(c) IN (" + Array(repeating: "?", count: known.count).joined(separator: ", ") + ")")
                binds += known.map { cell -> SQLiteCell in
                    if case let .integer(n) = cell { return .integer(Int64(n)) }
                    return .text(cell.text ?? "")
                }
            }
            if values.contains(.null) { terms.append("\(c) IS NULL") }
            return terms.isEmpty ? "0" : "(" + terms.joined(separator: " OR ") + ")"
        case let .numberRange(name, set, atLeast, atMost):
            let cache = quote(try self.set(set)), c = try column(table, name)
            // The set's matching values once per statement, then one probe per row: half the time of a per-row EXISTS on 100,000
            // values (DF-937). COLLATE BINARY: CAST keeps the column's declared collation, the set's `value` is BINARY.
            var sql = "CAST(\(c) AS TEXT) COLLATE BINARY IN (SELECT c.value FROM temp.\(cache) AS c WHERE 1"
            if let atLeast { sql += " AND c.number >= ?"; binds.append(.real(atLeast)) }
            if let atMost { sql += " AND c.number <= ?"; binds.append(.real(atMost)) }
            return sql + ")"
        case let .inSet(name, set):
            let cache = quote(try self.set(set)), c = try column(table, name)
            return "EXISTS (SELECT 1 FROM temp.\(cache) AS c WHERE c.value = CAST(\(c) AS TEXT))"
        case let .rows(ids):
            guard ids.count <= Self.maxValues else { throw CatalogError.limit("row identities") }
            guard !ids.isEmpty else { return "0" }
            binds += ids.map { SQLiteCell.integer($0) }
            return "t.\(quote("__swiftium_id")) IN (" + Array(repeating: "?", count: ids.count).joined(separator: ", ") + ")"
        case let .and(parts):
            return Self.balanced(try parts.map { try condition($0, table, &binds) }, "AND")
        }
    }
    /// Terms joined as a balanced tree, so a search over 1,000 columns stays within SQLite's expression depth limit (100).
    static func balanced(_ terms: [String], _ op: String) -> String {
        switch terms.count {
        case 0: return op == "OR" ? "0" : "1"
        case 1: return "(" + terms[0] + ")"
        default:
            let middle = terms.count / 2
            return "(" + balanced(Array(terms[..<middle]), op) + " \(op) " + balanced(Array(terms[middle...]), op) + ")"
        }
    }
}
