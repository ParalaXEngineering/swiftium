import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// A supplier with fixed parts: by MPN, by supplier number, and for any keyword; `asked` records each request.
private final class StubClient: SupplierClient, @unchecked Sendable {
    let provider: SupplierProvider
    let parts: [SupplierPart]
    var asked: [String] = []
    init(_ parts: [SupplierPart], provider: SupplierProvider = .digikey) { self.provider = provider; self.parts = parts }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { asked.append("keyword \(keyword)"); return parts }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? {
        asked.append("mpn \(manufacturerPartNumber)"); return parts.first { $0.manufacturerPartNumber == manufacturerPartNumber }
    }
    func part(supplierPartNumber: String) async throws -> SupplierPart? {
        asked.append("number \(supplierPartNumber)"); return parts.first { $0.supplierPartNumber == supplierPartNumber }
    }
}

@MainActor private func wait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}
/// The fixture catalog (MPN is the key, rows DUP, DUP, NULL) plus `extra` rows, with `columns` added and DigiKey answering through `client`.
@MainActor private func browser(_ columns: [String] = [], extra: String = "", client: StubClient = StubClient([])) async throws -> CatalogViewModel {
    let url = try CatalogFixture.make()
    if !extra.isEmpty { try CatalogFixture.execute(url, sql: "INSERT INTO Parts VALUES \(extra);") }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    let store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "id", clientSecret: "secret"))
    browser.supplierCredentials = store; browser.supplierClientFactory = { _ in client }
    await browser.load()
    try await wait { browser.page != nil && !browser.isSearching && browser.editState != nil }
    if !columns.isEmpty {
        _ = try await #require(browser.session).apply(columns.map { .addColumn(schema: "dbo", table: "Parts", name: $0) })
        try await wait { browser.table?.columns.count == 10 + columns.count && !browser.isSearching }
    }
    return browser
}
private func row(_ id: Int, _ mpn: String) -> String { "(\(id),'\(mpn)','','','','','','','',NULL,NULL)" }

/// Plan 3 step 1: a DigiKey URL gives its DigiKey number and its MPN before the keyword; a DigiKey number is tried as one; anything else is a keyword.
@Test func addComponentParsesDigiKeyURLsAndNumbers() {
    #expect(AddComponent.lookups("https://www.digikey.com/en/products/detail/texas-instruments/TPS7A2033PDBVR/16154562?s=N4Ig")
        == [.mpn("TPS7A2033PDBVR"), .keyword("TPS7A2033PDBVR")])
    #expect(AddComponent.lookups("https://www.digikey.be/product-detail/en/texas-instruments/TPS7A2033PDBVR/296-50439-1-ND/16154562")
        == [.supplierNumber("296-50439-1-ND"), .keyword("296-50439-1-ND")])
    #expect(AddComponent.lookups("https://www.digikey.com/en/products/detail/vishay/SMAJ5.0A%2FTR/296-1-ND")
        == [.supplierNumber("296-1-ND"), .mpn("SMAJ5.0A/TR"), .keyword("SMAJ5.0A/TR")])
    #expect(AddComponent.lookups(" 296-50439-1-nd ") == [.supplierNumber("296-50439-1-nd"), .keyword("296-50439-1-nd")])
    #expect(AddComponent.lookups("100nF 0402 X7R") == [.keyword("100nF 0402 X7R")])
    #expect(AddComponent.lookups("595-TPS7A2033PDBVR") == [.keyword("595-TPS7A2033PDBVR")])
    #expect(AddComponent.lookups("https://www.mouser.com/ProductDetail/Texas-Instruments/TPS7A2033PDBVR?qs=x") == [.keyword("TPS7A2033PDBVR")])
    #expect(AddComponent.lookups("   ").isEmpty)
    // Similar: same first 8 characters, or the longer without its last letter group; equal is not similar.
    #expect(AddComponent.stem("TPS7A2033PDBVR") == "TPS7A2033" && AddComponent.stem("LM358DR2G") == "LM358DR2" && AddComponent.stem("ABC") == "")
    #expect(AddComponent.similar("TPS7A2033PDBVR", "tps7a2033") && AddComponent.similar("GRM155R71C104KA88D", "GRM155R71H104KA88D"))
    #expect(!AddComponent.similar("PART-16", "PART-17") && !AddComponent.similar("DUP", " dup ") && !AddComponent.similar("SMAJ5.0A", "SMBJ5.0A"))
}

