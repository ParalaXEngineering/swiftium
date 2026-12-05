import Foundation
import Synchronization
import SwiftiumModel
import SwiftiumSQL

/// A `CatalogSession`'s backend: each table is read whole once (`TableSnapshot`, in memory, never on disk) and every `rows`, `counts`,
/// `groups` and `distinct` answer is computed from it, with no statement (owner 2026-11-22: "a cache means you load in memory then use
/// that; only reload the change if there is any"). Value sets live here too. Writes go straight to `base`.
///
/// - In-memory semantics: a `.unicodeFolded` text match is a substring after case folding, `.binary` a byte substring (`instr`), over
///   every column (an integer as its decimal text); a folded sort compares folded UTF-8 bytes, a binary one the bytes; NULL <
///   number < text; NULLs first ascending and last descending; alternates take the first non-empty column ('' counts as NULL); ties
///   by identity (the base's identity order). Folding follows the base (`foldsUnicode`): ASCII case on Local SQLite (`LIKE`,
///   `NOCASE`), Unicode case and accents on SQL Server (`CI_AI`). SQL Server's number columns read as text (decimal, money, float,
///   bigint: `numericColumns`) sort by value; its dates compare as their text.
///   ponytail: a folded sort is byte order after folding, not the server collation's linguistic order (punctuation weights).
/// - A table is dropped (and read again by its next read, only that table): by a probe whose stamp of the table differs from the last
///   one, after this session's write to it (`commit`, `addColumn`); every table by `schema` and `invalidate` (the session's Refresh).
///   A load that started before a drop of its table is not kept. Errors are never kept.
/// - Unknown stamp (`[]`): written by this session since its stamp (the write moves a SQL Server stamp too). A load of a table with
///   no known stamp reads one first and keeps it (a stamp read before the rows never misses a change), so an own write costs one
///   reload; with no load in between, the next probe reports the table changed once.
/// - Probe (`CatalogBackend.changeStamps`): only when the session asks (`probe`, on a user action: Place Part open, the Records page
///   open or its table picked, the app becoming active); a read never waits for one. A lost connection keeps the snapshots, any other
///   failure (a server error such as 8184, a timeout) drops the probed tables.
/// - ponytail: no memory bound: whole tables stay (the owner's library is about 10,000 rows); an LRU of tables if a catalog of
///   millions of rows shows up.
final class CachedCatalogBackend: CatalogBackend {
    let base: any CatalogBackend
    /// Rows per load statement (one progress step each); the repeated keys are one more statement per table load.
    static let chunk = 1000
    /// Load progress listeners (`progress()`): one event per stage and per chunk, never per row.
    private let listeners = Mutex<[UUID: AsyncStream<CatalogLoadProgress>.Continuation]>([:])
    func progress() -> AsyncStream<CatalogLoadProgress> {
        let (stream, continuation) = AsyncStream<CatalogLoadProgress>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.listeners.withLock { $0[id] = nil } }
        return stream
    }
    func emit(_ event: CatalogLoadProgress) { for listener in listeners.withLock({ Array($0.values) }) { listener.yield(event) } }
    /// The table's snapshot is in memory: its next read runs no statement (a first open shows no progress bar).
    func isLoaded(_ key: CatalogTableKey) -> Bool { state.withLock { $0.snapshots[key] != nil } }
    /// Reads every table of `keys` into memory one at a time through the shared load (a read of a table being prefetched joins its
    /// load; a read of another table queues behind one statement, not the whole list), reporting `.tables` k of n. A failed table is
    /// skipped (never retried here; its next read tries again); a lost connection or cancellation (close) stops the list.
    func prefetch(_ keys: [CatalogTableKey]) async {
        defer { emit(.init(table: nil, stage: .tables, read: keys.count, total: keys.count)) }  // also on cancel / lost connection: clears the bar
        for (n, key) in keys.enumerated() {
            if Task.isCancelled { return }
            emit(.init(table: nil, stage: .tables, read: n, total: keys.count))
            do { _ = try await snapshot(key.schema, key.table) }
            catch { if error is CancellationError || Self.connectionLost(error) { return } }
        }
    }

    private struct State {
        var generation = 0
        var tableGenerations: [CatalogTableKey: Int] = [:]
        var snapshots: [CatalogTableKey: TableSnapshot] = [:]
        var loads: [CatalogTableKey: (generation: Int, task: Task<TableSnapshot, any Error>)] = [:]
        var sets: [CatalogValueSetID: [CatalogCell: Double?]] = [:]
        var stamps: [CatalogTableKey: [Int64]] = [:]
        /// Probes in flight, this session's writes in flight and so far (`invalidating(write:)`).
        var probing = 0, writing = 0, writes = 0
        mutating func drop() { generation += 1; snapshots = [:]; loads = [:] }
        mutating func drop(_ tables: Set<CatalogTableKey>) {
            for table in tables { tableGenerations[table, default: 0] += 1; snapshots[table] = nil; loads[table] = nil }
        }
        /// Moves with every drop of the catalog or of one of `tables` (a sum of counters that only grow).
        func generation(_ tables: Set<CatalogTableKey>) -> Int { tables.reduce(generation) { $0 + tableGenerations[$1, default: 0] } }
    }
    private let state = Mutex(State())

    init(_ base: any CatalogBackend) { self.base = base }
    /// Bumped by every drop of the table: Place Part's range top-ups are skipped while it holds (`PartBackendCache`).
    func generation(schema: String, table: String) -> Int { state.withLock { $0.generation([CatalogTableKey(schema: schema, table: table)]) } }
    func invalidate() { state.withLock { $0.drop() } }
    /// Reads the stamps of `tables`; drops each table whose stamp differs from its last one and returns those tables (a table never
    /// read has nothing to compare with: its first stamp is silent; an unknown one counts as changed). A table the backend does not
    /// probe never changes. `idle`: no probe while another runs (returns none; the one in flight finds the change).
    @discardableResult func probe(_ tables: [CatalogTableKey], idle: Bool = false) async throws -> Set<CatalogTableKey> {
        guard !tables.isEmpty, let start = state.withLock({ s -> (writes: Int, unknown: Set<CatalogTableKey>)? in
            if idle, s.probing > 0 { return nil }
            s.probing += 1; return (s.writes, Set(tables.filter { s.stamps[$0] == [] }))
        }) else { return [] }
        let stamps: [CatalogTableKey: [Int64]]
        do { stamps = try await base.changeStamps(tables) } catch {
            state.withLock { s in
                s.probing -= 1
                if !(error is CancellationError), !Self.connectionLost(error) { s.drop(Set(tables)) }
            }
            throw error
        }
        return state.withLock { s -> Set<CatalogTableKey> in
            s.probing -= 1
            // Our own write ran or is running: the stamps may or may not hold it, so they are not kept (the write left them unknown: the next probe reports a change).
            guard s.writing == 0, s.writes == start.writes else { return [] }
            var dropped: Set<CatalogTableKey> = [], changed: Set<CatalogTableKey> = []
            for (table, stamp) in stamps {
                let old = s.stamps.updateValue(stamp, forKey: table)
                guard old != stamp else { continue }
                dropped.insert(table)
                if old?.isEmpty == false || start.unknown.contains(table) { changed.insert(table) }
            }
            s.drop(dropped)
            return changed
        }
    }
    /// The server could not be reached (the next read fails on its own); the snapshots stay.
    private static func connectionLost(_ error: any Error) -> Bool {
        error is DatabaseConnectionError || (error as? SQLServerError).map { [.closed, .transport].contains($0) } == true
    }

    /// The table's snapshot: kept, or one load shared by every read that needs it (a superseded read does not cancel it: the next
    /// read wants the same table).
    private func snapshot(_ schema: String, _ table: String) async throws -> TableSnapshot {
        let key = CatalogTableKey(schema: schema, table: table)
        let (kept, load) = state.withLock { s -> (TableSnapshot?, (generation: Int, task: Task<TableSnapshot, any Error>)?) in
            if let kept = s.snapshots[key] { return (kept, nil) }
            let generation = s.generation([key])
            if let load = s.loads[key], load.generation == generation { return (nil, load) }
            let base = base, stamp = s.stamps[key]?.isEmpty != false
            let load = (generation, Task { [weak self] in try await Self.load(base, key, stamp: stamp) { self?.emit($0) } })
            s.loads[key] = load
            return (nil, load)
        }
        if let kept { return kept }
        let result = await load!.task.result
        state.withLock { s in
            if s.loads[key]?.task == load!.task { s.loads[key] = nil }
            guard case let .success(snapshot) = result, s.generation([key]) == load!.generation else { return }
            s.snapshots[key] = snapshot
            if s.stamps[key]?.isEmpty != false { s.stamps[key] = snapshot.stamp ?? [] }
        }
        try Task.checkCancellation()
        return try result.get()
    }
    /// `stamp`: the table's stamp is read first (none known yet); one the server refuses (8184) stays unknown (`[]`), a lost
    /// connection fails the load. Then the repeated keys (one statement, SQL Server) and the rows in `chunk`-row pages in identity
    /// order (stable for offset paging); a total that moves between pages (another writer) reads the rows again once. `emit` gets
    /// each stage and, once per page, the rows read so far.
    private static func load(_ base: any CatalogBackend, _ key: CatalogTableKey, stamp read: Bool, emit: (CatalogLoadProgress) -> Void) async throws -> TableSnapshot {
        guard let columns = base.columns(schema: key.schema, table: key.table) else { throw CatalogError.invalid("unknown table \(key.schema).\(key.table)") }
        var stamp: [Int64]?
        if read {
            emit(.init(table: key, stage: .connecting))
            do { stamp = try await base.changeStamps([key])[key] } catch where error is CancellationError || connectionLost(error) { throw error } catch {}
        }
        emit(.init(table: key, stage: .duplicates))
        let counted = try await base.duplicateKeys(schema: key.schema, table: key.table)
        var records: [CatalogRecord] = [], total: Int?, reread = false
        while true {
            let found = try await base.rows(.init(schema: key.schema, table: key.table, offset: records.count, limit: chunk, duplicateKeys: counted))
            if let known = total, known != found.total, !reread { reread = true; records = []; total = nil; emit(.init(table: key, stage: .rows, read: 0, total: found.total)); continue }
            total = found.total
            records += found.rows
            emit(.init(table: key, stage: .rows, read: records.count, total: max(found.total, records.count)))
            if found.rows.count < chunk || records.count >= found.total { break }
        }
        emit(.init(table: key, stage: .building, read: records.count, total: records.count))
        let numeric = base.numericColumns(schema: key.schema, table: key.table)
        return TableSnapshot(records, columns: columns, numeric: Set(columns.indices.filter { numeric.contains(columns[$0]) }), unicode: base.foldsUnicode,
                             duplicateKeyCounts: counted, stamp: stamp)
    }
    /// The snapshots of `keys`, loaded side by side (SQL Server queues them on its one connection).
    private func snapshots(_ keys: [CatalogTableKey]) async throws -> [CatalogTableKey: TableSnapshot] {
        try await withThrowingTaskGroup(of: (CatalogTableKey, TableSnapshot).self) { group in
            for key in Set(keys) { group.addTask { (key, try await self.snapshot(key.schema, key.table)) } }
            return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }
    /// `write`: this session's own change also moves a SQL Server stamp, so the written tables' stamps become unknown: the next probe
    /// cannot tell our write from another writer's after it, and reports the table changed.
    private func invalidating<T>(write tables: Set<CatalogTableKey>?, _ body: () async throws -> T) async throws -> T {
        guard let tables else { defer { state.withLock { $0.drop() } }; return try await body() }
        state.withLock { $0.writing += 1 }
        defer {
            state.withLock { s in
                s.drop(tables)
                if !base.stampsIgnoreOwnWrites { for table in tables where s.stamps[table] != nil { s.stamps[table] = [] } }
                s.writing -= 1; s.writes += 1
            }
        }
        return try await body()
    }

    var stampsIgnoreOwnWrites: Bool { base.stampsIgnoreOwnWrites }
    var statementCount: Int { base.statementCount }
    func columns(schema: String, table: String) -> [String]? { base.columns(schema: schema, table: table) }
    func schema() async throws -> CatalogBackendSchema { try await invalidating(write: nil) { try await base.schema() } }
    /// The table's snapshot and the positions of every row `request` matches, in its order (no paging): Place Part reads them with the
    /// rows it keeps per snapshot (`TableSnapshot.partRows`).
    func positions(_ request: CatalogRowRequest) async throws -> (snapshot: TableSnapshot, rows: [Int]) {
        let snapshot = try await snapshot(request.schema, request.table), sets = state.withLock { $0.sets }
        return (snapshot, try snapshot.ordered(try snapshot.matches(request.predicate, sets), request.order, perGroup: request.perGroup))
    }
    /// The table's snapshot as the editors' display tables read it: every record, the column names and the snapshot's serial.
    func tableSnapshot(_ schema: String, _ table: String) async throws -> CatalogTableSnapshot {
        let snapshot = try await snapshot(schema, table)
        return CatalogTableSnapshot(serial: snapshot.serial, columns: base.columns(schema: schema, table: table) ?? [], records: snapshot.records)
    }
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows {
        guard request.limit >= 1, request.offset >= 0 else { throw CatalogError.limit("page") }
        let (snapshot, ordered) = try await positions(request)
        let page = ordered.dropFirst(request.offset).prefix(request.limit).map { snapshot.records[$0] }
        return CatalogRows(rows: page, total: ordered.count, duplicateKeyCounts: snapshot.duplicateKeyCounts)
    }
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] {
        let snapshots = try await snapshots(requests.map { CatalogTableKey(schema: $0.schema, table: $0.table) }), sets = state.withLock { $0.sets }
        return try requests.map { try snapshots[CatalogTableKey(schema: $0.schema, table: $0.table)]!.matches($0.predicate, sets).count }
    }
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] {
        guard requests.allSatisfy({ $0.limit >= 1 }) else { throw CatalogError.limit("groups") }
        let snapshots = try await snapshots(requests.map { CatalogTableKey(schema: $0.schema, table: $0.table) }), sets = state.withLock { $0.sets }
        var result: [[CatalogGroupCount]] = []
        // Place Part's facets share their predicates: each is evaluated once per call.
        var matched: [CatalogTableKey: [CatalogPredicate: [Int]]] = [:]
        for request in requests {
            let key = CatalogTableKey(schema: request.schema, table: request.table), snapshot = snapshots[key]!
            if let known = snapshot.wholeGroups.withLock({ $0[request] }) { result.append(known); continue }
            let columns = try request.columns.map { try snapshot.index($0) }
            let rows = try matched[key]?[request.predicate] ?? snapshot.matches(request.predicate, sets)
            matched[key, default: [:]][request.predicate] = rows
            var counts: [[CatalogCell]: Int] = [:]
            // Groups in first-row order (as a database's GROUP BY, no order is promised); past `limit`, the first ones by value (the
            // old GROUP BY ... ORDER BY).
            var order: [[CatalogCell]] = []
            if columns.count == 1 {
                // One column (facets, key counts): keyed by the cell, no array per row.
                var single: [CatalogCell: Int] = [:], first: [CatalogCell] = []
                for row in rows {
                    let cell = snapshot.records[row].cells[columns[0]]
                    if single.updateValue((single[cell] ?? 0) + 1, forKey: cell) == nil { first.append(cell) }
                }
                if first.count > request.limit { first = Self.smallest(first, request.limit) }
                order = first.map { [$0] }
                for cell in first { counts[[cell]] = single[cell] }
            } else {
                for row in rows {
                    let values = columns.map { snapshot.records[row].cells[$0] }
                    if counts[values] == nil { order.append(values) }
                    counts[values, default: 0] += 1
                }
            }
            if order.count > request.limit {
                order.sort { a, b in zip(a, b).lazy.map { TableSnapshot.compare($0, $1, folded: false) }.first { $0 != 0 }.map { $0 < 0 } ?? false }
            }
            let groups = order.prefix(request.limit).map { CatalogGroupCount(values: $0, count: counts[$0]!) }
            if request.predicate == .all { snapshot.wholeGroups.withLock { $0[request] = groups } }
            result.append(groups)
        }
        return result
    }
    /// The `limit` smallest of distinct `cells`, ascending (`TableSnapshot.compare`, bytes), without sorting them all: a facet keeps
    /// 201 of a column's thousands of values. Each cell past the first `limit` costs one compare unless it enters the kept ones.
    static func smallest(_ cells: [CatalogCell], _ limit: Int) -> [CatalogCell] {
        var kept: [CatalogCell] = []
        for cell in cells {
            if kept.count == limit, TableSnapshot.compare(cell, kept[limit - 1], folded: false) >= 0 { continue }
            var low = 0, high = kept.count
            while low < high { let mid = (low + high) / 2; if TableSnapshot.compare(kept[mid], cell, folded: false) < 0 { low = mid + 1 } else { high = mid } }
            kept.insert(cell, at: low)
            if kept.count > limit { kept.removeLast() }
        }
        return kept
    }
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        guard (1...50_000).contains(limit) else { throw CatalogError.limit("distinct") }
        let snapshot = try await snapshot(schema, table), index = try snapshot.index(column)
        let known = try notIn.map { id in try state.withLock { s in
            guard let set = s.sets[id] else { throw CatalogError.invalid("value set \(id.name) is not built") }
            return set
        } } ?? [:]
        var seen = Set<CatalogCell>(), values: [CatalogCell] = []
        for record in snapshot.records where values.count < limit {
            let cell = record.cells[index]
            guard let text = TableSnapshot.setKey(cell), known[text] == nil, seen.insert(cell).inserted else { continue }
            values.append(cell)
        }
        return values
    }
    /// In memory only: the predicates that name a set are evaluated here.
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws {
        state.withLock { s in
            var set = s.sets[id] ?? [:]
            for entry in add { if let text = TableSnapshot.setKey(entry.value), set[text] == nil { set[text] = .some(entry.number) } }
            s.sets[id] = set
        }
    }
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        try await invalidating(write: Set(changes.map { CatalogTableKey(schema: $0.schema, table: $0.table) })) { try await base.commit(changes, metadata: metadata) }
    }
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws {
        try await invalidating(write: [CatalogTableKey(schema: schema, table: table)]) { try await base.addColumn(schema: schema, table: table, column: column) }
    }
    /// A rename changes the column set: every table is dropped (`nil`), not only the written ones.
    func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        try await invalidating(write: nil) { try await base.migrate(changes, renames: renames, metadata: metadata) }
    }
    func close() async { invalidate(); await base.close() }
    func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] { try await base.changeStamps(tables) }
}

