import Foundation
import AltiumFormats
import SwiftiumEditor
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

@MainActor private func catalogWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}

@MainActor @Test func catalogBrowserUsesSharedPagesSortSearchSelectionAndDiagnostics() async throws {
    let url = try CatalogFixture.make(extraRows: 250), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: store, scopes: scopes)
    await browser.load()
    try await catalogWait { !browser.isSearching }
    #expect(browser.summary?.counts == [253] && browser.table?.name == "Parts")
    // Every row at once: no Previous / Next (owner 2026-11-22).
    #expect(browser.page?.shown == 253 && browser.page?.total == 253 && browser.page?.nextOffset == nil)
    let session = try #require(browser.session)
    let expected = try await session.page("", schema: "dbo", table: "Parts", mode: .unicodeFolded, limit: .max)
    #expect(browser.page?.rows.map(\.record.key) == expected.rows.map(\.record.key))
    browser.sortColumn = "Stock"; browser.descending = true
    try await catalogWait { !browser.isSearching }
    #expect(browser.page?.rows.first?.record.cells[8] == .integer(265))
    // Q5: folding is ASCII-only, so "CAF" finds "Café".
    browser.query = "not present"; browser.query = "CAF"
    try await catalogWait { !browser.isSearching }
    #expect(browser.page?.total == 1)
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    #expect(browser.selected?.record.key.row == 7)
    #expect(browser.selected?.diagnostics.contains { $0.contains("Duplicate natural key") } == true)
    #expect(browser.resolutions.isEmpty)
    #expect(CatalogViewModel.display(.null) == "NULL")
    #expect(CatalogViewModel.display(.text("NULL")) == "\"NULL\"")
    #expect(CatalogViewModel.display(.text("")) == "\"\"")
    #expect(await browser.close())
}

@MainActor @Test func closedCatalogBrowserDropsDebouncedAndLateResults() async throws {
    let url = try CatalogFixture.make(extraRows: 1000), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: store, scopes: scopes)
    holdCatalogGrant(url, scopes: scopes, owner: browser.owner)
    await browser.load()
    browser.query = "PART-999"
    #expect(await browser.close())
    let page = browser.page?.rows.map(\.record.key)
    try await Task.sleep(for: .milliseconds(250))
    #expect(browser.page?.rows.map(\.record.key) == page)
    #expect(scopes.owners(of: url).isEmpty)
    await #expect(throws: (any Error).self) { try await store.catalog(at: url, for: browser.owner) }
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

@MainActor @Test func catalogPreviewUsesMappedParametersAndCancelsWithSelection() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    await browser.grantRoot(root)
    try await catalogWait { !browser.isResolving }
    let symbol = try #require(browser.resolutions.first { $0.reference.kind == .symbol })
    #expect(symbol.status == .found)
    #expect(browser.resolutions.contains { $0.status == .missing })
    browser.show(symbol)
    try await catalogWait { !browser.preview.isLoading }
    #expect(browser.preview.scene?.objects.contains { if case let .text(text) = $0.geometry { text.text == "Café" } else { false } } == true)
    #expect(browser.preview.controls.fitAll)
    browser.show(symbol); browser.selection = nil
    try await Task.sleep(for: .milliseconds(100))
    #expect(browser.preview.scene == nil && !browser.showingPreview)
    #expect(await browser.close())
}


@MainActor @Test func catalogCategoryChangeCancelsPriorSearchAndShowsEmptyCategory() async throws {
    let url = try CatalogFixture.make(extraRows: 250)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let names = ["MPN", "Value", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate", "Stock", "Unmapped"]
    try CatalogFixture.execute(url, sql: "CREATE TABLE Empty(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT," + names.map { "\"\($0)\" \($0 == "Stock" ? "INTEGER" : "TEXT")" }.joined(separator: ",") + ") STRICT;")
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$[#]',json_set(json_extract(value,'$[0]'),'$.name','Empty')) WHERE key='tables';")
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load()
    browser.query = "PART"; browser.tableIndex = 1
    try await catalogWait { !browser.isSearching }
    #expect(browser.summary?.counts == [253, 0])
    #expect(browser.table?.name == "Empty" && browser.page?.total == 0 && browser.page?.rows.isEmpty == true)
    #expect(browser.selected == nil)
    #expect(await browser.close())
}


@MainActor @Test func failedCatalogBrowserReleasesItsOwnerAndFileGrant() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "catalog.sqlite")
    try Data("broken".utf8).write(to: url)
    let scopes = SecurityScopes(), store = DocumentStore()
    let browser = CatalogViewModel(url: url, store: store, scopes: scopes)
    holdCatalogGrant(url, scopes: scopes, owner: browser.owner)
    await browser.load()
    #expect(browser.error != nil && !browser.isLoading && browser.session == nil)
    #expect(scopes.owners(of: url).isEmpty)
    await #expect(throws: (any Error).self) { try await store.catalog(at: url, for: browser.owner) }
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
@MainActor private func holdCatalogGrant(_ url: URL, scopes: SecurityScopes, owner: DocumentStore.Owner) {
    let pending = DocumentStore.Owner.make()
    scopes.hold(url, for: pending)
    scopes.share(covering: url.path, for: owner)
    scopes.release(pending)
    #expect(scopes.owners(of: url).contains(owner))
}

@MainActor @Test func grantingRootDuringInspectionKeepsTheSelectedRecord() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent(), gate = CatalogInspectionGate()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.inspectionCheckpoint = { await gate.wait() }
    browser.selection = browser.page?.rows.first?.record.key
    try await waitForInspection(gate)
    await browser.grantRoot(root)
    #expect(browser.selection != nil && browser.selected == nil)
    await gate.release()
    try await catalogWait { browser.selected != nil && !browser.isResolving }
    #expect(browser.selected?.record.key == browser.selection)
    #expect(browser.resolutions.contains { $0.status == .found })
    #expect(await browser.close())
}

@MainActor @Test func concurrentBrowserCloseWaitsForInspectionAndReleasesItsHeldGrant() async throws {
    let url = try CatalogFixture.make(), gate = CatalogInspectionGate(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: scopes)
    holdCatalogGrant(url, scopes: scopes, owner: browser.owner)
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.inspectionCheckpoint = { await gate.wait() }
    browser.selection = browser.page?.rows.first?.record.key
    try await waitForInspection(gate)
    let first = Task { await browser.close() }
    try await catalogWait { browser.closeInProgress }
    var secondStarted = false, secondFinished = false
    let second = Task {
        secondStarted = true
        let result = await browser.close()
        secondFinished = true
        return result
    }
    try await catalogWait { secondStarted }
    #expect(!secondFinished && scopes.owners(of: url).contains(browser.owner))
    await gate.release()
    #expect(await first.value)
    #expect(await second.value)
    #expect(scopes.owners(of: url).isEmpty && browser.selected == nil)
}

@MainActor @Test(arguments: [false, true]) func catalogWindowsShareSessionAndKeepOtherWindowsGrant(firstB: Bool) async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let a = CatalogViewModel(url: url, store: store, scopes: scopes), b = CatalogViewModel(url: url, store: store, scopes: scopes)
    holdCatalogGrant(url, scopes: scopes, owner: a.owner)
    scopes.share(covering: url.path, for: b.owner)
    await a.load(); await b.load()
    #expect(a.session === b.session)
    let first = firstB ? b : a, second = firstB ? a : b
    #expect(await first.close())
    #expect(scopes.owners(of: url) == [second.owner])
    second.query = "CAF"; try await catalogWait { !second.isSearching }
    #expect(second.page?.total == 1)
    #expect(await second.close())
    #expect(scopes.owners(of: url).isEmpty)
}

@MainActor @Test func ambiguousMappedPreviewParametersAreRefused() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let section: [String: Any] = ["name": "FieldMapCollision", "options": [["Options", "FieldName=Parts.MPN|TableNameOnly=Parts|FieldNameOnly=MPN|FieldType=1|ParameterName=value|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    await browser.grantRoot(root); try await catalogWait { !browser.isResolving }
    let symbol = try #require(browser.resolutions.first { $0.reference.kind == .symbol })
    browser.show(symbol)
    #expect(browser.error?.contains("Ambiguous preview parameter") == true)
    #expect(!browser.showingPreview && browser.preview.scene == nil)
    #expect(await browser.close())
}

@MainActor @Test func closedBrowserCannotStartAPreviewDuringDrain() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    await browser.grantRoot(root); try await catalogWait { !browser.isResolving }
    let found = try #require(browser.resolutions.first { $0.status == .found })
    // The workspace reserved a close that has not reached finishReservedClose: not closed yet, but close is in progress.
    browser.setReservedClose(true)
    #expect(!browser.isClosed && browser.closeInProgress)
    browser.show(found)
    #expect(browser.preview.entry == nil && !browser.preview.isLoading && !browser.showingPreview)
    browser.setReservedClose(false)
    #expect(await browser.close())
    #expect(browser.preview.entry == nil && browser.preview.scene == nil)
}

@MainActor @Test func successfulRootGrantClearsEarlierErrorAndCategoryClearsDescending() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load()
    await browser.grantRoot(root.appending(path: "absent"))
    #expect(browser.error != nil)
    await browser.grantRoot(root)
    #expect(browser.error == nil)
    browser.descending = true; browser.tableIndex = 1
    #expect(!browser.descending && browser.sortColumn == nil)
    #expect(await browser.close())
}

