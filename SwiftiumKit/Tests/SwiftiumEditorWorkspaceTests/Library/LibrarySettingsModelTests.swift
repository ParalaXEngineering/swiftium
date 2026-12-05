import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import SwiftiumEditorWorkspace

private func breakLibraryBookmark(_ configURL: URL, role: LibraryLocationRole) throws {
    var config = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
    var entries = try #require(config["entries"] as? [[String: Any]])
    var locations = try #require(entries[0]["locations"] as? [String: Any])
    var location = try #require(locations[role.rawValue] as? [String: Any])
    location["bookmark"] = Data("invalid bookmark fixture".utf8).base64EncodedString()
    locations[role.rawValue] = location; entries[0]["locations"] = locations; config["entries"] = entries
    try JSONSerialization.data(withJSONObject: config).write(to: configURL)
}

private actor LibraryAcquisitionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var reached = false
    func pause() async { reached = true; await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor @Test(.isolatedSettings) func dbLibConfigureAndOpenReloadsIdleMetadataAndRetriesRepairedBinding() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let picked = root.appending(path: "Picked.DbLib")
    try FileManager.default.createSymbolicLink(at: picked, withDestinationURL: source)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json")), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await model.openFile(picked)
    let metadata = try #require(model.catalogs.values.first)
    #expect(metadata.pickedURL == picked && metadata.url.path == DocumentStore.locator(source.path) && metadata.session == nil)
    let entry = try await settings.configure(metadata.pickedURL)
    #expect(entry.locations[.source] == picked.path && !entry.enabled)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await settings.open(entry.id, in: model)
    let bound = try #require(model.catalogs.values.first)
    #expect(bound !== metadata && metadata.isClosed && bound.summary?.counts == [3])
    #expect(await model.closeAll())
    let original = try Data(contentsOf: source), text = try #require(String(data: original, encoding: .windowsCP1252))
    try #require(text.replacingOccurrences(of: "FieldType=0", with: "FieldType=1").data(using: .windowsCP1252)).write(to: source)
    let incompatible = try #require(await model.openCatalog(source, backingCatalog: catalog))
    #expect(incompatible.session == nil && incompatible.dbLibIssue != nil)
    try original.write(to: source)
    let repaired = try #require(await model.openCatalog(source, backingCatalog: catalog))
    #expect(repaired !== incompatible && incompatible.isClosed && repaired.summary?.counts == [3])
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func librarySettingsReportsEveryOptionalFolderIssueInTheRequestingBrowser() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), settings = LibrarySettingsModel(url: config), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    let entry = try await settings.configure(source)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    let geometry = root.appending(path: "geometry", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: geometry, withIntermediateDirectories: true)
    await settings.setLocation(entry.id, role: .libraryRoot, url: geometry)
    await settings.setLocation(entry.id, role: .catalogFolder, url: root)
    try FileManager.default.removeItem(at: geometry)
    try breakLibraryBookmark(config, role: .catalogFolder)
    await settings.reload(); settings.notice = "old notice"
    await model.openFile(source)
    let browser = try #require(model.catalogs.values.first)
    #expect(browser.summary?.counts == [3])
    #expect(browser.operationError?.contains("Library folder access") == true && browser.operationError?.contains("Catalog save folder access") == true)
    #expect(model.error?.contains("Library folder access") == true && model.error?.contains("Catalog save folder access") == true)
    #expect(settings.notice?.contains("old notice") == false)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func fileOpenDbLibUsesFreshPickWhenItsBookmarkRefreshCannotPersist() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), settings = LibrarySettingsModel(url: config), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    let entry = try await settings.configure(source)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    let external = try LibraryRegistry(url: config)
    try await external.setEnabled(entry.id, enabled: true)
    let changed = try Data(contentsOf: config)
    await model.openFile(source)
    #expect(model.catalogs.values.first?.summary?.counts == [3])
    #expect(model.error?.contains("Saved source access could not be updated") == true)
    #expect(try Data(contentsOf: config) == changed)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func dbLibCancellationDuringActualOwnerAcquisitionClosesAndReleasesItsOwner() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore(), scopes = SecurityScopes(), gate = LibraryAcquisitionGate()
    let browser = CatalogViewModel(url: source, backingCatalog: catalog, store: store, scopes: scopes)
    browser.acquisitionCheckpoint = { await gate.pause() }
    let loading = Task { await browser.load() }
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await gate.reached), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await gate.reached)
    loading.cancel(); await gate.resume(); await loading.value
    #expect(browser.isClosed && !browser.closeInProgress && browser.dbLibIssue == nil)
    #expect(await browser.close())
    let reopened = CatalogViewModel(url: source, backingCatalog: catalog, store: store, scopes: scopes)
    await reopened.load()
    #expect(reopened.session != nil && reopened.summary?.counts == [3])
    #expect(await reopened.close())
}

