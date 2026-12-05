import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

/// Request log shared by the stub providers: every `part` call in order and the most calls ever in flight at once.
private actor Recorder {
    var calls: [String] = []
    /// Every `search` call as "provider keyword".
    var searches: [String] = []
    var inFlight = 0, maxInFlight = 0
    func begin(_ call: String) { calls.append(call); inFlight += 1; maxInFlight = max(maxInFlight, inFlight) }
    func end() { inFlight -= 1 }
    func searched(_ call: String) { searches.append(call) }
}
/// Answers `part` from `answer` after `delay` seconds, whatever its task's cancellation (a stale answer still arrives).
private struct StubClient: SupplierClient {
    let provider: SupplierProvider
    let recorder: Recorder
    var delay = 0.0
    /// Set: `part` answers when it is signalled instead of after `delay` (B1875: a test that cancels during the first answer).
    var hold: DispatchSemaphore? = nil
    let answer: @Sendable (String) throws -> SupplierPart?
    var searchAnswer: @Sendable (String) throws -> [SupplierPart] = { _ in [] }
    var searchDelay = 0.0
    /// Answers `part(supplierPartNumber:)`, logged in `calls` as "provider #number".
    var numberAnswer: @Sendable (String) throws -> SupplierPart? = { _ in nil }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] {
        await recorder.searched("\(provider.rawValue) \(keyword)")
        let seconds = max(searchDelay, 0.001)
        await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.resume() } }
        return try searchAnswer(keyword)
    }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? {
        await recorder.begin("\(provider.rawValue) \(manufacturerPartNumber)")
        let seconds = max(delay, 0.001)
        if let hold { await withCheckedContinuation { done in DispatchQueue.global().async { hold.wait(); hold.signal(); done.resume() } } }
        else { await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.resume() } } }
        await recorder.end()
        return try answer(manufacturerPartNumber)
    }
    func part(supplierPartNumber: String) async throws -> SupplierPart? {
        await recorder.begin("\(provider.rawValue) #\(supplierPartNumber)"); await recorder.end()
        return try numberAnswer(supplierPartNumber)
    }
}
private func part(_ provider: SupplierProvider, _ mpn: String, _ status: String?) -> SupplierPart {
    SupplierPart(provider: provider, manufacturer: "M", manufacturerPartNumber: mpn, description: "", rawLifecycle: status)
}
private func store(_ providers: SupplierProvider...) throws -> InMemorySupplierCredentialStore { try store(providers) }
private func store(_ providers: [SupplierProvider]) throws -> InMemorySupplierCredentialStore {
    let store = InMemorySupplierCredentialStore()
    for provider in providers { try store.save(provider == .digikey ? .digikey(clientID: "i", clientSecret: "s") : .mouser(apiKey: "k")) }
    return store
}
@MainActor private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
/// A Local SQLite fixture browser with the lifecycle columns added (committed at once, a history barrier) and the page reloaded.
@MainActor private func lifecycleBrowser(extraRows: Int, sql: String? = nil) async throws -> CatalogViewModel {
    let url = try CatalogFixture.make(extraRows: extraRows)
    if let sql { try CatalogFixture.execute(url, sql: sql) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.editState != nil }
    let columns = (browser.table?.columns.count ?? 0) + browser.missingLifecycleColumns.count
    await browser.addLifecycleColumns()
    try await wait { browser.page?.rows.first?.columns.count == columns && !browser.isSearching }
    return browser
}
/// Closes the browser (every edit is already committed).
/// Waits (hang guard 60 s) until the run has asked its first part.
private func firstAsk(_ recorder: Recorder) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while await recorder.calls.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await recorder.calls.count == 1)
}
@MainActor private func close(_ browser: CatalogViewModel) async throws {
    #expect(await browser.close())
}
private let today = Date(timeIntervalSince1970: 1_800_000_000)
/// A several-components page over `rows` (default: the loaded page's) holding the test's own `run`; its `apply()` is Update n records.
@MainActor private func attach(_ run: SupplierSync, to browser: CatalogViewModel, rows: [CatalogInspection]? = nil) throws -> ComponentBatch {
    let rows = try rows ?? #require(browser.page).rows, session = try #require(browser.session)
    let batch = ComponentBatch(keys: rows.map(\.record.key), rows: rows, session: session, resolver: nil, overrides: browser.supplierFields, sync: run, owner: browser)
    browser.componentBatch = batch
    return batch
}

/// Targets: the selection, else the loaded rows with an MPN (row 15 has none), at most 200. Lifecycle columns are optional.
@MainActor @Test func supplierSyncTargetsTheSelectionOrThePageRowsWithAnMPN() async throws {
    let url = try CatalogFixture.make(extraRows: 250)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let plain = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await plain.load(); try await wait { !plain.isSearching && plain.page != nil }
    // The first 200 rows (the page shows every row since 2026-11-22).
    let rows = Array(try #require(plain.page).rows.prefix(200)), base = try #require(plain.page).snapshot
    let bare = SupplierSync(rows: rows, base: base, store: try store(.digikey))
    #expect(bare.total == 199 && bare.message == SupplierSync.noWritableFields && bare.notice == nil)
    #expect(await plain.close())

    let browser = try await lifecycleBrowser(extraRows: 250)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let shown = try #require(browser.page), page = (rows: Array(shown.rows.prefix(200)), snapshot: shown.snapshot)
    #expect(page.rows.count == 200 && SupplierSync.targets(page.rows, selection: []).count == 200)
    #expect(SupplierSync(rows: page.rows, base: page.snapshot).total == 199 && SupplierSync(rows: page.rows + page.rows, base: page.snapshot).total == 200)
    #expect(SupplierSync(rows: page.rows, base: page.snapshot).message == nil)
    let selected = SupplierSync.targets(page.rows, selection: [page.rows[3].record.key])
    #expect(selected.map(\.record.key) == [page.rows[3].record.key] && SupplierSync(rows: selected, base: page.snapshot).total == 1)
    let noMPN = SupplierSync(rows: SupplierSync.targets(page.rows, selection: [page.rows[2].record.key]), base: page.snapshot)
    #expect(noMPN.total == 0 && noMPN.message == SupplierSync.noTargets)
    browser.selection = page.rows[3].record.key
    browser.supplierCredentials = InMemorySupplierCredentialStore()
    await browser.beginSupplierSync()
    // One record opens its own page (6a), which has its own Apply.
    #expect(browser.component?.keys == [page.rows[3].record.key] && browser.componentBatch == nil)
    browser.endComponent()
    // Several selected rows: Sync targets those records, and the focused record (Edit, Delete) is off.
    browser.selectedKeys = [page.rows[3].record.key, page.rows[4].record.key]
    #expect(browser.selection == nil && SupplierSync.targets(page.rows, selection: browser.selectedKeys).count == 2)
    await browser.beginSupplierSync()
    try await wait { browser.supplierSync != nil }
    #expect(browser.componentBatch?.keys.count == 2 && browser.supplierSync?.total == 2)
    browser.endComponent()
    browser.selectedKeys = [page.rows[4].record.key]
    #expect(browser.selection == page.rows[4].record.key)
    try await close(browser)
}

/// One request at a time in record order, providers in order with the first exact hit winning (Mouser's pacing is the client's, see MouserClientTests);
/// Unknown over an empty Lifecycle is a change (see the explicit-mapping test for the kept case), not found and failures propose nothing; the first 429 stops the run and keeps the proposals so far.
/// Apply commits the ticked changes as one undo step; a second review on the old snapshot is refused whole.
@MainActor @Test func supplierSyncRunsSequentiallyStopsAt429AndAppliesOneTransaction() async throws {
    let browser = try await lifecycleBrowser(extraRows: 6)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page), recorder = Recorder()
    let digikey: @Sendable (String) throws -> SupplierPart? = { mpn in
        switch mpn {
        case "DUP": part(.digikey, mpn, "Active")
        case "PART-16": part(.digikey, mpn, nil)
        case "PART-18": throw SupplierError.http(status: 500)
        default: nil
        }
    }
    let mouser: @Sendable (String) throws -> SupplierPart? = { mpn in
        switch mpn {
        case "PART-17": part(.mouser, mpn, "Obsolete")
        case "PART-20": throw SupplierError.http(status: 429)
        default: nil
        }
    }
    func sync() throws -> SupplierSync {
        SupplierSync(rows: page.rows, base: page.snapshot, today: today, store: try store(.mouser, .digikey), makeClient: { credential in
            StubClient(provider: credential.provider, recorder: recorder, answer: credential.provider == .digikey ? digikey : mouser)
        })
    }
    let run = try sync()
    #expect(run.total == 8)
    run.start(); run.start()
    #expect(run.isRunning)
    try await wait { !run.isRunning }
    let calls = await recorder.calls, maxInFlight = await recorder.maxInFlight
    #expect(calls == ["digikey DUP", "digikey DUP", "digikey PART-16", "digikey PART-17", "mouser PART-17", "digikey PART-18", "mouser PART-18",
                                     "digikey PART-19", "mouser PART-19", "digikey PART-20", "mouser PART-20"])
    #expect(maxInFlight == 1)
    #expect(run.message == SupplierSync.rateLimited)
    let day = CatalogDraft.checkedDay(today)
    #expect(run.proposals.map(\.status) == [.change, .change, .change, .change, .failed("DigiKey: supplier HTTP 500"), .notFound])
    #expect(run.proposals.map(\.ticked) == [true, true, true, true, false, false])
    #expect(run.proposals.map { $0.change(.lifecycle)?.proposed } == ["Active", "Active", "Unknown", "Obsolete", nil, nil])
    #expect(run.proposals[0].change(.lifecycleChecked)?.proposed == day && run.proposals[0].change(.lifecycle)?.current == nil && run.proposals[3].provider == .mouser
            && run.proposals[2].change(.lifecycleChecked)?.proposed == day)
    run.tick(1, false)
    #expect(!run.proposals[1].ticked && run.edits.count == 3)

    let stale = try sync()
    let batch = try attach(run, to: browser)
    await batch.apply()
    try await wait { browser.editState?.undoCount == 1 && !browser.isSearching && browser.page?.snapshot != page.snapshot }
    #expect(browser.supplierSync == nil && browser.operationError == nil)
    let lifecycle = try #require(browser.page?.rows.first?.columns.firstIndex { $0.name == "Lifecycle" })
    #expect(browser.page?.rows.prefix(5).map { $0.record.cells[lifecycle] } == [.text("Active"), .null, .null, .text("Unknown"), .text("Obsolete")])
    #expect(browser.page?.rows.first?.record.cells[lifecycle + 1] == .text(day))

    // A review over rows read before Apply (their prior cells are old): refused whole, nothing applied, the proposals stay.
    stale.start()
    try await wait { !stale.isRunning }
    let old = try attach(stale, to: browser, rows: page.rows)
    await old.apply()
    #expect(old.operationError == SupplierSync.conflict && browser.supplierSync === stale && browser.editState?.undoCount == 1)
    browser.endComponent()
    await browser.undoEdit()
    try await wait { browser.editState?.undoCount == 0 && !browser.isSearching && browser.page?.rows.first?.record.cells[lifecycle] == .null }
    try await close(browser)
}

