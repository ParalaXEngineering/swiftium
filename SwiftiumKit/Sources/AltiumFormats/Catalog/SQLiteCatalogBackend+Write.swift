import Foundation
import Synchronization
import SwiftiumModel

/// Writes straight into the file: one `BEGIN IMMEDIATE ... COMMIT` per call, after the file identity and `schema_version` checks.
/// Every row change checks its prior image (every column `IS ?`, NULL-safe, BINARY); a conflict rolls the whole call back.
extension SQLiteCatalogBackend {
    /// Why the catalog opened read-only (no write access to its folder or file), else nil. Writes refuse with this reason.
    public var readOnlyReason: String? { engine.withLock { $0.opened?.readOnlyReason } }
    public func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        try engine.withLock { try $0.commit(changes, metadata: metadata) }
    }
    public func addColumn(schema: String, table: String, column: CatalogColumn) async throws {
        try engine.withLock { try $0.addColumn(schema: schema, table: table, column: column) }
    }
    public func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        try engine.withLock { try $0.migrate(changes, renames: renames, metadata: metadata) }
    }
}

/// What the backend remembers from its open: the file identity, `schema_version` read before `checkSchema`, and the read-only reason.
struct SQLiteOpenState {
    let path: String, device: dev_t, inode: ino_t, readOnlyReason: String?
    var schemaVersion: Int64
    /// `PRAGMA data_version` of this connection: it moves when another connection commits (DF-940), never for this one's own commits.
    var dataVersion: Int64
    init(_ url: URL, _ connection: Connection) throws {
        schemaVersion = try SQLiteCatalogEngine.schemaVersion(connection)
        dataVersion = try SQLiteCatalogEngine.pragmaInt(connection, "data_version")
        path = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard let identity = Self.identity(path) else { throw CatalogError.invalid("catalog file identity") }
        (device, inode) = identity
        // SQLite writes its -journal beside the file, so editing needs the folder too.
        // ponytail: access() is the grant test; a sandbox that answers W_OK without a folder grant surfaces at the first write instead.
        if access((path as NSString).deletingLastPathComponent, W_OK) != 0 { readOnlyReason = "The catalog folder is not writable: grant the folder to edit the catalog" }
        else if access(path, W_OK) != 0 { readOnlyReason = "The catalog file is read-only: make it writable to edit the catalog" }
        else { readOnlyReason = nil }
        // No query_only here: it would break the CREATE TEMP TABLE of value sets; `begin()` refuses every write with the reason.
    }
    static func identity(_ path: String) -> (dev_t, ino_t)? {
        var info = stat()
        return stat(path, &info) == 0 ? (info.st_dev, info.st_ino) : nil
    }
}

extension SQLiteCatalogEngine {
    static let protectedKeys: Set<String> = ["format", "catalog_id", "tables"]
    static func schemaVersion(_ connection: Connection) throws -> Int64 { try pragmaInt(connection, "schema_version") }
    static func pragmaInt(_ connection: Connection, _ name: String) throws -> Int64 {
        guard let value = try connection.query("PRAGMA \(name)").first?.first?.integer else { throw CatalogError.invalid(name) }
        return value
    }
    /// DF-940: another connection's commit (a `dblib` written by another window or process) moved `data_version`: re-read the metadata,
    /// and the tables when they are unchanged. A changed table set is left to the next write (it refuses there).
    func refreshMetadataIfChanged() throws {
        guard let connection, let opened else { return }
        let data = try Self.pragmaInt(connection, "data_version")
        guard data != opened.dataVersion else { return }
        let version = try Self.schemaVersion(connection)
        guard let checked = try? ComponentCatalogReader.checkSchema(connection), checked.catalogID == catalogID, checked.tables == tables else { return }
        metadata = checked.metadata
        self.opened?.dataVersion = data; self.opened?.schemaVersion = version
    }

