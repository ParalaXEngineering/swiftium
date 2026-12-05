import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

@MainActor private func catalogWait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

private func catalogSymbol(_ name: String) -> Data {
    func props(_ s: String) -> [UInt8] {
        let bytes = Array((s + "\0").utf8), count = UInt32(bytes.count)
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + bytes
    }
    return Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=\(name)|")),
        ("\(name)/Data", props("|RECORD=1|LIBREFERENCE=\(name)|PARTCOUNT=2|DISPLAYMODECOUNT=1|") + props("|RECORD=41|OWNERINDEX=0|NAME=Value|TEXT=default|") + props("|RECORD=4|OWNERINDEX=0|TEXT==Value|LOCATION.X=0|LOCATION.Y=0|")),
    ]).bytes)
}

private actor CatalogInspectionGate {
    private var released = false
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private func waitForInspection(_ gate: CatalogInspectionGate) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(await gate.entered)
}

@MainActor private func editingWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

@MainActor @Test(.isolatedSettings) func projectCatalogReferencesReuseCanonicalTabsAndKeepDirtyOwnersOnProjectClose() async throws {
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: catalog), integrated = root.appending(path: "Project.IntLib")
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func name(_ value: String) -> [UInt8] { le(value.utf8.count + 1) + [UInt8(value.utf8.count)] + Array(value.utf8) }
    let xref = le(1) + name("S") + name(":\\SchLib\\0.schlib") + le(1) + name("fixture") + name("original.SchLib") + le(0)
    try Data(TestCFB([("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0]),
        ("SchLib/0.schlib", [0] + Array(catalogSymbol("S")))]).bytes).write(to: integrated)
    let projectURL = root.appending(path: "P.PrjPcb")
    try Data("[Design]\n[Document1]\nDocumentPath=SQL.DbLib\n[Document2]\nDocumentPath=Project.IntLib\n".utf8).write(to: projectURL)
    let scopes = SecurityScopes(), settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let model = BoardViewModel(scopes: scopes, librarySettings: settings, store: DocumentStore())
    model.startAccess = { _ in true }
    await settings.add([source])
    let setting = try #require(settings.libraries.first)
    await settings.setLocation(setting.library.id, role: .catalog, url: catalog)
    await model.openProject(root)
    let project = try #require(model.projects.first)
    let references = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    let databaseTab = try #require(references.first { $0.kind == .catalog })
    let libraryTab = try #require(references.first { $0.kind == .integratedLibrary })
    #expect(databaseTab == DocumentTab(catalog: URL(filePath: DocumentStore.locator(source.path)), integrated: false))
    model.open(databaseTab)
    try await catalogWait { model.catalogs[databaseTab]?.isLoading == false }
    let browser = try #require(model.catalogs[databaseTab]), session = try #require(browser.session)
    #expect(browser.backingCatalogURL.map { DocumentStore.locator($0.path) } == DocumentStore.locator(catalog.path))
    await model.openFile(source)
    #expect(model.catalogs[databaseTab] === browser && model.tabs.count { $0 == databaseTab } == 1)
    model.open(libraryTab)
    try await catalogWait { model.catalogs[libraryTab]?.isLoading == false }
    let library = try #require(model.catalogs[libraryTab])
    #expect(library.entries.count == 1 && model.libraryViewers.isEmpty)
    await model.openFile(integrated)
    #expect(model.catalogs[libraryTab] === library && model.tabs.count { $0 == libraryTab } == 1)
    let row = try await session.page("").rows[0]
    _ = try await session.apply([.delete(key: row.record.key, prior: row.record.cells)], base: await session.summary().snapshot)
    try await catalogWait { browser.editState?.undoCount == 1 }
    await model.closeProject(project.url)
    #expect(model.projects.isEmpty && model.catalogs[databaseTab] === browser && !browser.isClosed)
    #expect(await session.state().undoCount == 1)
    #expect(scopes.owners(of: root).contains(browser.owner))
    #expect(await model.closeAll())
}

