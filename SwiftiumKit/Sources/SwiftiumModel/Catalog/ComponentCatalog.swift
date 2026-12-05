import Foundation

public enum CatalogCell: Hashable, Codable, Sendable {
    case text(String), integer(Int32), null
    public var text: String? { if case let .text(s) = self { s } else { nil } }
    public var display: String { switch self { case let .text(s): s; case let .integer(n): String(n); case .null: "NULL" } }
}

/// Durable identity is separate from the document-qualified, session-local handle.
public struct CatalogRecordKey: Hashable, Codable, Sendable {
    public let catalog: UUID
    public let schema, table: String
    public let row: Int64
    public init(catalog: UUID, schema: String, table: String, row: Int64) {
        self.catalog = catalog; self.schema = schema; self.table = table; self.row = row
    }
}
public struct CatalogRecord: Equatable, Codable, Sendable {
    public let key: CatalogRecordKey
    /// Same order as the source schema, including unmapped fields and NULLs.
    public var cells: [CatalogCell]
    public init(key: CatalogRecordKey, cells: [CatalogCell]) { self.key = key; self.cells = cells }
}
public struct CatalogColumn: Codable, Hashable, Sendable {
    public let name: String
    public let ordinal: Int
    public let type: String
    public let max_length: Int
    public let nullable: Bool
    public let collation: String?
    public let codepage: Int?
    /// The discovered server type, lowercased (SQL Server only; nil when unknown). `type` stays "int"/"varchar" so every writer keeps working.
    public let sourceType: String?
    public var isDate: Bool { sourceType == "date" }
    /// A value a date column takes: empty, or `yyyy-mm-dd` naming a real calendar day.
    public static func isISODate(_ text: String) -> Bool {
        guard text.isEmpty || text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return false }
        if text.isEmpty { return true }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = text.split(separator: "-").compactMap { Int($0) }
        let wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard let date = calendar.date(from: wanted) else { return false }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        return back.year == wanted.year && back.month == wanted.month && back.day == wanted.day
    }
    public init(name: String, ordinal: Int, type: String, max_length: Int, nullable: Bool, collation: String?, codepage: Int?, sourceType: String? = nil) {
        self.name = name; self.ordinal = ordinal; self.type = type; self.max_length = max_length
        self.nullable = nullable; self.collation = collation; self.codepage = codepage; self.sourceType = sourceType
    }
}
public struct CatalogTable: Codable, Hashable, Sendable {
    public let schema, name: String
    public let columns: [CatalogColumn]
    public init(schema: String, name: String, columns: [CatalogColumn]) { self.schema = schema; self.name = name; self.columns = columns }
}
/// A catalog's table list with one row count per table, in metadata order (what a backend's `schema()` answers).
public struct CatalogSchema: Codable, Equatable, Sendable {
    public let tables: [CatalogTable]
    public let counts: [Int]
    public init(tables: [CatalogTable], counts: [Int]) { self.tables = tables; self.counts = counts }
}
public struct CatalogDbLib: Codable, Equatable, Sendable {
    public struct Section: Codable, Equatable, Sendable {
        public let name: String
        public let options: [[String]]
        public init(name: String, options: [[String]]) { self.name = name; self.options = options }
        public func values(_ key: String) -> [String] {
            options.filter { $0.count == 2 && $0[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(key) == .orderedSame }.map { $0[1].trimmingCharacters(in: .whitespaces) }
        }
    }
    public let encoding, retained_sha256, text: String
    public let sections: [Section]
    public let removed_sections: [String]
    public init(encoding: String, retained_sha256: String, text: String, sections: [Section], removed_sections: [String]) {
        self.encoding = encoding; self.retained_sha256 = retained_sha256; self.text = text; self.sections = sections; self.removed_sections = removed_sections
    }
}
public enum CatalogError: Error, CustomStringConvertible, Sendable {
    case invalid(String), limit(String), missingRecord, outsideRoot
    public var description: String {
        switch self { case let .invalid(s): "Invalid catalog: \(s)"; case let .limit(s): "Catalog limit: \(s)"; case .missingRecord: "Catalog record not found"; case .outsideRoot: "Library reference is outside the granted root" }
    }
}
public enum CatalogSearchMode: String, Codable, Sendable {
    case binary, unicodeFolded
}
public struct ComponentCatalog: Sendable {
    public let document: DocumentID
    public let catalogID: UUID
    public let tables: [CatalogTable]
    public let dblib: CatalogDbLib
    /// Original JSON values, including unknown provenance/options, are authoritative.
    public internal(set) var metadata: [String: Data]
    public var capabilities: [String] { ["DbLib add/remove/update modes are retained; placement/update behavior is not implemented"] }
    private let prepared: [CatalogTableKey: CatalogPrepared]
    public var columnTotal: Int { tables.reduce(0) { $0 + $1.columns.count } }
    /// The rows-free definition: tables, DbLib and metadata, with each table's mappings prepared once. Rows live in the backend.
    public init(catalogID: UUID, tables: [CatalogTable], dblib: CatalogDbLib, metadata: [String: Data], document: DocumentID = DocumentID()) throws {
        var preparations: [CatalogTableKey: CatalogPrepared] = [:]
        let fieldMaps = Self.fieldMaps(dblib)
        for table in tables {
            try Task.checkCancellation()
            let key = CatalogTableKey(schema: table.schema, table: table.name)
            guard !table.schema.isEmpty, !table.name.isEmpty, !table.columns.isEmpty, preparations[key] == nil,
                  Set(table.columns.map(\.name)).count == table.columns.count else { throw CatalogError.invalid("duplicate/invalid model table") }
            preparations[key] = Self.prepare(table: table, dblib: dblib, fieldMaps: fieldMaps)
        }
        self.document = document; self.catalogID = catalogID; self.tables = tables; self.dblib = dblib; self.metadata = metadata
        prepared = preparations
    }
}

public struct CatalogMappedValue: Codable, Sendable {
    public let column, parameter: String
    public let value: CatalogCell
    public let isKey, isImplicit: Bool
    /// All original pipe pairs remain ordered, including duplicate/unknown options.
    public let options: [[String]]
}
public struct CatalogLibraryReference: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case symbol, footprint }
    public let kind: Kind
    public let index: Int
    public let path, item: String?
    public let diagnostics: [String]
    public init(kind: Kind, index: Int = 0, path: String?, item: String?, diagnostics: [String] = []) {
        self.kind = kind; self.index = index; self.path = path; self.item = item; self.diagnostics = diagnostics
    }
}
public struct CatalogInspection: Codable, Sendable {
    public let record: CatalogRecord
    public let columns: [CatalogColumn]
    public let mapped: [CatalogMappedValue]
    public let references: [CatalogLibraryReference]
    public let diagnostics: [String]
    public let duplicateKeyCount: Int
    public func placementRefusal(library: String) -> String? {
        let keys = mapped.filter(\.isKey)
        return catalogPlacementRefusal(table: record.key.table, library: library, keyColumn: keys.count == 1 ? keys[0].column : nil,
                                       key: keys.count == 1 ? keys[0].value : .null, duplicateCount: duplicateKeyCount)
    }
    /// The path and item cell indices of association slot `index` of `kind` (`[Library Path]` / `[Library Ref]`, `[Footprint Path n]` /
    /// `[Footprint Ref n]`, no n for slot 0), each mapped exactly once to two different columns; nil otherwise.
    public func associationColumns(_ kind: CatalogLibraryReference.Kind, index: Int) -> (path: Int, item: Int)? {
        let suffix = index == 0 ? "" : " \(index)"
        let pathParameter = kind == .symbol ? "[Library Path]" : "[Footprint Path\(suffix)]", itemParameter = kind == .symbol ? "[Library Ref]" : "[Footprint Ref\(suffix)]"
        let paths = mapped.filter { $0.parameter == pathParameter }, items = mapped.filter { $0.parameter == itemParameter }
        guard paths.count == 1, items.count == 1, let path = columns.firstIndex(where: { $0.name == paths[0].column }),
              let item = columns.firstIndex(where: { $0.name == items[0].column }), path != item else { return nil }
        return (path, item)
    }
}
extension ComponentCatalog {
    private static func fieldMaps(_ dblib: CatalogDbLib) -> [CatalogFieldMap] {
        dblib.sections.filter { $0.name.lowercased().hasPrefix("fieldmap") }.flatMap { section in
            section.values("Options").map { raw in
                let pairs = raw.split(separator: "|", omittingEmptySubsequences: true).map { pair -> [String] in
                    guard let eq = pair.firstIndex(of: "=") else { return [String(pair)] }
                    return [String(pair[..<eq]), String(pair[pair.index(after: eq)...])]
                }
                var values: [String: [String]] = [:]
                for pair in pairs where pair.count == 2 { values[pair[0].lowercased(), default: []].append(pair[1]) }
                return CatalogFieldMap(section: section.name, pairs: pairs, values: values)
            }
        }
    }
    /// The one validation rule for a field map of `table` (option pairs of its `[FieldMap]` section; keys case-insensitive): well-formed
    /// pairs, one FieldNameOnly / ParameterName, FieldName `table.column`, FieldType 0 or 1, and the column present in `columns` (nil: unknown, not checked).
    public static func validFieldMap(pairs: [[String]], table: String, columns: [String]?) -> (column: String, parameter: String, isKey: Bool)? {
        var values: [String: [String]] = [:]
        for pair in pairs where pair.count == 2 { values[pair[0].lowercased(), default: []].append(pair[1]) }
        guard pairs.allSatisfy({ $0.count == 2 }), let column = values["fieldnameonly"]?.only, let parameter = values["parametername"]?.only,
              columns?.contains(column) ?? true, values["fieldname"]?.only == table + "." + column,
              let type = values["fieldtype"]?.only, ["0", "1"].contains(type) else { return nil }
        return (column, parameter, type == "0")
    }
    /// The table's validated explicit field maps (what inspection binds first), independent of its records; none for an unknown table.
    public func explicitMappings(schema: String, table: String) -> [(column: String, parameter: String, isKey: Bool)] {
        (prepared[CatalogTableKey(schema: schema, table: table)]?.mapped ?? []).filter { !$0.isImplicit }.map { ($0.column, $0.parameter, $0.isKey) }
    }
    private static func prepare(table: CatalogTable, dblib: CatalogDbLib, fieldMaps: [CatalogFieldMap]) -> CatalogPrepared {
        var mapped: [CatalogMappedValue] = [], diagnostics: [String] = []
        let tableOptions = dblib.sections.filter { $0.name.lowercased().hasPrefix("table") && $0.values("TableName").contains(table.name) }
        if tableOptions.count != 1 { diagnostics.append("Missing or ambiguous DbLib table settings") }
        for section in tableOptions {
            if section.values("UserWhere").contains("1") { diagnostics.append("Custom UserWhere SQL is retained but not executed") }
            if section.values("Enabled").contains(where: { $0.caseInsensitiveCompare("False") == .orderedSame }) { diagnostics.append("DbLib table is disabled") }
        }
        for mapping in fieldMaps {
            let pairs = mapping.pairs
            func values(_ key: String) -> [String] { mapping.values[key.lowercased()] ?? [] }
            guard values("TableNameOnly").contains(table.name) else { continue }
            guard let valid = validFieldMap(pairs: pairs, table: table.name, columns: table.columns.map(\.name)) else {
                // A dropped footprint mapping says so: placement refuses its rows rather than lose one of their footprints.
                let footprint = values("ParameterName").contains { $0.hasPrefix("[Footprint") }
                diagnostics.append((footprint ? "Unsupported footprint association " : "Unsupported or ambiguous field mapping ") + mapping.section); continue
            }
            mapped.append(.init(column: valid.column, parameter: valid.parameter, value: .null, isKey: valid.isKey, isImplicit: false, options: pairs))
        }
        let globals = dblib.sections.filter { $0.name.caseInsensitiveCompare("DatabaseLinks") == .orderedSame }
        let defaultOptions = globals.flatMap(\.options).filter { $0.count == 2 && ["addmode", "removemode", "updatemode"].contains($0[0].lowercased()) }
        for column in table.columns where !mapped.contains(where: { $0.column == column.name }) {
            mapped.append(.init(column: column.name, parameter: column.name, value: .null, isKey: false, isImplicit: true, options: defaultOptions))
        }
        let keys = mapped.filter(\.isKey)
        if keys.count != 1 { diagnostics.append("Missing or ambiguous natural key mapping; durable row identity is used") }
        let indices = Dictionary(uniqueKeysWithValues: table.columns.enumerated().map { ($0.element.name, $0.offset) })
        return CatalogPrepared(table: table, mapped: mapped, indices: indices, diagnostics: diagnostics,
                               keyColumn: keys.only.flatMap { indices[$0.column] })
    }
    /// One row over the prepared mappings, with the number of records sharing its natural key (the backend counts them; no
    /// approximate folded-key collision diagnostic, owner Q13).
    public func inspect(_ record: CatalogRecord, duplicateKeyCount duplicates: Int) throws -> CatalogInspection {
        try Task.checkCancellation()
        let tableKey = CatalogTableKey(schema: record.key.schema, table: record.key.table)
        guard let prepared = prepared[tableKey], record.cells.count == prepared.table.columns.count else { throw CatalogError.invalid("model record width/table") }
        let table = prepared.table
        let mapped = prepared.mapped.map { value in
            CatalogMappedValue(column: value.column, parameter: value.parameter, value: record.cells[prepared.indices[value.column]!], isKey: value.isKey, isImplicit: value.isImplicit, options: value.options)
        }
        var diagnostics = prepared.diagnostics
        if let column = prepared.keyColumn {
            let value = record.cells[column]
            if value == .null || value == .text("") { diagnostics.append("Natural key is missing") }
            if duplicates > 1 { diagnostics.append("Duplicate natural key (\(duplicates) independent records)") }
        }
        func reference(_ kind: CatalogLibraryReference.Kind, _ index: Int, _ pathKey: String, _ itemKey: String) -> CatalogLibraryReference {
            let paths = mapped.filter { $0.parameter == pathKey }, items = mapped.filter { $0.parameter == itemKey }
            var issues: [String] = []
            // An empty (NULL) value is an association left empty, not one that cannot be read.
            for (values, name) in [(paths, "path"), (items, "item")] where values.count != 1 { issues.append(values.isEmpty ? "Missing \(name) mapping" : "Ambiguous \(name) mapping") }
            if let p = paths.only, p.value != .null, p.value.text == nil { issues.append("Path is not text") }
            if let i = items.only, i.value != .null, i.value.text == nil { issues.append("Item is not text") }
            return .init(kind: kind, index: index, path: paths.only?.value.text, item: items.only?.value.text, diagnostics: issues)
        }
        var refs: [CatalogLibraryReference] = []
        if mapped.contains(where: { ["[Library Path]", "[Library Ref]"].contains($0.parameter) }) { refs.append(reference(.symbol, 0, "[Library Path]", "[Library Ref]")) }
        var indices = Set<Int>()
        for value in mapped {
            for prefix in ["[Footprint Path", "[Footprint Ref"] where value.parameter.hasPrefix(prefix) && value.parameter.hasSuffix("]") {
                let suffix = value.parameter.dropFirst(prefix.count).dropLast().trimmingCharacters(in: .whitespaces)
                if suffix.isEmpty { indices.insert(0) }
                else if let n = Int(suffix), n > 0 { indices.insert(n) }
                else { diagnostics.append("Unsupported footprint association \(value.parameter)") }
            }
        }
        for index in indices.sorted() { let suffix = index == 0 ? "" : " \(index)"; refs.append(reference(.footprint, index, "[Footprint Path\(suffix)]", "[Footprint Ref\(suffix)]")) }
        return .init(record: record, columns: table.columns, mapped: mapped, references: refs, diagnostics: diagnostics,
                     duplicateKeyCount: prepared.keyColumn == nil ? 0 : duplicates)
    }
}
private extension Array { var only: Element? { count == 1 ? first : nil } }

