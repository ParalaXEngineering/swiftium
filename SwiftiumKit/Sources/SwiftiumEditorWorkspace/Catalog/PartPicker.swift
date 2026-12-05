import Foundation
import SwiftiumEditorLibrary
import Observation
import SwiftiumModel
import SwiftiumSession
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorSchematic

/// One table's remembered view (app preferences, per source and table): its visible columns, filter chips, grouping and sort.
/// Free text is not remembered.
public struct PartTableView: Codable, Equatable {
    /// nil: the key, Description and the next four parameters, never the reserved `[Library Path]`/`[Footprint…]` ones
    /// (the owner's tables map 30+ parameters; the Columns menu shows the rest).
    public var columns: [String]?
    public var grouping: [String] = []
    public var sort: CatalogSort?
    public var chips: [PartFilterChip] = []
    /// The table's column widths: on the iPad the encoded `TableColumnCustomization` of the SwiftUI table, opaque here; on the Mac
    /// the grid's widths (`gridWidths`). The settings store is per device, so the two never meet.
    public var columnLayout: Data?
    public init(columns: [String]? = nil, grouping: [String] = [], sort: CatalogSort? = nil, chips: [PartFilterChip] = [], columnLayout: Data? = nil) {
        self.columns = columns; self.grouping = grouping; self.sort = sort; self.chips = chips; self.columnLayout = columnLayout
    }
    /// Views saved before chips or widths existed have no `chips` / `columnLayout` key.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        columns = try c.decodeIfPresent([String].self, forKey: .columns)
        grouping = try c.decodeIfPresent([String].self, forKey: .grouping) ?? []
        sort = try c.decodeIfPresent(CatalogSort.self, forKey: .sort)
        chips = try c.decodeIfPresent([PartFilterChip].self, forKey: .chips) ?? []
        columnLayout = try c.decodeIfPresent(Data.self, forKey: .columnLayout)
    }
    /// The components JSON-encoded, so no schema or table spelling (with separators, empty or absent) names another table.
    public static func key(_ id: PartCategoryID) -> String {
        id.settingsKey("placePartView")
    }
    public static func load(_ id: PartCategoryID, store: UserDefaults = EditorSettings.store) -> PartTableView {
        store.data(forKey: key(id)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
    }
    public func save(_ id: PartCategoryID, store: UserDefaults = EditorSettings.store) {
        store.set(try? JSONEncoder().encode(self), forKey: Self.key(id))
    }
    /// The Mac grid's widths in a `columnLayout` (`{"gridWidths": {column id: width}}`). Anything else, such as the SwiftUI table's
    /// customization a Mac saved before the grid, reads as none: the columns start at their default widths once and the next resize
    /// overwrites it.
    public static func gridWidths(_ layout: Data?) -> [String: Double] {
        layout.flatMap { try? JSONDecoder().decode(GridWidths.self, from: $0) }?.gridWidths ?? [:]
    }
    public static func gridLayout(_ widths: [String: Double]) -> Data? { try? JSONEncoder().encode(GridWidths(gridWidths: widths)) }
    private struct GridWidths: Codable { var gridWidths: [String: Double] }
}

/// A column of the Place Part table as shown: the key, a plain column, every `Supplier n` + `Supplier Part Number n` pair together as
/// "Suppliers", or every `ComponentLink n` description + URL pair together as "Documents" (each at its first pair's place). The same folds as the Records table.
public struct PartDisplayColumn: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case key, plain, supplier, documents }
    /// The source field's name for a plain column; fixed (`~key`, `~suppliers`, `~documents`) for the others.
    public let id: String
    public let title: String
    public let kind: Kind
    /// Every source field shown here; the first is the one a header click sorts by.
    public let fields: [String]
    /// The folded pairs (every supplier pair; every link pair).
    let pairs: [Pair]
    struct Pair: Equatable, Sendable { let column: CatalogTableColumn; let lead: String; let other: String? }  // other nil: the Datasheet entry

    /// What a folded column's cell shows for a row: the usable suppliers, or the usable links (a pair with nothing usable is skipped).
    public func contents(_ row: PartQueryRow) -> [CatalogTableColumn.Content] { contents { row.cells[$0] ?? .null } }
    /// A plain cell's text in the Swiftium value display (`16 V`, a `(min)`/`(max)` pair `10 V ~ 16 V`); the raw value when it does not parse.
    public func text(_ row: PartQueryRow) -> String { text { row.cells[$0] ?? .null } }
    /// `cell` reads a field by name (NULL when absent).
    func contents(_ cell: (String) -> CatalogCell) -> [CatalogTableColumn.Content] {
        CatalogTableColumn.shown(pairs.map { $0.column.content(cell($0.lead), $0.other.map(cell)) })
    }
    func text(_ cell: (String) -> CatalogCell) -> String {
        ValueDisplay.text(fields.map { let value = cell($0); return value == .null ? "" : value.display }, headers: fields)
    }
    /// A plain or folded cell (`PartPicker.displayCell`); the key column draws the row's key itself.
    func displayCell(_ cell: (String) -> CatalogCell) -> CatalogDisplayCell {
        kind == .plain || kind == .key ? .init(.text(text(cell))) : .init(folded: contents(cell))
    }
    /// This column in a Place Part display table; `names` are the table's column names in record order.
    func displayColumn(names: [String: Int]) -> CatalogDisplayTable<String>.Column {
        let inputs = fields.map { names[$0] ?? -1 }, fields = fields
        return .init(id: id, inputs: inputs) { [self] values in
            displayCell { field in fields.firstIndex(of: field).map { values[$0] } ?? .null }
        }
    }

    /// The folded columns of a table's source columns, in source order. A lone URL or description stays a plain column.
    public static func fold(_ columns: [PartColumn]) -> [PartDisplayColumn] {
        let source = columns.enumerated().map {
            CatalogTableColumn(id: $0, title: $1.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), header: $1.name, isLifecycle: false)
        }
        var shown: [PartDisplayColumn] = []
        for column in CatalogTableColumn.merged(source) {
            let field = columns[column.id]
            // A `(min)`/`(max)` range is a plain column of both fields (PF4): it sorts by the min field.
            guard column.merge != nil, column.merge != .range else {
                shown.append(.init(id: field.isKey ? "~key" : field.name, title: column.title, kind: field.isKey ? .key : .plain,
                                   fields: [field.name] + (column.pair.map { [columns[$0].name] } ?? []), pairs: []))
                continue
            }
            let pairs = ([column] + column.more).map { Pair(column: $0, lead: columns[$0.id].name, other: $0.pair.map { columns[$0].name }) }
            let supplier = column.merge == .supplier
            shown.append(.init(id: supplier ? "~suppliers" : "~documents", title: column.title, kind: supplier ? .supplier : .documents,
                               fields: pairs.flatMap { [$0.lead] + ($0.other.map { [$0] } ?? []) }, pairs: pairs))
        }
        return shown
    }
}