@MainActor @Test func recordsSortIsRememberedPerTable() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let names = ["MPN", "Value", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate", "Stock", "Unmapped"]
    try CatalogFixture.execute(url, sql: "CREATE TABLE Empty(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT," + names.map { "\"\($0)\" \($0 == "Stock" ? "INTEGER" : "TEXT")" }.joined(separator: ",") + ") STRICT;")
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$[#]',json_set(json_extract(value,'$[0]'),'$.name','Empty')) WHERE key='tables';")
    let suite = "recordsSort." + UUID().uuidString, prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    browser.preferences = prefs
    await browser.load(); try await catalogWait { !browser.isSearching }
    browser.setHeaderSort(column: "Stock", reversed: true)
    browser.tableIndex = 1
    #expect(browser.sortColumn == nil && !browser.descending)
    browser.tableIndex = 0
    #expect(browser.sortColumn == "Stock" && browser.descending)
    // A saved column the table no longer has is dropped.
    browser.preferences.set(Data(#"{"column":"Gone","descending":false}"#.utf8), forKey: PartCategoryID(source: url, schema: "dbo", table: "Parts").settingsKey("catalogRecordsSort"))
    browser.tableIndex = 1; browser.tableIndex = 0
    #expect(browser.sortColumn == nil && !browser.descending)
    #expect(await browser.close())
}

@MainActor @Test func catalogSymbolAndFootprintColumnsSortByTheirMappedColumnsAndSplitTagsByKind() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    // No table yet: nothing is mapped, so neither header sorts.
    #expect(browser.sortName(ofReference: .symbol) == nil && browser.sortName(ofReference: .footprint) == nil)
    await browser.load(); try await catalogWait { !browser.isSearching }
    // [Library Ref] -> Symbol; the lowest of [Footprint Ref 1] / [Footprint Ref 2] -> Footprint.
    #expect(browser.sortName(ofReference: .symbol) == "Symbol" && browser.sortName(ofReference: .footprint) == "Footprint")
    let first = try #require(browser.page?.rows.first)
    #expect(browser.referenceTags(for: first, kind: .symbol).map(\.name) == ["S"] && browser.referenceTags(for: first, kind: .footprint).map(\.name) == ["FP", "ALT"])
    let symbolHelp = browser.referenceHelp(for: first, kind: .symbol), footprintHelp = browser.referenceHelp(for: first, kind: .footprint)
    #expect(symbolHelp.contains("[Library Ref]") && !symbolHelp.contains("[Footprint") && footprintHelp.contains("[Footprint Ref 1]") && !footprintHelp.contains("[Library"))
    #expect(await browser.close())
}

@MainActor @Test func catalogTableBindsRoleColumnsAndResolvesPageReferencesInOneBatch() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    // The fixture maps MPN and Value only; Manufacturer and Lifecycle stay unbound.
    #expect(browser.roleBindings.map(\.role) == [.manufacturerPartNumber, .value])
    let first = try #require(browser.page?.rows.first)
    // Every column after Key in table order, headed by its mapped parameter name, else its column name; the key column (MPN) and
    // the six library path/ref columns are the Key and Symbol / Footprint columns.
    #expect(browser.tableColumns.map(\.title) == ["Value", "Stock", "Unmapped"] && browser.tableColumns.map(\.id) == [1, 8, 9])
    #expect(browser.tableColumns.count == first.columns.count - 7 && !browser.tableColumns.contains(where: \.isLifecycle))
    #expect(browser.roleBindings.first?.value(in: first) == .text("DUP"))
    // Without a granted root the names show and nothing is flagged.
    #expect(browser.referenceTags(for: first).map(\.name) == ["S", "FP", "ALT"] && browser.referenceTags(for: first).allSatisfy { $0.status == nil && !$0.isIssue })
    await browser.grantRoot(root)
    try await catalogWait { browser.pageResolutions.count == browser.page?.rows.count && browser.page?.rows.isEmpty == false }
    let tags = try #require(browser.page).rows.map { browser.referenceTags(for: $0) }
    #expect(tags[0].first?.status == .found && !tags[0][0].isIssue)
    let missing = try #require(tags.last?.first)
    #expect(missing.name == "missing" && missing.status == .missing && missing.isIssue)
    // Row 15's empty footprints get no tag (no link), only its symbol.
    #expect(tags.last?.map(\.kind) == [.symbol])
    #expect(missing.accessibilityLabel.contains("Symbol missing"))
    // The Mac's Symbol / Footprint help carries the raw structural values ("" is not NULL) and each link's status.
    let help = browser.referenceHelp(for: try #require(browser.page?.rows.last))
    #expect(help.contains("[Library Path]: missing.SchLib") && help.contains("[Footprint Ref 1]: \"\"") && help.contains("Symbol missing: Missing file or item"))
    #expect(CatalogReferenceTag(id: 0, kind: .symbol, name: "x", status: .outsideRoot).isIssue && !CatalogReferenceTag(id: 0, kind: .symbol, name: "x", status: .foundByFallback).isIssue)
    // A new search keeps the rows' results (resolved once per row, not per page): the same rows coming back resolve nothing.
    let resolved = Set(browser.pageResolutions.keys)
    browser.query = "no such row"
    try await catalogWait { browser.page?.shown == 0 && !browser.isSearching }
    #expect(Set(browser.pageResolutions.keys) == resolved && browser.brokenLinkRecords.isEmpty)
    browser.query = ""
    try await catalogWait { browser.page?.shown == 3 && !browser.isSearching }
    #expect(Set(browser.pageResolutions.keys) == resolved && !browser.brokenLinkRecords.isEmpty)
    // Verify Links checks every row again: the fixed link loses its red cross (row 15's only link), the others keep theirs.
    let fixed = try #require(browser.page?.rows.last?.record.key)
    #expect(browser.brokenLinkRecords.contains(fixed))
    try catalogSymbol("missing").write(to: root.appending(path: "missing.SchLib"))
    await browser.verifyLinks()
    #expect(!browser.brokenLinkRecords.contains(fixed) && !browser.brokenLinkRecords.isEmpty && browser.pageResolutions.count == 3)
    #expect(await browser.close())
}

/// Plan B work count: what the Mac grid (`CatalogGrid`) reloads, sampled once per settled model change as one SwiftUI update
/// would: a keystroke changing the rows is one full reload, a link-check result over the same rows reloads the link columns only,
/// the same rows coming back reload nothing.
@MainActor @Test func catalogGridReloadsOncePerRowChangeAndLinkColumnsOnly() async throws {
    #expect(CatalogGridReload(old: [1, 2], new: [1, 2], content: false, links: false) == .none)
    #expect(CatalogGridReload(old: [1, 2], new: [1, 2], content: false, links: true) == .links)
    #expect(CatalogGridReload(old: [1, 2], new: [2], content: false, links: true) == .all)
    #expect(CatalogGridReload(old: [1], new: [1], content: true, links: false) == .all)
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching && browser.displayTable != nil }
    func state() -> (rows: [CatalogRecordKey], content: ObjectIdentifier?, links: Int) {
        (browser.tableRows.map(\.id), browser.displayTable.map(ObjectIdentifier.init), browser.linkRevision)
    }
    var shown = state(), counts: [String: Int] = [:]
    func sample(_ phase: String) {
        let next = state()
        switch CatalogGridReload(old: shown.rows, new: next.rows, content: next.content != shown.content, links: next.links != shown.links) {
        case .all: counts["catalog.grid.reload." + phase, default: 0] += 1
        case .links: counts["catalog.grid.linkReload." + phase, default: 0] += 1
        case .none: break
        }
        shown = next
    }
    await browser.grantRoot(root)
    try await catalogWait { browser.pageResolutions.count == browser.page?.rows.count && browser.page?.rows.isEmpty == false }
    sample("links")
    let start = ContinuousClock.now
    for (text, shownRows) in [("no such row", 0), ("", 3)] {
        browser.query = text
        try await catalogWait { !browser.isSearching && browser.page?.shown == shownRows }
        sample("keystroke")
    }
    browser.search(debounce: false)
    try await catalogWait { !browser.isSearching }
    sample("same")
    #expect(counts["catalog.grid.linkReload.links"] == 1 && counts["catalog.grid.reload.keystroke"] == 2)
    PerfBaseline.check("catalog-grid-reload", .interactive, ContinuousClock.now - start, [
        "catalog.grid.reload.links": counts["catalog.grid.reload.links", default: 0], "catalog.grid.linkReload.links": counts["catalog.grid.linkReload.links", default: 0],
        "catalog.grid.reload.keystroke": counts["catalog.grid.reload.keystroke", default: 0],
        "catalog.grid.reload.same": counts["catalog.grid.reload.same", default: 0], "catalog.grid.linkReload.same": counts["catalog.grid.linkReload.same", default: 0]])
    #expect(await browser.close())
}

/// Retained page resolutions (R12) serve only a row whose references are the ones they were resolved for, and only for the same library folder.
@MainActor @Test func catalogRetainedResolutionsNeverServeEditedReferencesOrAnotherFolder() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    await browser.grantRoot(root)
    try await catalogWait { browser.pageResolutions.count == browser.page?.rows.count && browser.page?.rows.isEmpty == false }
    let first = try #require(browser.page?.rows.first)
    #expect(browser.referenceTags(for: first).first?.status == .found)
    // The same record after an edit that adds a reference (one more than its retained array) and one that relinks the first: no crash, no old status.
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
    let references = try #require(json["references"] as? [[String: Any]])
    var relinked = references; relinked[0]["item"] = "other"
    for edited in [references + [references[0]], relinked] {
        json["references"] = edited
        let row = try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(browser.referenceTags(for: row).allSatisfy { $0.status == nil })
        _ = browser.referenceHelp(for: row)
    }
    // Another library folder drops every old resolution at once, before the new ones arrive.
    let other = root.appending(path: "other"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    await browser.grantRoot(other)
    #expect(browser.pageResolutions.isEmpty && browser.referenceTags(for: first).first?.status == nil)
    #expect(await browser.close())
}

/// R3: a header is the column's explicit DbLib parameter name without brackets, else the column name; Lifecycle is the pill column.
@MainActor @Test func catalogTableHeadsEveryColumnWithItsMappedParameterName() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    // Value mapped as [Lifecycle]; Symbol mapped both as [Library Ref] and as Part Name, so it shows under its non-structural name.
    let section: [String: Any] = ["name": "FieldMap9", "options": [["Options", "FieldName=Parts.Symbol|TableNameOnly=Parts|FieldNameOnly=Symbol|FieldType=1|ParameterName=Part Name|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self)
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value|','ParameterName=[Lifecycle]|') WHERE key='dblib'; UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    let expected = [CatalogTableColumn(id: 1, title: "Lifecycle", header: "Value", isLifecycle: true), CatalogTableColumn(id: 3, title: "Part Name", header: "Symbol", isLifecycle: false),
                    CatalogTableColumn(id: 8, title: "Stock", header: "Stock", isLifecycle: false), CatalogTableColumn(id: 9, title: "Unmapped", header: "Unmapped", isLifecycle: false)]
    #expect(browser.tableColumns == expected)
    // A search without results keeps every header (the pill needs no binding without cells).
    browser.query = "no such row"
    try await catalogWait { browser.page?.shown == 0 && !browser.isSearching }
    #expect(browser.tableColumns.map(\.title) == expected.map(\.title) && browser.tableColumns.map(\.id) == expected.map(\.id))
    #expect(await browser.close())
}

/// G5: differently named database columns mapped to Supplier 1 / Supplier Part Number 1 (part number first) fold at the earlier column.
@MainActor @Test func catalogTableFoldsMappedSupplierPairAtTheEarlierColumn() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let section: [String: Any] = ["name": "FieldMap9", "options": [["Options", "FieldName=Parts.Unmapped|TableNameOnly=Parts|FieldNameOnly=Unmapped|FieldType=1|ParameterName=Supplier 1|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self)
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value|','ParameterName=Supplier Part Number 1|') WHERE key='dblib'; UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching }
    let columns = browser.tableColumns
    #expect(columns.map(\.id) == [1, 8])  // Symbol (3) is structural only, so hidden; Unmapped (9) folded into column 1
    #expect(columns[0].title == "Suppliers" && columns[0].pair == 9 && columns[0].merge == .supplier && columns[0].swapped)
    #expect(browser.sortName(of: columns[0]) == "Value")
    #expect(await browser.close())
}

/// G5: supplier and link pairs fold into one column each (by title), where the first column was; the rest is unchanged.
@MainActor @Test func tableColumnsFoldSupplierAndLinkPairs() {
    func c(_ id: Int, _ title: String) -> CatalogTableColumn { .init(id: id, title: title, isLifecycle: false) }
    let plain = [c(1, "Value"), c(2, "Stock"), c(3, "Unmapped")]
    #expect(CatalogTableColumn.merged(plain) == plain)
    let folded = CatalogTableColumn.merged([c(1, "Value"), c(2, "Supplier 1"), c(3, "ComponentLink1Description"), c(4, "Supplier Part Number 1"), c(5, "ComponentLink1URL"), c(6, "Stock")])
    #expect(folded.map(\.id) == [1, 2, 3, 6] && folded.map(\.title) == ["Value", "Suppliers", "Documents", "Stock"])
    #expect(folded.map(\.pair) == [nil, 4, 5, nil] && folded.map(\.merge) == [nil, .supplier, .link, nil])
    #expect(CatalogTableColumn.merged([c(1, "Supplier"), c(2, "Supplier Part Number")]).map(\.title) == ["Suppliers"])
    // Reversed order: the earlier column keeps slot and id and holds the part number / URL.
    let reversed = CatalogTableColumn.merged([c(1, "Supplier Part Number 1"), c(2, "Value"), c(3, "Supplier 1"), c(4, "ComponentLink1URL"), c(5, "ComponentLink1Description")])
    #expect(reversed.map(\.id) == [1, 2, 4] && reversed.map(\.title) == ["Suppliers", "Value", "Documents"])
    #expect(reversed.map(\.pair) == [3, nil, 5] && reversed.map(\.swapped) == [true, false, true])
    #expect(reversed[0].content(.text("296-1"), .text("DigiKey")) == .supplier(name: "DigiKey", part: "296-1"))
    #expect(reversed[2].content(.text("https://example.com/p"), .text("Vendor page")) == .link(label: "Vendor page", url: URL(string: "https://example.com/p")!))
    // Every pair folds into the one column, in n order; the Datasheet folds in as the first entry (single column), at its place.
    let many = CatalogTableColumn.merged([c(1, "Supplier 2"), c(2, "Datasheet"), c(3, "Supplier 1"), c(4, "Supplier Part Number 2"), c(5, "ComponentLink2URL"),
                                          c(6, "Supplier Part Number 1"), c(7, "ComponentLink1Description"), c(8, "ComponentLink2Description"), c(9, "ComponentLink1URL")])
    #expect(many.map(\.title) == ["Suppliers", "Documents"] && many.map(\.id) == [3, 2])
    #expect(many[0].more.map(\.id) == [1] && many[1].more.map(\.id) == [7, 5] && many[1].pair == nil)
    // A lone Datasheet already makes the Documents column, and its cell is the plain link.
    let lone = CatalogTableColumn.merged([c(1, "Value"), c(2, "datasheet")])
    #expect(lone.map(\.title) == ["Value", "Documents"])
    #expect(lone[1].contents { _ in .text("https://example.com/d.pdf") } == [.link(label: "Datasheet", url: URL(string: "https://example.com/d.pdf")!)])
    let cells: [Int: CatalogCell] = [3: .text("DigiKey"), 6: .text("296-1"), 1: .text("Mouser"), 4: .text("595-2")]
    #expect(many[0].contents { cells[$0] ?? .null } == [.supplier(name: "DigiKey", part: "296-1"), .supplier(name: "Mouser", part: "595-2")])
    // A column mapped to another name still pairs by its own database header; the mapped name wins when both read as roles.
    func h(_ id: Int, _ title: String, _ header: String) -> CatalogTableColumn { .init(id: id, title: title, header: header, isLifecycle: false) }
    let byHeader = CatalogTableColumn.merged([h(1, "Vendor", "Supplier 2"), h(2, "Value", "Value"), h(3, "Vendor PN", "Supplier Part Number 2"),
                                              h(4, "Link", "ComponentLink1URL"), h(5, "Text", "ComponentLink1Description")])
    #expect(byHeader.map(\.title) == ["Suppliers", "Value", "Documents"] && byHeader.map(\.pair) == [3, nil, 5])
    // Two URL columns of one number do not pair.
    #expect(CatalogTableColumn.merged([c(1, "ComponentLink1Description"), c(2, "ComponentLink1URL"), c(3, "ComponentLink1URL")]).count == 3)
    // PF4: a (min)/(max) pair is one `min ~ max` column at the earlier place, titles cleaned, units from the header.
    let ranges = CatalogTableColumn.merged([h(1, "Voltage, V (max)", "Voltage, V (max)"), h(2, "_Tolerance", "_Tolerance"), h(3, "Voltage, V (min)", "Voltage, V (min)"), h(4, "Value, F", "Value, F")])
    #expect(ranges.map(\.title) == ["Voltage", "Tolerance", "Value"] && ranges.map(\.id) == [3, 2, 4] && ranges[0].pair == 1 && ranges[0].merge == .range)
    let values: [Int: CatalogCell] = [1: .text("16"), 2: .text("5%"), 3: .null, 4: .text("100n")]
    #expect(ranges.map { $0.contents { values[$0] ?? .null } } == [[.text("≤ 16 V")], [.text("5%")], [.text("100 nF")]])
}

/// A Documents cell never shows a raw URL as a label: a link without a description reads "Link", the Datasheet reads "Datasheet",
/// and a link whose URL an earlier entry already opens is dropped.
@MainActor @Test func documentsCellLabelsUndescribedLinksAndDropsRepeatedUrls() {
    func c(_ id: Int, _ title: String) -> CatalogTableColumn { .init(id: id, title: title, isLifecycle: false) }
    let documents = CatalogTableColumn.merged([c(1, "Datasheet"), c(2, "ComponentLink1URL"), c(3, "ComponentLink1Description"),
                                               c(4, "ComponentLink2URL"), c(5, "ComponentLink2Description"), c(6, "ComponentLink3URL"), c(7, "ComponentLink3Description")])
    let a = URL(string: "https://example.com/widget.pdf")!, b = URL(string: "https://example.com/notes")!
    let cells: [Int: CatalogCell] = [1: .text(a.absoluteString), 2: .text(a.absoluteString), 3: .text("Spec"),
                                     4: .text(a.absoluteString), 5: .null, 6: .text(b.absoluteString), 7: .null]
    #expect(documents.count == 1 && documents[0].contents { cells[$0] ?? .null } == [.link(label: "Datasheet", url: a), .link(label: "Link", url: b)])
}

/// A Documents entry's icon: description first, then the URL path; the generic icon carries the file extension.
@Test func documentKindClassifiesByDescriptionThenUrl() {
    typealias Kind = CatalogTableColumn.DocumentKind
    let pdf = URL(string: "https://example.test/files/x123.pdf")!
    #expect(Kind.of(label: "Datasheet", url: pdf) == .datasheet)
    #expect(Kind.of(label: "RoHS certificate", url: pdf) == .environment)
    #expect(Kind.of(label: "REACH declaration", url: pdf) == .environment)
    #expect(Kind.of(label: "CMRT", url: pdf) == .environment)
    #expect(Kind.of(label: "Conflict Minerals Report", url: pdf) == .environment)
    #expect(Kind.of(label: "Package Outline Drawing", url: pdf) == .drawing)
    #expect(Kind.of(label: "Recommended land pattern", url: pdf) == .drawing)
    #expect(Kind.of(label: "Mechanical", url: pdf) == .drawing)
    // No telling description: the URL path decides, else the extension.
    #expect(Kind.of(label: "Link", url: URL(string: "https://example.test/datasheets/x123.pdf")!) == .datasheet)
    #expect(Kind.of(label: "Link", url: URL(string: "https://example.test/rohs/x123.pdf")!) == .environment)
    #expect(Kind.of(label: "Spec", url: pdf) == .file("PDF"))
    #expect(Kind.of(label: "3D model", url: URL(string: "https://example.test/x123.step")!) == .file("STEP"))
    #expect(Kind.of(label: "Vendor page", url: URL(string: "https://example.test/p")!) == .file(nil))
    #expect(Kind.of(label: "Notes", url: URL(string: "https://example.test/p.v1-final")!) == .file(nil))
    #expect([Kind.datasheet, .environment, .drawing, .file("ZIP")].map(\.systemImage) == ["doc.text", "leaf", "pencil.and.ruler", "doc"])
}

/// G5: the merged and plain cell content.
@MainActor @Test func tableCellContentMergesHalvesAndLinksUrls() {
    let supplier = CatalogTableColumn(id: 1, title: "Supplier 1", isLifecycle: false, pair: 2, merge: .supplier)
    #expect(supplier.content(.text("DigiKey"), .text("296-1")) == .supplier(name: "DigiKey", part: "296-1"))
    // A supplier without a usable part number shows nothing, whatever its name (owner 2026-11-15).
    #expect(supplier.content(.text("DigiKey"), .null) == .text(""))
    #expect(supplier.content(.text("DigiKey"), .text(" - ")) == .text(""))
    #expect(supplier.content(.text("DigiKey"), .text("7")) == .text(""))
    #expect(supplier.content(.text("DigiKey"), .text("--")) == .text(""))
    #expect(supplier.content(.text("Mouser"), .text("R1")) == .supplier(name: "Mouser", part: "R1"))
    let folded = CatalogTableColumn(id: 1, title: "Suppliers", isLifecycle: false, pair: 2, merge: .supplier,
                                    more: [.init(id: 3, title: "", isLifecycle: false, pair: 4, merge: .supplier)])
    let cells: [Int: CatalogCell] = [1: .text("DigiKey"), 2: .text("."), 3: .text("Mouser"), 4: .text("595-2")]
    #expect(folded.contents { cells[$0] ?? .null } == [.supplier(name: "Mouser", part: "595-2")])
    #expect(supplier.content(.text("*"), .text("296-1")) == .text("296-1"))
    #expect(supplier.content(.null, .text("")) == .text(""))
    let link = CatalogTableColumn(id: 1, title: "Link 1", isLifecycle: false, pair: 2, merge: .link)
    let url = URL(string: "https://example.com/p")!
    #expect(link.content(.text("Vendor page"), .text("https://example.com/p")) == .link(label: "Vendor page", url: url))
    #expect(link.content(.null, .text("https://example.com/p")) == .link(label: "Link", url: url))
    #expect(link.content(.text("Vendor page"), .text("NULL")) == .text("Vendor page"))
    // A rejected scheme cannot be opened: both values stay readable.
    #expect(link.content(.text("Vendor page"), .text("ftp://example.com/p")) == .text("Vendor page · ftp://example.com/p"))
    let datasheet = CatalogTableColumn(id: 3, title: "Datasheet", isLifecycle: false)
    #expect(datasheet.content(.text("https://example.com/d.pdf")) == .link(label: "https://example.com/d.pdf", url: URL(string: "https://example.com/d.pdf")!))
    #expect(datasheet.content(.text("/local/d.pdf")) == .text("/local/d.pdf"))
    #expect(CatalogTableColumn(id: 4, title: "Value", isLifecycle: false).content(.text("10k")) == .text("10k"))
    #expect(datasheet.content(.null) == .text("NULL"))
}

/// Add Lifecycle Columns edge cases: a DbLib naming no schema gets an unqualified table; a field map the catalog rejects binds nothing;
/// an empty table still knows its mapping; a same-name column mapped elsewhere is reported, not added; the sheet keeps its snapshot.
@MainActor @Test func addLifecycleColumnsHandlesSchemaRejectedMapsEmptyTablesAndCollisions() async throws {
    // No schema named.
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=replace(value,'[\"SchemaName\",\"dbo\"],','') WHERE key='dblib';")
    let live = CatalogViewModel(url: try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB"), store: DocumentStore(), scopes: SecurityScopes())
    await live.load()
    #expect(live.lifecycleColumnsSQL == "ALTER TABLE [Parts] ADD [Lifecycle] NVARCHAR(32) NULL, [Lifecycle Checked] DATE NULL;")
    await live.addLifecycleColumns()
    let shown = live.lifecycleStatement
    #expect(live.showingLifecycleSQL && shown?.columns == ["Lifecycle", "Lifecycle Checked"] && shown?.sql == live.lifecycleColumnsSQL)
    // The sheet's statement is the one captured at open, whatever the DbLib becomes behind it.
    await live.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Lifecycle"), label: "Rename Parameter")
    try await catalogWait { live.missingLifecycleColumns == ["Lifecycle Checked"] }
    #expect(live.lifecycleStatement?.sql == shown?.sql && live.lifecycleColumnsSQL != shown?.sql)
    await live.undoEdit()
    try await catalogWait { live.dbLibState?.dirty == false }
    #expect(await live.close())

    // A map with an inconsistent FieldName is rejected by the catalog: it does not bind Lifecycle, live or local.
    let bad = try CatalogFixture.make(), badRoot = bad.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: badRoot) }
    try CatalogFixture.execute(bad, sql: "UPDATE __swiftium_metadata SET value=replace(replace(value,'ParameterName=Value|','ParameterName=[Lifecycle]|'),'FieldName=Parts.Value|','FieldName=Parts.Other|') WHERE key='dblib';")
    let local = CatalogViewModel(url: bad, store: DocumentStore(), scopes: SecurityScopes())
    await local.load(); try await catalogWait { !local.isSearching && local.editState != nil }
    #expect(local.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"])
    #expect(await local.close())
    let rejected = CatalogViewModel(url: try CatalogFixture.makeDbLib(for: bad), store: DocumentStore(), scopes: SecurityScopes())
    await rejected.load()
    #expect(rejected.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"])
    #expect(await rejected.close())

    // An empty table keeps its mapping (Value is Lifecycle): only Lifecycle Checked is missing.
    let empty = try CatalogFixture.make(), emptyRoot = empty.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: emptyRoot) }
    try CatalogFixture.execute(empty, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value|','ParameterName=[Lifecycle]|') WHERE key='dblib'; DELETE FROM Parts;")
    let none = CatalogViewModel(url: empty, store: DocumentStore(), scopes: SecurityScopes())
    await none.load(); try await catalogWait { !none.isSearching && none.editState != nil }
    #expect(none.page?.rows.isEmpty == true && none.missingLifecycleColumns == ["Lifecycle Checked"])
    #expect(await none.close())

    // A physical Lifecycle column mapped to another parameter: only the other column is added, and the message names the mapping.
    let clash = try CatalogFixture.make(), clashRoot = clash.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: clashRoot) }
    let map: [String: Any] = ["name": "FieldMap9", "options": [["Options", "FieldName=Parts.Lifecycle|TableNameOnly=Parts|FieldNameOnly=Lifecycle|FieldType=1|ParameterName=Part Status|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: map), as: UTF8.self)
    let column = #"{"name":"Lifecycle","ordinal":11,"type":"varchar","max_length":255,"nullable":true,"collation":"SQL_Latin1_General_CP1_CI_AI","codepage":1252}"#
    try CatalogFixture.execute(clash, sql: "ALTER TABLE Parts ADD COLUMN \"Lifecycle\" TEXT; UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json('\(column)')) WHERE key='tables'; UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
    let browser = CatalogViewModel(url: clash, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching && browser.editState != nil }
    #expect(browser.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"] && browser.lifecycleCollisions.count == 1)
    await browser.addLifecycleColumns()
    try await catalogWait { browser.table?.columns.last?.name == "Lifecycle Checked" && !browser.isMutating }
    #expect(browser.operationError?.contains("Lifecycle") == true && browser.operationError?.contains("Part Status") == true)
    #expect(browser.missingLifecycleColumns == ["Lifecycle"])
    await browser.addLifecycleColumns()
    #expect(browser.editState?.undoCount == 0 && browser.operationError?.contains("Part Status") == true)
    #expect(await browser.close())
}

/// L6b + Q15: an unbound DbLib tab edits its mapping through the shared session (one transaction per gesture); each gesture, undo and
/// redo writes only the edited values to the DbLib at once; a save the file refuses (changed on disk) reverts the gesture; close asks nothing.
@MainActor @Test func dbLibHomeEditsMappingThroughSessionSavingEachGesture() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: source), store = DocumentStore(), scopes = SecurityScopes()
    let browser = CatalogViewModel(url: source, store: store, scopes: scopes)
    await browser.load()
    #expect(browser.canEditDbLib && browser.dbLibEditRefusal == nil && browser.dbLibState?.dirty == false)
    func shown() throws -> [DbLibMappingRow] { CatalogViewModel.mappingRows(try #require(browser.dbLib), table: browser.dbLib?.tables.first) }
    var rows = try shown()
    #expect(rows.map(\.section) == (1...8).map { "fieldmap\($0)" } && rows.allSatisfy { $0.tableSection == "table1" })
    await browser.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Rating"), label: "Rename Parameter")
    #expect(try Data(contentsOf: source) != original && browser.dbLibState?.dirty == false)
    await browser.editDbLib(.setVisibleOnAdd(mapping: "fieldmap2", true), label: "Visible on Add")
    await browser.editDbLib(.setTableEnabled(table: "table1", false), label: "Disable Table")
    await browser.editDbLib(.setKeyField(table: "table1", mapping: "fieldmap2"), label: "Use as Key Field")
    rows = try shown()
    #expect(browser.operationError == nil && browser.dbLibState?.undoCount == 4 && browser.dbLibState?.dirty == false)
    #expect(rows[1].parameter == "Rating" && rows[1].visibleOnAdd == "True" && rows[1].role == .key && rows[0].role == nil)
    #expect(browser.dbLib?.tables.first?.value("enabled") == "False")
    var text = try #require(String(data: original, encoding: .windowsCP1252))
    for (old, new) in [("FieldNameOnly=MPN|FieldType=0", "FieldNameOnly=MPN|FieldType=1"), ("Enabled=True", "Enabled=False"),
                       ("FieldNameOnly=Value|FieldType=1|ParameterName=Value|", "FieldNameOnly=Value|FieldType=0|ParameterName=Rating|VisibleOnAdd=True|")] {
        #expect(text.components(separatedBy: old).count == 2)
        text = text.replacingOccurrences(of: old, with: new)
    }
    let saved = try Data(contentsOf: source)
    #expect(saved == text.data(using: .windowsCP1252))
    let reopened = try await DatabaseLibrary.definition(at: source), reopenedRows = CatalogViewModel.mappingRows(reopened, table: reopened.tables.first)
    #expect(reopenedRows[1].parameter == "Rating" && reopenedRows[1].role == .key && reopenedRows[1].visibleOnAdd == "True" && reopened.tables.first?.value("enabled") == "False")
    // Refusals (a reserved bracketed name, non-ASCII) show their reason and change nothing.
    await browser.editDbLib(.renameParameter(mapping: "fieldmap4", to: "Sym"), label: "Rename Parameter")
    #expect(browser.operationError?.contains("reserved") == true && browser.dbLibState?.undoCount == 4)
    await browser.editDbLib(.renameParameter(mapping: "fieldmap2", to: "R\u{e9}sistance"), label: "Rename Parameter")
    #expect(browser.operationError?.contains("ASCII") == true && browser.dbLibState?.undoCount == 4)
    // The tab's Undo/Redo (EditorCommand routes them here) drive the DbLib editor, and each writes the file.
    await browser.undoEdit()
    rows = try shown()
    #expect(rows[1].role == nil && rows[0].role == .key && browser.dbLibState?.redoCount == 1 && browser.operationError == nil)
    #expect(try Data(contentsOf: source) != saved && browser.dbLibState?.dirty == false)
    await browser.redoEdit()
    #expect(try shown()[1].role == .key && Data(contentsOf: source) == saved && browser.dbLibState?.dirty == false)

    // A file changed on disk: the gesture's save refuses with the reason, the gesture is reverted and the file kept.
    let changed = saved + Data("; changed elsewhere\r\n".utf8)
    try changed.write(to: source)
    #expect(await browser.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Rated"), label: "Rename Parameter") == false)
    #expect(browser.operationError?.contains("changed on disk") == true && browser.dbLibState?.dirty == false && browser.dbLibState?.undoCount == 4)
    #expect(try shown()[1].parameter == "Rating" && Data(contentsOf: source) == changed)
    try saved.write(to: source)
    // Another tab sharing the editor (another window) and the last one close without a prompt: nothing is left unsaved.
    let second = CatalogViewModel(url: source, store: store, scopes: scopes)
    await second.load()
    #expect(second.dbLibEditor === browser.dbLibEditor && second.dbLibState?.dirty == false)
    var asked = 0
    let closedBoth = await CatalogCloseCoordinator.prepare([browser, second]) { _ in asked += 1; return .cancel }
    #expect(closedBoth && asked == 0 && second.isClosed && browser.isClosed && browser.dbLibEditor == nil)
    #expect(try Data(contentsOf: source) == saved)
}

/// Owner decision 2026-11-08: a tab bound to its Local SQLite edits the mapping; each gesture and undo changes the DbLib and the snapshot
/// together, Records keeps its own history, and what would make that unsafe refuses with its reason and writes nothing.
@MainActor @Test func dbLibHomeBoundTabSavesEachGestureToBothFiles() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: source), store = DocumentStore(), scopes = SecurityScopes()
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let bound = CatalogViewModel(url: source, backingCatalog: catalog, store: store, scopes: scopes, settings: settings)
    await bound.load()
    bound.tableIndex = 0 // A DbLib opens with no table (fd54af66).
    try await catalogWait { !bound.isSearching }
    #expect(bound.dbLibEditor != nil && bound.canEditDbLib && bound.dbLibEditRefusal == nil)
    let table = try #require(bound.dbLib?.tables.first)
    // Field choices: free snapshot columns; a row's own stays in its list.
    #expect(bound.dbLibFieldChoices(table: table) == ["Stock", "Unmapped"])
    let row = try #require(bound.dbLib.map { CatalogViewModel.mappingRows($0, table: table)[1] })
    #expect(bound.dbLibFieldChoices(row) == ["Value", "Stock", "Unmapped"])

    await bound.editDbLib(.addFieldMap(table: "table1", column: "Unmapped", parameter: "Remark"), label: "Map Field")
    #expect(bound.operationError == nil && bound.dbLibState?.dirty == false)
    try DbLibReader.validate(try DbLibReader.read(source), catalog: try ComponentCatalogReader.read(catalog))
    #expect(bound.dbLib?.mappings.count == 9 && bound.dbLibFieldChoices(table: table) == ["Stock"])
    try await catalogWait { bound.draftMappings.contains { $0.parameter == "Remark" } }
    await bound.editDbLib(.removeFieldMap(mapping: "fieldmap9"), label: "Remove Mapping")
    #expect(bound.dbLib?.mappings.count == 8 && bound.operationError == nil)
    await bound.undoEdit()
    #expect(bound.dbLib?.mappings.count == 9)
    await bound.undoEdit()
    #expect(try Data(contentsOf: source) == original && bound.dbLibState?.dirty == false && bound.dbLib?.mappings.count == 8)
    try DbLibReader.validate(try DbLibReader.read(source), catalog: try ComponentCatalogReader.read(catalog))

    // An open record draft refuses, says why and writes nothing; a committed record edit no longer blocks the mapping.
    bound.browserPage = .records
    bound.selection = bound.page?.rows.first?.record.key
    try await catalogWait { bound.selected != nil }
    bound.beginDraft()
    let draft = try #require(bound.draft)
    #expect(bound.dbLibEditRefusal == CatalogViewModel.dbLibBoundDraftRefusal && !bound.canEditDbLib)
    draft.text[draft.table.columns.firstIndex { $0.name == "Value" }!] = "edited"
    await bound.applyDraft()
    try await catalogWait { bound.editState?.undoCount == 1 && bound.canEditDbLib }
    #expect(bound.dbLibEditRefusal == nil)
    await bound.undoEdit()
    try await catalogWait { bound.editState?.undoCount == 0 }
    bound.browserPage = .home

    // A failed save: the reason shows, the editor returns to what both files hold.
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: source.path)
    await bound.editDbLib(.setVisibleOnAdd(mapping: "fieldmap2", true), label: "Visible on Add")
    #expect(bound.operationError?.contains("read-only") == true && bound.dbLibState?.dirty == false)
    #expect(bound.dbLib.map { CatalogViewModel.mappingRows($0, table: nil)[1].visibleOnAdd } == .some(nil))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
    // Settings moved the binding to another file: this tab's snapshot is no longer the DbLib's.
    let entry = try await settings.configure(source)
    let other = root.appending(path: "other.sqlite")
    try FileManager.default.copyItem(at: catalog, to: other)
    await settings.setLocation(entry.id, role: .catalog, url: other)
    await bound.editDbLib(.setVisibleOnAdd(mapping: "fieldmap2", true), label: "Visible on Add")
    #expect(bound.operationError == CatalogViewModel.dbLibBoundRefusal)
    #expect(try Data(contentsOf: source) == original)
    #expect(await bound.close())
}

/// The next open repairs a mapping save cut short and says so; one it cannot repair shows why and stays unbound.
@MainActor @Test func dbLibTabRepairsAnInterruptedMappingSaveOnOpenAndSaysSo() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    // On disk as a crash between steps 1 and 2 leaves it: the snapshot with another mapping and the old one as the marker.
    try CatalogFixture.execute(catalog, sql: """
        INSERT INTO __swiftium_metadata SELECT 'dblib_previous',value FROM __swiftium_metadata WHERE key='dblib';
        UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value','ParameterName=Other') WHERE key='dblib';
        """)
    let original = try Data(contentsOf: source)
    let tab = CatalogViewModel(url: source, backingCatalog: catalog, store: DocumentStore(), scopes: SecurityScopes(), settings: LibrarySettingsModel(url: root.appending(path: "libraries.json")))
    await tab.load()
    #expect(tab.session != nil && tab.dbLibIssue == nil && tab.operationError == MappingRepair.rolledBack.notice)
    #expect(try Data(contentsOf: source) == original)
    let repaired = try ComponentCatalogReader.read(catalog)
    #expect(repaired.metadata[DbLibReader.previousMappingKey] == nil)
    try DbLibReader.validate(try DbLibReader.read(source), catalog: repaired)
    #expect(await tab.close())

    try CatalogFixture.execute(catalog, sql: """
        INSERT INTO __swiftium_metadata SELECT 'dblib_previous',value FROM __swiftium_metadata WHERE key='dblib';
        UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value','ParameterName=Other') WHERE key='dblib';
        UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value','ParameterName=Third') WHERE key='dblib_previous';
        """)
    let stuck = CatalogViewModel(url: source, backingCatalog: catalog, store: DocumentStore(), scopes: SecurityScopes(), settings: LibrarySettingsModel(url: root.appending(path: "libraries2.json")))
    await stuck.load()
    #expect(stuck.session == nil && stuck.dbLibIssue?.contains("matches neither") == true && !stuck.canEditDbLib)
    #expect(await stuck.close())
}

