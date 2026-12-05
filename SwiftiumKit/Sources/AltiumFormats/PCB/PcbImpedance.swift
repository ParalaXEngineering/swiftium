import Compression
import Foundation
import SwiftiumModel

func impedanceNumber(_ text: String?, unit: String = "") -> Double? {
    guard var text = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    if !unit.isEmpty {
        guard text.lowercased().hasSuffix(unit.lowercased()) else { return nil }
        text = String(text.dropLast(unit.count))
    }
    guard let value = Double(text), value.isFinite else { return nil }
    return value
}

func impedanceBool(_ text: String?) -> Bool? {
    switch text?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
    case "TRUE", "T": true
    case "FALSE", "F": false
    default: nil
    }
}

func impedanceID(_ text: String) -> String { text.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased() }

func impedanceLength(_ text: String?) -> Int64? {
    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
    if text.hasSuffix("mil") { return previewCoordinate(text) }
    // Decimal unit conversion preserves the saved decimal before rounding to authoritative ticks.
    for (unit, numerator) in [("mm", "100000000"), ("um", "100000"), ("m", "100000000000")] where text.hasSuffix(unit) {
        guard impedanceNumber(String(text.dropLast(unit.count))) != nil,
              let value = Decimal(string: String(text.dropLast(unit.count)), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        var ticks = value * Decimal(string: numerator)! / 254, rounded = Decimal()
        NSDecimalRound(&rounded, &ticks, 0, .plain)
        return Int64(NSDecimalNumber(decimal: rounded).stringValue)
    }
    return nil
}

private func impedanceDelay(_ text: String?) -> Double? {
    if let value = impedanceNumber(text, unit: "ps/in") { return value }
    guard let value = impedanceNumber(text, unit: "ns/m").map({ $0 * 25.4 }), value.isFinite else { return nil }
    return value
}

extension PcbLayerStack {
    static func impedance(_ p: [String: String]) -> (profiles: [ImpedanceProfile], used: Set<String>, layerIDs: [String: PcbLayer]) {
        let v9 = rows(p, prefix: "V9_IMPEDANCEPROFILE", separator: "_")
        let modern = !v9.isEmpty
        let profiles = modern ? v9 : rows(p, prefix: "IMPEDANCEPROFILE_V8_", separator: "")
        let traces = rows(p, prefix: modern ? "V9_TRACEIMPEDANCE" : "TRACEIMPEDANCE_V8_", separator: modern ? "_" : "")
        var layerIDs: [String: PcbLayer] = [:], used: Set<String> = []
        for (_, fields) in rows(p, prefix: "LAYER_V8_", separator: "") + rows(p, prefix: "V9_STACK_LAYER", separator: "_") {
            if let id = fields["ID"], let raw = fields["LAYERID"].flatMap(UInt32.init) { layerIDs[impedanceID(id)] = PcbLayer(raw) }
        }
        func layer(_ text: String?) -> PcbLayer? {
            guard let text else { return nil }
            let value = modern ? UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines)).map(PcbLayer.init) : layerIDs[impedanceID(text)]
            return value?.rawValue == 0x0103_0000 ? nil : value
        }
        let result = profiles.map { row, fields in
            let prefix = modern ? "V9_IMPEDANCEPROFILE\(row)_" : "IMPEDANCEPROFILE_V8_\(row)"
            func field(_ key: String) -> String? { used.insert(prefix + key); return fields[key] }
            var profile = ImpedanceProfile(id: field("ID"))
            profile.row = row
            profile.name = field("NAME")
            profile.displayName = modern ? field("DISPLAY_NAME") : field("DESCRIPTION").flatMap { $0.isEmpty ? nil : $0 }
            profile.targetOhms = impedanceNumber(field("IMPEDANCE"), unit: modern ? "" : "ohm")
            profile.tolerancePercent = impedanceNumber(field(modern ? "IMPEDANCE_TOLERANCE" : "TOLERANCE"), unit: modern ? "" : "%")
            profile.isDifferential = modern ? impedanceBool(field("ISDIFFPAIR")) : field("TYPE").flatMap { ["0": false, "1": true][$0] }
            profile.isCoplanar = modern ? impedanceBool(field("ISCOPLANAR")) : nil
            profile.solutions = traces.compactMap { index, t in
                guard let id = profile.id, let owner = t[modern ? "PROFILE_ID" : "PROFILEID"], impedanceID(id) == impedanceID(owner) else { return nil }
                let prefix = modern ? "V9_TRACEIMPEDANCE\(index)_" : "TRACEIMPEDANCE_V8_\(index)"
                func f(_ v9: String, _ v8: String) -> String? {
                    let key = modern ? v9 : v8
                    guard !key.isEmpty else { return nil }
                    used.insert(prefix + key); return t[key]
                }
                _ = f("PROFILE_ID", "PROFILEID")
                var s = TraceSolution(id: index)
                s.substackID = f("SUBSTACK_ID", "SUBSTACKID")
                s.layer = layer(f("LAYER_V7ID", "LAYERID"))
                s.topReference = layer(f("REF_TOP_V7ID", "TOPREFID")); s.bottomReference = layer(f("REF_BOT_V7ID", "BOTREFID"))
                s.enabled = impedanceBool(f("ENABLED", ""))
                s.widthTicks = impedanceLength(f("TRACE_WIDTH", "WIDTH"))
                s.minWidthTicks = impedanceLength(f("TRACE_MINWIDTH", "")); s.maxWidthTicks = impedanceLength(f("TRACE_MAXWIDTH", ""))
                s.gapTicks = impedanceLength(f("DIFF_PAIR_GAP", "GAP"))
                s.minGapTicks = impedanceLength(f("DIFF_PAIR_MINGAP", "")); s.maxGapTicks = impedanceLength(f("DIFF_PAIR_MAXGAP", ""))
                s.clearanceToPlaneTicks = impedanceLength(f("CLEARANCE_TO_PLANE", "CLEARANCETOPLANE"))
                s.etchFactor = impedanceNumber(f("ETCH_FACTOR", "ETCH"))
                s.useSolderMask = impedanceBool(f("USESOLDERMASK", "USESOLDERMASK"))
                s.maskThicknessOnTracesTicks = impedanceLength(f("SOLDERMASK_THICKNESS_ON_TOP_OF_TRACES", "COATEDHEIGHT1"))
                s.maskThicknessBetweenTracesTicks = impedanceLength(f("SOLDERMASK_THICKNESS_BETWEEN_TRACES", "COATEDHEIGHT2"))
                s.traceWidthLocked = impedanceBool(f("TRACEWIDTH_LOCKED", "")); s.traceGapLocked = impedanceBool(f("TRACEGAP_LOCKED", ""))
                s.impedance = impedanceNumber(f("CALC_IMPEDANCE", ""))
                s.errorPercent = impedanceNumber(f("IMPEDANCE_ERR", "IMPEDANCEERROR"), unit: modern ? "" : "%")
                s.propagationSpeed = f("PROPAGATION_SPEED", "")
                // Altium 26.1.1 saves a line it has not solved (not updated) with zero results: no saved solve.
                if modern, s.impedance == 0 { s.impedance = nil; s.errorPercent = nil; s.propagationSpeed = nil }
                if !modern {
                    s.structureName = f("", "TLTYPENAME")
                    s.z = impedanceNumber(f("", "_ELECTRICPARAMS_Z"), unit: "ohm")
                    s.zDiff = impedanceNumber(f("", "_ELECTRICPARAMS_ZDIF"), unit: "ohm")
                    s.zOdd = impedanceNumber(f("", "_ELECTRICPARAMS_ZO"), unit: "ohm")
                    s.zEven = impedanceNumber(f("", "_ELECTRICPARAMS_ZE"), unit: "ohm")
                    s.delayPsPerInch = impedanceDelay(f("", "_ELECTRICPARAMS_TP"))
                }
                return s
            }
            return profile
        }
        if p["V9_STACKCUSTOMDATA"] != nil { used.insert("V9_STACKCUSTOMDATA") }
        return (result, used, layerIDs)
    }

    /// The inflated `V9_STACKCUSTOMDATA` (base64 of zlib), its leading `?` byte kept; nil when it is not one.
    static func customXML(_ text: String) -> Data? {
        guard let packed = Data(base64Encoded: text), packed.count > 6,
              packed[0] & 0x0f == 8, packed[0] >> 4 <= 7,
              (Int(packed[0]) * 256 + Int(packed[1])) % 31 == 0, packed[1] & 0x20 == 0 else { return nil }
        // ponytail: embedded stack XML is capped at 8 MiB; raise only when an observed document requires more.
        let limit = 8 * 1024 * 1024
        var xml = Data(count: limit + 1)
        let count = xml.withUnsafeMutableBytes { output in
            packed.withUnsafeBytes { input in
                compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, limit + 1,
                                          input.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 2), packed.count - 6, nil, COMPRESSION_ZLIB)
            }
        }
        guard count > 0, count <= limit else { return nil }
        xml.count = count
        return xml
    }

    static func enrichImpedance(_ profiles: [ImpedanceProfile], xml text: String?, layerIDs: [String: PcbLayer]) -> ImpedanceData {
        guard let text else { return ImpedanceData(profiles: profiles) }
        func failure() -> ImpedanceData { ImpedanceData(profiles: profiles, issues: ["Cannot decode V9_STACKCUSTOMDATA impedance XML."]) }
        guard var xml = customXML(text) else { return failure() }
        if xml.first == 0x3f { xml.removeFirst() }
        let reader = ImpedanceXML(), parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false; parser.delegate = reader
        guard parser.parse(), reader.rootSeen else { return failure() }
        var result = profiles
        for i in result.indices {
            guard let id = result[i].id.map(impedanceID), let profile = reader.profiles[id] else { continue }
            if result[i].targetOhms == nil { result[i].targetOhms = impedanceNumber(profile["Impedance"], unit: "ohm") }
            if result[i].tolerancePercent == nil { result[i].tolerancePercent = impedanceNumber(profile["Tolerance"], unit: "%") }
            for j in result[i].solutions.indices {
                let s = result[i].solutions[j]
                let matches = reader.lines.filter {
                    $0.profile == id && $0.attributes["LayerId"].flatMap { layerIDs[impedanceID($0)] } == s.layer
                        && s.layer != nil && (s.substackID == nil || $0.attributes["StackId"].map(impedanceID) == s.substackID.map(impedanceID))
                }
                guard matches.count == 1, let line = matches.first else { continue }
                result[i].solutions[j].structureName = line.attributes["TLTypeName"]
                // Altium-saved coated V9 lines carry no USESOLDERMASK key; their XML line says UseSolderMask="True" (corpus Urukul, Fastino, DM3370).
                if s.useSolderMask == nil { result[i].solutions[j].useSolderMask = impedanceBool(line.attributes["UseSolderMask"]) }
                result[i].solutions[j].z = impedanceNumber(line.electric["Z"], unit: "ohm")
                result[i].solutions[j].zDiff = impedanceNumber(line.electric["Zdif"], unit: "ohm")
                result[i].solutions[j].zOdd = impedanceNumber(line.electric["Zo"], unit: "ohm")
                result[i].solutions[j].zEven = impedanceNumber(line.electric["Ze"], unit: "ohm")
                result[i].solutions[j].delayPsPerInch = impedanceDelay(line.electric["TP"])
            }
        }
        return ImpedanceData(profiles: result, layers: reader.layers, symmetric: reader.symmetric)
    }
}

