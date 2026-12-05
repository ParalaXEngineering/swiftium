import Foundation
import SwiftiumModel

/// A via type of a board version: its vias with one span, hole and pad (PE8). Grouped off the main actor (`groups`).
public struct ViaGroup: Equatable, Sendable, Identifiable {
    /// V7 layer ids, `start` the upper in the stack (layers the stack lacks: the lower id first).
    public var start: UInt32, end: UInt32
    /// Ticks.
    public var hole: Int64, diameter: Int64
    public var count = 0
    /// The board draws them: both span ends are in the board's copper stack (`Board.copperLayers`, what the scene builder spans)
    /// and the pad has a size.
    public var drawn = true
    /// Vias per net name ("" without a net).
    public var nets: [String: Int] = [:]
    public var vias: [ObjectRef] = []
    public var id: String { "\(start)-\(end)-\(hole)-\(diameter)" }

    public init(start: UInt32, end: UInt32, hole: Int64, diameter: Int64, count: Int = 0, drawn: Bool = true, nets: [String: Int] = [:], vias: [ObjectRef] = []) {
        self.start = start; self.end = end; self.hole = hole; self.diameter = diameter; self.count = count; self.drawn = drawn; self.nets = nets; self.vias = vias
    }

    /// The board's live vias by span, hole and pad, ordered by span (upper start first, then the longer), then hole and pad.
    public static func groups(_ board: Board) -> [ViaGroup] {
        let rows = board.layerStack.layers
        func position(_ id: UInt32) -> Int { rows.firstIndex { $0.layerID == id } ?? Int(id) }
        var names: [UInt32: String] = [:]
        for id in board.nets.ids { if let name = board.nets[id]?.name { names[id.slot] = name } }
        struct Key: Hashable { let start, end: UInt32, hole, diameter: Int64 }
        let copper = Set(board.copperLayers.map(\.rawValue))
        var groups: [Key: ViaGroup] = [:]
        let vias = board.vias, c = vias.columns
        for s in 0..<vias.slotCount where vias.isLive(s) {
            var (a, b) = (c.startLayer[s].rawValue, c.endLayer[s].rawValue)
            if position(a) > position(b) || (position(a) == position(b) && a > b) { swap(&a, &b) }
            let key = Key(start: a, end: b, hole: c.holeSize[s], diameter: c.diameter[s])
            // In place through the default subscript: no copy of the group's growing arrays per via.
            groups[key, default: ViaGroup(start: a, end: b, hole: key.hole, diameter: key.diameter,
                                          drawn: copper.contains(a) && copper.contains(b) && key.diameter > 0)].count += 1
            groups[key]!.nets[c.header.net[s] == .max ? "" : names[c.header.net[s]] ?? "", default: 0] += 1
            groups[key]!.vias.append(.primitive(board.document, PrimitiveRef(.vias, UInt32(s))))
        }
        return groups.values.sorted {
            (position($0.start), -position($0.end), $0.hole, $0.diameter) < (position($1.start), -position($1.end), $1.hole, $1.diameter)
        }
    }
}

/// The Drills page's facts of a board version (owner board StackupIso `vias`), from its vias and stored values: each via type's
/// kind against the stack and the saved drill pair that spans it, the saved drill pairs and how many types use them, and saved
/// back-drill data. No process (laser or mechanical): the board saves none we decode. `swiftium stackup drills` prints them.
public struct PcbDrills: Sendable {
    /// Through: the span's ends are the stack's outer copper layers; Blind: exactly one end is; Buried: neither; Same layer: both
    /// ends are one layer (no drill span); "—": an end is not a copper layer of the stack.
    public enum Kind: String, Sendable, Codable { case through = "Through", blind = "Blind", buried = "Buried", sameLayer = "Same layer", unknown = "—" }
    public struct ViaType: Equatable, Sendable {
        public var group: ViaGroup
        public var kind: Kind
        /// The first saved drill pair (`pairs` index) whose layers are the span's ends; nil when none.
        public var pair: Int?
        /// A blind or buried type no saved drill pair spans.
        public var uncovered: Bool { pair == nil && (kind == .blind || kind == .buried) }
    }
    public struct Pair: Equatable, Sendable, Codable {
        public var id: Int
        /// The saved tokens (`TOP - MID1`) and the copper layers (V7 ids) they name.
        public var saved: String
        public var low: UInt32?, high: UInt32?
        /// Via types whose span ends are this pair's layers.
        public var types: Int
    }

    public let stack: PcbLayerStack
    public let types: [ViaType]
    public let pairs: [Pair]
    /// Saved back-drill data: BackDrilling rules (by name) and stack back-drill spans (`DRILLPAIR_…BACKDRILL=TRUE`, by name).
    public let backDrill: [String]
    private let rules: [PcbRules.Rule]

