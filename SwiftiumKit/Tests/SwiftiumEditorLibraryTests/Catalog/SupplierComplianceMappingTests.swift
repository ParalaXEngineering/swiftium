import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import Testing
@testable import SwiftiumEditorLibrary

private let part = SupplierPart(provider: .digikey, manufacturer: "Texas Instruments", manufacturerPartNumber: "TXB0106RGYR", description: "IC",
                                parameters: ["ECCN": "EAR99"], rohs: "ROHS3 Compliant", reach: "REACH Unaffected")

/// The owner's columns (`ROHS`, `REACH`) and common spellings get RoHS and REACH as suggestions; the values are the normalized ones.
@Test func complianceColumnsAreSuggestedByName() {
    func proposed(_ targets: [String]) -> [String: String] { SupplierFieldColumns(base: [:], overrides: [:], targets: targets).proposed(parameters: Array(part.parameters.keys)) }
    #expect(proposed(["ROHS", "REACH"]) == ["rohs": "ROHS", "reach": "REACH"])
    #expect(proposed(["RoHS", "Reach"]) == ["rohs": "RoHS", "reach": "Reach"])
    #expect(proposed(["RoHS Status", "REACH SVHC"]) == ["rohs": "RoHS Status", "reach": "REACH SVHC"])
    #expect(proposed(["Environmental Status", "_REACH_Status"]) == ["rohs": "Environmental Status", "reach": "_REACH_Status"])
    #expect(SupplierField.value(for: "rohs", in: part, day: "")?.text == "RoHS Compliant" && SupplierField.value(for: "reach", in: part, day: "")?.text == "REACH Unaffected")
}

/// With the columns present, the enrichment rows put RoHS and REACH in them (suggested), not among the attributes with no column.
@MainActor @Test func complianceRowsLandInTheirColumns() {
    let columns = ["Part", "Manufacturer", "ROHS", "REACH"].enumerated().map { CatalogColumn(name: $1, ordinal: $0, type: "nvarchar", max_length: 255, nullable: true, collation: nil, codepage: nil) }
    let base = CatalogSnapshot(catalogID: UUID(), document: DocumentID(), version: VersionToken(1), incarnation: UUID())
    let draft = CatalogDraft(base: base, table: CatalogTable(schema: "dbo", name: "Parts", columns: columns), mode: .add, cells: columns.map { _ in .null },
                             mappings: [CatalogDraftMapping(column: "Part", parameter: "Part", isKey: true)])
    let rows = draft.enrichment(for: part).rows
    let rohs = rows.first { $0.id == "rohs" }, reach = rows.first { $0.id == "reach" }
    #expect(rohs?.column == "ROHS" && rohs?.proposed == "RoHS Compliant" && rohs?.suggested == true)
    #expect(reach?.column == "REACH" && reach?.proposed == "REACH Unaffected" && reach?.suggested == true)
}
