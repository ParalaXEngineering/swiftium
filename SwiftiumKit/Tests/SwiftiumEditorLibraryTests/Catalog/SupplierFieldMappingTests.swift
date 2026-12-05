import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

private let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES 10K", datasheetURL: "https://d",
                                rawLifecycle: "New Product", supplierPartNumber: "603-RC0603", productURL: "https://p")
private let noFields = Dictionary(uniqueKeysWithValues: SupplierField.allCases.map { ($0.rawValue, "") })
/// An existing record (a new one takes the key from the supplier, `catalogDraftPickFillsMpnKeyOfNewRecord`): "Part" is the key, "Qty" an int, "Ref" a library reference; the others are text, "Maker" mapped to the parameter "Fabricant".
@MainActor private func draft(_ names: [String], cells: [CatalogCell]? = nil, overrides: [String: String] = [:], extra: [CatalogDraftMapping] = []) -> CatalogDraft {
    let columns = (["Part", "Qty", "Ref"] + names).enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: $1 == "Qty" ? "int" : "nvarchar", max_length: 255, nullable: true, collation: nil, codepage: nil) }
    let mappings = [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true), CatalogDraftMapping(column: "Ref", parameter: "[Library Ref]", isKey: false)]
        + (names.contains("Maker") ? [CatalogDraftMapping(column: "Maker", parameter: "Fabricant", isKey: false)] : []) + extra
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let result = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .edit(CatalogRecordKey(catalog: base.catalogID, schema: "dbo", table: "Parts", row: 1)), cells: cells ?? columns.map { _ in .null }, mappings: mappings)
    result.supplierFields = overrides
    return result
}
@MainActor private func wait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}
@MainActor private func browser(_ url: URL, _ settings: LibrarySettingsModel) async throws -> CatalogViewModel {
    let result = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes(), settings: settings)
    await result.load(); try await wait { !result.isSearching && result.page != nil }
    return result
}

/// Near names are pre-filled as suggestions, each column once; the targets leave out the key, int and library reference columns and carry the Form's label.
@MainActor @Test func mappingStepPrefillsFromNameMatches() {
    let step = draft(["Mfr", "Maker", "Desc", "Digi-Key PN", "Product Link"]).mappingStep(for: part)
    #expect(step.targets.map(\.column) == ["Mfr", "Maker", "Desc", "Digi-Key PN", "Product Link"])
    #expect(step.targets.first { $0.column == "Maker" }?.title == "Fabricant")
    #expect(step.selections == [.manufacturer: "Mfr", .description: "Desc", .supplierPartNumber: "Digi-Key PN", .productURL: "Product Link"])
    #expect(step.proposed == ["manufacturer", "description", "supplierPartNumber", "productURL"])
    #expect(step.conflicts.isEmpty)
    #expect(step.rows.first { $0.field == .datasheet }?.value == "https://d")
    // Matched on the parameter label too.
    let labelled = SupplierFieldStep(table: draft(["C1"]).table, mappings: [CatalogDraftMapping(column: "C1", parameter: "Mfr", isKey: false)], overrides: [:])
    #expect(labelled.selections == [.manufacturer: "C1"])
}

/// The name rule (3.1): token sets, a trailing unit group dropped, synonyms folded; the unit group is what Q10 strips to a number.
@Test func nameRuleMatchesByTokens() {
    let t = SupplierFieldColumns.tokens
    #expect(t("_Operating_Temperature") == ["operating", "temp"] && t("Operating Temperature (°C)") == ["operating", "temp"] && t("Temp Min (°C)") == ["temp", "min"])
    #expect(t("Digi-Key") == t("DigiKey") && t("Minimum Operating Temperature") == ["min", "operating", "temp"] && t("[Description]") == ["description"])
    #expect(t("Supplier1") == ["supplier", "1"] && t("Mfr Name") == ["manufacturer", "name"] && t("Fabricant été") == ["fabricant", "ete"] && t("(°C)") == ["c"] && t("DatasheetURL") == ["datasheet", "url"])
    #expect(SupplierFieldColumns.unitGroup("Temp Min (°C)") != nil && SupplierFieldColumns.unitGroup("Voltage [V]") != nil && SupplierFieldColumns.unitGroup("Package (Case)") == nil)
    #expect(SupplierFieldColumns.unitGroup("Voltage (Max)") == nil && SupplierFieldColumns.unitGroup("(°C)") == nil && t("Voltage (Max)") == ["voltage", "max"])
    #expect(SupplierField.parameter("min:parameter:Operating Temperature")! == ("Operating Temperature", .min) && SupplierField.parameter("parameter:X")! == ("X", .whole) && SupplierField.parameter("manufacturer") == nil)
    #expect(SupplierField.title("max:parameter:Temp") == "Temp max" && SupplierField.title("parameter:Temp") == "Temp" && SupplierField.title("datasheet") == "Datasheet")
}

/// `_Datasheet` is suggested for the datasheet; a suggestion fills nothing until saved, the step's Save confirms what it shows, the panel's Apply only ticked
/// rows; Don't map on a suggestion saves "" and it never comes back.
@MainActor @Test func underscoreColumnsAreSuggestedAndSavedOnlyWhenConfirmed() {
    let d = draft(["_Datasheet", "_Manufacturer"])
    let step = d.mappingStep(for: part)
    #expect(step.selections[.datasheet] == "_Datasheet" && step.selections[.manufacturer] == "_Manufacturer" && step.proposed == ["datasheet", "manufacturer"])
    #expect(d.fill(from: part).isEmpty)
    #expect(step.overrides == ["datasheet": "_Datasheet", "manufacturer": "_Manufacturer"] && step.confirming([]).overrides.isEmpty)
    var e = d.enrichment(for: part)
    let datasheet = e.rows.first { $0.id == "datasheet" }
    #expect(datasheet?.suggested == true && datasheet?.ticked == false && datasheet?.state == .new && e.confirmedStep.changes.set.isEmpty)
    e.setTicked(true, for: "datasheet")
    #expect(e.confirmedStep.changes.set == ["datasheet": "_Datasheet"])
    e.setColumn(nil, for: "manufacturer")
    #expect(e.confirmedStep.changes.set == ["datasheet": "_Datasheet", "manufacturer": ""])
    d.supplierFields = ["manufacturer": ""]
    #expect(d.mappingStep(for: part).selections[.manufacturer] == nil && d.enrichment(for: part).rows.first { $0.id == "manufacturer" }?.state == .notMapped)
}

/// An obsolete MAX3221 as DigiKey sends it, with the operating temperature as one range.
private let digikeyIC = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "MAX3221IDB", description: "IC", supplierPartNumber: "296-1234-1-ND",
                                     parameters: ["Operating Temperature": "-40°C ~ 85°C (TA)", "Supply Voltage": "3.3 V", "Package / Case": "16-SSOP"])
/// The same part from Mouser: two attributes for the two bounds.
private let mouserIC = SupplierPart(provider: .mouser, manufacturer: "TI", manufacturerPartNumber: "MAX3221IDB", description: "IC", supplierPartNumber: "595-MAX3221IDB",
                                    parameters: ["Minimum Operating Temperature": "-40 °C", "Maximum Operating Temperature": "+85 °C"])

