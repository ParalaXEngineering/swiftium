#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport

private final class CatalogCLIMarker {}
@Test func catalogCLIPrintsJSONAndRefusesInvalidCatalog() throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func run(_ verb: String, _ options: [String] = []) throws -> (Int32, Any?) {
        let p = try TestProcess.run(Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            [verb, url.path, "--json"] + options)
        let bytes = Data(p.out.utf8)
        return (p.status, try? JSONSerialization.jsonObject(with: bytes))
    }
    let tables = try run("catalog-tables")
    #expect(tables.0 == 0)
    #expect((tables.1 as? [String: Any])?["counts"] as? [Int] == [3])
    let references = try #require((tables.1 as? [String: Any])?["references"] as? [[String: Any]])
    #expect(references.map { $0["item"] as? String } == ["missing", "S", "FP", "ALT"] && references[1]["count"] as? Int == 2 && (references[1]["records"] as? [Any])?.count == 2)
    let search = try run("catalog-search", ["--query", "CAF", "--mode", "unicodeFolded"])
    #expect(search.0 == 0)
    #expect(((search.1 as? [String: Any])?["rows"] as? [Any])?.count == 1)
    #expect((search.1 as? [String: Any])?["total"] as? Int == 1)
    let sorted = try run("catalog-search", ["--sort", "Stock", "--offset", "1", "--limit", "1"])
    let sortedPage = try #require(sorted.1 as? [String: Any])
    #expect(sortedPage["total"] as? Int == 3)
    #expect(sortedPage["nextOffset"] as? Int == 2)
    let sortedRow = try #require((sortedPage["rows"] as? [[String: Any]])?.first?["record"] as? [String: Any])
    #expect((sortedRow["key"] as? [String: Any])?["row"] as? Int == 15)
    let roles = try #require((sortedPage["roles"] as? [String: [[String: Any]]])?["dbo.Parts"])
    #expect(roles.map { $0["role"] as? String } == ["manufacturerPartNumber", "value"])
    #expect(sortedPage["resolutions"] == nil)
    let resolved = try run("catalog-search", ["--limit", "1", "--root", url.deletingLastPathComponent().path])
    let statuses = try #require((resolved.1 as? [String: Any])?["resolutions"] as? [[[String: Any]]])
    #expect(statuses.count == 1)
    #expect(statuses[0].map { $0["status"] as? String } == ["missing", "missing", "missing"])
    #expect(statuses[0].map { $0["item"] as? String } == ["S", "FP", "ALT"])
    let options = ["--schema", "dbo", "--table", "Parts", "--row", "7"]
    let inspect = try run("catalog-inspect", options)
    #expect(inspect.0 == 0)
    #expect(((inspect.1 as? [String: Any])?["references"] as? [Any])?.count == 3)
    let resolve = try run("catalog-resolve", options + ["--root", url.deletingLastPathComponent().path])
    #expect(resolve.0 == 0)
    #expect((resolve.1 as? [Any])?.count == 3)
    #expect(try run("catalog-resolve", options).0 != 0)
    #expect(try run("catalog-inspect", ["--schema", "dbo", "--table", "Parts", "--row", "999"]).0 != 0)
    try CatalogFixture.execute(url, sql: "CREATE VIEW refused AS SELECT 1;")
    #expect(try run("catalog-tables").0 != 0)
}
@Test func libraryCLIFramesTheWholeSymbol() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    func props(_ text: String) -> [UInt8] {
        let payload = Array(text.utf8) + [0]
        return (0..<4).map { UInt8(truncatingIfNeeded: payload.count >> (8 * $0)) } + payload
    }
    let file = root.appending(path: "framing.SchLib")
    try Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=S|")),
        ("S/Data", props("|RECORD=1|LIBREFERENCE=S|PARTCOUNT=2|DISPLAYMODECOUNT=1|") + props("|RECORD=13|OWNERINDEX=0|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=10|") + props("|RECORD=13|OWNERINDEX=0|LOCATION.X=100|LOCATION.Y=0|CORNER.X=110|CORNER.Y=10|")),
    ]).bytes).write(to: file)
    let p = try TestProcess.run(Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["render", file.path, "--item", "S", "--backend", "cg", "--output", root.appending(path: "frame.png").path, "--json"])
    let bytes = Data(p.out.utf8)
    #expect(p.status == 0)
    let report = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let bounds = try #require(report["sceneBounds"] as? [String: Double])
    let center = try #require(report["center"] as? [String: Double])
    #expect(center["x"] == (try #require(bounds["minX"]) + #require(bounds["maxX"])) / 2)
    #expect(try #require(bounds["maxX"]) > 10_000_000)
}
@Test func catalogCLITextDistinguishesNullEmptyAndLiteralNull() throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Value='NULL',Unmapped='',SymbolPath='sub/library.SchLib' WHERE __swiftium_id=7;")
    func run(_ row: String) throws -> String {
        let p = try TestProcess.run(Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["catalog-inspect", url.path, "--schema", "dbo", "--table", "Parts", "--row", row])
        let bytes = Data(p.out.utf8)
        #expect(p.status == 0)
        return String(decoding: bytes, as: UTF8.self)
    }
    let text = try run("7")
    #expect(text.contains("Value: \"NULL\"\n"))
    #expect(text.contains("Unmapped: \"\"\n"))
    #expect(text.contains("SymbolPath: \"sub/library.SchLib\"\n"))
    #expect(try run("11").contains("Stock: NULL\n"))
}

