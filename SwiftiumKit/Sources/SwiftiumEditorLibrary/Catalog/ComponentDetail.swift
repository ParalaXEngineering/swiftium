import Foundation
import Observation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// The component page (component detail plan 6a, a page of the catalog tab, Q2), one per open page, owned by `CatalogViewModel.component`.
/// `rows` is a list so 6b (D3) can hold several records; 6a holds one. Reads: one `rows` statement per open and per re-read
/// (`CatalogSession.inspect(_:duplicateKeyCounts:)`), the supplier requests (Q8, streamed) and one resolver batch plus one check for the rail.
/// Writes (Q1): each direct edit is one `apply` and one undo step, then a re-read; supplier values are proposals until `apply()`. No Save.
/// Draft mode (`init(draft:...)`, the record editor's Create and Duplicate): the same views over a `CatalogDraft`; every edit lands in the draft and
/// nothing is written until Create (`CatalogViewModel.applyDraft`). No supplier fetch, Enhance or Apply there.
@MainActor @Observable public final class ComponentDetail {
    /// One association card of the rail: the symbol (slot 0), or a non-empty `[Footprint Ref n]` slot.
    public struct Slot: Identifiable {
        public let kind: CatalogLibraryReference.Kind
        /// `CatalogLibraryReference.index`: 0 for the symbol, n for `[Footprint Ref n]`.
        public let index: Int
        public var id: String { (kind == .symbol ? "symbol-" : "footprint-") + String(index) }
        /// The stored item and library path.
        public let item, library: String?
        /// Nil before the rail resolved it (never without a granted library folder).
        public let resolution: CatalogResolution?
        /// The checked entry, for the previews (`CatalogViewModel.previewComponent`).
        public let entry: CatalogLibraryEntry?
        public let status: CatalogCheckStatus?
        /// "Check passes: 8 pins ↔ 8 pads", else the first reason of the pair; nil before the check.
        public let line: String?
        /// Pins and pads (Q10): the pad matrix and the reasons of the slot, and each pad's pin names across the checked records.
        public let matrix: [CatalogPadRole]
        public let reasons: [String]
        public let pads: [CatalogFootprintRoles.Pad]
        /// Multi mode: the records reference different items or libraries in this slot (the card reads Multiple).
        public var isMultiple = false
    }
    /// The rail's identity: the key (`CatalogViewModel.recordKey`) and the role bindings (`CatalogRoles.bindings`); nil when empty or NULL.
    public struct Identity: Equatable { public let key: String; public let mpn, manufacturer, description: String? }

    public let keys: [CatalogRecordKey]
    /// Draft mode: the draft is the single source of truth (`rows` is its hypothetical inspection); nil on the component page.
    public let draft: CatalogDraft?
    /// The current inspection of each key, in `keys` order; in draft mode the draft's record, following every change of the draft.
    // ponytail: the draft's row is inspected again on each read (one record, a few reads per frame); cache by the draft's cells if it shows in a profile.
    public var rows: [CatalogInspection] { draft.map { $0.inspection().map { [$0] } ?? [] } ?? readRows }
    private var readRows: [CatalogInspection]
    public var isDraft: Bool { draft != nil }
    /// Multi mode (Edit on several records, t21 E): the sheet shows a field whose values differ as Multiple, an edit writes every record in one apply
    /// (`commitEach`), the links and documents are added to all / removed from all that hold them, and Enhance hands over to 6b's per-record review.
    public var isMulti: Bool { draft == nil && keys.count > 1 }
    /// The record's supplier set (`ComponentSuppliers.set`): its links before the credentials are read, then the credentialed providers too; states stream in.
    public private(set) var suppliers: [SupplierEntry] = []
    /// The proposals (`ComponentSuppliers.enrichment` over the found parts in set order), rebuilt with `previous` as parts arrive and after every re-read,
    /// so ticks, picks and Store in choices survive; nil before a part or after Apply or Cancel.
    public private(set) var enrichment: SupplierEnrichment?
    /// The rail's check of `rows` (`CatalogCompatibility`, with `footprintRoles` for Pins and pads) and the resolution of their references in order.
    public private(set) var check: CatalogCompatibility?
    public private(set) var resolutions: [CatalogResolution] = []
    public var operationError: String?
    public private(set) var isFetching = false
    /// How the last fetch ended; nil while it runs.
    public private(set) var end: ComponentSuppliers.End?
    /// True from a direct edit or Apply until its re-read is in.
    public private(set) var isMutating = false {
        didSet { if oldValue, !isMutating, tablesChangedWhileMutating { tablesChangedWhileMutating = false; Task { await reRead() } } }
    }
    /// A `tablesChanged` that arrived during a mutation: read again once it ends (a commit's own change is not lost, an extra read is harmless).
    private var tablesChangedWhileMutating = false
    public private(set) var picker: ComponentPicker?
    /// Check values (Component AI, D4): per proposal row id the finding for each row the rules call different; nil = not run. Cleared by a fetch, Apply and Cancel.
    public private(set) var findings: [String: SupplierValueFinding]?
    /// The last check compared by rules only (no model, or it did not run): the band says `SupplierValueCheck.rulesOnlyText`.
    public private(set) var checkedByRulesOnly = false
    public private(set) var isCheckingValues = false
    /// Suggest mapping: the model's per-supplier asks are running / there is no model (the name rule's suggestions stand alone).
    public private(set) var isSuggesting = false
    public private(set) var suggestedByRulesOnly = false

    let session: CatalogSession
    public private(set) var resolver: CatalogReferenceResolver?
    /// The library's saved supplier mapping (`CatalogViewModel.supplierFields`); Apply's save updates it.
    var overrides: [String: String]
    let convention: NamingConvention, style: QuantityStyle
    var today = Date()
    @ObservationIgnored private let duplicateKeyCounts: [CatalogRecordKey: Int]
    @ObservationIgnored private let store: any SupplierCredentialStore
    @ObservationIgnored private let makeClient: @Sendable (SupplierCredential) -> any SupplierClient
    /// The mapping save, the picker's libraries and the page's close; nil in a model-only test.
    @ObservationIgnored weak var owner: CatalogViewModel?
    /// The snapshot the last read started at: a publication of it (this page's own commit) reads nothing again.
    @ObservationIgnored private var readSnapshot: CatalogSnapshot?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var fetchGeneration = 0
    @ObservationIgnored private var checkGeneration = 0
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    /// Apply and Cancel drop the proposals until the next fetch.
    @ObservationIgnored private var proposalsDropped = false
    /// The proposals a relinking fetch cleared, the `previous` of the rebuild; Apply and Cancel drop it.
    @ObservationIgnored private var staged: SupplierEnrichment?
    @ObservationIgnored private var closed = false
    /// The on-device model (nil: rules only), `CatalogViewModel.supplierSuggester` / `supplierValueChecker` in the app.
    @ObservationIgnored private let suggest: SupplierSuggester?
    @ObservationIgnored private let checker: SupplierValueChecker?
    /// The model's mapping proposals by name (merged over the suppliers), re-applied to every rebuilt proposal list.
    @ObservationIgnored private var suggestions: [String: String] = [:]
    @ObservationIgnored private var valuesGeneration = 0
    @ObservationIgnored private var suggestGeneration = 0

