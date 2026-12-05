import Foundation
import Dispatch
import Testing
import SwiftiumTestSupport
private final class DbLibLiveCLIMarker {}

@Suite(.serialized, .timeLimit(.minutes(1))) struct DbLibLiveCLITests {
    @Test func registryCertificateApprovalIsScopedAndClearedOnRelink() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-cli-pin/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), other = try server.makeDbLib(in: root.appending(path: "other"))
        let config = root.appending(path: "libraries.json")
        let executable = Bundle(for: DbLibLiveCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> [[String: Any]] {
            let result = try TestProcess.run(executable, ["libraries", config.path, "--json"] + args)
            #expect(result.status == 0 && result.err.isEmpty)
            #expect(!(result.out + result.err).contains("test;secret"))
            return try #require(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [[String: Any]])
        }
        let added = try run(["--action", "add", "--path", url.path])
        let library = try #require(added.first?["library"] as? [String: Any]), id = try #require(library["id"] as? String)
        let pin = String(repeating: "ab", count: 32)
        let approved = try run(["--action", "connection", "--id", id, "--trust", pin, "--allow-unencrypted"])
        let value = try #require(approved.first?["library"] as? [String: Any])
        #expect(value["pinnedCertificateSHA256"] as? String == pin)
        let endpoint = try #require(value["pinnedCertificateEndpoint"] as? [String: Any])
        #expect(endpoint["host"] as? String == "127.0.0.1" && endpoint["database"] as? String == "parts")
        let relinked = try run(["--action", "location", "--id", id, "--role", "source", "--path", other.path])
        let cleared = try #require(relinked.first?["library"] as? [String: Any])
        #expect(cleared["pinnedCertificateSHA256"] == nil && cleared["pinnedCertificateEndpoint"] == nil)
    }
    @Test func unsupportedProviderStatusHidesCredentials() throws {
        let root = Corpus.package.appending(path: ".build/n6-cli-refusal/" + UUID().uuidString)
        let catalog = try CatalogFixture.make(directory: root); defer { try? FileManager.default.removeItem(at: root) }
        let url = try CatalogFixture.makeDbLib(for: catalog)
        let executable = Bundle(for: DbLibLiveCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let result = try TestProcess.run(executable, ["dblib-connect", url.path])
        #expect(result.status != 0 && result.out.contains("failed") && result.out.contains("FIXTURE"))
        #expect(!(result.out + result.err).contains("fixture-secret") && !(result.out + result.err).contains("fixture-user"))
        let conflict = try TestProcess.run(executable, ["part-search", url.path, "--live", "--catalog", catalog.path])
        #expect(conflict.status != 0 && conflict.err.contains("--live expects a DbLib without --catalog"))
    }
    @Test func connectSearchAndFailedStatusNeverPrintCredentials() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-cli/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let executable = Bundle(for: DbLibLiveCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ verb: String, _ extra: [String] = [], succeeds: Bool = true) async throws -> String {
            let arguments = [verb, url.path, "--allow-unencrypted", "--json"] + extra
            // Keep the async fake peer runnable while the bounded subprocess helper waits.
            let result: TestProcess.Result = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(with: Result { try TestProcess.run(executable, arguments, timeout: 20) }) }
            }
            #expect((result.status == 0 && result.err.isEmpty) == succeeds, "\(verb): \(result.status) \(result.out.prefix(300)) | \(result.err.prefix(300))")
            for text in [result.out, result.err] { #expect(!text.contains("test;secret") && !text.contains("reader") && !text.contains("ConnectionString")) }
            return result.out
        }
        let connected = try await run("dblib-connect")
        #expect(connected.contains("connected") && connected.contains("\"tables\":2") && connected.contains("\"rows\":3"))
        let search = try await run("part-search", ["--live", "--query", "10.25"])
        let rows = try #require(JSONSerialization.jsonObject(with: Data(search.utf8)) as? [[String: Any]])
        #expect(rows.count == 1 && rows[0]["name"] as? String == "A")
        // A catalog read verb on the DbLib path runs on the live session.
        let page = try #require(JSONSerialization.jsonObject(with: Data(try await run("catalog-search", ["--table", "Parts"]).utf8)) as? [String: Any])
        #expect(page["total"] as? Int == 2)
        #expect(try await run("catalog-tables").contains("\"counts\":[2,1]"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["SQL.DbLib"])
        server.close()
        let failed = try await run("dblib-connect", succeeds: false)
        #expect(failed.contains("failed") && failed.contains("Network") && !failed.contains("offline"))
    }
}
