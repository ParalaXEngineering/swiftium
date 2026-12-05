import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// drc-view U1: the Rule Violations sidebar's list of the shown version's live violations (`ViolationMarker.liveViolations`,
/// so its total is the status bar's count): one group per rule, largest group first, its rows by shortfall (largest first,
/// as `PcbRuleCheck.Worst`). Built once per published live state on the viewer's detached task; texts that do not depend on
/// the unit are precomputed, the unit's (value, location) are formatted when shown. Pure.
public struct RuleViolationList: Sendable, Equatable {
    public typealias Key = PcbRuleCheck.Violation.Key

    /// One violation object: its kind ("Track", "Pad"), its name (a pad's "U3-7", a component's designator), its net and layer.
    public struct Object: Sendable, Equatable {
        public var kind: String
        public var name: String? = nil, net: String? = nil, layer: String? = nil
        /// The strip's Object cell: "Track · U3-7 · GND · Top Layer" (no net: "no net").
        public var text: String { ([kind, name, net ?? "no net", layer] as [String?]).compactMap { $0 }.joined(separator: " · ") }
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var violation: PcbRuleCheck.Violation
        public var id: Key { violation.key }
        /// The rule's `RULEKIND`.
        public var kind: String
        public var objects: [Object]
        /// The violation's layer name.
        public var layer: String
        /// "U3-7 <-> GND": each object's name, else its net, else its kind; a net kind's net name without objects.
        public var objectsLine: String
        /// "Track <-> Polygon · Top Layer".
        public var subLine: String
        /// Lowercased nets, names, object kinds, rule name and kind title, for the search.
        var haystack: String

        /// "0.12 < 0.2 mm"; "touching" (Short-Circuit); "open 12 mm" (Un-Routed Net); degrees for Acute Angle.
        public func value(_ unit: LengthUnit) -> String {
            let v = violation
            func number(_ ticks: Double) -> String { PropertyFormat.number(ticks / unit.ticks, digits: unit == .mm ? 3 : 2) }
            switch kind.lowercased() {
            case "shortcircuit": return "touching"
            case "unroutednet": return "open " + PropertyFormat.length(measured: v.measured, unit)
            case "netantennae": return "dangling " + PropertyFormat.length(measured: v.measured, unit)
            case "acuteangle": return "\(PropertyFormat.number(v.measured, digits: 1))° < \(PropertyFormat.number(v.required, digits: 1))°"
            default:
                guard v.required > 0 else { return PropertyFormat.length(measured: v.measured, unit) }
                return "\(number(v.measured)) \(v.measured < v.required ? "<" : ">") \(number(v.required)) \(unit.rawValue)"
            }
        }
        /// "X 12.345 · Y 6.789 mm".
        public func location(_ unit: LengthUnit) -> String {
            let digits = unit == .mm ? 3 : 1
            return "X \(PropertyFormat.number(violation.location.x / unit.ticks, digits: digits)) · Y \(PropertyFormat.number(violation.location.y / unit.ticks, digits: digits)) \(unit.rawValue)"
        }
    }

    public struct Group: Sendable, Equatable, Identifiable {
        /// The rule's position in the live state's rules (`Violation.Key.rule`).
        public var rule: Int
        public var id: Int { rule }
        public var name: String, kind: String
        /// The kind's display name (`ConstraintFacts.kindTitle`).
        public var kindTitle: String
        public var priority: Int?
        /// "scope 1 <-> scope 2" (unary kinds: scope 1).
        public var scope: String
        /// The rule's decoded constraint values, "Minimum Clearance 0.2mm" style (`PcbRules.Rule.summary`, ` · `-joined).
        public var constraint: String
        public var rows: [Row]
    }

    public var groups: [Group] = []
    /// Where each key is: group and row positions in `groups`.
    var index: [Key: (group: Int, row: Int)] = [:]
    /// Filter choices: every net, layer and object kind the rows name, sorted.
    public var nets: [String] = [], layers: [String] = [], objectKinds: [String] = []
    /// The rows a saved waiver names (`Violation.waived`): listed behind the Show filter, never in `total`.
    public private(set) var waivedCount = 0
    /// The open rows: the status bar's count.
    public var total: Int { index.count - waivedCount }

