import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

/// A DigiKey stub: series pages are slices of `parts` (`total`, `filtered` as given; `empty` offsets answer nothing, `failAt` answers 429);
/// a keyword or MPN finds the part of that MPN (case-insensitive); "BROKEN" answers HTTP 500.
private final class SeriesClient: SupplierClient, @unchecked Sendable {
    let provider = SupplierProvider.digikey
    let parts: [SupplierPart], total: Int?, filtered: Bool, delay: Duration, empty: Set<Int>, failAt: Int?
    private let lock = NSLock()
    private var asked: [Int] = []
    var offsets: [Int] { lock.withLock { asked } }
    init(_ parts: [SupplierPart], total: Int? = nil, filtered: Bool = true, delay: Duration = .zero, empty: Set<Int> = [], failAt: Int? = nil) {
        self.parts = parts; self.total = total; self.filtered = filtered; self.delay = delay; self.empty = empty; self.failAt = failAt
    }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] {
        if keyword == "BROKEN" { throw SupplierError.http(status: 500) }
        return parts.filter { $0.manufacturerPartNumber.caseInsensitiveCompare(keyword) == .orderedSame }
    }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? { parts.first { $0.manufacturerPartNumber == manufacturerPartNumber } }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
    func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage {
        lock.withLock { asked.append(offset) }
        if delay > .zero { try await Task.sleep(for: delay) }
        if offset == failAt { throw SupplierError.http(status: 429) }
        return SupplierSeriesPage(parts: empty.contains(offset) ? [] : Array(parts.dropFirst(offset).prefix(limit)), total: total, seriesFiltered: filtered)
    }
}

private let standoff = "Voltage - Reverse Standoff (Typ)", clamping = "Voltage - Clamping (Max) @ Ipp"
private func tvs(_ mpn: String, _ volts: String, clamp: String = "9.2V", package: String = "DO-214AC, SMA", bidirectional: Bool = false, status: String = "Active",
                 base: String? = nil, manufacturer: String = "Littelfuse Inc.") -> SupplierPart {
    var parameters = ["Package / Case": package, "Mounting Type": "Surface Mount", standoff: volts, clamping: clamp]
    parameters[bidirectional ? "Bidirectional Channels" : "Unidirectional Channels"] = "1"
    return SupplierPart(provider: .digikey, manufacturer: manufacturer, manufacturerPartNumber: mpn, description: "TVS DIODE \(volts)WM \(clamp)C SMA",
                        rawLifecycle: status, supplierPartNumber: "\(mpn)LFCT-ND", parameters: parameters, series: "SMAJ", seriesID: "1", baseNumber: base)
}

@MainActor private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
/// The browsers of the tests' catalogs: a released browser closes its catalog's backend.
@MainActor private var browsers: [CatalogViewModel] = []
/// The fixture catalog (MPN is the key; rows DUP, DUP, NULL, plus `extra`) with Manufacturer, Description, Lifecycle and a Supplier pair added,
/// DigiKey answering through `client`.
@MainActor private func series(_ seed: ComponentSeries.Seed, _ client: SeriesClient, extra: String = "", fields: [String: String] = [:], columns: [String] = [],
                               isSaving: @escaping @MainActor () -> Bool = { false }, templateSuggester: TemplateSuggester? = nil) async throws -> (ComponentSeries, CatalogSession) {
    let url = try CatalogFixture.make()
    if !extra.isEmpty { try CatalogFixture.execute(url, sql: "INSERT INTO Parts VALUES \(extra);") }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load()
    try await wait { browser.page != nil && !browser.isSearching && browser.editState != nil }
    browsers.append(browser)
    let mappings = browser.draftMappings, session = try #require(browser.session)
    _ = try await session.apply((["Manufacturer", "Description", "Lifecycle", "Supplier", "Supplier Part Number"] + columns).map { .addColumn(schema: "dbo", table: "Parts", name: $0) })
    let summary = await session.summary(), table = try #require(summary.tables.first)
    let store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "id", clientSecret: "secret"))
    let model = ComponentSeries(seed: seed, session: session, table: table, mappings: mappings, base: summary.snapshot, supplierFields: fields,
                                store: store, makeClient: { _ in client }, isSaving: isSaving, templateSuggester: templateSuggester)
    model.footprint = .init(path: "part.PcbLib", item: "FP")   // the fixture maps a footprint slot, so create() waits for one
    return (model, session)
}
@MainActor private func run(_ model: ComponentSeries) async throws {
    model.start()
    try await wait { !model.isRunning && !model.isChecking && model.done > 0 }
}
@MainActor private func id(_ model: ComponentSeries, _ mpn: String) -> Int { model.members.first { $0.part?.manufacturerPartNumber == mpn }?.id ?? -1 }
@MainActor private func row(_ model: ComponentSeries, _ mpn: String) -> ComponentSeries.Row? { model.rows.first { $0.title == mpn } }