/// The lookup tries the parsed forms in order and stops at the first that finds something; a DigiKey URL never sends the URL itself.
@MainActor @Test func supplierLookupTriesTheDigiKeyNumberBeforeTheKeyword() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "TPS7A2033PDBVR", description: "LDO", supplierPartNumber: "296-1-ND")
    let client = StubClient([part]), store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "id", clientSecret: "secret"))
    let lookup = SupplierLookup(query: "https://www.digikey.com/en/products/detail/ti/TPS7A2033PDBVR/16154562", store: store) { _ in client }
    await lookup.load(); lookup.search()
    try await wait { !lookup.isLoading }
    #expect(lookup.results == [part] && client.asked == ["mpn TPS7A2033PDBVR"])
    client.asked = []; lookup.query = "296-9-ND"; lookup.search()
    try await wait { !lookup.isLoading }
    #expect(client.asked == ["number 296-9-ND", "keyword 296-9-ND"] && lookup.results == [part])
}

/// Plan section 9 on the whole table: an exact MPN (case-insensitive, trimmed) is In the library (Open, no Add, no direct pick, Create refused),
/// a similar MPN is listed with both MPNs, a Supplier Part Number column equal to the part's number is exact too.
@MainActor @Test func exactDuplicateOffersOpenNotAdd() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "dup", description: "", supplierPartNumber: "296-1-ND")
    let browser = try await browser(extra: [row(20, "TPS7A2033PDBVR"), row(21, "TPS7A2033")].joined(separator: ","), client: StubClient([part]))
    // Exact: two records hold DUP (the loaded page is not what is read: a one-row page still finds both).
    #expect(try await browser.duplicates(mpn: " Dup ").exact.map(\.key) == ["DUP", "DUP"])
    let similar = try await browser.duplicates(mpn: "TPS7A2033PDBV")
    #expect(similar.exact.isEmpty && similar.similar.map(\.mpn) == ["TPS7A2033PDBVR", "TPS7A2033"])
    #expect(try await browser.duplicates(mpn: "tps7a2033pdbvr").exact.map(\.key) == ["TPS7A2033PDBVR"])
    #expect(try await browser.duplicates(mpn: "OTHER-PART").isEmpty)

    // S1: catalog.add's route opens the draft on the step; the exact duplicate is marked and offers no direct pick.
    browser.beginDraft(adding: true, source: .supplier)
    let draft = try #require(browser.draft), add = try #require(draft.addStep)
    add.lookup.query = "DUP"; await add.lookup.load(); add.lookup.search()
    try await wait { !add.lookup.isLoading && add.lookup.results.count == 1 }
    await browser.markResults(add)
    #expect(add.marks[0]?.exact.map(\.key) == ["DUP", "DUP"] && add.directPick == nil)
    // Picking anyway (the view offers Open only) still cannot create it.
    draft.pick(part)
    #expect(draft.addStep == nil && draft.opensComponent)
    // The fixture's MPN is its key (the pick fills it from the part; retyped here to the duplicate's key).
    draft.text[0] = "DUP"; draft.nulls[0] = false
    await browser.applyDraft()
    #expect(browser.draft === draft && draft.error == "Already in the library as DUP" && draft.duplicates?.exact.count == 2)
    browser.cancelDraft()
    #expect(await browser.close())
}