/// Cancel (or closing the review) stops the run: the pending answer is dropped and nothing more is asked. No credential: a hint.
@MainActor @Test func supplierSyncCancelDropsTheStaleAnswer() async throws {
    let browser = try await lifecycleBrowser(extraRows: 2)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page), recorder = Recorder(), hold = DispatchSemaphore(value: 0)
    defer { hold.signal() }  // a throw before the release never leaves the stub's thread blocked (an extra signal is harmless)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { credential in
        StubClient(provider: credential.provider, recorder: recorder, hold: hold) { part(.digikey, $0, "Active") }
    }
    _ = try attach(run, to: browser)
    run.start()
    // B1875: cancel while the first answer is pending, whatever the load (a fixed 100 ms sleep let it land and the next ask start).
    try await firstAsk(recorder)
    #expect(run.isRunning)
    browser.endComponent()
    #expect(!run.isRunning && run.message == "Cancelled after 0 of 4.")
    hold.signal()
    try await Task.sleep(for: .milliseconds(600))
    let calls = await recorder.calls
    #expect(run.proposals.isEmpty && calls.count == 1)

    let none = SupplierSync(rows: page.rows, base: page.snapshot, store: InMemorySupplierCredentialStore())
    none.start()
    try await wait { !none.isRunning }
    #expect(none.message == SupplierLookup.missingCredential && none.proposals.isEmpty)
    try await close(browser)
}

/// An explicit Lifecycle mapping (here the Value column) wins; Lifecycle Checked binds through the added same-name column.
@MainActor @Test func supplierSyncWritesExplicitThenImplicitRoleColumns() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value|','ParameterName=Lifecycle|') WHERE key='dblib';")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    #expect(page.rows[0].columns.map(\.name).last == "Lifecycle Checked" && page.rows[0].columns.count == 11)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, today: today, store: try store(.digikey), makeClient: { credential in
        StubClient(provider: credential.provider, recorder: Recorder()) { part(.digikey, $0, "NRND") }
    })
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.map { $0.change(.lifecycle)?.current } == ["Café", "second"] && run.proposals.allSatisfy { $0.change(.lifecycle)?.proposed == "NRND" && $0.status == .change })
    guard case let .edit(_, _, cells)? = run.edits.first else { Issue.record("no edit"); return }
    #expect(cells[1] == .text("NRND") && cells[10] == .text(CatalogDraft.checkedDay(today)) && cells[0] == .text("DUP"))
    try await close(browser)
}

private func remap(_ pairs: (from: String, to: String)...) -> String {
    "UPDATE __swiftium_metadata SET value=" + pairs.reduce("value") { "replace(\($0),'\($1.from)','\($1.to)')" } + " WHERE key='dblib';"
}
private let valueMap = "FieldName=Parts.Value|TableNameOnly=Parts|FieldNameOnly=Value|FieldType=1|ParameterName=Value|"
private let altMap = "FieldName=Parts.Alternate|TableNameOnly=Parts|FieldNameOnly=Alternate|FieldType=1|ParameterName=[Footprint Ref 2]|"

/// Lifecycle and Lifecycle Checked mapped to the same column (nothing else writable): both skipped with a notice, a fixed message, and no supplier request.
@MainActor @Test func supplierSyncRefusesOneColumnForBothLifecycleRoles() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: remap((valueMap, valueMap.replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Lifecycle")),
                                                                      (altMap, altMap.replacingOccurrences(of: "FieldName=Parts.Alternate", with: "FieldName=Parts.Value")
                                                                        .replacingOccurrences(of: "FieldNameOnly=Alternate", with: "FieldNameOnly=Value")
                                                                        .replacingOccurrences(of: "ParameterName=[Footprint Ref 2]", with: "ParameterName=Lifecycle Checked"))))
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let recorder = Recorder()
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { StubClient(provider: $0.provider, recorder: recorder) { part(.digikey, $0, "Active") } }
    #expect(run.notice == SupplierSync.sameColumn(["Value"]) && run.message == SupplierSync.noWritableFields)
    run.start()
    try await Task.sleep(for: .milliseconds(200))
    let calls = await recorder.calls
    #expect(!run.isRunning && run.proposals.isEmpty && run.edits.isEmpty && calls.isEmpty)
    try await close(browser)
}

/// MPN plus a writable Value column only (Value is no supplier role): fixed message, no supplier request.
@MainActor @Test func supplierSyncWithOnlyValueIsNotWritable() async throws {
    let browser = try await bareBrowser(remapped: false)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let recorder = Recorder()
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { StubClient(provider: $0.provider, recorder: recorder) { part(.digikey, $0, "Active") } }
    #expect(run.message == SupplierSync.noWritableFields)
    run.start()
    try await Task.sleep(for: .milliseconds(200))
    let calls = await recorder.calls
    #expect(!run.isRunning && run.proposals.isEmpty && calls.isEmpty)
    try await close(browser)
}

/// Lifecycle sharing a column with another supplier role (here the Manufacturer Part Number) skips only that role: Manufacturer is still proposed.
@MainActor @Test func supplierSyncRefusesLifecycleSharingAColumnWithMPN() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: remap((valueMap, valueMap.replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Lifecycle")),
                                                                      (altMap, altMap.replacingOccurrences(of: "FieldName=Parts.Alternate", with: "FieldName=Parts.Value")
                                                                        .replacingOccurrences(of: "FieldNameOnly=Alternate", with: "FieldNameOnly=Value")
                                                                        .replacingOccurrences(of: "ParameterName=[Footprint Ref 2]", with: "ParameterName=Manufacturer Part Number")),
                                                                      ("ParameterName=[Footprint Path 1]|", "ParameterName=Manufacturer|")))
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { StubClient(provider: $0.provider, recorder: Recorder()) { part(.digikey, $0, "Active") } }
    #expect(run.notice == SupplierSync.sameColumn(["Value"]) && run.message == nil)
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.count == 2 && run.proposals.allSatisfy { $0.changes.map(\.field) == [.manufacturer] && $0.status == .change })
    try await close(browser)
}

/// A key-mapped column is never written, even when no other supplier role shares it: Lifecycle on a key column is skipped, Manufacturer still proposed.
@MainActor @Test func supplierSyncNeverWritesAColumnWithAKeyMapping() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: remap(
        (valueMap, "FieldName=Parts.Value|TableNameOnly=Parts|FieldNameOnly=Value|FieldType=0|ParameterName=Lifecycle|"),
        ("ParameterName=[Footprint Path 1]|", "ParameterName=Manufacturer|")))
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    #expect(page.rows[0].mapped.contains { $0.column == "Value" && $0.isKey })
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { StubClient(provider: $0.provider, recorder: Recorder()) { part(.digikey, $0, "Active") } }
    #expect(run.message == nil && SupplierSync.columns(page.rows[0]).writable[.lifecycle] == nil)
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.count == 2 && run.proposals.allSatisfy { $0.status == .change && $0.changes.map(\.field) == [.manufacturer] })
    #expect(run.proposals.allSatisfy { !$0.fields.map(\.key).contains("lifecycle") && !$0.fields.map(\.key).contains("manufacturerPartNumber") })
    #expect(!run.matrixColumns.map(\.id).contains("lifecycle"))
    try await close(browser)
}

/// Closing the catalog cancels a running sync: its delayed answer publishes nothing and edits nothing.
@MainActor @Test func closingTheCatalogCancelsARunningSync() async throws {
    let browser = try await lifecycleBrowser(extraRows: 2)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page), recorder = Recorder(), hold = DispatchSemaphore(value: 0)
    defer { hold.signal() }  // a throw before the release never leaves the stub's thread blocked (an extra signal is harmless)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey)) { credential in
        StubClient(provider: credential.provider, recorder: recorder, hold: hold) { part(.digikey, $0, "Active") }
    }
    _ = try attach(run, to: browser)
    run.start()
    try await firstAsk(recorder)  // B1875
    #expect(run.isRunning)
    try await close(browser)
    #expect(browser.supplierSync == nil && !run.isRunning)
    hold.signal()
    try await Task.sleep(for: .milliseconds(1500))
    let calls = await recorder.calls
    #expect(run.proposals.isEmpty && calls.count == 1)
}

/// Owner 2026-11-03: a supplier Unknown never overwrites a known Lifecycle: a non-tickable `.unknown` row keeps the old value.
@MainActor @Test func supplierSyncKeepsAKnownLifecycleOnUnknown() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: "UPDATE __swiftium_metadata SET value=replace(value,'ParameterName=Value|','ParameterName=Lifecycle|') WHERE key='dblib';")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, today: today, store: try store(.digikey), makeClient: { credential in
        StubClient(provider: credential.provider, recorder: Recorder()) { part(.digikey, $0, "something new") }
    })
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.map(\.status) == [.unknown, .unknown])
    #expect(run.proposals.allSatisfy { $0.changes.isEmpty && !$0.ticked } && run.edits.isEmpty)
    try await close(browser)
}

