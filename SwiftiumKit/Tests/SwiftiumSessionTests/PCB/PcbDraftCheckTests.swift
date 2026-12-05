import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumSession

/// The rule editor's Test checks a draft against the rules it would compete with once saved.
@Suite struct PcbDraftCheckTests {
    private func rule(_ index: Int, _ kind: String, priority: Int, enabled: Bool = true) -> PcbRules.Rule {
        .init(index: index, kind: kind, category: .init(kind: kind), name: "R\(index)", enabled: enabled, priority: priority, comment: "",
              scope1: "All", scope2: "All", constraints: [], raw: [])
    }

    /// Raising the third rule to first moves the others down as `rulePriority` does; lowering moves them up; other kinds and
    /// disabled rules stay out; the draft comes last, enabled or not.
    @Test func competingRulesFollowThePriorityMove() {
        let saved = [rule(0, "Clearance", priority: 1), rule(1, "Clearance", priority: 2), rule(2, "Clearance", priority: 3),
                     rule(3, "Width", priority: 1), rule(4, "Clearance", priority: 4, enabled: false)]
        var raised = saved[2]; raised.priority = 1; raised.enabled = false
        let up = PcbRuleCheck.competing(raised, among: saved)
        #expect(up.map(\.index) == [0, 1, 2] && up.map(\.priority) == [2, 3, 1] && !up[2].enabled)
        var lowered = saved[0]; lowered.priority = 3
        #expect(PcbRuleCheck.competing(lowered, among: saved).map(\.priority) == [1, 2, 3])
        #expect(PcbRuleCheck.competing(saved[1], among: saved).map(\.priority) == [1, 3, 2])
    }
}