/// Shell R3: with several projects referencing one DbLib, the open DbLib has one navigator tag (its Component Libraries row), not one
/// per project reference; closing it removes the tab, the browser and the selection.
@MainActor @Test(.isolatedSettings) func openDbLibKeepsOneNavigatorTagAcrossProjectsAndCloseRemovesIt() async throws {
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try CatalogFixture.makeDbLib(for: catalog)
    let body = Data("[Design]\n[Document1]\nDocumentPath=SQL.DbLib\n".utf8)
    try body.write(to: root.appending(path: "P.PrjPcb")); try body.write(to: root.appending(path: "Q.PrjPcb"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: root.appending(path: "libraries.json")), store: DocumentStore())
    model.startAccess = { _ in true }
    await model.openFile(root.appending(path: "P.PrjPcb")); await model.openFile(root.appending(path: "Q.PrjPcb"))
    #expect(model.projects.count == 2)
    let tabs = Set(model.projects.compactMap { project in project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .catalog } })
    let tab = try #require(tabs.first)
    #expect(tabs.count == 1)
    // The builder gives the tag to one row: closed, a reference row (the other reference opens the tab).
    func rows() -> NavigatorRows { model.navigatorRows(.init()) }
    func tagged() -> [NavigatorRow.ID] { rows().all.filter { $0.selection == .document(tab) }.map(\.id) }
    #expect(rows().libraries.isEmpty && tagged().count == 1 && rows().projects.count { $0.opens == .document(tab) } == 1)
    model.open(tab); model.open(tab)
    try await catalogWait { model.catalogs[tab]?.isLoading == false }
    #expect(model.tabs.count { $0 == tab } == 1 && model.catalogs.count == 1 && model.navigatorSelection == .document(tab))
    // Open: the Component Libraries row owns the tag, both references open the tab.
    #expect(tagged() == [.document(tab)] && rows().libraries.first?.id == .document(tab) && rows().projects.count { $0.opens == .document(tab) } == 2)
    await model.closeTab(tab)?.value
    #expect(model.catalogs[tab] == nil && !model.tabs.contains(tab) && model.selectedTab != tab)
    #expect(model.navigatorSelection?.tab != tab && rows().libraries.isEmpty && tagged().count == 1)
    #expect(await model.closeAll())
}

/// A sidebar click on a DbLib reference selects its open tab at once (an idle sessionless one then retries); a failing open leaves a visible error.
@MainActor @Test(.isolatedSettings) func sidebarDbLibReferenceSelectsItsOpenTabAndSurfacesOpenFailures() async throws {
    let catalog = try CatalogFixture.make(), root = catalog.deletingLastPathComponent()
    let source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path); try? FileManager.default.removeItem(at: root) }
    try Data("[Design]\n[Document1]\nDocumentPath=SQL.DbLib\n".utf8).write(to: root.appending(path: "P.PrjPcb"))
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: DocumentStore())
    model.startAccess = { _ in true }
    await model.openProject(root)
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .catalog })
    model.navigatorSelection = .document(tab)
    try await catalogWait { model.catalogs[tab]?.isLoading == false }
    let browser = try #require(model.catalogs[tab])
    #expect(model.selectedTab == tab && browser.isDbLib && browser.session == nil && browser.error == nil)
    // The open idle sessionless DbLib (no Local SQLite) is selected again synchronously, then retried by a safe reopen.
    model.navigatorSelection = .project(project.url)
    #expect(model.selectedTab == nil)
    model.navigatorSelection = .document(tab)
    #expect(model.selectedTab == tab && model.catalogs[tab] === browser)
    try await catalogWait { model.catalogs[tab] !== browser && model.catalogs[tab]?.isLoading == false }
    #expect(browser.isClosed && model.selectedTab == tab)
    // A registered DbLib whose source cannot be read: the click shows the error and selects no tab.
    await model.closeTab(tab)?.value
    #expect(model.catalogs[tab] == nil)
    await settings.add([source])
    // An unreadable fresh source (a navigator click's plain path) falls back to the saved source grant.
    let entry = try #require(settings.libraries.first).library.id
    await settings.open(entry, in: model, freshSource: root.appending(path: "Unreadable.DbLib"))
    let fallback = try #require(model.selectedTab)
    #expect(model.catalogs[fallback]?.isDbLib == true && model.error?.contains("Source library access") != true)
    await model.closeTab(fallback)?.value
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
    model.navigatorSelection = .project(project.url); model.error = nil
    model.navigatorSelection = .document(tab)
    try await catalogWait { model.error != nil }
    #expect(model.error?.contains("Source library access is unavailable") == true)
    #expect(model.selectedTab == nil && model.catalogs[tab] == nil)
    #expect(await model.closeAll())
}

