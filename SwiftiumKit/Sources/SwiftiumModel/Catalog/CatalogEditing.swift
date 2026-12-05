import Foundation

/// Codable edits are shared by the UI and headless scripts (catalog-script JSON). Each targets a row by key with the cells it was read
/// with (`prior`): the backend refuses the whole edit when the row changed since. Association fields use the ordinary ordered source
/// columns; no mappings or association slots are synthesized.
public enum CatalogEdit: Codable, Sendable {
    case add(schema: String, table: String, cells: [CatalogCell])
    case edit(key: CatalogRecordKey, prior: [CatalogCell], cells: [CatalogCell])
    /// Nil cells: the source row as read by key.
    case duplicate(key: CatalogRecordKey, cells: [CatalogCell]?)
    case delete(key: CatalogRecordKey, prior: [CatalogCell])
    case association(key: CatalogRecordKey, prior: [CatalogCell], kind: CatalogLibraryReference.Kind, index: Int, path: CatalogCell, item: CatalogCell)
    /// Appends a nullable text column to one table; every row of it gets NULL. Alone in its `apply` call: it is a history barrier.
    case addColumn(schema: String, table: String, name: String)
}
