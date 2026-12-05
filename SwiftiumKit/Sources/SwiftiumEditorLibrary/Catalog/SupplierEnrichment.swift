import Foundation
import SwiftiumModel
import SwiftiumSession

/// "Enrich from Supplier": one supplier part against the draft, a row per supplier field or parameter the part has a value for, accepted per
/// row. A value (Cancel drops it). Wraps the mapping step for the column choices; `CatalogDraft.fill(from:accepted:)` is the one writer.
public struct SupplierEnrichment {
    /// `unconvertible` (naming plan 3.2): a Swiftium quantity column that cannot take the supplier's value; `Row.reason` says why. Never tickable.
    public enum State: Equatable, Sendable { case same, different, new, notMapped, kept, unconvertible }
    /// An unconvertible row is listed under All only (it is mapped, writes nothing and differs by no value); the summary counts it.
    public enum Filter: CaseIterable, Sendable { case all, toApply, different, notMapped }
    public struct Row: Identifiable, Equatable {
        /// The override key: `SupplierField.rawValue` or `SupplierField.parameterKey(name)`.
        public let id: String
        public let title: String
        public let proposed: String
        public let column: String?
        /// The draft's value, nil when NULL or empty.
        public let current: String?
        public let state: State
        public let tickable: Bool
        /// Shown on the tick; for Lifecycle Checked it follows the Lifecycle row, for Supplier the Supplier Part Number row.
        public let ticked: Bool
        /// The column is a suggestion of the name rule (3.3): unticked until the user confirms it; Apply saves it only then.
        public let suggested: Bool
        /// Why an `unconvertible` row cannot be written (`unit mA, the column is V`); nil otherwise.
        public let reason: String?
        /// The index in `parts` the proposed value comes from (the pick, else the first part with a value; a follower its leader's).
        public var source: Int = 0
        /// Each part's text under the row's column, nil when it has none (a follower: empty), for the pick list.
        public var values: [String?] = []
        /// Q9 rules: two or more parts have values that differ (`ComponentSuppliers.differ`); never for a per-supplier field or a follower.
        public var disagrees = false
        /// The row changes the draft on Apply.
        public var writes: Bool { ticked && (state == .new || state == .different) }
    }

    public private(set) var step: SupplierFieldStep
    /// The found parts of a record's supplier set in resolution order (6a: the set, 6b: the table order); the Enrich panel's one part.
    public let parts: [SupplierPart]
    /// The first part (the Enrich panel's only one).
    public var part: SupplierPart { parts[0] }
    /// Q12: per row id, the index in `parts` the row takes its value from instead of the first in order; lives only until Apply.
    public internal(set) var picks: [String: Int] = [:]
    private let normalizer: any SupplierValueNormalizing
    /// The draft's non-empty values by column name, as of init.
    private let current: [String: String]
    /// Only the user's tick choices, by row id; the default is `new` on, everything else off.
    var overrides: [String: Bool] = [:]
    /// The row ids whose column the user picked in the dropdown; only these carry across candidates.
    private var chosen: Set<String> = []
    /// Row ids and column names Apply never writes (6a: the supplier link pair, `ComponentDetail`); such a row is shown untickable and never counted.
    public var held: Set<String> = []
    func isHeld(_ id: String, _ column: String?) -> Bool { held.contains(id) || (column.map(held.contains) ?? false) }

    public init(step: SupplierFieldStep, part: SupplierPart, current: [String: String], previous: SupplierEnrichment? = nil) {
        self.init(step: step, parts: [part], current: current, previous: previous)
    }
    /// Over several parts (component detail plan, multi-supplier model): each row takes the first part in order with a value, or its pick. One part gives
    /// exactly the single-part rows. `parts` is never empty; `step` is built from a part carrying every part's parameters (`ComponentSuppliers.enrichment`).
    public init(step: SupplierFieldStep, parts: [SupplierPart], current: [String: String], previous: SupplierEnrichment? = nil,
                normalizer: any SupplierValueNormalizing = NamingParserNormalizer()) {
        precondition(!parts.isEmpty, "an enrichment needs a part")
        self.step = step; self.parts = parts; self.current = current; self.normalizer = normalizer
        // Switching candidates or searching again keeps the column choices of the user (ticks start over), a choice for a parameter the part lacks
        // too. A suggestion for a field the part has no value for is dropped as never shown, so it is not saved on this part's Apply.
        if let previous {
            chosen = previous.chosen
            for key in chosen {
                // A split's min/max row (`splitRange`) is not in a rebuilt step unless the name rule made it.
                if let parameter = SupplierField.parameter(key), parameter.transform != .whole { self.step.addRow(for: parameter.name, only: parameter.transform) }
                if let field = SupplierField(rawValue: key) { self.step.selections[field] = previous.step.selections[field] } else { self.step.parameterSelections[key] = previous.step.parameterSelections[key] }
                self.step.confirm(key)
            }
        }
        for row in step.rows where !chosen.contains(row.field.rawValue) && parts.allSatisfy({ row.field.value(in: $0, day: step.day) == nil }) { self.step.drop(row.field.rawValue) }
    }

