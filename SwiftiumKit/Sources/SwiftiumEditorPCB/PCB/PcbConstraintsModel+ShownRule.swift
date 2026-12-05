import Foundation

extension PcbConstraintsModel {
    /// Show on board: the rule and pane whose matches a PCB tab of this board shows, for its bar.
    /// What the PCB tab's Show bar names: a rule's pane, or (`stack`) a Layer Stack via type, whose Back returns to the stack.
    public struct ShownRule: Equatable {
        public var rule: String, pane: String, stack = false
        public init(rule: String, pane: String, stack: Bool = false) { self.rule = rule; self.pane = pane; self.stack = stack }
    }
}
