import Foundation
import Synchronization
import SwiftiumModel

/// The value sets one backend connection holds for Place Part: the parsed-value caches of range filters and the "In project" key sets.
final class PartBackendCache: Sendable {
    private struct State {
        var created: Set<CatalogValueSetID> = []
        /// The keys each table's current project set holds; another key set gets a new set (a set only grows).
        var projects: [String: (keys: Set<PartProjectKey>, id: CatalogValueSetID)] = [:]
        var generation = 0
        /// The table's cache generation (`CachedCatalogBackend.generation(schema:table:)`) at each range set's last complete top-up.
        var toppedUp: [CatalogValueSetID: Int] = [:]
    }
    private let state = Mutex(State())
    /// The range set was topped up under this table generation: nothing was written or found changed since, so no top-up is needed.
    func isCurrent(_ id: CatalogValueSetID, _ generation: Int) -> Bool { state.withLock { $0.toppedUp[id] == generation } }
    func toppedUp(_ id: CatalogValueSetID, _ generation: Int) { state.withLock { $0.toppedUp[id] = generation } }
    /// Created value sets and filled project sets: marked once the backend call succeeded, so a failed or overlapping fill runs again
    /// (adding a value twice is harmless).
    func isCreated(_ id: CatalogValueSetID) -> Bool { state.withLock { $0.created.contains(id) } }
    func created(_ id: CatalogValueSetID) { _ = state.withLock { $0.created.insert(id) } }
    /// The name of the set that holds (or is to hold) exactly `keys` for `table`.
    func project(_ table: String, keys: Set<PartProjectKey>) -> CatalogValueSetID {
        state.withLock { s in
            if let known = s.projects[table], known.keys == keys { return known.id }
            s.generation += 1
            // ponytail: a replaced project set stays on the connection until it closes; drop it when the backend can.
            let id = CatalogValueSetID("project \(s.generation)")
            s.projects[table] = (keys, id)
            return id
        }
    }
}

/// What a table snapshot's Place Part rows (`TableSnapshot.partRows`) depend on besides its records.
struct PartRowsKey: Hashable, Sendable {
    let source: URL, columns: [String], key: String?, description: String?
}

/// Place Part on a `CatalogBackend`: a `PartQuery` and the categories request become a few backend calls; facet and group values are
/// sorted naturally here, leaf rows come in database order (owner Q7). Calls per refresh: categories 1, rows 1 (every matching row;
/// groups are built from them), duplicate keys 1; a facet (one column, on demand) 1. Each range-filtered column adds one top-up (its
/// cache build on first use; none while the table's generation is unchanged). On a session every call is answered in memory from the
/// table's snapshot (`CachedCatalogBackend`): no statement once the table is loaded.
enum PartBackendQuery {
    static func categories(source: URL, text: String, filters: [String: [PartFilter]], definition: ComponentCatalog,
                           backend: any CatalogBackend, cache: PartBackendCache) async throws -> [PartCategory] {
        guard text.utf8.count <= 4096 else { throw CatalogError.limit("part query text") }
        var requests: [CatalogCountRequest] = [], slots: [(total: Int, matching: Int?)] = []
        for table in definition.tables {
            requests.append(.init(schema: table.schema, table: table.name))
            // A filter on a column this table lacks matches nothing.
            guard filters.keys.allSatisfy({ name in table.columns.contains { $0.name == name } }) else { slots.append((requests.count - 1, nil)); continue }
            let predicate = try await self.predicate(text: text, project: nil, filters: filters, table: table, keyColumn: nil, backend: backend, cache: cache)
            requests.append(.init(schema: table.schema, table: table.name, predicate: .and(predicate)))
            slots.append((requests.count - 2, requests.count - 1))
        }
        var counts: [Int] = []
        for start in stride(from: 0, to: requests.count, by: 1000) { counts += try await backend.counts(Array(requests[start..<min(start + 1000, requests.count)])) }
        return zip(definition.tables, slots).map { table, slot in
            .init(id: .init(source: source, schema: table.schema, table: table.name), name: table.name, library: source.lastPathComponent,
                  total: counts[slot.total], matching: slot.matching.map { counts[$0] } ?? 0)
        }
    }

    /// The query's table and its Place Part columns, the query checked against them.
    private static func resolve(_ query: PartQuery, _ definition: ComponentCatalog) throws
        -> (table: CatalogTable, described: (columns: [PartColumn], key: String?, description: String?)) {
        guard let schema = query.category.schema, let name = query.category.table,
              let table = definition.tables.first(where: { $0.schema == schema && $0.name == name }),
              let described = definition.partColumns(schema: schema, table: name) else { throw CatalogError.invalid("unknown part category") }
        try query.validate(columns: described.columns)
        return (table, described)
    }