/// A removable filter chip: one column's test with the text the user sees ("Voltage ≥ 16V").
public struct PartFilterChip: Identifiable, Equatable, Codable {
    public var id: String { PartTreeItem.literal([column, label]) }
    public let column: String
    public let filter: PartFilter
    public let label: String
    /// Value checkboxes: nil when none is ticked. `title` is the column as its header shows it.
    public static func values(_ column: String, _ values: [String], title: String? = nil) -> PartFilterChip? {
        values.isEmpty ? nil : .init(column: column, filter: .anyOf(values), label: (title ?? column) + ": " + values.joined(separator: ", "))
    }
    /// ≥ / ≤ with an engineering value ("16V", "100nF"); nil when it does not parse.
    public static func bound(_ column: String, atLeast: Bool, _ text: String, title: String? = nil) -> PartFilterChip? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let value = parseEngineeringValue(text) else { return nil }
        return .init(column: column, filter: atLeast ? .atLeast(value.number) : .atMost(value.number), label: (title ?? column) + (atLeast ? " ≥ " : " ≤ ") + text)
    }
    /// Literal UTF-8 identity, as PartQuery keeps canonically equivalent spellings apart.
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.filter == b.filter }
}

/// One visible line of the results tree.
public enum PartTreeItem: Identifiable, Equatable {
    case group(path: [String], count: Int, children: Int, expanded: Bool)
    case row(PartQueryRow)
    /// An ASCII identity of the exact UTF-8 bytes (String equality would merge canonically equivalent spellings).
    public static func literal(_ parts: [String]) -> String {
        // Hex by table lookup: `String(format:)` per byte cost every list rebuild (group ids are read on every body pass).
        var out: [UInt8] = []
        for (index, part) in parts.enumerated() {
            if index > 0 { out.append(UInt8(ascii: ".")) }
            for byte in part.utf8 { out.append(hex[Int(byte >> 4)]); out.append(hex[Int(byte & 15)]) }
        }
        return String(decoding: out, as: UTF8.self)
    }
    private static let hex = Array("0123456789abcdef".utf8)
    public static func groupID(_ path: [String]) -> String { "g" + literal(path) }
    public var id: String {
        switch self {
        case let .group(path, _, _, _): Self.groupID(path)
        case let .row(row): row.id
        }
    }
    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case let (.group(p, c, n, e), .group(q, d, m, f)): groupID(p) == groupID(q) && c == d && n == m && e == f
        case let (.row(x), .row(y)): x.id == y.id
        default: false
        }
    }
}

