import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import Testing
@testable import SwiftiumEditorLibrary

private let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES 10K", datasheetURL: "https://d",
                                rawLifecycle: "Active", parameters: ["Tolerance": "1%"])
private let unknownPart = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES 10K")
private let tolerance = SupplierField.parameterKey("Tolerance")
private let roles = ["Manufacturer", "Manufacturer Part Number", "Description", "Datasheet", "Lifecycle", "Lifecycle Checked"]

/// "Part" is the key, "Qty" an int, "Ref" a library reference; the others are text columns named like the roles, plus Tol and Note.
@MainActor private func draft(_ names: [String] = roles + ["Tol", "Note"], set values: [String: String] = [:]) -> CatalogDraft {
    let columns = (["Part", "Qty", "Ref"] + names).enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: $1 == "Qty" ? "int" : "nvarchar", max_length: 255, nullable: true, collation: nil, codepage: nil) }
    let mappings = [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true), CatalogDraftMapping(column: "Ref", parameter: "[Library Ref]", isKey: false)]
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let result = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: columns.map { _ in .null }, mappings: mappings)
    result.supplierFields = [tolerance: "Tol"]
    for (name, value) in values { let index = result.column(name)!; result.text[index] = value; result.nulls[index] = false }
    return result
}
private func state(_ enrichment: SupplierEnrichment, _ id: String) -> SupplierEnrichment.State? { enrichment.rows.first { $0.id == id }?.state }
private func row(_ enrichment: SupplierEnrichment, _ id: String) -> SupplierEnrichment.Row? { enrichment.rows.first { $0.id == id } }

/// New fields are ticked, differences are not; same, kept and not mapped have no tick. Rows without a supplier value are not shown.
@MainActor @Test func defaultTicksFollowTheState() {
    let d = draft(set: ["Description": "RES 10K", "Manufacturer": "Other"])
    let e = d.enrichment(for: part)
    #expect(e.rows.map(\.id) == ["manufacturer", "manufacturerPartNumber", "description", "datasheet", "lifecycle", "lifecycleChecked", "rawLifecycle", tolerance])
    #expect(state(e, "manufacturer") == .different && state(e, "description") == .same && state(e, "datasheet") == .new && state(e, "rawLifecycle") == .notMapped)
    #expect(e.rows.filter(\.ticked).map(\.id) == ["manufacturerPartNumber", "datasheet", "lifecycle", "lifecycleChecked", tolerance])
    #expect(e.accepted == ["manufacturerPartNumber", "datasheet", "lifecycle", tolerance])
    #expect(row(e, "manufacturer")?.current == "Other" && row(e, "datasheet")?.current == nil && row(e, tolerance)?.column == "Tol")
    #expect(e.count(.all) == 8 && e.count(.toApply) == 5 && e.count(.different) == 1 && e.count(.notMapped) == 1)
    #expect(e.summary == "5 new fields · 1 difference to decide · 1 not mapped")
    #expect(e.canApply)
}

/// Ticking a difference writes it; unticking a new field leaves it; the rest of the draft is untouched.
@MainActor @Test func fillWritesOnlyAcceptedFields() {
    let d = draft(set: ["Manufacturer": "Other", "Description": "kept text"])
    var e = d.enrichment(for: part)
    e.setTicked(true, for: "manufacturer"); e.setTicked(false, for: "datasheet")
    let changed = d.fill(from: part, accepted: e.accepted)
    #expect(d.text[d.column("Manufacturer")!] == "Yageo" && d.nulls[d.column("Datasheet")!] && d.text[d.column("Description")!] == "kept text")
    #expect(d.text[d.column("Tol")!] == "1%" && d.text[d.column("Lifecycle")!] == "Active" && d.text[d.column("Lifecycle Checked")!] == CatalogDraft.checkedDay(Date()))
    #expect(changed == Set(e.rows(.toApply).compactMap { $0.column.flatMap { d.column($0) } }))
}

