import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Network
import SwiftUI
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumSQL
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorWorkspace
@testable import SwiftiumApp

/// N6's fake TDS server. The sandboxed Mac test host has no incoming-network entitlement, so it cannot listen there.
func startLiveServer() async throws -> CatalogTDSServer {
    do { return try await CatalogTDSServer.start() }
    catch let error as NWError where error == .posix(.EPERM) { try Test.cancel("The app sandbox refuses the fake TDS listener (no incoming-network entitlement)") }
}

/// A live DbLib over a `StubCatalogBackend` (no listener, so it also runs in the sandboxed Mac host): the DbLib to register (its server
/// 127.0.0.1,1 is never dialled) and a store whose live connections bind the stub; `failing` refuses every connection with that status.
func stubLiveDbLib(in root: URL, failing: DatabaseConnectionStatus? = nil) throws -> (source: URL, store: DocumentStore, stub: StubCatalogBackend) {
    let fixture = try CatalogFixture.make(directory: root), stub = try StubCatalogBackend(url: fixture)
    let source = try CatalogFixture.makeDbLib(for: fixture, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let store = DocumentStore(connectLive: { location, options in
        if let failing { throw DatabaseConnectionError(status: failing) }
        let (catalog, counts) = try await stub.definition()
        return CatalogSession(url: location, backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: options)
    })
    return (source, store, stub)
}
let unreachable = DatabaseConnectionStatus.failed(errorClass: "Network", message: "SQL Server could not be reached")

/// Settings > Libraries against the fake TDS server: the Database section's status, Refresh, encryption toggle and trust flow.
@MainActor private func liveLibrary(server live: Bool = true) async throws -> (LibrarySettingsModel, CatalogTDSServer?, RegisteredLibrary, URL) {
    let server = live ? try await startLiveServer() : nil
    let root = FileManager.default.temporaryDirectory.appending(path: "n6-ui-" + UUID().uuidString, directoryHint: .isDirectory)
    let source = try server?.makeDbLib(in: root) ?? stubLiveDbLib(in: root).source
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

/// L3: no offline cache: an unreachable live DbLib shows the failed status and holds no session.
@MainActor @Test func librarySettingsShowsTheFailedStatusForAnUnreachableDbLib() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "n6-ui-" + UUID().uuidString, directoryHint: .isDirectory)
    let live = try stubLiveDbLib(in: root, failing: unreachable), settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    settings.catalogStore = live.store
    await settings.add([live.source])
    let entry = try #require(settings.libraries.first?.library)
    await settings.connectIfNeeded(entry.id)
    #expect(settings.connections[entry.id] == unreachable && settings.connections[entry.id]?.shortText == "Network")
    #expect(await settings.catalogStore.catalogOwnerCount(live.source) == 0)
    await finish(settings, nil, entry, root)
}

@MainActor private func liveWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}

/// L3: a live DbLib tab on the stub backend binds a session (the background prefetch reads the tables): Records is reachable, pages and searches go through
/// the backend, Refresh reads the counts again, and the record commands are available and enabled (Q4: live tabs edit records).
@MainActor @Test func liveDbLibTabBrowsesRecordsOnTheStubBackend() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "n6-ui-" + UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try stubLiveDbLib(in: root), settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    settings.catalogStore = live.store
    await settings.add([live.source])
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: live.store), context = CommandContext(model: model)
    let browser = try #require(await model.openCatalog(live.source))
    try await liveWait { browser.session != nil && browser.editState != nil }
    #expect(browser.isLiveDbLib && browser.browserPages == [.home, .records] && browser.visiblePage == .home && browser.page == nil)
    guard case .connected? = browser.dbLibLiveStatus else { Issue.record("Not connected: \(String(describing: browser.dbLibLiveStatus))"); return }
    browser.tableIndex = 0; browser.browserPage = .records
    try await liveWait { browser.page?.total == 3 && !browser.isSearching }
    #expect(browser.visiblePage == .records && live.stub.calls.contains("rows"))
    browser.query = "caf"  // the stub's SQLite LIKE folds ASCII case only
    try await liveWait { browser.page?.total == 1 && !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await liveWait { browser.selected != nil }
    let ids = ["catalog.add", "catalog.edit", "catalog.duplicate", "catalog.delete"], recordCommands = EditorCommand.all.filter { ids.contains($0.id) }
    #expect(recordCommands.count == 4 && recordCommands.allSatisfy { $0.isAvailable(context) && $0.isEnabled(context) })
    await browser.refreshDbLibHome()
    #expect(browser.actionResult == "Refreshed · 1 tables" && live.stub.calls.contains("schema"))
    #expect(await model.closeAll())
}

