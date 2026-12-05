import SwiftiumFileIO
import Foundation
import AltiumFormats
import SwiftiumModel

/// Shared catalog queries and edits over one `CatalogBackend` (Local SQLite or SQL Server). Every edit is one committed transaction at
/// once: nothing is ever unsaved. Undo and redo commit the inverse or the same change group again, each its own transaction.
public actor CatalogSession {
    /// Leases, versions and publications; its document is the rows-free definition (tables and mapping).
    var session: DocumentSession<ComponentCatalog>
    private var incarnation = UUID()
    let liveOptions: DatabaseConnectionOptions?
    /// Every row read and write goes to it: the in-memory read cache over the session's backend (`base`).
    let backend: CachedCatalogBackend
    /// One row count per table, read at open and on refresh and kept by this session's own commits.
    var counts: [Int]
    /// The status a successful refresh publishes again, with the new time and counts.
    private var connected: DatabaseConnectionStatus?
    /// Place Part's value sets on `backend`.
    private let partCache = PartBackendCache()
    public private(set) var connectionStatus: DatabaseConnectionStatus?
    private var refreshing = false
    public let url: URL
    /// Committed change groups, as committed (with assigned identities): undo commits the inverse, redo the group again.
    private struct ChangeGroup: Sendable {
        let label: String, client: String?, changes: [CatalogRowChange], bytes: Int
        init(label: String, client: String?, changes: [CatalogRowChange]) {
            self.label = label; self.client = client; self.changes = changes
            bytes = changes.reduce(0) { total, change in total + 64 + [change.before, change.after].reduce(0) { $0 + ($1 ?? []).reduce(0) { $0 + 16 + ($1.text?.utf8.count ?? 0) } } }
        }
    }
    private var undoStack: [ChangeGroup] = [], redoStack: [ChangeGroup] = []
    /// A schema change (add column, naming apply) ends both histories: there is no column-level undo.
    func endHistory() { undoStack = []; redoStack = [] }
    private var trimmed = 0
    private let historyLimit: Int
    private var historyBytes: Int { (undoStack + redoStack).reduce(0) { $0 + $1.bytes } }
    /// A commit holds the write slot; the others wait in `writeQueue`, first come first served, and are never dropped.
    private var writing = false
    private var writeQueue: [CheckedContinuation<Void, Never>] = []
    /// A mapping save holds the catalog (`withMappingLock`).
    private var mappingSaving = false
    /// See `saveMapping`: file work a mapping save still owes; a conflict only a reopen can settle.
    private var pendingMapping: PendingMapping?
    private var mappingConflict: String?
    /// The snapshot JSON that went with each DbLib version this session replaced, by digest: Undo and Redo restore it exactly.
    /// ponytail: one JSON per version replaced, like the editor's own history; bound it if a session ever lives through thousands of mapping saves.
    private var mappingVersions: [String: Data] = [:]
    private var retired = false
    private var closing = false
    private var pendingActions = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private func finishAction() {
        pendingActions -= 1
        if pendingActions == 0 { let waiters = idleWaiters; idleWaiters = []; for waiter in waiters { waiter.resume() } }
    }
    private var closeCompletionCheckpoint: (@Sendable () async -> Void)?
    func setCloseCompletionCheckpoint(_ checkpoint: (@Sendable () async -> Void)?) { closeCompletionCheckpoint = checkpoint }
    private var actionCheckpoint: (@Sendable (String) async -> Void)?
    func setActionCheckpoint(_ checkpoint: (@Sendable (String) async -> Void)?) { actionCheckpoint = checkpoint }
    /// Tests: runs before each mapping metadata commit ("step 1", "step 3", "repair", "retry"), just before the DbLib pin check, and
    /// may throw (that commit fails); then again as "<step> committed" once it committed (a throw there is ignored).
    var metadataCheckpoint: (@Sendable (String) async throws -> Void)?
    func setMetadataCheckpoint(_ checkpoint: (@Sendable (String) async throws -> Void)?) { metadataCheckpoint = checkpoint }
    private var stateSequence: UInt64 = 0
    /// `inspections`' results per record with the cells and duplicate count they were made from, for the definition `inspectedFor`
    /// (tables and metadata): a search or sort over the same snapshot inspects no row twice (10,000 rows cost 1.5 s Debug each time).
    private var inspected: [CatalogRecordKey: (cells: [CatalogCell], duplicates: Int, inspection: CatalogInspection)] = [:]
    private var inspectedFor: (tables: [CatalogTable], metadata: [String: Data])?
    private func inspect(_ record: CatalogRecord, _ catalog: ComponentCatalog, duplicates: Int) throws -> CatalogInspection {
        if let known = inspected[record.key], known.duplicates == duplicates, known.cells == record.cells { return known.inspection }
        let inspection = try catalog.inspect(record, duplicateKeyCount: duplicates)
        inspected[record.key] = (record.cells, duplicates, inspection)
        return inspection
    }
    /// Per table, how many times a probe found another writer's change (`CatalogState.tableRevisions`).
    private var revisions: [CatalogTableKey: Int] = [:]
    private var subscribers: [UUID: AsyncStream<CatalogState>.Continuation] = [:]
    private init(url: URL, backend: any CatalogBackend, catalog: ComponentCatalog, counts: [Int], historyLimit: Int,
                 liveOptions: DatabaseConnectionOptions? = nil, connectionStatus: DatabaseConnectionStatus? = nil) {
        self.url = url; self.backend = CachedCatalogBackend(backend); self.counts = counts; self.liveOptions = liveOptions; self.connectionStatus = connectionStatus; connected = connectionStatus
        self.historyLimit = max(1, historyLimit); session = DocumentSession(catalog)
    }
    /// Opens a Local SQLite on its backend (off the actor, cancellable): the schema, counts and metadata only, no row.
    public static func open(_ url: URL, limits: ComponentCatalogReader.Limits = SQLiteCatalogBackend.defaultLimits, historyLimit: Int = 100) async throws -> CatalogSession {
        let url = URL(filePath: DocumentStore.locator(url.path)), backups = SafeWrite.backupDirectory
        let openStart = ContinuousClock.now
        defer { PhaseTiming.report("session.open", ContinuousClock.now - openStart) }
        let task = Task.detached { () async throws -> (SQLiteCatalogBackend, ComponentCatalog, [Int]) in
            // A whole-file save of an earlier version may have been cut: the user decides first, as for every document.
            try InterruptedSave.refuse(url, backups: backups)
            let backend = try PhaseTiming.measure("session.backendOpen") { try SQLiteCatalogBackend(url: url, limits: limits) }
            do {
                let schema = try await PhaseTiming.measure("session.counts") { try await backend.schema() }
                return (backend, try definition(backend.catalogID, schema), schema.counts)
            } catch { await backend.close(); throw error }
        }
        let opened = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        if Task.isCancelled { await opened.0.close(); throw CancellationError() }
        return CatalogSession(url: url, backend: opened.0, catalog: opened.1, counts: opened.2, historyLimit: historyLimit)
    }
    /// A read-only session over one IntLib's components (`IntegratedCatalogBackend`, intlib-catalog U1): the records table and the
    /// component page read it as any catalog; every edit refuses and nothing writes the file. `refresh` reads the file again.
    public static func integrated(_ url: URL) async throws -> CatalogSession {
        let backend = IntegratedCatalogBackend(url: url)
        let schema = try await backend.schema()
        return CatalogSession(url: url, backend: backend, catalog: try definition(backend.catalogID, schema), counts: schema.counts, historyLimit: 1)
    }
    /// A Local SQLite's rows-free definition from its schema: tables, metadata and the embedded mapping.
    static func definition(_ catalogID: UUID, _ schema: CatalogBackendSchema, document: DocumentID = DocumentID()) throws -> ComponentCatalog {
        guard let json = schema.metadata["dblib"], let dblib = try? JSONDecoder().decode(CatalogDbLib.self, from: json) else { throw CatalogError.invalid("metadata dblib") }
        return try ComponentCatalog(catalogID: catalogID, tables: schema.tables, dblib: dblib, metadata: schema.metadata, document: document)
    }
    /// A live session over `backend`: `catalog` is its rows-free definition (tables and mapping, the backend's catalog ID), `counts` one
    /// row count per table. Records are edited through `SQLServerCatalogBackend.commit`; the mapping stays read-only (Q15).
    public init(url: URL, backend: any CatalogBackend, catalog: ComponentCatalog, counts: [Int], status: DatabaseConnectionStatus, options: DatabaseConnectionOptions,
                historyLimit: Int = 100) {
        self.init(url: url, backend: backend, catalog: catalog, counts: counts, historyLimit: historyLimit, liveOptions: options, connectionStatus: status)
    }
    /// Reads the schema and counts again (a live DbLib: the DbLib, the columns and the counts, logging in with its current connection) and
    /// publishes a new version: pages continued from the old one go stale. Record history ends only when the tables changed.
    public func refresh() async throws {
        guard !refreshing, !retired, !closing else { throw DatabaseConnectionError.invalid("No idle catalog connection") }
        refreshing = true; pendingActions += 1
        defer { refreshing = false; finishAction() }
        do {
            // In the write slot: a queued write neither republishes the pre-refresh definition nor races the schema read.
            try await exclusive {
                let current = await session.current.document, next: ComponentCatalog
                if let sql = backend.base as? SQLServerCatalogBackend {
                    let found = try await sql.rediscover(url)
                    // Answers read before the new definition is published are not kept.
                    backend.invalidate()
                    next = found.catalog; counts = found.counts; connected = found.status
                } else {
                    let schema = try await backend.schema()
                    next = backend.base is SQLiteCatalogBackend || backend.base is IntegratedCatalogBackend ? try Self.definition(current.catalogID, schema, document: current.document) : current
                    counts = schema.counts
                    if case let .connected(host, database, _, _, _, encrypted)? = connected {
                        connected = .connected(host: host, database: database, time: Date(), tables: schema.tables.count, rows: schema.counts.reduce(0, +), encrypted: encrypted)
                    }
                }
                if next.tables != current.tables { undoStack = []; redoStack = [] }
                incarnation = UUID(); _ = await session.republish(next)
                connectionStatus = connected
                await announce()
            }
            await restamp()
        } catch is CancellationError { backend.invalidate(); throw CancellationError() }
        catch {
            backend.invalidate()
            guard liveOptions != nil else { throw error }
            let failure = DatabaseConnectionError.safe(error); connectionStatus = failure.status; await announce(); throw failure
        }
    }
    /// Refresh drops every cached answer (a failed one too) and, once it succeeded, takes a fresh change stamp (no second wait on a
    /// server that just failed).
    private func restamp() async {
        backend.invalidate()
        _ = try? await backend.probe(await tableKeys())
    }
    /// Tests: the backend's statements so far (an IntLib's: its file reads).
    nonisolated var statementCount: Int { backend.statementCount }
    /// Tests: every table snapshot dropped (as Refresh does), with no statement.
    func dropCachedTables() { backend.invalidate() }
    private func tableKeys() async -> [CatalogTableKey] { await session.current.document.tables.map { CatalogTableKey(schema: $0.schema, table: $0.name) } }
    /// Why the Local SQLite opened read-only, else nil: edits refuse with it.
    var readOnlyReason: String? {
        (backend.base as? SQLiteCatalogBackend)?.readOnlyReason ?? (backend.base is IntegratedCatalogBackend ? IntegratedCatalogBackend.readOnly : nil)
    }
    /// The server writes the table's key (SQL Server identity or computed): no key is typed (`SQLServerCatalogBackend.generatesKey`); false on Local SQLite.
    nonisolated public func generatesKey(schema: String, table: String) -> Bool { (backend.base as? SQLServerCatalogBackend)?.generatesKey(schema: schema, table: table) ?? false }
    private func requireEditable() throws {
        if let readOnlyReason { throw CommandError.refused(reason: readOnlyReason) }
    }
    /// Last-owner close refuses while an action or a commit is in flight.
    func retire() async -> Bool {
        guard !writing, !mappingSaving, !closing, pendingActions == 0 else { return false }
        closing = true; defer { closing = false }
        await actionCheckpoint?("retire")
        let result = await session.retire()
        if result { retired = true; prefetchTask?.cancel(); for c in subscribers.values { c.finish() }; subscribers.removeAll(); await backend.close() }
        return result
    }
    /// Tables read into memory: each stage and chunk of a first read, and the background read of every table (`startPrefetch`).
    nonisolated public func loadProgress() -> AsyncStream<CatalogLoadProgress> { backend.progress() }
    private var prefetchTask: Task<Void, Never>?
    /// After connect (a live DbLib): every table of the catalog read into memory in the background, one at a time at utility
    /// priority, through the same shared load as the reads (`CachedCatalogBackend.prefetch`). Once per session; close cancels it.
    public func startPrefetch() async {
        guard prefetchTask == nil, !retired, !closing else { return }
        let backend = backend  // the keys are read inside the task: no await between the guard and the assignment
        prefetchTask = Task(priority: .utility) { [self] in await backend.prefetch(await tableKeys()) }
    }
    /// Tests: the background read started by `startPrefetch` finished (or was cancelled).
    func prefetchFinished() async { await prefetchTask?.value }
    /// The rows-free definition: tables, metadata and the prepared mapping.
    public func definition() async -> ComponentCatalog { await session.current.document }
    /// A refresh during a backend read swapped the tables under it: the rows and the document no longer match.
    private func unchanged(_ version: UUID) throws {
        guard incarnation == version else { throw CatalogError.invalid("stale catalog page snapshot") }
    }
    private func summary(_ version: DocumentSession<ComponentCatalog>.Version) -> CatalogSummary {
        let catalog = version.document
        return CatalogSummary(snapshot: CatalogSnapshot(catalogID: catalog.catalogID, document: catalog.document, version: version.token, incarnation: incarnation), catalogID: catalog.catalogID,
                              tables: catalog.tables, counts: counts, metadata: catalog.metadata.mapValues { String(decoding: $0, as: UTF8.self) }, capabilities: catalog.capabilities)
    }
    public func summary() async -> CatalogSummary { summary(await session.current) }
    /// Probes `tables` (nil: every table) for another writer's change, on a user action (Place Part open: every table; the Records
    /// page: its table; the app becoming active: every table): the changed tables' cached answers are dropped and their revisions
    /// (`CatalogState.tableRevisions`) move, so only the views showing them query again. No change publishes nothing; a failed probe
    /// changes nothing on screen. `throttled` (the app becoming active): no probe while one runs.
    @discardableResult
    public func probeChanges(_ tables: [CatalogTableKey]? = nil, throttled: Bool = false) async -> Bool {
        guard !retired, !closing else { return false }
        let tables = if let tables { tables } else { await tableKeys() }
        guard let changed = try? await backend.probe(tables, idle: throttled), !changed.isEmpty else { return false }
        for table in changed { revisions[table, default: 0] += 1 }
        // A mapping save publishes its own result, which carries the new revisions.
        if !retired, !closing, !mappingSaving { await announce() }
        return true
    }
    /// Rows of one table as inspections, with one in-memory `groups` call counting the rows that share each natural key, unless the
    /// backend counted them for its handles (`CatalogRows.duplicateKeyCounts`, SQL Server).
    private func inspections(_ records: [CatalogRecord], _ catalog: ComponentCatalog, counted: [CatalogCell: Int]? = nil) async throws -> [CatalogInspection] {
        guard let first = records.first else { return [] }
        if inspectedFor.map({ $0.tables != catalog.tables || $0.metadata != catalog.metadata }) ?? true { inspected = [:]; inspectedFor = (catalog.tables, catalog.metadata) }
        let schema = first.key.schema, name = first.key.table, keys = catalog.explicitMappings(schema: schema, table: name).filter(\.isKey)
        guard keys.count == 1, let index = catalog.tables.first(where: { $0.schema == schema && $0.name == name })?.columns.firstIndex(where: { $0.name == keys[0].column }) else {
            return try await inspectAll(records, catalog) { _ in 0 }
        }
        // The backend's counts hold the repeated keys only: any other key counts 1.
        if let counted { return try await inspectAll(records, catalog) { counted[$0.cells[index]] ?? 1 } }
        // Every key of the table at once: the backend counts its snapshot in memory, cheaper than matching a page's keys first.
        let groups = try await backend.groups([.init(schema: schema, table: name, columns: [keys[0].column], limit: .max)])
        var counts: [CatalogCell: Int] = [:]
        for group in groups.first ?? [] where group.values.count == 1 { counts[group.values[0]] = group.count }
        // No group at all: the backend cannot group this key column (text, ntext, image, xml), so the count is unknown (0).
        let missing = groups.first?.isEmpty != false ? 0 : 1
        return try await inspectAll(records, catalog) { counts[$0.cells[index]] ?? missing }
    }
    /// `records` inspected, yielding the actor every 500 rows (a whole table is one page: Place Part and probes run in between) and
    /// stopping once the caller is cancelled.
    private func inspectAll(_ records: [CatalogRecord], _ catalog: ComponentCatalog, duplicates: (CatalogRecord) -> Int) async throws -> [CatalogInspection] {
        var result: [CatalogInspection] = []
        result.reserveCapacity(records.count)
        for (n, record) in records.enumerated() {
            if n > 0, n % 500 == 0 { try Task.checkCancellation(); await Task.yield() }
            result.append(try inspect(record, catalog, duplicates: duplicates(record)))
        }
        return result
    }
    /// One page. A filter matching several tables (no table given) is one counts statement, then rows from the tables covering
    /// [offset, offset + limit) in table order; it cannot be sorted.
    public func page(_ text: String, schema: String? = nil, table: String? = nil, mode: CatalogSearchMode = .binary,
                     sort: CatalogSort? = nil, offset: Int = 0, limit: Int = 200, expectedSnapshot: CatalogSnapshot? = nil) async throws -> CatalogPage {
        let current = await session.current, catalog = current.document
        let snapshot = CatalogSnapshot(catalogID: catalog.catalogID, document: catalog.document, version: current.token, incarnation: incarnation)
        guard expectedSnapshot == nil || expectedSnapshot == snapshot else { throw CatalogError.invalid("stale catalog page snapshot") }
        let tables = catalog.tables.filter { (schema == nil || $0.schema == schema) && (table == nil || $0.name == table) }
        if (schema != nil || table != nil) && tables.isEmpty { throw CatalogError.invalid("unknown schema/table filter") }
        // Any limit: the rows come from the backend's table snapshots in memory (`.max`: every match).
        guard offset >= 0, limit >= 1, text.utf8.count <= 4096 else { throw CatalogError.limit("page/search") }
        let predicate: CatalogPredicate = text.isEmpty ? .all : .text(text, mode, columns: [])
        var rows: [CatalogInspection] = [], total = 0
        if tables.count == 1 {
            let only = tables[0]
            if let sort, !only.columns.contains(where: { $0.name == sort.column }) { throw CatalogError.invalid("unknown sort column") }
            let order = sort.map { CatalogOrder(column: $0.column, descending: $0.direction == .descending, folded: $0.mode == .unicodeFolded, alternates: $0.alternates ?? []) } ?? .identity
            let result = try await backend.rows(.init(schema: only.schema, table: only.name, predicate: predicate, order: order, offset: offset, limit: limit))
            rows = try await inspections(result.rows, catalog, counted: result.duplicateKeyCounts); total = result.total
        } else if !tables.isEmpty {
            guard sort == nil else { throw CatalogError.invalid("Sorting across tables is not supported: pick one table") }
            let totals = try await backend.counts(tables.map { CatalogCountRequest(schema: $0.schema, table: $0.name, predicate: predicate) })
            total = totals.reduce(0, +)
            var skip = offset
            for (table, count) in zip(tables, totals) where rows.count < limit {
                if skip >= count { skip -= count; continue }
                let result = try await backend.rows(.init(schema: table.schema, table: table.name, predicate: predicate, offset: skip, limit: limit - rows.count))
                rows += try await inspections(result.rows, catalog, counted: result.duplicateKeyCounts); skip = 0
            }
        }
        try unchanged(snapshot.incarnation)
        return CatalogPage(snapshot: snapshot, total: total, offset: offset, limit: limit, shown: rows.count,
                           nextOffset: offset < total && rows.count < total - offset ? offset + rows.count : nil, rows: rows)
    }
    /// Up to `limit` rows of one table matching `predicate` in identity order, for the whole-table duplicate checks of Add Component:
    /// one `rows` statement, plus on SQL Server one `groups` statement when the table has an exact DbLib key (the backend's handle
    /// count; the inspections ignore it: duplicate-key count 0).
    public func rows(schema: String, table: String, where predicate: CatalogPredicate, limit: Int = 200) async throws -> [CatalogInspection] {
        let catalog = await session.current.document
        return try await backend.rows(.init(schema: schema, table: table, predicate: predicate, limit: limit)).rows.map { try catalog.inspect($0, duplicateKeyCount: 0) }
    }
    /// Place Part on the database (`PartBackendQuery`).
    public func partQuery(_ query: PartQuery) async throws -> PartQueryResult {
        let version = incarnation, catalog = await session.current.document
        let result = try await PartBackendQuery.query(query, definition: catalog, backend: backend, cache: partCache)
        try unchanged(version)
        return result
    }
    /// The table's snapshot (loaded once, then from memory): Records and Place Part build their display table from it once per serial.
    public func tableSnapshot(schema: String, table: String) async throws -> CatalogTableSnapshot {
        try await backend.tableSnapshot(schema, table)
    }
    /// One column's "+ Filter" values for `query` (`PartBackendQuery.facet`), asked when the popover opens the column.
    public func partFacet(_ query: PartQuery, column: String) async throws -> PartFacet {
        let version = incarnation, catalog = await session.current.document
        let result = try await PartBackendQuery.facet(query, column: column, definition: catalog, backend: backend, cache: partCache)
        try unchanged(version)
        return result
    }
    public func partCategories(source: URL, text: String, filters: [String: [PartFilter]]) async throws -> [PartCategory] {
        let version = incarnation, catalog = await session.current.document
        let result = try await PartBackendQuery.categories(source: source, text: text, filters: filters, definition: catalog, backend: backend, cache: partCache)
        try unchanged(version)
        return result
    }
    public func tables() async -> [CatalogTable] { await session.current.document.tables }
    public func search(_ text: String, schema: String? = nil, table: String? = nil, mode: CatalogSearchMode = .binary, limit: Int = 200) async throws -> [CatalogInspection] {
        try await page(text, schema: schema, table: table, mode: mode, limit: limit).rows
    }
    private func read(_ key: CatalogRecordKey, _ catalog: ComponentCatalog) async throws -> CatalogRecord {
        guard key.catalog == catalog.catalogID, catalog.tables.contains(where: { $0.schema == key.schema && $0.name == key.table }) else { throw CatalogError.missingRecord }
        let found = try await backend.rows(.init(schema: key.schema, table: key.table, predicate: .rows([key.row]), limit: 1)).rows
        guard let record = found.first(where: { $0.key == key }) else { throw CatalogError.missingRecord }
        return record
    }
    /// Each symbol/footprint reference column pair of `table` (text columns only), from its mapping.
    private static func referenceColumns(_ catalog: ComponentCatalog, _ table: CatalogTable) throws -> [(kind: CatalogLibraryReference.Kind, path: String, item: String)] {
        let row = try catalog.inspect(CatalogRecord(key: .init(catalog: catalog.catalogID, schema: table.schema, table: table.name, row: 1), cells: table.columns.map { _ in .null }), duplicateKeyCount: 0)
        func text(_ column: String) -> Bool { table.columns.first { $0.name == column }?.type == "varchar" }
        return row.references.compactMap { reference in
            let suffix = reference.index == 0 ? "" : " \(reference.index)"
            let (path, item) = reference.kind == .symbol ? ("[Library Path]", "[Library Ref]") : ("[Footprint Path\(suffix)]", "[Footprint Ref\(suffix)]")
            let paths = row.mapped.filter { $0.parameter == path }, items = row.mapped.filter { $0.parameter == item }
            guard paths.count == 1, items.count == 1, text(paths[0].column), text(items[0].column) else { return nil }
            return (reference.kind, paths[0].column, items[0].column)
        }
    }
    /// Every distinct stored reference with the number of records using it: one `groups` statement (a request per table and reference
    /// column pair), in table order. References with an empty or non-text path or item are not uses (nothing to open or match).
    /// ponytail: at most 10,000 distinct references per column pair (the groups bound).
    /// `only` limits it to one table (schema, name).
    public func referenceUses(only: (schema: String, table: String)? = nil) async throws -> [CatalogReferenceUse] {
        let version = incarnation, catalog = await session.current.document
        var pairs: [CatalogLibraryReference.Kind] = [], requests: [CatalogGroupRequest] = []
        for table in catalog.tables where only == nil || (table.schema == only?.schema && table.name == only?.table) {
            for pair in try Self.referenceColumns(catalog, table) {
                pairs.append(pair.kind); requests.append(.init(schema: table.schema, table: table.name, columns: [pair.path, pair.item], limit: 10_000))
            }
        }
        guard !requests.isEmpty else { return [] }
        let groups = try await backend.groups(requests)
        try unchanged(version)
        struct Use: Hashable { let kind: CatalogLibraryReference.Kind; let path, item: String }
        var order: [Use] = [], counts: [Use: Int] = [:]
        for (kind, found) in zip(pairs, groups) {
            // By value (binary), as a database's GROUP BY: the in-memory groups come in row order.
            for group in found.sorted(by: { a, b in zip(a.values, b.values).lazy.map { TableSnapshot.compare($0, $1, folded: false) }.first { $0 != 0 }.map { $0 < 0 } ?? false }) {
                guard group.values.count == 2, let path = group.values[0].text, !path.isEmpty, let item = group.values[1].text, !item.isEmpty else { continue }
                let use = Use(kind: kind, path: path, item: item)
                if counts[use] == nil { order.append(use) }
                counts[use, default: 0] += group.count
            }
        }
        return order.map { .init(kind: $0.kind, path: $0.path, item: $0.item, count: counts[$0] ?? 0) }
    }
    /// Update from Library: the records of the table named `table` (its name, or `schema.name`) whose one DbLib key column holds
    /// exactly `item`, at most two per table (two: ambiguous). A table without exactly one key column has none.
    public func keyedRecords(_ item: String, table: String) async throws -> [CatalogRecordKey] {
        let version = incarnation, catalog = await session.current.document
        var keys: [CatalogRecordKey] = []
        for t in catalog.tables where t.name == table || t.schema + "." + t.name == table {
            let shape = try catalog.inspect(CatalogRecord(key: .init(catalog: catalog.catalogID, schema: t.schema, table: t.name, row: 1), cells: t.columns.map { _ in .null }), duplicateKeyCount: 0)
            let key = shape.mapped.filter(\.isKey)
            guard key.count == 1 else { continue }
            keys += try await backend.rows(.init(schema: t.schema, table: t.name, predicate: .anyOf(column: key[0].column, values: [.text(item)]), limit: 2)).rows.map(\.key)
        }
        try unchanged(version)
        return keys
    }
    /// The records whose stored reference is exactly `path` and `item`, each once, at most `limit`, in table order.
    public func referenceRecords(kind: CatalogLibraryReference.Kind, path: String, item: String, limit: Int = 200) async throws -> [CatalogReferenceUse.Record] {
        let version = incarnation, catalog = await session.current.document
        var records: [CatalogReferenceUse.Record] = [], seen = Set<CatalogRecordKey>()
        for table in catalog.tables where records.count < limit {
            let mpn = try catalog.inspect(CatalogRecord(key: .init(catalog: catalog.catalogID, schema: table.schema, table: table.name, row: 1), cells: table.columns.map { _ in .null }), duplicateKeyCount: 0)
            let binding = CatalogRoles.bindings(mpn.mapped).first { $0.role == .manufacturerPartNumber }
            for pair in try Self.referenceColumns(catalog, table) where pair.kind == kind && records.count < limit {
                let rows = try await backend.rows(.init(schema: table.schema, table: table.name, predicate: .and([.anyOf(column: pair.path, values: [.text(path)]), .anyOf(column: pair.item, values: [.text(item)])]),
                                                        limit: limit - records.count)).rows
                for record in rows where seen.insert(record.key).inserted {
                    let row = try catalog.inspect(record, duplicateKeyCount: 0), keys = row.mapped.filter(\.isKey)
                    records.append(.init(id: record.key, key: keys.count == 1 && keys[0].value != .null ? keys[0].value.display : "", mpn: binding?.value(in: row)?.text))
                }
            }
        }
        try unchanged(version)
        return records
    }
    public func inspect(_ key: CatalogRecordKey) async throws -> CatalogInspection {
        let version = incarnation, catalog = await session.current.document
        let inspection = try await inspections([try await read(key, catalog)], catalog)[0]
        try unchanged(version)
        return inspection
    }
    /// The records of `keys` (one table) in one `rows` statement, in `keys` order; a key no longer in the table is left out. No `groups`
    /// statement: the duplicate-key count is the caller's (`duplicateKeyCounts`, the loaded page's inspections; 0 when absent). The component
    /// page reads its records with it on open and after every commit (component detail plan, 1 statement per open).
    public func inspect(_ keys: [CatalogRecordKey], duplicateKeyCounts: [CatalogRecordKey: Int] = [:]) async throws -> [CatalogInspection] {
        guard let first = keys.first else { return [] }
        let version = incarnation, catalog = await session.current.document
        guard keys.allSatisfy({ $0.catalog == catalog.catalogID && $0.schema == first.schema && $0.table == first.table }),
              catalog.tables.contains(where: { $0.schema == first.schema && $0.name == first.table }) else { throw CatalogError.missingRecord }
        let found = try await backend.rows(.init(schema: first.schema, table: first.table, predicate: .rows(keys.map(\.row)), limit: keys.count)).rows
        let records = Dictionary(found.map { ($0.key, $0) }) { first, _ in first }
        let inspections = try keys.compactMap { key in try records[key].map { try catalog.inspect($0, duplicateKeyCount: duplicateKeyCounts[key] ?? 0) } }
        try unchanged(version)
        return inspections
    }
}

