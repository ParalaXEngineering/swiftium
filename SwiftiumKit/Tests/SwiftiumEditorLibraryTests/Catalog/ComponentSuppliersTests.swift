import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

private let tolerance = SupplierField.parameterKey("Tolerance")
private let day = Date(timeIntervalSince1970: 1_800_000_000)
private let mouserPart = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "", supplierPartNumber: "603-RC0603",
                                      parameters: ["Tolerance": "1%"])
private let digikeyPart = SupplierPart(provider: .digikey, manufacturer: "YAGEO", manufacturerPartNumber: "RC0603", description: "RES 10K", rawLifecycle: "Active",
                                       supplierPartNumber: "311-RC0603", parameters: ["Tolerance": "1%", "Power": "0.1W"])

/// Part is the key; Manufacturer, Description and Lifecycle bind by role name; Tol takes Tolerance.
private func table() -> CatalogTable {
    let names = ["Part", "Manufacturer", "Description", "Lifecycle", "Tol"]
    return CatalogTable(schema: "dbo", name: "Parts", columns: names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 255, nullable: true, collation: nil, codepage: nil) })
}
private let record = CatalogRecord(key: CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: 1), cells: [.text("RC0603"), .null, .null, .null, .null])
private var keyMapping: [CatalogDraftMapping] { [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)] }
private func enrichment(_ parts: [SupplierPart], normalizer: any SupplierValueNormalizing = NamingParserNormalizer()) -> SupplierEnrichment {
    ComponentSuppliers.enrichment(parts, record: record, table: table(), mappings: keyMapping, overrides: [tolerance: "Tol"], today: day, normalizer: normalizer)!
}

@Test func componentSuppliersResolveInLinkOrderAndPicksOverride() {
    // The set: links in pair order (a raw name has no API), then the credentialed providers with no link, in the library's order.
    let linked = ComponentSuppliers.set(links: [("Mouser", "603-RC0603"), ("LCSC", "C123"), ("Digi-Key", "311-RC0603")], defaultOrder: [.digikey, .mouser])
    #expect(linked.map(\.provider) == [.mouser, nil, .digikey] && linked.map(\.state) == [.notAsked, .noAPI, .notAsked] && linked.map(\.link) == [0, 1, 2])
    let unlinked = ComponentSuppliers.set(links: [("Mouser", "603-RC0603")], defaultOrder: [.digikey, .mouser])
    #expect(unlinked.map(\.provider) == [.mouser, .digikey] && unlinked[1].link == nil && unlinked[1].number == "" && unlinked[1].name == "DigiKey")

    var e = enrichment([mouserPart, digikeyPart])
    func row(_ id: String) -> SupplierEnrichment.Row? { e.rows.first { $0.id == id } }
    // First part with a value wins; Description is empty at Mouser, Lifecycle Unknown there, so both come from DigiKey.
    #expect(row("manufacturer")?.proposed == "Yageo" && row("manufacturer")?.source == 0 && row("manufacturer")?.disagrees == true)
    #expect(row("description")?.proposed == "RES 10K" && row("description")?.source == 1 && row("description")?.disagrees == false)
    #expect(row("lifecycle")?.proposed == "Active" && row("lifecycle")?.source == 1 && row("lifecycleChecked")?.source == 1)
    #expect(row(tolerance)?.proposed == "1%" && row(tolerance)?.disagrees == false && row(tolerance)?.state == .new)
    // A parameter only the second part has is listed; a per-supplier field never disagrees.
    #expect(row(SupplierField.parameterKey("Power"))?.state == .notMapped && row("supplierPartNumber")?.disagrees == false)
    #expect(row("manufacturer")?.values == ["Yageo", "YAGEO"])
    // A pick overrides the order until reset.
    e.pick(1, for: "manufacturer")
    #expect(row("manufacturer")?.proposed == "YAGEO" && row("manufacturer")?.source == 1)
    e.pick(nil, for: "manufacturer")
    #expect(row("manufacturer")?.proposed == "Yageo")

    // A one-part set gives exactly the single-part rows.
    let one = enrichment([digikeyPart])
    let step = SupplierFieldStep(table: table(), mappings: keyMapping, overrides: [tolerance: "Tol"], part: digikeyPart, today: day)
    #expect(one.rows == SupplierEnrichment(step: step, part: digikeyPart, current: ["Part": "RC0603"]).rows)
}