/// Place Part (editor-ux N4): one table at a time, with free text, filter chips, up to three group levels, a sort and
/// remembered columns; the window session restores text, table, row and unit.
@MainActor @Observable public final class PartPicker: Identifiable {
    public let id = UUID()
    public var choose: ((PlacingPart) -> Void)?
    public let tab: DocumentTab
    public var query: String { didSet { if query != oldValue { refresh(categories: true, debounce: true) } } }
    public private(set) var categories: [PartCategory] = []
    public private(set) var category: PartCategoryID?
    public private(set) var view = PartTableView()
    public var chips: [PartFilterChip] { view.chips }
    public var onlyInProject = false { didSet { if onlyInProject != oldValue { refresh() } } }
    /// "Already in project": every placed part's (table, design item ID), from the compile (or the lone sheet).
    public private(set) var projectKeys: Set<PartProjectKey> = []
    public private(set) var result: PartQueryResult?
    public private(set) var items: [PartTreeItem] = []
    /// Every cell of the shown database table's snapshot (plan A3), built off the main actor when a result comes from a new
    /// snapshot or with other columns; a keystroke reuses it. nil for a library or until built: cells compute themselves.
    public private(set) var displayTable: CatalogDisplayTable<String>?
    @ObservationIgnored private var displayKey: (serial: UInt64, columns: [PartDisplayColumn])?
    /// Display tables started (the `display-table-build` work count).
    @ObservationIgnored public private(set) var displayTableBuilds = 0
    /// The "+ Filter" values loaded for the shown result, by column (`loadFacet`); `loadingFacet`: the popover's column is loading.
    public private(set) var facets: [String: PartFacet] = [:]
    public private(set) var loadingFacet = false
    @ObservationIgnored private var facetColumn: String?
    @ObservationIgnored private var facetRun = 0
    /// The query `result` answers (facets are asked for it).
    @ObservationIgnored private var shownQuery: PartQuery?
    /// Group paths by literal identity (`PartQuery` page paths are literal too).
    @ObservationIgnored private var expanded: Set<[CatalogCell]> = []
    public func isExpanded(_ path: [String]) -> Bool { expanded.contains(path.map(CatalogCell.text)) }
    /// The keyboard's line (a row, group or "more" line); a row there is also the selection.
    public var cursor: String?
    /// The row created through "Not in the library? Add…" since the last Place Part: its key cell shows a "Just added" pill until the picker closes.
    public let justAdded: String?
    public var selection: String? { didSet { if selection != oldValue { part = 1; preview() } } }
    public var part = 1 { didSet { if part != oldValue { preview() } } }
    public private(set) var partCount = 1
    public private(set) var choice: PlacingPart?
    public private(set) var scene: SemanticScene?
    public private(set) var revision = 0
    /// The selected database row's symbol in its library (the symbol tile's Edit); nil for other rows.
    public private(set) var symbolEntry: CatalogLibraryEntry?
    /// A database row's first footprint association, drawn as every catalog preview (`CatalogPreviewViewer`).
    public let footprintPreview = CatalogPreviewViewer()
    public private(set) var footprints: [String] = []
    public private(set) var parameters: [SchematicParameter] = []
    public private(set) var datasheet: URL?
    /// The designator the part arrives with ("C?"); annotation numbers it later.
    public private(set) var designator: String?
    public private(set) var busy = true { didSet { if !busy { tableLoad = nil } } }
    /// A database table's first read into memory while the first query waits on it (stage and rows read): the results' determinate
    /// bar. Nil once every table it needs is in memory (no load runs, no event comes).
    public private(set) var tableLoad: CatalogLoadProgress?
    public private(set) var error: String?
    public private(set) var issues: [String] = []
    public private(set) var searchError: String?
    public private(set) var sourceNames: [String] = []
    /// Live DbLib statuses by source (N6); the shown table's gives the search capsule its Refresh button.
    public private(set) var liveStatuses: [URL: DatabaseConnectionStatus] = [:]
    public private(set) var refreshingLive = false
    public private(set) var liveIssue: String?
    public var liveStatus: DatabaseConnectionStatus? { category.flatMap { liveStatuses[$0.source] } }
    public var emptyTitle: String { sourceNames.isEmpty ? "No parts found" : "No parts match" }
    public var emptyDescription: String {
        sourceNames.isEmpty ? "Open a project library or enable a library in Settings > Libraries."
            : "Sources searched: " + sourceNames.joined(separator: ", ") + "."
    }
    public let controls = CanvasControls()
    /// A superseded refresh still owes the table counts its free text asked for.
    @ObservationIgnored private var countsPending = false
    @ObservationIgnored private var sources: [PartCatalogSource] = []
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var selecting: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var selectedGeneration = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var liveRefresh: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private let owner = DocumentStore.Owner.make()
    @ObservationIgnored private let scopes: SecurityScopes
    @ObservationIgnored private let store: DocumentStore
    @ObservationIgnored private let settings: UserDefaults
    public init(tab: DocumentTab, query: String = "", category: PartCategoryID? = nil, selection: String? = nil, part: Int = 1, justAdded: String? = nil,
         scopes: SecurityScopes = .shared, store: DocumentStore = .shared, settings: UserDefaults = EditorSettings.store) {
        self.tab = tab; self.query = query; self.category = category; self.selection = selection; self.part = part; self.justAdded = justAdded
        self.scopes = scopes; self.store = store; self.settings = settings
        if let category { view = .load(category, store: settings) }
        controls.automaticallyFocusesKeyboard = false
    }

    // MARK: Table, columns, filters, grouping, sort

