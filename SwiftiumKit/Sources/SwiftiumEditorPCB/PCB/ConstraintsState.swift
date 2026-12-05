import Foundation
import SwiftiumModel
import SwiftiumSession

/// The Constraint Manager's view state, kept by the shell so the selection bar, the Layer Stack and the navigator can drive it.
public struct ConstraintsState: Equatable {
    public enum Page: String, CaseIterable, Sendable { case byObject = "By Object", byRule = "By Rule" }
    /// The navigator's Net Classes / Differential Pairs rows: By Object showing only those rows.
    public enum Focus: String, Sendable { case classes = "Net Classes", pairs = "Differential Pairs" }
    public struct CellRef: Hashable, Sendable {
        public var row: String, column: String
        public init(row: String, column: String) { self.row = row; self.column = column }
    }
    public var page = Page.byRule
    public var domain = PcbConstraintView.Domain.physical
    public var cell: CellRef?
    /// The By Rule selection (a `PcbRules.Rule.ID`).
    public var rule: Int?
    /// The By Rule category (`ConstraintFacts.Category.id`); nil: the selected rule's, else the first with rules.
    public var category: String?
    public var focus: Focus?
    /// The header's filter (nets, classes and pairs; rule names and scopes in By Rule).
    public var query = ""
    public init() {}

    /// A press on a By Object cell or a By Rule row selects it and drops the other kind's selection.
    public mutating func select(cell ref: CellRef) { cell = ref; rule = nil }
    public mutating func select(rule id: Int) { rule = id; cell = nil }
    /// A jump to By Rule on a rule: the destination's filter is cleared so the rule is listed.
    public mutating func show(rule id: Int) { page = .byRule; rule = id; category = nil; cell = nil; query = "" }
    /// A jump to By Object on a cell: filter and focus cleared so its row is shown (its folded ancestors open).
    public mutating func show(cell ref: CellRef, in domain: PcbConstraintView.Domain) { page = .byObject; self.domain = domain; cell = ref; focus = nil; query = "" }
    /// The navigator's Net Classes / Differential Pairs rows.
    public mutating func show(_ focus: Focus) { page = .byObject; self.focus = focus; query = "" }
}
