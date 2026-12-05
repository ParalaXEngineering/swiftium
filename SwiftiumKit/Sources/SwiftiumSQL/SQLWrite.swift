import Foundation

public struct SQLAssignment: Sendable, Equatable {
    public var column: String
    public var value: SQLValue
    public init(_ column: String, _ value: SQLValue) { self.column = column; self.value = value }
}

/// `where` is the prior image: `.all` is refused. Update and delete touch at most one row,
/// and any other count than one rolls the whole batch back as a conflict.
public enum SQLChange: Sendable, Equatable {
    case insert(schema: String, table: String, values: [SQLAssignment])
    case update(schema: String, table: String, set: [SQLAssignment], where: SQLPredicate)
    case delete(schema: String, table: String, where: SQLPredicate)
}

public struct SQLNewColumn: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case nvarchar(Int), date }
    public var name: String
    public var type: Kind
    public init(_ name: String, _ type: Kind) { self.name = name; self.type = type }
}

public struct SQLTempValue: Sendable, Equatable {
    public var value: String
    public var number: Double?
    public init(_ value: String, number: Double?) { self.value = value; self.number = number }
}

extension SQLQuery {
    /// One transaction in one batch. The response always holds exactly one result set, one row
    /// `(status, change)`: `ok` with -1, or `conflict` with the index of the refused change.
    public static func write(_ changes: [SQLChange]) throws -> Self {
        guard !changes.isEmpty else { throw invalid }
        func assignments(_ values: [SQLAssignment]) throws -> [(String, String)] {
            try unique(values.map(\.column))
            return try values.map { (try quoteIdentifier($0.column), try literal($0.value)) }
        }
        func prior(_ predicate: SQLPredicate) throws -> String {
            guard let condition = try condition(predicate) else { throw invalid }
            return condition
        }
        var text = "SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN;"
        for (index, change) in changes.enumerated() {
            let check = " IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' AS [status], \(index) AS [change]; RETURN END;"
            switch change {
            case let .insert(schema, table, values):
                let pairs = try assignments(values)
                text += try " INSERT INTO \(self.table(schema, table))" + (pairs.isEmpty ? " DEFAULT VALUES;"
                    : " (" + pairs.map { $0.0 }.joined(separator: ", ") + ") VALUES (" + pairs.map { $0.1 }.joined(separator: ", ") + ");")
            case let .update(schema, table, set, predicate):
                let pairs = try assignments(set)
                guard !pairs.isEmpty else { throw invalid }
                text += try " UPDATE TOP (1) [r] SET \(pairs.map { $0.0 + " = " + $0.1 }.joined(separator: ", ")) FROM \(self.table(schema, table)) AS [r] WHERE \(prior(predicate));" + check
            case let .delete(schema, table, predicate):
                text += try " DELETE TOP (1) [r] FROM \(self.table(schema, table)) AS [r] WHERE \(prior(predicate));" + check
            }
        }
        return .init(text: text + " COMMIT; SELECT N'ok' AS [status], -1 AS [change]")
    }

    /// A naming apply (DF-1114) in one transaction: each update runs once and is recorded when it touched its one row (a row changed
    /// since it was read is skipped, not a conflict), then each rename (`sp_rename ..., 'COLUMN'`). The response is one result set: the
    /// indices of the updates that landed. Only updates are accepted.
    public static func migrate(_ changes: [SQLChange], renames: [(schema: String, table: String, from: String, to: String)]) throws -> Self {
        guard !changes.isEmpty || !renames.isEmpty else { throw invalid }
        var text = "SET NOCOUNT ON; SET XACT_ABORT ON; DECLARE @done TABLE ([change] INT); BEGIN TRAN;"
        for (index, change) in changes.enumerated() {
            guard case let .update(schema, table, set, predicate) = change, !set.isEmpty, let prior = try condition(predicate) else { throw invalid }
            try unique(set.map(\.column))
            let pairs = try set.map { try quoteIdentifier($0.column) + " = " + literal($0.value) }
            text += try " UPDATE TOP (1) [r] SET \(pairs.joined(separator: ", ")) FROM \(self.table(schema, table)) AS [r] WHERE \(prior);"
                + " IF @@ROWCOUNT = 1 INSERT INTO @done VALUES (\(index));"
        }
        for rename in renames {
            guard !rename.to.isEmpty, rename.to.utf16.count <= 128 else { throw invalid }
            let object = try self.table(rename.schema, rename.table) + "." + quoteIdentifier(rename.from)
            text += try " EXEC sp_rename \(literal(.text(object))), \(literal(.text(rename.to))), N'COLUMN';"
        }
        return .init(text: text + " COMMIT; SELECT [change] FROM @done ORDER BY [change]")
    }

    public static func addColumns(schema: String, table: String, columns: [SQLNewColumn]) throws -> Self {
        guard !columns.isEmpty else { throw invalid }
        try unique(columns.map(\.name))
        return .init(text: try "ALTER TABLE \(self.table(schema, table)) ADD " + columns.map { column in
            switch column.type {
            case .nvarchar(let length):
                guard (1...4000).contains(length) else { throw invalid }
                return try quoteIdentifier(column.name) + " NVARCHAR(\(length)) NULL"
            case .date: return try quoteIdentifier(column.name) + " DATE NULL"
            }
        }.joined(separator: ", "))
    }

    /// A re-inserted value is a warning (IGNORE_DUP_KEY), not an error.
    public static func createValueTable(_ set: SQLTempTable) throws -> Self {
        .init(text: try "CREATE TABLE \(set.quoted()) ([value] NVARCHAR(450) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY WITH (IGNORE_DUP_KEY = ON), [number] FLOAT NULL)")
    }

    /// 1...20,000 rows of 0...450 UTF-16 units (`distinct` returns the empty text too), one INSERT per 1,000 rows (the VALUES limit).
    public static func insertValues(_ set: SQLTempTable, _ rows: [SQLTempValue]) throws -> Self {
        guard (1...20_000).contains(rows.count), rows.allSatisfy({ $0.value.utf16.count <= 450 }) else { throw invalid }
        let name = try set.quoted()
        var text = "SET NOCOUNT ON;"
        for start in stride(from: 0, to: rows.count, by: 1_000) {
            let tuples = try rows[start..<min(start + 1_000, rows.count)].map { row in
                "(\(try literal(.text(row.value))), \(try literal(row.number.map(SQLValue.floating) ?? .null)))"
            }
            text += " INSERT INTO \(name) ([value], [number]) VALUES " + tuples.joined(separator: ", ") + ";"
        }
        return .init(text: text)
    }
}
