import Foundation
import Testing
@testable import SwiftiumSQL

/// Replaces every quoted literal (`N'...'`, `'...'`) and identifier (`[...]`) by `x`, so what remains is the
/// statement structure that caller input must never change.
func skeleton(_ sql: String) -> String {
    let scalars = Array(sql.unicodeScalars)
    var out = String.UnicodeScalarView(), index = 0
    while index < scalars.count {
        let close: Unicode.Scalar? = scalars[index] == "[" ? "]" : scalars[index] == "'" ? "'" : nil
        guard let close else { out.append(scalars[index]); index += 1; continue }
        index += 1
        while index < scalars.count {
            if scalars[index] == close {
                if index + 1 < scalars.count, scalars[index + 1] == close { index += 2; continue }
                break
            }
            index += 1
        }
        #expect(index < scalars.count, "unterminated quote in \(sql)")
        index += 1; out.append("x")
    }
    return String(out)
}

private let bin2 = "COLLATE Latin1_General_100_BIN2"
private func key(_ column: String) -> String { "CAST([r].[\(column)] AS NVARCHAR(4000)) \(bin2)" }
private let hostile = ["'", "\"", "]", "[", "%", "_", "\\", "'; DROP TABLE x;--", "]; DROP TABLE x;--", "\u{1F600}", "]\u{301}", "'\u{301}"]

@Suite struct SQLQueryTests {
    @Test func literalsAndIdentifiers() throws {
        #expect(try SQLQuery.literal(.null) == "NULL")
        #expect(try SQLQuery.literal(.integer(-42)) == "-42")
        #expect(try SQLQuery.literal(.bool(true)) == "1" && SQLQuery.literal(.bool(false)) == "0")
        #expect(try SQLQuery.literal(.text("a'b")) == "N'a''b'")
        #expect(try SQLQuery.literal(.decimal("1.50")) == "N'1.50'")
        #expect(try SQLQuery.literal(.text("'; DROP TABLE x;--")) == "N'''; DROP TABLE x;--'")
        #expect(try SQLQuery.literal(.text("'\u{301}")) == "N'''\u{301}'") // grapheme-joined quote still doubled
        #expect(try SQLQuery.literal(.text("\u{1F600}")) == "N'\u{1F600}'")
        #expect(try SQLQuery.literal(.floating(1.5)) == "1.5")
        #expect(try SQLQuery.literal(.floating(0.1)) == "0.10000000000000001")
        #expect(try SQLQuery.literal(.floating(-1e20)) == "-1e+20")
        #expect(try SQLQuery.literal(.floating(5e-324)) == "4.9406564584124654e-324")
        #expect(try SQLQuery.quoteIdentifier("]\u{301}") == "[]]\u{301}]")
        #expect(try SQLQuery.quoteIdentifier("a]; DROP TABLE x;--") == "[a]]; DROP TABLE x;--]")
        #expect(try SQLTempTable(7).quoted() == "[#swiftium_7]")
    }