/// With every tickable row ticked, fill changes exactly the rows reported as to apply; accepted nil is today's behaviour.
@MainActor @Test func tickingEverythingMatchesFill() {
    let d = draft(set: ["Manufacturer": "Other", "Description": "RES 10K"])
    var e = d.enrichment(for: part)
    for row in e.rows where row.tickable { e.setTicked(true, for: row.id) }
    let expected = Set(e.rows(.toApply).compactMap { $0.column.flatMap { d.column($0) } })
    #expect(d.fill(from: part, accepted: e.accepted) == expected && expected.count == 6)
    let all = draft(set: ["Manufacturer": "Other", "Description": "RES 10K"])
    #expect(all.fill(from: part) == expected)
}

/// Lifecycle Checked follows the Lifecycle row: ticked, unchanged, unticked, kept and without a column.
@MainActor @Test func lifecycleCheckedFollowsLifecycle() {
    let d = draft()
    var e = d.enrichment(for: part)
    #expect(row(e, "lifecycleChecked")?.ticked == true && row(e, "lifecycleChecked")?.tickable == false)
    e.setTicked(true, for: "lifecycleChecked")
    #expect(e.accepted.contains("lifecycleChecked") == false)
    e.setTicked(false, for: "lifecycle")
    #expect(row(e, "lifecycleChecked")?.ticked == false && row(e, "lifecycleChecked")?.state == .new)
    d.fill(from: part, accepted: e.accepted)
    #expect(d.nulls[d.column("Lifecycle")!] && d.nulls[d.column("Lifecycle Checked")!])

    // The lifecycle is unchanged: the stamp is still written.
    let same = draft(set: ["Lifecycle": "Active"])
    let sameRows = same.enrichment(for: part)
    #expect(state(sameRows, "lifecycle") == .same && row(sameRows, "lifecycleChecked")?.ticked == true)
    same.fill(from: part, accepted: sameRows.accepted)
    #expect(same.text[same.column("Lifecycle Checked")!] == CatalogDraft.checkedDay(Date()))

    // Unknown over a known lifecycle is kept, and so is the stamp.
    let known = draft(set: ["Lifecycle": "NRND"])
    let kept = known.enrichment(for: unknownPart)
    #expect(unknownPart.lifecycle == .unknown)
    #expect(state(kept, "lifecycle") == .kept && state(kept, "lifecycleChecked") == .kept && row(kept, "lifecycle")?.tickable == false)
    known.fill(from: unknownPart, accepted: kept.accepted)
    #expect(known.text[known.column("Lifecycle")!] == "NRND" && known.nulls[known.column("Lifecycle Checked")!])
    // Unknown over an empty one is written.
    #expect(state(draft().enrichment(for: unknownPart), "lifecycle") == .new)

    // No Lifecycle column: the stamp is kept, whatever its own column says.
    let bare = draft(["Manufacturer", "Lifecycle Checked"]).enrichment(for: part)
    #expect(state(bare, "lifecycle") == .notMapped && state(bare, "lifecycleChecked") == .kept)
}

/// B1825 (U2): the supplier photo is a field bound to the Thumbnail column: Enrich proposes it (ticked) into an empty one and fill writes it; over a set
/// picture the row is kept (no tick) and no fill replaces it, accepted or not.
@MainActor @Test func photoFillsAnEmptyThumbnailAndNeverReplacesASetOne() {
    var pictured = part; pictured.photoURL = "https://img.example/p.jpg"
    let empty = draft(roles + ["Thumbnail"])
    let e = empty.enrichment(for: pictured)
    #expect(row(e, "photo")?.column == "Thumbnail" && state(e, "photo") == .new && row(e, "photo")?.ticked == true && e.accepted.contains("photo"))
    empty.fill(from: pictured, accepted: e.accepted)
    #expect(empty.text[empty.column("Thumbnail")!] == "https://img.example/p.jpg")
    let set = draft(roles + ["Thumbnail"], set: ["Thumbnail": "file:///owner.png"])
    let kept = set.enrichment(for: pictured)
    #expect(state(kept, "photo") == .kept && row(kept, "photo")?.tickable == false && !kept.accepted.contains("photo"))
    set.fill(from: pictured, accepted: ["photo"]); set.fill(from: pictured)
    #expect(set.text[set.column("Thumbnail")!] == "file:///owner.png")
    // A column mapped to the parameter Thumbnail is the one, as the rail reads it.
    #expect(SupplierFieldColumns.thumbnailColumn(["Pic", "Thumbnail"], labels: ["Pic": "[Thumbnail]"]) == "Pic")
}