private struct CatalogPrepared: Sendable {
    let table: CatalogTable
    let mapped: [CatalogMappedValue]
    let indices: [String: Int]
    let diagnostics: [String]
    let keyColumn: Int?
}
private struct CatalogFieldMap { let section: String; let pairs: [[String]]; let values: [String: [String]] }

public struct CatalogSort: Codable, Sendable, Equatable {
    public enum Direction: String, Codable, Sendable { case ascending, descending }
    public let column: String
    public let direction: Direction
    public let mode: CatalogSearchMode
    /// A merged Suppliers / Documents column: the group's further database columns; the key is the first non-empty of `column` then
    /// these. Optional so a sort saved before it decodes.
    public let alternates: [String]?
    public init(column: String, direction: Direction = .ascending, mode: CatalogSearchMode = .binary, alternates: [String]? = nil) {
        self.column = column; self.direction = direction; self.mode = mode; self.alternates = alternates
    }
}

extension CatalogCell {
    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case let (.text(x), .text(y)): x.utf8.elementsEqual(y.utf8)
        case let (.integer(x), .integer(y)): x == y
        case (.null, .null): true
        default: false
        }
    }
    public func hash(into hasher: inout Hasher) {
        switch self {
        case let .text(s): hasher.combine(0); hasher.combine(Data(s.utf8))
        case let .integer(n): hasher.combine(1); hasher.combine(n)
        case .null: hasher.combine(2)
        }
    }
}

