import Foundation
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorLibrary

/// A capacitor table like the owner's PAS_CAPC (the SQLPerfProbe generator's 31 columns): suppliers, links, a datasheet, a range
/// pair, values with units, NULLs and empty strings. Generated values only.
private func capacitorSnapshot(rows: Int, serial: UInt64 = 1) -> CatalogTableSnapshot {
    let names = ["Manufacturer Part Number", "Description", "Library Ref", "Library Path", "Footprint Ref 1", "Footprint Path 1",
                 "Value, F", "Voltage, V", "_Tolerance", "_Temperature Coefficient", "Case", "Manufacturer", "Lifecycle Status", "Datasheet",
                 "Supplier 1", "Supplier Part Number 1", "Supplier 2", "Supplier Part Number 2", "Supplier 3", "Supplier Part Number 3",
                 "ComponentLink1Description", "ComponentLink1URL", "ComponentLink2Description", "ComponentLink2URL",
                 "Height, mm", "Mounting Type", "Operating Temperature, °C (min)", "Operating Temperature, °C (max)", "Package", "Stock", "Comment"]
    let values = ["1pF", "100nF", "10uF", "4.7uF", "*", "NULL"], volts = ["6.3V", "16V", "50V"], cases = ["0402", "0603", "1206"]
    let catalog = UUID()
    let records = (0..<rows).map { n -> CatalogRecord in
        let c = cases[n % 3], mpn = "GRM\(c)X7R\(n)"
        func t(_ s: String?) -> CatalogCell { s.map(CatalogCell.text) ?? .null }
        let cells: [CatalogCell] = [
            t(mpn), t("CAP CER \(values[n % 6]) \(c)"), t("CAP"), t("Symbols/Passives.SchLib"), t("C\(c)"), t("Footprints/Passives.PcbLib"),
            t(values[n % 6]), t(volts[n % 3]), t(["±5%", "±10%"][n % 2]), t("X7R"), t(c), t(["Murata", "TDK"][n % 2]), t(["Active", "NRND"][n % 2]),
            n % 7 == 0 ? .null : t("https://example.com/datasheets/\(mpn).pdf"),
            t("DigiKey"), t("\(n)-\(mpn)-ND"), t("Mouser"), n % 5 == 0 ? t("-") : t("81-\(mpn)"), n % 3 == 0 ? t("Farnell") : .null, n % 3 == 0 ? t("\(1_000_000 + n)") : .null,
            t("Datasheet"), t("https://example.com/d/\(mpn).pdf"), n % 2 == 0 ? t("RoHS") : .null, n % 2 == 0 ? t("https://example.com/rohs/\(n).png") : t(""),
            t(String(format: "%.2f", 0.3 + Double(n % 20) / 10)), t("SMD"), t("-55"), t(["85", "125"][n % 2]), t(c), .integer(Int32(n * 13 % 1000)), t(n % 4 == 0 ? "generic" : ""),
        ]
        return CatalogRecord(key: .init(catalog: catalog, schema: "dbo", table: "PAS_CAPC", row: Int64(n + 1)), cells: cells)
    }
    return CatalogTableSnapshot(serial: serial, columns: names, records: records)
}

/// The Records columns of that table as the probe builds them (the key column is the Key column, not a table column).
private func recordColumns(_ snapshot: CatalogTableSnapshot) -> [CatalogTableColumn] {
    CatalogTableColumn.merged(snapshot.columns.enumerated().compactMap { index, name in
        name == "Manufacturer Part Number" ? nil : CatalogTableColumn(id: index, title: name, header: name, isLifecycle: name == "Lifecycle Status")
    })
}

/// Plan A3 equivalence: every display-table cell is what the per-cell functions return (plain cells their `content`, merged cells the
/// folded one line of their `contents`), and each column computed once per distinct value.
@Test func displayTableCellsEqualThePerCellFunctions() throws {
    let snapshot = capacitorSnapshot(rows: 240), columns = recordColumns(snapshot)
    #expect(columns.contains { $0.merge == .supplier })
    #expect(columns.contains { $0.merge == .link })
    #expect(columns.contains { $0.merge == .range })
    let table = CatalogDisplayTable(snapshot, columns: columns.map(\.displayColumn))
    #expect(table.serial == 1)
    for record in snapshot.records {
        // As `CatalogTableRow.cell` reads a record.
        func read(_ index: Int) -> CatalogCell { record.cells.indices.contains(index) ? record.cells[index] : .null }
        for column in columns {
            let cell = try #require(table.cell(record.key, column.id))
            if column.merge == nil {
                #expect(cell == CatalogDisplayCell(column.content(read(column.id))))
            } else {
                #expect(cell == CatalogDisplayCell(folded: column.contents(read)))
            }
        }
    }
    #expect(table.distinct < snapshot.records.count * columns.count / 2)
    // Another record or a column it was not built for: nil (the cell computes itself).
    #expect(table.cell(.init(catalog: UUID(), schema: "dbo", table: "PAS_CAPC", row: 1), columns[0].id) == nil)
    #expect(table.cell(snapshot.records[0].key, 999) == nil)
}