/// A browser without lifecycle columns whose Value, FootprintPath and Alternate columns are mapped to Manufacturer, Datasheet and Description.
@MainActor private func bareBrowser(remapped: Bool = true, extraRows: Int = 0, sql: String? = nil) async throws -> CatalogViewModel {
    let url = try CatalogFixture.make(extraRows: extraRows)
    if let sql { try CatalogFixture.execute(url, sql: sql) }
    if remapped { try CatalogFixture.execute(url, sql: remap(("ParameterName=Value|", "ParameterName=Manufacturer|"), ("ParameterName=[Footprint Path 1]|", "ParameterName=Datasheet|"),
                                               ("ParameterName=[Footprint Ref 2]|", "ParameterName=Description|"))) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    return browser
}

/// Owner 2026-11-08: a library without Lifecycle columns still syncs every other bound field.
@MainActor @Test func supplierSyncWithoutLifecycleProposesTheOtherFields() async throws {
    let browser = try await bareBrowser()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey), makeClient: { credential in
        StubClient(provider: credential.provider, recorder: Recorder()) {
            SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: $0, description: "Desc", datasheetURL: "https://x.example/d.pdf", rawLifecycle: "Active")
        }
    })
    #expect(run.message == nil && run.notice == nil)
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.count == 2 && run.proposals.allSatisfy { $0.status == .change && $0.changes.map(\.field) == [.manufacturer, .description, .datasheet] })
    #expect(run.proposals[0].changes.map(\.column) == ["Value", "Alternate", "FootprintPath"] && run.proposals[0].changes.map(\.current) == ["Café", "ALT", "part.PcbLib"])
    // A differing value is off by default (supplierSyncAcceptsPerColumnAndPerCell): the owner turns the columns on.
    #expect(run.edits.isEmpty)
    for column in run.matrixColumns { run.setColumn(column.id, true) }
    #expect(run.edits.count == 2 && run.fieldsToWrite == 6)
    #expect(await browser.close())
}

/// An empty supplier value never overwrites the user's value; a value equal to the record's proposes nothing.
@MainActor @Test func supplierSyncKeepsTheUsersValueOverAnEmptySupplierValue() async throws {
    let browser = try await bareBrowser()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, store: try store(.digikey), makeClient: { credential in
        StubClient(provider: credential.provider, recorder: Recorder()) {
            SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: $0, description: "", datasheetURL: "part.PcbLib")
        }
    })
    run.start()
    try await wait { !run.isRunning }
    #expect(run.proposals.allSatisfy { $0.changes.map(\.field) == [.manufacturer] })
    run.setColumn("manufacturer", true)  // a differing Manufacturer is off by default
    guard case let .edit(_, _, cells)? = run.edits.first else { Issue.record("no edit"); return }
    #expect(cells[1] == .text("Acme") && cells[7] == .text("ALT") && cells[4] == .text("part.PcbLib"))
    #expect(await browser.close())
}

// MARK: Matrix: accept per column and per cell, candidates

private func acme(_ mpn: String, _ provider: SupplierProvider = .digikey, package: String? = nil, lifecycle: String? = "Active") -> SupplierPart {
    SupplierPart(provider: provider, manufacturer: "Acme", manufacturerPartNumber: mpn, description: "Desc", datasheetURL: "https://x.example/\(mpn).pdf", rawLifecycle: lifecycle,
                 parameters: package.map { ["Package / Case": $0] } ?? [:])
}
/// A sync over the browser's page whose providers answer `answer` (exact) and `search` (keyword); defaults answer nothing.
@MainActor private func sync(_ browser: CatalogViewModel, recorder: Recorder = Recorder(), providers: [SupplierProvider] = [.digikey], searchDelay: Double = 0, checkingValues: Bool = false, order: [SupplierProvider] = SupplierProvider.allCases,
                             answer: @escaping @Sendable (SupplierProvider, String) throws -> SupplierPart? = { _, _ in nil },
                             search: @escaping @Sendable (SupplierProvider, String) throws -> [SupplierPart] = { _, _ in [] }) throws -> SupplierSync {
    let page = try #require(browser.page)
    return SupplierSync(rows: page.rows, base: page.snapshot, today: today, store: try store(providers), makeClient: { credential in
        let provider = credential.provider
        return StubClient(provider: provider, recorder: recorder, answer: { try answer(provider, $0) }, searchAnswer: { try search(provider, $0) }, searchDelay: searchDelay)
    }, checkingValues: checkingValues, order: order)
}
/// Bare fixture rows: DUP, DUP (all three fields differ), PART-16.. (Manufacturer differs, Description and Datasheet are empty = new).
private let exactAll: @Sendable (SupplierProvider, String) throws -> SupplierPart? = { provider, mpn in acme(mpn, provider) }

/// Defaults: new on, different off, Lifecycle different on; a column switches all its open cells, a cell overrides its column; the row tick rules the record;
/// `fieldsToWrite` is the number of cells `edits` changes.
@MainActor @Test func supplierSyncAcceptsPerColumnAndPerCell() async throws {
    let browser = try await bareBrowser(extraRows: 3)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, answer: exactAll)
    #expect(run.matrixColumns.map(\.id) == ["manufacturer", "description", "datasheet"] && run.matrixColumns.map(\.column) == ["Value", "Alternate", "FootprintPath"])
    run.start(); try await wait { !run.isRunning }
    #expect(run.proposals.count == 5 && run.proposals.allSatisfy { $0.status == .change && $0.ticked && $0.match == .exact })
    let dup = run.proposals[0], generated = run.proposals[2]
    #expect(dup.fields.map(\.state) == [.different, .different, .different] && generated.fields.map(\.state) == [.different, .new, .new])
    #expect(dup.fields.allSatisfy { !run.accepted($0, in: dup) } && generated.fields.map { run.accepted($0, in: generated) } == [false, true, true])
    #expect(run.edits.count == 3 && run.fieldsToWrite == 6)
    func changedCells() -> Int {
        run.edits.reduce(0) { total, edit in
            guard case let .edit(id, _, cells) = edit, let proposal = run.proposals.first(where: { $0.record == id }) else { return total }
            return total + zip(cells, proposal.base).filter { $0.0 != $0.1 }.count
        }
    }
    #expect(changedCells() == 6)
    #expect(run.columnTick("manufacturer") == .off && run.columnTick("description") == .mixed && run.columnTick("datasheet") == .mixed && run.columnTick("lifecycle") == .none)

    // Column on: the differences too, each edit holds the part's value in it and the original values elsewhere.
    run.setColumn("manufacturer", true)
    #expect(run.columnTick("manufacturer") == .on && run.fieldsToWrite == 11 && changedCells() == 11)
    guard case let .edit(_, _, cells)? = run.edits.first else { Issue.record("no edit"); return }
    #expect(cells[1] == .text("Acme") && cells[7] == .text("ALT") && cells[4] == .text("part.PcbLib"))
    // A cell overrides its column; choosing the column again drops the cell choices; Lifecycle Checked and unknown keys have no choice.
    run.setCell(0, "manufacturer", false); run.setCell(0, "lifecycleChecked", true); run.setCell(0, "nope", true)
    #expect(run.columnTick("manufacturer") == .mixed && !run.accepted(run.proposals[0].fields[0], in: run.proposals[0]) && run.fieldsToWrite == 10)
    run.setColumn("manufacturer", true)
    #expect(run.columnTick("manufacturer") == .on && run.fieldsToWrite == 11)
    run.setColumn("description", false); run.setCell(2, "description", true)
    #expect(run.columnTick("description") == .mixed && run.fieldsToWrite == 9 && changedCells() == 9)
    run.setColumn("description", false)
    #expect(run.columnTick("description") == .off && run.fieldsToWrite == 8)
    // The row tick rules the record: unticked, nothing of it is written (the choices stay for when it is ticked again).
    run.tick(2, false)
    #expect(run.edits.count == 4 && run.fieldsToWrite == 6 && run.columnTick("manufacturer") == .on && run.chosen(run.proposals[2].fields[0], in: run.proposals[2]))
    run.tick(2, true)
    #expect(run.fieldsToWrite == 8)
    #expect(await browser.close())
}

/// Lifecycle: different is on by default; Lifecycle Checked follows it (accepted, or already the part's); unticked and kept rows write nothing.
@MainActor @Test func supplierSyncLifecycleCheckedFollowsLifecycle() async throws {
    let browser = try await lifecycleBrowser(extraRows: 0, sql: remap(("ParameterName=Value|", "ParameterName=Lifecycle|")) + " UPDATE Parts SET Value='Active' WHERE __swiftium_id=7;")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, answer: { _, mpn in acme(mpn) })
    #expect(run.matrixColumns.map(\.id) == ["lifecycle", "lifecycleChecked"] && run.matrixColumns.map(\.tickable) == [true, false])
    run.start(); try await wait { !run.isRunning }
    func accepted(_ row: Int) -> [Bool] { run.proposals[row].fields.map { run.accepted($0, in: run.proposals[row]) } }
    #expect(run.proposals[0].fields.map(\.state) == [.same, .new] && run.proposals[1].fields.map(\.state) == [.different, .new])
    #expect(accepted(0) == [false, true] && accepted(1) == [true, true])
    #expect(run.fieldsToWrite == 3 && run.columnTick("lifecycle") == .on && run.columnTick("lifecycleChecked") == .on)
    run.setColumn("lifecycleChecked", false)  // ignored: no choice of its own
    #expect(run.columnTick("lifecycleChecked") == .on)
    run.setColumn("lifecycle", false)
    #expect(accepted(1) == [false, false] && accepted(0) == [false, true] && run.fieldsToWrite == 1)
    run.setColumn("lifecycle", true)
    run.tick(1, false)
    #expect(accepted(1) == [false, false] && run.fieldsToWrite == 1 && run.edits.count == 1)

    // An Unknown over a known value keeps both: nothing to accept.
    let kept = try sync(browser, answer: { _, mpn in acme(mpn, lifecycle: "something new") })
    kept.start(); try await wait { !kept.isRunning }
    #expect(kept.proposals.map(\.status) == [.unknown, .unknown] && kept.proposals.allSatisfy { $0.fields.map(\.state) == [.kept, .kept] && !$0.ticked })
    #expect(kept.fieldsToWrite == 0 && kept.edits.isEmpty && kept.columnTick("lifecycle") == .none)
    try await close(browser)
}

/// Filters and the summary sentence, zero parts left out (the fields part always shown, singular for one).
@MainActor @Test func supplierSyncFiltersAndSummary() async throws {
    let browser = try await bareBrowser(extraRows: 3)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, answer: { provider, mpn in
        switch mpn {
        case "DUP": acme(mpn, provider)
        case "PART-18": throw SupplierError.http(status: 500)
        default: nil
        }
    }, search: { provider, keyword in keyword == "PART-17" ? [acme("PART-17X", provider)] : [] })
    run.start(); try await wait { !run.isRunning }
    #expect(run.proposals.map(\.status) == [.change, .change, .notFound, .choose, .failed("DigiKey: supplier HTTP 500")])
    #expect(run.count(.all) == 5 && run.count(.toCheck) == 1 && run.count(.notFound) == 2 && run.count(.different) == 2)
    #expect(run.rows(.toCheck).map(\.mpn) == ["PART-17"] && run.rows(.notFound).map(\.mpn) == ["PART-16", "PART-18"])
    #expect(run.summary == "2 found · 1 to decide · 2 not found · 0 fields to write")
    run.setColumn("manufacturer", true)
    #expect(run.summary == "2 found · 1 to decide · 2 not found · 2 fields to write")

    let found = try sync(browser, answer: exactAll)
    found.start(); try await wait { !found.isRunning }
    #expect(found.summary == "5 found · 6 fields to write" && found.count(.toCheck) == 0)
    found.tick(3, false); found.tick(4, false); found.setCell(2, "description", false)
    #expect(found.summary == "5 found · 1 field to write")
    #expect(await browser.close())
}