/// The user's own parameter mapping to the Thumbnail column wins (the photo yields, no shared column); a whitespace cell is empty.
@MainActor @Test func parameterMappedThumbnailWinsAndWhitespaceIsEmpty() {
    var pictured = part; pictured.photoURL = "https://img.example/p.jpg"
    let mapped = draft(roles + ["Thumbnail"])
    mapped.supplierFields = [tolerance: "Thumbnail"]
    let e = mapped.enrichment(for: pictured)
    #expect(e.step.conflicts.isEmpty && state(e, "photo") == .notMapped && row(e, tolerance)?.column == "Thumbnail")
    mapped.fill(from: pictured)
    #expect(mapped.error == nil && mapped.text[mapped.column("Thumbnail")!] == "1%")
    let blank = draft(roles + ["Thumbnail"], set: ["Thumbnail": "  "])
    #expect(state(blank.enrichment(for: pictured), "photo") == .different)
    blank.fill(from: pictured)
    #expect(blank.text[blank.column("Thumbnail")!] == "https://img.example/p.jpg")
}

/// A new column choice recomputes the state and puts the tick back to its default.
@MainActor @Test func settingAColumnRecomputesTheRow() {
    let d = draft(set: ["Manufacturer": "Other", "Note": "Yageo"])
    var e = d.enrichment(for: part)
    e.setTicked(true, for: "manufacturer")
    #expect(row(e, "manufacturer")?.ticked == true)
    e.setColumn("Note", for: "manufacturer")
    #expect(state(e, "manufacturer") == .same && row(e, "manufacturer")?.ticked == false)
    e.setColumn("Description", for: "manufacturer")
    #expect(e.step.conflicts == ["Description"] && !e.canApply)
    e.setColumn(nil, for: "manufacturer")
    #expect(state(e, "manufacturer") == .notMapped && row(e, "manufacturer")?.current == nil)
    e.setColumn(nil, for: tolerance)
    #expect(state(e, tolerance) == .notMapped && e.canApply)
    e.setColumn("Note", for: tolerance)
    #expect(state(e, tolerance) == .different && !e.accepted.contains(tolerance))
}

/// Nothing to apply, or a conflict, blocks Apply.
@MainActor @Test func applyNeedsATickedRow() {
    var e = draft().enrichment(for: part)
    for row in e.rows where row.tickable { e.setTicked(false, for: row.id) }
    #expect(e.count(.toApply) == 0 && !e.canApply)
}

/// Switching candidates keeps the column choices and starts the ticks again.
@MainActor @Test func previousCarriesColumnsAndResetsTicks() {
    let d = draft()
    var first = d.enrichment(for: part)
    first.setColumn("Note", for: "rawLifecycle"); first.setColumn(nil, for: "description"); first.setTicked(false, for: "datasheet")
    let other = SupplierPart(provider: .digikey, manufacturer: "Vishay", manufacturerPartNumber: "CRCW", description: "RES", datasheetURL: "https://x", parameters: ["Tolerance": "5%"])
    let next = d.enrichment(for: other, previous: first)
    #expect(next.step.selections[.rawLifecycle] == "Note")
    #expect(next.step.selections[.description] == nil && state(next, "description") == .notMapped && row(next, "datasheet")?.ticked == true)
    #expect(next.step.parameterSelections[tolerance] == "Tol")
    #expect(d.enrichment(for: other).step.selections[.description] == "Description")
}