@Test func catalogScriptEditsUndoRedoAndReopensWithJSONChanges() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appending(path: "commands.json")
    let actions: [[String: Any]] = [
        ["action": "duplicate", "schema": "dbo", "table": "Parts", "row": 7],
        ["action": "undo"], ["action": "redo"],
        ["action": "association", "schema": "dbo", "table": "Parts", "row": 7, "kind": "symbol", "index": 0,
         "path": ["text": ["_0": "other.SchLib"]], "item": ["null": [:]]]
    ]
    try JSONSerialization.data(withJSONObject: actions).write(to: script)
    let process = try TestProcess.run(Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["catalog-script", url.path, "--script", script.path, "--json"])
    let data = Data(process.out.utf8)
    #expect(process.status == 0)
    let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let transactions = try #require(result["transactions"] as? [[String: Any]])
    #expect(transactions.count == 4)
    #expect((transactions[0]["changes"] as? [String: Any])?["added"] is [Any])
    let state = try #require(result["state"] as? [String: Any])
    #expect(state["dirty"] as? Bool == false)
    #expect((state["summary"] as? [String: Any])?["counts"] as? [Int] == [4])
    #expect((result["memory"] as? [Any])?.isEmpty == false)
}

@Test func catalogScriptCanTargetAddedKeysAndReportsUndoChanges() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appending(path: "bound.json")
    let actions: [[String: Any]] = [
        ["action": "duplicate", "schema": "dbo", "table": "Parts", "row": 7, "bind": "new"],
        ["action": "association", "target": "new", "kind": "symbol", "index": 0,
         "path": ["text": ["_0": "new.SchLib"]], "item": ["text": ["_0": "New"]]],
        ["action": "delete", "target": "new"], ["action": "undo"], ["action": "undo"], ["action": "undo"]
    ]
    try JSONSerialization.data(withJSONObject: actions).write(to: script)
    let process = try TestProcess.run(Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["catalog-script", url.path, "--script", script.path, "--json"])
    let bytes = Data(process.out.utf8)
    #expect(process.status == 0)
    let result = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let transactions = try #require(result["transactions"] as? [[String: Any]])
    #expect(transactions.count == 6)
    let added = try #require((transactions[0]["changes"] as? [String: Any])?["added"] as? [[String: Any]])
    let removed = try #require((transactions[5]["changes"] as? [String: Any])?["removed"] as? [[String: Any]])
    #expect((added.first?["catalogKey"] as? [String: Any])?["row"] as? Int == (removed.first?["catalogKey"] as? [String: Any])?["row"] as? Int)
}

