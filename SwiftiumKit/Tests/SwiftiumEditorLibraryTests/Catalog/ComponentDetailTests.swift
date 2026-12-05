import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

@MainActor private func detailWait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}
/// A generated library: each item with its pins (designator, name) or pads (designator), as `CatalogCompatibilityTests`.
func checkLibrary(_ url: URL, _ items: [(String, [(String, String)])]) async throws {
    try await LibraryFile.create(at: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let editor = try await store.library(at: url, for: owner)
    for (name, objects) in items {
        _ = try await editor.apply([.add(try await editor.newItemDraft(named: name))], base: await editor.current.token)
        let current = await editor.current, id = try #require(current.document.order.last)
        let primitives: [LibraryPrimitive] = objects.map { designator, pin in
            if url.pathExtension == "SchLib" {
                return .node(SchematicNode(recordKind: 2, content: .pin(length: 1_000_000, conglomerate: 0x18, name: pin, designator: designator), properties: ["ELECTRICAL": "4"]))
            }
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            return .pad(Pad(header: .init(layer: PcbLayer(0x01000001)), designator: designator, x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings()))
        }
        _ = try await editor.apply(primitives.map { .insertObject(id, $0) }, base: current.token)
    }
    try await editor.save()
    await store.releaseLibraryOwner(owner)
}
@MainActor private func cell(_ detail: ComponentDetail, _ column: String) -> CatalogCell? {
    detail.rows.first.flatMap { row in row.columns.firstIndex { $0.name == column }.map { row.record.cells[$0] } }
}
private let tolerance = SupplierField.parameterKey("Tolerance"), power = SupplierField.parameterKey("Power")
private let digikeyPart = SupplierPart(provider: .digikey, manufacturer: "YAGEO", manufacturerPartNumber: "DUP", description: "RES", datasheetURL: "https://dk.example/ds.pdf",
                                       parameters: ["Tolerance": "1%", "Power": "0.1W"])
private let mouserPart = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "DUP", description: "", datasheetURL: "https://mo.example/ds.pdf",
                                      parameters: ["Tolerance": "1%"])

/// Holds a client's answers while closed (cancellable: Stop ends the wait).
private actor Gate {
    private(set) var isOpen = false
    func open() { isOpen = true }
}
/// Answers by MPN from a table; no supplier part number lookups, no candidates.
private struct StubClient: SupplierClient {
    let provider: SupplierProvider
    var parts: [String: SupplierPart] = [:]
    var gate: Gate?
    func search(keyword: String, limit: Int) async throws -> [SupplierPart] { [] }
    func part(manufacturerPartNumber: String) async throws -> SupplierPart? {
        if let gate { while !(await gate.isOpen) { try await Task.sleep(for: .milliseconds(5)) } }
        return parts[manufacturerPartNumber]
    }
    func part(supplierPartNumber: String) async throws -> SupplierPart? { nil }
}
/// The fixture catalog in a browser whose supplier credentials are those of `clients`.
@MainActor private func browser(_ url: URL, rows: Int = 3, clients: [SupplierProvider: StubClient] = [:]) async throws -> CatalogViewModel {
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    let store = InMemorySupplierCredentialStore()
    if clients[.digikey] != nil { try store.save(.digikey(clientID: "id", clientSecret: "secret")) }
    if clients[.mouser] != nil { try store.save(.mouser(apiKey: "key")) }
    browser.supplierCredentials = store
    browser.supplierClientFactory = { clients[$0.provider]! }
    await browser.load()
    try await detailWait { browser.page?.rows.count == rows && !browser.isSearching && browser.editState != nil }
    return browser
}
/// The footprint check fixture (`checkLibrary`): OK (S on FP3 passes), ERR (U on FP3 fails; UOK makes FP4 its suggestion), UOK.
@MainActor private func checkedBrowser() async throws -> (browser: CatalogViewModel, root: URL, keys: [String: CatalogRecordKey]) {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    try await checkLibrary(root.appending(path: "part.SchLib"), [("S", [("1", "A"), ("2", "B"), ("3", "C")]), ("U", [("1", "A"), ("2", "B"), ("4", "D")])])
    try await checkLibrary(root.appending(path: "part.PcbLib"), [("FP3", [("1", ""), ("2", ""), ("3", "")]), ("FP4", [("1", ""), ("2", ""), ("4", "")])])
    try CatalogFixture.execute(url, sql: """
    DELETE FROM Parts;
    INSERT INTO Parts VALUES
      (1,'OK','','part.SchLib','S','part.PcbLib','FP3','','',0,''),
      (3,'ERR','','part.SchLib','U','part.PcbLib','FP3','','',0,''),
      (5,'UOK','','part.SchLib','U','part.PcbLib','FP4','','',0,'');
    """)
    let browser = try await browser(url)
    await browser.grantRoot(root)
    try await detailWait { browser.pageResolutions.count == 3 }
    let keys = Dictionary(uniqueKeysWithValues: try #require(browser.page?.rows).map { (CatalogViewModel.recordKey($0), $0.record.key) })
    return (browser, root, keys)
}

/// Q2: the page opens on a record (the double-click's model call), is a browser page only while open, Up/Down move along the loaded page,
/// Back returns to Records with the shown record selected, and a table change closes it.
@MainActor @Test func componentPageOpensOnDoubleClickAndReturnsToRecords() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    let keys = try #require(browser.page?.rows).map(\.record.key)
    #expect(!browser.browserPages.contains(.component))
    browser.openComponent(keys[0])
    #expect(browser.visiblePage == .component && browser.browserPages == [.records, .component])
    let detail = try #require(browser.component)
    // Opening asks no supplier (owner 2026-11-15); Enhance does.
    try await detailWait { detail.rows.count == 1 }
    #expect(detail.end == nil && !detail.isFetching && detail.enrichment == nil)
    detail.enhance()
    try await detailWait { !detail.isFetching && detail.end == .finished }
    #expect(detail.identity == .init(key: "DUP", mpn: "DUP", manufacturer: nil, description: nil))
    // The sheet: the key and every non-structural column; the paths and refs are the rail's.
    #expect(detail.sheet?.columns.map(\.name) == ["MPN", "Value", "Stock", "Unmapped"] && detail.sheet?.columns.first?.isKey == true)
    browser.openComponent(keys[1])
    #expect(browser.component?.keys == [keys[1]] && browser.visiblePage == .component)
    browser.closeComponent()
    #expect(browser.visiblePage == .records && browser.component == nil && browser.selection == keys[1] && !browser.browserPages.contains(.component))
    // Several keys open the several-components page (6b, D3); a table change closes it.
    browser.openComponent(keys: [keys[2], keys[0]])
    #expect(browser.component == nil && browser.componentBatch?.keys == [keys[2], keys[0]] && browser.visiblePage == .component)
    browser.tableIndex = nil
    #expect(browser.component == nil && browser.componentBatch == nil && browser.visiblePage == .records)
    #expect(await browser.close())
}

