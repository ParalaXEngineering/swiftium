import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumSQL
import SwiftiumTestSupport
import Testing

/// A generated two-table catalog (quantity, bound, fixed and other headers, unconvertible values, an implicitly mapped column, a `°C`
/// proposal the DbLib writer refuses), its DbLib and a second DbLib copy of the same Local SQLite (DF-1114).
private struct NamingFixture {
    let root: URL, catalog: URL, dbLib: URL, copy: URL
    struct Table { let name: String, columns: [String], maps: [(String, String)], rows: [[String?]] }
    static let tables = [
        Table(name: "Capacitors", columns: ["MPN", "Capacitance", "Voltage Rating", "Temp", "Rated Current, A", "Operating Temperature, °C (min)", "Description"],
              maps: [("MPN", "MPN"), ("Capacitance", "Capacitance"), ("Temp", "Temp"), ("Description", "Description")],
              rows: [["C1", "10uF", "16V", "85°C", "1", "-40", "cap"], ["C2", "4.7 nF", "50 V", "105°C", "2", "-55", nil], ["C3", "bad-value", nil, nil, nil, nil, "x"]]),
        Table(name: "Resistors", columns: ["MPN", "Resistance", "Power"], maps: [("MPN", "MPN"), ("Resistance", "Resistance"), ("Power", "Power")],
              rows: [["R1", "10kOhm", "0.25W"], ["R2", "4.7 Ohm", "1W"], ["R3", "1M", nil]]),
    ]
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        catalog = root.appending(path: "catalog.sqlite")
        var sections: [[String: Any]] = [["name": "OutputDatabaseLinkFile", "options": [["Version", "1.1"]]], ["name": "DatabaseLinks", "options": [["AddMode", "3"]]]]
        var maps = 0, tables: [[String: Any]] = [], sql = "CREATE TABLE __swiftium_metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);"
        for (index, table) in Self.tables.enumerated() {
            sections.append(["name": "Table\(index + 1)", "options": [["TableName", table.name], ["SchemaName", "dbo"], ["Enabled", "True"]]])
            for (column, parameter) in table.maps {
                maps += 1
                sections.append(["name": "FieldMap\(maps)", "options": [["Options", "FieldName=\(table.name).\(column)|TableNameOnly=\(table.name)|FieldNameOnly=\(column)|FieldType=\(column == "MPN" ? 0 : 1)|ParameterName=\(parameter)|"]]])
            }
            tables.append(["schema": "dbo", "name": table.name, "columns": table.columns.enumerated().map { ["name": $1, "ordinal": $0 + 1, "type": "varchar", "max_length": 255, "nullable": true, "collation": "SQL_Latin1_General_CP1_CI_AI", "codepage": 1252] }])
            sql += "CREATE TABLE \"\(table.name)\"(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT," + table.columns.map { "\"\($0)\" TEXT" }.joined(separator: ",") + ") STRICT;"
            for (row, cells) in table.rows.enumerated() {
                sql += "INSERT INTO \"\(table.name)\" VALUES (\(row + 1)," + cells.map { $0.map { "'\($0)'" } ?? "NULL" }.joined(separator: ",") + ");"
            }
        }
        let metadata: [String: Any] = ["format": 1, "catalog_id": CatalogFixture.catalogID, "tables": tables, "captured_utc": "2026-10-17T00:00:00Z", "database": "Fixture",
            "database_collation": "SQL_Latin1_General_CP1_CI_AI", "server_version": "fixture", "consistency": "fixture", "source_sha256": String(repeating: "a", count: 64), "library_root": ".",
            "dblib": ["encoding": "windows-1252", "retained_sha256": String(repeating: "b", count: 64), "text": "[OutputDatabaseLinkFile]\nVersion=1.1\n", "sections": sections, "removed_sections": []]]
        for key in metadata.keys.sorted() {
            let bytes = try JSONSerialization.data(withJSONObject: metadata[key]!, options: [.fragmentsAllowed, .sortedKeys])
            sql += "INSERT INTO __swiftium_metadata VALUES ('\(key)','\(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "'", with: "''"))');"
        }
        try CatalogFixture.execute(catalog, sql: sql)
        dbLib = try CatalogFixture.makeDbLib(for: catalog)
        copy = try CatalogFixture.makeDbLib(for: catalog, name: "Copy.DbLib")
    }
    func cells(_ session: CatalogSession, _ table: String) async throws -> [String: [String]] {
        let snapshot = try await session.tableSnapshot(schema: "dbo", table: table)
        return Dictionary(uniqueKeysWithValues: snapshot.columns.enumerated().map { index, name in (name, snapshot.records.map { $0.cells[index].text ?? "" }) })
    }
    func map(_ column: String) throws -> DbLibDefinition.Section? { try DbLibReader.read(dbLib).mappings.first { $0.value("fieldnameonly") == column } }
}