    func commit(_ changes: [CatalogRowChange], metadata keys: [String: Data?]) throws -> [CatalogRowChange] {
        try Task.checkCancellation()
        // Everything is validated before the transaction.
        let tables = try changes.map { change -> CatalogTable in
            let table = try self.table(change.schema, change.table)
            guard change.row.map({ $0 > 0 }) ?? true else { throw CommandError.invalidArgument("invalid row identity") }
            switch (change.before, change.after) {
            // The shape only, as for a prior image: the caller checks new text against the row it came from (a duplicate or an undone
            // delete keeps legacy bytes unchanged, `CatalogSession.rowChanges`).
            case let (nil, after?): try ComponentCatalog.validate(after, table: table, prior: after)
            case let (before?, after?):
                guard change.row != nil else { throw CommandError.invalidArgument("an update needs its row") }
                try ComponentCatalog.validate(before, table: table, prior: before)
                try ComponentCatalog.validate(after, table: table, prior: before)
            case let (before?, nil):
                guard change.row != nil else { throw CommandError.invalidArgument("a delete needs its row") }
                try ComponentCatalog.validate(before, table: table, prior: before)
            case (nil, nil): throw CommandError.invalidArgument("a change needs a prior or a new image")
            }
            return table
        }
        for (key, value) in keys {
            guard !Self.protectedKeys.contains(key) else { throw CommandError.refused(reason: "The catalog metadata key \(key) cannot be changed") }
            guard let value else { continue }
            guard String(data: value, encoding: .utf8) != nil, (try? JSONSerialization.jsonObject(with: value, options: [.fragmentsAllowed])) != nil else {
                throw CommandError.invalidArgument("metadata \(key) is not JSON")
            }
        }
        guard !changes.isEmpty || !keys.isEmpty else { return [] }
        let connection = try begin()
        var result: [CatalogRowChange] = [], checked: ComponentCatalogReader.CheckedSchema?
        do {
            for (index, (change, table)) in zip(changes, tables).enumerated() {
                let identity = quote("__swiftium_id"), name = quote(table.name)
                let prior = Self.balanced(table.columns.map { quote($0.name) + " IS ? COLLATE BINARY" }, "AND")
                let sql: String, binds: [SQLiteCell]
                switch (change.before, change.after, change.row) {
                case let (before?, after?, row?):
                    sql = "UPDATE \(name) SET " + table.columns.map { quote($0.name) + "=?" }.joined(separator: ",") + " WHERE \(identity)=? AND \(prior) RETURNING \(identity)"
                    binds = after.map(Self.bind) + [.integer(row)] + before.map(Self.bind)
                case let (before?, nil, row?):
                    sql = "DELETE FROM \(name) WHERE \(identity)=? AND \(prior) RETURNING \(identity)"
                    binds = [.integer(row)] + before.map(Self.bind)
                case let (nil, after?, row):
                    // An explicit row re-inserts a deleted one (undo); a row already there is a conflict, not a constraint error.
                    let names = (row == nil ? [] : [identity]) + table.columns.map { quote($0.name) }
                    sql = "INSERT INTO \(name)(" + names.joined(separator: ",") + ") VALUES (" + Array(repeating: "?", count: names.count).joined(separator: ",") + ") ON CONFLICT DO NOTHING RETURNING \(identity)"
                    binds = (row.map { [SQLiteCell.integer($0)] } ?? []) + after.map(Self.bind)
                default: throw CommandError.invalidArgument("invalid change")
                }
                guard let id = try connection.query(sql, binds).first?.first?.integer else {
                    throw CommandError.refused(reason: change.before == nil
                        ? "Row \(index + 1) of this edit already exists in the catalog; reload it and try again"
                        : "Row \(index + 1) of this edit changed since it was read; reload it and try again")
                }
                result.append(change.before == nil ? CatalogRowChange(schema: change.schema, table: change.table, row: id, before: nil, after: change.after) : change)
            }
            for key in keys.keys.sorted() {
                if let value = keys[key] ?? nil { _ = try connection.query("INSERT OR REPLACE INTO __swiftium_metadata(key,value) VALUES (?,?)", [.text(key), .text(String(decoding: value, as: UTF8.self))]) }
                else { _ = try connection.query("DELETE FROM __swiftium_metadata WHERE key=?", [.text(key)]) }
            }
            // A value the reader refuses (a bad dblib, for example) refuses the whole call.
            if !keys.isEmpty { checked = try recheck(connection) }
            try checkIdentity()
            _ = try connection.query("COMMIT")
        } catch { connection.rollback(); throw error }
        if let checked { metadata = checked.metadata }
        return result
    }