/// A column choice survives a candidate without that parameter; a hidden field gets no alias-prefilled mapping.
@MainActor @Test func previousKeepsChoicesOfMissingRowsAndHiddenFieldsStayUnmapped() {
    let d = draft()
    var a = d.enrichment(for: part)
    a.setColumn("Note", for: tolerance)
    let b = d.enrichment(for: SupplierPart(provider: .digikey, manufacturer: "V", manufacturerPartNumber: "C", description: "R"), previous: a)
    #expect(b.step.parameterSelections[tolerance] == "Note" && row(b, tolerance) == nil)
    #expect(d.enrichment(for: part, previous: b).step.parameterSelections[tolerance] == "Note")
    let hidden = d.enrichment(for: unknownPart)
    #expect(row(hidden, "datasheet") == nil && hidden.step.changes.set["datasheet"] == nil)
}

/// A prefill shown on A and hidden on B is not saved on B's Apply; a dropdown choice on A survives A -> B -> C where B and C lack the value.
@MainActor @Test func prefillDoesNotCarryAndChoicesDo() {
    let d = draft(set: ["Datasheet": "old"])
    let a = d.enrichment(for: part)
    #expect(a.step.selections[.datasheet] == "Datasheet")
    let b = d.enrichment(for: unknownPart, previous: a)
    #expect(row(b, "datasheet") == nil && b.step.changes.set["datasheet"] == nil)

    var chosenA = d.enrichment(for: part)
    chosenA.setColumn("Note", for: "datasheet")
    let chosenB = d.enrichment(for: unknownPart, previous: chosenA)
    let chosenC = d.enrichment(for: SupplierPart(provider: .digikey, manufacturer: "V", manufacturerPartNumber: "C", description: "R"), previous: chosenB)
    #expect(chosenB.step.selections[.datasheet] == "Note" && chosenC.step.selections[.datasheet] == "Note")
}