/// Min, number / Max, number take the side of a range, then its number; the key prefix round-trips and an old or unknown prefix is no parameter.
@Test func minNumberAndMaxNumberChainSideAndNumber() {
    for (text, low, high) in [("-40°C ~ 85°C", "-40", "85"), ("-40°C to 85°C", "-40", "85"), ("-40°C\u{2026}85°C", "-40", "85"), ("-40°C \u{2013} 85°C", "-40", "85"), ("-40°C ~ 85°C (TA)", "-40", "85")] {
        #expect(SupplierField.transformed(text, .minNumber) == low && SupplierField.transformed(text, .maxNumber) == high)
    }
    #expect(SupplierField.transformed("85°C", .minNumber) == nil && SupplierField.transformed("Up to 85°C", .maxNumber) == nil)
    let key = SupplierField.parameterKey("Operating Temperature", .minNumber)
    #expect(key == "minNumber:parameter:Operating Temperature" && SupplierField.parameter(key)! == ("Operating Temperature", .minNumber))
    #expect(SupplierField.parameter("maxNumber:parameter:T")! == ("T", .maxNumber) && SupplierField.parameter("min:parameter:T")! == ("T", .min) && SupplierField.parameter("futureKind:parameter:T") == nil)
    #expect(SupplierField.savedRows([key: "TempMin"]).first?.transform == "Min, number")
    #expect(SupplierField.value(for: key, in: digikeyIC, day: "", column: "TempMin")?.text == "-40")
}

/// 3.2: DigiKey's range is proposed as `min:` and `max:` of the one temperature parameter; the unit column gets the bare number (Q10), the others the text.
@MainActor @Test func digikeyRangeSplitsIntoMinAndMax() {
    let d = draft(["Temp Min (°C)", "_Temp_Max", "Operating Temp", "_Vcc"])
    let step = d.mappingStep(for: digikeyIC)
    let min = SupplierField.parameterKey("Operating Temperature", .min), max = SupplierField.parameterKey("Operating Temperature", .max), whole = SupplierField.parameterKey("Operating Temperature")
    #expect(step.parameterSelections == [min: "Temp Min (°C)", max: "_Temp_Max", whole: "Operating Temp"] && step.proposed.isSuperset(of: [min, max, whole]))
    #expect(step.parameterRows.first { $0.key == min }?.value == "-40°C" && step.parameterRows.first { $0.key == max }?.value == "85°C")
    #expect(step.parameterRows.map(\.key).prefix(3) == [whole, min, max])
    #expect(SupplierField.value(for: min, in: digikeyIC, day: "", column: "Temp Min (°C)")?.text == "-40" && SupplierField.value(for: max, in: digikeyIC, day: "", column: "_Temp_Max")?.text == "85°C")
    #expect(SupplierField.value(for: SupplierField.parameterKey("Supply Voltage", .number), in: digikeyIC, day: "")?.text == "3.3" && SupplierField.value(for: SupplierField.parameterKey("Package / Case", .min), in: digikeyIC, day: "")?.text == nil)
    #expect(SupplierField.transformed("-40 to 85°C", .max) == "85°C" && SupplierField.transformed("-55°C…125°C", .min) == "-55°C" && SupplierField.transformed("85°C", .min) == nil && SupplierField.transformed("abc", .number) == nil)
    #expect(SupplierField.transformed("-40°C\u{2013}85°C", .max) == "85°C" && SupplierField.transformed("-40°C \u{2013} 85°C", .min) == "-40°C")
    // Not a range without a digit on each side; a hyphen after a letter is no sign; Q10 reduces only a value that starts with a number not followed by a hyphen.
    #expect(SupplierField.transformed("Up to 85°C", .min) == nil && SupplierField.number(in: "TO-220") == "220" && SupplierField.number(in: "Vcc=3.3V") == "3.3")
    #expect(SupplierField.value(for: SupplierField.parameterKey("Package / Case"), in: digikeyIC, day: "", column: "Package (SMD)")?.text == "16-SSOP"
            && SupplierField.number(in: "100mA", leading: true) == "100" && SupplierField.number(in: "+85 °C", leading: true) == "85" && SupplierField.number(in: "SOT-23", leading: true) == nil)
    // Saved (the step's Save), plus the Number transform the user adds for `_Vcc`: fill writes all four.
    d.supplierFields = step.overrides.merging([SupplierField.parameterKey("Supply Voltage", .number): "_Vcc"]) { _, new in new }
    #expect(d.fill(from: digikeyIC) == Set(["Temp Min (°C)", "_Temp_Max", "Operating Temp", "_Vcc"].compactMap { d.column($0) }))
    #expect(d.text[d.column("Temp Min (°C)")!] == "-40" && d.text[d.column("_Temp_Max")!] == "85°C" && d.text[d.column("Operating Temp")!] == "-40°C ~ 85°C (TA)" && d.text[d.column("_Vcc")!] == "3.3")
}

/// Mouser's separate bounds map whole: by equal tokens, or into a short `Temp Min` column that names the same bound; two candidates for one column propose nothing.
@MainActor @Test func mouserSeparateBoundsMapWhole() {
    let minimum = SupplierField.parameterKey("Minimum Operating Temperature"), maximum = SupplierField.parameterKey("Maximum Operating Temperature")
    let long = draft(["Operating Temp Min", "Operating Temp Max"]).mappingStep(for: mouserIC)
    #expect(long.parameterSelections == [minimum: "Operating Temp Min", maximum: "Operating Temp Max"])
    let short = draft(["Temp Min (°C)", "_Temp_Max"]).mappingStep(for: mouserIC)
    #expect(short.parameterSelections == [minimum: "Temp Min (°C)", maximum: "_Temp_Max"])
    let d = draft(["Temp Min (°C)", "_Temp_Max"]); d.supplierFields = short.overrides
    d.fill(from: mouserIC)
    #expect(d.text[d.column("Temp Min (°C)")!] == "-40" && d.text[d.column("_Temp_Max")!] == "+85 °C")
    #expect(draft(["Temp"]).mappingStep(for: mouserIC).parameterSelections.isEmpty)
}