@MainActor @Test func standaloneIntLibKeepsEmbeddedIdentitiesAndClosesPreview() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
    func name(_ s: String) -> [UInt8] { le(s.utf8.count + 1) + [UInt8(s.utf8.count)] + Array(s.utf8) }
    var xref = le(2)
    for index in 0..<2 { xref += name("S") + name(":\\SchLib\\\(index).schlib") + le(1) + name("fixture") + name("original.SchLib") + le(0) }
    let url = root.appending(path: "two.IntLib")
    try Data(TestCFB([
        ("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0]),
        ("SchLib/0.schlib", [0] + Array(catalogSymbol("S"))), ("SchLib/1.schlib", [0] + Array(catalogSymbol("S"))),
    ]).bytes).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(url)
    let tab = try #require(model.selectedTab)
    #expect(tab.kind == .integratedLibrary)
    let browser = try #require(model.catalogs[tab])
    #expect(browser.session != nil && browser.listing?.integratedComponents?.count == 2)
    #expect(browser.entries.count == 2 && Set(browser.entries.compactMap(\.embeddedPath)).count == 2)
    // One record per component; two embedded symbols of one name: each tag says ambiguous, never one of them silently.
    try await catalogWait { browser.page?.rows.count == 2 && browser.pageResolutions.count == 2 }
    #expect(browser.pageResolutions.values.allSatisfy { $0.first?.status == .ambiguous && $0.first?.candidates.count == 2 })
    #expect(await browser.close())
    #expect(browser.preview.scene == nil)
}

@MainActor @Test func intLibEmbeddedItemEditOpensItsLibraryAndSaveRecompilesTheIntLib() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "Lib.IntLib")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: EmbeddedLibrary.file(for: url, stream: "x").deletingLastPathComponent().deletingLastPathComponent())
    }
    try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: LibraryFixture.schematic(), path: "C:\\src\\Parts.SchLib")],
                                          pcbLibraries: [.init(data: LibraryFixture.pcb(), path: "C:\\src\\Pads.PcbLib")]).data.write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(url)
    let browser = try #require(model.selectedTab.flatMap { model.catalogs[$0] })
    let entry = try #require(browser.entries.first { $0.kind == .footprint }), stream = try #require(entry.embeddedPath)
    let before = browser.listing?.sourceFingerprint
    try await catalogWait { browser.page?.rows.isEmpty == false }
    let key = try #require(browser.page?.rows.first?.record.key), snapshot = browser.summary?.snapshot
    browser.selection = key
    // Edit on an embedded item: its embedded library's tab, on the item; Save there writes the IntLib.
    await model.editOriginalLibrary(entry)
    let editor = try #require(model.libraryViewers.values.first)
    await editor.waitUntilLoaded()
    #expect(editor.item?.name == entry.name && EmbeddedLibrary.container(of: URL(filePath: editor.tab.path))?.stream == stream)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); editor.beginProperties(); editor.draft?.fields["Width"] = "8"; await editor.applyDraft()
    #expect(await editor.save())
    #expect(try IntegratedLibrary(contentsOf: url).embeddedData(at: stream) != LibraryFixture.pcb())
    // The open IntLib tab reloads its listing and reads its records again, the selection kept.
    try await catalogWait { browser.listing?.sourceFingerprint != before && browser.summary?.snapshot != snapshot && !browser.isSearching }
    #expect(browser.page?.rows.first?.record.key == key && browser.selection == key)
    try await catalogWait { browser.selected?.record.key == key }
    #expect(await model.closeAll())
}

@MainActor @Test func repickingRepairedCatalogReplacesFailedBrowser() async throws {
    let url = try CatalogFixture.make(), original = try Data(contentsOf: url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try Data("broken".utf8).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(url)
    let tab = try #require(model.selectedTab), failed = try #require(model.catalogs[tab])
    #expect(failed.canRetry)
    try original.write(to: url)
    await model.openFile(url)
    let repaired = try #require(model.catalogs[tab])
    #expect(repaired !== failed && repaired.summary?.counts == [3] && model.tabs.count == 1)
    await model.closeAll()
}

@MainActor @Test func plainProjectFolderWithCatalogFileStillOpensAsProject() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("[Design]\n".utf8).write(to: root.appending(path: "Fixture.PrjPcb"))
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(root)
    #expect(model.catalogs.isEmpty && model.projects.count == 1)
    await model.closeAll()
}