/// A step of a table's first read into memory (`CatalogSession.loadProgress`), or of the background read of every table after
/// connect (`.tables`: `read` of `total` tables, no `table`).
public struct CatalogLoadProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable { case connecting, duplicates, rows, building, tables }
    public let table: CatalogTableKey?
    public let stage: Stage
    /// Rows (or tables) read so far, of `total` (0 when not known yet).
    public let read: Int, total: Int
    public init(table: CatalogTableKey?, stage: Stage, read: Int = 0, total: Int = 0) { self.table = table; self.stage = stage; self.read = read; self.total = total }
    /// What the progress bar and the status line say.
    public var text: String {
        switch stage {
        case .connecting: "Connecting…"
        case .duplicates: "Counting duplicate keys…"
        case .rows: total > 0 ? "Reading rows \(read.formatted()) of \(total.formatted())…" : "Reading rows…"
        case .building: "Building the table…"
        case .tables: "Reading tables \(read) of \(total)"
        }
    }
    /// 0...1 for a determinate bar.
    public var fraction: Double {
        switch stage {
        case .connecting, .duplicates: 0
        case .rows: total > 0 ? Double(read) / Double(total) : 0
        case .building: 1
        case .tables: total > 0 ? Double(read) / Double(total) : 0
        }
    }
}

