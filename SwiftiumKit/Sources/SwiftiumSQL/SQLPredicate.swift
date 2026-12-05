import Foundation

public enum SQLSearch: Sendable, Equatable { case literal, folded }
public enum SQLCollate: Sendable, Equatable { case binary, folded }

/// A per-connection value set `[#swiftium_<id>]`: `value` (BIN2 primary key) and `number` (parsed, or NULL).
public struct SQLTempTable: Sendable, Hashable {
    public let id: UInt32
    public init(_ id: UInt32) { self.id = id }
    func quoted() throws -> String { try SQLQuery.quoteIdentifier("#swiftium_\(id)") }
}

/// `collate` nil means no COLLATE clause (int and other non-text columns; the caller knows the types).
public struct SQLSort: Sendable, Equatable {
    public var column: String
    public var descending: Bool
    public var collate: SQLCollate?
    /// More text columns after `column`: the key is the first non-empty one (`COALESCE(NULLIF(c, ''), ...)`, '' as NULL).
    public var alsoColumns: [String]
    public init(_ column: String, descending: Bool = false, collate: SQLCollate? = nil, alsoColumns: [String] = []) {
        self.column = column; self.descending = descending; self.collate = collate; self.alsoColumns = alsoColumns
    }
}

public indirect enum SQLPredicate: Sendable, Equatable {
    case all
    /// OR over the columns; no columns matches nothing; empty text matches every non-NULL cell. A column in `short` (declared at most
    /// 4,000 characters, or an integer) compares as NVARCHAR(4000), the others as NVARCHAR(MAX).
    case contains(String, SQLSearch, columns: [String], short: Set<String> = [])
    /// OR over the values as BIN2 text; `.null` is IS NULL; no values matches nothing; `.floating` is refused.
    case equals(column: String, values: [SQLValue])
    case rowversion(column: String, equals: Int64)
    /// Equality as the column's own type (`type`: INFORMATION_SCHEMA `DATA_TYPE`, lowercased): a text value is CAST to the type
    /// (float, real, date and time types, uniqueidentifier, money, decimal as DECIMAL(38,19), integers as BIGINT, bit), so display
    /// text the server normalizes (`1.5` stored as `1.50`) still matches; any other type compares `CAST(col AS NVARCHAR(MAX))` under
    /// BIN2 (text/ntext, values over 4,000 units). `.null` is IS NULL; `.floating` is refused.
    case typed(column: String, type: String, value: SQLValue)
    /// The cell's text is in the cache with a number in the bounds (both nil: any parsed number).
    case numberRange(column: String, cache: SQLTempTable, atLeast: Double?, atMost: Double?)
    case inSet(column: String, set: SQLTempTable)
    /// Empty `and` is `.all`, empty `or` matches nothing.
    case and([SQLPredicate])
    case or([SQLPredicate])
}

public struct SQLCount: Sendable, Equatable {
    public var schema: String, table: String, `where`: SQLPredicate
    public init(schema: String, table: String, where predicate: SQLPredicate = .all) {
        self.schema = schema; self.table = table; self.where = predicate
    }
}

public struct SQLGroup: Sendable, Equatable {
    public var schema: String, table: String, `where`: SQLPredicate, columns: [String], limit: Int
    /// Only the groups of more than one row (`HAVING COUNT_BIG(*) > 1`): a table's repeated keys in one statement.
    public var repeated: Bool
    public init(schema: String, table: String, where predicate: SQLPredicate = .all, columns: [String], limit: Int, repeated: Bool = false) {
        self.schema = schema; self.table = table; self.where = predicate; self.columns = columns; self.limit = limit; self.repeated = repeated
    }
}

public struct SQLTableName: Sendable, Equatable {
    public var schema: String?, table: String
    public init(schema: String? = nil, table: String) { self.schema = schema; self.table = table }
}

extension String {
    /// Unicode-scalar level on purpose: `"]\u{301}"` is one Character, so String and NSString
    /// replacement skip it, but SQL Server sees the bare `]` code unit.
    func sqlEscaped(_ characters: String, with mark: Unicode.Scalar) -> String {
        var out = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if characters.unicodeScalars.contains(scalar) { out.append(mark) }
            out.append(scalar)
        }
        return String(out)
    }
}

