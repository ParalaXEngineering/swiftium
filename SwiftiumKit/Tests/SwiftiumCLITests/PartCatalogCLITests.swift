import Foundation
import SwiftiumTestSupport
import Testing
private final class PartCLIMarker {}

@Test func placePartCLIUsesSharedLibraryAndOfflineCatalogSearch() throws {
    let catalog = try CatalogFixture.make(extraRows: 225), folder = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = folder.appending(path: "Library.SchLib")
    try LibraryFixture.schematic(unknown: false).write(to: library)
    let source = try CatalogFixture.makeDbLib(for: catalog)
    func run(_ arguments: [String], warning: String? = nil) throws -> [[String: Any]] {
        let process = try TestProcess.run(Bundle(for: PartCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            arguments + ["--json"])
        let data = Data(process.out.utf8)
        let diagnosis = process.err
        #expect(!diagnosis.contains("Settings"))
        #expect(process.status == 0)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!(text + diagnosis).contains("fixture-secret") && !(text + diagnosis).contains("ConnectionString"))
        if let warning { #expect(diagnosis.contains(warning)) } else { #expect(diagnosis.isEmpty) }
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }
    let symbols = try run(["part-search", library.path, "--query", "SYMBOL"])
    #expect(symbols.count == 1 && symbols[0]["name"] as? String == "Symbol")
    #expect(symbols[0]["library"] as? String == "Library.SchLib")
    #expect(try run(["part-search", library.path, "--query", "--filter"]).isEmpty)
    let all = try run(["part-search", source.path, "--catalog", catalog.path])
    #expect(all.count == 200)
    let folded = try run(["part-search", source.path, "--catalog", catalog.path, "--query", "CAF"])
    #expect(folded.count == 1 && folded[0]["name"] as? String == "DUP")
    // A broken optional geometry folder must not hide readable catalog rows.
    let withoutGeometry = try run(["part-search", source.path, "--catalog", catalog.path, "--root", library.path, "--query", "CAF"], warning: "Library folder access needs relinking")
    #expect(withoutGeometry.count == 1 && withoutGeometry[0]["name"] as? String == "DUP")
}

@Test func partSearchDbLibWithoutCatalogExplainsTheCLIOption() throws {
    let process = try TestProcess.run(Bundle(for: PartCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["part-search", "Missing.DbLib", "--json"])
    let data = Data(process.out.utf8)
    let diagnosis = process.err
    #expect(process.status != 0)
    #expect(diagnosis.contains("part-search on DbLib requires an offline --catalog"))
    #expect(!(String(decoding: data, as: UTF8.self) + diagnosis).contains("Settings"))
}

@Test func partSearchQueryCLIUsesOneTableFiltersGroupsAndNaturalSort() throws {
    let catalog = try CatalogFixture.makePartQuery(directory: Corpus.package.appending(path: ".build/n3-cli/" + UUID().uuidString))
    let folder = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try CatalogFixture.makeDbLib(for: catalog)
    let executable = Bundle(for: PartCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    let base = ["part-search", source.path, "--catalog", catalog.path]
    func run(_ options: [String]) throws -> [String: Any] {
        let process = try TestProcess.run(executable, base + options + ["--json"])
        #expect(process.status == 0 && process.err.isEmpty)
        #expect(!process.out.contains("fixture-secret") && !process.out.contains("ConnectionString"))
        return try #require(JSONSerialization.jsonObject(with: Data(process.out.utf8)) as? [String: Any])
    }
    let filtered = try run(["--table", "Parts", "--filter", "Stock>=16V", "--filter", "Stock<=25", "--filter", "Unmapped=resistor,capacitor", "--group", "Unmapped,Stock", "--sort", "Value:desc"])
    #expect(filtered["total"] as? Int == 4)
    let tree = try #require(filtered["tree"] as? [String: Any]), groups = try #require(tree["groups"] as? [[String: Any]])
    #expect(groups.count == 2)
    let sorted = try run(["--table", "Parts", "--filter", "Unmapped=resistor", "--sort", "Value:desc"])
    let flat = try #require(sorted["tree"] as? [String: Any]), rows = try #require(flat["rows"] as? [[String: Any]])
    // Database collation order of Value ("4K7", "2k", "10k"), not natural order (owner Q7).
    #expect(rows.map { $0["key"] as? String } == ["Z", "DUP", "DUP"])
    #expect((rows[1]["refusal"] as? String)?.contains("used by 2 rows") == true)
    let keyless = try run(["--table", "BOM_CON"])
    let keylessTree = try #require(keyless["tree"] as? [String: Any]), keylessRows = try #require(keylessTree["rows"] as? [[String: Any]])
    #expect((keylessRows.first?["refusal"] as? String)?.contains("Table BOM_CON has no key field in SQL.DbLib.") == true)
    let unknown = try TestProcess.run(executable, base + ["--table", "missing", "--json"])
    #expect(unknown.status != 0 && unknown.err.contains("Select one category"))
    let invalid = try TestProcess.run(executable, base + ["--table", "Parts", "--filter", "Stock>=bad", "--json"])
    #expect(invalid.status != 0 && invalid.err.contains("Invalid engineering filter"))
}