    init(keys: [CatalogRecordKey], rows: [CatalogInspection] = [], session: CatalogSession, resolver: CatalogReferenceResolver?, overrides: [String: String],
         convention: NamingConvention = .none, style: QuantityStyle = .init(), duplicateKeyCounts: [CatalogRecordKey: Int] = [:],
         store: any SupplierCredentialStore = KeychainSupplierCredentialStore(),
         makeClient: @escaping @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) },
         suggest: SupplierSuggester? = nil, check: SupplierValueChecker? = nil, owner: CatalogViewModel? = nil) {
        self.keys = keys; readRows = rows; draft = nil; self.session = session; self.resolver = resolver; self.overrides = overrides
        self.convention = convention; self.style = style; self.duplicateKeyCounts = duplicateKeyCounts; self.store = store; self.makeClient = makeClient
        self.suggest = suggest; checker = check; self.owner = owner
    }
    /// Draft mode: the record editor's form over `draft` (no keys, no supplier set).
    init(draft: CatalogDraft, session: CatalogSession, resolver: CatalogReferenceResolver?, owner: CatalogViewModel? = nil) {
        keys = []; readRows = []; self.draft = draft; self.session = session; self.resolver = resolver; overrides = [:]
        convention = draft.namingConvention; style = draft.namingStyle; duplicateKeyCounts = [:]; store = KeychainSupplierCredentialStore(); makeClient = { makeSupplierClient($0) }
        suggest = nil; checker = nil; self.owner = owner
    }

    /// Open: the read and the rail check; the suppliers are asked only by Enhance (owner 2026-11-15). The page is usable from the first frame (the loaded page's row seeds `rows`).
    /// Draft mode: the catalog the draft's row is inspected with, then the rail check.
    func start(enhance: Bool = false) {
        if let draft {
            Task { [weak self] in
                guard let self else { return }
                if draft.catalog == nil { draft.catalog = await session.definition() }
                if !closed { checkRail() }
            }
            return
        }
        Task { [weak self] in await self?.reRead(); if enhance { self?.enhance() } }
    }
    /// U4: the text fields' unsent edits, by field id (each `CommitField` registers while it is on screen).
    @ObservationIgnored public var pendingFlushes: [String: @MainActor () async -> Bool] = [:]
    /// Back: sends every field's unsent text and waits for the commit in flight, so a typed edit is never dropped by `close()`.
    /// False at the first failed flush: that field keeps its typed text and `operationError` stays (the page must not close).
    /// B1851: one flush in flight; a second Back (Esc twice) awaits it and gets its answer, so it cannot close the page mid-commit.
    public func flushPending() async -> Bool {
        if let flushing { return await flushing.value }
        let task = Task { @MainActor in
            while isMutating, !closed { try? await Task.sleep(nanoseconds: 10_000_000) }
            for flush in pendingFlushes.values { if !(await flush()) { return false } }
            return true
        }
        flushing = task
        let ok = await task.value
        flushing = nil
        return ok
    }
    @ObservationIgnored private var flushing: Task<Bool, Never>?
    /// Stops every task; a late answer, read or check is dropped.
    func close() {
        closed = true; readGeneration += 1; fetchGeneration += 1; checkGeneration += 1
        fetchTask?.cancel(); checkTask?.cancel(); picker?.cancel(); picker = nil; isFetching = false
        clearAI()
    }
    /// Findings and the model's suggestions go with the proposals they were made for; a check or ask still running is dropped.
    private func clearAI() {
        valuesGeneration += 1; suggestGeneration += 1
        findings = nil; checkedByRulesOnly = false; isCheckingValues = false; isSuggesting = false; suggestedByRulesOnly = false; suggestions = [:]
    }
    /// A content change published by the session (another window, undo, redo): read again unless this page's own commit published it.
    func contentChanged(_ snapshot: CatalogSnapshot) {
        guard draft == nil, !closed, !isMutating, snapshot != readSnapshot else { return }
        Task { [weak self] in await self?.reRead() }
    }
    /// Another writer changed `tables` (an action probe moved their revisions, the snapshot stays): read again if they hold a record.
    func tablesChanged(_ tables: [CatalogTable]) {
        guard draft == nil, !closed, keys.contains(where: { key in tables.contains { $0.schema == key.schema && $0.name == key.table } }) else { return }
        if isMutating { tablesChangedWhileMutating = true; return }
        Task { [weak self] in await self?.reRead() }
    }
    /// A granted library folder: the rail and the picker check against it.
    func setResolver(_ resolver: CatalogReferenceResolver?) { self.resolver = resolver; checkRail(); picker?.recheck() }

    // MARK: Read

    /// Reads the records again (one statement), then rebuilds what derives from them: after an Enhance a changed link list fetches the suppliers again (a stale
    /// answer is dropped), else the proposals are rebuilt over the new values; before one only the links are listed. The rail checks again. No record left: the page closes.
    public func reRead() async {
        guard draft == nil else { return }
        readGeneration += 1
        let run = readGeneration
        do {
            let snapshot = await session.summary().snapshot
            let fresh = try await session.inspect(keys, duplicateKeyCounts: duplicateKeyCounts)
            guard !closed, run == readGeneration else { return }
            readSnapshot = snapshot
            guard !fresh.isEmpty else { missing(); return }
            let relinked = fetchGeneration > 0 && Self.linkKey(fresh[0]) != rows.first.map(Self.linkKey)
            readRows = fresh
            if isMulti { suppliers = []; checkRail(); picker?.recheck(); return }
            if fetchGeneration == 0 { suppliers = ComponentSuppliers.set(fresh[0].record, table: SupplierSync.table(fresh[0]), labels: SupplierSync.labels(fresh[0]), defaultOrder: []) }
            if relinked { fetch(keepChoices: true) } else { refreshProposals() }
            checkRail()
            picker?.recheck()
        } catch CatalogError.missingRecord {
            if !closed, run == readGeneration { missing() }
        } catch { if !closed, run == readGeneration { operationError = String(describing: error) } }
    }
    private func missing() {
        operationError = "The record no longer exists."
        if let owner { owner.operationError = operationError; owner.closeComponent() } else { close() }
    }
    private static func linkKey(_ row: CatalogInspection) -> [String] {
        SupplierPair.links(row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)).map { $0.supplier + "\u{0}" + $0.number }
    }

    /// One resolver batch and one check of `rows` for the rail; the previous result stays until the new one is in.
    private func checkRail() {
        checkTask?.cancel(); checkGeneration += 1
        guard let resolver, !rows.isEmpty else { check = nil; resolutions = []; return }
        let run = checkGeneration, rows = rows
        checkTask = Task { [weak self] in
            do {
                let resolved = try await resolver.resolve(rows.flatMap(\.references))
                let result = try await CatalogCompatibility.check(rows, resolver: resolver)
                guard let self, !closed, run == checkGeneration else { return }
                resolutions = resolved; check = result
            } catch is CancellationError {
            } catch { if let self, !closed, run == checkGeneration { operationError = String(describing: error) } }
        }
    }

    // MARK: Suppliers

    /// Q8 for 6a: every linked supplier plus the credentialed unlinked ones, in set order (`ComponentSuppliers.fetch`, `.all`); the credentialed providers come
    /// in `SupplierProvider` order (as `SupplierSync`). Each answer lands in `suppliers` and the proposals as it arrives. A newer fetch,
    /// a re-read that changes the links or `close` drops the answers of this one.
    /// `keepChoices` (a link change's re-fetch): the staged ticks, picks and Store in choices carry over to the rebuilt proposals.
    public func fetch(keepChoices: Bool = false) {
        fetchTask?.cancel(); fetchGeneration += 1
        staged = keepChoices ? enrichment ?? staged : nil
        guard draft == nil, !isMulti, !closed, let row = rows.first else { return }
        let run = fetchGeneration, store = store, makeClient = makeClient
        let mpn = SupplierSync.mpn(row, overrides) ?? "", footprints = SupplierSync.footprints(row)
        let record = row.record, table = SupplierSync.table(row), labels = SupplierSync.labels(row)
        suppliers = ComponentSuppliers.set(record, table: table, labels: labels, defaultOrder: [])
        proposalsDropped = false; enrichment = nil; isFetching = true; end = nil; clearAI()
        fetchTask = Task { [weak self] in
            let clients: [any SupplierClient]
            do { clients = try await Task.detached { try store.all().map(makeClient) }.value } catch {
                self?.finishFetch(run, .finished, SupplierLookup.text(error)); return
            }
            guard let self, run == fetchGeneration else { return }
            let set = ComponentSuppliers.set(record, table: table, labels: labels, defaultOrder: clients.map(\.provider))
            suppliers = set
            let client: @Sendable (SupplierProvider) -> (any SupplierClient)? = { provider in clients.first { $0.provider == provider } }
            let result = await ComponentSuppliers.fetch(set, mpn: mpn, footprints: footprints, mode: .all, client: client) { [weak self] entry in
                await self?.arrived(entry, run)
            }
            finishFetch(run, result.end, nil)
        }
    }
    /// Enhance: asks the suppliers (`fetch`), then maps their fields (`suggestMapping`, from `finishFetch`). Nothing is written until Apply.
    /// Multi mode: the several-components page (6b) takes over the same keys with its run (per-record lookups, one review table, Update in one apply).
    /// The hand-off sends the typed text first (as Back does); a failed send keeps the page.
    public func enhance() {
        guard isMulti else { return fetch() }
        Task { [weak self] in if let self, await flushPending() { owner?.openComponent(keys: keys, enhance: true) } }
    }
    /// Stop: the request in flight is dropped (its entry goes back to not asked); what arrived stays.
    public func stop() { fetchTask?.cancel() }
    private func arrived(_ entry: SupplierEntry, _ run: Int) {
        guard !closed, run == fetchGeneration, suppliers.indices.contains(entry.id) else { return }
        let had = suppliers[entry.id].part
        suppliers[entry.id] = entry
        if had != entry.part { refreshProposals() }
    }
    private func finishFetch(_ run: Int, _ end: ComponentSuppliers.End, _ message: String?) {
        guard !closed, run == fetchGeneration else { return }
        isFetching = false; self.end = end
        if let message { operationError = message }
        // Enhance (owner 2026-11-15): the field mapping (name rule, then the model where there is one) runs over what came back. No value check.
        if end != .cancelled, enrichment != nil { Task { [weak self] in await self?.suggestMapping() } }
    }
    /// The parts the proposals resolve over, in set order: the hits, else the first answered candidate search's settled part (`SupplierSync`'s rule).
    public var parts: [SupplierPart] {
        let hits = suppliers.filter { $0.state == .foundByNumber || $0.state == .foundByMPN }.compactMap(\.part)
        return hits.isEmpty ? suppliers.first { $0.state == .candidates }?.part.map { [$0] } ?? [] : hits
    }
    private func refreshProposals() {
        guard !proposalsDropped, let row = rows.first else { return }
        enrichment = ComponentSuppliers.enrichment(parts, record: row.record, table: SupplierSync.table(row), mappings: CatalogViewModel.explicitMappings(row),
                                                   overrides: overrides, convention: convention, style: style, today: today, previous: enrichment ?? staged)
        // A later supplier's answer rebuilds the rows: the model's suggestions are put back (a rejected or saved key stays out, `SupplierFieldStep.suggest`).
        if !suggestions.isEmpty { enrichment?.suggest(suggestions) }
        // Design 2.4: Apply never writes the supplier link or any pair column (the Links section's Add does): those rows are held.
        let names = row.columns.map(\.name), labels = SupplierSync.labels(row)
        enrichment?.held = Set(SupplierPair.pairs(names, labels: labels).flatMap { [$0.supplier, $0.number] } + DocumentPair.pairs(names, labels: labels).flatMap { [$0.description, $0.url] }
                               + [SupplierField.supplierName.rawValue, Self.linkField])
    }
    private static let linkField = SupplierField.supplierPartNumber.rawValue

    // MARK: Component AI (D4): both only inform; nothing is written until Apply

    /// ponytail: no UI runs it since Enhance (owner 2026-11-15, mapping only); kept with its tests, delete with `SupplierValueCheck` if it stays unused.
    /// Check values: the rules' differences (a value against the database, suppliers among themselves) first, then one model call over those rows. Findings are not
    /// refreshed as later answers arrive: run it again. Never writes, ticks or picks.
    public func checkValues(automatic: Bool = false) async {
        guard !closed, let enrichment else { return }
        valuesGeneration += 1
        let run = valuesGeneration
        isCheckingValues = true
        let questions = SupplierValueCheck.questions(enrichment.rows, sources: enrichment.parts.map(\.provider.title))
        let result = await SupplierValueCheck.run(questions, checker: checker)
        guard !closed, run == valuesGeneration else { return }
        isCheckingValues = false
        // The automatic run shows nothing unless the model ran (design 0); the rules-only result is dropped.
        if automatic && result.rulesOnly { return }
        findings = result.findings; checkedByRulesOnly = result.rulesOnly
    }
    /// Q11 per supplier: one model call per found part (its own provider's field names) over the step's writable columns, merged (the earlier part wins per name),
    /// kept on the page and applied as Suggested rows, unticked until the user ticks them or `acceptAllSuggestions`. Without a model only the name rule's suggestions exist.
    public func suggestMapping() async {
        guard !closed, let enrichment else { return }
        guard let suggest else { suggestedByRulesOnly = true; return }
        suggestGeneration += 1
        let run = suggestGeneration
        isSuggesting = true; suggestedByRulesOnly = false
        let columns = enrichment.step.suggestionInput?.columns ?? []
        var merged: [String: String] = [:], ran = false
        for part in enrichment.parts {
            let answer = await suggest(SupplierField.suggestionFields(part), columns)
            guard !closed, run == suggestGeneration else { return }
            if let answer { ran = true; merged.merge(answer) { first, _ in first } }
        }
        // Every answer nil: the model did not run (unavailable, off, refusal), the band says so.
        suggestions = merged; isSuggesting = false; suggestedByRulesOnly = !ran
        self.enrichment?.suggest(merged)
    }
    /// The band's Accept all: ticks every suggested row that can be ticked. Saved (with its mapping) only by `apply()`.
    public func acceptAllSuggestions() {
        for row in enrichment?.rows ?? [] where row.suggested && row.tickable { setTicked(true, for: row.id) }
    }

    // MARK: Proposals (Q1: staged until Apply)

    public func setTicked(_ on: Bool, for id: String) { if id != Self.linkField { enrichment?.setTicked(on, for: id) } }
    /// Q12: the row takes its value from `parts[source]` (nil: the first in order).
    public func pick(_ source: Int?, for id: String) { enrichment?.pick(source, for: id) }
    /// Store in: an existing column, or nil for none.
    public func setColumn(_ column: String?, for id: String) { enrichment?.setColumn(column, for: id) }
    /// Store in > New column (`SupplierEnrichment.storeInNewColumn`); its name, nil when the table has a column of that name.
    @discardableResult public func storeInNewColumn(_ id: String) -> String? {
        guard let row = rows.first else { return nil }
        return enrichment?.storeInNewColumn(id, table: SupplierSync.table(row))
    }
    /// Store in > Split into 2 new columns (`into` nil) or into existing columns (`SupplierEnrichment.splitRange`).
    @discardableResult public func splitRange(_ id: String, into columns: (min: String?, max: String?)? = nil) -> Bool {
        guard let row = rows.first else { return false }
        return enrichment?.splitRange(id, table: SupplierSync.table(row), into: columns) ?? false
    }
    /// Cancel: the proposals go until the next fetch (a fetch still running is stopped).
    public func cancelProposals() { stop(); proposalsDropped = true; enrichment = nil; staged = nil; clearAI() }
    /// The footer: values to write and the suggested columns to review (Apply never writes a supplier link, `refreshProposals`).
    public var footer: (values: Int, suggestions: Int) {
        let rows = enrichment?.rows ?? []
        return (rows.filter(\.writes).count, rows.filter { $0.suggested && !(enrichment?.isHeld($0.id, $0.column) ?? false) }.count)
    }
    /// Apply n values (Q1): `ComponentSuppliers.apply` (mapping save, new columns, one value transaction). Applied or nothing: the proposals go and the
    /// page re-reads; refused: they stay with the reason; a step after the mapping save failed: the page re-reads and says why.
    public func apply() async {
        guard draft == nil, !isMutating, !closed, owner?.canEdit ?? true, let row = rows.first, let enrichment else { return }
        isMutating = true; defer { isMutating = false }
        let result = await ComponentSuppliers.apply([(row.record, enrichment)], table: SupplierSync.table(row), session: session) { [weak self] mapping in
            try await self?.saveMapping(mapping)
        }
        switch result {
        case .applied, .nothing: proposalsDropped = true; self.enrichment = nil; staged = nil; clearAI(); operationError = nil; await reRead()
        case let .refused(message): operationError = message
        case let .reRead(message): await reRead(); operationError = message
        }
    }
    private func saveMapping(_ changes: [String: String?]) async throws {
        if let owner { overrides = try await owner.saveSupplierMapping(changes) } else { for (key, value) in changes { overrides[key] = value } }
    }

    // MARK: Direct edits (Q1: one transaction and one undo step each)

    /// Each step is one `apply` (an add-column step alone: a history barrier), then the page re-reads; a refusal stops, says why and re-reads.
    @discardableResult private func commit(_ steps: [[CatalogEdit]], label: String) async -> Bool {
        let steps = steps.filter { !$0.isEmpty }
        guard !steps.isEmpty, !closed, owner?.canEdit ?? true else { return false }
        if let draft { return write(steps, into: draft) }
        // ponytail: no queue; a gesture made while another change is saved is refused with a message (a queue if that proves common on SQL Server).
        guard !isMutating else { operationError = "Another change is being saved; try again."; return false }
        isMutating = true; defer { isMutating = false }
        var done = true
        do { for step in steps { _ = try await session.apply(step, label: label) }; operationError = nil }
        catch { operationError = String(describing: error); done = false }
        await reRead()
        return done
    }
    /// Draft mode: the steps land in the draft's fields (no session statement; Create writes them as one add). An emptied cell holds NULL when the column
    /// is nullable, else "" (a NOT NULL int column refuses: "" is no int32 and Create would fail). An association sets the slot's item and path fields.
    private func write(_ steps: [[CatalogEdit]], into draft: CatalogDraft) -> Bool {
        let columns = draft.table.columns, references = rows.first?.references
        for edit in steps.joined() {
            switch edit {
            case let .edit(_, prior, cells) where cells.count == columns.count && prior.count == columns.count:
                for index in cells.indices where cells[index] != prior[index] {
                    if cells[index] == .null, !columns[index].nullable, columns[index].type == "int" {
                        operationError = "\(columns[index].name): enter an int32 value"; return false
                    }
                    draft.nulls[index] = cells[index] == .null && columns[index].nullable
                    draft.text[index] = cells[index] == .null ? "" : cells[index].display
                }
            case let .association(_, _, kind, index, path, item):
                guard let slot = draft.models.first(where: { $0.kind == kind && $0.slot == index }) else {
                    operationError = "The table maps no \(kind == .symbol ? "symbol" : "footprint \(index)") columns."; return false
                }
                draft.set(path: path.text ?? "", item: item.text ?? "", for: slot)
            default:
                // ponytail: a step that adds columns (no free Supplier or ComponentLink pair) is refused; the record's page adds them after Create.
                operationError = "New columns are added on the record's page after \(draft.isAdding ? "Create" : "Save")."; return false
            }
        }
        operationError = nil
        // The rail checks again only when a symbol or footprint changed (a field commits on every keystroke in a draft).
        if rows.first?.references != references { checkRail() }
        return true
    }
    /// Multi mode: `change` is asked per record. Pair columns a record needs are added first (their own apply, a history barrier), then the records are
    /// read again (one statement): a record changed or gone since the page showed it is skipped and named in `operationError`, never overwritten; every
    /// other change is ONE apply (one transaction, one undo step), whose prior cells still refuse a change landing in between. Then the page re-reads.
    @discardableResult private func commitEach(label: String, _ change: (CatalogInspection) -> SupplierPair.LinkChange?) async -> Bool {
        guard !closed, owner?.canEdit ?? true else { return false }
        guard !isMutating else { operationError = "Another change is being saved; try again."; return false }
        isMutating = true; defer { isMutating = false }
        let shown = rows, before = Dictionary(shown.map { ($0.record.key, $0.record.cells) }) { first, _ in first }
        var done = true
        do {
            for row in shown { if let columns = change(row)?.addColumns, !columns.isEmpty { _ = try await session.apply(columns, label: label); break } }
            let fresh = try await session.inspect(keys, duplicateKeyCounts: duplicateKeyCounts)
            var edits: [CatalogEdit] = [], skipped = shown.filter { row in !fresh.contains { $0.record.key == row.record.key } }.map(CatalogViewModel.recordKey)
            for row in fresh {
                guard let next = change(row) else { continue }
                // New pair columns append (NULL in every row): the cells shown are a prefix of the fresh ones when nobody else wrote.
                // A row that still needs columns now (another writer took its last free pair) is named, never dropped silently.
                guard next.addColumns.isEmpty, let cells = before[row.record.key], Array(row.record.cells.prefix(cells.count)) == cells, let edit = next.edit
                else { skipped.append(CatalogViewModel.recordKey(row)); continue }
                edits.append(edit)
            }
            if !edits.isEmpty { _ = try await session.apply(edits, label: label) }
            operationError = skipped.isEmpty ? nil
                : "\(skipped.count) of \(shown.count) records changed since they were shown and were not written: \(skipped.joined(separator: ", ")). Check them and edit again."
        } catch { operationError = String(describing: error); done = false }
        await reRead()
        return done
    }
    /// A database value typed in the sheet, the key column's too (the backend refuses a duplicate key); nil writes NULL. An int column takes an int32.
    /// Multi mode: every record takes the value (the key column is refused: each record keeps its own).
    @discardableResult public func setValue(_ text: String?, column: String) async -> Bool {
        guard let row = rows.first, let index = row.columns.firstIndex(where: { $0.name == column }) else { return false }
        if let text, row.columns[index].isDate, !CatalogColumn.isISODate(text) { operationError = "\(column): expected a date as yyyy-mm-dd"; return false }
        let new: CatalogCell
        if let text, row.columns[index].type == "int" {
            guard let value = Int32(text) else { operationError = "\(column): enter an int32 value"; return false }
            new = .integer(value)
        } else { new = text.map(CatalogCell.text) ?? .null }
        if isMulti {
            guard !row.mapped.contains(where: { $0.column == column && $0.isKey }) else { operationError = "Each record keeps its own key: edit it on one record."; return false }
            return await commitEach(label: "Edit \(column)") { row in
                guard row.record.cells[index] != new else { return nil }
                var cells = row.record.cells
                cells[index] = new
                return .init(addColumns: [], edit: .edit(key: row.record.key, prior: row.record.cells, cells: cells))
            }
        }
        var cells = row.record.cells
        cells[index] = new
        guard cells != row.record.cells else { return true }
        return await commit([[.edit(key: row.record.key, prior: row.record.cells, cells: cells)]], label: "Edit \(column)")
    }
    /// Change symbol / footprint: one `.association` per record, one apply call.
    @discardableResult public func setAssociation(kind: CatalogLibraryReference.Kind, index: Int, path: String, item: String) async -> Bool {
        let label = kind == .symbol ? "Change symbol" : "Change footprint"
        if isMulti {
            return await commitEach(label: label) { .init(addColumns: [], edit: .association(key: $0.record.key, prior: $0.record.cells, kind: kind, index: index, path: .text(path), item: .text(item))) }
        }
        return await commit([rows.map { .association(key: $0.record.key, prior: $0.record.cells, kind: kind, index: index, path: .text(path), item: .text(item)) }], label: label)
    }

    // Supplier links (`SupplierPair`): `index` is into `SupplierPair.links`, the sheet's `links`.

    /// Fills the first free pair; with none free, adds the next pair's two columns first (their own apply).
    /// Multi mode: added to every record that does not hold the same supplier and number yet.
    @discardableResult public func addLink(supplier: String, number: String) async -> Bool {
        guard let row = rows.first else { return false }
        if isMulti {
            return await commitEach(label: "Add supplier link") { row in
                let table = SupplierSync.table(row), labels = SupplierSync.labels(row)
                guard !SupplierPair.links(row.record, table: table, labels: labels).contains(where: { $0.supplier == supplier && $0.number == number }) else { return nil }
                return SupplierPair.add(supplier: supplier, number: number, to: row.record, table: table, labels: labels)
            }
        }
        let change = SupplierPair.add(supplier: supplier, number: number, to: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row))
        return await commit([change.addColumns, change.edit.map { [$0] } ?? []], label: "Add supplier link")
    }
    /// Multi mode: `index` is into the sheet's union of links; the link is removed from every record that holds it.
    @discardableResult public func removeLink(at index: Int) async -> Bool {
        if isMulti {
            guard let link = sheet?.links.first(where: { $0.id == index }) else { return false }
            return await commitEach(label: "Remove supplier link") { row in
                let table = SupplierSync.table(row), labels = SupplierSync.labels(row)
                guard let at = SupplierPair.links(row.record, table: table, labels: labels).firstIndex(where: { $0.supplier == link.supplier && $0.number == link.number }) else { return nil }
                return .init(addColumns: [], edit: SupplierPair.remove(at: at, from: row.record, table: table, labels: labels))
            }
        }
        guard let row = rows.first, let edit = SupplierPair.remove(at: index, from: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)) else { return false }
        return await commit([[edit]], label: "Remove supplier link")
    }
    /// Up (`to: from - 1`), Down, or a drag's target index. Not in multi mode (each record has its own order).
    @discardableResult public func moveLink(from: Int, to: Int) async -> Bool {
        guard !isMulti, let row = rows.first, let edit = SupplierPair.move(from: from, to: to, in: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)) else { return false }
        return await commit([[edit]], label: "Move supplier link")
    }
    /// A link's supplier part number, typed in its row. Not in multi mode (remove the link and add the new one).
    @discardableResult public func setLinkNumber(_ index: Int, _ number: String) async -> Bool {
        guard !isMulti, let row = rows.first else { return false }
        func empty(_ column: String) -> Bool { row.columns.firstIndex { $0.name == column }.map { [.null, .text("")].contains(row.record.cells[$0]) } ?? true }
        let used = SupplierPair.pairs(row.columns.map(\.name), labels: SupplierSync.labels(row)).filter { !empty($0.supplier) || !empty($0.number) }
        guard used.indices.contains(index) else { return false }
        return await setValue(number, column: used[index].number)
    }

    // Documents (DF-970): `DocumentPair`.

    /// Multi mode: added to every record that holds no ComponentLink pair with that URL yet.
    @discardableResult public func addDocument(description: String, url: String) async -> Bool {
        guard let row = rows.first else { return false }
        if isMulti { return await commitEach(label: "Add document") { Self.documentChange($0, description: description, url: url, datasheet: nil) } }
        let change = DocumentPair.add(description: description, url: url, to: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row))
        return await commit([change.addColumns, change.edit.map { [$0] } ?? []], label: "Add document")
    }
    /// Multi mode, one record: the Datasheet column when `datasheet` names it and it is empty, else a ComponentLink pair (nil when one holds `url`).
    private static func documentChange(_ row: CatalogInspection, description: String, url: String, datasheet: String?) -> SupplierPair.LinkChange? {
        let table = SupplierSync.table(row), labels = SupplierSync.labels(row), names = row.columns.map(\.name)
        func text(_ column: String) -> String { names.firstIndex(of: column).flatMap { row.record.cells[$0].text } ?? "" }
        if let datasheet, let index = names.firstIndex(of: datasheet), text(datasheet).isEmpty {
            var cells = row.record.cells
            cells[index] = .text(url)
            return .init(addColumns: [], edit: .edit(key: row.record.key, prior: row.record.cells, cells: cells))
        }
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        guard !DocumentPair.pairs(names, labels: labels).contains(where: { text($0.url).trimmingCharacters(in: .whitespaces) == trimmed }),
              datasheet.map({ text($0).trimmingCharacters(in: .whitespaces) != trimmed }) ?? true else { return nil }
        return DocumentPair.add(description: description, url: url, to: row.record, table: table, labels: labels)
    }
    /// Clears ComponentLink pair `n`; the later pairs stay in place.
    @discardableResult public func clearDocument(_ n: String) async -> Bool {
        guard !isMulti, let row = rows.first, let edit = DocumentPair.clear(n, in: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)) else { return false }
        return await commit([[edit]], label: "Remove document")
    }
    /// The sheet's remove: a ComponentLink pair (`clearDocument`), or in multi mode a shared document, cleared in every record whose first pair holds
    /// that description and URL.
    @discardableResult public func removeDocument(_ document: ComponentSheet.Document) async -> Bool {
        switch document.kind {
        case let .link(n): return await clearDocument(n)
        case .shared:
            return await commitEach(label: "Remove document") { row in
                let table = SupplierSync.table(row), labels = SupplierSync.labels(row), names = row.columns.map(\.name)
                func text(_ column: String) -> String? { names.firstIndex(of: column).flatMap { row.record.cells[$0].text }.flatMap { $0.isEmpty ? nil : $0 } }
                // ponytail: one pair per record (the first match); a record holding the same document twice keeps the other copy.
                guard let pair = DocumentPair.pairs(names, labels: labels).first(where: { text($0.description) == document.description && text($0.url) == document.url }) else { return nil }
                return .init(addColumns: [], edit: DocumentPair.clear(pair.n, in: row.record, table: table, labels: labels))
            }
        case .datasheet, .suggested: return false
        }
    }
    /// Rewrites ComponentLink pair `n`'s description and/or URL (nil keeps it) as one edit. Not in multi mode (remove the document and add the new one).
    @discardableResult public func setDocument(_ n: String, description: String? = nil, url: String? = nil) async -> Bool {
        guard !isMulti, let row = rows.first, let edit = DocumentPair.set(n, description: description, url: url, in: row.record, table: SupplierSync.table(row), labels: SupplierSync.labels(row)) else { return false }
        return await commit([[edit]], label: "Edit document")
    }
    /// A suggested datasheet commits at once: into the Datasheet column when it is empty, else a new ComponentLink pair described "<Provider> datasheet".
    @discardableResult public func addSuggested(url: String, provider: SupplierProvider) async -> Bool {
        await addDatasheet(url: url, description: "\(provider.title) datasheet")
    }
    /// The Add form's commit: a Datasheet goes to the empty Datasheet column (as `addSuggested`), every other kind to a ComponentLink pair described by its kind.
    @discardableResult public func addDocument(kind: DocumentKind, other: String, url: String) async -> Bool {
        kind == .datasheet ? await addDatasheet(url: url, description: kind.title) : await addDocument(description: kind.description(other: other), url: url)
    }
    private func addDatasheet(url: String, description: String) async -> Bool {
        if isMulti { return await commitEach(label: "Add document") { Self.documentChange($0, description: description, url: url, datasheet: datasheetColumn) } }
        if let row = rows.first, let column = CatalogRoles.bindings(row.mapped).first(where: { $0.role == .datasheet })?.column,
           [CatalogCell.null, .text("")].contains(row.mapped.first { $0.column == column }?.value ?? .null) {
            return await setValue(url, column: column)
        }
        return await addDocument(description: description, url: url)
    }

    // MARK: Picker

    /// Change symbol / footprint for association slot `slot` (the symbol is slot 0).
    public func openPicker(_ kind: CatalogLibraryReference.Kind, slot: Int) {
        picker?.cancel()
        guard !closed else { return }
        let picker = ComponentPicker(kind: kind, slot: slot, session: session, resolver: { [weak self] in self?.resolver }, rows: { [weak self] in self?.rows ?? [] }, commit: { [weak self] candidate in
            guard let self, await self.setAssociation(kind: kind, index: slot, path: candidate.path, item: candidate.item) else { return false }
            self.closePicker(); return true
        })
        self.picker = picker
        picker.start()
    }
    public func closePicker() { picker?.cancel(); picker = nil }

    // MARK: Derived (the view renders these)

    /// Multi mode: "N components" and the manufacturer and description every record shares (else nil).
    public var identity: Identity? {
        guard isMulti, !rows.isEmpty else { return rows.first.map(Self.identity) }
        let all = rows.map(Self.identity)
        func common(_ value: (Identity) -> String?) -> String? { Set(all.map(value)).count == 1 ? value(all[0]) : nil }
        return Identity(key: "\(rows.count) components", mpn: nil, manufacturer: common(\.manufacturer), description: common(\.description))
    }
    /// Multi mode: the records hold different values in `column` (the sheet and the thumbnail show Multiple).
    public func differs(_ column: String) -> Bool {
        guard rows.count > 1, let index = rows[0].columns.firstIndex(where: { $0.name == column }) else { return false }
        return rows.dropFirst().contains { $0.record.cells[index] != rows[0].record.cells[index] }
    }
    /// The key and the role-bound MPN, manufacturer and description of a record (the page's bar and the Records bar).
    public static func identity(_ row: CatalogInspection) -> Identity {
        let bindings = CatalogRoles.bindings(row.mapped)
        func text(_ role: CatalogRole) -> String? { bindings.first { $0.role == role }?.value(in: row).flatMap { $0 == .null || $0 == .text("") ? nil : $0.display } }
        return Identity(key: CatalogViewModel.recordKey(row), mpn: text(.manufacturerPartNumber), manufacturer: text(.manufacturer), description: text(.description))
    }
    /// Apply is possible: the library is editable, nothing is being written and at least one value is ticked (the Apply command's enablement).
    public var canApply: Bool { (owner?.canEdit ?? true) && !isMutating && footer.values > 0 }
    /// The library's names are Swiftium's: a quantity column holds one value, so a range has no whole new column.
    public var isSwiftiumConvention: Bool { convention == .swiftium }
    /// Suppliers that answered (neither waiting nor asked yet), for the bar.
    public var answered: Int { suppliers.filter { $0.state != .notAsked && $0.state != .asked }.count }
    /// The Datasheet role's column (the sheet's Datasheet row clears it through `setValue(nil, column:)`); nil when the table binds none.
    public var datasheetColumn: String? { rows.first.flatMap { CatalogRoles.bindings($0.mapped).first { $0.role == .datasheet }?.column } }
    /// The Thumbnail column (`CatalogInspection.thumbnailColumn`); nil when the table has none (the rail then shows no control).
    public var thumbnailColumn: String? { rows.first?.thumbnailColumn }
    /// The record's thumbnail cell as stored; nil when empty or NULL.
    public var thumbnail: String? {
        guard let row = rows.first, let name = row.thumbnailColumn, let index = row.columns.firstIndex(where: { $0.name == name }) else { return nil }
        let cell = row.record.cells[index]
        let value = cell.display.trimmingCharacters(in: .whitespacesAndNewlines)
        return cell == .null || value.isEmpty ? nil : value
    }
    /// A supplier picture to offer: the draft's picked part, else the first answered part with one.
    public var supplierPhoto: String? { ((draft?.part.map { [$0] } ?? []) + parts).compactMap(\.photoURL).first }
    /// Sets (text) or clears (nil) the thumbnail cell; false when the table has no Thumbnail column.
    @discardableResult public func setThumbnail(_ text: String?) async -> Bool {
        guard let column = thumbnailColumn, let info = rows.first?.columns.first(where: { $0.name == column }) else { return false }
        return await setValue(text ?? (info.nullable ? nil : ""), column: column)
    }
    /// The rail's cards: the symbol and every non-empty footprint slot, in reference order.
    public var slots: [Slot] {
        guard let row = rows.first else { return [] }
        let record = check?.records.first { $0.key == row.record.key }
        func passes(_ footprint: CatalogFootprintCheck?) -> String? {
            guard let footprint, footprint.status == .ok, !footprint.matrix.isEmpty else { return nil }
            return "Check passes: \(footprint.matrix.reduce(0) { $0 + $1.pins.count }) pins ↔ \(footprint.matrix.count) pads"
        }
        // A draft offers its first empty footprint slot, and so does a saved record without any footprint: Change… is how one is chosen (owner
        // 2026-11-22: after Create the saved record had no footprint card).
        var offersEmpty = draft != nil || !row.references.contains { $0.kind == .footprint && !CatalogResolution.isEmptyFootprint($0) }
        return row.references.enumerated().compactMap { position, reference in
            if reference.kind == .footprint, CatalogResolution.isEmptyFootprint(reference) {
                // Multi mode: a slot only the other records hold is shown too (as Multiple, below).
                let heldByOthers = rows.dropFirst().contains { $0.references.contains { $0.kind == reference.kind && $0.index == reference.index && !CatalogResolution.isEmptyFootprint($0) } }
                guard offersEmpty || heldByOthers else { return nil }
                offersEmpty = false
            }
            let resolution = resolutions.indices.contains(position) && resolutions[position].reference == reference ? resolutions[position] : nil
            let multiple = rows.dropFirst().contains { other in
                other.references.first { $0.kind == reference.kind && $0.index == reference.index }.map { $0.item != reference.item || $0.path != reference.path } ?? true
            }
            if reference.kind == .symbol {
                return Slot(kind: .symbol, index: reference.index, item: reference.item, library: reference.path, resolution: resolution, entry: record?.symbol,
                            status: record.map { $0.reasons.isEmpty ? .ok : .error }, line: record.flatMap { $0.reasons.first ?? passes($0.primaryFootprint) },
                            matrix: [], reasons: record?.reasons ?? [], pads: [], isMultiple: multiple)
            }
            let footprint = record?.footprints.first { $0.index == reference.index }
            let pads = footprint?.entry.flatMap { entry in
                check?.footprintRoles.first { $0.entry.source == entry.source && $0.entry.embeddedPath == entry.embeddedPath && $0.entry.index == entry.index }?.pads
            } ?? []
            return Slot(kind: .footprint, index: reference.index, item: reference.item, library: reference.path, resolution: resolution, entry: footprint?.entry,
                        status: footprint?.status, line: record.flatMap { record in passes(footprint) ?? (record.reasons + (footprint?.reasons ?? [])).first },
                        matrix: footprint?.matrix ?? [], reasons: footprint?.reasons ?? [], pads: pads, isMultiple: multiple)
        }
    }
    /// The worst footprint slot whose check is not ok: the record editor's "Create anyway" reason (error) or its review note; nil when every check passes.
    public var footprintIssue: Slot? {
        slots.filter { $0.kind == .footprint && $0.status != nil && $0.status != .ok && $0.line != nil }.max { $0.status! < $1.status! }
    }
    /// The sheet of the first record (multi mode: over every record); nil before the first read.
    public var sheet: ComponentSheet? { rows.first.map { ComponentSheet($0, others: Array(rows.dropFirst()), enrichment: enrichment, suppliers: suppliers) } }
}

