import Foundation
import SwiftiumModel
import SwiftiumDerived

extension PartCatalog {
    public static func categories(text: String = "", filters: [String: [PartFilter]] = [:], in sources: [PartCatalogSource]) async throws -> [PartCategory] {
        var categories: [PartCategory] = []
        for source in sources {
            try Task.checkCancellation()
            switch source {
            case let .database(url, session, _):
                categories += try await session.partCategories(source: url, text: text, filters: filters)
            case .library, .integrated:
                let id = PartCategoryID(source: source.url)
                let total = try await search("", in: [source]).count
                let matching = filters.keys.allSatisfy({ ["Name", "Description"].contains($0) })
                    ? try await query(.init(category: id, text: text, filters: filters), in: [source]).total : 0
                categories.append(.init(id: id, name: source.url.lastPathComponent, library: source.url.lastPathComponent, total: total, matching: matching))
            }
        }
        return categories
    }
    /// The rows of `query`: a database's result has no facets (`facet`, on demand); a library's keeps its cheap ones.
    public static func query(_ query: PartQuery, in sources: [PartCatalogSource]) async throws -> PartQueryResult {
        switch try source(query, sources) {
        case let .database(_, session, _): return try await session.partQuery(query)
        case let source: return try await library(query, source)
        }
    }
    /// One column's "+ Filter" values for `query`, asked when the popover opens the column.
    public static func facet(_ query: PartQuery, column: String, in sources: [PartCatalogSource]) async throws -> PartFacet {
        switch try source(query, sources) {
        case let .database(_, session, _): return try await session.partFacet(query, column: column)
        case let source:
            guard let facet = try await library(query, source).facets.first(where: { $0.column == column }) else { throw CatalogError.invalid("unknown facet column \(column)") }
            return facet
        }
    }
    /// A database category's table snapshot (nil for a library): Place Part builds its display table from it once per serial.
    public static func tableSnapshot(_ category: PartCategoryID, in sources: [PartCatalogSource]) async throws -> CatalogTableSnapshot? {
        guard let schema = category.schema, let table = category.table,
              case let .database(_, session, _)? = sources.first(where: { $0.url == category.source }) else { return nil }
        return try await session.tableSnapshot(schema: schema, table: table)
    }
    private static func source(_ query: PartQuery, _ sources: [PartCatalogSource]) throws -> PartCatalogSource {
        let matching = sources.filter { $0.url == query.category.source }
        guard matching.count == 1, let source = matching.first else { throw CatalogError.invalid("unknown or ambiguous part source") }
        return source
    }
    private static func library(_ query: PartQuery, _ source: PartCatalogSource) async throws -> PartQueryResult {
        guard query.category.schema == nil, query.category.table == nil else { throw CatalogError.invalid("unknown library category") }
        let rows = try await search(query.text, in: [source]).map {
            PartQueryRow(id: $0.id, key: $0.name, description: $0.description,
                         cells: ["Name": .text($0.name), "Description": .text($0.description)], refusal: nil)
        }
        return try query.result(rows: rows, columns: [.init(name: "Name", parameter: "Name", isKey: true), .init(name: "Description", parameter: "Description")])
    }
    /// Place Part's "Already in project" set (`PartQuery.onlyInProject`): every placed part's (table, design item ID), from
    /// the project's compile, or a lone sheet's own components when there is no project.
    public static func placedKeys(compiled: CompiledProject?, sheet: SchematicObjects? = nil) -> Set<PartProjectKey> {
        if let compiled { return Set(compiled.components.map(\.placedPart)) }
        return Set(sheet?.components.map { .init(table: $0.databaseTable, designItemID: $0.designItemID.isEmpty ? $0.libraryReference : $0.designItemID) } ?? [])
    }
    /// Revalidates persisted identity and key uniqueness against the current working session.
    public static func prepare(_ row: PartQueryRow, category: PartCategoryID, in sources: [PartCatalogSource], part: Int = 1) async throws -> PlacingPart {
        let matching = sources.filter { $0.url == category.source }
        guard matching.count == 1, let source = matching.first else { throw CatalogError.invalid("unknown or ambiguous part source") }
        let choice: PartSearchResult
        switch source {
        case let .database(url, session, _):
            guard let key = row.record, key.schema == category.schema, key.table == category.table,
                  row.id == ComponentCatalog.partID(source: url, key: key) else { throw CatalogError.missingRecord }
            let current = try await session.inspect(key)
            choice = .init(id: row.id, name: current.mapped.first(where: \.isKey)?.value.display ?? "", description: row.description,
                           library: url.lastPathComponent, source: source, item: nil, entry: nil, row: key)
        case .library, .integrated:
            guard let current = try await search("", in: [source]).first(where: { $0.id == row.id }) else { throw CatalogError.missingRecord }
            choice = current
        }
        return try await prepare(choice, part: part)
    }
}
