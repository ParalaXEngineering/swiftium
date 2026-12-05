import Foundation
import Synchronization
import AltiumFormats
import SwiftiumModel
import SwiftiumSQL

/// Errors a caller tells apart (the session maps them to statuses).
public enum SQLServerCatalogError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Server error 229 (or 1088, which ALTER TABLE answers without the permission): the login lacks a permission on an object (the server's message names it).
    case permission(String)
    /// The connection failed during a commit, which is never retried. A re-read after reconnecting found the edit saved (true),
    /// not saved (false), or could not tell (nil).
    case commitInterrupted(saved: Bool?)
    public var description: String {
        switch self {
        case let .permission(message): "SQL Server permission denied: \(message)"
        case .commitInterrupted(saved: true): "The connection dropped during the save; the server shows the edit saved"
        case .commitInterrupted(saved: false): "The connection dropped during the save; the server shows the edit not saved"
        case .commitInterrupted(saved: nil): "The connection dropped during the save; whether it saved could not be checked"
        }
    }
}

/// A SQL Server catalog as a `CatalogBackend`: every read and write is one statement from the typed `SQLQuery` builders on one
/// `SQLServerConnection`. Nothing reaches disk: no disk cache (reads are cached in memory by `CachedCatalogBackend`), no identity file.
///
/// - Connection discipline: one request at a time, in arrival order. A read still queued when its task is cancelled throws
///   `CancellationError` without being sent (the caller cancels superseded type-ahead: latest wins). A request in flight runs to
///   completion (no TDS Attention). A write is never dropped or cancelled once queued. A read failing on `.closed`, `.transport` or
///   `.timeout` logs in again once and runs again; a commit is never retried: it reconnects, re-reads the rows and throws
///   `SQLServerCatalogError.commitInterrupted`.
/// - Identity: session handles, valid for this backend only. A row with a non-empty DbLib key unique on its page is located by the
///   key; any other row by its full image plus its occurrence on the page.
/// - Prior images: the exactly comparable columns (int types, bit, char/varchar/nchar/nvarchar, decimal/numeric) as BIN2 text, the
///   typed ones (float, real, date and time, GUID, money, text/ntext, values over 4,000 units) as their own type (`SQLPredicate.typed`),
///   plus the rowversion when the table has one. Identity, computed and rowversion columns are never inserted or updated.
public final class SQLServerCatalogBackend: CatalogBackend, Sendable {
    public let catalogID: UUID
    let state: Mutex<State>

    struct Signature: Hashable, Sendable {
        let schema, table: String
        let key: CatalogCell?
        let row: [CatalogCell]?
        let occurrence: Int
    }
    struct ValueSet: Sendable {
        let table: SQLTempTable
        /// The connection the temporary table was built on (-1: not built yet).
        var incarnation: Int
        var entries: [SQLTempValue]
    }
    /// What a login needs; `rediscover` swaps it when the DbLib's connection changed.
    struct Link: Sendable {
        let configuration: DbLibConnection
        let options: DatabaseConnectionOptions
        let trust: SQLServerTrust
    }
    struct State: Sendable {
        var link: Link
        var metadata: [String: Data]
        var connection: SQLServerConnection?
        var incarnation = 1
        var closed = false
        var busy = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var statements: Int
        var shapes: [SQLServerTableShape]
        var sets: [CatalogValueSetID: ValueSet] = [:]
        var handles: [Signature: Int64] = [:]
        var signatures: [Int64: Signature] = [:]
        var nextHandle: Int64 = 1
    }

    private init(_ found: Discovery) {
        catalogID = found.catalog.catalogID
        state = Mutex(State(link: found.link, metadata: found.metadata, connection: found.connection, statements: 2, shapes: found.shapes))
    }

    private struct Discovery {
        let link: Link
        let connection: SQLServerConnection
        let shapes: [SQLServerTableShape]
        let counts: [Int]
        let metadata: [String: Data]
        let catalog: ComponentCatalog
        var status: DatabaseConnectionStatus {
            .connected(host: link.configuration.endpoint.host, database: link.configuration.database, time: Date(), tables: shapes.count, rows: counts.reduce(0, +), encrypted: connection.encrypted)
        }
    }
    /// Reads the DbLib, logs in, discovers the enabled tables and counts their rows: two statements. The connection stays open.
    private static func discover(_ dbLib: URL, options: DatabaseConnectionOptions, catalogID: UUID) async throws -> Discovery {
        guard options.timeout.isFinite, options.timeout > 0, options.timeout <= 3600 else { throw DatabaseConnectionError.invalid("Invalid SQL timeout") }
        let (configuration, definition, dblib) = try DatabaseLibrary.input(dbLib)
        var options = options
        // An explicit one-shot approval (CLI/API) stays bound to this endpoint for every reconnect.
        if options.pinnedCertificateSHA256 != nil, options.pinnedCertificateEndpoint == nil { options.pinnedCertificateEndpoint = configuration.certificateEndpoint }
        let trust = try options.certificateTrust(for: configuration)
        let enabled = try DatabaseLibrary.enabledTables(definition)
        guard !enabled.isEmpty else { throw DatabaseConnectionError.invalid("The DbLib has no enabled table") }
        let connection = try await DatabaseLibrary.open(configuration, options: options, trust: trust)
        do {
            let shapes = try DatabaseLibrary.discoveredShapes(definition, in: try await connection.query(.columns(tables: enabled.map { SQLTableName(schema: $0.schema, table: $0.name) })))
            let counts = try Self.counts(try await connection.query(.counts(shapes.map { SQLCount(schema: $0.table.schema, table: $0.table.name) })), shapes.count)
            let tables = shapes.map(\.table), encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var metadata: [String: Data] = [:]
            func put<T: Encodable>(_ key: String, _ value: T) throws { metadata[key] = try encoder.encode(value) }
            try put("format", 1); try put("catalog_id", catalogID.uuidString); try put("database", configuration.database)
            try put("database_collation", "per-column display values"); try put("server_version", "TDS 7.4")
            try put("consistency", "Live SQL Server: each statement reads the committed rows of its own time")
            try put("library_root", "."); try put("tables", tables); try put("dblib", dblib)
            let catalog = try ComponentCatalog(catalogID: catalogID, tables: tables, dblib: dblib, metadata: metadata)
            return Discovery(link: Link(configuration: configuration, options: options, trust: trust), connection: connection, shapes: shapes, counts: counts, metadata: metadata, catalog: catalog)
        } catch { connection.close(); throw mapped(error) }
    }

    /// Reads the DbLib (credentials stay in memory), logs in, discovers the columns of the enabled tables (`SQLQuery.columns(tables:)`)
    /// and counts their rows in one statement: two statements, no row read, nothing written to disk. The catalog is rows-free: the
    /// discovered tables and the DbLib's sanitized mapping. Errors are raw (`SQLServerError`, `DatabaseConnectionError`,
    /// `SQLServerCatalogError`): the caller maps them with `DatabaseConnectionError.safe` before a UI or the CLI shows them.
    public static func connect(_ dbLib: URL, options: DatabaseConnectionOptions = .init()) async throws
        -> (backend: SQLServerCatalogBackend, catalog: ComponentCatalog, counts: [Int], status: DatabaseConnectionStatus) {
        let found = try await discover(dbLib, options: options, catalogID: UUID())
        return (backend: SQLServerCatalogBackend(found), catalog: found.catalog, counts: found.counts, status: found.status)
    }