/// One table read whole, in the base's identity order, with each row's searchable bytes (every cell's text joined by NUL, which a
/// search text never holds) and a memo of the text and equality filters already evaluated.
final class TableSnapshot: Sendable {
    let records: [CatalogRecord]
    /// Rows per DbLib key value, table-wide, when the base counted them (SQL Server); nil: the caller counts (`groups`).
    let duplicateKeyCounts: [CatalogCell: Int]?
    /// The table's change stamp read before its rows (nil: not read).
    let stamp: [Int64]?
    private let columns: [String: Int]
    /// Column positions sorted by number (`CatalogBackend.numericColumns`); `unicode`: folding as `CatalogBackend.foldsUnicode`.
    private let numeric: Set<Int>, unicode: Bool
    private let literal: [[UInt8]], folded: [[UInt8]]
    private let memo = Mutex<[CatalogPredicate: [Int]]>([:])
    /// `groups` over every row (the session's duplicate-key counts, asked on every Records page), computed once.
    let wholeGroups = Mutex<[CatalogGroupRequest: [CatalogGroupCount]]>([:])
    /// Place Part's row of every record (`PartBackendQuery.query`), built once per snapshot: a query only picks the matching ones.
    let partRows = Mutex<(key: PartRowsKey, rows: [PartQueryRow])?>(nil)
    /// Unique per snapshot in the process (never reused, unlike an object address): the editors' display tables
    /// (`CatalogTableSnapshot.serial`) are built once per snapshot by it.
    let serial: UInt64
    private static let serials = Mutex<UInt64>(0)