/// What `repairInterruptedMapping` found and did; `notice` is what the user is told.
public enum MappingRepair: String, Sendable, Equatable {
    case rolledBack, finished, namingFinished, namingNotApplied
    public var notice: String {
        switch self {
        case .namingNotApplied: "A naming conversion was interrupted before the server step landed. Nothing was renamed or rewritten, and the DbLib is unchanged: convert again if you still want it."
        case .namingFinished: "A naming conversion was interrupted after the database step. Swiftium finished it: the DbLib field mappings now read the new column names."
        case .rolledBack: "A mapping save was interrupted before the DbLib was written. The Local SQLite was returned to the DbLib's mapping; that edit was not saved."
        case .finished: "A mapping save was interrupted after the DbLib was written. Both files hold the new mapping; the save is complete."
        }
    }
}

/// Another writer changed the DbLib or the Local SQLite while a mapping save was finishing. The DbLib may hold the new mapping, so the editor
/// is not reverted; this session refuses further saves, and the next open repairs the pair or says why it cannot.
public struct MappingConflict: Error, Sendable, CustomStringConvertible {
    public let description: String
}

/// File work a mapping save still owes, retried before the next record edit and mapping save; mapping saves are refused until it lands.
private struct PendingMapping: Sendable {
    let source: URL
    /// The DbLib this work is true for: changed bytes refuse the retry.
    let dbLib: Data
    let changes: [String: Data?]
    let repair: MappingRepair
}

