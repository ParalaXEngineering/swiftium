import Foundation
import Testing
import SwiftiumModel
@testable import SwiftiumEditorLibrary

@Suite struct PartCategoryIDSettingsTests {
    /// No schema or table spelling (separators, empty, absent) names another table's key.
    @Test func settingsKeysAreDistinctPerTable() {
        let url = URL(filePath: "/tmp/lib.dblib")
        let keys = [PartCategoryID(source: url), .init(source: url, schema: "", table: ""), .init(source: url, schema: "a", table: "b.c"),
                    .init(source: url, schema: "a.b", table: "c")].map { $0.settingsKey("sort") }
        #expect(Set(keys).count == keys.count && keys.allSatisfy { $0.hasPrefix("sort.") })
    }
}