/// The record sheet of 6a (a value, rebuilt from the inspection, the proposals and the supplier set): columns, supplier attributes with no column,
/// supplier links and documents. The structural columns (`CatalogDraft.isStructural`: library paths and refs) are the rail's; the key column is a row.
public struct ComponentSheet {
    public struct Column: Identifiable {
        /// The database column, and its mapped parameter (brackets trimmed) or its name.
        public let name, title: String
        public let value: CatalogCell
        public let isKey: Bool
        /// A SQL Server DATE column: the field prompts yyyy-mm-dd and offers a date picker.
        public let isDate: Bool
        /// A Supplier n / Supplier Part Number n or ComponentLink n column: the links and documents sections show it too.
        public let isPair: Bool
        /// The supplier proposal for the column: proposed value, state, ticked, tickable, suggested, `source` and `values` (index `sources`), `disagrees`, reason.
        public let proposal: SupplierEnrichment.Row?
        /// Multi mode: the records hold different values (`value` is the first record's; the field shows Multiple).
        public var isMultiple = false
        public var id: String { name }
    }
    /// A supplier attribute no table column holds yet: Store in none, an existing column (`storeIn`), `newColumn`, or a split (`ComponentDetail.splitRange`).
    public struct Attribute: Identifiable {
        public let proposal: SupplierEnrichment.Row
        /// Store in > New column's name; nil when the table already has it.
        public let newColumn: String?
        /// A whole parameter whose value is a range: Store in offers the split into a min and a max column.
        public let isRange: Bool
        /// Split into 2 new columns: their names (`SupplierEnrichment.rangeNames`); nil when no range or the table has either name.
        public let splitColumns: (min: String, max: String)?
        public var id: String { proposal.id }
    }
    public struct Link: Identifiable {
        /// The index in `SupplierPair.links` (the detail's link operations take it).
        public let id: Int
        public let supplier, number: String
        public let entry: SupplierEntry?
        /// Multi mode: not every record holds this link.
        public var isMultiple = false
    }
    public struct Document: Identifiable {
        /// `link(n)`: ComponentLink pair n (`ComponentDetail.clearDocument`); `suggested`: a found part's datasheet the record has nowhere (`addSuggested`);
        /// `shared(i)`: multi mode, the i-th distinct description and URL over the records' pairs (`ComponentDetail.removeDocument`).
        public enum Kind: Equatable { case datasheet, link(String), suggested(SupplierProvider), shared(Int) }
        public let kind: Kind
        public let description, url: String?
        /// Multi mode: the Datasheet values differ (`url` nil), or a shared document not every record holds.
        public var isMultiple = false
        public var id: String {
            switch kind {
            case .datasheet: "datasheet"; case let .link(n): "link-" + n; case let .shared(i): "shared-\(i)"
            case let .suggested(provider): "suggested-" + provider.rawValue + "-" + (url ?? "")
            }
        }
    }
    public let columns: [Column]
    public let attributes: [Attribute]
    public let links: [Link]
    /// The credentialed providers the record has no link to.
    public let unlinked: [SupplierEntry]
    public let documents: [Document]
    /// The provider title of each part the proposals resolve over.
    public let sources: [String]
    /// Store in's existing columns: every sheet column.
    public var storeIn: [String] { columns.map(\.name) }

