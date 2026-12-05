import Foundation

/// A temporary value set on a backend's connection: the parsed-value cache of a range filter, or the placed keys of "In project".
/// The name is the caller's handle; a backend maps it to a table name of its own, so it never reaches SQL text.
public struct CatalogValueSetID: Hashable, Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
}
/// One value of a set. `number` is the parsed engineering value (nil when it does not parse); a NULL value is skipped (it never matches).
public struct CatalogValueSetEntry: Equatable, Sendable {
    public var value: CatalogCell
    public var number: Double?
    public init(_ value: CatalogCell, number: Double? = nil) { self.value = value; self.number = number }
}

/// A row filter the backend turns into SQL. Columns are names of the opened schema (anything else is refused); values are always
/// bound or quoted by the backend. NULL never matches a non-empty `text`, `numberRange` or `inSet`.
public indirect enum CatalogPredicate: Hashable, Sendable {
    case all
    /// Any listed column contains the text (empty list: every searchable column). `.binary` is a literal substring, `.unicodeFolded` the
    /// backend's folded match (SQLite: `LIKE`, ASCII case folding only). Empty text matches every row (as the row model did).
    /// Text containing NUL or over 4096 UTF-8 bytes is refused.
    case text(String, CatalogSearchMode, columns: [String])
    /// Literal equality with any value (BINARY); `.null` matches NULL. At most 10,000 values.
    case anyOf(column: String, values: [CatalogCell])
    /// The column's text is in `set` with a number within the bounds (a nil bound is not checked). The caller builds the set with
    /// `valueSet` (every distinct value of the column, parsed) and tops it up (`distinct(..., notIn:)`) before the query; a value the
    /// set lacks never matches.
    case numberRange(column: String, set: CatalogValueSetID, atLeast: Double?, atMost: Double?)
    /// The column's text is in `set`.
    case inSet(column: String, set: CatalogValueSetID)
    /// Identity (`__swiftium_id` on Local SQLite). At most 10,000 rows.
    case rows([Int64])
    case and([CatalogPredicate])
}
/// Sort order: a nil column is identity order. NULLs come first ascending and last descending; ties are by identity ascending.
/// `folded` sorts text case-insensitively (SQLite `NOCASE`, ASCII only).
public struct CatalogOrder: Hashable, Sendable {
    public var column: String?
    public var descending: Bool
    public var folded: Bool
    /// With `column`: more columns, the key being the first non-empty one ('' counts as NULL); empty is the plain column.
    public var alternates: [String]
    public init(column: String? = nil, descending: Bool = false, folded: Bool = false, alternates: [String] = []) {
        self.column = column; self.descending = descending; self.folded = folded; self.alternates = alternates
    }
    public static let identity = CatalogOrder()
}
/// At most `limit` rows per distinct combination of `columns` (ROW_NUMBER() OVER (PARTITION BY ...), ranked by the request's order).
public struct CatalogPerGroup: Hashable, Sendable {
    public var columns: [String]
    public var limit: Int
    public init(columns: [String], limit: Int) { self.columns = columns; self.limit = limit }
}
/// One page of one table: `limit` 1-10,000 rows from `offset`.
public struct CatalogRowRequest: Hashable, Sendable {
    public var schema, table: String
    public var predicate: CatalogPredicate
    public var order: CatalogOrder
    public var offset, limit: Int
    public var perGroup: CatalogPerGroup?
    /// The table's repeated keys already read for this read (`CatalogBackend.duplicateKeys`, one statement per table load): the
    /// backend assigns its handles from them with no count statement of its own (SQL Server).
    public var duplicateKeys: [CatalogCell: Int]?
    public init(schema: String, table: String, predicate: CatalogPredicate = .all, order: CatalogOrder = .identity, offset: Int = 0, limit: Int, perGroup: CatalogPerGroup? = nil,
                duplicateKeys: [CatalogCell: Int]? = nil) {
        self.schema = schema; self.table = table; self.predicate = predicate; self.order = order; self.offset = offset; self.limit = limit; self.perGroup = perGroup
        self.duplicateKeys = duplicateKeys
    }
}
/// A page and the number of rows the request matches (after `perGroup`), whatever the page.
public struct CatalogRows: Equatable, Sendable {
    public let rows: [CatalogRecord]
    public let total: Int
    /// Table-wide rows per DbLib key value for the keys that repeat (count > 1; a keyed row whose key is absent counts 1), when the
    /// backend counted them to assign its handles (SQL Server; nil: the caller counts, as on Local SQLite).
    public let duplicateKeyCounts: [CatalogCell: Int]?
    public init(rows: [CatalogRecord], total: Int, duplicateKeyCounts: [CatalogCell: Int]? = nil) { self.rows = rows; self.total = total; self.duplicateKeyCounts = duplicateKeyCounts }
}
public struct CatalogCountRequest: Hashable, Sendable {
    public var schema, table: String
    public var predicate: CatalogPredicate
    public init(schema: String, table: String, predicate: CatalogPredicate = .all) { self.schema = schema; self.table = table; self.predicate = predicate }
}
/// Row counts per distinct combination of `columns` (none: one group, the total), at most `limit` (1-10,000) groups; when there are
/// more, the database decides which come back.
public struct CatalogGroupRequest: Hashable, Sendable {
    public var schema, table: String
    public var predicate: CatalogPredicate
    public var columns: [String]
    public var limit: Int
    public init(schema: String, table: String, predicate: CatalogPredicate = .all, columns: [String], limit: Int) {
        self.schema = schema; self.table = table; self.predicate = predicate; self.columns = columns; self.limit = limit
    }
}
public struct CatalogGroupCount: Hashable, Sendable {
    public let values: [CatalogCell]
    public let count: Int
    public init(values: [CatalogCell], count: Int) { self.values = values; self.count = count }
}
/// One row written: insert has no `before`, delete no `after`. `row` is the identity (nil for an insert that lets the backend assign it).
public struct CatalogRowChange: Codable, Equatable, Sendable {
    public let schema, table: String
    public let row: Int64?
    public let before, after: [CatalogCell]?
    public init(schema: String, table: String, row: Int64?, before: [CatalogCell]?, after: [CatalogCell]?) {
        self.schema = schema; self.table = table; self.row = row; self.before = before; self.after = after
    }
}
/// What a backend reads at open and on refresh: the tables, one row count per table (same order) and the catalog metadata.
public struct CatalogBackendSchema: Equatable, Sendable {
    public let tables: [CatalogTable]
    public let counts: [Int]
    public let metadata: [String: Data]
    public init(tables: [CatalogTable], counts: [Int], metadata: [String: Data]) { self.tables = tables; self.counts = counts; self.metadata = metadata }
}

