import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct ConstraintIllustrationTests {
    private let us = Locale(identifier: "en_US")
    private func entry(_ kind: String, values: [String: String] = [:]) throws -> PcbConstraintView.RuleEntry {
        let record = ["NAME": "Saved \(kind)", "RULEKIND": kind, "PRIORITY": "3", "ENABLED": "TRUE",
            "COMMENT": "Read from the document", "SCOPE1EXPRESSION": "InNetClass('Power')", "SCOPE2EXPRESSION": "All",
            "FUTURE.FIELD": "Preserved without interpretation"].merging(values) { $1 }
        let view = PcbConstraintView(rules: .init(records: [record]), classes: .init(),
            stack: .init(source: nil, layers: [], drillPairs: [], raw: [], issues: []), nets: [])
        return try #require(view.byRule.flatMap(\.rules).first)
    }
    @Test func illustrationsShowSavedValuesInTheDisplayUnit() throws {
        let width = try #require(ConstraintIllustration.filled(try entry("Width", values: ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil"]).rule, unit: .mil, locale: us))
        #expect(width.drawing.slug == "width" && width.pills == ["5", "10", "20"])
        for absolute in ["TRUE", "FALSE"] {
            let saved = try entry("HoleSize", values: ["ABSOLUTEVALUES": absolute, "MINLIMIT": "8mil", "MAXLIMIT": "16mil", "MINPERCENT": "20", "MAXPERCENT": "80"])
            let hole = try #require(ConstraintIllustration.filled(saved.rule, unit: .mil, locale: us))
            #expect(hole.drawing.slug == "hole" && hole.pills[0] == nil && hole.pills[2] == nil)
            #expect(hole.pills[1]?.hasPrefix(absolute == "TRUE" ? "8 – 16" : "20") == true)
        }
        let mask = try #require(ConstraintIllustration.filled(try entry("SolderMaskExpansion", values: ["EXPANSION": "-3mil"]).rule, unit: .mil, locale: us))
        #expect(mask.pills == ["−3"])
        let missing = try #require(ConstraintIllustration.filled(try entry("SolderMaskExpansion").rule, unit: .mil, locale: us))
        #expect(missing.pills == ["—"])
        let vias = try #require(ConstraintIllustration.filled(try entry("ViasUnderSMD", values: ["ALLOWED": "TRUE"]).rule, unit: .mil, locale: us))
        #expect(vias.checks == [true])
    }

    @Test func everyRecognizedRuleKindHasAnIllustration() {
        let known = ["Clearance", "ShortCircuit", "UnRoutedNet", "UnConnectedPin", "UnpouredPolygon", "Creepage",
            "Width", "RoutingTopology", "RoutingPriority", "RoutingLayers", "RoutingCorners", "RoutingVias", "FanoutControl", "DiffPairsRouting", "RoutingNeckDown",
            "SMDToCorner", "SMDToPlane", "SMDNeckDown", "SMDEntry", "SolderMaskExpansion", "PasteMaskExpansion", "PlaneConnect", "PlaneClearance", "PolygonConnect",
            "Testpoint", "FabricationTestpoint", "TestPointUsage", "FabricationTestPointUsage", "AssemblyTestpoint", "AssemblyTestPointUsage",
            "MinimumAnnularRing", "AcuteAngle", "HoleSize", "LayerPairs", "HoleToHoleClearance", "MinimumSolderMaskSliver", "SilkscreenOverComponentPads",
            "SilkToSolderMaskClearance", "SilkToSilkClearance", "NetAntennae", "SilkToBoardRegionClearance", "BoardOutlineClearance", "BackDrilling",
            "ParallelSegment", "Length", "MatchedLengths", "StubLength", "ViasUnderSMD", "MaximumViaCount", "ReturnPath",
            "RoomDefinition", "ComponentClearance", "ComponentOrientations", "PermittedLayers", "NetsToIgnore", "Height",
            "SignalStimulus", "MaxMinImpedance", "SignalTopValue", "SignalBaseValue", "SupplyNets", "OvershootFallingEdge", "UndershootRisingEdge", "FlightTime", "Slope"]
        for kind in known {
            let filled = (try? entry(kind)).flatMap { ConstraintIllustration.filled($0.rule, unit: .mm, locale: us) }
            #expect(filled.map { ConstraintIllustration.all[$0.drawing.slug] != nil && $0.pills.count == $0.drawing.pills.count } == true, "\(kind)")
        }
    }
}