/// Q11: the model's proposals (`SupplierFieldStep.suggest`, by name) fill only open rows with free writable columns and are handled like the name rule's:
/// Suggested, Save or a tick confirms them, unticked ones are dropped, a cleared one is Don't map; a saved key, a refusal, a rule proposal, a taken, int or
/// unknown column, an unknown name and a follower without its suggested leader are left alone. The panel merges them the same way, unticked.
@MainActor @Test func modelProposalsFillOnlyOpenRowsAndAreConfirmedLikeTheRules() {
    let d = draft(["Maker", "Doc", "Note", "Pkg", "Supplier", "Stat"], overrides: ["datasheet": "", "productURL": "Note"])
    var step = d.mappingStep(for: digikeyIC)
    #expect(step.suggestionInput?.fields.map(\.name) == ["Manufacturer", "Description", "Lifecycle", "Supplier Part Number", "Supplier", "Operating Temperature", "Package / Case", "Supply Voltage"])
    #expect(step.suggestionInput?.fields.first?.sample == "TI" && step.suggestionInput?.columns == ["Maker", "Doc", "Note", "Pkg", "Supplier", "Stat"] && draft(["Note"]).mappingStep(for: nil).suggestionInput == nil)
    #expect(step.selections == [.manufacturer: "Maker", .productURL: "Note"] && step.proposed == ["manufacturer"])
    step.suggest(["Manufacturer": "Note", "Description": "Doc", "Datasheet": "Doc", "Product URL": "Stat", "Supplier": "Supplier", "Supply Voltage": "Stat",
                  "Package / Case": "Pkg", "Operating Temperature": "Qty", "Lifecycle": "Nope", "Nope": "Pkg"])
    let voltage = SupplierField.parameterKey("Supply Voltage"), package = SupplierField.parameterKey("Package / Case")
    #expect(step.selections == [.manufacturer: "Maker", .description: "Doc", .productURL: "Note"] && step.parameterSelections == [voltage: "Stat", package: "Pkg"])
    #expect(step.proposed == ["manufacturer", "description", voltage, package] && step.conflicts.isEmpty)
    #expect(step.overrides["description"] == "Doc" && step.overrides[package] == "Pkg" && step.confirming(["manufacturer"]).overrides["description"] == nil && step.confirming([package]).overrides[voltage] == nil)
    step.selections[.description] = nil
    #expect(step.overrides["description"] == "")
    var e = d.enrichment(for: digikeyIC)
    e.suggest(["Description": "Doc", "Supply Voltage": "Stat"])
    let description = e.rows.first { $0.id == "description" }
    #expect(description?.column == "Doc" && description?.suggested == true && description?.ticked == false && description?.state == .new && e.confirmedStep.changes.set.isEmpty)
    e.setTicked(true, for: "description")
    #expect(e.confirmedStep.changes.set == ["description": "Doc"] && e.rows.first { $0.id == voltage }?.ticked == false)
}

/// B620: a model answer that arrives after the user set Don't map (or cleared a suggested leader) neither refills the row nor suggests its follower alone.
@MainActor @Test func lateModelProposalDoesNotUndoTheUsersChoice() {
    let d = draft(["Maker", "Note", "Supplier"])
    var step = d.mappingStep(for: digikeyIC)
    #expect(step.selections[.manufacturer] == "Maker")
    step.selections[.manufacturer] = nil
    step.suggest(["Manufacturer": "Maker"])
    #expect(step.selections[.manufacturer] == nil && step.overrides["manufacturer"] == "")
    var e = d.enrichment(for: digikeyIC)
    e.setColumn(nil, for: "manufacturer")
    e.suggest(["Manufacturer": "Maker"])
    #expect(e.rows.first { $0.id == "manufacturer" }?.column == nil && e.confirmedStep.changes.set["manufacturer"] == .some(""))
    var leader = d.mappingStep(for: digikeyIC)
    leader.suggest(["Supplier Part Number": "Note"])
    #expect(leader.selections[.supplierPartNumber] == "Note")
    leader.selections[.supplierPartNumber] = nil
    leader.suggest(["Supplier": "Supplier"])
    #expect(leader.selections[.supplierName] == nil)
}

/// A rejected ("") key is never proposed again and a stale transform key is ignored (not written, not proposed, still listed to remap or clear).
@MainActor @Test func rejectedSuggestionStaysRejectedAndStaleTransformIsIgnored() {
    let whole = SupplierField.parameterKey("Operating Temperature"), min = SupplierField.parameterKey("Operating Temperature", .min)
    let d = draft(["Operating Temp", "Temp Min"], overrides: [whole: "", min: "Gone"])
    let step = d.mappingStep(for: digikeyIC)
    #expect(step.parameterSelections.isEmpty && step.proposed.isEmpty)
    #expect(step.parameterRows.map(\.key).prefix(2) == [whole, min] && step.overrides[min] == "Gone" && step.overrides[whole] == "")
    #expect(d.fill(from: digikeyIC).isEmpty)
}

/// Transform keys are ordinary keys for sharing; a row's transform moves its selection, a parameter added twice makes the split.
@MainActor @Test func sharingAndRowsCoverTransformKeys() {
    let min = SupplierField.parameterKey("Operating Temperature", .min), max = SupplierField.parameterKey("Operating Temperature", .max), number = SupplierField.parameterKey("Operating Temperature", .number)
    let d = draft(["Temp"], overrides: [min: "Temp", max: "Temp"])
    #expect(d.fill(from: digikeyIC).isEmpty && d.error != nil)
    var step = d.mappingStep(for: digikeyIC)
    #expect(step.conflicts == ["Temp"])
    step.setTransform(.number, forRow: max)
    #expect(step.parameterSelections[number] == "Temp" && step.parameterSelections[max] == nil && step.conflicts == ["Temp"])
    step.parameterSelections[number] = nil
    #expect(step.conflicts.isEmpty && step.overrides[max] == "" && step.overrides[number] == nil && step.overrides[min] == "Temp")

    let range = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "X", description: "", parameters: ["Range": "1 ~ 2"])
    var fresh = draft(["Temp Min", "Temp Max"]).mappingStep(for: range)
    #expect(fresh.parameterRows.map(\.key) == [SupplierField.parameterKey("Range")] && fresh.parameterSelections.isEmpty)
    fresh.addRow(for: "Range"); fresh.addRow(for: "Range")
    #expect(fresh.parameterRows.map(\.transform) == [.whole, .min, .max] && fresh.parameterRows[1].value == "1" && fresh.parameterRows[2].value == "2")
    fresh.parameterSelections[SupplierField.parameterKey("Range", .min)] = "Temp Min"; fresh.parameterSelections[SupplierField.parameterKey("Range", .max)] = "Temp Max"
    #expect(fresh.overrides == [SupplierField.parameterKey("Range", .min): "Temp Min", SupplierField.parameterKey("Range", .max): "Temp Max"] && fresh.conflicts.isEmpty)
    fresh.setTransform(.max, forRow: SupplierField.parameterKey("Range", .min))  // refused: that row exists
    #expect(fresh.parameterRows.map(\.transform) == [.whole, .min, .max] && fresh.canAddRow(for: "Range"))
    for _ in 0..<3 { fresh.addRow(for: "Range") }
    #expect(fresh.parameterRows.count == 6 && !fresh.canAddRow(for: "Range"))
}

/// A saved override beats the name match in fill, in `lookupColumn` and in the step's selection.
@MainActor @Test func overrideWinsOverTheNameMatch() {
    let d = draft(["Manufacturer", "Maker", "PN"], overrides: [SupplierField.manufacturer.rawValue: "Maker", SupplierField.manufacturerPartNumber.rawValue: "PN"])
    let changed = d.fill(from: part)
    #expect(d.text[d.column("Maker")!] == "Yageo" && d.nulls[d.column("Manufacturer")!] && d.text[d.column("PN")!] == "RC0603")
    #expect(changed == [d.column("Maker")!, d.column("PN")!] && d.error == nil)
    #expect(d.lookupColumn == d.column("PN"))
    #expect(d.mappingStep(for: nil).selections[.manufacturer] == "Maker")
}

/// The three new fields are written only when mapped; the key and int columns are never a valid override, so those stay untouched.
@MainActor @Test func newFieldsAreWrittenOnlyWhenMapped() {
    let unmapped = draft(["Supplier Part Number", "Product URL"])
    #expect(unmapped.fill(from: part).isEmpty)
    let mapped = draft(["SPN", "Link", "Raw"], overrides: ["supplierPartNumber": "SPN", "productURL": "Link", "rawLifecycle": "Raw"])
    #expect(mapped.fill(from: part).count == 3)
    #expect(mapped.text[mapped.column("SPN")!] == "603-RC0603" && mapped.text[mapped.column("Link")!] == "https://p" && mapped.text[mapped.column("Raw")!] == "New Product")
    let refused = draft(["SPN"], overrides: ["manufacturer": "Part", "description": "Qty", "datasheet": "Ref"])
    #expect(refused.fill(from: part).isEmpty && refused.nulls[0] && refused.nulls[1] && refused.nulls[2])
}

