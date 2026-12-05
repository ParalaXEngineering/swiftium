import Foundation
import SwiftiumModel
import SwiftiumSession

/// What the Constraint Manager shows, as text from Q7c's view and the decoded rule values only; "—" where the board has none.
public struct ConstraintFacts {
    public typealias View = PcbConstraintView
    public struct Part: Equatable { public var kind: String, id: String }
    public struct Column: Identifiable, Equatable {
        public var id: String
        /// The header; `name` is the short form (selection bar title).
        public var title: String, name: String
        public var parts: [Part]
        public var width: CGFloat
        public var sans = false
    }
    public struct CellText: Equatable {
        public var text: String
        public var source: View.Source?
        public var note: String?
        /// The winning rule's index; nil for "—".
        public var rule: Int?
        /// The cell the selection names: the first of the column's parts present.
        public var part: Part?
        /// A column of several kinds (Physical's Length): each shown value with its own rule and source; empty for one value.
        public var pieces: [Piece] = []
        /// A class whose member nets differ: how many values they have (the text is the most common).
        public var mixed: Int?
        public init(text: String, source: View.Source? = nil, note: String? = nil, rule: Int? = nil, part: Part? = nil, pieces: [Piece] = [], mixed: Int? = nil) {
            self.text = text; self.source = source; self.note = note; self.rule = rule; self.part = part; self.pieces = pieces; self.mixed = mixed
        }
    }
    public struct Piece: Equatable { public var text: String, source: View.Source, rule: Int, part: Part }
    public struct VisibleRow { public var row: View.Row, depth: Int }
    public struct Category: Identifiable, Equatable {
        public var group: String, title: String
        public var kinds: [String]
        public var id: String { title }
    }
    public struct Chip: Equatable {
        public enum Style: Equatable { case pair, net, netClass, all, other }
        public var text: String, style: Style
    }
    public static let none = "—"

    public let view: View
    public let unit: LengthUnit
    /// The number format of the shown lengths (tests pass en_US).
    public let locale: Locale
    /// Immutable indexes belong to a loaded result; unit changes only change formatting.
    public final class Index: Sendable {
        public let entries: [Int: View.RuleEntry]
        public let ruleCounts: [String: Int]
        public let entriesByKind: [String: [View.RuleEntry]]
        public let flat: [View.Row]
        public let parents: [String: View.Row]
        public let rows: [String: View.Row]
        public let defaultCollapsed: Set<String>
        public init(_ view: View) {
            var entries: [Int: View.RuleEntry] = [:], counts: [String: Int] = [:], byKind: [String: [View.RuleEntry]] = [:]
            for group in view.byRule {
                for entry in group.rules { entries[entry.id] = entry; counts[group.kind, default: 0] += 1; byKind[group.kind, default: []].append(entry) }
            }
            self.entries = entries; ruleCounts = counts; entriesByKind = byKind
            var flat: [View.Row] = [], parents: [String: View.Row] = [:], rows: [String: View.Row] = [:]
            func walk(_ row: View.Row) { flat.append(row); rows[row.id] = row; for child in row.children { parents[child.id] = row; walk(child) } }
            view.rows.forEach(walk)
            self.flat = flat; self.parents = parents; self.rows = rows
            defaultCollapsed = flat.count > 60 ? Set(flat.filter { $0.kind == .netClass || $0.kind == .differentialPair }.map(\.id)) : []
        }
    }
    public let index: Index
    public var entries: [Int: View.RuleEntry] { index.entries }
    private var ruleCounts: [String: Int] { index.ruleCounts }
    private var flat: [View.Row] { index.flat }
    private var parents: [String: View.Row] { index.parents }
    public init(view: View, unit: LengthUnit, locale: Locale = .current) { self.view = view; self.unit = unit; self.locale = locale; index = .init(view) }
    public init(content: ConstraintsContent, unit: LengthUnit, locale: Locale = .current) { view = content.view; self.unit = unit; self.locale = locale; index = content.index }

    public static func title(_ domain: View.Domain) -> String {
        switch domain { case .physical: "Physical"; case .electrical: "Electrical"; case .highSpeed: "High Speed"; case .manufacturing: "Fabrication" }
    }

    // MARK: By Object