/// Plan 4: candidates of the seed's manufacturer only, grouped by package; the seed's group is active and only its Active members are ticked
/// (NRND, Last Time Buy, Obsolete, Unknown shown unticked); the other package is another group named by its value.
@MainActor @Test func seriesGroupsByPackageAndTicksActiveMembersOnly() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ6.0A", "6V"), tvs("SMAJ7.0A", "7V", status: "Obsolete"), tvs("SMAJ8.0A", "8V", status: "Not For New Designs"),
                 tvs("SMAJ9.0A", "9V", status: "Last Time Buy"), tvs("SMAJ10A", "10V", status: "Preliminary"),
                 tvs("SMBJ5.0A", "5V", package: "DO-214AA, SMB"), tvs("SMBJ6.0A", "6V", package: "DO-214AA, SMB"), tvs("SMAJ5.0A-E3", "5V", manufacturer: "Vishay")]
    let client = SeriesClient(parts, total: parts.count)
    let (model, _) = try await series(.part(seed), client)
    try await run(model)
    #expect(client.offsets == [0] && model.done == 1 && model.planned == 1)
    #expect(!model.members.contains { $0.part?.manufacturer == "Vishay" })
    #expect(model.activeGroup?.count == 6 && model.otherGroups.map(\.name) == ["DO-214AA, SMB"] && model.otherGroups.first?.count == 2)
    #expect(model.tickedIDs == [id(model, "SMAJ5.0A"), id(model, "SMAJ6.0A")])
    #expect(model.rows.map(\.title) == ["SMAJ5.0A", "SMAJ6.0A", "SMAJ7.0A", "SMAJ8.0A", "SMAJ9.0A", "SMAJ10A"])
    #expect(model.rows.map(\.ticked) == [true, true, false, false, false, false])
    #expect(model.varying == [standoff] && row(model, "SMAJ7.0A")?.values == ["7V"])
    #expect(model.sharedFacts.prefix(3) == ["Littelfuse Inc.", "SMAJ", "DO-214AC, SMA"])
    model.tick(id(model, "SMAJ7.0A"), true)
    #expect(row(model, "SMAJ7.0A")?.ticked == true && model.tickedIDs.count == 3)
}

/// Owner decision: a symbol-changing parameter (TVS unidirectional / bidirectional) splits the series like a package does.
@MainActor @Test func seriesSplitsPolarityIntoAnotherGroup() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ5.0CA", "5V", bidirectional: true), tvs("SMAJ6.0A", "6V"), tvs("SMAJ6.0CA", "6V", bidirectional: true)]
    let (model, _) = try await series(.part(seed), SeriesClient(parts, total: 4))
    try await run(model)
    #expect(model.activeGroup?.members == [id(model, "SMAJ5.0A"), id(model, "SMAJ6.0A")])
    #expect(model.otherGroups.map(\.name) == ["Bidirectional Channels: 1"] && model.otherGroups.first?.count == 2)
    #expect(model.activeGroup?.name == "DO-214AC, SMA · Surface Mount · Unidirectional Channels: 1")
    #expect(!model.rows.contains { $0.title.hasSuffix("CA") })
}

