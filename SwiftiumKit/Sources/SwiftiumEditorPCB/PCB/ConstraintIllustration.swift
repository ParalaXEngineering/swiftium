import Foundation
import SwiftiumModel
import SwiftiumSession
import CoreGraphics

/// One isometric drawing of the owner's constraint design board: a vector image without its
/// values (`constraint-<slug>` in the asset catalog) and where the app draws them. The table is generated into
/// `ConstraintIllustrationData.swift` from the design board.
public struct ConstraintIllustration: Sendable {
    public struct Pill: Sendable { public let x, y, width: CGFloat; public let tone: UInt32; public let sample: String }
    public struct Label: Sendable {
        public enum Anchor: Sendable { case start, middle, end }
        public let x, y: CGFloat; public let text: String; public let color: UInt32; public let size: CGFloat; public let anchor: Anchor; public let bold: Bool
    }
    public struct Check: Sendable { public let x, y: CGFloat; public let checked: Bool; public let label: String; public let color: UInt32 }
    public let slug, title, caption: String
    public let size: CGSize
    public let pills: [Pill]
    public let labels: [Label]
    public let checks: [Check]

    /// A saved rule's drawing: each pill's text (nil: not shown, as the rule saves no such value) and each checkbox's state.
    public struct Filled: Sendable {
        public let drawing: ConstraintIllustration
        public let pills: [String?]
        public let checks: [Bool]
        /// The drawing's caption, or the rule's own where it borrows another kind's drawing (test points on the via one).
        public var caption: String
    }