private struct StubNormalizer: SupplierValueNormalizing {
    func same(_ a: String, _ b: String, column: String?) -> Bool { Set([a, b]) == ["10K", "10 kOhm"] }
}

@Test func disagreementByRulesThenNamingParser() {
    let stub = StubNormalizer()
    #expect(!ComponentSuppliers.differ(["10K", "10K"], column: "R", convention: .none, normalizer: stub))
    #expect(ComponentSuppliers.differ(["10K", "10 kOhm"], column: "R", convention: .none, normalizer: stub))
    #expect(!ComponentSuppliers.differ(["10K", "10 kOhm"], column: "R", convention: .swiftium, normalizer: stub))
    #expect(ComponentSuppliers.differ(["10K", "10 kOhm", "22K"], column: "R", convention: .swiftium, normalizer: stub))
    #expect(!ComponentSuppliers.differ(["10K"], column: "R", convention: .none, normalizer: stub))
    // The default is the naming parser: equal quantities in a Swiftium quantity column, exact elsewhere.
    #expect(!ComponentSuppliers.differ(["2 mV", "0.002 V"], column: "Offset, V", convention: .swiftium))
    #expect(ComponentSuppliers.differ(["2 mV", "0.002 V"], column: "Offset", convention: .swiftium))
    // The rows use the normalizer they were built with.
    let a = SupplierPart(provider: .mouser, manufacturer: "10K", manufacturerPartNumber: "X", description: ""), b = SupplierPart(provider: .digikey, manufacturer: "10 kOhm", manufacturerPartNumber: "X", description: "")
    #expect(enrichment([a, b], normalizer: stub).rows.first { $0.id == "manufacturer" }?.disagrees == true)
}

private actor Log {
    var calls: [String] = []
    var updates: [SupplierEntry] = []
    func call(_ text: String) { calls.append(text) }
    func update(_ entry: SupplierEntry) { updates.append(entry) }
}
/// Answers from fixed tables and logs every request as "provider kind argument".
private struct CountingClient: SupplierClient {
    let provider: SupplierProvider
    let log: Log
    var byNumber: [String: SupplierPart] = [:], byMPN: [String: SupplierPart] = [:], found: [SupplierPart] = []
    var error: SupplierError?
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { await log.call("\(provider.rawValue) search \(keyword)"); return found }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? {
        await log.call("\(provider.rawValue) mpn \(manufacturerPartNumber)"); if let error { throw error }; return byMPN[manufacturerPartNumber]
    }
    func part(supplierPartNumber: String) async throws -> SupplierPart? {
        await log.call("\(provider.rawValue) number \(supplierPartNumber)"); if let error { throw error }; return byNumber[supplierPartNumber]
    }
}