extension ComponentCatalog {
    /// This version without a metadata key the file still holds (a mapping save's marker, until its removal lands).
    public func removingMetadata(_ key: String) -> Self {
        var result = self
        result.metadata[key] = nil
        return result
    }
    public func validate(_ cells: [CatalogCell], schema: String, table: String, prior: [CatalogCell]? = nil) throws(CommandError) {
        guard let definition = tables.first(where: { $0.schema == schema && $0.name == table }) else { throw .invalidArgument("unknown table or wrong field count") }
        try Self.validate(cells, table: definition, prior: prior)
    }
    /// The cell rules of one table (type, nullability, source encoding and byte limit; a text cell equal to `prior` is kept as is).
    public static func validate(_ cells: [CatalogCell], table definition: CatalogTable, prior: [CatalogCell]? = nil) throws(CommandError) {
        guard (prior == nil || prior?.count == cells.count), cells.count == definition.columns.count else { throw .invalidArgument("unknown table or wrong field count") }
        for (index, pair) in zip(definition.columns, cells).enumerated() {
            let (column, cell) = pair
            switch cell {
            case .null:
                guard column.nullable else { throw .invalidArgument("\(column.name): NULL is not allowed") }
            case .integer:
                guard column.type == "int" else { throw .invalidArgument("\(column.name): expected text") }
            case let .text(text):
                guard column.type == "varchar" else { throw .invalidArgument("\(column.name): expected int32") }
                if let prior, prior[index] == cell { continue }
                let encoding: String.Encoding
                switch column.codepage {
                case 1252: encoding = .windowsCP1252
                case 65001: encoding = .utf8
                default: throw .refused(reason: "\(column.name): unsupported source code page")
                }
                guard let bytes = text.data(using: encoding, allowLossyConversion: false),
                      let decoded = String(data: bytes, encoding: encoding), decoded.utf8.elementsEqual(text.utf8) else {
                    throw .invalidArgument("\(column.name): text cannot be preserved in the source encoding")
                }
                guard column.max_length == -1 || bytes.count <= column.max_length else { throw .invalidArgument("\(column.name): source byte limit exceeded") }
            }
        }
    }
}


