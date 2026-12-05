import Foundation

public struct PartCategoryID: Hashable, Codable, Sendable {
    public let source: URL
    public let schema: String?
    public let table: String?
    public init(source: URL, schema: String? = nil, table: String? = nil) {
        self.source = source; self.schema = schema; self.table = table
    }
}
public struct PartCategory: Identifiable, Codable, Sendable {
    public let id: PartCategoryID
    public let name, library: String
    public let total, matching: Int
    public init(id: PartCategoryID, name: String, library: String, total: Int, matching: Int) {
        self.id = id; self.name = name; self.library = library; self.total = total; self.matching = matching
    }
}
public enum PartFilter: Codable, Sendable, Equatable {
    case anyOf([String]), atLeast(Double), atMost(Double)
    public func matches(_ cell: CatalogCell) -> Bool {
        switch self {
        case let .anyOf(values): values.contains { $0.utf8.elementsEqual(cell.partValue.utf8) }
        case let .atLeast(minimum): parseEngineeringValue(cell.display).map { $0.number >= minimum } ?? false
        case let .atMost(maximum): parseEngineeringValue(cell.display).map { $0.number <= maximum } ?? false
        }
    }
}
extension PartFilter {
    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case let (.anyOf(x), .anyOf(y)): x.map(CatalogCell.text) == y.map(CatalogCell.text)
        case let (.atLeast(x), .atLeast(y)), let (.atMost(x), .atMost(y)): x == y
        default: false
        }
    }
}
public struct PartProjectKey: Hashable, Codable, Sendable {
    public let table, designItemID: String
    public init(table: String, designItemID: String) { self.table = table; self.designItemID = designItemID }
    public static func == (a: Self, b: Self) -> Bool {
        a.table.utf8.elementsEqual(b.table.utf8) && a.designItemID.utf8.elementsEqual(b.designItemID.utf8)
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(CatalogCell.text(table)); hasher.combine(CatalogCell.text(designItemID))
    }
}
public struct PartGroupPage: Codable, Sendable {
    public let path: [String]
    public let offset, limit: Int
    public init(path: [String] = [], offset: Int = 0, limit: Int = 50) { self.path = path; self.offset = offset; self.limit = limit }
}
public struct PartQuery: Sendable {
    public var category: PartCategoryID
    public var text: String
    /// Filters on a column are ANDed. Facets omit every filter on their own column.
    public var filters: [String: [PartFilter]]
    public var grouping: [String]
    public var sort: CatalogSort?
    public var onlyInProject: Set<PartProjectKey>?
    public var pages: [PartGroupPage]
    public init(category: PartCategoryID, text: String = "", filters: [String: [PartFilter]] = [:], grouping: [String] = [],
                sort: CatalogSort? = nil, onlyInProject: Set<PartProjectKey>? = nil, pages: [PartGroupPage] = []) {
        self.category = category; self.text = text; self.filters = filters; self.grouping = grouping
        self.sort = sort; self.onlyInProject = onlyInProject; self.pages = pages
    }
}
public struct PartColumn: Codable, Sendable {
    public let name, parameter: String
    public let isKey, isReserved: Bool
    public init(name: String, parameter: String, isKey: Bool = false, isReserved: Bool = false) {
        self.name = name; self.parameter = parameter; self.isKey = isKey; self.isReserved = isReserved
    }
}
public struct PartFacetValue: Codable, Sendable {
    public let value: String; public let count: Int
    public init(value: String, count: Int) { self.value = value; self.count = count }
}
public struct PartFacet: Codable, Sendable {
    public let column: String
    public let values: [PartFacetValue]
    public let truncated: Bool
    public init(column: String, values: [PartFacetValue], truncated: Bool) { self.column = column; self.values = values; self.truncated = truncated }
}
public struct PartQueryRow: Identifiable, Codable, Sendable {
    public let id: String
    public let key, description: String
    public let cells: [String: CatalogCell]
    public let refusal: String?
    public let record: CatalogRecordKey?
    public init(id: String, key: String, description: String, cells: [String: CatalogCell], refusal: String?, record: CatalogRecordKey? = nil) {
        self.id = id; self.key = key; self.description = description; self.cells = cells; self.refusal = refusal; self.record = record
    }
}
public struct PartQueryGroup: Codable, Sendable {
    public let path: [String]
    public let value: String?
    public let count: Int
    public let groups: [PartQueryGroup]
    public let rows: [PartQueryRow]
    public let offset, limit: Int
    public let remaining: Int
    public init(path: [String], count: Int, groups: [PartQueryGroup], rows: [PartQueryRow], offset: Int, limit: Int) {
        self.path = path; value = path.last; self.count = count; self.groups = groups; self.rows = rows
        self.offset = offset; self.limit = limit; remaining = groups.isEmpty ? max(0, count - offset - rows.count) : 0
    }
}
public struct PartQueryResult: Codable, Sendable {
    public let category: PartCategoryID
    public let total: Int
    public let columns: [PartColumn]
    public let facets: [PartFacet]
    /// With no grouping this is the single flat page (path = []).
    public let tree: PartQueryGroup
    public init(category: PartCategoryID, total: Int, columns: [PartColumn], facets: [PartFacet], tree: PartQueryGroup) {
        self.category = category; self.total = total; self.columns = columns; self.facets = facets; self.tree = tree
    }
}
extension CatalogCell {
    public var partValue: String { self == .null || self == .text("") ? "(empty)" : display }
}

