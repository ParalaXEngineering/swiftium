import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// Sync with Suppliers (plan L7, owner scope (b) 2026-11-03; every bound field since 2026-11-08): proposes every field but the MPN with a column
/// (`SupplierFieldColumns`, the library's overrides first) for the selected record, or for the loaded page's records with an MPN (at most 200), from the providers with a stored credential. Requests run one at a time.
/// Per record its supplier set (`ComponentSuppliers.set`: its links, then the credentialed providers in `order`) is fetched
/// (`ComponentSuppliers.fetch`, a link by its part number first): Q8, the first hit wins unless `checkingValues` asks every supplier, the cells then
/// resolving over the hits in set order. The user ticks the proposals to apply; `ComponentBatch.apply` commits them as one transaction over the records' current cells (D3).
@MainActor @Observable public final class SupplierSync: Identifiable {
    public struct FieldChange: Equatable {
        /// The supplier field; nil for a mapped parameter, whose name is in `title`.
        public let field: SupplierField?
        public let title: String
        public let column: String
        /// The record's value (nil when NULL) and the proposed one (never empty).
        public let current: String?, proposed: String
    }
    /// One writable column of one record against the part: what it holds, what the part says and how they compare.
    public struct Cell: Equatable {
        /// The override key: `SupplierField.rawValue` or `SupplierField.parameterKey(name)`.
        public let key, title, column: String
        let index: Int
        /// The record's value (nil when NULL) and the part's (nil: the part has no value).
        public let current: String?, proposed: String?
        /// The index in the proposal's `parts` the proposed value came from; nil without a value.
        public let source: Int?
        /// Q9: the suppliers that have a value disagree (`ComponentSuppliers.differ`); false for a supplier's own field.
        public let disagrees: Bool
        /// Nil when `proposed` is nil; `.kept` for a lifecycle field whose Lifecycle is not written; `.unconvertible` (naming plan 3.2) for a Swiftium
        /// quantity column that cannot take the part's value, `proposed` then being the supplier's text, never written; `.notMapped` is unused here.
        public let state: SupplierEnrichment.State?
        /// Why an `unconvertible` cell cannot be written; nil otherwise.
        public let reason: String?
        /// A condition was dropped (Q5): the cell starts unchosen.
        let partial: Bool
        /// New or different: the cell can be written.
        public var isOpen: Bool { state == .new || state == .different }
    }
    /// How the part was found.
    public enum Match { case exact, footprint, picked, none }
    public struct Proposal: Identifiable, Equatable {
        public enum Status: Equatable { case change, unchanged, unknown, notFound, failed(String), choose }
        public let id: Int
        /// The record the edit targets, by key.
        public let record: CatalogRecordKey?
        public let key, mpn: String
        /// The real changes only (a supplier value equal to the record's, or empty, proposes nothing), in `SupplierField` order: the open cells with their default rules.
        public let changes: [FieldChange]
        public let provider: SupplierProvider?
        /// `.choose`: no part yet, `candidates` to pick from.
        public let status: Status
        /// Ticked proposals are applied; only a `.change` can be ticked (default on).
        public internal(set) var ticked: Bool
        public func change(_ field: SupplierField) -> FieldChange? { changes.first { $0.field == field } }
        /// Every writable column of the run against `part`, `SupplierField` order then parameters by name; empty without a part.
        public let fields: [Cell]
        /// The parts the cells resolve over, in the record's supplier order (`ComponentSuppliers.set`): one, or each hit while checking values; empty without a part.
        public let parts: [SupplierPart]
        /// The first part: the one shown and the provider of the row.
        public var part: SupplierPart? { parts.first }
        public let candidates: [SupplierPart]
        /// What the part has that no column takes (display only): non-empty fields in `SupplierField` order, then parameters by name.
        public var unmapped: [(title: String, value: String, isDatasheet: Bool)] {
            guard let part else { return [] }
            let mapped = Set(fields.map(\.key)), names = Set(fields.compactMap { SupplierField.parameterName($0.key) })
            // Lifecycle Checked is the run's date stamp, not supplier data; the photo URL is no value to read.
            let own = SupplierField.allCases.filter { $0 != .lifecycleChecked && $0 != .photo && !mapped.contains($0.rawValue) }
                .compactMap { f in f.value(in: part, day: "").map { (title: f.title, value: $0, isDatasheet: f == .datasheet) } }
            return own + part.parameters.filter { !names.contains($0.key) && !$0.value.isEmpty }
                .sorted { $0.key < $1.key }.map { (title: $0.key, value: $0.value, isDatasheet: false) }
        }
        public let match: Match
        /// The record's footprint names.
        public let footprints: [String]
        /// The record's cells before the proposal (`CatalogEdit.edit` replaces the whole row).
        let base: [CatalogCell]
    }
    public struct Column: Identifiable, Equatable {
        /// The override key.
        public let id: String
        public let title, column: String
        /// False for Lifecycle Checked and Supplier, which follow Lifecycle and the supplier part number.
        public let tickable: Bool
        /// A suggestion of the name rule (`SupplierFieldColumns.proposed`): cells default off; Apply saves the mapping only when a cell is accepted.
        public let suggested: Bool
    }
    public enum ColumnTick { case on, off, mixed, none }
    public enum Filter: CaseIterable { case all, toCheck, notFound, different }
    private struct CellKey: Hashable { let id: Int; let key: String }
    nonisolated public static let maxRecords = 200
    /// ponytail: Mouser allows 30 requests a minute and a table of unknown MPNs must not cost 4 requests per row; raise it if owners hit it.
    nonisolated public static let maxCandidateSearches = 40
    nonisolated public static let candidateLimit = "Candidate search stopped after \(maxCandidateSearches) rows; the remaining rows without an exact match are listed as not found."
    nonisolated static func sameColumn(_ columns: [String]) -> String {
        "A supplier field shares its column with another (\(columns.joined(separator: ", "))): map them to different columns. Those fields are skipped."
    }
    nonisolated public static let noWritableFields = "No supplier field can be written: this table has no usable Manufacturer, Description, Datasheet or Lifecycle column. Use Map Fields to choose separate columns."
    nonisolated public static let noTargets = "No record with a Manufacturer Part Number to check."
    nonisolated public static let rateLimited = "Stopped: a supplier answered HTTP 429 (too many requests). The proposals so far are kept; sync again later for the rest."
    nonisolated public static let conflict = "The catalog changed since this sync started; nothing was applied. Sync again."

