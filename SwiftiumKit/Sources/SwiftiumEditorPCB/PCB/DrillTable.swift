import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The Drills page (owner board StackupIso `vias`), read-only, from the board's vias and stored values: via types with their
/// span against the stack, the saved drill pairs and whether vias use them, and saved back-drill data. No process (laser or
/// mechanical) is shown: the board saves none we decode.
public struct DrillTable {
    public typealias Kind = PcbDrills.Kind
    public struct Row: Equatable, Identifiable {
        public var group: ViaGroup
        public var kind: Kind
        public var span: String
        public var hole: String, pad: String
        /// Hole and pad exactly as saved (the cells' help); `hole` and `pad` are rounded for reading.
        public var holeExact = "", padExact = ""
        /// The saved drill pair whose layers are the span's ends, as "L1 – L2"; nil when none.
        public var pair: String?
        /// A blind or buried type no saved drill pair spans (`PcbDrills.ViaType.uncovered`).
        public var uncovered = false
        /// Why Show on Board would light nothing: the board draws no via whose span ends are not in its copper stack.
        public var showRefusal: String? {
            if group.vias.isEmpty { return "No vias of this type." }
            return group.drawn ? nil : "The span's layers are not in the board's copper stack, so the board does not draw these vias."
        }
        public var id: String { group.id }
    }
    public struct Pair: Equatable, Identifiable {
        public var id: Int
        /// The saved tokens (`TOP - MID1`) and the copper layers they name.
        public var saved: String
        public var low: UInt32?, high: UInt32?
        public var span: String
        /// Via types whose span ends are this pair's layers.
        public var types: Int
    }

    public let stack: PcbLayerStack
    public let rows: [Row]
    public let pairs: [Pair]
    /// Saved back-drill data (`PcbDrills.backDrill`).
    public var backDrill: [String] { drills.backDrill }
    private let drills: PcbDrills, unit: LengthUnit, locale: Locale

    public init(stack: PcbLayerStack, groups: [ViaGroup], rules: [PcbRules.Rule], unit: LengthUnit, locale: Locale = .current) {
        let drills = PcbDrills(stack: stack, groups: groups, rules: rules)
        self.stack = stack; self.drills = drills; self.unit = unit; self.locale = locale
        let copper = stack.layers.filter(\.kind.isCopper)
        func label(_ id: UInt32?) -> String { id.flatMap { id in copper.firstIndex { $0.layerID == id } }.map { "L\($0 + 1)" } ?? id.map { String(format: "0x%08X", $0) } ?? "—" }
        func span(_ a: UInt32?, _ b: UInt32?) -> String { "\(label(a)) – \(label(b))" }
        let pairs = drills.pairs.map { Pair(id: $0.id, saved: $0.saved, low: $0.low, high: $0.high, span: span($0.low, $0.high), types: $0.types) }
        self.pairs = pairs
        rows = drills.types.map { t in
            let g = t.group
            return Row(group: g, kind: t.kind, span: span(g.start, g.end), hole: Self.display(g.hole, unit, locale: locale), pad: Self.display(g.diameter, unit, locale: locale),
                       holeExact: Self.length(g.hole, unit, locale: locale), padExact: Self.length(g.diameter, unit, locale: locale), pair: t.pair.map { pairs[$0].span }, uncovered: t.uncovered)
        }
    }

    /// A length for reading: thousandths of a mm (0.2999994 mm shows 0.300 mm) or hundredths of a mil. Grouping and maths keep
    /// the exact ticks; `length` is the exact text.
    public static func display(_ ticks: Int64, _ unit: LengthUnit, locale: Locale = .current) -> String {
        let mm = unit == .mm
        return (Double(ticks) * (mm ? 254 / 1e8 : 1e-4)).formatted(.number.precision(.fractionLength(mm ? 3 : 2)).grouping(.never).locale(locale)) + (mm ? " mm" : " mil")
    }

    /// A length exactly as saved: 1 tick is 0.0001 mil or 0.00000254 mm, so mil shows 4 decimals and mm 8 (trailing zeros
    /// dropped); neighbouring tick values never read alike ("5 mil", "5.0001 mil").
    public static func length(_ ticks: Int64, _ unit: LengthUnit, locale: Locale = .current) -> String {
        unit == .mm ? PropertyFormat.number(Double(ticks) * 254 / 1e8, digits: 8, locale: locale) + " mm" : PropertyFormat.number(Double(ticks) / 1e4, digits: 4, locale: locale) + " mil"
    }

