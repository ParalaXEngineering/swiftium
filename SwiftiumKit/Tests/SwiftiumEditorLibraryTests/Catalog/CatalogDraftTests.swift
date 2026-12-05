import Foundation
@testable import SwiftiumEditorLibrary
import SwiftiumModel
@testable import SwiftiumSession
import Testing

@MainActor private func draft(mode: CatalogDraft.Mode = .add) -> CatalogDraft {
    let names = ["Part", "MPN", "Maker", "Qty", "LibPath", "LibRef", "FpPath", "FpRef", "Note"]
    let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: $1 == "Qty" ? "int" : "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let mappings = [("Part", "Part", true), ("MPN", "[MPN]", false), ("Maker", "Manufacturer", false), ("Qty", "Qty", false),
                    ("LibPath", "[Library Path]", false), ("LibRef", "[Library Ref]", false), ("FpPath", "[Footprint Path 2]", false), ("FpRef", "[Footprint Ref 2]", false)]
        .map { CatalogDraftMapping(column: $0.0, parameter: $0.1, isKey: $0.2) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    return CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: mode,
                        cells: [.text("R1"), .text("RC0603"), .null, .integer(5), .text("r.SchLib"), .text("RES"), .null, .null, .text("n")], mappings: mappings)
}

/// The record editor's form comes from the DbLib mappings: key, MPN and maker identify, paths and refs are models, the rest parameters.
@MainActor @Test func catalogDraftSortsMappedColumnsIntoFormSections() throws {
    let d = draft()
    #expect(d.isNew && d.isAdding && d.keyColumn == 0 && d.identification == [0, 1, 2])
    #expect(d.models == [CatalogDraftModel(kind: .symbol, title: "Symbol", item: 5, path: 4), CatalogDraftModel(kind: .footprint, title: "Footprint 2", item: 7, path: 6, slot: 2)])
    #expect(d.parameters == [3] && d.unmapped == [8] && d.title(1) == "MPN" && d.title(8) == "Note")
    #expect(d.reference(d.models[0]) == CatalogLibraryReference(kind: .symbol, path: "r.SchLib", item: "RES"))
    let key = CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: 1)
    #expect(!draft(mode: .edit(key)).isNew)
}

/// Null flags and int columns become typed cells; a non-int32 value is refused before any edit is built.
@MainActor @Test func catalogDraftCommandTypesCellsAndRefusesBadIntegers() throws {
    let d = draft()
    d.text[3] = "7"; d.nulls[8] = true
    guard case let .add(schema, table, cells) = try d.command() else { Issue.record("expected an add"); return }
    #expect(schema == "dbo" && table == "Parts" && cells[3] == .integer(7) && cells[2] == .null && cells[8] == .null && cells[0] == .text("R1"))
    d.text[3] = "seven"
    #expect(throws: CommandError.self) { try d.command() }
}

/// L7: a picked supplier part fills the bound role columns and clears their NULL flags; unbound roles, other columns and empty
/// values change nothing; the key column and int columns are never written. Nothing is committed (the draft's Save does that).
@MainActor @Test func catalogDraftFillWritesBoundRolesOnly() throws {
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603FR-0710KL", description: "RES 10K 1%",
                            datasheetURL: "https://example.com/ds.pdf", rawLifecycle: "Not Recommended for New Designs")
    let d = draft()
    #expect(d.fill(from: part) == [1, 2] && d.suggested == [1, 2])
    #expect(d.text[1] == "RC0603FR-0710KL" && d.text[2] == "Yageo" && !d.nulls[2])
    #expect(d.text[0] == "R1" && d.text[3] == "5" && d.nulls[6] && d.text[8] == "n")
    #expect(d.fill(from: part).isEmpty && d.suggested == [1, 2])
    var blank = part; blank.manufacturer = ""
    d.nulls[2] = true
    #expect(d.fill(from: blank).isEmpty && d.nulls[2])

    // Key bound to the MPN role, Description, Datasheet and Lifecycle bound, Manufacturer on an int column.
    let names = ["MPN", "Desc", "Sheet", "Life", "Maker"]
    let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: $1 == "Maker" ? "int" : "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let mappings = [("MPN", "Manufacturer Part Number", true), ("Desc", "[Description]", false), ("Sheet", "Datasheet", false),
                    ("Life", "Lifecycle", false), ("Maker", "Manufacturer", false)].map { CatalogDraftMapping(column: $0.0, parameter: $0.1, isKey: $0.2) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let keyed = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .edit(CatalogRecordKey(catalog: base.catalogID, schema: "dbo", table: "Parts", row: 1)),
                             cells: [.text("OLD"), .null, .null, .null, .integer(3)], mappings: mappings)
    #expect(keyed.fill(from: part) == [1, 2, 3])
    #expect(keyed.text == ["OLD", "RES 10K 1%", "https://example.com/ds.pdf", "NRND", "3"] && keyed.nulls == [false, false, false, false, false])
}