    private static let layout: [View.Domain: [(title: String, name: String, kinds: [String], width: CGFloat)]] = [
        .physical: [("Width min / pref. / max", "Width", ["Width"], 280), ("Clearance", "Clearance", ["Clearance"], 96),
                    ("Impedance Profile", "Impedance Profile", ["ImpedanceProfile"], 140), ("Via hole / dia.", "Via", ["RoutingVias"], 120),
                    ("Routing Layers", "Routing Layers", ["RoutingLayers"], 130), ("Length", "Length", ["Length", "MatchedLengths"], 130)],
        .electrical: [("Clearance", "Clearance", ["Clearance"], 120), ("Short-Circuit", "Short-Circuit", ["ShortCircuit"], 140),
                      ("Un-Routed Net", "Un-Routed Net", ["UnRoutedNet"], 200)],
        .highSpeed: [("Length", "Length", ["Length"], 150), ("Matched Lengths", "Matched Lengths", ["MatchedLengths"], 130),
                     ("Impedance Profile", "Impedance Profile", ["ImpedanceProfile"], 140),
                     ("Diff. Pair Gap min / pref. / max", "Differential Pair Gap", ["DiffPairsRouting"], 200)],
        .manufacturing: [("Hole Size min / max", "Hole Size", ["HoleSize"], 140), ("Annular Ring", "Annular Ring", ["MinimumAnnularRing"], 110),
                         ("Solder Mask", "Solder Mask Expansion", ["SolderMaskExpansion"], 100), ("Paste Mask", "Paste Mask Expansion", ["PasteMaskExpansion"], 100),
                         ("Silk to Pads", "Silkscreen over Pads", ["SilkscreenOverComponentPads"], 100),
                         ("Silk to Mask", "Silk to Solder Mask", ["SilkToSolderMaskClearance"], 100), ("Silk to Silk", "Silk to Silk", ["SilkToSilkClearance"], 100)],
    ]

    /// The domain's columns, each naming Q7c's columns (the domain's own, else the kind's in another domain, as Physical's Length).
    public func columns(_ domain: View.Domain) -> [Column] {
        (Self.layout[domain] ?? []).map { item in
            let parts = item.kinds.compactMap { kind in
                (view.columns.first { $0.kind == kind && $0.domain == domain } ?? view.columns.first { $0.kind == kind }).map { Part(kind: kind, id: $0.id) }
            }
            return Column(id: Self.title(domain) + ":" + item.name, title: item.title, name: item.name, parts: parts, width: item.width, sans: item.kinds == ["RoutingLayers"])
        }
    }

    public func cell(_ row: View.Row, _ column: Column) -> CellText {
        let cells = column.parts.compactMap { part in (row.members?[part.id] ?? row.cells[part.id]).map { (part, $0) } }
        guard let first = cells.first else { return .init(text: Self.none) }
        let pieces = cells.compactMap { part, c -> Piece? in
            let t = text(part.kind, c.values)
            return t == Self.none ? nil : Piece(text: t, source: c.source, rule: c.ruleIndex, part: part)
        }
        var texts = pieces.map(\.text)
        let sources = cells.map(\.1.source)
        let source: View.Source = sources.contains(.overrides) ? .overrides : sources.contains(.definedHere) ? .definedHere : first.1.source
        let lead = cells.first { $0.1.source == source } ?? first
        // A profile saved with an empty name: Q7c's Name is empty; the rule's link carries the profile's display name.
        if lead.0.kind == "ImpedanceProfile", texts.isEmpty, let name = profileName(entries[lead.1.ruleIndex]?.rule) { texts = [name] }
        let profile = column.parts.first?.kind == "Width" && entries[lead.1.ruleIndex]?.rule.impedanceProfileDriven == true
        return .init(text: texts.isEmpty ? Self.none : texts.joined(separator: " · "), source: source, note: profile ? "from profile" : nil,
                     rule: lead.1.ruleIndex, part: lead.0, pieces: pieces.count > 1 ? pieces : [], mixed: cells.compactMap(\.1.mixed).max())
    }

    private func profileName(_ rule: PcbRules.Rule?) -> String? {
        guard let rule, rule.impedanceProfileDriven == true, let name = rule.impedanceProfileDisplayName?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return name
    }

    /// Q7c's "Defined in", naming the profile by its display name when its saved name is empty.
    public func origin(_ entry: View.RuleEntry) -> String {
        let prefix = "Impedance profile"
        guard entry.definedIn.hasPrefix(prefix), [" ", " —", ""].contains(String(entry.definedIn.dropFirst(prefix.count))),
              let name = profileName(entry.rule) else { return entry.definedIn }
        return prefix + " " + name
    }

