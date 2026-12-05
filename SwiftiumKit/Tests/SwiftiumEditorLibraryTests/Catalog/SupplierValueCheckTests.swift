import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

@MainActor private func aiWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
private let tolerance = SupplierField.parameterKey("Tolerance"), voltage = SupplierField.parameterKey("Voltage"), rated = SupplierField.parameterKey("Rated Voltage")
/// DigiKey and Mouser name their attributes differently; the suppliers disagree on Tolerance.
private let parts: [SupplierProvider: SupplierPart] = [
    .digikey: SupplierPart(provider: .digikey, manufacturer: "YAGEO", manufacturerPartNumber: "DUP", description: "RES", datasheetURL: "https://dk.example/ds.pdf",
                           parameters: ["Tolerance": "1%", "Voltage": "50V"]),
    .mouser: SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "DUP", description: "RES", datasheetURL: "https://mo.example/ds.pdf",
                          parameters: ["Tolerance": "5%", "Rated Voltage": "63V"]),
]
private actor Asked {
    private(set) var providers: [SupplierProvider] = []
    private(set) var suggestions: [String] = []
    private(set) var checks: [[String]] = []
    func asked(_ provider: SupplierProvider) { providers.append(provider) }
    func suggested(_ names: [String]) { suggestions.append(names.joined(separator: ",")) }
    func checked(_ ids: [String]) { checks.append(ids) }
}
/// Answers by MPN with the provider's part above; records the asks.
private struct AIClient: SupplierClient {
    let provider: SupplierProvider
    let asked: Asked
    var delay: Duration = .zero
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { await asked.asked(provider); try await Task.sleep(for: delay); return parts[provider] }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}
private func twoProviders() throws -> InMemorySupplierCredentialStore {
    let store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "i", clientSecret: "s")); try store.save(.mouser(apiKey: "k"))
    return store
}
@MainActor private func browserAndKeys() async throws -> (browser: CatalogViewModel, keys: [CatalogRecordKey]) {
    let browser = CatalogViewModel(url: try CatalogFixture.make(), store: DocumentStore(), scopes: SecurityScopes())
    await browser.load()
    try await aiWait { browser.page?.rows.count == 3 && !browser.isSearching && browser.editState != nil }
    return (browser, try #require(browser.page?.rows).map(\.record.key))
}
/// The page over a fixture record fetched from both suppliers (DigiKey first).
@MainActor private func aiDetail(_ browser: CatalogViewModel, _ key: CatalogRecordKey, asked: Asked, overrides: [String: String] = [tolerance: "Unmapped", voltage: "Value"],
                                 suggest: SupplierSuggester? = nil, check: SupplierValueChecker? = nil) async throws -> ComponentDetail {
    let detail = ComponentDetail(keys: [key], rows: browser.page?.rows.filter { $0.record.key == key } ?? [], session: try #require(browser.session), resolver: nil,
                                 overrides: overrides, store: try twoProviders(), makeClient: { AIClient(provider: $0.provider, asked: asked) }, suggest: suggest, check: check, owner: browser)
    await detail.reRead()
    detail.enhance()
    try await aiWait { detail.end == .finished && detail.enrichment?.parts.count == 2 }
    return detail
}

/// Check values: the rules' differences go to the model (and only those), its answer replaces the finding of its id, an unanswered id keeps the rule's, and nothing
/// changes: no tick, no row, no edit. In 6b a run that stopped at the first hit is run again with every supplier.
@MainActor @Test func checkValuesRunsRulesThenTheModelAndNeverWrites() async throws {
    let (browser, keys) = try await browserAndKeys()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let asked = Asked(), undo = browser.editState?.undoCount
    // Record 11 holds "001" in Unmapped and "second" in Value: Tolerance differs from the database and the suppliers disagree, Voltage only differs from the database.
    let detail = try await aiDetail(browser, keys[1], asked: asked, check: { rows in
        await asked.checked(rows.map(\.id))
        let tol = rows.first { $0.id == tolerance }, vol = rows.first { $0.id == voltage }
        #expect(tol?.column == "Unmapped" && tol?.database == "001" && tol?.values.map { "\($0.supplier)=\($0.value)" } == ["DigiKey=1%", "Mouser=5%"])
        #expect(vol?.column == "Value" && vol?.database == "second" && vol?.values.map { "\($0.supplier)=\($0.value)" } == ["DigiKey=50V"])
        return [tolerance: (same: false, reason: "5% is not 1%")]
    })
    // Enhance (owner 2026-11-15): the fetch runs no check by itself; run by hand it asks once and writes nothing.
    try await Task.sleep(for: .milliseconds(50))
    #expect(await asked.checks.isEmpty && detail.findings == nil)
    let before = detail.enrichment?.rows
    await detail.checkValues()
    let checks = await asked.checks.map(Set.init)
    #expect(checks == [[tolerance, voltage]])
    #expect(detail.findings?[tolerance] == SupplierValueFinding(id: tolerance, column: "Unmapped", same: false, reason: "5% is not 1%", byModel: true))
    #expect(detail.findings?[voltage] == SupplierValueFinding(id: voltage, column: "Value", same: false, reason: SupplierValueCheck.differs, byModel: false))
    #expect(!detail.checkedByRulesOnly && !detail.isCheckingValues && detail.findings?.count == 2)
    #expect(detail.enrichment?.rows == before && browser.editState?.undoCount == undo)
    // Findings go with the proposals they were made for.
    detail.cancelProposals()
    #expect(detail.findings == nil)

    // 6b: the run stopped at the first hit (only DigiKey asked); Check values runs again over every supplier, then asks the model about the differing cells.
    let batchAsked = Asked()
    let batch = ComponentBatch(keys: [keys[0], keys[1]], rows: browser.page?.rows.filter { $0.record.key != keys[2] } ?? [], session: try #require(browser.session), resolver: nil,
                               overrides: [tolerance: "Unmapped"], store: try twoProviders(), makeClient: { AIClient(provider: $0.provider, asked: batchAsked) }, check: { rows in
        await batchAsked.checked(rows.map(\.id))
        return Dictionary(rows.map { ($0.id, (same: $0.database == nil, reason: "model")) }, uniquingKeysWith: { first, _ in first })
    }, owner: browser)
    await batch.begin()
    let run = try #require(batch.sync)
    try await aiWait { !run.isRunning && run.proposals.count == 2 }
    let firstHit = Set(await batchAsked.providers)
    #expect(!run.checkingValues && firstHit == [.digikey])
    await batch.checkValues()
    let everySupplier = Set(await batchAsked.providers), batchChecks = await batchAsked.checks.count
    #expect(run.checkingValues && everySupplier == [.digikey, .mouser] && run.proposals.allSatisfy { $0.parts.count == 2 })
    #expect(batchChecks == 1 && !batch.checkedByRulesOnly && !batch.isCheckingValues)
    // Record 7's Unmapped is empty: only the suppliers disagree (no database value is asked, the model says same); record 11 differs from the database too.
    let first = try #require(batch.finding(keys[0], column: tolerance)), second = try #require(batch.finding(keys[1], column: tolerance))
    #expect(first.byModel && first.same && first.column == "Unmapped" && second.byModel && !second.same)
    batch.close()
}

/// Stop during Check values (6b): the run is cancelled while it still goes, so no check runs over the partial proposals and the model is not asked.
@MainActor @Test func stopCancelsCheckValues() async throws {
    let (browser, keys) = try await browserAndKeys()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let asked = Asked()
    let batch = ComponentBatch(keys: [keys[0], keys[1]], rows: browser.page?.rows.filter { $0.record.key != keys[2] } ?? [], session: try #require(browser.session), resolver: nil,
                               overrides: [tolerance: "Unmapped"], store: try twoProviders(), makeClient: { AIClient(provider: $0.provider, asked: asked, delay: .milliseconds(400)) },
                               check: { rows in await asked.checked(rows.map(\.id)); return nil }, owner: browser)
    await batch.begin()
    let run = try #require(batch.sync)
    try await aiWait { !run.isRunning && run.proposals.count == 2 }
    let checking = Task { await batch.checkValues() }
    try await aiWait { batch.isCheckingValues && run.isRunning }
    run.cancel()
    await checking.value
    #expect(batch.findings == nil && !batch.isCheckingValues)
    #expect(await asked.checks.isEmpty)
    batch.close()
}

/// Q11 per supplier: each found part's supplier is asked with its own field names and the same writable columns; the answers are Suggested rows, unticked, until
/// Accept all ticks them; the saved mapping changes only with Apply. A rebuild of the rows keeps the suggestions.
@MainActor @Test func suggestMappingPerSupplierIsUntickedUntilApply() async throws {
    let (browser, keys) = try await browserAndKeys()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let asked = Asked()
    let detail = try await aiDetail(browser, keys[1], asked: asked, overrides: [:], suggest: { fields, columns in
        await asked.suggested(fields.map(\.name))
        #expect(columns.contains("Unmapped") && columns.contains("Value"))
        return fields.contains { $0.name == "Rated Voltage" } ? ["Rated Voltage": "Value"] : ["Tolerance": "Unmapped"]
    })
    let saved = browser.supplierFields
    // Enhance maps by itself once the answers are in (`finishFetch`): one ask per supplier.
    try await aiWait { !detail.isSuggesting && !(detail.enrichment?.rows.filter(\.suggested).isEmpty ?? true) }
    let names = await asked.suggestions
    #expect(names.count == 2 && names.filter { $0.contains("Rated Voltage") }.count == 1 && names.filter { $0.contains("Voltage") && !$0.contains("Rated") }.count == 1)
    #expect(!detail.isSuggesting && !detail.suggestedByRulesOnly)
    func suggested() -> [SupplierEnrichment.Row] { detail.enrichment?.rows.filter(\.suggested) ?? [] }
    #expect(Set(suggested().map(\.id)) == [tolerance, rated] && suggested().allSatisfy { !$0.ticked && !$0.writes })
    #expect(browser.supplierFields == saved && detail.overrides == [:])
    // A re-read rebuilds the rows: the model's suggestions are put back.
    await detail.reRead()
    #expect(Set(suggested().map(\.id)) == [tolerance, rated])
    detail.acceptAllSuggestions()
    #expect(suggested().allSatisfy { $0.ticked && $0.writes } && browser.supplierFields == saved && detail.overrides == [:])
    await detail.apply()
    #expect(detail.operationError == nil && detail.enrichment == nil)
    #expect(browser.supplierFields[tolerance] == "Unmapped" && browser.supplierFields[rated] == "Value")
    #expect(detail.rows.first.flatMap { row in row.columns.firstIndex { $0.name == "Unmapped" }.map { row.record.cells[$0] } } == .text("1%"))
}

/// Without a model, and with a model that did not run (nil), the rules' findings stand and the page says so.
@MainActor @Test func withoutTheModelChecksByRulesAndSaysSo() async throws {
    let (browser, keys) = try await browserAndKeys()
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let none = try await aiDetail(browser, keys[1], asked: Asked())
    await none.checkValues()
    #expect(none.checkedByRulesOnly && none.findings?.keys.sorted() == [tolerance, voltage].sorted() && none.findings?.values.allSatisfy { !$0.same && !$0.byModel } == true)
    #expect(none.findings?[tolerance]?.reason == SupplierValueCheck.differs)
    let silent = try await aiDetail(browser, keys[1], asked: Asked(), check: { _ in nil })
    try await Task.sleep(for: .milliseconds(300))   // the automatic run had time: a model that did not run shows nothing (design 0)
    #expect(silent.findings == nil && !silent.checkedByRulesOnly && !silent.isCheckingValues)
    // No suggester: Suggest mapping does nothing beyond the name rule and says so.
    let rows = silent.enrichment?.rows
    await silent.suggestMapping()
    #expect(silent.suggestedByRulesOnly && silent.enrichment?.rows == rows)
    // A model that did not run (every answer nil) says so too, on 6a and 6b.
    let unrun = try await aiDetail(browser, keys[1], asked: Asked(), suggest: { _, _ in nil })
    await unrun.suggestMapping()
    #expect(unrun.suggestedByRulesOnly && !unrun.isSuggesting)
    let batch = ComponentBatch(keys: [keys[0], keys[1]], rows: browser.page?.rows.filter { $0.record.key != keys[2] } ?? [], session: try #require(browser.session), resolver: nil,
                               overrides: [tolerance: "Unmapped"], store: try twoProviders(), makeClient: { AIClient(provider: $0.provider, asked: Asked()) },
                               suggest: { _, _ in nil }, owner: browser)
    await batch.begin()
    let run = try #require(batch.sync)
    try await aiWait { !run.isRunning && run.proposals.count == 2 }
    #expect(!batch.suggestedByRulesOnly)
    batch.suggestMapping()
    try await aiWait { batch.suggestedByRulesOnly }
    batch.close()
}