/// Plan 4 step 3: a mapping into a missing column adds it first, alone; then ONE apply of n adds labelled "Add n records" (one undo step) returns
/// the new keys. Each record's cells come from the fill rule, its key from the key rule (MPN keys here), its description from the template.
/// Refused while another change is saved or nothing is ticked.
@MainActor @Test func seriesCreateIsOneTransactionWithAddColumnsFirst() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ6.0A", "6V"), tvs("SMAJ7.0A", "7V")]
    var saving = true
    let (model, session) = try await series(.part(seed), SeriesClient(parts, total: 3), fields: [SupplierField.parameterKey(standoff): "Standoff"], isSaving: { saving })
    try await run(model)
    #expect(model.keysAreMPNs && model.keys.values.sorted() == ["SMAJ5.0A", "SMAJ6.0A", "SMAJ7.0A"])
    #expect(await model.create().isEmpty && model.message?.hasPrefix("Another change") == true)
    saving = false
    let keys = await model.create()
    #expect(keys.count == 3 && model.message == nil)
    #expect(model.table.columns.map(\.name).suffix(1) == ["Standoff"])
    let state = await session.state()
    #expect(state.undoCount == 1)
    let rows = try await session.rows(schema: "dbo", table: "Parts", where: .anyOf(column: "MPN", values: parts.map { .text($0.manufacturerPartNumber) }))
    let names = model.table.columns.map(\.name)
    func cell(_ mpn: String, _ column: String) -> String? {
        rows.first { $0.record.cells[0].text == mpn }.flatMap { row in names.firstIndex(of: column).flatMap { row.record.cells[$0].text } }
    }
    #expect(rows.count == 3 && Set(rows.map(\.record.key)) == Set(keys))
    #expect(cell("SMAJ6.0A", "Standoff") == "6V" && cell("SMAJ6.0A", "Manufacturer") == "Littelfuse Inc." && cell("SMAJ6.0A", "Lifecycle") == "Active")
    #expect(cell("SMAJ7.0A", "Description") == "TVS DIODE 7VWM 9.2VC SMA")
    let undone = try await session.undo()
    #expect(undone.label == "Add 3 records")
    #expect(try await session.rows(schema: "dbo", table: "Parts", where: .anyOf(column: "MPN", values: parts.map { .text($0.manufacturerPartNumber) })).isEmpty)
    for member in model.members { model.tick(member.id, false) }
    #expect(await model.create().isEmpty && model.message == "No part is ticked.")
}

/// B1824 (U1): a series member is filled exactly as a single Add of the same part (`CatalogDraft.fillAsPick`): the name rule's proposal (Mounting Type, no
/// saved override) applied silently, the datasheet link in the free ComponentLink pair, the photo in the empty Thumbnail column. Only the key, the template's
/// description and the shared symbol and footprint differ by design.
@MainActor @Test func seriesMemberIsFilledAsASingleAdd() async throws {
    func photo(_ part: SupplierPart) -> SupplierPart {
        var part = part; part.datasheetURL = "https://ds.example/\(part.manufacturerPartNumber).pdf"; part.photoURL = "https://img.example/\(part.manufacturerPartNumber).jpg"; return part
    }
    let seed = photo(tvs("SMAJ5.0A", "5V")), parts = [seed, photo(tvs("SMAJ6.0A", "6V"))]
    let (model, session) = try await series(.part(seed), SeriesClient(parts, total: 2), columns: ["Mounting Type", "Thumbnail", "ComponentLink2Description", "ComponentLink2URL"])
    try await run(model)
    let table = model.table, names = table.columns.map(\.name), snapshot = await session.summary().snapshot
    #expect(await model.create().count == 2)
    let rows = try await session.rows(schema: "dbo", table: "Parts", where: .anyOf(column: "MPN", values: parts.map { .text($0.manufacturerPartNumber) }))
    #expect(rows.count == 2)
    let differ: Set<String> = ["Description", "Symbol", "SymbolPath", "Footprint", "FootprintPath"]
    for part in parts {
        let record = try #require(rows.first { $0.record.cells[0].text == part.manufacturerPartNumber }).record.cells
        let add = CatalogDraft(base: snapshot, table: table, mode: .add, cells: table.columns.map { $0.nullable ? .null : $0.type == "int" ? .integer(0) : .text("") }, mappings: model.mappings)
        add.supplierFields = model.supplierFields
        add.pick(part)
        let single = try add.cells()
        for (index, name) in names.enumerated() where !differ.contains(name) { #expect(record[index] == single[index], "\(part.manufacturerPartNumber) \(name)") }
        func cell(_ name: String) -> String? { names.firstIndex(of: name).flatMap { record[$0].text } }
        #expect(cell("Mounting Type") == "Surface Mount" && cell("Thumbnail") == part.photoURL)
        #expect(cell("ComponentLink2Description") == "Datasheet" && cell("ComponentLink2URL") == part.datasheetURL)
    }
}

/// An override naming a column for a field no ticked part carries adds no column; a second create() adds nothing (the created members are in the library).
@MainActor @Test func seriesCreateAddsOnlyWrittenOverrideColumnsAndNotTwice() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let fields = [SupplierField.parameterKey(standoff): "Standoff", SupplierField.parameterKey("Resistance"): "Resistance"]
    let (model, session) = try await series(.part(seed), SeriesClient([seed, tvs("SMAJ6.0A", "6V")], total: 2), fields: fields)
    try await run(model)
    #expect(await model.create().count == 2)
    #expect(model.table.columns.map(\.name).contains("Standoff") && !model.table.columns.map(\.name).contains("Resistance"))
    #expect(model.inLibrary.count == 2 && model.tickedIDs.isEmpty)
    #expect(await model.create().isEmpty)
    let rows = try await session.rows(schema: "dbo", table: "Parts", where: .anyOf(column: "MPN", values: ["SMAJ5.0A", "SMAJ6.0A"].map { .text($0) }))
    #expect(rows.count == 2)
}