@MainActor @Test func staleOverrideIsIgnoredAndTheStepShowsAgain() {
    var overrides = noFields; overrides["manufacturer"] = "Gone"
    let stale = draft(["Note"], overrides: overrides)
    #expect(stale.fill(from: part).isEmpty)
    #expect(stale.mappingStep(for: part).selections[.manufacturer] == nil)
    overrides["manufacturer"] = "Part"
    overrides["manufacturer"] = "Gone"
    let named = draft(["Manufacturer"], overrides: overrides)
    #expect(named.fill(from: part) == [named.column("Manufacturer")!])
}

/// Don't map is saved only for a column the user cleared; it stops the step and the fill even with a same-name column. A row shown with no column and
/// left alone leaves no key (no implicit Don't map), so it stays undecided.
@MainActor @Test func dontMapIsRemembered() {
    let d = draft(["Manufacturer", "Note"], overrides: [:])
    var step = d.mappingStep(for: part)
    #expect(step.selections[.manufacturer] == "Manufacturer")
    step.selections[.manufacturer] = nil
    let saved = step.overrides
    #expect(saved == ["manufacturer": ""])
    d.supplierFields = saved
    #expect(d.fill(from: part).isEmpty && d.mappingStep(for: part).selections[.manufacturer] == nil)
    // Without a part the same: a column equal to the name match stores nothing, an untouched row nothing.
    var open = draft(["Manufacturer", "Note"]).mappingStep(for: nil)
    open.selections[.description] = "Note"
    #expect(open.overrides == ["description": "Note"] && open.changes.undecided.isEmpty)
    // Unknown keys (a later version's parameter names) survive.
    #expect(draft(["Note"], overrides: ["Tolerance": "Note"]).mappingStep(for: nil).overrides["Tolerance"] == "Note")
}

/// Sync writes where the override says, reads the MPN from the mapped column, and Don't map stops the write. No Don't map stops reading the MPN.
@MainActor @Test func syncUsesTheOverrides() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = try await browser(url, LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json")))
    let page = try #require(model.page), row = page.rows[0]
    #expect(SupplierSync.columns(row).writable.isEmpty && SupplierSync.mpn(row) == "DUP")
    let columns = SupplierSync.columns(row, ["manufacturer": "Unmapped"])
    #expect(columns.writable[.manufacturer] == row.columns.firstIndex { $0.name == "Unmapped" } && columns.shared.isEmpty)
    // The row's Value is the MPN once mapped; Don't map keeps the role's column for the lookup.
    #expect(SupplierSync.mpn(row, ["manufacturerPartNumber": "Value"]) == "Café" && SupplierSync.mpn(row, ["manufacturerPartNumber": ""]) == "DUP")
    #expect(SupplierSync.columns(row, ["manufacturer": "Unmapped", "description": "Unmapped"]).shared == ["Unmapped"])
    #expect(SupplierSync.columns(row, ["manufacturer": "Stock"]).writable.isEmpty && SupplierSync.columns(row, ["manufacturer": "MPN"]).writable.isEmpty)

    let proposal = SupplierSync.proposal(0, row, "DUP", [part], nil, SupplierSync.columns(row, ["manufacturer": "Unmapped", "supplierPartNumber": "Value"]).writable, "2026-11-08")
    #expect(proposal.status == .change && proposal.change(.manufacturer)?.column == "Unmapped" && proposal.change(.manufacturer)?.proposed == "Yageo")
    #expect(proposal.change(.supplierPartNumber)?.column == "Value" && proposal.change(.supplierPartNumber)?.proposed == "603-RC0603" && proposal.change(.description) == nil)

    let credentials = InMemorySupplierCredentialStore()
    let run = SupplierSync(rows: page.rows, base: page.snapshot, overrides: ["manufacturer": "Unmapped"], store: credentials)
    #expect(run.message == nil && SupplierSync(rows: page.rows, base: page.snapshot, store: credentials).message == SupplierSync.noWritableFields)
    #expect(await model.close())
}

/// Confirm fills the draft, reaches later drafts and syncs and survives a reopen for a registered library; an unregistered one keeps it for the session only.
@MainActor @Test func confirmSavesPerLibraryAndFills() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let config = url.deletingLastPathComponent().appending(path: "libraries.json")
    let settings = LibrarySettingsModel(url: config)

    let session = try await browser(url, settings)
    session.beginDraft(adding: true)
    var unregistered = try #require(session.draft).mappingStep(for: nil)
    unregistered.selections[.manufacturer] = "Unmapped"
    #expect(await session.confirmSupplierFields(unregistered))
    #expect(session.supplierFields["manufacturer"] == "Unmapped" && session.operationError == nil)
    #expect(await settings.supplierFields(for: url).isEmpty)
    session.cancelDraft()
    #expect(await session.close())

    _ = try await settings.configure(url)
    let model = try await browser(url, settings)
    #expect(model.supplierFields.isEmpty)
    model.beginDraft(adding: true)
    let d = try #require(model.draft)
    var step = d.mappingStep(for: part)
    step.selections[.manufacturer] = "Unmapped"
    #expect(await model.confirmSupplierFields(step, draft: d))
    #expect(d.text[d.column("Unmapped")!] == "Yageo" && d.suggested.contains(d.column("Unmapped")!))
    model.cancelDraft()
    model.beginDraft(adding: true)
    #expect(model.draft?.supplierFields["manufacturer"] == "Unmapped")
    model.cancelDraft()
    #expect(await model.close())

    let fresh = LibrarySettingsModel(url: config)
    let reopened = try await browser(url, fresh)
    #expect(reopened.supplierFields["manufacturer"] == "Unmapped")
    // Saved after the catalog opened (Settings > Libraries): the sync reads the mapping again before taking its targets, so the MPN column follows it.
    _ = try await fresh.mergeSupplierFields(["manufacturerPartNumber": "Unmapped", "manufacturer": "Value"], for: url)
    let rows = try #require(reopened.page).rows
    let byUnmapped = rows.filter { SupplierSync.mpn($0, ["manufacturerPartNumber": "Unmapped"]) != nil }.count, byMPN = rows.filter { SupplierSync.mpn($0) != nil }.count
    await reopened.beginSupplierSync()
    // One record with an MPN under the fresh mapping opens its own page (6a).
    #expect(byUnmapped == 1 && byMPN == 2 && reopened.component?.keys.count == byUnmapped && reopened.componentBatch == nil)
    #expect(reopened.supplierFields["manufacturerPartNumber"] == "Unmapped")
    reopened.closeComponent()
    #expect(await reopened.close())
}

