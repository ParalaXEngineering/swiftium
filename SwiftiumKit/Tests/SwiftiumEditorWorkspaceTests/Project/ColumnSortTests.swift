import Foundation
import AltiumFormats
import SwiftiumSession
import Testing
@testable import SwiftiumEditorWorkspace

@MainActor struct ColumnSortTests {
    private func bom(_ values: [String]) -> BomTable {
        let text = "|RECORD=BOM|VERSION=2\n" + values.indices.map { "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\P\($0)|DESIGNITEMID=P\($0)\n" }.joined()
        var table = BomTable(bom: ActiveBom(text: text), parts: nil)
        for (i, value) in values.enumerated() { table.lines[i].cells["Ref"] = value }
        return table
    }

    @Test func bomRowsKeepDocumentOrderUntilSortedThenCombineWithTheFilter() {
        let table = bom(["R10", "R2", "C1"])
        let state = BomViewState()
        #expect(state.rows(table).map { $0[cell: "Ref"] } == ["R10", "R2", "C1"])
        state.order = [KeyPathComparator(\BomTable.Line.[cell: "Ref"], comparator: .localizedStandard)]
        #expect(state.rows(table).map { $0[cell: "Ref"] } == ["C1", "R2", "R10"])
        state.order[0].order = .reverse
        #expect(state.rows(table).map { $0[cell: "Ref"] } == ["R10", "R2", "C1"])
        state.query = "R"; state.order[0].order = .forward
        #expect(state.rows(table).map { $0[cell: "Ref"] } == ["R2", "R10"])
        state.query = ""; state.order = [KeyPathComparator(\BomTable.Line.[cell: "None"], comparator: .localizedStandard)]
        #expect(state.rows(table).map { $0[cell: "Ref"] } == ["R10", "R2", "C1"])
    }

    private func matrix(_ rows: [(String, String)]) throws -> VariantMatrix {
        let parts = rows.map {
            """
            {"id":"\($0.0)","designator":"\($0.0)","comment":"","footprint":"","sheet":"","uniqueID":"","reference":"\($0.0)",
            "includedInBOM":true,"catalogKeys":[],"parameters":{},"fitting":["\($0.1)"]}
            """
        }
        return try JSONDecoder().decode(VariantMatrix.self, from: Data("{\"variants\":[],\"components\":[\(parts.joined(separator: ","))]}".utf8))
    }

    @Test func variantRowsSortByFittingTextAndAnOutOfRangeVariantDoesNotTrap() throws {
        let matrix = try matrix([("R1", "fitted"), ("R2", "notFitted"), ("R3", "alternate")])
        var state = VariantViewState(order: [KeyPathComparator(\VariantMatrix.Component.[fittingText: 0], comparator: .localizedStandard)])
        #expect(state.rows(matrix).map(\.designator) == ["R3", "R1", "R2"])
        state.order[0].order = .reverse
        #expect(state.rows(matrix).map(\.designator) == ["R2", "R1", "R3"])
        state.order = [KeyPathComparator(\VariantMatrix.Component.[fittingText: 5], comparator: .localizedStandard)]
        #expect(state.rows(matrix).count == 3 && matrix.components[0][fittingText: 5] == "")
    }
}