/// DF-1040 (3): a part added to the library after the review is refused by create()'s own re-check, and nothing is added.
@MainActor @Test func seriesCreateRefusesAPartAddedMeanwhile() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let (model, session) = try await series(.part(seed), SeriesClient([seed, tvs("SMAJ6.0A", "6V")], total: 2))
    try await run(model)
    let table = try #require(await session.summary().tables.first)
    _ = try await session.apply([.add(schema: "dbo", table: "Parts", cells: table.columns.map { $0.name == "MPN" ? .text("SMAJ6.0A") : .null })])
    #expect(model.inLibrary[id(model, "SMAJ6.0A")] == nil)
    #expect(await model.create().isEmpty && model.message?.hasPrefix("Already in the library: SMAJ6.0A") == true)
}

/// DF-1040 (2): an override column is added only when a ticked part's value converts; "5V" does not convert into a resistance column.
@MainActor @Test func seriesCreateAddsNoOverrideColumnForAnUnconvertibleValue() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let (model, _) = try await series(.part(seed), SeriesClient([seed], total: 1), fields: [SupplierField.parameterKey(standoff): "Impedance, R"])
    model.namingConvention = .swiftium
    try await run(model)
    #expect(await model.create().count == 1)
    #expect(!model.table.columns.map(\.name).contains("Impedance, R"))
}

/// DF-1040 (1): the re-check merges into `inLibrary`, so the created marks survive a check that finds nothing (a table with no MPN or supplier pair column).
/// `needsFootprint` holds create() back; the shared symbol and footprint reach every created record.
@MainActor @Test func seriesCreateNeedsAFootprintAndWritesTheSharedReferences() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let (model, session) = try await series(.part(seed), SeriesClient([seed, tvs("SMAJ6.0A", "6V")], total: 2))
    try await run(model)
    model.footprint = nil
    #expect(model.needsFootprint)
    #expect(await model.create().isEmpty && model.message == "Pick a footprint first.")
    model.symbol = .init(path: "part.SchLib", item: "S")
    model.footprint = .init(path: "part.PcbLib", item: "FP")
    #expect(!model.needsFootprint)
    #expect(await model.create().count == 2)
    let names = model.table.columns.map(\.name)
    let rows = try await session.rows(schema: "dbo", table: "Parts", where: .anyOf(column: "MPN", values: [.text("SMAJ5.0A"), .text("SMAJ6.0A")]))
    #expect(rows.count == 2)
    for row in rows {
        for (column, value) in [("SymbolPath", "part.SchLib"), ("Symbol", "S"), ("FootprintPath", "part.PcbLib"), ("Footprint", "FP")] {
            #expect(names.firstIndex(of: column).map { row.record.cells[$0].text } == value)
        }
    }
    // Merge (DF-1040 1): the marks of the created members stay after another create().
    #expect(await model.create().isEmpty && model.inLibrary.count == 2)
}