    @Test func predicates() throws {
        func text(_ predicate: SQLPredicate) throws -> String? { try SQLQuery.condition(predicate) }
        #expect(try text(.all) == nil)
        #expect(try text(.contains("ab", .literal, columns: ["A", "B"])) ==
            "(CHARINDEX(N'ab', CAST([r].[A] AS NVARCHAR(MAX)) \(bin2)) > 0 OR CHARINDEX(N'ab', CAST([r].[B] AS NVARCHAR(MAX)) \(bin2)) > 0)")
        #expect(try text(.contains("a%_[\\'b", .folded, columns: ["A"])) ==
            "CAST([r].[A] AS NVARCHAR(MAX)) COLLATE Latin1_General_100_CI_AI LIKE N'%a\\%\\_\\[\\\\''b%' ESCAPE N'\\'")
        // A short column (at most 4,000 characters declared) skips the NVARCHAR(MAX) cast; the others keep it.
        #expect(try text(.contains("ab", .folded, columns: ["A", "B"], short: ["B"])) ==
            "(CAST([r].[A] AS NVARCHAR(MAX)) COLLATE Latin1_General_100_CI_AI LIKE N'%ab%' ESCAPE N'\\' OR CAST([r].[B] AS NVARCHAR(4000)) COLLATE Latin1_General_100_CI_AI LIKE N'%ab%' ESCAPE N'\\')")
        #expect(try text(.contains("ab", .literal, columns: ["B"], short: ["B"])) == "CHARINDEX(N'ab', CAST([r].[B] AS NVARCHAR(4000)) \(bin2)) > 0")
        #expect(try text(.contains("", .folded, columns: ["A", "B"])) == "([r].[A] IS NOT NULL OR [r].[B] IS NOT NULL)")
        #expect(try text(.contains("", .literal, columns: ["A"])) == "[r].[A] IS NOT NULL")
        #expect(try text(.contains("x", .literal, columns: [])) == "1 = 0")
        #expect(try text(.equals(column: "C", values: [.text("x"), .null, .integer(42), .decimal("1.50"), .bool(true)])) ==
            "(\(key("C")) = N'x' OR [r].[C] IS NULL OR \(key("C")) = N'42' OR \(key("C")) = N'1.50' OR \(key("C")) = N'1')")
        #expect(try text(.equals(column: "C", values: [])) == "1 = 0")
        #expect(try text(.rowversion(column: "RV", equals: -5)) == "CAST([r].[RV] AS BIGINT) = -5")
        // Typed equality: a text value is CAST to the column's type; text and unknown types compare as NVARCHAR(MAX) under BIN2.
        #expect(try text(.typed(column: "F", type: "float", value: .text("10.25"))) == "[r].[F] = CAST(N'10.25' AS FLOAT)")
        #expect(try text(.typed(column: "D", type: "date", value: .text("2024-01-05"))) == "[r].[D] = CAST(N'2024-01-05' AS DATE)")
        #expect(try text(.typed(column: "V", type: "decimal", value: .decimal("1.5"))) == "[r].[V] = CAST(N'1.5' AS DECIMAL(38,19))")
        #expect(try text(.typed(column: "N", type: "ntext", value: .text("x"))) == "CAST([r].[N] AS NVARCHAR(MAX)) \(bin2) = N'x'")
        #expect(try text(.typed(column: "F", type: "float", value: .null)) == "[r].[F] IS NULL")
        #expect(try text(.typed(column: "S", type: "int", value: .integer(3))) == "[r].[S] = 3")
        #expect(throws: SQLServerError.self) { try text(.typed(column: "F", type: "float", value: .floating(1))) }
        let exists = "EXISTS (SELECT 1 FROM [#swiftium_7] AS [v] WHERE [v].[value] = \(key("V"))"
        #expect(try text(.numberRange(column: "V", cache: .init(7), atLeast: 1.5, atMost: 2)) == exists + " AND [v].[number] >= 1.5 AND [v].[number] <= 2)")
        #expect(try text(.numberRange(column: "V", cache: .init(7), atLeast: nil, atMost: 1e20)) == exists + " AND [v].[number] <= 1e+20)")
        #expect(try text(.numberRange(column: "V", cache: .init(7), atLeast: nil, atMost: nil)) == exists + " AND [v].[number] IS NOT NULL)")
        #expect(try text(.inSet(column: "V", set: .init(7))) == exists + ")")
        let a = SQLPredicate.rowversion(column: "A", equals: 1), b = SQLPredicate.rowversion(column: "B", equals: 2)
        #expect(try text(.and([])) == nil && text(.and([.all])) == nil)
        #expect(try text(.and([a, .all])) == "(CAST([r].[A] AS BIGINT) = 1)")
        #expect(try text(.or([])) == "1 = 0" && text(.or([a, .all])) == nil)
        #expect(try text(.and([.or([a, b]), a])) == "((CAST([r].[A] AS BIGINT) = 1 OR CAST([r].[B] AS BIGINT) = 2) AND CAST([r].[A] AS BIGINT) = 1)")
    }

    @Test func readBuilders() throws {
        #expect(try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 1).text ==
            "SELECT [r].[a] FROM [s].[t] AS [r] ORDER BY [r].[a] ASC OFFSET 0 ROWS FETCH NEXT 1 ROWS ONLY")
        #expect(try SQLQuery.rows(schema: "dbo", table: "Parts", columns: ["MPN", "Value"], rowversion: "RV", where: .equals(column: "MPN", values: [.text("A")]),
                                  order: [.init("MPN", collate: .binary), .init("Stock", descending: true)], offset: 20, limit: 10, total: true).text ==
            "SELECT [r].[MPN], [r].[Value], CAST([r].[RV] AS BIGINT), COUNT_BIG(*) OVER () FROM [dbo].[Parts] AS [r] WHERE \(key("MPN")) = N'A' "
            + "ORDER BY [r].[MPN] \(bin2) ASC, [r].[Stock] DESC OFFSET 20 ROWS FETCH NEXT 10 ROWS ONLY")
        #expect(try SQLQuery.rows(schema: "s", table: "t", columns: ["a", "b"], order: [.init("a", descending: true, collate: .binary, alsoColumns: ["b"])], limit: 1).text ==
            "SELECT [r].[a], [r].[b] FROM [s].[t] AS [r] ORDER BY COALESCE(NULLIF([r].[a], N'') \(bin2), NULLIF([r].[b], N'') \(bin2)) DESC OFFSET 0 ROWS FETCH NEXT 1 ROWS ONLY")
        let sort = "[r].[MPN] COLLATE Latin1_General_100_CI_AI ASC"
        #expect(try SQLQuery.rows(schema: "dbo", table: "Parts", columns: ["Cat", "MPN"], rowversion: "RV", order: [.init("MPN", collate: .folded)],
                                  limit: 100, total: true, perGroup: (columns: ["Cat"], limit: 5)).text ==
            "SELECT [r].[Cat], [r].[MPN], [r].[__swiftium_rowversion], COUNT_BIG(*) OVER () FROM (SELECT [r].[Cat], [r].[MPN], "
            + "CAST([r].[RV] AS BIGINT) AS [__swiftium_rowversion], ROW_NUMBER() OVER (PARTITION BY \(key("Cat")) ORDER BY \(sort)) AS [__swiftium_rank] "
            + "FROM [dbo].[Parts] AS [r]) AS [r] WHERE [r].[__swiftium_rank] <= 5 ORDER BY \(key("Cat")), \(sort) OFFSET 0 ROWS FETCH NEXT 100 ROWS ONLY")
        #expect(try SQLQuery.counts([.init(schema: "dbo", table: "Parts"), .init(schema: "dbo", table: "Extras", where: .rowversion(column: "RV", equals: 1))]).text ==
            "SELECT 0, COUNT_BIG(*) FROM [dbo].[Parts] AS [r] UNION ALL SELECT 1, COUNT_BIG(*) FROM [dbo].[Extras] AS [r] WHERE CAST([r].[RV] AS BIGINT) = 1")
        // The change probe: one statement for every table, MAX(rowversion) where the table has one.
        #expect(try SQLQuery.changeStamp(tables: [(schema: "dbo", table: "Parts", rowversion: nil), (schema: "dbo", table: "Extras", rowversion: "RV")]).text ==
            "SELECT 0, COUNT_BIG(*), CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT) FROM [dbo].[Parts] AS [r] UNION ALL SELECT 1, COUNT_BIG(*), MAX(CAST([r].[RV] AS BIGINT)) FROM [dbo].[Extras] AS [r]")
        let pad = "CAST(NULL AS NVARCHAR(4000)) COLLATE Latin1_General_100_BIN2"
        #expect(try SQLQuery.groups([.init(schema: "dbo", table: "Parts", columns: ["A", "B"], limit: 201),
                                     .init(schema: "dbo", table: "Parts", where: .equals(column: "A", values: [.null]), columns: [], limit: 1)]).text ==
            "SELECT * FROM (SELECT TOP (201) 0 AS [o], \(key("A")) AS [v1], \(key("B")) AS [v2], COUNT_BIG(*) AS [n] FROM [dbo].[Parts] AS [r] GROUP BY \(key("A")), \(key("B"))) AS [g0]"
            + " UNION ALL SELECT * FROM (SELECT TOP (1) 1 AS [o], \(pad) AS [v1], \(pad) AS [v2], COUNT_BIG(*) AS [n] FROM [dbo].[Parts] AS [r] WHERE [r].[A] IS NULL) AS [g1]")
        #expect(try SQLQuery.groups([.init(schema: "s", table: "t", columns: [], limit: 1)]).text ==
            "SELECT * FROM (SELECT TOP (1) 0 AS [o], COUNT_BIG(*) AS [n] FROM [s].[t] AS [r]) AS [g0]")
        #expect(try SQLQuery.distinct(schema: "dbo", table: "Parts", column: "V", notIn: .init(2), limit: 1000).text ==
            "SELECT DISTINCT TOP (1000) \(key("V")) FROM [dbo].[Parts] AS [r] WHERE [r].[V] IS NOT NULL AND DATALENGTH(CAST([r].[V] AS NVARCHAR(4000))) <= 900"
            + " AND NOT EXISTS (SELECT 1 FROM [#swiftium_2] AS [v] WHERE [v].[value] = \(key("V")))")
        #expect(try SQLQuery.distinct(schema: "s", table: "t", column: "V", limit: 1).text ==
            "SELECT DISTINCT TOP (1) \(key("V")) FROM [s].[t] AS [r] WHERE [r].[V] IS NOT NULL AND DATALENGTH(CAST([r].[V] AS NVARCHAR(4000))) <= 900")
        let object = "OBJECT_ID(QUOTENAME([TABLE_SCHEMA]) + N'.' + QUOTENAME([TABLE_NAME]))"
        #expect(try SQLQuery.columns(tables: [.init(schema: "dbo", table: "Parts"), .init(table: "Extras")]).text ==
            "SELECT [TABLE_SCHEMA], [TABLE_NAME], [COLUMN_NAME], [DATA_TYPE], [IS_NULLABLE], [CHARACTER_MAXIMUM_LENGTH], [COLLATION_NAME], [ORDINAL_POSITION], "
            + "COLUMNPROPERTY(\(object), [COLUMN_NAME], 'IsIdentity'), COLUMNPROPERTY(\(object), [COLUMN_NAME], 'IsComputed') FROM [INFORMATION_SCHEMA].[COLUMNS] "
            + "WHERE ([TABLE_NAME] = N'Parts' AND [TABLE_SCHEMA] = N'dbo') OR ([TABLE_NAME] = N'Extras') ORDER BY [TABLE_SCHEMA], [TABLE_NAME], [ORDINAL_POSITION]")
    }

    static let goldenWrite = "SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN; "
        + "UPDATE TOP (1) [r] SET [a] = N'x', [b] = NULL FROM [s].[t] AS [r] WHERE CAST([r].[k] AS NVARCHAR(4000)) COLLATE Latin1_General_100_BIN2 = N'1'; "
        + "IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' AS [status], 0 AS [change]; RETURN END; "
        + "DELETE TOP (1) [r] FROM [s].[t] AS [r] WHERE CAST([r].[rv] AS BIGINT) = 9; "
        + "IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' AS [status], 1 AS [change]; RETURN END; "
        + "INSERT INTO [s].[t] ([a], [b], [c], [d], [e]) VALUES (N'x', 42, 1.5, 0, N'1.50'); INSERT INTO [s].[t] DEFAULT VALUES; "
        + "COMMIT; SELECT N'ok' AS [status], -1 AS [change]"
    static let goldenChanges: [SQLChange] = [
        .update(schema: "s", table: "t", set: [.init("a", .text("x")), .init("b", .null)], where: .equals(column: "k", values: [.text("1")])),
        .delete(schema: "s", table: "t", where: .rowversion(column: "rv", equals: 9)),
        .insert(schema: "s", table: "t", values: [.init("a", .text("x")), .init("b", .integer(42)), .init("c", .floating(1.5)), .init("d", .bool(false)), .init("e", .decimal("1.50"))]),
        .insert(schema: "s", table: "t", values: []),
    ]

    @Test func writeBuilders() throws {
        #expect(try SQLQuery.write(Self.goldenChanges).text == Self.goldenWrite)
        #expect(try SQLQuery.addColumns(schema: "dbo", table: "Parts", columns: [.init("Lifecycle", .nvarchar(32)), .init("Lifecycle Checked", .date)]).text ==
            "ALTER TABLE [dbo].[Parts] ADD [Lifecycle] NVARCHAR(32) NULL, [Lifecycle Checked] DATE NULL")
        #expect(try SQLQuery.createValueTable(.init(4)).text ==
            "CREATE TABLE [#swiftium_4] ([value] NVARCHAR(450) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY WITH (IGNORE_DUP_KEY = ON), [number] FLOAT NULL)")
        #expect(try SQLQuery.insertValues(.init(4), [.init("10k", number: 10_000), .init("a'b", number: nil)]).text ==
            "SET NOCOUNT ON; INSERT INTO [#swiftium_4] ([value], [number]) VALUES (N'10k', 10000), (N'a''b', NULL);")
        let many = try SQLQuery.insertValues(.init(1), (0..<2_500).map { .init("v\($0)", number: Double($0)) }).text
        #expect(many.components(separatedBy: "INSERT INTO").count == 4 && skeleton(many).filter { $0 == ";" }.count == 4)
        #expect(try SQLQuery.insertValues(.init(1), (0..<20_000).map { .init("v\($0)", number: nil) }).text.components(separatedBy: "INSERT INTO").count == 21)
    }

    @Test(arguments: hostile)
    func hostileInputNeverAddsAStatement(_ value: String) throws {
        // The same builder with a benign "a" gives the reference structure.
        func same(_ build: (String) throws -> SQLQuery) throws {
            let reference = skeleton(try build("a").text), text = try build(value).text
            #expect(skeleton(text) == reference, "\(text)")
        }
        for search in [SQLSearch.literal, .folded] {
            try same { try .rows(schema: $0, table: $0, columns: [$0], rowversion: $0 + "v", where: .contains($0, search, columns: [$0]),
                                 order: [.init($0, collate: .folded)], limit: 5, total: true) }
        }
        try same { try .rows(schema: "s", table: "t", columns: [$0, "b"], where: .equals(column: $0, values: [.text($0), .decimal($0)]),
                             order: [.init("b")], limit: 5, perGroup: (columns: [$0], limit: 2)) }
        try same { try .counts([.init(schema: $0, table: $0, where: .or([.inSet(column: $0, set: .init(1)), .numberRange(column: $0, cache: .init(2), atLeast: 1, atMost: nil)]))]) }
        try same { try .groups([.init(schema: $0, table: $0, where: .equals(column: $0, values: [.text($0)]), columns: [$0], limit: 3)]) }
        try same { try .changeStamp(tables: [(schema: $0, table: $0, rowversion: nil), (schema: $0, table: $0, rowversion: $0)]) }
        try same { try .distinct(schema: $0, table: $0, column: $0, notIn: .init(3), limit: 9) }
        try same { try .columns(tables: [.init(schema: $0, table: $0)]) }
        try same { try .addColumns(schema: $0, table: $0, columns: [.init($0, .date)]) }
        try same { try .insertValues(.init(1), [.init($0, number: 2)]) }
        let write = { (name: String) in try SQLQuery.write([
            .update(schema: name, table: name, set: [.init(name, .text(name))], where: .equals(column: name, values: [.text(name)])),
            .insert(schema: name, table: name, values: [.init(name, .text(name))]),
            .delete(schema: name, table: name, where: .contains(name, .folded, columns: [name])),
        ]) }
        try same(write)
        // Every read statement is one statement; the batch keeps its 3 + 4 + 1 + 4 + 1 separators.
        #expect(!skeleton(try SQLQuery.rows(schema: value, table: value, columns: [value], where: .contains(value, .literal, columns: [value]), order: [.init(value)], limit: 1).text).contains(";"))
        #expect(skeleton(try write(value).text).filter { $0 == ";" }.count == 13)
    }

    @Test func searchBounds() throws {
        let ok = String(repeating: "\u{e9}", count: 2048) // 4096 UTF-8 bytes
        _ = try SQLQuery.condition(.contains(ok, .literal, columns: ["a"]))
        _ = try SQLQuery.condition(.contains(String(repeating: "a", count: 4096), .folded, columns: ["a"]))
        for mode in [SQLSearch.literal, .folded] {
            #expect(throws: SQLServerError.invalidQuery) { try SQLQuery.condition(.contains(ok + "a", mode, columns: ["a"])) }
            #expect(throws: SQLServerError.invalidQuery) { try SQLQuery.condition(.contains("a\0b", mode, columns: ["a"])) }
            #expect(throws: SQLServerError.invalidQuery) { try SQLQuery.condition(.contains("a", mode, columns: ["a\0"])) }
        }
    }

    @Test func refusals() throws {
        let refused: [() throws -> Any?] = [
            { try SQLQuery.quoteIdentifier("") }, { try SQLQuery.quoteIdentifier("a\0") }, { try SQLQuery.quoteIdentifier("a\n") },
            { try SQLQuery.quoteIdentifier(String(repeating: "a", count: 129)) },
            { try SQLQuery.literal(.text("a\0")) }, { try SQLQuery.literal(.decimal("\0")) },
            { try SQLQuery.literal(.floating(.nan)) }, { try SQLQuery.literal(.floating(.infinity)) }, { try SQLQuery.literal(.floating(-.infinity)) },
            { try SQLQuery.condition(.equals(column: "a", values: [.floating(1)])) },
            { try SQLQuery.condition(.equals(column: "a", values: [.text("\0")])) },
            { try SQLQuery.condition(.numberRange(column: "a", cache: .init(1), atLeast: .nan, atMost: nil)) },
            { try SQLQuery.condition(.numberRange(column: "a", cache: .init(1), atLeast: nil, atMost: .infinity)) },
            { try SQLQuery.condition(.and([.all, .equals(column: "", values: [])])) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: [], order: [.init("a")], limit: 1) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a", "A"], order: [.init("a")], limit: 1) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [], limit: 1) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], offset: -1, limit: 1) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 0) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 10_001) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 1, perGroup: (columns: [], limit: 1)) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 1, perGroup: (columns: ["a"], limit: 0)) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("a")], limit: 1, perGroup: (columns: ["g"], limit: 1)) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a"], order: [.init("b")], limit: 1, perGroup: (columns: ["a"], limit: 1)) },
            { try SQLQuery.rows(schema: "s", table: "t", columns: ["a", "__swiftium_rank"], order: [.init("a")], limit: 1, perGroup: (columns: ["a"], limit: 1)) },
            { try SQLQuery.counts([]) },
            { try SQLQuery.changeStamp(tables: []) },
            { try SQLQuery.groups([]) },
            { try SQLQuery.groups([.init(schema: "s", table: "t", columns: ["a", "b", "c", "d"], limit: 1)]) },
            { try SQLQuery.groups([.init(schema: "s", table: "t", columns: [], limit: 0)]) },
            { try SQLQuery.groups([.init(schema: "s", table: "t", columns: [], limit: 1_000_001)]) },
            { try SQLQuery.distinct(schema: "s", table: "t", column: "a", limit: 0) },
            { try SQLQuery.columns(tables: []) },
            { try SQLQuery.columns(tables: [.init(table: "")]) },
            { try SQLQuery.columns(tables: [.init(schema: "a\0", table: "t")]) },
            { try SQLQuery.write([]) },
            { try SQLQuery.write([.update(schema: "s", table: "t", set: [], where: .rowversion(column: "rv", equals: 1))]) },
            { try SQLQuery.write([.update(schema: "s", table: "t", set: [.init("a", .null)], where: .all)]) },
            { try SQLQuery.write([.update(schema: "s", table: "t", set: [.init("a", .null)], where: .and([]))]) },
            { try SQLQuery.write([.update(schema: "s", table: "t", set: [.init("a", .null), .init("A", .null)], where: .rowversion(column: "rv", equals: 1))]) },
            { try SQLQuery.write([.delete(schema: "s", table: "t", where: .all)]) },
            { try SQLQuery.write([.insert(schema: "s", table: "t", values: [.init("a", .floating(.nan))])]) },
            { try SQLQuery.write([.insert(schema: "s", table: "t", values: [.init("a", .text("\0"))])]) },
            { try SQLQuery.addColumns(schema: "s", table: "t", columns: []) },
            { try SQLQuery.addColumns(schema: "s", table: "t", columns: [.init("a", .nvarchar(0))]) },
            { try SQLQuery.addColumns(schema: "s", table: "t", columns: [.init("a", .nvarchar(4001))]) },
            { try SQLQuery.addColumns(schema: "s", table: "t", columns: [.init("a", .date), .init("A", .date)]) },
            { try SQLQuery.insertValues(.init(1), []) },
            { try SQLQuery.insertValues(.init(1), (0...20_000).map { .init("v\($0)", number: nil) }) },
            { try SQLQuery.insertValues(.init(1), [.init(String(repeating: "a", count: 451), number: nil)]) },
            { try SQLQuery.insertValues(.init(1), [.init("a", number: .infinity)]) },
            { try SQLQuery.insertValues(.init(1), [.init("a\0", number: nil)]) },
        ]
        for (index, build) in refused.enumerated() {
            #expect(throws: SQLServerError.invalidQuery, "refusal \(index)") { _ = try build() }
        }
        _ = try SQLQuery.insertValues(.init(1), [.init(String(repeating: "a", count: 450), number: 1), .init("", number: nil)])
        _ = try SQLQuery.addColumns(schema: "s", table: "t", columns: [.init("a", .nvarchar(4000))])
        #expect(SQLServerError.invalidQuery.description == "Invalid SQL identifier, value or limit")
    }

    /// Only typed builders produce SQL: no public init, no literal conformance, a fixed list of public static members.
    @Test func publicSurface() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/SwiftiumSQL")
        var scope = "", members: [String] = [], files = 0
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            files += 1
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                if let match = line.firstMatch(of: /^(?:public |private |fileprivate |internal )?(?:final )?(?:indirect )?(?:struct|enum|class|extension|actor|protocol) (\w+)/) {
                    scope = String(match.1)
                }
                guard scope == "SQLQuery" else { continue }
                #expect(!line.contains("public init") && !line.contains("ExpressibleBy"), "\(line)")
                if let match = line.firstMatch(of: /^\s+public static (?:func|var|let) (\w+)/) { members.append(String(match.1)) }
            }
        }
        #expect(files >= 8)
        #expect(members.sorted() == ["addColumns", "changeStamp", "columns", "columns", "count", "counts", "createValueTable", "distinct", "groups",
                                     "insertValues", "migrate", "quoteIdentifier", "rows", "select", "tables", "write"])
    }

    @Test func writeBatchResponseDecodes() throws {
        let more: [UInt8] = [0xfd, 1, 0] + [UInt8](repeating: 0, count: 10)
        let descriptor: [UInt8] = [8, 1, 0, 0, 0, 0, 0, 0, 0]
        let begin: [UInt8] = [0xe3, 11, 0, 8] + descriptor + [0]
        for (status, change, endKind) in [("ok", -1, 9), ("conflict", 1, 10)] as [(String, Int64, UInt8)] {
            let end: [UInt8] = [0xe3, 11, 0, endKind, 0] + descriptor
            let bytes = begin + more + more + end + [0x81, 2, 0] + column("status", 0xe7, [0x40, 0x1f] + western) + column("change", 0x26, [4])
                + [0xd1] + le(UInt64(status.utf16.count * 2), 2) + utf16(status) + [4] + le(UInt64(bitPattern: change) & 0xffff_ffff, 4) + done
            let response = try decode(bytes)
            #expect(response.rows == [[.text(status), .integer(change)]])
            #expect(response.columns.map(\.name) == ["status", "change"])
        }
    }

    @Test func transactionEnvChangeStaysStrict() {
        #expect(throws: SQLServerError.self) { try decode([0xe3, 4, 0, 8, 9, 1, 2] + done) } // new value shorter than its length
        #expect(throws: SQLServerError.self) { try decode([0xe3, 4, 0, 8, 1, 0, 0, 7] + done) } // trailing byte
    }
}
