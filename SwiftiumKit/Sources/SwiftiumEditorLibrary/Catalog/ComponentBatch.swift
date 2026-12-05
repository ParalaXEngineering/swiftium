import Foundation
import Observation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// The "several components" page (component detail plan 6b, D3), one per open page, owned by `CatalogViewModel.componentBatch`. The plan calls the batch a
/// value; the table's rows are values (`Row`), the page state is this class (it holds a run, a selection and tasks). Reads: one `rows` statement per open and
/// per re-read (`CatalogSession.inspect(_:duplicateKeyCounts:)`) and one check for the rows; the supplier proposals are a `SupplierSync` run over the
/// fresh rows (Q8 first hit, Q6 table order). Writes (Q1): Update n records is ONE apply over the records' current cells; the batch bar's operations
/// (Add supplier link, Add document, Set symbol / footprint) each commit at once, columns first when a pair needs them, then re-read; proposals survive them.
@MainActor @Observable public final class ComponentBatch {
    /// One table row, a value: what the table shows for a record, the raw facts the view words ("was empty", "supplier: ...").
    public struct Row: Identifiable {
        public struct Cell: Identifiable {
            /// The matrix column id (`SupplierSync.Column.id`).
            public let column: String
            public var id: String { column }
            /// What the cell will hold: the accepted proposed value, else the current one.
            public let value: String?
            public let current, proposed: String?
            public let accepted, open: Bool
            /// The provider the value comes from, only when it is not the first provider of the table order among the run's credentialed ones.
            public let source: String?
            public let disagrees: Bool
            public let state: SupplierEnrichment.State?
        }
        public let key: CatalogRecordKey
        public var id: CatalogRecordKey { key }
        /// The key column's text and the Manufacturer Part Number (nil: not asked).
        public let record: String, mpn: String?
        public let symbol: String?
        /// The primary footprint's item, its check status and the line of `ComponentDetail.slots` ("Check passes: 8 pins ↔ 8 pads", else the first reason); nil before the check.
        public let footprint: String?, footprintStatus: CatalogCheckStatus?, footprintLine: String?
        /// The links' providers (the title, else the raw name), in link order.
        public let suppliers: [String]
        /// Found, to decide, not found, failed, or why there is none (no part number) / not asked yet ("").
        public let status: String
        /// One per `SupplierSync.matrixColumns` entry.
        public let cells: [Cell]
    }
    /// Add supplier link...: the streamed search of one provider over the selected records.
    public struct LinkSearch {
        public enum State: Equatable { case waiting, found(String), notFound, noMPN, linked, failed(String) }
        public struct Entry: Identifiable {
            public let key: CatalogRecordKey
            public var id: CatalogRecordKey { key }
            public let record: String
            let mpn: String?
            public var state: State
            /// The toggle: on for a found part, never for the others.
            public var on = false
            /// Only a found part can be toggled.
            public var toggleable: Bool { if case .found = state { true } else { false } }
        }
        public let provider: SupplierProvider
        public var entries: [Entry]
        public var isRunning = true
        public var message: String?
        public var count: Int { entries.filter { $0.on && $0.toggleable }.count }
    }

    public let keys: [CatalogRecordKey]
    /// The records in key order, as read last.
    public private(set) var rows: [CatalogInspection]
    /// The check of `rows` (`CatalogCompatibility`); the previous result stays until the new one is in.
    public private(set) var check: CatalogCompatibility?
    public private(set) var sync: SupplierSync?
    /// Q6: the table's supplier order, saved per table.
    public private(set) var order: [SupplierProvider]
    /// The table's selection: the batch bar acts on it.
    public var selection: Set<CatalogRecordKey> = []
    /// Search: filters the shown rows only.
    public var query = ""
    public var operationError: String?
    /// True while an Update, a link, document or association commit and its re-read are running.
    public private(set) var isMutating = false {
        didSet { if oldValue, !isMutating, tablesChangedWhileMutating { tablesChangedWhileMutating = false; Task { await reRead() } } }
    }
    /// A `tablesChanged` that arrived during a mutation: read again once it ends (a commit's own change is not lost, an extra read is harmless).
    private var tablesChangedWhileMutating = false
    public private(set) var linkSearch: LinkSearch?
    /// Check values (Component AI, D4): per `findingKey` the finding for each cell the rules call different; nil = not run. Cleared by Update and an order change.
    public private(set) var findings: [String: SupplierValueFinding]?
    public private(set) var checkedByRulesOnly = false
    public private(set) var isCheckingValues = false
    /// Suggest mapping ran with no model, or the model did not run for any supplier (`SupplierSync.modelSilent`): the name rule's suggestions stand alone.
    public var suggestedByRulesOnly: Bool { suggestAsked && (suggest == nil || sync?.modelSilent == true) }
    private var suggestAsked = false
    /// The model's per-supplier asks are running.
    public var isSuggesting: Bool { sync?.isSuggesting ?? false }
    /// The Set symbol / Set footprint picker over the selected records (`setter`'s).
    public var picker: ComponentPicker? { setter?.picker }