/// A column discovered as DATE takes empty or a real `yyyy-mm-dd` day; anything else is refused with the backend's wording and writes nothing.
@MainActor @Test func dateColumnRefusesBadText() async throws {
    let url = try CatalogFixture.make(dateColumn: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    #expect(detail.rows[0].columns.first { $0.name == "Unmapped" }?.isDate == true)
    for bad in ["2026-13-01", "24/11/2026", "2026-02-30"] {
        #expect(await !detail.setValue(bad, column: "Unmapped"))
        #expect(detail.operationError == "Unmapped: expected a date as yyyy-mm-dd")
    }
    #expect(await detail.setValue("2026-11-24", column: "Unmapped"))
    #expect(cell(detail, "Unmapped") == .text("2026-11-24") && detail.operationError == nil)
    #expect(await detail.setValue(nil, column: "Unmapped"))
    #expect(await browser.close())
}

/// Q1: a value typed in the sheet is one transaction and one undo step; the page re-reads after the commit and after the undo. A refused value
/// says why and writes nothing.
@MainActor @Test func directEditCommitsOneUndoStep() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    let undo = browser.editState?.undoCount ?? 0
    #expect(await detail.setValue("changed", column: "Value"))
    #expect(cell(detail, "Value") == .text("changed") && detail.operationError == nil)
    try await detailWait { browser.editState?.undoCount == undo + 1 }
    await browser.undoEdit()
    try await detailWait { cell(detail, "Value") == .text("Café") }
    #expect(await !detail.setValue("many", column: "Stock"))
    #expect(detail.operationError == "Stock: enter an int32 value" && cell(detail, "Stock") == .integer(4) && browser.editState?.undoCount == undo)
    #expect(await browser.close())
}

/// B1831: Back sends the text typed but not yet committed before the page closes (a flush registered by a field runs before `close()`).
@MainActor @Test func backFlushesTypedTextBeforeClosing() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    let undo = browser.editState?.undoCount ?? 0
    detail.pendingFlushes["column-Value"] = { await detail.setValue("typed", column: "Value") }
    await browser.back()
    #expect(browser.component == nil && browser.visiblePage == .records)
    #expect(detail.operationError == nil && cell(detail, "Value") == .text("typed"))
    #expect(browser.editState?.undoCount == undo + 1)
    #expect(await browser.close())
}

/// R2a: a failed flush keeps the page, the error and the typed text (the field's); a later flush does not clear the error.
@MainActor @Test func backStaysWhenAFlushFails() async throws {
    let url = try CatalogFixture.make(dateColumn: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    let name = "Unmapped"
    detail.pendingFlushes["column-\(name)"] = { await detail.setValue("2026-13-01", column: name) }
    await browser.back()
    #expect(browser.component === detail && detail.operationError != nil)
    #expect(await browser.close())
}

/// B1851: a second Back while the first flush runs waits for it (and a failing flush keeps the page open for both).
@MainActor @Test func aSecondFlushAwaitsTheFirst() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    var runs = 0
    detail.pendingFlushes["slow"] = { runs += 1; try? await Task.sleep(nanoseconds: 100_000_000); return false }
    async let first = detail.flushPending()
    await Task.yield()
    let second = await detail.flushPending()
    #expect(await first == false && second == false && runs == 1)
    #expect(await browser.close())
}

/// PB1 review: another writer's change found by an action probe moves the table's revision only (the snapshot stays): the open component
/// page and the several-components page read again.
@MainActor @Test func anActionProbeChangeReReadsTheComponentPages() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url), session = try #require(browser.session)
    let keys = try #require(browser.page?.rows).map(\.record.key)
    browser.openComponent(keys[0])
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    _ = await session.probeChanges()
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Value='External';")
    #expect(await session.probeChanges())
    try await detailWait { cell(detail, "Value") == .text("External") }
    browser.openComponent(keys: [keys[0], keys[1]])
    let batch = try #require(browser.componentBatch)
    try await detailWait { batch.rows.count == 2 }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Value='Again';")
    #expect(await session.probeChanges())
    try await detailWait { batch.rows.allSatisfy { $0.record.cells[$0.columns.firstIndex { $0.name == "Value" }!] == .text("Again") } }
    #expect(await browser.close())
}

