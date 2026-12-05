import Foundation
import SwiftiumModel

/// The Rules6 decoder of `PcbRules` (SwiftiumModel); `PcbImport` keeps the result on `Board.rules`.
extension PcbRules {
    public init(cut: PcbRecordCut) {
        guard let stream = cut.stream("Rules6/Data") else {
            self.init(records: []); issues = ["No Rules6 stream."]; return
        }
        // PP framing: uint16 rule-kind ordinal, then a propblock (4-byte header) of text properties.
        self.init(texts: stream.bytes.withUnsafeBytes { raw in stream.records.map { Data(raw[$0]) } }, offset: 6)
        issues += stream.problems.map(\.description)
    }

    /// Rules from record payloads whose `|KEY=VALUE` text starts at `offset` (6 in a Rules6 record, 0 in a `.RUL` line).
    init(texts: [Data], offset: Int) {
        let ordered = texts.map { Self.orderedProperties($0, offset: offset) }
        self.init(records: ordered.map { pairs in
            var p: [String: String] = [:]
            for (key, value) in pairs where p[key.uppercased()] == nil { p[key.uppercased()] = value }
            return p
        })
        for i in rules.indices {
            let kind = rules[i].kind, documented = Self.fields(kind)
            rules[i].native = ordered[i].map { key, value in
                NativeField(key: key, value: value, type: Self.valueType(kind, key: key, value: value),
                            label: documented.first { $0.1.caseInsensitiveCompare(key) == .orderedSame }?.0)
            }
        }
    }

    /// Every `KEY=VALUE` of a text payload in order, keys as spelled.
    static func orderedProperties(_ data: Data, offset: Int) -> [(String, String)] {
        guard offset <= data.count else { return [] }
        return data.withUnsafeBytes { raw in
            let bytes = UnsafeRawBufferPointer(rebasing: raw[offset...])
            var result: [(String, String)] = []
            forEachProperty(bytes) { result.append((bytes.string($0), bytes.string($1))) }
            return result
        }
    }

    /// The documented type of `key` for `kind`, else the type its saved text has.
    static func valueType(_ kind: String, key: String, value: String) -> ValueType {
        if let documented = fields(kind).first(where: { $0.1.caseInsensitiveCompare(key) == .orderedSame }) {
            switch documented.2 {
            case .length: return .length
            case .rawLength: return .rawLength
            case .bool: return .bool
            case .text: return .text
            case .count: return .integer
            case .percent, .degrees, .volts: return .real
            }
        }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if ["TRUE", "FALSE"].contains(trimmed.uppercased()) { return .bool }
        if trimmed.lowercased().hasSuffix("mil"), previewCoordinate(trimmed) != nil { return .length }
        if Int(trimmed) != nil { return .integer }
        if Double(trimmed) != nil { return .real }
        return .text
    }

