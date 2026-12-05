import Foundation
import SwiftiumModel

/// The compiled schematic netlist against another netlist (the PCB's pad nets, or an Altium netlist export), compared by
/// net membership partitions: which `designator.pin` keys are grouped together, then the names of the nets that match.
/// Only components present on both sides are compared; the others are listed.
public struct NetlistCheck: Codable, Sendable {
    public struct Netlist: Sendable {
        /// Net name and its pins (`U1.3`). Names can repeat (local nets of a hierarchical design).
        public var nets: [(name: String, pins: Set<String>)]
        /// Designators of every component, with or without pins on nets.
        public var components: Set<String>
        public init(nets: [(name: String, pins: Set<String>)], components: Set<String>) { self.nets = nets; self.components = components }
    }
    public struct NetRef: Codable, Sendable {
        public var name: String
        public var pins: [String]
    }
    /// Nets of both sides that share pins and are not one equal pair.
    public struct Difference: Codable, Sendable {
        /// `split` (one schematic net, several other nets), `merged` (the reverse), `mixed`, `pins` (one each, other
        /// members), `schematicOnly` (no pin has a net on the other side), `otherOnly` (no pin has a schematic net).
        public var kind: String
        public var schematic: [NetRef], other: [NetRef]
        /// Pins on a schematic net here without a net on the other side (pad without a net, or no such pad), and pins
        /// on another net here that no schematic net holds (every schematic pin is on a net: no such schematic pin).
        public var schematicOnlyPins: [String], otherOnlyPins: [String]
    }
    public struct NameMismatch: Codable, Sendable { public var schematic, other: String }

    public var schematicNets = 0, otherNets = 0
    /// Equal pin sets, and of these the ones with the same name. Altium matches net names case-insensitively and PCBs
    /// differ in case (OpenRex's stores every labelled net upper-cased: `RSTINn` is `RSTINN`; Urukul's keeps mixed
    /// case but has `MASTER_RESET` for `Master_RESET`), so case-only differences are counted apart.
    public var matched = 0, sameName = 0
    public var nameMismatches: [NameMismatch] = [], caseOnlyNames: [NameMismatch] = []
    public var differences: [Difference] = []
    /// Schematic nets of one pin whose pin has no net on the other side (Altium drops single-pin nets).
    public var singlePinNets: [String] = []
    public var schematicOnlyComponents: [String] = [], otherOnlyComponents: [String] = []

    public var partitionsMatch: Bool { differences.isEmpty }