/// Q10: the rail's footprint card shows the check line, the pad matrix, its reasons and each pad's pins; the previews follow the slot.
@MainActor @Test func pinsAndPadsDisclosureShowsTheMatrix() async throws {
    let (browser, root, keys) = try await checkedBrowser()
    defer { try? FileManager.default.removeItem(at: root) }
    browser.openComponent(keys: [try #require(keys["OK"])], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.check != nil && detail.resolutions.count == 3 }
    let slots = detail.slots
    #expect(slots.map(\.id) == ["symbol-0", "footprint-1"] && slots.map(\.item) == ["S", "FP3"])
    #expect(slots.map { $0.resolution?.status } == [.found, .found] && slots.map(\.status) == [.ok, .ok])
    #expect(slots.map(\.line) == ["Check passes: 3 pins ↔ 3 pads", "Check passes: 3 pins ↔ 3 pads"])
    let footprint = slots[1]
    #expect(footprint.matrix.map(\.pad) == ["1", "2", "3"] && footprint.matrix.map { $0.pins.map(\.name) } == [["A"], ["B"], ["C"]] && footprint.reasons.isEmpty)
    #expect(footprint.pads.map(\.names) == [["A"], ["B"], ["C"]])
    browser.previewComponent(footprint)
    try await detailWait { browser.footprintPreview.entry?.name == "FP3" && browser.symbolPreview.entry?.name == "S" }
    // A failing pair: the first reason is the line.
    browser.openComponent(keys: [try #require(keys["ERR"])], enhance: true)
    let failing = try #require(browser.component)
    try await detailWait { failing.check != nil }
    #expect(failing.slots.last?.line == "Pin 4 has no pad" && failing.slots.last?.status == .error)
    #expect(await browser.close())
}

/// The footprint picker opens on the current library (its footprints in library order, no Suggested group), browses another folder's
/// library, checks every visible candidate against the record's symbol in one batched check, keeps results through a search, and a pick commits.
@MainActor @Test func pickerChecksEachCandidateAgainstTheOtherSide() async throws {
    let (browser, root, keys) = try await checkedBrowser()
    defer { try? FileManager.default.removeItem(at: root) }
    browser.openComponent(keys: [try #require(keys["ERR"])], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.check != nil && detail.resolutions.count == 3 }
    try FileManager.default.createDirectory(at: root.appending(path: "Sub"), withIntermediateDirectories: true)
    try await checkLibrary(root.appending(path: "Sub/more.PcbLib"), [("FP9", [("1", "")])])
    detail.openPicker(.footprint, slot: 1)
    let picker = try #require(detail.picker)
    try await detailWait { !picker.isListing && !picker.isChecking && !picker.candidates.isEmpty && picker.candidates.allSatisfy { picker.results[$0.id] != nil } }
    let calls = picker.checkCalls
    // The library's own items in its order: no suggestion moved first.
    let fp = picker.candidates.filter { $0.item.hasPrefix("FP") }
    #expect(fp.map(\.item) == ["FP3", "FP4"] && fp.map(\.path) == ["part.PcbLib", "part.PcbLib"] && picker.entry(fp[1].id) != nil)
    #expect(calls >= 1)
    #expect(picker.results[fp[1].id] == .init(passes: 1, of: 1, line: "3 pins fit the footprint"))
    #expect(picker.results[fp[0].id] == .init(passes: 0, of: 1, line: "fails: Pin 4 has no pad"))
    picker.query = "fp3"
    #expect(picker.visible.map(\.item) == ["FP3"] && picker.checkCalls == calls)
    picker.query = ""
    // The explorer opened on the current library; another folder's library lists its own items.
    #expect(picker.folders == ["", "Sub"] && picker.folder == "" && picker.file == "part.PcbLib" && picker.files == ["part.PcbLib"])
    picker.select(folder: "Sub")
    #expect(picker.files == ["Sub/more.PcbLib"] && picker.file == nil && picker.candidates.isEmpty)
    picker.select(file: "Sub/more.PcbLib")
    try await detailWait { !picker.isListing && picker.candidates.contains { $0.item == "FP9" } }
    #expect(picker.candidates.first { $0.item == "FP9" }?.path == "Sub/more.PcbLib")
    picker.select(folder: "")
    picker.select(file: "part.PcbLib")
    try await detailWait { !picker.isListing && picker.candidates.contains { $0.item == "FP3" } }
    await picker.pick(fp[1])
    #expect(cell(detail, "Footprint") == .text("FP4") && detail.picker == nil)
    try await detailWait { detail.slots.last?.line == "Check passes: 3 pins ↔ 3 pads" }
    // Several records (6b) count per record.
    let checks = [CatalogRecordCheck](repeating: try #require(detail.check?.records.first), count: 2)
    #expect(ComponentPicker.result(checks, kind: .footprint, slot: 1) == .init(passes: 2, of: 2, line: "passes 2 of 2"))
    #expect(await browser.close())
}

/// Links through the page: add with no pair adds Supplier 1 / Supplier Part Number 1, a second adds pair 2; move, set the part number and remove
/// each rewrite the pairs in one transaction; the supplier set follows.
@MainActor @Test func linkOperationsRewriteThePairsAndAddColumnsWhenNoneIsFree() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 }
    func links() -> [[String]] { detail.sheet?.links.map { [$0.supplier, $0.number] } ?? [] }
    #expect(await detail.addLink(supplier: "Mouser", number: "603-A"))
    #expect(detail.rows[0].columns.suffix(2).map(\.name) == ["Supplier 1", "Supplier Part Number 1"] && links() == [["Mouser", "603-A"]])
    #expect(await detail.addLink(supplier: "LCSC", number: "C1"))
    #expect(detail.rows[0].columns.suffix(2).map(\.name) == ["Supplier 2", "Supplier Part Number 2"] && links() == [["Mouser", "603-A"], ["LCSC", "C1"]])
    #expect(detail.sheet?.columns.filter(\.isPair).count == 4)
    #expect(await detail.moveLink(from: 1, to: 0))
    #expect(links() == [["LCSC", "C1"], ["Mouser", "603-A"]])
    #expect(await detail.setLinkNumber(1, "603-B"))
    #expect(await detail.removeLink(at: 0))
    #expect(links() == [["Mouser", "603-B"]] && cell(detail, "Supplier 2") == .null)
    #expect(detail.suppliers.map(\.name) == ["Mouser"] && detail.sheet?.links.first?.entry?.provider == .mouser)
    #expect(await browser.close())
}

/// DF-970: a document fills the first free ComponentLink pair, else adds the next pair's two columns; clear leaves the later pairs in place;
/// a found part's datasheet the record has nowhere is suggested, and adding it fills Datasheet when empty, else a pair "<Provider> datasheet".
@MainActor @Test func documentOperationsFillFreePairsAndSuggestSupplierDatasheets() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url, clients: [.digikey: StubClient(provider: .digikey, parts: ["DUP": digikeyPart]), .mouser: StubClient(provider: .mouser, parts: ["DUP": mouserPart])])
    _ = try await #require(browser.session).apply([.addColumn(schema: "dbo", table: "Parts", name: "Datasheet")])
    try await detailWait { browser.table?.columns.last?.name == "Datasheet" }
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 && detail.end == .finished }
    func documents() -> [ComponentSheet.Document.Kind] { detail.sheet?.documents.map(\.kind) ?? [] }
    #expect(documents() == [.datasheet, .suggested(.digikey), .suggested(.mouser)])
    #expect(await detail.addSuggested(url: "https://dk.example/ds.pdf", provider: .digikey))
    #expect(cell(detail, "Datasheet") == .text("https://dk.example/ds.pdf") && documents() == [.datasheet, .suggested(.mouser)])
    #expect(await detail.addSuggested(url: "https://mo.example/ds.pdf", provider: .mouser))
    #expect(detail.rows[0].columns.suffix(2).map(\.name) == ["ComponentLink1Description", "ComponentLink1URL"] && documents() == [.datasheet, .link("1")])
    #expect(detail.sheet?.documents.last?.description == "Mouser datasheet")
    #expect(await detail.addDocument(description: "App note", url: "https://example.com/an.pdf"))
    #expect(documents() == [.datasheet, .link("1"), .link("2")])
    #expect(await detail.clearDocument("1"))
    #expect(detail.sheet?.documents[1].url == nil && detail.sheet?.documents[2].description == "App note")
    let width = detail.rows[0].columns.count
    #expect(await detail.addDocument(description: "Errata", url: "https://example.com/errata.pdf"))
    #expect(detail.rows[0].columns.count == width && detail.sheet?.documents[1].description == "Errata")
    // setDocument rewrites description and/or URL of pair n as one edit (one history step); nil keeps the cell.
    let undo = browser.editState?.undoCount ?? 0
    #expect(await detail.setDocument("2", description: "Datasheet", url: "https://example.com/an-v2.pdf"))
    #expect(detail.sheet?.documents[2].description == "Datasheet" && detail.sheet?.documents[2].url == "https://example.com/an-v2.pdf" && browser.editState?.undoCount == undo + 1)
    #expect(await detail.setDocument("2", description: "Notes"))
    #expect(detail.sheet?.documents[2].description == "Notes" && detail.sheet?.documents[2].url == "https://example.com/an-v2.pdf")
    #expect(!(await detail.setDocument("2", description: "Notes")))
    #expect(!(await detail.setDocument("9", url: "x")))
    // The Add form's Datasheet kind: the Datasheet column when empty, else a pair described "Datasheet".
    #expect(await detail.setValue(nil, column: "Datasheet"))
    #expect(await detail.addDocument(kind: .datasheet, other: "", url: "https://example.com/ds.pdf"))
    #expect(cell(detail, "Datasheet") == .text("https://example.com/ds.pdf"))
    #expect(await detail.addDocument(kind: .supplierPage, other: "", url: "https://example.com/s"))
    #expect(detail.sheet?.documents.contains { $0.description == "Supplier page" } == true)
    #expect(await browser.close())
}

/// sqlform: Clear on the Thumbnail control writes NULL, or '' in a NOT NULL column (the backend refuses NULL there).
@MainActor @Test func clearingTheThumbnailWritesEmptyTextInANotNullColumn() async throws {
    for notNull in [true, false] {
        let url = try CatalogFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // The fixture's metadata lists the columns, and a catalog table may not use DEFAULT: rebuild the table with Thumbnail.
        let names = ["MPN", "Value", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate", "Stock", "Unmapped"].map { "\"\($0)\"" }
        let definitions = names.map { $0 == "\"Stock\"" ? "\($0) INTEGER" : "\($0) TEXT" }.joined(separator: ",")
        try CatalogFixture.execute(url, sql: """
            CREATE TABLE Parts2(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT,\(definitions),Thumbnail TEXT\(notNull ? " NOT NULL" : "")) STRICT;
            INSERT INTO Parts2 SELECT *, '' FROM Parts; DROP TABLE Parts; ALTER TABLE Parts2 RENAME TO Parts;
            UPDATE __swiftium_metadata SET value = json_insert(value, '$[0].columns[#]', json('{"name":"Thumbnail","ordinal":11,"type":"varchar","max_length":255,"nullable":\(!notNull),"collation":"SQL_Latin1_General_CP1_CI_AI","codepage":1252}')) WHERE key = 'tables';
            """)
        let browser = try await browser(url)
        browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
        let detail = try #require(browser.component)
        try await detailWait { detail.rows.count == 1 }
        #expect(await detail.setThumbnail("file:///tmp/a.png"))
        #expect(cell(detail, "Thumbnail") == .text("file:///tmp/a.png"))
        #expect(await detail.setThumbnail(nil))
        #expect(cell(detail, "Thumbnail") == (notNull ? .text("") : .null) && detail.thumbnail == nil && detail.operationError == nil)
        #expect(await browser.close())
    }
}

/// Q1: Apply writes the ticked values as one transaction, drops the proposals and re-reads; a record changed under the page refuses it whole,
/// re-reads, says why and keeps the proposals.
@MainActor @Test func applySupplierValuesCommitsAndReReads() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url, clients: [.mouser: StubClient(provider: .mouser, parts: ["DUP": mouserPart])])
    let keys = try #require(browser.page?.rows).map(\.record.key)
    browser.openComponent(keys: [keys[0]], enhance: true)
    var detail = try #require(browser.component)
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    // Unmapped, Tolerance is an attribute with a New column name.
    #expect(detail.sheet?.attributes.first { $0.id == tolerance }?.newColumn == "Tolerance")
    detail.overrides = [tolerance: "Unmapped"]; detail.fetch()
    try await detailWait { detail.end == .finished && detail.enrichment?.rows.contains { $0.id == tolerance && $0.column == "Unmapped" } == true }
    #expect(detail.footer.values == 1 && detail.sheet?.columns.first { $0.name == "Unmapped" }?.proposal?.state == .new)
    await detail.apply()
    #expect(detail.enrichment == nil && detail.operationError == nil && cell(detail, "Unmapped") == .text("1%"))

    // Conflict: row 11 holds 001 (a difference, ticked); the record changes before Apply.
    browser.openComponent(keys: [keys[1]], enhance: true)
    detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 1 && detail.end == .finished }
    detail.overrides = [tolerance: "Unmapped"]; detail.fetch()
    try await detailWait { detail.end == .finished && detail.enrichment?.rows.contains { $0.id == tolerance && $0.state == .different } == true }
    detail.setTicked(true, for: tolerance)
    let row = detail.rows[0], value = try #require(row.columns.firstIndex { $0.name == "Value" })
    var changed = row.record.cells; changed[value] = .text("changed")
    _ = try await #require(browser.session).apply([.edit(key: row.record.key, prior: row.record.cells, cells: changed)])
    await detail.apply()
    #expect(detail.operationError?.hasPrefix("Nothing was applied") == true && detail.enrichment != nil)
    #expect(cell(detail, "Value") == .text("changed") && cell(detail, "Unmapped") == .text("001"))
    #expect(await browser.close())
}

