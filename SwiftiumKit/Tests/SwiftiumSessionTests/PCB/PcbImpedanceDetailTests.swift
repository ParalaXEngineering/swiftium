import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing

/// The generated four-layer stack (`PcbEditFixture`): S50 rows on Top, PWR and a missing layer, then D100 on Top (estimate 3).
private func stack() -> PcbLayerStack {
    var properties: [String: String] = [:]
    for field in PcbEditFixture.boardText.split(separator: "|") {
        let kv = field.split(separator: "=", maxSplits: 1)
        if kv.count == 2 { properties[String(kv[0])] = String(kv[1]) }
    }
    return PcbLayerStack(properties: properties)
}

@Suite struct PcbImpedanceDetailTests {
    private let mil = 0.0254

    @Test func detailsReferencesHeightsAndEstimate() throws {
        let stack = stack(), estimates = PcbImpedanceEstimate.estimates(stack, opened: nil)
        let row = { (name: String) in stack.layers.first { $0.name == name }?.id }
        // S50 on Top: a microstrip over GND, 5 mil below, nothing above; its line has no USESOLDERMASK, so the mask is left off
        // as Altium solves it (B1801).
        let top = PcbImpedanceDetail.detail(stack, profile: 0, layer: PcbEditFixture.top)
        #expect(top.referenceAbove == nil && top.referenceBelow == row("GND"))
        let topH2 = try #require(top.h2)
        #expect(top.h1 == nil && abs(topH2 - 5 * mil) < 1e-12)
        #expect(top.structure == "microstrip" && top.impedance == estimates[0].impedance && top.oddMode == nil)
        #expect(top.method == "Hammerstad–Jensen (solder mask ignored)")
        let t = 1.4 * mil, structure = ImpedanceStructure.microstrip(width: 9 * mil, height: 5 * mil, thickness: t, er: 4.2)
        let e = try structure.impedance()
        #expect(top.impedance == e.impedance && top.effectivePermittivity == e.effectivePermittivity && top.delayPsPerMm == e.delayPsPerMm)
        #expect(top.sensitivity == structure.sensitivity())
        // USESOLDERMASK=TRUE coats it with the Top Solder row: 0.4 mil of Dk 3.8.
        var masked = stack
        masked.impedanceProfiles[0].solutions[0].useSolderMask = true
        let coated = PcbImpedanceDetail.detail(masked, profile: 0, layer: PcbEditFixture.top)
        let coat = try ImpedanceStructure.embeddedMicrostrip(width: 9 * mil, height: 5 * mil, thickness: t, cover: 0.4 * mil, er: 4.2, coverEr: 3.8).impedance()
        #expect(coated.structure == "embedded microstrip" && coated.impedance == coat.impedance && coat.impedance < e.impedance)
        // S50 on PWR: an asymmetric stripline between GND (40 mil) and Bottom (5 mil).
        let pwr = PcbImpedanceDetail.detail(stack, profile: 0, layer: PcbEditFixture.pwr)
        #expect(pwr.referenceAbove == row("GND") && pwr.referenceBelow == row("Bottom Layer") && pwr.structure == "asymmetric stripline")
        let (h1, h2) = (try #require(pwr.h1), try #require(pwr.h2))
        #expect(abs(h1 - 40 * mil) < 1e-12 && abs(h2 - 5 * mil) < 1e-12)
        // D100 on Top: Zodd is half of Zdiff.
        let pair = PcbImpedanceDetail.detail(stack, profile: 1, layer: PcbEditFixture.top)
        let zdiff = try #require(pair.impedance)
        #expect(pair.structure == "differential microstrip" && pair.oddMode == zdiff / 2)
        // B42: Z0 uses εeff(u + Δur), not the thickness-corrected εeff (116.36 Ω before the fix); B1801 coupling (111.55 Ω before).
        #expect(abs(zdiff - 111.37) < 0.01)
        // No row on GND; a row on a layer the stack lacks keeps its refusal.
        #expect(PcbImpedanceDetail.detail(stack, profile: 1, layer: PcbEditFixture.gnd).refusal == "The profile has no row on this layer.")
        let missing = PcbImpedanceDetail.detail(stack, profile: 0, layer: 0x0100_0004)
        #expect(missing.impedance == nil && missing.refusal != nil && missing.referenceAbove == nil)
    }

    /// Solve S bisects the pair gap to the tick nearest the target; Solve W still solves the width; single-ended has no gap.
    @Test func solveGapAndWidthReachTheTarget() throws {
        var stack = stack()
        func z(_ s: PcbLayerStack) -> Double { PcbImpedanceEstimate.estimates(s, opened: nil)[3].impedance ?? .nan }
        let gap = try PcbImpedanceDetail.solved(stack, profile: 1, layer: PcbEditFixture.top, .gap)
        let index = try #require(stack.impedanceProfiles[1].solutions.firstIndex { $0.layer?.rawValue == PcbEditFixture.top })
        func withGap(_ g: Int64) -> Double { var s = stack; s.impedanceProfiles[1].solutions[index].gapTicks = g; return z(s) }
        #expect(abs(withGap(gap) - 100) < 0.01)
        #expect(abs(withGap(gap) - 100) <= abs(withGap(gap - 1) - 100) && abs(withGap(gap) - 100) <= abs(withGap(gap + 1) - 100))
        #expect(withGap(gap + 10_000) > withGap(gap))   // the impedance rises with the gap
        let width = try PcbImpedanceDetail.solved(stack, profile: 1, layer: PcbEditFixture.top, .width)
        stack.impedanceProfiles[1].solutions[index].widthTicks = width
        #expect(abs(z(stack) - 100) < 0.01)
        #expect(throws: PcbImpedanceDetail.Refusal.self) { try PcbImpedanceDetail.solved(stack, profile: 0, layer: PcbEditFixture.top, .gap) }
        do { _ = try PcbImpedanceDetail.solved(stack, profile: 0, layer: PcbEditFixture.top, .gap) }
        catch let refusal as PcbImpedanceDetail.Refusal { #expect(refusal.reason == "Only a differential profile has a pair gap.") }
        // A target no gap reaches within the closed form refuses, as Solve Width does.
        stack.impedanceProfiles[1].targetOhms = 400
        do { _ = try PcbImpedanceDetail.solved(stack, profile: 1, layer: PcbEditFixture.top, .gap); Issue.record("Expected a refusal") }
        catch let refusal as PcbImpedanceDetail.Refusal { #expect(refusal.reason == "No gap within the closed form's validity gives 400 Ω.") }
    }

    /// Pass marks: the estimate against target ± tolerance, Altium's solve by its saved error; unknown without the values.
    @Test func passMarksAgainstTheTolerance() {
        #expect(PcbImpedanceDetail.pass(95, target: 90, tolerance: 10) == .pass && PcbImpedanceDetail.pass(100, target: 90, tolerance: 10) == .fail)
        #expect(PcbImpedanceDetail.pass(99, target: 90, tolerance: 10) == .pass && PcbImpedanceDetail.pass(81, target: 90, tolerance: 10) == .pass)
        #expect(PcbImpedanceDetail.pass(nil, target: 90, tolerance: 10) == .unknown && PcbImpedanceDetail.pass(90, target: 90, tolerance: nil) == .unknown)
        #expect(PcbImpedanceDetail.pass(90, target: 0, tolerance: 10) == .unknown && PcbImpedanceDetail.pass(90, target: 90, tolerance: -1) == .unknown)
        var profile = PcbLayerStack.ImpedanceProfile(id: "{P}"), s = PcbLayerStack.TraceSolution(id: 0)
        profile.tolerancePercent = 10
        #expect(PcbImpedanceDetail.savedPass(s, profile) == .unknown && PcbImpedanceDetail.savedPass(nil, profile) == .unknown)
        s.errorPercent = -10
        #expect(PcbImpedanceDetail.savedPass(s, profile) == .pass)
        s.errorPercent = 10.5
        #expect(PcbImpedanceDetail.savedPass(s, profile) == .fail)
        s.enabled = false
        #expect(PcbImpedanceDetail.savedPass(s, profile) == .unknown)
    }

    /// Only rules saved with IMPEDANCEPROFILEDRIVEN=TRUE and the profile's ID (braces and case ignored) are driven by it.
    @Test func rulesDrivenByTheProfile() {
        func rule(_ name: String, id: String?, driven: Bool?) -> PcbRules.Rule {
            var r = PcbRules.Rule(index: 0, kind: "Width", category: .routing, name: name, enabled: true, priority: 1, comment: "", scope1: "All", scope2: "",
                                  constraints: [], raw: [])
            r.impedanceProfileID = id; r.impedanceProfileDriven = driven
            return r
        }
        let rules = [rule("On", id: " p1 ", driven: true), rule("Off", id: "{P1}", driven: false), rule("Absent", id: "{P1}", driven: nil),
                     rule("Other", id: "{P2}", driven: true)]
        #expect(PcbImpedanceDetail.rules(drivenBy: .init(id: "{P1}"), in: rules).map(\.name) == ["On"])
        #expect(PcbImpedanceDetail.rules(drivenBy: .init(id: nil), in: rules).isEmpty)
        // The estimates carry the tolerance, both pass marks and the driven rule names.
        let stack = stack()
        var width = rule("W50", id: stack.impedanceProfiles[0].id, driven: true)
        width.name = ""
        let estimates = PcbImpedanceEstimate.estimates(stack, opened: nil, rules: [width])
        #expect(estimates[0].tolerance == 10 && estimates[0].drivenRules == ["Width"] && estimates[3].drivenRules.isEmpty)
        #expect(estimates.allSatisfy { $0.pass == PcbImpedanceDetail.pass($0.impedance, target: $0.target, tolerance: $0.tolerance) && $0.altiumPass == .unknown })
        #expect(estimates[2].impedance == nil && estimates[2].pass == .unknown)
    }
}
