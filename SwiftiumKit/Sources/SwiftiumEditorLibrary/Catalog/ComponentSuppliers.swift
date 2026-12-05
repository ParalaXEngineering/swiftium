import Foundation
import SwiftiumModel
import SwiftiumSession

/// One supplier of a record (component detail plan, multi-supplier model): a link (a Supplier n / Supplier Part Number n pair) or a credentialed
/// provider the record has no link to.
public struct SupplierEntry: Identifiable, Equatable, Sendable {
    /// `notAsked`: no request yet (or not needed: `firstHit` stopped before it); `noAPI`: no client for this name or no credential (Q7).
    public enum State: Equatable, Sendable { case notAsked, asked, foundByNumber, foundByMPN, candidates, notFound, failed(String), noAPI }
    /// The index in the set.
    public let id: Int
    /// The Supplier cell as spelt, or the provider's title for an unlinked one.
    public let name: String
    /// The provider the name is recognized as (`SupplierPair.names`); nil for a raw name (LCSC, Farnell, anything typed).
    public let provider: SupplierProvider?
    /// The supplier part number of the link; empty for an unlinked provider.
    public let number: String
    /// The index in `SupplierPair.links`; nil for an unlinked provider.
    public let link: Int?
    public internal(set) var state: State
    /// The part found, or the one candidate the record's footprints settle on (`SupplierCandidates.settled`, state `candidates`).
    public internal(set) var part: SupplierPart?
    public internal(set) var candidates: [SupplierPart] = []
}

/// Q9 rules, the parser part: whether two texts a library under the Swiftium convention holds the same fact under `column`. Tests stub it.
public protocol SupplierValueNormalizing: Sendable {
    func same(_ a: String, _ b: String, column: String?) -> Bool
}
/// The naming plan's parser: equal quantities in a Swiftium quantity, bound or dual column (`Quantity.equal`); any other column compares exactly.
public struct NamingParserNormalizer: SupplierValueNormalizing {
    public init() {}
    public func same(_ a: String, _ b: String, column: String?) -> Bool {
        SupplierFieldColumns.quantityHeader(column, .swiftium).map { Quantity.equal(a, b, header: $0) } ?? false
    }
}

/// The supplier set of a record and what is done with it: fetch (Q8), rows over several parts (`SupplierEnrichment`), disagreement (Q9) and Apply (Q1).
public enum ComponentSuppliers {
    public enum Mode: Sendable { case all, firstHit }
    public enum End: Equatable, Sendable { case finished, rateLimited, cancelled }
    /// Apply's outcome. `refused`: nothing was written. `reRead`: a step after the mapping save failed (the new columns, one by one so some may exist, or
    /// the value transaction, refused whole: a record changed since it was read, or the backend said no); the saved mapping and any added columns stay; read the table and records again.
    public enum ApplyResult: Equatable, Sendable { case applied, nothing, refused(String), reRead(String) }
    /// Fields whose value is the supplier's own: they never disagree.
    static let perSupplier: Set<SupplierField> = [.supplierPartNumber, .productURL, .rawLifecycle]

    /// The record's links in pair order, then the providers of `defaultOrder` it has no link to (Q5: the caller passes the credentialed ones, in the library's order).
    public static func set(_ record: CatalogRecord, table: CatalogTable, labels: [String: String], defaultOrder: [SupplierProvider]) -> [SupplierEntry] {
        set(links: SupplierPair.links(record, table: table, labels: labels), defaultOrder: defaultOrder)
    }
    static func set(links: [(supplier: String, number: String)], defaultOrder: [SupplierProvider]) -> [SupplierEntry] {
        var entries = links.enumerated().map { index, link in
            let provider = SupplierProvider.allCases.first { SupplierPair.names(link.supplier, $0) }
            return SupplierEntry(id: index, name: link.supplier, provider: provider, number: link.number, link: index, state: provider == nil ? .noAPI : .notAsked)
        }
        for provider in defaultOrder where !entries.contains(where: { $0.provider == provider }) {
            entries.append(SupplierEntry(id: entries.count, name: provider.title, provider: provider, number: "", link: nil, state: .notAsked))
        }
        return entries
    }