    public init(schematic s: Netlist, other o: Netlist) {
        schematicOnlyComponents = s.components.subtracting(o.components).sorted(by: CompiledProject.natural)
        otherOnlyComponents = o.components.subtracting(s.components).sorted(by: CompiledProject.natural)
        func designator(_ pin: String) -> Substring { pin[..<(pin.lastIndex(of: ".") ?? pin.endIndex)] }
        let sNets = s.nets.map { (name: $0.name, pins: $0.pins.filter { o.components.contains(String(designator($0))) }) }.filter { !$0.pins.isEmpty }
        let oNets = o.nets.map { (name: $0.name, pins: $0.pins.filter { s.components.contains(String(designator($0))) }) }.filter { !$0.pins.isEmpty }
        schematicNets = sNets.count; otherNets = oNets.count
        // Union-find over both sides' nets (other nets offset by sNets.count), joined through shared pins.
        var parent = Array(0..<(sNets.count + oNets.count))
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        var sOf: [String: Int] = [:], oOf: [String: Int] = [:]
        for (i, n) in sNets.enumerated() { for p in n.pins { sOf[p] = i } }
        for (i, n) in oNets.enumerated() {
            for p in n.pins {
                oOf[p] = i
                if let j = sOf[p] { let (a, b) = (find(j), find(sNets.count + i)); if a != b { parent[a] = b } }
            }
        }
        var groups: [Int: (s: [Int], o: [Int])] = [:]
        for i in sNets.indices { groups[find(i), default: ([], [])].s.append(i) }
        for i in oNets.indices { groups[find(sNets.count + i), default: ([], [])].o.append(i) }
        func refs(_ nets: [(name: String, pins: Set<String>)], _ indices: [Int]) -> [NetRef] {
            indices.map { NetRef(name: nets[$0].name, pins: nets[$0].pins.sorted(by: CompiledProject.natural)) }.sorted { CompiledProject.natural($0.name, $1.name) }
        }
        for (s, o) in groups.values {
            if s.count == 1, o.count == 1, sNets[s[0]].pins == oNets[o[0]].pins {
                matched += 1
                let pair = NameMismatch(schematic: sNets[s[0]].name, other: oNets[o[0]].name)
                if pair.schematic == pair.other { sameName += 1 }
                else if pair.schematic.caseInsensitiveCompare(pair.other) == .orderedSame { caseOnlyNames.append(pair) } else { nameMismatches.append(pair) }
                continue
            }
            if s.count == 1, o.isEmpty, sNets[s[0]].pins.count == 1 { singlePinNets.append(sNets[s[0]].name); continue }
            let kind = switch (s.count, o.count) {
            case (_, 0): "schematicOnly"
            case (0, _): "otherOnly"
            case (1, 1): "pins"
            case (1, _): "split"
            case (_, 1): "merged"
            default: "mixed"
            }
            let sPins = s.flatMap { sNets[$0].pins }, oPins = o.flatMap { oNets[$0].pins }
            differences.append(.init(kind: kind, schematic: refs(sNets, s), other: refs(oNets, o),
                                     schematicOnlyPins: sPins.filter { oOf[$0] == nil }.sorted(by: CompiledProject.natural),
                                     otherOnlyPins: oPins.filter { sOf[$0] == nil }.sorted(by: CompiledProject.natural)))
        }
        func first(_ d: Difference) -> String { d.schematic.first?.name ?? d.other.first?.name ?? "" }
        differences.sort { $0.kind == $1.kind ? CompiledProject.natural(first($0), first($1)) : $0.kind < $1.kind }
        nameMismatches.sort { CompiledProject.natural($0.schematic, $1.schematic) }
        caseOnlyNames.sort { CompiledProject.natural($0.schematic, $1.schematic) }
        singlePinNets.sort(by: CompiledProject.natural)
    }

    /// The compiled nets by physical designator, every non-graphical component listed.
    public static func schematic(_ project: CompiledProject) -> Netlist {
        Netlist(nets: project.nets.map { ($0.name, Set($0.members.map(\.key))) }, components: Set(project.components.map(\.reference)))
    }

    /// The PCB's pad nets, each PCB component named by the schematic part linked to it; unlinked components keep
    /// their PCB (physical) designator.
    public static func pcb(_ project: CompiledProject) -> Netlist? {
        guard let pcb = project.pcb else { return nil }
        var name: [String: String] = [:]
        // By geometry key: components without a native unique ID stay distinct (TI FID7..FID18).
        for c in pcb.components { name[c.geometryKey] = c.designator }
        for c in project.components { if let id = c.pcbUniqueID { name[id] = c.reference } }
        var nets: [String: Set<String>] = [:]
        for (pad, net) in pcb.padNet {
            let dot = pad.firstIndex(of: ".")!
            nets[net, default: []].insert((name[String(pad[..<dot])] ?? String(pad[..<dot])) + pad[dot...])
        }
        return Netlist(nets: nets.map { ($0.key, $0.value) }, components: Set(pcb.components.map { name[$0.geometryKey]! }))
    }

    /// An Altium "Wire List" netlist export: `<<< Component List >>>` rows (value in 32 columns, designator,
    /// footprint), then `<<< Wire List >>>` nets as `[00040] NAME` followed by `NODE REFERENCE PIN ...` rows.
    public static func wireList(_ text: String) -> Netlist {
        var nets: [(name: String, pins: Set<String>)] = [], components = Set<String>(), section = ""
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            if line.hasPrefix("<<<") { section = String(line); continue }
            if section.contains("Component") {
                // ponytail: fixed 32-column value field; a longer value would shift the designator.
                if line.count > 32, let d = line.dropFirst(32).split(separator: " ").first { components.insert(String(d)) }
            } else if section.contains("Wire") {
                let fields = line.split(separator: " ")
                if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                    nets.append((line[line.index(after: close)...].trimmingCharacters(in: .whitespaces), []))
                } else if fields.count >= 2, !nets.isEmpty, line.first == " " {
                    nets[nets.count - 1].pins.insert(fields[0] + "." + fields[1])
                }
            }
        }
        return Netlist(nets: nets, components: components)
    }
}