    /// "Defined on <row>" / "Inherited from <row>" for the selection bar and accessibility.
    public func level(_ c: CellText, row: View.Row) -> String { level(c.source, row: row) }

    public func level(_ source: View.Source?, row: View.Row) -> String {
        switch source {
        case .definedHere?: "Defined on \(label(row).title)"
        case .overrides?: "Defined on \(label(row).title) · overrides inherited"
        case .inherited(let from)?: "Inherited from \(index.rows[from.id].map { label($0).title } ?? from.name)"
        case nil: "No rule"
        }
    }

    public func label(_ row: View.Row) -> (title: String, count: String?) {
        switch row.kind {
        case .default: ("Default · all nets", nil)
        // Counted on the unfiltered row: a search or the navigator focus hides members, not class size.
        case .netClass: ("Class \(row.name)", "\(nets(self.row(row.id) ?? row).count)")
        case .differentialPair: (row.children.count == 2 ? "\(row.name) (\(row.children[0].name) / \(row.children[1].name))" : row.name, nil)
        case .net: (row.name, nil)
        }
    }

    /// The row's nets (its subtree's, each once); Default names none (all nets).
    public func nets(_ row: View.Row) -> [String] {
        guard row.kind != .default else { return [] }
        var seen = Set<String>(), result: [String] = []
        func walk(_ r: View.Row) {
            if r.kind == .net, seen.insert(r.name.lowercased()).inserted { result.append(r.name) }
            r.children.forEach(walk)
        }
        walk(row)
        return result
    }

    public func row(_ id: String) -> View.Row? { index.rows[id] }

    public func ancestors(_ id: String) -> Set<String> {
        var result = Set<String>(), current = id
        while let parent = parents[current] { result.insert(parent.id); current = parent.id }
        return result
    }

    /// Over 60 rows, classes and pairs start folded so the board's classes read at a glance.
    public var defaultCollapsed: Set<String> {
        index.defaultCollapsed
    }

    /// The navigator's focus: only class rows (without their nets) or only pair rows, with their ancestors.
    public func focused(_ rows: [View.Row], _ focus: ConstraintsState.Focus?) -> [View.Row] {
        guard let focus else { return rows }
        func keep(_ row: View.Row) -> View.Row? {
            if focus == .classes, row.kind == .netClass { var r = row; r.children = []; return r }
            if focus == .pairs, row.kind == .differentialPair { return row }
            var r = row
            r.children = row.children.compactMap(keep)
            return row.kind == .default || !r.children.isEmpty ? r : nil
        }
        return rows.compactMap(keep)
    }

    public func visible(_ rows: [View.Row], collapsed: Set<String>) -> [VisibleRow] {
        var result: [VisibleRow] = []
        func walk(_ row: View.Row, _ depth: Int) {
            result.append(.init(row: row, depth: depth))
            if !collapsed.contains(row.id) { row.children.forEach { walk($0, depth + 1) } }
        }
        rows.forEach { walk($0, 0) }
        return result
    }

    // MARK: Values

    /// A decoded value in the display unit: "10 mil (0.254 mm)" gives "10" or "0.254"; any other text stays as decoded.
    public func length(_ value: String) -> String {
        guard let text = unitText(value) else { return RuleDialogFacts.suffixed(value, locale: locale) ?? value }
        // One precision per column (the board's "0.15 / 0.20 / 0.50"): 2 to 4 decimals, the decoded value exact to 4.
        return Double(text).map { $0.formatted(.number.precision(.fractionLength(2...4)).grouping(.never).locale(locale)) } ?? text
    }

    /// `length`'s point-decimal number before formatting; nil when the text is not a decoded length.
    private func unitText(_ value: String) -> String? {
        let parts = value.split(separator: " ")
        guard parts.count == 4, parts[1] == "mil", parts[2].hasPrefix("("), parts[3] == "mm)" else { return nil }
        return unit == .mm ? String(parts[2].dropFirst()) : String(parts[0])
    }