private final class ImpedanceXML: NSObject, XMLParserDelegate {
    struct Line { var profile: String; var attributes: [String: String]; var electric: [String: String] = [:] }
    var rootSeen = false
    var profiles: [String: [String: String]] = [:]
    var lines: [Line] = []
    var layers: [PcbLayerStack.XMLLayer] = []
    var symmetric = false
    private var path: [String] = [], profile: String?, property: (name: String, type: String, text: String)?
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        path.append(name)
        if path.count == 1 {
            guard name == "StackupDocument" else { parser.abortParsing(); return }
            rootSeen = true
        }
        if path.suffix(3) == ["Stackup", "ImpedanceProfiles", "ImpedanceProfile"], let id = attributes["Id"] {
            profile = impedanceID(id); profiles[profile!] = attributes
        } else if path.suffix(3) == ["ImpedanceProfile", "TransmissionLines", "TransmissionLine"], let profile {
            lines.append(Line(profile: profile, attributes: attributes))
        } else if path.suffix(2) == ["TransmissionLine", "ElectricParameters"], !lines.isEmpty {
            lines[lines.count - 1].electric = attributes
        } else if path.suffix(3) == ["Stackup", "Stacks", "Stack"] {
            symmetric = symmetric || attributes["IsSymmetric"]?.lowercased() == "true"
        } else if path.suffix(4) == ["Stacks", "Stack", "Layers", "Layer"] {
            layers.append(PcbLayerStack.XMLLayer(id: attributes["Id"] ?? "", name: attributes["Name"] ?? "", properties: [:], materialIsReference: false))
        } else if path.suffix(5) == ["Stack", "Layers", "Layer", "Properties", "Property"], !layers.isEmpty {
            property = (attributes["Name"] ?? "", attributes["Type"] ?? "", "")
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { property?.text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "ImpedanceProfile" { profile = nil }
        if name == "Property", let property {
            if layers[layers.count - 1].properties[property.name] == nil { layers[layers.count - 1].properties[property.name] = property.text }
            if property.name == "Material", property.type == "EntityReference" { layers[layers.count - 1].materialIsReference = true }
            self.property = nil
        }
        path.removeLast()
    }
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { parser.abortParsing() }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { parser.abortParsing() }
}

/// The inflated `V9_STACKCUSTOMDATA` cut into elements with the byte ranges of their attribute values and text, so an edit
/// replaces exactly those bytes and every other byte stays as saved. A minimal scanner for Altium's machine-written XML
/// comments, CDATA, DTDs and mismatched tags are refused.
struct StackXML {
    struct Element {
        var name: String
        var parent: Int?
        var attributes: [String: Range<Int>] = [:]
        /// The text of an element without child elements.
        var content: Range<Int>?
        /// The element from its `<` to the end of its closing tag.
        var range: Range<Int> = 0..<0
    }
    let bytes: [UInt8]
    private(set) var elements: [Element] = []