/// A mapping change on a DbLib with a bound Local SQLite (owner decision 2026-11-08): `DbLibReader.validate` requires the DbLib's definition
/// to equal the one the snapshot embeds, so both change together. Two files cannot be replaced atomically, so the snapshot says what it did:
/// step 1 commits the snapshot's new mapping and the old one under `dblib_previous`; step 2 publishes the DbLib; step 3 removes the
/// marker. Steps 1 and 3 are each one committed SQLite transaction on `__swiftium_metadata`; step 2 is atomic (`SafeWrite`). The DbLib has
/// no room for a marker and holds credentials, so it goes second. Each snapshot commit re-reads the DbLib just before it and refuses if the
/// bytes changed.
///
/// On disk after a crash, and what the next open (`repairInterruptedMapping`, compared by definition) does; it tells the user each time.
/// A marker in a copied file is treated the same way, by the DbLib the copy is opened with:
/// | Crash | DbLib | Snapshot | Next open |
/// | before step 1 committed | old | old, no marker | nothing to repair; the unsaved edit is lost, as any unsaved DbLib edit |
/// | after 1, before 2 published | old | new + marker | snapshot back to the old mapping (byte-exact JSON), marker gone: the edit is not saved |
/// | after 2, before 3 committed | new | new + marker | marker removed: the edit is saved |
/// | DbLib changed by hand meanwhile | other | new + marker | refused with the reason, nothing written; `validate` refuses everywhere else too |
/// A torn in-place DbLib write (file-only grant) is `InterruptedSave`, decided by the user first; a cut SQLite transaction rolls back.
///
/// In-process, with the process alive:
/// | Failure | Result | Session |
/// | DbLib changes before a snapshot commit | refused, that commit does not happen | as it was |
/// Each committed metadata transaction publishes a new version holding exactly what it committed; record history always stays.
/// | step 2 fails, rollback lands | error; both files old | the old mapping again, record history kept |
/// | step 2 fails, rollback fails | error; new + marker on disk | new + marker, as committed; rollback retried before the next record edit and mapping save, mapping saves refused until it lands |
/// | step 3 fails on a write | save reported complete, both files agree | new mapping, record history kept; marker removal retried the same way |
/// | another writer changed either file by the end | `MappingConflict`; editor stays saved | mapping saves and edits refused until a reopen |
/// Mapping saves refuse a marker this session cannot clear (a catalog opened without its DbLib).
///
/// Undo is another transaction: the editor's previous version is saved the same way, so the DbLib returns to its exact bytes and the
/// snapshot to its exact JSON (`mappingVersions`). A new version's JSON keeps `encoding` and derives `text` and `retained_sha256` from the
/// published DbLib (`snapshotMapping(of:retainedAs:)`); that text cannot equal the file while the file holds credentials.
extension CatalogSession {
    private func mappingBusy(_ reason: String) -> CommandError { .refused(reason: "The mapping cannot be saved: \(reason)") }
    /// The catalog stays idle and leased (no record edit, undo or close) for the whole of `body`.
    func withMappingLock<T: Sendable>(live: Bool = false, _ body: (ControlLease) async throws -> T) async throws -> T {
        guard live || liveOptions == nil else { throw CatalogError.invalid("Editing a live DbLib is not available yet") }
        guard !retired, !closing, !mappingSaving, !writing, pendingActions == 0 else { throw mappingBusy("the catalog has a pending action, save or close") }
        if let readOnlyReason { throw mappingBusy(readOnlyReason) }
        mappingSaving = true
        defer { mappingSaving = false }
        let lease = try await session.acquireControl(client: "mapping save")
        await announce()
        do {
            let result = try await body(lease)
            try await session.releaseControl(lease)
            mappingSaving = false; await announce()
            return result
        } catch {
            try? await session.releaseControl(lease)
            mappingSaving = false; await announce()
            throw error
        }
    }
    /// Commits metadata changes in one transaction, only while `source` still holds `pinned` (checked just before the commit, so a DbLib
    /// changed since it was read stops it) and the definition with `changes` passes `verify`. Not cancelled from outside: a rollback must
    /// still run once step 1 has committed. The committed definition is published at once, so each later step builds on what the file holds.
    private func commitMetadata(_ step: String, _ changes: [String: Data?], source: URL, pinned: Data, lease: ControlLease?, verify: @escaping @Sendable (ComponentCatalog) throws -> Void) async throws {
        try await exclusive {
            try await session.authorizeMutation(as: lease)
            let current = await session.current.document
            var metadata = current.metadata
            for (key, value) in changes { metadata[key] = value }
            let staged = try Self.definition(current.catalogID, CatalogBackendSchema(tables: current.tables, counts: [], metadata: metadata), document: current.document)
            try verify(staged)
            try await metadataCheckpoint?(step)
            guard try Data(contentsOf: source) == pinned else { throw CatalogError.invalid("The DbLib changed on disk during the mapping save; the Local SQLite was not written for it. Close and reopen the DbLib.") }
            _ = try await commit([], metadata: changes)
            _ = await session.republish(staged)
            try? await metadataCheckpoint?("\(step) committed")
        }
    }
    /// Ends a mapping change: adopts the committed metadata, the embedded mapping and everything prepared from it, once it agrees with a
    /// DbLib that still holds `bytes`. Record history stays: no row embeds the mapping.
    func adoptMapping(source: URL, bytes: Data, lease: ControlLease) async throws {
        do {
            let definition = try DbLibReader.read(data: bytes), current = await session.current.document
            let schema = try await backend.schema(), catalog = try Self.definition(current.catalogID, schema, document: current.document)
            guard try Data(contentsOf: source) == bytes else { throw CatalogError.invalid("the DbLib changed on disk") }
            guard catalog.tables == current.tables else { throw CatalogError.invalid("the Local SQLite tables changed") }
            try DbLibReader.validate(definition, catalog: catalog)
            // A marker the file still holds is this session's to clear (`settleMapping`): no version of the document carries it.
            if catalog.metadata[DbLibReader.previousMappingKey] != nil {
                pendingMapping = PendingMapping(source: source, dbLib: bytes, changes: [DbLibReader.previousMappingKey: nil], repair: .finished)
            }
            counts = schema.counts
            try await session.replaceClean(catalog.removingMetadata(DbLibReader.previousMappingKey), as: lease)
        } catch {
            let reason = "Another writer changed the DbLib or the Local SQLite during the mapping save (\(error)). Close and reopen the DbLib: it repairs the pair or says why it cannot."
            mappingConflict = reason
            throw MappingConflict(description: reason)
        }
    }
    /// The next open's repair, also run in-process when step 2 fails: `bytes` are the DbLib as read from `source`, `embedded` the snapshot's mapping.
    private func reconcileMapping(source: URL, bytes: Data, embedded: CatalogDbLib, previous: Data, lease: ControlLease) async throws -> MappingRepair {
        let definition = try DbLibReader.read(data: bytes)
        let verify: @Sendable (ComponentCatalog) throws -> Void = { try DbLibReader.validate(definition, catalog: $0) }
        if definition == (try DbLibReader.embeddedDefinition(embedded)) {
            try await commitMetadata("repair", [DbLibReader.previousMappingKey: nil], source: source, pinned: bytes, lease: lease, verify: verify)
            return .finished
        }
        guard definition == (try DbLibReader.embeddedDefinition(try JSONDecoder().decode(CatalogDbLib.self, from: previous))) else {
            throw CatalogError.invalid("A mapping save was interrupted and this DbLib matches neither the snapshot's mapping nor the one before it. Restore the DbLib, or choose the catalog that matches it.")
        }
        try await commitMetadata("repair", ["dblib": previous, DbLibReader.previousMappingKey: nil], source: source, pinned: bytes, lease: lease, verify: verify)
        return .rolledBack
    }
    /// Retries what a mapping save still owes.
    private func settleMapping(as lease: ControlLease?) async throws -> MappingRepair? {
        guard let pending = pendingMapping else { return nil }
        let definition = try DbLibReader.read(data: pending.dbLib)
        try await commitMetadata("retry", pending.changes, source: pending.source, pinned: pending.dbLib, lease: lease) { try DbLibReader.validate(definition, catalog: $0) }
        pendingMapping = nil
        return pending.repair
    }
    /// Before a mapping save: no mapping conflict, nothing owed, no marker it could carry forward.
    private func requireMappingSettled(as lease: ControlLease?) async throws {
        if let mappingConflict { throw CatalogError.invalid(mappingConflict) }
        do { _ = try await settleMapping(as: lease) }
        catch { throw CatalogError.invalid("A mapping save has not finished on disk, so this catalog cannot be saved yet (\(error)). Close and reopen the DbLib.") }
        guard await session.current.document.metadata[DbLibReader.previousMappingKey] == nil else {
            throw CatalogError.invalid("A mapping save was interrupted in this file, so it cannot be saved yet. Open its DbLib in Swiftium to repair it.")
        }
    }
    /// Run before `validate` when a DbLib opens with its snapshot; re-read the definition afterwards. Nil when no mapping save was interrupted;
    /// throws when it cannot be repaired, or when `source` changes before the repair commits.
    public func repairInterruptedMapping(dbLib source: URL) async throws -> MappingRepair? {
        if let mappingConflict { throw CatalogError.invalid(mappingConflict) }
        if let naming = try await repairInterruptedNaming(dbLib: source) { return naming }
        // This session's own unfinished save: retried here; until it lands the document holds what the file holds, and mapping saves refuse.
        if pendingMapping != nil {
            guard !mappingSaving, !closing else { return nil }
            // A pending action: a close waits for this metadata commit instead of racing it.
            pendingActions += 1; defer { finishAction() }
            return try? await settleMapping(as: nil)
        }
        let catalog = await session.current.document
        guard let previous = catalog.metadata[DbLibReader.previousMappingKey] else { return nil }
        return try await withMappingLock { lease in
            let bytes = try Data(contentsOf: source)
            let repair = try await reconcileMapping(source: source, bytes: bytes, embedded: catalog.dblib, previous: previous, lease: lease)
            try await adoptMapping(source: source, bytes: bytes, lease: lease)
            return repair
        }
    }
    /// Saves the editor's current version to the DbLib and to this snapshot as one transaction. Refused, with nothing written, unless both
    /// files are as they were read and writable, this catalog is local and idle and the DbLib still matches it. `lease` is the
    /// caller's hold on `editor`, if any. A failure leaves both files coherent, or says so at the next open (see above).
    public func saveMapping(_ editor: DbLibEditingSession, as lease: ControlLease? = nil) async throws {
        guard await editor.state().dirty else { return }
        try await withMappingLock { control in
            let owned = lease == nil ? try await editor.acquireControl(client: "mapping save") : nil, editorLease = (lease ?? owned)!
            do {
                try await transact(editor, editorLease: editorLease, control: control)
                if let owned { try await editor.releaseControl(owned) }
            } catch {
                if let owned { try? await editor.releaseControl(owned) }
                throw error
            }
        }
    }
    private func transact(_ editor: DbLibEditingSession, editorLease: ControlLease, control: ControlLease) async throws {
        try await requireMappingSettled(as: control)
        try await editor.preflightSave(as: editorLease)
        let catalog = await session.current.document, source = editor.backingURL
        guard let oldJSON = catalog.metadata["dblib"] else { throw CatalogError.invalid("catalog has no embedded mapping") }
        let onDiskBytes = try Data(contentsOf: source), onDisk = try DbLibReader.read(data: onDiskBytes)
        try DbLibReader.validate(onDisk, catalog: catalog)
        let bytes = await editor.current.document.originalData, next = try DbLibReader.read(data: bytes)
        let mapping = try DatabaseLibrary.snapshotMapping(of: bytes, retainedAs: catalog.dblib.encoding)
        let newJSON: Data
        if let known = mappingVersions[DatabaseLibrary.digest(bytes)] { newJSON = known } else {
            // Unknown JSON keys of the old value stay ("original JSON values are authoritative"); the DbLib's own unknown keys and sections come through `sections`.
            var merged = try JSONSerialization.jsonObject(with: oldJSON) as? [String: Any] ?? [:]
            for (key, value) in try JSONSerialization.jsonObject(with: try JSONEncoder().encode(mapping)) as? [String: Any] ?? [:] { merged[key] = value }
            newJSON = try JSONSerialization.data(withJSONObject: merged, options: .sortedKeys)
        }
        // Step 1.
        try await commitMetadata("step 1", ["dblib": newJSON, DbLibReader.previousMappingKey: oldJSON], source: source, pinned: onDiskBytes, lease: control) { staged in
            try DbLibReader.validate(next, catalog: staged)
            try DbLibReader.validateChangedColumns(next, from: onDisk, catalog: staged)
        }
        mappingVersions[DatabaseLibrary.digest(onDiskBytes)] = oldJSON
        // Step 2.
        do { try await editor.save(as: editorLease) }
        catch {
            // Whatever the failure left on disk decides. A rollback leaves the document, its history and the mapping as they were.
            let current = try? Data(contentsOf: source)
            var repair: MappingRepair?
            if let current { repair = try? await reconcileMapping(source: source, bytes: current, embedded: mapping, previous: oldJSON, lease: control) }
            switch repair {
            case .rolledBack?, .namingFinished?, .namingNotApplied?: break
            case .finished?:
                // Another writer saved this same mapping first: the DbLib holds it, so the editor must not be reverted and the save is no failure.
                if let current { try await adoptMapping(source: source, bytes: current, lease: control) }
                let reason = "Another writer saved the DbLib first (\(error)); the mapping is on disk. Close and reopen the DbLib."
                mappingConflict = reason
                throw MappingConflict(description: reason)
            case nil: pendingMapping = PendingMapping(source: source, dbLib: onDiskBytes, changes: ["dblib": oldJSON, DbLibReader.previousMappingKey: nil], repair: .rolledBack)
            }
            throw error
        }
        // Step 3. The DbLib is saved and both files agree: a failed write here only leaves the marker, owed by `adoptMapping`. A change by another writer is its conflict.
        try? await commitMetadata("step 3", [DbLibReader.previousMappingKey: nil], source: source, pinned: bytes, lease: control) { try DbLibReader.validate(next, catalog: $0) }
        try await adoptMapping(source: source, bytes: bytes, lease: control)
    }
}

