import Foundation
import SwiftiumModel
import SwiftiumDerived

/// A choice keeps source identity, including duplicate names and database row keys.
public struct PartSearchResult: Identifiable, Sendable, Encodable {
    public let id: String
    public let name, description, library: String
    let source: PartCatalogSource
    let item: EditableLibraryItemID?
    let entry: CatalogLibraryEntry?
    let row: CatalogRecordKey?
    private enum CodingKeys: String, CodingKey { case id, name, description, library }
}
public enum PartCatalogSource: Sendable {
    case library(URL, LibraryEditingSession)
    case integrated(URL, CatalogReferenceResolver)
    case database(URL, CatalogSession, CatalogReferenceResolver?)
    public var url: URL {
        switch self { case let .library(url, _), let .integrated(url, _), let .database(url, _, _): url }
    }
}
public struct PlacingPart: Sendable {
    public let item: EditableLibraryItem
    public let part: Int
    public let library: String
    public let database: CatalogInspection?
    public init(item: EditableLibraryItem, part: Int = 1, library: String, database: CatalogInspection? = nil) {
        self.item = item; self.part = part; self.library = library; self.database = database
    }
    /// The symbol's parts (stored `PARTCOUNT` - 1, as `SchematicEdit.place`).
    public var partCount: Int { max(1, (item.schematic?.drawingOrder.first.flatMap { item.schematic?.nodes[$0]?.properties["PARTCOUNT"] }.flatMap(Int.init) ?? 2) - 1) }
    /// Altium's next-part placement: the next part, Part A after the last.
    public var next: PlacingPart { .init(item: item, part: part % partCount + 1, library: library, database: database) }
    /// Prepare geometry and model links once per orientation; pointer updates only translate this fragment.
    public func prepared(quarterTurns: Int = 0, mirrored: Bool = false) throws -> SchematicEdit {
        try edit(at: .init(), quarterTurns: quarterTurns, mirrored: mirrored)
    }
    public func edit(at point: SchematicPoint, quarterTurns: Int = 0, mirrored: Bool = false) throws -> SchematicEdit {
        try .place(item, part: part, at: point, library: library, database: database, quarterTurns: quarterTurns, mirrored: mirrored)
    }
}
public enum PartCatalog {
    /// Geometry access is optional for browsing rows; placement still requires a valid resolver.
    public static func load(_ url: URL, catalog: URL? = nil, root: URL? = nil,
                            store: DocumentStore, owner: DocumentStore.Owner, connectionOptions: DatabaseConnectionOptions = .init()) async throws -> (source: PartCatalogSource, issues: [String]) {
        switch url.pathExtension.lowercased() {
        case "schlib": return (.library(url, try await store.library(at: url, for: owner)), [])
        case "intlib": return (.integrated(url, try CatalogReferenceResolver(file: url)), [])
        case "sqlite", "dblib":
            let session: CatalogSession
            if url.pathExtension.lowercased() == "dblib", catalog == nil {
                session = try await store.catalog(at: url, for: owner, connectionOptions: connectionOptions)
            } else {
                session = try await store.catalog(at: catalog ?? url, for: owner)
                if url.pathExtension.lowercased() == "dblib" { try await DatabaseLibrary.validate(DatabaseLibrary.definition(at: url), session: session) }
            }
            do { return (.database(url, session, try root.map { try CatalogReferenceResolver(root: $0) }), []) }
            catch { return (.database(url, session, nil), ["Library folder access needs relinking: \(error)"]) }
        default: throw CatalogError.invalid("part-search expects SchLib, IntLib, DbLib or a local SQLite catalog")
        }
    }
    /// Reuses canonical working libraries and the catalog's existing folded search index; at most 200 rows per database
    /// (the legacy flat list; Place Part uses `query`).
    public static func search(_ text: String, in sources: [PartCatalogSource]) async throws -> [PartSearchResult] {
        var results: [PartSearchResult] = []
        let query = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        func matches(_ strings: String...) -> Bool {
            query.isEmpty || strings.contains { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")).contains(query) }
        }
        for source in sources {
            try Task.checkCancellation()
            switch source {
            case let .library(url, session):
                let library = await session.current.document
                for id in library.order {
                    guard let item = library.items[id], matches(item.name, item.description, url.lastPathComponent) else { continue }
                    results.append(.init(id: url.path + "#" + String(id.slot), name: item.name, description: item.description, library: url.lastPathComponent, source: source, item: id, entry: nil, row: nil))
                }
            case let .integrated(url, resolver):
                for entry in try await resolver.list(url).entries where entry.kind == .symbol && matches(entry.name, entry.description, url.lastPathComponent) {
                    results.append(.init(id: url.path + "#" + String(entry.index), name: entry.name, description: entry.description, library: url.lastPathComponent, source: source, item: nil, entry: entry, row: nil))
                }
            case let .database(url, session, _):
                let page = try await session.page(text, mode: .unicodeFolded, offset: 0, limit: 200)
                    for row in page.rows {
                        let key = row.record.key
                        let name = row.mapped.first(where: \.isKey)?.value.display ?? row.references.first(where: { $0.kind == .symbol })?.item ?? "Row \(key.row)"
                        let description = row.mapped.first { $0.parameter.caseInsensitiveCompare("[Description]") == .orderedSame }?.value.display ?? ""
                        results.append(.init(id: ComponentCatalog.partID(source: url, key: key), name: name, description: description, library: url.lastPathComponent + " · " + key.table, source: source, item: nil, entry: nil, row: key))
                    }

            }
        }
        return results
    }
    /// Revalidates the selected identity; a row must resolve exactly one supported symbol.
    public static func prepare(_ result: PartSearchResult, part: Int = 1) async throws -> PlacingPart {
        let item: EditableLibraryItem, database: CatalogInspection?, library: String
        switch result.source {
        case let .library(url, session):
            let model = await session.current.document
            guard let id = result.item, let selected = model.items[id], selected.name == result.name else { throw CatalogError.invalid("The selected symbol was renamed or removed. Search again.") }
            item = try await session.loadedItem(id); database = nil; library = url.lastPathComponent
        case let .integrated(url, resolver):
            guard let entry = result.entry else { throw CatalogError.invalid("Missing integrated symbol") }
            item = try await resolver.placementSymbol(entry); database = nil; library = url.lastPathComponent
        case let .database(url, session, resolver):
            guard let key = result.row else { throw CatalogError.missingRecord }
            let row = try await session.inspect(key)
            if let reason = row.placementRefusal(library: url.lastPathComponent) { throw CatalogError.invalid(reason) }
            guard let resolver else { throw CatalogError.invalid("Configure Library folder in Settings > Libraries to place this row.") }
            let references = row.references.filter { $0.kind == .symbol }
            guard references.count == 1 else { throw CatalogError.invalid("The row needs one unambiguous symbol association.") }
            let resolved = try await resolver.resolve(references[0])
            guard [.found, .foundByFallback].contains(resolved.status), resolved.candidates.count == 1, let entry = resolved.candidates.first else {
                throw CatalogError.invalid((resolved.diagnostics + ["The row's symbol could not be resolved uniquely."]).joined(separator: "\n"))
            }
            item = try await resolver.placementSymbol(entry); database = row; library = url.lastPathComponent
        }
        let choice = PlacingPart(item: item, part: part, library: library, database: database)
        _ = try choice.edit(at: .init()) // Same validation and footprint links as placement.
        return choice
    }
}

extension SchematicEdit {
    public func translatedPlacement(to point: SchematicPoint) throws -> SchematicEdit {
        guard case let .insert(original, fonts) = self else { throw CommandError.invalidArgument("Expected a prepared placement") }
        var fragment = original; fragment.nodes = original.nodes.forked()
        if let root = fragment.drawingOrder.first { try fragment.transform([root], .move(dx: point.x, dy: point.y)) }
        return .insert(fragment, fonts: fonts)
    }
}