@MainActor @Test func completedCatalogCloseCannotRemoveTheReopenedTabSlot() async throws {
    let url = try CatalogFixture.make(), gate = CatalogInspectionGate()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(url)
    let tab = try #require(model.selectedTab), old = try #require(model.catalogs[tab])
    model.catalogCloseCheckpoint = { await gate.wait() }
    let close = try #require(model.closeTab(tab))
    try await waitForInspection(gate)
    #expect(old.isClosed)
    await model.openCatalog(url)
    let replacement = try #require(model.catalogs[tab])
    #expect(replacement !== old && model.tabs.contains(tab))
    await gate.release(); await close.value
    #expect(model.catalogs[tab] === replacement && model.tabs.contains(tab))
    await model.closeAll()
}

@MainActor @Test func reopeningCatalogDuringCloseWaitsThenCreatesANewBrowser() async throws {
    let url = try CatalogFixture.make(), gate = CatalogInspectionGate()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: SecurityScopes())
    await model.openFile(url)
    let tab = try #require(model.selectedTab), old = try #require(model.catalogs[tab])
    try await catalogWait { !old.isSearching }
    old.inspectionCheckpoint = { await gate.wait() }
    old.selection = old.page?.rows.first?.record.key
    try await waitForInspection(gate)
    let close = try #require(model.closeTab(tab))
    try await catalogWait { old.closeInProgress }
    var started = false, finished = false
    let reopen = Task {
        started = true
        await model.openCatalog(url)
        finished = true
    }
    try await catalogWait { started }
    #expect(!finished && model.catalogs[tab] === old)
    await gate.release(); await reopen.value; await close.value
    #expect(model.catalogs[tab] !== old && model.tabs.contains(tab) && model.selectedTab == tab)
    #expect(model.catalogs[tab]?.summary?.counts == [3])
    await model.closeAll()
}

/// A record is its key and MPN (here the Unmapped column mapped as Manufacturer Part Number), never its row number: the component page's identity.
/// (D2: replaces the bottom card test; the Symbol / Footprint open targets went with the card.)
@MainActor @Test func recordIdentityShowsKeyAndMPNWithoutRowNumber() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let section: [String: Any] = ["name": "FieldMap9", "options": [["Options", "FieldName=Parts.Unmapped|TableNameOnly=Parts|FieldNameOnly=Unmapped|FieldType=1|ParameterName=Manufacturer Part Number|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self)
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib'; UPDATE Parts SET Unmapped='MPN-'||__swiftium_id;")
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    let record = try #require(browser.selected)
    browser.openComponent(record.record.key)
    let identity = try #require(browser.component?.identity)
    #expect(record.record.key.row == 7 && identity.key == "DUP" && identity.mpn == "MPN-7")
    #expect(!String(describing: identity).contains("Row") && browser.referenceTags(for: record).map(\.name) == ["S", "FP", "ALT"])
    // The old card hid an MPN bound to the key column; the page shows it (ComponentDetailTests pins identity mpn == key there), so that case is not repeated here.
    let plain = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: plain.deletingLastPathComponent()) }
    let other = CatalogViewModel(url: plain, store: DocumentStore(), scopes: SecurityScopes())
    await other.load(); try await catalogWait { !other.isSearching }
    #expect(await browser.close()); #expect(await other.close())
    // The Records bottom bar's cluster (sql-gui-r2): Open, Add, Import, Delete (Duplicate and Sync live on the component pages).
    let board = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let opened = try #require(await board.openCatalog(plain))
    try await catalogWait { opened.page != nil && !opened.isSearching }
    opened.selection = opened.page?.rows.first?.record.key
    try await catalogWait { opened.selected != nil }
    let cluster = ["catalog.open", "catalog.add", "catalog.importSupplier", "catalog.delete"]
    #expect(EditorCommand.cluster(CommandContext(model: board)).map(\.id) == cluster)
    // Up / Down walk the visible rows, clamped at both ends; no selection starts at the first.
    let keys = opened.visibleRows.map(\.record.key)
    #expect(keys.count > 1)
    opened.selection = nil; opened.moveSelection(by: 1); #expect(opened.selection == keys.first)
    opened.moveSelection(by: -1); #expect(opened.selection == keys.first)
    opened.moveSelection(by: 1); #expect(opened.selection == keys[1])
    for _ in keys { opened.moveSelection(by: 1) }
    #expect(opened.selection == keys.last)
    await board.closeAll()
}