/// L6b review: a Libraries binding refuses mapping edits whether or not its bookmark resolves (the tab then has no backing
/// catalog), and one added while an unbound tab is open (Settings, another window) refuses its next edit and undo. Q15: the gestures
/// before it were saved, so close asks nothing.
@MainActor @Test func dbLibHomeRefusesEditsOnceLibrariesBindsLocalSQLite() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: source), store = DocumentStore(), scopes = SecurityScopes()
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let browser = CatalogViewModel(url: source, store: store, scopes: scopes, settings: settings)
    await browser.load()
    #expect(browser.canEditDbLib && browser.dbLibEditRefusal == nil)
    await browser.editDbLib(.setVisibleOnAdd(mapping: "fieldmap2", true), label: "Visible on Add")
    let saved = try Data(contentsOf: source)
    #expect(browser.operationError == nil && browser.dbLibState?.undoCount == 1 && saved != original)
    // Libraries binds only a DbLib matching the snapshot: another writer put the original back first.
    try original.write(to: source)
    let entry = try await settings.configure(source)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    await browser.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Rating"), label: "Rename Parameter")
    #expect(browser.operationError == CatalogViewModel.dbLibBoundRefusal && browser.dbLibState?.undoCount == 1)
    #expect(!browser.canEditDbLib && browser.dbLibEditRefusal == CatalogViewModel.dbLibBoundRefusal)
    #expect(try Data(contentsOf: source) == original)
    // A tab opened while the binding's bookmark does not resolve (no backing catalog) is refused too.
    let unresolved = CatalogViewModel(url: source, store: store, scopes: scopes, settings: settings)
    await unresolved.load()
    #expect(unresolved.session == nil && !unresolved.canEditDbLib && unresolved.dbLibEditRefusal == CatalogViewModel.dbLibBoundRefusal)
    #expect(await unresolved.close())
    var asked = 0
    let closedClean = await CatalogCloseCoordinator.prepare([browser]) { _ in asked += 1; return .cancel }
    #expect(closedClean && asked == 0 && browser.isClosed)
    #expect(try Data(contentsOf: source) == original)
    // Undo rechecks the binding: a tab opened unbound, bound afterwards, refuses undo with the reason.
    let other = LibrarySettingsModel(url: root.appending(path: "libraries2.json")), store2 = DocumentStore()
    let first = CatalogViewModel(url: source, store: store2, scopes: scopes, settings: other)
    await first.load()
    await first.editDbLib(.setVisibleOnAdd(mapping: "fieldmap2", true), label: "Visible on Add")
    #expect(try first.dbLibState?.undoCount == 1 && Data(contentsOf: source) == saved)
    try original.write(to: source)
    let entry2 = try await other.configure(source)
    await other.setLocation(entry2.id, role: .catalog, url: catalog)
    await first.undoEdit()
    #expect(first.operationError == CatalogViewModel.dbLibBoundRefusal && first.dbLibState?.undoCount == 1)
    // B95: an editor left dirty (a failed save whose revert failed too; made here by an edit straight on the editor) outlives its
    // scene; once a binding is configured, a reopened tab joins that editor (never a new one) so close can Discard, while edits and
    // undo stay refused.
    func unsaved(_ tab: CatalogViewModel, _ edit: DbLibEdit) async throws {
        let editor = try #require(tab.dbLibEditor)
        _ = try await editor.apply([DbLibCommand(edit)], base: await editor.state().version, label: "Unsaved")
    }
    try await unsaved(first, .renameParameter(mapping: "fieldmap2", to: "Rating"))
    await store2.releaseDbLibEditors(for: first.owner)
    let reopened = CatalogViewModel(url: source, store: store2, scopes: scopes, settings: other)
    await reopened.load()
    #expect(reopened.dbLibEditor != nil && reopened.dbLibState?.undoCount == 2 && reopened.dbLibState?.dirty == true)
    #expect(!reopened.canEditDbLib && reopened.dbLibEditRefusal == CatalogViewModel.dbLibBoundRefusal)
    await reopened.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Rated"), label: "Rename Parameter")
    await reopened.undoEdit()
    #expect(reopened.dbLibState?.undoCount == 2)
    let dropped = await CatalogCloseCoordinator.prepare([reopened]) { _ in .discard }
    #expect(dropped && reopened.isClosed)
    #expect(try Data(contentsOf: source) == original)
    // B95: a resolvable binding (backing catalog) joins the orphaned editor too, so Discard reaches the edits.
    let orphanOwner = CatalogViewModel(url: source, store: store2, scopes: scopes, settings: LibrarySettingsModel(url: root.appending(path: "libraries3.json")))
    await orphanOwner.load()
    try await unsaved(orphanOwner, .setVisibleOnAdd(mapping: "fieldmap2", true))
    #expect(orphanOwner.dbLibEditor != nil)
    await store2.releaseDbLibEditors(for: orphanOwner.owner)
    let boundReopen = CatalogViewModel(url: source, backingCatalog: catalog, store: store2, scopes: scopes, settings: other)
    await boundReopen.load()
    #expect(boundReopen.session != nil && boundReopen.dbLibEditor != nil && boundReopen.dbLibState?.undoCount == 1 && !boundReopen.canEditDbLib)
    let boundDropped = await CatalogCloseCoordinator.prepare([boundReopen]) { _ in .discard }
    let stillOrphaned = await store2.hasOrphanedEditingWork()
    #expect(boundDropped && boundReopen.isClosed && !stillOrphaned)
    #expect(try Data(contentsOf: source) == original)
    // With no orphaned editor a bound tab creates none.
    let bare = CatalogViewModel(url: source, store: store2, scopes: scopes, settings: other)
    await bare.load()
    #expect(bare.dbLibEditor == nil)
    #expect(await bare.close())
}