    /// Refresh: reads the DbLib again (connection and mapping), logs in with it, discovers the tables and counts again (two statements)
    /// and swaps them in. A table whose shape or key changed loses its handles; value sets are rebuilt on the new connection. The
    /// catalog ID stays, so keys from before still resolve. On failure nothing changes.
    func rediscover(_ dbLib: URL) async throws -> (catalog: ComponentCatalog, counts: [Int], status: DatabaseConnectionStatus) {
        let found = try await Self.discover(dbLib, options: state.withLock { $0.link.options }, catalogID: catalogID)
        do {
            let old = try await exclusive(write: true) {
                state.withLock { s -> SQLServerConnection? in
                    func same(_ a: SQLServerTableShape, _ b: SQLServerTableShape) -> Bool { a.table == b.table && a.types == b.types && a.key == b.key }
                    let kept = Set(found.shapes.filter { new in s.shapes.contains { same($0, new) } }.map { $0.table.schema + "\u{0}" + $0.table.name })
                    s.signatures = s.signatures.filter { kept.contains($0.value.schema + "\u{0}" + $0.value.table) }
                    s.handles = s.handles.filter { kept.contains($0.key.schema + "\u{0}" + $0.key.table) }
                    let old = s.connection
                    s.link = found.link; s.metadata = found.metadata; s.shapes = found.shapes; s.connection = found.connection
                    s.incarnation += 1; s.statements += 2
                    return old
                }
            }
            old?.close()
            return (found.catalog, found.counts, found.status)
        } catch { found.connection.close(); throw error }
    }

    public var statementCount: Int { state.withLock { $0.statements } }
    public func columns(schema: String, table: String) -> [String]? { (try? shape(schema, table))?.table.columns.map(\.name) }
    public func numericColumns(schema: String, table: String) -> Set<String> {
        guard let shape = try? shape(schema, table) else { return [] }
        return Set(shape.table.columns.indices.filter { SQLServerTableShape.numbers.contains(shape.types[$0]) }.map { shape.table.columns[$0].name })
    }
    public var foldsUnicode: Bool { true }

    public func schema() async throws -> CatalogBackendSchema {
        let (tables, metadata) = state.withLock { ($0.shapes.map(\.table), $0.metadata) }
        return CatalogBackendSchema(tables: tables, counts: try await counts(tables.map { CatalogCountRequest(schema: $0.schema, table: $0.name) }), metadata: metadata)
    }

    public func rows(_ request: CatalogRowRequest) async throws -> CatalogRows {
        guard (1...10_000).contains(request.limit), request.offset >= 0 else { throw CatalogError.limit("page") }
        // Validated now; the shape is resolved again once the request holds the connection (a refresh may have swapped it while it queued).
        let first = try shape(request.schema, request.table)
        _ = try first.sorts(request.order)
        if let group = request.perGroup {
            guard !group.columns.isEmpty, (1...10_000).contains(group.limit) else { throw CatalogError.limit("rows per group") }
        }
        return try await read {
            let shape = try shape(request.schema, request.table), order = try shape.sorts(request.order)
            let perGroup = try request.perGroup.map { group -> (columns: [String], limit: Int) in
                for column in group.columns { _ = try shape.sortable(column) }
                return (group.columns, group.limit)
            }
            try await rebuild(Self.sets(in: request.predicate))
            let filter = try state.withLock { try Self.translate(request.predicate, shape, $0) }
            var page = try await select(shape, where: filter, order: order, offset: request.offset, limit: request.limit, perGroup: perGroup)
            // An empty page past the end: one more statement for the total (a first empty page is 0).
            if page.total == nil, request.offset > 0 { page.total = try await select(shape, where: filter, order: order, offset: 0, limit: 1, perGroup: perGroup).total }
            // A row request gets the handles it asked for; any other page assigns them by key or image, from the table's repeated keys
            // (the request's, read once per table load, else one statement now: a key repeated anywhere in the table never gets
            // a key handle, so two rows sharing it never share one).
            let owned: [(id: Int64, cells: [CatalogCell])]
            var counts: [CatalogCell: Int]?
            if case let .rows(ids) = request.predicate { owned = state.withLock { $0.claim(shape, ids, page.cells) } }
            else {
                if let known = request.duplicateKeys { counts = known } else { counts = try await duplicateKeys(shape) }
                let repeated = Set((counts ?? [:]).filter { $0.value > 1 }.keys)
                owned = zip(try state.withLock { try $0.assign(shape, page.cells, repeated: repeated) }, page.cells).map { ($0, $1) }
            }
            return CatalogRows(rows: owned.map { CatalogRecord(key: .init(catalog: catalogID, schema: shape.table.schema, table: shape.table.name, row: $0.id), cells: $0.cells) },
                               total: page.total ?? 0, duplicateKeyCounts: counts)
        }
    }

