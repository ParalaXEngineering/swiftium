import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

/// Open refuses what `read` refuses: executable or extra schema objects and WAL. (The shared cases are in SwiftiumSessionTests'
/// `CatalogBackendConformance`.)
@Test(arguments: ["trigger", "view", "index", "table", "wal sidecar", "wal header"]) func sqliteCatalogBackendRefusesSchemas(_ kind: String) throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    _ = try SQLiteCatalogBackend(url: url)
    switch kind {
    case "trigger": try CatalogFixture.execute(url, sql: "CREATE TRIGGER t AFTER INSERT ON Parts BEGIN SELECT 1; END;")
    case "view": try CatalogFixture.execute(url, sql: "CREATE VIEW v AS SELECT 1;")
    case "index": try CatalogFixture.execute(url, sql: "CREATE INDEX i ON Parts(MPN);")
    case "table": try CatalogFixture.execute(url, sql: "CREATE TABLE extra(x INTEGER) STRICT;")
    case "wal sidecar": try Data().write(to: URL(filePath: url.path + "-wal"))
    default: try CatalogFixture.execute(url, sql: "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS Parts(x);")
    }
    #expect(throws: CatalogError.self) { try SQLiteCatalogBackend(url: url) }
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
}

/// Cancelling a long scan stops it through the progress handler, not after it finishes (the budget is raised so only cancellation stops it).
@Test func sqliteCatalogBackendCancelsLongScan() async throws {
    let url = try CatalogFixture.make(extraRows: 200_000)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var limits = SQLiteCatalogBackend.defaultLimits
    limits.instructions = Int.max / 2
    let backend = try SQLiteCatalogBackend(url: url, limits: limits)
    let scans = Array(repeating: CatalogCountRequest(schema: "dbo", table: "Parts", predicate: .text("no such text", .unicodeFolded, columns: [])), count: 200)
    let task = Task { try await backend.counts(scans) }
    // DF-882: wait until the scan is inside its statement (the progress handler ran), then cancel: the interrupt is mid-statement.
    while backend.progressSteps == 0 { try await Task.sleep(for: .milliseconds(5)) }
    task.cancel()
    let cancelled = ContinuousClock.now
    await #expect(throws: CancellationError.self) { try await task.value }
    // Hang guard only: under the parallel corpus tests the wall clock measures pool starvation (35 s in all), not the scan (DF-882).
    #expect(ContinuousClock.now - cancelled < .seconds(120))
    #expect(try await backend.counts([CatalogCountRequest(schema: "dbo", table: "Parts")]) == [200_003]) // the connection is still usable
    await backend.close()
}

/// The statement budget applies per statement on the long-lived connection, and a closed backend refuses (writes:
/// `SQLiteCatalogBackendWriteTests.swift`).
@Test func sqliteCatalogBackendBoundsAndClose() async throws {
    let url = try CatalogFixture.make(extraRows: 20_000)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var limits = SQLiteCatalogBackend.defaultLimits
    limits.instructions = 2_000_000
    let backend = try SQLiteCatalogBackend(url: url, limits: limits)
    let scan = CatalogCountRequest(schema: "dbo", table: "Parts", predicate: .text("x", .unicodeFolded, columns: []))
    await #expect(throws: CatalogError.self) { try await backend.counts(Array(repeating: scan, count: 50)) }
    for _ in 0..<3 { #expect(try await backend.counts([CatalogCountRequest(schema: "dbo", table: "Parts")]) == [20_003]) }
    await backend.close()
    await #expect(throws: CatalogError.self) { try await backend.schema() }
}

/// The stub forwards to its SQLite backend, logs each call and fails the next call once.
@Test func stubCatalogBackendLogsAndInjectsOneError() async throws {
    let stub = try StubCatalogBackend()
    #expect(try await stub.schema().counts == [3])
    stub.failNext(CatalogError.invalid("server gone"))
    await #expect(throws: CatalogError.self) { try await stub.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 1)) }
    #expect(try await stub.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 1)).total == 3)
    await stub.close()
    #expect(stub.calls == ["schema", "rows", "rows", "close"])
}
