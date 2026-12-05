import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

@MainActor @Observable public final class CatalogDraft: Identifiable {
    public enum Mode { case add, edit(CatalogRecordKey), duplicate(CatalogRecordKey) }
    public let id = UUID()
    public let base: CatalogSnapshot
    public let table: CatalogTable
    /// The cells the draft opened from: an edit's prior image (the commit refuses when the record changed since).
    public let prior: [CatalogCell]
    /// The record editor's Duplicate turns an edit into a duplicate of the same record, keeping the typed values.
    public var mode: Mode
    public var text: [String]
    public var nulls: [Bool]
    public var error: String?
    /// The Add Component step (S1) shown instead of the form until a pick or Continue; Create after a supplier pick opens the new record's page (`opensComponent`).
    public var addStep: AddComponent?
    public var opensComponent = false
    /// The part the draft was last filled from (`fill(from:)`): the table banner reads its category; nil for a draft from scratch (Describe it shows).
    public var part: SupplierPart?
    /// The whole-table duplicate check of a new record's MPN and supplier part numbers (`CatalogViewModel.checkDuplicates`); nil until it ran.
    public var duplicates: CatalogDuplicates?
    /// Columns the last `fill(from:)` changed: supplier suggestions the user reviews before Save (D4).
    public var suggested: Set<Int> = []
    /// The library's supplier field overrides (`SupplierFieldColumns`), set by `CatalogViewModel` when the draft opens and at the mapping step's Confirm.
    public var supplierFields: [String: String] = [:]
    /// The library's effective naming convention and notation (naming plan 3), set with `supplierFields`: the mapping step, the enrichment and `fill` follow them.
    public var namingConvention: NamingConvention = .none
    public var namingStyle = QuantityStyle()
    /// The table's explicit DbLib field mappings: the Form lists only these columns, other columns only in All fields.
    public let mappings: [CatalogDraftMapping]
    /// The catalog `inspection()` inspects the draft's cells with (the record editor's form and the series page read it).
    public var catalog: ComponentCatalog?
    public init(base: CatalogSnapshot, table: CatalogTable, mode: Mode, cells: [CatalogCell], mappings: [CatalogDraftMapping] = []) {
        self.base = base; self.table = table; self.mode = mode; self.mappings = mappings; prior = cells
        text = cells.map { $0 == .null ? "" : $0.display }; nulls = cells.map { $0 == .null }
    }
    /// The cells the fields hold (an int column that is not an int32 throws).
    public func cells() throws -> [CatalogCell] {
        try table.columns.enumerated().map { index, column -> CatalogCell in
            if nulls[index] { return .null }
            if column.isDate, !CatalogColumn.isISODate(text[index]) { throw CommandError.invalidArgument("\(column.name): expected a date as yyyy-mm-dd") }
            if column.type == "int" {
                guard let value = Int32(text[index]) else { throw CommandError.invalidArgument("\(column.name): enter an int32 value") }
                return .integer(value)
            }
            return .text(text[index])
        }
    }
    public func command() throws -> CatalogEdit {
        let cells = try cells()
        switch mode {
        case .add: return .add(schema: table.schema, table: table.name, cells: cells)
        case let .edit(key): return .edit(key: key, prior: prior, cells: cells)
        case let .duplicate(key): return .duplicate(key: key, cells: cells)
        }
    }
}

/// One explicit DbLib field mapping (`FieldNameOnly`, `ParameterName`, `FieldType=0` for the key).
public struct CatalogDraftMapping: Equatable {
    public let column, parameter: String
    public let isKey: Bool
    public init(column: String, parameter: String, isKey: Bool) { self.column = column; self.parameter = parameter; self.isKey = isKey }
}
/// One symbol or footprint association of the draft: the item column and its path column.
public struct CatalogDraftModel: Identifiable, Equatable {
    public var id: Int { item }
    public let kind: CatalogLibraryReference.Kind
    public let title: String
    public let item: Int
    public let path: Int?
    /// `CatalogLibraryReference.index`: 0 for the symbol and an unnumbered footprint, n for `[Footprint Ref n]`.
    public let slot: Int
    public init(kind: CatalogLibraryReference.Kind, title: String, item: Int, path: Int?, slot: Int = 0) {
        self.kind = kind; self.title = title; self.item = item; self.path = path; self.slot = slot
    }
}