/// Q8 streamed: the page is usable before the answers; a part arriving later keeps a tick and a Store in choice made on the first; Stop keeps
/// what arrived (the request in flight goes back to not asked).
@MainActor @Test func streamedFetchKeepsChoicesAndStopKeepsWhatArrived() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let gate = Gate()
    let browser = try await browser(url, clients: [.digikey: StubClient(provider: .digikey, parts: ["DUP": digikeyPart]),
                                                   .mouser: StubClient(provider: .mouser, parts: ["DUP": mouserPart], gate: gate)])
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.suppliers.count == 2 && detail.suppliers[0].state == .foundByMPN && detail.suppliers[1].state == .asked }
    #expect(detail.isFetching && detail.enrichment?.parts == [digikeyPart])
    detail.stop()
    try await detailWait { !detail.isFetching }
    #expect(detail.end == .cancelled && detail.suppliers.map(\.state) == [.foundByMPN, .notAsked] && detail.enrichment?.parts == [digikeyPart])

    detail.overrides = [tolerance: "Unmapped"]; detail.fetch()
    try await detailWait { detail.suppliers.count == 2 && detail.suppliers[1].state == .asked && detail.enrichment != nil }
    detail.setTicked(false, for: tolerance); detail.setColumn("Value", for: power)
    await gate.open()
    try await detailWait { detail.end == .finished }
    let rows = try #require(detail.enrichment?.rows)
    #expect(detail.enrichment?.parts == [digikeyPart, mouserPart] && detail.sheet?.sources == ["DigiKey", "Mouser"])
    #expect(rows.first { $0.id == tolerance }?.ticked == false && rows.first { $0.id == tolerance }?.values == ["1%", "1%"])
    #expect(rows.first { $0.id == power }?.column == "Value")
    #expect(await browser.close())
}

