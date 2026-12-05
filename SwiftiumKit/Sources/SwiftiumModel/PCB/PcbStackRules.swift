// The physical layer stack (Board6) and design rules (Rules6) of a board, read-only values kept on `Board`; the decoders
// live in AltiumFormats (`PcbStackup.swift`, `PcbRules.swift`).

import Foundation
import Synchronization

/// A value computed on its first read, once, under a lock; board versions copied from one another share it. Keeps decodes
/// nothing on the load path needs (layer stack, rules) off the time to the first published version.
public final class Deferred<Value: Sendable>: Sendable {
    private let state: Mutex<Value?>
    private let make: @Sendable () -> Value

    public init(_ make: @escaping @Sendable () -> Value) { state = Mutex(nil); self.make = make }
    public init(value: Value) { state = Mutex(value); make = { value } }

    public var value: Value {
        state.withLock { stored in
            if let stored { return stored }
            let made = make()
            stored = made
            return made
        }
    }
}

/// The physical layer stack of a binary PcbDoc, decoded from the Board6 text properties.
/// Rows come from `V9_STACK_LAYER<i>_*` when present, else from `LAYER_V8_<i>*` filtered to physical layers. Keys the
/// decoder does not interpret stay in `raw`, per layer and for the stack.
public struct PcbLayerStack: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        case signal = "Signal", plane = "Plane", core = "Core", prepreg = "Prepreg", dielectric = "Dielectric"
        case solderMask = "Solder Mask", overlay = "Overlay", paste = "Paste", other = "Other"
        public var isCopper: Bool { self == .signal || self == .plane }
    }
    public struct Property: Sendable, Codable, Equatable {
        public var key: String, value: String
        public init(key: String, value: String) { self.key = key; self.value = value }
    }
    public struct Layer: Sendable, Codable, Equatable, Identifiable {
        /// The row index `<i>` in the source keys.
        public var row: Int
        public var name: String
        /// V7 layer id (high 16 bits: family).
        public var layerID: UInt32?
        public var kind: Kind
        public var material: String?
        /// Copper thickness for copper rows, dielectric height otherwise; 1/10000 mil.
        public var thicknessTicks: Int64?
        public var dielectricConstant: Double?
        /// `COMPONENTPLACEMENT`: 0 none, 1 body up, 2 body down.
        public var componentPlacement: Int?
        public var copperOrientation: Int?
        public var raw: [Property]
        public var id: Int { row }
        /// Copper weight derived from thickness at 35 um per oz/ft²; Board6 stores no weight (the saved one is `XMLLayer.weight`).
        public var approximateCopperOunces: Double? { kind.isCopper ? thicknessTicks.map { Double($0) * 2.54e-6 / 0.035 } : nil }
        /// Row `ID` GUID as saved (braced, upper case), shared with the `LAYER_V8_` row and the XML `Layer@Id`.
        public var guid: String? { raw.first { $0.key == "ID" }?.value }
        /// `DIELLOSSTANGENT` of a dielectric or solder mask row, else its `.stackup` `$LSM$LossTangent` property.
        public var lossTangent: Double? {
            guard !kind.isCopper else { return nil }
            return (raw.first { $0.key == "DIELLOSSTANGENT" } ?? raw.first { $0.key == "$LSM$LOSSTANGENT" }).flatMap { Double($0.value.trimmingCharacters(in: .whitespaces)) }
        }

        public init(row: Int, name: String, layerID: UInt32?, kind: Kind, material: String?, thicknessTicks: Int64?,
                    dielectricConstant: Double?, componentPlacement: Int?, copperOrientation: Int?, raw: [Property]) {
            self.row = row; self.name = name; self.layerID = layerID; self.kind = kind; self.material = material
            self.thicknessTicks = thicknessTicks; self.dielectricConstant = dielectricConstant
            self.componentPlacement = componentPlacement; self.copperOrientation = copperOrientation; self.raw = raw
        }
    }
    public struct ImpedanceProfile: Sendable, Codable, Equatable {
        public var id: String?
        /// The row index `<i>` of its `V9_IMPEDANCEPROFILE<i>_` (or V8) keys.
        public var row: Int?
        public var name: String?, displayName: String?
        public var targetOhms: Double?, tolerancePercent: Double?
        public var isDifferential: Bool?, isCoplanar: Bool?
        public var solutions: [TraceSolution] = []
        public init(id: String?) { self.id = id }
        /// The automatic name (`S50`) and the custom one (empty without) of either decode: V8 `.stackup` rows give `name` = automatic and
        /// `displayName` = custom; V9 Board6 rows give `name` = custom (empty without) and `displayName` = `S50 (custom)`.
        public var autoAndCustomNames: (auto: String, custom: String) {
            let n = name ?? "", d = displayName ?? n
            if n.isEmpty || d.hasSuffix(" (\(n))") { return (n.isEmpty ? d : String(d.dropLast(n.count + 3)), n) }
            return (n, displayName ?? "")
        }
    }
    /// Stored geometry and Altium solver results only; absent/unreadable values stay nil.
    public struct TraceSolution: Sendable, Codable, Equatable, Identifiable {
        public var id: Int
        public var substackID: String?
        public var layer: PcbLayer?, topReference: PcbLayer?, bottomReference: PcbLayer?
        public var enabled: Bool?
        /// Geometry in 1/10000 mil.
        public var widthTicks: Int64?, minWidthTicks: Int64?, maxWidthTicks: Int64?
        public var gapTicks: Int64?, minGapTicks: Int64?, maxGapTicks: Int64?
        public var clearanceToPlaneTicks: Int64?, etchFactor: Double?
        public var useSolderMask: Bool?
        public var maskThicknessOnTracesTicks: Int64?, maskThicknessBetweenTracesTicks: Int64?
        public var traceWidthLocked: Bool?, traceGapLocked: Bool?
        public var impedance: Double?, errorPercent: Double?
        /// Saved PROPAGATION_SPEED text; its unit is unknown.
        public var propagationSpeed: String?
        public var structureName: String?
        /// Saved ElectricParameters values in ohms and ps/in; never inferred from other results.
        public var z: Double?, zDiff: Double?, zOdd: Double?, zEven: Double?, delayPsPerInch: Double?
        public init(id: Int) { self.id = id }
    }
    /// A `Stack/Layers/Layer` of the embedded Layer Stack Manager XML (`V9_STACKCUSTOMDATA`).
    public struct XMLLayer: Sendable, Codable, Equatable {
        /// `Layer@Id` (bare lower-case GUID) and `@Name`.
        public var id: String, name: String
        /// `Property` texts as saved (`0.035mm`, `28.34952g`), by `@Name`.
        public var properties: [String: String]
        /// `Material` has `Type="EntityReference"` (`<guid>:<name>` in Altium's material library): not editable here.
        public var materialIsReference: Bool
        /// Saved copper weight (`28.34952g`, `1oz`); independent of the thickness.
        public var weight: String? { properties["Weight"] }
        public init(id: String, name: String, properties: [String: String], materialIsReference: Bool) {
            self.id = id; self.name = name; self.properties = properties; self.materialIsReference = materialIsReference
        }
    }
    public struct ImpedanceData: Sendable, Equatable {
        public var profiles: [ImpedanceProfile], issues: [String]
        public var layers: [XMLLayer]
        /// The XML `Stack@IsSymmetric="True"`.
        public var symmetric: Bool
        public init(profiles: [ImpedanceProfile], issues: [String] = [], layers: [XMLLayer] = [], symmetric: Bool = false) {
            self.profiles = profiles; self.issues = issues; self.layers = layers; self.symmetric = symmetric
        }
    }
    private var deferredImpedance = Deferred(value: ImpedanceData(profiles: []))
    public var impedanceProfiles: [ImpedanceProfile] {
        get { deferredImpedance.value.profiles }
        set { let d = deferredImpedance.value; deferredImpedance = Deferred(value: ImpedanceData(profiles: newValue, layers: d.layers, symmetric: d.symmetric)) }
    }
    /// The XML layers, top to bottom; empty without `V9_STACKCUSTOMDATA`. Decoded with the impedance profiles.
    public var xmlLayers: [XMLLayer] {
        get { deferredImpedance.value.layers }
        set { let d = deferredImpedance.value; deferredImpedance = Deferred(value: ImpedanceData(profiles: d.profiles, layers: newValue, symmetric: d.symmetric)) }
    }
    /// The XML stack's `IsSymmetric="True"`; decoded with the impedance profiles.
    public var xmlSymmetric: Bool {
        get { deferredImpedance.value.symmetric }
        set { let d = deferredImpedance.value; deferredImpedance = Deferred(value: ImpedanceData(profiles: d.profiles, layers: d.layers, symmetric: newValue)) }
    }
    /// The saved symmetry lock: the XML `Stack@IsSymmetric`, or a substack or master `SYMMETRIC` key saved `True`.
    public var symmetricLock: Bool {
        xmlSymmetric || raw.contains { p in
            let k = p.key.uppercased()
            return ["LAYERSUBSTACK_V8_0SYMMETRIC", "V9_SUBSTACK0_SYMMETRIC", "LAYERMASTERSTACK_V8SYMMETRIC", "V9_MASTERSTACK_SYMMETRIC"].contains(k)
                && p.value.trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"
        }
    }

    /// The outermost mirrored pair of rows that differs and what differs ("type", "thickness", "material"); nil for a symmetric
    /// stack.
    public func asymmetry() -> (upper: Layer, lower: Layer, difference: String)? {
        for i in 0..<layers.count / 2 {
            if let what = Self.difference(layers[i], layers[layers.count - 1 - i]) { return (layers[i], layers[layers.count - 1 - i], what) }
        }
        return nil
    }

    /// What differs between two rows for symmetry: their type, exact saved thickness or material (trimmed), in that order.
    public static func difference(_ a: Layer, _ b: Layer) -> String? {
        func material(_ layer: Layer) -> String? {
            layer.material.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        if a.kind != b.kind { return "type" }
        if a.thicknessTicks != b.thicknessTicks { return "thickness" }
        if material(a) != material(b) { return "material" }
        return nil
    }
    /// The XML layer of a stack row, matched by GUID.
    public func xmlLayer(_ layer: Layer) -> XMLLayer? {
        let id = layer.guid.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased() }
        return xmlLayers.first { $0.id.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased() == id }
    }
    /// XML inflation/parsing is deferred even when a caller reads only physical stack layers (for example 3D).
    public mutating func decodeImpedanceLater(_ make: @escaping @Sendable () -> ImpedanceData) { deferredImpedance = Deferred(make) }
    /// The key family the rows came from (`V9_STACK_LAYER` or `LAYER_V8_`); nil when the board has neither.
    public var source: String?
    /// Physical layers, top to bottom.
    public var layers: [Layer]
    /// Drill pairs as `LAYERPAIR<i>LOW`-`HIGH` layer tokens.
    public var drillPairs: [String]
    /// Undecoded stack-level keys, values over 200 characters cut.
    public var raw: [Property]
    private var stackIssues: [String]
    public var issues: [String] {
        get { stackIssues + deferredImpedance.value.issues }
        set { stackIssues = newValue.filter { !deferredImpedance.value.issues.contains($0) } }
    }
    /// Board6 view configuration that shares the record: the named layer sets (`LAYERSET<i>*`), in file
    /// order.
    public var layerSets: [LayerSet] = []
    public struct LayerSet: Sendable, Codable, Equatable {
        /// Without Altium's `&` accelerator mark.
        public var name: String
        public var layers: [PcbLayer]
        /// `ACTIVELAYER.7`: the layer the set makes current.
        public var activeLayer: PcbLayer?
        /// `ISLOCKED`: one of Altium's built-in sets (All, Signal, Plane, NonSignal, Mechanical Layers).
        public var locked: Bool
        public init(name: String, layers: [PcbLayer], activeLayer: PcbLayer?, locked: Bool) {
            self.name = name; self.layers = layers; self.activeLayer = activeLayer; self.locked = locked
        }
    }

    public var totalThicknessTicks: Int64 { layers.reduce(0) { $0 + ($1.thicknessTicks ?? 0) } }
    public var copperLayerCount: Int { layers.filter(\.kind.isCopper).count }

    public init(source: String?, layers: [Layer], drillPairs: [String], raw: [Property], issues: [String]) {
        self.source = source; self.layers = layers; self.drillPairs = drillPairs; self.raw = raw; self.stackIssues = issues
    }

    private enum CodingKeys: String, CodingKey { case source, layers, drillPairs, raw, issues, layerSets, impedanceProfiles, xmlLayers, xmlSymmetric }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(source: try c.decodeIfPresent(String.self, forKey: .source), layers: try c.decode([Layer].self, forKey: .layers),
                  drillPairs: try c.decode([String].self, forKey: .drillPairs), raw: try c.decode([Property].self, forKey: .raw),
                  issues: try c.decode([String].self, forKey: .issues))
        layerSets = try c.decodeIfPresent([LayerSet].self, forKey: .layerSets) ?? []
        impedanceProfiles = try c.decodeIfPresent([ImpedanceProfile].self, forKey: .impedanceProfiles) ?? []
        xmlLayers = try c.decodeIfPresent([XMLLayer].self, forKey: .xmlLayers) ?? []
        xmlSymmetric = try c.decodeIfPresent(Bool.self, forKey: .xmlSymmetric) ?? false
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(source, forKey: .source); try c.encode(layers, forKey: .layers)
        try c.encode(drillPairs, forKey: .drillPairs); try c.encode(raw, forKey: .raw)
        try c.encode(issues, forKey: .issues); try c.encode(layerSets, forKey: .layerSets)
        try c.encode(impedanceProfiles, forKey: .impedanceProfiles)
        // Written only when present, so JSON of boards without stack XML keeps its shape.
        if !xmlLayers.isEmpty { try c.encode(xmlLayers, forKey: .xmlLayers) }
        if xmlSymmetric { try c.encode(true, forKey: .xmlSymmetric) }
    }
    public static func == (a: Self, b: Self) -> Bool {
        a.source == b.source && a.layers == b.layers && a.drillPairs == b.drillPairs && a.raw == b.raw
            && a.issues == b.issues && a.layerSets == b.layerSets && a.impedanceProfiles == b.impedanceProfiles && a.xmlLayers == b.xmlLayers
            && a.xmlSymmetric == b.xmlSymmetric
    }
}

