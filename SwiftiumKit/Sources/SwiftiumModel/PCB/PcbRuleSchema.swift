// The documented editor fields of every Rules6 rule kind: dialog order, control, stored keys, confidence and
// whether Swiftium writes them. The tables are generated into `PcbRuleSchemaCatalog.swift` from the format reference tables.

import Foundation

public enum PcbRuleSchema {
    /// One or two "Where the object matches" scopes.
    public enum Arity: String, Sendable, Codable { case unary, binary }
    public enum Confidence: String, Sendable, Codable { case confirmed = "Confirmed", likely = "Likely", unmapped = "Unmapped" }
    /// The dialog control of a field; `perLayer` is a per-layer or per-object table, `matrix` the clearance matrix.
    public enum Control: String, Sendable, Codable { case length, number, percent, angle, bool, choice, text, perLayer, matrix }

    /// A write-safe stored spelling and its dialog label.
    public struct Choice: Sendable, Codable, Equatable {
        public var value: String, label: String
        public init(_ value: String, _ label: String) { self.value = value; self.label = label }
    }

    public struct Field: Sendable, Codable, Equatable {
        public var label: String
        public var control: Control
        /// Stored keys as names them, upper case: exact keys, or families with `<CU>` (`TOPLAYER`, `MIDLAYER1`…,
        /// `BOTTOMLAYER`), `{guid}` (a braced substack GUID) and `<n>` (an index). Empty for derived or unmapped fields.
        public var keys: [String]
        public var unit: String
        /// The stored spellings the writer accepts (observed or documented ones; unverified candidates stay in `note`).
        public var choices: [Choice]
        /// The documented range, as the spec words it.
        public var range: String
        /// A length documented as allowed below zero.
        public var signed: Bool
        /// Documented bounds in the stored unit (mil for lengths); `minimumExclusive` for a strictly positive value.
        public var minimum: Double?, maximum: Double?, minimumExclusive: Bool
        public var confidence: Confidence
        /// Whether `PcbConstraintEdit` writes it: Confirmed (or Likely with settled storage), stored, and not kept read-only
        /// by the spec.
        public var editable: Bool
        public var note: String

        public init(_ label: String, _ control: Control, _ keys: [String], _ unit: String, _ choices: [Choice], _ range: String,
                    signed: Bool, bounds minimum: Double?, _ maximum: Double?, exclusive: Bool, _ confidence: Confidence, editable: Bool,
                    _ note: String) {
            self.label = label; self.control = control; self.keys = keys; self.unit = unit; self.choices = choices
            self.range = range; self.signed = signed; self.minimum = minimum; self.maximum = maximum
            self.minimumExclusive = exclusive
            self.confidence = confidence; self.editable = editable; self.note = note
        }

        /// Whether a saved key belongs to this field, ignoring case.
        public func matches(_ key: String) -> Bool { keys.contains { PcbRuleSchema.matches($0, key) } }
    }

    public struct Kind: Sendable, Codable, Equatable {
        /// `RULEKIND` as saved, and legacy or alternate spellings that share its ordinal.
        public var kind: String, aliases: [String]
        public var title: String
        public var category: PcbRules.Category
        /// Nil for storage-only kinds, whose scopes are not documented.
        public var arity: Arity?
        public var ordinal: Int
        public var documentation: String
        /// What the documented drawing labels (Likely artwork guidance).
        public var illustration: String
        /// No current documented editor: the record is preserved as saved.
        public var storageOnly: Bool
        /// Keys ordered minimum ≤ preferred ≤ maximum (per-layer `<CU>_MIN…`/`_PREF…`/`_MAX…` sets are ordered by suffix).
        public var groups: [[String]]
        /// Constraint fields in dialog reading order; the common attributes are `PcbRuleSchema.common`.
        public var fields: [Field]

        public init(_ kind: String, aliases: [String], _ title: String, _ category: PcbRules.Category, _ arity: Arity?, ordinal: Int,
                    _ documentation: String, illustration: String, storageOnly: Bool, groups: [[String]], fields: [Field]) {
            self.kind = kind; self.aliases = aliases; self.title = title; self.category = category; self.arity = arity
            self.ordinal = ordinal; self.documentation = documentation; self.illustration = illustration
            self.storageOnly = storageOnly; self.groups = groups; self.fields = fields
        }

        /// The fields a saved key belongs to (a per-layer key can be both a global field's and the layer table's).
        public func fields(matching key: String) -> [Field] { fields.filter { $0.matches(key) } }

        /// Each field with its saved values in record order; a field the record does not store has none (never a default).
        public func values(_ rule: PcbRules.Rule) -> [(field: Field, saved: [PcbRules.NativeField])] {
            fields.map { field in (field, rule.native.filter { field.matches($0.key) }) }
        }
    }