/// A base number shared by different values (a family stem) does not make them the same part: both stay ticked.
@MainActor @Test func seriesSameBaseNumberWithDifferentParametersStaysTicked() async throws {
    let seed = tvs("SMAJ5.0A", "5V", base: "SMAJ")
    let (model, _) = try await series(.part(seed), SeriesClient([seed, tvs("SMAJ6.0A", "6V", base: "SMAJ")], total: 2))
    try await run(model)
    #expect(model.tickedIDs == [id(model, "SMAJ5.0A"), id(model, "SMAJ6.0A")] && row(model, "SMAJ6.0A")?.note == nil)
}

/// Plan 4: the description template replaces each varying parameter's seed value by its placeholder and renders per row; a value not in the
/// description gets no placeholder (none at all: each row's own description); an unknown placeholder renders empty and is reported.
@MainActor @Test func templateRendersVaryingParametersPerRow() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ6.0A", "6V", clamp: "10.3V"), tvs("SMAJ7.0A", "7V", clamp: "12V")]
    let (model, _) = try await series(.part(seed), SeriesClient(parts, total: 3))
    try await run(model)
    #expect(model.varying == [clamping, standoff])
    #expect(model.proposedTemplate == "TVS DIODE {\(standoff)}WM {\(clamping)}C SMA")
    #expect(row(model, "SMAJ6.0A")?.description == "TVS DIODE 6VWM 10.3VC SMA")
    let description = try #require(model.table.columns.firstIndex { $0.name == "Description" })
    #expect(row(model, "SMAJ7.0A")?.cells[description] == .text("TVS DIODE 7VWM 12VC SMA"))
    model.template = "TVS {\(standoff)} {Nope}"
    #expect(row(model, "SMAJ5.0A")?.description == "TVS 5V " && model.unknownPlaceholders == ["Nope"])
    #expect(ComponentSeries.proposeTemplate("ZENER DIODE", seed, [standoff]) == nil)
    #expect(ComponentSeries.render("{ \(standoff) } / {\(clamping)}", seed) == (text: "5V / 9.2V", unknown: []))
}

/// U5: the model's template is kept only when every placeholder names a varying parameter (else the rules' template stands); it is asked once
/// with the seed's description and the varying parameters' seed values.
@MainActor @Test func modelTemplateIsKeptOnlyWhenItsPlaceholdersAreVaryingParameters() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ6.0A", "6V", clamp: "10.3V"), tvs("SMAJ7.0A", "7V", clamp: "12V")]
    let good = "TVS {\(standoff)} clamp {\(clamping)}"
    let (kept, _) = try await series(.part(seed), SeriesClient(parts, total: 3), templateSuggester: { description, parameters in
        description == seed.description && parameters.map(\.name) == [clamping, standoff] && parameters.map(\.value) == ["9.2V", "5V"] ? good : nil
    })
    try await run(kept)
    #expect(kept.templateByModel && kept.proposedTemplate == good)
    #expect(row(kept, "SMAJ6.0A")?.description == "TVS 6V clamp 10.3V")
    let (dropped, _) = try await series(.part(seed), SeriesClient(parts, total: 3), templateSuggester: { _, _ in "TVS {Mounting Type} {\(standoff)}" })
    try await run(dropped)
    #expect(!dropped.templateByModel && dropped.proposedTemplate == "TVS DIODE {\(standoff)}WM {\(clamping)}C SMA")
    #expect(!ComponentAssist.keeps(template: "TVS DIODE", varying: [standoff]))
}

/// The owner's list seed: one part number per line or separated by commas, semicolons or spaces, deduplicated; each looked up; a line not found,
/// failing or of another manufacturer stays as an error row with its text and reason.
@MainActor @Test func seriesFromAPastedListKeepsNotFoundLinesAsErrorRows() async throws {
    let parts = [tvs("SMAJ5.0A", "5V"), tvs("SMAJ6.0A", "6V"), tvs("VSH1", "5V", manufacturer: "Vishay")]
    let (model, _) = try await series(.list("SMAJ5.0A, smaj6.0a\nSMAJ6.0A;NOPE  BROKEN\tVSH1"), SeriesClient(parts))
    try await run(model)
    #expect(model.done == 5 && model.planned == 5)
    #expect(model.rows.map(\.title) == ["SMAJ5.0A", "SMAJ6.0A", "NOPE", "BROKEN", "VSH1"])
    #expect(model.rows.map(\.note) == [nil, nil, "not found", "DigiKey: supplier HTTP 500", "other manufacturer"])
    #expect(model.rows.map(\.ticked) == [true, true, false, false, false])
    #expect(model.seedPart?.manufacturerPartNumber == "SMAJ5.0A" && model.activeGroup?.count == 2)
    let long = ComponentSeries.lines((1...205).map { "P\($0)" }.joined(separator: "\n") + "\np1")
    #expect(long.lines.count == 200 && long.dropped == 5)
}

