#if os(macOS)
import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport

private final class LibrarySettingsCLIMarker {}
@Test func librarySettingsCLIListsMutatesResolvesAndNeverEmitsBookmarksOrSourceCredentials() throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    func run(_ args: [String]) throws -> (Int32, Data) {
        let p = try TestProcess.run(Bundle(for: LibrarySettingsCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            args + ["--json"])
        let bytes = Data(p.out.utf8)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("bookmark") && !text.contains("fixture-secret") && !text.contains("fixture-user") && !text.contains("fixture.invalid"))
        return (p.status, bytes)
    }
    let read = try run(["dblib", source.path, "--catalog", catalog.path])
    #expect(read.0 == 0)
    #expect((try JSONSerialization.jsonObject(with: read.1) as? [String: Any])?["tables"] is [Any])
    let config = root.appending(path: "libraries.json")
    let add = try run(["libraries", config.path, "--action", "add", "--path", source.path])
    let added = try #require(try JSONSerialization.jsonObject(with: add.1) as? [[String: Any]])
    let id = try #require((added.first?["library"] as? [String: Any])?["id"] as? String)
    #expect(((added.first?["library"] as? [String: Any])?["locations"] as? [String: String])?["source"] == source.path)
    #expect(add.0 == 0)
    #expect(try run(["libraries", config.path, "--action", "location", "--id", id, "--role", "catalog", "--path", catalog.path]).0 == 0)
    #expect(try run(["libraries", config.path, "--action", "disable", "--id", id]).0 == 0)
    let enabled = try run(["libraries", config.path, "--enabled-only"])
    #expect((try JSONSerialization.jsonObject(with: enabled.1) as? [Any])?.isEmpty == true)
    let resolved = try run(["libraries", config.path, "--action", "resolve", "--id", id])
    let resolvedPath = try #require((try JSONSerialization.jsonObject(with: resolved.1) as? [String: String])?["path"])
    #expect(URL(filePath: resolvedPath).resolvingSymlinksInPath() == source.resolvingSymlinksInPath())
    let all = try run(["libraries", config.path, "--action", "resolve-all", "--id", id])
    let allJSON = try JSONSerialization.jsonObject(with: all.1) as? [String: Any]
    #expect(all.0 == 0 && allJSON?["urls"] is [String: String])
    let paths = try #require(allJSON?["urls"] as? [String: String])
    #expect(paths.values.allSatisfy { $0.hasPrefix("/") && !$0.hasPrefix("file:") })
    let beforeClear = try Data(contentsOf: config)
    #expect(try run(["libraries", config.path, "--action", "clear-location", "--id", id, "--role", "source"]).0 != 0)
    #expect(try Data(contentsOf: config) == beforeClear)
    let cleared = try run(["libraries", config.path, "--action", "clear-location", "--id", id, "--role", "catalog"])
    let clearedJSON = try #require(try JSONSerialization.jsonObject(with: cleared.1) as? [[String: Any]])
    let clearedLibrary = try #require(clearedJSON.first?["library"] as? [String: Any])
    #expect(cleared.0 == 0 && clearedLibrary["id"] as? String == id && (clearedLibrary["locations"] as? [String: String])?["catalog"] == nil)
    #expect(try run(["libraries", config.path, "--action", "remove", "--id", id]).0 == 0)
}

@Test func librarySettingsCLIEncryptionKeepsCertificateApprovalAtItsOriginalEndpoint() throws {
    let root = Corpus.package.appending(path: ".build/n6d-cli/" + UUID().uuidString)
    let catalog = try CatalogFixture.make(directory: root); defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: catalog), config = root.appending(path: "libraries.json")
    let text = try String(contentsOf: source, encoding: .windowsCP1252).replacingOccurrences(of: "Provider=fixture", with: "Provider=SQLOLEDB;Initial Catalog=parts")
    try Data(text.utf8).write(to: source)
    let id = UUID(), pin = String(repeating: "ab", count: 32)
    let endpoint = LibraryCertificateEndpoint(host: "fixture.invalid", port: 1433, instance: nil, database: "parts")
    // Encryption changes must work even when the saved source grant is unusable.
    let entry: [String: Any] = ["id": id.uuidString, "kind": "dblib", "enabled": true, "encryption": "required",
        "pinnedCertificateSHA256": pin, "pinnedCertificateEndpoint": ["host": endpoint.host, "port": endpoint.port, "database": endpoint.database],
        "locations": ["source": ["path": source.path, "bookmark": Data([1]).base64EncodedString()]]]
    try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]]).write(to: config)
    func run(_ args: [String]) throws -> RegisteredLibrary {
        let result = try TestProcess.run(Bundle(for: LibrarySettingsCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["libraries", config.path] + args + ["--json"])
        let output = result.out + result.err
        #expect(!output.contains("bookmark") && !output.contains("fixture-secret") && !output.contains("fixture-user") && !output.contains("ConnectionString"))
        try #require(result.status == 0)
        return try #require(JSONDecoder().decode([RegisteredLibraryStatus].self, from: Data(result.out.utf8)).first?.library)
    }
    for encryption in [LibraryEncryption.allowUnencrypted, .required] {
        let saved = try run(["--action", "encryption", "--id", id.uuidString] + (encryption == .allowUnencrypted ? ["--allow-unencrypted"] : []))
        #expect(saved.encryption == encryption && saved.pinnedCertificateSHA256 == pin && saved.pinnedCertificateEndpoint == endpoint)
    }
    try Data(text.replacingOccurrences(of: "Initial Catalog=parts", with: "Initial Catalog=other").utf8).write(to: source)
    let changed = try run(["--action", "encryption", "--id", id.uuidString, "--allow-unencrypted"])
    #expect(changed.pinnedCertificateSHA256 == pin && changed.pinnedCertificateEndpoint == endpoint)
}
#endif