@MainActor @Test(.isolatedSettings) func fileOpenDbLibDoesNotRegisterAndFreshPickRepairsSourceWithVisibleCatalogFallback() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), settings = LibrarySettingsModel(url: config)
    let unregistered = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await unregistered.openFile(source)
    #expect(unregistered.catalogs.values.first?.dbLib != nil && unregistered.catalogs.values.first?.session == nil)
    #expect(settings.libraries.isEmpty && !FileManager.default.fileExists(atPath: config.path))
    #expect(await unregistered.closeAll())
    let entry = try await settings.configure(source)
    #expect(!entry.enabled)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    try breakLibraryBookmark(config, role: .source)
    await settings.reload()
    let recovered = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await recovered.openFile(source)
    #expect(recovered.catalogs.values.first?.summary?.counts == [3] && recovered.error == nil)
    #expect(settings.libraries.first?.library.id == entry.id && settings.libraries.first?.library.enabled == false)
    #expect(await recovered.closeAll())
    try breakLibraryBookmark(config, role: .catalog)
    await settings.reload()
    let unavailable = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await unavailable.openFile(source)
    let browser = try #require(unavailable.catalogs.values.first)
    #expect(browser.dbLib != nil && browser.session == nil && browser.dbLibIssue?.contains("Local SQLite") == true)
    #expect(unavailable.error?.contains("Local SQLite") == true)
    #expect(await unavailable.closeAll())
    try FileManager.default.removeItem(at: source)
    let missing = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await settings.open(entry.id, in: missing)
    #expect(missing.error?.contains("Source library access") == true && missing.catalogs.isEmpty)
}

@MainActor @Test(.isolatedSettings) func fileOpenDbLibKeepsReadableMappingsWhenSettingsAreCorrupt() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), corrupt = Data("broken settings".utf8)
    try corrupt.write(to: config)
    let settings = LibrarySettingsModel(url: config), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await model.openFile(source)
    let browser = try #require(model.catalogs.values.first)
    #expect(browser.dbLib != nil && browser.session == nil && browser.dbLibIssue?.contains("settings could not be loaded") == true)
    #expect(model.error != nil)
    #expect(try Data(contentsOf: config) == corrupt)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func librarySettingsOpensRegisteredGeneratedSymbolFootprintAndIntegratedLibraries() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func le(_ value: Int, _ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    func name(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + [UInt8(text.utf8.count)] + Array(text.utf8) }
    let symbol = Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=S")),
        ("S/Data", props("|RECORD=1|LIBREFERENCE=S|PARTCOUNT=2") + props("|RECORD=13|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=10")),
    ]).bytes)
    let sch = root.appending(path: "S.SchLib"), pcb = root.appending(path: "F.PcbLib"), integrated = root.appending(path: "I.IntLib")
    try symbol.write(to: sch)
    let prefix = [UInt8(1)] + le(0, 2) + le(65535, 2) + le(65535, 2) + le(65535, 2) + le(-1)
    let track = [UInt8(4)] + le(33) + prefix + [10, 20, 30, 40, 50].flatMap { le($0) }
    try Data(TestCFB([
        ("FileHeader", le(27) + [27] + Array("PCB 6.0 Binary Library File".utf8)),
        ("Library/Data", props("|KIND=Protel_Advanced_PCB_Library|LAYER1NAME=Top|LAYER1ID=1") + le(1) + name("FP")),
        ("SectionKeys", le(1) + name("FP") + name("FP")), ("FP/Data", name("FP") + track), ("FP/Header", le(1)), ("FP/Parameters", props("|PATTERN=FP")),
    ]).bytes).write(to: pcb)
    let xref = le(1) + name("S") + name(":\\SchLib\\0.schlib") + le(1) + name("fixture") + name("S.SchLib") + le(0)
    try Data(TestCFB([
        ("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0]), ("SchLib/0.schlib", [0] + Array(symbol)),
    ]).bytes).write(to: integrated)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json")), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings)
    await settings.add([sch, pcb, integrated])
    #expect(settings.libraries.count == 3 && settings.libraries.allSatisfy { $0.library.enabled })
    for status in settings.libraries {
        await settings.open(status.library.id, in: model)
        let tab = try #require(model.selectedTab)
        if status.library.kind == .intlib {
            let browser = try #require(model.catalogs[tab])
            #expect(browser.entries.count == 1 && browser.listing?.integratedComponents?.count == 1)
        } else {
            let viewer = try #require(model.libraryViewers[tab])
            let deadline = ContinuousClock.now + .seconds(5)
            while viewer.scene == nil && viewer.error == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(viewer.scene?.objects.isEmpty == false && viewer.items.count == 1, "\(viewer.error ?? "Missing library scene")")
        }
    }
    #expect(model.projects.count == 2 && model.catalogs.count == 1)
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func dbLibUnconfiguredAndMismatchedMetadataTabsCloseWithoutCatalogWork() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore(), scopes = SecurityScopes()
    let unconfigured = CatalogViewModel(url: source, store: store, scopes: scopes)
    await unconfigured.load()
    #expect(unconfigured.dbLib?.tables.count == 1 && unconfigured.session == nil && !unconfigured.canEdit)
    #expect(await unconfigured.close())
    let text = try #require(String(data: Data(contentsOf: source), encoding: .windowsCP1252))
    try #require(text.replacingOccurrences(of: "FieldType=0", with: "FieldType=1").data(using: .windowsCP1252)).write(to: source)
    let incompatible = CatalogViewModel(url: source, backingCatalog: catalog, store: store, scopes: scopes)
    await incompatible.load()
    #expect(incompatible.dbLib != nil && incompatible.dbLibIssue != nil && incompatible.session == nil && !incompatible.canEdit)
    #expect(await incompatible.close())
    #expect(!incompatible.closeInProgress && incompatible.isClosed)
}