/// Past the 200-row cap of a statement: a stem-equal or exact record sorted after 250 records containing the short text is still found.
@MainActor @Test func duplicatesAreFoundPastTheStatementCap() async throws {
    let filler = (0..<250).map { row(100 + $0, "2-\(String(format: "%04d", $0))") }
    let browser = try await browser(extra: (filler + [row(500, "2N7002K"), row(501, "ZZ9"), row(502, "2N7002")]).joined(separator: ","))
    let found = try await browser.duplicates(mpn: "2N7002")
    #expect(found.exact.map(\.mpn) == ["2N7002"] && found.similar.map(\.mpn) == ["2N7002K"])
    let short = try await browser.duplicates(mpn: "Z9") // a short MPN: 250 other records do not hide ZZ9's equality statement
    #expect(short.exact.isEmpty)
    #expect(try await browser.duplicates(mpn: "zz9").exact.map(\.mpn) == ["ZZ9"])
    #expect(await browser.close())
}

/// A supplier part number held by any Supplier Part Number n column is an exact duplicate whatever the MPN.
@MainActor @Test func exactDuplicateBySupplierPartNumberColumn() async throws {
    let browser = try await browser(["Supplier 1", "Supplier Part Number 1", "Supplier 2", "Supplier Part Number 2"])
    let session = try #require(browser.session)
    _ = try await session.apply([.add(schema: "dbo", table: "Parts", cells: [.text("HELD")] + Array(repeating: .null, count: 11) + [.text("DigiKey"), .text("296-7-ND")])])
    let found = try await browser.duplicates(mpn: "SOMETHING-ELSE", numbers: ["296-7-ND"])
    #expect(found.exact.map(\.key) == ["HELD"] && found.similar.isEmpty)
    #expect(try await browser.duplicates(mpn: "SOMETHING-ELSE", numbers: ["296-8-ND"]).isEmpty)
    #expect(await browser.close())
}

/// sqlform: a datasheet link no column took (no Datasheet role column) lands in the first free ComponentLink pair as kind Datasheet, both cells suggested;
/// a taken pair is skipped and no column is added.
@MainActor @Test func pickPutsAnUnplacedDatasheetInTheFirstFreeLinkPair() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TPS7A2033PDBVR", description: "IC", datasheetURL: "https://ti.com/ds.pdf")
    let browser = try await browser(["ComponentLink2Description", "ComponentLink2URL", "ComponentLink3Description", "ComponentLink3URL"], client: StubClient([part]))
    browser.beginDraft(adding: true)
    let draft = try #require(browser.draft)
    let first = try #require(draft.column("ComponentLink2Description")), firstURL = try #require(draft.column("ComponentLink2URL"))
    let secondDescription = try #require(draft.column("ComponentLink3Description")), secondURL = try #require(draft.column("ComponentLink3URL"))
    draft.text[first] = "Product page"; draft.nulls[first] = false
    draft.text[firstURL] = "https://ti.com/p"; draft.nulls[firstURL] = false
    let width = draft.table.columns.count
    draft.pick(part)
    #expect(draft.text[first] == "Product page" && draft.text[secondDescription] == "Datasheet" && draft.text[secondURL] == "https://ti.com/ds.pdf")
    #expect(draft.suggested.isSuperset(of: [secondURL, secondDescription]) && draft.table.columns.count == width)
    browser.cancelDraft()
    #expect(await browser.close())
}

/// sqlform: a pick suggests the part's picture in an empty Thumbnail column (any case), never overwrites one, never adds a column; the draft-backed detail sets and clears it.
@MainActor @Test func pickSuggestsThePhotoInAnEmptyThumbnailColumn() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TPS7A2033PDBVR", description: "IC", photoURL: "https://img.example/p.jpg")
    let browser = try await browser(["thumbnail"], client: StubClient([part]))
    browser.beginDraft(adding: true)
    let draft = try #require(browser.draft), detail = try #require(browser.draftDetail)
    let column = try #require(draft.column("thumbnail")), width = draft.table.columns.count
    try await wait { draft.catalog != nil }
    #expect(detail.thumbnailColumn == "thumbnail" && detail.thumbnail == nil)
    draft.pick(part)
    #expect(draft.text[column] == "https://img.example/p.jpg" && draft.suggested.contains(column) && draft.table.columns.count == width)
    #expect(detail.thumbnail == "https://img.example/p.jpg" && detail.supplierPhoto == "https://img.example/p.jpg")
    let set = await detail.setThumbnail("file:///tmp/a.png")
    #expect(set && draft.text[column] == "file:///tmp/a.png")
    draft.pick(part)
    #expect(draft.text[column] == "file:///tmp/a.png")
    let cleared = await detail.setThumbnail(nil)
    #expect(cleared && detail.thumbnail == nil && draft.nulls[column])
    browser.cancelDraft()
    #expect(await browser.close())
}