@Test func fetchStopsAtFirstHitUnlessAskingAll() async {
    let set = ComponentSuppliers.set(links: [("LCSC", "C1"), ("Digi-Key", "311-RC0603"), ("Mouser", "603-OLD")], defaultOrder: [.digikey, .mouser])
    func run(_ mode: ComponentSuppliers.Mode, digikey: [String: SupplierPart] = ["311-RC0603": digikeyPart], mouserError: SupplierError? = nil,
             mouser: Bool = true) async -> (entries: [SupplierEntry], end: ComponentSuppliers.End, calls: [String], updates: [SupplierEntry]) {
        let log = Log()
        let clients: [SupplierProvider: any SupplierClient] = [
            .digikey: CountingClient(provider: .digikey, log: log, byNumber: digikey),
            .mouser: CountingClient(provider: .mouser, log: log, byMPN: ["RC0603": mouserPart], error: mouserError),
        ]
        let result = await ComponentSuppliers.fetch(set, mpn: "RC0603", footprints: [], mode: mode, client: { mouser || $0 != .mouser ? clients[$0] : nil },
                                                    update: { await log.update($0) })
        return (result.entries, result.end, await log.calls, await log.updates)
    }
    // 6b: the first hit ends the record; the raw name costs nothing.
    let first = await run(.firstHit)
    #expect(first.calls == ["digikey number 311-RC0603"] && first.end == .finished)
    #expect(first.entries.map(\.state) == [.noAPI, .foundByNumber, .notAsked] && first.entries[1].part == digikeyPart)
    #expect(first.updates.map(\.state) == [.noAPI, .asked, .foundByNumber])
    // 6a (and Check values): every entry with an API; Mouser's old number misses and its MPN hits.
    let all = await run(.all)
    #expect(all.calls == ["digikey number 311-RC0603", "mouser number 603-OLD", "mouser mpn RC0603"])
    #expect(all.entries.map(\.state) == [.noAPI, .foundByNumber, .foundByMPN])
    // A miss falls through to the next entry in order; the MPN hit there ends the record before any candidate search.
    let next = await run(.firstHit, digikey: [:])
    #expect(next.calls == ["digikey number 311-RC0603", "digikey mpn RC0603", "mouser number 603-OLD", "mouser mpn RC0603"])
    #expect(next.entries.map(\.state) == [.noAPI, .notFound, .foundByMPN])
    // A 429 stops the fetch and keeps what arrived; no credential is "no API" without a request.
    let limited = await run(.all, mouserError: .http(status: 429))
    #expect(limited.end == .rateLimited && limited.entries[1].state == .foundByNumber && limited.calls.count == 2 && limited.entries[2].state == .failed(SupplierSync.rateLimited))
    let noCredential = await run(.all, mouser: false)
    #expect(noCredential.calls == ["digikey number 311-RC0603"] && noCredential.entries[2].state == .noAPI)
}

@Test func fetchSearchesCandidatesWhenNothingIsFound() async {
    let log = Log()
    let candidate = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603-X", description: "")
    let client = CountingClient(provider: .mouser, log: log, found: [candidate])
    let set = ComponentSuppliers.set(links: [("Mouser", "603-OLD")], defaultOrder: [.digikey])
    let result = await ComponentSuppliers.fetch(set, mpn: "RC0603", footprints: [], mode: .firstHit, client: { $0 == .mouser ? client : nil })
    #expect(await log.calls == ["mouser number 603-OLD", "mouser mpn RC0603", "mouser search RC0603"])
    #expect(result.entries.map(\.state) == [.candidates, .noAPI] && result.entries[0].candidates == [candidate])
}

/// The fixture's row 7 and 11 under a Tolerance -> Unmapped mapping; Voltage is stored in a new column.
@MainActor private func applyFixture() async throws -> (session: CatalogSession, url: URL, keys: [CatalogRecordKey], table: CatalogTable, mappings: [CatalogDraftMapping]) {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    let keys = [7, 11].map { CatalogRecordKey(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: Int64($0)) }
    let mappings = try await session.inspect(keys[0]).mapped.map { CatalogDraftMapping(column: $0.column, parameter: $0.parameter, isKey: $0.isKey) }
    return (session, url, keys, await session.definition().tables[0], mappings)
}
private let fixturePart = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "DUP", description: "", parameters: ["Tolerance": "1%", "Voltage": "50V"])
private func column(_ record: CatalogRecord, _ table: CatalogTable, _ name: String) -> CatalogCell? {
    table.columns.firstIndex { $0.name == name }.map { record.cells[$0] }
}