    /// One column's "+ Filter" values, asked when the popover opens the column (plan A1: no facet on the keystroke path). The text,
    /// "In project" and every other column's filters apply; the column's own are left out (the disjunctive rule). NULL and '' merge
    /// into "(empty)"; natural order; the first 200, `truncated` past them. One `groups` call: the first 201 values by byte order.
    static func facet(_ query: PartQuery, column: String, definition: ComponentCatalog, backend: any CatalogBackend, cache: PartBackendCache) async throws -> PartFacet {
        let (table, described) = try resolve(query, definition)
        guard described.columns.contains(where: { $0.name == column }) else { throw CatalogError.invalid("unknown facet column \(column)") }
        let others = query.filters.filter { $0.key != column }
        let predicate = try await predicate(text: query.text, project: query.onlyInProject, filters: others, table: table, keyColumn: described.key, backend: backend, cache: cache)
        let groups = try await backend.groups([.init(schema: table.schema, table: table.name, predicate: .and(predicate), columns: [column], limit: 201)])[0]
        var merged: [CatalogCell: Int] = [:]
        for group in groups where group.values.count == 1 { merged[.text(group.values[0].partValue), default: 0] += group.count }
        let values = merged.keys.sorted { PartQuery.order($0.display, $1.display) == .orderedAscending }
        return PartFacet(column: column, values: values.prefix(200).map { .init(value: $0.display, count: merged[$0]!) }, truncated: values.count > 200 || groups.count > 200)
    }