    /// `rules`: the board's rules (PlaneClearance and BackDrilling are read).
    public init(stack: PcbLayerStack, groups: [ViaGroup], rules: [PcbRules.Rule]) {
        self.stack = stack; self.rules = rules
        let copper = stack.layers.filter(\.kind.isCopper)
        let pairs = stack.drillPairs.enumerated().map { i, saved in
            let ends = saved.components(separatedBy: " - ").map(Self.drillLayer)
            let low = ends.first ?? nil, high = ends.count == 2 ? ends[1] : nil
            return Pair(id: i, saved: saved, low: low, high: high, types: groups.count { Self.covers(low, high, $0) })
        }
        self.pairs = pairs
        types = groups.map { g in
            ViaType(group: g, kind: Self.kind(start: g.start, end: g.end, copper: copper), pair: pairs.firstIndex { Self.covers($0.low, $0.high, g) })
        }
        let spans = Dictionary(stack.raw.map { ($0.key, $0.value) }) { a, _ in a }
        let drilled = spans.keys.filter { $0.hasPrefix("DRILLPAIR_") && $0.hasSuffix("BACKDRILL") && spans[$0]?.uppercased() == "TRUE" }.sorted()
        backDrill = rules.filter { $0.kind == "BackDrilling" }.map { "Rule \($0.name.isEmpty ? "BackDrilling" : $0.name)" }
            + drilled.map { key in "Span " + (spans[String(key.dropLast("BACKDRILL".count)) + "NAME"] ?? key) }
    }

    /// A drill pair token's copper layer (V7 id): `TOP` 0x01000001, `BOTTOM` 0x0100FFFF, `MIDn` 0x01000001 + n.
    public static func drillLayer(_ token: String) -> UInt32? {
        let key = token.trimmingCharacters(in: .whitespaces).uppercased()
        return key == "TOP" ? 0x0100_0001 : key == "BOTTOM" ? 0x0100_FFFF : key.hasPrefix("MID") ? UInt32(key.dropFirst(3)).flatMap { UInt32(exactly: 0x0100_0001 + UInt64($0)) } : nil
    }

    /// A drill pair covers a via type when its two layers are the type's start and end layers, in either order (a same-layer
    /// span is no drill span).
    public static func covers(_ low: UInt32?, _ high: UInt32?, _ g: ViaGroup) -> Bool {
        guard let low, let high, g.start != g.end else { return false }
        return Set([low, high]) == Set([g.start, g.end])
    }

    public static func kind(start: UInt32, end: UInt32, copper: [PcbLayerStack.Layer]) -> Kind {
        if start == end { return copper.contains { $0.layerID == start } ? .sameLayer : .unknown }
        guard let outer = copper.first?.layerID, let last = copper.last?.layerID,
              copper.contains(where: { $0.layerID == start }), copper.contains(where: { $0.layerID == end }) else { return .unknown }
        let ends = [start, end].count { $0 == outer || $0 == last }
        return start != end && Set([start, end]) == Set([outer, last]) ? .through : ends >= 1 ? .blind : .buried
    }

    /// Stack rows from the start copper's top to the end copper's bottom, inclusive; nil when an end is not in the stack.
    public func spanRows(_ g: ViaGroup) -> ArraySlice<PcbLayerStack.Layer>? {
        guard let i = stack.layers.firstIndex(where: { $0.layerID == g.start }), let j = stack.layers.firstIndex(where: { $0.layerID == g.end }) else { return nil }
        return stack.layers[min(i, j)...max(i, j)]
    }

    /// The span's thickness (start copper top to end copper bottom, saved thicknesses) over the hole; nil without a hole or a
    /// thickness.
    public func aspectRatio(_ g: ViaGroup) -> Double? {
        guard g.hole > 0, g.start != g.end, let rows = spanRows(g), rows.allSatisfy({ $0.thicknessTicks != nil }) else { return nil }
        return Double(rows.reduce(0) { $0 + ($1.thicknessTicks ?? 0) }) / Double(g.hole)
    }

    /// The board-wide (scope `All`) enabled PlaneClearance rule of the highest priority with a saved Clearance, when the span
    /// crosses a plane layer. Scoped rules are not evaluated, so none is given for them.
    public func planeClearance(_ g: ViaGroup) -> (rule: PcbRules.Rule, clearance: String)? {
        guard spanRows(g)?.contains(where: { $0.kind == .plane }) == true else { return nil }
        let rule = rules.filter { $0.kind == "PlaneClearance" && $0.enabled && $0.scope1.trimmingCharacters(in: .whitespaces).lowercased() == "all" }
            .min { ($0.priority ?? .max) < ($1.priority ?? .max) }
        guard let rule, let raw = rule.constraints.first(where: { $0.key == "Clearance" })?.value, !raw.isEmpty else { return nil }
        return (rule, raw)
    }
}