/// L4 record editor: the draft's sections come from the DbLib mappings; its form is the component page's views over a draft-backed detail whose rail
/// checks the draft's row and drives the previews, and whose picker commit lands in the draft; Save commits one CatalogEdit and Cancel none.
@MainActor @Test func recordEditorFormComesFromMappingsAndSaveCommitsOneEditCancelNone() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching && browser.editState != nil }
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    // Opened before the folder is granted: the rail checks when the resolver arrives.
    browser.beginDraft(); let draft = try #require(browser.draft), detail = try #require(browser.draftDetail)
    #expect(detail.draft === draft)
    await browser.grantRoot(root)
    // MPN is both the key and the MPN role: one Identification field.
    #expect(!draft.isNew && draft.keyColumn == 0 && draft.identification == [0] && draft.parameters == [1] && draft.unmapped == [8, 9])
    #expect(draft.models == [CatalogDraftModel(kind: .symbol, title: "Symbol", item: 3, path: 2),
                             CatalogDraftModel(kind: .footprint, title: "Footprint 1", item: 5, path: 4, slot: 1),
                             CatalogDraftModel(kind: .footprint, title: "Footprint 2", item: 7, path: 6, slot: 2)])
    #expect(draft.title(3) == "Library Ref" && draft.title(8) == "Stock")
    try await catalogWait { detail.slots.first?.entry?.name == "S" }
    browser.previewComponent(detail.slots.first)
    try await catalogWait { browser.symbolPreview.entry?.name == "S" && !browser.symbolPreview.isLoading }
    #expect(browser.footprintPreview.entry == nil)
    draft.text[3] = "other"; draft.text[2] = "elsewhere.SchLib"
    #expect(detail.slots.first?.item == "other")
    #expect(await detail.setAssociation(kind: .symbol, index: 0, path: "part.SchLib", item: "S"))
    #expect(draft.text[3] == "S" && draft.text[2] == "part.SchLib" && browser.editState?.undoCount == 0)
    // Cancel: no edit, previews stop.
    browser.cancelDraft()
    #expect(browser.symbolPreview.entry == nil && browser.editState?.undoCount == 0 && browser.editState?.dirty == false)
    // Apply: exactly one CatalogEdit.
    browser.beginDraft(); let edit = try #require(browser.draft)
    edit.text[1] = "edited"; edit.nulls[1] = false
    await browser.applyDraft()
    #expect(browser.draft == nil)
    try await catalogWait { browser.editState?.undoCount == 1 && browser.selected?.record.cells[1] == .text("edited") }
    // The editor's Duplicate keeps the typed values and commits a new record.
    browser.beginDraft(); let duplicate = try #require(browser.draft)
    duplicate.text[0] = "DUP-COPY"; browser.duplicateDraft()
    #expect(duplicate.isNew && !duplicate.isAdding && browser.draft === duplicate)
    await browser.applyDraft()
    #expect(browser.draft == nil)
    try await catalogWait { browser.editState?.undoCount == 2 && browser.page?.total == 4 }
    #expect(await browser.close())
}