    /// The drawing for a saved rule with its values in `unit`; nil for a kind no drawing shows.
    public static func filled(_ rule: PcbRules.Rule, unit: LengthUnit, locale: Locale = .current) -> Filled? {
        let facts = RuleDialogFacts(rule: rule, unit: unit, locale: locale)
        func v(_ key: String) -> String? {
            guard let raw = rule.constraints.first(where: { $0.key == key })?.value, !raw.isEmpty else { return nil }
            let shown = facts.display(raw)
            for suffix in [" mm", " mil"] where shown.hasSuffix(suffix) { return String(shown.dropLast(suffix.count)) }
            return shown
        }
        func at(_ prefix: String, _ value: String?) -> String { value.map { prefix + $0 } ?? "—" }
        func signed(_ value: String?) -> String {
            guard let value else { return "—" }
            return value.hasPrefix("-") ? "−" + value.dropFirst() : (PropertyFormat.parse(value) ?? 0) == 0 ? value : "+" + value
        }
        func yes(_ key: String) -> Bool? { v(key).map { ["yes", "true"].contains($0.lowercased()) } }
        let hole: String = {
            let relative = rule.constraints.first { $0.key == "Absolute" }.map { ["no", "false"].contains($0.value.lowercased()) } ?? false
            let (low, high) = relative ? (v("Min %"), v("Max %")) : (v("Min"), v("Max"))
            return (low ?? "—") + " – " + (high ?? "—")
        }()
        let thermal = v("Entries").map { $0 + " × " + (v("Conductor") ?? "—") } ?? "—"
        let impedance: [Int: String] = [0: "h", 1: "w", 2: "t"]
        // Drawing, then the value per pill index (in the board's order, `ConstraintIllustrationData`); other pills hide.
        let layout: (String, [Int: String], [Int: Bool])
        switch rule.kind {
        case "Clearance": layout = ("clearance-track", [0: at("", v("Gap"))], [:])
        case "BoardOutlineClearance": layout = ("board-edge", [0: at("", v("Gap"))], [:])
        case "PlaneClearance": layout = ("plane-clearance", [0: at("", v("Clearance"))], [:])
        case "HoleToHoleClearance": layout = ("hole", [2: at("≥ ", v("Gap"))], [:])
        case "MinimumAnnularRing": layout = ("hole", [0: at("≥ ", v("Minimum ring"))], [:])
        case "HoleSize": layout = ("hole", [1: hole], [:])
        case "ShortCircuit": layout = ("short-circuit", [:], [:])
        case "UnRoutedNet", "UnConnectedPin", "NetAntennae": layout = ("unrouted", [:], [:])
        case "Creepage": layout = ("creepage", [:], [:])
        case "NetsToIgnore": layout = ("ignored-nets", [:], [:])
        case "Width" where rule.impedanceProfileDriven == true:
            layout = ("impedance", impedance.merging([3: rule.impedanceProfileDisplayName.map { "Z₀ " + $0 } ?? "Z₀ profile"]) { $1 }, [:])
        case "Width": layout = ("width", [0: at("", v("Min")), 1: at("", v("Preferred")), 2: at("", v("Max"))], [:])
        case "DiffPairsRouting":
            layout = ("diff-pair", [0: at("≤ ", v("Max uncoupled")), 2: at("", v("Min gap")), 4: at("", v("Preferred gap")), 6: at("", v("Max gap"))], [:])
        case "RoutingNeckDown": layout = ("neck-down", [:], [:])
        case "RoutingTopology", "RoutingPriority": layout = ("topology", [:], [:])
        case "RoutingCorners": layout = ("corners", [0: at("≥ ", v("Min setback")), 1: at("", v("Style"))], [:])
        case "AcuteAngle": layout = ("corners", [1: at("≥ ", v("Minimum"))], [:])
        case "FanoutControl": layout = ("fanout", [0: at("", v("Via grid"))], [:])
        case "RoutingLayers", "PermittedLayers", "LayerPairs": layout = ("routing-layers", [:], [:])
        case "RoutingVias", "MaximumViaCount", "BackDrilling":
            layout = ("via-style", rule.kind == "RoutingVias" ? [0: at("Ø ", v("Diameter")), 1: at("Ø ", v("Hole"))] : [:], [:])
        case "Testpoint", "FabricationTestpoint", "AssemblyTestpoint": layout = ("via-style", [0: at("Ø ", v("Size")), 1: at("Ø ", v("Hole"))], [:])
        case "TestPointUsage", "FabricationTestPointUsage", "AssemblyTestPointUsage": layout = ("via-style", [:], [:])
        case "SMDToCorner": layout = ("smd-corner", [0: at("≥ ", v("Distance"))], [:])
        case "SMDToPlane": layout = ("smd-plane", [0: at("≤ ", v("Distance"))], [:])
        case "SMDNeckDown": layout = ("smd-neck-down", [0: "100 %", 1: at("≤ ", v("Neck-down"))], [:])
        case "SMDEntry": layout = ("smd-entry", [:], [:])
        case "ViasUnderSMD": layout = ("via-under-smd", [:], yes("Allowed").map { [0: $0] } ?? [:])
        case "SolderMaskExpansion": layout = ("solder-mask", [0: signed(v("Expansion"))], [:])
        case "MinimumSolderMaskSliver": layout = ("solder-mask", [:], [:])
        case "PasteMaskExpansion": layout = ("paste-mask", [0: signed(v("Expansion"))], [:])
        case "PlaneConnect": layout = ("plane-connect", [0: at("", v("Expansion")), 1: thermal, 2: at("", v("Air gap"))], [:])
        case "PolygonConnect": layout = ("plane-connect", [1: thermal, 2: at("", v("Air gap"))], [:])
        case "SupplyNets": layout = ("plane-clearance", [:], [:])
        case "ReturnPath": layout = ("return-path", [:], [:])
        case "UnpouredPolygon": layout = ("unpoured", [:], [:])
        case "MatchedLengths": layout = ("matched-lengths", [0: at("±", v("Tolerance"))], [:])
        case "Length": layout = ("length", [0: at("≤ ", v("Max"))], [:])
        case "ParallelSegment": layout = ("parallel", [0: at("", v("Gap")), 1: at("≤ ", v("Limit"))], [:])
        case "StubLength": layout = ("stub", [:], [:])
        case "SilkscreenOverComponentPads", "SilkToSolderMaskClearance", "SilkToSilkClearance", "SilkToBoardRegionClearance":
            layout = ("silk-pad", [0: at("", v("Gap"))], [:])
        case "Height": layout = ("height", [0: at("≤ ", v("Max"))], [:])
        case "ComponentOrientations": layout = ("orientation", [:], [:])
        case "ComponentClearance", "RoomDefinition":
            layout = ("component-clearance", rule.kind == "ComponentClearance" ? [0: at("≥ ", v("Horizontal"))] : [:], [:])
        default:
            guard PcbRules.Category(kind: rule.kind) == .signalIntegrity else { return nil }
            layout = ("impedance", impedance, [:])
        }
        guard let drawing = all[layout.0] else { return nil }
        let captions = ["Testpoint": "Test point pad and hole size.", "FabricationTestpoint": "Test point pad and hole size.",
                        "AssemblyTestpoint": "Test point pad and hole size.", "MaximumViaCount": "Maximum number of vias on a net.",
                        "BackDrilling": "Via stubs removed by back-drilling.", "RoomDefinition": "Components confined to a room."]
        return .init(drawing: drawing, pills: drawing.pills.indices.map { layout.1[$0] },
                     checks: drawing.checks.indices.map { layout.2[$0] ?? drawing.checks[$0].checked }, caption: captions[rule.kind] ?? drawing.caption)
    }
}