@MainActor @Test func applyIsOneTransactionWithMappingAndNewColumns() async throws {
    let f = try await applyFixture()
    defer { try? FileManager.default.removeItem(at: f.url.deletingLastPathComponent()) }
    let before = try await f.session.inspect(f.keys[0]).record
    var e = try #require(ComponentSuppliers.enrichment([fixturePart], record: before, table: f.table, mappings: f.mappings, overrides: [tolerance: "Unmapped"]))
    let voltage = SupplierField.parameterKey("Voltage")
    #expect(e.storeInNewColumn(voltage, table: f.table) == "Voltage")
    #expect(e.storeInNewColumn(SupplierField.parameterKey("Value"), table: f.table) == nil)   // a column of that name exists: store in it instead
    var events: [String] = [], saved: [String: String?] = [:]
    let result = await ComponentSuppliers.apply([(before, e)], table: f.table, session: f.session) { mapping in
        events.append("mapping"); saved = mapping
        #expect(await f.session.definition().tables[0].columns.contains { $0.name == "Voltage" } == false)
    }
    #expect(result == .applied && events == ["mapping"] && saved == [voltage: "Voltage"])
    let table = await f.session.definition().tables[0], after = try await f.session.inspect(f.keys[0]).record
    #expect(column(after, table, "Unmapped") == .text("1%") && column(after, table, "Voltage") == .text("50V"))
    // The add-column call ended the history; every value is one undo step.
    #expect(await f.session.state().undoCount == 1)
    _ = try await f.session.undo()
    let undone = try await f.session.inspect(f.keys[0]).record
    #expect(column(undone, table, "Unmapped") == .text("") && column(undone, table, "Voltage") == .null)
}

@MainActor @Test func applyConflictRefusesEverythingAndAsksForReRead() async throws {
    let f = try await applyFixture()
    defer { try? FileManager.default.removeItem(at: f.url.deletingLastPathComponent()) }
    let records = [try await f.session.inspect(f.keys[0]).record, try await f.session.inspect(f.keys[1]).record]
    var items = try records.map { record in (record: record, enrichment: try #require(ComponentSuppliers.enrichment([fixturePart], record: record, table: f.table, mappings: f.mappings, overrides: [tolerance: "Unmapped"]))) }
    items[1].enrichment.setTicked(true, for: tolerance)   // row 11 holds 001: a difference, ticked to write
    #expect(items.map { $0.enrichment.rows.filter(\.writes).map(\.id) } == [[tolerance], [tolerance]])
    // Row 7 changes behind the model's back.
    var changed = records[0].cells
    changed[try #require(f.table.columns.firstIndex { $0.name == "Value" })] = .text("changed")
    _ = try await f.session.apply([.edit(key: f.keys[0], prior: records[0].cells, cells: changed)])
    let undoCount = await f.session.state().undoCount
    var saved = false
    let result = await ComponentSuppliers.apply(items, table: f.table, session: f.session) { _ in saved = true }
    guard case .reRead = result else { Issue.record("expected reRead, got \(result)"); return }
    #expect(!saved)   // no mapping change was implied
    #expect(await f.session.state().undoCount == undoCount)
    let now = [try await f.session.inspect(f.keys[0]).record, try await f.session.inspect(f.keys[1]).record]
    #expect(now[0].cells == changed && now[1] == records[1])
}

@MainActor @Test func applyReReadsWhenTheNewColumnsCannotBeAdded() async throws {
    let f = try await applyFixture()
    defer { try? FileManager.default.removeItem(at: f.url.deletingLastPathComponent()) }
    let before = try await f.session.inspect(f.keys[0]).record
    var e = try #require(ComponentSuppliers.enrichment([fixturePart], record: before, table: f.table, mappings: f.mappings, overrides: [tolerance: "Unmapped"]))
    #expect(e.storeInNewColumn(SupplierField.parameterKey("Voltage"), table: f.table) == "Voltage")
    // Another window adds Voltage first: the stale table makes the add-column call fail.
    _ = try await f.session.apply([.addColumn(schema: f.table.schema, table: f.table.name, name: "Voltage")])
    var saved = false
    let result = await ComponentSuppliers.apply([(before, e)], table: f.table, session: f.session) { _ in saved = true }
    guard case .reRead(let message) = result else { Issue.record("expected reRead, got \(result)"); return }
    #expect(saved && message.hasSuffix("the field mapping was saved"))
}