    public init() {}

    /// The list of `violations` (already filtered as the live markers are) and the `waived` ones (`PcbDrc.reportedWaived`)
    /// checked by `rules` on `board`.
    public init(_ violations: [PcbRuleCheck.Violation], waived: [PcbRuleCheck.Violation] = [], rules: [PcbRules.Rule], board: Board, layerName: (PcbLayer) -> String) {
        let violations = violations + waived
        waivedCount = waived.count
        let headers = board.primitiveTables.map(\.table.header)
        func netName(_ raw: UInt32) -> String? { NetID(board.document, raw).flatMap { board.nets[$0]?.name }.flatMap { $0.isEmpty ? nil : $0 } }
        func object(_ ref: ObjectRef) -> Object {
            switch ref {
            case let .primitive(_, p):
                let k = Int(p.kind.rawValue), s = Int(p.slot)
                let kind = k < 9 ? ["Track", "Arc", "Pad", "Via", "Fill", "Region", "Region", "Text", "Body"][k] : "Object"
                guard k < headers.count, s < headers[k].net.count else { return Object(kind: kind) }
                let h = headers[k], component = h.component[s]
                let designator = component == .max || Int(component) >= board.components.count ? nil : board.components.columns.designator[Int(component)]
                var name: String?
                if p.kind == .pads {
                    let joined = [designator, board.pads.columns.designator[s]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-")
                    name = joined.isEmpty ? nil : joined
                } else if let designator, !designator.isEmpty { name = designator }
                let layer = p.kind == .vias ? "\(layerName(board.vias.columns.startLayer[s]))-\(layerName(board.vias.columns.endLayer[s]))" : layerName(h.layer[s])
                // A keep-out (flag 0x0200) is checked without its saved net (`PcbCopper`), so it is not shown with one: a GND keep-out
                // against GND copper reads "Keep-out Region <-> GND", not "GND <-> GND".
                let keepout = s < h.flags.count && h.flags[s] & 0x0200 != 0
                return Object(kind: keepout ? "Keep-out \(kind)" : kind, name: name, net: keepout ? nil : netName(h.net[s]), layer: layer)
            case let .polygon(id):
                let s = Int(id.slot), ok = s < board.polygons.count
                return Object(kind: "Polygon", net: ok ? netName(board.polygons.columns.net[s]) : nil, layer: ok ? layerName(board.polygons.columns.layer[s]) : nil)
            case let .component(id):
                let s = Int(id.slot)
                return Object(kind: "Component", name: s < board.components.count ? board.components.columns.designator[s] : nil)
            default: return Object(kind: "Object")
            }
        }
        var byRule: [Int: [Row]] = [:]
        var nets = Set<String>(), layers = Set<String>(), kinds = Set<String>()
        for v in violations {
            let rule = rules.indices.contains(v.key.rule) ? rules[v.key.rule] : nil, kind = rule?.kind ?? ""
            let objects = v.objects.map(object), layer = layerName(v.layer)
            let names = objects.map { $0.name ?? $0.net ?? $0.kind }
            let line = names.isEmpty ? v.designator ?? ConstraintFacts.kindTitle(kind) : names.joined(separator: " <-> ")
            let sub = (objects.isEmpty ? "" : objects.map(\.kind).joined(separator: " <-> ") + " · ") + layer
            let words = objects.flatMap { [$0.kind, $0.name, $0.net] }.compactMap { $0 } + [v.designator, rule?.name ?? v.rule, ConstraintFacts.kindTitle(kind)].compactMap { $0 }
            byRule[v.key.rule, default: []].append(Row(violation: v, kind: kind, objects: objects, layer: layer, objectsLine: line, subLine: sub,
                                                       haystack: words.joined(separator: "\n").lowercased()))
            nets.formUnion(objects.compactMap(\.net)); layers.insert(layer); kinds.formUnion(objects.map(\.kind))
        }
        groups = byRule.map { position, rows in
            let rule = rules.indices.contains(position) ? rules[position] : nil, kind = rule?.kind ?? ""
            let scope = [rule?.scope1, rule?.scope2].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " <-> ")
            return Group(rule: position, name: rule?.name ?? rows[0].violation.rule, kind: kind, kindTitle: ConstraintFacts.kindTitle(kind), priority: rule?.priority,
                         scope: scope, constraint: rule?.summary ?? "",
                         rows: rows.sorted(by: Self.precedes))
        }.sorted { ($1.rows.count, $0.rule) < ($0.rows.count, $1.rule) }
        for (g, group) in groups.enumerated() { for (r, row) in group.rows.enumerated() { index[row.id] = (g, r) } }
        self.nets = nets.sorted(); self.layers = layers.sorted(); objectKinds = kinds.sorted()
    }