/// Opening 6a on a fresh session costs two backend statements before any supplier request (the table's stamp, then its rows read
/// whole once; plan acceptance was one before the table snapshots), on the `catalog-component-open` entry of `tools/perf-baseline.json`.
@MainActor @Suite struct ComponentDetailWorkCountTests {
    @Test func openingReadsTwoStatements() async throws {
        let url = try CatalogFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let stub = try StubCatalogBackend(url: url), (catalog, counts) = try await stub.definition()
        let session = CatalogSession(url: url, backend: stub, catalog: catalog, counts: counts,
                                     status: .connected(host: "h", database: "parts", time: Date(), tables: 1, rows: 3, encrypted: false), options: .init())
        let key = CatalogRecordKey(catalog: catalog.catalogID, schema: "dbo", table: "Parts", row: 7)
        let detail = ComponentDetail(keys: [key], session: session, resolver: nil, overrides: [:], store: InMemorySupplierCredentialStore())
        let before = stub.statementCount, start = ContinuousClock.now
        await detail.reRead()
        let elapsed = ContinuousClock.now - start
        #expect(detail.rows.map(\.record.key) == [key] && detail.identity?.key == "DUP")
        PerfBaseline.check("catalog-component-open", .interactive, elapsed, ["catalog.statements": stub.statementCount - before])
        detail.close()
    }
}