/// 3.4 (owner Q9): Supplier and Supplier Part Number land in the pair holding the provider, else the first empty pair, else the mapped one; the name follows
/// the number and a cell already naming the provider is kept as spelt.
@MainActor @Test func catalogDraftFillWritesTheSupplierPair() {
    let names = ["Part", "Supplier 1", "Supplier Part Number 1", "Supplier 2", "Supplier Part Number 2"]
    func make(_ cells: [CatalogCell]) -> CatalogDraft {
        let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
        let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
        let d = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: cells, mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)])
        d.supplierFields = ["supplierName": "Supplier 1", "supplierPartNumber": "Supplier Part Number 1"]
        return d
    }
    let part = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "X", description: "", supplierPartNumber: "296-X")
    // Pair 1 holds Mouser: DigiKey goes to the empty pair 2.
    let d = make([.text("R1"), .text("Mouser"), .text("595-X"), .null, .null])
    #expect(d.fill(from: part) == [3, 4] && d.text[3] == "DigiKey" && d.text[4] == "296-X" && d.text[1] == "Mouser")
    // Pair 2 names Digi-Key already: the number lands there and the name is kept as spelt.
    let held = make([.text("R1"), .text("Mouser"), .text("595-X"), .text("Digi-Key"), .text("OLD")])
    #expect(held.fill(from: part) == [4] && held.text[3] == "Digi-Key" && held.text[4] == "296-X")
    // No pair names it and none is empty: the mapped pair takes it.
    let full = make([.text("R1"), .text("Mouser"), .text("595-X"), .text("LCSC"), .text("C1")])
    #expect(full.fill(from: part) == [1, 2] && full.text[1] == "DigiKey" && full.text[2] == "296-X")
    // Without a supplier part number nothing of the pair is written; the name never goes alone, it follows the accepted number.
    let bare = make([.text("R1"), .null, .null, .null, .null])
    #expect(bare.fill(from: SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "X", description: "")).isEmpty)
    #expect(bare.fill(from: part, accepted: ["supplierName"]).isEmpty && bare.fill(from: part, accepted: ["supplierPartNumber"]) == [1, 2])
    // The pairs of a table, by n; a lone number column or a DbLib label counts too.
    #expect(SupplierPair.pairs(["Supplier Part Number 2", "Supplier 1", "SPN", "Supplier 2", "Supplier Part Number 1"], labels: [:]).map(\.supplier) == ["Supplier 1", "Supplier 2"])
    #expect(SupplierPair.pairs(["A", "B"], labels: ["A": "Supplier 1", "B": "Supplier Part Number 1"]).map(\.number) == ["B"])
    #expect(SupplierPair.names("Digi-Key Electronics", .digikey) && SupplierPair.names("DIGIKEY", .digikey) && !SupplierPair.names("Mouser", .digikey) && !SupplierPair.names(nil, .mouser))
}