    /// Whether `part` was found by its MPN equal to `query` (trimmed, case-insensitive).
    public static func isExact(_ part: SupplierPart, query: String) -> Bool {
        part.manufacturerPartNumber.caseInsensitiveCompare(query.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }
    /// The part to preselect: the first whose MPN is the query, else the first result.
    public static func bestMatch(_ results: [SupplierPart], query: String) -> SupplierPart? {
        results.first { isExact($0, query: query) } ?? results.first
    }

    func resolved(_ key: String, _ column: String?) -> (source: Int, value: SupplierValue, values: [String?])? {
        Self.resolved(key, column, in: parts, picks: picks, day: step.day, convention: step.convention, style: step.style)
    }
    /// Resolution per column over `parts` (this panel's rows and `SupplierSync`'s cells): the picked part when it has a value, else the first part with one
    /// (Lifecycle: a known lifecycle before Unknown); a follower (Lifecycle Checked, Supplier) takes its leader's part. Nil when no part has a value.
    static func resolved(_ key: String, _ column: String?, in parts: [SupplierPart], picks: [String: Int] = [:], day: String, convention: NamingConvention,
                         style: QuantityStyle) -> (source: Int, value: SupplierValue, values: [String?])? {
        let field = SupplierField(rawValue: key)
        func valueOf(_ index: Int) -> SupplierValue? {
            SupplierField.value(for: key, in: parts[index], day: day, column: column, convention: convention, style: style)
        }
        if let leader = field?.leader {
            guard let lead = resolved(leader.rawValue, nil, in: parts, picks: picks, day: day, convention: convention, style: style), let value = valueOf(lead.source) else { return nil }
            return (lead.source, value, [])
        }
        let values = parts.indices.map(valueOf)
        let known = field == .lifecycle ? parts.indices.map { parts[$0].lifecycle == .unknown ? nil : values[$0] } : values
        let pick = picks[key].flatMap { values.indices.contains($0) && values[$0] != nil ? $0 : nil }
        guard let source = pick ?? known.firstIndex(where: { $0 != nil }) ?? values.firstIndex(where: { $0 != nil }), let value = values[source] else { return nil }
        return (source, value, known.map { $0?.text })
    }

    public var rows: [Row] {
        var columns = step.selections
        // Supplier and the supplier part number land in the pair holding the provider of the part the number comes from, else the first empty pair (3.4).
        let provider = parts[resolved(SupplierField.supplierPartNumber.rawValue, nil)?.source ?? 0].provider
        if let pair = SupplierPair.slot(supplier: columns[.supplierName], number: columns[.supplierPartNumber], in: step.targets.map(\.column),
                                        labels: Dictionary(step.targets.map { ($0.column, $0.title) }, uniquingKeysWith: { first, _ in first }), provider: provider, current: { current[$0] }) {
            columns[.supplierName] = pair.supplier; columns[.supplierPartNumber] = pair.number
        }
        let lifecycleColumn = columns[.lifecycle], lifecycle = parts[resolved(SupplierField.lifecycle.rawValue, nil)?.source ?? 0].lifecycle
        let lifecycleKept = lifecycleColumn.map { !CatalogDraft.writesLifecycle(lifecycle, over: current[$0]) } ?? false
        var result: [Row] = []
        // Per leader: its tick, and whether it writes or the draft already holds its value; a follower reads them.
        var ticked: [SupplierField: Bool] = [:], written: [SupplierField: Bool] = [:]
        func make(_ id: String, _ title: String, _ column: String?, field: SupplierField?) -> Row? {
            guard let resolved = resolved(id, column) else { return nil }
            let (source, value, values) = resolved
            let disagrees = !(field.map(ComponentSuppliers.perSupplier.contains) ?? false)
                && ComponentSuppliers.differ(values.compactMap { $0 }, column: column, convention: step.convention, normalizer: normalizer)
            let now = column.flatMap { current[$0] }, suggested = step.proposed.contains(id), proposed = value.text
            let state: State
            if column == nil { state = .notMapped }
            else if value.reason != nil { state = .unconvertible }
            else if field == .lifecycle && lifecycleKept { state = .kept }
            else if field == .lifecycleChecked && (lifecycleColumn == nil || lifecycleKept) { state = .kept }
            else if field == .supplierName && columns[.supplierPartNumber] == nil { state = .kept }
            // A set picture is never replaced (`SupplierField.onlyIntoEmpty`).
            else if field?.onlyIntoEmpty == true && now?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && !SupplierFieldColumns.same(now, proposed, column: column, step.convention) { state = .kept }
            // A Supplier cell already naming the provider (`Digi-Key`) is kept as spelt.
            else if SupplierFieldColumns.same(now, proposed, column: column, step.convention) || field == .supplierName && SupplierPair.names(now, provider) { state = .same }
            else { state = now == nil ? .new : .different }
            let open = state == .new || state == .different, free = !isHeld(id, column)
            // A suggestion whose value the record already holds is not marked: nothing to decide (the mapping is saved only from a tick).
            let marked = suggested && state != .same
            if let leader = field?.leader {
                // A follower follows its leader (ticked, or already the draft's); a suggested one a ticked leader only: a suggestion never ticked is not written or saved.
                let on = (suggested ? ticked[leader] : written[leader]) ?? false
                return Row(id: id, title: title, proposed: proposed, column: column, current: now, state: state, tickable: false, ticked: open && free && on, suggested: marked, reason: nil,
                           source: source, values: values)
            }
            // A partial conversion (a condition dropped, Q5) starts unticked.
            let isTicked = open && free && (overrides[id] ?? (state == .new && !suggested && value.outcome != .partial))
            if let field { ticked[field] = isTicked; written[field] = isTicked || state == .same }
            return Row(id: id, title: title, proposed: proposed, column: column, current: now, state: state, tickable: open && free, ticked: isTicked, suggested: marked,
                       reason: column == nil ? nil : value.reason, source: source, values: values, disagrees: disagrees)
        }
        // ponytail: Lifecycle Checked follows Lifecycle, and Supplier the part number, only because `SupplierField` declares them in that order.
        for row in step.rows { if let made = make(row.field.rawValue, row.field.title, columns[row.field], field: row.field) { result.append(made) } }
        for row in step.parameterRows { if let made = make(row.key, SupplierField.title(row.key), step.parameterSelections[row.key], field: nil) { result.append(made) } }
        return result
    }
    public func rows(_ filter: Filter) -> [Row] {
        let all = rows
        switch filter {
        case .all: return all
        case .toApply: return all.filter(\.writes)
        case .different: return all.filter { $0.state == .different }
        case .notMapped: return all.filter { $0.state == .notMapped }
        }
    }
    public func count(_ filter: Filter) -> Int { rows(filter).count }

    /// "4 new fields · 2 differences to decide · 2 not mapped · 1 cannot be converted", zero parts left out.
    public var summary: String {
        let all = rows
        let new = all.filter { $0.state == .new }.count, different = all.filter { $0.state == .different }.count, notMapped = all.filter { $0.state == .notMapped }.count
        let unconvertible = all.filter { $0.state == .unconvertible }.count
        return [new > 0 ? "\(new) new field\(new == 1 ? "" : "s")" : nil, different > 0 ? "\(different) difference\(different == 1 ? "" : "s") to decide" : nil,
                notMapped > 0 ? "\(notMapped) not mapped" : nil, unconvertible > 0 ? "\(unconvertible) cannot be converted" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// Q11: the on-device model's proposals, merged into the step like the name rule's (`SupplierFieldStep.suggest`): a row gains a Suggested column, unticked.
    public mutating func suggest(_ proposals: [String: String]) { step.suggest(proposals.filter { !chosen.contains(SupplierField.key(named: $0.key)) }) }
    /// Chooses the column of a row (nil = Don't map, which rejects a suggestion for good); the row's tick goes back to its default.
    public mutating func setColumn(_ column: String?, for id: String) {
        if SupplierField.parameter(id) != nil { step.parameterSelections[id] = column }
        else if let field = SupplierField(rawValue: id) { step.selections[field] = column }
        step.confirm(id)
        chosen.insert(id)
        overrides[id] = nil
    }
    /// Q12: the row takes its value from `parts[source]` (nil: back to the first in order); its tick goes back to its default. A follower follows its leader's pick.
    public mutating func pick(_ source: Int?, for id: String) { picks[id] = source; overrides[id] = nil }
    public mutating func setTicked(_ on: Bool, for id: String) {
        if rows.first(where: { $0.id == id })?.tickable == true { overrides[id] = on }
    }
    /// The row ids `CatalogDraft.fill(from:accepted:)` may write. Lifecycle Checked and Supplier are not in it: they follow their leader row.
    public var accepted: Set<String> { Set(rows.filter { $0.tickable && $0.ticked }.map(\.id)) }
    /// The step Apply saves: the suggestions of rows that write (ticked, or following a ticked leader) are confirmed, the others dropped as never chosen (D4).
    public var confirmedStep: SupplierFieldStep { step.confirming(Set(rows.filter(\.writes).map(\.id))) }
    public var canApply: Bool { count(.toApply) > 0 && step.conflicts.isEmpty }

    /// The (min) and (max) column names a split of parameter row `row` gives, from the parameter's whole value (any transform): Swiftium's
    /// `ColumnHeader.newColumnName` pair, else "<attribute> (min)" / "<attribute> (max)". Nil for a field or a value that is no range (`SupplierField.transformed`).
    func rangeNames(_ row: Row) -> (min: String, max: String)? {
        guard let name = SupplierField.parameterName(row.id), parts.indices.contains(row.source), let raw = SupplierField.parameterValue(name, in: parts[row.source]),
              SupplierField.transformed(raw, .min) != nil, SupplierField.transformed(raw, .max) != nil else { return nil }
        guard step.convention == .swiftium else { return ("\(name) (min)", "\(name) (max)") }
        let names = ColumnHeader.newColumnName(attribute: name, sample: raw, convention: .swiftium)
        return names.count == 2 ? (names[0], names[1]) : nil
    }
    /// Store in > Split (design 2.3, DF-967): the whole parameter row `id`, a range, feeds its `min:` and `max:` rows (`SupplierFieldStep.addRow`) and is
    /// left unmapped. `into` nil: each side goes to the new column `rangeNames` gives (Apply adds both); else each named side goes to that column and a
    /// nil side keeps its column. False, nothing changed, when the row is no whole range or the table already has a new column's name.
    @discardableResult public mutating func splitRange(_ id: String, table: CatalogTable, into columns: (min: String?, max: String?)? = nil) -> Bool {
        guard let parameter = SupplierField.parameter(id), parameter.transform == .whole, let whole = rows.first(where: { $0.id == id }), let names = rangeNames(whole) else { return false }
        func has(_ name: String) -> Bool { table.columns.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        if columns == nil, has(names.min) || has(names.max) { return false }
        let targets = columns ?? (names.min, names.max)
        for (transform, column) in [(SupplierField.Transform.min, targets.min), (.max, targets.max)] {
            step.addRow(for: parameter.name, only: transform)
            let key = SupplierField.parameterKey(parameter.name, transform)
            if let column { setColumn(column, for: key) } else { chosen.insert(key) }  // a rebuild keeps this side's row
        }
        if whole.column != nil { setColumn(nil, for: id) }
        return true
    }
}

extension CatalogDraft {
    /// The enrichment of `part` against this draft's current values and the library's saved mapping.
    public func enrichment(for part: SupplierPart, previous: SupplierEnrichment? = nil, today: Date = Date()) -> SupplierEnrichment {
        var current: [String: String] = [:]
        for (index, column) in table.columns.enumerated() where !nulls[index] && !text[index].isEmpty { current[column.name] = text[index] }
        return SupplierEnrichment(step: mappingStep(for: part, today: today), part: part, current: current, previous: previous)
    }
}