    /// A kind's decoded values on one line, as the boards write them.
    public func text(_ kind: String, _ values: [PcbRules.Property]) -> String {
        func v(_ label: String) -> String? { values.first { $0.key == label && !$0.value.isEmpty }.map { length($0.value) } }
        func slash(_ labels: [String]) -> String {
            let parts = labels.map(v)
            return parts.allSatisfy { $0 == nil } ? Self.none : parts.map { $0 ?? Self.none }.joined(separator: " / ")
        }
        switch kind {
        case "Width": return slash(["Min", "Preferred", "Max"])
        case "DiffPairsRouting": return slash(["Min gap", "Preferred gap", "Max gap"])
        case "RoutingVias": return slash(["Hole", "Diameter"])
        case "Clearance": return v("Gap") ?? Self.none
        case "Length":
            // A zero minimum is hidden: tested on the raw value, not on the locale-formatted text.
            let zero = values.first { $0.key == "Min" }.flatMap { Double(unitText($0.value) ?? $0.value) } == 0
            let low = zero ? nil : v("Min"), high = v("Max")
            return [low.map { "min " + $0 }, high.map { "max " + $0 }].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? Self.none
        case "MatchedLengths": return v("Tolerance").map { "±" + $0 } ?? Self.none
        case "HoleSize": return v("Absolute") == "No" ? slash(["Min %", "Max %"]) : slash(["Min", "Max"])
        case "ShortCircuit": return v("Allowed").map { $0 == "Yes" ? "Allowed" : "Not allowed" } ?? Self.none
        case "UnRoutedNet": return v("Check bad connections").map { "Bad connections: \($0.lowercased())" } ?? Self.none
        case "RoutingLayers": return v("Layers").map { Self.layers($0) } ?? Self.none
        case "ImpedanceProfile": return v("Name") ?? Self.none
        case "SilkscreenOverComponentPads", "SilkToSolderMaskClearance": return v("Gap") ?? Self.none
        default: return values.isEmpty ? Self.none : values.map { length($0.value) }.joined(separator: " / ")
        }
    }

    /// By Rule's values: By Object's line plus what a cell leaves to the selection bar (via ranges and style, the
    /// differential pair's maximum uncoupled length).
    public func ruleText(_ rule: PcbRules.Rule) -> String {
        let values = values(rule)
        func v(_ label: String) -> String? { values.first { $0.key == label && !$0.value.isEmpty }.map { length($0.value) } }
        func slash(_ labels: [String]) -> String? {
            let parts = labels.map(v)
            return parts.allSatisfy { $0 == nil } ? nil : parts.map { $0 ?? Self.none }.joined(separator: " / ")
        }
        let parts: [String?]
        switch rule.kind {
        case "RoutingVias":
            parts = [slash(["Min hole", "Hole", "Max hole"]).map { "hole " + $0 }, slash(["Min diameter", "Diameter", "Max diameter"]).map { "dia. " + $0 }, v("Style")]
        case "DiffPairsRouting":
            parts = [slash(["Min gap", "Preferred gap", "Max gap"]), v("Max uncoupled").map { "uncoupled ≤ " + $0 }]
        default: return text(rule.kind, values)
        }
        return parts.compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? Self.none
    }