/// L4 new record: a same-MPN record (whole table) shows the duplicate card and refuses Create; Create and continue commits and opens a fresh draft
/// on the committed state.
@MainActor @Test func recordEditorCreateAndContinueAndSameMPNDuplicateWarning() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching && browser.editState != nil }
    browser.beginDraft(adding: true); let first = try #require(browser.draft)
    await browser.checkDuplicates(first)
    #expect(first.isAdding && first.isNew && first.addStep == nil && first.duplicates?.isEmpty == true)
    first.text[0] = " dup "; first.nulls[0] = false
    await browser.checkDuplicates(first)
    #expect(first.duplicates?.exact.map(\.key) == ["DUP", "DUP"])
    await browser.applyDraft()
    #expect(browser.draft === first && first.error == "Already in the library as DUP" && browser.editState?.undoCount == 0)
    first.text[0] = "NEW-1"; first.error = nil
    await browser.checkDuplicates(first)
    #expect(first.duplicates?.isEmpty == true)
    await browser.applyDraft(continuing: true)
    let next = try #require(browser.draft)
    #expect(next !== first && next.isAdding && next.text[0].isEmpty)
    try await catalogWait { browser.editState?.undoCount == 1 }
    next.text[0] = "NEW-2"; next.nulls[0] = false
    await browser.applyDraft()
    #expect(browser.draft == nil)
    try await catalogWait { browser.editState?.undoCount == 2 && browser.page?.total == 5 }
    // An edit is not a new record: no duplicate card.
    browser.selection = browser.page?.rows.first?.record.key
    try await catalogWait { browser.selected != nil }
    browser.beginDraft(); let edit = try #require(browser.draft)
    await browser.checkDuplicates(edit)
    #expect(edit.duplicates == nil)
    browser.draft = nil
    #expect(await browser.close())
}

/// L4 new record on a DbLib tab: the Form comes from the DbLib definition's field maps for the table, so an empty table (and an
/// empty search) still gets Identification, Models and Parameters; Cancel commits nothing.
@MainActor @Test func recordEditorNewRecordOnEmptyDbLibTableUsesTheDefinitionMapping() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    try CatalogFixture.execute(catalog, sql: "DELETE FROM Parts;")
    let browser = CatalogViewModel(url: source, backingCatalog: catalog, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); browser.tableIndex = 0 // A DbLib opens with no table (fd54af66).
    try await catalogWait { browser.page != nil && !browser.isSearching && browser.editState != nil }
    #expect(browser.page?.rows.isEmpty == true)
    browser.beginDraft(adding: true); let draft = try #require(browser.draft)
    #expect(draft.keyColumn == 0 && draft.identification == [0] && draft.parameters == [1] && draft.unmapped == [8, 9])
    #expect(draft.models.map(\.title) == ["Symbol", "Footprint 1", "Footprint 2"] && draft.models.first?.path == 2)
    browser.cancelDraft()
    #expect(browser.draft == nil && browser.editState?.undoCount == 0)
    #expect(await browser.close())
}

/// Plan D2: Add Lifecycle Columns on a Local SQLite copy adds both missing columns in one committed edit that clears the history
/// (Q17, no DROP COLUMN undo; a second call adds nothing), Lifecycle then binds through the implicit mapping; a live DbLib tab
/// without a session only shows the SQL Server statement for the columns its mapping lacks.
@MainActor @Test func addLifecycleColumnsIsOneBarrierEditLocallyAndAStatementOnALiveDbLib() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await catalogWait { !browser.isSearching && browser.editState != nil }
    #expect(!browser.isLiveDbLib && browser.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"] && browser.canAddLifecycleColumns && browser.lifecycleColumnsSQL == nil)
    await browser.addLifecycleColumns()
    try await catalogWait { browser.page?.rows.first?.columns.count == 12 && !browser.isSearching }
    #expect(browser.editState?.undoCount == 0 && browser.operationError == nil && !browser.showingLifecycleSQL && browser.table?.columns.suffix(2).map(\.name) == ["Lifecycle", "Lifecycle Checked"])
    #expect(browser.missingLifecycleColumns.isEmpty && !browser.canAddLifecycleColumns)
    #expect(browser.roleBindings.map(\.role) == [.manufacturerPartNumber, .lifecycle, .lifecycleChecked, .value])
    #expect(browser.tableColumns.contains { $0.title == "Lifecycle" && $0.isLifecycle })
    await browser.addLifecycleColumns()
    #expect(browser.editState?.undoCount == 0 && browser.table?.columns.count == 12)
    #expect(await browser.close())

    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB")
    #expect(!CatalogViewModel(url: source, backingCatalog: url, store: DocumentStore(), scopes: SecurityScopes()).isLiveDbLib)
    let live = CatalogViewModel(url: source, store: DocumentStore(), scopes: SecurityScopes())
    await live.load()
    #expect(live.isLiveDbLib && live.session == nil && live.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"])
    #expect(live.lifecycleColumnsSQL == "ALTER TABLE [dbo].[Parts] ADD [Lifecycle] NVARCHAR(32) NULL, [Lifecycle Checked] DATE NULL;")
    // An explicit map naming Lifecycle binds it: only Lifecycle Checked is left.
    await live.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Lifecycle"), label: "Rename Parameter")
    try await catalogWait { live.missingLifecycleColumns == ["Lifecycle Checked"] }
    #expect(live.lifecycleColumnsSQL == "ALTER TABLE [dbo].[Parts] ADD [Lifecycle Checked] DATE NULL;")
    await live.addLifecycleColumns()
    #expect(live.showingLifecycleSQL && live.operationError == nil)
    await live.undoEdit()
    try await catalogWait { live.dbLibState?.dirty == false }
    #expect(await live.close())
}

/// A store whose live DbLibs bind a `StubCatalogBackend` over `fixture` (no server); `failing` refuses every connection instead.
/// `stub`: the backend the connection returns (its call log is the fake server's), else a new one on `fixture`.
private func stubLiveStore(_ fixture: URL, failing: DatabaseConnectionStatus? = nil, stub given: StubCatalogBackend? = nil) -> DocumentStore {
    DocumentStore(connectLive: { location, options in
        if let failing { throw DatabaseConnectionError(status: failing) }
        let stub = try given ?? StubCatalogBackend(url: fixture), (catalog, counts) = try await stub.definition()
        return CatalogSession(url: location, backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "h", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: options)
    })
}

/// DF-322: a live tab judges the lifecycle columns against its session's table (explicit maps, then same-name columns) and gets a
/// statement only from a SQL Server provider; not connected, only its explicit maps count.
@MainActor @Test func addLifecycleColumnsOnALiveDbLibUsesTheConnectedSnapshotAndProvider() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    // The server's Parts table has an unmapped Lifecycle column.
    let column = #"{"name":"Lifecycle","ordinal":11,"type":"varchar","max_length":255,"nullable":true,"collation":"SQL_Latin1_General_CP1_CI_AI","codepage":1252}"#
    try CatalogFixture.execute(url, sql: "ALTER TABLE Parts ADD COLUMN \"Lifecycle\" TEXT; UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json('\(column)')) WHERE key='tables';")
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    // Not connected: only the explicit maps count.
    let offline = CatalogViewModel(url: source, store: stubLiveStore(url, failing: .failed(errorClass: "Network", message: "unreachable")), scopes: SecurityScopes(), settings: settings)
    await offline.load()
    #expect(offline.isLiveDbLib && offline.session == nil && offline.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"])
    #expect(offline.dbLibLiveStatus == .failed(errorClass: "Network", message: "unreachable"))
    #expect(await offline.close())
    // Connected (Q17): the command runs the ALTER through the session (one addColumn on the server) and shows no statement.
    let stub = try StubCatalogBackend(url: url)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, stub: stub), scopes: SecurityScopes(), settings: settings)
    await live.load()
    live.tableIndex = 0
    try await catalogWait { !live.isSearching }
    #expect(live.missingLifecycleColumns == ["Lifecycle Checked"] && live.lifecycleCollisions.isEmpty && live.canAddLifecycleColumns)
    #expect(live.lifecycleColumnsSQL == "ALTER TABLE [dbo].[Parts] ADD [Lifecycle Checked] DATE NULL;")
    await live.addLifecycleColumns()
    try await catalogWait { live.table?.columns.last?.name == "Lifecycle Checked" }
    #expect(stub.calls.filter { $0 == "addColumn" }.count == 1 && !live.showingLifecycleSQL && live.operationError == nil)
    #expect(live.missingLifecycleColumns.isEmpty && !live.canAddLifecycleColumns && live.editState?.undoCount == 0)
    #expect(await live.close())

    // A provider other than SQL Server: no statement, so the command is disabled; the column check still works.
    let other = CatalogViewModel(url: try CatalogFixture.makeDbLib(for: url, name: "Other.DbLib"), store: DocumentStore(), scopes: SecurityScopes(), settings: settings)
    await other.load()
    #expect(other.isLiveDbLib && other.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"])
    #expect(other.lifecycleColumnsSQL == nil && !other.canAddLifecycleColumns)
    await other.addLifecycleColumns()
    #expect(!other.showingLifecycleSQL)
    #expect(await other.close())
}