    /// The rows and groups of `query`; no facets (`facet`, on demand).
    static func query(_ query: PartQuery, definition: ComponentCatalog, backend: any CatalogBackend, cache: PartBackendCache) async throws -> PartQueryResult {
        let (table, described) = try resolve(query, definition)
        let columns = described.columns, source = query.category.source, schema = table.schema, name = table.name
        let every = try await predicate(text: query.text, project: query.onlyInProject, filters: query.filters, table: table, keyColumn: described.key, backend: backend, cache: cache)
        let order = query.sort.map { CatalogOrder(column: $0.column, descending: $0.direction == .descending, folded: $0.mode == .unicodeFolded, alternates: $0.alternates ?? []) } ?? .identity
        let keyIndex = described.key.flatMap { key in table.columns.firstIndex { $0.name == key } }
        // `rows[positions[n]]` is the n-th matching row.
        let rows: [PartQueryRow], positions: [Int], total: Int
        if let cached = backend as? CachedCatalogBackend {
            // Every matching row from the table snapshot in memory, so leaves hold all their rows (no paging, owner 2026-11-22). The
            // rows of the whole table are built once per snapshot (plan A2): a write, a probe that found the table changed or a
            // Refresh makes a new snapshot, a definition change a new key.
            let (snapshot, found) = try await cached.positions(.init(schema: schema, table: name, predicate: .and(every), order: order, limit: .max))
            let key = PartRowsKey(source: source, columns: table.columns.map(\.name), key: described.key, description: described.description)
            if let kept = snapshot.partRows.withLock({ $0?.key == key ? $0?.rows : nil }) { rows = kept } else {
                // Row refusals: the backend's duplicate-key counts (SQL Server), else every key of the snapshot counted here.
                var duplicates: [CatalogCell: Int] = [:], missing = 0
                if let keyIndex {
                    // The backend's counts hold the repeated keys only: any other key counts 1.
                    if let counted = snapshot.duplicateKeyCounts { duplicates = counted } else { for record in snapshot.records { duplicates[record.cells[keyIndex], default: 0] += 1 } }
                    missing = 1
                }
                rows = try build(snapshot.records, table: table, described: described, source: source, duplicates: duplicates, missing: missing)
                snapshot.partRows.withLock { $0 = (key, rows) }
            }
            positions = found; total = found.count
        } else {
            // A bare backend (tests) caps one request at 10,000 rows.
            let found = try await backend.rows(.init(schema: schema, table: name, predicate: .and(every), order: order, limit: 10_000))
            let records = found.rows
            // Row refusals: the backend's duplicate-key counts, else one GROUP BY over the page keys (as `CatalogSession.inspections`).
            var duplicates: [CatalogCell: Int] = [:], missing = 0
            if let counted = found.duplicateKeyCounts, keyIndex != nil, !records.isEmpty { duplicates = counted; missing = 1 }
            else if let key = described.key, let keyIndex, !records.isEmpty {
                let values = ordered(records.map { $0.cells[keyIndex] })
                let requests = stride(from: 0, to: values.count, by: 10_000).map {
                    CatalogGroupRequest(schema: schema, table: name, predicate: .anyOf(column: key, values: Array(values[$0..<min($0 + 10_000, values.count)])), columns: [key], limit: 10_000)
                }
                let groups = try await backend.groups(requests).flatMap { $0 }
                for group in groups where group.values.count == 1 { duplicates[group.values[0]] = group.count }
                // No group at all: the backend cannot group this key column (text, ntext, image, xml), so the count is unknown (0).
                missing = groups.isEmpty ? 0 : 1
            }
            rows = try build(records, table: table, described: described, source: source, duplicates: duplicates, missing: missing)
            positions = Array(rows.indices); total = found.total
        }
        let tree: PartQueryGroup
        if query.grouping.isEmpty {
            tree = .init(path: [], count: total, groups: [], rows: positions.map { rows[$0] }, offset: 0, limit: max(1, positions.count))
        } else {
            // NULL and '' merge into "(empty)".
            var leafRows: [[CatalogCell]: [Int]] = [:]
            for position in positions {
                leafRows[query.grouping.map { CatalogCell.text((rows[position].cells[$0] ?? .null).partValue) }, default: []].append(position)
            }
            func node(_ path: [String], _ paths: [[CatalogCell]]) -> PartQueryGroup {
                let count = paths.reduce(0) { $0 + leafRows[$1]!.count }
                if path.count == query.grouping.count {
                    let leaf = leafRows[path.map(CatalogCell.text)] ?? []
                    return .init(path: path, count: count, groups: [], rows: leaf.map { rows[$0] }, offset: 0, limit: max(1, leaf.count))
                }
                let buckets = Dictionary(grouping: paths) { $0[path.count] }
                let children = buckets.keys.sorted { PartQuery.order($0.display, $1.display) == .orderedAscending }.map { node(path + [$0.display], buckets[$0]!) }
                return .init(path: path, count: count, groups: children, rows: [], offset: 0, limit: 0)
            }
            tree = node([], Array(leafRows.keys))
        }
        return .init(category: query.category, total: total, columns: columns, facets: [], tree: tree)
    }
    /// The Place Part row of each record: its cells by column name, key, description and placement refusal (`duplicates`: rows per
    /// key value; `missing`: the count of a key it lacks).
    private static func build(_ records: [CatalogRecord], table: CatalogTable, described: (columns: [PartColumn], key: String?, description: String?),
                              source: URL, duplicates: [CatalogCell: Int], missing: Int) throws -> [PartQueryRow] {
        let names = table.columns.map(\.name)
        let keyIndex = described.key.flatMap { key in names.firstIndex(of: key) }
        let descriptionIndex = described.description.flatMap { column in names.firstIndex(of: column) }
        return try records.enumerated().map { n, record in
            if n % 500 == 0 { try Task.checkCancellation() }
            let key = keyIndex.map { record.cells[$0] } ?? .null
            return PartQueryRow(id: ComponentCatalog.partID(source: source, key: record.key), key: key == .null ? "" : key.display,
                description: descriptionIndex.map { record.cells[$0] == .null ? "" : record.cells[$0].display } ?? "",
                cells: Dictionary(uniqueKeysWithValues: zip(names, record.cells)),
                refusal: catalogPlacementRefusal(table: table.name, library: source.lastPathComponent, keyColumn: described.key, key: key,
                                                 duplicateCount: duplicates[key] ?? missing),
                record: record.key)
        }
    }

