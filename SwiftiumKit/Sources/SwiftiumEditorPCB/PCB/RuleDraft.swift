import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The rule editor's pending edits of one rule (view state until OK, kept across Show on board): name, Enabled, priority,
/// comment, scopes, schema field values (native text by saved key) and clearance matrix cells (ticks by saved pair).
public struct RuleDraft: Equatable {
    public let rule: PcbRules.Rule
    public var name: String, enabled: Bool, priority: Int?, comment: String, scope1: String, scope2: String
    /// Typed native values by saved key; a field's first saved key stands for its twins and family (the writer writes them).
    public var values: [String: String] = [:]
    /// Edited `OBJECTCLEARANCES` cells: ticks by `first-second` in saved order.
    public var cells: [String: Int64] = [:]

    public init(_ rule: PcbRules.Rule) {
        self.rule = rule
        name = rule.name; enabled = rule.enabled; priority = rule.priority; comment = rule.comment; scope1 = rule.scope1; scope2 = rule.scope2
    }

    public var ref: PcbConstraintEdit.RuleRef { .init(rule) }

    /// A saved field with the draft's value.
    public func value(_ field: PcbRules.NativeField) -> PcbRules.NativeField {
        var shown = field
        if let typed = values[field.key] { shown.value = typed }
        return shown
    }
    public mutating func set(_ field: PcbRules.NativeField, _ native: String) { values[field.key] = native == field.value ? nil : native }

    /// The rule's general clearance for inherited matrix cells: a pending edit of either scalar twin (GAP, GENERICCLEARANCE;
    /// the editor only offers the edit when they agree), else GENERICCLEARANCE, else GAP; nil when unreadable.
    public var generalTicks: Int64? {
        let twins = ["GENERICCLEARANCE", "GAP"].compactMap { key in rule.native.first { $0.key.uppercased() == key } }
        guard let field = twins.first(where: { values[$0.key] != nil }) ?? twins.first else { return nil }
        return RuleDialogFacts.ticks(value(field))
    }

    public var matrix: PcbClearanceMatrix? { rule.native.first { $0.key.uppercased() == "OBJECTCLEARANCES" }.map { PcbClearanceMatrix($0.value) } }
    public func ticks(_ cell: PcbClearanceMatrix.Cell) -> Int64 { cells[Self.key(cell)] ?? cell.ticks }
    public mutating func set(_ cell: PcbClearanceMatrix.Cell, ticks: Int64) { cells[Self.key(cell)] = ticks == cell.ticks ? nil : ticks }
    public static func key(_ cell: PcbClearanceMatrix.Cell) -> String { cell.first + "-" + cell.second }

    /// The edits OK applies as one transaction, in record order; the rename comes last, since the writer checks each edit's
    /// reference (index, kind, name, unique ID) against the record as the earlier edits left it.
    public var edits: [PcbConstraintEdit] {
        let ref = ref
        var edits: [PcbConstraintEdit] = []
        if enabled != rule.enabled { edits.append(.ruleEnabled(ref, enabled)) }
        if comment != rule.comment { edits.append(.ruleComment(ref, comment)) }
        if scope1 != rule.scope1 || scope2 != rule.scope2 {
            edits.append(.ruleScopes(ref, scope1: scope1 == rule.scope1 ? nil : scope1, scope2: scope2 == rule.scope2 ? nil : scope2))
        }
        edits += valueKeys.map { .ruleValue(rule: ref, key: $0, value: values[$0]!) }
        for cell in matrix?.cells ?? [] where ticks(cell) != cell.ticks {
            edits.append(.ruleClearance(rule: ref, first: cell.first, second: cell.second, value: String(ticks(cell))))
        }
        if let priority, priority != rule.priority { edits.append(.rulePriority(ref, to: priority)) }
        if name != rule.name { edits.append(.ruleName(ref, name)) }
        return edits
    }

    /// The edited value keys in record order, except that each range group's (minimum ≤ preferred ≤ maximum) are put in an order
    /// whose every intermediate record stays ordered, as the writer checks each edit: 10/20/40 to 50/60/80 writes the maximum
    /// first, to 2/3/4 the minimum first. A final state out of order keeps record order (and is refused).
    public var valueKeys: [String] {
        var keys = rule.native.compactMap { f in values[f.key].flatMap { $0 != f.value ? f.key : nil } }
        for group in PcbRuleSchema.kind(rule.kind)?.groups ?? [] where !group.contains(where: { $0.contains("<") }) {
            let fields = group.compactMap { g in rule.native.first { $0.key.uppercased() == g } }
            let edited = fields.map(\.key).filter(keys.contains)
            guard edited.count > 1 else { continue }
            var numbers = fields.map { Self.number($0) }
            func ordered() -> Bool { let n = numbers.compactMap { $0 }; return zip(n, n.dropFirst()).allSatisfy { $0 <= $1 } }
            let saved = numbers
            func permutations(_ a: [String]) -> [[String]] { a.count <= 1 ? [a] : a.indices.flatMap { i in permutations(Array(a[..<i] + a[(i + 1)...])).map { [a[i]] + $0 } } }
            let order = permutations(edited).first { candidate in
                numbers = saved
                return candidate.allSatisfy { key in
                    let i = fields.firstIndex { $0.key == key }!
                    numbers[i] = Self.number(value(fields[i]))
                    return ordered()
                }
            }
            guard let order else { continue }
            let slots = keys.indices.filter { edited.contains(keys[$0]) }
            for (slot, key) in zip(slots, order) { keys[slot] = key }
        }
        return keys
    }