/// DF-322: a missing column the server table already holds under another mapping stays out of the ADD (the two-schema case needs a second snapshot table the fixture cannot place cheaply).
@MainActor @Test func liveLifecycleStatementSkipsCollisionsAndMatchesTheSchema() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    func column(_ name: String, _ ordinal: Int) -> String { #"{"name":"\#(name)","ordinal":\#(ordinal),"type":"varchar","max_length":255,"nullable":true,"collation":"SQL_Latin1_General_CP1_CI_AI","codepage":1252}"# }
    // "Lifecycle Checked" exists but is mapped to Notes; "Lifecycle" is absent, so only it is added.
    let map = #"{"name":"FieldMap9","options":[["Options","FieldName=Parts.Lifecycle Checked|TableNameOnly=Parts|FieldNameOnly=Lifecycle Checked|FieldType=1|ParameterName=[Notes]|"]]}"#
    try CatalogFixture.execute(url, sql: """
        ALTER TABLE Parts ADD COLUMN "Lifecycle Checked" TEXT;
        UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json('\(column("Lifecycle Checked", 12))')) WHERE key='tables';
        UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(map)')) WHERE key='dblib';
        """)
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    // Q17: a login without ALTER permission (server error 229) refuses the ALTER: the reason shows with the statement to run.
    let stub = try StubCatalogBackend(url: url)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, stub: stub), scopes: SecurityScopes(), settings: settings)
    await live.load()
    live.tableIndex = 0
    try await catalogWait { !live.isSearching }
    stub.failNext(SQLServerCatalogError.permission("Cannot alter the table 'Parts'"))
    await live.addLifecycleColumns()
    #expect(stub.calls.contains("addColumn") && live.operationError?.contains("permission denied") == true)
    #expect(live.missingLifecycleColumns == ["Lifecycle", "Lifecycle Checked"] && live.lifecycleCollisions.count == 1)
    #expect(live.lifecycleColumnsSQL == "ALTER TABLE [dbo].[Parts] ADD [Lifecycle] NVARCHAR(32) NULL;")
    #expect(live.showingLifecycleSQL && live.lifecycleStatement?.columns == ["Lifecycle"] && live.lifecycleStatement?.sql == live.lifecycleColumnsSQL)
    #expect(await live.close())
}

/// L3 + Q4/Q15: a live DbLib tab binds the store's pooled session (no Local SQLite, no row read at open): Records is reachable, pages
/// and searches go through the backend, Refresh reads the counts again, a record edit and its undo each commit on the server, and a
/// mapping gesture and its undo each write the DbLib file at once.
@MainActor @Test func liveDbLibTabBindsASessionWithRecordsAndEditsOnTheServer() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    let stub = try StubCatalogBackend(url: url)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, stub: stub), scopes: SecurityScopes(), settings: settings)
    await live.load()
    #expect(live.isLiveDbLib && live.session != nil && live.browserPages == [.home, .records] && live.page == nil && live.summary?.counts == [3])
    guard case .connected? = live.dbLibLiveStatus else { Issue.record("Not connected"); return }
    live.tableIndex = 0; live.browserPage = .records
    try await catalogWait { live.page?.total == 3 && !live.isSearching }
    #expect(live.visiblePage == .records && live.error == nil)
    // The stub's SQLite LIKE folds ASCII case only (SQL Server's _AI collation also folds the accent).
    live.query = "caf"
    try await catalogWait { live.page?.total == 1 && !live.isSearching }
    live.selection = live.page?.rows.first?.record.key
    try await catalogWait { live.selected != nil }
    #expect(live.selected?.record.cells.contains(.text("Café")) == true)
    // A record edit commits on the server at once; its undo commits the inverse. No Save, nothing dirty. (The edited Value no longer
    // matches the search, so the search is cleared first.)
    live.query = ""
    try await catalogWait { live.page?.total == 3 && !live.isSearching && live.selected != nil }
    #expect(live.canEdit && live.editState?.dirty == false)
    live.beginDraft()
    let draft = try #require(live.draft), value = try #require(draft.table.columns.firstIndex { $0.name == "Value" })
    draft.text[value] = "edited"
    await live.applyDraft()
    try await catalogWait { live.editState?.undoCount == 1 && live.selected?.record.cells[value] == .text("edited") }
    #expect(stub.calls.filter { $0 == "commit" }.count == 1 && live.editState?.dirty == false && live.operationError == nil)
    await live.undoEdit()
    try await catalogWait { live.editState?.undoCount == 0 && live.editState?.redoCount == 1 && live.selected?.record.cells[value] != .text("edited") }
    #expect(stub.calls.filter { $0 == "commit" }.count == 2 && live.operationError == nil)
    await live.refreshDbLibHome()
    #expect(live.actionResult == "Refreshed · 1 tables")
    // On Home, a mapping gesture writes the DbLib alone at once; Undo routes to the mapping there and writes it back.
    live.browserPage = .home
    let before = try Data(contentsOf: source)
    #expect(await live.editDbLib(.renameParameter(mapping: "fieldmap2", to: "Lifecycle"), label: "Rename Parameter"))
    #expect(try live.dbLibState?.dirty == false && Data(contentsOf: source) != before)
    await live.undoEdit()
    #expect(try live.dbLibState?.dirty == false && live.editState?.redoCount == 1 && Data(contentsOf: source) == before)
    #expect(await live.close())
}

/// "Used by" is lazy: the uses scan is counts only (one `groups` call, no `referenceRecords`), an item's records cost one
/// `referenceRecords` read when it is requested, and a committed edit reloads the counts only, never the records, until the item is asked again.
/// ponytail: a `referenceRecords` read is one `rows` call here (one table, one reference pair per kind); the log cannot tell it from a page read,
/// so the counts are taken when the page is settled (`!isSearching`) and the fixture's only reference pair of the item is the symbol.
@MainActor @Test func usedByLoadsRecordsOnlyWhenAnItemIsRequested() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    let stub = try StubCatalogBackend(url: url)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, stub: stub), scopes: SecurityScopes(), settings: settings)
    await live.load()
    live.tableIndex = 0; live.browserPage = .records
    try await catalogWait { live.page?.total == 3 && !live.isSearching }
    func count(_ name: String) -> Int { stub.calls.filter { $0 == name }.count }
    // Load: the counts of several referenced items (symbol S, footprints FP and ALT, missing.SchLib), no records. The counts and
    // records come from the table snapshots in memory (owner 2026-11-22): the loaded table is read no more.
    let rows0 = count("rows"), groups0 = count("groups")
    live.requestUses()
    try await catalogWait { live.referenceUses != nil }
    #expect((live.referenceUses?.count ?? 0) > 2 && count("groups") == groups0 && live.useRecords.isEmpty)
    let rows1 = count("rows")
    live.requestUsers(of: "S", kind: .symbol, file: "part.SchLib")
    try await catalogWait { live.usersLoaded(of: "S", kind: .symbol, file: "part.SchLib") }
    #expect(count("rows") == rows1 && rows1 >= rows0 && live.uses(of: "S", kind: .symbol, file: "part.SchLib").count == 2)
    // A committed edit reloads the counts (one more groups call) and drops the records, but reads none.
    live.selection = live.page?.rows.first?.record.key
    try await catalogWait { live.selected != nil }
    live.beginDraft()
    let draft = try #require(live.draft), value = try #require(draft.table.columns.firstIndex { $0.name == "Value" })
    draft.text[value] = "edited"
    let rows2 = count("rows")
    await live.applyDraft()
    try await catalogWait { count("commit") == 1 && live.referenceUses != nil && live.useRecords.isEmpty && !live.isSearching && live.selected?.record.cells[value] == .text("edited") }
    let afterEdit = count("rows")
    #expect(!live.usersLoaded(of: "S", kind: .symbol, file: "part.SchLib"))
    // The edit drops the written table only: it is read again once; the item's records then come from memory.
    live.requestUsers(of: "S", kind: .symbol, file: "part.SchLib")
    try await catalogWait { live.usersLoaded(of: "S", kind: .symbol, file: "part.SchLib") }
    #expect(count("rows") == afterEdit && afterEdit == rows2 + 1)
    #expect(await live.close())
}

/// DF-952: a failed users fetch marks only its own item for Retry, and a retry that succeeds clears it.

/// DF-952: a failed users fetch marks only its own item for Retry, and a retry that succeeds clears it. The table snapshot is
/// dropped first, so the fetch reads the table and the failure hits that read.
@MainActor @Test func usersFetchFailureIsKeptPerItem() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    let stub = try StubCatalogBackend(url: url)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, stub: stub), scopes: SecurityScopes(), settings: settings)
    await live.load()
    live.tableIndex = 0; live.browserPage = .records
    try await catalogWait { live.page?.total == 3 && !live.isSearching }
    live.requestUses()
    try await catalogWait { live.referenceUses != nil }
    let session = try #require(live.session)
    // Known stamps (the load reads none first), then no snapshot: the next read is the stub's `rows`, which fails once.
    await session.probeChanges(); await session.dropCachedTables()
    stub.failNext(CatalogError.invalid("cut"))
    live.requestUsers(of: "S", kind: .symbol, file: "part.SchLib")
    try await catalogWait { live.usesFailed(of: "S", kind: .symbol, file: "part.SchLib") }
    #expect(!live.usesFailed(of: "FP", kind: .footprint, file: "part.PcbLib") && live.usesError == nil)
    live.requestUsers(of: "S", kind: .symbol, file: "part.SchLib")
    try await catalogWait { live.usersLoaded(of: "S", kind: .symbol, file: "part.SchLib") }
    #expect(!live.usesFailed(of: "S", kind: .symbol, file: "part.SchLib"))
    #expect(await live.close())
}

@MainActor @Test func catalogHeaderSortNamesColumnsAndKeepsIdentityOrderAscending() async throws {
    let url = try CatalogFixture.make(extraRows: 20), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: store, scopes: scopes)
    await browser.load(); try await catalogWait { !browser.isSearching }
    let stock = try #require(browser.tableColumns.first { $0.title == "Stock" })
    #expect(browser.sortName(of: stock) == "Stock")
    // The key column is the mapped MPN column; the fixture's column 0 is that column.
    #expect(browser.sortName(of: nil) == browser.table?.columns[0].name)
    browser.setHeaderSort(column: "Stock", reversed: true)
    try await catalogWait { !browser.isSearching }
    let descending = browser.page?.rows.map(\.record.key)
    #expect(browser.sortColumn == "Stock" && browser.descending)
    browser.setHeaderSort(column: "Stock", reversed: false)
    try await catalogWait { !browser.isSearching }
    #expect(browser.page?.rows.map(\.record.key) != descending && !browser.descending)
    browser.setHeaderSort(column: nil, reversed: true)
    #expect(browser.sortColumn == nil && !browser.descending)
}

/// Home's Copy to…: the pure plan (skips with reasons, VisibleOnAdd carried with the right fieldmap number, key copied plain).
@MainActor @Test func dbLibCopyPlanSkipsWhatTheTargetCannotTakeAndNumbersVisibleOnAdd() throws {
    func map(_ number: Int, _ table: String, _ field: String, _ parameter: String, type: Int = 1, visible: Bool = false) -> String {
        "[FieldMap\(number)]\nOptions=FieldName=\(table).\(field)|TableNameOnly=\(table)|FieldNameOnly=\(field)|FieldType=\(type)|ParameterName=\(parameter)|" + (visible ? "VisibleOnAdd=True|" : "") + "\n"
    }
    let text = "[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\nConnectionString=Provider=fixture;\n[Table1]\nTableName=A\n[Table2]\nTableName=B\n"
        + map(1, "A", "K", "Key", type: 0, visible: true) + map(2, "A", "V", "Value") + map(3, "A", "X", "Xp") + map(4, "A", "Gone", "GoneP")
        + map(5, "A", "R", "[Bogus]") + map(6, "A", "Z", "Zp") + map(7, "A", "W", "[Description]", visible: true)
        + map(8, "B", "x", "Other") + map(9, "B", "y", "ZP")
    let definition = try DbLibReader.read(data: Data(text.utf8))
    let a = definition.tables[0], b = definition.tables[1]
    let plan = CatalogViewModel.dbLibCopyPlan(definition, from: a, to: b, fields: ["k", "V", "X", "R", "Z", "W"])
    // Key, Value and Description copy; the key becomes a plain mapping (addFieldMap writes FieldType 1). New sections follow fieldmap9.
    #expect(plan.copied == 3 && plan.edits == [
        .addFieldMap(table: "table2", column: "K", parameter: "Key"), .setVisibleOnAdd(mapping: "fieldmap10", true),
        .addFieldMap(table: "table2", column: "V", parameter: "Value"),
        .addFieldMap(table: "table2", column: "W", parameter: "[Description]"), .setVisibleOnAdd(mapping: "fieldmap12", true)])
    #expect(plan.skipped.map(\.parameter) == ["Xp", "GoneP", "[Bogus]", "Zp"])
    #expect(plan.skipped.map(\.reason) == ["already mapped", "no such field", "unknown reserved name", "already mapped"])
    // Copying B to A: x is A's X (case-insensitive), y is not a known field: nothing to copy.
    let none = CatalogViewModel.dbLibCopyPlan(definition, from: b, to: a, fields: ["K"])
    #expect(none.copied == 0 && none.edits.isEmpty && none.skipped.count == 2)
}