/// Plan 4 and 9: an MPN (any case) or a supplier number already in the table marks the member with the record's key, unticked and locked; a
/// packaging variant (same base number, else equal parameters) is unticked with "same parameters as <MPN>".
@MainActor @Test func seriesMarksExactDuplicatesLockedAndSameParameterVariantsUnticked() async throws {
    let seed = tvs("SMAJ5.0A", "5V")
    let parts = [seed, tvs("SMAJ6.0A", "6V"), tvs("SMAJ7.0A", "7V"), tvs("SMAJ8.0A", "8V", base: "SMAJ8.0"), tvs("SMAJ8.0A-TR", "8V", base: "SMAJ8.0"),
                 tvs("SMAJ9.0A", "9V"), tvs("SMAJ9.0A-E3", "9V")]
    let (model, session) = try await series(.part(seed), SeriesClient(parts, total: parts.count), extra: "(20,'smaj6.0a','','','','','','','',NULL,NULL)")
    let table = try #require(await session.summary().tables.first)
    let cells = table.columns.map { column -> CatalogCell in
        switch column.name { case "MPN": .text("OLD-7"); case "Supplier": .text("DigiKey"); case "Supplier Part Number": .text("SMAJ7.0ALFCT-ND"); default: .null }
    }
    _ = try await session.apply([.add(schema: "dbo", table: "Parts", cells: cells)])
    try await run(model)
    #expect(model.inLibrary[id(model, "SMAJ6.0A")]?.key == "smaj6.0a" && model.inLibrary[id(model, "SMAJ7.0A")]?.key == "OLD-7")
    #expect(row(model, "SMAJ6.0A")?.ticked == false && row(model, "SMAJ6.0A")?.note == "In the library as smaj6.0a")
    model.tick(id(model, "SMAJ6.0A"), true)
    #expect(row(model, "SMAJ6.0A")?.ticked == false)
    #expect(row(model, "SMAJ8.0A-TR")?.note == "same parameters as SMAJ8.0A" && row(model, "SMAJ9.0A-E3")?.note == "same parameters as SMAJ9.0A")
    #expect(model.tickedIDs == ["SMAJ5.0A", "SMAJ8.0A", "SMAJ9.0A"].map { id(model, $0) })
}

/// Plan 4 step 1: pages of 50 to the 200 cap (4 requests, the rest said), an empty sifted page does not end the paging, Stop keeps what arrived
/// and drops the pending answer, a 429 stops with the existing text and keeps the pages so far.
@MainActor @Test func seriesFetchPagesToTheCapAndStopKeepsWhatArrived() async throws {
    let seed = tvs("SMAJ0", "0V")
    let many = [seed] + (1..<260).map { tvs("SMAJ\($0)", "\($0)V") }
    let capped = SeriesClient(many, total: 260)
    var (model, _) = try await series(.part(seed), capped)
    try await run(model)
    #expect(capped.offsets == [0, 50, 100, 150] && model.members.count == 200 && model.message == "The series has 260 parts: the first 200 are listed.")

    let sifted = SeriesClient(Array(many.prefix(120)), filtered: false, empty: [50])
    (model, _) = try await series(.part(seed), sifted)
    try await run(model)
    #expect(sifted.offsets == [0, 50, 100, 150] && model.members.count == 70)

    let slow = SeriesClient(many, total: 260, delay: .milliseconds(300))
    (model, _) = try await series(.part(seed), slow)
    model.start()
    try await wait { model.done == 1 }
    model.cancel()
    #expect(!model.isRunning && model.members.count == 50 && model.message == "Stopped after 1 of 4.")
    try await Task.sleep(for: .milliseconds(500))
    #expect(model.members.count == 50 && model.done == 1)

    (model, _) = try await series(.part(seed), SeriesClient(many, total: 260, failAt: 50))
    try await run(model)
    #expect(model.members.count == 50 && model.message == SupplierSync.rateLimited)
}