    /// `PcbRuleCheck.Worst.precedes`: largest shortfall first, then by location.
    static func precedes(_ a: Row, _ b: Row) -> Bool {
        let a = a.violation, b = b.violation
        return (-abs(a.required - a.measured), a.location.x, a.location.y) < (-abs(b.required - b.measured), b.location.x, b.location.y)
    }

    public func row(_ key: Key) -> Row? { index[key].map { groups[$0.group].rows[$0.row] } }
    public func group(of key: Key) -> Group? { index[key].map { groups[$0.group] } }

    public static func == (a: Self, b: Self) -> Bool { a.groups == b.groups }

    /// The search and the "+ Filter" chips; empty (Show: open only) passes every open row.
    public struct Filter: Sendable, Equatable {
        public var query = "", net: String?, layer: String?, objectKind: String?
        /// The mockup's Show menu: open rows only (the default), open and waived, waived only.
        public var show = Show.open
        public enum Show: String, Sendable, CaseIterable { case open = "Open only", all = "Open and waived", waived = "Waived only" }
        public init(query: String = "", net: String? = nil, layer: String? = nil, objectKind: String? = nil, show: Show = .open) {
            self.query = query; self.net = net; self.layer = layer; self.objectKind = objectKind; self.show = show
        }
        public var isEmpty: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty && net == nil && layer == nil && objectKind == nil && show == .open }
    }

    /// The groups narrowed by `filter` (search: net, designator, rule name, object kind; case-insensitive; Show: open or waived
    /// rows), empty groups dropped.
    public func filtered(_ filter: Filter) -> [Group] {
        guard !filter.isEmpty || waivedCount > 0 else { return groups }
        let query = filter.query.trimmingCharacters(in: .whitespaces).lowercased()
        return groups.compactMap { group in
            var g = group
            g.rows = group.rows.filter { row in
                (filter.show == .all || row.violation.waived == (filter.show == .waived))
                    && (query.isEmpty || row.haystack.contains(query)) && (filter.layer == nil || row.layer == filter.layer)
                    && (filter.net == nil || row.objects.contains { $0.net == filter.net }) && (filter.objectKind == nil || row.objects.contains { $0.kind == filter.objectKind })
            }
            return g.rows.isEmpty ? nil : g
        }
    }

    /// Navigation order: the groups in order, their rows in order.
    public static func navigation(_ groups: [Group]) -> [Row] { groups.flatMap(\.rows) }

    /// The row `by` steps from `key` in `rows`, wrapping; from no key (or one not listed): the first row forward, the last backward.
    public static func step(_ rows: [Row], from key: Key?, by delta: Int) -> Row? {
        guard !rows.isEmpty else { return nil }
        guard let key, let i = rows.firstIndex(where: { $0.id == key }) else { return delta >= 0 ? rows.first : rows.last }
        return rows[((i + delta) % rows.count + rows.count) % rows.count]
    }

    /// Copy Report: the rows of `groups` tab-separated, one header line.
    public static func report(_ groups: [Group], unit: LengthUnit) -> String {
        let lines = groups.flatMap { g in g.rows.map { [g.kindTitle, g.name, $0.objectsLine, $0.layer, $0.value(unit), $0.location(unit)].joined(separator: "\t") } }
        return (["Rule\tRule name\tObjects\tLayer\tValue\tLocation"] + lines).joined(separator: "\n")
    }
}