/// L4a: the DbLib navigator model lists tables with counts, the End of life
/// smart view filters the loaded page, and an item's "used by" list names its records and reveals one.
/// A users request waiting on the uses scan must not keep the tab's close from finishing (the wait loop ends on close).
/// ponytail: no seam slows the real scan, so the close races it; the test still hangs on the old loop whenever the close wins.
@MainActor @Test func closeFinishesWhileAUsersRequestWaitsOnTheUsesScan() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let browser = try #require(await model.openCatalog(source, backingCatalog: catalog))
    try await catalogWait { browser.summary != nil }
    let tab = try #require(model.selectedTab)
    browser.requestUsers(of: "s", kind: .symbol, file: "PART.SchLib")
    await model.closeTab(tab)?.value
    #expect(model.catalogs[tab] == nil)
}

@MainActor @Test func dbLibNavigatorListsSmartViewsAndUsedBy() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    // An implicit Lifecycle column binds the role.
    let column: [String: Any] = ["name": "Lifecycle", "ordinal": 11, "type": "varchar", "max_length": 255, "nullable": true, "collation": "SQL_Latin1_General_CP1_CI_AI", "codepage": 1252]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: column), as: UTF8.self)
    try CatalogFixture.execute(catalog, sql: "ALTER TABLE Parts ADD COLUMN \"Lifecycle\" TEXT; UPDATE Parts SET Lifecycle = CASE __swiftium_id WHEN 7 THEN ' Obsolete' WHEN 11 THEN 'Active' ELSE 'nrnd' END; UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json('\(json)')) WHERE key='tables';")
    let store = DocumentStore(), scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(source, backingCatalog: catalog))
    // A DbLib opens on Home: no rows until a table is picked.
    try await catalogWait { browser.summary != nil }
    browser.tableIndex = 0
    try await catalogWait { browser.page != nil && !browser.isSearching }
    // Nothing scans the records until a group asks (R1): no uses.
    #expect(browser.referenceUses == nil)
    browser.requestUses()
    try await catalogWait { browser.referenceUses != nil && browser.useIndex != nil }
    #expect(browser.summary?.tables.map(\.name) == ["Parts"] && browser.summary?.counts == [3])
    // End of life keeps ' Obsolete' (trimmed) and 'nrnd' (case-insensitive), not Active; the same row again keeps it, the table row clears it.
    #expect(browser.hasLifecycle)
    browser.showSmartView(.endOfLife)
    #expect(browser.visiblePage == .records && browser.visibleRows.map(\.record.key.row) == [7, 15])
    browser.showSmartView(.endOfLife)
    #expect(browser.visibleRows.map(\.record.key.row) == [7, 15])
    // Showing the view drops selected records it hides (row 11 is Active) and keeps the others; clearing it keeps the rest.
    browser.smartView = nil
    let keys = browser.visibleRows.map(\.record.key), hidden = try #require(keys.first { $0.row == 11 }), shown = try #require(keys.first { $0.row == 7 })
    browser.selectedKeys = [hidden, shown]
    browser.showSmartView(.endOfLife)
    #expect(browser.selectedKeys == [shown] && browser.selection == shown)
    browser.smartView = nil
    #expect(browser.selectedKeys == [shown] && browser.visibleRows.count == 3)
    // The navigator selection is the shown row: smart view, else table; the table row clears the view; a Home click goes Home.
    let tab = try #require(model.selectedTab)
    model.navigatorSelection = .smartView(tab, .endOfLife)
    #expect(model.navigatorSelection == .smartView(tab, .endOfLife) && browser.smartView == .endOfLife)
    model.navigatorSelection = .catalogTable(tab, 0)
    #expect(model.navigatorSelection == .catalogTable(tab, 0) && browser.smartView == nil)
    browser.showingPreview = true
    #expect(model.navigatorSelection == .document(tab))
    model.navigatorSelection = .catalogTable(tab, 0)
    #expect(model.navigatorSelection == .catalogTable(tab, 0) && !browser.showingPreview)
    model.navigatorSelection = .document(tab)
    #expect(browser.visiblePage == .home && model.navigatorSelection == .document(tab))
    browser.browserPage = .records
    #expect(browser.brokenLinkRecords.isEmpty)
    // Used by: counts only until an item opens; then item and file names match case-insensitively, each record once.
    #expect(browser.useRecords.isEmpty && browser.uses(of: "s", kind: .symbol, file: "PART.SchLib").isEmpty)
    browser.requestUsers(of: "s", kind: .symbol, file: "PART.SchLib")
    try await catalogWait { browser.usersLoaded(of: "S", kind: .symbol, file: "part.SchLib") }
    #expect(browser.useRecords.count == 1)
    let users = browser.uses(of: "s", kind: .symbol, file: "PART.SchLib")
    #expect(users.map(\.id.row) == [7, 11] && users.map(\.key) == ["DUP", "DUP"] && users.map(\.mpn) == ["DUP", "DUP"])
    #expect(browser.uses(of: "S", kind: .footprint, file: "part.SchLib").isEmpty)
    // Collapsing the catalog group does not cancel or block an item's users fetch.
    browser.requestUsers(of: "s", kind: .footprint, file: "PART.SchLib")
    browser.navigatorGroup(.catalog, open: false)
    try await catalogWait { browser.usersLoaded(of: "S", kind: .footprint, file: "part.SchLib") }
    // Granted root: broken links are page-scoped.
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let generation = browser.listingGeneration
    await browser.grantRoot(root)
    // A grant bumps the generation the expanded rows' load follows.
    #expect(browser.listingGeneration == generation + 1)
    try await catalogWait { browser.pageResolutions.count == 3 }
    #expect(browser.brokenLinkRecords.map(\.row).sorted() == [7, 11, 15])
    #expect(browser.brokenLinkHelp(for: try #require(browser.page?.rows.first { $0.record.key.row == 7 })).hasPrefix("Broken link"))
    // A used-by row reveals its record by record key (not the first DUP row): searched by key, then selected once on the page.
    browser.reveal(users[1])
    try await catalogWait { browser.selected?.record.key.row == 11 && !browser.isSearching }
    #expect(browser.query == "DUP" && browser.selection == users[1].id && browser.operationError == nil && browser.pendingReveal == nil)
    #expect(await model.closeAll())
}

