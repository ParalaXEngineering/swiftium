import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

@MainActor private func batchWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
/// Answers by MPN with a part that has a supplier part number `296-<mpn>`; "NOPE" is not found.
private struct BatchClient: SupplierClient {
    let provider: SupplierProvider
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? {
        try await Task.sleep(for: .milliseconds(1))
        return manufacturerPartNumber == "NOPE" ? nil : SupplierPart(provider: provider, manufacturer: "Acme", manufacturerPartNumber: manufacturerPartNumber, description: "Desc",
                                                                       datasheetURL: "https://x.example/\(manufacturerPartNumber).pdf", rawLifecycle: "Active", supplierPartNumber: "296-\(manufacturerPartNumber)")
    }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}
private func digikeyStore() throws -> InMemorySupplierCredentialStore {
    let store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "i", clientSecret: "s"))
    return store
}
/// A browser over `url` whose DigiKey answers `BatchClient`; `remapped` binds Value, FootprintPath and Alternate to Manufacturer, Datasheet and Description.
@MainActor private func batchBrowser(_ url: URL, rows: Int, remapped: Bool = false) async throws -> CatalogViewModel {
    if remapped {
        let from = ["ParameterName=Value|", "ParameterName=[Footprint Path 1]|", "ParameterName=[Footprint Ref 2]|"], to = ["Manufacturer", "Datasheet", "Description"]
        let replaced = zip(from, to).reduce("value") { "replace(\($0),'\($1.0)','ParameterName=\($1.1)|')" }
        try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=\(replaced) WHERE key='dblib';")
    }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    browser.supplierCredentials = try digikeyStore()
    browser.supplierClientFactory = { BatchClient(provider: $0.provider) }
    await browser.load()
    try await batchWait { browser.page?.rows.count == rows && !browser.isSearching && browser.editState != nil }
    return browser
}
@MainActor private func openBatch(_ browser: CatalogViewModel, _ keys: [CatalogRecordKey]) async throws -> ComponentBatch {
    browser.openComponent(keys: keys)
    let batch = try #require(browser.componentBatch)
    try await batchWait { batch.rows.count == keys.count }
    return batch
}
@MainActor private func column(_ batch: ComponentBatch, _ name: String) -> [CatalogCell] {
    batch.rows.compactMap { row in row.columns.firstIndex { $0.name == name }.map { row.record.cells[$0] } }
}