/// A link change fetches the suppliers again; the ticks made before it survive until Apply or Cancel.
@MainActor @Test func linkChangeKeepsTheStagedChoices() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url, clients: [.digikey: StubClient(provider: .digikey, parts: ["DUP": digikeyPart]),
                                                   .mouser: StubClient(provider: .mouser, parts: ["DUP": mouserPart])])
    browser.openComponent(keys: [try #require(browser.page?.rows.first).record.key], enhance: true)
    let detail = try #require(browser.component)
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    detail.setTicked(false, for: tolerance)
    #expect(detail.enrichment?.rows.first { $0.id == tolerance }?.ticked == false)
    #expect(await detail.addLink(supplier: "Mouser", number: "603-A"))
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    #expect(detail.enrichment?.rows.first { $0.id == tolerance }?.ticked == false)
    // A pick names its provider, not an index: moving the link reorders the parts.
    #expect(await detail.addLink(supplier: "LCSC", number: "C1"))
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    detail.pick(try #require(detail.enrichment?.parts.firstIndex { $0.provider == .mouser }), for: tolerance)
    #expect(await detail.moveLink(from: 1, to: 0))
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    let pick = try #require(detail.enrichment?.picks[tolerance])
    #expect(detail.enrichment?.parts[pick].provider == .mouser)
    #expect(await browser.close())
}

private let vcca = SupplierField.parameterKey("Voltage - VCCA"), vccaMin = SupplierField.parameterKey("Voltage - VCCA", .min), vccaMax = SupplierField.parameterKey("Voltage - VCCA", .max)
private let rangePart = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "DUP", description: "XCVR", supplierPartNumber: "296-1-ND",
                                     parameters: ["Voltage - VCCA": "1.65V ~ 3.6V"])
/// 6a over fixture record 7 with `columns` added, answered by DigiKey with `rangePart`, under `convention`.
@MainActor private func rangeDetail(_ columns: [String], convention: NamingConvention, overrides: [String: String] = [:]) async throws -> (browser: CatalogViewModel, detail: ComponentDetail) {
    let browser = try await browser(try CatalogFixture.make())
    let session = try #require(browser.session)
    if !columns.isEmpty { _ = try await session.apply(columns.map { .addColumn(schema: "dbo", table: "Parts", name: $0) }) }
    let store = InMemorySupplierCredentialStore()
    try store.save(.digikey(clientID: "id", clientSecret: "secret"))
    let detail = ComponentDetail(keys: [try #require(browser.page?.rows.first).record.key], session: session, resolver: nil, overrides: overrides, convention: convention,
                                 store: store, makeClient: { _ in StubClient(provider: .digikey, parts: ["DUP": rangePart]) }, owner: browser)
    await detail.reRead()
    detail.enhance()
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    return (browser, detail)
}

/// Design 2.2 (item 6): a range split into (min) and (max) columns does not list its whole row as an attribute with no column; nor do the MPN and the link pair.
@MainActor @Test func attributesSkipASplitRangeAndTheLinkFields() async throws {
    let (browser, detail) = try await rangeDetail(["Voltage VCCA, V (min)", "Voltage VCCA, V (max)"], convention: .swiftium)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let rows = try #require(detail.enrichment?.rows)
    #expect(rows.first { $0.id == vccaMin }?.column == "Voltage VCCA, V (min)" && rows.first { $0.id == vccaMax }?.column == "Voltage VCCA, V (max)")
    #expect(rows.contains { $0.id == vcca && $0.column == nil } && rows.contains { $0.id == SupplierField.supplierPartNumber.rawValue })
    let attributes = Set(try #require(detail.sheet).attributes.map(\.id))
    #expect(attributes.isDisjoint(with: [vcca, "manufacturerPartNumber", "supplierName", "supplierPartNumber"]) && attributes.contains("manufacturer"))
    #expect(await browser.close())
}

/// DF-967: Store in > Split into 2 new columns: the (min) and (max) rows get the convention's names, Apply adds both columns and writes both bounds.
@MainActor @Test func splitRangeIntoNewColumnsAddsBothOnApply() async throws {
    let (browser, detail) = try await rangeDetail([], convention: .swiftium)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let whole = try #require(detail.sheet?.attributes.first { $0.id == vcca })
    #expect(whole.isRange && whole.splitColumns?.min == "Voltage VCCA, V (min)" && whole.splitColumns?.max == "Voltage VCCA, V (max)")
    #expect(detail.sheet?.attributes.first { $0.id == "manufacturer" }?.isRange == false)
    #expect(detail.splitRange(vcca))
    let attributes = try #require(detail.sheet?.attributes)
    #expect(!attributes.contains { $0.id == vcca })
    #expect(attributes.first { $0.id == vccaMin }?.newColumn == "Voltage VCCA, V (min)" && attributes.first { $0.id == vccaMax }?.newColumn == "Voltage VCCA, V (max)")
    #expect(detail.enrichment?.rows.filter(\.writes).map(\.id).sorted() == [vccaMax, vccaMin])
    await detail.apply()
    #expect(detail.operationError == nil && detail.enrichment == nil)
    #expect(cell(detail, "Voltage VCCA, V (min)") == .text("1.65") && cell(detail, "Voltage VCCA, V (max)") == .text("3.6"))
    #expect(browser.supplierFields[vccaMin] == "Voltage VCCA, V (min)" && browser.supplierFields[vccaMax] == "Voltage VCCA, V (max)" && browser.supplierFields[vcca] == nil)
    #expect(await browser.close())
}

/// DF-967 into existing columns (None convention), and design 2.4: a found supplier part number never becomes a link on Apply.
@MainActor @Test func splitRangeIntoExistingColumnsAndApplyAddsNoLink() async throws {
    let (browser, detail) = try await rangeDetail(["Low", "High", "Supplier 1", "Supplier Part Number 1"], convention: .none,
                                                  overrides: ["supplierPartNumber": "Supplier Part Number 1", "supplierName": "Supplier 1"])
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    let whole = try #require(detail.sheet?.attributes.first { $0.id == vcca })
    #expect(whole.splitColumns?.min == "Voltage - VCCA (min)" && whole.splitColumns?.max == "Voltage - VCCA (max)")
    let link = try #require(detail.enrichment?.rows.first { $0.id == SupplierField.supplierPartNumber.rawValue })
    #expect(link.column == "Supplier Part Number 1" && link.state == .new && !link.ticked)
    detail.setTicked(true, for: link.id)
    #expect(detail.enrichment?.rows.first { $0.id == link.id }?.ticked == false)
    #expect(detail.splitRange(vcca, into: (min: "Low", max: "High")))
    #expect(detail.sheet?.attributes.contains { [vcca, vccaMin, vccaMax].contains($0.id) } == false)
    #expect(detail.footer.values == 2)
    await detail.apply()
    #expect(detail.operationError == nil && cell(detail, "Low") == .text("1.65V") && cell(detail, "High") == .text("3.6V"))
    #expect([CatalogCell.null, .text("")].contains(cell(detail, "Supplier Part Number 1") ?? .null) && [CatalogCell.null, .text("")].contains(cell(detail, "Supplier 1") ?? .null))
    #expect(await browser.close())
}

/// Design 2.4: a part number the draft already holds (.same) with an empty Supplier cell must not write that Supplier cell on Apply, nor count in the footer.
@MainActor @Test func applyNeverWritesAHiddenPairColumn() async throws {
    let (browser, detail) = try await rangeDetail(["Low", "High", "Supplier 1", "Supplier Part Number 1"], convention: .none,
                                                  overrides: ["supplierPartNumber": "Supplier Part Number 1", "supplierName": "Supplier 1"])
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    #expect(await detail.setValue("296-1-ND", column: "Supplier Part Number 1"))
    try await detailWait { detail.enrichment?.rows.first { $0.id == SupplierField.supplierPartNumber.rawValue }?.state == .same }
    let name = try #require(detail.enrichment?.rows.first { $0.id == SupplierField.supplierName.rawValue })
    #expect(name.state == .new && !name.ticked)
    #expect(detail.splitRange(vcca, into: (min: "Low", max: "High")))
    #expect(detail.footer.values == 2)
    await detail.apply()
    #expect(detail.operationError == nil && cell(detail, "Low") == .text("1.65V"))
    #expect([CatalogCell.null, .text("")].contains(cell(detail, "Supplier 1") ?? .null))
    #expect(await browser.close())
}

/// A split of one side into an existing column keeps the other side's row through a rebuild (a later supplier answer).
@MainActor @Test func splitRangeOneSideKeepsTheOtherRowOnRebuild() async throws {
    let (browser, detail) = try await rangeDetail(["Low"], convention: .none)
    defer { try? FileManager.default.removeItem(at: browser.url.deletingLastPathComponent()) }
    #expect(detail.splitRange(vcca, into: (min: "Low", max: nil)))
    #expect(detail.enrichment?.rows.contains { $0.id == vccaMax } == true)
    detail.fetch(keepChoices: true)
    try await detailWait { detail.end == .finished && detail.enrichment != nil }
    #expect(detail.enrichment?.rows.first { $0.id == vccaMin }?.column == "Low" && detail.enrichment?.rows.contains { $0.id == vccaMax } == true)
    #expect(await browser.close())
}

/// The explorer's listing: libraries of the kind and IntLibs in tree order, History/.git and other files skipped; the folders with their parents;
/// a stored path keeps the slot's backslashes.
@Test func libraryBrowserListsFoldersFilesInTreeOrder() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "browser-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for path in ["Symbols/Passive/R.SchLib", "Symbols/IC/IC_OSC.SchLib", "Symbols/IC/a.SchLib", "All.IntLib", "Footprints/QFN.PcbLib", "History/old.SchLib", ".git/x.SchLib", "notes.txt"] {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }
    let symbols = ComponentLibraryBrowser.files(under: root, kind: .symbol)
    #expect(symbols == ["All.IntLib", "Symbols/IC/a.SchLib", "Symbols/IC/IC_OSC.SchLib", "Symbols/Passive/R.SchLib"])
    #expect(ComponentLibraryBrowser.folders(symbols) == ["", "Symbols", "Symbols/IC", "Symbols/Passive"])
    #expect(ComponentLibraryBrowser.files(symbols, in: "Symbols/IC") == ["Symbols/IC/a.SchLib", "Symbols/IC/IC_OSC.SchLib"])
    #expect(ComponentLibraryBrowser.files(under: root, kind: .footprint) == ["All.IntLib", "Footprints/QFN.PcbLib"])
    #expect(ComponentLibraryBrowser.storedPath("Symbols/IC/a.SchLib", like: "Symbols\\IC\\") == "Symbols\\IC\\a.SchLib")
    #expect(ComponentLibraryBrowser.storedPath("Symbols/IC/a.SchLib", like: nil) == "Symbols/IC/a.SchLib")
}

/// sqlform: the record editor's form is the page's views over a draft-backed detail. Each edit lands in the draft and runs no statement; a free
/// Supplier or ComponentLink pair takes a link or a document; a step needing new columns is refused with its reason; an association writes item
/// and path; a change of the draft itself (a Describe it chip, a pick) shows in `sheet` at once; Create commits one add with those cells.
@MainActor @Test func draftBackedDetailWritesTheDraftAndCreateCommitsOneAdd() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url), session = try #require(browser.session)
    for name in ["Supplier 1", "Supplier Part Number 1", "ComponentLink1Description", "ComponentLink1URL"] {
        _ = try await session.apply([.addColumn(schema: "dbo", table: "Parts", name: name)])
    }
    try await detailWait { browser.table?.columns.last?.name == "ComponentLink1URL" && !browser.isSearching }
    let undo = browser.editState?.undoCount ?? 0
    browser.beginDraft(adding: true)
    let draft = try #require(browser.draft), detail = try #require(browser.draftDetail)
    try await detailWait { detail.sheet != nil }
    #expect(detail.isDraft && detail.draft === draft && detail.enrichment == nil)
    #expect(await detail.setValue("NEW-9", column: "MPN"))
    #expect(draft.text[0] == "NEW-9" && !draft.nulls[0] && detail.identity?.key == "NEW-9")
    #expect(await detail.setValue("1k", column: "Value"))
    #expect(await detail.setValue(nil, column: "Value"))
    #expect(draft.nulls[1] && cell(detail, "Value") == .null)
    // A nullable int column emptied is NULL (a NOT NULL one refuses, `write`); the form keeps its rows.
    let stock = try #require(draft.table.columns.firstIndex { $0.name == "Stock" })
    #expect(await detail.setValue("5", column: "Stock"))
    #expect(await detail.setValue(nil, column: "Stock") && draft.nulls[stock])
    #expect(await detail.addLink(supplier: "Mouser", number: "603-A"))
    #expect(detail.sheet?.links.map { [$0.supplier, $0.number] } == [["Mouser", "603-A"]])
    #expect(await detail.addDocument(description: "App note", url: "https://example.com/an.pdf"))
    #expect(cell(detail, "ComponentLink1URL") == .text("https://example.com/an.pdf"))
    #expect(await detail.setDocument("1", description: "Datasheet", url: "https://example.com/v2.pdf"))
    #expect(cell(detail, "ComponentLink1Description") == .text("Datasheet") && cell(detail, "ComponentLink1URL") == .text("https://example.com/v2.pdf") && browser.editState?.undoCount == undo)
    #expect(await detail.setDocument("1", description: "App note", url: "https://example.com/an.pdf"))
    // No free pair left: the step would add columns, so it is refused with its reason and changes nothing.
    #expect(!(await detail.addLink(supplier: "LCSC", number: "C1")))
    #expect(detail.operationError == "New columns are added on the record's page after Create." && detail.sheet?.links.count == 1 && draft.table.columns.count == 14)
    #expect(await detail.setAssociation(kind: .symbol, index: 0, path: "part.SchLib", item: "S"))
    #expect(cell(detail, "Symbol") == .text("S") && cell(detail, "SymbolPath") == .text("part.SchLib") && detail.operationError == nil)
    draft.text[1] = "10k"; draft.nulls[1] = false
    #expect(detail.sheet?.columns.first { $0.name == "Value" }?.value == .text("10k"))
    #expect(browser.editState?.undoCount == undo)
    await browser.applyDraft()
    #expect(browser.draft == nil && browser.draftDetail == nil)
    try await detailWait { browser.editState?.undoCount == undo + 1 && browser.page?.total == 4 }
    let added = try #require(browser.page?.rows.first { $0.record.cells[0] == .text("NEW-9") })
    #expect(added.record.cells[1] == .text("10k") && added.record.cells[3] == .text("S") && added.record.cells.suffix(4) == [.text("Mouser"), .text("603-A"), .text("App note"), .text("https://example.com/an.pdf")])
    #expect(await browser.close())
}