/// Copy to… is one transaction: one Undo step restores everything, on an unbound tab and on one bound to its Local SQLite (file and snapshot agree).
@MainActor @Test func dbLibHomeCopyMappingsIsOneTransactionOnUnboundAndBoundTabs() async throws {
    let catalog = try CatalogFixture.makePartQuery(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try Data(contentsOf: source), store = DocumentStore(), scopes = SecurityScopes()
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    let unbound = CatalogViewModel(url: source, store: store, scopes: scopes, settings: settings)
    await unbound.load()
    let definition = try #require(unbound.dbLib), from = definition.tables[0], to = definition.tables[1]
    let plan = CatalogViewModel.dbLibCopyPlan(definition, from: from, to: to, fields: nil)
    #expect(plan.copied > 0 && plan.copied + plan.skipped.count == definition.mappings.count)
    #expect(await unbound.editDbLib(plan.edits, label: "Copy Mappings"))
    #expect(unbound.operationError == nil && unbound.dbLibState?.undoCount == 1)
    #expect(unbound.dbLib.map { CatalogViewModel.mappingRows($0, table: $0.tables[1]).count } == plan.copied)
    await unbound.undoEdit()
    #expect(unbound.dbLib?.mappings.count == definition.mappings.count && unbound.dbLibState?.dirty == false)
    // Unconfigured: Test Connection says so.
    await unbound.testDbLibConnection()
    #expect(unbound.dbLibConnectionCheck?.ok == false && unbound.dbLibConnectionCheck?.message.contains("No connection configured") == true)
    #expect(unbound.actionResult?.contains("No connection configured") == true)
    #expect(await unbound.close())

    // Libraries binds the Local SQLite (Test Connection reports success only against that binding).
    await settings.add([source])
    let entry = try #require(settings.libraries.first?.library)
    await settings.setLocation(entry.id, role: .catalog, url: catalog)
    let bound = CatalogViewModel(url: source, backingCatalog: catalog, store: store, scopes: scopes, settings: settings)
    await bound.load()
    try await catalogWait { !bound.isSearching }
    let boundDefinition = try #require(bound.dbLib), target = boundDefinition.tables[1]
    let boundPlan = CatalogViewModel.dbLibCopyPlan(boundDefinition, from: boundDefinition.tables[0], to: target, fields: bound.dbLibFields(target))
    #expect(boundPlan.copied > 0)
    #expect(await bound.editDbLib(boundPlan.edits, label: "Copy Mappings"))
    #expect(bound.operationError == nil && bound.dbLibState?.undoCount == 1 && bound.dbLibState?.dirty == false)
    try DbLibReader.validate(try DbLibReader.read(source), catalog: try ComponentCatalogReader.read(catalog))
    #expect(bound.dbLib.map { CatalogViewModel.mappingRows($0, table: target).count } == boundPlan.copied)
    await bound.testDbLibConnection()
    #expect(bound.dbLibConnectionCheck?.ok == true && bound.dbLibConnectionCheck?.message.hasPrefix("Local SQLite reachable") == true)
    #expect(bound.actionResult?.hasPrefix("Local SQLite reachable") == true)
    await bound.refreshDbLibHome()
    #expect(bound.actionResult?.hasPrefix("Refreshed · ") == true)
    await bound.undoEdit()
    #expect(try Data(contentsOf: source) == original && bound.dbLib?.mappings.count == definition.mappings.count)
    try DbLibReader.validate(try DbLibReader.read(source), catalog: try ComponentCatalogReader.read(catalog))
    // Libraries removed the binding: the still readable former file is not "reachable".
    await settings.remove(entry)
    await bound.testDbLibConnection()
    #expect(bound.dbLibConnectionCheck?.ok == false && bound.dbLibConnectionCheck?.message.contains("no longer binds") == true)
    #expect(await bound.close())
}

/// A parameter or column the writer refuses (non-ASCII here) is skipped with a reason; the valid rows still copy.
@MainActor @Test func dbLibCopyPlanSkipsNamesTheWriterRefuses() throws {
    func map(_ number: Int, _ table: String, _ field: String, _ parameter: String) -> String {
        "[FieldMap\(number)]\nOptions=FieldName=\(table).\(field)|TableNameOnly=\(table)|FieldNameOnly=\(field)|FieldType=1|ParameterName=\(parameter)|\n"
    }
    let text = "[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\nConnectionString=Provider=fixture;\n[Table1]\nTableName=A\n[Table2]\nTableName=B\n"
        + map(1, "A", "Good", "GoodP") + map(2, "A", "Bad", "Bad\u{E9}") + map(3, "A", "Col\u{E9}", "ColP") + map(4, "A", "Fine", "[Description]")
    let definition = try DbLibReader.read(data: Data(text.utf8))
    let plan = CatalogViewModel.dbLibCopyPlan(definition, from: definition.tables[0], to: definition.tables[1], fields: nil)
    #expect(plan.edits == [.addFieldMap(table: "table2", column: "Good", parameter: "GoodP"), .addFieldMap(table: "table2", column: "Fine", parameter: "[Description]")])
    #expect(plan.skipped.map(\.reason) == ["name not writable", "name not writable"])
}

/// A target table the writer refuses (non-ASCII) gets no edits and every row says why; a target map repeating a key still counts all its entries.
@MainActor @Test func dbLibCopyPlanRefusesTargetTableAndReadsEveryUsedEntry() throws {
    func map(_ number: Int, _ table: String, _ entries: String) -> String {
        "[FieldMap\(number)]\nOptions=TableNameOnly=\(table)|\(entries)|\n"
    }
    func definition(target: String) throws -> DbLibDefinition {
        let text = "[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\nConnectionString=Provider=fixture;\n[Table1]\nTableName=A\n[Table2]\nTableName=\(target)\n"
            + map(1, "A", "FieldNameOnly=Dup|FieldType=1|ParameterName=P1") + map(2, "A", "FieldNameOnly=Good|FieldType=1|ParameterName=P2")
            + map(3, "A", "FieldNameOnly=Other|FieldType=1|ParameterName=P3")
            + map(4, target, "FieldNameOnly=First|FieldNameOnly=Dup|FieldType=1|ParameterName=Q1|ParameterName=P3")
        return try DbLibReader.read(data: Data(text.utf8))
    }
    let mixed = try definition(target: "B")
    let plan = CatalogViewModel.dbLibCopyPlan(mixed, from: mixed.tables[0], to: mixed.tables[1], fields: nil)
    // Dup hits the earlier duplicate column entry, Other hits the earlier duplicate parameter entry; Good copies.
    #expect(plan.edits == [.addFieldMap(table: "table2", column: "Good", parameter: "P2")])
    #expect(plan.skipped.map(\.parameter) == ["P1", "P3"] && plan.skipped.allSatisfy { $0.reason == "already mapped" })
    let refused = try definition(target: "R\u{E9}sistances")
    let none = CatalogViewModel.dbLibCopyPlan(refused, from: refused.tables[0], to: refused.tables[1], fields: nil)
    #expect(none.edits.isEmpty && none.copied == 0 && none.skipped.count == 3)
    #expect(none.skipped.allSatisfy { $0.reason.contains("table name") })
}

/// No registered library: no status, with or without a live session.
@MainActor @Test func connectionStatusIsNilForAnUnregisteredSource() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    #expect(await settings.connectionStatus(for: root.appending(path: "x.dblib")) == nil)
}

/// Q7 (owner 2026-11-11): Home's Test Connection on a live DbLib probes the login and the column discovery only: no session, no row
/// read, Settings untouched; the probe's tables are not kept (only a session lists tables).
@MainActor @Test func liveDbLibTestConnectionProbesColumnsOnlyAndKeepsTheTables() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts;Data Source=127.0.0.1,1")
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([source])
    let entry = try #require(settings.libraries.first?.library)
    settings.openLive = { _, _, _, _ in Issue.record("Test Connection loaded the rows"); throw CancellationError() }
    let failed = DatabaseConnectionStatus.failed(errorClass: "Network", message: "unreachable")
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, failing: failed), scopes: SecurityScopes(), settings: settings)
    func column(_ name: String, _ ordinal: Int) -> CatalogColumn { .init(name: name, ordinal: ordinal, type: "varchar", max_length: 255, nullable: true, collation: "SQL_Latin1_General_CP1_CI_AI", codepage: 1252) }
    let table = CatalogTable(schema: "dbo", name: "Parts", columns: [column("MPN", 1), column("Lifecycle", 2)])
    var probes: [DatabaseConnectionOptions] = []
    live.probeLive = { _, options in probes.append(options); return .init(host: "h", database: "parts", encrypted: true, tables: [table]) }
    await live.load()
    let section = try #require(live.dbLib?.tables.first)
    #expect(live.isLiveDbLib && live.session == nil && live.dbLibConnectionCheck == nil && live.dbLibFields(section) == nil && live.dbLibLiveStatus == failed)
    await live.testDbLibConnection()
    #expect(probes == [entry.connectionOptions] && live.dbLibConnectionCheck?.ok == true)
    #expect(live.dbLibConnectionCheck?.message == "SQL Server reachable · h · parts · 1 table · encrypted")
    #expect(live.dbLibLiveStatus == failed && settings.connections.isEmpty && live.dbLibFields(section) == nil && live.session == nil)
    // A failed probe says why.
    live.probeLive = { _, _ in throw DatabaseConnectionError(status: .needsCertificateTrust(fingerprint: "AB")) }
    await live.testDbLibConnection()
    #expect(live.dbLibConnectionCheck?.ok == false && live.dbLibConnectionCheck?.message.contains("not trusted") == true)
    #expect(probes.count == 1 && settings.connections.isEmpty)
    await live.refreshDbLibHome()
    #expect(live.actionResult == "Refresh failed: not connected. Reopen the DbLib to connect again.")
    // DF-926: with the shell's reconnect, Refresh Tables on the failed tab asks for the safe close/reopen instead.
    var reconnects = 0
    live.reconnect = { reconnects += 1; return false }
    await live.refreshDbLibHome()
    #expect(reconnects == 1 && live.actionResult == nil)
    live.reconnect = { reconnects += 1; return true }
    await live.refreshDbLibHome()
    #expect(reconnects == 2 && live.actionResult == "Reconnecting…")
    #expect(await live.close())
}

/// B1906: Home's Connection sheet on a live DbLib whose connection failed. Test probes the edited bytes unsaved, without a pin of the old
/// endpoint; Save writes the DbLib once (one Undo step), drops that pin, and asks the shell to reopen the tab; an unchanged Save is refused.
@MainActor @Test func liveDbLibConnectionSheetTestsUnsavedAndSaveDropsThePinAndReconnects() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try CatalogFixture.makeDbLib(for: url, provider: "SQLOLEDB;Initial Catalog=parts")
    let file = root.appending(path: "libraries.json"), pin = String(repeating: "ab", count: 32)
    let registry = try LibraryRegistry(url: file)
    let added = try await registry.add([source])
    try await registry.setConnectionOptions(added[0].id, encryption: .required, pinnedCertificateSHA256: pin)
    let settings = LibrarySettingsModel(url: file)
    settings.openLive = { _, _, _, _ in throw CancellationError() }
    #expect(await settings.registeredLibrary(at: source)?.pinnedCertificateSHA256 == pin)
    let live = CatalogViewModel(url: source, store: stubLiveStore(url, failing: .failed(errorClass: "Network", message: "unreachable")), scopes: SecurityScopes(), settings: settings)
    var probes: [(Data, DatabaseConnectionOptions)] = [], reconnects = 0
    live.probeLiveData = { data, options in probes.append((data, options)); return .init(host: "127.0.0.1", database: "parts", encrypted: true, tables: []) }
    live.reconnect = { reconnects += 1; return true }
    await live.load()
    #expect(live.isLiveDbLib && live.session == nil && live.canEditDbLib)
    let original = try Data(contentsOf: source)
    let fields = try await live.dbLibConnectionFields()
    #expect(fields == .init(server: "fixture.invalid", database: "parts", user: "fixture-user"))
    var moved = fields
    moved.server = "127.0.0.1"; moved.port = 1434
    let test = await live.testDbLibConnection(moved)
    #expect(test.ok && test.message == "SQL Server reachable · 127.0.0.1 · parts · 0 tables · encrypted")
    #expect(probes.count == 1 && probes[0].1.pinnedCertificateSHA256 == nil && String(decoding: probes[0].0, as: UTF8.self).contains("Data Source=127.0.0.1,1434;"))
    #expect(try Data(contentsOf: source) == original && reconnects == 0)
    // The unedited connection is tested with its own pin.
    _ = await live.testDbLibConnection(fields)
    #expect(probes.count == 2 && probes[1].1.pinnedCertificateSHA256 == pin && probes[1].0 == original)
    #expect(await live.saveDbLibConnection(moved) == nil)
    let saved = try Data(contentsOf: source)
    #expect(saved != original && String(decoding: saved, as: UTF8.self).contains("Data Source=127.0.0.1,1434;User ID=fixture-user;Password=fixture-secret;"))
    #expect(reconnects == 1 && live.dbLibConnectionEdited && live.dbLibState?.undoCount == 1)
    let after = await settings.registeredLibrary(at: source)
    #expect(after != nil && after?.pinnedCertificateSHA256 == nil && after?.pinnedCertificateEndpoint == nil && settings.connections.isEmpty)
    #expect(await live.saveDbLibConnection(moved)?.contains("unchanged") == true)
    #expect(await live.close())
}