/// Set footprint over the selection: the picker checks every candidate against every selected record ("passes 2 of 3", the failing reason), and a pick
/// commits all selected records in one apply (one undo step).
@MainActor @Test func batchSetFootprintPreviewsTheCheckForEverySelectedRecord() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try await checkLibrary(root.appending(path: "part.SchLib"), [("S", [("1", "A"), ("2", "B"), ("3", "C")]), ("U", [("1", "A"), ("2", "B"), ("4", "D")])])
    try await checkLibrary(root.appending(path: "part.PcbLib"), [("FP3", [("1", ""), ("2", ""), ("3", "")]), ("FP4", [("1", ""), ("2", ""), ("4", "")])])
    try CatalogFixture.execute(url, sql: """
    DELETE FROM Parts;
    INSERT INTO Parts VALUES
      (1,'OK','','part.SchLib','S','part.PcbLib','FP3','','',0,''),
      (3,'ERR','','part.SchLib','U','part.PcbLib','FP3','','',0,''),
      (5,'UOK','','part.SchLib','U','part.PcbLib','FP4','','',0,'');
    """)
    let browser = try await batchBrowser(url, rows: 3)
    await browser.grantRoot(root)
    try await batchWait { browser.pageResolutions.count == 3 }
    let keys = Dictionary(uniqueKeysWithValues: try #require(browser.page?.rows).map { (CatalogViewModel.recordKey($0), $0.record.key) })
    let batch = try await openBatch(browser, [keys["OK"]!, keys["ERR"]!, keys["UOK"]!])
    try await batchWait { batch.check != nil }
    // Three records: FP4 passes 2 of 3 (the symbol S has no pin 3 on it), FP3 passes 1.
    batch.selection = Set(keys.values)
    batch.openPicker(.footprint, slot: 1)
    var picker = try #require(batch.picker)
    try await batchWait { !picker.isListing && !picker.isChecking && !picker.results.isEmpty && picker.results.count == picker.candidates.count }
    let fp3 = try #require(picker.candidates.first { $0.item == "FP3" }), fp4 = try #require(picker.candidates.first { $0.item == "FP4" })
    #expect(picker.results[fp4.id]?.passes == 2 && picker.results[fp4.id]?.of == 3 && picker.results[fp4.id]?.line.hasPrefix("passes 2 of 3 · fails: ") == true)
    #expect(picker.results[fp3.id]?.passes == 1 && picker.results[fp3.id]?.of == 3)
    batch.closePicker()
    #expect(batch.picker == nil)
    // Two records: FP4 passes both; a pick commits both in one apply.
    batch.selection = [keys["ERR"]!, keys["UOK"]!]
    batch.openPicker(.footprint, slot: 1)
    picker = try #require(batch.picker)
    try await batchWait { !picker.isListing && !picker.isChecking && picker.results[fp4.id] != nil }
    #expect(picker.results[fp4.id] == .init(passes: 2, of: 2, line: "passes 2 of 2"))
    let undo = browser.editState?.undoCount ?? 0
    await batch.pick(fp4)
    #expect(batch.picker == nil && batch.operationError == nil)
    try await batchWait { column(batch, "Footprint") == [.text("FP3"), .text("FP4"), .text("FP4")] }
    #expect(browser.editState?.undoCount == undo + 1)
    #expect(batch.tableRows.map(\.footprint) == ["FP3", "FP4", "FP4"])
    #expect(await browser.close())
}