    public func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] {
        guard !requests.isEmpty else { return [] }
        _ = try requests.map { try shape($0.schema, $0.table) }
        return try await read {
            let shapes = try requests.map { try shape($0.schema, $0.table) }
            try await rebuild(requests.flatMap { Self.sets(in: $0.predicate) })
            let counts = try state.withLock { s in
                try zip(requests, shapes).map { SQLCount(schema: $0.schema, table: $0.table, where: try Self.translate($0.predicate, $1, s)) }
            }
            return try Self.counts(try await send(.counts(counts)), requests.count)
        }
    }

    public func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] {
        guard !requests.isEmpty else { return [] }
        // The shapes are resolved inside the request (see `rows`); this pass validates and may answer without a statement.
        func plan() throws -> (shapes: [SQLServerTableShape], indices: [[Int]], asked: [Int]) {
            let shapes = try requests.map { try shape($0.schema, $0.table) }
            let indices = try zip(requests, shapes).map { request, shape in
                guard (1...10_000).contains(request.limit), request.columns.count <= 3 else { throw CatalogError.limit("groups") }
                return try request.columns.map { try shape.index($0) }
            }
            // A request over a column SQL Server cannot group (text, ntext, image, xml) answers nothing, without a statement.
            let asked = requests.indices.filter { position in !indices[position].contains { SQLServerTableShape.unsortable.contains(shapes[position].types[$0]) } }
            return (shapes, indices, asked)
        }
        var result = Array(repeating: [CatalogGroupCount](), count: requests.count)
        guard !(try plan().asked.isEmpty) else { return result }
        return try await read {
            let (shapes, indices, asked) = try plan()
            let width = asked.map { indices[$0].count }.max() ?? 0
            guard !asked.isEmpty else { return result }
            try await rebuild(asked.flatMap { Self.sets(in: requests[$0].predicate) })
            let groups = try state.withLock { s in
                try asked.map { SQLGroup(schema: requests[$0].schema, table: requests[$0].table, where: try Self.translate(requests[$0].predicate, shapes[$0], s), columns: requests[$0].columns, limit: requests[$0].limit) }
            }
            for row in try await send(.groups(groups)).rows {
                guard row.count == width + 2, let at = try? Self.integer(row[0]), asked.indices.contains(at) else { throw CatalogError.invalid("SQL group row") }
                let index = asked[at]
                let values = try zip(indices[index], row[1...]).map { try shapes[index].keyCell($0, $1) }
                result[index].append(CatalogGroupCount(values: values, count: try Self.integer(row[width + 1])))
            }
            return result
        }
    }

    /// `[count, stamp]` per asked enabled table in one statement (`SQLQuery.changeStamp`): SELECT only, no admin right.
    public func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] {
        let asked = Set(tables)
        return try await read {
            let shapes = state.withLock { $0.shapes }.filter { asked.contains(CatalogTableKey(schema: $0.table.schema, table: $0.table.name)) }
            guard !shapes.isEmpty else { return [:] }
            let query = try SQLQuery.changeStamp(tables: shapes.map { shape in (shape.table.schema, shape.table.name, shape.rowversion.map { shape.table.columns[$0].name }) })
            var stamps: [CatalogTableKey: [Int64]] = [:]
            for row in try await send(query).rows {
                guard row.count == 3, let index = try? Self.integer(row[0]), shapes.indices.contains(index) else { throw CatalogError.invalid("SQL stamp row") }
                let stamp: Int64 = if case let .integer(value) = row[2] { value } else { 0 }
                stamps[CatalogTableKey(schema: shapes[index].table.schema, table: shapes[index].table.name)] = [Int64(try Self.integer(row[1])), stamp]
            }
            guard stamps.count == shapes.count else { throw CatalogError.invalid("SQL stamp row") }
            return stamps
        }
    }

    public func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        // 50,000 values of at most 900 bytes stay under the 64 MiB response cap.
        guard (1...50_000).contains(limit) else { throw CatalogError.limit("distinct") }
        _ = try shape(schema, table).sortable(column)
        return try await read {
            let shape = try shape(schema, table), index = try shape.sortable(column)
            try await rebuild(notIn.map { [$0] } ?? [])
            let set = try notIn.map { id in try state.withLock { try Self.table(id, $0) } }
            return try await send(.distinct(schema: schema, table: table, column: column, notIn: set, limit: limit)).rows.map { row in
                guard row.count == 1 else { throw CatalogError.invalid("SQL distinct row") }
                return try shape.keyCell(index, row[0])
            }
        }
    }

    public func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws {
        // ponytail: NULL never matches and a value over 450 UTF-16 units cannot be a value-set key (900 bytes), so neither is stored.
        let rows = add.compactMap { entry -> SQLTempValue? in
            switch entry.value {
            case .null: return nil
            case let .integer(number): return SQLTempValue(String(number), number: entry.number)
            case let .text(text): return text.utf16.count <= 450 ? SQLTempValue(text, number: entry.number) : nil
            }
        }
        try await read {
            state.withLock { s in
                if s.sets[id] == nil { s.sets[id] = ValueSet(table: SQLTempTable(UInt32(s.sets.count + 1)), incarnation: -1, entries: []) }
            }
            try await rebuild([id])
            let set = try state.withLock { s in try Self.set(id, s) }
            // ponytail: the entries are kept to rebuild the table after a reconnect, at most one million per set.
            guard set.entries.count + rows.count <= 1_000_000 else { throw CatalogError.limit("value set entries") }
            for start in stride(from: 0, to: rows.count, by: 20_000) { _ = try await send(.insertValues(set.table, Array(rows[start..<min(start + 20_000, rows.count)]))) }
            state.withLock { $0.sets[id]?.entries += rows }
        }
    }

    /// One batch (`SQLQuery.write`). A conflict row refuses with `CommandError.refused` and keeps the connection open. After the commit,
    /// one SELECT per table reads the inserted and updated rows back (DbLib key, else full row) for their handles and server-side values
    /// (identity, computed, rowversion); when the read-back fails the changes come back as sent.
    public func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        guard metadata.isEmpty else { throw CommandError.refused(reason: "A SQL Server catalog has no metadata table; mapping changes go to the DbLib") }
        guard !changes.isEmpty else { return [] }
        let shapes = try changes.map { try shape($0.schema, $0.table) }
        let batch = try SQLQuery.write(try zip(changes, shapes).map { try $1.change($0) })
        return try await exclusive(write: true) {
            let result: SQLResult
            // The connection first: a login that fails sent nothing, so it is a plain error, not an interrupted save.
            _ = try await live()
            do { result = try await send(batch) }
            catch let error as SQLServerError where Self.dropped(error) {
                let saved = try? await outcome(changes, shapes)
                // Landed: the handles follow the rows as after a reply (an inserted row gets its handle at the next page read).
                if saved == true {
                    state.withLock { s in
                        for (change, shape) in zip(changes, shapes) {
                            guard let id = change.row else { continue }
                            if let after = change.after { _ = try? s.move(id, to: after, shape) } else if let old = s.signatures.removeValue(forKey: id) { s.handles[old] = nil }
                        }
                    }
                }
                throw SQLServerCatalogError.commitInterrupted(saved: saved)
            } catch let SQLServerError.server(number, message) {
                throw CommandError.refused(reason: "SQL Server \(number): \(message)")
            }
            guard result.rows.count == 1, result.rows[0].count == 2, case let .text(status) = result.rows[0][0] else { throw CatalogError.invalid("SQL write reply") }
            if status == "conflict" {
                let index = (try? Self.integer(result.rows[0][1])) ?? 0
                throw CommandError.refused(reason: "Row \(index + 1) of this edit changed on the server since it was read; reload it and try again")
            }
            guard status == "ok" else { throw CatalogError.invalid("SQL write reply") }
            let fresh = (try? await readBack(changes, shapes)) ?? [:]
            return try state.withLock { s in
                try changes.enumerated().map { index, change in
                    guard let after = change.after else {
                        if let id = change.row, let old = s.signatures.removeValue(forKey: id) { s.handles[old] = nil }
                        return change
                    }
                    let cells = fresh[index] ?? after, shape = shapes[index]
                    let id = change.row == nil && change.before != nil ? try s.handle(shape.signature(cells)) : try s.move(change.row, to: cells, shape)
                    return CatalogRowChange(schema: change.schema, table: change.table, row: id, before: change.before, after: cells)
                }
            }
        }
    }

    /// DF-1114: the updates (whole-row prior images: a row changed since it was read is skipped) and the renames in one batch
    /// (`SQLQuery.migrate`). No metadata on SQL Server, and no handle bookkeeping: the session refreshes (re-discovers the tables) after.
    public func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        guard metadata.isEmpty else { throw CommandError.refused(reason: "A SQL Server catalog has no metadata table; mapping changes go to the DbLib") }
        let writes = try changes.map { try shape($0.schema, $0.table).change($0) }
        let batch = try SQLQuery.migrate(writes, renames: renames.map { ($0.schema, $0.table, $0.from, $0.to) })
        let result = try await exclusive(write: true) { () async throws -> SQLResult in
            do { return try await send(batch) }
            catch let SQLServerError.server(number, message) { throw CommandError.refused(reason: "SQL Server \(number): \(message)") }
        }
        let landed = Set(result.rows.compactMap { $0.first.flatMap { try? Self.integer($0) } })
        return changes.enumerated().map { index, change in
            landed.contains(index) ? change : CatalogRowChange(schema: change.schema, table: change.table, row: change.row, before: change.before, after: change.before)
        }
    }

    /// `ALTER TABLE ADD` a NULL column of the type `CatalogRoles.sqlServerColumn` gives its name (the column's own length is not
    /// used). It joins the shape as discovery would read it back. There is no metadata table to update on SQL Server.
    public func addColumn(schema: String, table: String, column: CatalogColumn) async throws {
        let shape = try shape(schema, table), new = CatalogRoles.sqlServerColumn(column.name)
        guard column.type == "varchar" else { throw CommandError.refused(reason: "A new SQL Server column is text") }
        guard !shape.table.columns.contains(where: { $0.name.lowercased() == column.name.lowercased() }) else { throw CommandError.refused(reason: "\(column.name) already exists in \(table)") }
        try await exclusive(write: true) {
            _ = try await send(.addColumns(schema: schema, table: table, columns: [new]))
            state.withLock { s in
                guard let index = s.shapes.firstIndex(where: { $0.table.schema == schema && $0.table.name == table }) else { return }
                let columns = s.shapes[index].table.columns
                s.shapes[index].table = CatalogTable(schema: schema, name: table, columns: columns + [CatalogColumn(name: column.name, ordinal: (columns.map(\.ordinal).max() ?? 0) + 1,
                    type: "varchar", max_length: -1, nullable: true, collation: "UTF8_DISPLAY", codepage: 65001,
                    sourceType: new.type == .date ? "date" : "nvarchar")])
                s.shapes[index].types.append(new.type == .date ? "date" : "nvarchar"); s.shapes[index].readOnly.append(false); s.shapes[index].identity.append(false)
                // Keyless handles hold a row one cell short now; the table's handles are dropped, as a changed shape does on refresh.
                s.signatures = s.signatures.filter { !($0.value.schema == schema && $0.value.table == table) }
                s.handles = s.handles.filter { !($0.key.schema == schema && $0.key.table == table) }
            }
        }
    }

    /// The table's DbLib key is written by the server and changes on a re-insert (identity or rowversion): a re-inserted row gets a new
    /// key (Q16). A computed key comes back the same from the same cells, so it does not count (DF-949).
    public func generatesKey(schema: String, table: String) -> Bool {
        guard let shape = try? shape(schema, table), let key = shape.key else { return false }
        return shape.identity[key] || shape.rowversion == key
    }
    /// The table's IDENTITY column, if any: a re-inserted row gets a new value there (the Q16 notice).
    public func identityColumn(schema: String, table: String) -> String? {
        guard let shape = try? shape(schema, table), let index = shape.identity.firstIndex(of: true) else { return nil }
        return shape.table.columns[index].name
    }

    /// Waits for the requests queued before (a write in progress finishes), then closes the connection.
    public func close() async {
        await acquire()
        defer { release() }
        state.withLock { s -> SQLServerConnection? in s.closed = true; let connection = s.connection; s.connection = nil; return connection }?.close()
    }

    // MARK: Connection discipline

    /// Number of requests waiting for the connection (tests).
    var queued: Int { state.withLock { $0.waiters.count } }
    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s in
                if s.busy { s.waiters.append(continuation); return false }
                s.busy = true; return true
            }
            if now { continuation.resume() }
        }
    }
    func release() {
        state.withLock { s -> CheckedContinuation<Void, Never>? in
            if s.waiters.isEmpty { s.busy = false; return nil }
            return s.waiters.removeFirst()
        }?.resume()
    }
    private func exclusive<T>(write: Bool, _ body: () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        if !write { try Task.checkCancellation() }
        guard !state.withLock({ $0.closed }) else { throw CatalogError.invalid("catalog backend is closed") }
        return try await body()
    }
    private func read<T>(_ body: () async throws -> T) async throws -> T {
        try await exclusive(write: false) {
            do { return try await body() }
            catch let error as SQLServerError where Self.dropped(error) { return try await body() }
        }
    }
    static func dropped(_ error: SQLServerError) -> Bool { [.closed, .transport, .timeout].contains(error) }
    static func mapped(_ error: any Error) -> any Error {
        if case let .server(number, message)? = error as? SQLServerError, number == 229 || number == 1088 { return SQLServerCatalogError.permission(message) }
        return error
    }
    private func live() async throws -> SQLServerConnection {
        if let connection = state.withLock({ $0.connection }) { return connection }
        let link = state.withLock { $0.link }
        let connection: SQLServerConnection
        do { connection = try await Task { try await DatabaseLibrary.open(link.configuration, options: link.options, trust: link.trust) }.value }
        // The dropped cases stay raw for the single retry; a login or open failure carries server text, so it is redacted here.
        catch let error as SQLServerError where Self.dropped(error) { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw DatabaseConnectionError.safe(error) }
        state.withLock { $0.connection = connection; $0.incarnation += 1 }
        return connection
    }
    private func send(_ query: SQLQuery) async throws -> SQLResult {
        let connection = try await live()
        state.withLock { $0.statements += 1 }
        do {
            // An unstructured task: the caller's cancellation never interrupts the request in flight (the client would close the connection).
            return try await Task { try await connection.query(query) }.value
        } catch {
            // The client closes the connection on any failed request; the next request logs in again.
            state.withLock { if $0.connection === connection { $0.connection = nil } }
            throw Self.mapped(error)
        }
    }
    /// Temporary tables live on one connection: after a reconnect a set is created again and its entries replayed before use.
    private func rebuild(_ ids: [CatalogValueSetID]) async throws {
        for id in Set(ids) {
            _ = try await live()
            let stale = try state.withLock { s -> ValueSet? in
                let set = try Self.set(id, s)
                return set.incarnation == s.incarnation ? nil : set
            }
            guard let stale else { continue }
            _ = try await send(.createValueTable(stale.table))
            for start in stride(from: 0, to: stale.entries.count, by: 20_000) {
                _ = try await send(.insertValues(stale.table, Array(stale.entries[start..<min(start + 20_000, stale.entries.count)])))
            }
            state.withLock { $0.sets[id]?.incarnation = $0.incarnation }
        }
    }

    // MARK: Statements

    private func shape(_ schema: String, _ table: String) throws -> SQLServerTableShape {
        guard let shape = state.withLock({ s in s.shapes.first { $0.table.schema == schema && $0.table.name == table } }) else {
            throw CatalogError.invalid("unknown table \(schema).\(table)")
        }
        return shape
    }
    /// One rows statement with the total (`COUNT_BIG(*) OVER ()`); the rowversion comes back as BIGINT text in its own cell.
    private func select(_ shape: SQLServerTableShape, where filter: SQLPredicate, order: [SQLSort], offset: Int = 0, limit: Int = 10_000,
                        perGroup: (columns: [String], limit: Int)? = nil) async throws -> (cells: [[CatalogCell]], total: Int?) {
        let result = try await send(.rows(schema: shape.table.schema, table: shape.table.name, columns: shape.selected, rowversion: shape.rowversion.map { shape.table.columns[$0].name },
                                          where: filter, order: order, offset: offset, limit: limit, total: true, perGroup: perGroup))
        let width = shape.table.columns.count + 1
        let cells = try result.rows.map { row in
            guard row.count == width else { throw CatalogError.invalid("SQL row width changed") }
            return try shape.cells(row)
        }
        return (cells, try result.rows.first.map { try Self.integer($0[width - 1]) })
    }
    public func duplicateKeys(schema: String, table: String) async throws -> [CatalogCell: Int]? {
        _ = try shape(schema, table)
        return try await read { try await duplicateKeys(try shape(schema, table)) }
    }
    /// The table's repeated DbLib keys with their row counts (keys absent count 1), in one `GROUP BY key HAVING COUNT_BIG(*) > 1`
    /// statement; nil when the table has no key or its key type is not exact (float, date, GUID, text, ...: never keyed, so the
    /// callers run their own GROUP BY). NULL and '' are not keys.
    /// ponytail: at most 1,000,000 repeated keys (the builder's TOP bound); a table with more already refuses every placement.
    private func duplicateKeys(_ shape: SQLServerTableShape) async throws -> [CatalogCell: Int]? {
        guard let key = shape.key, SQLServerTableShape.exact.contains(shape.types[key]) else { return nil }
        let name = shape.table.columns[key].name
        let result = try await send(.groups([SQLGroup(schema: shape.table.schema, table: shape.table.name, columns: [name], limit: 1_000_000, repeated: true)]))
        var counts: [CatalogCell: Int] = [:]
        for row in result.rows {
            guard row.count == 3 else { throw CatalogError.invalid("SQL group row") }
            let cell = try shape.keyCell(key, row[1]), count = try Self.integer(row[2])
            if count > 1, cell != .null, cell != .text("") { counts[cell] = count }
        }
        return counts
    }
    /// After a commit: the inserted and updated rows, by DbLib key or full row (typed matches, so the server's normalized values
    /// still match the cells as typed), matched to the changes in order.
    private func readBack(_ changes: [CatalogRowChange], _ shapes: [SQLServerTableShape]) async throws -> [Int: [CatalogCell]] {
        var found: [Int: [CatalogCell]] = [:], done = Set<String>()
        for shape in shapes where done.insert(shape.table.schema + "\u{0}" + shape.table.name).inserted {
            let members = changes.indices.filter { changes[$0].after != nil && shapes[$0].table == shape.table }
            guard !members.isEmpty else { continue }
            let rows = try await select(shape, where: .or(members.map { shape.locate(changes[$0].after!) }), order: try shape.sorts(.identity)).cells
            var used = Set<Int>()
            for index in members {
                let after = changes[index].after!
                // A keyed row matches only rows with its key (two updates leaving identical images never swap rows); one whose text
                // the server normalized another way still matches by its key.
                let keyed = shape.keyed(after)
                let matches = rows.indices.filter { !used.contains($0) && (!keyed || rows[$0][shape.key!] == after[shape.key!]) && shape.same(rows[$0], after) }
                let byKey = keyed ? rows.indices.first { !used.contains($0) && rows[$0][shape.key!] == after[shape.key!] } : nil
                // Identity order puts the oldest identical row first: an insert beside an identical row takes the newest match.
                guard let row = (changes[index].before == nil ? matches.last : matches.first) ?? byKey else { continue }
                used.insert(row); found[index] = rows[row]
            }
        }
        return found
    }
    /// After a drop during a commit (one transaction: all or nothing): every change is re-read with typed matches (the rowversion
    /// too when the table has one) and the verdicts must agree. A change the rows cannot decide leaves the outcome unknown (nil): an
    /// update or delete in a table without identity or rowversion whose before and after images both match a row, a delete whose
    /// image had identical twins on a page read before, an insert whose key or image a handle already held.
    private func outcome(_ changes: [CatalogRowChange], _ shapes: [SQLServerTableShape]) async throws -> Bool? {
        var verdict: Bool?
        for (change, shape) in zip(changes, shapes) {
            let decided: Bool?
            switch (change.before, change.after) {
            case let (nil, after?):
                let rows = try await select(shape, where: shape.locate(after), order: try shape.sorts(.identity)).cells
                guard rows.contains(where: { shape.same($0, after) }) else { decided = false; break }
                decided = state.withLock { $0.handles[shape.signature(after)] == nil } ? true : nil
            case let (before?, after):
                let rows = try await select(shape, where: .or([try shape.prior(before)] + (after.map { [shape.locate($0)] } ?? [])), order: try shape.sorts(.identity)).cells
                let gone = !rows.contains { row in shape.same(row, before) && (shape.rowversion.map { row[$0] == before[$0] } ?? true) }
                if shape.rowversion != nil || shape.identity.contains(true) { decided = gone }
                else if let after {
                    let present = rows.contains { shape.same($0, after) }
                    decided = gone == present ? gone : nil
                } else {
                    let twins = state.withLock { s in s.handles.keys.contains { $0.schema == shape.table.schema && $0.table == shape.table.name && $0.row == before && $0.occurrence > 0 } }
                    decided = gone ? true : twins ? nil : false
                }
            case (nil, nil): throw CatalogError.invalid("empty row change")
            }
            guard let decided, verdict == nil || verdict == decided else { return nil }
            verdict = decided
        }
        return verdict
    }

    static func integer(_ value: SQLValue) throws -> Int {
        guard case let .integer(number) = value, let result = Int(exactly: number) else { throw CatalogError.invalid("SQL count") }
        return result
    }
    static func counts(_ result: SQLResult, _ count: Int) throws -> [Int] {
        var counts = [Int?](repeating: nil, count: count)
        for row in result.rows {
            guard row.count == 2, let index = try? integer(row[0]), counts.indices.contains(index) else { throw CatalogError.invalid("SQL count row") }
            counts[index] = try integer(row[1])
        }
        return try counts.map { guard let count = $0 else { throw CatalogError.invalid("SQL count row") }; return count }
    }
    static func set(_ id: CatalogValueSetID, _ s: State) throws -> ValueSet {
        guard let set = s.sets[id] else { throw CatalogError.invalid("value set \(id.name) is not built") }
        return set
    }
    static func table(_ id: CatalogValueSetID, _ s: State) throws -> SQLTempTable { try set(id, s).table }
    static func sets(in predicate: CatalogPredicate) -> [CatalogValueSetID] {
        switch predicate {
        case let .numberRange(_, set, _, _), let .inSet(_, set): [set]
        case let .and(parts): parts.flatMap(sets(in:))
        case .all, .text, .anyOf, .rows: []
        }
    }
    static func translate(_ predicate: CatalogPredicate, _ shape: SQLServerTableShape, _ s: State) throws -> SQLPredicate {
        switch predicate {
        case .all: return .all
        case let .text(text, mode, columns):
            guard !text.unicodeScalars.contains("\0") else { throw CatalogError.invalid("search text contains NUL") }
            guard text.utf8.count <= 4096 else { throw CatalogError.limit("search text") }
            guard !text.isEmpty else { return .all }
            for column in columns { _ = try shape.index(column) }
            return .contains(text, mode == .binary ? .literal : .folded, columns: columns.isEmpty ? shape.searchable : columns, short: shape.short)
        case let .anyOf(column, values):
            guard values.count <= 10_000 else { throw CatalogError.limit("anyOf values") }
            let index = try shape.index(column)
            return .equals(column: column, values: values.map { shape.value($0, index) })
        case let .numberRange(column, set, atLeast, atMost):
            _ = try shape.index(column)
            return .numberRange(column: column, cache: try table(set, s), atLeast: atLeast, atMost: atMost)
        case let .inSet(column, set):
            _ = try shape.index(column)
            return .inSet(column: column, set: try table(set, s))
        case let .rows(ids):
            guard ids.count <= 10_000 else { throw CatalogError.limit("row identities") }
            let found = ids.compactMap { s.signatures[$0] }.filter { $0.schema == shape.table.schema && $0.table == shape.table.name && ($0.row?.count ?? shape.table.columns.count) == shape.table.columns.count }
            var terms = found.filter { $0.key == nil }.map { shape.matching($0.row ?? []) }
            let keys = found.compactMap(\.key)
            if let key = shape.key, !keys.isEmpty { terms.append(.equals(column: shape.table.columns[key].name, values: keys.map { shape.value($0, key) })) }
            return .or(terms)
        case let .and(parts): return .and(try parts.map { try translate($0, shape, s) })
        }
    }
}