    let session: CatalogSession
    private(set) var resolver: CatalogReferenceResolver?
    var overrides: [String: String]
    let convention: NamingConvention, style: QuantityStyle
    /// Supplier pairs and documents need the table: every record shares one.
    @ObservationIgnored private let duplicateKeyCounts: [CatalogRecordKey: Int]
    @ObservationIgnored private let store: any SupplierCredentialStore
    @ObservationIgnored private let makeClient: @Sendable (SupplierCredential) -> any SupplierClient
    @ObservationIgnored private let suggest: SupplierSuggester?
    @ObservationIgnored private let checker: SupplierValueChecker?
    @ObservationIgnored private var valuesGeneration = 0
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private let orderKey: String?
    @ObservationIgnored weak var owner: CatalogViewModel?
    /// The snapshot the last read started at: a publication of it (this page's own commit) reads nothing again.
    @ObservationIgnored private var readSnapshot: CatalogSnapshot?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var checkGeneration = 0
    @ObservationIgnored private var linkGeneration = 0
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var linkTask: Task<Void, Never>?
    @ObservationIgnored private var closed = false
    /// The picker's record set, never started: the picker checks every candidate against its rows (`ComponentPicker`).
    private var setter: ComponentDetail?

    /// `sync` is a test seam: a run built by the test replaces the one `start()` makes.
    init(keys: [CatalogRecordKey], rows: [CatalogInspection] = [], session: CatalogSession, resolver: CatalogReferenceResolver?, overrides: [String: String],
         convention: NamingConvention = .none, style: QuantityStyle = .init(), duplicateKeyCounts: [CatalogRecordKey: Int] = [:],
         store: any SupplierCredentialStore = KeychainSupplierCredentialStore(),
         makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) }, suggest: SupplierSuggester? = nil, check: SupplierValueChecker? = nil,
         orderKey: String? = nil, preferences: UserDefaults = EditorSettings.store, sync: SupplierSync? = nil, owner: CatalogViewModel? = nil) {
        self.keys = keys; self.rows = rows; self.session = session; self.resolver = resolver; self.overrides = overrides
        self.convention = convention; self.style = style; self.duplicateKeyCounts = duplicateKeyCounts; self.store = store; self.makeClient = makeClient; self.suggest = suggest; checker = check
        self.orderKey = orderKey; self.preferences = preferences; self.sync = sync; self.owner = owner
        order = Self.savedOrder(orderKey, in: preferences)
    }

    /// Open: the read and the check; the suppliers are asked only by Enhance (owner 2026-11-15). The page is usable from the first frame (the loaded page's rows seed `rows`).
    func start(enhance: Bool = false) { opening = Task { await reRead(); if enhance { self.enhance() } } }
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// Enhance: the run over the current rows (`SupplierSync`), which asks the suppliers and then the model per supplier as their parts arrive (the field
    /// mapping); a run already held asks the suppliers again (the model's answers held stay). Nothing is written until Update.
    public func enhance() {
        guard canEnhance else { return }
        suggestAsked = true
        if let sync { clearFindings(); sync.restart(provider: nil) } else { startRun() }
    }
    /// Test seam: a read, then the run unless the test gave one.
    func begin() async {
        await opening?.value
        await reRead()
        if !closed, sync == nil { startRun() }
    }
    private func startRun() {
        guard !rows.isEmpty, let base = readSnapshot else { return }
        let run = SupplierSync(rows: rows, base: base, overrides: overrides, store: store, makeClient: makeClient, suggest: suggest, convention: convention, style: style, order: order)
        sync = run
        run.start()
    }
    /// Stops every task; a late answer, read, check or search is dropped.
    func close() {
        closed = true; readGeneration += 1; checkGeneration += 1; valuesGeneration += 1; isCheckingValues = false
        checkTask?.cancel(); sync?.cancel(); closePicker(); stopLinkSearch()
    }
    /// A content change published by the session (another window, undo, redo): read again unless this page's own commit published it.
    func contentChanged(_ snapshot: CatalogSnapshot) {
        guard !closed, !isMutating, snapshot != readSnapshot else { return }
        Task { await reRead() }
    }
    /// Another writer changed `tables` (an action probe moved their revisions, the snapshot stays): read again if they hold a record.
    func tablesChanged(_ tables: [CatalogTable]) {
        guard !closed, keys.contains(where: { key in tables.contains { $0.schema == key.schema && $0.name == key.table } }) else { return }
        if isMutating { tablesChangedWhileMutating = true; return }
        Task { await reRead() }
    }
    /// A granted library folder: the check and the picker use it.
    func setResolver(_ resolver: CatalogReferenceResolver?) { self.resolver = resolver; checkRows(); setter?.setResolver(resolver) }

    // MARK: Read

    /// Reads the records again (one statement), then checks them. Refreshes rows and the check only: the run and its proposals stay (Apply writes over
    /// the fresh cells, `SupplierSync.edits(over:)`). No record left: the page closes.
    public func reRead() async {
        readGeneration += 1
        let run = readGeneration
        do {
            let snapshot = await session.summary().snapshot
            let fresh = try await session.inspect(keys, duplicateKeyCounts: duplicateKeyCounts)
            guard !closed, run == readGeneration else { return }
            readSnapshot = snapshot
            guard !fresh.isEmpty else { missing(); return }
            rows = fresh
            selection.formIntersection(fresh.map(\.record.key))
            checkRows()
        } catch CatalogError.missingRecord {
            if !closed, run == readGeneration { missing() }
        } catch { if !closed, run == readGeneration { operationError = String(describing: error) } }
    }
    private func missing() {
        operationError = "The records no longer exist."
        if let owner { owner.closeComponent() } else { close() }
    }
    /// One check of `rows` (`CatalogCompatibility.check(_:resolver:)`).
    private func checkRows() {
        checkTask?.cancel(); checkGeneration += 1
        guard let resolver, !rows.isEmpty else { check = nil; return }
        let run = checkGeneration, rows = rows
        checkTask = Task { [weak self] in
            do {
                let result = try await CatalogCompatibility.check(rows, resolver: resolver)
                guard let self, !closed, run == checkGeneration else { return }
                check = result
            } catch is CancellationError {
            } catch { if let self, !closed, run == checkGeneration { operationError = String(describing: error) } }
        }
    }

    // MARK: Table (2a)

    /// The rows in keys order that match `query` over every shown text.
    public var tableRows: [Row] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = rows.map(row)
        guard !query.isEmpty else { return all }
        return all.filter { row in
            ([row.record, row.mpn, row.symbol, row.footprint, row.footprintLine, row.status] + row.suppliers.map(Optional.some) + row.cells.map(\.value)).contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
    }
    private func row(_ inspection: CatalogInspection) -> Row {
        let key = inspection.record.key, proposal = sync?.proposals.first { $0.record == key }
        let record = check?.records.first { $0.key == key }
        let footprints = inspection.references.filter { $0.kind == .footprint && !CatalogResolution.isEmptyFootprint($0) }
        let primary = record?.primaryFootprint
        var line: String?
        if let record {
            if let primary, primary.status == .ok, !primary.matrix.isEmpty { line = "Check passes: \(primary.matrix.reduce(0) { $0 + $1.pins.count }) pins ↔ \(primary.matrix.count) pads" }
            else { line = (record.reasons + (primary?.reasons ?? [])).first }
        }
        let links = SupplierPair.links(inspection.record, table: SupplierSync.table(inspection), labels: SupplierSync.labels(inspection))
        let first = order.first { sync?.providers.contains($0) == true }
        let cells = (sync?.matrixColumns ?? []).map { column -> Row.Cell in
            let current = inspection.columns.firstIndex { $0.name == column.column }.flatMap { inspection.record.cells[$0].text }
            guard let proposal, let field = proposal.fields.first(where: { $0.key == column.id }), let sync else {
                return .init(column: column.id, value: current, current: current, proposed: nil, accepted: false, open: false, source: nil, disagrees: false, state: nil)
            }
            let accepted = sync.writeIndex(field, in: proposal, over: inspection) != nil
            let provider = field.source.flatMap { proposal.parts.indices.contains($0) ? proposal.parts[$0].provider : nil }
            return .init(column: column.id, value: accepted ? field.proposed : current, current: current, proposed: field.proposed, accepted: accepted, open: field.isOpen,
                         source: provider.flatMap { $0 == first ? nil : $0.title }, disagrees: field.disagrees, state: field.state)
        }
        return Row(key: key, record: CatalogViewModel.recordKey(inspection), mpn: SupplierSync.mpn(inspection, overrides),
                   symbol: inspection.references.first { $0.kind == .symbol }?.item.flatMap { $0.isEmpty ? nil : $0 },
                   footprint: (footprints.first { $0.index == primary?.index } ?? footprints.first)?.item, footprintStatus: primary?.status, footprintLine: line,
                   suppliers: links.map { link in SupplierProvider.allCases.first { SupplierPair.names(link.supplier, $0) }?.title ?? link.supplier },
                   status: status(proposal, mpn: SupplierSync.mpn(inspection, overrides)), cells: cells)
    }
    private func status(_ proposal: SupplierSync.Proposal?, mpn: String?) -> String {
        guard let proposal else { return mpn == nil ? "no part number" : sync?.isRunning == true ? "waiting" : "" }
        switch proposal.status {
        case .change, .unchanged, .unknown: return "found"
        case .choose: return "to decide"
        case .notFound: return "not found"
        case .failed: return "failed"
        }
    }

    /// Stable column ids: record, symbol, footprint, suppliers, status, and every matrix column id.
    /// `localizedStandardCompare` on the shown text, empty last in either direction, ties by record.
    public static func sorted(_ rows: [Row], by column: String, descending: Bool) -> [Row] {
        func text(_ row: Row) -> String {
            switch column {
            case "record": row.record
            case "symbol": row.symbol ?? ""
            case "footprint": row.footprint ?? ""
            case "suppliers": row.suppliers.joined(separator: ", ")
            case "status": row.status
            default: row.cells.first { $0.column == column }?.value ?? ""
            }
        }
        return rows.map { ($0, text($0)) }.sorted { a, b in
            if a.1.isEmpty != b.1.isEmpty { return b.1.isEmpty }
            let order = a.1.localizedStandardCompare(b.1)
            if order != .orderedSame { return descending ? order == .orderedDescending : order == .orderedAscending }
            return a.0.record.localizedStandardCompare(b.0.record) == .orderedAscending
        }.map(\.0)
    }

    /// A click on an open cell: flips the choice of that record's value in `column`.
    public func toggle(column: String, of key: CatalogRecordKey) {
        guard let sync, let proposal = sync.proposals.first(where: { $0.record == key }), let cell = proposal.fields.first(where: { $0.key == column }) else { return }
        sync.setCell(proposal.id, column, !sync.chosen(cell, in: proposal))
    }

    // MARK: Footer (2c) and Apply (2d)

    /// "18 values to update · 4 kept", "Update n records": the accepted cells, the open cells of found records not accepted, and the records `edits(over:)` changes.
    public var footer: (values: Int, kept: Int, records: Int) {
        guard let sync else { return (0, 0, 0) }
        let byKey = Dictionary(rows.map { ($0.record.key, $0) }, uniquingKeysWith: { first, _ in first })
        var values = 0, kept = 0
        for proposal in sync.proposals where proposal.status == .change {
            guard let key = proposal.record, let row = byKey[key] else { continue }
            for cell in proposal.fields where cell.isOpen { if sync.writeIndex(cell, in: proposal, over: row) != nil { values += 1 } else { kept += 1 } }
        }
        return (values, kept, sync.edits(over: rows).count)
    }
    /// Update is possible: editable library, nothing running or being written, something to write (the Update command's enablement).
    public var canApply: Bool {
        !isMutating && !(owner?.isMutating ?? false) && (owner?.canEdit ?? true) && sync != nil && sync?.isRunning == false && sync?.searching == nil && (footer.records > 0 || sync?.mappingChanges.isEmpty == false)
    }
    /// The selected records can take a symbol, footprint, link or document now (the bar's Set and Add commands).
    public var canChangeSelection: Bool { !selection.isEmpty && (owner?.canEdit ?? true) && !isMutating }
    /// The lowest footprint slot of the selected records (Set Footprint picks into it).
    public var footprintSlot: Int { rows.filter { selection.contains($0.record.key) }.flatMap(\.references).filter { $0.kind == .footprint }.map(\.index).min() ?? 1 }
    /// The Add Document sheet is open.
    public var addingDocument = false
    /// Enhance is possible: records read and nothing runs (the Enhance command's enablement).
    public var canEnhance: Bool { !closed && !rows.isEmpty && readSnapshot != nil && !isMutating && sync.map { !$0.isRunning && !$0.isSuggesting && $0.searching == nil } != false }
    /// Update n records (Q1): the mapping changes first (a failed save applies nothing), then ONE apply over the current cells (one transaction, one undo step;
    /// the prior cells refuse a record that changed). Applied: the proposals go and the page re-reads. Refused: the reason, a re-read, the proposals stay.
    public func apply() async {
        guard !isMutating, !closed, owner?.canEdit ?? true, let sync, !sync.isRunning, sync.searching == nil else { return }
        let changes = sync.mappingChanges, edits = sync.edits(over: rows)
        guard !edits.isEmpty || !changes.isEmpty else { return }
        isMutating = true; defer { isMutating = false }
        if !changes.isEmpty {
            do { try await saveMapping(changes) } catch { operationError = "The field mapping could not be saved: \(error)"; return }
        }
        if !edits.isEmpty {
            do { _ = try await session.apply(edits, label: "Update records") } catch {
                operationError = await session.summary().snapshot != readSnapshot ? SupplierSync.conflict : "Nothing was applied: \(error)"
                await reRead()
                return
            }
        }
        self.sync = nil; operationError = nil; clearFindings()
        await reRead()
    }
    private func saveMapping(_ changes: [String: String?]) async throws {
        if let owner { overrides = try await owner.saveSupplierMapping(changes) } else { for (key, value) in changes { overrides[key] = value } }
    }

    // MARK: Component AI (D4): both only inform; nothing is written until Update

    /// "<record>|<matrix column id>": the key of `findings`.
    public static func findingKey(_ key: CatalogRecordKey, _ column: String) -> String { "\(key.schema).\(key.table).\(key.row)|\(column)" }
    /// The finding of the cell of `column` (`SupplierSync.Column.id`) in the record, nil when none was made.
    public func finding(_ key: CatalogRecordKey, column: String) -> SupplierValueFinding? { findings?[Self.findingKey(key, column)] }
    private func clearFindings() { valuesGeneration += 1; findings = nil; checkedByRulesOnly = false; isCheckingValues = false }

    /// Check values (Q8): asks every supplier. A run that stopped at first hits is run again with every supplier (and the proposals start over, as for any new
    /// run); then the rules' differences over the finished cells (a value against the record, suppliers among themselves) and one model call over those cells.
    /// Never writes, ticks or picks.
    /// ponytail: no UI runs it since Enhance (owner 2026-11-15, mapping only); kept with its tests, delete with `SupplierValueCheck` if it stays unused.
    public func checkValues() async {
        guard !closed, let run = sync else { return }
        valuesGeneration += 1
        let generation = valuesGeneration
        isCheckingValues = true
        if !run.checkingValues { run.checkingValues = true; run.restart(provider: nil) }
        let cancellations = run.cancellations   // read after the restart above (it cancels too): only a Stop during the await differs
        await run.completion()
        guard !closed, generation == valuesGeneration, sync === run else { return }
        guard run.cancellations == cancellations else { isCheckingValues = false; return }   // Stop: no check over partial proposals
        var questions: [SupplierValueCheck.Question] = []
        for proposal in run.proposals {
            guard let record = proposal.record else { continue }
            for cell in proposal.fields where cell.state == .different || cell.disagrees {
                let different = cell.state == .different
                var values = zip(proposal.parts.map(\.provider.title), run.partValues(cell, in: proposal)).compactMap { source, value in value.map { (supplier: source, value: $0) } }
                if values.isEmpty, let proposed = cell.proposed { values = [(proposal.parts.first?.provider.title ?? "Supplier", proposed)] }
                questions.append(.init(id: Self.findingKey(record, cell.key), column: cell.column, database: different ? cell.current.flatMap { $0.isEmpty ? nil : $0 } : nil,
                                       values: values, rule: different ? SupplierValueCheck.differs : SupplierValueCheck.disagree))
            }
        }
        let result = await SupplierValueCheck.run(questions, checker: checker)
        guard !closed, generation == valuesGeneration, sync === run else { return }
        findings = result.findings; checkedByRulesOnly = result.rulesOnly; isCheckingValues = false
    }
    /// Suggest mapping: every supplier is asked again from the parts held (`SupplierSync.suggestAgain`); the answers come as Suggested columns, unchosen.
    public func suggestMapping() {
        suggestAsked = true
        sync?.suggestAgain()
    }
    /// The band's Accept all: every open cell of a suggested column is accepted. Saved (with the mapping) only by Update.
    public func acceptAllSuggestions() { sync?.acceptAllSuggestions() }

    // MARK: Order (Q6)

    /// The saved order of a table (provider raw values): unknown names dropped, missing providers appended in `SupplierProvider` order; nothing saved: all of them.
    nonisolated static func savedOrder(_ key: String?, in defaults: UserDefaults) -> [SupplierProvider] {
        normalized((key.flatMap { defaults.stringArray(forKey: $0) } ?? []).compactMap(SupplierProvider.init(rawValue:)))
    }
    nonisolated static func normalized(_ order: [SupplierProvider]) -> [SupplierProvider] {
        var seen = Set<SupplierProvider>()
        return (order + SupplierProvider.allCases).filter { seen.insert($0).inserted }
    }
    /// Saves the order for the table and asks the suppliers again in it (`SupplierSync.restart(order:)`).
    public func setOrder(_ order: [SupplierProvider]) {
        let order = Self.normalized(order)
        guard order != self.order else { return }
        self.order = order
        if let orderKey { preferences.set(order.map(\.rawValue), forKey: orderKey) }
        clearFindings()
        sync?.restart(order: order)
    }

    // MARK: Batch bar over the selection

    private var selectedRows: [CatalogInspection] { rows.filter { selection.contains($0.record.key) } }

    /// Each pair change for `targets`: the add-column steps run once and alone first (an add-column is a history barrier), then the page re-reads and every
    /// change is built again over the fresh rows; then ONE apply of all edits. A refusal stops, says why and re-reads.
    @discardableResult private func commit(_ targets: [CatalogRecordKey], label: String, _ change: (CatalogInspection) -> SupplierPair.LinkChange) async -> Bool {
        guard !targets.isEmpty, !isMutating, !closed, owner?.canEdit ?? true else { return false }
        isMutating = true; defer { isMutating = false }
        func inspections() -> [CatalogInspection] { rows.filter { targets.contains($0.record.key) } }
        var done = true
        do {
            if let columns = inspections().map({ change($0).addColumns }).first(where: { !$0.isEmpty }) {
                _ = try await session.apply(columns, label: label)
                await reRead()
            }
            let edits = inspections().compactMap { change($0).edit }
            if !edits.isEmpty { _ = try await session.apply(edits, label: label) }
            operationError = nil
        } catch { operationError = String(describing: error); done = false }
        await reRead()
        return done
    }

    /// Add document... on every selected record.
    @discardableResult public func addDocument(description: String, url: String) async -> Bool {
        await commit(selectedRows.map(\.record.key), label: "Add document") {
            DocumentPair.add(description: description, url: url, to: $0.record, table: SupplierSync.table($0), labels: SupplierSync.labels($0))
        }
    }

    // Add supplier link...

    /// Asks `provider` for each selected record (keys order) with an MPN and no link to it, one at a time (the client paces); each result streams into `linkSearch`:
    /// found (toggle on), not found, no MPN, already linked, failed. A 429 stops it (`SupplierSync.rateLimited`); `stopLinkSearch` keeps what arrived.
    public func beginLinkSearch(_ provider: SupplierProvider) {
        stopLinkSearch()
        let overrides = overrides, store = store, makeClient = makeClient
        let entries = selectedRows.map { row -> LinkSearch.Entry in
            let mpn = SupplierSync.mpn(row, overrides)
            let linked = SupplierPair.links(row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)).contains { SupplierPair.names($0.supplier, provider) }
            return .init(key: row.record.key, record: CatalogViewModel.recordKey(row), mpn: mpn, state: mpn == nil ? .noMPN : linked ? .linked : .waiting)
        }
        linkSearch = LinkSearch(provider: provider, entries: entries)
        let run = linkGeneration
        linkTask = Task { [weak self] in
            let client: (any SupplierClient)?
            do { client = try await Task.detached { try store.all().map(makeClient) }.value.first { $0.provider == provider } } catch {
                self?.finishLinkSearch(run, SupplierLookup.text(error)); return
            }
            guard let client else { self?.finishLinkSearch(run, SupplierLookup.missingCredential); return }
            for entry in entries where entry.state == .waiting {
                guard let mpn = entry.mpn else { continue }
                let state: LinkSearch.State
                do {
                    try Task.checkCancellation()
                    let number = try await client.part(manufacturerPartNumber: mpn)?.supplierPartNumber?.trimmingCharacters(in: .whitespaces)
                    state = number?.isEmpty == false ? .found(number!) : .notFound
                } catch SupplierError.http(status: 429) {
                    self?.finishLinkSearch(run, SupplierSync.rateLimited); return
                } catch is CancellationError {
                    return
                } catch { state = .failed("\(provider.title): \(SupplierLookup.text(error))") }
                guard let self, run == linkGeneration, !Task.isCancelled, var search = linkSearch, let index = search.entries.firstIndex(where: { $0.key == entry.key }) else { return }
                search.entries[index].state = state
                if case .found = state { search.entries[index].on = true }
                linkSearch = search
            }
            self?.finishLinkSearch(run, nil)
        }
    }
    private func finishLinkSearch(_ run: Int, _ message: String?) {
        guard run == linkGeneration else { return }
        linkSearch?.isRunning = false; linkSearch?.message = message; linkTask = nil
    }
    /// Stops the search in flight; what arrived stays for the review. A late answer is dropped.
    public func stopLinkSearch() {
        linkTask?.cancel(); linkTask = nil; linkGeneration += 1
        linkSearch?.isRunning = false
    }
    public func setLinkToggle(_ on: Bool, for key: CatalogRecordKey) {
        guard var search = linkSearch, let index = search.entries.firstIndex(where: { $0.key == key }), search.entries[index].toggleable else { return }
        search.entries[index].on = on; linkSearch = search
    }
    public func cancelLinkSearch() { stopLinkSearch(); linkSearch = nil }
    /// The records with the toggle on get the link (`SupplierPair.add`): one apply of all edits (a new pair's columns first, once, see `commit`).
    @discardableResult public func commitLinks() async -> Bool {
        guard let search = linkSearch else { return false }
        stopLinkSearch()
        let numbers = Dictionary(search.entries.compactMap { entry -> (CatalogRecordKey, String)? in
            if entry.on, case let .found(number) = entry.state { (entry.key, number) } else { nil }
        }, uniquingKeysWith: { first, _ in first })
        let done = await commit(search.entries.map(\.key).filter { numbers[$0] != nil }, label: "Add supplier link") { row in
            SupplierPair.add(supplier: search.provider.title, number: numbers[row.record.key] ?? "", to: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row))
        }
        if done { linkSearch = nil }
        return done
    }

    // Set symbol... / Set footprint...

    /// The picker over the selected records: the short-lived `ComponentDetail` is never started, it only holds the rows the picker checks every candidate against
    /// ("passes 3 of 3") and commits through (`setAssociation`: one `.association` per record, one apply).
    public func openPicker(_ kind: CatalogLibraryReference.Kind, slot: Int) {
        closePicker()
        let chosen = selectedRows
        guard !closed, !chosen.isEmpty else { return }
        let detail = ComponentDetail(keys: chosen.map(\.record.key), rows: chosen, session: session, resolver: resolver, overrides: overrides, convention: convention, style: style,
                                     duplicateKeyCounts: duplicateKeyCounts, store: InMemorySupplierCredentialStore(), makeClient: makeClient, owner: owner)
        setter = detail
        detail.openPicker(kind, slot: slot)
    }
    /// Commits the candidate on every selected record, then the page re-reads. Refused: the picker stays open and the reason shows.
    public func pick(_ candidate: ComponentPicker.Candidate) async {
        guard let setter, let picker = setter.picker, !isMutating else { return }
        isMutating = true; defer { isMutating = false }
        await picker.pick(candidate)
        operationError = setter.operationError
        if setter.picker == nil { setter.close(); self.setter = nil }
        await reRead()
    }
    public func closePicker() { setter?.close(); setter = nil }
}