    /// The kind of a `RULEKIND` or one of its aliases, ignoring case.
    public static func kind(_ ruleKind: String) -> Kind? {
        kinds.first { k in ([k.kind] + k.aliases).contains { $0.caseInsensitiveCompare(ruleKind) == .orderedSame } }
    }

    /// The copper layer a per-layer key names: `TOPLAYER…`, `MIDLAYER<n>…`, `BOTTOMLAYER…` and the V5 spellings
    /// (`TOP LAYER_V5`, `MID LAYER <n>_V5`); nil for a key naming no layer.
    public static func copperLayer(ofKey key: String) -> PcbLayer? {
        let k = key.uppercased().filter { $0 != " " }
        if k.hasPrefix("TOPLAYER") { return PcbLayer(0x0100_0001) }
        if k.hasPrefix("BOTTOMLAYER") { return PcbLayer(0x0100_FFFF) }
        guard k.hasPrefix("MIDLAYER"), let n = Int(k.dropFirst(8).prefix { $0.isASCII && $0.isNumber }), (1...30).contains(n) else { return nil }
        return PcbLayer(0x0100_0001 + UInt32(n))
    }

    /// The saved values of a per-layer table to show on a board with the copper stack `copper` (top first): keys of its layers
    /// in stack order (record order within a layer), then keys naming no layer. Keys of layers the board does not have are
    /// left out of the view only; the record keeps them.
    public static func shown(_ saved: [PcbRules.NativeField], copper: [PcbLayer]) -> [PcbRules.NativeField] {
        let order = Dictionary(copper.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let ranked = saved.enumerated().compactMap { i, field -> (Int, Int, PcbRules.NativeField)? in
            guard let layer = copperLayer(ofKey: field.key) else { return (copper.count, i, field) }
            return order[layer].map { ($0, i, field) }
        }
        return ranked.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }

    /// Whether `key` is a key family template (`<CU>_MINWIDTH`, `<CU>_{guid}_MINWIDTH`), not a saved key (a saved substack key
    /// has a real braced GUID).
    public static func isTemplate(_ key: String) -> Bool { key.contains("<") || key.uppercased().contains("{GUID}") }

    /// Whether `key` is an instance of the stored-key `pattern`, ignoring case (placeholders included).
    public static func matches(_ pattern: String, _ key: String) -> Bool {
        var p = Substring(pattern.uppercased()), k = Substring(key.uppercased())
        func digits() -> Bool {
            let n = k.prefix { $0.isASCII && $0.isNumber }
            k = k.dropFirst(n.count)
            return !n.isEmpty
        }
        while !p.isEmpty {
            if p.hasPrefix("<CU>") {
                p = p.dropFirst(4)
                if let layer = ["TOPLAYER", "BOTTOMLAYER"].first(where: k.hasPrefix) { k = k.dropFirst(layer.count) }
                else if k.hasPrefix("MIDLAYER") { k = k.dropFirst(8); guard digits() else { return false } }
                else { return false }
            } else if p.hasPrefix("<N>") {
                p = p.dropFirst(3)
                guard digits() else { return false }
            } else if p.hasPrefix("{GUID}") {
                p = p.dropFirst(6)
                guard k.first == "{", let end = k.firstIndex(of: "}"),
                      k[k.index(after: k.startIndex)..<end].allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return false }
                k = k[k.index(after: end)...]
            } else {
                guard k.first == p.first else { return false }
                p = p.dropFirst(); k = k.dropFirst()
            }
        }
        return k.isEmpty
    }
}

/// `OBJECTCLEARANCES` of a Clearance or BoardOutlineClearance rule: `;`-separated
/// `ClearanceObj_<A>-ClearanceObj_<B>:<ticks>` overrides. Entries keep their saved text, so printing is byte-exact (order,
/// spelling, `SplitBarrior`, malformed entries); only an edited cell is printed again.
public struct PcbClearanceMatrix: Sendable, Equatable {
    public struct Cell: Sendable, Equatable, Hashable {
        /// Object words without the `ClearanceObj_` prefix, as saved (`Track`, `SMDPad`, `SplitBarrior`).
        public var first: String, second: String
        /// 1/10000 mil; 0 is a saved value (Likely an unchecked pair), not a missing cell.
        public var ticks: Int64
        public init(_ first: String, _ second: String, ticks: Int64) { self.first = first; self.second = second; self.ticks = ticks }
        var text: String { "ClearanceObj_\(first)-ClearanceObj_\(second):\(ticks)" }
    }

    /// Saved entry texts in order; empty for an empty value (no overrides).
    public private(set) var entries: [String]

    public init(_ text: String) { entries = text.isEmpty ? [] : text.components(separatedBy: ";") }

    public var text: String { entries.joined(separator: ";") }

