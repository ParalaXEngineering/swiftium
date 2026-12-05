import Foundation
import SwiftiumModel
import SwiftiumSession

extension PartCategoryID {
    /// An app-preferences key per table: the components JSON-encoded, so no schema or table spelling (with separators, empty or absent)
    /// names another table. Place Part's view and the Records sort share it.
    public func settingsKey(_ prefix: String) -> String {
        let parts: [String?] = [DocumentStore.locator(source.path), schema, table]
        return prefix + "." + String(decoding: (try? JSONEncoder().encode(parts)) ?? Data(), as: UTF8.self)
    }
}
