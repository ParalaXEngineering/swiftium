#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport

private final class DbLibEditCLIMarker {}
@Test func dbLibEditCLIAppliesEditsInOrderRefusesAndNeverPrintsTheConnectionString() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "dblib-edit-cli-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let text = """
        [OutputDatabaseLinkFile]\r
        Version=1.1\r
        [DatabaseLinks]\r
        ConnectionString=Provider=SQLOLEDB;Password=x;Data Source=fixture.invalid;User ID=fixture-user\r
        [Table1]\r
        UserWhere=1\r
        UserWhereText=Code <> 'Password=secret'\r
        TableName=Parts\r
        [FieldMap1]\r
        Options=FieldName=Parts.MPN|TableNameOnly=Parts|FieldNameOnly=MPN|FieldType=0|ParameterName=MPN\r
        [FieldMap2]\r
        Options=FieldName=Parts.Note|TableNameOnly=Parts|FieldNameOnly=Note|FieldType=1|ParameterName=Note\r
        [FieldMap3]\r
        Options=FieldName=Parts.Symbol|TableNameOnly=Parts|FieldNameOnly=Symbol|FieldType=1|ParameterName=[Library Ref]\r

        """
    let source = folder.appending(path: "Parts.DbLib"), output = folder.appending(path: "Out.DbLib")
    try Data(text.utf8).write(to: source)
    func run(_ args: [String]) throws -> TestProcess.Result {
        let p = try TestProcess.run(Bundle(for: DbLibEditCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), ["dblib-edit", source.path] + args)
        for secret in ["Password", "secret", "fixture-user", "fixture.invalid", "ConnectionString", "SQLOLEDB"] { #expect(!p.out.contains(secret) && !p.err.contains(secret)) }
        return p
    }
    let refused = try run(["--rename-parameter", "fieldmap2=Remark", "--rename-parameter", "fieldmap3=Symbol", "--json"])
    #expect(refused.status != 0 && refused.err.contains("reserved"))
    #expect(try Data(contentsOf: source) == Data(text.utf8))
    let exported = try run(["--visible", "fieldmap2=true", "--output", output.path])
    #expect(exported.status == 0 && exported.out.contains("visibleonadd"))
    #expect(try Data(contentsOf: output) == Data(text.replacingOccurrences(of: "ParameterName=Note", with: "ParameterName=Note|VisibleOnAdd=True").utf8))
    #expect(try Data(contentsOf: source) == Data(text.utf8))
    let edited = try run(["--rename-parameter", "fieldmap2=Remark", "--enable", "table1=false", "--key", "table1=fieldmap2", "--json"])
    #expect(edited.status == 0)
    let json = try #require(try JSONSerialization.jsonObject(with: Data(edited.out.utf8)) as? [String: Any])
    let changes = try #require(json["changes"] as? [[String: Any]])
    #expect(changes.map { "\($0["section"]!).\($0["key"]!)=\($0["new"]!)" } == ["fieldmap2.parametername=Remark", "table1.enabled=False", "fieldmap2.fieldtype=0", "fieldmap1.fieldtype=1"])
    #expect(json["definition"] is [String: Any])
    let expected = text.replacingOccurrences(of: "ParameterName=Note", with: "ParameterName=Remark")
        .replacingOccurrences(of: "TableName=Parts\r\n", with: "TableName=Parts\r\nEnabled=False\r\n")
        .replacingOccurrences(of: "MPN|FieldType=0", with: "MPN|FieldType=1").replacingOccurrences(of: "Note|FieldType=1", with: "Note|FieldType=0")
    #expect(try Data(contentsOf: source) == Data(expected.utf8))
}

/// `--remap-field`, `--add-field-map`, `--remove-field-map`, and `--catalog`: the bound transaction, its refusals and the repair alone.
@Test func dbLibEditCLIEditsFieldMapsAndABoundSnapshotTogether() throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: source)
    func run(_ args: [String]) throws -> TestProcess.Result {
        let p = try TestProcess.run(Bundle(for: DbLibEditCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), ["dblib-edit", source.path] + args)
        for secret in ["fixture-secret", "fixture-user", "ConnectionString"] { #expect(!p.out.contains(secret) && !p.err.contains(secret)) }
        return p
    }
    func mapping() throws -> String { String(decoding: try CatalogFixture.metadata("dblib", of: catalog), as: UTF8.self) }
    // Refused: both --catalog and --output; a field the snapshot lacks; the key; nothing written.
    #expect(try run(["--visible", "fieldmap2=true", "--catalog", catalog.path, "--output", root.appending(path: "x.DbLib").path]).status != 0)
    #expect(try run(["--remap-field", "fieldmap2=NoSuchColumn", "--catalog", catalog.path]).err.contains("absent from the SQLite table"))
    #expect(try run(["--remove-field-map", "fieldmap1", "--catalog", catalog.path]).err.contains("key field"))
    #expect(try Data(contentsOf: source) == original)
    // Applied in order as one transaction: both files, one matching mapping.
    let edited = try run(["--remap-field", "fieldmap2=Stock", "--add-field-map", "table1=Unmapped=Remark", "--remove-field-map", "fieldmap8", "--catalog", catalog.path, "--json"])
    #expect(edited.status == 0, "\(edited.err)")
    let json = try #require(try JSONSerialization.jsonObject(with: Data(edited.out.utf8)) as? [String: Any])
    #expect((json["changes"] as? [[String: Any]])?.contains { $0["key"] as? String == "fieldname" && $0["new"] as? String == "Parts.Stock" } == true)
    let text = String(decoding: try Data(contentsOf: source), as: UTF8.self)
    #expect(text.contains("FieldName=Parts.Stock|TableNameOnly=Parts|FieldNameOnly=Stock") && text.contains("[FieldMap8]\r\nOptions=FieldName=Parts.Unmapped|TableNameOnly=Parts|FieldNameOnly=Unmapped|FieldType=1|ParameterName=Remark|AddMode=0|RemoveMode=0|UpdateMode=0\r\n") && !text.contains("Parts.Alternate|"))
    let snapshot = try mapping()
    #expect(snapshot.contains("FieldNameOnly=Unmapped") && snapshot.contains("Parts.Stock") && !snapshot.contains("Parts.Alternate|") && !snapshot.contains("fixture-secret"))
    #expect(try run(["--catalog", catalog.path]).status == 0)
    // Without --catalog the file moves alone: the bound command then refuses, and says the two differ.
    #expect(try run(["--rename-parameter", "fieldmap2=Rating"]).status == 0)
    let differs = try run(["--catalog", catalog.path])
    #expect(differs.status != 0 && differs.err.contains("differ from the SQLite snapshot"))
    // A crash between the steps: --catalog alone repairs it and says so.
    let marker = try mapping().replacingOccurrences(of: "'", with: "''")
    try CatalogFixture.execute(catalog, sql: "INSERT INTO __swiftium_metadata VALUES ('dblib_previous','\(marker.replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Rating"))');")
    let repaired = try run(["--catalog", catalog.path, "--json"])
    #expect(repaired.status == 0, "\(repaired.err)")
    #expect((try JSONSerialization.jsonObject(with: Data(repaired.out.utf8)) as? [String: Any])?["repair"] as? String == "rolledBack")
    #expect(try run(["--catalog", catalog.path]).status == 0)
}
#endif