    func addColumn(schema: String, table name: String, column: CatalogColumn) throws {
        try Task.checkCancellation()
        let table = try self.table(schema, name), folded = column.name.lowercased()
        guard column.nullable else { throw CommandError.refused(reason: "A new column must allow NULL") }
        // The name rules of `ComponentCatalog.apply(.addColumn)` (the reader's, plus SQL Server's 128-character bound).
        guard !column.name.isEmpty, column.name == column.name.trimmingCharacters(in: .whitespacesAndNewlines), column.name.utf16.count <= 128,
              !column.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !folded.hasPrefix("__swiftium_"), !folded.hasPrefix("sqlite_") else { throw CommandError.invalidArgument("invalid column name") }
        guard !table.columns.contains(where: { $0.name.lowercased() == folded }) else { throw CommandError.invalidArgument("column \(column.name) already exists") }
        guard table.columns.count < 1023 else { throw CommandError.refused(reason: "catalog column limit") }
        guard column.ordinal > (table.columns.last?.ordinal ?? 0) else { throw CommandError.invalidArgument("column ordinal") }
        // The column metadata rules of `checkSchema`.
        guard (column.type == "int" && column.max_length == 4 && column.collation == nil && column.codepage == nil)
            || (column.type == "varchar" && (column.max_length == -1 || (1...8000).contains(column.max_length)) && column.collation != nil && column.codepage != nil) else {
            throw CommandError.invalidArgument("column type metadata")
        }
        let widened = tables.map { $0.schema == schema && $0.name == name ? CatalogTable(schema: schema, name: name, columns: $0.columns + [column]) : $0 }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(widened)
        let connection = try begin()
        let checked: ComponentCatalogReader.CheckedSchema, version: Int64
        do {
            _ = try connection.query("ALTER TABLE \(quote(table.name)) ADD COLUMN \(quote(column.name)) " + (column.type == "int" ? "INTEGER" : "TEXT"))
            _ = try connection.query("UPDATE __swiftium_metadata SET value=? WHERE key='tables'", [.text(String(decoding: encoded, as: UTF8.self))])
            checked = try recheck(connection)
            guard checked.tables == widened else { throw CatalogError.invalid("added column metadata") }
            version = try Self.schemaVersion(connection)
            try checkIdentity()
            _ = try connection.query("COMMIT")
        } catch { connection.rollback(); throw error }
        tables = checked.tables; metadata = checked.metadata; opened?.schemaVersion = version
    }