private struct DbLibCrash: Error {}

@Suite struct CatalogNamingTests {
    @Test func namingApplyRenamesRewritesFollowsTheDbLibAndSkipsCellsEditedSinceTheReview() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        let plan = try await session.namingPlan(dbLib: fixture.dbLib)
        #expect(Set(plan.columns.map { "\($0.table).\($0.from)>\($0.to)" }) == ["Capacitors.Capacitance>Capacitance, F", "Capacitors.Voltage Rating>Voltage Rating, V",
                                                                            "Resistors.Resistance>Resistance, R", "Resistors.Power>Power, W"])
        #expect(plan.refused.map(\.from) == ["Temp"] && plan.refused[0].reason.contains("ASCII"))
        #expect(plan.columns.first { $0.from == "Capacitance" }?.cannotConvert.map(\.value) == ["bad-value"])
        #expect(plan.columns.first { $0.from == "Voltage Rating" }?.addsMapping == true)
        #expect(!plan.undoable)
        // C2's capacitance is edited after the review: that cell is skipped and reported, never overwritten.
        let row = try #require(try await session.tableSnapshot(schema: "dbo", table: "Capacitors").records.first { $0.cells[0] == .text("C2") })
        var edited = row.cells; edited[1] = .text("4.7 nF edited")
        try await session.apply([.edit(key: row.key, prior: row.cells, cells: edited)])
        let report = try await session.applyNaming(plan)
        #expect(report.skipped.map { "\($0.table).\($0.column)#\($0.row):\($0.reason)" } == ["Capacitors.Capacitance#2:changed since the review"])
        #expect(report.converted == plan.columns.reduce(0) { $0 + $1.conversions.count } - 1)
        #expect(await session.state().undoCount == 0)

        let reopened = try await CatalogSession.open(fixture.catalog)
        let capacitors = try await fixture.cells(reopened, "Capacitors"), resistors = try await fixture.cells(reopened, "Resistors")
        #expect(capacitors["Capacitance"] == nil && capacitors["Temp"] != nil && capacitors["Rated Current, A"] != nil)
        let planned = try #require(plan.columns.first { $0.from == "Capacitance" }).conversions
        #expect(capacitors["Capacitance, F"] == [planned.first { $0.row == 1 }!.new, "4.7 nF edited", "bad-value"])
        #expect(resistors["Power, W"] != nil && resistors["Resistance, R"]?.last == "1M")
        // The DbLib follows: remapped and added field maps keep the parameter names; both files agree; the copy is left as it was (it breaks).
        #expect(try fixture.map("Capacitance, F")?.value("parametername") == "Capacitance")
        #expect(try fixture.map("Voltage Rating, V")?.value("parametername") == "Voltage Rating")
        try DbLibReader.validate(try DbLibReader.read(fixture.dbLib), catalog: await reopened.definition())
        let after = await reopened.definition()
        #expect(throws: (any Error).self) { try DbLibReader.validate(try DbLibReader.read(fixture.copy), catalog: after) }
        #expect(await reopened.definition().metadata[NamingJournal.key] == nil)
    }

    @Test func namingApplyCutAfterTheDatabaseStepIsFinishedAtTheNextOpen() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try Data(contentsOf: fixture.dbLib)
        let session = try await CatalogSession.open(fixture.catalog)
        await session.setMetadataCheckpoint { if $0 == "naming dblib" { throw DbLibCrash() } }
        await #expect(throws: (any Error).self) { try await session.applyNaming(try await session.namingPlan(dbLib: fixture.dbLib)) }
        #expect(try Data(contentsOf: fixture.dbLib) == before)
        let reopened = try await CatalogSession.open(fixture.catalog)
        #expect(await reopened.definition().metadata[NamingJournal.key] != nil)
        let cut = await reopened.definition()
        #expect(throws: (any Error).self) { try DbLibReader.validate(try DbLibReader.read(fixture.dbLib), catalog: cut) }
        #expect(try await reopened.repairInterruptedMapping(dbLib: fixture.dbLib) == .namingFinished)
        try DbLibReader.validate(try DbLibReader.read(fixture.dbLib), catalog: await reopened.definition())
        #expect(try fixture.map("Capacitance, F")?.value("parametername") == "Capacitance")
        #expect(await reopened.definition().metadata[NamingJournal.key] == nil)
        #expect(try await CatalogSession.open(fixture.catalog).repairInterruptedMapping(dbLib: fixture.dbLib) == nil)
    }

    @Test func namingRepairRefusesAnotherDbLibEvenAByteIdenticalCopy() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        await session.setMetadataCheckpoint { if $0 == "naming dblib" { throw DbLibCrash() } }
        await #expect(throws: (any Error).self) { try await session.applyNaming(try await session.namingPlan(dbLib: fixture.dbLib)) }
        let (own, copy) = (try Data(contentsOf: fixture.dbLib), try Data(contentsOf: fixture.copy))
        #expect(own == copy)
        let reopened = try await CatalogSession.open(fixture.catalog)
        await #expect(throws: (any Error).self) { try await reopened.repairInterruptedMapping(dbLib: fixture.copy) }
        #expect(try Data(contentsOf: fixture.copy) == copy && Data(contentsOf: fixture.dbLib) == own)
        #expect(await reopened.definition().metadata[NamingJournal.key] != nil)
        #expect(try await reopened.repairInterruptedMapping(dbLib: fixture.dbLib) == .namingFinished)
        #expect(try Data(contentsOf: fixture.copy) == copy)
    }

    @Test func namingRollBackRefusesACopyAndRepairFollowsAMovedDbLib() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        await session.setMetadataCheckpoint { if $0 == "naming dblib" { throw DbLibCrash() } }
        await #expect(throws: (any Error).self) { try await session.applyNaming(try await session.namingPlan(dbLib: fixture.dbLib)) }
        let copy = try Data(contentsOf: fixture.copy), own = try Data(contentsOf: fixture.dbLib)
        let reopened = try await CatalogSession.open(fixture.catalog)
        await #expect(throws: (any Error).self) { try await reopened.rollBackNaming(dbLib: fixture.copy) }
        #expect(try Data(contentsOf: fixture.copy) == copy && Data(contentsOf: fixture.dbLib) == own)
        #expect(await reopened.definition().metadata[NamingJournal.key] != nil)
        // The recorded file is moved: the same bytes under a new name are that DbLib.
        let moved = fixture.root.appending(path: "Moved.DbLib")
        try FileManager.default.moveItem(at: fixture.dbLib, to: moved)
        #expect(try await reopened.repairInterruptedMapping(dbLib: moved) == .namingFinished)
        #expect(await reopened.definition().metadata[NamingJournal.key] == nil)
    }

    @Test func userWhereRenameSkipsCommentsAndLiterals() {
        let sql = "a > 1 -- a 'x\n/* [a] ' */ AND [A] = 'a' AND a2 < a"
        #expect(DbLibText.renamingIdentifier(in: sql, from: "a", to: "b") == "b > 1 -- a 'x\n/* [a] ' */ AND [b] = 'a' AND a2 < b")
        #expect(DbLibText.renamingIdentifier(in: "x /* a */ -- a", from: "a", to: "b") == nil)
    }

    @Test func namingPlanFollowsUserWhereTextOrRefusesTheColumn() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        func setWhere(_ sql: String) throws {
            var text = try String(contentsOf: fixture.dbLib, encoding: .windowsCP1252)
            let header = try #require(text.range(of: "[Table1]")), end = try #require(text[header.upperBound...].firstIndex { $0.isNewline })
            text.insert(contentsOf: "\r\nUserWhereText=" + sql, at: end)
            try text.write(to: fixture.dbLib, atomically: true, encoding: .windowsCP1252)
        }
        try setWhere("[Voltage Rating] <> '' AND capacitance > 1 AND Note = 'Capacitance'")
        let session = try await CatalogSession.open(fixture.catalog)
        let plan = try await session.namingPlan(dbLib: fixture.dbLib)
        _ = try await session.applyNaming(plan)
        let sql = try #require(try DbLibReader.read(fixture.dbLib).tables.first?.value("userwheretext"))
        #expect(sql == "[Voltage Rating, V] <> '' AND [Capacitance, F] > 1 AND Note = 'Capacitance'")
        // Non-ASCII SQL cannot be spliced: the column is refused with the reason, the rest still converts.
        let other = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: other.root) }
        var text = try String(contentsOf: other.dbLib, encoding: .windowsCP1252)
        let header = try #require(text.range(of: "[Table1]")), end = try #require(text[header.upperBound...].firstIndex { $0.isNewline })
        text.insert(contentsOf: "\r\nUserWhereText=Capacitance > 1 AND Note = 'é'", at: end)
        try text.write(to: other.dbLib, atomically: true, encoding: .windowsCP1252)
        let refused = try await CatalogSession.open(other.catalog).namingPlan(dbLib: other.dbLib)
        #expect(refused.refused.contains { $0.from == "Capacitance" && $0.reason.contains("UserWhereText") })
        #expect(refused.columns.contains { $0.from == "Voltage Rating" })
    }

    @Test func namingPlanNeverTouchesTheKeyColumn() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let text = try String(contentsOf: fixture.dbLib, encoding: .windowsCP1252)
        let keyed = text.replacingOccurrences(of: "FieldNameOnly=Resistance|FieldType=1", with: "FieldNameOnly=Resistance|FieldType=0")
        #expect(keyed != text)
        try keyed.write(to: fixture.dbLib, atomically: true, encoding: .windowsCP1252)
        let plan = try await CatalogSession.open(fixture.catalog).namingPlan(dbLib: fixture.dbLib)
        #expect(!plan.columns.contains { $0.from == "Resistance" } && plan.columns.contains { $0.from == "Power" })
        #expect(plan.refused.contains { $0.from == "Resistance" && $0.reason.contains("key field") })
    }

    @Test func namingPlanMatchesTheFieldMapCaseInsensitively() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let text = try String(contentsOf: fixture.dbLib, encoding: .windowsCP1252).replacingOccurrences(of: "FieldNameOnly=Capacitance|", with: "FieldNameOnly=CAPACITANCE|")
        try text.write(to: fixture.dbLib, atomically: true, encoding: .windowsCP1252)
        let plan = try await CatalogSession.open(fixture.catalog).namingPlan(dbLib: fixture.dbLib)
        let column = try #require(plan.columns.first { $0.from == "Capacitance" })
        #expect(column.mappings.count == 1 && !column.addsMapping)
    }

    @Test func namingApplyConvertsRowsAddedSinceTheReview() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        let plan = try await session.namingPlan(dbLib: fixture.dbLib)
        try await session.apply([.add(schema: "dbo", table: "Capacitors", cells: [.text("C9"), .text("2.2uF"), nil, nil, nil, nil, nil].map { $0 ?? .null }),
                                 .add(schema: "dbo", table: "Capacitors", cells: [.text("C10"), .text("junk!"), .null, .null, .null, .null, .null])])
        let report = try await session.applyNaming(plan)
        #expect(report.unreviewed == 2)
        #expect(report.skipped.contains { $0.old == "junk!" && $0.reason.contains("added since the review") })
        let converted = try await fixture.cells(await CatalogSession.open(fixture.catalog), "Capacitors")["Capacitance, F"] ?? []
        #expect(converted.count == 5 && converted[3] != "2.2uF" && converted[4] == "junk!")
    }

    @Test func namingApplyFailingAfterTheDatabaseStepThrowsPartiallyApplied() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        await session.setMetadataCheckpoint { if $0 == "naming dblib" { throw DbLibCrash() } }
        let plan = try await session.namingPlan(dbLib: fixture.dbLib)
        await #expect(throws: NamingPartiallyApplied.self) { try await session.applyNaming(plan) }
    }

    @Test func namingApplyCutAfterTheDatabaseStepRollsBack() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        let original = try await fixture.cells(session, "Capacitors")
        await session.setMetadataCheckpoint { if $0 == "naming dblib" { throw DbLibCrash() } }
        await #expect(throws: (any Error).self) { try await session.applyNaming(try await session.namingPlan(dbLib: fixture.dbLib)) }
        let reopened = try await CatalogSession.open(fixture.catalog)
        #expect(try await reopened.rollBackNaming(dbLib: fixture.dbLib) == .rolledBack)
        #expect(try await fixture.cells(reopened, "Capacitors") == original)
        try DbLibReader.validate(try DbLibReader.read(fixture.dbLib), catalog: await CatalogSession.open(fixture.catalog).definition())
        #expect(await reopened.definition().metadata[NamingJournal.key] == nil)
    }

    @Test func namingApplyOnASwiftiumSQLiteAloneMovesItsEmbeddedMapping() async throws {
        let fixture = try NamingFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = try await CatalogSession.open(fixture.catalog)
        let report = try await session.applyNaming(try await session.namingPlan())
        #expect(report.renamed.count == 4 && report.skipped.isEmpty)
        let embedded = try DbLibReader.embeddedDefinition(await CatalogSession.open(fixture.catalog).definition().dblib)
        #expect(embedded.mappings.first { $0.value("fieldnameonly") == "Resistance, R" }?.value("parametername") == "Resistance")
    }

    @Test func namingApplySQLServerBatchSkipsChangedRowsAndRenamesInOneTransaction() throws {
        let update = SQLChange.update(schema: "dbo", table: "Parts", set: [SQLAssignment("Cap", .text("10µ"))], where: .equals(column: "Cap", values: [.text("10uF")]))
        let text = try SQLQuery.migrate([update], renames: [("dbo", "Parts", "Cap", "Capacitance, F")]).description
        #expect(text.hasPrefix("SET NOCOUNT ON; SET XACT_ABORT ON; DECLARE @done TABLE ([change] INT); BEGIN TRAN;"))
        #expect(text.contains("IF @@ROWCOUNT = 1 INSERT INTO @done VALUES (0);"))
        #expect(text.contains("EXEC sp_rename N'[dbo].[Parts].[Cap]', N'Capacitance, F', N'COLUMN';"))
        #expect(text.hasSuffix(" COMMIT; SELECT [change] FROM @done ORDER BY [change]"))
        #expect(throws: (any Error).self) { try SQLQuery.migrate([.delete(schema: "dbo", table: "Parts", where: .equals(column: "Cap", values: [.text("x")]))], renames: []) }
    }
}
