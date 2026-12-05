import Foundation
import SwiftiumDerived
import SwiftiumSession

/// The words of one check result: what was tested, the violations (a partial count always says partial), the status chip and
/// the backend's reasons.
public struct RuleCheckFacts: Equatable {
    public var testedLabel: String, tested: String, violations: String, status: String
    public var reasons: [String]
    public var ok: Bool?

    /// Names of the pours whose copper changed since the file was opened (`PcbRepour`); the check reads them as last poured.
    public var repour: [String] = []
    public var repourLine: String? { repour.isEmpty ? nil : "Needs repour: \(repour.joined(separator: ", ")). The check reads their copper as last poured." }

    public init(_ result: PcbRuleCheck.Result, repour names: [String] = []) {
        self.init(kind: result.kind, status: result.status, tested: PcbRuleCheck.unary(result.kind) ? result.objectsTested : result.pairsTested,
                  violations: result.violationCount, shown: result.violations.count)
        repour = names
    }
    /// `shown` is the details kept (the worst `PcbRuleCheck.violationCap`): fewer than `n` says "500 of N shown".
    public init(kind: String, status: PcbRuleCheck.Status, tested count: Int, violations n: Int, shown: Int? = nil) {
        let of = shown.map { $0 < n ? " · \($0.formatted()) of \(n.formatted()) shown" : "" } ?? ""
        testedLabel = PcbRuleCheck.unary(kind) ? "Objects tested" : "Pairs tested"
        switch status {
        case .checked:
            tested = count.formatted(); violations = n.formatted() + of; self.status = "Exact"; reasons = []; ok = n == 0
        case .partial(let reason):
            tested = count.formatted(); violations = n.formatted() + of + " · partial"; self.status = "Partial"
            reasons = reason.components(separatedBy: "; "); ok = nil
        case .notChecked(let reason):
            tested = "—"; violations = "—"; self.status = "Not checked"; reasons = [reason]; ok = nil
        }
    }
}
