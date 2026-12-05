import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct RuleDialogFactsTests {
    private let us = Locale(identifier: "en_US")
    private func entry(_ kind: String, values: [String: String] = [:]) throws -> PcbConstraintView.RuleEntry {
        let record = ["NAME": "Saved \(kind)", "RULEKIND": kind, "PRIORITY": "3", "ENABLED": "TRUE",
            "COMMENT": "Read from the document", "SCOPE1EXPRESSION": "InNetClass('Power')", "SCOPE2EXPRESSION": "All",
            "FUTURE.FIELD": "Preserved without interpretation"].merging(values) { $1 }
        let view = PcbConstraintView(rules: .init(records: [record]), classes: .init(),
            stack: .init(source: nil, layers: [], drillPairs: [], raw: [], issues: []), nets: [])
        return try #require(view.byRule.flatMap(\.rules).first)
    }
    @Test func completeSavedFieldsAndUnitsRemainInspectOnly() throws {
        var selected = try entry("Width", values: ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil",
            "IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "{P1}", "IMPEDANCEPROFILEVALUE": "90"])
        selected.rule.impedanceProfileDisplayName = "Saved profile"
        let before = selected
        let mil = RuleDialogFacts(rule: selected.rule, unit: .mil, locale: us), mm = RuleDialogFacts(rule: selected.rule, unit: .mm, locale: us)
        #expect(mil.decoded.count == selected.rule.constraints.count && mm.decoded.count == mil.decoded.count)
        #expect(mil.decoded.first?.value == "5 mil" && mm.decoded.first?.value == "0.127 mm")
        #expect(mil.profile.map(\.key) == ["Profile driven", "Profile ID", "Profile value", "Profile display name"])
        #expect(mil.profile.map(\.value) == ["Yes", "{P1}", "90.0", "Saved profile"])
        #expect(selected.rule.raw.contains { $0.key == "FUTURE.FIELD" && $0.value == "Preserved without interpretation" })
        #expect(selected == before)
        let unknown = try entry("FutureRule", values: ["UNKNOWN.VALUE": "2 frobnits"])
        #expect(RuleDialogFacts(rule: unknown.rule, unit: .mm, locale: us).decoded.isEmpty)
        #expect(unknown.rule.raw.contains { $0.value == "2 frobnits" })
        #expect(ConstraintIllustration.filled(unknown.rule, unit: .mm, locale: us) == nil)
    }
}