/// Add supplier link over the selection: a found part is on, no match / no MPN are off and cannot be toggled, one turned off is left out, all edits are one
/// apply; a table with no free pair adds the columns first (their own apply), a record with a free pair adds none.
@MainActor @Test func batchAddSupplierLinkTogglesPerRecord() async throws {
    let url = try CatalogFixture.make(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='NOPE' WHERE __swiftium_id=16;")
    let browser = try await batchBrowser(url, rows: 4)
    let keys = try #require(browser.page).rows.map(\.record.key)   // DUP, DUP, no MPN, NOPE
    let batch = try await openBatch(browser, keys)
    batch.selection = Set(keys)
    batch.beginLinkSearch(.digikey)
    try await batchWait { batch.linkSearch?.isRunning == false }
    var search = try #require(batch.linkSearch)
    #expect(search.entries.map(\.state) == [.found("296-DUP"), .found("296-DUP"), .noMPN, .notFound])
    #expect(search.entries.map(\.on) == [true, true, false, false] && search.entries.map(\.toggleable) == [true, true, false, false])
    batch.setLinkToggle(true, for: keys[3])
    #expect(batch.linkSearch?.entries[3].on == false && batch.linkSearch?.count == 2)
    batch.setLinkToggle(false, for: keys[1])
    #expect(batch.linkSearch?.count == 1)
    let width = batch.rows[0].columns.count
    #expect(await batch.commitLinks())
    try await batchWait { batch.rows[0].columns.count == width + 2 }
    #expect(batch.linkSearch == nil && batch.rows[0].columns.suffix(2).map(\.name) == ["Supplier 1", "Supplier Part Number 1"])
    #expect(batch.tableRows.map(\.suppliers) == [["DigiKey"], [], [], []])
    #expect(browser.editState?.undoCount == 1)

    // Second round: record 0 is linked now; record 1 has a free pair, so no columns are added; one apply for the one record.
    batch.beginLinkSearch(.digikey)
    try await batchWait { batch.linkSearch?.isRunning == false }
    search = try #require(batch.linkSearch)
    #expect(search.entries.map(\.state) == [.linked, .found("296-DUP"), .noMPN, .notFound])
    #expect(await batch.commitLinks())
    try await batchWait { batch.tableRows.map(\.suppliers) == [["DigiKey"], ["DigiKey"], [], []] }
    #expect(batch.rows[0].columns.count == width + 2 && browser.editState?.undoCount == 2)
    // Add document: every selected record, one apply (one undo step).
    let before = try #require(browser.editState?.undoCount)
    #expect(await batch.addDocument(description: "Errata", url: "https://example.com/e.pdf"))
    try await batchWait { column(batch, "ComponentLink1URL").count == 4 }
    #expect(column(batch, "ComponentLink1URL") == Array(repeating: .text("https://example.com/e.pdf"), count: 4))
    // The new document columns are a history barrier (undo count 1 after it): the apply of all four records is that one step.
    #expect(before == 2 && browser.editState?.undoCount == 1)
    #expect(await browser.close())
}

/// Two found records in one `commitLinks` are one apply: one undo step, and one undo removes both links.
@MainActor @Test func batchLinksOfSeveralRecordsAreOneUndoStep() async throws {
    let url = try CatalogFixture.make(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await batchBrowser(url, rows: 4)
    let keys = try #require(browser.page).rows.map(\.record.key)
    let batch = try await openBatch(browser, keys)
    batch.selection = Set(keys)
    batch.beginLinkSearch(.digikey)
    try await batchWait { batch.linkSearch?.isRunning == false }
    #expect(batch.linkSearch?.count == 3)
    #expect(await batch.commitLinks())
    try await batchWait { batch.tableRows.map(\.suppliers) == [["DigiKey"], ["DigiKey"], [], ["DigiKey"]] }
    #expect(browser.editState?.undoCount == 1)
    #expect(await browser.close())
}

/// A direct edit after the proposals were made wins: a proposal into an empty supplier pair, then another provider's link fills that pair, then Apply:
/// the new link survives, the other accepted values are still written in the one transaction, and the table row shows the current value.
@MainActor @Test func applySkipsACellEditedSinceTheProposal() async throws {
    let url = try CatalogFixture.make(extraRows: 1)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await batchBrowser(url, rows: 4, remapped: true)
    let keys = try #require(browser.page).rows.map(\.record.key)
    let batch = try await openBatch(browser, keys)
    await batch.begin()
    try await batchWait { batch.sync?.proposals.count == 3 && batch.sync?.isRunning == false }
    let run = try #require(batch.sync)
    for key in ["manufacturer", "description", "datasheet"] { run.setColumn(key, true) }
    // The record whose Datasheet is empty: a proposal into an empty cell (the same path as an empty supplier pair).
    let proposal = try #require(run.proposals.first { $0.fields.contains { $0.key == "datasheet" && $0.state == .new } })
    let supplier = try #require(proposal.fields.first { $0.key == "datasheet" })
    #expect(run.accepted(supplier, in: proposal) && (supplier.current ?? "").isEmpty)
    let target = try #require(proposal.record)
    // A direct edit fills that cell (as another provider's link would fill the pair).
    let row = try #require(batch.rows.first { $0.record.key == target }), index = try #require(row.columns.firstIndex { $0.name == supplier.column })
    var cells = row.record.cells
    cells[index] = .text("https://other.example/x.pdf")
    _ = try await #require(browser.session).apply([.edit(key: target, prior: row.record.cells, cells: cells)], label: "Direct")
    await batch.reRead()
    try await batchWait { batch.rows.first { $0.record.key == target }?.record.cells[index] == .text("https://other.example/x.pdf") }
    let shown = try #require(batch.tableRows.first { $0.key == target }?.cells.first { $0.column == supplier.key })
    #expect(!shown.accepted && shown.value == "https://other.example/x.pdf")
    let wrote = batch.footer.values
    #expect(wrote > 0 && wrote < run.fieldsToWrite)
    await batch.apply()
    try await batchWait { batch.sync == nil && column(batch, "Value").filter { $0 == .text("Acme") }.count == 3 }
    #expect(batch.operationError == nil && batch.rows.first { $0.record.key == target }?.record.cells[index] == .text("https://other.example/x.pdf"))
    #expect(await browser.close())
}

/// Update n records: 200 records with accepted proposals are one apply and one undo step (undo restores all 200); a direct edit before Apply (a document
/// adds columns, moving no cell the proposals name) still applies, written over the current cells (1c).
@MainActor @Test func updateRecordsIsOneTransaction() async throws {
    let url = try CatalogFixture.make(extraRows: 197)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='PART-15' WHERE __swiftium_id=15;")
    let browser = try await batchBrowser(url, rows: 200, remapped: true)
    let keys = try #require(browser.page).rows.map(\.record.key)
    func snapshot() throws -> [[CatalogCell]] {
        try ["Value", "FootprintPath", "Alternate"].map { name in try #require(browser.page).rows.map { $0.record.cells[$0.columns.firstIndex { $0.name == name }!] } }
    }
    let original = try snapshot()
    let batch = try await openBatch(browser, keys)
    await batch.begin()
    try await batchWait { batch.sync?.proposals.count == 200 && batch.sync?.isRunning == false }
    let run = try #require(batch.sync)
    func acceptAll(_ run: SupplierSync?) { for key in ["manufacturer", "description", "datasheet"] { run?.setColumn(key, true) } }
    acceptAll(run)
    #expect(batch.footer.records == 200 && batch.footer.values == run.fieldsToWrite && batch.footer.values >= 200)
    let last = try #require(batch.tableRows.last)
    #expect(last.status == "found" && last.cells.map(\.column) == ["manufacturer", "description", "datasheet"] && last.cells.allSatisfy { $0.open && $0.accepted && $0.value == $0.proposed })
    #expect(last.cells.allSatisfy { $0.source == nil && !$0.disagrees })
    batch.toggle(column: "manufacturer", of: last.key)
    #expect(batch.tableRows.last?.cells[0].accepted == false)
    batch.toggle(column: "manufacturer", of: last.key)
    #expect(batch.tableRows.last?.cells[0].accepted == true)
    await batch.apply()
    try await batchWait { browser.editState?.undoCount == 1 && !browser.isSearching && batch.sync == nil && column(batch, "Value").allSatisfy { $0 == .text("Acme") } }
    #expect(batch.operationError == nil && column(batch, "Alternate").allSatisfy { $0 == .text("Desc") } && batch.footer.records == 0)
    await browser.undoEdit()
    try await batchWait { browser.editState?.undoCount == 0 && !browser.isSearching && column(batch, "Value") == original[0] }
    #expect(try snapshot() == original)

    // A direct edit while the proposals are open: the run's base cells are stale, Apply writes over the current ones.
    await batch.begin()
    try await batchWait { batch.sync?.proposals.count == 200 && batch.sync?.isRunning == false }
    acceptAll(batch.sync)
    batch.selection = [keys[0]]
    #expect(await batch.addDocument(description: "Errata", url: "https://example.com/e.pdf"))
    try await batchWait { batch.rows[0].columns.contains { $0.name == "ComponentLink1URL" } && batch.sync != nil }
    #expect(batch.footer.records == 200)
    await batch.apply()
    try await batchWait { batch.sync == nil && column(batch, "Value").allSatisfy { $0 == .text("Acme") } }
    #expect(batch.operationError == nil && column(batch, "ComponentLink1URL").first == .text("https://example.com/e.pdf") && column(batch, "Alternate").allSatisfy { $0 == .text("Desc") })
    #expect(await browser.close())
}

/// Q6: the order is saved per table under `componentSupplierOrder` (a test's own suite): another table keeps the default; a saved list drops unknown
/// names and appends the missing providers; the page the view model opens uses the current table's key.
@MainActor @Test func tableOrderIsSavedPerTable() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let suite = "ComponentBatchTests-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let browser = try await batchBrowser(url, rows: 3)
    let session = try #require(browser.session)
    let parts = PartCategoryID(source: url, schema: "dbo", table: "Parts").settingsKey("componentSupplierOrder")
    let other = PartCategoryID(source: url, schema: "dbo", table: "Other").settingsKey("componentSupplierOrder")
    func batch(_ key: String) -> ComponentBatch { ComponentBatch(keys: [], session: session, resolver: nil, overrides: [:], orderKey: key, preferences: defaults) }
    let one = batch(parts)
    #expect(one.order == SupplierProvider.allCases && defaults.stringArray(forKey: parts) == nil)
    one.setOrder([.mouser, .digikey])
    #expect(one.order == [.mouser, .digikey] && defaults.stringArray(forKey: parts) == ["mouser", "digikey"] && defaults.stringArray(forKey: other) == nil)
    #expect(batch(other).order == SupplierProvider.allCases && batch(parts).order == [.mouser, .digikey])
    defaults.set(["bogus", "mouser"], forKey: other)
    #expect(batch(other).order == [.mouser, .digikey])
    defaults.set(["bogus"], forKey: other)
    #expect(batch(other).order == SupplierProvider.allCases)
    // The view model opens the page with the current table's key and preferences.
    browser.preferences = defaults
    let keys = try #require(browser.page).rows.map(\.record.key)
    browser.openComponent(keys: Array(keys.prefix(2)))
    let opened = try #require(browser.componentBatch)
    #expect(opened.order == [.mouser, .digikey])
    opened.setOrder([.digikey, .mouser])
    #expect(defaults.stringArray(forKey: parts) == ["digikey", "mouser"])
    #expect(await browser.close())
}

/// The table sorts on every column (Record, Symbol, Footprint, Suppliers, Status and each matrix column): natural order on the shown text, empty last in both
/// directions, ties by record.
@MainActor @Test func sortWorksOnEveryColumn() throws {
    let catalog = UUID()
    func cell(_ value: String?) -> ComponentBatch.Row.Cell {
        .init(column: "manufacturer", value: value, current: value, proposed: nil, accepted: false, open: false, source: nil, disagrees: false, state: nil)
    }
    func row(_ number: Int64, _ record: String, symbol: String?, footprint: String?, suppliers: [String], status: String, value: String?) -> ComponentBatch.Row {
        .init(key: CatalogRecordKey(catalog: catalog, schema: "dbo", table: "Parts", row: number), record: record, mpn: record, symbol: symbol, footprint: footprint, footprintStatus: nil,
              footprintLine: nil, suppliers: suppliers, status: status, cells: [cell(value)])
    }
    let rows = [row(1, "R10", symbol: "RES", footprint: "0603", suppliers: ["Mouser"], status: "found", value: "Yageo"),
                row(2, "R2", symbol: nil, footprint: "0402", suppliers: [], status: "not found", value: nil),
                row(3, "R1", symbol: "CAP", footprint: nil, suppliers: ["DigiKey", "Mouser"], status: "found", value: "Murata"),
                row(4, "C1", symbol: "RES", footprint: "0603", suppliers: ["DigiKey"], status: "to decide", value: "Acme")]
    func order(_ column: String, _ descending: Bool = false) -> [String] { ComponentBatch.sorted(rows, by: column, descending: descending).map(\.record) }
    #expect(order("record") == ["C1", "R1", "R2", "R10"] && order("record", true) == ["R10", "R2", "R1", "C1"])
    #expect(order("symbol") == ["R1", "C1", "R10", "R2"] && order("symbol", true) == ["C1", "R10", "R1", "R2"])
    #expect(order("footprint") == ["R2", "C1", "R10", "R1"] && order("footprint", true) == ["C1", "R10", "R2", "R1"])
    #expect(order("suppliers") == ["C1", "R1", "R10", "R2"] && order("suppliers", true) == ["R10", "R1", "C1", "R2"])
    #expect(order("status") == ["R1", "R10", "R2", "C1"] && order("status", true) == ["C1", "R2", "R1", "R10"])
    #expect(order("manufacturer") == ["C1", "R1", "R10", "R2"] && order("manufacturer", true) == ["R10", "R1", "C1", "R2"])
}