    public let id = UUID()
    /// The snapshot the targets were read from; Apply refuses when the catalog moved on.
    public let base: CatalogSnapshot
    public var total: Int { targets.count }
    public private(set) var proposals: [Proposal] = []
    public private(set) var isRunning = false
    /// Fields skipped for sharing a column (`sameColumn`); the run still proposes the others.
    public private(set) var notice: String?
    /// Text-free: a fixed hint or `<Provider>: <SupplierError>`; never supplier text or credentials.
    public internal(set) var message: String?
    @ObservationIgnored private let rows: [CatalogInspection]
    @ObservationIgnored private var targets: [(row: CatalogInspection, mpn: String)] = []
    /// The library's mapping the columns follow (`remap`), plus "" for the suggestions refused here (`reject`).
    @ObservationIgnored private var overrides: [String: String]
    /// The writable cell index per bound or suggested field.
    @ObservationIgnored private var columns: [SupplierField: Int] = [:]
    /// The writable cell index per mapped or suggested parameter key (name with transform).
    @ObservationIgnored private var parameterColumns: [String: Int] = [:]
    /// The keys whose column is a suggestion of the name rule.
    @ObservationIgnored private var suggestedKeys: Set<String> = []
    /// Suggested keys refused in the matrix (`reject`): Apply saves them as Don't map, and Map Fields opens with them refused (`CatalogViewModel.supplierFieldStep`).
    @ObservationIgnored public private(set) var rejected: Set<String> = []
    /// Parameter names of the parts found so far with their first value (the unit check's sample); the parameter suggestions follow them.
    @ObservationIgnored private var seenParameters: [String: [String]] = [:]
    /// The parts found per parameter name: a tie between names for one column goes to the name more parts carry (DF-712).
    @ObservationIgnored private var partCounts: [String: Int] = [:]
    /// The suggestions of the last `resolve` (key to column name), offered again as lowest-priority `extra` so a later part cannot drop one by a tie (DF-1215);
    /// `proposed` still drops it when its saved key, its column or the unit check no longer allows it.
    @ObservationIgnored private var heldSuggestions: [String: String] = [:]
    /// Q6: the table's supplier order, read when a run starts (`restart(order:)` runs again): the credentialed providers follow it, and so does each record's set.
    public private(set) var order: [SupplierProvider]
    /// The library's effective naming convention and notation (naming plan 3), fixed for the run.
    @ObservationIgnored private let convention: NamingConvention
    @ObservationIgnored private let style: QuantityStyle
    /// Q11: the on-device model (nil: the name rule alone), asked once per supplier: its answers by provider (merged by `modelProposals`, validated on every rebuild,
    /// `columns(_:_:parameters:extra:)`) and the asks in flight.
    @ObservationIgnored private let suggester: SupplierSuggester?
    @ObservationIgnored private var modelAnswers: [SupplierProvider: [String: String]?] = [:]
    @ObservationIgnored private var modelTasks: [SupplierProvider: Task<Void, Never>] = [:]
    /// True while the on-device model is asked (`supplier-model-suggesting`).
    public private(set) var isSuggesting = false
    /// The model was asked and did not run for any supplier (every answer nil: unavailable, toggle off, refusal); read after `isSuggesting` drops.
    public var modelSilent: Bool { !isSuggesting && !modelAnswers.isEmpty && modelAnswers.values.allSatisfy { $0 == nil } }
    /// Whether a model is installed (the band says "rules only" without one).
    /// Bumped by every `cancel()` (Stop, restarts): a caller that awaited `completion()` sees whether the run was cancelled meanwhile.
    public private(set) var cancellations = 0
    @ObservationIgnored private let store: any SupplierCredentialStore
    @ObservationIgnored private let makeClient: @Sendable (SupplierCredential) -> any SupplierClient
    @ObservationIgnored private let today: Date
    @ObservationIgnored private let day: String
    @ObservationIgnored private var initialMessage: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// The run's clients (filtered by `provider`), kept for `searchOther`.
    @ObservationIgnored private var clients: [any SupplierClient] = []
    /// The writable columns in `fields` order.
    public private(set) var matrixColumns: [Column] = []
    /// The providers with a credential, set when the run starts; `provider` limits the run to one (nil = all, in `SupplierProvider` order).
    public private(set) var providers: [SupplierProvider] = []
    public private(set) var provider: SupplierProvider?
    /// Check values (Q8): every supplier of each record is asked (`ComponentSuppliers.Mode.all`) instead of stopping at the first hit. Read when a run starts.
    public var checkingValues: Bool
    /// The target index of the row `searchOther` is asking about.
    public private(set) var searching: Int?
    /// The user's choices: per column key, and per (proposal, column key) over it. No entry = the default.
    private var columnChoices: [String: Bool] = [:]
    // ponytail: every visible row observes the whole dictionary, so a click re-evaluates the visible rows (LazyVStack, ~30 rows, plain Text, <= 200 records); row-scoped observable state if that ever shows.
    private var cellChoices: [CellKey: Bool] = [:]