extension SQLServerCatalogBackend.State {
    /// Handles for one page: by key when the key is non-empty and unique on the page and in the table (`repeated`: the page's keys the
    /// table holds more than once), else by full row and occurrence on the page.
    /// ponytail: identical keyless rows split by a page boundary share one handle; prior images keep writes safe.
    mutating func assign(_ shape: SQLServerTableShape, _ rows: [[CatalogCell]], repeated: Set<CatalogCell> = []) throws -> [Int64] {
        var keys: [CatalogCell: Int] = [:], seen: [[CatalogCell]: Int] = [:]
        if let key = shape.key { for row in rows { keys[row[key], default: 0] += 1 } }
        return try rows.map { row in
            if let key = shape.key, shape.keyed(row), keys[row[key]] == 1, !repeated.contains(row[key]) { return try handle(shape.signature(row)) }
            let occurrence = seen[row, default: 0]
            seen[row] = occurrence + 1
            return try handle(.init(schema: shape.table.schema, table: shape.table.name, key: nil, row: row, occurrence: occurrence))
        }
    }
    /// The requested handles with the rows that match them (a key, else the exact columns), in page order; identical keyless rows go
    /// to the handles in occurrence order. A handle no row matches is left out.
    func claim(_ shape: SQLServerTableShape, _ ids: [Int64], _ rows: [[CatalogCell]]) -> [(id: Int64, cells: [CatalogCell])] {
        var used = Set<Int>(), hits: [(row: Int, id: Int64)] = []
        let wanted = ids.compactMap { id in signatures[id].map { (id, $0) } }
            .filter { $0.1.schema == shape.table.schema && $0.1.table == shape.table.name }.sorted { $0.1.occurrence < $1.1.occurrence }
        for (id, signature) in wanted {
            let hit = rows.indices.first { row in
                guard !used.contains(row) else { return false }
                if let key = signature.key { return shape.key.map { rows[row][$0] == key } ?? false }
                // A signature of another width is from before a column change: no match.
                return signature.row.map { $0.count == shape.table.columns.count && shape.same(rows[row], $0) } ?? false
            }
            if let hit { used.insert(hit); hits.append((hit, id)) }
        }
        return hits.sorted { $0.row < $1.row }.map { ($0.id, rows[$0.row]) }
    }
    mutating func handle(_ signature: SQLServerCatalogBackend.Signature) throws -> Int64 {
        if let id = handles[signature] { return id }
        // ponytail: retain at most one million handles per backend; a larger session needs an owner-approved retention policy.
        guard handles.count < 1_000_000 else { throw CatalogError.limit("live identity map") }
        let id = nextHandle
        nextHandle += 1; handles[signature] = id; signatures[id] = signature
        return id
    }
    /// Moves a handle (nil: a new one) to a row's committed image: a key edit moves it to the new key value; an image another handle
    /// holds takes the next free occurrence.
    mutating func move(_ id: Int64?, to cells: [CatalogCell], _ shape: SQLServerTableShape) throws -> Int64 {
        if let id, let old = signatures.removeValue(forKey: id) { handles[old] = nil }
        var signature = shape.signature(cells)
        while handles[signature] != nil {
            signature = .init(schema: signature.schema, table: signature.table, key: nil, row: cells, occurrence: signature.key == nil ? signature.occurrence + 1 : 0)
        }
        guard let id else { return try handle(signature) }
        handles[signature] = id; signatures[id] = signature
        return id
    }
}