@MainActor @Test(.isolatedSettings) func dbLibAndRawSQLiteShareOneSessionAndSaveFolderChecksBackingFile() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let definitionFolder = root.appending(path: "definitions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: definitionFolder, withIntermediateDirectories: true)
    let movedSource = definitionFolder.appending(path: "SQL.DbLib"); try FileManager.default.moveItem(at: source, to: movedSource)
    let scopes = SecurityScopes(), store = DocumentStore()
    let raw = CatalogViewModel(url: catalog, store: store, scopes: scopes)
    let db = CatalogViewModel(url: movedSource, backingCatalog: catalog, store: store, scopes: scopes)
    await raw.load(); await db.load()
    let session = try #require(raw.session)
    #expect(db.session === session && db.name == "SQL.DbLib")
    let page = try await session.page("", limit: 1), row = try #require(page.rows.first)
    var cells = row.record.cells; cells[1] = .text("edited through alias")
    _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells)], base: page.snapshot)
    await db.grantCatalogFolder(root.appending(path: "unrelated", directoryHint: .isDirectory))
    #expect(db.operationError != nil && !db.catalogFolderGranted)
    // The DbLib's own folder is a grant too (a mapping save writes it), but not the catalog's.
    await db.grantCatalogFolder(definitionFolder)
    #expect(db.operationError == nil && !db.catalogFolderGranted)
    await db.grantCatalogFolder(root)
    #expect(db.operationError == nil && db.catalogFolderGranted)
    #expect(await raw.close())
    #expect(await session.state().undoCount == 1)
    #expect(await CatalogCloseCoordinator.prepare([db]) { _ in .discard })
}

