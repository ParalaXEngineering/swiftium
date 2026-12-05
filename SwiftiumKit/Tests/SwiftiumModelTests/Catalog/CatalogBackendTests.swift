import Foundation
import Testing
@testable import SwiftiumModel

@Suite struct CatalogBackendTests {
    /// A request without order or paging options reads in identity order, from the first row, with no per-group cut.
    @Test func rowRequestDefaultsAreIdentityOrder() {
        let request = CatalogRowRequest(schema: "dbo", table: "Parts", limit: 10)
        #expect(request.order == .identity && request.order.column == nil && !request.order.descending)
        #expect(request.predicate == .all && request.offset == 0 && request.perGroup == nil)
    }

    /// A date column takes empty or a real calendar day as yyyy-mm-dd; a column encoded before `sourceType` existed decodes with nil.
    @Test func dateTextAndOldColumns() throws {
        for good in ["", "2026-11-24", "2024-02-29"] { #expect(CatalogColumn.isISODate(good)) }
        for bad in ["2026-13-01", "24/11/2026", "2026-02-30", "2025-02-29", "2026-1-1", " 2026-11-24"] { #expect(!CatalogColumn.isISODate(bad)) }
        let old = Data(#"{"name":"A","ordinal":1,"type":"varchar","max_length":-1,"nullable":true,"collation":"x","codepage":65001}"#.utf8)
        let column = try JSONDecoder().decode(CatalogColumn.self, from: old)
        #expect(column.sourceType == nil && !column.isDate)
        #expect(CatalogColumn(name: "D", ordinal: 1, type: "varchar", max_length: -1, nullable: true, collation: nil, codepage: nil, sourceType: "date").isDate)
    }
}