/// sqlform: the record editor's "Create anyway" reads the draft detail's footprint slot: a duplicate of a failing record is an error until a pick
/// of a passing footprint lands in the draft.
@MainActor @Test func draftDetailFootprintIssueFollowsTheDraftsFootprint() async throws {
    let (browser, root, keys) = try await checkedBrowser()
    defer { try? FileManager.default.removeItem(at: root) }
    browser.selection = keys["ERR"]
    try await detailWait { browser.selected != nil }
    browser.beginDraft(duplicate: true)
    let detail = try #require(browser.draftDetail)
    try await detailWait { detail.footprintIssue?.status == .error }
    #expect(detail.footprintIssue?.kind == .footprint && detail.footprintIssue?.line != nil)
    #expect(await detail.setAssociation(kind: .footprint, index: 1, path: "part.PcbLib", item: "FP4"))
    try await detailWait { detail.slots.contains { $0.kind == .footprint && $0.item == "FP4" && $0.status == .ok } }
    #expect(detail.footprintIssue == nil)
    browser.cancelDraft()
    #expect(browser.draftDetail == nil && browser.editState?.undoCount == 0)
    #expect(await browser.close())
}

/// Typed document links: a description equal to a label (trimmed, case-insensitive) is that kind; anything else, empty too, is Other with its text.
@Test func documentKindReadsLabelsAndFallsBackToOther() {
    #expect(DocumentKind.read(" datasheet ") == (.datasheet, "") && DocumentKind.read("PRODUCT PAGE") == (.productPage, ""))
    #expect(DocumentKind.read("Manufacturer page") == (.manufacturerPage, "") && DocumentKind.read("supplier page") == (.supplierPage, ""))
    #expect(DocumentKind.read("App note") == (.other, "App note") && DocumentKind.read("") == (.other, "") && DocumentKind.read(nil) == (.other, ""))
    #expect(DocumentKind.read("Other") == (.other, "Other"))
    #expect(DocumentKind.supplierPage.description(other: "x") == "Supplier page" && DocumentKind.other.description(other: " App note ") == "App note")
}

