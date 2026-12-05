import Foundation
import SwiftiumModel
import SwiftiumSession

/// Add-component plan section 6 (U5): the on-device model's proposals, injected by the app beside `SupplierSuggester` (`SupplierModelSuggestions.install`;
/// nil on a platform without one, the Windows shell included). Same toggle and caps; **nil = the model did not run**, the rules stand.
/// The table tie-break: the part's category path and description and the tied table names in, one of those names out.
public typealias TableSuggester = @Sendable (_ category: String, _ description: String, _ tables: [String]) async -> String?
/// The series description template: the seed's description and the varying parameters with the seed's values in, a template with `{name}` placeholders out.
public typealias TemplateSuggester = @Sendable (_ description: String, _ parameters: [(name: String, value: String)]) async -> String?
/// Describe it: the typed text and the table's writable columns in, column to value out.
public typealias Describer = @Sendable (_ text: String, _ columns: [String]) async -> [String: String]?

/// Rules first (plan 6), UI-free: the table suggestion, Describe it, the series template check. The model only adds what the rules leave open.
public enum ComponentAssist {
    // MARK: Table suggestion

    /// The rules' answer: one table clearly ahead, or the tables tied at the top (for the model); both empty when nothing matched.
    public struct TableRanking: Equatable, Sendable {
        public let best: String?
        public let tied: [String]
    }
    /// The name rule's tokens (`SupplierFieldColumns.tokens`) with a plural `s` dropped (`Capacitors` matches `Capacitor`).
    static func stems(_ text: String) -> Set<String> {
        Set(SupplierFieldColumns.tokens(text).map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 })
    }
    /// Each table scores 2 per name or DbLib label token in the category path and 1 per token in the description; an Altium section name
    /// (`Table1`) is no label. The best is the single top score above zero.
    public static func rankTables(category: String?, description: String, tables: [(name: String, label: String?)]) -> TableRanking {
        let path = stems(category ?? ""), words = stems(description)
        let scored = tables.map { table -> (name: String, score: Int) in
            let label = table.label.flatMap { $0.range(of: #"^table\s*[0-9]*$"#, options: [.regularExpression, .caseInsensitive]) == nil ? $0 : nil } ?? ""
            let own = stems(table.name).union(stems(label))
            return (table.name, 2 * own.intersection(path).count + own.intersection(words).count)
        }
        let top = scored.map(\.score).max() ?? 0
        guard top > 0 else { return TableRanking(best: nil, tied: []) }
        let leaders = scored.filter { $0.score == top }.map(\.name)
        return leaders.count == 1 ? TableRanking(best: leaders[0], tied: []) : TableRanking(best: nil, tied: leaders)
    }
    /// The rules' best table, else the model's pick among the tied ones (an answer naming another table is dropped); nil: no suggestion.
    public static func suggestTable(category: String?, description: String, tables: [(name: String, label: String?)], model: TableSuggester?) async -> String? {
        let ranking = rankTables(category: category, description: description, tables: tables)
        if let best = ranking.best { return best }
        guard ranking.tied.count > 1, let model, let answer = await model(category ?? "", description, ranking.tied) else { return nil }
        return ranking.tied.first { $0.caseInsensitiveCompare(answer.trimmingCharacters(in: .whitespaces)) == .orderedSame }
    }

    // MARK: Describe it

    public struct Proposal: Equatable, Sendable, Identifiable {
        public let column: String
        public let value: String
        public let byModel: Bool
        public var id: String { column }
    }
    static let packages: Set<String> = ["0201", "0402", "0603", "0805", "1206", "1210", "1812", "2010", "2512"]
    static let dielectrics: Set<String> = ["C0G", "NP0", "X5R", "X6S", "X7R", "X7S", "X8R", "Y5V"]
    /// `parseEngineeringValue` units to the canonical header unit (`ColumnHeader.quantityName`); voltage and percent are their own kinds.
    /// One omega key: the Ohm sign (U+2126) is canonically equal to it as a String key.
    static let units = ["F": "F", "H": "H", "Hz": "Hz", "A": "A", "W": "W", "\u{03A9}": "R", "ohm": "R", "ohms": "R", "Ohm": "R", "Ohms": "R"]

    /// The words of the text, split on spaces, commas and semicolons; a number followed by its unit is one word (`16 V`).
    static func words(_ text: String) -> [String] {
        var result: [String] = []
        for word in text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).map(String.init) {
            if let last = result.last, !packages.contains(last), parseEngineeringValue(last)?.unit == "", parseEngineeringValue(last + word)?.unit.isEmpty == false {
                result[result.count - 1] += word
            } else { result.append(word) }
        }
        return result
    }
    /// A word's target columns: exact token sets in order of preference, then the token a broader column name must contain (fewest tokens wins).
    static func targets(_ word: String) -> (exact: [Set<String>], broad: String)? {
        if packages.contains(word) { return ([["package", "case"], ["package"]], "package") }
        if dielectrics.contains(word.uppercased()) { return ([["dielectric"], ["temp", "coefficient"]], "dielectric") }
        guard let value = parseEngineeringValue(word) else { return nil }
        if value.unit == "%" { return ([["tolerance"]], "tolerance") }
        if ["V", "VDC", "Vdc"].contains(value.unit) { return ([["voltage", "rated"], ["voltage", "rating"], ["voltage"]], "voltage") }
        guard let unit = units[value.unit], let quantity = ColumnHeader.quantityName(unit: unit)?.lowercased() else { return nil }
        return ([[quantity], ["value"]], quantity)
    }
    /// The rules (plan 5.1): a value with unit, an imperial package code, a percentage (tolerance), a voltage and a dielectric code, each to the
    /// column the name rule finds (column name, else its DbLib label; under Swiftium a quantity header's name, `Value, F` being Capacitance), each
    /// column once; a quantity column takes the value in its notation (`Quantity.written`, a unit mismatch proposes nothing). `description` (the
    /// Description column when empty) takes the whole text.
    /// ponytail: a bare resistor code (`4k7`, `10k`) proposes nothing; add a resistance rule when scratch resistors matter.
    public static func describeByRules(_ text: String, columns: [String], labels: [String: String] = [:], description: String?,
                                       convention: NamingConvention, style: QuantityStyle = QuantityStyle()) -> [Proposal] {
        let named = columns.map { name in
            (name: name, tokens: [SupplierFieldColumns.headerTokens(name) ?? SupplierFieldColumns.tokens(name)] + (labels[name].map { [SupplierFieldColumns.tokens($0)] } ?? []))
        }
        var result: [Proposal] = [], taken = Set<String>()
        for word in words(text) {
            guard let target = targets(word) else { continue }
            let free = named.filter { !taken.contains($0.name) }
            let hit = target.exact.lazy.compactMap { set in free.first { $0.tokens.contains(set) } }.first
                ?? free.filter { $0.tokens.contains { $0.contains(target.broad) } }.min { $0.tokens[0].count < $1.tokens[0].count }
            guard let column = hit?.name, let value = written(word, column, convention, style) else { continue }
            result.append(Proposal(column: column, value: value, byModel: false)); taken.insert(column)
        }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let description, !typed.isEmpty, !taken.contains(description) { result.append(Proposal(column: description, value: typed, byModel: false)) }
        return result
    }
    /// The value as the column takes it: a Swiftium quantity column's notation (nil when it does not convert), else the text as typed.
    static func written(_ value: String, _ column: String, _ convention: NamingConvention, _ style: QuantityStyle) -> String? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        guard let header = SupplierFieldColumns.quantityHeader(column, convention) else { return text }
        return Quantity.written(supplier: text, header: header, style: style).text
    }
    /// The rules, then the model for the columns they left (a listed column only, in the column's notation). `byModel`: the model ran.
    public static func describe(_ text: String, columns: [String], labels: [String: String] = [:], description: String?, convention: NamingConvention,
                                style: QuantityStyle = QuantityStyle(), model: Describer?) async -> (proposals: [Proposal], byModel: Bool) {
        var proposals = describeByRules(text, columns: columns, labels: labels, description: description, convention: convention, style: style)
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty, let model, let answer = await model(text, columns) else { return (proposals, false) }
        var taken = Set(proposals.map(\.column))
        for (column, value) in answer.sorted(by: { $0.key < $1.key }) where columns.contains(column) && !taken.contains(column) {
            guard let value = written(value, column, convention, style) else { continue }
            proposals.append(Proposal(column: column, value: value, byModel: true)); taken.insert(column)
        }
        return (proposals, true)
    }

    // MARK: Series template

    /// The `{name}` placeholders of a template, as `ComponentSeries.render` reads them.
    static func placeholders(_ template: String) -> [String] {
        var names: [String] = [], rest = template[...]
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            names.append(rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
            rest = rest[rest.index(after: close)...]
        }
        return names
    }
    /// The model's template is kept only when it has a placeholder and every one names a varying parameter.
    public static func keeps(template: String, varying: [String]) -> Bool {
        let names = placeholders(template)
        return !names.isEmpty && names.allSatisfy(varying.contains)
    }
}