/// A compiled project as Altium's "Wire List" netlist (Design > Netlist For Project > WireList): the component list and every
/// net of two or more pins. Byte-equal to goomba's exported SB0040B.NET (Latin-1 text, `text`).
public struct WireList: Codable, Sendable {
    public struct Component: Codable, Sendable { public var designator, comment, footprint: String }
    public struct Node: Codable, Sendable { public var designator, pin, pinName, pinType, value: String }
    public struct Net: Codable, Sendable {
        public var number: Int
        public var name: String
        public var nodes: [Node]
    }
    /// One per physical designator (multi-part components once), natural order.
    public var components: [Component]
    /// Numbered from 1 in name order over every net with a pin or a name (single-pin nets take a number and are left out, as
    /// Altium does; a named net with no pin is listed without nodes), listed from the highest number down.
    public var nets: [Net]

    /// Not Fitted parts stay listed, as in Altium's variant Wire List (native 2026-11-17: variant B, whose Pick Place drops R5,
    /// still lists R5 and its pins); an alternate part lists its own comment and footprint (assumed: no native alternate Wire List).
    /// `sheet`: `project` is one member sheet compiled on its own, as Altium's OutJob writes a SchDoc source: a net
    /// reaching a port on it stays listed even with one node, and nets are listed from number 1 up.
    public init(_ project: CompiledProject, sheet: Bool = false) {
        var seen = Set<String>()
        components = project.components.filter { seen.insert($0.reference).inserted }
            .sorted { CompiledProject.natural($0.reference, $1.reference) }
            .map { .init(designator: $0.reference, comment: Self.value($0.comment), footprint: $0.footprint) }
        var nets: [Net] = [], ported = Set<Int>()
        for net in project.nets {
            // A sheet list writes the schematic pin number, once per pin (U3 `5 FB`, whose footprint pin map gives pad 6).
            var seen = Set<PinKey>()
            let members = sheet ? net.members.filter { seen.insert(.init(component: $0.component, id: $0.id)).inserted } : net.members
            let nodes = members.map { m in
                let pin = sheet ? project.schematicPinDesignator(m) ?? m.pin : m.pin
                return Node(designator: m.designator, pin: pin, pinName: m.pinName, pinType: Self.type(m.electrical), value: Self.value(project.components[m.component].comment))
            }
            // A named net without any pin (a label on a wire reaching no pin) is numbered and listed with no nodes (B215).
            if !nodes.isEmpty || net.members.isEmpty {
                nets.append(.init(number: nets.count + 1, name: net.name, nodes: nodes))
                if sheet, net.namers.contains(where: { $0.kind == .port }) { ported.insert(nets.count) }
            }
        }
        let listed = nets.filter { $0.nodes.count > 1 || $0.nodes.isEmpty || ported.contains($0.number) }
        self.nets = sheet ? listed : listed.reversed()
    }

    /// A PcbDoc source: the board's components and pad nets with the PCB's net names and pad numbers, pin names
    /// empty and every pin `PASSIVE`; numbered and single-pad nets left out as for a project list, listed from number 1 up.
    public init(pcb: PCBSide) {
        var seen = Set<String>()
        components = pcb.components.filter { seen.insert($0.designator).inserted }
            .sorted { CompiledProject.natural($0.designator, $1.designator) }
            .map { .init(designator: $0.designator, comment: Self.value($0.comment), footprint: $0.footprint) }
        let value = Dictionary(components.map { ($0.designator, $0.comment) }, uniquingKeysWith: { first, _ in first })
        var nets: [Net] = []
        for net in pcb.nets.sorted(by: { Self.pcbOrder($0.name, $1.name) }) where !net.pads.isEmpty {
            // Two pads of one number (J2's shield pads `6`) are one node.
            let nodes = Array(Set(net.pads)).map { pad in
                let dot = pad.firstIndex(of: ".")!, designator = String(pad[..<dot])
                return Node(designator: designator, pin: String(pad[pad.index(after: dot)...]), pinName: "", pinType: "PASSIVE", value: value[designator] ?? "*")
            }.sorted { $0.designator != $1.designator ? CompiledProject.natural($0.designator, $1.designator) : CompiledProject.natural($0.pin, $1.pin) }
            nets.append(.init(number: nets.count + 1, name: net.name, nodes: nodes))
        }
        self.nets = nets.filter { $0.nodes.count > 1 }
    }