@MainActor @Test func quitLikeBatchWithALateLeasePreservesTwoModelsTabsAndGrants() async throws {
    let aURL = try CatalogFixture.make(), bURL = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: aURL.deletingLastPathComponent()); try? FileManager.default.removeItem(at: bURL.deletingLastPathComponent()) }
    let a = BoardViewModel(scopes: SecurityScopes()), b = BoardViewModel(scopes: SecurityScopes())
    await a.openCatalog(aURL); await b.openCatalog(bURL)
    let first = try #require(a.catalogs.values.first), second = try #require(b.catalogs.values.first)
    let firstSession = try #require(first.session), secondSession = try #require(second.session)
    let firstRow = try await firstSession.page("").rows[0], secondRow = try await secondSession.page("").rows[0]
    _ = try await firstSession.apply([.delete(key: firstRow.record.key, prior: firstRow.record.cells)], base: await firstSession.summary().snapshot)
    _ = try await secondSession.apply([.delete(key: secondRow.record.key, prior: secondRow.record.cells)], base: await secondSession.summary().snapshot)
    let aTabs = a.tabs, bTabs = b.tabs
    let lease = try await secondSession.acquireControl(client: "late client")
    var revealed: [CatalogViewModel] = []
    #expect(!(await CatalogCloseCoordinator.prepare([first, second], reveal: { revealed.append($0) }) { _ in .discard }))
    #expect(revealed.last === second)
    #expect(a.tabs == aTabs && b.tabs == bTabs && !first.isClosed)
    try await secondSession.releaseControl(lease)
    #expect(await CatalogCloseCoordinator.prepare([first, second]) { _ in .discard })
    #expect(await a.closeAll(prepared: true)); #expect(await b.closeAll(prepared: true))
}

@MainActor @Test func replacedClosePromptResumesOldDecisionAndDeletedSelectionHasNoError() async throws {
    let url = try CatalogFixture.make(), model = BoardViewModel(scopes: SecurityScopes())
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    await model.openCatalog(url)
    let browser = try #require(model.catalogs.values.first)
    let first = Task { await model.askCatalogClose(browser) }
    try await editingWait { model.closePrompt != nil }
    let prior = model.closePrompt
    let second = Task { await model.askCatalogClose(browser) }
    try await editingWait { model.closePrompt !== prior }
    #expect(await first.value == .cancel)
    model.closePrompt?.finish(.cancel); model.closePrompt = nil
    #expect(await second.value == .cancel)
    try await editingWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await editingWait { browser.selected != nil }
    await browser.deleteSelected()
    try await editingWait { !browser.isSearching && browser.selection == nil }
    #expect(browser.error == nil)
    #expect(await CatalogCloseCoordinator.prepare([browser]) { _ in .discard })
    await model.closeAll(prepared: true)
}