/// One column mapped to Description and [Library Ref]: the reference is never written, by fill or sync, and the field needs the step.
@MainActor @Test func aColumnSharedWithALibraryReferenceIsNeverWritten() {
    let extra = [CatalogDraftMapping(column: "Ref", parameter: "Description", isKey: false)]
    let d = draft(["Note"], overrides: ["manufacturer": "Note"], extra: extra)
    let step = d.mappingStep(for: part)
    #expect(step.selections[.description] == nil)
    d.fill(from: part)
    #expect(d.nulls[d.column("Ref")!] && d.text[d.column("Note")!] == "Yageo")
    // Sync resolves through the same type: a base binding outside the targets fills nothing, while the MPN can still be read from it.
    let columns = SupplierFieldColumns(base: [.description: "Ref", .manufacturerPartNumber: "Part"], overrides: [:], targets: ["Note"])
    #expect(columns.column(.description) == nil && columns.column(.manufacturerPartNumber) == nil && columns.readColumn(.manufacturerPartNumber) == "Part")
}

/// Two views of one library: confirming from a stale snapshot merges its changed fields into the saved mapping instead of replacing it.
@MainActor @Test func confirmMergesIntoTheSavedMapping() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let settings = LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json"))
    _ = try await settings.configure(url)
    let first = try await browser(url, settings), second = try await browser(url, settings)
    first.beginDraft(adding: true); second.beginDraft(adding: true)
    var a = try #require(first.draft).mappingStep(for: nil), b = try #require(second.draft).mappingStep(for: nil)
    a.selections[.manufacturer] = "Unmapped"; b.selections[.description] = "Stock"
    #expect(await first.confirmSupplierFields(a) && second.supplierFields["manufacturer"] == nil)
    #expect(await second.confirmSupplierFields(b))
    let saved = await settings.supplierFields(for: url)
    #expect(saved == ["manufacturer": "Unmapped", "description": "Stock"] && second.supplierFields == saved)
    first.cancelDraft(); second.cancelDraft()
    #expect(await first.close())
    #expect(await second.close())
}

/// A failed registry write adopts nothing and fills nothing; the step keeps its error, and a retry that succeeds applies it.
@MainActor @Test func aFailedSaveAdoptsAndFillsNothing() async throws {
    let url = try CatalogFixture.make()
    let dir = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: dir) }
    let config = dir.appending(path: "libraries.json")
    let settings = LibrarySettingsModel(url: config)
    _ = try await settings.configure(url)
    let model = try await browser(url, settings)
    model.beginDraft(adding: true)
    let d = try #require(model.draft)
    var step = d.mappingStep(for: part)
    step.selections[.manufacturer] = "Unmapped"
    let saved = try Data(contentsOf: config)
    try Data("changed externally".utf8).write(to: config)
    #expect(await !model.confirmSupplierFields(step, draft: d))
    #expect(model.supplierFieldError != nil && model.supplierFields["manufacturer"] == nil && d.supplierFields["manufacturer"] == nil)
    #expect(d.text[d.column("Unmapped")!] != "Yageo")
    try saved.write(to: config)
    #expect(await model.confirmSupplierFields(step, draft: d))
    #expect(model.supplierFieldError == nil && model.supplierFields["manufacturer"] == "Unmapped" && d.text[d.column("Unmapped")!] == "Yageo")
    model.cancelDraft()
    #expect(await model.close())
}

private let parametric = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES 10K",
                                      parameters: ["Tolerance": "1%", "Power": "0.1 W", "Empty": ""])
private let tolerance = SupplierField.parameterKey("Tolerance")

/// A parameter key never equals a field key; parameters are listed, a same-name column is only a suggestion (saved by the step's Save, fill needs the
/// saved key), and only a choice or a confirmed suggestion is saved.
@MainActor @Test func parametersArePrefixedOptionalAndSavedOnlyWhenChosen() {
    #expect(SupplierField.allCases.allSatisfy { SupplierField.parameterKey($0.rawValue) != $0.rawValue && SupplierField.parameterName($0.rawValue) == nil })
    #expect(SupplierField.parameterName(tolerance) == "Tolerance")
    let d = draft(["Manufacturer", "Manufacturer Part Number", "Description", "Datasheet", "Lifecycle", "Lifecycle Checked", "Tolerance"], overrides: ["supplierPartNumber": "", "productURL": "", "rawLifecycle": ""])
    var step = d.mappingStep(for: parametric)
    #expect(step.parameterRows.map(\.name) == ["Power", "Tolerance"] && step.parameterRows.last?.value == "1%")
    #expect(step.parameterSelections == [tolerance: "Tolerance"] && step.proposed == [tolerance] && !d.fill(from: parametric).contains(d.column("Tolerance")!))
    #expect(step.confirming([]).overrides.keys.allSatisfy { SupplierField.parameterName($0) == nil })
    step.parameterSelections[tolerance] = "Tolerance"
    #expect(step.overrides[tolerance] == "Tolerance" && step.overrides[SupplierField.parameterKey("Power")] == nil)
    // Taking a saved column away is remembered as Don't map.
    d.supplierFields = step.overrides
    var cleared = d.mappingStep(for: parametric); cleared.parameterSelections[tolerance] = nil
    #expect(cleared.overrides[tolerance] == "" && cleared.changes.set[tolerance] == .some(""))
    // Map Fields... without a part lists the saved ones, and clearing removes the mapping.
    let saved = draft(["Tolerance"], overrides: [tolerance: "Tolerance"]).mappingStep(for: nil)
    #expect(saved.parameterRows.map(\.name) == ["Tolerance"] && saved.parameterRows[0].value == nil)
    #expect(draft(["Tolerance"]).mappingStep(for: nil).parameterRows.isEmpty)
    // A saved row stays listed (unmapped when its column is gone, or the picked part lacks it), so it can be remapped or cleared.
    let stale = draft(["Note"], overrides: [tolerance: "Gone", SupplierField.parameterKey("Absent"): "Note"]).mappingStep(for: parametric)
    #expect(stale.parameterRows.map(\.name) == ["Absent", "Power", "Tolerance"])
    #expect(stale.parameterSelections == [SupplierField.parameterKey("Absent"): "Note"])
}

/// Map Fields... from the lookup passes a result as a sample: it lists its parameters and shows its values, fills nothing and decides no field.
@MainActor @Test func sampleListsParametersOnly() {
    let d = draft(["Note"])
    let step = d.mappingStep(for: nil, sample: parametric)
    #expect(step.part == nil && step.parameterRows.map(\.name) == ["Power", "Tolerance"] && step.rows.first { $0.field == .manufacturer }?.value == "Yageo")
    #expect(step.overrides == d.mappingStep(for: nil).overrides && step.overrides.isEmpty)
}

/// Fill writes a mapped parameter into a writable column only, never empty over a value; a column shared with a field or parameter is refused.
@MainActor @Test func fillWritesMappedParametersUnderTheSameRules() {
    let d = draft(["Tolerance", "Power"], overrides: [tolerance: "Tolerance", SupplierField.parameterKey("Empty"): "Power"])
    #expect(d.fill(from: parametric) == [d.column("Tolerance")!] && d.text[d.column("Tolerance")!] == "1%" && d.nulls[d.column("Power")!])
    let key = draft(["Tolerance"], overrides: [tolerance: "Part", SupplierField.parameterKey("Power"): "Qty"])
    #expect(key.fill(from: parametric).isEmpty)
    let clash = draft(["Manufacturer", "Tolerance"], overrides: [tolerance: "Manufacturer"])
    #expect(clash.fill(from: parametric).isEmpty && clash.nulls[clash.column("Manufacturer")!] && clash.error != nil)
    // Sharing follows the mappings, not the part's values: a part without Tolerance still leaves the shared column unwritten.
    let lacking = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES 10K")
    #expect(clash.fill(from: lacking).isEmpty && clash.nulls[clash.column("Manufacturer")!])
    var step = draft(["Manufacturer", "Tolerance"]).mappingStep(for: parametric)
    step.parameterSelections["Tolerance"] = "Manufacturer"
    #expect(step.conflicts == ["Manufacturer"])
}