/// Every design rule of a binary PcbDoc, decoded from the Rules6 text records. Common keys and the documented
/// primary values of common kinds are decoded; every other key stays in `raw`.
public struct PcbRules: Sendable, Codable, Equatable {
    public typealias Property = PcbLayerStack.Property

    /// Rules and Constraints Editor groups, assigned from `RULEKIND`.
    public enum Category: String, Sendable, Codable, CaseIterable {
        case electrical = "Electrical", routing = "Routing", smt = "SMT", mask = "Mask", plane = "Plane", testpoint = "Testpoint"
        case manufacturing = "Manufacturing", highSpeed = "High Speed", placement = "Placement", signalIntegrity = "Signal Integrity"
        case other = "Other"

        public init(kind: String) {
            switch kind {
            case "Clearance", "ShortCircuit", "UnRoutedNet", "UnConnectedPin", "UnpouredPolygon", "Creepage", "ZAxisClearance": self = .electrical
            case "Width", "RoutingTopology", "RoutingPriority", "RoutingLayers", "RoutingCorners", "RoutingVias", "FanoutControl",
                 "DiffPairsRouting", "RoutingNeckDown", "WireBonding", "Wirebond": self = .routing
            case "SMDToCorner", "SMDToPlane", "SMDNeckDown", "SMDEntry": self = .smt
            case "SolderMaskExpansion", "PasteMaskExpansion": self = .mask
            case "PlaneConnect", "PlaneClearance", "PolygonConnect": self = .plane
            case "Testpoint", "FabricationTestpoint", "TestPointUsage", "FabricationTestPointUsage", "AssemblyTestpoint",
                 "AssemblyTestPointUsage": self = .testpoint
            case "MinimumAnnularRing", "AcuteAngle", "HoleSize", "LayerPairs", "HoleToHoleClearance", "MinimumSolderMaskSliver",
                 "SilkscreenOverComponentPads", "SilkToSolderMaskClearance", "SilkToSilkClearance", "NetAntennae",
                 "SilkToBoardRegionClearance", "BoardOutlineClearance": self = .manufacturing
            case "ParallelSegment", "Length", "MatchedLengths", "StubLength", "ViasUnderSMD", "MaximumViaCount", "ReturnPath",
                 "BackDrilling": self = .highSpeed
            case "RoomDefinition", "ComponentClearance", "ComponentOrientations", "PermittedLayers", "NetsToIgnore", "Height": self = .placement
            case "SignalStimulus", "MaxMinImpedance", "SignalTopValue", "SignalBaseValue", "SupplyNets": self = .signalIntegrity
            case _ where ["Overshoot", "Undershoot", "FlightTime", "Slope"].contains(where: kind.hasPrefix): self = .signalIntegrity
            default: self = .other
            }
        }
    }