    /// A drill pair end (TOP, MIDn, BOTTOM) by its copper layer's stack name (`PcbDrills.drillLayer`).
    public static func drillEnd(_ end: String, in stack: PcbLayerStack) -> String {
        let name = PcbDrills.drillLayer(end).flatMap { id in stack.layers.first { $0.layerID == id }?.name.trimmingCharacters(in: .whitespaces) }
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? end.capitalized
    }

    public func row(_ id: String?) -> Row? { rows.first { $0.id == id } }
    /// The first type whose kind ("Blind") or span ("L1 – L2") is `name` (the `-stackupVia` hook).
    public func row(matching name: String) -> Row? { rows.first { $0.kind.rawValue == name || $0.span == name } }

    /// The span's thickness over the hole, as "4.9 : 1"; nil without a hole or a thickness (`PcbDrills.aspectRatio`).
    public func aspectRatio(_ g: ViaGroup) -> String? {
        drills.aspectRatio(g).map { $0.formatted(.number.precision(.fractionLength(1)).grouping(.never).locale(locale)) + " : 1" }
    }

    /// "8 vias · USB, HDMI": the count and up to two nets with the most vias (name order on ties); "no net" for vias without one.
    public static func usedBy(_ g: ViaGroup) -> String {
        let top = g.nets.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(2).map { $0.key.isEmpty ? "no net" : $0.key }
        return "\(g.count) via\(g.count == 1 ? "" : "s")" + (top.isEmpty ? "" : " · " + top.joined(separator: ", ")
            + (g.nets.count > 2 ? ", …" : ""))
    }

    /// The board-wide PlaneClearance rule for a span crossing a plane (`PcbDrills.planeClearance`): "0.508 mm (PlaneClearance)".
    public func planeClearance(_ g: ViaGroup) -> String? {
        drills.planeClearance(g).map { RuleDialogFacts(rule: $0.rule, unit: unit, locale: locale).display($0.clearance) + " (\($0.rule.name.isEmpty ? "PlaneClearance" : $0.rule.name))" }
    }

    /// The strip's facts for a via type.
    public func items(_ row: Row) -> [StackupLayerFacts.Item] {
        typealias Item = StackupLayerFacts.Item
        var items = [Item(name: "Type · span", value: "\(row.kind.rawValue) · \(row.span)"), Item(name: "Hole / pad", value: "\(row.hole) / \(row.pad)"),
                     Item(name: "Aspect ratio", value: aspectRatio(row.group) ?? ImpedanceFacts.none),
                     Item(name: "Used by", value: Self.usedBy(row.group)), Item(name: "Drill pair", value: row.pair ?? "No saved drill pair"),
                     Item(name: "Process", value: ImpedanceFacts.none)]
        if let clearance = planeClearance(row.group) { items.append(Item(name: "Plane clearance", value: clearance)) }
        if !backDrill.isEmpty { items.append(Item(name: "Back-drill (saved)", value: backDrill.joined(separator: ", "))) }
        return items
    }

    /// The selection bar for a via type (kind "Via type": the bar compacts a "Via" primitive to its own fields).
    public func info(_ row: Row) -> ObjectInfo {
        var info = ObjectInfo(kind: "Via type", title: "\(row.kind.rawValue) via · \(row.span)", subtitle: "⌀ \(row.hole) hole · \(row.pad) pad")
        info.notes = ["From the board's vias; read-only"]
        info.properties = items(row).map { .init($0.name, $0.value) }
        return info
    }

    /// The cut-away's barrel and pads for a via type whose ends are stack rows.
    public func overlay(_ row: Row) -> StackupCutawayGeometry.ViaOverlay? {
        guard let a = stack.layers.first(where: { $0.layerID == row.group.start }), let b = stack.layers.first(where: { $0.layerID == row.group.end }),
              row.group.hole > 0 || row.group.diameter > 0 else { return nil }
        return .init(start: a.id, end: b.id, hole: Double(row.group.hole) * 2.54e-6, pad: Double(row.group.diameter) * 2.54e-6,
                     holeText: "⌀ " + row.hole, padText: row.pad)
    }
}