/// Exact rows send no search; the others search until the first non-empty answer; a provider that failed is not searched; a 429 in a search stops the run.
@MainActor @Test func supplierSyncSearchesCandidatesOnlyWhereNeeded() async throws {
    let browser = try await bareBrowser(extraRows: 3)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let exact = Recorder()
    let all = try sync(browser, recorder: exact, answer: exactAll)
    all.start(); try await wait { !all.isRunning }
    #expect(await exact.searches.isEmpty && all.message == nil)

    let recorder = Recorder()
    let run = try sync(browser, recorder: recorder, providers: [.digikey, .mouser], answer: { provider, mpn in mpn == "DUP" && provider == .digikey ? acme(mpn, provider) : nil },
                       search: { provider, keyword in
        switch (provider, keyword) {
        case (.digikey, "PART-16"), (.mouser, "PART-17"): [acme(keyword + "X", provider)]
        default: []
        }
    })
    run.start(); try await wait { !run.isRunning }
    #expect(await recorder.searches == ["digikey PART-16", "digikey PART-17", "mouser PART-17", "digikey PART-18", "mouser PART-18"])
    #expect(run.proposals.map(\.status) == [.change, .change, .choose, .choose, .notFound])
    #expect(run.proposals[2].candidates.map(\.provider) == [.digikey] && run.proposals[3].candidates.map(\.provider) == [.mouser] && run.proposals[2].match == .none && run.proposals[2].part == nil)

    let failing = Recorder()
    let failed = try sync(browser, recorder: failing, providers: [.digikey, .mouser], answer: { provider, mpn in
        if provider == .digikey, mpn.hasPrefix("PART") { throw SupplierError.http(status: 500) }
        return mpn == "DUP" ? acme(mpn, provider) : nil
    }, search: { provider, keyword in [acme(keyword + "X", provider)] })
    failed.start(); try await wait { !failed.isRunning }
    #expect(await failing.searches == ["mouser PART-16", "mouser PART-17", "mouser PART-18"])
    #expect(failed.proposals.map(\.status).suffix(3) == [.choose, .choose, .choose])

    let limited = try sync(browser, providers: [.digikey, .mouser], answer: { _, mpn in mpn == "DUP" ? acme(mpn) : nil }, search: { provider, keyword in
        if provider == .mouser, keyword == "PART-17" { throw SupplierError.http(status: 429) }
        return []
    })
    limited.start(); try await wait { !limited.isRunning }
    #expect(limited.message == SupplierSync.rateLimited && limited.proposals.count == 3)
    #expect(await browser.close())
}

/// At most `maxCandidateSearches` rows are searched; the rest are plain not found, and the message says so.
@MainActor @Test func supplierSyncStopsSearchingCandidatesAtTheBudget() async throws {
    let browser = try await bareBrowser(extraRows: 50)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let recorder = Recorder()
    let run = try sync(browser, recorder: recorder, answer: { provider, mpn in mpn == "DUP" ? acme(mpn, provider) : nil })
    run.start(); try await wait { !run.isRunning }
    #expect(await recorder.searches.count == SupplierSync.maxCandidateSearches && run.proposals.count == 52 && run.message == SupplierSync.candidateLimit)
    #expect(run.proposals.last?.status == .notFound && run.count(.notFound) == 50)
    #expect(await browser.close())
}

@Test func supplierCandidatesReadPackagesAndMatchFootprints() {
    func part(_ mpn: String, _ parameters: [String: String]) -> SupplierPart {
        SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: mpn, description: "", parameters: parameters)
    }
    let sot = part("LP5907MFX-3.3", ["Package / Case": "SOT-23-5", "Supplier Device Package": "SOT-23-5", "Packaging": "Tape & Reel (TR)"])
    #expect(SupplierCandidates.packageText(sot) == "SOT-23-5")
    #expect(SupplierCandidates.packageText(part("X", ["Packaging": "Tape & Reel (TR)", "Case Code": "0603", "Package / Case": "0603 (1608 Metric)"])) == "0603, 0603 (1608 Metric)")
    #expect(SupplierCandidates.packageText(part("X", ["Packaging": "Cut Tape"])) == nil && SupplierCandidates.packageText(part("X", [:])) == nil)
    #expect(SupplierCandidates.matches(sot, footprints: ["SOT23-5"]) && SupplierCandidates.matches(sot, footprints: ["SOT23-5_L2.9"]) && !SupplierCandidates.matches(sot, footprints: ["SOT23-6"]))
    #expect(SupplierCandidates.matches(part("R", ["Package / Case": "0603 (1608 Metric)"]), footprints: ["R0603"]))
    #expect(!SupplierCandidates.matches(part("R", ["Package / Case": "0201 (0603 Metric)"]), footprints: ["0603"]) && SupplierCandidates.matches(part("R", ["Package / Case": "0201 (0603 Metric)"]), footprints: ["R0201"]))
    #expect(!SupplierCandidates.matches(part("R", ["Package / Case": "T&R"]), footprints: ["TR", "T&R"]) && !SupplierCandidates.matches(sot, footprints: []) && !SupplierCandidates.matches(sot, footprints: ["", "SOT"]))
    #expect(!SupplierCandidates.matches(part("R", [:]), footprints: ["R0603"]))
    // Digit boundaries: a shorter name never stands for a longer one, either way.
    func fits(_ package: String, _ footprint: String) -> Bool { SupplierCandidates.matches(part("X", ["Package / Case": package]), footprints: [footprint]) }
    #expect(!fits("SOT-23-5", "SOT-23") && !fits("SOT-23", "SOT-23-5") && !fits("QFN-16", "QFN-160") && !fits("QFN-160", "QFN-16"))
    #expect(fits("SOT-23-5", "SOT23-5_L2.9") && fits("0603", "R0603") && fits("SOT-23-5 Thin", "SOT-23-5") && fits("SOT-23-5", "SOT-23-5 Thin"))
    #expect(!SupplierCandidates.related(part("LM3580", [:]), mpn: "LM358") && !SupplierCandidates.related(part("LM358", [:]), mpn: "LM3580"))
    #expect(SupplierCandidates.related(part("LP5907MFX-3.3/NOPB", [:]), mpn: "LP5907MFX-3.3") && SupplierCandidates.related(part("LP5907MFX-3.3", [:]), mpn: "LP5907MFX-3.3/NOPB"))
    #expect(SupplierCandidates.related(sot, mpn: "LP5907MFX-3.3/NOPB") && SupplierCandidates.related(part("LP5907MFX-3.3/NOPB", [:]), mpn: "lp5907mfx-3.3") && !SupplierCandidates.related(sot, mpn: "TPS7A02") && !SupplierCandidates.related(sot, mpn: ""))

    let other = part("TPS7A0233", ["Package / Case": "SOT-23-5"]), plain = part("LP5907MFX-3.3/NOPB", ["Package / Case": "SC-70"])
    #expect(SupplierCandidates.settled([sot, other], mpn: "LP5907MFX-3.3", footprints: ["SOT23-5"]) == sot)  // unique match; the unrelated part never settles
    #expect(SupplierCandidates.settled([sot, part("LP5907MFX-3.3/NOPB", ["Package / Case": "SOT-23-5"])], mpn: "LP5907MFX-3.3", footprints: ["SOT23-5"]) == nil)  // two matches
    #expect(SupplierCandidates.settled([sot, plain], mpn: "LP5907MFX-3.3", footprints: ["SC70"]) == plain)
    #expect(SupplierCandidates.settled([sot], mpn: "LP5907MFX-3.3", footprints: ["SOIC8"]) == nil)  // no match: a single related candidate is not enough
    #expect(SupplierCandidates.settled([other], mpn: "LP5907MFX-3.3", footprints: ["SOT23-5"]) == nil)  // unrelated
    #expect(SupplierCandidates.settled([sot], mpn: "LP5907MFX-3.3", footprints: []) == nil)
}

/// A footprint match settles the row (ticked, match footprint); `choose` writes the picked part like an exact hit, refuses a foreign part and drops the row's cell choices.
@MainActor @Test func supplierSyncSettlesByFootprintAndChoosesACandidate() async throws {
    let browser = try await bareBrowser(extraRows: 3, sql: "UPDATE Parts SET Footprint='SOT23-5' WHERE __swiftium_id=16;")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, answer: { _, mpn in mpn == "DUP" ? acme(mpn) : nil }, search: { provider, keyword in
        keyword == "PART-16" ? [acme("PART-16/NOPB", provider, package: "SOT-23-5"), acme("OTHER", provider, package: "SOT-23-5")] : [acme(keyword + "A", provider), acme(keyword + "B", provider)]
    })
    run.start(); try await wait { !run.isRunning }
    let settled = run.proposals[2]
    #expect(settled.footprints == ["SOT23-5"] && settled.match == .footprint && settled.status == .change && settled.ticked && settled.part?.manufacturerPartNumber == "PART-16/NOPB" && settled.candidates.count == 2)
    let id = run.proposals[3].id, first = run.proposals[3].candidates[0], second = run.proposals[3].candidates[1]
    #expect(run.proposals[3].status == .choose && !run.proposals[3].ticked && run.proposals[3].fields.isEmpty)
    run.choose(acme("FOREIGN"), for: id)
    #expect(run.proposals[3].status == .choose && run.proposals[3].part == nil)
    run.choose(first, for: id)
    var picked = run.proposals[3]
    #expect(picked.status == .change && picked.match == .picked && picked.part == first && picked.candidates.count == 2 && picked.ticked)
    #expect(picked.fields.map { $0.proposed } == ["Acme", "Desc", "https://x.example/PART-17A.pdf"])
    run.setCell(id, "manufacturer", true)
    #expect(run.fieldsToWrite == 2 + 2 + 1)  // settled row: 2 new; picked row: 2 new + the manufacturer I turned on; the third PART row is a choice
    run.choose(second, for: id)
    picked = run.proposals[3]
    #expect(picked.part == second && !run.accepted(picked.fields[0], in: picked) && picked.fields.map { run.accepted($0, in: picked) } == [false, true, true])
    #expect(run.proposals.map(\.id) == [0, 1, 2, 3, 4])
    #expect(await browser.close())
}

