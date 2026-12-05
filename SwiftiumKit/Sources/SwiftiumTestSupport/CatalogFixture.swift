import Foundation
import SwiftiumSQLite

/// Only generated data; no external catalog, credentials or library corpus required.
public enum CatalogFixture {
    public static let catalogID = "16a060c9-5934-4e1e-8b94-92debd2f7443"
    public static func make(autoIncrement: Bool = true, extraRows: Int = 0, directory: URL? = nil, dateColumn: Bool = false) throws -> URL {
        let root = directory ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "catalog.sqlite")
        let names = ["MPN", "Value", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate", "Stock", "Unmapped"]
        let columns: [[String: Any]] = names.enumerated().map { index, name in
            if name == "Stock" { return ["name": name, "ordinal": index + 1, "type": "int", "max_length": 4, "nullable": true, "collation": NSNull(), "codepage": NSNull()] }
            var column: [String: Any] = ["name": name, "ordinal": index + 1, "type": "varchar", "max_length": 255, "nullable": true, "collation": "SQL_Latin1_General_CP1_CI_AI", "codepage": 1252]
            if dateColumn, name == "Unmapped" { column["sourceType"] = "date" }
            return column
        }
        var sections: [[String: Any]] = [
            ["name": "OutputDatabaseLinkFile", "options": [["Version", "1.1"]]],
            ["name": "DatabaseLinks", "options": [["AddMode", "3"], ["RemoveMode", "1"], ["UpdateMode", "2"]]],
            ["name": "Table1", "options": [["TableName", "Parts"], ["SchemaName", "dbo"], ["Enabled", "True"]]],
        ]
        for (index, pair) in [("MPN", "MPN"), ("Value", "Value"), ("SymbolPath", "[Library Path]"), ("Symbol", "[Library Ref]"), ("FootprintPath", "[Footprint Path 1]"), ("Footprint", "[Footprint Ref 1]"), ("AlternatePath", "[Footprint Path 2]"), ("Alternate", "[Footprint Ref 2]")].enumerated() {
            sections.append(["name": "FieldMap\(index + 1)", "options": [["Options", "FieldName=Parts.\(pair.0)|TableNameOnly=Parts|FieldNameOnly=\(pair.0)|FieldType=\(index == 0 ? 0 : 1)|ParameterName=\(pair.1)|Unknown=retained=x|"]]])
        }
        let metadata: [String: Any] = ["format": 1, "catalog_id": catalogID, "captured_utc": "2026-10-17T00:00:00Z", "database": "Fixture", "database_collation": "SQL_Latin1_General_CP1_CI_AI", "server_version": "fixture", "consistency": "fixture", "source_sha256": String(repeating: "a", count: 64), "library_root": ".", "tables": [["schema": "dbo", "name": "Parts", "columns": columns]], "dblib": ["encoding": "windows-1252", "retained_sha256": String(repeating: "b", count: 64), "text": "[OutputDatabaseLinkFile]\nVersion=1.1\n", "sections": sections, "removed_sections": []]]
        try execute(url, sql: "CREATE TABLE __swiftium_metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL); CREATE TABLE Parts(__swiftium_id INTEGER PRIMARY KEY \(autoIncrement ? "AUTOINCREMENT" : "")," + names.map { "\"\($0)\" \($0 == "Stock" ? "INTEGER" : "TEXT")" }.joined(separator: ",") + ") STRICT;")
        for key in metadata.keys.sorted() {
            let bytes = try JSONSerialization.data(withJSONObject: metadata[key]!, options: [.fragmentsAllowed, .sortedKeys])
            try execute(url, sql: "INSERT INTO __swiftium_metadata VALUES ('\(key)','\(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "'", with: "''"))');")
        }
        try execute(url, sql: "INSERT INTO Parts VALUES (7,'DUP','Café','part.SchLib','S','part.PcbLib','FP','part.PcbLib','ALT',4,''),(11,'DUP','second','part.SchLib','S','part.PcbLib','FP','part.PcbLib','ALT',NULL,'001'),(15,NULL,'','missing.SchLib','missing','','','','',0,NULL);")
        if extraRows > 0 {
            try execute(url, sql: "WITH RECURSIVE counter(n) AS (VALUES(16) UNION ALL SELECT n+1 FROM counter WHERE n<\(extraRows + 15)) INSERT INTO Parts SELECT n,'PART-'||n,'generated','','','','','','',n,'' FROM counter;")
        }
        return url
    }
    public static func execute(_ url: URL, sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { throw Failure.sqlite }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.sqlite }
    }
    /// A snapshot metadata value as stored.
    public static func metadata(_ key: String, of catalog: URL) throws -> Data {
        var db: OpaquePointer?
        guard sqlite3_open_v2(catalog.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw Failure.sqlite }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM __swiftium_metadata WHERE key='\(key)'", -1, &statement, nil) == SQLITE_OK, let statement else { throw Failure.sqlite }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else { throw Failure.sqlite }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }
    /// Builds a credential-bearing synthetic DbLib matching this fixture's embedded mapping metadata.
    public static func makeDbLib(for catalog: URL, name: String = "SQL.DbLib", provider: String = "fixture") throws -> URL {
        let data = try metadata("dblib", of: catalog)
        guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any], let sections = metadata["sections"] as? [[String: Any]] else { throw Failure.sqlite }
        var text = "; Synthetic Café DbLib\r\n"
        for section in sections {
            guard let name = section["name"] as? String, let options = section["options"] as? [[String]] else { throw Failure.sqlite }
            text += "[\(name)]\r\n"
            if name == "DatabaseLinks" { text += "ConnectionString=Provider=\(provider);Data Source=fixture.invalid;User ID=fixture-user;Password=fixture-secret;\r\n" }
            text += options.map { $0.joined(separator: "=") + "\r\n" }.joined()
        }
        let url = catalog.deletingLastPathComponent().appending(path: name)
        guard let encoded = text.data(using: .windowsCP1252) else { throw Failure.sqlite }
        try encoded.write(to: url)
        return url
    }
    /// Query fixture: mapped description, engineering values, duplicate/empty keys and a keyless table.
    public static func makePartQuery(extraRows: Int = 0, directory: URL? = nil) throws -> URL {
        let url = try make(extraRows: extraRows, directory: directory)
        try execute(url, sql: """
        UPDATE Parts SET Value='10k', Stock=16, Unmapped='resistor' WHERE __swiftium_id=7;
        UPDATE Parts SET Value='2k', Stock=25, Unmapped='resistor' WHERE __swiftium_id=11;
        UPDATE Parts SET Value='unknown', Stock=NULL, Unmapped=NULL WHERE __swiftium_id=15;
        UPDATE Parts SET Value='10k', Unmapped='resistor' WHERE __swiftium_id>=16;
        INSERT INTO Parts VALUES
          (\(extraRows + 16),'A','100nF','','','','','','',50,'capacitor'),
          (\(extraRows + 17),'B','0.1uF','','','','','','',16,'capacitor'),
          (\(extraRows + 18),'C','16V','','','','','','',16,NULL),
          (\(extraRows + 19),'',NULL,'','','','','','',0,''),
          (\(extraRows + 20),'Z','4K7','','','','','','',25,'resistor');
        CREATE TABLE BOM_CON(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT,
          MPN TEXT, Value TEXT, SymbolPath TEXT, Symbol TEXT, FootprintPath TEXT, Footprint TEXT,
          AlternatePath TEXT, Alternate TEXT, Stock INTEGER, Unmapped TEXT) STRICT;
        INSERT INTO BOM_CON SELECT * FROM Parts WHERE __swiftium_id=7;
        UPDATE __swiftium_metadata SET value=json_insert(value,'$[#]',json_set(json_extract(value,'$[0]'),'$.name','BOM_CON')) WHERE key='tables';
        UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('{"name":"Table2","options":[["TableName","BOM_CON"],["SchemaName","dbo"],["Enabled","True"]]}')) WHERE key='dblib';
        """)
        let options = "FieldName=Parts.Unmapped|TableNameOnly=Parts|FieldNameOnly=Unmapped|FieldType=1|ParameterName=[Description]|"
        let section: [String: Any] = ["name": "FieldMap9", "options": [["Options", options]]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self)
        try execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
        return url
    }
    private enum Failure: Error { case sqlite }
}