/// A catalog database that answers every read and takes every write as SQL (Local SQLite: `SQLiteCatalogBackend` in AltiumFormats).
public protocol CatalogBackend: Sendable {
    /// SQL statements run so far (tests and timings read deltas: counts and groups are one statement each).
    var statementCount: Int { get }
    /// The table's column names in cell order, as opened; nil for a table it does not have (`CachedCatalogBackend` reads tables whole).
    func columns(schema: String, table: String) -> [String]?
    /// Columns the base sorts by number though it reads them as text (SQL Server decimal, numeric, money, float, real, bigint,
    /// smallint, tinyint): `CachedCatalogBackend` sorts them by value. Default: none.
    func numericColumns(schema: String, table: String) -> Set<String>
    /// The base's folded match and sort fold Unicode case and accents (SQL Server's `Latin1_General_100_CI_AI`); false (default):
    /// ASCII case only (SQLite `LIKE` and `NOCASE`).
    var foldsUnicode: Bool { get }
    /// Tables and metadata as opened, with fresh counts (one statement).
    func schema() async throws -> CatalogBackendSchema
    func rows(_ request: CatalogRowRequest) async throws -> CatalogRows
    /// The table's repeated DbLib keys and their row counts, table-wide (`GROUP BY key HAVING COUNT(*) > 1`, one statement), to pass
    /// in each `CatalogRowRequest.duplicateKeys` of one table load; nil (default, no statement): the backend does not count them.
    func duplicateKeys(schema: String, table: String) async throws -> [CatalogCell: Int]?
    /// One statement for every request.
    func counts(_ requests: [CatalogCountRequest]) async throws -> [Int]
    /// One statement for every request.
    func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]]
    /// Distinct non-NULL values of a column in database order, at most `limit` (1-50,000), without those already in `notIn`.
    func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell]
    /// Creates the set on first use (an empty `add` only creates it) and adds the entries; a value already present keeps its number.
    func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws
    /// One transaction; prior images are checked; returns the rows with their assigned identities.
    func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange]
    /// One transaction, with the `tables` metadata.
    func addColumn(schema: String, table: String, column: CatalogColumn) async throws
    /// A naming apply (DF-1114), one transaction: the updates (each changed cell written only while it still holds its prior; the others
    /// are skipped, never a conflict), then the renames, then `metadata`. Returns the updates as written (a skipped cell keeps its prior).
    func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata: [String: Data?]) async throws -> [CatalogRowChange]
    func close() async
    /// A cheap value per table that changes when another writer commits to it, compared for equality (`CachedCatalogBackend`'s
    /// probe), for `tables` only: Local SQLite `[PRAGMA data_version]` (database-wide, the same for every table), SQL Server one
    /// statement of `[count, checksum or max rowversion]` per table. A table left out (unknown, or no probe at all) is not probed.
    func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]]
    /// True when the stamps do not move for this backend's own commits (Local SQLite `data_version`), so an own write leaves them known.
    var stampsIgnoreOwnWrites: Bool { get }
}
extension CatalogBackend {
    public func numericColumns(schema: String, table: String) -> Set<String> { [] }
    public var foldsUnicode: Bool { false }
    public var stampsIgnoreOwnWrites: Bool { false }
    public func duplicateKeys(schema: String, table: String) async throws -> [CatalogCell: Int]? { nil }
    public func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] { [:] }
}
/// One table of a catalog: the cache keys its answers and change stamps by it.
public struct CatalogTableKey: Hashable, Sendable {
    public let schema, table: String
    public init(schema: String, table: String) { self.schema = schema; self.table = table }
}

/// One column rename of a naming apply (DF-1114): `from` becomes `to` in `schema.table`, type and position kept.
public struct CatalogColumnRename: Codable, Hashable, Sendable {
    public let schema, table, from, to: String
    public init(schema: String, table: String, from: String, to: String) { self.schema = schema; self.table = table; self.from = from; self.to = to }
}

extension CatalogBackend {
    /// Default: a backend that cannot rename refuses.
    public func migrate(_ changes: [CatalogRowChange], renames: [CatalogColumnRename], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        throw CommandError.refused(reason: "This catalog cannot rename its columns")
    }
}
