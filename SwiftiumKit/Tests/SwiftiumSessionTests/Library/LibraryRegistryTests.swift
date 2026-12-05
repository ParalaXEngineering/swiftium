import Foundation
import Testing
@testable import SwiftiumSession
import SwiftiumModel
import SwiftiumTestSupport

/// The configuration as a build before the supplier field mapping decodes it.
private struct OldConfiguration: Decodable {
    struct Location: Decodable { let path: String; let bookmark: Data }
    struct Entry: Decodable {
        let id: UUID
        var kind: RegisteredLibraryKind
        var encryption: LibraryEncryption?
        var pinnedCertificateSHA256: String?
        var pinnedCertificateEndpoint: LibraryCertificateEndpoint?
        var enabled: Bool
        var locations: [LibraryLocationRole: Location]
    }
    let version: Int
    let entries: [Entry]
}

/// `supplierFields` is optional in version 1: an old file loads, a new file keeps every entry and reloads, an old reader loses no entry.
@Test func libraryRegistrySupplierFieldsAreCompatibleBothWays() async throws {
    let first = try CatalogFixture.make(), second = try CatalogFixture.make(), root = first.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) }
    let config = root.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    let added = try await registry.add([first, second], enabled: false)

    // A file without the field (the old format): no key is written, and it loads with an empty mapping.
    let old = try Data(contentsOf: config)
    #expect(!String(decoding: old, as: UTF8.self).contains("supplierFields"))
    let fromOld = try LibraryRegistry(url: config)
    #expect(await fromOld.libraries().map(\.id) == added.map(\.id))
    #expect(await fromOld.supplierFields(at: first) == [:])

    // A new file loads and keeps every entry with its mapping, the "Don't map" value and an unknown key included.
    let fields = ["manufacturer": "Maker", "datasheet": "", "Tolerance": "Tol"]
    #expect(try await registry.mergeSupplierFields(fields, at: first) == fields)
    let fromNew = try LibraryRegistry(url: config)
    let (reloaded, written) = (await fromNew.libraries(), await registry.libraries())
    #expect(reloaded == written)
    #expect(await fromNew.supplierFields(at: first) == fields)
    #expect(await fromNew.supplierFields(at: second) == [:])

    // Two merges from the same stale snapshot keep both choices; nil removes a key.
    #expect(try await registry.mergeSupplierFields(["description": "Desc"], at: first)?["manufacturer"] == "Maker")
    #expect(try await registry.mergeSupplierFields(["datasheet": nil, "Tolerance": "Tol2"], at: first) == ["manufacturer": "Maker", "description": "Desc", "Tolerance": "Tol2"])
    #expect(try await registry.mergeSupplierFields(["description": nil, "Tolerance": "Tol", "datasheet": ""], at: first) == fields)

    // An old reader's decode of the new file: same version guard, every entry.
    let decoded = try JSONDecoder().decode(OldConfiguration.self, from: Data(contentsOf: config))
    #expect(decoded.version == 1 && decoded.entries.map(\.id) == added.map(\.id) && decoded.entries.allSatisfy { $0.locations[.source] != nil })

    // A path with no entry has no mapping, and saving one writes nothing.
    let before = try Data(contentsOf: config), other = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: other.deletingLastPathComponent()) }
    #expect(await registry.supplierFields(at: other) == nil)
    #expect(try await registry.mergeSupplierFields(["manufacturer": "M"], at: other) == nil)
    #expect(try Data(contentsOf: config) == before)
}

@Test func libraryRegistryBookmarksPickedAliasesWhileValidatingRegularTargets() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceAlias = root.appending(path: "Picked.DbLib"), catalogAlias = root.appending(path: "Picked.sqlite")
    try FileManager.default.createSymbolicLink(at: sourceAlias, withDestinationURL: source)
    try FileManager.default.createSymbolicLink(at: catalogAlias, withDestinationURL: catalog)
    let registry = try LibraryRegistry(url: root.appending(path: "libraries.json"))
    let entry = try #require(await registry.add([sourceAlias], enabled: false).first)
    #expect(entry.locations[.source] == sourceAlias.path)
    try await registry.setLocation(entry.id, role: .catalog, url: catalogAlias)
    let definition = try await DatabaseLibrary.definition(at: sourceAlias)
    let session = try await CatalogSession.open(catalogAlias)
    try await DatabaseLibrary.validate(definition, session: session)
    #expect(await session.summary().counts == [3])
    let folderAlias = root.appending(path: "Folder.DbLib"), deviceAlias = root.appending(path: "Device.DbLib")
    try FileManager.default.createSymbolicLink(at: folderAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: deviceAlias, withDestinationURL: URL(filePath: "/dev/null"))
    for alias in [folderAlias, deviceAlias] {
        await #expect(throws: (any Error).self) { try await registry.add([alias]) }
        await #expect(throws: (any Error).self) { try await DatabaseLibrary.definition(at: alias) }
    }
    #expect(await registry.libraries().count == 1)
}