/// Same key validation for browsing and every placement entry point.
public func catalogPlacementRefusal(table: String, library: String, keyColumn: String?, key: CatalogCell, duplicateCount: Int) -> String? {
    guard let keyColumn else { return "Table \(table) has no key field in \(library). A table needs one unique key column to store the part's Design Item ID." }
    guard key != .null, key != .text("") else { return "This row has no value in its key column \(keyColumn)." }
    if duplicateCount > 1 { return "Key '\(key.display)' is used by \(duplicateCount) rows of \(table); keys must be unique." }
    return nil
}

extension ComponentCatalog {
    /// Place Part's columns of a table (key, `[Description]`, the others, reserved `[...]` last; each source column once), its key column
    /// (one key mapping only) and its description column, from the mappings alone: a rows-free definition answers too. Nil: unknown table.
    public func partColumns(schema: String, table: String) -> (columns: [PartColumn], key: String?, description: String?)? {
        guard let prepared = prepared[CatalogTableKey(schema: schema, table: table)] else { return nil }
        func rank(_ field: CatalogMappedValue) -> Int {
            if field.isKey { return 0 }
            if field.parameter.caseInsensitiveCompare("[Description]") == .orderedSame { return 1 }
            return field.parameter.hasPrefix("[") ? 3 : 2
        }
        let columns = prepared.mapped.enumerated().sorted { a, b in rank(a.element) == rank(b.element) ? a.offset < b.offset : rank(a.element) < rank(b.element) }
            .map { PartColumn(name: $0.element.column, parameter: $0.element.parameter, isKey: $0.element.isKey, isReserved: rank($0.element) == 3) }
        // Multiple mappings can name the same source column. Cells/facets keep that column once.
        var seen = Set<String>()
        return (columns.filter { seen.insert($0.name).inserted }, prepared.keyColumn.map { prepared.table.columns[$0].name },
                prepared.mapped.first { $0.parameter.caseInsensitiveCompare("[Description]") == .orderedSame }?.column)
    }
    public static func partID(source: URL, key: CatalogRecordKey) -> String {
        source.path + "#\(key.schema.utf8.count):\(key.schema)\(key.table.utf8.count):\(key.table):\(key.row)"
    }
}