extension PartQuery {
    /// Shared table and library filtering, disjunctive facets, natural sorting and leaf paging.
    /// The grouping, filter and sort columns are among `columns`; text, pages and grouping depth are within limits.
    public func validate(columns: [PartColumn]) throws {
        let names = Set(columns.map(\.name))
        guard grouping.count <= 3, Set(grouping).count == grouping.count,
              grouping.allSatisfy(names.contains), filters.keys.allSatisfy(names.contains),
              sort.map({ names.contains($0.column) }) ?? true else { throw CatalogError.invalid("unknown or invalid part query columns/grouping") }
        guard text.utf8.count <= 4096, pages.allSatisfy({ $0.offset >= 0 && (1...10000).contains($0.limit) }),
              Set(pages.map { $0.path.map(CatalogCell.text) }).count == pages.count else { throw CatalogError.limit("part query pages/text") }
    }
    /// Natural order of facet and group values: numeric, case-insensitive, then by UTF-8 bytes so distinct spellings stay apart.
    /// Values with an SI prefix order by magnitude (owner 2026-11-22: 2n before 2k, 4k7 between 4k and 5k), then as text.
    public static func order(_ a: String, _ b: String) -> ComparisonResult {
        if let x = engineering(a), let y = engineering(b), x != y { return x < y ? .orderedAscending : .orderedDescending }
        let result = a.compare(b, options: [.numeric, .caseInsensitive], locale: posix)
        if result != .orderedSame { return result }
        if a.utf8.elementsEqual(b.utf8) { return .orderedSame }
        return a.utf8.lexicographicallyPrecedes(b.utf8) ? .orderedAscending : .orderedDescending
    }
    private static let posix = Locale(identifier: "en_US_POSIX")
    /// `2n`, `2 nF`, `4k7`, `10uH`, `1.5 M`, `1,5`: the number scaled by its prefix; nil when the text does not start with one. Any leading number
    /// counts, so `1N4148` reads 1 and `0805` reads 805. A scan without regex or tables: `order` runs it twice per comparison of every sort.
    /// ponytail: prefix letters only (no unit check), so `2 m` reads milli; a unit-aware order if mixed columns need it.
    static func engineering(_ text: String) -> Double? {
        let s = text.unicodeScalars
        var i = s.startIndex
        func isDigit(_ c: Unicode.Scalar) -> Bool { c >= "0" && c <= "9" }
        func skip(_ test: (Unicode.Scalar) -> Bool) { while i < s.endIndex, test(s[i]) { i = s.index(after: i) } }
        skip(\.properties.isWhitespace)
        var literal = ""
        if i < s.endIndex, s[i] == "-" || s[i] == "+" { literal.unicodeScalars.append(s[i]); i = s.index(after: i) }
        var start = i
        skip(isDigit)
        guard i > start else { return nil }
        literal += String(s[start..<i])
        if i < s.endIndex, s[i] == "." || s[i] == ",", s.index(after: i) < s.endIndex, isDigit(s[s.index(after: i)]) {
            i = s.index(after: i); start = i; skip(isDigit); literal += "." + String(s[start..<i])
        }
        guard var number = Double(literal) else { return nil }
        skip(\.properties.isWhitespace)
        guard i < s.endIndex else { return number }
        let scale: Double
        switch s[i] {
        case "p": scale = 1e-12
        case "n": scale = 1e-9
        case "u", "µ", "μ": scale = 1e-6
        case "m": scale = 1e-3
        case "k", "K": scale = 1e3
        case "M": scale = 1e6
        case "G": scale = 1e9
        case "R", "r": scale = 1
        default: return number
        }
        i = s.index(after: i); start = i; skip(isDigit)
        if i > start, let tail = Double("0." + String(s[start..<i])) { number += tail }
        return number * scale
    }
    public func result(rows: [PartQueryRow], columns: [PartColumn]) throws -> PartQueryResult {
        try validate(columns: columns)
        var counts: [String: [CatalogCell: Int]] = [:], matched: [PartQueryRow] = []
        for row in rows {
            try Task.checkCancellation()
            if let onlyInProject, !onlyInProject.contains(.init(table: category.table ?? "", designItemID: row.key)) { continue }
            let failed = filters.compactMap { column, tests in tests.allSatisfy { $0.matches(row.cells[column] ?? .null) } ? nil : column }
            if failed.isEmpty { matched.append(row) }
            // A row can contribute only to its sole failed column's facet, or to all facets.
            if failed.count <= 1 {
                for column in columns where failed.isEmpty || failed[0] == column.name {
                    counts[column.name, default: [:]][.text((row.cells[column.name] ?? .null).partValue), default: 0] += 1
                }
            }
        }
        let order = Self.order
        if let sort {
            matched.sort { a, b in
                let left = a.cells[sort.column] ?? .null, right = b.cells[sort.column] ?? .null
                let comparison = order(left.partValue, right.partValue)
                if comparison == .orderedSame {
                    if let x = a.record, let y = b.record { return x.row < y.row }
                    return a.id < b.id
                }
                return sort.direction == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
            }
        }
        func group(_ rows: [PartQueryRow], path: [String]) throws -> PartQueryGroup {
            try Task.checkCancellation()
            if path.count == grouping.count {
                // No page asked: the whole leaf (no "more" line, owner 2026-11-22).
                let page = pages.first { $0.path.map(CatalogCell.text) == path.map(CatalogCell.text) } ?? .init(path: path, limit: max(1, rows.count))
                let start = min(page.offset, rows.count), end = start + min(page.limit, rows.count - start)
                return .init(path: path, count: rows.count, groups: [], rows: Array(rows[start..<end]), offset: page.offset, limit: page.limit)
            }
            let buckets = Dictionary(grouping: rows) { CatalogCell.text(($0.cells[grouping[path.count]] ?? .null).partValue) }
            let children = try buckets.keys.sorted { order($0.display, $1.display) == .orderedAscending }.map { try group(buckets[$0]!, path: path + [$0.display]) }
            return .init(path: path, count: rows.count, groups: children, rows: [], offset: 0, limit: 0)
        }
        let facets = columns.map { column in
            let values = counts[column.name] ?? [:]
            return PartFacet(column: column.name, values: values.keys.sorted { order($0.display, $1.display) == .orderedAscending }.prefix(200).map { .init(value: $0.display, count: values[$0]!) }, truncated: values.count > 200)
        }
        return .init(category: category, total: matched.count, columns: columns, facets: facets, tree: try group(matched, path: []))
    }
}