    /// A rule's values for its kind's line: the decoded constraints, and for RoutingLayers its saved per-layer keys.
    public func values(_ rule: PcbRules.Rule) -> [PcbRules.Property] {
        guard rule.kind == "RoutingLayers" else { return rule.constraints }
        let layers = rule.raw.filter { ($0.key.uppercased().hasPrefix("TOP LAYER") || $0.key.uppercased().hasPrefix("BOTTOM LAYER") || $0.key.uppercased().hasPrefix("MID LAYER")) }
        return layers.isEmpty ? [] : [.init(key: "Layers", value: layers.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))]
    }

    /// RoutingLayers' saved `<LAYER NAME>_V5=TRUE|FALSE` text as allowed layers: "All", a short list, or "All but …".
    public static func layers(_ text: String) -> String {
        let pairs = text.components(separatedBy: ", ").compactMap { item -> (String, String)? in
            let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
            return kv.count == 2 ? (kv[0].uppercased(), kv[1].uppercased()) : nil
        }
        // The _V5 key is the setting; the bare one (ASCII files) only says Automatic.
        var seen = Set<String>(), allowed: [String] = [], refused: [String] = []
        for (key, value) in pairs.sorted(by: { $0.0.hasSuffix("_V5") && !$1.0.hasSuffix("_V5") }) {
            let layer = key.hasSuffix("_V5") ? String(key.dropLast(3)) : key
            guard seen.insert(layer).inserted else { continue }
            let short = layer == "TOP LAYER" ? "Top" : layer == "BOTTOM LAYER" ? "Bottom" : layer.replacingOccurrences(of: "MID LAYER ", with: "Mid ")
            if value == "FALSE" { refused.append(short) } else { allowed.append(short) }
        }
        if refused.isEmpty { return allowed.isEmpty ? Self.none : "All" }
        if allowed.isEmpty { return "None" }
        return allowed.count <= refused.count ? Self.ranges(allowed) : "All but " + Self.ranges(refused)
    }

    /// Top first, Bottom last, consecutive mid layers as one range: "Top, Mid 1–6, Bottom".
    private static func ranges(_ layers: [String]) -> String {
        let mids = layers.compactMap { $0.hasPrefix("Mid ") ? Int($0.dropFirst(4)) : nil }.sorted()
        var parts = layers.contains("Top") ? ["Top"] : []
        var i = 0
        while i < mids.count {
            var j = i
            while j + 1 < mids.count, mids[j + 1] == mids[j] + 1 { j += 1 }
            parts.append(j > i ? "Mid \(mids[i])–\(mids[j])" : "Mid \(mids[i])")
            i = j + 1
        }
        if layers.contains("Bottom") { parts.append("Bottom") }
        return parts.joined(separator: ", ")
    }

    /// The display unit's suffix for a kind whose values are lengths.
    public func unitSuffix(_ kind: String) -> String {
        ["Width", "Clearance", "RoutingVias", "Length", "MatchedLengths", "DiffPairsRouting", "MinimumAnnularRing", "SolderMaskExpansion",
         "PasteMaskExpansion", "SilkscreenOverComponentPads", "SilkToSolderMaskClearance", "SilkToSilkClearance", "HoleSize"].contains(kind) ? " " + unit.rawValue : ""
    }

    public func scopeText(_ rule: PcbRules.Rule) -> String {
        let second = rule.scope2.trimmingCharacters(in: .whitespaces)
        return second.isEmpty || (second.lowercased() == "all" && rule.kind != "Clearance") ? rule.scope1 : rule.scope1 + " · " + rule.scope2
    }

    // MARK: By Rule

    public static func kindTitle(_ kind: String) -> String {
        switch kind {
        case "ShortCircuit": return "Short-Circuit"
        case "UnRoutedNet": return "Un-Routed Net"
        case "RoutingVias": return "Via Style"
        case "DiffPairsRouting": return "Differential Pairs"
        case "RoutingTopology": return "Topology"
        case "MaxMinImpedance": return "Impedance"
        case "ImpedanceProfile": return "Impedance Profile"
        default:
            // "MinimumAnnularRing" reads "Minimum Annular Ring", "SMDToCorner" "SMD To Corner".
            let c = Array(kind)
            var result = ""
            for (i, ch) in c.enumerated() {
                if i > 0, ch.isUppercase, c[i - 1].isLowercase || (c[i - 1].isUppercase && i + 1 < c.count && c[i + 1].isLowercase) { result.append(" ") }
                result.append(ch)
            }
            return result
        }
    }

    /// The board's category list, with every kind a user can create (`PcbNewRule`) even when the board has none of it (B1794);
    /// every other kind is its own item under its Altium category group (Electrical, Routing, High Speed, Plane · SMT ·
    /// Fabrication, Testpoint, Placement) or else Other, so no rule is lost.
    public func categories() -> [(group: String, items: [Category])] {
        var present: [String] = []
        for kind in view.byRule.map(\.kind) + PcbNewRule.defaults.keys.sorted() where !present.contains(kind) { present.append(kind) }
        let fabrication = present.filter { PcbRules.Category(kind: $0) == .manufacturing }
        var groups: [(group: String, items: [Category])] = [
            ("Electrical", [.init(group: "Electrical", title: "Clearance", kinds: ["Clearance"]), .init(group: "Electrical", title: "Short-Circuit", kinds: ["ShortCircuit"]),
                            .init(group: "Electrical", title: "Un-Routed Net", kinds: ["UnRoutedNet"])]),
            ("Routing", [.init(group: "Routing", title: "Width", kinds: ["Width"]), .init(group: "Routing", title: "Via Style", kinds: ["RoutingVias"]),
                         .init(group: "Routing", title: "Differential Pairs", kinds: ["DiffPairsRouting"]),
                         .init(group: "Routing", title: "Routing Layers", kinds: ["RoutingLayers"]), .init(group: "Routing", title: "Topology", kinds: ["RoutingTopology"])]),
            ("High Speed", [.init(group: "High Speed", title: "Matched Lengths", kinds: ["MatchedLengths"]), .init(group: "High Speed", title: "Length", kinds: ["Length"]),
                            .init(group: "High Speed", title: "Impedance", kinds: ["MaxMinImpedance"])]),
            ("Plane · SMT · Fabrication", [.init(group: "Plane · SMT · Fabrication", title: "Plane Connect", kinds: ["PlaneConnect"]),
                                           .init(group: "Plane · SMT · Fabrication", title: "Mask and Paste", kinds: ["SolderMaskExpansion", "PasteMaskExpansion"]),
                                           .init(group: "Plane · SMT · Fabrication", title: "Fabrication", kinds: fabrication)]),
        ]
        let named = Set(groups.flatMap { $0.items.flatMap(\.kinds) })
        let group: [PcbRules.Category: String] = [.electrical: "Electrical", .routing: "Routing", .highSpeed: "High Speed", .plane: "Plane · SMT · Fabrication",
                                                  .smt: "Plane · SMT · Fabrication", .mask: "Plane · SMT · Fabrication", .testpoint: "Testpoint", .placement: "Placement"]
        for kind in present.filter({ !named.contains($0) }).sorted() {
            let title = group[PcbRules.Category(kind: kind)] ?? "Other"
            if !groups.contains(where: { $0.group == title }) { groups.append((title, [])) }
            let i = groups.firstIndex { $0.group == title }!
            groups[i].items.append(.init(group: title, title: Self.kindTitle(kind), kinds: [kind]))
        }
        // Other last, as before.
        if let i = groups.firstIndex(where: { $0.group == "Other" }) { groups.append(groups.remove(at: i)) }
        return groups
    }

    /// The category's rules, kind by kind, each kind in priority order.
    public func entries(_ category: Category) -> [View.RuleEntry] {
        category.kinds.flatMap { index.entriesByKind[$0] ?? [] }
    }

    public func count(_ category: Category) -> Int { category.kinds.reduce(0) { $0 + (ruleCounts[$1] ?? 0) } }

    public func valuesTitle(_ category: Category) -> String {
        guard category.kinds.count == 1 else { return "Values" }
        switch category.kinds[0] {
        case "Width": return "Min / pref. / max"
        case "DiffPairsRouting": return "Gap min / pref. / max · uncoupled"
        case "RoutingVias": return "Hole · diameter (min / nom. / max) · style"
        case "Clearance": return "Gap"
        case "Length": return "Limits"
        case "MatchedLengths": return "Tolerance"
        case "RoutingLayers": return "Layers"
        default: return "Values"
        }
    }

    public func chips(_ entry: View.RuleEntry) -> [Chip] {
        entry.appliesTo.map { scope in
            let name = scope.name ?? ""
            return switch scope.kind {
            case .all: Chip(text: "All nets", style: .all)
            case .net: Chip(text: "Net \(name)", style: .net)
            case .netClass: Chip(text: "Class \(name)", style: .netClass)
            case .differentialPair: Chip(text: "Pair \(name)", style: .pair)
            case .differentialPairClass: Chip(text: "Pair class \(name)", style: .pair)
            case .other: Chip(text: "Other scope", style: .other)
            }
        }
    }

    // MARK: Selection bar

    /// A By Object cell: its column, row, value, level, winning rule, scope and objects.
    public func info(_ ref: ConstraintsState.CellRef) -> ObjectInfo? {
        guard let row = row(ref.row), let column = View.Domain.allCases.lazy.flatMap(columns).first(where: { $0.id == ref.column }) else { return nil }
        let c = cell(row, column)
        var info = ObjectInfo(kind: "Constraint", title: column.name, subtitle: label(row).title)
        let value = c.text == Self.none ? c.text : c.text + unitSuffix(c.part?.kind ?? "") + (c.note.map { " · " + $0 } ?? "")
        info.properties = [.init("Value", value)]
        if c.pieces.count > 1 {
            // Each value's own level and rule (an inherited maximum length beside an own matched-length tolerance).
            for piece in c.pieces {
                let kind = Self.kindTitle(piece.part.kind)
                info.properties.append(.init("\(kind) level", level(piece.source, row: row)))
                if let rule = entries[piece.rule]?.rule {
                    info.properties.append(.init("\(kind) rule", "\(rule.name) · priority \(priority(rule))"))
                    info.properties.append(.init("\(kind) scope query", scopeText(rule)))
                }
            }
        } else if let entry = c.rule.flatMap({ entries[$0] }) {
            info.properties.append(.init("Level", level(c, row: row)))
            info.properties.append(.init("Rule", "\(entry.rule.name) · priority \(priority(entry.rule))"))
            info.properties.append(.init("Scope query", scopeText(entry.rule)))
            info.notes = entry.rule.comment.isEmpty ? [] : [entry.rule.comment]
        } else {
            info.properties.append(.init("Level", level(c, row: row)))
        }
        let count = nets(row).count
        info.properties.append(.init("Objects", row.kind == .default ? "All nets" : "\(count) \(count == 1 ? "net" : "nets")"))
        return info
    }

    /// A By Rule row: kind and priority, scope, origin, objects and the rows a higher-priority rule takes.
    public func info(rule id: Int) -> ObjectInfo? {
        guard let entry = entries[id] else { return nil }
        let rule = entry.rule
        // The shared rule details (decoded values, Enabled, undecoded Rules6 keys as the record) beside the constraint facts;
        // kind, priority and scopes are already in the subtitle and Scope query.
        let shared = ObjectInfo.rule(rule)
        var info = ObjectInfo(kind: "Rule", title: shared.title, subtitle: "\(Self.kindTitle(rule.kind)) · priority \(priority(rule))")
        info.notes = shared.notes
        info.parameters = shared.parameters
        let masked = entry.maskedFor.map { ref -> String in
            let shown = index.rows[ref.id]
            let winner = shown.flatMap { r in r.cells.values.first { c in entries[c.ruleIndex]?.rule.kind == rule.kind && !Self.isInherited(c.source) } }
            let title = shown.map { label($0).title } ?? ref.name
            return winner.flatMap { entries[$0.ruleIndex]?.rule.priority }.map { "\(title) (priority \($0))" } ?? title
        }
        var seen = Set<String>()
        info.properties = [
            .init("Scope query", scopeText(rule)), .init("Origin", origin(entry)),
            .init("Objects", entry.objectCount.map { "\($0) \($0 == 1 ? "net" : "nets")" } ?? Self.none),
            .init("Masked for", masked.filter { seen.insert($0).inserted }.joined(separator: ", ").nilIfEmpty ?? "None"),
        ] + shared.properties.filter { !["Kind", "Priority", "Scope 1", "Scope 2"].contains($0.name) }
        return info
    }

    /// "3 / 5": the rule's priority among its kind's rules.
    private func priority(_ rule: PcbRules.Rule) -> String { "\(rule.priority.map(String.init) ?? Self.none) / \(ruleCounts[rule.kind] ?? 0)" }

    private static func isInherited(_ source: View.Source) -> Bool { if case .inherited = source { true } else { false } }

    /// Where By Object shows a rule: the first row it is defined on, in the first domain column holding its kind.
    public func objectCell(forRule id: Int) -> (domain: View.Domain, cell: ConstraintsState.CellRef, row: View.Row)? {
        for row in flat {
            for domain in View.Domain.allCases {
                for column in columns(domain) {
                    if column.parts.contains(where: { row.cells[$0.id].map { $0.ruleIndex == id && !Self.isInherited($0.source) } ?? false }) {
                        return (domain, .init(row: row.id, column: column.id), row)
                    }
                }
            }
        }
        return nil
    }

    /// The profile a selected Impedance Profile cell names, as an index into the stack's profiles.
    public func profileIndex(_ ref: ConstraintsState.CellRef, profiles: [[String]]) -> Int? {
        guard let row = row(ref.row), let column = View.Domain.allCases.lazy.flatMap(columns).first(where: { $0.id == ref.column }),
              column.parts.first?.kind == "ImpedanceProfile" else { return nil }
        let name = cell(row, column).text
        return name == Self.none ? nil : profiles.firstIndex { $0.contains(name) }
    }

    #if DEBUG
    /// `-select cell:<row name>/<column name>` for screenshots.
    public func debugCell(_ text: String, domain: View.Domain) -> ConstraintsState.CellRef? {
        let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let row = flat.first(where: { $0.name == parts[0] }),
              let column = columns(domain).first(where: { $0.name == parts[1] }) else { return nil }
        return .init(row: row.id, column: column.id)
    }
    #endif
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