@Test func libraryRegistryDisconnectsReadableMismatchedAndCorruptPairsWithoutLosingIdentity() async throws {
    let oldCatalog = try CatalogFixture.make(), oldSource = try CatalogFixture.makeDbLib(for: oldCatalog), oldRoot = oldCatalog.deletingLastPathComponent()
    let newCatalog = try CatalogFixture.make(), newRoot = newCatalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: oldRoot); try? FileManager.default.removeItem(at: newRoot) }
    try CatalogFixture.execute(newCatalog, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=[Library Ref]','ParameterName=DifferentSymbol') WHERE key='dblib';")
    let newSource = try CatalogFixture.makeDbLib(for: newCatalog)
    let config = oldRoot.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    let id = try #require(await registry.add([oldSource], enabled: false).first?.id)
    try await registry.setLocation(id, role: .catalog, url: oldCatalog)
    try await registry.setLocation(id, role: .catalogFolder, url: oldRoot)
    let original = try Data(contentsOf: config)
    await #expect(throws: (any Error).self) { try await registry.setLocation(id, role: .source, url: newSource) }
    await #expect(throws: (any Error).self) { try await registry.setLocation(id, role: .catalog, url: newCatalog) }
    await #expect(throws: (any Error).self) { try await registry.clearLocation(id, role: .source) }
    #expect(try Data(contentsOf: config) == original)
    try await registry.clearLocation(id, role: .catalog)
    let disconnected = try #require(await registry.libraries().first)
    #expect(disconnected.id == id && !disconnected.enabled && disconnected.locations[.catalog] == nil && disconnected.locations[.catalogFolder] == nil)
    try await registry.setLocation(id, role: .source, url: newSource)
    try await registry.setLocation(id, role: .catalog, url: newCatalog)
    #expect(try await registry.resolveLocations(id).unavailable.isEmpty)
    try CatalogFixture.execute(newCatalog, sql: "CREATE VIEW refused AS SELECT 1;")
    let beforeRefusal = try Data(contentsOf: config)
    await #expect(throws: (any Error).self) { try await registry.setLocation(id, role: .source, url: oldSource) }
    #expect(try Data(contentsOf: config) == beforeRefusal)
    try await registry.clearLocation(id, role: .catalog)
    try await registry.setLocation(id, role: .source, url: oldSource)
    try await registry.setLocation(id, role: .catalog, url: oldCatalog)
    let restored = try #require(await registry.libraries().first)
    #expect(restored.id == id && !restored.enabled)
    try await registry.setLocation(id, role: .libraryRoot, url: oldRoot)
    try await registry.clearLocation(id, role: .libraryRoot)
    #expect(await registry.libraries().first?.locations[.libraryRoot] == nil)
    let resolved = try await registry.resolveLocations(id)
    let decoded = try JSONDecoder().decode(ResolvedLibraryLocations.self, from: JSONEncoder().encode(resolved))
    #expect(decoded.urls.mapValues(\.path) == resolved.urls.mapValues(\.path))
}

@Test func libraryRegistryPersistsPrivateGrantsBindingsAndEnabledLibraries() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "settings/libraries.json"), registry = try LibraryRegistry(url: config)
    let sourceBefore = try Data(contentsOf: source), catalogBefore = try Data(contentsOf: catalog)
    let entries = try await registry.add([source, catalog])
    #expect(entries.count == 2 && entries[0].kind == .dblib && entries[1].kind == .sqlite)
    let id = entries[0].id
    try await registry.setLocation(id, role: .catalog, url: catalog)
    try await registry.setLocation(id, role: .libraryRoot, url: root)
    try await registry.setLocation(id, role: .catalogFolder, url: root)
    try await registry.setEnabled(entries[1].id, enabled: false)
    #expect(await registry.libraries(enabledOnly: true).map(\.id) == [id])
    let reopened = try LibraryRegistry(url: config)
    #expect(await reopened.libraries() == registry.libraries())
    #expect(DocumentStore.locator(try await reopened.resolve(id).path) == DocumentStore.locator(source.path))
    #expect(await reopened.statuses().allSatisfy { $0.locations.allSatisfy { $0.state == .ready || $0.state == .stale } })
    #expect((try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let json = String(decoding: try JSONEncoder().encode(await reopened.statuses()), as: UTF8.self)
    #expect(!json.contains("bookmark") && !json.contains("fixture-secret") && !json.contains("fixture-user"))
    let storage = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    let storedEntries = try #require(storage["entries"] as? [[String: Any]])
    #expect(storedEntries.first?["locations"] is [String: Any])
    let projected = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries[0])) as? [String: Any])
    #expect((projected["locations"] as? [String: String])?["source"] == source.path)
    #expect(try await registry.add([source]).first?.id == id)
    try await registry.remove(id)
    #expect(await registry.libraries().map(\.id) == [entries[1].id])
    #expect(try Data(contentsOf: source) == sourceBefore && Data(contentsOf: catalog) == catalogBefore)
}