    /// How a saved value is written: `coord-text` length, bare 1/10000 mil integer, `TRUE`/`FALSE`, integer,
    /// decimal real, or text.
    public enum ValueType: String, Sendable, Codable { case length, rawLength, bool, integer, real, text }
    /// One `KEY=VALUE` of a record as written: key spelling and value text verbatim, type from the documented key table or
    /// else from the value text.
    public struct NativeField: Sendable, Codable, Equatable {
        public var key: String, value: String, type: ValueType
        /// The `constraints` label decoded from this key (documented keys only): the stable link between a field and its decoded row.
        public var label: String?
        public init(key: String, value: String, type: ValueType, label: String? = nil) { self.key = key; self.value = value; self.type = type; self.label = label }
    }

    public struct Rule: Sendable, Codable, Equatable, Identifiable {
        /// Record position in Rules6/Data.
        public var index: Int
        public var kind: String
        public var category: Category
        public var name: String
        public var enabled: Bool
        public var priority: Int?
        public var comment: String
        public var scope1: String
        public var scope2: String
        /// Documented kind-specific values as readable text (lengths in mil and mm).
        public var constraints: [Property]
        /// Every key not decoded above, as written.
        public var raw: [Property]
        public var impedanceProfileDriven: Bool?
        public var impedanceProfileID: String?
        public var impedanceProfileValue: Double?
        public var impedanceProfileDisplayName: String?
        /// Every key of the record in file order, common keys included; empty when decoded from unordered properties.
        public var native: [NativeField] = []
        public var id: Int { index }
        /// `native` is the writer's record view, not part of the rule's JSON: it decodes empty.
        private enum CodingKeys: String, CodingKey {
            case index, kind, category, name, enabled, priority, comment, scope1, scope2, constraints, raw
            case impedanceProfileDriven, impedanceProfileID, impedanceProfileValue, impedanceProfileDisplayName
        }
        /// The primary constraints on one line.
        public var summary: String { constraints.map { "\($0.key) \($0.value)" }.joined(separator: " · ") }

        public init(index: Int, kind: String, category: Category, name: String, enabled: Bool, priority: Int?, comment: String,
                    scope1: String, scope2: String, constraints: [Property], raw: [Property]) {
            self.index = index; self.kind = kind; self.category = category; self.name = name; self.enabled = enabled
            self.priority = priority; self.comment = comment; self.scope1 = scope1; self.scope2 = scope2
            self.constraints = constraints; self.raw = raw
        }
    }

    public var rules: [Rule]
    public var issues: [String]

    public func count(_ category: Category) -> Int { rules.count(where: { $0.category == category }) }

    public init(rules: [Rule], issues: [String]) { self.rules = rules; self.issues = issues }
}