    /// Decodes upper-cased property sets, one per rule, in file order.
    public init(records: [[String: String]]) {
        self.init(rules: [], issues: [])
        rules = records.enumerated().map { index, p in
            let kind = p["RULEKIND"] ?? ""
            let (constraints, used) = Self.constraints(kind, p)
            var common: Set = ["RULEKIND", "NAME", "ENABLED", "PRIORITY", "COMMENT", "SCOPE1EXPRESSION", "SCOPE2EXPRESSION"]
            if kind == "Width" || kind == "DiffPairsRouting" {
                common.formUnion(["IMPEDANCEPROFILEDRIVEN", "IMPEDANCEPROFILEID", "IMPEDANCEPROFILEVALUE"])
            }
            var rule = Rule(index: index, kind: kind, category: Category(kind: kind), name: p["NAME"] ?? "",
                        enabled: p["ENABLED"]?.uppercased() != "FALSE", priority: p["PRIORITY"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) },
                        comment: p["COMMENT"] ?? "", scope1: p["SCOPE1EXPRESSION"] ?? "All", scope2: p["SCOPE2EXPRESSION"] ?? "All",
                        constraints: constraints,
                        raw: p.filter { !common.contains($0.key) && !used.contains($0.key) }.map { Property(key: $0.key, value: $0.value) }.sorted { $0.key < $1.key })
            if kind == "Width" || kind == "DiffPairsRouting" {
                rule.impedanceProfileDriven = impedanceBool(p["IMPEDANCEPROFILEDRIVEN"])
                rule.impedanceProfileID = p["IMPEDANCEPROFILEID"]
                rule.impedanceProfileValue = impedanceNumber(p["IMPEDANCEPROFILEVALUE"])
            }
            return rule
        }
        for (index, p) in records.enumerated() where p["RULEKIND"] == nil { issues.append("Rule record \(index) has no RULEKIND.") }
    }

    private enum Value { case length, rawLength, bool, text, count, percent, degrees, volts }

    /// Documented primary keys per kind: label, key, value type.
    private static func fields(_ kind: String) -> [(String, String, Value)] {
        switch kind {
        case "Clearance", "BoardOutlineClearance": [("Gap", "GAP", .length), ("Generic", "GENERICCLEARANCE", .length), ("Net scope", "NETSCOPE", .text)]
        case "Width": [("Min", "MINLIMIT", .length), ("Preferred", "PREFEREDWIDTH", .length), ("Max", "MAXLIMIT", .length)]
        case "Length": [("Min", "MINLIMIT", .length), ("Max", "MAXLIMIT", .length)]
        case "MatchedLengths": [("Tolerance", "TOLERANCE", .length)]
        case "ParallelSegment": [("Gap", "GAP", .length), ("Limit", "LIMIT", .length)]
        case "PlaneConnect": [("Style", "PLANECONNECTSTYLE", .text), ("Expansion", "RELIEFEXPANSION", .length),
                              ("Conductor", "RELIEFCONDUCTORWIDTH", .length), ("Air gap", "RELIEFAIRGAP", .length), ("Entries", "RELIEFENTRIES", .count)]
        case "PlaneClearance": [("Clearance", "CLEARANCE", .length)]
        case "PolygonConnect": [("Style", "CONNECTSTYLE", .text), ("Conductor", "RELIEFCONDUCTORWIDTH", .length),
                                ("Air gap", "AIRGAPWIDTH", .length), ("Entries", "RELIEFENTRIES", .count), ("Angle", "POLYGONRELIEFANGLE", .text)]
        case "SolderMaskExpansion", "PasteMaskExpansion": [("Expansion", "EXPANSION", .length)]
        case "ShortCircuit", "ViasUnderSMD": [("Allowed", "ALLOWED", .bool)]
        case "UnRoutedNet": [("Check bad connections", "CHECKBADCONNECTIONS", .bool)]
        case "LayerPairs": [("Enforce", "ENFORCE", .bool)]
        case "RoutingTopology": [("Topology", "TOPOLOGY", .text)]
        case "RoutingPriority": [("Priority", "ROUTINGPRIORITY", .count)]
        case "RoutingCorners": [("Style", "CORNERSTYLE", .text), ("Min setback", "MINSETBACK", .length), ("Max setback", "MAXSETBACK", .length)]
        case "RoutingVias": [("Style", "VIASTYLE", .text), ("Min diameter", "MINWIDTH", .length), ("Diameter", "WIDTH", .length),
                             ("Max diameter", "MAXWIDTH", .length), ("Min hole", "MINHOLEWIDTH", .length), ("Hole", "HOLEWIDTH", .length),
                             ("Max hole", "MAXHOLEWIDTH", .length)]
        case "FanoutControl": [("Style", "FANOUTSTYLE", .text), ("Direction", "FANOUTDIRECTION", .text), ("BGA direction", "BGADIR", .text),
                               ("BGA via mode", "BGAVIAMODE", .text), ("Via grid", "VIAGRID", .length)]
        case "DiffPairsRouting": [("Min gap", "MINLIMIT", .length), ("Preferred gap", "MOSTFREQGAP", .length), ("Max gap", "MAXLIMIT", .length),
                                  ("Max uncoupled", "MAXUNCOUPLEDLENGTH", .length)]
        case "MinimumAnnularRing": [("Minimum ring", "MINIMUMRING", .length)]
        case "AcuteAngle": [("Minimum", "MINIMUM", .degrees), ("Tracks only", "CHECKTRACKSONLY", .bool)]
        case "MinimumSolderMaskSliver": [("Minimum sliver", "MINSOLDERMASKWIDTH", .length)]
        case "NetAntennae": [("Tolerance", "NETANTENNAETOLERANCE", .length)]
        // CHECKDISTANCE (Confirmed: Altium 26.1.1's re-save keeps only `CHECKDISTANCE=10mil`, its dialog shows
        // 25 mil for 25mil), else the older Swiftium guesses DISTANCE and GAP, is the distance the check reads. Altium wrote neither
        // flag at its defaults (Ignore Internal Layers checked, Apply To Polygon Pour unchecked); a present one is shown.
        case "Creepage": [("Distance", "CHECKDISTANCE", .length), ("Distance (old key)", "DISTANCE", .length), ("Gap (old key)", "GAP", .length),
                          ("Apply to polygon pour", "APPLYTOPOLYGONPOUR", .bool), ("Ignore internal layers", "IGNOREINTERNALLAYERS", .bool)]
        case "SilkscreenOverComponentPads", "SilkToSolderMaskClearance": [("Gap", "MINSILKSCREENTOMASKGAP", .length),
                                                                          ("To exposed copper", "CLEARANCETOEXPOSEDCOPPER", .bool)]
        case "SilkToSilkClearance": [("Gap", "SILKTOSILKCLEARANCE", .length)]
        case "UnpouredPolygon": [("Allow unpoured", "ALLOWUNPOURED", .bool)]
        case "RoomDefinition": [("Confinement", "CONFINEMENTSTYLE", .text), ("Lock components", "LOCKCOMPONENTS", .bool)]
        case "SMDToCorner", "SMDToPlane": [("Distance", "DISTANCE", .rawLength)]
        case "SMDNeckDown": [("Neck-down", "PERCENT", .percent)]
        case "ComponentClearance": [("Horizontal", "GAP", .length), ("Vertical", "VERTICALGAP", .length)]
        case "Height": [("Min", "MINHEIGHT", .length), ("Preferred", "PREFHEIGHT", .length), ("Max", "MAXHEIGHT", .length)]
        case "SupplyNets": [("Voltage", "VOLTAGE", .volts)]
        case "HoleSize": [("Absolute", "ABSOLUTEVALUES", .bool), ("Min", "MINLIMIT", .length), ("Max", "MAXLIMIT", .length),
                          ("Min %", "MINPERCENT", .percent), ("Max %", "MAXPERCENT", .percent)]
        case "HoleToHoleClearance": [("Gap", "GAP", .length), ("Stacked micro-vias", "ALLOWSTACKEDMICROVIAS", .bool)]
        case "Testpoint", "FabricationTestpoint", "AssemblyTestpoint":
            [("Min size", "MINSIZE", .length), ("Size", "PREFEREDSIZE", .length), ("Max size", "MAXSIZE", .length),
             ("Min hole", "MINHOLESIZE", .length), ("Hole", "PREFEREDHOLESIZE", .length), ("Max hole", "MAXHOLESIZE", .length)]
        case "TestPointUsage", "FabricationTestPointUsage", "AssemblyTestPointUsage": [("Allow multiple", "ALLOWMULTIPLE", .bool)]
        default: []
        }
    }

    /// Readable values for the present documented keys; an unreadable value stays raw.
    private static func constraints(_ kind: String, _ p: [String: String]) -> ([Property], Set<String>) {
        var result: [Property] = [], used: Set<String> = []
        for (label, key, type) in fields(kind) {
            guard let text = p[key], let value = format(text, type) else { continue }
            result.append(Property(key: label, value: value)); used.insert(key)
        }
        return (result, used)
    }

    private static func format(_ text: String, _ type: Value) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        func number(_ v: Double, _ digits: Int = 4) -> String { v.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))) }
        switch type {
        case .length, .rawLength:
            // coord-text carries a mil suffix; DISTANCE is a bare 1/10000 mil integer.
            let ticks = type == .rawLength ? Int64(trimmed) : trimmed.lowercased().hasSuffix("mil") ? previewCoordinate(trimmed) : nil
            return ticks.map { length($0) }
        case .bool: return ["TRUE": "Yes", "FALSE": "No"][trimmed.uppercased()]
        case .text: return trimmed
        case .count: return Int(trimmed).map(String.init)
        case .percent: return Double(trimmed).map { number($0, 2) + " %" }
        case .degrees: return Double(trimmed).map { number($0, 2) + "°" }
        case .volts: return Double(trimmed).map { number($0, 3) + " V" }
        }
    }

    /// `10 mil (0.254 mm)`.
    static func length(_ ticks: Int64) -> String {
        func number(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(0...4)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))) }
        return "\(number(Double(ticks) / 1e4)) mil (\(number(Double(ticks) * 2.54e-6)) mm)"
    }
}