@Test func libraryRegistryRenewsStaleAccessWithoutBlockingOpensWhenRenewalCannotPersist() async throws {
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent(), config = root.appending(path: "libraries.json")
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = try LibraryRegistry(url: config)
    let entry = try #require(await registry.add([catalog], enabled: false).first)
    await registry.setStaleBookmarksForTesting(true)
    let resolved = try await registry.resolve(entry.id)
    #expect(DocumentStore.locator(resolved.path) == DocumentStore.locator(catalog.path))
    #expect(await registry.statuses().first?.locations.first?.state == .ready)
    let fresh = try LibraryRegistry(url: config)
    try await fresh.setEnabled(entry.id, enabled: true)
    let changed = try Data(contentsOf: config)
    #expect(DocumentStore.locator(try await registry.resolve(entry.id).path) == DocumentStore.locator(catalog.path))
    #expect(await registry.statuses().first?.locations.first?.state == .stale)
    #expect(await registry.libraries().first?.enabled == false)
    #expect(try Data(contentsOf: config) == changed)
}

@Test func libraryRegistryRelinksBothMissingFilesAndIndependentFoldersWithoutLosingIdentity() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = try LibraryRegistry(url: root.appending(path: "libraries.json"))
    let id = try #require(await registry.add([source], enabled: false).first?.id)
    try await registry.setLocation(id, role: .catalog, url: catalog)
    try await registry.setLocation(id, role: .catalogFolder, url: root)
    let replacement = root.appending(path: "replacement", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
    let newSource = replacement.appending(path: "new.DbLib"), newCatalog = replacement.appending(path: "new.sqlite")
    try FileManager.default.copyItem(at: source, to: newSource); try FileManager.default.copyItem(at: catalog, to: newCatalog)
    try FileManager.default.removeItem(at: source); try FileManager.default.removeItem(at: catalog)
    try await registry.setLocation(id, role: .libraryRoot, url: replacement)
    try await registry.setLocation(id, role: .source, url: newSource)
    try await registry.setLocation(id, role: .catalog, url: newCatalog)
    let relinked = await registry.libraries()
    #expect(relinked.first?.id == id && relinked.first?.enabled == false)
    #expect(await registry.libraries().first?.locations[.catalogFolder] == nil)
    let resolved = try await registry.resolveLocations(id)
    #expect(resolved.unavailable.isEmpty && resolved.urls[.source] != nil && resolved.urls[.catalog] != nil)
    try Data("malformed source".utf8).write(to: newSource)
    try await registry.setLocation(id, role: .libraryRoot, url: root)
    try await registry.setLocation(id, role: .catalogFolder, url: replacement)
    #expect(await registry.libraries().count == 1)
}

@Test func libraryRegistryFindsMovedSourcesThroughTheirBookmarksAndPreservesEnabledState() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = try LibraryRegistry(url: root.appending(path: "libraries.json"))
    let id = try #require(await registry.add([source], enabled: false).first?.id)
    let moved = root.appending(path: "moved.DbLib")
    try FileManager.default.moveItem(at: source, to: moved)
    #expect(await registry.library(at: moved)?.id == id)
    let refreshed = try await registry.add([moved])
    #expect(refreshed.first?.id == id && refreshed.first?.enabled == false)
    #expect(await registry.libraries().count == 1)
}

