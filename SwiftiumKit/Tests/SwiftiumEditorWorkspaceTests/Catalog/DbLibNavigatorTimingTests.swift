import Foundation
import SwiftiumEditorLibrary
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace

// R1 DbLib navigator timing. `dbLibNavigatorBaselineTiming` uses only API that b9b56b17 already had, so this file alone can be
// copied onto that commit to time the old (eager) navigator with the same logic; `dbLibNavigatorGroupsLoadOnlyWhenOpened`
// (CatalogBrowserTests) checks the lazy groups. Both print `DBLIB-TIMING` lines.

/// Waits up to `limit` for `condition`; false when it never held.
@MainActor private func timingWait(_ limit: Duration = .seconds(60), _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    return condition()
}
private func timingMS(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    return String(format: "%.2fms", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
}

/// The L4 catalog plus `count` rows, row 16 + n linking item `S<n>` of `big.SchLib` and `F<n>` of `big.PcbLib`, those two
/// libraries with `count` items each, and a DbLib for it, in one temporary folder.
private func largeDbLibFixture(count: Int = 2000) async throws -> (catalog: URL, source: URL, root: URL) {
    let catalog = try CatalogFixture.make(extraRows: count), root = catalog.deletingLastPathComponent()
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET SymbolPath='big.SchLib', Symbol='S'||(__swiftium_id-16), FootprintPath='big.PcbLib', Footprint='F'||(__swiftium_id-16) WHERE __swiftium_id>=16;")
    for (name, prefix) in [("big.SchLib", "S"), ("big.PcbLib", "F")] {
        let url = root.appending(path: name)
        try await LibraryFile.create(at: url)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let editor = try await store.library(at: url, for: owner)
        var adds: [LibraryEdit] = []
        for n in 0..<count { adds.append(.add(try await editor.newItemDraft(named: "\(prefix)\(n)"))) }
        _ = try await editor.apply(adds, base: await editor.current.token)
        try await editor.save()
        await store.releaseLibraryOwner(owner)
    }
    return (catalog, try CatalogFixture.makeDbLib(for: catalog), root)
}

/// The main-actor work the sidebar's body does per evaluation, timed over 20 runs: an open library editor item's "used by" lookup
/// and the smart view filter.
@MainActor private func navigatorBodyTiming(_ browser: CatalogViewModel) -> String {
    let clock = ContinuousClock(), runs = 20
    let usedBy = clock.measure { for _ in 0..<runs { _ = browser.uses(of: "S1000", kind: .symbol, file: "big.SchLib") } } / runs
    let smart = clock.measure { for _ in 0..<runs { _ = browser.smartRows(.endOfLife) } } / runs
    return "usedBy=\(timingMS(usedBy)) smartViews=\(timingMS(smart))"
}

/// Five record clicks on the loaded page: selection set to the inspected record shown (`selected`), average and worst.
@MainActor private func selectionClickTiming(_ browser: CatalogViewModel) async throws -> String {
    let clock = ContinuousClock(), keys = (browser.page?.rows ?? []).dropFirst(3).prefix(5).map(\.record.key)
    var times: [Duration] = []
    for key in keys {
        let start = clock.now
        browser.selection = key
        #expect(try await timingWait { browser.selected?.record.key == key })
        times.append(clock.now - start)
    }
    let total = times.reduce(Duration.zero, +)
    return "clicks=\(times.count) avg=\(timingMS(total / max(times.count, 1))) max=\(timingMS(times.max() ?? .zero))"
}

/// Before/after evidence: the open, whether a whole-catalog uses scan runs with nothing expanded, the sidebar's per-body
/// main-actor work, record clicks and (when the libraries are known) one library listing.
private let dbLibTimingEnabled = ProcessInfo.processInfo.environment["SWIFTIUM_TIMING"] == "1"
@MainActor @Test(.enabled(if: dbLibTimingEnabled, "2000-item timing: run with SWIFTIUM_TIMING=1")) func dbLibNavigatorBaselineTiming() async throws {
    let fixture = try await largeDbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), clock = ContinuousClock(), start = clock.now
    let browser = try #require(await model.openCatalog(fixture.source, backingCatalog: fixture.catalog))
    #expect(try await timingWait { browser.summary != nil })
    let summaryAt = clock.now - start
    #expect(try await timingWait { browser.page != nil && !browser.isSearching })
    let opened = clock.now - start
    print("DBLIB-TIMING baseline summaryAt=\(timingMS(summaryAt))")
    // b9b56b17 scans every record once the session binds; R1 only when a group or a "used by" list asks.
    let scanned = try await timingWait(.seconds(5)) { browser.referenceUses != nil }
    let scan = scanned ? timingMS(clock.now - start) : "none"
    print("DBLIB-TIMING baseline rows=\(browser.summary?.counts.first ?? 0) open=\(timingMS(opened)) usesScanWithNothingOpen=\(scan)")
    print("DBLIB-TIMING baseline body \(navigatorBodyTiming(browser))")
    print("DBLIB-TIMING baseline select \(try await selectionClickTiming(browser))")
    await browser.grantRoot(fixture.root)
    #expect(await model.closeAll())
}

