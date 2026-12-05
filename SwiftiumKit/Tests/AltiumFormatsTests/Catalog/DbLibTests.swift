import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

@Test func dbLibReaderPreservesSourceAndExposesOnlySafeMetadata() throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    let original = try Data(contentsOf: source), definition = try DbLibReader.read(source)
    #expect(definition.tables.count == 1 && definition.mappings.count == 8)
    #expect(definition.tables.first?.value("TableName") == "Parts")
    #expect(definition.mappings.first?.value("fieldtype") == "0")
    let json = String(decoding: try JSONEncoder().encode(definition), as: UTF8.self)
    #expect(!json.contains("fixture-secret") && !json.contains("fixture-user") && !json.contains("fixture.invalid") && !json.contains("ConnectionString"))
    try DbLibReader.validate(definition, catalog: ComponentCatalogReader.read(catalog))
    #expect(try Data(contentsOf: source) == original)
}

@Test func dbLibReaderSupportsUTF8BOMAndComparesCustomFiltersWithoutExposingThem() throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    let original = try DbLibReader.read(source)
    let text = try #require(String(data: Data(contentsOf: source), encoding: .windowsCP1252))
    try (Data([0xef, 0xbb, 0xbf]) + Data(text.utf8)).write(to: source)
    #expect(try DbLibReader.read(source) == original)
    let custom = text.replacingOccurrences(of: "[DatabaseLinks]\r\n", with: "[DatabaseLinks]\r\nLibrarySearchPath=\\\\private-fixture-server\\libraries\r\n")
        .replacingOccurrences(of: "[Table1]\r\n", with: "[Table1]\r\nUserWhere=1\r\nUserWhereText=user = 'fixture-filter'\r\n")
    try Data(custom.utf8).write(to: source)
    let definition = try DbLibReader.read(source)
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    let encoded = try encoder.encode(definition), json = String(decoding: encoded, as: UTF8.self)
    #expect(!json.contains("fixture-filter") && !json.contains("userwheretext") && !json.contains("private-fixture-server") && !json.contains("librarysearchpath"))
    #expect(definition.tables.first?.value("userwheretext") == "user = 'fixture-filter'")
    let sectionJSON = String(decoding: try encoder.encode(definition.tables), as: UTF8.self)
    #expect(!sectionJSON.contains("fixture-filter"))
    #expect(throws: (any Error).self) { try DbLibReader.validate(definition, catalog: ComponentCatalogReader.read(catalog)) }
    try Data(custom.replacingOccurrences(of: "fixture-filter", with: "other-filter").utf8).write(to: source)
    let changed = try DbLibReader.read(source)
    let changedJSON = try encoder.encode(changed)
    #expect(changed != definition && changedJSON == encoded)
    try Data(custom.replacingOccurrences(of: "private-fixture-server", with: "other-fixture-server").utf8).write(to: source)
    let differentPath = try DbLibReader.read(source)
    let differentJSON = try encoder.encode(differentPath)
    #expect(differentPath != definition && differentJSON == encoded)
}

@Test func dbLibReaderRefusesChangedKeyReservedMappingAndAmbiguousNewlines() throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    let original = try #require(String(data: Data(contentsOf: source), encoding: .windowsCP1252))
    let model = try ComponentCatalogReader.read(catalog)
    for (prior, next) in [("FieldType=0", "FieldType=1"), ("ParameterName=[Library Ref]", "ParameterName=Other"), ("ParameterName=[Library Ref]", "ParameterName= [Library Ref]"), ("Enabled=True", "Enabled=False"), ("AddMode=3", "AddMode=1")] {
        try #require(original.replacingOccurrences(of: prior, with: next).data(using: .windowsCP1252)).write(to: source)
        let changed = try DbLibReader.read(source)
        #expect(throws: (any Error).self) { try DbLibReader.validate(changed, catalog: model) }
    }
    try #require(original.replacingOccurrences(of: "Parts", with: "Parts\u{000C}X").data(using: .windowsCP1252)).write(to: source)
    #expect(throws: (any Error).self) { try DbLibReader.read(source) }
    try Data("[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\n[Table1]\nTableName=Password=secret\n".utf8).write(to: source)
    #expect(throws: (any Error).self) { try DbLibReader.read(source) }
}
