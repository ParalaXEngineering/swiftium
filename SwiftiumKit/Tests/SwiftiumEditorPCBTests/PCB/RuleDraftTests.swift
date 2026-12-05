import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct RuleDraftTests {
    private func entry(_ kind: String, values: [String: String] = [:]) throws -> PcbConstraintView.RuleEntry {
        let record = ["NAME": "Saved \(kind)", "RULEKIND": kind, "PRIORITY": "3", "ENABLED": "TRUE",
            "COMMENT": "Read from the document", "SCOPE1EXPRESSION": "InNetClass('Power')", "SCOPE2EXPRESSION": "All",
            "FUTURE.FIELD": "Preserved without interpretation"].merging(values) { $1 }
        let view = PcbConstraintView(rules: .init(records: [record]), classes: .init(),
            stack: .init(source: nil, layers: [], drillPairs: [], raw: [], issues: []), nets: [])
        return try #require(view.byRule.flatMap(\.rules).first)
    }

    /// B34: two fields with one saved value; editing one changes only its own illustrated row.
    @Test func equalSavedValuesDoNotAliasTheIllustratedRows() throws {
        var rule = try entry("Width", values: ["MINLIMIT": "10mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil"]).rule
        rule.native = [("MINLIMIT", "10mil", "Min"), ("PREFEREDWIDTH", "10mil", "Preferred"), ("MAXLIMIT", "20mil", "Max")]
            .map { .init(key: $0, value: $1, type: .length, label: $2) }
        var draft = RuleDraft(rule)
        draft.set(rule.native[1], "12mil")
        let shown = Dictionary(uniqueKeysWithValues: draft.illustrated().constraints.map { ($0.key, $0.value) })
        #expect(shown["Min"] == rule.constraints.first { $0.key == "Min" }?.value)
        #expect(shown["Preferred"]?.hasPrefix("12 mil") == true && shown["Max"]?.hasPrefix("20 mil") == true)
    }

    /// B34: the GAP/GENERICCLEARANCE twins are written together, so both decoded rows follow an edit in either saved order.
    @Test func clearanceTwinsBothFollowAnEditInEitherOrder() throws {
        for order in [[("GAP", "Gap"), ("GENERICCLEARANCE", "Generic")], [("GENERICCLEARANCE", "Generic"), ("GAP", "Gap")]] {
            var rule = try entry("Clearance", values: ["GAP": "10mil", "GENERICCLEARANCE": "10mil"]).rule
            rule.native = order.map { .init(key: $0, value: "10mil", type: .length, label: $1) }
            var draft = RuleDraft(rule)
            draft.set(rule.native[0], "12mil")
            let shown = Dictionary(uniqueKeysWithValues: draft.illustrated().constraints.map { ($0.key, $0.value) })
            #expect(shown["Gap"]?.hasPrefix("12 mil") == true && shown["Generic"]?.hasPrefix("12 mil") == true, "\(order.map(\.0))")
        }
    }
}