    init(_ records: [CatalogRecord], columns: [String], numeric: Set<Int> = [], unicode: Bool = false, duplicateKeyCounts: [CatalogCell: Int]?, stamp: [Int64]? = nil) {
        serial = Self.serials.withLock { $0 += 1; return $0 }
        self.records = records; self.duplicateKeyCounts = duplicateKeyCounts; self.stamp = stamp; self.numeric = numeric; self.unicode = unicode
        self.columns = Dictionary(columns.enumerated().map { ($1, $0) }) { first, _ in first }
        literal = records.map { record in record.cells.reduce(into: [UInt8]()) { bytes, cell in bytes += Self.bytes(cell); bytes.append(0) } }
        folded = literal.map { Self.fold($0, unicode: unicode) }
    }
    func index(_ column: String) throws -> Int {
        guard let index = columns[column] else { throw CatalogError.invalid("unknown column \(column)") }
        return index
    }
    static func bytes(_ cell: CatalogCell) -> [UInt8] {
        switch cell { case let .text(text): Array(text.utf8); case let .integer(number): Array(String(number).utf8); case .null: [] }
    }
    /// ASCII case folding (SQLite), or Unicode case and accent folding (`unicode`, SQL Server's CI_AI).
    static func fold(_ bytes: [UInt8], unicode: Bool) -> [UInt8] {
        guard unicode, bytes.contains(where: { $0 >= 0x80 }) else { return bytes.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 } }
        return Array(String(decoding: bytes, as: UTF8.self).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).utf8)
    }
    /// A value set's key for a cell (its text; an integer's decimal text), compared by bytes (`CatalogCell`'s equality, as SQL's
    /// BINARY); NULL is never in a set.
    static func setKey(_ cell: CatalogCell) -> CatalogCell? {
        switch cell { case .text: cell; case let .integer(number): .text(String(number)); case .null: nil }
    }
    /// SQLite's order of two cells: NULL < integer < text; text by UTF-8 bytes, `folded` after ASCII folding.
    static func compare(_ a: CatalogCell, _ b: CatalogCell, folded: Bool) -> Int {
        switch (a, b) {
        case (.null, .null): return 0
        case (.null, _): return -1
        case (_, .null): return 1
        case let (.integer(x), .integer(y)): return x == y ? 0 : x < y ? -1 : 1
        case (.integer, .text): return -1
        case (.text, .integer): return 1
        case let (.text(x), .text(y)):
            if !folded { return x.utf8.elementsEqual(y.utf8) ? 0 : x.utf8.lexicographicallyPrecedes(y.utf8) ? -1 : 1 }
            let f = { (c: UInt8) -> UInt8 in c >= 65 && c <= 90 ? c + 32 : c }
            let l = x.utf8.lazy.map(f), r = y.utf8.lazy.map(f)
            return l.elementsEqual(r) ? 0 : l.lexicographicallyPrecedes(r) ? -1 : 1
        }
    }

    /// A cell as sorted: NULL < number < text (SQLite's order of NULL, INTEGER/REAL and TEXT); a `numeric` column's text by its
    /// value (ponytail: as a Double, so bigints past 2^53 and decimals past 15 digits tie or round).
    enum SortKey { case null, number(Double), text(String) }
    private func sortKey(_ cell: CatalogCell, numeric: Bool, folded: Bool) -> SortKey {
        switch cell {
        case .null: return .null
        case let .integer(number): return .number(Double(number))
        case let .text(text):
            if numeric, let number = Double(text) { return .number(number) }
            guard folded else { return .text(text) }
            return .text(String(decoding: Self.fold(Array(text.utf8), unicode: unicode), as: UTF8.self))
        }
    }
    static func compare(_ a: SortKey, _ b: SortKey) -> Int {
        switch (a, b) {
        case (.null, .null): return 0
        case (.null, _): return -1
        case (_, .null): return 1
        case let (.number(x), .number(y)): return x == y ? 0 : x < y ? -1 : 1
        case (.number, .text): return -1
        case (.text, .number): return 1
        case let (.text(x), .text(y)): return x.utf8.elementsEqual(y.utf8) ? 0 : x.utf8.lexicographicallyPrecedes(y.utf8) ? -1 : 1
        }
    }

    /// The matching rows' positions, ascending.
    func matches(_ predicate: CatalogPredicate, _ sets: [CatalogValueSetID: [CatalogCell: Double?]]) throws -> [Int] {
        switch predicate {
        case .all: return Array(records.indices)
        case let .and(parts):
            guard let first = parts.first else { return Array(records.indices) }
            var rows = try matches(first, sets)
            for part in parts.dropFirst() where !rows.isEmpty {
                let other = Set(try matches(part, sets))
                rows = rows.filter(other.contains)
            }
            return rows
        case let .rows(ids):
            let wanted = Set(ids)
            return try rows { wanted.contains(records[$0].key.row) }
        case let .inSet(column, id):
            let index = try index(column), set = try Self.set(id, sets)
            return try rows { Self.setKey(records[$0].cells[index]).map { set[$0] != nil } ?? false }
        case let .numberRange(column, id, atLeast, atMost):
            let index = try index(column), set = try Self.set(id, sets)
            return try rows { row in
                guard let text = Self.setKey(records[row].cells[index]), let entry = set[text], let number = entry else { return false }
                return atLeast.map { number >= $0 } ?? true && atMost.map { number <= $0 } ?? true
            }
        case .text, .anyOf:
            if let known = memo.withLock({ $0[predicate] }) { return known }
            let rows = try evaluate(predicate)
            // ponytail: the memo forgets everything past 256 filters (type-ahead makes one per keystroke).
            memo.withLock { if $0.count >= 256 { $0 = [:] }; $0[predicate] = rows }
            return rows
        }
    }
    /// The positions where `test` holds; throws `CancellationError` once the caller's task is cancelled (checked every 512 rows), so
    /// superseded type-ahead stops early.
    private func rows(where test: (Int) throws -> Bool) throws -> [Int] {
        var found: [Int] = []
        for row in records.indices {
            if row & 511 == 0, Task.isCancelled { throw CancellationError() }
            if try test(row) { found.append(row) }
        }
        return found
    }
    private static func set(_ id: CatalogValueSetID, _ sets: [CatalogValueSetID: [CatalogCell: Double?]]) throws -> [CatalogCell: Double?] {
        guard let set = sets[id] else { throw CatalogError.invalid("value set \(id.name) is not built") }
        return set
    }
    private func evaluate(_ predicate: CatalogPredicate) throws -> [Int] {
        switch predicate {
        case let .text(text, mode, names):
            guard !text.unicodeScalars.contains("\0") else { throw CatalogError.invalid("search text contains NUL") }
            guard text.utf8.count <= 4096 else { throw CatalogError.limit("search text") }
            guard !text.isEmpty else { return Array(records.indices) }
            let needle = mode == .binary ? Array(text.utf8) : Self.fold(Array(text.utf8), unicode: unicode)
            if names.isEmpty {
                let haystacks = mode == .binary ? literal : folded
                return try rows { Self.contains(haystacks[$0], needle) }
            }
            let indices = try names.map(index)
            return try rows { row in
                indices.contains { let cell = Self.bytes(records[row].cells[$0]); return Self.contains(mode == .binary ? cell : Self.fold(cell, unicode: unicode), needle) }
            }
        case let .anyOf(column, values):
            let index = try index(column), wanted = Set(values)
            // SQLite's IN applies the column's affinity: an integer cell equals its decimal text.
            let texts = Set(values.compactMap(\.text))
            return try rows { row in
                let cell = records[row].cells[index]
                if wanted.contains(cell) { return true }
                if case let .integer(number) = cell { return texts.contains(String(number)) }
                return false
            }
        default: return try matches(predicate, [:])
        }
    }
    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        haystack.withUnsafeBytes { h in needle.withUnsafeBytes { n in memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil } }
    }

    /// `rows` in `order` (ties by identity, the snapshot order), then at most `perGroup.limit` per distinct `perGroup.columns`.
    func ordered(_ rows: [Int], _ order: CatalogOrder, perGroup: CatalogPerGroup?) throws -> [Int] {
        var sorted = rows
        if let column = order.column {
            let indices = try ([column] + order.alternates).map(index)
            var key = [SortKey](repeating: .null, count: records.count)
            for (n, row) in rows.enumerated() {
                if n & 511 == 0, Task.isCancelled { throw CancellationError() }
                let cells = records[row].cells
                let index = indices.count == 1 ? indices[0] : indices.first { cells[$0] != .null && cells[$0] != .text("") } ?? indices[0]
                key[row] = sortKey(cells[index], numeric: numeric.contains(index), folded: order.folded)
            }
            try Task.checkCancellation()
            sorted.sort { a, b in
                let c = Self.compare(key[a], key[b])
                return c == 0 ? a < b : order.descending ? c > 0 : c < 0
            }
        } else if order.descending { sorted.reverse() }
        guard let perGroup else { return sorted }
        guard !perGroup.columns.isEmpty, (1...10_000).contains(perGroup.limit) else { throw CatalogError.limit("rows per group") }
        let indices = try perGroup.columns.map(index)
        var seen: [[CatalogCell]: Int] = [:]
        return sorted.filter { row in
            let group = indices.map { records[row].cells[$0] }
            seen[group, default: 0] += 1
            return seen[group]! <= perGroup.limit
        }
    }
}