/// "Other reference": the answer lists candidates and picks none; an empty answer is a message; Cancel drops a pending answer.
@MainActor @Test func supplierSyncSearchesAnotherReference() async throws {
    let browser = try await bareBrowser(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let recorder = Recorder()
    let run = try sync(browser, recorder: recorder, answer: exactAll, search: { provider, keyword in
        switch keyword {
        case "OTHER": [acme("PART-16", provider), acme("OTHER-2", provider)]
        case "BAD": throw SupplierError.http(status: 500)
        case "LIMIT": throw SupplierError.http(status: 429)
        default: []
        }
    })
    run.searchOther("OTHER", for: 0)  // not while the run has not started (no clients): ignored
    #expect(run.searching == nil && run.proposals.isEmpty)
    run.start()
    run.searchOther("OTHER", for: 0)  // not while it runs
    #expect(run.searching == nil)
    try await wait { !run.isRunning }
    #expect(run.proposals[0].status == .change && run.proposals[0].match == .exact)
    run.setColumn("manufacturer", true)
    run.searchOther("  OTHER ", for: 0)
    #expect(run.searching == 0)
    try await wait { run.searching == nil }
    let row = run.proposals[0]
    #expect(row.status == .choose && row.part == nil && row.candidates.map(\.manufacturerPartNumber) == ["PART-16", "OTHER-2"] && !row.ticked && run.message == nil)
    #expect(await recorder.searches == ["digikey OTHER"] && run.proposals[1].status == .change)
    run.searchOther("NONE", for: 1)
    try await wait { run.searching == nil }
    #expect(run.message == "No result for NONE." && run.proposals[1].status == .change)
    run.searchOther("BAD", for: 1); try await wait { run.searching == nil }
    #expect(run.message == "DigiKey: supplier HTTP 500")
    run.searchOther("LIMIT", for: 1); try await wait { run.searching == nil }
    #expect(run.message == SupplierSync.rateLimited)
    run.searchOther("   ", for: 1)
    #expect(run.searching == nil)

    let slow = try sync(browser, searchDelay: 0.3, answer: exactAll, search: { provider, keyword in [acme("LATE", provider)] })
    slow.start(); try await wait { !slow.isRunning }
    slow.searchOther("LATE", for: 1)
    #expect(slow.searching == 1)
    slow.cancel()
    try await Task.sleep(for: .milliseconds(600))
    #expect(slow.searching == nil && slow.proposals[1].status == .change)
    // A pick while another search is pending keeps the pick: the late answer is dropped.
    slow.searchOther("LATE", for: 0); try await wait { slow.searching == nil }
    let pick = try #require(slow.proposals[0].candidates.first)
    slow.searchOther("LATER", for: 0)
    #expect(slow.searching == 0)
    slow.choose(pick, for: 0)
    #expect(slow.searching == nil && slow.proposals[0].part == pick)
    try await Task.sleep(for: .milliseconds(600))
    #expect(slow.searching == nil && slow.proposals[0].part == pick && slow.proposals[0].match == .picked)
    #expect(await browser.close())
}

/// `restart(provider:)` asks only that provider and starts over; the column choices stay, the cell choices go.
@MainActor @Test func supplierSyncRestartsWithOneProvider() async throws {
    let browser = try await bareBrowser(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let recorder = Recorder()
    let run = try sync(browser, recorder: recorder, providers: [.digikey, .mouser], answer: { provider, mpn in mpn == "DUP" && provider == .mouser ? acme(mpn, provider) : nil })
    #expect(run.providers.isEmpty && run.provider == nil)
    run.start(); try await wait { !run.isRunning }
    #expect(run.providers == [.digikey, .mouser] && run.proposals.map(\.provider) == [.mouser, .mouser, nil])
    run.setColumn("manufacturer", true); run.setCell(0, "description", true)
    let before = await recorder.calls.count
    run.restart(provider: .mouser)
    #expect(run.isRunning && run.proposals.isEmpty && run.provider == .mouser)
    try await wait { !run.isRunning }
    let calls = await recorder.calls.dropFirst(before)
    #expect(!calls.isEmpty && calls.allSatisfy { $0.hasPrefix("mouser") } && run.providers == [.digikey, .mouser])
    #expect(run.columnTick("manufacturer") == .on && run.fieldsToWrite == 2)  // description: the cell choice is gone, a differing value is off
    #expect(await browser.close())
}

// MARK: Remap, suggested columns, supplier pair

/// Map Fields saved while the review is open (`remap`): the matrix follows the new mapping from the parts already fetched, with the proposals, records, row
/// ticks and the choices of the columns that stay; no request is sent. A sync that could not start starts once a mapping gives it a column.
@MainActor @Test func supplierSyncRemapsWithoutNewRequests() async throws {
    let browser = try await bareBrowser(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let recorder = Recorder()
    let run = try sync(browser, recorder: recorder, answer: exactAll)
    run.start(); try await wait { !run.isRunning }
    let calls = await recorder.calls.count
    #expect(run.matrixColumns.map(\.id) == ["manufacturer", "description", "datasheet"] && run.proposals.count == 3 && calls == 3)
    run.setColumn("manufacturer", true); run.setCell(0, "description", true); run.tick(1, false)
    let record = run.proposals[0].record
    run.remap(overrides: ["rawLifecycle": "Unmapped"])
    #expect(run.matrixColumns.map(\.id) == ["manufacturer", "description", "datasheet", "rawLifecycle"] && run.proposals.count == 3 && run.proposals[0].record == record)
    #expect(run.proposals.allSatisfy { $0.fields.map(\.key).last == "rawLifecycle" && $0.fields.last?.proposed == "Active" && $0.fields.last?.column == "Unmapped" })
    #expect(run.columnTick("manufacturer") == .on && run.accepted(run.proposals[0].fields[1], in: run.proposals[0]) && !run.proposals[1].ticked && run.proposals[0].ticked)
    let afterRemap = await recorder.calls.count
    #expect(afterRemap == calls && !run.isRunning && run.message == nil)
    // Taking the manufacturer away drops its column and its choice.
    run.remap(overrides: ["manufacturer": "", "rawLifecycle": "Unmapped"])
    #expect(run.matrixColumns.map(\.id) == ["description", "datasheet", "rawLifecycle"] && run.columnTick("manufacturer") == .none && run.fieldsToWrite > 0)
    let afterSecond = await recorder.calls.count
    #expect(afterSecond == calls)
    #expect(await browser.close())

    let idle = try await bareBrowser(remapped: false)
    defer { try? FileManager.default.removeItem(at: idle.url.deletingLastPathComponent()) }
    let waiting = Recorder()
    let stopped = try sync(idle, recorder: waiting, answer: exactAll)
    stopped.start()
    #expect(stopped.message == SupplierSync.noWritableFields && !stopped.isRunning)
    stopped.remap(overrides: ["manufacturer": "Unmapped"])
    #expect(stopped.message == nil && stopped.matrixColumns.map(\.id) == ["manufacturer"])
    stopped.start(); try await wait { !stopped.isRunning }
    let asked = await waiting.calls.count
    #expect(stopped.proposals.count == 2 && asked == 2)
    #expect(await idle.close())
}

/// A column named like a field (here the DbLib label `_Datasheet`) is a suggested column: cells computed, off by default, saved by Apply only when a cell is
/// accepted; Don't map drops it and Apply saves "" so it never comes back.
@MainActor @Test func supplierSyncSuggestsColumnsAndSavesOnlyConfirmedOnes() async throws {
    let browser = try await bareBrowser(remapped: false, extraRows: 1, sql: remap(("ParameterName=Value|", "ParameterName=Manufacturer|"), ("ParameterName=[Footprint Path 1]|", "ParameterName=_Datasheet|")))
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, answer: exactAll)
    #expect(run.matrixColumns.map(\.id) == ["manufacturer", "datasheet"] && run.matrixColumns.map(\.suggested) == [false, true] && run.message == nil)
    run.start(); try await wait { !run.isRunning }
    let generated = run.proposals[2]
    let cell = try #require(generated.fields.first { $0.key == "datasheet" })
    #expect(cell.state == .new && !run.chosen(cell, in: generated) && run.columnTick("datasheet") == .off && run.mappingChanges.isEmpty)
    run.setCell(generated.id, "datasheet", true)
    #expect(run.mappingChanges == ["datasheet": "FootprintPath"] && run.fieldsToWrite == 1)
    run.setCell(generated.id, "datasheet", false)
    #expect(run.mappingChanges.isEmpty)
    run.reject("datasheet")
    #expect(run.matrixColumns.map(\.id) == ["manufacturer"] && run.mappingChanges == ["datasheet": ""] && run.columnTick("datasheet") == .none)
    let batch = try attach(run, to: browser)
    // Map Fields opened before Apply shows the refusal as Don't map (not suggested again), and its Save (a remap) leaves the refusal pending for Apply.
    let step = try #require(browser.supplierFieldStep())
    #expect(step.selections[.datasheet] == nil && !step.proposed.contains("datasheet") && step.changes.set.isEmpty)
    run.remap(overrides: browser.supplierFields)
    #expect(run.matrixColumns.map(\.id) == ["manufacturer"] && run.mappingChanges == ["datasheet": ""])
    // Apply saves the refusal to the library's mapping and writes the accepted cells.
    run.setColumn("manufacturer", true)
    await batch.apply()
    try await wait { browser.supplierSync == nil && browser.editState?.undoCount == 1 && !browser.isSearching }
    #expect(browser.supplierFields["datasheet"] == "" && browser.operationError == nil)
    try await close(browser)
}

/// 3.4: Supplier and Supplier Part Number land in the record's pair (DbLib labels `Supplier n` / `Supplier Part Number n`): the pair naming the provider, else
/// the first empty one, else the mapped one; the name follows the number and a cell already naming the provider is kept as spelt.
@MainActor @Test func supplierSyncWritesTheSupplierPairSlot() async throws {
    let browser = try await bareBrowser(remapped: false, extraRows: 1, sql: remap(("ParameterName=Value|", "ParameterName=Supplier 1|"), ("ParameterName=[Footprint Path 1]|", "ParameterName=Supplier Part Number 1|"),
                                                                                  ("ParameterName=[Footprint Path 2]|", "ParameterName=Supplier 2|"), ("ParameterName=[Footprint Ref 2]|", "ParameterName=Supplier Part Number 2|"))
        + " UPDATE Parts SET Value='Digi-Key', FootprintPath='OLD' WHERE __swiftium_id=7; UPDATE Parts SET Value='Mouser', FootprintPath='595-1', AlternatePath='', Alternate='' WHERE __swiftium_id=11;"
        + " UPDATE Parts SET Value='' WHERE __swiftium_id=16;")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = SupplierSync(rows: page.rows, base: page.snapshot, overrides: ["supplierName": "Value", "supplierPartNumber": "FootprintPath"], today: today, store: try store(.digikey)) { credential in
        StubClient(provider: credential.provider, recorder: Recorder()) { SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: $0, description: "", supplierPartNumber: "296-\($0)") }
    }
    #expect(run.matrixColumns.map(\.id) == ["supplierPartNumber", "supplierName"] && run.matrixColumns.map(\.tickable) == [true, false] && run.message == nil)
    run.start(); try await wait { !run.isRunning }
    func cell(_ row: Int, _ key: String) -> SupplierSync.Cell? { run.proposals[row].fields.first { $0.key == key } }
    // Row 7: pair 1 names Digi-Key: the number replaces OLD there, the name is kept as spelt.
    #expect(cell(0, "supplierPartNumber")?.column == "FootprintPath" && cell(0, "supplierPartNumber")?.state == .different && cell(0, "supplierName")?.state == .same)
    // Row 11: pair 1 holds Mouser, pair 2 is empty: both land in pair 2.
    #expect(cell(1, "supplierPartNumber")?.column == "Alternate" && cell(1, "supplierName")?.column == "AlternatePath" && cell(1, "supplierName")?.state == .new && cell(1, "supplierName")?.proposed == "DigiKey")
    // Row 16: both pairs empty: the first.
    #expect(cell(2, "supplierPartNumber")?.column == "FootprintPath" && cell(2, "supplierName")?.column == "Value")
    // The name follows the number: new on, so rows 11 and 16 write both; row 7's different number is off, so nothing there.
    #expect(run.accepted(cell(1, "supplierName")!, in: run.proposals[1]) && !run.accepted(cell(0, "supplierPartNumber")!, in: run.proposals[0]) && run.fieldsToWrite == 4)
    run.setCell(1, "supplierPartNumber", false)
    #expect(!run.accepted(cell(1, "supplierName")!, in: run.proposals[1]) && run.fieldsToWrite == 2)
    run.setCell(1, "supplierName", true)  // no choice of its own
    #expect(run.fieldsToWrite == 2)
    // Only PART-16 writes now: pair 1, the second pair untouched.
    guard run.edits.count == 1, case let .edit(_, _, cells)? = run.edits.first else { Issue.record("expected one edit"); return }
    #expect(cells[1] == .text("DigiKey") && cells[4] == .text("296-PART-16") && cells[6] == .text("") && cells[7] == .text(""))
    #expect(await browser.close())
}

/// A suggested follower is never written or saved without a tick: Supplier is not suggested beside a saved Supplier Part Number (Map Fields maps it), and
/// beside a suggested one a record whose number is already the part's (nothing to tick) writes no Supplier; ticking the number confirms the pair.
@MainActor @Test func supplierSyncConfirmsASuggestedFollowerOnlyWithItsLeadersTick() async throws {
    let pairs = remap(("ParameterName=Value|", "ParameterName=Supplier 1|"), ("ParameterName=[Footprint Path 1]|", "ParameterName=Supplier Part Number 1|"))
    let browser = try await bareBrowser(remapped: false, extraRows: 1, sql: pairs + " UPDATE Parts SET FootprintPath='296-DUP' WHERE __swiftium_id=7;")
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    func sync(_ overrides: [String: String]) throws -> SupplierSync {
        SupplierSync(rows: page.rows, base: page.snapshot, overrides: overrides, today: today, store: try store(.digikey)) { credential in
            StubClient(provider: credential.provider, recorder: Recorder()) { SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: $0, description: "", supplierPartNumber: "296-\($0)") }
        }
    }
    // The owner's case: the number saved, the Supplier 1 column free. No Supplier column, so Apply writes and saves nothing for it.
    let saved = try sync(["supplierPartNumber": "FootprintPath"])
    #expect(saved.matrixColumns.map(\.id) == ["supplierPartNumber"] && saved.message == nil)
    saved.start(); try await wait { !saved.isRunning }
    #expect(saved.proposals.count == 3 && saved.proposals.allSatisfy { !$0.fields.contains { $0.key == "supplierName" } } && saved.mappingChanges.isEmpty && saved.fieldsToWrite == 1)

    let both = try sync([:])
    #expect(both.matrixColumns.map(\.id) == ["supplierPartNumber", "supplierName"] && both.matrixColumns.map(\.suggested) == [true, true])
    both.start(); try await wait { !both.isRunning }
    func cell(_ row: Int, _ key: String) -> SupplierSync.Cell? { both.proposals[row].fields.first { $0.key == key } }
    // Row 7: the number is already the part's and the Supplier cell differs: nothing ticked, so nothing chosen, written or saved.
    #expect(cell(0, "supplierPartNumber")?.state == .same && cell(0, "supplierName")?.state == .different && !both.chosen(cell(0, "supplierName")!, in: both.proposals[0]))
    #expect(both.fieldsToWrite == 0 && both.mappingChanges.isEmpty && both.columnTick("supplierName") == .off)
    both.setCell(2, "supplierPartNumber", true)
    #expect(both.chosen(cell(2, "supplierName")!, in: both.proposals[2]) && both.fieldsToWrite == 2 && both.mappingChanges == ["supplierPartNumber": "FootprintPath", "supplierName": "Value"])
    #expect(await browser.close())
}