/// Sync proposes a mapped parameter as a change titled with its name, honours the sharing rule and never overwrites with an empty value.
@MainActor @Test func syncProposesMappedParameters() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = try await browser(url, LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json")))
    let page = try #require(model.page), row = page.rows[0]
    let overrides = [tolerance: "Unmapped", SupplierField.parameterKey("Empty"): "Value"]
    let columns = SupplierSync.columns(row, overrides)
    #expect(columns.parameters.count == 2 && columns.shared.isEmpty)
    let proposal = SupplierSync.proposal(0, row, "DUP", [parametric], nil, columns.writable, "2026-11-08", columns.parameters)
    #expect(proposal.status == .change && proposal.changes.count == 1)
    #expect(proposal.changes[0].field == nil && proposal.changes[0].title == "Tolerance" && proposal.changes[0].column == "Unmapped" && proposal.changes[0].proposed == "1%")
    #expect(SupplierSync.columns(row, [tolerance: "Unmapped", "manufacturer": "Unmapped"]).shared == ["Unmapped"])
    #expect(SupplierSync.columns(row, [tolerance: "Stock"]).parameters.isEmpty)
    let credentials = InMemorySupplierCredentialStore()
    #expect(SupplierSync(rows: page.rows, base: page.snapshot, overrides: [tolerance: "Unmapped"], store: credentials).message == nil)
    #expect(await model.close())
}

/// An obsolete MAX3221 as DigiKey sends it: datasheet, status and parameters on top of the basics.
private let max3221 = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "MAX3221CPWR", description: "IC TRANSCEIVER",
                                   datasheetURL: "https://d/MAX3221.pdf", rawLifecycle: "Obsolete", supplierPartNumber: "296-ND", productURL: "https://p",
                                   parameters: ["Protocol": "RS232", "Type": "Transceiver"])

/// A table with only Manufacturer and Description columns still shows everything else the part has, as unmapped (display only), parameters by name.
@MainActor @Test func syncListsWhatHasNoColumn() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = try await browser(url, LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json")))
    let row = try #require(model.page).rows[0]
    let columns = SupplierSync.columns(row, ["manufacturer": "Unmapped", "description": "Value"])
    let proposal = SupplierSync.proposal(0, row, "DUP", [max3221], nil, columns.writable, "2026-11-08", columns.parameters)
    #expect(proposal.unmapped.map(\.title) == ["Manufacturer Part Number", "Datasheet", "Lifecycle", "Supplier Part Number", "Supplier", "Product URL", "Supplier Status Text", "Protocol", "Type"])
    #expect(proposal.unmapped.first { $0.isDatasheet }?.value == "https://d/MAX3221.pdf" && proposal.unmapped.first { $0.title == "Lifecycle" }?.value == "Obsolete")
    #expect(proposal.unmapped.last?.value == "Transceiver")
    let none = SupplierSync.proposal(0, row, "DUP", [], nil, columns.writable, "2026-11-08")
    #expect(none.unmapped.isEmpty)
    #expect(await model.close())
}

/// Map Fields from the sync sheet gets a found part as sample: its parameters become rows and the field rows show its values (never filled).
@MainActor @Test func mapFieldsFromSyncListsSampleParameters() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let model = try await browser(url, LibrarySettingsModel(url: url.deletingLastPathComponent().appending(path: "libraries.json")))
    let bare = try #require(model.supplierFieldStep())
    #expect(bare.parameterRows.isEmpty && bare.rows.allSatisfy { $0.value == nil })
    let step = try #require(model.supplierFieldStep(sample: max3221))
    #expect(step.parameterRows.map(\.name) == ["Protocol", "Type"] && step.parameterRows.map(\.value) == ["RS232", "Transceiver"])
    #expect(step.rows.first { $0.field == .datasheet }?.value == "https://d/MAX3221.pdf" && step.part == nil)
    #expect(await model.close())
}

/// The record editor's Enrich panel lists datasheet, lifecycle and every parameter; unmapped ones are `.notMapped`.
@MainActor @Test func enrichmentListsEverythingThePartHas() {
    let step = draft(["Manufacturer"]).mappingStep(for: max3221)
    let rows = SupplierEnrichment(step: step, part: max3221, current: [:]).rows
    let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    for id in ["datasheet", "lifecycle", "rawLifecycle", SupplierField.parameterKey("Protocol"), SupplierField.parameterKey("Type")] { #expect(byID[id]?.state == .notMapped, "\(id)") }
    #expect(byID["lifecycle"]?.proposed == "Obsolete" && byID["datasheet"]?.proposed == "https://d/MAX3221.pdf" && byID[SupplierField.parameterKey("Type")]?.proposed == "Transceiver")
    #expect(byID["manufacturer"]?.state == .new)
}

/// G4 (d): the saved mapping as Settings rows, fields first, parameters by name and transform; "" shows as Ignored.
@Test func savedRowsDescribeFieldsAndTransformedParameters() {
    let rows = SupplierField.savedRows(["max:parameter:Temp": "Temp Max", "parameter:Voltage": "V", "description": "", "manufacturer": "Maker", "min:parameter:Temp": "Temp Min"])
    #expect(rows.map(\.key) == ["manufacturer", "description", "min:parameter:Temp", "max:parameter:Temp", "parameter:Voltage"])
    #expect(rows.map(\.source) == ["Manufacturer", "Description", "Temp", "Temp", "Voltage"])
    #expect(rows.map(\.transform) == [nil, nil, "Min", "Max", nil])
    #expect(rows.map(\.column) == ["Maker", "Ignored", "Temp Min", "Temp Max", "V"])
}

// MARK: Swiftium convention (naming plan 3.1)

/// The column side reads the header (the unit dropped, a bound added, a condition dropped, `Value, F` as Capacitance); the parameter side drops ` @ ...` and
/// parenthesized symbols but a bound word. Under None the unit stays a token, so `Current Input Bias, A` never matched "Current - Input Bias".
@Test func swiftiumTokensReadTheHeader() {
    #expect(SupplierFieldColumns.headerTokens("Current Input Bias, A") == ["current", "input", "bias"] && SupplierFieldColumns.tokens("Current Input Bias, A") == ["current", "input", "bias", "a"])
    #expect(SupplierFieldColumns.headerTokens("Operating Temperature, °C (min)") == ["operating", "temp", "min"] && SupplierFieldColumns.headerTokens("Voltage Forward, V @ If, A") == ["voltage", "forward"])
    #expect(SupplierFieldColumns.headerTokens("Value, F") == ["capacitance"] && SupplierFieldColumns.headerTokens("Value, R") == ["resistance"] && SupplierFieldColumns.headerTokens("Value, H") == ["inductance"])
    #expect(SupplierFieldColumns.headerTokens("_Tolerance") == nil && SupplierFieldColumns.headerTokens("Height, mm") == nil && SupplierFieldColumns.headerTokens("Manufacturer") == nil)
    #expect(SupplierFieldColumns.parameterSideTokens("Voltage - Forward (Vf) (Max) @ If") == ["voltage", "forward", "max"] && SupplierFieldColumns.parameterSideTokens("Resistance (Ohms)") == ["resistance"])
}

/// An op-amp and diode mix as DigiKey names them.
private let analogPart = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", supplierPartNumber: "296-1",
                                      parameters: ["Current - Input Bias": "45 nA", "Capacitance": "6800 pF", "Voltage - Forward (Vf) (Max) @ If": "1 V @ 10 mA",
                                                   "Operating Temperature": "-40°C ~ 85°C (TA)", "Voltage - Rated": "20 mA", "Slew Rate": "0.5 V/µs", "Packaging": "Tape & Reel"])