    /// The cell an entry holds, nil for one outside the grammar (kept verbatim).
    public static func cell(_ entry: String) -> Cell? {
        let prefix = "ClearanceObj_"
        guard entry.hasPrefix(prefix), let colon = entry.lastIndex(of: ":"), let ticks = Int64(entry[entry.index(after: colon)...]) else { return nil }
        let pair = entry[entry.index(entry.startIndex, offsetBy: prefix.count)..<colon].components(separatedBy: "-" + prefix)
        guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else { return nil }
        let cell = Cell(pair[0], pair[1], ticks: ticks)
        // A spelling that would print differently (`+5`, `007`) is not a cell this type can rewrite exactly.
        return cell.text == entry ? cell : nil
    }

    public var cells: [Cell] { entries.compactMap(Self.cell) }

    /// Object words in display order (`SplitBarrior` is the stored spelling).
    public static let primitiveWords = ["Track", "Arc", "SMDPad", "THPad", "Via", "Fill", "Poly", "Region", "Text", "Hole"]
    public static let boundaryWords = ["OutlineEdge", "CutoutEdge", "CavityEdge", "SplitBarrior", "SplitContinuation"]

    /// The matrix rows/columns: every documented type of the rule kind (Clearance: primitives; BoardOutlineClearance: primitives
    /// and boundaries), then any other saved word in saved order. Saved words outside the kind's list keep their documented place.
    public func words(kind: String) -> [String] {
        let documented = Self.primitiveWords + (kind.caseInsensitiveCompare("BoardOutlineClearance") == .orderedSame ? Self.boundaryWords : [])
        let saved = cells.flatMap { [$0.first, $0.second] } + opaquePairs.flatMap { [$0.0, $0.1] }
        let all = Self.primitiveWords + Self.boundaryWords
        var extra: [String] = []
        for w in saved where !all.contains(w) && !extra.contains(w) { extra.append(w) }
        return all.filter { documented.contains($0) || saved.contains($0) } + extra
    }

    /// Whether an entry outside the cell grammar (`...:007`, kept verbatim) names this pair in either order: the file holds a
    /// value for it that this type cannot show or rewrite, so the pair is unknown, not inherited.
    public func hasOpaqueEntry(_ a: String, _ b: String) -> Bool {
        opaquePairs.contains { ($0.0 == a && $0.1 == b) || ($0.0 == b && $0.1 == a) }
    }

    /// The pair named by each entry outside the cell grammar that still looks like `ClearanceObj_A-ClearanceObj_B[:value]`.
    private var opaquePairs: [(String, String)] {
        let prefix = "ClearanceObj_"
        return entries.compactMap { entry in
            guard Self.cell(entry) == nil, entry.hasPrefix(prefix) else { return nil }
            let pair = entry.dropFirst(prefix.count).prefix { $0 != ":" }.components(separatedBy: "-" + prefix)
            return pair.count == 2 && !pair[0].isEmpty && !pair[1].isEmpty ? (pair[0], pair[1]) : nil
        }
    }

    /// The saved cells Swiftium may rewrite: those whose pair has no conflicting opaque entry.
    public var editableCells: [Cell] { cells.filter { !hasOpaqueEntry($0.first, $0.second) } }

    /// The saved cell of a pair in either order; nil when the rule does not save it (it inherits the rule's general value).
    public func cell(_ a: String, _ b: String) -> Cell? {
        cells.first { ($0.first == a && $0.second == b) || ($0.first == b && $0.second == a) }
    }

    /// Replaces the value of the saved `first`-`second` cell (that order); false when no such cell is saved. New cells have no
    /// documented position, so they are not added.
    public mutating func set(_ first: String, _ second: String, ticks: Int64) -> Bool {
        guard let i = entries.firstIndex(where: { Self.cell($0).map { $0.first == first && $0.second == second } ?? false }) else { return false }
        entries[i] = Cell(first, second, ticks: ticks).text
        return true
    }
}

/// drc-view U4: the rule kinds Altium's batch DRC (`RULESETTOCHECK`, Tools > Design Rule Check) and online DRC
/// (`ONLINERULESETTOCHECK`, the canvas) check, from `Design Rule Checker Options6`, as rule-kind ordinals;
/// nil when the stream or the key is absent (every kind). Read only: the stream is saved as read.
public struct PcbRulesToCheck: Sendable, Equatable {
    public var batch: Set<Int>?, online: Set<Int>?
    public init(batch: Set<Int>? = nil, online: Set<Int>? = nil) { self.batch = batch; self.online = online }

    /// The positions of `rules` whose kind the batch (or online) list leaves out, each with the reason its result gives; empty
    /// without that list. A kind with no known ordinal is never left out.
    public func off(_ rules: [PcbRules.Rule], online: Bool) -> [Int: String] {
        guard let list = online ? self.online : batch else { return [:] }
        let reason = online ? "off in the board's online Rules To Check" : "off in the board's Rules To Check"
        return Dictionary(uniqueKeysWithValues: rules.indices.compactMap { i in
            PcbRuleSchema.kind(rules[i].kind).flatMap { list.contains($0.ordinal) ? nil : (i, reason) }
        })
    }
}