    public var categoryName: String { categories.first { $0.id == category }?.name ?? "" }
    public var columns: [PartColumn] { result?.columns ?? [] }
    public func isVisible(_ column: PartColumn) -> Bool {
        if let shown = view.columns { return shown.contains(column.name) }
        return columns.filter { !$0.isReserved }.prefix(6).contains { $0.name == column.name }
    }
    public var visibleColumns: [PartColumn] { columns.filter(isVisible) }
    /// The table's columns as shown (folded), computed once per call: a folded column is shown when any of its fields is.
    public var shownColumns: [PartDisplayColumn] {
        let visible = Set(visibleColumns.map(\.name))
        return PartDisplayColumn.fold(columns).filter { $0.fields.contains(where: visible.contains) }
    }
    public var inProjectCount: Int { projectKeys.filter { $0.table.utf8.elementsEqual((category?.table ?? "").utf8) }.count }
    /// A column's "+ Filter" values for the shown result, once `loadFacet` loaded them.
    public func facet(_ column: String) -> PartFacet? { facets[column] }
    /// The "+ Filter" popover shows `column` (nil: none): its values load once per result, off the keystroke path (one backend call).
    /// An answer for an older result or another column is dropped; a new result loads the shown column again.
    public func loadFacet(_ column: String?) {
        facetColumn = column; facetRun += 1
        guard let column, facets[column] == nil, let request = shownQuery, !closed else { loadingFacet = false; return }
        loadingFacet = true
        let run = facetRun, sources = sources
        Task { [weak self] in
            // A failure shows no values (the bounds still work), as a facet the query did not return did before.
            let facet = try? await PartCatalog.facet(request, column: column, in: sources)
            guard let self, run == facetRun else { return }
            loadingFacet = false
            if let facet { facets[column] = facet }
        }
    }
    /// A new result (nil: none): the loaded values belong to the old one.
    private func resetFacets(_ request: PartQuery?) { shownQuery = request; facets = [:]; loadFacet(facetColumn) }
    /// A table without a key column: shown, but none of its rows can be placed (owner decision; rows say it too).
    public var tableRefusal: String? {
        guard let result, let category, let table = category.table, !result.columns.contains(where: \.isKey) else { return nil }
        return catalogPlacementRefusal(table: table, library: category.source.lastPathComponent, keyColumn: nil, key: .null, duplicateCount: 0)
    }