private let analogColumns = ["Current Input Bias, A", "Value, F", "Voltage Forward, V @ If, A", "Operating Temperature, °C (min)", "Operating Temperature, °C (max)",
                             "Voltage Rated, V", "SR, V/µs", "_Packaging"]

/// Swiftium: the header's name matches the parameter (unit dropped, Value as its quantity, the dual's Max taken, the bound split kept); a parameter whose sample
/// is in another unit (`20 mA` for a V column) proposes nothing; free columns keep the None rule. Under None the same table gets only `_Packaging`.
@MainActor @Test func swiftiumNameRuleMatchesHeadersWithTheUnitCheck() {
    let key = { SupplierField.parameterKey($0) }, temperature = "Operating Temperature"
    let d = draft(analogColumns)
    #expect(d.mappingStep(for: analogPart).parameterSelections == [key("Packaging"): "_Packaging"])
    d.namingConvention = .swiftium
    let step = d.mappingStep(for: analogPart)
    #expect(step.parameterSelections == [key("Current - Input Bias"): "Current Input Bias, A", key("Capacitance"): "Value, F",
                                         key("Voltage - Forward (Vf) (Max) @ If"): "Voltage Forward, V @ If, A", SupplierField.parameterKey(temperature, .min): "Operating Temperature, °C (min)",
                                         SupplierField.parameterKey(temperature, .max): "Operating Temperature, °C (max)", key("Packaging"): "_Packaging"])
    // Two parameters with the column's tokens are a tie: nothing.
    let tie = SupplierPart(provider: .mouser, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: ["Current - Input Bias": "45 nA", "Input Bias Current": "50 nA"])
    #expect(d.mappingStep(for: tie).parameterSelections.isEmpty)
}

/// The model's proposals pass the same unit check: a parameter in another unit and any field are dropped for a quantity column, a parameter in the unit is kept.
@MainActor @Test func swiftiumDropsAModelProposalFailingTheUnitCheck() {
    let rated = SupplierField.parameterKey("Voltage - Rated"), slew = SupplierField.parameterKey("Slew Rate")
    let columns = SupplierFieldColumns(base: [:], overrides: [:], targets: ["Voltage Rated, V", "SR, V/µs", "Note"], convention: .swiftium)
    #expect(columns.proposed(parameters: ["Voltage - Rated", "Slew Rate"], samples: ["Voltage - Rated": "20 mA", "Slew Rate": "0.5 V/µs"],
                             extra: [rated: "Voltage Rated, V", slew: "SR, V/µs", "manufacturer": "SR, V/µs", "description": "Note"]) == [slew: "SR, V/µs", "description": "Note"])
    let d = draft(analogColumns); d.namingConvention = .swiftium
    var step = d.mappingStep(for: analogPart)
    step.suggest(["Voltage - Rated": "Voltage Rated, V", "Description": "Voltage Rated, V", "Slew Rate": "SR, V/µs"])
    #expect(step.parameterSelections[rated] == nil && step.selections[.description] == nil && step.parameterSelections[slew] == "SR, V/µs")
}

/// DF-873: the unit check reads every sample held for the parameter, not only the first. A column naming Typ takes the `(Typ)` parameter, an unbounded one keeps the equal token.
@MainActor @Test func unitCheckReadsEverySampleAndATypColumnTakesTheTypParameter() {
    let rated = SupplierField.parameterKey("Voltage - Rated")
    let columns = SupplierFieldColumns(base: [:], overrides: [:], targets: ["Voltage Rated, V"], convention: .swiftium)
    #expect(columns.proposed(parameters: ["Voltage - Rated"], samples: ["Voltage - Rated": "20 V"], moreSamples: ["Voltage - Rated": ["20 V"]]) == [rated: "Voltage Rated, V"])
    #expect(columns.proposed(parameters: ["Voltage - Rated"], samples: ["Voltage - Rated": "20 V"], moreSamples: ["Voltage - Rated": ["20 V", "5 mA"]]).isEmpty)
    let typ = SupplierField.parameterKey("Voltage (Typ)"), parameters = ["Voltage (Typ)", "Voltage (Max)"]
    let samples = ["Voltage (Typ)": "3 V", "Voltage (Max)": "5 V"]
    #expect(SupplierFieldColumns(base: [:], overrides: [:], targets: ["Voltage Typ, V"], convention: .swiftium).proposed(parameters: parameters, samples: samples) == [typ: "Voltage Typ, V"])
    #expect(SupplierFieldColumns(base: [:], overrides: [:], targets: ["Voltage, V"], convention: .swiftium).proposed(parameters: parameters, samples: samples) == [typ: "Voltage, V"])
}

/// The model names one bound column for a range parameter whose name the rule cannot match (`Rail X` vs `Supply Voltage X`): both sides are suggested,
/// that side's key there and the other side's key in the sibling bound column; a single value stays whole; a taken sibling leaves one side.
@MainActor @Test func modelProposalIntoABoundColumnSplitsTheRangeOverBothBounds() {
    let columnsNames = ["Supply Voltage X, V (min)", "Supply Voltage X, V (max)", "Supply Voltage Y, V (min)", "Supply Voltage Y, V (max)"]
    let x = "Rail X", y = "Rail Y", z = "Rail Z"
    let columns = SupplierFieldColumns(base: [:], overrides: [:], targets: columnsNames, convention: .swiftium)
    #expect(columns.proposed(parameters: [x, y], samples: [x: "1.2V ~ 3.6V", y: "2.5V"],
                             extra: [SupplierField.parameterKey(x): "Supply Voltage X, V (max)", SupplierField.parameterKey(y): "Supply Voltage Y, V (min)"])
            == [SupplierField.parameterKey(x, .min): "Supply Voltage X, V (min)", SupplierField.parameterKey(x, .max): "Supply Voltage X, V (max)",
                SupplierField.parameterKey(y): "Supply Voltage Y, V (min)"])
    let d = draft(columnsNames); d.namingConvention = .swiftium
    let part = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "LVL1", description: "IC", parameters: [x: "1.2V ~ 3.6V", z: "1.65V ~ 5.5V"])
    var step = d.mappingStep(for: part)
    #expect(step.parameterSelections.isEmpty)
    // X goes first (key order) and takes both X columns, so Z's split into them gets nothing.
    step.suggest([x: "Supply Voltage X, V (min)", z: "Supply Voltage X, V (max)"])
    #expect(step.parameterSelections == [SupplierField.parameterKey(x, .min): "Supply Voltage X, V (min)", SupplierField.parameterKey(x, .max): "Supply Voltage X, V (max)"])
    #expect(step.parameterRows.contains { $0.key == SupplierField.parameterKey(x, .max) })
    var other = d.mappingStep(for: part)
    other.suggest([z: "Supply Voltage Y, V (max)"])
    #expect(other.parameterSelections == [SupplierField.parameterKey(z, .min): "Supply Voltage Y, V (min)", SupplierField.parameterKey(z, .max): "Supply Voltage Y, V (max)"])
}