/// A discovered table: the catalog's view plus what only the backend uses.
struct SQLServerTableShape: Sendable {
    var table: CatalogTable
    /// INFORMATION_SCHEMA `DATA_TYPE`, lowercased, per column.
    var types: [String]
    /// Identity, computed or rowversion: never inserted or updated.
    var readOnly: [Bool]
    /// IDENTITY columns: a re-inserted row gets a new value there.
    var identity: [Bool]
    /// The DbLib key column (the table's single FieldType=0 mapping).
    var key: Int?
    /// Columns whose text fits NVARCHAR(4000): declared text of at most 4,000 characters, and integers (the search's cheaper cast).
    /// An added column is not listed (it searches as NVARCHAR(MAX)).
    var short: Set<String> = []
    var rowversion: Int? { types.firstIndex { $0 == "timestamp" || $0 == "rowversion" } }

    static let text: Set = ["char", "varchar", "nchar", "nvarchar", "text", "ntext", "sysname"]
    static let integers: Set = ["tinyint", "smallint", "int", "bigint"]
    /// Number types the rows deliver as text (`int` is an integer cell): ORDER BY sorted them by value.
    static let numbers: Set = ["tinyint", "smallint", "bigint", "decimal", "numeric", "money", "smallmoney", "float", "real"]
    static let unsortable: Set = ["text", "ntext", "image", "xml"]
    /// Types whose display text is exact under the BIN2 text key: the only key types, and the BIN2 terms of prior images.
    static let exact: Set = ["tinyint", "smallint", "int", "bigint", "bit", "char", "varchar", "nchar", "nvarchar", "sysname", "decimal", "numeric"]
    /// Types compared server-side as their own type (`SQLPredicate.typed`): their display text is not exact under BIN2. Any
    /// other type (xml, binary, image) stays out of prior images and matches.
    static let typed: Set = ["float", "real", "money", "smallmoney", "date", "datetime", "smalldatetime", "datetime2", "datetimeoffset", "time", "uniqueidentifier", "text", "ntext"]