/// L7: unmapped columns named like a role fill as implicit parameters (explicit mappings win); a known lifecycle also stamps
/// Lifecycle Checked with the injected day; Unknown only over an empty Lifecycle, or a table without a Lifecycle column, stamps nothing.
@MainActor @Test func catalogDraftFillUsesImplicitRoleColumnsAndStampsLifecycleChecked() throws {
    let names = ["Part", "Lifecycle", "Lifecycle Checked", "Other"]
    let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    func make(_ columns: [CatalogColumn]) -> CatalogDraft {
        CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add,
                     cells: columns.map { _ in .null }, mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)])
    }
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
    let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 12)))
    var part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X", description: "", rawLifecycle: "Obsolete")
    let d = make(columns)
    #expect(d.roleColumn(.lifecycle) == nil)
    #expect(d.fill(from: part, today: day) == [1, 2] && d.suggestedExtras == [1, 2])
    #expect(d.text[1] == "Obsolete" && d.text[2] == "2026-11-03" && d.nulls[3])
    d.text[2] = "2026-01-01"
    #expect(d.fill(from: part, today: day) == [2] && d.text[2] == "2026-11-03" && d.suggestedExtras == [1, 2])

    part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X", description: "", rawLifecycle: "something new")
    let unknown = make(columns)
    // Owner 2026-11-03: Unknown fills an empty Lifecycle (NULL or empty text) and stamps the date, but never overwrites a known value.
    #expect(unknown.fill(from: part, today: day) == [1, 2] && unknown.text[1] == "Unknown" && unknown.text[2] == "2026-11-03")
    let emptyText = make(columns)
    emptyText.text[1] = ""; emptyText.nulls[1] = false
    #expect(emptyText.fill(from: part, today: day) == [1, 2] && emptyText.text[1] == "Unknown")
    let known = make(columns)
    known.text[1] = "Active"; known.nulls[1] = false; known.text[2] = "2026-01-01"; known.nulls[2] = false
    #expect(known.fill(from: part, today: day).isEmpty && known.text[1] == "Active" && known.text[2] == "2026-01-01")
    part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X", description: "", rawLifecycle: "Obsolete")
    let noLifecycle = make([columns[0], columns[2]])
    #expect(noLifecycle.fill(from: part, today: day).isEmpty)
}

/// An explicit mapping of a role's name beats an unmapped same-name column (as `CatalogRoles.bindings`).
@MainActor @Test func catalogDraftFillPrefersExplicitRoleMapping() {
    let columns = ["Part", "Stat", "Lifecycle"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let d = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: columns.map { _ in .null },
                         mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true), CatalogDraftMapping(column: "Stat", parameter: "Lifecycle", isKey: false)])
    let part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X", description: "", rawLifecycle: "Obsolete")
    #expect(d.fill(from: part) == [1] && d.nulls[2])
}

/// Lifecycle and Lifecycle Checked mapped to one column: neither is written (a known lifecycle must not be overwritten by the date), and the draft says so.
@MainActor @Test func catalogDraftFillRefusesRolesSharingOneColumn() {
    let columns = ["Part", "Stat"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let d = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: [.null, .text("Active")],
                         mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true), CatalogDraftMapping(column: "Stat", parameter: "Lifecycle", isKey: false),
                                    CatalogDraftMapping(column: "Stat", parameter: "Lifecycle Checked", isKey: false)])
    let part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X", description: "", rawLifecycle: "Obsolete")
    #expect(d.fill(from: part).isEmpty && d.text[1] == "Active" && d.error != nil)
}

@MainActor private func sharedDraft(_ mappings: [(String, String)], cells: [CatalogCell]) -> CatalogDraft {
    let columns = ["Part", "A", "B"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    return CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: cells,
                        mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)] + mappings.map { CatalogDraftMapping(column: $0.0, parameter: $0.1, isKey: false) })
}

/// Lifecycle sharing a column with the MPN: both are skipped and keep their values, and the draft says so.
@MainActor @Test func catalogDraftFillSkipsLifecycleSharingAColumnWithMPN() {
    let d = sharedDraft([("A", "Lifecycle"), ("A", "MPN"), ("B", "Manufacturer")], cells: [.null, .text("keep"), .null])
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "X1", description: "", rawLifecycle: "Obsolete")
    #expect(d.fill(from: part) == [2] && d.text[1] == "keep" && d.error != nil)
}

/// Manufacturer and Lifecycle share a column and the supplier lifecycle is Unknown: the known lifecycle is not overwritten by the manufacturer.
@MainActor @Test func catalogDraftFillKeepsKnownLifecycleSharedWithManufacturer() {
    let d = sharedDraft([("A", "Lifecycle"), ("A", "Manufacturer"), ("B", "Lifecycle Checked")], cells: [.null, .text("Active"), .text("2026-01-01")])
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "X1", description: "", rawLifecycle: "something new")
    #expect(d.fill(from: part).isEmpty && d.text[1] == "Active" && d.text[2] == "2026-01-01" && d.error != nil)
}

/// Lifecycle Checked is stamped only when the lifecycle is written: a skipped (shared) lifecycle stamps no date.
@MainActor @Test func catalogDraftFillStampsNoDateWhenLifecycleIsSkipped() {
    let d = sharedDraft([("A", "Lifecycle"), ("A", "Description"), ("B", "Lifecycle Checked")], cells: [.null, .text("x"), .null])
    let part = SupplierPart(provider: .mouser, manufacturer: "", manufacturerPartNumber: "X1", description: "d", rawLifecycle: "Obsolete")
    #expect(d.fill(from: part).isEmpty && d.nulls[2] && d.text[1] == "x")
}