/// Folded Suppliers / Documents cells are one line: "first entry +n", every entry in the tooltip and in `entries` (the Mac icons).
@Test func foldedDisplayCellIsOneLineWithTheListInItsTooltip() throws {
    let entries: [CatalogTableColumn.Content] = [.supplier(name: "DigiKey", part: "296-1"), .supplier(name: "Mouser", part: "595-1")]
    let two = CatalogDisplayCell(folded: entries)
    #expect(two.content == .supplier(name: "DigiKey", part: "296-1") && two.more == 1 && two.entries == entries)
    #expect(two.text == "DigiKey 296-1 +1" && two.help == "DigiKey 296-1\nMouser 595-1")
    let url = try #require(URL(string: "https://example.com/d.pdf"))
    let one = CatalogDisplayCell(folded: [.link(label: "Datasheet", url: url)])
    #expect(one.text == "Datasheet" && one.help == "Datasheet" && one.more == 0 && one.entries == [.link(label: "Datasheet", url: url)])
    let none = CatalogDisplayCell(folded: [])
    #expect(none.content == .text("") && none.text.isEmpty && none.help.isEmpty && none.entries.isEmpty)
    #expect(CatalogDisplayCell(.link(label: "Datasheet", url: url)).help == url.absoluteString)
    #expect(CatalogDisplayCell(.link(label: "Datasheet", url: url)).entries.isEmpty)
    #expect(CatalogDisplayCell(.text("16 V")).text == "16 V" && CatalogDisplayCell(.text("16 V")).help == "16 V")
    // From the generated table: row 3 has three suppliers (Farnell every third row).
    let snapshot = capacitorSnapshot(rows: 4), columns = recordColumns(snapshot)
    let suppliers = try #require(columns.first { $0.merge == .supplier })
    let table = CatalogDisplayTable(snapshot, columns: columns.map(\.displayColumn))
    let cell = try #require(table.cell(snapshot.records[3].key, suppliers.id))
    #expect(cell.text == "DigiKey 3-GRM0402X7R3-ND +2" && cell.help == "DigiKey 3-GRM0402X7R3-ND\nMouser 81-GRM0402X7R3\nFarnell 1000003")
    #expect(cell.entries.map(\.spoken) == ["DigiKey 3-GRM0402X7R3-ND", "Mouser 81-GRM0402X7R3", "Farnell 1000003"])
}

/// Plan A3 work count: one display table per table snapshot. Keystrokes reuse it (only the shown rows change); a new snapshot
/// (Refresh) builds one again.
@MainActor @Test func recordsDisplayTableIsBuiltOncePerSnapshot() async throws {
    let url = try CatalogFixture.make(extraRows: 250)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = CatalogViewModel(url: url, store: DocumentStore(), scopes: SecurityScopes())
    await browser.load()
    try await displayWait { !browser.isSearching && browser.displayTable != nil }
    let first = try #require(browser.displayTable)
    #expect(browser.displayTableBuilds == 1)
    let row = try #require(browser.tableRows.first), column = try #require(browser.tableColumns.first)
    #expect(browser.displayCell(row, column) == column.displayCell(row.cell))
    let start = ContinuousClock.now
    for text in ["P", "PA", "PART-1", ""] {
        browser.query = text
        try await displayWait { !browser.isSearching && browser.query == text }
    }
    let keystrokes = browser.displayTableBuilds - 1
    #expect(browser.displayTable === first)
    try await #require(browser.session).refresh()
    browser.search(debounce: false)
    try await displayWait { !browser.isSearching && browser.displayTable != nil && browser.displayTable !== first }
    #expect(try #require(browser.displayTable).serial != first.serial)
    let snapshots = browser.displayTableBuilds - 1 - keystrokes
    PerfBaseline.check("display-table-build", .interactive, ContinuousClock.now - start,
                       ["catalog.displayBuilds.keystroke": keystrokes, "catalog.displayBuilds.snapshot": snapshots])
    #expect(await browser.close())
}

@MainActor private func displayWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