/// Q11: the on-device model's proposals (`suggest`) arrive after the name rule's and are handled like them: Suggested, unticked, saved only with an accepted
/// cell, never over a saved or refused key or a taken column, a parameter only among the part's; the ask is made once per run from the first part with its
/// fields and the writable columns only, cancelled and made again by a remap, and cancelled by closing the sheet. Without a closure the rules stand alone (every other test).
@MainActor @Test func supplierSyncAsksTheModelAfterTheRulesAndConfirmsItsProposalsLikeThem() async throws {
    let browser = try await bareBrowser(remapped: false, extraRows: 1, sql: remap(("ParameterName=Value|", "ParameterName=Manufacturer|")))
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page), asked = Recorder()
    func sync(_ overrides: [String: String] = [:], delay: Double = 0.3) throws -> SupplierSync {
        SupplierSync(rows: page.rows, base: page.snapshot, overrides: overrides, today: today, store: try store(.digikey), makeClient: { credential in
            StubClient(provider: credential.provider, recorder: Recorder()) { acme($0, package: "SOT-23") }
        }, suggest: { fields, columns in
            await asked.searched(fields.map(\.name).joined(separator: ",") + " | " + columns.joined(separator: ","))
            try? await Task.sleep(for: .seconds(delay))
            return ["Manufacturer": "Unmapped", "Description": "Unmapped", "Datasheet": "Value", "Package / Case": "Stock", "Nope": "Unmapped"]
        })
    }
    let run = try sync()
    run.start(); try await wait { !run.isRunning }
    #expect(run.matrixColumns.map(\.id) == ["manufacturer"] && run.isSuggesting)
    try await wait { !run.isSuggesting }
    // Manufacturer is bound, Value taken, Stock an int column, Nope no parameter of the part: only Description lands, as a suggestion.
    #expect(run.matrixColumns.map(\.id) == ["manufacturer", "description"] && run.matrixColumns.last?.suggested == true && run.matrixColumns.last?.column == "Unmapped")
    #expect(await asked.searches == ["Manufacturer,Description,Datasheet,Lifecycle,Supplier Status Text,Package / Case | Value,Unmapped"])
    let generated = run.proposals[2], cell = try #require(generated.fields.first { $0.key == "description" })
    #expect(cell.state == .new && !run.chosen(cell, in: generated) && run.mappingChanges.isEmpty && run.fieldsToWrite == 0)
    run.setCell(generated.id, "description", true)
    #expect(run.mappingChanges == ["description": "Unmapped"] && run.fieldsToWrite == 1)
    run.reject("description")
    #expect(run.matrixColumns.map(\.id) == ["manufacturer"] && run.mappingChanges == ["description": ""])
    // A refused key is never proposed again; a saved key keeps its column (and the column is taken).
    let refused = try sync(["description": ""]), saved = try sync(["datasheet": "Unmapped"])
    refused.start(); saved.start()
    try await wait { !refused.isRunning && !refused.isSuggesting && !saved.isRunning && !saved.isSuggesting }
    #expect(refused.matrixColumns.map(\.id) == ["manufacturer"] && saved.matrixColumns.map(\.id) == ["manufacturer", "datasheet"] && saved.matrixColumns.allSatisfy { !$0.suggested })
    // A remap cancels the ask and makes it again from the parts held; closing the sheet cancels it and drops the late answer.
    let slow = try sync(delay: 0.6)
    slow.start(); try await wait { !slow.isRunning }
    #expect(slow.isSuggesting)
    let before = await asked.searches.count
    slow.remap(overrides: ["rawLifecycle": "Unmapped"])
    #expect(slow.isSuggesting && slow.matrixColumns.map(\.id) == ["manufacturer", "rawLifecycle"])
    try await wait { !slow.isSuggesting }
    #expect(await asked.searches.count == before + 1 && slow.matrixColumns.map(\.id) == ["manufacturer", "rawLifecycle"])
    let late = try sync(delay: 0.6)
    _ = try attach(late, to: browser)
    late.start(); try await wait { !late.isRunning }
    #expect(late.isSuggesting)
    browser.endComponent()
    #expect(!late.isSuggesting)
    try await Task.sleep(for: .milliseconds(900))
    #expect(!late.isSuggesting && late.matrixColumns.map(\.id) == ["manufacturer"])
    // D4: asked once per supplier from that supplier's first part (checking values finds both), each with its own field names; the answers merge and the earlier
    // provider in the table order wins per name (Mouser's refused "Value" beats DigiKey's "Unmapped" when Mouser is first); Suggest again asks every supplier again.
    let both = Recorder()
    func two(_ order: [SupplierProvider]) throws -> SupplierSync {
        SupplierSync(rows: page.rows, base: page.snapshot, today: today, store: try store(.digikey, .mouser), makeClient: { credential in
            StubClient(provider: credential.provider, recorder: Recorder()) { SupplierPart(provider: credential.provider, manufacturer: "Acme", manufacturerPartNumber: $0, description: "Desc",
                                                                                          parameters: credential.provider == .digikey ? ["Package / Case": "SOT-23"] : ["Tolerance": "1%"]) }
        }, suggest: { fields, _ in
            await both.searched(fields.map(\.name).joined(separator: ","))
            return ["Description": fields.contains { $0.name == "Tolerance" } ? "Value" : "Unmapped"]
        }, checkingValues: true, order: order)
    }
    let first = try two([.digikey, .mouser])
    first.start(); try await wait { !first.isRunning && !first.isSuggesting && first.proposals.count == 3 }
    let names = await both.searches
    #expect(names.count == 2 && names.filter { $0.hasSuffix("Package / Case") }.count == 1 && names.filter { $0.hasSuffix("Tolerance") }.count == 1)
    #expect(first.matrixColumns.map(\.id) == ["manufacturer", "description"] && first.matrixColumns.last?.column == "Unmapped" && first.matrixColumns.last?.suggested == true)
    first.suggestAgain(); #expect(first.isSuggesting)
    try await wait { !first.isSuggesting }
    #expect(await both.searches.count == 4)
    first.acceptAllSuggestions()
    #expect(first.mappingChanges == ["description": "Unmapped"] && first.fieldsToWrite > 0)
    let second = try two([.mouser, .digikey])
    second.start(); try await wait { !second.isRunning && !second.isSuggesting && second.proposals.count == 3 }
    #expect(second.matrixColumns.map(\.id) == ["manufacturer"])
    #expect(await browser.close())
}