    /// Every column but the rowversion, which the rows statement reads as BIGINT.
    var selected: [String] { table.columns.indices.filter { $0 != rowversion }.map { table.columns[$0].name } }
    /// Free-text search columns (Q6): text types and integers.
    var searchable: [String] { table.columns.indices.filter { Self.text.contains(types[$0]) || Self.integers.contains(types[$0]) }.map { table.columns[$0].name } }

    func index(_ name: String) throws -> Int {
        guard let index = table.columns.firstIndex(where: { $0.name == name }) else { throw CatalogError.invalid("unknown column \(name) in \(table.schema).\(table.name)") }
        return index
    }
    func sortable(_ name: String) throws -> Int {
        let index = try index(name)
        guard !Self.unsortable.contains(types[index]) else { throw CatalogError.invalid("\(name) is a \(types[index]) column: SQL Server cannot sort or group it") }
        return index
    }
    /// The order, then the identity tie-break: the DbLib key, then every sortable column in ordinal order (each column once).
    func sorts(_ order: CatalogOrder) throws -> [SQLSort] {
        func sort(_ index: Int, _ descending: Bool, _ folded: Bool, _ also: [String] = []) -> SQLSort {
            SQLSort(table.columns[index].name, descending: descending, collate: Self.text.contains(types[index]) ? (folded ? .folded : .binary) : nil, alsoColumns: also)
        }
        let lead = try order.column.map { [try sortable($0)] } ?? []
        // ponytail: only text columns join the first-non-empty key (NULLIF(c, '') needs one); a merged group is all text.
        let also = try order.alternates.filter { let i = try index($0); return Self.text.contains(types[i]) && !Self.unsortable.contains(types[i]) }
        var seen = Set(lead), result = lead.map { sort($0, order.descending, order.folded, Self.text.contains(types[$0]) ? also : []) }
        for index in [key].compactMap({ $0 }) + Array(table.columns.indices) where index != rowversion && !Self.unsortable.contains(types[index]) && seen.insert(index).inserted {
            result.append(sort(index, order.column == nil && order.descending, false))
        }
        return result
    }
    /// The value as written and compared: text a bit column shows as `true`/`false` goes back as a bit.
    func value(_ cell: CatalogCell, _ index: Int) -> SQLValue {
        switch cell {
        case .null: .null
        case let .integer(number): .integer(Int64(number))
        case let .text(text): types[index] == "bit" && (text == "true" || text == "false") ? .bool(text == "true") : .text(text)
        }
    }
    /// A BIN2 text key (`groups`, `distinct`) as the cell a row shows.
    func keyCell(_ index: Int, _ value: SQLValue) throws -> CatalogCell {
        guard case let .text(text) = value else {
            guard value == .null else { throw CatalogError.invalid("SQL key value") }
            return .null
        }
        if table.columns[index].type == "int" {
            guard let number = Int32(text) else { throw CatalogError.invalid("SQL int32 key") }
            return .integer(number)
        }
        return types[index] == "bit" ? .text(text == "1" ? "true" : text == "0" ? "false" : text) : .text(text)
    }
    /// Table cells from a rows statement row: the selected columns, the rowversion as BIGINT, the total last.
    func cells(_ row: [SQLValue]) throws -> [CatalogCell] {
        let version = rowversion
        return try table.columns.indices.map { index -> CatalogCell in
            if index == version {
                guard case let .integer(number) = row[table.columns.count - 1] else { throw CatalogError.invalid("SQL rowversion") }
                return .text(String(number))
            }
            return try DatabaseLibrary.cell(table.columns[index], row[version.map { index > $0 ? index - 1 : index } ?? index])
        }
    }
    /// One equality term: an exact column within the 4,000-unit key as BIN2 text, else as its own type (`typed`: non-text exact
    /// columns too, for cells the caller typed that the server normalizes); nil for a type the server cannot compare (xml, binary).
    func term(_ index: Int, _ cells: [CatalogCell], typed: Bool) -> SQLPredicate? {
        let type = types[index], cell = cells[index], name = table.columns[index].name
        if Self.exact.contains(type) {
            if (cell.text?.utf16.count ?? 0) > 4000 || (typed && !Self.text.contains(type)) { return .typed(column: name, type: type, value: value(cell, index)) }
            return .equals(column: name, values: [value(cell, index)])
        }
        return Self.typed.contains(type) ? .typed(column: name, type: type, value: value(cell, index)) : nil
    }
    /// Equality on every comparable column but the rowversion (`writable`: not identity or computed).
    func image(_ cells: [CatalogCell], writable: Bool = false, typed: Bool = false) -> [SQLPredicate] {
        table.columns.indices.compactMap { index in
            guard cells.indices.contains(index), index != rowversion, !(writable && readOnly[index]) else { return nil }
            return term(index, cells, typed: typed)
        }
    }
    /// A key column outside the exact types (float, date, GUID, ...) never equals its display text under BIN2: such a table is keyless.
    func keyed(_ cells: [CatalogCell]) -> Bool { key.map { Self.exact.contains(types[$0]) && cells[$0] != .null && cells[$0] != .text("") } ?? false }
    func signature(_ cells: [CatalogCell]) -> SQLServerCatalogBackend.Signature {
        keyed(cells) ? .init(schema: table.schema, table: table.name, key: cells[key!], row: nil, occurrence: 0)
            : .init(schema: table.schema, table: table.name, key: nil, row: cells, occurrence: 0)
    }
    /// A row as typed by the caller: by its DbLib key when it has one, else by every writable comparable column (typed matches).
    func locate(_ cells: [CatalogCell]) -> SQLPredicate {
        if keyed(cells), let key, let term = term(key, cells, typed: true) { return term }
        return matching(cells, writable: true, typed: true)
    }
    /// Equality on the comparable columns; no comparable column means no match (an empty `.and` would match the whole table).
    func matching(_ cells: [CatalogCell], writable: Bool = false, typed: Bool = false) -> SQLPredicate {
        let terms = image(cells, writable: writable, typed: typed)
        return terms.isEmpty ? .or([]) : .and(terms)
    }
    /// The same writable comparable cells; text the server normalizes (decimal, float, GUID) is compared by value.
    func same(_ a: [CatalogCell], _ b: [CatalogCell]) -> Bool {
        table.columns.indices.allSatisfy { readOnly[$0] || !(Self.exact.contains(types[$0]) || Self.typed.contains(types[$0])) || Self.equivalent(a[$0], b[$0], types[$0]) }
    }
    static func equivalent(_ a: CatalogCell, _ b: CatalogCell, _ type: String) -> Bool {
        if a == b { return true }
        guard let x = a.text, let y = b.text else { return false }
        switch type {
        case "decimal", "numeric", "money", "smallmoney": return Decimal(string: x).map { $0 == Decimal(string: y) } ?? false
        case "float", "real": return Double(x).map { $0 == Double(y) } ?? false
        case "uniqueidentifier": return x.caseInsensitiveCompare(y) == .orderedSame
        default: return false
        }
    }
    /// The prior image: every comparable column plus the rowversion.
    func prior(_ before: [CatalogCell]) throws -> SQLPredicate {
        var terms = image(before)
        if let version = rowversion {
            guard let number = before[version].text.flatMap({ Int64($0) }) else { throw CommandError.invalidArgument("\(table.columns[version].name): missing row version") }
            terms.append(.rowversion(column: table.columns[version].name, equals: number))
        }
        guard !terms.isEmpty else { throw CommandError.refused(reason: "\(table.name) has no column that can identify a row") }
        return .and(terms)
    }
    /// One change as a write: identity, computed and rowversion columns are left out (a changed value there is ignored, so an undo
    /// can send the committed image back). The prior image is `prior`. A DATE column takes `yyyy-mm-dd` text only (the definition
    /// types it `varchar`), so bad text fails here, not at the server.
    func change(_ change: CatalogRowChange) throws -> SQLChange {
        let columns = table.columns
        for cells in [change.before, change.after].compactMap({ $0 }) where cells.count != columns.count {
            throw CommandError.invalidArgument("\(table.schema).\(table.name): wrong field count")
        }
        if let after = change.after {
            for index in columns.indices where types[index] == "date" && change.before?[index] != after[index] {
                guard case let .text(text) = after[index] else { continue }
                guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { throw CommandError.invalidArgument("\(columns[index].name): expected a date as yyyy-mm-dd") }
            }
        }
        let writable = columns.indices.filter { !readOnly[$0] }
        switch (change.before, change.after) {
        case let (nil, after?):
            return .insert(schema: table.schema, table: table.name, values: writable.map { SQLAssignment(columns[$0].name, value(after[$0], $0)) })
        case let (before?, after?):
            let set = writable.filter { before[$0] != after[$0] }.map { SQLAssignment(columns[$0].name, value(after[$0], $0)) }
            guard !set.isEmpty else { throw CommandError.invalidArgument("\(table.name): the change writes nothing") }
            return .update(schema: table.schema, table: table.name, set: set, where: try prior(before))
        case let (before?, nil):
            return .delete(schema: table.schema, table: table.name, where: try prior(before))
        case (nil, nil):
            throw CommandError.invalidArgument("empty row change")
        }
    }
}

