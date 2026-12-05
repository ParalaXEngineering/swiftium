import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The Test block's state: not run, running, or one result with the draft and board version it tested.
public enum RuleCheckState: Equatable {
    case idle, running
    case done(PcbRuleCheck.Result, tested: RuleDraft, version: VersionToken)

    /// Why a result no longer describes the draft on the board shown; nil when it does (or there is none).
    public func stale(_ draft: RuleDraft, version: VersionToken?) -> String? {
        guard case .done(_, let tested, let checked) = self else { return nil }
        if tested != draft { return "The rule changed since this test; Test again." }
        if checked != version { return "The board changed since this test; Test again." }
        return nil
    }
}