extension CatalogDraft {
    public var isNew: Bool { if case .edit = mode { false } else { true } }
    public var isAdding: Bool { if case .add = mode { true } else { false } }
    public func column(_ name: String) -> Int? { table.columns.firstIndex { $0.name == name } }
    public var keyColumn: Int? { mappings.first(where: \.isKey).flatMap { column($0.column) } }
    /// Every column carrying any key mapping (sync and an edit's fill write none of them; a new record's fill may).
    private var keyColumns: Set<Int> { Set(mappings.filter(\.isKey).compactMap { column($0.column) }) }
    /// A role's mapped column by `CatalogRoles.names` priority, as `CatalogRoles.bindings` binds explicit mappings
    /// (an implicit column is not a form field).
    public func roleColumn(_ role: CatalogRole) -> Int? {
        for name in CatalogRoles.names[role] ?? [] {
            if let mapping = mappings.first(where: { $0.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).caseInsensitiveCompare(name) == .orderedSame }) {
                return column(mapping.column)
            }
        }
        return nil
    }
    /// Key, MPN and manufacturer, each column once.
    public var identification: [Int] {
        var seen = Set<Int>()
        return [keyColumn, roleColumn(.manufacturerPartNumber), roleColumn(.manufacturer)].compactMap { $0 }.filter { seen.insert($0).inserted }
    }
    /// `[Library Ref]` and `[Footprint Ref n]` with their path columns (the model's reference names).
    public var models: [CatalogDraftModel] {
        // Outside the closure: a local function declared inside it would be nonisolated.
        func path(_ name: String) -> Int? { mappings.first { $0.parameter == name }.flatMap { column($0.column) } }
        return mappings.compactMap { value -> CatalogDraftModel? in
            guard let item = column(value.column) else { return nil }
            if value.parameter == "[Library Ref]" { return .init(kind: .symbol, title: "Symbol", item: item, path: path("[Library Path]")) }
            guard value.parameter.hasPrefix("[Footprint Ref"), value.parameter.hasSuffix("]") else { return nil }
            let suffix = value.parameter.dropFirst("[Footprint Ref".count).dropLast().trimmingCharacters(in: .whitespaces)
            guard suffix.isEmpty || (Int(suffix) ?? 0) > 0 else { return nil }
            return .init(kind: .footprint, title: suffix.isEmpty ? "Footprint" : "Footprint \(suffix)", item: item, path: path("[Footprint Path\(suffix.isEmpty ? "" : " \(suffix)")]"), slot: Int(suffix) ?? 0)
        }
    }
    /// Library path and ref mappings (`[Library Path]`, `[Library Ref]`, `[Footprint Path n]`, `[Footprint Ref n]`).
    public nonisolated static func isStructural(_ parameter: String) -> Bool {
        ["[Library Path]", "[Library Ref]", "[Footprint Path", "[Footprint Ref"].contains { parameter.hasPrefix($0) }
    }
    /// The other DbLib-mapped columns; library paths and refs are edited through Models.
    public var parameters: [Int] {
        let used = Set(identification)
        return mappings.filter { !Self.isStructural($0.parameter) }
            .compactMap { column($0.column) }.filter { !used.contains($0) }
    }
    /// Columns without a DbLib mapping, shown only in All fields.
    public var unmapped: [Int] { table.columns.indices.filter { index in !mappings.contains { $0.column == table.columns[index].name } } }
    /// A mapped column's parameter name, otherwise the column name.
    public func title(_ index: Int) -> String { Self.title(table.columns[index].name, mappings) }
    nonisolated static func title(_ column: String, _ mappings: [CatalogDraftMapping]) -> String {
        mappings.first { $0.column == column }?.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? column
    }
    public func reference(_ model: CatalogDraftModel) -> CatalogLibraryReference {
        func value(_ index: Int?) -> String? { index.flatMap { nulls[$0] ? nil : text[$0] } }
        return CatalogLibraryReference(kind: model.kind, path: value(model.path), item: value(model.item))
    }
    var supplierColumns: SupplierFieldColumns { SupplierFieldColumns(columns: table.columns, mappings: mappings, overrides: supplierFields, convention: namingConvention, allowKey: isAdding) }
    /// The column holding the MPN to look up: the mapped one, else its role's name match. The Form's lookup button stays with `roleColumn`.
    public var lookupColumn: Int? { supplierColumns.readColumn(.manufacturerPartNumber).flatMap { column($0) } }
    /// The mapping step for a pick (`part`), or for Map Fields... (nil).
    public func mappingStep(for part: SupplierPart?, sample: SupplierPart? = nil, today: Date = Date()) -> SupplierFieldStep {
        SupplierFieldStep(table: table, mappings: mappings, overrides: supplierFields, part: part, sample: sample, today: today, convention: namingConvention, style: namingStyle, allowKey: isAdding)
    }
    /// Filled columns the Form does not list (an implicit column): shown under the identification fields while they are suggestions.
    public var suggestedExtras: [Int] { suggested.filter { unmapped.contains($0) }.sorted() }
    /// Writes a supplier part into the columns its fields resolve to (`SupplierFieldColumns`: a saved override, else the role's name match; supplier
    /// part number, supplier name, product URL and status text only when mapped; parameters under their transform, `SupplierField.value(for:in:day:column:)`):
    /// never an int column, never the key of an existing record (a new record takes its key from the supplier, e.g. the MPN, shown as a suggestion), and no empty value. Unbound fields stay as they are; nothing is saved until Save (D4).
    /// The photo (`SupplierField.onlyIntoEmpty`) is written only into an empty cell, never over a set picture.
    /// A lifecycle written to a column (Unknown only over an empty one, `writesLifecycle`) also stamps the Lifecycle Checked column with `today` (`yyyy-MM-dd`, current time zone), changed or not.
    /// Returns the columns whose value changed; `suggested` accumulates them until the draft ends, so a repeated pick keeps earlier fills shown.
    /// `accepted` (the enrichment's row ids, `SupplierEnrichment.accepted`) limits the fields and parameters written; nil writes everything. The Lifecycle Checked
    /// stamp is not looked up in it: it follows the lifecycle, written when `accepted` has Lifecycle or the column already holds the value.
    @discardableResult public func fill(from part: SupplierPart, accepted: Set<String>? = nil, today: Date = Date()) -> Set<Int> {
        // Unknown never overwrites a known value (owner 2026-11-03); the date is stamped only where a Lifecycle column takes the value.
        // Fields bound to one column would overwrite each other (decided from the mappings only): those fields are skipped and reported.
        var resolved = supplierColumns.resolved.compactMapValues { column($0) }
        // Mapped parameters of the part join the sharing rule under their override keys (a parameter and a field never collide there).
        // Sharing is decided from the mappings alone, not from which values this part has.
        let parameters = supplierColumns.parameterColumns.compactMap { key, column in self.column(column).map { (key, $0) } }
        let shared = Self.sharedColumns(Dictionary(resolved.map { ($0.key.rawValue, $0.value) } + parameters, uniquingKeysWith: { first, _ in first }))
        if !shared.isEmpty { error = "A supplier field shares its column with another (\(shared.sorted().map(title).joined(separator: ", "))): map them to different columns. Those fields were not filled." }
        func writable(_ index: Int) -> Bool { !shared.contains(index) && (isAdding || !keyColumns.contains(index)) && table.columns[index].type != "int" }
        // Supplier and the supplier part number go to the pair holding this provider, else the first empty pair (3.4).
        let names = table.columns.map(\.name)
        func current(_ name: String) -> String? { column(name).flatMap { nulls[$0] ? nil : text[$0] } }
        // The number's own pair names the Supplier column when none is mapped: the name is derived from the number (owner 2026-11-22, DigiKey shown generic).
        if resolved[.supplierName] == nil, let number = resolved[.supplierPartNumber],
           let pair = SupplierPair.pairs(names, labels: SupplierFieldColumns.labels(mappings)).first(where: { $0.number == names[number] }) {
            resolved[.supplierName] = column(pair.supplier)
        }
        if let pair = SupplierPair.slot(supplier: resolved[.supplierName].map { names[$0] }, number: resolved[.supplierPartNumber].map { names[$0] }, in: names,
                                        labels: SupplierFieldColumns.labels(mappings), provider: part.provider, current: current) {
            resolved[.supplierName] = column(pair.supplier); resolved[.supplierPartNumber] = column(pair.number)
        }
        // A Supplier cell already naming the provider (`Digi-Key`) is kept as spelt.
        if let index = resolved[.supplierName], SupplierPair.names(current(names[index]), part.provider) { resolved[.supplierName] = nil }
        let lifecycleIndex = resolved[.lifecycle].flatMap { writable($0) ? $0 : nil }
        let known = Self.writesLifecycle(part.lifecycle, over: lifecycleIndex.flatMap { nulls[$0] ? nil : text[$0] })
        let holds = lifecycleIndex.map { !nulls[$0] && text[$0] == part.lifecycle.rawValue } ?? false
        let lifecycleFilled = known && lifecycleIndex != nil && (accepted?.contains(SupplierField.lifecycle.rawValue) ?? true || holds), day = Self.checkedDay(today)
        // The supplier name follows the supplier part number: written when that is accepted or already the part's.
        let numberIndex = resolved[.supplierPartNumber].flatMap { writable($0) ? $0 : nil }
        let numberFilled = numberIndex.map { index in part.supplierPartNumber?.isEmpty == false && (accepted?.contains(SupplierField.supplierPartNumber.rawValue) ?? true || !nulls[index] && text[index] == part.supplierPartNumber) } ?? false
        var changed = Set<Int>()
        for field in SupplierField.allCases where (!field.followsLifecycle || lifecycleFilled) && (!field.followsSupplierPartNumber || numberFilled) {
            if field.tickable, let accepted, !accepted.contains(field.rawValue) { continue }
            guard let value = field.value(in: part, day: day), let index = resolved[field], writable(index), nulls[index] || text[index] != value,
                  !field.onlyIntoEmpty || nulls[index] || text[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            text[index] = value; nulls[index] = false; changed.insert(index)
        }
        for (key, index) in parameters {
            if let accepted, !accepted.contains(key) { continue }
            // Under Swiftium the notation (an unconvertible value writes nothing); a cell equal by value is left as it is (naming plan, owner decision 5).
            guard let value = SupplierField.value(for: key, in: part, day: day, column: names[index], convention: namingConvention, style: namingStyle)?.written, writable(index),
                  nulls[index] || !SupplierFieldColumns.same(text[index], value, column: names[index], namingConvention) else { continue }
            text[index] = value; nulls[index] = false; changed.insert(index)
        }
        suggested.formUnion(changed); self.part = part
        return changed
    }
    /// The one sharing rule of fill, sync and the mapping step, from the field-to-column resolution only (never the supplier values): a column
    /// resolved by two or more fields or parameters is shared, and no field writes a shared column.
    nonisolated static func sharedColumns<K: Hashable, C: Hashable>(_ columns: [K: C]) -> Set<C> {
        var counts: [C: Int] = [:]
        for column in columns.values { counts[column, default: 0] += 1 }
        return Set(counts.filter { $0.value > 1 }.keys)
    }
    /// The one Unknown rule (owner 2026-11-03): a known supplier lifecycle is written; Unknown only over an empty (NULL or empty) one.
    public nonisolated static func writesLifecycle(_ lifecycle: SupplierLifecycle, over current: String?) -> Bool {
        lifecycle != .unknown || current?.isEmpty != false
    }
    /// The Lifecycle Checked text for `date` (D2): `yyyy-MM-dd`, Gregorian, POSIX, current time zone.
    public nonisolated static func checkedDay(_ date: Date) -> String {
        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian); day.locale = Locale(identifier: "en_US_POSIX"); day.timeZone = .current; day.dateFormat = "yyyy-MM-dd"
        return day.string(from: date)
    }
    /// The draft's record as the catalog inspects it (hypothetical, never stored): what the picker and the check read; nil before `catalog` or for a bad int cell.
    public func inspection() -> CatalogInspection? {
        guard let catalog, let cells = try? cells() else { return nil }
        return try? catalog.inspect(CatalogRecord(key: .init(catalog: catalog.catalogID, schema: table.schema, table: table.name, row: 0), cells: cells), duplicateKeyCount: 0)
    }
    /// A picked entry sets the item name and its library's stored path (the explorer's pick: the path as the picker stores it).
    public func set(path: String, item: String, for model: CatalogDraftModel) {
        text[model.item] = item; nulls[model.item] = false
        if let column = model.path { text[column] = path; nulls[column] = false }
    }
}