    /// Q8. Pass 1 asks each entry with a client, in order, by its part number then the MPN (`SupplierClient.part(supplierPartNumber:manufacturerPartNumber:)`);
    /// `firstHit` stops at the first found entry. Pass 2 (with `search` and an MPN) searches the MPN for candidates: `all` at every entry pass 1 missed,
    /// `firstHit` only when nothing was found, stopping at the first answer. Each change is sent to `update` as it happens. A 429 stops the fetch (as
    /// `SupplierSync` does); cancellation keeps what arrived (the entry in flight goes back to `notAsked`); another error fails that entry and goes on.
    /// Mouser's pacing is the client's (`RequestPacer.shared`).
    public static func fetch(_ set: [SupplierEntry], mpn: String, footprints: [String], mode: Mode, search: Bool = true,
                             client: @Sendable (SupplierProvider) -> (any SupplierClient)?, update: @Sendable (SupplierEntry) async -> Void = { _ in }) async -> (entries: [SupplierEntry], end: End) {
        var entries = set
        let mpn = mpn.trimmingCharacters(in: .whitespaces)
        func emit(_ index: Int, _ state: SupplierEntry.State, _ part: SupplierPart? = nil, _ candidates: [SupplierPart] = []) async {
            entries[index].state = state; entries[index].part = part; entries[index].candidates = candidates
            await update(entries[index])
        }
        func found() -> Bool { entries.contains { $0.state == .foundByNumber || $0.state == .foundByMPN } }
        var missed: [(index: Int, client: any SupplierClient)] = []
        // One request round for an entry; nil to go on, else the fetch ends.
        func ask(_ index: Int, _ provider: SupplierProvider, _ body: () async throws -> Void) async -> End? {
            do {
                try Task.checkCancellation()
                await emit(index, .asked)
                try await body()
                if Task.isCancelled { return .cancelled }
            } catch SupplierError.http(status: 429) {
                await emit(index, .failed(SupplierSync.rateLimited)); return .rateLimited
            } catch is CancellationError {
                if entries[index].state == .asked { await emit(index, .notAsked) }
                return .cancelled
            } catch {
                await emit(index, .failed("\(provider.title): \(SupplierLookup.text(error))"))
            }
            return nil
        }
        for index in entries.indices {
            guard let provider = entries[index].provider, let client = client(provider) else { await emit(index, .noAPI); continue }
            if mode == .firstHit && found() { continue }
            let number = entries[index].number
            if let end = await ask(index, provider, {
                if let hit = try await client.part(supplierPartNumber: number, manufacturerPartNumber: mpn) {
                    let byNumber = !number.isEmpty && hit.supplierPartNumber?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(number.trimmingCharacters(in: .whitespaces)) == .orderedSame
                    await emit(index, byNumber ? .foundByNumber : .foundByMPN, hit)
                } else {
                    missed.append((index, client)); await emit(index, .notFound)
                }
            }) { return (entries, end) }
        }
        guard search, !mpn.isEmpty, mode == .all || !found() else { return (entries, .finished) }
        for (index, client) in missed {
            var answered = false
            if let end = await ask(index, client.provider, {
                let parts = try await client.search(keyword: mpn, limit: 5)
                answered = !parts.isEmpty
                await emit(index, parts.isEmpty ? .notFound : .candidates, SupplierCandidates.settled(parts, mpn: mpn, footprints: footprints), parts)
            }) { return (entries, end) }
            if mode == .firstHit && answered { break }
        }
        return (entries, .finished)
    }

    /// The rows over the found parts of a record (`SupplierEnrichment`), in the order given (6a: the set, 6b: the table order). The mapping step lists
    /// every part's parameters (the first part's value wins for a sample). `previous` carries the column choices, ticks and picks (a part arriving
    /// later rebuilds the rows without losing them). Nil without a part.
    public static func enrichment(_ parts: [SupplierPart], record: CatalogRecord, table: CatalogTable, mappings: [CatalogDraftMapping], overrides: [String: String],
                                  convention: NamingConvention = .none, style: QuantityStyle = .init(), today: Date = Date(), previous: SupplierEnrichment? = nil,
                                  normalizer: any SupplierValueNormalizing = NamingParserNormalizer()) -> SupplierEnrichment? {
        guard var merged = parts.first else { return nil }
        for part in parts.dropFirst() { merged.parameters.merge(part.parameters) { first, _ in first } }
        var current: [String: String] = [:]
        for (column, cell) in zip(table.columns, record.cells) { if let text = cell.text, !text.isEmpty { current[column.name] = text } }
        let step = SupplierFieldStep(table: table, mappings: mappings, overrides: overrides, part: merged, today: today, convention: convention, style: style)
        var result = SupplierEnrichment(step: step, parts: parts, current: current, previous: previous, normalizer: normalizer)
        if let previous {
            // A pick is an index into `parts`; a relink reorders them, so it follows its provider (dropped when that provider is gone).
            result.picks = previous.picks.compactMapValues { old in
                previous.parts.indices.contains(old) ? parts.firstIndex { $0.provider == previous.parts[old].provider } : nil
            }
            result.overrides = previous.overrides
        }
        return result
    }