extension CatalogDraft {
    /// Describe it's columns: neither a key, an int nor a symbol or footprint reference.
    var describeColumns: [String] {
        let skipped = Set(mappings.filter { $0.isKey || Self.isStructural($0.parameter) }.map(\.column))
        return table.columns.filter { $0.type != "int" && !skipped.contains($0.name) }.map(\.name)
    }
    /// A ticked chip fills its column and marks it suggested ("saved with Create"); unticked, the column is back to the draft's opening cell.
    public func apply(_ proposal: ComponentAssist.Proposal, _ on: Bool) {
        guard let index = column(proposal.column) else { return }
        if on { text[index] = proposal.value; nulls[index] = false; suggested.insert(index); return }
        text[index] = prior[index] == .null ? "" : prior[index].display; nulls[index] = prior[index] == .null; suggested.remove(index)
    }
}

/// The view model's side: the three model closures and the draft's table banner and Describe it.
extension CatalogViewModel {
    /// Plan 6, installed with `supplierSuggester` (`SupplierModelSuggestions.install`); nil = rules only.
    public static var tableSuggester: TableSuggester?
    public static var templateSuggester: TemplateSuggester?
    public static var describer: Describer?

    /// The DbLib's enabled tables that are listed, name and section label.
    var assistTables: [(name: String, label: String?)] {
        (dbLib?.tables ?? []).filter { !["false", "0", "no"].contains($0.value("enabled")?.lowercased() ?? "true") && summaryIndex($0) != nil }
            .compactMap { section in section.value("tablename").map { (name: $0, label: section.name) } }
    }
    /// S2 table banner: another table for an adding draft's picked part on a multi-table DbLib (rules, the model only for a tie); nil: no banner.
    public func suggestTable(for draft: CatalogDraft) async -> String? {
        let tables = assistTables
        guard draft.isAdding, let part = draft.part, tables.count > 1 else { return nil }
        let name = await ComponentAssist.suggestTable(category: part.category, description: part.description, tables: tables, model: Self.tableSuggester)
        return name == draft.table.name ? nil : name
    }
    /// The banner's Switch: the form reopens on table `name` with the same part (the mapping is per library, so its proposals stay). Never called alone.
    /// ponytail: tables are matched by name across schemas; qualify when one DbLib holds two equal table names.
    public func switchDraft(toTable name: String) {
        guard !isMutating, let current = draft, current.isAdding, let part = current.part,
              let section = dbLib?.tables.first(where: { $0.value("tablename") == name }), let index = summaryIndex(section) else { return }
        draft = nil
        tableIndex = index
        beginDraft(adding: true)
        draft?.pick(part)
    }
    /// S6 Describe it over an adding draft: the rules, then the model; the Description column takes the text only when empty.
    public func describe(_ text: String, in draft: CatalogDraft) async -> (proposals: [ComponentAssist.Proposal], byModel: Bool) {
        let columns = SupplierFieldColumns(columns: draft.table.columns, mappings: draft.mappings, overrides: draft.supplierFields, convention: draft.namingConvention)
        let description = columns.column(.description).flatMap { name in draft.column(name).flatMap { draft.nulls[$0] || draft.text[$0].isEmpty || draft.suggested.contains($0) ? name : nil } }
        return await ComponentAssist.describe(text, columns: draft.describeColumns, labels: SupplierFieldColumns.labels(draft.mappings), description: description,
                                              convention: draft.namingConvention, style: draft.namingStyle, model: Self.describer)
    }
}