// SupplierPair link operations (component detail plan D1).
private func pairTable(_ names: [String], nullable: Bool = true) -> CatalogTable {
    CatalogTable(schema: "dbo", name: "Parts", columns: names.enumerated().map {
        CatalogColumn(name: $1, ordinal: $0 + 1, type: "varchar", max_length: 255, nullable: nullable, collation: nil, codepage: nil)
    })
}
private let pairKey = CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: 1)
private let pairColumns = ["MPN", "Supplier 1", "Supplier Part Number 1", "Supplier 2", "Supplier Part Number 2", "Supplier 3", "Supplier Part Number 3"]
private func pairRecord(_ cells: [CatalogCell]) -> CatalogRecord { CatalogRecord(key: pairKey, cells: cells) }
private func after(_ edit: CatalogEdit?) -> [CatalogCell]? { if case let .edit(_, _, cells)? = edit { cells } else { nil } }

@Test func linkReorderRewritesPairsWithoutGaps() {
    let table = pairTable(pairColumns)
    // A gap at pair 2: the links are pairs 1 and 3.
    let record = pairRecord([.text("X"), .text("Mouser"), .text("595-B"), .null, .text(""), .text("DigiKey"), .text("296-ND")])
    #expect(SupplierPair.links(record, table: table, labels: [:]).map(\.supplier) == ["Mouser", "DigiKey"])
    let edit = SupplierPair.move(from: 1, to: 0, in: record, table: table, labels: [:])
    #expect(after(edit) == [.text("X"), .text("DigiKey"), .text("296-ND"), .text("Mouser"), .text("595-B"), .null, .null])
    if case let .edit(key, prior, _)? = edit { #expect(key == pairKey && prior == record.cells) } else { Issue.record("one row edit") }
    // Moving in place still closes the gap; out of range is nothing.
    #expect(after(SupplierPair.move(from: 0, to: 0, in: record, table: table, labels: [:])) == [.text("X"), .text("Mouser"), .text("595-B"), .text("DigiKey"), .text("296-ND"), .null, .null])
    #expect(SupplierPair.move(from: 2, to: 0, in: record, table: table, labels: [:]) == nil)
}

@Test func linkRemoveMovesLaterPairsUpAndClearsTheLast() {
    let record = pairRecord([.text("X"), .text("Mouser"), .text("595-B"), .text("DigiKey"), .text("296-ND"), .text("Farnell"), .text("123")])
    #expect(after(SupplierPair.remove(at: 0, from: record, table: pairTable(pairColumns), labels: [:]))
            == [.text("X"), .text("DigiKey"), .text("296-ND"), .text("Farnell"), .text("123"), .null, .null])
    // A NOT NULL column is cleared to ''.
    #expect(after(SupplierPair.remove(at: 2, from: record, table: pairTable(pairColumns, nullable: false), labels: [:]))
            == [.text("X"), .text("Mouser"), .text("595-B"), .text("DigiKey"), .text("296-ND"), .text(""), .text("")])
    #expect(SupplierPair.remove(at: 3, from: record, table: pairTable(pairColumns), labels: [:]) == nil)
}

@Test func linkAddFillsTheFirstFreePair() {
    let table = pairTable(pairColumns)
    let record = pairRecord([.text("X"), .text("Mouser"), .text("595-B"), .null, .null, .text("DigiKey"), .text("296-ND")])
    #expect(SupplierPair.freeSlot(record, table: table, labels: [:]) == 1)
    let change = SupplierPair.add(supplier: "Farnell", number: "123", to: record, table: table, labels: [:])
    #expect(change.addColumns.isEmpty)
    #expect(after(change.edit) == [.text("X"), .text("Mouser"), .text("595-B"), .text("Farnell"), .text("123"), .text("DigiKey"), .text("296-ND")])
}

@Test func addLinkAddsPairColumnsWhenNoneIsFree() {
    func added(_ change: SupplierPair.LinkChange) -> [String] { change.addColumns.compactMap { if case let .addColumn(_, _, name) = $0 { name } else { nil } } }
    let full = pairRecord([.text("X"), .text("Mouser"), .text("595-B")])
    let change = SupplierPair.add(supplier: "DigiKey", number: "296-ND", to: full, table: pairTable(["MPN", "Supplier 1", "Supplier Part Number 1"]), labels: [:])
    #expect(added(change) == ["Supplier 2", "Supplier Part Number 2"])
    if case let .edit(_, prior, cells)? = change.edit {
        #expect(prior == full.cells + [.null, .null] && cells == full.cells + [.text("DigiKey"), .text("296-ND")])
    } else { Issue.record("a row edit for the widened table") }
    // The table's spelling is kept; a label-only n, or none at all, falls back to the Altium names; a taken name moves n on.
    #expect(added(SupplierPair.add(supplier: "D", number: "1", to: full, table: pairTable(["MPN", "Supplier_1", "Supplier_Part_Number_1"]), labels: [:]))
            == ["Supplier_2", "Supplier_Part_Number_2"])
    #expect(added(SupplierPair.add(supplier: "D", number: "1", to: full, table: pairTable(["MPN", "S", "SPN"]), labels: ["S": "Supplier 1", "SPN": "Supplier Part Number 1"]))
            == ["Supplier 2", "Supplier Part Number 2"])
    #expect(added(SupplierPair.add(supplier: "D", number: "1", to: pairRecord([.text("X")]), table: pairTable(["MPN"]), labels: [:])) == ["Supplier 1", "Supplier Part Number 1"])
    #expect(added(SupplierPair.add(supplier: "D", number: "1", to: pairRecord([.text("X"), .null]), table: pairTable(["MPN", "supplier part number 1"]), labels: [:]))
            == ["Supplier 2", "Supplier Part Number 2"])
}

/// Through a real local CatalogSession: the added pair columns, then the filled link, then a reorder that commits and undoes as one step.
@Test func linkReorderCommitsAsOneUndoStep() async throws {
    let url = try CatalogFixture.make(), session = try await CatalogSession.open(url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let key = CatalogRecordKey(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: 7)
    func record() async throws -> CatalogRecord { try await session.inspect(key).record }
    func table() async -> CatalogTable { await session.definition().tables[0] }
    for (supplier, number) in [("Mouser", "595-B"), ("DigiKey", "296-ND")] {
        let change = SupplierPair.add(supplier: supplier, number: number, to: try await record(), table: await table(), labels: [:])
        #expect(change.addColumns.count == 2)
        _ = try await session.apply(change.addColumns)
        _ = try await session.apply([try #require(change.edit)])
    }
    let filled = try await record()
    #expect(SupplierPair.links(filled, table: await table(), labels: [:]).map(\.number) == ["595-B", "296-ND"])
    let undoCount = await session.state().undoCount
    _ = try await session.apply([try #require(SupplierPair.move(from: 1, to: 0, in: filled, table: await table(), labels: [:]))])
    #expect(SupplierPair.links(try await record(), table: await table(), labels: [:]).map(\.supplier) == ["DigiKey", "Mouser"])
    #expect(await session.state().undoCount == undoCount + 1)
    _ = try await session.undo()
    #expect(try await record() == filled)
}
