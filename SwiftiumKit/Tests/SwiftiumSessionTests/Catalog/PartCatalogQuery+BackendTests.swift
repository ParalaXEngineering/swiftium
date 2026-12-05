import Testing
import SwiftiumModel
@testable import SwiftiumSession

@Suite struct PartCatalogQueryBackendTests {
    /// The parallel parse keeps the input order across chunk boundaries (4,096) and gives an unparsable value no number.
    @Test func parsedKeepsOrderAndNumbers() {
        let values: [CatalogCell] = (0..<5000).map { .text("\($0 + 1)k") } + [.text("n/a")]
        let entries = PartBackendQuery.parsed(values)
        #expect(entries.map(\.value) == values)
        #expect(entries[0].number == 1000 && entries[4999].number == 5_000_000 && entries[5000].number == nil)
    }
}
