import Foundation
import SwiftiumModel
import SwiftiumSession

/// What the Layer Stack tab reads from the board: the Board6 stack and the Rules6 rules that link an impedance profile.
public struct StackupContent: Sendable {
    public var stack: PcbLayerStack
    /// Rules carrying `IMPEDANCEPROFILEID`.
    public var profileRules: [PcbRules.Rule]
    /// PlaneClearance and BackDrilling rules (the Drills page).
    public var drillRules: [PcbRules.Rule] = []
    /// From a standalone stackup file (a template's), not a board: the Drills page words it without the board's vias.
    public var isStackupFile = false
    public init(stack: PcbLayerStack, profileRules: [PcbRules.Rule], drillRules: [PcbRules.Rule] = [], isStackupFile: Bool = false) {
        self.stack = stack; self.profileRules = profileRules; self.drillRules = drillRules; self.isStackupFile = isStackupFile
    }
}