extension DatabaseLibrary {
    /// The login every SQL Server path shares: the encryption the options or the DbLib require, with the options' certificate trust.
    static func open(_ configuration: DbLibConnection, options: DatabaseConnectionOptions, trust: SQLServerTrust) async throws -> SQLServerConnection {
        try await SQLServerConnection.open(configuration.endpoint, login: configuration.login, database: configuration.database,
            encryption: options.encryption == .required || configuration.encryptionRequired ? .required : .allowUnencrypted,
            trust: trust, timeout: options.timeout)
    }
    /// The enabled DbLib tables in definition order with the schema the DbLib names (nil: whichever holds the table).
    static func enabledTables(_ definition: DbLibDefinition) throws -> [(name: String, schema: String?)] {
        func global(_ key: String) -> String? { definition.defaults.last { $0[0] == key }?[1] }
        let useTableSchema = !["false", "0", "no"].contains(global("usetableschemaname")?.lowercased() ?? "true")
        var used = Set<String>()
        return try definition.tables.filter { !["false", "0", "no"].contains($0.value("enabled")?.lowercased() ?? "true") }.map { table in
            guard let name = table.value("tablename"), !name.isEmpty, used.insert(name.lowercased()).inserted else {
                throw DatabaseConnectionError.invalid("Missing or colliding enabled DbLib tables")
            }
            let configured = useTableSchema ? table.value("schemaname").flatMap { $0.isEmpty ? nil : $0 } ?? global("schemaname") : global("schemaname")
            return (name, configured?.isEmpty == false ? configured : nil)
        }
    }
    static func discoveredTables(_ definition: DbLibDefinition, in discovered: SQLResult) throws -> [CatalogTable] {
        try discoveredShapes(definition, in: discovered).map(\.table)
    }
    /// The enabled tables with their discovered columns (`SQLQuery.columns`, or `columns(tables:)` with the identity and computed flags):
    /// SQL `int` and `varchar` kept as such, everything else a display `varchar`. A varchar's code page comes from its collation name
    /// (`_UTF8` 65001, Latin1_General and SQL_Latin1_General_CP1 1252, else 0, which refuses text edits as an unsupported code page).
    static func discoveredShapes(_ definition: DbLibDefinition, in discovered: SQLResult) throws -> [SQLServerTableShape] {
        func text(_ cell: SQLValue) -> String? { if case let .text(value) = cell { value } else { nil } }
        func flag(_ row: [SQLValue], _ index: Int) -> Bool { row.count > index && row[index] == .integer(1) }
        return try enabledTables(definition).map { name, configuredSchema in
            let candidates = discovered.rows.filter { $0.count >= 8 && text($0[1]) == name && (configuredSchema == nil || text($0[0]) == configuredSchema) }
            let schemas = Set(candidates.compactMap { text($0[0]) })
            guard schemas.count == 1, let schema = schemas.first, !candidates.isEmpty else { throw DatabaseConnectionError.invalid("Enabled DbLib table is missing or ambiguous") }
            var columns: [CatalogColumn] = [], types: [String] = [], readOnly: [Bool] = [], identity: [Bool] = [], short: Set<String> = []
            for column in candidates {
                guard let columnName = text(column[2]), let type = text(column[3])?.lowercased(), let nullable = text(column[4]),
                      case let .integer(position) = column[7], let ordinal = Int(exactly: position), ordinal > 0 else { throw DatabaseConnectionError.invalid("Invalid SQL column discovery") }
                guard ["YES", "NO"].contains(nullable) else { throw DatabaseConnectionError.invalid("Invalid SQL nullability") }
                let integer = type == "int", varchar = type == "varchar"
                let length: Int, collation: String?
                if varchar {
                    guard case let .integer(value) = column[5], value == -1 || (1...8000).contains(value), let name = text(column[6]) else { throw DatabaseConnectionError.invalid("Invalid SQL varchar metadata") }
                    length = Int(value); collation = name
                } else { length = -1; collation = integer ? nil : "UTF8_DISPLAY" }
                let codepage: Int? = integer ? nil : !varchar ? 65001 : collation!.uppercased().contains("_UTF8") ? 65001
                    : collation!.uppercased().hasPrefix("LATIN1_GENERAL") || collation!.uppercased().hasPrefix("SQL_LATIN1_GENERAL_CP1_") ? 1252 : 0
                columns.append(.init(name: columnName, ordinal: ordinal, type: integer ? "int" : "varchar", max_length: integer ? 4 : length,
                                     nullable: nullable == "YES", collation: collation, codepage: codepage, sourceType: type))
                if case let .integer(declared) = column[5], SQLServerTableShape.text.contains(type), (1...4000).contains(declared) { short.insert(columnName) }
                if SQLServerTableShape.integers.contains(type) { short.insert(columnName) }
                types.append(type); readOnly.append(flag(column, 8) || flag(column, 9) || type == "timestamp" || type == "rowversion"); identity.append(flag(column, 8))
            }
            let keys = definition.mappings.filter { $0.value("tablenameonly") == name && $0.value("fieldtype") == "0" }.compactMap { $0.value("fieldnameonly") }
            return SQLServerTableShape(table: .init(schema: schema, name: name, columns: columns), types: types, readOnly: readOnly, identity: identity,
                                       key: keys.count == 1 ? columns.firstIndex { $0.name == keys[0] } : nil, short: short)
        }
    }
    /// A wire value as the cell the catalog shows: SQL `int` as int32, every other type as display text.
    static func cell(_ column: CatalogColumn, _ value: SQLValue) throws -> CatalogCell {
        if value == .null {
            guard column.nullable else { throw DatabaseConnectionError.invalid("Unexpected SQL NULL") }
            return .null
        }
        if column.type == "int" {
            guard case let .integer(number) = value, let number = Int32(exactly: number) else { throw DatabaseConnectionError.invalid("SQL int32 value changed type") }
            return .integer(number)
        }
        switch value {
        case .null: return .null
        case let .text(value), let .decimal(value): return .text(value)
        case let .integer(value): return .text(String(value))
        case let .bool(value): return .text(value ? "true" : "false")
        case let .floating(value): return .text(String(value))
        }
    }
}