@Test func libraryRegistryRefusesMismatchedMappingAndPreservesStateOnWriteFailureOrConflict() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    let id = try #require(await registry.add([source]).first?.id)
    let initial = try Data(contentsOf: config)
    let text = try #require(String(data: Data(contentsOf: source), encoding: .windowsCP1252))
    try #require(text.replacingOccurrences(of: "FieldType=0", with: "FieldType=1").data(using: .windowsCP1252)).write(to: source)
    await #expect(throws: (any Error).self) { try await registry.setLocation(id, role: .catalog, url: catalog) }
    #expect(await registry.libraries().first?.locations[.catalog] == nil)
    #expect(try Data(contentsOf: config) == initial)
    let other = try LibraryRegistry(url: config)
    try await other.setEnabled(id, enabled: false)
    let changed = try Data(contentsOf: config)
    await #expect(throws: (any Error).self) { try await registry.remove(id) }
    #expect(await registry.libraries().first?.enabled == true)
    #expect(try Data(contentsOf: config) == changed)
    let recovered = try LibraryRegistry(url: config)
    try await recovered.remove(id)
    #expect(await recovered.libraries().isEmpty)
    let blocker = root.appending(path: "file"); try Data().write(to: blocker)
    let denied = try LibraryRegistry(url: blocker.appending(path: "libraries.json"))
    await #expect(throws: (any Error).self) { try await denied.add([source]) }
    #expect(await denied.libraries().isEmpty)
}

@Test func libraryRegistryRejectsCorruptionAtomicAddAndReportsMissingLocations() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    let invalid = root.appending(path: "wrong.txt"); try Data().write(to: invalid)
    await #expect(throws: (any Error).self) { try await registry.add([source, invalid]) }
    #expect(await registry.libraries().isEmpty && !FileManager.default.fileExists(atPath: config.path))
    let id = try #require(await registry.add([source]).first?.id)
    try await registry.setLocation(id, role: .catalog, url: catalog)
    try FileManager.default.removeItem(at: catalog)
    #expect(await registry.statuses().first?.locations.contains { $0.role == .catalog && $0.state != .ready } == true)
    let corrupt = Data("{broken".utf8); try corrupt.write(to: config)
    #expect(throws: (any Error).self) { try LibraryRegistry(url: config) }
    #expect(try Data(contentsOf: config) == corrupt)
}

/// `naming` is optional in version 1: a file without it loads, a setting round-trips, the default is stored as nil, and the entry keeps its supplierFields.
@Test func libraryRegistryNamingSettingRoundTrips() async throws {
    let first = try CatalogFixture.make(), other = try CatalogFixture.make(), root = first.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other.deletingLastPathComponent()) }
    let config = root.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    _ = try await registry.add([first], enabled: false)
    #expect(!String(decoding: try Data(contentsOf: config), as: UTF8.self).contains("naming"))
    #expect(await registry.naming(at: first) == NamingSetting())
    #expect(await registry.naming(at: other) == nil)

    let fields = ["manufacturer": "Maker"], setting = NamingSetting(convention: .swiftium, micro: .u, kilo: .lower)
    _ = try await registry.mergeSupplierFields(fields, at: first)
    #expect(try await registry.setNaming(setting, at: first))
    let reloaded = try LibraryRegistry(url: config)
    #expect(await reloaded.naming(at: first) == setting)
    #expect(await reloaded.supplierFields(at: first) == fields)
    #expect(setting.style == QuantityStyle(micro: .u, kilo: .lower))

    #expect(try await registry.setNaming(NamingSetting(), at: first))
    #expect(!String(decoding: try Data(contentsOf: config), as: UTF8.self).contains("naming"))
    #expect(await registry.supplierFields(at: first) == fields)
    #expect(try await registry.setNaming(setting, at: other) == false)
}

/// An unknown token or "auto" in a saved naming setting reads as the default; the entry's other fields survive the load.
@Test func libraryRegistryNamingSettingDecodesLeniently() async throws {
    let first = try CatalogFixture.make(), root = first.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    _ = try await registry.add([first], enabled: false)
    let fields = ["manufacturer": "Maker"]
    _ = try await registry.mergeSupplierFields(fields, at: first)
    _ = try await registry.setNaming(NamingSetting(convention: .swiftium, micro: .u), at: first)
    var file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    var entries = try #require(file["entries"] as? [[String: Any]])
    entries[0]["naming"] = ["convention": "auto", "micro": "x"]
    file["entries"] = entries
    try JSONSerialization.data(withJSONObject: file).write(to: config)
    let reloaded = try LibraryRegistry(url: config)
    #expect(await reloaded.naming(at: first) == NamingSetting())
    #expect(await reloaded.supplierFields(at: first) == fields)
}
