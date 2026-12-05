import AltiumFormats
import SwiftiumEditorPCB
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftUI
import Testing
@testable import SwiftiumApp

@MainActor @Suite struct RuleDialogTests {
    private func entry(_ kind: String, values: [String: String] = [:]) throws -> PcbConstraintView.RuleEntry {
        let record = ["NAME": "Saved \(kind)", "RULEKIND": kind, "PRIORITY": "3", "ENABLED": "TRUE",
            "COMMENT": "Read from the document", "SCOPE1EXPRESSION": "InNetClass('Power')", "SCOPE2EXPRESSION": "All",
            "FUTURE.FIELD": "Preserved without interpretation"].merging(values) { $1 }
        let view = PcbConstraintView(rules: .init(records: [record]), classes: .init(),
            stack: .init(source: nil, layers: [], drillPairs: [], raw: [], issues: []), nets: [])
        return try #require(view.byRule.flatMap(\.rules).first)
    }
    @Test func ruleDialogLeavesTheSavedRuleUntouched() throws {
        var selected = try entry("Width", values: ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil",
            "IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "{P1}", "IMPEDANCEPROFILEVALUE": "90"])
        selected.rule.impedanceProfileDisplayName = "Saved profile"
        let before = selected
        #expect(selected.rule.raw.contains { $0.key == "FUTURE.FIELD" && $0.value == "Preserved without interpretation" })
        _ = RuleDialog(entry: selected, unit: .mm)
        #expect(selected == before)
    }
    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func ruleRefinementLightDarkNarrowScreenshots() async throws {
        let cases: [(String, [String: String])] = [
            ("Width", ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil"]),
            ("RoutingVias", ["WIDTH": "24mil", "HOLEWIDTH": "12mil"]),
            ("MinimumAnnularRing", ["MINIMUMRING": "4mil"]),
            ("SolderMaskExpansion", ["EXPANSION": "-3mil"]),
            ("SMDToPlane", ["DISTANCE": "50000"])
        ]
        for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            for (kind, values) in cases {
                let view = RuleDialog(entry: try entry(kind, values: values), unit: .mm)
                try await shot(view, size: .init(width: 720, height: 820), name: "rule-refined-\(kind)-\(name)", scheme: scheme)
            }
        }
        try await shot(RuleDialog(entry: try entry("SMDToPlane", values: ["DISTANCE": "50000"]), unit: .mm),
            size: .init(width: 420, height: 760), name: "rule-refined-SMDToPlane-narrow")
    }

    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func generatedRuleDialogScreenshots() async throws {
        let cases: [(String, [String: String])] = [
            ("Width", ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil"]),
            ("Clearance", ["GAP": "8mil", "SCOPE2EXPRESSION": "InNetClass('HighSpeed')"]),
            ("RoutingVias", ["MINWIDTH": "20mil", "WIDTH": "24mil", "MAXWIDTH": "32mil", "MINHOLEWIDTH": "8mil", "HOLEWIDTH": "12mil", "MAXHOLEWIDTH": "16mil"]),
            ("DiffPairsRouting", ["MINLIMIT": "5mil", "MOSTFREQGAP": "6mil", "MAXLIMIT": "7mil", "MAXUNCOUPLEDLENGTH": "500mil"]),
            ("PlaneConnect", ["PLANECONNECTSTYLE": "Relief", "RELIEFCONDUCTORWIDTH": "10mil", "RELIEFAIRGAP": "8mil", "RELIEFENTRIES": "4"]),
            ("SolderMaskExpansion", ["EXPANSION": "-3mil"]),
            ("RoutingPriority", ["ROUTINGPRIORITY": "2"]),
            ("MinimumAnnularRing", ["MINIMUMRING": "4mil"]),
            ("HoleSize", ["ABSOLUTEVALUES": "TRUE", "MINLIMIT": "8mil", "MAXLIMIT": "16mil"]),
            ("SMDToPlane", ["DISTANCE": "50000"]),
            ("ViasUnderSMD", ["ALLOWED": "FALSE"]),
            ("BackDrilling", ["BACKDRILLDEPTH": "100mil"]),
            ("MaximumViaCount", ["MAXVIACOUNT": "2"]),
            ("SilkToSilkClearance", ["SILKTOSILKCLEARANCE": "6mil"]),
            ("Height", ["MINHEIGHT": "10mil", "PREFHEIGHT": "100mil", "MAXHEIGHT": "150mil"]),
            ("MinimumSolderMaskSliver", ["MINSOLDERMASKWIDTH": "4mil"])
        ]
        for (kind, values) in cases {
            try await shot(RuleDialog(entry: try entry(kind, values: values), unit: .mm), size: .init(width: 720, height: 920), name: "rule-\(kind)")
        }
    }
}