public struct CatalogSnapshot: Codable, Hashable, Sendable {
    public let catalogID: UUID
    public let document: DocumentID
    public let version: VersionToken
    public let incarnation: UUID
}
public struct CatalogSummary: Codable, Sendable {
    public let snapshot: CatalogSnapshot
    public let catalogID: UUID
    public let tables: [CatalogTable]
    public let counts: [Int]
    public let metadata: [String: String]
    public let capabilities: [String]
}
public struct CatalogPage: Codable, Sendable {
    public let snapshot: CatalogSnapshot
    public let total, offset, limit, shown: Int
    public let nextOffset: Int?
    public let rows: [CatalogInspection]
}
/// One table's in-memory snapshot (`CatalogSession.tableSnapshot`): every record in database order and the table's column names.
/// `serial` is new with each snapshot (a write, a probe that found the table changed, a Refresh), so a display table built from
/// it is reused until the serial moves.
public struct CatalogTableSnapshot: Sendable {
    public let serial: UInt64
    public let columns: [String]
    public let records: [CatalogRecord]
    public init(serial: UInt64, columns: [String], records: [CatalogRecord]) { self.serial = serial; self.columns = columns; self.records = records }
}


public struct CatalogState: Codable, Sendable {
    public let summary: CatalogSummary
    /// ponytail: `dirty` and `allocationPending` are always false and `saving` means a commit in flight; L6 removes the UI that reads them.
    public let dirty, saving, allocationPending: Bool
    public let undoCount, redoCount, trimmedHistory, historyBytes: Int
    public let closing: Bool
    public let sequence: UInt64
    public let connectionStatus: DatabaseConnectionStatus?
    /// One per `summary.tables`: moves when a probe finds another writer's change to that table (`CatalogSession.probeChanges`); the
    /// version does not, so a view showing other tables stays as it is.
    public let tableRevisions: [Int]
}
extension CatalogSession {
    func requiresRetention() async -> Bool {
        let controlled = await session.controller != nil
        return writing || mappingSaving || pendingActions > 0 || controlled
    }
    public func state() async -> CatalogState {
        while true {
            let sequence = stateSequence, version = await session.current
            guard sequence == stateSequence else { continue }
            return CatalogState(summary: summary(version), dirty: false, saving: writing || mappingSaving, allocationPending: false,
                undoCount: undoStack.count, redoCount: redoStack.count, trimmedHistory: trimmed, historyBytes: historyBytes, closing: closing, sequence: sequence, connectionStatus: connectionStatus,
                tableRevisions: version.document.tables.map { revisions[CatalogTableKey(schema: $0.schema, table: $0.name), default: 0] })
        }
    }
    /// Waits for the actions and commits in flight (they are never cancelled), then reserves the close; new edits refuse meanwhile.
    func reserveClose() async throws -> UUID {
        guard !mappingSaving, !retired, !closing else { throw CatalogError.invalid("catalog has a pending mapping save or close") }
        closing = true
        while pendingActions > 0 { await withCheckedContinuation { idleWaiters.append($0) } }
        do { let token = try await session.reserveClose(); await announce(); return token }
        catch { closing = false; throw error }
    }
    func cancelClose(_ token: UUID) async { await session.cancelClose(token); closing = false; await announce() }
    func completeClose(_ token: UUID) async {
        await closeCompletionCheckpoint?()
        await session.completeClose(token); retired = true; closing = false
        prefetchTask?.cancel()
        await backend.close()
        for subscriber in subscribers.values { subscriber.finish() }; subscribers.removeAll()
    }
    public func publications() -> AsyncStream<CatalogState> {
        let (stream, continuation) = AsyncStream.makeStream(of: CatalogState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID(); subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }
    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }
    private func announce() async {
        stateSequence += 1
        let sequence = stateSequence, value = await state()
        guard sequence == stateSequence else { return }
        for subscriber in subscribers.values { subscriber.yield(value) }
    }
    public func acquireControl(client: String) async throws -> ControlLease {
        guard !closing else { throw CatalogError.invalid("catalog is closing") }
        pendingActions += 1; defer { finishAction() }
        await actionCheckpoint?("control")
        return try await session.acquireControl(client: client)
    }
    public func releaseControl(_ lease: ControlLease) async throws {
        pendingActions += 1; defer { finishAction() }
        try await session.releaseControl(lease)
    }

