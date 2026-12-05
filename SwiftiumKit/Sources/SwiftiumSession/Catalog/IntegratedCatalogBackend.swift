import Foundation
import Synchronization
import AltiumFormats
import SwiftiumModel

/// A read-only `CatalogBackend` over one IntLib (intlib-catalog U1): one table "Components", one row per `LibCrossRef.Txt` component,
/// mapped as a DbLib maps a table, so the records table and the component page read an IntLib as any catalog.
///
/// Columns: Name (the key), Description, Library Ref (the component's symbol), Library Path, Footprint Ref / Footprint Path (its first
/// PCBLIB model), Footprint Ref n / Footprint Path n for the further ones (n from 2), Models (every model "TYPE name", comma separated),
/// then every parameter of the component records in first-seen order (NULL where a component has none; a name equal to one of the
/// columns above is left out). The paths are the IntLib's file name: the tab's file-only resolver (`CatalogReferenceResolver(file:)`)
/// resolves a reference to its own file against the embedded libraries.
///
/// `schema()` reads the file again (an edit in place replaced it, `CatalogSession.refresh`); the other reads answer from that read.
/// `CachedCatalogBackend` reads the table whole, so only the identity-order pages and plain counts are answered here. Nothing is ever
/// written: every write refuses.
final class IntegratedCatalogBackend: CatalogBackend {
    static let schemaName = "main", tableName = "Components"
    static let readOnly = "An integrated library is read-only: edit its embedded libraries, or Extract Sources."
    let url: URL
    let catalogID = UUID()
    private let state = Mutex<(columns: [String]?, rows: [[CatalogCell]], reads: Int)>((nil, [], 0))
    init(url: URL) { self.url = url }

    /// The Components table of `library` (`fileName`: the IntLib's, the paths of every row), its rows and the DbLib mapping.
    static func table(_ library: IntegratedLibrary, fileName: String) -> (table: CatalogTable, rows: [[CatalogCell]], dblib: CatalogDbLib) {
        // Each component's record, then one per model entry.
        var record = 0
        let components = library.components.map { component -> (component: IntegratedComponent, footprints: [String], values: [String: String], names: [String]) in
            defer { record += 1 + component.models.count }
            let footprints = component.models.filter { $0.type.caseInsensitiveCompare("PCBLIB") == .orderedSame }.map(\.name)
            return (component, footprints, library.parameters.indices.contains(record) ? library.parameters[record] : [:],
                    library.parameterNames.indices.contains(record) ? library.parameterNames[record] : [])
        }
        let slots = max(1, components.map(\.footprints.count).max() ?? 0)
        var maps: [(column: String, parameter: String)] = [("Name", "Name"), ("Library Ref", "[Library Ref]"), ("Library Path", "[Library Path]")]
        for slot in 0..<slots {
            let suffix = slot == 0 ? "" : " \(slot + 1)"
            maps += [("Footprint Ref" + suffix, "[Footprint Ref\(suffix)]"), ("Footprint Path" + suffix, "[Footprint Path\(suffix)]")]
        }
        let fixed = ["Name", "Description", "Library Ref", "Library Path"] + (0..<slots).flatMap { slot in
            let suffix = slot == 0 ? "" : " \(slot + 1)"
            return ["Footprint Ref" + suffix, "Footprint Path" + suffix]
        } + ["Models"]
        var taken = Set(fixed.map { $0.uppercased() }), parameters: [String] = []
        for component in components { for name in component.names where taken.insert(name.uppercased()).inserted { parameters.append(name) } }
        let rows = components.map { item -> [CatalogCell] in
            var cells: [CatalogCell] = [.text(item.component.name), .text(item.component.description), .text(item.component.name), .text(fileName)]
            for slot in 0..<slots {
                cells += item.footprints.indices.contains(slot) ? [.text(item.footprints[slot]), .text(fileName)] : [.null, .null]
            }
            cells.append(.text(item.component.models.map { "\($0.type) \($0.name)" }.joined(separator: ", ")))
            return cells + parameters.map { item.values[$0.uppercased()].map(CatalogCell.text) ?? .null }
        }
        let columns = (fixed + parameters).enumerated().map {
            CatalogColumn(name: $0.element, ordinal: $0.offset + 1, type: "varchar", max_length: -1, nullable: true, collation: nil, codepage: nil)
        }
        var sections = [CatalogDbLib.Section(name: "OutputDatabaseLinkFile", options: [["Version", "1.1"]]),
                        .init(name: "Table1", options: [["TableName", tableName], ["SchemaName", schemaName], ["Enabled", "True"]])]
        for (index, map) in maps.enumerated() {
            let options = "FieldName=\(tableName).\(map.column)|TableNameOnly=\(tableName)|FieldNameOnly=\(map.column)|FieldType=\(index == 0 ? 0 : 1)|ParameterName=\(map.parameter)|"
            sections.append(.init(name: "FieldMap\(index + 1)", options: [["Options", options]]))
        }
        return (CatalogTable(schema: schemaName, name: tableName, columns: columns), rows,
                CatalogDbLib(encoding: "utf-8", retained_sha256: "", text: "", sections: sections, removed_sections: []))
    }

    /// File reads (`schema()`), for tests and work counts.
    var statementCount: Int { state.withLock { $0.reads } }
    func columns(schema: String, table: String) -> [String]? {
        guard schema == Self.schemaName, table == Self.tableName else { return nil }
        return state.withLock { $0.columns }
    }
    func schema() async throws -> CatalogBackendSchema {
        let library = try IntegratedLibrary(contentsOf: url)
        try Task.checkCancellation()
        let read = Self.table(library, fileName: url.lastPathComponent)
        state.withLock { $0.columns = read.table.columns.map(\.name); $0.rows = read.rows; $0.reads += 1 }
        return CatalogBackendSchema(tables: [read.table], counts: [read.rows.count], metadata: ["dblib": try JSONEncoder().encode(read.dblib)])
    }
    private func rows(_ schema: String, _ table: String) throws -> [[CatalogCell]] {
        guard schema == Self.schemaName, table == Self.tableName else { throw CatalogError.invalid("unknown table \(schema).\(table)") }
        return state.withLock { $0.rows }
    }
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows {
        guard request.predicate == .all, request.order == .identity, request.perGroup == nil else { throw CatalogError.invalid("an integrated library answers whole-table reads only") }
        let all = try rows(request.schema, request.table)
        let page = all.indices.dropFirst(max(0, request.offset)).prefix(request.limit).map {
            CatalogRecord(key: CatalogRecordKey(catalog: catalogID, schema: request.schema, table: request.table, row: Int64($0 + 1)), cells: all[$0])
        }
        return CatalogRows(rows: page, total: all.count)
    }
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] {
        try requests.map { request in
            guard request.predicate == .all else { throw CatalogError.invalid("an integrated library answers whole-table reads only") }
            return try rows(request.schema, request.table).count
        }
    }
    // ponytail: groups and distinct are answered in memory by `CachedCatalogBackend`; this base never sees them.
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { throw CatalogError.invalid("an integrated library answers whole-table reads only") }
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        throw CatalogError.invalid("an integrated library answers whole-table reads only")
    }
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws { throw CommandError.refused(reason: Self.readOnly) }
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] { throw CommandError.refused(reason: Self.readOnly) }
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws { throw CommandError.refused(reason: Self.readOnly) }
    func close() async {}
}
