import Foundation
import Network
import Testing
import AltiumFormats
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSQL
@testable import SwiftiumSession
import SwiftiumTestSupport


/// N6's fake TDS server. The sandboxed Mac test host has no incoming-network entitlement, so it cannot listen there.
private func startLiveServer() async throws -> CatalogTDSServer {
    do { return try await CatalogTDSServer.start() }
    catch let error as NWError where error == .posix(.EPERM) { try Test.cancel("The app sandbox refuses the fake TDS listener (no incoming-network entitlement)") }
}

/// A live DbLib whose SQL Server is unreachable (127.0.0.1,1): no cache, its connection fails. The tests using it inject `openLive`,
/// so nothing dials it; a live tab on a stub backend is `CatalogViewModelTests`' and `PartPickerTests`' (`DocumentStore(connectLive:)`).
private func unreachableDbLib(in root: URL) throws -> URL {
    let fixture = try CatalogFixture.make(directory: root), url = try CatalogFixture.makeDbLib(for: fixture)
    let text = try String(contentsOf: url, encoding: .windowsCP1252)
        .replacingOccurrences(of: "Provider=fixture;Data Source=fixture.invalid", with: "Provider=SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    try Data(text.utf8).write(to: url)
    return url
}

/// Settings > Libraries against the fake TDS server: the Database section's status, Refresh, encryption toggle and trust flow.
@MainActor private func liveLibrary(server live: Bool = true) async throws -> (LibrarySettingsModel, CatalogTDSServer?, RegisteredLibrary, URL) {
    let server = live ? try await startLiveServer() : nil
    let root = FileManager.default.temporaryDirectory.appending(path: "n6-ui-" + UUID().uuidString, directoryHint: .isDirectory)
    let source = try server?.makeDbLib(in: root) ?? unreachableDbLib(in: root)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    let entry = try #require(settings.libraries.first?.library)
    #expect(entry.isLive && entry.encryption == .required)
    return (settings, server, entry, root)
}
@MainActor private func finish(_ settings: LibrarySettingsModel, _ server: CatalogTDSServer?, _ entry: RegisteredLibrary, _ root: URL) async {
    await settings.releaseConnection()
    if let source = entry.locations[.source] {
        #expect(await settings.catalogStore.catalogOwnerCount(URL(filePath: source)) == 0)
    }
    server?.close(); try? FileManager.default.removeItem(at: root)
}
@MainActor private func library(_ settings: LibrarySettingsModel, _ id: UUID) throws -> RegisteredLibrary {
    try #require(settings.libraries.first { $0.library.id == id }?.library)
}

@MainActor @Test(.isolatedSettings) func librarySettingsShowsConnectedCountsThenRefreshes() async throws {
    let (settings, live, entry, root) = try await liveLibrary(); let server = try #require(live)
    await settings.connectIfNeeded(entry.id)
    guard case let .failed(kind, _)? = settings.connections[entry.id] else { Issue.record("Expected the encryption refusal"); return }
    #expect(kind == "Encryption")
    await settings.allowUnencrypted(entry, true)
    guard case let .connected(host, database, first, tables, rows, encrypted)? = settings.connections[entry.id] else { Issue.record("Not connected"); return }
    #expect(host == "127.0.0.1" && database == "parts" && tables == 2 && rows == 3 && !encrypted)
    let line = try #require(settings.connections[entry.id]?.text)
    #expect(line.hasPrefix("Connected to 127.0.0.1 · parts · 2 tables, 3 rows · not encrypted · "))
    #expect(settings.connections[entry.id]?.shortText == "Live" && settings.connecting == nil)
    let queries = server.queries.count
    server.changeRow()
    await settings.connect(entry.id)
    guard case let .connected(_, _, second, _, refreshedRows, _)? = settings.connections[entry.id] else { Issue.record("Refresh lost the connection"); return }
    #expect(refreshedRows == 3 && second >= first)
    // L3: a refresh logs in again: discovery plus counts, then the read cache's fresh stamps of every table (one probe statement, PB1).
    #expect(server.queries.count == queries + 3, "\(server.queries.count - queries) statements")
    print("Settings live rows: \(refreshedRows)")
    await finish(settings, server, entry, root)
}

@MainActor @Test(.isolatedSettings) func librarySettingsEncryptionTogglePersistsAndReconnects() async throws {
    let (settings, server, entry, root) = try await liveLibrary()
    let config = root.appending(path: "libraries.json")
    await settings.allowUnencrypted(entry, true)
    #expect(try await LibraryRegistry(url: config).libraries().first?.encryption == .allowUnencrypted)
    #expect(try library(settings, entry.id).encryption == .allowUnencrypted)
    guard case .connected? = settings.connections[entry.id] else { Issue.record("Not connected"); return }
    await settings.allowUnencrypted(try library(settings, entry.id), false)
    #expect(try await LibraryRegistry(url: config).libraries().first?.encryption == .required)
    guard case .failed("Encryption", _)? = settings.connections[entry.id] else { Issue.record("Required encryption was not applied"); return }
    await finish(settings, server, entry, root)
}

private actor ConnectGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var reached = false
    func pause() async { reached = true; await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor @Test(.isolatedSettings) func librarySettingsClosedDuringConnectReleasesTheLateSession() async throws {
    let (settings, _, entry, root) = try await liveLibrary(server: false)
    let pool = try CatalogFixture.make(directory: root.appending(path: "pool", directoryHint: .isDirectory)), gate = ConnectGate()
    // A pooled session that arrives only after Settings closed.
    settings.openLive = { store, _, owner, _ in await gate.pause(); return try await store.catalog(at: pool, for: owner) }
    let connecting = Task { await settings.connect(entry.id) }
    for _ in 0..<200 where !(await gate.reached) { try await Task.sleep(for: .milliseconds(10)) }
    let closing = Task { await settings.releaseConnection() }
    try await Task.sleep(for: .milliseconds(50))
    await gate.resume()
    await connecting.value; await closing.value
    #expect(await settings.catalogStore.catalogOwnerCount(pool) == 0 && settings.connecting == nil)
    await finish(settings, nil, entry, root)
}

/// B1888: Settings > Naming's conversion of a live DbLib Settings did not connect (none selected on the Libraries page) connects it,
/// joining the store's pooled session an open tab uses, instead of asking to connect first; a failed connection names its reason.
@MainActor @Test(.isolatedSettings) func namingConversionConnectsALiveDbLibSettingsHasNotSelected() async throws {
    let (settings, _, entry, root) = try await liveLibrary(server: false)
    let pool = try CatalogFixture.make(directory: root.appending(path: "pool", directoryHint: .isDirectory))
    let source = URL(filePath: try #require(entry.locations[.source]))
    settings.openLive = { _, _, _, _ in throw DatabaseConnectionError(status: .failed(errorClass: "Network", message: "SQL Server could not be reached")) }
    do { _ = try await settings.namingTarget(for: source); Issue.record("A failed connection was not refused") }
    catch { #expect("\(error)".contains("SQL Server could not be reached")) }
    let tab = DocumentStore.Owner.make(), shared = try await settings.catalogStore.catalog(at: pool, for: tab)
    settings.openLive = { store, _, owner, _ in try await store.catalog(at: pool, for: owner) }
    let target = try await settings.namingTarget(for: source)
    // The fixture's pooled session is a local catalog: no live status to show (the failed one is replaced).
    #expect(target.isLive && target.session === shared && settings.connections[entry.id] == nil)
    await target.release()
    _ = await settings.catalogStore.releaseCatalog(tab)
    await finish(settings, nil, entry, root)
}

@MainActor @Test(.isolatedSettings) func librarySettingsShowsTheFailedStatusAfterTheServerStops() async throws {
    let (settings, server, entry, root) = try await liveLibrary()
    await settings.allowUnencrypted(entry, true)
    guard case .connected? = settings.connections[entry.id] else { Issue.record("Not connected"); return }
    server?.close()
    await settings.connect(entry.id)
    guard case .failed("Network", _)? = settings.connections[entry.id] else { Issue.record("Expected the failed status"); return }
    #expect(settings.connections[entry.id]?.shortText == "Network" && settings.connections[entry.id]?.failure != nil)
    await finish(settings, server, entry, root)
}

@MainActor @Test(.isolatedSettings) func librarySettingsTrustPromptStoresThePinAndReconnects() async throws {
    let (settings, server, entry, root) = try await liveLibrary(server: false)
    let fingerprint = String(repeating: "0a1b", count: 16)
    var attempts: [DatabaseConnectionOptions] = []
    // The fake TDS server has no TLS: the session's trust refusal is injected, then the pinned retry reports its own failure.
    settings.openLive = { _, _, _, options in
        attempts.append(options)
        guard options.pinnedCertificateSHA256 == fingerprint else { throw DatabaseConnectionError(status: .needsCertificateTrust(fingerprint: fingerprint)) }
        throw DatabaseConnectionError(status: .failed(errorClass: "Network", message: "SQL Server could not be reached"))
    }
    await settings.allowUnencrypted(entry, true)
    #expect(settings.connections[entry.id] == .needsCertificateTrust(fingerprint: fingerprint))
    #expect(settings.connections[entry.id]?.failure == "Certificate: the server's certificate is not trusted")
    #expect(LibrarySettingsModel.groupedFingerprint(fingerprint).hasPrefix("0A1B 0A1B ") && LibrarySettingsModel.groupedFingerprint(fingerprint).count == 79)
    await settings.trustCertificate(try library(settings, entry.id), fingerprint: fingerprint)
    #expect(try await LibraryRegistry(url: root.appending(path: "libraries.json")).libraries().first?.pinnedCertificateSHA256 == fingerprint)
    #expect(attempts.count == 2 && attempts[1].pinnedCertificateSHA256 == fingerprint && attempts[1].encryption == .allowUnencrypted)
    #expect(settings.connections[entry.id] == .failed(errorClass: "Network", message: "SQL Server could not be reached"))
    let endpoint = try #require(try library(settings, entry.id).pinnedCertificateEndpoint)
    await settings.allowUnencrypted(try library(settings, entry.id), false)
    let saved = try #require(try await LibraryRegistry(url: root.appending(path: "libraries.json")).libraries().first)
    #expect(saved.encryption == .required && saved.pinnedCertificateSHA256 == fingerprint && saved.pinnedCertificateEndpoint == endpoint)
    #expect(attempts.count == 3 && attempts[2].pinnedCertificateSHA256 == fingerprint && attempts[2].pinnedCertificateEndpoint == endpoint && attempts[2].encryption == .required)
    await finish(settings, server, entry, root)
}