    /// Each range group (minimum ≤ preferred ≤ maximum) the draft's values put out of order.
    public func rangeErrors(_ kind: PcbRuleSchema.Kind) -> [String] {
        kind.groups.compactMap { keys in
            let rows = keys.compactMap { key -> (String, Double)? in
                guard !key.contains("<"), let field = rule.native.first(where: { $0.key.uppercased() == key }).map(value), let n = Self.number(field) else { return nil }
                return (kind.fields(matching: key).first?.label ?? key, n)
            }
            guard let i = rows.indices.dropLast().first(where: { rows[$0].1 > rows[$0 + 1].1 }) else { return nil }
            return "\(rows[i].0) must not exceed \(rows[i + 1].0)."
        }
    }
    public static func number(_ field: PcbRules.NativeField) -> Double? {
        switch field.type {
        case .length, .rawLength: RuleDialogFacts.ticks(field).map(Double.init)
        case .integer, .real: Double(field.value.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }

    /// The rule as the illustration shows the draft: each decoded length or Yes/No row of an edited value shows the typed one.
    public func illustrated() -> PcbRules.Rule {
        var shown = rule
        for field in rule.native {
            guard let typed = values[field.key] else { continue }
            let edited = value(field)
            let text: String? = switch field.type {
            case .length, .rawLength: RuleDialogFacts.ticks(edited).map { ticks in
                let posix = Locale(identifier: "en_US_POSIX")
                return PropertyFormat.number(Double(ticks) / 10_000, digits: 4, locale: posix) + " mil ("
                    + PropertyFormat.number(Double(ticks) * 0.000_002_54, digits: 4, locale: posix) + " mm)"
            }
            case .bool: typed.uppercased() == "TRUE" ? "Yes" : "No"
            default: nil
            }
            guard let text else { continue }
            // The writer writes a schema field's twins (`GAP`/`GENERICCLEARANCE`) together, so their decoded rows follow too.
            let schema = PcbRuleSchema.kind(rule.kind)?.fields(matching: field.key).first { $0.control != .perLayer }
            let labels = Set(rule.native.filter { $0.key == field.key || schema?.matches($0.key) == true }.compactMap(\.label))
            for i in shown.constraints.indices where labels.contains(rule.constraints[i].key) { shown.constraints[i].value = text }
        }
        return shown
    }
}

// MARK: Checking a draft
extension RuleDraft {
    /// The kinds whose draft Test checks (`PcbConstraintsModel.check`: Clearance, Width, the hole, placement, mask, plane and SMD kinds); disabled for the others.
    public static let checkedKinds: Set = ["Clearance", "Width", "HoleSize", "MaxMinHoleSize", "MinimumAnnularRing", "HoleToHoleClearance", "Height", "MaxMinHeight", "ComponentClearance", "RoutingVias", "RoutingViaStyle", "UnpouredPolygon", "MinimumSolderMaskSliver", "SilkToSolderMaskClearance", "SilkscreenOverComponentPads", "SilkToSilkClearance", "SilkToBoardRegionClearance", "Length", "MaxMinLength", "MatchedLengths", "DiffPairsRouting", "DifferentialPairsRouting", "PlaneClearance", "PowerPlaneClearance", "PolygonConnect", "Creepage", "ViasUnderSMD", "SMDToCorner", "AcuteAngle", "LayerPairs", "RoutingLayers", "RoomDefinition"]

    /// The draft as the rule the check reads (`PcbRuleCheck` reads the record's native keys): common attributes, each typed value
    /// on every saved key of its schema field (the `GAP`/`GENERICCLEARANCE` twins, as the writer writes them), and the edited
    /// matrix cells.
    public func checkedRule() -> PcbRules.Rule {
        var checked = illustrated()
        checked.name = name; checked.enabled = enabled; checked.priority = priority; checked.comment = comment
        checked.scope1 = scope1; checked.scope2 = scope2
        let kind = PcbRuleSchema.kind(rule.kind)
        for (key, typed) in values {
            let field = kind?.fields(matching: key).first { $0.control != .perLayer }
            for i in checked.native.indices where checked.native[i].key == key || field?.matches(checked.native[i].key) == true {
                checked.native[i].value = typed
            }
        }
        if var matrix, let i = checked.native.firstIndex(where: { $0.key.uppercased() == "OBJECTCLEARANCES" }) {
            for cell in matrix.cells where ticks(cell) != cell.ticks { _ = matrix.set(cell.first, cell.second, ticks: ticks(cell)) }
            checked.native[i].value = matrix.text
        }
        return checked
    }
}

extension PcbConstraintsModel {
    /// Test: the draft checked in place of its saved rule among the enabled rules of its kind, priorities moved as OK would move
    /// them, rules and geometry of one editor version (`checkDraft`), returned with that version. Cancelled with the caller;
    /// nil while loading.
    public func check(_ draft: RuleDraft) async -> (result: PcbRuleCheck.Result, version: VersionToken)? {
        guard let editor else { return nil }
        return await editor.checkDraft(draft.checkedRule(), text: textContext())
    }
}
