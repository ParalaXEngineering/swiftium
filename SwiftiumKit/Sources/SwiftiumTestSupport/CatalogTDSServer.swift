import Foundation
import Network

/// N5's hand-built TDS peer extended for the multi-query N6 session and CLI checks.
public final class CatalogTDSServer: @unchecked Sendable {
    private let listener: NWListener
    private let executor = Executor()
    private let lock = NSLock()
    private let partKeys: (String, String)
    private let preloginDelay: Duration
    private var connections: [NWConnection] = []
    private var revision = 0
    private var requests: [String] = []
    private var batches: [String] = []
    private var conflict: Int?
    private var drop = false
    private let readOnlyColumns: Bool
    private let extrasRows: Int
    private let keyType: String
    private var noteColumn = false
    private var failLogin = false
    public var queries: [String] { lock.withLock { requests } }
    /// Write batches (`SQLQuery.write`) received, in order.
    public var writes: [String] { lock.withLock { batches } }
    public func changeRow() { lock.withLock { revision += 1 } }
    /// Another writer's change to one table (`Parts` or `Extras`): only that table's probe stamp moves; the rows stay.
    public func changeTable(_ name: String) { lock.withLock { tableRevisions[name, default: 0] += 1 } }
    private var tableRevisions: [String: Int] = [:]
    /// From now on the first Parts row answers under this key (a key edit applied on the server).
    public func renameFirstKey(_ key: String) { lock.withLock { firstKey = key } }
    private var firstKey: String?
    /// The next write batch answers `conflict` for this change index (one shot).
    public func conflictNext(change: Int) { lock.withLock { conflict = change } }
    /// The next request is logged, then its connection is dropped without a reply (one shot).
    public func dropNext() { lock.withLock { drop = true } }
    /// From now on Parts has a sixth column, `Note`, in discovery and in its rows (a column added on the server).
    public func addNoteColumn() { lock.withLock { noteColumn = true } }
    /// The next login is refused with error 18456 and a message that names the user and the password (one shot).
    public func failNextLogin() { lock.withLock { failLogin = true } }
    /// From now on a Parts rows statement honours its OFFSET/FETCH (by default every page answers every row).
    public func honourPaging() { lock.withLock { paging = true } }
    private var paging = false
    /// Logins completed so far.
    public var logins: Int { lock.withLock { loginCount } }
    private var loginCount = 0
    private init(partKeys: (String, String), preloginDelay: Duration, readOnlyColumns: Bool, extrasRows: Int, keyType: String) throws {
        self.partKeys = partKeys
        self.preloginDelay = preloginDelay
        self.readOnlyColumns = readOnlyColumns
        self.extrasRows = extrasRows
        self.keyType = keyType
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    /// `readOnlyColumns`: flagged discovery (`COLUMNPROPERTY`) gives Extras an identity `ID`, a computed `Total` and a rowversion `Version`
    /// around `Title`, and its rows carry them. `extrasRows`: identical Extras rows per answer. `keyType`: the discovered type of `Parts.MPN`.
    public static func start(partKeys: (String, String) = ("A", "B"), preloginDelay: Duration = .zero, readOnlyColumns: Bool = false, extrasRows: Int = 1, keyType: String = "nvarchar") async throws -> CatalogTDSServer {
        let server = try CatalogTDSServer(partKeys: partKeys, preloginDelay: preloginDelay, readOnlyColumns: readOnlyColumns, extrasRows: extrasRows, keyType: keyType)
        server.listener.newConnectionHandler = { connection in
            let revision = server.lock.withLock { server.connections.append(connection); return server.revision }
            connection.start(queue: server.executor.queue)
            Task(executorPreference: server.executor) { do { try await server.serve(connection, revision: revision) } catch { connection.cancel() } }
        }
        let ready = AsyncThrowingStream<Void, any Error> { continuation in
            server.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(()); continuation.finish()
                case let .failed(error), let .waiting(error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish(throwing: CancellationError())
                default: break
                }
            }
        }
        server.listener.start(queue: server.executor.queue)
        do {
            guard try await ready.first(where: { true }) != nil else { throw CancellationError() }
            return server
        }
        catch { server.close(); throw error }
    }
    public var endpoint: String { "127.0.0.1,\(listener.port!.rawValue)" }
    public func close() {
        listener.cancel()
        for connection in lock.withLock({ connections }) { connection.cancel() }
        listener.newConnectionHandler = nil
    }
    public func makeDbLib(in directory: URL, useTableSchema: Bool = true) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "SQL.DbLib")
        var text = """
        [OutputDatabaseLinkFile]
        Version=1.1
        [DatabaseLinks]
        ConnectionString=Provider=SQLOLEDB.1;Data Source=\(endpoint);Initial Catalog=parts;User ID=reader;Password="test;secret";Encrypt=No;
        UseTableSchemaName=\(useTableSchema ? "1" : "0")
        SchemaName=\(useTableSchema ? "ignored" : "dbo")
        [Table1]
        TableName=Parts
        SchemaName=\(useTableSchema ? "dbo" : "ignored")
        Enabled=True
        UserWhere=1
        UserWhereText=Stock > 500
        [Table2]
        TableName=Extras
        SchemaName=\(useTableSchema ? "dbo" : "ignored")
        Enabled=True
        [Table3]
        TableName=Disabled
        Enabled=False

        """
        let mappings = [("MPN", "MPN", "0"), ("Value", "Value", "1"), ("SymbolPath", "[Library Path]", "1"), ("Symbol", "[Library Ref]", "1")]
        for (index, mapping) in mappings.enumerated() {
            text += "[FieldMap\(index + 1)]\nOptions=FieldName=Parts.\(mapping.0)|TableNameOnly=Parts|FieldNameOnly=\(mapping.0)|FieldType=\(mapping.2)|ParameterName=\(mapping.1)|\n"
        }
        try Data(text.utf8).write(to: url)
        return url
    }
    private let done: [UInt8] = [0xfd] + [UInt8](repeating: 0, count: 12)
    private func utf16(_ value: String) -> [UInt8] { Array(value.data(using: .utf16LittleEndian)!) }
    private func word(_ value: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)] }
    private func field(_ name: String, integer: Bool = false, decimal: Bool = false, varchar: Bool = false) -> [UInt8] {
        [0, 0, 0, 0, 1, 0] + (integer ? [0x26, 4] : decimal ? [0x6a, 5, 9, 2] : varchar ? [0xa7, 255, 0, 9, 4, 0xd0, 0, 52] : [0xe7, 0x40, 0x1f, 9, 4, 0xd0, 0, 52]) + [UInt8(name.utf16.count)] + utf16(name)
    }
    private func result(_ names: [String], _ rows: [[String?]], integerColumns: Set<Int> = [], decimalColumn: Int? = nil, varcharColumn: Int? = nil) -> [UInt8] {
        var bytes: [UInt8] = [0x81] + word(names.count)
        for (index, name) in names.enumerated() { bytes += field(name, integer: integerColumns.contains(index), decimal: index == decimalColumn, varchar: index == varcharColumn) }
        for row in rows {
            bytes.append(0xd1)
            for (index, cell) in row.enumerated() {
                if index == decimalColumn {
                    if let cell {
                        let value = UInt32((Double(cell)! * 100).rounded())
                        bytes += [5, 1] + (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
                    } else { bytes.append(0) }
                } else if integerColumns.contains(index) {
                    if let cell, let value = Int32(cell) {
                        bytes += [4] + (0..<4).map { UInt8(truncatingIfNeeded: UInt32(bitPattern: value) >> ($0 * 8)) }
                    } else { bytes.append(0) }
                } else if let cell {
                    let value = index == varcharColumn ? Array(cell.utf8) : utf16(cell)
                    bytes += word(value.count) + value
                }
                else { bytes += [0xff, 0xff] }
            }
        }
        return bytes + done
    }
    private func serve(_ connection: NWConnection, revision: Int) async throws {
        _ = try await receive(connection, type: 0x12)
        // Task.sleep needs a cooperative worker even for a zero delay.
        if preloginDelay > .zero {
            let delay = preloginDelay.components
            await withCheckedContinuation { continuation in
                executor.queue.asyncAfter(deadline: .now() + Double(delay.seconds) + Double(delay.attoseconds) / 1e18) { continuation.resume() }
            }
        }
        try await send(connection, [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 255, 15, 0, 0, 0, 0, 0, 2])
        _ = try await receive(connection, type: 0x10)
        if lock.withLock({ defer { failLogin = false }; return failLogin }) {
            let message = utf16("Login failed for user 'reader' with password test;secret"), nothing: [UInt8] = [0]
            let body = [0x18, 0x48, 0, 0, 1, 14] + word(message.count / 2) + message + nothing + nothing + [0, 0, 0, 0]
            try await send(connection, [0xaa] + word(body.count) + body + [0xfd, 2, 0] + [UInt8](repeating: 0, count: 10))
            return
        }
        try await send(connection, [0xad, 10, 0, 1, 0x74, 0, 0, 4, 0, 15, 0, 0, 0] + done)
        lock.withLock { loginCount += 1 }
        // Serves until the client closes the connection (receive then throws).
        while true {
            let bytes = try await receive(connection, type: 1)
            guard bytes.count >= 22, let query = String(bytes: bytes.dropFirst(22), encoding: .utf16LittleEndian) else { throw Failure.protocolError }
            let dropped = lock.withLock {
                requests.append(query)
                if drop, query.hasPrefix("SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN;") { batches.append(query) }
                defer { drop = false }
                return drop
            }
            if dropped { connection.cancel(); return }
            // A rows statement asked for its total gets one more int column (the row count of the answer).
            let total = query.contains("COUNT_BIG(*) OVER ()")
            // A folded text filter (`LIKE N'%needle%'`, no escapes in the tests' needles) keeps the rows holding it in a cell.
            func filtered(_ rows: [[String?]], _ sql: String) -> [[String?]] {
                guard let start = sql.range(of: "LIKE N'%"), let end = sql[start.upperBound...].range(of: "%' ESCAPE") else { return rows }
                let needle = sql[start.upperBound..<end.lowerBound]
                return rows.filter { $0.contains { $0?.localizedCaseInsensitiveContains(needle) == true } }
            }
            let parts: () -> [[String?]] = { [self] in
                let first = [lock.withLock { firstKey } ?? partKeys.0, revision == 0 ? "10.25" : "20.50", "part.SchLib", "Symbol", "3"]
                let second: [String?] = [partKeys.1, nil, "part.SchLib", "Symbol", nil]
                // Refresh deliberately reverses server row order.
                let note = lock.withLock { noteColumn }, extra: [String?] = note ? ["n"] : []
                return (revision == 0 ? [first, second] : [second, first]).map { $0 + extra }
            }
            if query.hasPrefix("SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN;") {
                let change = lock.withLock { batches.append(query); defer { conflict = nil }; return conflict }
                let more: [UInt8] = [0xfd, 1] + [UInt8](repeating: 0, count: 11) // DONE with DONE_MORE
                // A real server announces the transaction with ENVCHANGE 8 (new descriptor) and ends it with 9 (commit) or 10 (rollback).
                let descriptor: [UInt8] = [8, 1, 0, 0, 0, 0, 0, 0, 0]
                let begin: [UInt8] = [0xe3, 11, 0, 8] + descriptor + [0]
                let end: [UInt8] = [0xe3, 11, 0, change == nil ? 9 : 10, 0] + descriptor
                try await send(connection, begin + more + more + end + result(["status", "change"], [[change == nil ? "ok" : "conflict", String(change ?? -1)]], integerColumns: [1]))
            } else if ["CREATE TABLE [#", "INSERT INTO [#", "ALTER TABLE"].contains(where: { query.contains($0) }) {
                try await send(connection, done)
            } else if query.contains("[INFORMATION_SCHEMA].[COLUMNS]") {
                let flags = query.contains("COLUMNPROPERTY")
                var rows: [[String?]] = []
                let note = lock.withLock { noteColumn }
                for (index, column) in [("MPN", keyType), ("Value", "decimal"), ("SymbolPath", "varchar"), ("Symbol", "nvarchar"), ("Stock", "int")].enumerated() {
                    rows.append(["dbo", "Parts", column.0, column.1, "YES", column.1 == "varchar" ? "255" : nil,
                        column.1 == "varchar" ? "SQL_Latin1_General_CP1_CI_AI" : nil, String(index + 1)])
                }
                if note { rows.append(["dbo", "Parts", "Note", "nvarchar", "YES", nil, nil, "6"]) }
                if flags { rows = rows.map { $0 + ["0", "0"] } }
                if flags, readOnlyColumns {
                    rows += [["dbo", "Extras", "ID", "int", "NO", nil, nil, "1", "1", "0"], ["dbo", "Extras", "Title", "nvarchar", "YES", nil, nil, "2", "0", "0"],
                             ["dbo", "Extras", "Total", "int", "YES", nil, nil, "3", "0", "1"], ["dbo", "Extras", "Version", "timestamp", "NO", nil, nil, "4", "0", "0"]]
                } else { rows.append(["dbo", "Extras", "Title", "nvarchar", "YES", nil, nil, "1"] + (flags ? ["0", "0"] : [])) }
                try await send(connection, result(["TABLE_SCHEMA", "TABLE_NAME", "COLUMN_NAME", "DATA_TYPE", "IS_NULLABLE", "CHARACTER_MAXIMUM_LENGTH", "COLLATION_NAME", "ORDINAL_POSITION"] + (flags ? ["", ""] : []),
                    rows, integerColumns: flags ? [5, 7, 8, 9] : [5, 7]))
            } else if query.contains("BINARY_CHECKSUM(*)") || query.contains("MAX(CAST(") {
                // The change probe (`SQLQuery.changeStamp`): each table's row count, and `changeRow`'s latest revision plus the
                // table's `changeTable` count as its stamp (the rows themselves change only on a new connection).
                let (stamp, tables) = lock.withLock { (self.revision, self.tableRevisions) }
                let rows = query.components(separatedBy: " UNION ALL ").enumerated().map { index, branch -> [String?] in
                    [String(index), branch.contains("[Parts]") ? "2" : "1", String(stamp + tables[branch.contains("[Parts]") ? "Parts" : "Extras", default: 0])]
                }
                try await send(connection, result(["", "", ""], rows, integerColumns: [0, 1, 2]))
            } else if query.hasPrefix("SELECT 0, COUNT_BIG(*)") {
                let rows = query.components(separatedBy: " UNION ALL ").enumerated().map { index, branch -> [String?] in
                    [String(index), branch.contains("[Parts]") ? String(filtered(parts(), branch).count) : branch.contains("[Extras]") ? String(filtered([["unmapped table"]], branch).count) : "0"]
                }
                try await send(connection, result(["", ""], rows, integerColumns: [0, 1]))
            } else if query.contains("COUNT_BIG(*) AS [n]"), query.contains("FROM [dbo].[Parts]") {
                // A page's duplicate-key count (`SQLQuery.groups`, one key column): each Parts key once, whatever the filter; two parts
                // under one key count 2.
                if query.contains("AS [v2]") { // the library reference pair (SymbolPath, Symbol): both parts share one
                    try await send(connection, result(["o", "v1", "v2", "n"], [["0", "part.SchLib", "Symbol", "2"]], integerColumns: [0, 3]))
                } else if partKeys.0.utf8.elementsEqual(partKeys.1.utf8) {
                    try await send(connection, result(["o", "v1", "n"], [["0", partKeys.0, "2"]], integerColumns: [0, 2]))
                } else {
                    try await send(connection, result(["o", "v1", "n"], [["0", partKeys.0, "1"], ["0", partKeys.1, "1"]], integerColumns: [0, 2]))
                }
            } else if query.hasPrefix("SELECT DISTINCT TOP"), query.contains("FROM [dbo].[Parts]") {
                // A range filter's distinct values (`SQLQuery.distinct`): the Parts values as text, whatever the value set already holds.
                try await send(connection, result([""], parts().compactMap { $0[1] }.map { [$0] }))
            } else if query.contains("FROM [dbo].[Parts]") {
                let more = lock.withLock { noteColumn } ? ["Note"] : [], all = filtered(parts(), query)
                var rows = all
                if lock.withLock({ paging }), let match = query.firstMatch(of: /OFFSET ([0-9]+) ROWS FETCH NEXT ([0-9]+) ROWS ONLY/), let offset = Int(match.1), let limit = Int(match.2) {
                    rows = Array(all.dropFirst(offset).prefix(limit))
                }
                try await send(connection, result(["MPN", "Value", "SymbolPath", "Symbol", "Stock"] + more + (total ? [""] : []), rows.map { $0 + (total ? [String(all.count)] : []) },
                                                  integerColumns: total ? [4, 5 + more.count] : [4], decimalColumn: 1, varcharColumn: 2))
            } else if query.contains("COUNT_BIG(*) AS [n]"), query.contains("FROM [dbo].[Extras]") {
                // A page's duplicate-key count over Extras (keyed by ID or Total in some tests): each value once, as the rows hold it.
                let values = query.contains("[r].[Total]") ? ["9"] : (0..<extrasRows).map { String(7 + $0) }
                try await send(connection, result(["o", "v1", "n"], values.map { ["0", $0, String(extrasRows / values.count)] }, integerColumns: [0, 2]))
            } else if query.contains("FROM [dbo].[Extras]") {
                // Flagged Extras rows differ by identity only (7, 8, ...): identical writable images with distinct server-side values.
                let names = readOnlyColumns ? ["ID", "Title", "Total", ""] : ["Title"]
                let rows: [[String?]] = (0..<extrasRows).map { readOnlyColumns ? [String(7 + $0), "unmapped table", "9", "1234"] : ["unmapped table"] }
                try await send(connection, result(names + (total ? [""] : []), rows.map { $0 + (total ? [String(extrasRows)] : []) },
                                                  integerColumns: Set(readOnlyColumns ? [0, 2, 3] : []).union(total ? [names.count] : [])))
            } else { throw Failure.protocolError }
        }
    }
    private func send(_ connection: NWConnection, _ bytes: [UInt8]) async throws {
        let length = bytes.count + 8
        let packet: [UInt8] = [4, 1, UInt8(length >> 8), UInt8(length & 255), 0, 0, 1, 0] + bytes
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(packet), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    private func receive(_ connection: NWConnection, type: UInt8) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while true {
            let header = try await read(connection, 8)
            guard header[0] == type, Int(header[2]) * 256 + Int(header[3]) >= 8 else { throw Failure.protocolError }
            bytes += try await read(connection, Int(header[2]) * 256 + Int(header[3]) - 8)
            if header[1] & 1 != 0 { return bytes }
        }
    }
    private func read(_ connection: NWConnection, _ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: Array(data)) }
                else { continuation.resume(throwing: Failure.protocolError) }
            }
        }
    }
    private enum Failure: Error { case protocolError }
    // Test callers can block cooperative workers; peer replies must remain runnable.
    private final class Executor: TaskExecutor {
        let queue = DispatchQueue(label: "SwiftiumTests.catalog-sql")
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job), executor = asUnownedTaskExecutor()
            queue.async { job.runSynchronously(on: executor) }
        }
    }
}