/// P4 (owner 2026-11-22): the first empty footprint slot is offered (Change... picks one) to a draft and to a saved record without a real footprint,
/// not to a saved record that has one.
@MainActor @Test func emptyFootprintSlotIsOfferedToADraftOrARecordWithoutOne() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try CatalogFixture.execute(url, sql: """
    DELETE FROM Parts;
    INSERT INTO Parts VALUES
      (1,'WITH','','part.SchLib','S','part.PcbLib','FP3','','',0,''),
      (2,'NONE','','part.SchLib','S','','','','',0,'');
    """)
    let browser = try await browser(url, rows: 2)
    let keys = Dictionary(uniqueKeysWithValues: try #require(browser.page?.rows).map { (CatalogViewModel.recordKey($0), $0.record.key) })
    func footprints(_ detail: ComponentDetail) -> [String] { detail.slots.filter { $0.kind == .footprint }.map { "\($0.index):\($0.item ?? "")" } }
    browser.selection = keys["WITH"]
    try await detailWait { browser.selected != nil }
    browser.beginDraft(duplicate: true)
    let draft = try #require(browser.draftDetail)
    try await detailWait { !draft.rows.isEmpty }
    #expect(footprints(draft) == ["1:FP3", "2:"])
    browser.cancelDraft()
    for (key, expected) in [("WITH", ["1:FP3"]), ("NONE", ["1:"])] {
        browser.openComponent(keys: [try #require(keys[key])], enhance: false)
        let detail = try #require(browser.component)
        try await detailWait { detail.rows.first?.record.key == keys[key] }
        #expect(footprints(detail) == expected)
    }
    #expect(await browser.close())
}

/// t21 E: Edit on several records opens 6a in multi mode: a column whose values differ is Multiple; one override writes every record in one apply
/// (one undo step); symbol, links and documents are set for all / removed from all; Enhance hands the same keys to 6b's review run; Back selects them.
@MainActor @Test func multiEditShowsMultipleAndWritesEveryRecordInOneStep() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url)
    let keys = try #require(browser.page?.rows).map(\.record.key)
    browser.openComponents(Set(keys))
    let detail = try #require(browser.component)
    #expect(browser.componentBatch == nil && detail.isMulti && detail.keys == keys)
    try await detailWait { detail.rows.count == 3 }
    func column(_ name: String) -> ComponentSheet.Column? { detail.sheet?.columns.first { $0.name == name } }
    func values(_ name: String) -> [CatalogCell] { detail.rows.map { row in row.record.cells[row.columns.firstIndex { $0.name == name }!] } }
    #expect(detail.identity?.key == "3 components" && column("Value")?.isMultiple == true && column("Stock")?.isMultiple == true)
    #expect(detail.slots.first?.isMultiple == true)  // S, S, missing
    // One override: every record, one transaction, one undo step. The key column stays per record.
    let undo = try #require(browser.editState).undoCount
    #expect(await detail.setValue("10k", column: "Value"))
    #expect(values("Value") == Array(repeating: .text("10k"), count: 3) && column("Value")?.isMultiple == false && detail.operationError == nil)
    try await detailWait { browser.editState?.undoCount == undo + 1 }
    #expect(!(await detail.setValue("X", column: "MPN")) && detail.operationError?.contains("own key") == true)
    #expect(await detail.setAssociation(kind: .symbol, index: 0, path: "x.SchLib", item: "X"))
    #expect(detail.slots.first?.isMultiple == false && detail.rows.allSatisfy { $0.references.first?.item == "X" })
    // Links and documents: added to every record (the pair columns first, then one apply), removed from every record holding them.
    #expect(await detail.addLink(supplier: "Mouser", number: "603-A"))
    #expect(detail.sheet?.links.map { [$0.supplier, $0.number] } == [["Mouser", "603-A"]] && detail.sheet?.links.first?.isMultiple == false)
    #expect(await detail.removeLink(at: 0))
    #expect(detail.sheet?.links.isEmpty == true)
    #expect(await detail.addDocument(description: "App note", url: "https://example.com/an.pdf"))
    let shared = try #require(detail.sheet?.documents.first { $0.kind == .shared(0) })
    #expect(shared.url == "https://example.com/an.pdf" && !shared.isMultiple)
    #expect(await detail.removeDocument(shared))
    #expect(detail.sheet?.documents.contains { $0.url != nil } == false)
    // Enhance: 6b takes the same keys for the per-record lookups and its one-apply Update.
    detail.enhance()  // sends typed text first (async)
    try await detailWait { browser.componentBatch != nil }
    #expect(browser.component == nil && browser.componentBatch?.keys == keys)
    browser.openComponents(Set(keys))
    browser.closeComponent()
    #expect(browser.selectedKeys == Set(keys) && browser.visiblePage == .records)
    #expect(await browser.close())
}

/// t21 E: a record changed by another writer since the multi-mode page read it is skipped and named, never overwritten; the others are written in one apply.
@MainActor @Test func multiEditSkipsARecordChangedMeanwhile() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url), session = try #require(browser.session)
    let rows = try #require(browser.page?.rows), index = try #require(rows[1].columns.firstIndex { $0.name == "Value" })
    // A model-only page over the rows as shown (never started, so it does not read the other writer's change).
    let detail = ComponentDetail(keys: rows.map(\.record.key), rows: rows, session: session, resolver: nil, overrides: [:])
    let undo = try #require(browser.editState).undoCount
    var cells = rows[1].record.cells
    cells[index] = .text("Other")
    _ = try await session.apply([.edit(key: rows[1].record.key, prior: rows[1].record.cells, cells: cells)])
    #expect(await detail.setValue("22k", column: "Value"))
    #expect(detail.rows.map { $0.record.cells[index] } == [.text("22k"), .text("Other"), .text("22k")])
    #expect(detail.operationError?.hasPrefix("1 of 3 records changed") == true)
    try await detailWait { browser.editState?.undoCount == undo + 2 }  // the other writer's step, then one for the two records written
    #expect(await browser.close())
}

/// t21 E R2: a Multiple field is cleared for every record (empty writes NULL, one undo step); a record that needs new pair columns after another writer
/// took its last free pair is named as skipped, never dropped silently.
@MainActor @Test func multiEditClearsForAllAndNamesARecordThatNeedsNewColumns() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await browser(url), session = try #require(browser.session)
    browser.openComponents(Set(try #require(browser.page?.rows).map(\.record.key)))
    let detail = try #require(browser.component)
    try await detailWait { detail.rows.count == 3 }
    func values(_ name: String) -> [CatalogCell] { detail.rows.map { row in row.record.cells[row.columns.firstIndex { $0.name == name }!] } }
    #expect(await detail.setValue(nil, column: "Value"))
    #expect(values("Value") == Array(repeating: .null, count: 3) && detail.operationError == nil)
    // Pair columns exist and are free (add, then remove, a link).
    let added = await detail.addLink(supplier: "Mouser", number: "603-A"), removed = await detail.removeLink(at: 0)
    #expect(added && removed)
    let shown = detail.rows
    let model = ComponentDetail(keys: shown.map(\.record.key), rows: shown, session: session, resolver: nil, overrides: [:])
    // Another writer takes the last free pair of the second record.
    let fresh = try await session.inspect(shown.map(\.record.key), duplicateKeyCounts: [:])
    var cells = fresh[1].record.cells
    for (i, column) in fresh[1].columns.enumerated() where column.name.hasPrefix("Supplier") { cells[i] = .text("Other") }
    _ = try await session.apply([.edit(key: fresh[1].record.key, prior: fresh[1].record.cells, cells: cells)])
    #expect(await model.addLink(supplier: "Digi-Key", number: "X1"))
    #expect(model.operationError?.hasPrefix("1 of 3 records changed") == true)
    #expect(await browser.close())
}

@Suite struct FieldEditStateTests {
    @Test func programmaticChangesNeverCommit() {
        var field = FieldEditState()
        field.follow("")  // a field turned Multiple (value "") by undo or another writer
        #expect(!field.shouldCommit(value: "", multiple: true))
        field.typed("x"); field.follow("") // failed commit reset
        #expect(!field.shouldCommit(value: "", multiple: true))
    }
    @Test func userTypedThenClearedCommitsForAll() {
        var field = FieldEditState()
        field.follow("")
        field.typed("x"); field.typed("")
        #expect(field.shouldCommit(value: "", multiple: true))
        field.committed()
        #expect(!field.shouldCommit(value: "", multiple: true))
    }
    @Test func singleRecordUnchanged() {
        var field = FieldEditState()
        field.follow("a")
        #expect(!field.shouldCommit(value: "a", multiple: false))
        field.typed("b")
        #expect(field.shouldCommit(value: "a", multiple: false))
    }
}