    /// One write at a time, in arrival order across suspension points. A queued write waits here without a cancellation check: once
    /// queued it always runs. Reads never wait for it.
    private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        if writing { await withCheckedContinuation { writeQueue.append($0) } } else { writing = true }
        defer { if writeQueue.isEmpty { writing = false } else { writeQueue.removeFirst().resume() } }
        return try await body()
    }
    /// One backend transaction in a task of its own, so the caller's cancellation never cuts it.
    private func commit(_ changes: [CatalogRowChange], metadata: [String: Data?] = [:]) async throws -> [CatalogRowChange] {
        let backend = backend
        return try await Task.detached { try await backend.commit(changes, metadata: metadata) }.value
    }
    /// The committed changes. A SQL Server commit whose connection dropped after the server saved it (`commitInterrupted(saved: true)`)
    /// counts as committed with the changes as sent (an inserted row's handle comes with the next page read), flagged so the caller
    /// still reports the drop after its bookkeeping.
    private func landed(_ changes: [CatalogRowChange]) async throws -> (committed: [CatalogRowChange], interrupted: Bool) {
        do { return (try await commit(changes), false) }
        catch SQLServerCatalogError.commitInterrupted(saved: true) { return (changes, true) }
    }
    /// Keeps the table counts with this session's own commits.
    private func recount(_ committed: [CatalogRowChange], _ catalog: ComponentCatalog) {
        for change in committed {
            guard let index = catalog.tables.firstIndex(where: { $0.schema == change.schema && $0.name == change.table }), counts.indices.contains(index) else { continue }
            counts[index] += (change.before == nil ? 1 : 0) - (change.after == nil ? 1 : 0)
        }
    }
    /// The committed rows as a change set, by record key (catalog-script binds an added row's key).
    private func changeSet(_ committed: [CatalogRowChange], _ catalog: ComponentCatalog) -> ChangeSet {
        var set = ChangeSet()
        for change in committed {
            guard let row = change.row else { continue }
            let object = ChangeSet.Object(document: catalog.document, kind: "catalog record", slot: 0, catalogKey: .init(catalog: catalog.catalogID, schema: change.schema, table: change.table, row: row))
            if change.before == nil { set.added.append(object) } else if change.after == nil { set.removed.append(object) } else { set.changed.append(object) }
        }
        return set
    }
    /// The inverse row change. Only Local SQLite re-inserts an explicit identity; SQL Server assigns a new one (Q16).
    private func inverse(_ change: CatalogRowChange) -> CatalogRowChange {
        CatalogRowChange(schema: change.schema, table: change.table, row: change.after == nil && !(backend.base is SQLiteCatalogBackend) ? nil : change.row, before: change.after, after: change.before)
    }
    /// The row changes of `edits` on `catalog`: new cells validated, rows by key with the cells they were read with.
    private func rowChanges(_ edits: [CatalogEdit], _ catalog: ComponentCatalog) async throws -> [CatalogRowChange] {
        func table(_ schema: String, _ name: String) throws -> CatalogTable {
            guard let found = catalog.tables.first(where: { $0.schema == schema && $0.name == name }) else { throw CommandError.invalidArgument("unknown table or wrong field count") }
            return found
        }
        func table(_ key: CatalogRecordKey) throws -> CatalogTable {
            guard key.catalog == catalog.catalogID else { throw CommandError.invalidArgument("missing or foreign catalog row") }
            return try table(key.schema, key.table)
        }
        var changes: [CatalogRowChange] = [], slots: [CatalogRecordKey: Int] = [:]
        /// A second change of one row in the same apply continues the first: its prior must be the first one's result.
        func fold(_ key: CatalogRecordKey, prior: [CatalogCell], after: [CatalogCell]?) throws {
            guard let slot = slots[key] else {
                slots[key] = changes.count
                changes.append(.init(schema: key.schema, table: key.table, row: key.row, before: prior, after: after)); return
            }
            guard changes[slot].after == prior else { throw CommandError.invalidArgument("\(key.table)#\(key.row): a second edit of this row does not start from the first one's result") }
            changes[slot] = .init(schema: key.schema, table: key.table, row: key.row, before: changes[slot].before, after: after)
        }
        for edit in edits {
            switch edit {
            case let .add(schema, name, cells):
                try ComponentCatalog.validate(cells, table: try table(schema, name))
                changes.append(.init(schema: schema, table: name, row: nil, before: nil, after: cells))
            case let .edit(key, prior, cells):
                try ComponentCatalog.validate(cells, table: try table(key), prior: prior)
                if prior != cells { try fold(key, prior: prior, after: cells) }
            case let .duplicate(key, cells):
                // The source row is the prior: its unchanged cells keep their legacy bytes, as an edit's do.
                let definition = try table(key), source = try await read(key, catalog).cells, copy = cells ?? source
                try ComponentCatalog.validate(copy, table: definition, prior: source)
                changes.append(.init(schema: key.schema, table: key.table, row: nil, before: nil, after: copy))
            case let .delete(key, prior):
                try ComponentCatalog.validate(prior, table: try table(key), prior: prior)
                try fold(key, prior: prior, after: nil)
            case let .association(key, prior, kind, index, path, item):
                let definition = try table(key)
                try ComponentCatalog.validate(prior, table: definition, prior: prior)
                let inspection = try catalog.inspect(CatalogRecord(key: key, cells: prior), duplicateKeyCount: 0)
                guard inspection.references.contains(where: { $0.kind == kind && $0.index == index }) else { throw CommandError.invalidArgument("association slot is not mapped") }
                guard let (pathIndex, itemIndex) = inspection.associationColumns(kind, index: index) else {
                    throw CommandError.invalidArgument("missing or ambiguous association mappings")
                }
                var cells = prior; cells[pathIndex] = path; cells[itemIndex] = item
                try ComponentCatalog.validate(cells, table: definition, prior: prior)
                if prior != cells { try fold(key, prior: prior, after: cells) }
            case .addColumn: throw CommandError.invalidArgument("Add column is applied on its own")
            }
        }
        // Edits folded back to the row as read write nothing.
        return changes.filter { $0.before != $0.after }
    }
    private func logged<T>(_ action: String, as lease: ControlLease?, _ body: () async throws -> T) async throws -> T {
        do {
            let result = try await body()
            await session.recordOperation(action, as: lease); await announce()
            return result
        } catch {
            await session.recordOperation(action, as: lease, error: error as? CommandError ?? .refused(reason: String(describing: error))); await announce()
            throw error
        }
    }
    /// One committed transaction for all `edits` (a conflict refuses all of them), pushed on undo; redo is cleared. Add-column edits come
    /// alone: each is its own transaction and ends both histories (no `DROP COLUMN` undo). `base` only names the catalog: each row's
    /// prior cells are what is checked, so an edit to one record never goes stale because another changed.
    @discardableResult
    public func apply(_ edits: [CatalogEdit], base: CatalogSnapshot? = nil, label: String = "Edit catalog", as lease: ControlLease? = nil) async throws -> TransactionResult {
        try requireEditable()
        guard !closing, !retired else { throw CatalogError.invalid("catalog is closing") }
        pendingActions += 1; defer { finishAction() }
        if let mappingConflict { throw CatalogError.invalid(mappingConflict) }
        // ponytail: a failed retry is not this edit's failure; the next mapping save refuses with the reason.
        if pendingMapping != nil, !mappingSaving { _ = try? await settleMapping(as: lease) }
        await actionCheckpoint?("apply")
        let catalog = await session.current.document
        guard !retired, base.map({ $0.catalogID == catalog.catalogID }) ?? true else { throw CatalogError.invalid("closed or stale catalog draft") }
        let columns = edits.compactMap { edit -> (schema: String, table: String, name: String)? in if case let .addColumn(schema, table, name) = edit { (schema, table, name) } else { nil } }
        if !columns.isEmpty {
            guard columns.count == edits.count else { throw CommandError.invalidArgument("Add column is applied on its own") }
            return try await logged(label, as: lease) { try await addColumns(columns, label: label, as: lease) }
        }
        let changes = try await rowChanges(edits, catalog)
        return try await logged(label, as: lease) {
            try await exclusive {
                try await session.authorizeMutation(as: lease)
                // A write queued before this one may have changed the definition: the changes were validated against `catalog`, the fresh value is republished.
                let fresh = await session.current.document
                for change in changes where catalog.tables.first(where: { $0.schema == change.schema && $0.name == change.table })?.columns
                    != fresh.tables.first(where: { $0.schema == change.schema && $0.name == change.table })?.columns {
                    throw CommandError.refused(reason: "The columns of \(change.table) changed while this edit waited: nothing was written, edit again")
                }
                let (committed, interrupted) = try await landed(changes)
                guard !committed.isEmpty else { return TransactionResult(label: label, version: await session.current.token) }
                undoStack.append(ChangeGroup(label: label, client: lease?.client, changes: committed)); redoStack = []
                while undoStack.count > historyLimit { undoStack.removeFirst(); trimmed += 1 }
                recount(committed, fresh)
                let version = await session.republish(fresh)
                if interrupted { throw SQLServerCatalogError.commitInterrupted(saved: true) }
                return TransactionResult(label: label, version: version, changes: changeSet(committed, fresh))
            }
        }
    }
    private func addColumns(_ columns: [(schema: String, table: String, name: String)], label: String, as lease: ControlLease?) async throws -> TransactionResult {
        try await exclusive {
            try await session.authorizeMutation(as: lease)
            await actionCheckpoint?("addColumn")
            for (schema, table, name) in columns {
                let current = await session.current.document
                guard let definition = current.tables.first(where: { $0.schema == schema && $0.name == table }) else { throw CommandError.invalidArgument("unknown table") }
                // A nullable text column: unbounded on Local SQLite; SQL Server types it by name (`CatalogRoles.sqlServerColumn`, Q17).
                let column = CatalogColumn(name: name, ordinal: (definition.columns.last?.ordinal ?? 0) + 1, type: "varchar", max_length: -1,
                                           nullable: true, collation: "UTF8_DISPLAY", codepage: 65001)
                let backend = backend
                try await Task.detached { try await backend.addColumn(schema: schema, table: table, column: column) }.value
                undoStack = []; redoStack = []
                let read = try await backend.schema()
                let next = backend.base is SQLiteCatalogBackend ? try Self.definition(current.catalogID, read, document: current.document)
                    : try ComponentCatalog(catalogID: current.catalogID, tables: read.tables, dblib: current.dblib, metadata: current.metadata, document: current.document)
                counts = read.counts; _ = await session.republish(next)
            }
            return TransactionResult(label: label, version: await session.current.token)
        }
    }
    /// Commits the inverse of the last group (reverse order, before and after swapped: the prior image is the committed after-image).
    /// A conflict refuses with its reason and leaves both histories as they were.
    @discardableResult
    public func undo(as lease: ControlLease? = nil) async throws -> TransactionResult { try await step(undo: true, as: lease) }
    /// Commits the last undone group again.
    @discardableResult
    public func redo(as lease: ControlLease? = nil) async throws -> TransactionResult { try await step(undo: false, as: lease) }
    private func step(undo: Bool, as lease: ControlLease?) async throws -> TransactionResult {
        try requireEditable()
        guard !closing, !retired else { throw CatalogError.invalid("catalog is closing") }
        pendingActions += 1; defer { finishAction() }
        let action = undo ? "undo" : "redo"
        await actionCheckpoint?(action)
        return try await logged(action, as: lease) {
            try await exclusive {
                try await session.authorizeMutation(as: lease)
                guard let group = (undo ? undoStack : redoStack).last else { throw undo ? CommandError.nothingToUndo : CommandError.nothingToRedo }
                // Q16: SQL Server re-inserts a deleted row with a new identity value; when that value is the DbLib key, placed parts lose it.
                // Redo of an undone add re-inserts it the same way (DF-949).
                let sql = backend.base as? SQLServerCatalogBackend, reinserts = { (change: CatalogRowChange) in undo ? change.after == nil : change.before == nil }
                if let sql, let lost = group.changes.first(where: { reinserts($0) && sql.generatesKey(schema: $0.schema, table: $0.table) }) {
                    throw CommandError.refused(reason: "\(undo ? "Undo" : "Redo") would re-insert the \(undo ? "deleted" : "added") \(lost.table) record with a new identity value, which is its DbLib key: the placed parts' Design Item IDs would no longer match")
                }
                let catalog = await session.current.document
                let (committed, interrupted) = try await landed(undo ? group.changes.reversed().map(inverse) : group.changes)
                if undo { undoStack.removeLast(); redoStack.append(ChangeGroup(label: group.label, client: group.client, changes: committed.reversed().map(inverse))) }
                else { redoStack.removeLast(); undoStack.append(ChangeGroup(label: group.label, client: group.client, changes: committed)) }
                recount(committed, catalog)
                // Q16 "and say so": a re-inserted row has a new value in the table's identity column (not its DbLib key, else refused above).
                let identities = Set(group.changes.compactMap { change in reinserts(change) ? sql?.identityColumn(schema: change.schema, table: change.table).map { "\(change.table).\($0)" } : nil }).sorted()
                let notice = identities.isEmpty ? nil : "The re-inserted record\(identities.count == 1 ? " has" : "s have") a new \(identities.joined(separator: ", ")) value"
                let version = await session.republish(catalog)
                if interrupted { throw SQLServerCatalogError.commitInterrupted(saved: true) }
                return TransactionResult(label: group.label, version: version, changes: changeSet(committed, catalog), notice: notice)
            }
        }
    }
}