// MARK: Screenshots (opt-in: TEST_RUNNER_SWIFTIUM_SHOTS=1), written to the host's temporary folder.

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor func shot(_ view: some View, size: CGSize, name: String, folder named: String = "N6-ui-shots", scheme: ColorScheme = .light) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: named, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let content = view.frame(width: size.width, height: size.height).environment(\.colorScheme, scheme)
    #if os(macOS)
    let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    let host = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)))
    window.contentView = host
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(1500))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    try #require(rep.representation(using: .png, properties: [:])).write(to: folder.appending(path: name + ".png"))
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    window.frame = .init(origin: .zero, size: size); window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
    window.rootViewController = UIHostingController(rootView: content.background(Color(uiColor: .systemBackground)))
    window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
    try await Task.sleep(for: .milliseconds(1500))
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    try #require(image.pngData()).write(to: folder.appending(path: name + ".png"))
    #endif
}
let shotsEnabled = ProcessInfo.processInfo.environment["SWIFTIUM_SHOTS"] == "1"
#if os(macOS)
let shotPlatform = "mac"; private let settingsSize = CGSize(width: 720, height: 650)
#else
let shotPlatform = "ipad"; private let settingsSize = CGSize(width: 720, height: 760)
#endif

@MainActor private func settingsPage(_ settings: LibrarySettingsModel) -> some View {
    #if os(macOS)
    LibrarySettingsView(model: settings) { _ in }
    #else
    NavigationStack { LibrarySettingsView(model: settings) { _ in }.navigationTitle("Libraries").navigationBarTitleDisplayMode(.inline) }
    #endif
}

@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func librarySettingsLiveDatabaseScreenshots() async throws {
    #if os(macOS)
    // The sandboxed Mac host cannot listen for the fake server: the session's connected status is injected as reported.
    let (settings, server, entry, root) = try await liveLibrary(server: false)
    settings.openLive = { _, _, _, _ in throw DatabaseConnectionError(status: .connected(host: "127.0.0.1", database: "parts", time: .now, tables: 2, rows: 3, encrypted: false)) }
    #else
    let (settings, server, entry, root) = try await liveLibrary()
    #endif
    settings.selection = entry.id
    await settings.allowUnencrypted(entry, true)
    try await shot(settingsPage(settings), size: settingsSize, name: "N6-ui-\(shotPlatform)-settings-connected")
    await finish(settings, server, entry, root)

    let folder = FileManager.default.temporaryDirectory.appending(path: "n6-ui-" + UUID().uuidString, directoryHint: .isDirectory)
    let failing = try stubLiveDbLib(in: folder, failing: unreachable), offline = LibrarySettingsModel(url: folder.appending(path: "libraries.json"))
    offline.catalogStore = failing.store
    await offline.add([failing.source])
    let stale = try #require(offline.libraries.first?.library)
    offline.selection = stale.id
    await offline.connectIfNeeded(stale.id)
    try await shot(settingsPage(offline), size: settingsSize, name: "N6-ui-\(shotPlatform)-settings-failed")
    await finish(offline, nil, stale, folder)

    let (trusting, _, pending, trustRoot) = try await liveLibrary(server: false)
    trusting.selection = pending.id
    trusting.openLive = { _, _, _, _ in throw DatabaseConnectionError(status: .needsCertificateTrust(fingerprint: "3f9a07c2d41be85a6c0e9f12b7d3a8e45c61f0b29a7e4d8c13b56f2e0a9d7c41")) }
    await trusting.allowUnencrypted(pending, true)
    try await shot(settingsPage(trusting), size: settingsSize, name: "N6-ui-\(shotPlatform)-settings-trust")
    await finish(trusting, nil, pending, trustRoot)
}