/// Open to summary and to the first page of `catalog` bound to `dbLib`; with SWIFTIUM_TIMING=1 the `DBLIB-PHASE` lines split it:
/// `session.backendOpen` (open and schema checks), `session.counts` (one count statement), `session.open`, `vm.summarySet`, `vm.firstPage`.
@MainActor private func catalogOpenTiming(_ label: String, catalog: URL, dbLib: URL) async throws {
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), clock = ContinuousClock(), start = clock.now
    let browser = try #require(await model.openCatalog(dbLib, backingCatalog: catalog))
    #expect(try await timingWait { browser.summary != nil })
    let summaryAt = clock.now - start
    // A DbLib opens on Home: the first table's page is the user's first click.
    let pick = clock.now
    browser.tableIndex = 0
    #expect(try await timingWait { browser.page != nil && !browser.isSearching })
    let counts = browser.summary?.counts ?? []
    print("DBLIB-TIMING \(label) rows=\(counts.reduce(0, +)) tables=\(counts.count) summaryAt=\(timingMS(summaryAt)) firstPage=\(timingMS(clock.now - pick))")
    #expect(await model.closeAll())
}

/// Open of a real Local SQLite catalog (SWIFTIUM_TIMING_CATALOG) bound to its DbLib (SWIFTIUM_TIMING_DBLIB, default a fixture DbLib).
/// The catalog is opened from a temp copy, so the original is never touched.
private let dbLibTimingCatalog = ProcessInfo.processInfo.environment["SWIFTIUM_TIMING_CATALOG"]
@MainActor @Test(.enabled(if: dbLibTimingEnabled && dbLibTimingCatalog != nil, "run with SWIFTIUM_TIMING=1 and SWIFTIUM_TIMING_CATALOG=<path>")) func dbLibCatalogCopyOpenTiming() async throws {
    let source = URL(filePath: try #require(dbLibTimingCatalog))
    let root = FileManager.default.temporaryDirectory.appending(path: "dblib-copy-timing-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let catalog = root.appending(path: source.lastPathComponent)
    try FileManager.default.copyItem(at: source, to: catalog)
    let dbLib = try ProcessInfo.processInfo.environment["SWIFTIUM_TIMING_DBLIB"].map { URL(filePath: $0) } ?? CatalogFixture.makeDbLib(for: catalog)
    try await catalogOpenTiming("copy", catalog: catalog, dbLib: dbLib)
}

/// The shape of the owner's catalog copy: 45 tables, 11,117 rows (Parts 249, then 44 copies of 247 of its rows).
private func ownerShapedCatalogFixture() throws -> URL {
    let catalog = try CatalogFixture.make(extraRows: 246)
    for index in 2...45 {
        let name = "T\(index)"
        try CatalogFixture.execute(catalog, sql: """
        CREATE TABLE \(name)(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT, MPN TEXT, Value TEXT, SymbolPath TEXT, Symbol TEXT, FootprintPath TEXT, Footprint TEXT,
          AlternatePath TEXT, Alternate TEXT, Stock INTEGER, Unmapped TEXT) STRICT;
        INSERT INTO \(name) SELECT * FROM Parts WHERE __swiftium_id NOT IN (7, 11);
        UPDATE __swiftium_metadata SET value=json_insert(value,'$[#]',json_set(json_extract(value,'$[0]'),'$.name','\(name)')) WHERE key='tables';
        UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('{"name":"Table\(index)","options":[["TableName","\(name)"],["SchemaName","dbo"],["Enabled","True"]]}')) WHERE key='dblib';
        """)
    }
    return catalog
}
@MainActor @Test(.enabled(if: dbLibTimingEnabled, "45-table timing: run with SWIFTIUM_TIMING=1")) func dbLibOwnerShapedCatalogOpenTiming() async throws {
    let catalog = try ownerShapedCatalogFixture()
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    try await catalogOpenTiming("owner-shaped", catalog: catalog, dbLib: try CatalogFixture.makeDbLib(for: catalog))
}

/// R1: with every DbLib navigator group closed nothing scans, lists or counts; opening a table loads only its first page, opening
/// a "used by" list scans the records once (the sidebar's calls; a hosted check that closed
/// groups start nothing is `closedDbLibNavigatorGroupsStartNoLoad`). Prints `DBLIB-TIMING lazy` lines (fixture and
/// timings in DbLibNavigatorTimingTests.swift).
@MainActor @Test(.enabled(if: dbLibTimingEnabled, "2000-item timing: run with SWIFTIUM_TIMING=1")) func dbLibNavigatorGroupsLoadOnlyWhenOpened() async throws {
    let fixture = try await largeDbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), clock = ContinuousClock()
    let browser = try #require(await model.openCatalog(fixture.source, backingCatalog: fixture.catalog))
    #expect(try await timingWait { browser.page != nil && !browser.isSearching })
    await browser.grantRoot(fixture.root)
    // Every navigator load starts synchronously and counts: none has.
    #expect(browser.navigatorLoadStarts == 0)
    #expect(browser.referenceUses == nil && browser.useIndex == nil && browser.tableRecords.isEmpty)
    print("DBLIB-TIMING lazy closed body \(navigatorBodyTiming(browser))")
    print("DBLIB-TIMING lazy closed select \(try await selectionClickTiming(browser))")
    // A table group: its first page only.
    let table = try #require(browser.summary?.tables.first)
    var start = clock.now
    browser.navigatorGroup(.table(table), open: true)
    #expect(try await timingWait { browser.tableRecords["dbo.Parts"] != nil })
    // Loaded once per content snapshot: reopening reuses the page.
    browser.navigatorGroup(.table(table), open: false); browser.navigatorGroup(.table(table), open: true)
    #expect(browser.navigatorLoadStarts == 1)
    let records = try #require(try browser.tableRecords["dbo.Parts"]?.get())
    print("DBLIB-TIMING lazy open table=\(timingMS(clock.now - start)) shown=\(records.shown) total=\(records.total)")
    #expect(records.shown == 200 && records.total == 2003 && browser.referenceUses == nil)
    // A content change drops the cached page; the open group's next call loads the new content. Undo returns to clean.
    let doomed = try #require(records.rows.first { $0.record.key.row > 16 && $0.record.key.row != 116 }?.record.key)
    browser.selection = doomed
    #expect(try await timingWait { browser.selected?.record.key == doomed })
    await browser.deleteSelected()
    #expect(try await timingWait { browser.tableRecords.isEmpty })
    #expect(browser.operationError == nil)
    browser.navigatorGroup(.table(table), open: true)
    #expect(try await timingWait { (try? browser.tableRecords["dbo.Parts"]?.get())?.total == 2002 })
    await browser.undoEdit()
    #expect(try await timingWait { browser.tableRecords.isEmpty && browser.summary?.counts.first == 2003 })
    // The uses scan runs once when a "used by" list asks.
    start = clock.now
    browser.requestUses()
    #expect(try await timingWait { browser.useIndex != nil } && browser.usesError == nil)
    print("DBLIB-TIMING lazy open uses=\(timingMS(clock.now - start))")
    #expect(browser.uses(of: "S100", kind: .symbol, file: "BIG.SchLib").map(\.id.row) == [116])
    print("DBLIB-TIMING lazy open body \(navigatorBodyTiming(browser))")
    print("DBLIB-TIMING lazy open select \(try await selectionClickTiming(browser))")
    #expect(await model.closeAll())
}

/// R12: typing into the records search field one character at a time; per keystroke the time until the new page shows, the time in
/// `session.page` and in the link resolution, and whether the old rows stayed (no flicker) while the search ran.
@MainActor @Test(.enabled(if: dbLibTimingEnabled, "2000-item timing: run with SWIFTIUM_TIMING=1")) func catalogSearchKeystrokeTiming() async throws {
    let fixture = try await largeDbLibFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore()), clock = ContinuousClock()
    let browser = try #require(await model.openCatalog(fixture.source, backingCatalog: fixture.catalog))
    #expect(try await timingWait { browser.page != nil && !browser.isSearching })
    await browser.grantRoot(fixture.root)
    let resolvable = try await timingWait(.seconds(10)) { !browser.pageResolutions.isEmpty }
    print("DBLIB-TIMING search start resolutions=\(resolvable)")
    let session = try #require(browser.session), table = try #require(browser.table)
    var typed = ""
    for character in "part" {
        typed.append(character)
        let start = clock.now
        browser.query = typed
        var stale = false
        let arrived = try await timingWait { stale = stale || browser.pageResolutions.isEmpty; return !browser.isSearching }
        let page = clock.now - start
        let resolved = try await timingWait(.seconds(10)) { !browser.pageResolutions.isEmpty }
        let resolve = clock.now - start - page
        let direct = clock.now
        _ = try await session.page(typed, schema: table.schema, table: table.name, mode: .unicodeFolded, limit: 200)
        print("DBLIB-TIMING search \"\(typed)\" page=\(timingMS(page)) sessionPage=\(timingMS(clock.now - direct)) resolve=\(timingMS(resolve)) arrived=\(arrived) resolved=\(resolved) resolutionsClearedDuringSearch=\(stale) total=\(browser.page?.total ?? -1)")
    }
    #expect(await model.closeAll())
}