/// A column carrying any key mapping is never filled on an existing record, not only the first one; a new record takes the MPN into its key column.
@MainActor @Test func catalogDraftFillSkipsEveryKeyMappedColumn() {
    let columns = ["Part", "A", "B"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let mappings = [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true), CatalogDraftMapping(column: "A", parameter: "Part2", isKey: true),
                    CatalogDraftMapping(column: "A", parameter: "MPN", isKey: false), CatalogDraftMapping(column: "B", parameter: "Manufacturer", isKey: false)]
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "X1", description: "", rawLifecycle: "Active")
    let edit = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .edit(CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: 1)),
                            cells: [.null, .text("k2"), .null], mappings: mappings)
    #expect(edit.fill(from: part) == [2] && edit.text[1] == "k2")
    let add = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: [.null, .text("k2"), .null], mappings: mappings)
    #expect(add.fill(from: part) == [1, 2] && add.text[1] == "X1")
}

/// A new record whose MPN column is the table's key: the pick fills it as a supplier suggestion and it stays editable; an existing record's fill leaves it.
@MainActor @Test func catalogDraftPickFillsMpnKeyOfNewRecord() {
    let columns = ["MPN", "Maker"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let mappings = [CatalogDraftMapping(column: "MPN", parameter: "[MPN]", isKey: true), CatalogDraftMapping(column: "Maker", parameter: "Manufacturer", isKey: false)]
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "X1", description: "", rawLifecycle: "Active")
    let add = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: [.null, .null], mappings: mappings)
    add.pick(part)
    #expect(add.text[0] == "X1" && !add.nulls[0] && add.suggested.contains(0))
    add.text[0] = "Y"
    #expect(add.text[0] == "Y")
    let edit = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .edit(CatalogRecordKey(catalog: UUID(), schema: "dbo", table: "Parts", row: 1)),
                            cells: [.text("K"), .null], mappings: mappings)
    edit.fill(from: part)
    #expect(edit.text[0] == "K" && !edit.suggested.contains(0))
}

/// Naming plan 3.2: under Swiftium the fill writes the notation into quantity columns, nothing for an unconvertible value, the text as is into a free
/// column, and leaves a cell equal by value as it is. Under None it writes the supplier's text.
@MainActor @Test func catalogDraftFillConvertsUnderSwiftium() {
    let names = ["Part", "Value, F", "Value, R", "Voltage Rating, V", "_Q"]
    let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let part = SupplierPart(provider: .mouser, manufacturer: "Yageo", manufacturerPartNumber: "RC0603", description: "RES",
                            parameters: ["Capacitance": "10000 pF", "Resistance": "383 kOhms", "Voltage": "20 mA", "Q": "32 @ 7.96MHz"])
    func draft(_ convention: NamingConvention) -> CatalogDraft {
        let d = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add,
                             cells: [.text("R1"), .null, .text("383000R"), .null, .null], mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)])
        d.supplierFields = ["parameter:Capacitance": "Value, F", "parameter:Resistance": "Value, R", "parameter:Voltage": "Voltage Rating, V", "parameter:Q": "_Q"]
        d.namingConvention = convention
        return d
    }
    let d = draft(.swiftium)
    #expect(d.fill(from: part) == [1, 4])
    #expect(d.text[1] == "10n" && d.text[2] == "383000R" && d.nulls[3] && d.text[4] == "32 @ 7.96MHz")
    let none = draft(.none)
    #expect(none.fill(from: part) == [1, 2, 3, 4] && none.text[1] == "10000 pF" && none.text[3] == "20 mA")
}

/// P1 (owner 2026-11-22): with only the supplier part number mapped, its own pair's Supplier column takes the provider's name (DigiKey was shown generic).
@MainActor @Test func catalogDraftFillNamesTheSupplierFromTheNumbersPair() {
    let names = ["Part", "Supplier 2", "Supplier Part Number 2"]
    let columns = names.enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 64, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let d = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: [.text("R1"), .null, .null],
                         mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)])
    d.supplierFields = ["supplierPartNumber": "Supplier Part Number 2"]
    let part = SupplierPart(provider: .digikey, manufacturer: "M", manufacturerPartNumber: "X", description: "", supplierPartNumber: "296-X")
    #expect(d.fill(from: part) == [1, 2] && d.text[1] == "DigiKey" && d.text[2] == "296-X")
}