/// Through `ComponentBatch.apply`: only the accepted cells land, in one undo step.
@MainActor @Test func supplierSyncAppliesOnlyAcceptedCellsAsOneUndoStep() async throws {
    let browser = try await bareBrowser(extraRows: 2)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let page = try #require(browser.page)
    let run = try sync(browser, answer: exactAll)
    let batch = try attach(run, to: browser)
    run.start(); try await wait { !run.isRunning }
    run.setColumn("manufacturer", true); run.setCell(0, "manufacturer", false); run.setCell(2, "datasheet", false); run.tick(1, false)
    #expect(run.fieldsToWrite == 2 + 3 && run.edits.count == 2)
    await batch.apply()
    try await wait { browser.editState?.undoCount == 1 && !browser.isSearching && browser.page?.snapshot != page.snapshot }
    #expect(browser.supplierSync == nil && browser.operationError == nil)
    let rows = try #require(browser.page).rows
    let value = try #require(rows.first?.columns.firstIndex { $0.name == "Value" }), datasheet = try #require(rows.first?.columns.firstIndex { $0.name == "FootprintPath" })
    let description = try #require(rows.first?.columns.firstIndex { $0.name == "Alternate" })
    // Page rows 0, 1, 3, 4 are the targets (row 2 has no MPN). DUP (0): manufacturer off by cell, the rest different = off; DUP (1) unticked; PART-16: all but the datasheet; PART-17: all three.
    let targets = [0, 1, 3, 4].map { rows[$0] }
    #expect(targets.map { $0.record.cells[value] } == [.text("Café"), .text("second"), .text("Acme"), .text("Acme")])
    #expect(targets.map { $0.record.cells[description] } == [.text("ALT"), .text("ALT"), .text("Desc"), .text("Desc")])
    #expect(targets.map { $0.record.cells[datasheet] } == [.text("part.PcbLib"), .text("part.PcbLib"), .text(""), .text("https://x.example/PART-17.pdf")])
    try await close(browser)
}

// MARK: Supplier set (Q8)

/// Every fixture record with two links, Mouser (pair 1) then Digi-Key (pair 2); Description in Unmapped, the pair columns suggested. Each supplier answers
/// its part number only: Mouser without a description. `order` is the table's order: [.mouser, .digikey] by default, so the links are asked in link order.
@MainActor private func linkedRun(checkingValues: Bool, order: [SupplierProvider] = [.mouser, .digikey]) async throws -> (run: SupplierSync, calls: [String], browser: CatalogViewModel) {
    let pairs = remap(("ParameterName=Value|", "ParameterName=Supplier 1|"), ("ParameterName=[Footprint Path 1]|", "ParameterName=Supplier Part Number 1|"),
                      ("ParameterName=[Footprint Path 2]|", "ParameterName=Supplier 2|"), ("ParameterName=[Footprint Ref 2]|", "ParameterName=Supplier Part Number 2|"))
    let browser = try await bareBrowser(remapped: false, extraRows: 1, sql: pairs + " UPDATE Parts SET Value='Mouser', FootprintPath='595-1', AlternatePath='Digi-Key', Alternate='296-1', Unmapped=NULL;")
    let page = try #require(browser.page), recorder = Recorder()
    let run = SupplierSync(rows: page.rows, base: page.snapshot, overrides: ["description": "Unmapped"], today: today, store: try store(.digikey, .mouser),
                           makeClient: { credential in
        let provider = credential.provider
        return StubClient(provider: provider, recorder: recorder, answer: { _ in nil }, numberAnswer: { number in
            SupplierPart(provider: provider, manufacturer: "\(provider.title) Acme", manufacturerPartNumber: "X", description: provider == .digikey ? "Desc" : "", supplierPartNumber: number)
        })
    }, checkingValues: checkingValues, order: order)
    run.start(); try await wait { !run.isRunning }
    return (run, await recorder.calls, browser)
}

/// Q8: a record's links are asked in link order by their part number; the first hit ends the record (one request each), Check values asks every supplier.
@MainActor @Test func batchStopsAtFirstHitUnlessCheckingValues() async throws {
    let first = try await linkedRun(checkingValues: false)
    defer { try? FileManager.default.removeItem(at: first.browser.url.deletingLastPathComponent()) }
    #expect(first.run.total == 3 && first.run.message == nil && first.calls == Array(repeating: "mouser #595-1", count: 3))
    #expect(first.run.proposals.map(\.status) == [.unchanged, .unchanged, .unchanged] && first.run.proposals.allSatisfy { $0.parts.map(\.provider) == [.mouser] && $0.provider == .mouser })
    #expect(await first.browser.close())
    let all = try await linkedRun(checkingValues: true)
    defer { try? FileManager.default.removeItem(at: all.browser.url.deletingLastPathComponent()) }
    #expect(all.calls == Array(repeating: ["mouser #595-1", "digikey #296-1"], count: 3).flatMap { $0 })
    #expect(await all.browser.close())
}

/// Q6: with the default order (DigiKey first) a record whose stored links are Mouser then Digi-Key asks Digi-Key first; its links stay as stored.
@MainActor @Test func tableOrderReordersTheStoredLinksOnly() async throws {
    let run = try await linkedRun(checkingValues: false, order: SupplierProvider.allCases)
    defer { try? FileManager.default.removeItem(at: run.browser.url.deletingLastPathComponent()) }
    #expect(run.calls == Array(repeating: "digikey #296-1", count: 3) && run.run.proposals.allSatisfy { $0.provider == .digikey })
    let rows = try #require(run.browser.page).rows
    let at = { (name: String) in rows[0].columns.firstIndex { $0.name == name }! }
    #expect(rows[0].record.cells[at("Value")] == .text("Mouser") && rows[0].record.cells[at("AlternatePath")] == .text("Digi-Key"))
    #expect(await run.browser.close())
}

/// Q6: the table's order decides who is asked first and whose value is proposed, links included (the stored links are not touched); `restart(order:)` asks again.
@MainActor @Test func tableOrderDecidesTheProposedSupplier() async throws {
    let browser = try await bareBrowser()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let answer: @Sendable (SupplierProvider, String) throws -> SupplierPart? = { provider, mpn in
        SupplierPart(provider: provider, manufacturer: provider == .mouser ? "MouserCo" : "DigiCo", manufacturerPartNumber: mpn, description: "")
    }
    func proposed(_ run: SupplierSync) -> [String?] { run.proposals.map { $0.fields.first { $0.key == "manufacturer" }?.proposed } }
    let digikeyFirst = Recorder(), mouserFirst = Recorder()
    let first = try sync(browser, recorder: digikeyFirst, providers: [.digikey, .mouser], answer: answer)
    first.start(); try await wait { !first.isRunning }
    #expect(await digikeyFirst.calls == ["digikey DUP", "digikey DUP"] && first.proposals.allSatisfy { $0.provider == .digikey } && proposed(first) == ["DigiCo", "DigiCo"])
    let second = try sync(browser, recorder: mouserFirst, providers: [.digikey, .mouser], order: [.mouser, .digikey], answer: answer)
    second.start(); try await wait { !second.isRunning }
    #expect(await mouserFirst.calls == ["mouser DUP", "mouser DUP"] && second.proposals.allSatisfy { $0.provider == .mouser } && proposed(second) == ["MouserCo", "MouserCo"])
    first.restart(order: [.mouser, .digikey])
    try await wait { !first.isRunning && first.proposals.count == 2 }
    #expect(first.order == [.mouser, .digikey] && proposed(first) == ["MouserCo", "MouserCo"])
    #expect(await browser.close())
}

/// Q9 per cell: the part the value came from (an index into `parts`) and whether the suppliers that have a value disagree.
@MainActor @Test func cellsCarrySourceAndDisagreement() async throws {
    let browser = try await bareBrowser()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let run = try sync(browser, providers: [.digikey, .mouser], checkingValues: true) { provider, mpn in
        SupplierPart(provider: provider, manufacturer: provider == .digikey ? "Acme" : "ACME Corp", manufacturerPartNumber: mpn, description: provider == .digikey ? "" : "Desc")
    }
    run.start(); try await wait { !run.isRunning }
    let fields = try #require(run.proposals.first).fields
    func cell(_ key: String) -> SupplierSync.Cell? { fields.first { $0.key == key } }
    #expect(run.proposals[0].parts.map(\.provider) == [.digikey, .mouser])
    #expect(cell("manufacturer")?.source == 0 && cell("manufacturer")?.disagrees == true)
    // DigiKey has no description: Mouser's fills it, alone, so nothing disagrees.
    #expect(cell("description")?.source == 1 && cell("description")?.disagrees == false && cell("description")?.proposed == "Desc")
    #expect(cell("datasheet")?.source == nil && cell("datasheet")?.proposed == nil && cell("datasheet")?.disagrees == false)
    #expect(await browser.close())
}