    /// ⌘1…9 and the sidebar: filters, pages and folding belong to the table they were made on.
    public func select(_ id: PartCategoryID) {
        guard id != category else { return }
        category = id; view = .load(id, store: settings); expanded = []; result = nil; items = []; resetFacets(nil)
        refresh()
    }
    public func setColumn(_ name: String, visible: Bool) { setColumns([name], visible: visible) }
    /// A folded column's menu toggle: all its fields at once.
    public func setColumns(_ names: [String], visible: Bool) {
        var shown = visibleColumns.map(\.name)
        if visible { shown += names.filter { !shown.contains($0) } } else { shown.removeAll(where: names.contains) }
        // Source column order.
        view.columns = columns.map(\.name).filter(shown.contains); saveView()
    }
    /// The native table's column widths, saved with the table's view.
    public func setColumnLayout(_ layout: Data?) {
        guard layout != view.columnLayout else { return }
        view.columnLayout = layout; saveView()
    }
    public func setGrouping(_ grouping: [String]) {
        let grouping = Array(grouping.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(3))
        guard grouping != view.grouping else { return }
        view.grouping = grouping; saveView(); expanded = []; refresh()
    }
    public func moveGroup(_ column: String, before target: String?) {
        var levels = view.grouping.filter { $0 != column }
        levels.insert(column, at: target.flatMap { levels.firstIndex(of: $0) } ?? levels.count)
        setGrouping(levels)
    }
    public func setSort(_ sort: CatalogSort?) {
        guard sort != view.sort else { return }
        view.sort = sort; saveView(); refresh()
    }
    /// A column's value checkboxes replace its earlier value chip; bounds add up.
    public func addFilter(_ chip: PartFilterChip) {
        if case .anyOf = chip.filter { view.chips.removeAll { if case .anyOf = $0.filter { $0.column.utf8.elementsEqual(chip.column.utf8) } else { false } } }
        view.chips.removeAll { $0 == chip }
        view.chips.append(chip); saveView(); refresh()
    }
    public func removeFilter(_ chip: PartFilterChip) {
        view.chips.removeAll { $0 == chip }; saveView(); refresh()
    }
    /// The values ticked in a column's value chip.
    public func values(_ column: String) -> [String] {
        for chip in chips where chip.column.utf8.elementsEqual(column.utf8) { if case let .anyOf(values) = chip.filter { return values } }
        return []
    }
    /// Every ticked value, in the facet's order first (a value outside the shown facet page stays ticked).
    public func ordered(_ ticked: Set<CatalogCell>, column: String) -> [String] {
        let shown = (facet(column)?.values ?? []).map { CatalogCell.text($0.value) }
        let first = shown.filter(ticked.contains)
        return (first + ticked.subtracting(first).sorted { $0.display.utf8.lexicographicallyPrecedes($1.display.utf8) }).map(\.display)
    }
    /// A column as its header names it: its parameter ("Tolerance" for `_Tolerance`, "Description" for `[Description]`).
    public func title(_ name: String) -> String {
        (columns.first { $0.name == name }?.parameter ?? name).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
    public func valuesChip(_ column: String, _ ticked: Set<CatalogCell>) -> PartFilterChip? { .values(column, ordered(ticked, column: column), title: title(column)) }
    public func boundChip(_ column: String, atLeast: Bool, _ text: String) -> PartFilterChip? { .bound(column, atLeast: atLeast, text, title: title(column)) }
    /// A group's note: how many groups the next level splits it into ("3 cases").
    public func groupNote(_ path: [String], children: Int) -> String? {
        guard children > 0, path.count < view.grouping.count else { return nil }
        let name = title(view.grouping[path.count]).lowercased()
        return "\(children) " + (children == 1 || name.hasSuffix("s") ? name : name + "s")
    }
    public var canPlace: Bool { choice != nil && !busy }
    /// A compile published while the modal is open: "Already in project" follows it.
    public func updateProjectKeys(from model: BoardViewModel) {
        let compiled = model.projects.first { $0.url == tab.project }?.compiled
        let keys = PartCatalog.placedKeys(compiled: compiled, sheet: compiled == nil ? model.viewers[tab]?.document.map { SchematicObjects($0) } : nil)
        guard keys != projectKeys else { return }
        projectKeys = keys
        if onlyInProject { refresh() }
    }
    private func saveView() { if let category { view.save(category, store: settings) } }

    // MARK: Tree and keyboard

    public func toggle(_ path: [String]) {
        let key = path.map(CatalogCell.text)
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        rebuild()
    }
    /// ↑↓: the next line; a row there becomes the selection.
    public func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == cursor }.map { max(0, min(items.count - 1, $0 + delta)) } ?? 0
        focus(items[index])
    }
    /// ←→: fold or unfold the group, else go to its parent (←) or its first line (→).
    public func fold(_ open: Bool) {
        guard let item = items.first(where: { $0.id == cursor }) else { return }
        switch item {
        case let .group(path, _, _, isOpen):
            if open != isOpen { toggle(path) }
            else if open { move(1) }
            else if path.count > 1, let parent = items.first(where: { $0.id == PartTreeItem.groupID(Array(path.dropLast())) }) { focus(parent) }
        case .row:
            guard !open, let index = items.firstIndex(of: item),
                  let parent = items[..<index].last(where: { if case .group = $0 { true } else { false } }) else { return }
            focus(parent)
        }
    }
    public func focus(_ item: PartTreeItem) {
        cursor = item.id
        if case let .row(row) = item { selection = row.id }
    }
    private func rebuild() {
        guard let tree = result?.tree else { items = []; return }
        var lines: [PartTreeItem] = []
        func walk(_ group: PartQueryGroup) {
            guard !group.groups.isEmpty else {
                lines += group.rows.map(PartTreeItem.row)
                return
            }
            for child in group.groups {
                let open = isExpanded(child.path)
                lines.append(.group(path: child.path, count: child.count, children: child.groups.count, expanded: open))
                if open { walk(child) }
            }
        }
        walk(tree)
        items = lines
        if !items.contains(where: { $0.id == cursor }) { cursor = selection.flatMap { id in items.first { $0.id == id }?.id } }
    }
    public var selectedRow: PartQueryRow? {
        guard let selection, let tree = result?.tree else { return nil }
        func find(_ group: PartQueryGroup) -> PartQueryRow? { group.rows.first { $0.id == selection } ?? group.groups.lazy.compactMap(find).first }
        return find(tree)
    }
    /// The supplier and document pairs folded as the table shows them (icons), for the detail panel (owner 2026-11-22).
    public var foldedColumns: [PartDisplayColumn] { PartDisplayColumn.fold(columns).filter { $0.kind == .supplier || $0.kind == .documents } }
    /// The fields of `foldedColumns`: not listed one by one in the details, nor offered to sort or group by.
    public var pairFields: Set<String> { Set(foldedColumns.flatMap(\.fields)) }
    /// The selected row's values (key, description and folded pairs aside), or a library symbol's parameters.
    public var details: [(name: String, value: String)] {
        guard let row = selectedRow else { return [] }
        guard row.record != nil else { return parameters.map { ($0.name, $0.value) } }
        let folded = pairFields
        let shown = columns.filter { !$0.isKey && !folded.contains($0.name) && $0.parameter.caseInsensitiveCompare("[Description]") != .orderedSame && row.cells[$0.name] != nil }
        // PF4: units from the column names, `(min)`/`(max)` pairs as one `min ~ max` line (a NULL side empty), labels cleaned from the parameter names.
        let raw = shown.map { row.cells[$0.name] ?? .null }
        return ValueDisplay.cells(headers: shown.map(\.name), values: raw.map { $0 == .null ? "" : $0.display },
                                  names: shown.map { $0.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) })
            .map { ($0.label, $0.columns.count == 1 && raw[$0.columns[0]] == .null ? "NULL" : $0.text) }
    }

    public var parameterPresentation: ParameterPresentation { .init(details.map { .init($0.name, $0.value) }) }

    // MARK: Loading and queries

    public func load(model: BoardViewModel) async {
        guard !loaded, !closed else { await loading?.value; return }; loaded = true
        updateProjectKeys(from: model)
        loading = Task { await self.loadSources(model: model) }
        await loading?.value
        loading = nil
    }
    private func loadSources(model: BoardViewModel) async {
        var seen: Set<String> = []
        for project in model.projects {
            for reference in project.references where reference.kind == "schlib" && reference.status == .found {
                guard !closed, let path = reference.candidates.first, seen.insert(DocumentStore.locator(path)).inserted else { continue }
                let url = URL(filePath: path)
                scopes.share(covering: path, for: owner)
                do { sources.append(.library(url, try await project.session.library(at: path, for: owner))) }
                catch { issues.append("\(url.lastPathComponent): \(error)") }
            }
        }
        for browser in model.catalogs.values {
            guard !closed, let source = browser.partSource(scopes: scopes, owner: owner), seen.insert(DocumentStore.locator(browser.url.path)).inserted else { continue }
            sources.append(source)
        }
        guard !closed else { await release(); return }
        do {
            let locations = try await model.librarySettings.partLocations(scopes: scopes, owner: owner)
            for entry in locations {
                guard !closed else { break }
                guard let url = entry.urls[.source] else {
                    issues.append("\(entry.library.name): source access needs relinking in Settings > Libraries."); continue
                }
                if entry.library.kind == .dblib, entry.unavailable.contains(.catalog) {
                    issues.append("\(entry.library.name): Local SQLite access needs relinking in Settings > Libraries."); continue
                }
                if entry.unavailable.contains(.libraryRoot) { issues.append("\(entry.library.name): Library folder access needs relinking in Settings > Libraries.") }
                guard seen.insert(DocumentStore.locator(url.path)).inserted else {
                    // File Open may have no resolver; retain its live session and supplement its root.
                    if [.dblib, .sqlite].contains(entry.library.kind), let root = entry.urls[.libraryRoot],
                       let index = sources.firstIndex(where: {
                           if case let .database(source, _, nil) = $0 { return DocumentStore.locator(source.path) == DocumentStore.locator(url.path) }
                           return false
                       }), case let .database(source, session, nil) = sources[index] {
                        do { sources[index] = .database(source, session, try CatalogReferenceResolver(root: root)) }
                        catch { issues.append("\(url.lastPathComponent): \(error)") }
                    }
                    continue
                }
                do {
                    let loaded = try await PartCatalog.load(url, catalog: entry.urls[.catalog], root: entry.urls[.libraryRoot], store: store, owner: owner,
                        connectionOptions: entry.library.connectionOptions)
                    sources.append(loaded.source)
                    issues += loaded.issues.map { "\(url.lastPathComponent): \($0) Repair in Settings > Libraries." }
                } catch { issues.append("\(url.lastPathComponent): \(error). Configure in Settings > Libraries.") }
            }
        } catch { issues.append("Libraries settings: \(error)") }
        if closed { await release(); return }
        // A live DbLib reads every table in the background (C2; once per session, so a DbLib tab already reading it is joined).
        // ponytail: started by the two UI owners (DbLib tab, Place Part), not DocumentStore: ECO apply, sheet update and the CLI
        // open live sessions for one part and must not read every table; move it to the store if another UI owner appears.
        for case let .database(url, session, _) in sources {
            if let status = await session.connectionStatus { liveStatuses[url] = status; await session.startPrefetch() }
        }
        if closed { await release(); return }
        follow()
        refresh(categories: true)
    }
    /// A new catalog version (an edit in another window, a Refresh) or a table revision (a probe that found another writer's change to
    /// any table: Place Part reads them all): the same query runs again. Place Part open probes each catalog's tables beside the first
    /// query, never before it: the cache is shown at once, and a change found publishes, so the query runs again.
    private func follow() {
        let sessions = sources.compactMap { source -> CatalogSession? in if case let .database(_, session, _) = source { session } else { nil } }
        guard !sessions.isEmpty else { return }
        following = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for session in sessions {
                    // Subscribed before the probe starts: its republish is never missed.
                    let updates = await session.publications(), initial = await session.state(), loads = session.loadProgress()
                    group.addTask { _ = await session.probeChanges() }
                    // One main-actor hop per stage and per 1,000 rows; the prefetch count is the DbLib tab's.
                    group.addTask { [weak self] in
                        for await event in loads where event.stage != .tables { await self?.loading(event) }
                    }
                    group.addTask { [weak self] in
                        var shown = (initial.summary.snapshot, initial.tableRevisions)
                        for await state in updates where state.summary.snapshot != shown.0 || state.tableRevisions != shown.1 {
                            shown = (state.summary.snapshot, state.tableRevisions)
                            await self?.catalogChanged()
                        }
                    }
                }
            }
        }
    }
    private func loading(_ event: CatalogLoadProgress) {
        if !closed, busy, result == nil { tableLoad = event }
    }
    private func catalogChanged() {
        guard !closed, loaded, !refreshingLive else { return }
        refresh(categories: true, keepingTable: true)
    }
    /// Reloads the shown table's live DbLib, then runs the same query again: text, table, filters and a surviving selection stay.
    public func refreshLive() {
        guard !closed, loaded, !refreshingLive, let category,
              case let .database(url, session, _)? = sources.first(where: { $0.url == category.source }) else { return }
        refreshingLive = true
        liveRefresh = Task { [weak self] in
            var thrown: String?
            do { try await session.refresh() } catch is CancellationError {} catch { thrown = String(describing: error) }
            let status = await session.connectionStatus
            guard let self, !closed else { return }
            if let status { liveStatuses[url] = status }
            liveIssue = thrown.map { status?.failure ?? $0 }
            refreshingLive = false
            refresh(categories: true, keepingTable: true)
        }
    }
    /// Table counts follow the free text; the query covers the selected table only.
    /// `keepingTable`: a live Refresh keeps the shown table (and its filters) even when it no longer matches; one that vanished still gives way.
    private func refresh(categories withCategories: Bool = false, debounce: Bool = false, keepingTable: Bool = false) {
        guard !closed, loaded else { return }
        work?.cancel(); generation += 1
        countsPending = countsPending || withCategories
        let withCategories = countsPending, run = generation, text = query, sources = sources, chips = chips, inProject = onlyInProject ? projectKeys : nil
        busy = true
        work = Task { [weak self] in
            do {
                // Every query runs in memory (the session's table snapshots): a short pause keeps fast typing to one query; a
                // superseded one is cancelled and stops inside its row loops.
                if debounce { try await Task.sleep(for: .milliseconds(80)) }
                guard let self else { return }
                if withCategories {
                    var found: [PartCategory] = [], failures: [String] = [], searched: [String] = []
                    for source in sources {
                        do { found += try await PartCatalog.categories(text: text, in: [source]); searched.append(source.url.lastPathComponent) }
                        catch is CancellationError { throw CancellationError() }
                        catch { failures.append("\(source.url.lastPathComponent): \(error)") }
                    }
                    try Task.checkCancellation()
                    guard !closed, run == generation else { return }
                    categories = found; sourceNames = searched; countsPending = false
                    searchError = failures.isEmpty ? nil : failures.joined(separator: "\n")
                    // A table without matches gives way to the first one with some; the remembered one stays otherwise.
                    let current = found.first { $0.id == category }
                    if !(keepingTable && current != nil), current?.matching ?? 0 == 0, let first = found.first(where: { $0.matching > 0 }) ?? (current == nil ? found.first : nil) {
                        category = first.id; view = .load(first.id, store: settings); expanded = []
                        return refresh()
                    }
                }
                guard let category else { result = nil; items = []; selection = nil; busy = false; return }
                let filters = Dictionary(grouping: chips, by: \.column).mapValues { $0.map(\.filter) }
                var request = PartQuery(category: category, text: text, filters: filters, grouping: view.grouping, sort: view.sort,
                                        onlyInProject: inProject)
                let result: PartQueryResult
                do { result = try await PartCatalog.query(request, in: sources) }
                catch is CancellationError { throw CancellationError() }
                catch let failure {
                    // The table's columns changed since its view was remembered: show it plain.
                    // ponytail: one bad column drops every saved chip, grouping and sort, not just the vanished one.
                    guard !view.grouping.isEmpty || view.sort != nil || !view.chips.isEmpty else { throw failure }
                    request.grouping = []; request.sort = nil; request.filters = [:]
                    result = try await PartCatalog.query(request, in: sources)
                    guard !closed, run == generation else { return }
                    view.grouping = []; view.sort = nil; view.chips = []; saveView()
                }
                // The result's table snapshot (in memory now; nil for a library): a new serial builds the display table again.
                let snapshot = try? await PartCatalog.tableSnapshot(request.category, in: sources)
                try Task.checkCancellation()
                guard !closed, run == generation else { return }
                updateDisplayTable(snapshot, result.columns)
                apply(result, request)
            } catch is CancellationError {} catch {
                guard let self, !closed, run == generation else { return }
                self.error = String(describing: error); result = nil; items = []; busy = false; resetFacets(nil)
                selecting?.cancel(); selecting = nil; selectedGeneration += 1; choice = nil
            }
        }
    }
    /// A result arrived from `snapshot` (nil: a library, no table): the display table is kept for the same serial and columns, else
    /// built again off the main actor (the old one goes at once: it may show cells a write changed).
    private func updateDisplayTable(_ snapshot: CatalogTableSnapshot?, _ source: [PartColumn]) {
        guard let snapshot else { displayKey = nil; if displayTable != nil { displayTable = nil }; return }
        let columns = PartDisplayColumn.fold(source)
        if let displayKey, displayKey.serial == snapshot.serial, displayKey.columns == columns { return }
        displayKey = (snapshot.serial, columns); displayTableBuilds += 1
        if displayTable != nil { displayTable = nil }
        let names = Dictionary(snapshot.columns.enumerated().map { ($1, $0) }) { first, _ in first }
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                CatalogDisplayTable(snapshot, columns: columns.filter { $0.kind != .key }.map { $0.displayColumn(names: names) })
            }.value
            guard let self, !closed, let key = displayKey, key.serial == built.serial, key.columns == columns else { return }
            displayTable = built
        }
    }
    /// What a Place Part cell shows: from the display table, else computed (a library, before the table is built, a newer row).
    public func displayCell(_ row: PartQueryRow, _ column: PartDisplayColumn) -> CatalogDisplayCell {
        row.record.flatMap { displayTable?.cell($0, column.id) } ?? column.displayCell { row.cells[$0] ?? .null }
    }
    private func apply(_ result: PartQueryResult, _ request: PartQuery) {
        self.result = result; error = nil; resetFacets(request)
        var groups: Set<[CatalogCell]> = []
        func paths(_ group: PartQueryGroup) { for child in group.groups { groups.insert(child.path.map(CatalogCell.text)); paths(child) } }
        paths(result.tree)
        expanded.formIntersection(groups)
        func chain(to id: String?, in group: PartQueryGroup) -> [[String]]? {
            if group.rows.contains(where: { $0.id == id }) { return [] }
            for child in group.groups { if let found = chain(to: id, in: child) { return [child.path] + found } }
            return nil
        }
        // The selected row's groups open; a folding that shows nothing opens the first group of each level.
        if let open = chain(to: selection, in: result.tree) { expanded.formUnion(open.map { $0.map(CatalogCell.text) }) }
        else if expanded.isEmpty {
            var group = result.tree
            while let first = group.groups.first { expanded.insert(first.path.map(CatalogCell.text)); group = first }
        }
        rebuild()
        busy = false
        // The refreshed row is prepared again: its key may have become duplicate or its row changed since (another window).
        if let row = selectedRow { if cursor == nil { cursor = row.id }; preview(keepingDrawing: true) }
        else if let first = items.first(where: { if case .row = $0 { true } else { false } }) { focus(first) }
        else { selection = nil; cursor = items.first?.id }
    }

    // MARK: Detail

    /// `keepingDrawing`: the same row again, its previews stay until the new ones are ready; Place waits for the new choice.
    private func preview(keepingDrawing: Bool = false) {
        selecting?.cancel(); selecting = nil; selectedGeneration += 1; let run = selectedGeneration, part = part
        choice = nil; error = nil
        let row = selectedRow
        if !keepingDrawing || row?.refusal != nil { scene = nil; symbolEntry = nil; footprintPreview.cancel(); footprints = []; parameters = []; datasheet = nil; designator = nil }
        guard !closed, let row, let category, row.refusal == nil else { return }
        let sources = sources
        selecting = Task { [weak self] in
            do {
                let choice = try await PartCatalog.prepare(row, category: category, in: sources, part: part)
                let theme = DisplaySettings.theme
                let prepared = try await Task.detached { () -> (SemanticScene, [String], [SchematicParameter], String?) in
                    guard case let .insert(fragment, fonts) = try choice.edit(at: .init()) else { throw CatalogError.invalid("Missing symbol preview") }
                    let objects = SchematicObjects(fragment)
                    let part = objects.components.first
                    // Framed on the drawn symbol, text included (designator and comment often stand beside the body), as every catalog preview.
                    return (CatalogPreviewViewer.framed(SchematicSceneBuilder.build(fragment, fonts: fonts, theme: theme), symbol: true, paper: theme.paper),
                            part?.implementations.filter { $0.modelType.uppercased() == "PCBLIB" }.map(\.modelName) ?? [], part?.parameters ?? [], part?.designator)
                }.value
                try Task.checkCancellation()
                guard let self, !closed, run == selectedGeneration else { return }
                partCount = max(1, (choice.item.schematic?.drawingOrder.first.flatMap { choice.item.schematic?.nodes[$0]?.properties["PARTCOUNT"] }.flatMap(Int.init) ?? 2) - 1)
                self.choice = choice; scene = prepared.0; revision += 1; footprints = prepared.1; parameters = prepared.2; designator = prepared.3
                let root = choice.item.schematic.flatMap { sheet in sheet.drawingOrder.first.flatMap { sheet.nodes[$0] } }
                let fields = parameters.map { ($0.name, $0.value) }
                    + (choice.database?.mapped.map { ($0.parameter.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), $0.value.display) } ?? [])
                    + (root?.properties.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } ?? [])
                let links = fields.compactMap { ObjectInfo.link(name: $0.0, value: $0.1) }
                datasheet = (links.first(where: { $0.isPDF }) ?? links.first)?.url
                controls.fitAll = true
                let entries = await Self.entries(choice, sources: sources, category: category)
                guard run == selectedGeneration, !closed else { return }
                symbolEntry = entries.symbol
                if let footprint = entries.footprint { footprintPreview.load(footprint.entry, resolver: footprint.resolver) } else { footprintPreview.cancel() }
            } catch is CancellationError {} catch {
                guard let self, !closed, run == selectedGeneration else { return }
                self.error = String(describing: error)
            }
        }
    }
    /// A database row's symbol and first footprint association in their libraries (the catalog resolver's first candidate); nil otherwise.
    private static func entries(_ choice: PlacingPart, sources: [PartCatalogSource], category: PartCategoryID) async
        -> (symbol: CatalogLibraryEntry?, footprint: (entry: CatalogLibraryEntry, resolver: CatalogReferenceResolver)?) {
        guard let database = choice.database, case let .database(_, _, resolver?)? = sources.first(where: { $0.url == category.source }) else { return (nil, nil) }
        func entry(_ kind: CatalogLibraryReference.Kind) async -> CatalogLibraryEntry? {
            guard let reference = database.references.first(where: { $0.kind == kind }) else { return nil }
            return try? await resolver.resolve(reference).candidates.first
        }
        return (await entry(.symbol), await entry(.footprint).map { ($0, resolver) })
    }
    public func preparedSelection(_ id: String) async -> Bool {
        guard !closed, !busy else { return false }
        selection = id; cursor = id
        await selecting?.value
        return !closed && !busy && selection == id && choice != nil
    }
    public func close() async {
        if let closing { await closing.value; return }
        closed = true; generation += 1; selectedGeneration += 1; work?.cancel(); selecting?.cancel(); following?.cancel()
        closing = Task {
            await loading?.value; await liveRefresh?.value; await work?.value; await selecting?.value; await footprintPreview.close(); await release()
        }
        await closing?.value
    }
    private func release() async {
        let released = await store.releaseCatalog(owner)
        await store.releaseLibraryOwner(owner)
        if released { scopes.release(owner) }
        else { let scopes = scopes, owner = owner; await store.abandonCatalog(owner) { scopes.release(owner) } }
    }
}