    /// DF-1114 in one transaction: each changed cell is `UPDATE ... WHERE id AND column IS prior` (a cell changed since it was read is
    /// skipped), then `ALTER TABLE RENAME COLUMN`, the `tables` metadata in step, then `metadata` (the protected keys other than `tables`
    /// refused); the reader's schema check runs before the commit. Why `addColumn`'s path could not rename: `tables` is protected and the
    /// reader requires it to list the columns as the file has them, so both change in one transaction here.
    func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata keys: [String: Data?]) throws -> [CatalogRowChange] {
        try Task.checkCancellation()
        var renamed = tables
        for rename in renames {
            guard let index = renamed.firstIndex(where: { $0.schema == rename.schema && $0.name == rename.table }) else { throw CommandError.invalidArgument("unknown table \(rename.table)") }
            let table = renamed[index], folded = rename.to.lowercased()
            guard let column = table.columns.firstIndex(where: { $0.name == rename.from }) else { throw CommandError.invalidArgument("unknown column \(rename.from)") }
            // `addColumn`'s name rules.
            guard !rename.to.isEmpty, rename.to == rename.to.trimmingCharacters(in: .whitespacesAndNewlines), rename.to.utf16.count <= 128,
                  !rename.to.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !folded.hasPrefix("__swiftium_"), !folded.hasPrefix("sqlite_") else { throw CommandError.invalidArgument("invalid column name \(rename.to)") }
            guard !table.columns.contains(where: { $0.name.lowercased() == folded }) else { throw CommandError.invalidArgument("column \(rename.to) already exists") }
            var columns = table.columns
            let old = columns[column]
            columns[column] = CatalogColumn(name: rename.to, ordinal: old.ordinal, type: old.type, max_length: old.max_length, nullable: old.nullable,
                                            collation: old.collation, codepage: old.codepage, sourceType: old.sourceType)
            renamed[index] = CatalogTable(schema: table.schema, name: table.name, columns: columns)
        }
        for key in keys.keys where Self.protectedKeys.contains(key) { throw CommandError.refused(reason: "The catalog metadata key \(key) cannot be changed") }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(renamed)
        let connection = try begin()
        var written: [CatalogRowChange] = [], checked: ComponentCatalogReader.CheckedSchema, version: Int64
        do {
            for change in changes {
                guard let row = change.row, let before = change.before, let after = change.after, before.count == after.count,
                      let table = tables.first(where: { $0.schema == change.schema && $0.name == change.table }), table.columns.count == after.count else {
                    throw CommandError.invalidArgument("a naming update needs its row and both images")
                }
                try ComponentCatalog.validate(after, table: table, prior: before)
                var cells = before
                for index in after.indices where after[index] != before[index] {
                    let column = quote(table.columns[index].name)
                    let sql = "UPDATE \(quote(table.name)) SET \(column)=? WHERE \(quote("__swiftium_id"))=? AND \(column) IS ? COLLATE BINARY RETURNING 1"
                    if try !connection.query(sql, [Self.bind(after[index]), .integer(row), Self.bind(before[index])]).isEmpty { cells[index] = after[index] }
                }
                written.append(CatalogRowChange(schema: change.schema, table: change.table, row: row, before: before, after: cells))
            }
            for rename in renames {
                _ = try connection.query("ALTER TABLE \(quote(rename.table)) RENAME COLUMN \(quote(rename.from)) TO \(quote(rename.to))")
            }
            if !renames.isEmpty { _ = try connection.query("UPDATE __swiftium_metadata SET value=? WHERE key='tables'", [.text(String(decoding: encoded, as: UTF8.self))]) }
            for key in keys.keys.sorted() {
                if let value = keys[key] ?? nil { _ = try connection.query("INSERT OR REPLACE INTO __swiftium_metadata(key,value) VALUES (?,?)", [.text(key), .text(String(decoding: value, as: UTF8.self))]) }
                else { _ = try connection.query("DELETE FROM __swiftium_metadata WHERE key=?", [.text(key)]) }
            }
            checked = try recheck(connection)
            guard checked.tables == renamed else { throw CatalogError.invalid("renamed column metadata") }
            version = try Self.schemaVersion(connection)
            try checkIdentity()
            _ = try connection.query("COMMIT")
        } catch { connection.rollback(); throw error }
        tables = checked.tables; metadata = checked.metadata; opened?.schemaVersion = version
        return written
    }

    /// The checks before every write, then `BEGIN IMMEDIATE`; the caller owns the open transaction (it commits or rolls back).
    /// A changed `schema_version` reruns `checkSchema` inside the transaction (DF-880): a trigger, view or index added since the open
    /// refuses before any statement could fire it, and other tables refuse; the same tables adopt the new version and metadata.
    private func begin() throws -> Connection {
        let connection = try live()
        guard let opened else { throw CatalogError.invalid("catalog open state") }
        if let reason = opened.readOnlyReason { throw CommandError.refused(reason: reason) }
        try checkIdentity()
        _ = try connection.query("BEGIN IMMEDIATE")
        do {
            let version = try Self.schemaVersion(connection)
            let data = try Self.pragmaInt(connection, "data_version")
            if version != opened.schemaVersion || data != opened.dataVersion {
                let checked = try recheck(connection)
                guard checked.tables == tables else { throw CommandError.refused(reason: "The catalog's tables changed in another window or process; reopen it") }
                metadata = checked.metadata; self.opened?.schemaVersion = version; self.opened?.dataVersion = data
            }
        } catch { connection.rollback(); throw error }
        return connection
    }
    private func checkIdentity() throws {
        guard let opened else { throw CatalogError.invalid("catalog open state") }
        guard let identity = SQLiteOpenState.identity(opened.path), identity == (opened.device, opened.inode) else {
            throw CommandError.refused(reason: "The catalog file was replaced or moved since it was opened; reopen it")
        }
    }
    /// `checkSchema` inside a write transaction: a file the reader would refuse refuses the write.
    private func recheck(_ connection: Connection) throws -> ComponentCatalogReader.CheckedSchema {
        let checked: ComponentCatalogReader.CheckedSchema
        do { checked = try ComponentCatalogReader.checkSchema(connection) }
        catch let error as CatalogError { throw CommandError.refused(reason: "The catalog would no longer open (\(error)); reopen it") }
        guard checked.catalogID == catalogID else { throw CommandError.refused(reason: "The catalog's tables changed in another window or process; reopen it") }
        return checked
    }
    /// The read path's binding style (`anyOf`): int as integer, text as text.
    static func bind(_ cell: CatalogCell) -> SQLiteCell {
        switch cell { case let .integer(n): .integer(Int64(n)); case let .text(s): .text(s); case .null: .null }
    }
}