/// Checking values, the cells resolve over the hits in link order: the second supplier fills the description the first lacks, the part number stays the first's.
@MainActor @Test func supplierSyncCheckingValuesFillsFromTheNextSupplierInLinkOrder() async throws {
    func cell(_ proposal: SupplierSync.Proposal, _ key: String) -> SupplierSync.Cell? { proposal.fields.first { $0.key == key } }
    let first = try await linkedRun(checkingValues: false)
    defer { try? FileManager.default.removeItem(at: first.browser.url.deletingLastPathComponent()) }
    #expect(first.run.proposals.allSatisfy { cell($0, "description")?.proposed == nil && cell($0, "supplierPartNumber")?.proposed == "595-1" })
    #expect(await first.browser.close())
    let all = try await linkedRun(checkingValues: true)
    defer { try? FileManager.default.removeItem(at: all.browser.url.deletingLastPathComponent()) }
    #expect(all.run.proposals.count == 3 && all.run.proposals.allSatisfy { $0.parts.map(\.provider) == [.mouser, .digikey] && $0.provider == .mouser })
    #expect(all.run.proposals.allSatisfy { cell($0, "description")?.proposed == "Desc" && cell($0, "description")?.state == .new
        && cell($0, "supplierPartNumber")?.proposed == "595-1" && $0.status == .change })
    // The description lands through the row's edit like any other cell.
    #expect(all.run.edits.count == 3 && all.run.fieldsToWrite == 3)
    #expect(await all.browser.close())
}

// MARK: Swiftium convention (naming plan 3.2)

/// `base` with other columns and cells (no DbLib mapping): the fixture has no Swiftium headers, and an inspection is only built by the catalog, so it goes through its JSON.
private func inspection(_ base: CatalogInspection, _ columns: [(name: String, cell: String?)]) throws -> CatalogInspection {
    func json<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed) }
    var object = try #require(try json(base) as? [String: Any]), record = try #require(object["record"] as? [String: Any])
    object["columns"] = try json(columns.enumerated().map { CatalogColumn(name: $1.name, ordinal: $0, type: "varchar", max_length: 255, nullable: true, collation: nil, codepage: nil) })
    record["cells"] = try json(columns.map { $0.cell.map(CatalogCell.text) ?? .null })
    object["record"] = record; object["mapped"] = [Any]()
    return try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: object))
}

/// The sync cells under Swiftium: converted, partial (new, unchosen), unconvertible (its reason, not open, never chosen or written), same by value; the
/// library's Micro and Kilo honoured. Under None the cells are the supplier's text.
@MainActor @Test func supplierSyncConvertsUnderSwiftium() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    let page = try #require(browser.page)
    let row = try inspection(page.rows[0], [("Value, F", "6800p"), ("Current Input Bias, A", nil), ("Impedance, R", nil), ("Voltage Rating, V", "5"), ("Value, H", nil), ("Frequency, Hz", nil)])
    let found = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: [
        "Capacitance": "0.0068 µF", "Current - Input Bias": "45 nA", "Impedance": "600 Ohms @ 100 MHz", "Voltage - Rated": "20 mA", "Inductance": "22 μH", "Frequency": "1.5 kHz"])
    let overrides = Dictionary(uniqueKeysWithValues: [("Capacitance", "Value, F"), ("Current - Input Bias", "Current Input Bias, A"), ("Impedance", "Impedance, R"),
                                                      ("Voltage - Rated", "Voltage Rating, V"), ("Inductance", "Value, H"), ("Frequency", "Frequency, Hz")].map { (SupplierField.parameterKey($0.0), $0.1) })
    func proposal(_ convention: NamingConvention, _ style: QuantityStyle = .init()) -> SupplierSync.Proposal {
        let columns = SupplierSync.columns(row, overrides, convention: convention)
        return SupplierSync.proposal(0, row, "OPA1", [found], nil, columns.writable, "2026-11-14", columns.parameters, convention: convention, style: style)
    }
    let swiftium = proposal(.swiftium)
    func cell(_ name: String, in proposal: SupplierSync.Proposal? = nil) -> SupplierSync.Cell? { (proposal ?? swiftium).fields.first { $0.key == SupplierField.parameterKey(name) } }
    #expect(cell("Capacitance")?.state == .same && cell("Current - Input Bias")?.proposed == "45n" && cell("Current - Input Bias")?.state == .new)
    #expect(cell("Impedance")?.proposed == "600R" && cell("Impedance")?.state == .new && cell("Inductance")?.proposed == "22µ" && cell("Frequency")?.proposed == "1.5K")
    #expect(cell("Voltage - Rated")?.state == .unconvertible && cell("Voltage - Rated")?.reason == "unit mA, the column is V" && cell("Voltage - Rated")?.isOpen == false)
    #expect(swiftium.status == .change && !swiftium.changes.contains { $0.title == "Voltage - Rated" || $0.title == "Capacitance" })
    let sync = SupplierSync(rows: [row], base: page.snapshot, overrides: overrides, store: InMemorySupplierCredentialStore(), convention: .swiftium)
    #expect(sync.chosen(cell("Current - Input Bias")!, in: swiftium) && !sync.chosen(cell("Impedance")!, in: swiftium) && !sync.chosen(cell("Voltage - Rated")!, in: swiftium))
    let styled = proposal(.swiftium, QuantityStyle(micro: .u, kilo: .lower))
    #expect(cell("Inductance", in: styled)?.proposed == "22u" && cell("Frequency", in: styled)?.proposed == "1.5k")
    let none = proposal(.none)
    // Under None too the same engineering value is the same (`SupplierFieldColumns.sameValue`, owner 2026-11-15).
    #expect(cell("Capacitance", in: none)?.state == .same && cell("Voltage - Rated", in: none)?.proposed == "20 mA" && cell("Voltage - Rated", in: none)?.state == .different
            && !none.fields.contains { $0.reason != nil })
    #expect(await browser.close())
}

/// B1825 (U2): Sync writes the supplier photo into an empty Thumbnail column and keeps a set picture (owner 2026-11-29: never replaced).
@MainActor @Test func supplierSyncFillsOnlyAnEmptyThumbnail() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    let page = try #require(browser.page)
    let found = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", photoURL: "https://img.example/p.jpg")
    func photo(_ cell: String?) throws -> SupplierSync.Cell? {
        let row = try inspection(page.rows[0], [("Thumbnail", cell)]), columns = SupplierSync.columns(row)
        return SupplierSync.proposal(0, row, "OPA1", [found], nil, columns.writable, "2026-11-29", columns.parameters).fields.first { $0.key == "photo" }
    }
    let empty = try photo(nil), set = try photo("file:///owner.png")
    #expect(empty?.state == .new && empty?.proposed == "https://img.example/p.jpg" && empty?.isOpen == true)
    #expect(set?.state == .kept && set?.isOpen == false)
    #expect(await browser.close())
}

/// The one ask per supplier carries the parameter names of every part of that supplier it is given, not only the first part's.
@MainActor @Test func supplierSyncAskIncludesEveryPartsParameterNames() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    let page = try #require(browser.page)
    let row = try inspection(page.rows[0], [("MPN", "OPA1"), ("Value", nil)])
    let recorder = Recorder()
    func part(_ parameters: [String: String]) -> SupplierPart { SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: parameters) }
    let sync = SupplierSync(rows: [row], base: page.snapshot, overrides: [SupplierField.manufacturerPartNumber.rawValue: "MPN"], store: InMemorySupplierCredentialStore(),
                            suggest: { fields, _ in await recorder.searched(fields.map(\.name).joined(separator: ",")); return [:] })
    sync.learn([part(["Tolerance": "1%"]), part(["Package": "SOT-23"])])
    try await wait { !sync.isSuggesting }
    let asked = await recorder.searches
    #expect(asked.count == 1 && asked[0].contains("Tolerance") && asked[0].contains("Package"))
}

/// DF-712: two parameter names with the same tokens compete for one column; the name more parts carry wins, even when both arrive in the first batch.
@MainActor @Test func supplierSyncTieGoesToTheNameMorePartsCarry() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    let page = try #require(browser.page)
    let row = try inspection(page.rows[0], [("MPN", "OPA1"), ("Voltage Rating, V", nil)])
    func part(_ parameters: [String: String]) -> SupplierPart { SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: parameters) }
    func suggested(_ sync: SupplierSync) -> [String] { sync.matrixColumns.filter(\.suggested).map(\.column) }
    let sync = SupplierSync(rows: [row], base: page.snapshot, overrides: [SupplierField.manufacturerPartNumber.rawValue: "MPN"], store: InMemorySupplierCredentialStore(), convention: .swiftium)
    sync.learn([part(["Voltage - Rating": "5 V"]), part(["Voltage Rating": "20 V"]), part(["Voltage Rating": "12 V"])])
    #expect(suggested(sync) == ["Voltage Rating, V"])
    #expect(sync.matrixColumns.contains { $0.id == SupplierField.parameterKey("Voltage Rating") })
    #expect(await browser.close())
}

/// DF-1215: a suggestion made from an earlier part stays when a later part adds a second parameter with the same tokens (a tie proposes nothing), and goes when a later value is unconvertible.
@MainActor @Test func supplierSyncKeepsAnEarlierSuggestion() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load(); try await wait { !browser.isSearching && browser.page != nil }
    let page = try #require(browser.page)
    let row = try inspection(page.rows[0], [("MPN", "OPA1"), ("Voltage Rating, V", nil)])
    let overrides = [SupplierField.manufacturerPartNumber.rawValue: "MPN"]
    func part(_ parameters: [String: String]) -> SupplierPart { SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: parameters) }
    func suggested(_ sync: SupplierSync) -> [String] { sync.matrixColumns.filter(\.suggested).map(\.column) }
    let sync = SupplierSync(rows: [row], base: page.snapshot, overrides: overrides, store: InMemorySupplierCredentialStore(), convention: .swiftium)
    sync.learn([part(["Voltage Rating": "20 V"])])
    #expect(suggested(sync) == ["Voltage Rating, V"])
    sync.learn([part(["Voltage - Rating": "5 V"])])   // same tokens as the first: a tie by the rule alone
    #expect(suggested(sync) == ["Voltage Rating, V"])
    sync.learn([part(["Voltage Rating": "5 mA", "Voltage - Rating": "5 mA"])])    // a value the unit cannot read drops it (for both names, else the other would be the sole candidate)
    #expect(suggested(sync).isEmpty)
    #expect(await browser.close())
}
