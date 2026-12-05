import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// A BOM tab's filter and (iPad) row selection mode, shared by the window toolbar (`BomToolbar`) and the table.
@MainActor @Observable public final class BomViewState {
    public var query = ""
    /// The table's column sort; empty keeps the BomDoc's line order until the first header click.
    public var order: [KeyPathComparator<BomTable.Line>] = []
    /// One-shot (the Design Probe's BOM card): a line to select and scroll to the centre once the table has it (a live line
    /// arrives with the join); cleared when done.
    public var reveal: BomTable.Line.ID?
    #if os(iOS)
    /// The table's row selection mode (iOS `EditMode.active`); the app view maps it to `EditMode`.
    public var editing = false
    #endif
    public init() {}

    /// The filtered lines in the chosen sort order (view-free, so `body` never sorts).
    public func rows(_ table: BomTable) -> [BomTable.Line] { table.filteredLines(query).sorted(using: order) }
}