    /// `others`: the other records of multi mode (same table): a column whose values differ is Multiple, the links and documents are their union.
    init(_ row: CatalogInspection, others: [CatalogInspection] = [], enrichment: SupplierEnrichment?, suppliers: [SupplierEntry]) {
        let table = SupplierSync.table(row), labels = SupplierSync.labels(row), names = row.columns.map(\.name)
        let proposals = enrichment?.rows ?? []
        let pairColumns = Set(SupplierPair.pairs(names, labels: labels).flatMap { [$0.supplier, $0.number] } + DocumentPair.pairs(names, labels: labels).flatMap { [$0.description, $0.url] })
        columns = zip(row.columns, row.record.cells).enumerated().compactMap { index, pair in
            let (column, value) = pair
            let mapped = row.mapped.filter { $0.column == column.name }, isKey = mapped.contains(where: \.isKey)
            let parameter = mapped.first { !CatalogDraft.isStructural($0.parameter) }?.parameter
            guard isKey || parameter != nil || mapped.isEmpty else { return nil }
            return Column(name: column.name, title: (parameter ?? column.name).trimmingCharacters(in: CharacterSet(charactersIn: "[]")), value: value, isKey: isKey, isDate: column.isDate,
                          isPair: pairColumns.contains(column.name), proposal: proposals.first { $0.column == column.name },
                          isMultiple: others.contains { $0.record.cells[index] != value })
        }
        // Design 2.2: an attribute is a row no shown or pair column holds; not the MPN (the lookup key) nor the link pair (the Links section), not a field
        // whose role the record already binds, and not a whole parameter whose min or max row has a column (the split is shown instead).
        let shown = Set(columns.map(\.name)), bound = Set(CatalogRoles.bindings(row.mapped).map(\.role))
        let hidden: Set<String> = [SupplierField.manufacturerPartNumber.rawValue, SupplierField.supplierName.rawValue, SupplierField.supplierPartNumber.rawValue]
        let split = Set(proposals.compactMap { proposal -> String? in
            guard proposal.column != nil, let parameter = SupplierField.parameter(proposal.id), parameter.transform == .min || parameter.transform == .max else { return nil }
            return parameter.name
        })
        func has(_ name: String) -> Bool { table.columns.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        attributes = proposals.filter { proposal in
            (proposal.column.map { !shown.contains($0) && !pairColumns.contains($0) } ?? true) && !hidden.contains(proposal.id)
                && !(SupplierField(rawValue: proposal.id)?.role.map(bound.contains) ?? false)
                && !(SupplierField.parameter(proposal.id).map { $0.transform == .whole && split.contains($0.name) } ?? false)
        }.map { proposal in
            let names = SupplierField.parameter(proposal.id)?.transform == .whole ? enrichment?.rangeNames(proposal) : nil
            return Attribute(proposal: proposal, newColumn: enrichment?.newColumnName(proposal, table: table), isRange: names != nil,
                             splitColumns: names.flatMap { has($0.min) || has($0.max) ? nil : $0 })
        }
        if others.isEmpty {
            links = SupplierPair.links(row.record, table: table, labels: labels).enumerated().map { index, link in
                Link(id: index, supplier: link.supplier, number: link.number, entry: suppliers.first { $0.link == index })
            }
        } else {
            let each = ([row] + others).map { record in SupplierPair.links(record.record, table: table, labels: labels).map { $0.supplier + "\u{0}" + $0.number } }
            var seen = Set<String>(), union: [String] = []
            for name in each.joined() where seen.insert(name).inserted { union.append(name) }
            links = union.enumerated().map { index, name in
                let parts = name.split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
                return Link(id: index, supplier: parts[0], number: parts.count > 1 ? parts[1] : "", entry: nil, isMultiple: each.contains { !$0.contains(name) })
            }
        }
        unlinked = suppliers.filter { $0.link == nil }
        func text(_ column: String) -> String? {
            names.firstIndex(of: column).flatMap { row.record.cells[$0].text }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var documents: [Document] = []
        if let column = CatalogRoles.bindings(row.mapped).first(where: { $0.role == .datasheet })?.column {
            let index = names.firstIndex(of: column), differs = index.map { index in others.contains { $0.record.cells[index] != row.record.cells[index] } } ?? false
            documents.append(Document(kind: .datasheet, description: nil, url: differs ? nil : text(column), isMultiple: differs))
        }
        if others.isEmpty {
            documents += DocumentPair.pairs(names, labels: labels).map { Document(kind: .link($0.n), description: text($0.description), url: text($0.url)) }
        } else {
            let pairs = DocumentPair.pairs(names, labels: labels)
            let each = ([row] + others).map { record in
                pairs.compactMap { pair -> [String?]? in
                    let held = [pair.description, pair.url].map { column in names.firstIndex(of: column).flatMap { record.record.cells[$0].text }.flatMap { $0.isEmpty ? nil : $0 } }
                    return held.allSatisfy { $0 == nil } ? nil : held
                }
            }
            var union: [[String?]] = []
            for held in each.joined() where !union.contains(held) { union.append(held) }
            documents += union.enumerated().map { index, held in
                Document(kind: .shared(index), description: held[0], url: held[1], isMultiple: each.contains { !$0.contains(held) })
            }
        }
        var known = Set(documents.compactMap { $0.url?.trimmingCharacters(in: .whitespaces) })
        for entry in suppliers where entry.state == .foundByNumber || entry.state == .foundByMPN {
            guard let provider = entry.provider, let url = entry.part?.datasheetURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty, known.insert(url).inserted else { continue }
            documents.append(Document(kind: .suggested(provider), description: "\(provider.title) datasheet", url: url))
        }
        self.documents = documents
        sources = enrichment?.parts.map(\.provider.title) ?? []
    }
}

/// `ComponentLink n Description` / `ComponentLink n URL` column pairs (DF-970), pure like `SupplierPair` (same `LinkChange`). A column is named by
/// its DbLib label (else its name) through `ParameterPresentation.componentLink`.
public enum DocumentPair {
    /// The table's pairs in order of n: exactly one Description and one URL column per n.
    public static func pairs(_ columns: [String], labels: [String: String]) -> [(n: String, description: String, url: String)] {
        var found: [String: (descriptions: [String], urls: [String])] = [:]
        for column in columns {
            guard let role = ParameterPresentation.componentLink(labels[column] ?? column) else { continue }
            if role.isURL { found[role.n, default: ([], [])].urls.append(column) } else { found[role.n, default: ([], [])].descriptions.append(column) }
        }
        return found.compactMap { n, pair in pair.descriptions.count == 1 && pair.urls.count == 1 ? (n, pair.descriptions[0], pair.urls[0]) : nil }
            .sorted { (Int($0.n) ?? 0, $0.n) < (Int($1.n) ?? 0, $1.n) }
    }
    /// Fills the first pair with both cells empty; with none free, adds the next pair's two columns (`ComponentLink{n}Description`, `ComponentLink{n}URL`,
    /// n one past the highest, never a name the table has) and fills those.
    public static func add(description: String, url: String, to record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> SupplierPair.LinkChange {
        let names = table.columns.map(\.name)
        guard record.cells.count == names.count, !url.isEmpty else { return .init(addColumns: [], edit: nil) }
        let pairs = pairs(names, labels: labels)
        var prior = record.cells, added: [CatalogEdit] = [], slot: (description: Int, url: Int)
        if let free = pairs.first(where: { empty(record.cells[names.firstIndex(of: $0.description)!]) && empty(record.cells[names.firstIndex(of: $0.url)!]) }) {
            slot = (names.firstIndex(of: free.description)!, names.firstIndex(of: free.url)!)
        } else {
            let taken = Set(names.map { $0.lowercased() })
            var n = pairs.compactMap { Int($0.n) }.max() ?? 0, new: (description: String, url: String)
            repeat { n += 1; new = ("ComponentLink\(n)Description", "ComponentLink\(n)URL") } while taken.contains(new.description.lowercased()) || taken.contains(new.url.lowercased())
            added = [new.description, new.url].map { .addColumn(schema: table.schema, table: table.name, name: $0) }
            prior += [.null, .null]; slot = (prior.count - 2, prior.count - 1)
        }
        var cells = prior
        cells[slot.description] = .text(description); cells[slot.url] = .text(url)
        return .init(addColumns: added, edit: .edit(key: record.key, prior: prior, cells: cells))
    }
    /// Clears pair `n` (NULL, or '' in a NOT NULL column). The later pairs do not move up: a ComponentLink n is not an order, unlike the supplier links.
    public static func clear(_ n: String, in record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> CatalogEdit? {
        let names = table.columns.map(\.name)
        guard record.cells.count == names.count, let pair = pairs(names, labels: labels).first(where: { $0.n == n }) else { return nil }
        var cells = record.cells
        for column in [pair.description, pair.url] {
            let index = names.firstIndex(of: column)!
            if !empty(cells[index]) { cells[index] = table.columns[index].nullable ? .null : .text("") }
        }
        return cells == record.cells ? nil : .edit(key: record.key, prior: record.cells, cells: cells)
    }
    /// Rewrites pair `n`'s description and/or URL (nil keeps the cell); an empty text clears it (NULL, or '' in a NOT NULL column). nil when nothing changes.
    public static func set(_ n: String, description: String?, url: String?, in record: CatalogRecord, table: CatalogTable, labels: [String: String]) -> CatalogEdit? {
        let names = table.columns.map(\.name)
        guard record.cells.count == names.count, let pair = pairs(names, labels: labels).first(where: { $0.n == n }) else { return nil }
        var cells = record.cells
        for (column, text) in [(pair.description, description), (pair.url, url)] {
            guard let text else { continue }
            let index = names.firstIndex(of: column)!
            let new: CatalogCell = text.isEmpty ? (table.columns[index].nullable ? .null : .text("")) : .text(text)
            if !(empty(new) && empty(cells[index])) { cells[index] = new }
        }
        return cells == record.cells ? nil : .edit(key: record.key, prior: record.cells, cells: cells)
    }
    private static func empty(_ cell: CatalogCell) -> Bool { cell == .null || cell == .text("") }
}

/// What a ComponentLink pair is, written as its Description: the labelled kinds write their label, Other writes the typed text.
public enum DocumentKind: CaseIterable, Hashable, Sendable {
    case datasheet, productPage, manufacturerPage, supplierPage, other
    public var title: String {
        switch self { case .datasheet: "Datasheet"; case .productPage: "Product page"; case .manufacturerPage: "Manufacturer page"; case .supplierPage: "Supplier page"; case .other: "Other" }
    }
    /// A description equal to a label (trimmed, case-insensitive) is that kind; anything else (empty too) is Other with its text.
    public static func read(_ description: String?) -> (kind: DocumentKind, other: String) {
        let text = (description ?? "").trimmingCharacters(in: .whitespaces)
        let kind = allCases.first { $0 != .other && $0.title.caseInsensitiveCompare(text) == .orderedSame }
        return (kind ?? .other, kind == nil ? text : "")
    }
    /// The Description cell text for this kind (`other` for Other).
    public func description(other: String) -> String { self == .other ? other.trimmingCharacters(in: .whitespaces) : title }
}