/// 3.3: a column named like a field is a suggestion: "Suggested", unticked; ticking confirms it (saved through `confirmedStep`), Don't map rejects it ("");
/// the supplier name follows the supplier part number into the pair.
@MainActor @Test func suggestionsAreUntickedUntilConfirmed() {
    let d = draft(["Manufacturer", "_Datasheet", "Supplier", "Supplier Part Number", "Tol"])
    let spn = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES", datasheetURL: "https://d", supplierPartNumber: "603-RC0603")
    var e = d.enrichment(for: spn)
    #expect(row(e, "datasheet")?.suggested == true && row(e, "datasheet")?.ticked == false && row(e, "datasheet")?.state == .new && row(e, "datasheet")?.column == "_Datasheet")
    #expect(row(e, "supplierPartNumber")?.suggested == true && row(e, "supplierName")?.suggested == true && row(e, "supplierName")?.ticked == false && row(e, "supplierName")?.tickable == false)
    #expect(row(e, "manufacturer")?.suggested == false && row(e, "manufacturer")?.ticked == true && e.confirmedStep.changes.set.isEmpty)
    e.setTicked(true, for: "supplierPartNumber")
    #expect(row(e, "supplierName")?.ticked == true && e.accepted == ["manufacturer", "supplierPartNumber"])
    #expect(e.confirmedStep.changes.set == ["supplierPartNumber": "Supplier Part Number", "supplierName": "Supplier"])
    e.setColumn(nil, for: "datasheet")
    #expect(state(e, "datasheet") == .notMapped && e.confirmedStep.changes.set["datasheet"] == .some(""))
    d.supplierFields = e.confirmedStep.overrides
    #expect(d.fill(from: spn, accepted: e.accepted) == Set([d.column("Manufacturer")!, d.column("Supplier")!, d.column("Supplier Part Number")!]))
    #expect(d.text[d.column("Supplier")!] == "Mouser" && d.nulls[d.column("_Datasheet")!])
    // A Supplier cell already naming the provider is kept as spelt; a supplier name without a part number column is kept.
    let spelt = draft(["Supplier", "Supplier Part Number"], set: ["Supplier": "mouser electronics"]).enrichment(for: spn)
    #expect(state(spelt, "supplierName") == .same && state(spelt, "supplierPartNumber") == .new)
    let alone = draft(["Supplier"]); alone.supplierFields = ["supplierName": "Supplier"]
    #expect(state(alone.enrichment(for: spn), "supplierName") == .kept && state(draft(["Supplier"]).enrichment(for: spn), "supplierName") == .notMapped)
    // A follower is suggested only beside its suggested leader: with the number saved, Supplier is not mapped (Map Fields does it); with the number already
    // the draft's there is nothing to tick, so the suggested Supplier row stays off and Apply saves nothing.
    let savedNumber = draft(["Supplier", "Supplier Part Number"]); savedNumber.supplierFields = ["supplierPartNumber": "Supplier Part Number"]
    let unmapped = savedNumber.enrichment(for: spn)
    #expect(state(unmapped, "supplierName") == .notMapped && unmapped.step.proposed.isEmpty && unmapped.confirmedStep.changes.set.isEmpty)
    let same = draft(["Supplier", "Supplier Part Number"], set: ["Supplier Part Number": "603-RC0603"]).enrichment(for: spn)
    #expect(state(same, "supplierPartNumber") == .same && row(same, "supplierName")?.suggested == true && row(same, "supplierName")?.ticked == false)
    #expect(same.rows(.toApply).isEmpty && same.confirmedStep.changes.set.isEmpty)
}

@Test func bestMatchPrefersTheExactMPN() {
    func make(_ mpn: String) -> SupplierPart { SupplierPart(provider: .mouser, manufacturer: "M", manufacturerPartNumber: mpn, description: "") }
    let results = [make("RC0603-A"), make("rc0603"), make("RC0603")]
    #expect(SupplierEnrichment.bestMatch(results, query: " RC0603 ")?.manufacturerPartNumber == "rc0603")
    #expect(SupplierEnrichment.isExact(results[2], query: "rc0603") && !SupplierEnrichment.isExact(results[0], query: "rc0603"))
    #expect(SupplierEnrichment.bestMatch(results, query: "resistor")?.manufacturerPartNumber == "RC0603-A")
    #expect(SupplierEnrichment.bestMatch([], query: "x") == nil)
}

// MARK: Swiftium convention (naming plan 3.2)

/// The golden table's supplier values, one parameter per column.
private let goldenPart = SupplierPart(provider: .digikey, manufacturer: "TI", manufacturerPartNumber: "OPA1", description: "IC", parameters: [
    "Current - Input Bias": "45 nA", "Operating Temperature": "-40°C ~ 70°C", "Slew Rate": "0.5 V/µs", "Pitch": "0.100\" (2.54mm)", "Impedance": "600 Ohms @ 100 MHz",
    "Voltage - Rated": "20 mA", "Bandwidth": "1", "Q": "32 @ 7.96MHz", "Capacitance": "6800 pF", "Inductance": "22 μH", "Frequency": "1.5 kHz"])
private let goldenColumns = ["Current - Input Bias": "Current Input Bias, A", "Operating Temperature": "Operating Temperature, °C (min)", "Slew Rate": "Slew Rate, V/µs",
                             "Pitch": "Pitch, m", "Impedance": "Impedance, R", "Voltage - Rated": "Voltage Rating, V", "Bandwidth": "Bandwidth, Hz", "Q": "_Q",
                             "Capacitance": "Value, F", "Inductance": "Value, H", "Frequency": "Frequency, Hz"]