@MainActor @Test(.isolatedSettings) func librarySettingsRemovalKeepsLiveEditedGrantsAndRebindingDoesNotDetachWork() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json")), scopes = SecurityScopes(), board = BoardViewModel(scopes: scopes)
    await settings.add([source])
    let entry = try #require(settings.libraries.first?.library)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await settings.setLocation(entry.id, role: .catalogFolder, url: root)
    await settings.open(entry.id, in: board)
    let tab = try #require(board.selectedTab), browser = try #require(board.catalogs[tab]), session = try #require(browser.session)
    // Container-local fixtures need no OS grant; inject the same lease used by a real picker.
    let grantOwner = DocumentStore.Owner.make(); scopes.hold(root, for: grantOwner); scopes.share(covering: catalog.path, for: browser.owner); scopes.release(grantOwner)
    let page = try await session.page("", limit: 1), row = try #require(page.rows.first)
    var cells = row.record.cells; cells[1] = .text("retained dirty work")
    _ = try await session.apply([.edit(key: row.record.key, prior: row.record.cells, cells: cells)], base: page.snapshot)
    let other = root.appending(path: "other.sqlite"); try FileManager.default.copyItem(at: catalog, to: other)
    await settings.clearLocation(entry.id, role: .catalog)
    #expect(browser.session === session && scopes.owners(of: root).contains(browser.owner))
    #expect(await session.state().undoCount == 1)
    await settings.setLocation(entry.id, role: .catalog, url: other)
    await settings.open(entry.id, in: board)
    #expect(board.catalogs[tab] === browser && browser.session === session)
    #expect(browser.operationError?.contains("Close this tab") == true)
    #expect(browser.backingCatalogURL.map { DocumentStore.locator($0.path) } == DocumentStore.locator(catalog.path))
    #expect(await session.state().undoCount == 1)
    await settings.setEnabled(entry, false); await settings.remove(entry)
    #expect(scopes.owners(of: root).contains(browser.owner))
    #expect(await session.state().undoCount == 1 && board.catalogs[tab] === browser)
    #expect(await CatalogCloseCoordinator.prepare([browser]) { _ in .discard })
    #expect(await board.closeAll(prepared: true))
    #expect(scopes.owners(of: root).isEmpty)
}

@MainActor @Test(.isolatedSettings) func librarySettingsUnavailableOptionalRootStillOpensAndReloadRecoversExternalChange() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "libraries.json"), settings = LibrarySettingsModel(url: config), board = BoardViewModel(scopes: SecurityScopes())
    await settings.add([source]); let entry = try #require(settings.libraries.first?.library)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    let optional = root.appending(path: "geometry", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: optional, withIntermediateDirectories: true)
    await settings.setLocation(entry.id, role: .libraryRoot, url: optional)
    try FileManager.default.removeItem(at: optional)
    await settings.open(entry.id, in: board)
    #expect(board.catalogs.values.first?.session != nil && settings.notice?.contains("relinking") == true)
    let external = try LibraryRegistry(url: config); try await external.setEnabled(entry.id, enabled: false)
    await settings.setEnabled(entry, true)
    #expect(settings.error != nil)
    await settings.reload()
    #expect(settings.error == nil && settings.libraries.first?.library.enabled == false)
    #expect(await board.closeAll())
}

@MainActor @Test(.isolatedSettings) func librarySettingsOpenUpgradesSharedLibraryRootToWritableSaveFolder() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json")), scopes = SecurityScopes()
    var observedReadonlyRoot = false
    settings.startLocationAccess = { url in
        if DocumentStore.locator(url.path) == DocumentStore.locator(root.path), !scopes.owners(of: url).isEmpty {
            observedReadonlyRoot = !scopes.isWritable(url)
        }
        return true
    }
    await settings.add([source]); let entry = try #require(settings.libraries.first?.library)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await settings.setLocation(entry.id, role: .libraryRoot, url: root)
    let model = BoardViewModel(scopes: scopes, librarySettings: settings)
    let canonicalRoot = root.resolvingSymlinksInPath(), canonicalSource = source.resolvingSymlinksInPath(), canonicalCatalog = catalog.resolvingSymlinksInPath()
    await settings.open(entry.id, in: model)
    let readOnly = try #require(model.catalogs.values.first)
    #expect(readOnly.session != nil && !readOnly.catalogFolderGranted)
    #expect(!scopes.isWritable(canonicalCatalog))
    #expect(await model.closeAll())
    await settings.setLocation(entry.id, role: .catalogFolder, url: root)
    await settings.open(entry.id, in: model)
    let browser = try #require(model.catalogs.values.first)
    #expect(browser.session != nil && browser.libraryRoot != nil && browser.catalogFolderGranted)
    #expect(observedReadonlyRoot)
    #expect(scopes.isWritable(canonicalRoot) && !scopes.isWritable(canonicalCatalog) && !scopes.isWritable(canonicalSource))
    #expect(scopes.owners(of: canonicalRoot).contains(browser.owner))
    await settings.remove(entry)
    #expect(scopes.isWritable(canonicalRoot) && scopes.owners(of: canonicalRoot).contains(browser.owner))
    #expect(await model.closeAll())
    #expect(scopes.owners(of: canonicalRoot).isEmpty)
}