extension SQLQuery {
    static let binary = " COLLATE Latin1_General_100_BIN2", folded = " COLLATE Latin1_General_100_CI_AI"
    static var invalid: SQLServerError { .invalidQuery }
    /// The CAST target of a text value per `DATA_TYPE` (`.typed`); text types and unknown types compare as NVARCHAR(MAX).
    static let casts: [String: String] = [
        "tinyint": "BIGINT", "smallint": "BIGINT", "int": "BIGINT", "bigint": "BIGINT", "bit": "BIT", "decimal": "DECIMAL(38,19)", "numeric": "DECIMAL(38,19)",
        "float": "FLOAT", "real": "REAL", "money": "MONEY", "smallmoney": "SMALLMONEY", "date": "DATE", "datetime": "DATETIME", "smalldatetime": "SMALLDATETIME",
        "datetime2": "DATETIME2", "datetimeoffset": "DATETIMEOFFSET", "time": "TIME", "uniqueidentifier": "UNIQUEIDENTIFIER",
    ]

    /// The only producer of SQL value literals (no RPC, so no parameters).
    static func literal(_ value: SQLValue) throws -> String {
        switch value {
        case .null: return "NULL"
        case .integer(let number): return String(number)
        case .bool(let flag): return flag ? "1" : "0"
        case .text(let text), .decimal(let text):
            guard !text.unicodeScalars.contains("\0") else { throw invalid }
            return "N'" + text.sqlEscaped("'", with: "'") + "'"
        case .floating(let number):
            let text = String(format: "%.17g", number)
            guard number.isFinite, text.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?(e[+-][0-9]+)?/) != nil else { throw invalid }
            return text
        }
    }
    static func column(_ name: String) throws -> String { try "[r]." + quoteIdentifier(name) }
    /// The BIN2 text key shared by equals, groups, distinct and the value-set joins.
    static func key(_ name: String) throws -> String { try "CAST(\(column(name)) AS NVARCHAR(4000))" + binary }
    static func table(_ schema: String, _ table: String) throws -> String { try quoteIdentifier(schema) + "." + quoteIdentifier(table) }
    static func unique(_ names: [String]) throws {
        guard Set(names.map { $0.lowercased() }).count == names.count else { throw invalid }
    }
    private static func any(_ terms: [String]) -> String {
        terms.isEmpty ? "1 = 0" : terms.count == 1 ? terms[0] : "(" + terms.joined(separator: " OR ") + ")"
    }

    /// nil means no condition (`.all`).
    static func condition(_ predicate: SQLPredicate) throws -> String? {
        switch predicate {
        case .all: return nil
        case let .contains(text, mode, columns, short):
            guard text.utf8.count <= 4096 else { throw invalid }
            let needle = try literal(.text(text))
            return any(try columns.map { name in
                let cell = try column(name)
                if text.isEmpty { return cell + " IS NOT NULL" }
                let cast = "CAST(\(cell) AS NVARCHAR(\(short.contains(name) ? "4000" : "MAX")))"
                switch mode {
                case .literal: return "CHARINDEX(\(needle), \(cast)\(binary)) > 0"
                case .folded:
                    let pattern = try literal(.text("%" + text.sqlEscaped("\\%_[", with: "\\") + "%"))
                    return "\(cast)\(folded) LIKE \(pattern) ESCAPE N'\\'"
                }
            })
        case let .equals(name, values):
            _ = try column(name)
            return any(try values.map { value in
                switch value {
                case .null: return try column(name) + " IS NULL"
                case .floating: throw invalid
                case .integer(let number): return try key(name) + " = " + literal(.text(String(number)))
                case .bool(let flag): return try key(name) + " = " + literal(.text(flag ? "1" : "0"))
                case .text, .decimal: return try key(name) + " = " + literal(value)
                }
            })
        case let .rowversion(name, number):
            return try "CAST(\(column(name)) AS BIGINT) = " + literal(.integer(number))
        case let .typed(name, type, value):
            switch value {
            case .null: return try column(name) + " IS NULL"
            case .floating: throw invalid
            case .integer, .bool: return try column(name) + " = " + literal(value)
            case .text, .decimal:
                // ponytail: DECIMAL(38,19) is exact up to 19 integer and 19 fraction digits; read NUMERIC_PRECISION/SCALE in discovery if a wider column appears.
                guard let cast = casts[type] else { return try "CAST(\(column(name)) AS NVARCHAR(MAX))" + binary + " = " + literal(value) }
                return try column(name) + " = CAST(" + literal(value) + " AS \(cast))"
            }
        case let .numberRange(name, cache, low, high):
            var terms = try ["[v].[value] = " + key(name)]
            if low == nil, high == nil { terms.append("[v].[number] IS NOT NULL") }
            if let low { terms.append(try "[v].[number] >= " + literal(.floating(low))) }
            if let high { terms.append(try "[v].[number] <= " + literal(.floating(high))) }
            return try "EXISTS (SELECT 1 FROM \(cache.quoted()) AS [v] WHERE " + terms.joined(separator: " AND ") + ")"
        case let .inSet(name, set):
            return try "EXISTS (SELECT 1 FROM \(set.quoted()) AS [v] WHERE [v].[value] = \(key(name)))"
        case .and(let parts):
            let terms = try parts.compactMap(condition)
            return terms.isEmpty ? nil : "(" + terms.joined(separator: " AND ") + ")"
        case .or(let parts):
            let terms = try parts.map(condition)
            if terms.isEmpty { return "1 = 0" }
            if terms.contains(where: { $0 == nil }) { return nil }
            return "(" + terms.compactMap { $0 }.joined(separator: " OR ") + ")"
        }
    }
    static func whereClause(_ predicate: SQLPredicate) throws -> String {
        try condition(predicate).map { " WHERE " + $0 } ?? ""
    }
    static func orderBy(_ sorts: [SQLSort]) throws -> String {
        guard !sorts.isEmpty else { throw invalid }
        return try sorts.map { sort in
            let collate = sort.collate.map { $0 == .binary ? binary : folded } ?? ""
            // Each operand carries the collation: columns of different collations cannot meet in a COALESCE without one.
            let key = sort.alsoColumns.isEmpty ? try column(sort.column) + collate
                : try "COALESCE(" + ([sort.column] + sort.alsoColumns).map { "NULLIF(\(try column($0)), N'')" + collate }.joined(separator: ", ") + ")"
            return key + (sort.descending ? " DESC" : " ASC")
        }.joined(separator: ", ")
    }

    /// One page of rows (SQL Server 2012+ OFFSET/FETCH), with the rowversion as BIGINT and the total when asked.
    /// `perGroup` keeps the first `limit` rows of each group (BIN2 text keys, as `groups`);
    /// its group and sort columns must be selected.
    public static func rows(schema: String, table: String, columns: [String], rowversion: String? = nil,
                            where predicate: SQLPredicate = .all, order: [SQLSort], offset: Int = 0, limit: Int,
                            total: Bool = false, perGroup: (columns: [String], limit: Int)? = nil) throws -> Self {
        guard !columns.isEmpty, offset >= 0, (1...10_000).contains(limit) else { throw invalid }
        try unique(columns)
        let fields = try columns.map(column).joined(separator: ", ")
        let from = try " FROM " + self.table(schema, table) + " AS [r]" + whereClause(predicate)
        let sorts = try orderBy(order)
        let page = " OFFSET \(offset) ROWS FETCH NEXT \(limit) ROWS ONLY"
        let count = total ? ", COUNT_BIG(*) OVER ()" : ""
        guard let perGroup else {
            let version = try rowversion.map { ", CAST(\(try column($0)) AS BIGINT)" } ?? ""
            return .init(text: "SELECT \(fields)\(version)\(count)\(from) ORDER BY \(sorts)\(page)")
        }
        let reserved: Set = ["__swiftium_rank", "__swiftium_rowversion"]
        guard !perGroup.columns.isEmpty, (1...10_000).contains(perGroup.limit),
              !columns.contains(where: { reserved.contains($0.lowercased()) }),
              (perGroup.columns + order.flatMap { [$0.column] + $0.alsoColumns }).allSatisfy({ columns.contains($0) }) else { throw invalid }
        let groups = try perGroup.columns.map(key).joined(separator: ", ")
        let version = try rowversion.map { ", CAST(\(try column($0)) AS BIGINT) AS [__swiftium_rowversion]" } ?? ""
        let inner = "SELECT \(fields)\(version), ROW_NUMBER() OVER (PARTITION BY \(groups) ORDER BY \(sorts)) AS [__swiftium_rank]\(from)"
        return .init(text: "SELECT \(fields)\(rowversion == nil ? "" : ", [r].[__swiftium_rowversion]")\(count) FROM (\(inner)) AS [r]"
            + " WHERE [r].[__swiftium_rank] <= \(perGroup.limit) ORDER BY \(groups), \(sorts)\(page)")
    }

    /// One statement; each row is `(request ordinal, count)` because UNION ALL order is not guaranteed.
    public static func counts(_ requests: [SQLCount]) throws -> Self {
        guard !requests.isEmpty else { throw invalid }
        return .init(text: try requests.enumerated().map { index, request in
            try "SELECT \(index), COUNT_BIG(*) FROM \(table(request.schema, request.table)) AS [r]" + whereClause(request.where)
        }.joined(separator: " UNION ALL "))
    }

    /// The change probe: one statement, rows `(ordinal, count, stamp)`. The stamp is `MAX(rowversion)` for a table that has one, else
    /// `CHECKSUM_AGG(BINARY_CHECKSUM(*))` (blind to `text`/`ntext`/`image`/`xml` columns and to changes that cancel out); NULL when empty.
    public static func changeStamp(tables: [(schema: String, table: String, rowversion: String?)]) throws -> Self {
        guard !tables.isEmpty else { throw invalid }
        return .init(text: try tables.enumerated().map { index, table in
            let stamp = try table.rowversion.map { "MAX(CAST(\(try column($0)) AS BIGINT))" } ?? "CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT)"
            return try "SELECT \(index), COUNT_BIG(*), \(stamp) FROM \(self.table(table.schema, table.table)) AS [r]"
        }.joined(separator: " UNION ALL "))
    }

    /// One statement; rows are `(o, v1...vW, n)` with W the widest request (narrower ones padded with NULL).
    /// Zero columns gives one count row. Over `limit` groups, the server decides which come back.
    public static func groups(_ requests: [SQLGroup]) throws -> Self {
        guard !requests.isEmpty, requests.allSatisfy({ $0.columns.count <= 3 && (1...1_000_000).contains($0.limit) }) else { throw invalid }
        let width = requests.map(\.columns.count).max() ?? 0
        return .init(text: try requests.enumerated().map { index, request in
            let keys = try request.columns.map(key)
            let fields = (0..<width).map { (($0 < keys.count) ? keys[$0] : "CAST(NULL AS NVARCHAR(4000))" + binary) + " AS [v\($0 + 1)]" }
            let grouping = (keys.isEmpty ? "" : " GROUP BY " + keys.joined(separator: ", ")) + (request.repeated ? " HAVING COUNT_BIG(*) > 1" : "")
            return try "SELECT * FROM (SELECT TOP (\(request.limit)) \(index) AS [o], " + (fields + ["COUNT_BIG(*) AS [n]"]).joined(separator: ", ")
                + " FROM \(table(request.schema, request.table)) AS [r]" + whereClause(request.where) + grouping + ") AS [g\(index)]"
        }.joined(separator: " UNION ALL "))
    }

    /// Distinct BIN2 text keys of a column, optionally only those missing from a value set.
    /// NULL and values over 450 characters (900 bytes, the value-set key limit) are left out.
    public static func distinct(schema: String, table: String, column name: String, notIn set: SQLTempTable? = nil, limit: Int) throws -> Self {
        guard (1...1_000_000).contains(limit) else { throw invalid }
        let value = try key(name), cell = try column(name)
        var text = try "SELECT DISTINCT TOP (\(limit)) \(value) FROM \(self.table(schema, table)) AS [r] WHERE \(cell) IS NOT NULL"
            + " AND DATALENGTH(CAST(\(cell) AS NVARCHAR(4000))) <= 900"
        if let set { text += try " AND NOT EXISTS (SELECT 1 FROM \(set.quoted()) AS [v] WHERE [v].[value] = \(value))" }
        return .init(text: text)
    }

    /// Column discovery for the named tables, with identity and computed flags (int, last two columns).
    /// A rowversion column has DATA_TYPE `timestamp`.
    public static func columns(tables: [SQLTableName]) throws -> Self {
        guard !tables.isEmpty else { throw invalid }
        let filter = try tables.map { name in
            _ = try quoteIdentifier(name.table); _ = try name.schema.map(quoteIdentifier)
            return try "([TABLE_NAME] = \(literal(.text(name.table)))" + (name.schema.map { try " AND [TABLE_SCHEMA] = " + literal(.text($0)) } ?? "") + ")"
        }.joined(separator: " OR ")
        let object = "OBJECT_ID(QUOTENAME([TABLE_SCHEMA]) + N'.' + QUOTENAME([TABLE_NAME]))"
        return .init(text: "SELECT [TABLE_SCHEMA], [TABLE_NAME], [COLUMN_NAME], [DATA_TYPE], [IS_NULLABLE], [CHARACTER_MAXIMUM_LENGTH], [COLLATION_NAME], [ORDINAL_POSITION], "
            + "COLUMNPROPERTY(\(object), [COLUMN_NAME], 'IsIdentity'), COLUMNPROPERTY(\(object), [COLUMN_NAME], 'IsComputed') "
            + "FROM [INFORMATION_SCHEMA].[COLUMNS] WHERE \(filter) ORDER BY [TABLE_SCHEMA], [TABLE_NAME], [ORDINAL_POSITION]")
    }
}