@MainActor private func swiftiumDraft(set values: [String: String] = [:], style: QuantityStyle = .init(), convention: NamingConvention = .swiftium) -> CatalogDraft {
    let d = draft(goldenColumns.values.sorted(), set: values)
    d.supplierFields = Dictionary(uniqueKeysWithValues: goldenColumns.map { (SupplierField.parameterKey($0.key), $0.value) })
    d.namingConvention = convention; d.namingStyle = style
    return d
}

/// The golden rows: converted and ticked when new; partial (a condition dropped) new but unticked, with no note; unconvertible with its reason, never tickable
/// and counted in the summary; a free column as is; "same" by value (`6.8n` against `6800 pF`). Under None every value is the supplier's text.
@MainActor @Test func swiftiumEnrichmentConvertsValues() {
    var e = swiftiumDraft(set: ["Value, F": "6.8n"]).enrichment(for: goldenPart)
    func value(_ name: String) -> SupplierEnrichment.Row? { row(e, SupplierField.parameterKey(name)) }
    #expect(value("Current - Input Bias")?.proposed == "45n" && value("Operating Temperature")?.proposed == "-40" && value("Slew Rate")?.proposed == "500m")
    #expect(value("Pitch")?.proposed == "2.54m" && value("Inductance")?.proposed == "22µ" && value("Frequency")?.proposed == "1.5K" && value("Q")?.proposed == "32 @ 7.96MHz")
    #expect(["Current - Input Bias", "Operating Temperature", "Slew Rate", "Pitch", "Q"].allSatisfy { value($0)?.state == .new && value($0)?.ticked == true && value($0)?.reason == nil })
    #expect(value("Impedance")?.proposed == "600R" && value("Impedance")?.state == .new && value("Impedance")?.tickable == true && value("Impedance")?.ticked == false && value("Impedance")?.reason == nil)
    #expect(value("Capacitance")?.state == .same && value("Capacitance")?.proposed == "6.8n")
    #expect(value("Voltage - Rated")?.state == .unconvertible && value("Voltage - Rated")?.reason == "unit mA, the column is V" && value("Voltage - Rated")?.proposed == "20 mA")
    #expect(value("Bandwidth")?.state == .unconvertible && value("Bandwidth")?.reason == "no unit given" && value("Bandwidth")?.tickable == false)
    e.setTicked(true, for: SupplierField.parameterKey("Voltage - Rated")); e.setTicked(true, for: SupplierField.parameterKey("Impedance"))
    #expect(value("Voltage - Rated")?.ticked == false && value("Impedance")?.ticked == true && !e.accepted.contains(SupplierField.parameterKey("Voltage - Rated")))
    #expect(e.summary.hasPrefix("8 new fields") && e.summary.hasSuffix(" not mapped · 2 cannot be converted") && e.count(.notMapped) == e.rows.filter { $0.state == .notMapped }.count)
    let none = swiftiumDraft(set: ["Value, F": "6.8n"], convention: .none).enrichment(for: goldenPart)
    // Under None too the same engineering value is the same (`SupplierFieldColumns.sameValue`, owner 2026-11-15): `6.8n` against the supplier's capacitance.
    #expect(row(none, SupplierField.parameterKey("Capacitance"))?.state == .same && row(none, SupplierField.parameterKey("Voltage - Rated"))?.proposed == "20 mA"
            && !none.rows.contains { $0.state == .unconvertible || $0.reason != nil })
}

/// The library's Micro and Kilo choices are what enrichment writes.
@MainActor @Test func swiftiumEnrichmentHonoursMicroAndKilo() {
    let e = swiftiumDraft(style: QuantityStyle(micro: .u, kilo: .lower)).enrichment(for: goldenPart)
    #expect(row(e, SupplierField.parameterKey("Inductance"))?.proposed == "22u" && row(e, SupplierField.parameterKey("Frequency"))?.proposed == "1.5k")
}