    private struct PinKey: Hashable { let component: Int; let id: SchematicNodeID }

    /// A component without a Comment (missing or empty) lists `*` as its value (native; an empty value is treated like a missing one).
    static func value(_ comment: String) -> String { comment.isEmpty ? "*" : comment }

    /// Altium's pin type names; a pin without a type is passive.
    static func type(_ electrical: SchematicElectricalType?) -> String {
        switch electrical {
        case .input: "INPUT"; case .inputOutput: "I/O"; case .output: "OUTPUT"; case .openCollector: "OPEN COLLECTOR"
        case .hiZ: "HIZ"; case .openEmitter: "OPEN EMITTER"; case .power: "POWER"; case .passive, nil: "PASSIVE"
        }
    }

    /// The `.NET` file text: fixed columns (value 32, designator 15; nodes 11, 8, 15 and 12 after an 8-space indent), LF.
    /// A designator, pin and pin name field is cut to its column, then its leading spaces dropped (goomba U5 pin ` PIO0_14/ADC_2/ACMP_I3`
    /// writes `PIO0_14/ADC_2/ `); the component value and the pin type are padded, never cut. Encode it with `data`.
    public var text: String {
        func pad(_ s: String, _ width: Int, cut: Bool = true) -> String {
            let field = (cut ? s.prefix(width) : s[...]).drop { $0 == " " }
            return field + String(repeating: " ", count: max(0, width - field.count))
        }
        var out = "Wire List\n\n<<< Component List >>>\n"
        for c in components { out += pad(c.comment, 32, cut: false) + pad(c.designator, 15) + c.footprint + "\n" }
        out += "\n<<< Wire List >>>\n\n  NODE  REFERENCE  PIN #   PIN NAME       PIN TYPE    PART VALUE\n\n"
        for net in nets {
            out += "[" + String(repeating: "0", count: max(0, 5 - String(net.number).count)) + String(net.number) + "] " + net.name + "\n"
            for n in net.nodes { out += "        " + pad(n.designator, 11) + pad(n.pin, 8) + pad(n.pinName, 15) + pad(n.pinType, 12, cut: false) + n.value + "\n" }
            out += "\n"
        }
        return out
    }

    /// Altium's PCB list order (`ST_SWCLK` before `STM32_BUTTON_A`): natural, `_` before digits and letters.
    /// ponytail: other punctuation keeps its code point; extend when a native list shows it.
    static func pcbOrder(_ a: String, _ b: String) -> Bool {
        CompiledProject.natural(a.replacingOccurrences(of: "_", with: "\u{1}"), b.replacingOccurrences(of: "_", with: "\u{1}"))
    }

    /// `text` in Latin-1, as Altium writes it: other characters best fit (goomba's U+2010 hyphens are written `-`), else `?`.
    public var data: Data {
        Data(text.unicodeScalars.map { c -> UInt8 in
            if c.value < 256 { return UInt8(c.value) }
            switch c.value {
            case 0x2010...0x2015, 0x2212: return UInt8(ascii: "-")
            case 0x2018, 0x2019: return UInt8(ascii: "'")
            case 0x201C, 0x201D: return UInt8(ascii: "\"")
            default: return UInt8(ascii: "?")
            }
        })
    }
}

extension CompiledProject {
    /// A member's pin number as drawn on its sheet (`pin` is the footprint pad); nil when the sheet is not at hand.
    func schematicPinDesignator(_ member: Member) -> String? {
        let sheet = graph.sheetOf[components[member.component].instance]
        guard sheet < probeSheets.count else { return nil }
        return probeSheets[sheet].sheet.nodes[member.id]?.properties["DESIGNATOR"]
    }
}