    /// Q9 rules: two texts differ unless equal, or, under the Swiftium convention, the normalizer (the naming parser) calls them the same under `column`.
    /// True when any two of `values` differ.
    public static func differ(_ values: [String], column: String?, convention: NamingConvention, normalizer: any SupplierValueNormalizing = NamingParserNormalizer()) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { a == b || convention == .swiftium && normalizer.same(a, b, column: column) }
        return values.indices.contains { index in values[..<index].contains { !same($0, values[index]) } }
    }

    /// Q1 Apply over records of `table`, each with its rows. Three steps, because an add-column edit is alone in its `apply` call (a history barrier,
    /// `CatalogSession.apply`): (1) the mapping keys the rows imply (`confirmedStep`) saved through `saveMapping`, a failure applies nothing; (2) the new
    /// columns ("Store in > New column" of a writing row) as one add-column call; (3) every written value as one row transaction with prior cells, one
    /// undo step. A refused row transaction writes none of its rows and returns `reRead`. Refused before any write while two rows share a column.
    @MainActor public static func apply(_ items: [(record: CatalogRecord, enrichment: SupplierEnrichment)], table: CatalogTable, session: CatalogSession,
                                        label: String = "Apply supplier values", saveMapping: ([String: String?]) async throws -> Void) async -> ApplyResult {
        if let shared = items.first(where: { !$0.enrichment.step.conflicts.isEmpty })?.enrichment.step.conflicts { return .refused(SupplierSync.sameColumn(shared)) }
        let names = table.columns.map(\.name)
        let writes = items.map { $0.enrichment.rows.filter(\.writes).compactMap { row in row.column.map { (column: $0, text: row.proposed) } } }
        var added: [String] = []
        for write in writes.joined() where !names.contains(write.column) && !added.contains(write.column) { added.append(write.column) }
        let all = names + added
        var mapping: [String: String?] = [:]
        // A column that is neither in the table nor added (a new column whose row is not written) is not saved.
        for item in items { for (key, column) in item.enrichment.confirmedStep.changes.set where column.map({ $0.isEmpty || all.contains($0) }) ?? true { mapping[key] = column } }
        let edits = zip(items, writes).compactMap { item, writes -> CatalogEdit? in
            let prior = item.record.cells + added.map { _ in CatalogCell.null }
            var cells = prior
            for write in writes { if let index = all.firstIndex(of: write.column) { cells[index] = .text(write.text) } }
            return cells == prior ? nil : .edit(key: item.record.key, prior: prior, cells: cells)
        }
        guard !mapping.isEmpty || !edits.isEmpty else { return .nothing }
        do { if !mapping.isEmpty { try await saveMapping(mapping) } } catch { return .refused("The field mapping could not be saved: \(error)") }
        if !added.isEmpty {
            do { _ = try await session.apply(added.map { .addColumn(schema: table.schema, table: table.name, name: $0) }, label: label) }
            catch { return .reRead("The new columns could not be added: \(error); the field mapping was saved") }
        }
        guard !edits.isEmpty else { return .applied }
        do { _ = try await session.apply(edits, label: label) } catch { return .reRead("Nothing was applied: \(error)") }
        return .applied
    }
}

extension SupplierEnrichment {
    /// "Store in > New column": the row's column becomes the name the naming rule gives its attribute (`ColumnHeader.newColumnName`; of a range's
    /// (min) and (max) names the first, a `max:` row's the (max) one); Apply adds it. Nil, nothing changed, when the table already has a column of that name (store in it instead).
    @discardableResult public mutating func storeInNewColumn(_ id: String, table: CatalogTable) -> String? {
        guard let name = newColumnName(id, table: table) else { return nil }
        setColumn(name, for: id)
        return name
    }
    /// The name `storeInNewColumn` would give row `id`'s new column (the menu shows it); nil when the table has a column of that name.
    public func newColumnName(_ id: String, table: CatalogTable) -> String? { rows.first { $0.id == id }.flatMap { newColumnName($0, table: table) } }
    func newColumnName(_ row: Row, table: CatalogTable) -> String? {
        // A min/max row's own value is one bound: its name comes from the whole range (`rangeNames`).
        let side = SupplierField.parameter(row.id)?.transform, range = side == .min || side == .max ? rangeNames(row) : nil
        guard let name = range.map({ side == .min ? $0.min : $0.max })
                ?? ColumnHeader.newColumnName(attribute: SupplierField.parameterName(row.id) ?? row.title, sample: row.proposed, convention: step.convention).first,
              !table.columns.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        return name
    }
}
