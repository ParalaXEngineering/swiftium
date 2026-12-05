import SwiftiumDerived
@testable import SwiftiumEditor
import SwiftiumModel
import Testing

/// Show on Board's markers are guide objects sized in view points: a dashed ring (pixel-sized: its radius follows the display
/// scale, never the zoom), and for a labelled one a pill then its text, placed in view points (unit-sized).
@Test func violationMarkersAreRingsWithAnOptionalPill() {
    let document = DocumentID(), at = ScenePoint(x: 5000, y: -300)
    #expect(ViolationMarker.objects([], document: document, unit: 10).isEmpty)
    func parts(_ unit: Double, _ scale: Double, _ label: String?) -> (rings: [PCBSceneObject], rest: [PCBSceneObject]) {
        let all = ViolationMarker.objects([.init(location: at, label: label)], document: document, unit: unit, scale: scale)
        return (all.filter { if case .arc = $0.geometry { true } else { false } }, all.filter { if case .arc = $0.geometry { false } else { true } })
    }
    let small = parts(10, 1, "0.12 / 0.15 mm"), big = parts(20, 2, nil), zoomed = parts(40, 1, nil)
    #expect(small.rings.count == ViolationMarker.dashes && big.rest.isEmpty && small.rings.allSatisfy(\.pixelSized) && small.rest.allSatisfy { !$0.pixelSized })
    if case let .arc(c1, r1, _, _, _) = small.rings[0].geometry, case let .arc(c2, r2, _, _, _) = big.rings[0].geometry, case let .arc(_, r3, _, _, _) = zoomed.rings[0].geometry {
        #expect(c1 == at && c2 == at && r2 == 2 * r1 && r3 == r1)
    }
    guard small.rest.count == 2, case let .track(_, _, pill) = small.rest[0].geometry, case let .text(text) = small.rest[1].geometry else { Issue.record("pill then text"); return }
    #expect(text.text == "0.12 / 0.15 mm" && pill == ViolationMarker.pillHeight * 10)
}

/// drc-view: every rule kind ('s, which hold every kind the checks report) has a family and a 1-3 letter badge; the
/// mockup's badges and families hold, an unknown kind falls back.
@Test func ruleKindFamiliesAndBadges() {
    for kind in PcbRuleSchema.kinds.map(\.kind) + ["ShortCircuit", "UnRoutedNet", "NetAntennae", "PowerPlaneClearance", "DifferentialPairsRouting"] {
        let badge = ViolationMarker.badge(kind: kind)
        #expect((1...3).contains(badge.count) && badge == badge.uppercased(), "\(kind): \(badge)")
        _ = ViolationMarker.Family(kind: kind).color
    }
    #expect(["Clearance", "ShortCircuit", "HoleToHoleClearance", "NetAntennae", "UnRoutedNet", "Width", "SilkToSolderMaskClearance"].map { ViolationMarker.badge(kind: $0) }
        == ["CL", "SC", "HH", "NA", "UR", "W", "SM"])
    #expect(ViolationMarker.badge(kind: "MinimumAnnularRing") == "MAR" && ViolationMarker.badge(kind: "odd") == "OD" && ViolationMarker.badge(kind: "") == "?")
    let expected: [(String, ViolationMarker.Family)] = [("Clearance", .copper), ("Creepage", .copper), ("PlaneClearance", .copper), ("UnRoutedNet", .connection),
        ("PolygonConnect", .connection), ("UnpouredPolygon", .connection), ("HoleSize", .fabrication), ("SilkToSilkClearance", .fabrication),
        ("Height", .fabrication), ("Width", .routing), ("AcuteAngle", .routing), ("MatchedLengths", .routing), ("SomethingNew", .fabrication)]
    #expect(expected.allSatisfy { ViolationMarker.Family(kind: $0.0) == $0.1 })
}