    init(_ data: Data) throws {
        bytes = [UInt8](data)
        let b = bytes, n = b.count
        func fail() -> PcbConstraintEditError { .refused("The embedded layer stack XML is not in the plain form that can be edited.") }
        func space(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A }
        func find(_ c: UInt8, from i: Int) -> Int? { b[i...].firstIndex(of: c) }
        var open: [(index: Int, start: Int, children: Bool, tag: Int)] = []
        // The leading `?` byte is not XML.
        var i = b.first == UInt8(ascii: "?") ? 1 : 0
        while i < n {
            guard b[i] == UInt8(ascii: "<") else { i += 1; continue }
            guard i + 1 < n else { throw fail() }
            switch b[i + 1] {
            case UInt8(ascii: "?"):
                guard let end = find(UInt8(ascii: ">"), from: i), b[end - 1] == UInt8(ascii: "?") else { throw fail() }
                i = end + 1
            case UInt8(ascii: "!"): throw fail()
            case UInt8(ascii: "/"):
                guard let end = find(UInt8(ascii: ">"), from: i), let top = open.popLast(),
                      String(decoding: b[i + 2..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces) == elements[top.index].name else { throw fail() }
                if !top.children { elements[top.index].content = top.start..<i }
                elements[top.index].range = top.tag..<end + 1
                i = end + 1
            default:
                var j = i + 1
                while j < n, !space(b[j]), b[j] != UInt8(ascii: "/"), b[j] != UInt8(ascii: ">") { j += 1 }
                var element = Element(name: String(decoding: b[i + 1..<j], as: UTF8.self), parent: open.last?.index)
                guard !element.name.isEmpty else { throw fail() }
                if !open.isEmpty { open[open.count - 1].children = true }
                var closed = false
                while true {
                    while j < n, space(b[j]) { j += 1 }
                    guard j < n else { throw fail() }
                    if b[j] == UInt8(ascii: ">") { j += 1; break }
                    if b[j] == UInt8(ascii: "/") {
                        guard j + 1 < n, b[j + 1] == UInt8(ascii: ">") else { throw fail() }
                        j += 2; closed = true; break
                    }
                    let start = j
                    while j < n, b[j] != UInt8(ascii: "="), !space(b[j]), b[j] != UInt8(ascii: ">") { j += 1 }
                    let name = String(decoding: b[start..<j], as: UTF8.self)
                    while j < n, space(b[j]) { j += 1 }
                    guard j + 1 < n, b[j] == UInt8(ascii: "=") else { throw fail() }
                    j += 1
                    while j < n, space(b[j]) { j += 1 }
                    guard j < n, b[j] == UInt8(ascii: "\"") || b[j] == UInt8(ascii: "'"), let end = find(b[j], from: j + 1),
                          !b[j + 1..<end].contains(UInt8(ascii: "<")), !name.isEmpty, element.attributes[name] == nil else { throw fail() }
                    element.attributes[name] = j + 1..<end
                    j = end + 1
                }
                element.range = i..<j
                elements.append(element)
                if !closed { open.append((elements.count - 1, j, false, i)) }
                i = j
            }
        }
        guard open.isEmpty, elements.first?.name == "StackupDocument", elements.dropFirst().allSatisfy({ $0.parent != nil }) else { throw fail() }
    }

    /// Child elements of `parent` (nil: the root) named `name`, in document order.
    func children(_ parent: Int?, _ name: String) -> [Int] {
        elements.indices.filter { elements[$0].parent == parent && elements[$0].name == name }
    }

    /// The one element down `path` from `parent`; nil when absent or repeated.
    func only(_ parent: Int?, _ path: String...) -> Int? {
        var at = parent
        for name in path {
            let found = children(at, name)
            guard found.count == 1 else { return nil }
            at = found[0]
        }
        return at
    }

    func attribute(_ element: Int, _ name: String) -> String? { elements[element].attributes[name].map(text) }

    /// The text of a value range, entities replaced.
    func text(_ range: Range<Int>) -> String {
        var s = String(decoding: bytes[range], as: UTF8.self)
        guard s.contains("&") else { return s }
        for (entity, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'")] { s = s.replacingOccurrences(of: entity, with: c) }
        s = s.replacing(#/&#(x[0-9A-Fa-f]+|[0-9]+);/#) { m in
            let v = m.1.hasPrefix("x") ? UInt32(m.1.dropFirst(), radix: 16) : UInt32(m.1)
            return v.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(m.0)
        }
        return s.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// `value` written for the value range `range`: `&`, `<`, `>` and the attribute's quote become entities.
    func escaped(_ value: String, at range: Range<Int>) -> [UInt8] {
        var s = value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        if range.lowerBound > 0, bytes[range.lowerBound - 1] == UInt8(ascii: "\"") { s = s.replacingOccurrences(of: "\"", with: "&quot;") }
        if range.lowerBound > 0, bytes[range.lowerBound - 1] == UInt8(ascii: "'") { s = s.replacingOccurrences(of: "'", with: "&apos;") }
        return Array(s.utf8)
    }
}
