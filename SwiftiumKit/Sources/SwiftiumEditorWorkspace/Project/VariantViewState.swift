import Foundation
import SwiftiumSession

/// Per-project UI state, independent of document versions and compiled snapshots.
public struct VariantViewState {
    public var selection: VariantMatrix.Component.ID?
    public var filter = ""
    public var differencesOnly = false
    public var order = [KeyPathComparator(\VariantMatrix.Component.designator, comparator: .localizedStandard)]
    public var scrollAnchor: VariantMatrix.Component.ID?
    public var initialized = false
    /// One-shot: a row to scroll to the centre once the table is shown (BOM Show in Variants); cleared when done.
    public var reveal: VariantMatrix.Component.ID?
    /// Title of the open variant name prompt ("New Variant", "Rename Variant", "Duplicate Variant"); nil: no prompt.
    /// Held here so a toolbar command can open it; `variantName` is its text field.
    public var nameAction: String?
    public var variantName = ""
    public init(selection: VariantMatrix.Component.ID? = nil, filter: String = "", differencesOnly: Bool = false,
                order: [KeyPathComparator<VariantMatrix.Component>] = [KeyPathComparator(\VariantMatrix.Component.designator, comparator: .localizedStandard)],
                scrollAnchor: VariantMatrix.Component.ID? = nil, initialized: Bool = false, reveal: VariantMatrix.Component.ID? = nil) {
        self.selection = selection; self.filter = filter; self.differencesOnly = differencesOnly; self.order = order
        self.scrollAnchor = scrollAnchor; self.initialized = initialized; self.reveal = reveal
    }

    public func rows(_ matrix: VariantMatrix) -> [VariantMatrix.Component] {
        matrix.components.filter {
            $0.id == selection || ((!differencesOnly || $0.differs) &&
                (filter.isEmpty || $0.designator.localizedCaseInsensitiveContains(filter) || $0.comment.localizedCaseInsensitiveContains(filter)))
        }.sorted(using: order)
    }
}