/// Naming plan 5.3: the effective convention is detected from the headers (None without a unit header, Swiftium after an added `Voltage, V`), and a saved setting wins.
@MainActor @Test func catalogNamingConventionIsDetectedAndTheSettingOverridesIt() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([url])
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes(), settings: settings)
    await browser.load(); try await catalogWait { browser.namingDetection.basis > 0 }
    #expect(browser.namingConvention == .none && browser.namingStyle == QuantityStyle())
    #expect(settings.namingDetection(for: url) == browser.namingDetection)   // Settings reads the open tab's detection under its source
    let table = try #require(browser.table), session = try #require(browser.session), base = try #require(browser.summary?.snapshot)
    _ = try await session.apply([.addColumn(schema: table.schema, table: table.name, name: "Voltage, V")], base: base, label: "Add column")
    try await catalogWait { browser.namingConvention == .swiftium }
    #expect(browser.currentNamingDetection.detected == .swiftium)   // Home's text reads the current table's detection
    // The column is committed at once, so the file detects it too; a saved setting still sets the micro style.
    try await settings.setNaming(NamingSetting(convention: .swiftium, micro: .u), for: url)
    let forced = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes(), settings: settings)
    await forced.load(); try await catalogWait { forced.namingDetection.basis > 0 }
    #expect(forced.namingDetection.detected == .swiftium && forced.namingConvention == .swiftium && forced.namingStyle.micro == .u)
    #expect(await forced.close())
    #expect(settings.namingDetection(for: url)?.basis ?? 0 > 0)   // DF-1214: a closed tab keeps its last detection for Settings
    await browser.undoEdit()
    #expect(await browser.close())
}

/// Naming plan 5.1: a disabled DbLib table is not Home's, so its unit headers do not count toward the detection.
@MainActor @Test func catalogNamingDetectionSkipsDisabledDbLibTables() async throws {
    let catalog = try CatalogFixture.makePartQuery(), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    // Disabled (the replace hits every table; BOM_CON's unit header must not count either way) in the snapshot's embedded mapping and in the DbLib file alike, so the bound tab validates.
    try CatalogFixture.execute(catalog, sql: #"UPDATE __swiftium_metadata SET value=replace(value,'["SchemaName","dbo"],["Enabled","True"]]}','["SchemaName","dbo"],["Enabled","False"]]}') WHERE key='dblib'"#)
    let source = try CatalogFixture.makeDbLib(for: catalog)
    let browser = CatalogViewModel(url: source, backingCatalog: catalog, store: DocumentStore(), scopes: SecurityScopes(), settings: LibrarySettingsModel(url: root.appending(path: "libraries.json")))
    await browser.load(); try await catalogWait { browser.summary != nil }
    #expect(browser.dbLib?.tables.last?.value("enabled") == "False")
    let disabled = try #require(browser.summary?.tables.first { $0.name == "BOM_CON" }), session = try #require(browser.session), base = try #require(browser.summary?.snapshot)
    _ = try await session.apply([.addColumn(schema: disabled.schema, table: disabled.name, name: "Voltage, V")], base: base, label: "Add column")
    try await catalogWait { browser.summary?.snapshot != base }
    #expect(browser.namingDetection.quantity == 0 && browser.namingConvention == .none)
    await browser.undoEdit()
    #expect(await browser.close())
}

@Test func useIndexKeysFolderOnlyReferenceAsItemNamedLibrary() {
    let index = CatalogUseIndex([.init(kind: .symbol, path: "Symbols\\IC\\", item: "OSC", count: 2), .init(kind: .symbol, path: "Symbols/OSC.SchLib", item: "OSC", count: 1),
                                 .init(kind: .footprint, path: "Libs/Altium 1.0/", item: "FP", count: 1)])
    #expect(index.counts[CatalogUseIndex.fileKey(.symbol, "OSC.SchLib")]?["osc"] == 3)
    #expect(index.counts[CatalogUseIndex.fileKey(.footprint, "FP.PcbLib")]?["fp"] == 1)
}

/// A DigiKey stub whose series is `parts` (one page, series filtered).
private final class SeriesStub: SupplierClient, @unchecked Sendable {
    let provider = SupplierProvider.digikey
    let parts: [SupplierPart]
    init(_ parts: [SupplierPart]) { self.parts = parts }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { nil }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
    func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage {
        SupplierSeriesPage(parts: Array(parts.dropFirst(offset).prefix(limit)), total: parts.count, seriesFiltered: true)
    }
}

/// The series page (add-component S3): openSeries shows it and starts the fetch, Back clears it; Create writes the ticked members and opens 6b on them.
@MainActor @Test func seriesPageOpensClosesAndCreateOpensTheBatchOnTheNewRecords() async throws {
    func part(_ mpn: String) -> SupplierPart {
        // The voltage differs, so no member is "same parameters" as another and all three are ticked.
        SupplierPart(provider: .digikey, manufacturer: "Littelfuse Inc.", manufacturerPartNumber: mpn, description: "TVS", rawLifecycle: "Active", supplierPartNumber: "\(mpn)-ND",
                     parameters: ["Package / Case": "DO-214AC, SMA", "Voltage": mpn], series: "SMAJ", seriesID: "1")
    }
    let seed = part("SMAJ5.0A")
    let url = try CatalogFixture.make(), store = DocumentStore(), scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: store, scopes: scopes)
    let credentials = InMemorySupplierCredentialStore()
    try credentials.save(.digikey(clientID: "id", clientSecret: "secret"))
    browser.supplierCredentials = credentials
    let stub = SeriesStub([seed, part("SMAJ6.0A"), part("SMAJ7.0A")])
    browser.supplierClientFactory = { _ in stub }
    await browser.load()
    try await catalogWait { !browser.isSearching && browser.editState != nil }
    browser.openSeries(.part(seed))
    let series = try #require(browser.componentSeries)
    #expect(browser.visiblePage == .component && browser.component == nil && browser.componentBatch == nil)
    try await catalogWait { !series.isRunning && !series.isChecking && series.done > 0 }
    #expect(series.tickedIDs.count == 3)
    browser.closeComponent()
    #expect(browser.componentSeries == nil && browser.visiblePage == .records)
    browser.openSeries(.part(seed))
    let again = try #require(browser.componentSeries)
    try await catalogWait { !again.isRunning && !again.isChecking && again.done > 0 }
    again.footprint = .init(path: "part.PcbLib", item: "FP")   // the fixture maps a footprint slot: create() waits for one
    await browser.createSeries()
    #expect(browser.componentSeries == nil && browser.componentBatch?.keys.count == 3 && browser.visiblePage == .component)
    #expect(await browser.close())
}

/// A preview fits the item's drawn objects (owner 2026-11-22: a tall symbol drew tiny in a corner), never its paper or stale builder bounds.
@Test func previewFramesTheDrawnItemNotItsPaper() {
    let tall = PCBSceneObject(identity: .dimension(7), layer: .schematic, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 0, y: 9_000_000), width: 10))
    let scene = PCBScene(objects: [tall], semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 110_000_000, maxY: 85_000_000), document: DocumentID())
    let framed = CatalogPreviewViewer.framed(scene, symbol: true, paper: .init(red: 1, green: 1, blue: 1))
    #expect(framed.objects.count == 2 && framed.objects[0].identity == LibraryViewer.paperIdentity)
    #expect(framed.bounds.minY > -100 && framed.bounds.maxY < 9_000_100 && framed.bounds.maxY >= 9_000_000 && framed.bounds.width < 100)
    #expect(CatalogPreviewViewer.framed(scene, symbol: false, paper: .init(red: 1, green: 1, blue: 1)).objects.count == 1)
}

/// intlib-catalog U1: an IntLib tab is the records table and the component page of any catalog, read-only: search, header sort, the
/// Symbol / Footprint tags on the embedded entries, the page with no supplier work, Back. Work counts: one file read for the rows, one
/// listing for the tags (scenario "intlib-tab-open").
@MainActor @Test func intLibTabShowsTheRecordsAndAReadOnlyComponentPage() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try IntegratedCatalogFixture.make(in: root)
    let browser = CatalogViewModel(url: url, integrated: true, store: DocumentStore(), scopes: SecurityScopes())
    let start = ContinuousClock.now
    await browser.load()
    try await catalogWait { !browser.isSearching && browser.page?.rows.count == 2 && browser.pageResolutions.count == 2 }
    let elapsed = ContinuousClock.now - start
    let session = try #require(browser.session)
    guard case let .integrated(_, resolver)? = browser.partSource(scopes: SecurityScopes(), owner: .make()) else { Issue.record("Place Part keeps the IntLib listing"); return }
    PerfBaseline.check("intlib-tab-open", .loading, elapsed, ["intlib.fileReads": session.statementCount, "intlib.listingReads": await resolver.listingReads])
    #expect(browser.visiblePage == .records && browser.browserPages == [.records] && browser.table?.name == "Components" && browser.tableCount == 2)
    #expect(browser.page?.total == 2 && !browser.canEdit && browser.entries.count == 2)
    let rows = try #require(browser.page?.rows)
    let symbol = try #require(rows.first { $0.record.cells[0] == .text("Symbol") }), other = try #require(rows.first { $0.record.cells[0] == .text("Other") })
    // The symbol and its first footprint are the embedded entries ("Spare" is exempt: one footprint resolves); Other's symbol is missing.
    #expect(browser.referenceTags(for: symbol).map(\.status) == [.found, .found, .missing] && !browser.referenceTags(for: symbol).contains(where: \.isIssue))
    #expect(browser.brokenLinkRecords == [other.record.key])
    #expect(browser.pageResults(symbol)?[1].candidates.first?.embeddedPath == "PCBLib/0.pcblib")
    // U2: Edit Symbol / Edit Footprint targets: the one selected record's embedded entries; none for a missing symbol or no selection.
    #expect(browser.embeddedEntry(.symbol) == nil)
    browser.selectedKeys = [symbol.record.key]
    try await catalogWait { browser.selected?.record.key == symbol.record.key }
    #expect(browser.embeddedEntry(.symbol)?.embeddedPath?.hasPrefix("SchLib/") == true && browser.embeddedEntry(.footprint)?.embeddedPath == "PCBLib/0.pcblib")
    browser.selectedKeys = [other.record.key]
    try await catalogWait { browser.selected?.record.key == other.record.key }
    #expect(browser.embeddedEntry(.symbol) == nil)
    browser.selectedKeys = []
    browser.query = "yageo"
    try await catalogWait { !browser.isSearching && browser.page?.total == 1 }
    #expect(browser.page?.rows.first?.record.key == symbol.record.key)
    browser.query = ""
    browser.setHeaderSort(column: "Name", reversed: true)
    try await catalogWait { !browser.isSearching && browser.page?.rows.first?.record.key == symbol.record.key }
    browser.setHeaderSort(column: "Name", reversed: false)
    try await catalogWait { !browser.isSearching && browser.page?.rows.first?.record.key == other.record.key }
    // The component page: read-only, nothing asked; its rail previews the embedded footprint; Back returns to the record.
    browser.openComponents([symbol.record.key])
    let detail = try #require(browser.component)
    #expect(browser.visiblePage == .component && !browser.canEdit)
    try await catalogWait { detail.slots.contains { $0.kind == .footprint && $0.entry != nil } }
    browser.previewComponent(detail.slots.first { $0.kind == .footprint && $0.entry != nil })
    try await catalogWait { browser.footprintPreview.scene != nil && browser.symbolPreview.scene != nil }
    #expect(browser.footprintPreview.entry?.embeddedPath == "PCBLib/0.pcblib" && !detail.isFetching && detail.enrichment == nil && browser.activity == nil)
    #expect(browser.embeddedEntry(.footprint)?.embeddedPath == "PCBLib/0.pcblib" && browser.embeddedEntry(.symbol) != nil)
    browser.closeComponent()
    #expect(browser.visiblePage == .records && browser.selection == symbol.record.key)
    // Two records selected: an IntLib has no supplier sync, so Open shows the first record's page (6a), never the batch page (6b).
    browser.openComponents([symbol.record.key, other.record.key])
    #expect(browser.componentBatch == nil && browser.component != nil && browser.visiblePage == .component)
    #expect(await browser.close())
}

/// Show in Library's `reveal` on a generated Local SQLite catalog: the row found opens its component page with the record
/// selected and no reason; a deleted row, a missing table and a catalog not connected each answer one line.
@MainActor @Test func revealOpensTheRowsPageOrSaysWhyNot() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    #expect(await browser.reveal("DUP", table: "Parts") == "catalog.sqlite is not connected.")
    await browser.load(); try await catalogWait { !browser.isSearching }
    #expect(await browser.reveal("DUP", table: "dbo.parts") == nil)
    #expect(browser.browserPage == .component && browser.selection != nil && browser.component?.keys.first == browser.selection)
    #expect(await browser.reveal("NOPE", table: "Parts") == "NOPE is not in catalog.sqlite table Parts.")
    #expect(await browser.reveal("DUP", table: "Missing") == "catalog.sqlite has no table Missing.")
    #expect(await browser.close())
}