    /// `rows` are the run's targets (`targets(_:selection:)`) read from `base`; `overrides` the library's mapping (`SupplierFieldColumns`); `suggest` the on-device
    /// model (Q11), asked once per supplier from that supplier's first part found. Mouser pacing lives in `MouserClient` (`RequestPacer.shared`).
    public init(rows: [CatalogInspection], base: CatalogSnapshot, overrides: [String: String] = [:], today: Date = Date(),
                store: any SupplierCredentialStore = KeychainSupplierCredentialStore(),
                makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) }, suggest: SupplierSuggester? = nil,
                convention: NamingConvention = .none, style: QuantityStyle = .init(), checkingValues: Bool = false, order: [SupplierProvider] = SupplierProvider.allCases) {
        self.order = order; self.rows = rows; self.overrides = overrides; suggester = suggest; self.convention = convention; self.style = style; self.checkingValues = checkingValues
        self.base = base; self.today = today; self.store = store; self.makeClient = makeClient
        day = CatalogDraft.checkedDay(today)
        resolve()
    }

    /// The targets (while no run holds them), the columns, the matrix and the start message from `overrides`, the parameter names seen so far and the model's answer.
    private func resolve() {
        let overrides = overrides
        if proposals.isEmpty, !isRunning { targets = Array(rows.lazy.compactMap { row in Self.mpn(row, overrides).map { (row, $0) } }.prefix(Self.maxRecords)) }
        let resolved = targets.first.map { Self.columns($0.row, overrides, parameters: seenParameters.keys.sorted(), samples: seenParameters.compactMapValues(\.first), moreSamples: seenParameters, counts: partCounts, extra: heldSuggestions.merging(modelProposals) { _, model in model }, convention: convention) }
        columns = resolved?.writable ?? [:]; parameterColumns = resolved?.parameters ?? [:]; suggestedKeys = resolved?.suggested ?? []
        let names = targets.first?.row.columns.map(\.name) ?? []
        heldSuggestions = Dictionary(uniqueKeysWithValues: suggestedKeys.compactMap { key in
            (SupplierField(rawValue: key).flatMap { columns[$0] } ?? parameterColumns[key]).map { (key, names[$0]) } })
        notice = resolved?.shared.isEmpty == false ? Self.sameColumn(resolved?.shared ?? []) : nil
        matrixColumns = SupplierField.allCases.compactMap { field in
            columns[field].map { Column(id: field.rawValue, title: field.title, column: names[$0], tickable: field.tickable, suggested: suggestedKeys.contains(field.rawValue)) }
        } + parameterColumns.sorted { SupplierField.keyOrder($0.key, $1.key) }.map {
            Column(id: $0.key, title: SupplierField.title($0.key), column: names[$0.value], tickable: true, suggested: suggestedKeys.contains($0.key))
        }
        // Lifecycle Checked and Supplier are only written with their leader, so alone they are not writable fields.
        let first = targets.isEmpty ? Self.noTargets : columns.keys.contains(where: \.tickable) || !parameterColumns.isEmpty ? nil : Self.noWritableFields
        if message == initialMessage { message = first }
        initialMessage = first
    }
    /// Map Fields saved: the columns, the matrix and the proposals follow the new mapping from the parts already fetched, and the rows still to come use it
    /// too. No request is sent; candidates, picks and the choices of the columns that remain stay. A run that never started (no target, nothing writable) reads
    /// its targets again, so `start()` can begin it. An ask of the model in flight is cancelled and made again from the parts held; an answer held is validated again.
    public func remap(overrides: [String: String]) {
        rejected = rejected.filter { overrides[$0] == nil }
        self.overrides = overrides
        for key in rejected { self.overrides[key] = "" }
        cancelModel()
        rebuild()
        askModels(proposals.flatMap(\.parts))
    }
    /// Suggest mapping: asks every supplier again from the parts held; the answers held stay until the new ones replace them.
    public func suggestAgain() {
        cancelModel()
        askModels(proposals.flatMap(\.parts), again: true)
    }
    /// The band's Accept all: every suggested column is chosen for all its open cells. Saved with the mapping only by Apply (`mappingChanges`).
    public func acceptAllSuggestions() {
        for column in matrixColumns where column.suggested { setColumn(column.id, true) }
    }
    /// The models' proposals merged: the earlier provider in `order` wins per name.
    private var modelProposals: [String: String] {
        let ranking = order + SupplierProvider.allCases
        var merged: [String: String] = [:]
        for provider in modelAnswers.keys.sorted(by: { ranking.firstIndex(of: $0)! < ranking.firstIndex(of: $1)! }) {
            merged.merge((modelAnswers[provider] ?? nil) ?? [:]) { first, _ in first }
        }
        return Dictionary(merged.map { (SupplierField.key(named: $0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
    }
    /// The values each part has for the cell (`SupplierEnrichment.resolved`, nil where a part has none): Check values' support for a cell the suppliers disagree on.
    func partValues(_ cell: Cell, in proposal: Proposal) -> [String?] {
        SupplierEnrichment.resolved(cell.key, cell.column, in: proposal.parts, day: day, convention: convention, style: style)?.values ?? []
    }
    /// Returns when the run in flight (if any) has ended; a cancelled or restarted run ends it too.
    public func completion() async { await task?.value }
    /// Refuses a suggested column: it leaves the matrix and Apply saves Don't map for its key, so it is never suggested again.
    public func reject(_ key: String) {
        guard suggestedKeys.contains(key) else { return }
        rejected.insert(key); overrides[key] = ""
        rebuild()
    }
    /// What Apply saves to the library's mapping (3.3): a suggested column with an accepted cell is confirmed (key to column), a refused one is Don't map ("").
    /// Nothing for a suggestion never ticked (D4).
    public var mappingChanges: [String: String?] {
        var changes: [String: String?] = [:]
        for key in rejected { changes[key] = .some("") }
        for column in matrixColumns where column.suggested && proposals.contains(where: { proposal in proposal.fields.contains { $0.key == column.id && accepted($0, in: proposal) } }) {
            changes[column.id] = column.column
        }
        return changes
    }
    /// Parameter names of the found parts feed the suggestions: new names rebuild the matrix (pure, from the parts held). Each supplier's first part also asks the model.
    func learn(_ parts: [SupplierPart]) {
        guard !parts.isEmpty else { return }
        var changed = false
        for part in parts { for name in part.parameters.keys { partCounts[name, default: 0] += 1 }; for (name, value) in part.parameters where !value.isEmpty && !(seenParameters[name]?.contains(value) ?? false) { seenParameters[name, default: []].append(value); changed = true } }
        if changed { rebuild() }
        askModels(parts)
    }
    /// Q11: asks the on-device model once per supplier (`SupplierSuggester`): the supplier's first part's fields and parameters with one value each and the writable
    /// columns, nothing else; each answer is kept by provider and validated like the name rule's on every rebuild. Cancelled by Stop, by closing the sheet and by a remap.
    private func askModels(_ parts: [SupplierPart], again: Bool = false) {
        for part in parts { askModel(part, among: parts, again: again) }
    }
    /// One ask per provider (its first part); the parameter names of the provider's other parts in `parts` are sent too, so a mixed table's names are seen.
    private func askModel(_ part: SupplierPart, among parts: [SupplierPart], again: Bool) {
        let provider = part.provider
        guard let suggester, modelTasks[provider] == nil, again || !modelAnswers.keys.contains(provider), let row = targets.first?.row else { return }
        var fields = SupplierField.suggestionFields(part)
        for other in parts where other.provider == provider {
            for (name, value) in other.parameters.sorted(by: { $0.key < $1.key }) where !value.isEmpty && !fields.contains(where: { $0.name == name }) { fields.append((name, value)) }
        }
        let columns = Self.resolution(row, overrides, convention).targets
        isSuggesting = true
        modelTasks[provider] = Task { [weak self] in
            let answer = await suggester(fields, columns)
            guard let self, !Task.isCancelled else { return }
            modelAnswers.updateValue(answer, forKey: provider)
            modelTasks[provider] = nil; isSuggesting = !modelTasks.isEmpty
            rebuild()
        }
    }
    private func cancelModel() { modelTasks.values.forEach { $0.cancel() }; modelTasks = [:]; isSuggesting = false }
    private func rebuild() {
        resolve()
        for index in proposals.indices {
            let old = proposals[index], target = targets[old.id]
            let failure: String? = if case let .failed(text) = old.status { text } else { nil }
            var next = Self.proposal(old.id, target.row, target.mpn, old.parts, failure, columns, day, parameterColumns, candidates: old.candidates, match: old.match, convention: convention, style: style)
            if old.status == .change, next.status == .change { next.ticked = old.ticked }
            proposals[index] = next
        }
        let keys = Set(matrixColumns.map(\.id))
        columnChoices = columnChoices.filter { keys.contains($0.key) }
        cellChoices = cellChoices.filter { keys.contains($0.key.key) }
    }

    /// The selected records when there are any, else every loaded row; rows without an MPN are skipped at init.
    public nonisolated static func targets(_ rows: [CatalogInspection], selection: Set<CatalogRecordKey>) -> [CatalogInspection] {
        selection.isEmpty ? rows : rows.filter { selection.contains($0.record.key) }
    }
    nonisolated static func mpn(_ row: CatalogInspection, _ overrides: [String: String] = [:]) -> String? {
        let index = resolution(row, overrides).readColumn(.manufacturerPartNumber).flatMap { column in row.columns.firstIndex { $0.name == column } }
        let value = index.flatMap { row.record.cells[$0].text }?.trimmingCharacters(in: .whitespaces)
        return value?.isEmpty == false ? value : nil
    }
    /// The role bindings (explicit mapping first, then a same-name column: `CatalogRoles.bindings`, as `CatalogDraft.fill`) under the library's overrides.
    private nonisolated static func resolution(_ row: CatalogInspection, _ overrides: [String: String], _ convention: NamingConvention = .none) -> SupplierFieldColumns {
        let bound = Dictionary(CatalogRoles.bindings(row.mapped).compactMap { binding in SupplierField(role: binding.role).map { ($0, binding.column) } }, uniquingKeysWith: { first, _ in first })
        let mappings = row.mapped.map { CatalogDraftMapping(column: $0.column, parameter: $0.parameter, isKey: $0.isKey) }
        return SupplierFieldColumns(base: bound, overrides: overrides, targets: SupplierFieldColumns.targets(row.columns, mappings), labels: SupplierFieldColumns.labels(mappings), convention: convention)
    }
    /// The one column resolution. Fields sharing a column (`CatalogDraft.sharedColumns`, listed by column name) are not written; neither is a
    /// column with a key mapping or an int column. Value is not a supplier field, so it is never written. The MPN is the lookup key, never written.
    /// `parameters` (the names of the parts found, `samples` their values) and `extra` (the model's proposals by key) feed the suggestions (`SupplierFieldColumns.proposed`), listed in `suggested` by key.
    nonisolated static func columns(_ row: CatalogInspection, _ overrides: [String: String] = [:], parameters: [String] = [], samples: [String: String] = [:], moreSamples: [String: [String]] = [:], counts: [String: Int] = [:], extra: [String: String] = [:],
                                    convention: NamingConvention = .none) -> (writable: [SupplierField: Int], parameters: [String: Int], shared: [String], suggested: Set<String>) {
        let resolution = resolution(row, overrides, convention), resolved = resolution.resolved, mapped = resolution.parameterColumns
        let shared = CatalogDraft.sharedColumns(SupplierFieldStep.keyed(resolved, mapped))
        func index(_ column: String) -> Int? {
            guard !shared.contains(column), !row.mapped.contains(where: { $0.column == column && $0.isKey }),
                  let index = row.columns.firstIndex(where: { $0.name == column }), row.columns[index].type != "int" else { return nil }
            return index
        }
        var writable: [SupplierField: Int] = [:], parameterColumns: [String: Int] = [:], suggested: Set<String> = []
        for (field, column) in resolved where field != .manufacturerPartNumber { writable[field] = index(column) }
        for (key, column) in mapped { parameterColumns[key] = index(column) }
        for (key, column) in resolution.proposed(parameters: parameters, samples: samples, moreSamples: moreSamples, counts: counts, extra: extra) {
            guard let index = index(column) else { continue }
            if let field = SupplierField(rawValue: key) { guard field != .manufacturerPartNumber else { continue }; writable[field] = index } else { parameterColumns[key] = index }
            suggested.insert(key)
        }
        return (writable, parameterColumns, shared.sorted(), suggested)
    }

    // MARK: Accepting

    /// The choice of a cell as the matrix shows it, whatever the row's tick: false for a cell that is not open. Default: new on, different off,
    /// except Lifecycle (on: the point of the sync) and a suggested column (off: the user confirms it). Lifecycle Checked has no choice of its own: on when
    /// Lifecycle is accepted or already the part's (`SupplierEnrichment`'s rule); Supplier follows the supplier part number the same way. A suggested
    /// follower is confirmed by its leader's tick alone: a leader merely equal to the part's ticks nothing, so nothing is written or saved for it.
    public func chosen(_ cell: Cell, in proposal: Proposal) -> Bool {
        guard cell.isOpen else { return false }
        if let leader = SupplierField(rawValue: cell.key)?.leader {
            guard let led = proposal.fields.first(where: { $0.key == leader.rawValue }) else { return false }
            return chosen(led, in: proposal) || led.state == .same && !suggestedKeys.contains(cell.key)
        }
        return cellChoices[CellKey(id: proposal.id, key: cell.key)] ?? columnChoices[cell.key] ?? (!suggestedKeys.contains(cell.key) && !cell.partial && (cell.state == .new || cell.key == SupplierField.lifecycle.rawValue))
    }
    /// Whether `edits` writes the cell: its row is ticked, a `.change`, and the cell is chosen.
    public func accepted(_ cell: Cell, in proposal: Proposal) -> Bool {
        proposal.ticked && proposal.status == .change && chosen(cell, in: proposal)
    }
    /// Sets a whole column and forgets the cell choices in it; Lifecycle Checked follows Lifecycle. Rows that arrive later inherit it.
    public func setColumn(_ key: String, _ on: Bool) {
        guard matrixColumns.contains(where: { $0.id == key && $0.tickable }) else { return }
        columnChoices[key] = on
        cellChoices = cellChoices.filter { $0.key.key != key }
    }
    public func setCell(_ id: Int, _ key: String, _ on: Bool) {
        guard SupplierField(rawValue: key)?.tickable != false, let cell = proposals.first(where: { $0.id == id })?.fields.first(where: { $0.key == key }), cell.isOpen else { return }
        cellChoices[CellKey(id: id, key: key)] = on
    }
    /// The column's open cells of the `.change` rows, whatever the row ticks; `.none` without an open cell.
    public func columnTick(_ key: String) -> ColumnTick {
        var on = 0, off = 0
        for proposal in proposals where proposal.status == .change {
            for cell in proposal.fields where cell.key == key && cell.isOpen { if chosen(cell, in: proposal) { on += 1 } else { off += 1 } }
        }
        return on + off == 0 ? .none : off == 0 ? .on : on == 0 ? .off : .mixed
    }

    /// One `CatalogEdit.edit` per ticked change with an accepted cell: the record's cells with the accepted values written in.
    public var edits: [CatalogEdit] {
        proposals.compactMap { proposal in
            let cells = proposal.fields.filter { accepted($0, in: proposal) }
            guard !cells.isEmpty, let record = proposal.record else { return nil }
            var next = proposal.base
            for cell in cells { if let value = cell.proposed { next[cell.index] = .text(value) } }
            return .edit(key: record, prior: proposal.base, cells: next)
        }
    }
    /// The column index in `row` where `edits(over:)` writes the accepted cell: nil when it is not accepted, the column is gone, or the row's cell no longer holds
    /// the value the proposal was decided against (`cell.current`, NULL and "" alike): a direct edit made since wins.
    public func writeIndex(_ cell: Cell, in proposal: Proposal, over row: CatalogInspection) -> Int? {
        guard accepted(cell, in: proposal), let index = row.columns.firstIndex(where: { $0.name == cell.column }),
              (row.record.cells[index].text ?? "") == (cell.current ?? "") else { return nil }
        return index
    }
    /// `edits` over the records' current cells (6b commits other changes while proposals are open, so the run's `base` goes stale): the prior and the written
    /// cells are the row's in `rows`, each accepted cell at its column's index there (`writeIndex`); a record, a column or a cell changed since is skipped.
    public func edits(over rows: [CatalogInspection]) -> [CatalogEdit] {
        let byKey = Dictionary(rows.map { ($0.record.key, $0) }, uniquingKeysWith: { first, _ in first })
        return proposals.compactMap { proposal in
            guard let record = proposal.record, let row = byKey[record] else { return nil }
            var next = row.record.cells
            for cell in proposal.fields {
                if let value = cell.proposed, let index = writeIndex(cell, in: proposal, over: row) { next[index] = .text(value) }
            }
            return next == row.record.cells ? nil : .edit(key: record, prior: row.record.cells, cells: next)
        }
    }
    /// The accepted cells over all proposals: the cells `edits` changes.
    public var fieldsToWrite: Int { proposals.reduce(0) { total, proposal in total + proposal.fields.filter { accepted($0, in: proposal) }.count } }
    public func tick(_ id: Int, _ on: Bool) {
        guard let index = proposals.firstIndex(where: { $0.id == id }), proposals[index].status == .change else { return }
        proposals[index].ticked = on
    }

    public func rows(_ filter: Filter) -> [Proposal] {
        switch filter {
        case .all: proposals
        case .toCheck: proposals.filter { $0.status == .choose || $0.match == .footprint || $0.match == .picked }
        case .notFound: proposals.filter { if case .failed = $0.status { true } else { $0.status == .notFound } }
        case .different: proposals.filter { $0.fields.contains { $0.state == .different } }
        }
    }
    public func count(_ filter: Filter) -> Int { rows(filter).count }
    /// "22 found · 1 to decide · 1 not found · 96 fields to write", zero parts left out except the fields.
    public var summary: String {
        let found = proposals.filter { $0.part != nil }.count, decide = proposals.filter { $0.status == .choose }.count, missing = count(.notFound), fields = fieldsToWrite
        return [found > 0 ? "\(found) found" : nil, decide > 0 ? "\(decide) to decide" : nil, missing > 0 ? "\(missing) not found" : nil,
                "\(fields) field\(fields == 1 ? "" : "s") to write"].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Run

    /// Starts the run (once): reads the credentials off the main actor, then checks the targets one at a time.
    public func start() {
        guard !isRunning, proposals.isEmpty, message == nil else { return }
        generation += 1
        let id = generation, store = store, makeClient = makeClient, only = provider, mode: ComponentSuppliers.Mode = checkingValues ? .all : .firstHit, ranking = order
        func rank(_ provider: SupplierProvider?) -> Int { provider.flatMap { ranking.firstIndex(of: $0) } ?? ranking.count }
        isRunning = true
        task = Task { [weak self] in
            let all: [any SupplierClient]
            do { all = try await Task.detached { try store.all().map(makeClient) }.value } catch {
                self?.finish(id, SupplierLookup.text(error)); return
            }
            let clients = all.filter { only == nil || $0.provider == only }
            if let self, id == generation { providers = all.map(\.provider); self.clients = clients }
            guard !clients.isEmpty else { self?.finish(id, SupplierLookup.missingCredential); return }
            let credentialed = clients.map(\.provider).sorted { rank($0) < rank($1) }
            let client: @Sendable (SupplierProvider) -> (any SupplierClient)? = { provider in clients.first { $0.provider == provider } }
            var searches = 0, limited = false
            for (index, target) in (self?.targets ?? []).enumerated() {
                let budget = searches < Self.maxCandidateSearches
                // Q6: the links keep their cells, the run asks them in the table's order (a raw name last, ties in link order).
                let set = ComponentSuppliers.set(target.row.record, table: Self.table(target.row), labels: Self.labels(target.row), defaultOrder: credentialed)
                    .enumerated().sorted { (rank($0.element.provider), $0.offset) < (rank($1.element.provider), $1.offset) }.map(\.element)
                let (entries, end) = await ComponentSuppliers.fetch(set, mpn: target.mpn, footprints: Self.footprints(target.row), mode: mode, search: budget, client: client)
                guard let self, id == generation, !Task.isCancelled else { return }
                switch end {
                case .rateLimited: finish(id, Self.rateLimited); return
                case .cancelled: return
                case .finished:
                    let hits = entries.filter { $0.state == .foundByNumber || $0.state == .foundByMPN }.compactMap(\.part)
                    // The first supplier that answered the candidate search; its settled part (`SupplierCandidates.settled`) stands in for a hit.
                    let answered = hits.isEmpty ? entries.first { $0.state == .candidates } : nil
                    let failure = entries.lazy.compactMap { entry -> String? in if case let .failed(text) = entry.state { text } else { nil } }.first
                    // ponytail: a row whose every candidate search failed (not 429) is not counted against the budget; count searches in `fetch` if that matters.
                    if budget, mode == .all || hits.isEmpty, entries.contains(where: { $0.state == .notFound || $0.state == .candidates }) { searches += 1 }
                    if hits.isEmpty, !budget { limited = true }
                    let parts = hits.isEmpty ? answered?.part.map { [$0] } ?? [] : hits
                    proposals.append(Self.proposal(index, target.row, target.mpn, parts, failure, columns, day, parameterColumns,
                                                   candidates: answered?.candidates ?? [], match: answered?.part == nil ? .exact : .footprint, convention: convention, style: style))
                    learn(parts)
                }
            }
            self?.finish(id, limited ? Self.candidateLimit : nil)
        }
    }

    /// Stops the run (or a search, or the model's ask); its pending answer is dropped and the proposals so far stay reviewable.
    public func cancel() {
        cancellations += 1
        task?.cancel(); task = nil; generation += 1; searching = nil
        cancelModel()
        if isRunning { isRunning = false; message = "Cancelled after \(proposals.count) of \(total)." }
    }
    /// Runs again against one provider (nil = all): proposals and cell choices start over, column choices stay.
    public func restart(provider: SupplierProvider?) {
        cancel()
        proposals = []; cellChoices = [:]; message = initialMessage; self.provider = provider
        start()
    }

    /// Runs again with another table order: the suppliers are asked again, proposals and cell choices start over, column choices stay.
    /// ponytail: an order change asks the suppliers again; re-resolve from the held parts if owners mind.
    public func restart(order: [SupplierProvider]) {
        cancel()
        proposals = []; cellChoices = [:]; message = initialMessage; self.order = order
        start()
    }

    private func finish(_ id: Int, _ text: String?) {
        guard id == generation else { return }
        isRunning = false; message = text; task = nil
    }

    /// Picks one of the row's candidates (the part is written like an exact hit); the row's cell choices start over.
    public func choose(_ part: SupplierPart, for id: Int) {
        guard let index = proposals.firstIndex(where: { $0.id == id }), proposals[index].candidates.contains(part), targets.indices.contains(id) else { return }
        if searching == id { cancel() }   // the pending "Other reference" answer must not replace the pick (searching is only set while the run is not running)
        let target = targets[id]
        proposals[index] = Self.proposal(id, target.row, target.mpn, [part], nil, columns, day, parameterColumns, candidates: proposals[index].candidates, match: .picked,
                                         convention: convention, style: style)
        cellChoices = cellChoices.filter { $0.key.id != id }
        learn([part])
    }
    /// Searches `keyword` instead of the record's MPN ("Other reference"): the row becomes `.choose` with the answers, nothing is picked.
    /// Not while the run goes; the answer of a cancelled or superseded search is dropped.
    public func searchOther(_ keyword: String, for id: Int) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !isRunning, targets.indices.contains(id), proposals.contains(where: { $0.id == id }) else { return }
        task?.cancel(); generation += 1
        let run = generation, clients = clients
        message = nil; searching = id
        task = Task { [weak self] in
            let answer = await Self.lookup(keyword, clients)
            guard let self, run == generation, !Task.isCancelled else { return }
            searching = nil; task = nil
            switch answer {
            case .cancelled: break
            case .rateLimited: message = Self.rateLimited
            case let .found(parts, failure):
                guard !parts.isEmpty, let index = proposals.firstIndex(where: { $0.id == id }) else { message = failure ?? "No result for \(keyword)."; return }
                let target = targets[id]
                proposals[index] = Self.proposal(id, target.row, target.mpn, [], nil, columns, day, parameterColumns, candidates: parts, convention: convention, style: style)
                cellChoices = cellChoices.filter { $0.key.id != id }
            }
        }
    }

    enum Lookup { case found([SupplierPart], failure: String?), rateLimited, cancelled }
    /// "Other reference": a keyword search (at most 5 parts) per provider in order, stopping at the first non-empty answer; an error keeps the first failure and goes on.
    nonisolated static func lookup(_ keyword: String, _ clients: [any SupplierClient]) async -> Lookup {
        var failure: String?
        for client in clients {
            do {
                try Task.checkCancellation()
                let parts = try await client.search(keyword: keyword, limit: 5)
                if !parts.isEmpty { return .found(parts, failure: failure) }
            } catch SupplierError.http(status: 429) {
                return .rateLimited
            } catch is CancellationError {
                return .cancelled
            } catch {
                failure = failure ?? "\(client.provider.title): \(SupplierLookup.text(error))"
            }
        }
        return .found([], failure: failure)
    }

    /// The record's footprint names (kind footprint, non-empty item).
    nonisolated static func footprints(_ row: CatalogInspection) -> [String] {
        row.references.filter { $0.kind == .footprint }.compactMap(\.item).filter { !$0.isEmpty }
    }

    /// The record's table as its row reads it, and its DbLib labels (column to parameter name), for the supplier pairs.
    nonisolated static func table(_ row: CatalogInspection) -> CatalogTable { CatalogTable(schema: row.record.key.schema, name: row.record.key.table, columns: row.columns) }
    nonisolated static func labels(_ row: CatalogInspection) -> [String: String] { Dictionary(row.mapped.map { ($0.column, $0.parameter) }, uniquingKeysWith: { first, _ in first }) }

    /// Every writable column against the parts as a `Cell`, each value resolved over `parts` in order (`SupplierEnrichment.resolved`); the open ones are the
    /// changes (an empty supplier value never overwrites). A known lifecycle writes Lifecycle and stamps Lifecycle Checked with `day` (`CatalogDraft.fill`'s rule);
    /// Unknown is written (with the date) only over an empty Lifecycle, else both are `.kept`. Supplier and the supplier part number land in the record's pair
    /// slot (`SupplierPair.slot`) of the provider the number comes from; Supplier is `.kept` without a part number column. A set picture is `.kept` (`SupplierField.onlyIntoEmpty`).
    /// No change: `.unknown` when only a lifecycle was kept, else `.unchanged`. No part: `.choose` with candidates, else failed or not found.
    static func proposal(_ id: Int, _ row: CatalogInspection, _ mpn: String, _ parts: [SupplierPart], _ failure: String?,
                         _ columns: [SupplierField: Int], _ day: String, _ parameterColumns: [String: Int] = [:],
                         candidates: [SupplierPart] = [], match: Match = .exact, convention: NamingConvention = .none, style: QuantityStyle = .init()) -> Proposal {
        let cells = row.record.cells
        var columns = columns
        func index(_ name: String) -> Int? { row.columns.firstIndex { $0.name == name } }
        func resolved(_ key: String, _ column: String?) -> (source: Int, value: SupplierValue, values: [String?])? {
            SupplierEnrichment.resolved(key, column, in: parts, day: day, convention: convention, style: style)
        }
        /// The part a field's value comes from (the first without a value).
        func source(_ field: SupplierField) -> SupplierPart? { parts.isEmpty ? nil : parts[resolved(field.rawValue, nil)?.source ?? 0] }
        if let part = source(.supplierPartNumber), let pair = SupplierPair.slot(supplier: columns[.supplierName].map { row.columns[$0].name }, number: columns[.supplierPartNumber].map { row.columns[$0].name },
                                                                              in: row.columns.map(\.name), labels: labels(row),
                                                                              provider: part.provider, current: { index($0).flatMap { cells[$0].text } }) {
            columns[.supplierName] = index(pair.supplier); columns[.supplierPartNumber] = index(pair.number)
        }
        let known = source(.lifecycle).flatMap { part in columns[.lifecycle].map { CatalogDraft.writesLifecycle(part.lifecycle, over: cells[$0].text) } } ?? false
        var fields: [Cell] = []
        func add(_ key: String, _ title: String, _ index: Int, _ value: SupplierValue?, source: Int? = nil, values: [String?] = [], kept: Bool = false) {
            let current = cells[index].text, column = row.columns[index].name
            let state = value.map { value -> SupplierEnrichment.State in
                kept ? .kept : value.reason != nil ? .unconvertible : SupplierFieldColumns.same(current, value.text, column: column, convention) ? .same : current?.isEmpty != false ? .new : .different
            }
            let disagrees = !(SupplierField(rawValue: key).map(ComponentSuppliers.perSupplier.contains) ?? false) && ComponentSuppliers.differ(values.compactMap { $0 }, column: column, convention: convention)
            fields.append(Cell(key: key, title: title, column: column, index: index, current: current, proposed: value?.text, source: value == nil ? nil : source ?? 0, disagrees: disagrees,
                               state: state, reason: kept ? nil : value?.reason, partial: value?.outcome == .partial))
        }
        if let supplier = source(.supplierName)?.provider {
            for field in SupplierField.allCases {
                guard let index = columns[field] else { continue }
                // A Supplier cell already naming the provider (`Digi-Key`) is kept as spelt.
                let own = field == .supplierName && SupplierPair.names(cells[index].text, supplier) ? cells[index].text.map { SupplierValue(text: $0, outcome: .asIs) } : nil
                let found = own == nil ? resolved(field.rawValue, row.columns[index].name) : nil
                add(field.rawValue, field.title, index, own ?? found?.value, source: found?.source, values: found?.values ?? [], kept: field.followsLifecycle && !known || field.followsSupplierPartNumber && columns[.supplierPartNumber] == nil
                    || field.onlyIntoEmpty && cells[index].text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && cells[index].text != found?.value.text)
            }
            for (key, index) in parameterColumns.sorted(by: { SupplierField.keyOrder($0.key, $1.key) }) {
                let found = resolved(key, row.columns[index].name)
                add(key, SupplierField.title(key), index, found?.value, source: found?.source, values: found?.values ?? [])
            }
        }
        let changes = fields.filter(\.isOpen).compactMap { cell in
            cell.proposed.map { FieldChange(field: SupplierField(rawValue: cell.key), title: cell.title, column: cell.column, current: cell.current, proposed: $0) }
        }
        let status: Proposal.Status = parts.isEmpty ? (candidates.isEmpty ? failure.map { .failed($0) } ?? .notFound : .choose)
            : !changes.isEmpty ? .change : columns[.lifecycle] != nil && !known ? .unknown : .unchanged
        return Proposal(id: id, record: row.record.key, key: CatalogViewModel.recordKey(row), mpn: mpn, changes: changes, provider: parts.first?.provider, status: status,
                        ticked: status == .change, fields: fields, parts: parts, candidates: candidates, match: parts.isEmpty ? .none : match, footprints: footprints(row), base: cells)
    }
}
