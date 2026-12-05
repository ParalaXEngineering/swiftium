import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct RuleCheckFactsTests {
    @Test func repourLineNamesThePours() {
        var facts = RuleCheckFacts(kind: "Clearance", status: .checked, tested: 1, violations: 0)
        #expect(facts.repourLine == nil)
        facts.repour = ["GND_TOP"]
        #expect(facts.repourLine == "Needs repour: GND_TOP. The check reads their copper as last poured.")
        facts.repour = ["GND_TOP", "(unnamed)"]
        #expect(facts.repourLine?.hasPrefix("Needs repour: GND_TOP, (unnamed). ") == true)
    }

    @Test func resultStates() {
        let exact = RuleCheckFacts(kind: "Clearance", status: .checked, tested: 5376, violations: 1)
        #expect(exact.testedLabel == "Pairs tested" && exact.violations == "1" && exact.status == "Exact" && exact.reasons.isEmpty && exact.ok == false)
        let capped = RuleCheckFacts(kind: "Clearance", status: .checked, tested: 9, violations: 800, shown: 500)
        #expect(capped.violations == "800 · 500 of 800 shown")
        let partial = RuleCheckFacts(kind: "Clearance", status: .partial(reason: "via lands drawn on every inner layer; scope 2 is unknown for 3 objects (Room)"),
                                     tested: 5376, violations: 0)
        #expect(partial.violations == "0 · partial" && partial.status == "Partial" && partial.reasons.count == 2 && partial.ok == nil)
        let unchecked = RuleCheckFacts(kind: "Width", status: .notChecked(reason: "Cancelled"), tested: 0, violations: 0)
        #expect(unchecked.testedLabel == "Objects tested" && unchecked.tested == "—" && unchecked.violations == "—" && unchecked.reasons == ["Cancelled"])
        // B3 drc-holes and drc-placement: the hole kinds and Height test one object each.
        for kind in ["HoleSize", "MinimumAnnularRing", "Height"] { #expect(RuleCheckFacts(kind: kind, status: .checked, tested: 4, violations: 1).testedLabel == "Objects tested") }
    }
}