    /// Distinct cells in a fixed order (text by UTF-8 bytes, integers, NULL): the same values always make the same request, so a
    /// repeated read hits the session's read cache (a `Set`'s order changes from one instance to the next).
    static func ordered(_ cells: some Sequence<CatalogCell>) -> [CatalogCell] {
        Set(cells).sorted { a, b in
            switch (a, b) {
            case let (.text(x), .text(y)): x.utf8.lexicographicallyPrecedes(y.utf8)
            case let (.integer(x), .integer(y)): x < y
            case (.text, _), (.integer, .null): true
            default: false
            }
        }
    }
    /// The text, "In project" and `filters` of one table as backend predicates; range filters top up (or build) their column's cache first.
    private static func predicate(text: String, project: Set<PartProjectKey>?, filters: [String: [PartFilter]], table: CatalogTable, keyColumn: String?,
                                  backend: any CatalogBackend, cache: PartBackendCache) async throws -> [CatalogPredicate] {
        var parts: [CatalogPredicate] = text.isEmpty ? [] : [.text(text, .unicodeFolded, columns: [])]
        if let project {
            let keys = Set(project.filter { $0.table.utf8.elementsEqual(table.name.utf8) })
            if let keyColumn {
                let id = cache.project(table.name, keys: keys)
                if !cache.isCreated(id) { try await backend.valueSet(id, add: keys.map { .init(.text($0.designItemID)) }); cache.created(id) }
                parts.append(.inSet(column: keyColumn, set: id))
            } else if !keys.contains(where: \.designItemID.isEmpty) {
                // Without a key column every row's key is "": only an empty project key matches.
                parts.append(.rows([]))
            }
        }
        for (column, tests) in filters.sorted(by: { $0.key < $1.key }) {
            guard let described = table.columns.first(where: { $0.name == column }) else { throw CatalogError.invalid("unknown filter column \(column)") }
            var low: Double?, high: Double?
            for test in tests {
                switch test {
                case let .anyOf(values): parts.append(.anyOf(column: column, values: values.flatMap { cells($0, described) }))
                case let .atLeast(value): low = max(low ?? value, value)
                case let .atMost(value): high = min(high ?? value, value)
                }
            }
            if low != nil || high != nil {
                parts.append(.numberRange(column: column, set: try await parsedValues(table, column, backend: backend, cache: cache), atLeast: low, atMost: high))
            }
        }
        return parts
    }
    /// The cells a filter value stands for: "(empty)" is NULL or '' (and the literal text), an int column takes its number.
    private static func cells(_ value: String, _ column: CatalogColumn) -> [CatalogCell] {
        if column.type == "int" { return value == "(empty)" ? [.null] : Int32(value).map { [.integer($0)] } ?? [] }
        return value == "(empty)" ? [.null, .text(""), .text(value)] : [.text(value)]
    }
    /// The column's parsed-value cache, topped up: the build and every top-up are the same loop, so a cancelled build resumes next time
    /// (inserted values stay). A value that does not parse goes in with no number, so it never comes back nor matches. A value the
    /// backend does not store comes back on every top-up (SQL Server's `distinct` already leaves out what its sets refuse): a batch
    /// with nothing new ends the loop, so it never spins. "Nothing new" is "the same batch as the last one": a batch is the first
    /// `batch` unstored distinct values in the column's order (a total order: DISTINCT leaves no ties; SQL Server's `distinct` has no
    /// order but already skips what its set refuses) and stored values never come back, so a batch whose values were all seen holds only refused ones, all of them in the last batch (a `Set` of every value
    /// seen cost 0.09 s Debug on 100,000 values, DF-937).
    private static func parsedValues(_ table: CatalogTable, _ column: String, backend: any CatalogBackend, cache: PartBackendCache) async throws -> CatalogValueSetID {
        let id = CatalogValueSetID("range \(table.schema.utf8.count):\(table.schema)\(table.name.utf8.count):\(table.name)\(column)")
        // Read before the top-up: a write, or an action probe that found the table changed, bumps the table's generation, so the next
        // query tops up again.
        let generation = (backend as? CachedCatalogBackend)?.generation(schema: table.schema, table: table.name)
        if let generation, cache.isCurrent(id, generation) { return id }
        if !cache.isCreated(id) { try await backend.valueSet(id, add: []); cache.created(id) }
        // 50,000 per batch (the `distinct` bound): each batch rescans and sorts every value not yet stored, so 10,000 made a
        // 100,000-value build 11 full scans (DF-937).
        let batch = 50_000
        var last: [CatalogCell] = []
        while true {
            try Task.checkCancellation()
            let values = try await backend.distinct(schema: table.schema, table: table.name, column: column, notIn: id, limit: batch)
            if values.isEmpty || values == last { break }
            last = values
            let entries = parsed(values)
            try await backend.valueSet(id, add: entries)
            if values.count < batch { break }
        }
        // A drop of the table during the top-up moved the generation: the next query tops up again.
        if let generation { cache.toppedUp(id, generation) }
        return id
    }
    /// The values with their parsed numbers, in parallel chunks of 4,096: one core parses 50,000 values in 0.06 s Debug (DF-937).
    static func parsed(_ values: [CatalogCell]) -> [CatalogValueSetEntry] {
        let chunk = 4096
        return Array(unsafeUninitializedCapacity: values.count) { buffer, count in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: (values.count + chunk - 1) / chunk) { c in
                for i in c * chunk..<min(values.count, (c + 1) * chunk) {
                    (out.baseAddress! + i).initialize(to: .init(values[i], number: parseEngineeringValue(values[i].display)?.number))
                }
            }
            count = values.count
        }
    }
}
