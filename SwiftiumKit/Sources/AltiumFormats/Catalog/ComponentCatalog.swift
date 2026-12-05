import Foundation
import Synchronization
import SwiftiumModel
import SwiftiumSQLite

/// The importer only reads ordinary tables. SQL from the file is never executed.
public enum ComponentCatalogReader {
    public struct Limits: Sendable {
        public var fileBytes = 64 * 1024 * 1024
        public var decodedBytes = 128 * 1024 * 1024
        public var rows = 1_000_000
        public var cells = 10_000_000
        public var instructions = 100_000_000
        public init() {}
    }
    /// The rows-free definition after every open check (`open`, `checkSchema`); rows are read through `SQLiteCatalogBackend`.
    public static func read(_ url: URL, limits: Limits = Limits(), document: DocumentID = DocumentID()) throws -> ComponentCatalog {
        let checked = try checkSchema(try open(url, limits: limits))
        return try ComponentCatalog(catalogID: checked.catalogID, tables: checked.tables, dblib: checked.dblib, metadata: checked.metadata, document: document)
    }
    /// What `checkSchema` accepted: the metadata and the tables it describes.
    struct CheckedSchema {
        let catalogID: UUID, tables: [CatalogTable], dblib: CatalogDbLib, metadata: [String: Data]
    }
    /// The schema-object and shape rules every opener of a Local SQLite catalog applies (`read` and `SQLiteCatalogBackend`), without
    /// reading rows: integrity, only STRICT AUTOINCREMENT ordinary tables (no trigger, view, index, virtual or extra table), metadata
    /// shape and JSON, and each table's `table_xinfo` matching its metadata columns.
    static func checkSchema(_ connection: Connection) throws -> CheckedSchema {
        func query(_ sql: String) throws -> [[SQLiteCell]] { try connection.query(sql) }
        guard try PhaseTiming.measure("reader.integrityCheck", { try query("PRAGMA integrity_check(1)") }) == [[.text("ok")]] else { throw CatalogError.invalid("integrity check") }
        let objects = try query("SELECT type,name,tbl_name,sql FROM sqlite_schema")
        guard objects.count <= 2005 else { throw CatalogError.limit("schema objects") }
        var physical = Set<String>(), autoIncrement = Set<String>()
        for row in objects {
            guard row.count == 4, let kind = row[0].text, let name = row[1].text, let table = row[2].text else { throw CatalogError.invalid("schema object") }
            if kind == "index", name == "sqlite_autoindex___swiftium_metadata_1", table == "__swiftium_metadata", row[3] == .null { continue }
            guard kind == "table", let sql = row[3].text else { throw CatalogError.invalid("executable schema object") }
            let words = schemaWords(sql)
            guard words.isDisjoint(with: ["VIRTUAL", "GENERATED", "CHECK", "REFERENCES", "DEFAULT"]) else { throw CatalogError.invalid("unsupported table definition") }
            if words.contains("AUTOINCREMENT") { autoIncrement.insert(name) }
            guard physical.insert(name).inserted else { throw CatalogError.invalid("duplicate table") }
        }
        guard physical.contains("__swiftium_metadata") else { throw CatalogError.invalid("metadata table missing") }
        func shape(_ name: String) throws -> [[SQLiteCell]] { try query("PRAGMA table_xinfo(\(quote(name)))") }
        let metaShape = try shape("__swiftium_metadata")
        guard metaShape.count == 2, metaShape[0].count == 7, metaShape[1].count == 7,
              metaShape[0][1] == .text("key"), metaShape[0][2] == .text("TEXT"), metaShape[0][5] == .integer(1), metaShape[0][6] == .integer(0),
              metaShape[1][1] == .text("value"), metaShape[1][2] == .text("TEXT"), metaShape[1][3] == .integer(1), metaShape[1][5] == .integer(0), metaShape[1][6] == .integer(0) else { throw CatalogError.invalid("metadata shape") }
        var metadata: [String: Data] = [:]
        for row in try query("SELECT key,value FROM __swiftium_metadata") {
            guard row.count == 2, let key = row[0].text, let value = row[1].text, metadata[key] == nil else { throw CatalogError.invalid("metadata key/value") }
            let data = Data(value.utf8)
            guard (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else { throw CatalogError.invalid("metadata JSON") }
            metadata[key] = data
        }
        let decoder = JSONDecoder()
        func field<T: Decodable>(_ key: String, _: T.Type = T.self) throws -> T {
            guard let data = metadata[key] else { throw CatalogError.invalid("missing metadata \(key)") }
            do { return try decoder.decode(T.self, from: data) } catch { throw CatalogError.invalid("metadata \(key)") }
        }
        guard try field("format", Int.self) == 1, let catalogID = UUID(uuidString: try field("catalog_id", String.self)) else { throw CatalogError.invalid("format/UUID") }
        for key in ["captured_utc", "database", "database_collation", "server_version", "consistency", "library_root"] { _ = try field(key, String.self) }
        let hash = try field("source_sha256", String.self)
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw CatalogError.invalid("source hash") }
        let tables = try field("tables", [CatalogTable].self), dblib = try field("dblib", CatalogDbLib.self)
        guard tables.count <= 1000, dblib.sections.count <= 10000, dblib.sections.allSatisfy({ $0.options.allSatisfy { $0.count == 2 } }) else { throw CatalogError.invalid("DbLib/schema bounds") }
        var names = Set<String>(), expected: Set<String> = ["__swiftium_metadata", "sqlite_sequence"]
        for table in tables {
            guard !table.schema.isEmpty, validName(table.name), !table.columns.isEmpty, table.columns.count <= 1023, names.insert(table.name.lowercased()).inserted else { throw CatalogError.invalid("table name/columns") }
            guard autoIncrement.contains(table.name) else { throw CatalogError.invalid("identity is not AUTOINCREMENT") }
            expected.insert(table.name)
            var columns = Set<String>()
            for (index, column) in table.columns.enumerated() {
                guard validName(column.name), columns.insert(column.name.lowercased()).inserted, column.ordinal > 0, (index == 0 || column.ordinal > table.columns[index - 1].ordinal),
                      (column.type == "int" && column.max_length == 4 && column.collation == nil && column.codepage == nil) || (column.type == "varchar" && (column.max_length == -1 || (1...8000).contains(column.max_length)) && column.collation != nil && column.codepage != nil) else { throw CatalogError.invalid("column metadata") }
            }
            let actual = try shape(table.name)
            guard actual.count == table.columns.count + 1, actual.allSatisfy({ $0.count == 7 }), actual[0][1] == .text("__swiftium_id"), actual[0][2] == .text("INTEGER"), actual[0][5] == .integer(1), actual[0][6] == .integer(0) else { throw CatalogError.invalid("identity column") }
            for (index, column) in table.columns.enumerated() {
                let c = actual[index + 1]
                guard c[1] == .text(column.name), c[2] == .text(column.type == "int" ? "INTEGER" : "TEXT"), c[3] == .integer(column.nullable ? 0 : 1), c[4] == .null, c[5] == .integer(0), c[6] == .integer(0) else { throw CatalogError.invalid("column shape") }
            }
        }
        // No views, triggers, virtual tables or extra ordinary tables are accepted.
        guard physical == expected || (tables.isEmpty && physical == ["__swiftium_metadata"]) else { throw CatalogError.invalid("unexpected/missing tables") }
        let strict = try query("PRAGMA table_list")
        for table in tables { guard strict.contains(where: { $0.count >= 6 && $0[1] == .text(table.name) && $0[2] == .text("table") && $0[5] == .integer(1) }) else { throw CatalogError.invalid("table is not STRICT") } }
        return CheckedSchema(catalogID: catalogID, tables: tables, dblib: dblib, metadata: metadata)
    }
    /// One stored row's cells typed by its metadata columns: the one value/type/nullability rule of every reader.
    static func cells(_ columns: [CatalogColumn], _ raw: ArraySlice<SQLiteCell>) throws -> [CatalogCell] {
        var cells: [CatalogCell] = []
        for (column, value) in zip(columns, raw) { cells.append(try cell(column, value)) }
        return cells
    }
    static func cell(_ column: CatalogColumn, _ value: SQLiteCell) throws -> CatalogCell {
        switch value {
        case .null where column.nullable: .null
        case let .text(s) where column.type == "varchar": .text(s)
        case let .integer(n) where column.type == "int" && n >= Int32.min && n <= Int32.max: .integer(Int32(n))
        default: throw CatalogError.invalid("row value/type/nullability")
        }
    }
    /// The open `read` and `SQLiteCatalogBackend` share: valid limits, a regular file of bounded size with a DELETE-journal header
    /// and no WAL sidecar, a defensive connection with bounded statement limits and a work budget that also stops on cancellation, and the
    /// logical size check. Read-only (`read`): `query_only` and one held transaction. Writable (the backend): no held transaction,
    /// so other processes can write between statements, `busy_timeout` 5 s, temporary tables in memory, and the budget and decoded-byte
    /// allowance reset for each statement of the long-lived connection. Dropping the connection closes it.
    static func open(_ url: URL, limits: Limits, writable: Bool = false) throws -> Connection {
        try Task.checkCancellation()
        guard limits.fileBytes > 0, limits.decodedBytes > 0, limits.rows > 0, limits.cells > 0, limits.instructions > 0 else { throw CatalogError.limit("invalid limits") }
        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let bytes = size.fileSize, bytes <= limits.fileBytes else { throw CatalogError.limit("file bytes") }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard !FileManager.default.fileExists(atPath: canonical.path + "-wal") else { throw CatalogError.invalid("WAL sidecar is unsupported") }
        let headerFile = try FileHandle(forReadingFrom: canonical)
        let header: Data
        do { defer { try? headerFile.close() }; header = try headerFile.read(upToCount: 100) ?? Data() }
        guard header.count == 100, header.starts(with: Data("SQLite format 3\0".utf8)), header[18] == 1, header[19] == 1 else { throw CatalogError.invalid("SQLite DELETE-journal header required") }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(canonical.path, &handle, (writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }; throw CatalogError.invalid("cannot open SQLite")
        }
        let connection = Connection(db: db, limits: limits, bytes: bytes, perStatement: writable)
        guard swiftium_sqlite_defensive(db) == SQLITE_OK else { throw CatalogError.invalid("SQLite defensive mode unavailable") }
        // Apple SQLite omits extension loading; this reader never enables extensions.
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(min(limits.decodedBytes, 16 * 1024 * 1024)))
        // The backend's rows add the identity, the window total and the perGroup rank to at most 1023 columns.
        sqlite3_limit(db, SQLITE_LIMIT_COLUMN, writable ? 1026 : 1024)
        sqlite3_limit(db, SQLITE_LIMIT_EXPR_DEPTH, 100)
        sqlite3_progress_handler(db, Int32(connection.budget.interval), { context in
            let budget = Unmanaged<WorkBudget>.fromOpaque(context!).takeUnretainedValue()
            budget.remaining -= budget.interval; budget.steps.add(1, ordering: .relaxed)
            return Task.isCancelled || budget.remaining <= 0 ? 1 : 0
        }, Unmanaged.passUnretained(connection.budget).toOpaque())
        _ = try connection.query("PRAGMA trusted_schema=OFF")
        if writable {
            _ = try connection.query("PRAGMA busy_timeout=5000")
            _ = try connection.query("PRAGMA temp_store=MEMORY")
        } else {
            _ = try connection.query("PRAGMA query_only=ON")
        }
        _ = try connection.query("PRAGMA cell_size_check=ON")
        _ = try connection.query("PRAGMA mmap_size=0")
        guard try connection.query("PRAGMA journal_mode") == [[.text("delete")]],
              !FileManager.default.fileExists(atPath: canonical.path + "-wal") else { throw CatalogError.invalid("only DELETE journal mode is supported") }
        if !writable { _ = try connection.query("BEGIN") }
        guard let pages = try connection.query("PRAGMA page_count").first?.first?.integer,
              let pageSize = try connection.query("PRAGMA page_size").first?.first?.integer,
              pages >= 0, pageSize > 0, pages <= Int64(limits.fileBytes) / pageSize else { throw CatalogError.limit("SQLite logical file bytes") }
        // The writer's growth cap: a commit past `fileBytes` fails with SQLITE_FULL and rolls back.
        if writable { _ = try connection.query("PRAGMA max_page_count=\(Int64(limits.fileBytes) / pageSize)") }
        return connection
    }
    // Ignore quoted identifiers/literals: a valid source column can itself be named "Default".
    private static func schemaWords(_ sql: String) -> Set<String> {
        let pattern = #""(?:[^"]|"")*"|'(?:[^']|'')*'|`(?:[^`]|``)*`|\[(?:[^\]]|\]\])*\]|[A-Za-z_][A-Za-z_0-9]*"#
        let expression = try! NSRegularExpression(pattern: pattern)
        return Set(expression.matches(in: sql, range: NSRange(sql.startIndex..., in: sql)).compactMap { match in
            guard let range = Range(match.range, in: sql) else { return nil }
            let token = String(sql[range])
            return token.first.map { "\"'`[".contains($0) } == false ? token.uppercased() : nil
        })
    }
    static func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    private static func validName(_ s: String) -> Bool { !s.isEmpty && !s.contains("\0") && !s.lowercased().hasPrefix("__swiftium_") && !s.lowercased().hasPrefix("sqlite_") }
}
/// A stored value, or a bound parameter (`real` binds only: a catalog stores no REAL value, and reading one is refused).
enum SQLiteCell: Equatable { case text(String), integer(Int64), real(Double), null
    var text: String? { if case let .text(s) = self { s } else { nil } }
    var integer: Int64? { if case let .integer(n) = self { n } else { nil } }
}
/// `remaining` is only touched under the connection's lock (the backend's Mutex); `steps` is atomic, so a test can read it during a statement.
final class WorkBudget: @unchecked Sendable { var remaining: Int; let interval: Int; let steps = Atomic<Int>(0); init(_ n: Int, interval: Int) { remaining = n; self.interval = interval } }
/// One guarded connection (`ComponentCatalogReader.open`) with its work budget and decoded-byte allowance; deinit removes the
/// progress handler (the budget it points at lives as long as this) and closes the database. `perStatement` restores both bounds
/// before each statement (the backend's long-lived connection); otherwise they bound the connection's whole life (`read`).
final class Connection {
    let db: OpaquePointer, limits: ComponentCatalogReader.Limits, bytes: Int, budget: WorkBudget, perStatement: Bool
    var remaining: Int
    /// Statements run on this connection (prepared and stepped), for the backend's statement counter.
    private(set) var statements = 0
    init(db: OpaquePointer, limits: ComponentCatalogReader.Limits, bytes: Int, perStatement: Bool = false) {
        self.db = db; self.limits = limits; self.bytes = bytes; self.perStatement = perStatement; remaining = limits.decodedBytes
        budget = WorkBudget(limits.instructions, interval: min(1000, limits.instructions))
    }
    deinit { sqlite3_progress_handler(db, 0, nil, nil); sqlite3_close(db) }
    /// Runs one statement; every value is a bound parameter (`?`, in text order).
    func query(_ sql: String, _ values: [SQLiteCell] = []) throws -> [[SQLiteCell]] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        return try step(statement)
    }
    /// Runs one prepared statement once per row of values (a batch insert); the caller owns the transaction.
    func run(_ sql: String, rows: [[SQLiteCell]]) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for values in rows {
            try bind(statement, values)
            _ = try step(statement)
            sqlite3_reset(statement)
        }
    }
    /// Ends a failed or cancelled transaction; no cancellation check, and SQLite may already have rolled back (the result is ignored).
    func rollback() { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
    private func prepare(_ sql: String) throws -> OpaquePointer {
        try Task.checkCancellation()
        if perStatement { budget.remaining = limits.instructions; remaining = limits.decodedBytes }
        statements += 1
        var statement: OpaquePointer?
        let preparation = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard preparation == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            try Task.checkCancellation()
            if budget.remaining <= 0 { throw CatalogError.limit("SQLite work") }
            throw CatalogError.invalid("SQLite statement")
        }
        return statement
    }
    private func bind(_ statement: OpaquePointer, _ values: [SQLiteCell]) throws {
        guard sqlite3_bind_parameter_count(statement) == Int32(values.count) else { throw CatalogError.invalid("SQLite parameter count") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1), status: Int32
            switch value {
            case .null: status = sqlite3_bind_null(statement, index)
            case let .integer(n): status = sqlite3_bind_int64(statement, index, n)
            case let .real(x): status = sqlite3_bind_double(statement, index, x)
            // utf8CString keeps interior NULs; its count includes the terminator, so an empty string binds as empty text, not NULL.
            case let .text(s): status = s.utf8CString.withUnsafeBufferPointer { sqlite3_bind_text(statement, index, $0.baseAddress, Int32($0.count - 1), transient) }
            }
            guard status == SQLITE_OK else { throw CatalogError.invalid("SQLite binding") }
        }
    }
    /// READONLY and CANTOPEN (extended codes too) mean no folder grant; an IOERR may be a real disk error, so it keeps SQLite's message.
    static func writeFailureReason(_ status: Int32, message: String) -> String? {
        switch status & 0xFF {
        case SQLITE_READONLY, SQLITE_CANTOPEN: return "The catalog could not be written: grant the folder to edit the catalog"
        case SQLITE_IOERR: return "The catalog could not be written (\(message)); if the folder is not granted, grant it to edit the catalog"
        default: return nil
        }
    }
    private func step(_ statement: OpaquePointer) throws -> [[SQLiteCell]] {
        var result: [[SQLiteCell]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else {
                try Task.checkCancellation()
                // Only the writable connection waits on locks (busy_timeout); another window or process holds the catalog.
                if perStatement, status & 0xFF == SQLITE_BUSY || status & 0xFF == SQLITE_LOCKED {
                    throw CommandError.refused(reason: "The catalog is being written by another window or process; try again")
                }
                // A sandbox that answered W_OK at open without a grant fails the first write here (journal or file).
                if perStatement, sqlite3_stmt_readonly(statement) == 0, let reason = Self.writeFailureReason(status, message: String(cString: sqlite3_errmsg(db))) {
                    throw CommandError.refused(reason: reason)
                }
                // The growth cap (`max_page_count`) fails an INSERT or the COMMIT with SQLITE_FULL; the transaction rolls back.
                if status & 0xFF == SQLITE_FULL {
                    throw CommandError.refused(reason: "The catalog would grow past its size limit; nothing was changed")
                }
                if budget.remaining <= 0 { throw CatalogError.limit("SQLite work") }
                throw CatalogError.invalid("SQLite read/integrity")
            }
            guard result.count < limits.rows + 1024 else { throw CatalogError.limit("query rows") }
            var row: [SQLiteCell] = []
            for i in 0..<sqlite3_column_count(statement) {
                remaining -= 16
                guard remaining >= 0 else { throw CatalogError.limit("decoded bytes") }
                switch sqlite3_column_type(statement, i) {
                case SQLITE_NULL: row.append(.null)
                case SQLITE_INTEGER: row.append(.integer(sqlite3_column_int64(statement, i)))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, i)); remaining -= count
                    guard remaining >= 0, let ptr = sqlite3_column_text(statement, i), let value = String(bytes: UnsafeBufferPointer(start: ptr, count: count), encoding: .utf8) else { throw CatalogError.invalid("UTF-8/decoded bytes") }
                    row.append(.text(value))
                default: throw CatalogError.invalid("unsupported SQLite storage type")
                }
            }
            result.append(row)
        }
        return result
    }
}