/// The step JSON with no save step: add, edit by key, delete, undo, redo and add-column each commit; a reopen reads them.
@Test func catalogScriptCommitsAddEditDeleteUndoRedoAndAddColumnWithoutASave() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let tool = Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    func cells(_ value: String) -> [[String: Any]] {
        [["null": [:]], ["text": ["_0": value]]] + Array(repeating: ["text": ["_0": ""]], count: 6) + [["integer": ["_0": 0]], ["null": [:]]]
    }
    let script = root.appending(path: "steps.json")
    try JSONSerialization.data(withJSONObject: [
        ["action": "add", "schema": "dbo", "table": "Parts", "cells": cells("added"), "bind": "a"],
        ["action": "edit", "target": "a", "cells": cells("edited")],
        ["action": "delete", "schema": "dbo", "table": "Parts", "row": 15], ["action": "undo"], ["action": "redo"],
        ["action": "add-column", "schema": "dbo", "table": "Parts", "name": "Notes"],
    ] as [[String: Any]]).write(to: script)
    let process = try TestProcess.run(tool, ["catalog-script", url.path, "--script", script.path, "--json"])
    #expect(process.status == 0)
    let result = try #require(JSONSerialization.jsonObject(with: Data(process.out.utf8)) as? [String: Any])
    let transactions = try #require(result["transactions"] as? [[String: Any]])
    func rows(_ index: Int, _ kind: String) -> [Int] { ((transactions[index]["changes"] as? [String: Any])?[kind] as? [[String: Any]] ?? []).compactMap { ($0["catalogKey"] as? [String: Any])?["row"] as? Int } }
    let added = try #require(rows(0, "added").first)
    #expect(transactions.count == 6 && added > 15 && rows(1, "changed") == [added] && rows(2, "removed") == [15] && rows(3, "added") == [15] && rows(4, "removed") == [15])
    let state = try #require(result["state"] as? [String: Any])
    #expect(state["undoCount"] as? Int == 0 && state["redoCount"] as? Int == 0)
    let inspect = try TestProcess.run(tool, ["catalog-inspect", url.path, "--schema", "dbo", "--table", "Parts", "--row", String(added)])
    #expect(inspect.status == 0 && inspect.out.contains("\"edited\""))
    let tables = try TestProcess.run(tool, ["catalog-tables", url.path, "--json"])
    let summary = try #require(JSONSerialization.jsonObject(with: Data(tables.out.utf8)) as? [String: Any])
    #expect(summary["counts"] as? [Int] == [3] && ((summary["tables"] as? [[String: Any]])?.first?["columns"] as? [[String: Any]])?.last?["name"] as? String == "Notes")
    // There is no save step any more.
    try JSONSerialization.data(withJSONObject: [["action": "save"]]).write(to: script)
    #expect(try TestProcess.run(tool, ["catalog-script", url.path, "--script", script.path, "--json"]).status != 0)
    // A step carrying the row as its author read it refuses when the row changed since.
    try JSONSerialization.data(withJSONObject: [["action": "delete", "schema": "dbo", "table": "Parts", "row": 7, "prior": [["null": [:]]]]] as [[String: Any]]).write(to: script)
    let stale = try TestProcess.run(tool, ["catalog-script", url.path, "--script", script.path, "--json"])
    #expect(stale.status != 0 && (stale.out + stale.err).contains("changed since the script was written"))
}

@Test func catalogScriptAddsAColumnAndAlterSQLPrintsTheServerStatement() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let tool = Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    let script = root.appending(path: "column.json")
    try JSONSerialization.data(withJSONObject: [
        ["action": "add-column", "schema": "dbo", "table": "Parts", "name": "Lifecycle"],
        ["action": "add-column", "schema": "dbo", "table": "Parts", "name": "LIFECYCLE"],
    ] as [[String: Any]]).write(to: script)
    let refused = try TestProcess.run(tool, ["catalog-script", url.path, "--script", script.path, "--json"])
    #expect(refused.status != 0)
    let tables = try TestProcess.run(tool, ["catalog-tables", url.path, "--json"])
    let summary = try #require(JSONSerialization.jsonObject(with: Data(tables.out.utf8)) as? [String: Any])
    let columns = try #require(((summary["tables"] as? [[String: Any]])?.first?["columns"] as? [[String: Any]]))
    #expect(columns.last?["name"] as? String == "Lifecycle" && columns.count == 11)
    let sql = try TestProcess.run(tool, ["catalog-alter-sql", "--schema", "dbo", "--table", "Parts"])
    #expect(sql.status == 0)
    #expect(sql.out == "ALTER TABLE [dbo].[Parts] ADD [Lifecycle] NVARCHAR(32) NULL, [Lifecycle Checked] DATE NULL;\n")
    let named = try TestProcess.run(tool, ["catalog-alter-sql", "--schema", "dbo", "--table", "Parts", "--column", "Status]", "--column", "Lifecycle", "--json"])
    #expect(named.out.contains(#"[Status]]] NVARCHAR(255) NULL, [Lifecycle] NVARCHAR(32) NULL;"#))
}
/// DF-924: `--key` finds the row by its mapped key column (the way a live DbLib is addressed); none or several matches fail.
@Test func catalogInspectFindsARowByItsKey() throws {
    let url = try CatalogFixture.make(extraRows: 2), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let tool = Bundle(for: CatalogCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    func inspect(_ key: String) throws -> (status: Int32, out: String) {
        let p = try TestProcess.run(tool, ["catalog-inspect", url.path, "--schema", "dbo", "--table", "Parts", "--key", key, "--json"])
        return (p.status, p.out)
    }
    let found = try inspect("PART-16")
    #expect(found.status == 0 && found.out.contains("PART-16"))
    #expect(try inspect("NOPE").status != 0)
    #expect(try inspect("DUP").status != 0)
}
#endif