/// sqlform: a table without a Thumbnail column has no control and no write.
@MainActor @Test func aTableWithoutAThumbnailColumnHasNoThumbnail() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "X1", description: "IC", photoURL: "https://img.example/p.jpg")
    let browser = try await browser(client: StubClient([part]))
    browser.beginDraft(adding: true)
    let draft = try #require(browser.draft), detail = try #require(browser.draftDetail), width = draft.table.columns.count
    try await wait { draft.catalog != nil }
    draft.pick(part)
    let refused = await detail.setThumbnail("x")
    #expect(detail.thumbnailColumn == nil && !refused && draft.table.columns.count == width)
    browser.cancelDraft()
    #expect(await browser.close())
}

/// ComponentLink 1 URL is a Datasheet alias: the fill writes the URL there, and the pick gives its blank description the Datasheet kind.
@MainActor @Test func pickDescribesTheLinkColumnThatTookTheDatasheet() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TPS7A2033PDBVR", description: "IC", datasheetURL: "https://ti.com/ds.pdf")
    let browser = try await browser(["ComponentLink1Description", "ComponentLink1URL"], client: StubClient([part]))
    browser.beginDraft(adding: true)
    let draft = try #require(browser.draft)
    draft.pick(part)
    #expect(draft.column("ComponentLink1URL").map { draft.text[$0] } == "https://ti.com/ds.pdf" && draft.column("ComponentLink1Description").map { draft.text[$0] } == "Datasheet")
    browser.cancelDraft()
    #expect(await browser.close())
}

/// Plan 3 step 2: a pick fills every resolved field (Manufacturer, Description, Datasheet, Lifecycle and its date, the supplier pair) as
/// supplier suggestions, editable; the mapping is not saved; Return on the single typed result picks it directly.
@MainActor @Test func pickFillsEveryResolvedFieldAsASuggestion() async throws {
    let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TPS7A2033PDBVR", description: "IC REG LINEAR 3.3V",
                            datasheetURL: "https://ti.com/ds.pdf", rawLifecycle: "Active", supplierPartNumber: "296-1-ND")
    let browser = try await browser(["Manufacturer", "Description", "Datasheet", "Lifecycle", "Lifecycle Checked", "Supplier", "Supplier Part Number"],
                                    client: StubClient([part]))
    browser.beginDraft(adding: true, source: .supplier)
    let draft = try #require(browser.draft), add = try #require(draft.addStep)
    add.lookup.query = "tps7a2033pdbvr"; await add.lookup.load(); add.lookup.search()
    try await wait { !add.lookup.isLoading && add.lookup.results.count == 1 }
    await browser.markResults(add)
    #expect(add.marks[0]?.isEmpty == true && add.directPick == part)
    draft.pick(part, today: Date(timeIntervalSince1970: 1_763_164_800))
    func value(_ name: String) -> String? { draft.column(name).map { draft.text[$0] } }
    #expect(value("Manufacturer") == "Texas Instruments" && value("Description") == "IC REG LINEAR 3.3V" && value("Datasheet") == "https://ti.com/ds.pdf")
    #expect(value("Lifecycle") == "Active" && value("Lifecycle Checked")?.hasPrefix("2025-11-1") == true)
    #expect(value("Supplier") == "DigiKey" && value("Supplier Part Number") == "296-1-ND")
    // The key (MPN here) is filled from the part too; every filled column is a suggestion; the library mapping is unchanged.
    #expect(draft.text[0] == "TPS7A2033PDBVR" && draft.suggested.count == 8 && draft.supplierFields == browser.supplierFields && draft.addStep == nil)
    browser.cancelDraft()
    #expect(await browser.close())
}
