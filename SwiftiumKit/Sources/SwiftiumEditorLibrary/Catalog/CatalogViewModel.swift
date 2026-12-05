import Foundation
import SwiftiumEditor
import Observation
import os
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// Window-local browser state. Catalog contents/history belong to the app's DocumentStore.
@MainActor @Observable public final class CatalogViewModel {
    public let url: URL
    public let pickedURL: URL
    public let backingCatalogURL: URL?
    /// Told the keys of the records just created (a draft's Create, a series): the Place Part entry selects them when it reopens.
    public var onAdded: (([CatalogRecordKey]) -> Void)?
    public var isDbLib: Bool { url.pathExtension.lowercased() == "dblib" }
    public private(set) var dbLib: DbLibDefinition?
    public private(set) var dbLibIssue: String?
    /// The live session's status for this DbLib (Home's Connection card), else why its connection failed; nil for a bound tab or before a connection.
    public var dbLibLiveStatus: DatabaseConnectionStatus? { editState?.connectionStatus ?? liveFailure }
    /// The last "Test Connection" result of Home; shown beside, never instead of, the state.
    public private(set) var dbLibConnectionCheck: (ok: Bool, message: String)?
    /// The shared DbLib mapping editor (L6b); only an unbound DbLib tab opens one. Its state drives dirty, undo and save.
    public private(set) var dbLibEditor: DbLibEditingSession?
    public private(set) var dbLibState: EditingState<DbLibText>?
    /// Why the shared editor could not open; mapping controls stay disabled.
    public private(set) var dbLibEditorIssue: String?
    @ObservationIgnored private var dbLibFollow: Task<Void, Never>?
    @ObservationIgnored private var dbLibRefresh: Task<Void, Never>?
    /// Libraries binds a Local SQLite to this DbLib (re-read before each edit and save: another window or Settings may add one);
    /// nil while unknown (settings unreadable). Either refuses mapping edits.
    public private(set) var dbLibBindingConfigured: Bool? = false
    /// Libraries now binds another file than this tab's Local SQLite (re-read with the above).
    private var dbLibBindingMoved = false
    @ObservationIgnored public let settings: LibrarySettingsModel
    public let owner = DocumentStore.Owner.make()
    public let isIntegrated: Bool
    public private(set) var summary: CatalogSummary?
    /// The bound Local SQLite's tables and counts, read before the rows (G2): the sidebar and Home list them while `summary` is still nil.
    /// Never a session: `summary != nil` keeps meaning "bound" (commands, Records, `canEdit`). Gone once the session binds, a load step
    /// fails or the tab closes.
    public private(set) var schemaPreview: CatalogSchema?
    /// What the sidebar and Home list: the bound session's tables and counts, else the preview's.
    public var tableListing: CatalogSchema? { summary.map { CatalogSchema(tables: $0.tables, counts: $0.counts) } ?? schemaPreview }
    public private(set) var session: CatalogSession?
    public private(set) var page: CatalogPage? {
        didSet {
            updateSmartRows(); updateBrokenLinks()
            if let row = page?.rows.first { tableMappings[Self.tableKey(row.record.key.schema, row.record.key.table)] = Self.explicitMappings(row) }
        }
    }
    /// A catalog without its DbLib knows a table's mapping only from a loaded row: the last one seen per table keeps the record
    /// table's headers through an empty search (`tableColumns`).
    @ObservationIgnored private var tableMappings: [String: [CatalogDraftMapping]] = [:]
    public private(set) var selected: CatalogInspection?
    public private(set) var listing: CatalogLibraryListing?
    public private(set) var resolutions: [CatalogResolution] = []
    /// Batch resolution of the visible page's references, per row, in `CatalogInspection.references` order.
    public private(set) var pageResolutions: [CatalogRecordKey: [CatalogResolution]] = [:] {
        didSet { if pageResolutions.isEmpty { brokenResolved = [] }; updateBrokenLinks(); linkRevision &+= 1 }
    }
    /// Bumped with each `pageResolutions` change: the Mac grid reloads its link columns only (`CatalogGridReload.links`).
    public private(set) var linkRevision = 0
    /// The `pageResolutions` keys with a broken link, updated for the newly resolved keys only.
    @ObservationIgnored private var brokenResolved: Set<CatalogRecordKey> = []
    /// `smartRows` per smart view, kept with `page` and `pageResolutions` so sidebar bodies only read it.
    public private(set) var smartViewRows: [CatalogSmartView: [CatalogInspection]] = [:]
    /// `visibleRows` as the record table's rows, rebuilt only when the page or the smart view changes (a body pass reads it).
    public private(set) var tableRows: [CatalogTableRow] = []
    /// Every cell of the shown table's snapshot (plan A3), built off the main actor when a page comes from a new snapshot or the
    /// columns changed; a keystroke reuses it. nil until built: cells compute themselves (`displayCell`).
    public private(set) var displayTable: CatalogDisplayTable<Int>?
    /// The snapshot serial and columns of `displayTable` or of the build under way.
    @ObservationIgnored private var displayKey: (serial: UInt64, columns: [CatalogTableColumn])?
    /// Display tables started (the `display-table-build` work count).
    @ObservationIgnored public private(set) var displayTableBuilds = 0
    /// The page's records with a broken link (the records list's red cross), kept with `page` and `pageResolutions`: the table's
    /// body reads it for every row.
    public private(set) var brokenLinkRecords: Set<CatalogRecordKey> = []
    /// Every distinct stored reference with its records (`CatalogSession.referenceUses`), for the navigator and "used by";
    /// nil until something asks for it (`requestUses`: the Linked Libraries group opens or a library editor shows an item).
    public private(set) var referenceUses: [CatalogReferenceUse]?
    /// `referenceUses` indexed for lookups; set with it.
    public private(set) var useIndex: CatalogUseIndex?
    /// The records using each item the navigator showed (`usersKey`), at most 200 each; loaded per item by `requestUsers`.
    public private(set) var useRecords: [String: [CatalogReferenceUse.Record]] = [:]
    /// The per-item users fetches, apart from `navigatorLoads` so collapsing the catalog group never cancels them; `serial` tells a task whether its entry is still its own.
    @ObservationIgnored private var usersTasks: [String: (serial: Int, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var usersSerial = 0
    /// Why the last uses scan failed; the next request (reopening Linked Libraries) scans again.
    public private(set) var usesError: String?
    /// A failed `requestUsers` fetch, per item (`usersKey`): one item's failure shows Retry for that item only (DF-952).
    private var usersErrors: [String: String] = [:]
    /// The uses scan or this item's records failed: the navigator shows Retry (asking `requestUsers` again).
    public func usesFailed(of item: String, kind: CatalogLibraryReference.Kind, file: String) -> Bool {
        usesError != nil || usersErrors[Self.usersKey(item, kind, file)] != nil
    }
    /// The first page of each table group the navigator expanded, by "schema.name".
    public private(set) var tableRecords: [String: Result<CatalogPage, any Error>] = [:]
    /// The navigator's smart view over the loaded page; nil shows every row.
    /// Changing it drops the selected records the view hides, so Sync never targets a hidden one.
    public var smartView: CatalogSmartView? {
        didSet {
            guard smartView != oldValue else { return }
            tableRows = visibleRows.map(CatalogTableRow.init)
            guard !selectedKeys.isEmpty else { return }
            let kept = selectedKeys.intersection(visibleRows.map(\.record.key)); if kept != selectedKeys { selectedKeys = kept }
        }
    }
    /// Bumped with each library root grant and content change: the navigator loads its expanded groups again.
    public private(set) var listingGeneration = 0
    /// A "used by" record to select once the next page loads (`reveal`).
    @ObservationIgnored public var pendingReveal: (id: CatalogRecordKey, key: String)?
    public private(set) var catalogFolderGranted = false
    public private(set) var libraryRoot: URL?
    public private(set) var isLoading = false
    public private(set) var isSearching = false
    /// A search running longer than 300 ms: only then does the table cover its old rows with the progress overlay.
    public private(set) var searchIsSlow = false
    /// The shown table's first read into memory while a search waits on it (stage and rows read): the overlay's determinate bar.
    /// Nil for a table already in memory (no load runs, no event comes).
    public private(set) var tableLoad: CatalogLoadProgress?
    /// "Reading tables k of n" while a live DbLib reads every table after connect (`CatalogSession.startPrefetch`).
    public private(set) var prefetchStatus: String?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    public private(set) var isResolving = false
    public private(set) var error: String?
    /// The last load's failure (the window offers an interrupted save's choice, then opens the catalog again).
    @ObservationIgnored public private(set) var loadFailure: (any Error)?
    /// DF-134: where a refused DbLib open or save asks its choice (the window's prompt).
    @ObservationIgnored public var interruptedSave: InterruptedSavePrompt?
    public private(set) var editState: CatalogState?
    /// Ending or replacing a draft stops its previews and closes its form (`draftDetail`); a new draft opens a new one.
    public var draft: CatalogDraft? {
        didSet {
            guard draft !== oldValue else { return }
            symbolPreview.cancel(); footprintPreview.cancel(); draftDetail?.close(); draftDetail = nil
            guard !closed, let draft, let session else { return }
            let detail = ComponentDetail(draft: draft, session: session, resolver: resolver, owner: self)
            draftDetail = detail
            detail.start()
        }
    }
    /// The record editor's form: the component page's views over a draft-backed `ComponentDetail` (edits land in `draft` until Create).
    public private(set) var draftDetail: ComponentDetail?
    /// The delete confirmation (the Delete Record command and the browser share it).
    public var confirmingDelete = false
    /// Sync with Suppliers' run (plan L7): the several-components page's (`componentBatch`, 6b); nil without one.
    public var supplierSync: SupplierSync? { componentBatch?.sync }
    /// The library's supplier field overrides (`SupplierFieldColumns`), read before the catalog is published, so drafts and sync always see them.
    public private(set) var supplierFields: [String: String] = [:]
    /// The library's naming setting (naming plan 4.1), read where `supplierFields` is and re-read with it.
    public private(set) var naming = NamingSetting()
    /// The headers' convention (plan 5.1): the tables Home lists (a DbLib's definition tables found in the listing, else every table), headers only.
    /// Computed when the catalog binds and after each published content change, so an added column counts.
    public private(set) var namingDetection = NamingDetection.detect([])
    /// The effective convention (plan 5.3): the setting when set, else the detected one, else none.
    /// The detection of each table by `schema.name` (DF-871): the convention a table's own headers follow, so a library that mixes conventions by table is read per table.
    public private(set) var namingDetectionByTable: [String: NamingDetection] = [:]
    /// The effective convention of the current table (its own detection when it has columns), else the library's.
    public var namingConvention: NamingConvention { currentNamingDetection.effective(setting: naming.convention) }
    /// The detection behind `namingConvention` and DbLib Home's Naming text: the current table's own when it has columns, else the library's.
    public var currentNamingDetection: NamingDetection {
        let own = table.flatMap { namingDetectionByTable["\($0.schema).\($0.name)"] }
        return own.flatMap { $0.basis > 0 ? $0 : nil } ?? namingDetection
    }
    public var namingStyle: QuantityStyle { naming.style }
    private func refreshNamingDetection() {
        guard let listing = tableListing else { return }
        // Enabled tables only, the rule of `DatabaseLibraryLive.discoveredTables`.
        let used = dbLib.map { $0.tables.filter { !["false", "0", "no"].contains($0.value("enabled")?.lowercased() ?? "true") }.compactMap(snapshotTable) } ?? listing.tables
        let next = NamingDetection.detect(used), byTable = NamingDetection.detectByTable(used)
        if next != namingDetection { namingDetection = next }
        if byTable != namingDetectionByTable { namingDetectionByTable = byTable }
        if next.basis > 0 { settings.noteNamingDetection(next, for: url) }
    }
    /// Why the last `confirmSupplierFields` could not save the mapping; shown by the open step.
    public private(set) var supplierFieldError: String?
    /// Q11: the on-device model's mapping suggestions, installed by the app where the platform has one (`SupplierModelSuggestions.install`); nil (macOS 15,
    /// iPadOS 18, the Windows shell) leaves the name rule alone. The sync takes it at `beginSupplierSync`; the mapping step and the enrich panel read it.
    public static var supplierSuggester: SupplierSuggester?
    /// Component AI (D4): the on-device model's value check ("same fact" or "different" per row, `SupplierValueCheck`), installed beside `supplierSuggester`; nil = rules only.
    public static var supplierValueChecker: SupplierValueChecker?
    /// A live DbLib's Add Lifecycle Columns sheet: the `ALTER TABLE` statement the owner runs (`lifecycleColumnsSQL`).
    public var showingLifecycleSQL = false
    /// The statement the sheet shows, captured when it opened (the table and columns stay what was shown if the DbLib changes behind it).
    public private(set) var lifecycleStatement: (columns: [String], sql: String)?
    public var operationError: String?
    /// One-line result of the last toolbar action (Test Connection, Refresh Tables, Verify Links, a folder grant); cleared when the next starts.
    /// ponytail: no action generation, so an older Test Connection finishing after Refresh can overwrite this line; text-only status, upgrade to a generation counter if it shows.
    public var actionResult: String?
    /// The shell's safe close/reopen of this tab (`BoardViewModel.open`): Refresh Tables on a live tab without a session uses it (DF-926).
    @ObservationIgnored public var reconnect: (@MainActor () -> Bool)?
    /// A Connection sheet Save changed the string this tab connected with: the shell's open closes and reopens it (`reconnect`) even with a session.
    public private(set) var dbLibConnectionEdited = false
    public private(set) var isMutating = false
    @ObservationIgnored private var publicationTask: Task<Void, Never>?
    public var query = "" { didSet { if query != oldValue { search() } } }
    /// The summary table shown in Records; nil until the user picks one on a DbLib tab (opening loads no rows), the first table elsewhere.
    public var tableIndex: Int? { didSet { if tableIndex != oldValue { if browserPage == .component { browserPage = .records }; selection = nil; if !selectedKeys.isEmpty { selectedKeys = [] }; page = nil; restoreSort(); search(); probeShownTable() } } }
    public var folded = true { didSet { if folded != oldValue { search() } } }
    /// App preferences for the saved Records sort (a test injects its own suite).
    @ObservationIgnored public var preferences: UserDefaults = EditorSettings.store
    private struct SavedSort: Codable { let column: String; let descending: Bool }
    private var sortKey: String? { table.map { PartCategoryID(source: url, schema: $0.schema, table: $0.name).settingsKey("catalogRecordsSort") } }
    /// The picked table's saved sort; a column the table no longer has is dropped.
    private func restoreSort() {
        let saved = sortKey.flatMap { preferences.data(forKey: $0) }.flatMap { try? JSONDecoder().decode(SavedSort.self, from: $0) }
        let valid = saved.flatMap { s in table?.columns.contains { $0.name == s.column } == true ? s : nil }
        sortColumn = valid?.column; descending = valid?.descending ?? false
    }
    /// Every change saves the sort for the table (the header, the compact picker); `restoreSort` sets them from the save, so it writes back the same value.
    public var sortColumn: String? { didSet { if sortColumn != oldValue { saveSort(); search() } } }
    public var descending = false { didSet { if descending != oldValue { saveSort(); search() } } }
    private func saveSort() {
        guard let key = sortKey else { return }
        preferences.set(sortColumn.flatMap { try? JSONEncoder().encode(SavedSort(column: $0, descending: descending)) }, forKey: key)
    }
    /// The one focused record (inspector, Edit, Duplicate, Delete). Exactly one selected row sets it; several selected rows leave it nil, so those commands are disabled.
    public var selection: CatalogRecordKey? {
        didSet {
            guard selection != oldValue else { return }
            if let key = selection { if selectedKeys != [key] { selectedKeys = [key] } } else if selectedKeys.count == 1 { selectedKeys = [] }
            selectRecord()
        }
    }
    /// R2b: the record the Records grid scrolls to after Back (nil otherwise, so a selection change never scrolls).
    public private(set) var returnedKey: CatalogRecordKey?
    /// The records table's selection (Cmd / Shift click); Sync with Suppliers targets all of it.
    public var selectedKeys: Set<CatalogRecordKey> = [] {
        didSet { if selectedKeys != oldValue { let one = selectedKeys.count == 1 ? selectedKeys.first : nil; if selection != one { selection = one } } }
    }
    public let preview = CatalogPreviewViewer()
    /// The record editor's symbol and footprint previews.
    public let symbolPreview = CatalogPreviewViewer(), footprintPreview = CatalogPreviewViewer()
    public var showingPreview = false
    /// Source and Provenance (View menu), a popover of the catalog page.
    public var showingProvenance = false
    /// A DbLib tab opens on Home; `visiblePage` is what the browser shows.
    /// Leaving the component page ends it (`endComponent`).
    public var browserPage = CatalogBrowserPage.home { didSet { if browserPage == .home { showingPreview = false }; if oldValue == .component, browserPage != .component { endComponent() }; if oldValue != .records, browserPage == .records { probeShownTable() } } }
    /// The open component page (plan Q2); nil on Home and Records.
    public private(set) var component: ComponentDetail?
    /// The open several-components page (plan 6b, D3); nil unless several records were opened. `component` and it are never both set.
    public internal(set) var componentBatch: ComponentBatch?
    /// The series review page (add-component plan S3); nil unless Add series was chosen. Never set with `component` or `componentBatch`.
    public internal(set) var componentSeries: ComponentSeries?
    /// The component page's supplier credentials and clients (`SupplierSync`'s defaults); a test substitutes stubs.
    @ObservationIgnored public var supplierCredentials: any SupplierCredentialStore = KeychainSupplierCredentialStore()
    @ObservationIgnored public var supplierClientFactory: @Sendable (SupplierCredential) -> any SupplierClient = { makeSupplierClient($0) }
    @ObservationIgnored public let store: DocumentStore
    @ObservationIgnored private let scopes: SecurityScopes
    @ObservationIgnored private var resolver: CatalogReferenceResolver?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var pageResolveTask: Task<Void, Never>?
    @ObservationIgnored private var usesTask: Task<Void, Never>?
    /// Navigator group loads by group ("table:" + schema.name, "library:" + id); finished ones stay until replaced.
    @ObservationIgnored private var navigatorLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var usesGeneration = 0
    /// Navigator open/close requests and the loads they started (uses scans included), for tests.
    @ObservationIgnored public private(set) var navigatorGroupCalls = 0
    @ObservationIgnored public private(set) var navigatorLoadStarts = 0
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var retiringSelection: Task<Void, Never>?
    @ObservationIgnored private var integratedLoad: Task<(CatalogReferenceResolver, CatalogLibraryListing, CatalogSession), Error>?
    @ObservationIgnored private var dbLibLoad: Task<DbLibDefinition, Error>?
    /// Why this live tab's connection failed when it opened (it then has no session and stays on Home).
    private var liveFailure: DatabaseConnectionStatus?
    /// Test Connection's live probe (`DatabaseLibrary.probe`); tests substitute a stub server's answer.
    @ObservationIgnored public var probeLive: @MainActor (URL, DatabaseConnectionOptions) async throws -> DatabaseLibrary.Probe = { try await DatabaseLibrary.probe($0, options: $1) }
    /// The Connection sheet's Test (`DatabaseLibrary.probe(data:)`, the edited DbLib bytes); tests substitute a stub server's answer.
    @ObservationIgnored public var probeLiveData: @MainActor (Data, DatabaseConnectionOptions) async throws -> DatabaseLibrary.Probe = { try await DatabaseLibrary.probe(data: $0, options: $1) }
    /// Whether the DbLib's connection string names a SQL Server provider; only SQL Server gets an Add Lifecycle Columns statement.
    private var sqlServerProvider = true
    @ObservationIgnored private var rootLoad: Task<CatalogReferenceResolver, Error>?
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var selectionGeneration = 0
    @ObservationIgnored private var rootGeneration = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var closing: Task<Bool, Never>?
    // Deterministic app-state test checkpoint; production never installs one.
    @ObservationIgnored public var inspectionCheckpoint: (@Sendable () async -> Void)?
    @ObservationIgnored public var acquisitionCheckpoint: (@Sendable () async -> Void)?
    public var canRetry: Bool { closed && closing == nil && error != nil }
    public var closeInProgress: Bool { closing != nil || reservedCloseInProgress }
    public private(set) var reservedCloseInProgress = false
    @ObservationIgnored private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    public func setReservedClose(_ value: Bool) {
        reservedCloseInProgress = value
        if !value { let waiters = closeWaiters; closeWaiters = []; for waiter in waiters { waiter.resume() } }
    }
    public func waitForCloseDecision() async {
        if reservedCloseInProgress { await withCheckedContinuation { closeWaiters.append($0) } }
        else if let closing { _ = await closing.value }
    }
    public var isClosed: Bool { closed }


    public init(url: URL, pickedURL: URL? = nil, integrated: Bool = false, backingCatalog: URL? = nil, connectionIssue: String? = nil, store: DocumentStore = .shared, scopes: SecurityScopes = .shared, settings: LibrarySettingsModel = .shared) {
        self.url = url; isIntegrated = integrated; self.store = store; self.scopes = scopes; self.settings = settings
        self.pickedURL = pickedURL ?? url
        backingCatalogURL = url.pathExtension.lowercased() == "dblib" ? backingCatalog : url
        dbLibIssue = connectionIssue
    }
    isolated deinit {
        publicationTask?.cancel(); integratedLoad?.cancel(); intLibWatch?.cancel(); dbLibLoad?.cancel(); rootLoad?.cancel(); searchTask?.cancel(); selectionTask?.cancel(); pageResolveTask?.cancel()
        usesTask?.cancel()
        for load in navigatorLoads.values { load.cancel() }
        for load in usersTasks.values { load.task.cancel() }
        dbLibFollow?.cancel()
        let store = store, owner = owner, scopes = scopes, previews = [preview, symbolPreview, footprintPreview]
        let library = integratedLoad, definition = dbLibLoad, root = rootLoad, search = searchTask, selection = selectionTask, retiring = retiringSelection, resolving = pageResolveTask
        let drafts = [usesTask], loads = Array(navigatorLoads.values) + usersTasks.values.map(\.task)
        Task {
            for preview in previews { await preview.close() }
            _ = await library?.result; _ = await definition?.result; _ = await root?.result
            await search?.value; await resolving?.value; await selection?.value; await retiring?.value
            for task in drafts { await task?.value }
            for task in loads { await task.value }
            if await store.releaseCatalog(owner) { scopes.release(owner) }
            else { await store.abandonCatalog(owner) { await MainActor.run { scopes.release(owner) } } }
            await store.releaseDbLibEditors(for: owner)
        }
    }
    public var table: CatalogTable? { summary.flatMap { s in tableIndex.flatMap { s.tables.indices.contains($0) ? s.tables[$0] : nil } } }
    public var tableCount: Int { summary.flatMap { s in tableIndex.flatMap { s.counts.indices.contains($0) ? s.counts[$0] : nil } } ?? 0 }
    public var name: String { url.lastPathComponent }
    public var problems: [String] { (selected?.diagnostics ?? []) + resolutions.flatMap(\.diagnostics) + preview.problems }
    public var entries: [CatalogLibraryEntry] { listing?.entries ?? [] }

    public func load() async {
        guard !closed else { return }
        isLoading = true; error = nil; loadFailure = nil
        defer { isLoading = false }
        let loadStart = ContinuousClock.now
        defer { PhaseTiming.report("vm.load", ContinuousClock.now - loadStart) }
        // The picked file/folder is leased before any read; metadata never grants geometry access.
        if SecurityScopedAccess.platform.start(pickedURL) { scopes.hold(pickedURL, for: owner) }
        scopes.share(covering: url.path, for: owner)
        do {
            if isDbLib {
                let source = url
                let load = Task { try await DatabaseLibrary.definition(at: source) }
                dbLibLoad = load
                dbLib = try await load.value
                guard !closed else { return }
                sqlServerProvider = await Task.detached { DatabaseLibrary.usesSQLServerProvider(at: source) }.value
                guard backingCatalogURL != nil || isLiveDbLib else { await openDbLibEditor(); return }
            }
            let session: CatalogSession
            var repair: MappingRepair?
            if isIntegrated {
                // The embedded listing (Place Part, Extract Sources, the tags' resolver) and the read-only records session (intlib-catalog U1).
                let source = url
                let load = Task.detached {
                    let resolver = try CatalogReferenceResolver(file: source)
                    return (resolver, try await resolver.list(source), try await CatalogSession.integrated(source))
                }
                integratedLoad = load
                let (resolver, listing, integrated) = try await load.value
                try Task.checkCancellation()
                guard !closed else { return }
                self.resolver = resolver; self.listing = listing
                session = integrated
                watchIntegratedLibrary(resolver)
            } else {
                // A live DbLib binds the store's pooled session of the DbLib itself (no Local SQLite).
                guard let backingCatalogURL = backingCatalogURL ?? (isLiveDbLib ? url : nil) else { return }
                if SecurityScopedAccess.platform.start(backingCatalogURL) { scopes.hold(backingCatalogURL, for: owner) }
                scopes.share(covering: backingCatalogURL.path, for: owner)
                if isLiveDbLib {
                    guard let live = try await connectLive() else { await openDbLibEditor(); return }
                    // DF-1114: a naming conversion cut between the server and the DbLib is finished here (its journal beside the DbLib).
                    repair = try? await live.repairInterruptedMapping(dbLib: url)
                    session = live
                } else if dbLib != nil {
                    let pending = DocumentStore.Owner.make()
                    scopes.share(covering: backingCatalogURL.path, for: pending)
                    do {
                        let candidate = try await PhaseTiming.measure("vm.storeCatalog.pending") { try await store.catalog(at: backingCatalogURL, for: pending) }
                        // An interrupted mapping save is repaired here and said (shown once the tab is ready), or refused with its reason.
                        repair = try await candidate.repairInterruptedMapping(dbLib: url)
                        // Checked against the file as it is now: the definition above was read before the repair.
                        let current = try await DatabaseLibrary.definition(at: url)
                        self.dbLib = current
                        try await PhaseTiming.measure("vm.validate") { try await DatabaseLibrary.validate(current, session: candidate) }
                    } catch {
                        await releaseTemporaryOwner(pending)
                        if error is CancellationError { throw error }
                        if !closed { dbLibIssue = String(describing: error); loadFailure = error; schemaPreview = nil }
                        return
                    }
                    guard !closed else { await releaseTemporaryOwner(pending); return }
                    do {
                        await acquisitionCheckpoint?()
                        session = try await PhaseTiming.measure("vm.storeCatalog.owner") { try await store.catalog(at: backingCatalogURL, for: owner) }
                    } catch { await releaseTemporaryOwner(pending); throw error }
                    await releaseTemporaryOwner(pending)
                } else { session = try await store.catalog(at: backingCatalogURL, for: owner) }
            }
                let publications = await session.publications()
                let initial = await session.state()
                let summary = initial.summary
                try Task.checkCancellation()
                guard !closed else { return }
                await refreshTableMappings(session)
                supplierFields = await settings.supplierFields(for: url)
                naming = await settings.naming(for: url)
                guard !closed else { return }
                self.session = session; self.summary = summary; editState = initial
                observeLoads(session)
                // After connect, a live DbLib reads every table into memory in the background (C2).
                if isLiveDbLib { await session.startPrefetch() }
                refreshNamingDetection()
                // The listing is the session's now; a table group opened during the preview loads (the sidebar's task reruns on the bump).
                if schemaPreview != nil { schemaPreview = nil; listingGeneration += 1 }
                PhaseTiming.report("vm.summarySet", ContinuousClock.now - loadStart)
                if let repair { operationError = repair.notice }
                publicationTask = Task { [weak self] in
                    for await state in publications {
                        guard let self, !closed else { return }
                        guard state.sequence > (editState?.sequence ?? 0), state.summary.snapshot.version.rawValue >= (self.summary?.snapshot.version.rawValue ?? 0) else { continue }
                        let contentChanged = self.summary?.snapshot != state.summary.snapshot, revisions = editState?.tableRevisions
                        if contentChanged, let session = self.session { await refreshTableMappings(session) }
                        self.summary = state.summary; editState = state
                        // Another writer changed some tables (an action probe): only those query again.
                        if !contentChanged, let revisions, revisions != state.tableRevisions {
                            let changed = state.summary.tables.indices.filter { !revisions.indices.contains($0) || revisions[$0] != state.tableRevisions[$0] }.map { state.summary.tables[$0] }
                            for table in changed { tableRecords[table.schema + "." + table.name] = nil }
                            if let table, changed.contains(table) { search(debounce: false); selectRecord() }
                            component?.tablesChanged(changed); componentBatch?.tablesChanged(changed)
                            listingGeneration += 1
                        }
                        if contentChanged {
                            refreshNamingDetection()
                            search(debounce: false); selectRecord(); component?.contentChanged(state.summary.snapshot); componentBatch?.contentChanged(state.summary.snapshot)
                            // The old index describes old content: drop it so the progress row or the scan error shows.
                            if referenceUses != nil || usesTask != nil || usesError != nil { referenceUses = nil; useIndex = nil; useRecords = [:]; usersErrors = [:]; for load in usersTasks.values { load.task.cancel() }; usersTasks = [:]; loadUses() }
                            tableRecords = [:]; listingGeneration += 1
                        }
                    }
                }
                // A DbLib opens on Home with no table: rows load (and their links resolve) only once one is picked.
                if !isDbLib, tableIndex == nil { tableIndex = 0 }
                search(debounce: false); probeShownTable()
                // B95: a bound tab still joins an orphaned mapping editor (read-only) so close and Discard reach its edits. With gesture
                // saves (Q15) such an editor is dirty only after a failed save whose revert failed too.
                if isDbLib { await openDbLibEditor() }
        } catch {
            if !closed, !(error is CancellationError) { self.error = String(describing: error); loadFailure = error }
            _ = await close()
        }
    }

    /// Every table's validated explicit mapping from the catalog's own definition, so an empty table (no row to read it from) still knows it.
    private func refreshTableMappings(_ session: CatalogSession) async {
        let catalog = await session.definition()
        for table in catalog.tables {
            tableMappings[Self.tableKey(table.schema, table.name)] = catalog.explicitMappings(schema: table.schema, table: table.name)
                .map { CatalogDraftMapping(column: $0.column, parameter: $0.parameter, isKey: $0.isKey) }
        }
    }
    private func releaseTemporaryOwner(_ temporary: DocumentStore.Owner) async {
        if await store.releaseCatalog(temporary) { scopes.release(temporary) }
        else {
            let scopes = scopes
            await store.abandonCatalog(temporary) { scopes.release(temporary) }
        }
    }

    /// Load progress of the live session: the shown table's stages while a search waits on its first read, and the prefetch count.
    /// One main-actor hop per chunk (the session emits per stage and per 1,000 rows).
    private func observeLoads(_ session: CatalogSession) {
        progressTask?.cancel()
        let events = session.loadProgress()
        progressTask = Task { [weak self] in
            for await event in events {
                guard let self, !closed else { return }
                if event.stage == .tables { prefetchStatus = event.read < event.total ? event.text : nil; continue }
                if isSearching, let table, event.table == CatalogTableKey(schema: table.schema, table: table.name) { tableLoad = event }
            }
        }
    }
    /// The Records page opened or its table picked: that table is probed for another writer's change in the background; the cached
    /// page shows at once, and a change found moves the table's revision, so it queries again.
    private func probeShownTable() {
        guard !closed, let session, let table else { return }
        let key = CatalogTableKey(schema: table.schema, table: table.name)
        Task { await session.probeChanges([key]) }
    }
    public func search(offset: Int = 0, debounce: Bool = true) {
        searchTask?.cancel(); pageResolveTask?.cancel(); searchGeneration += 1
        guard !closed, let session, let table else { return }
        let run = searchGeneration, text = query, mode: CatalogSearchMode = folded ? .unicodeFolded : .binary
        let sort = sortColumn.map { CatalogSort(column: $0, direction: descending ? .descending : .ascending, mode: mode, alternates: mergedSortColumns(of: $0)) }
        let expected = offset == 0 ? nil : page?.snapshot
        isSearching = true; searchIsSlow = false; error = nil; tableLoad = nil
        // The old rows and their link tints stay until the new page arrives. Every matching row comes back (no paging, owner
        // 2026-11-22), searched, filtered and sorted in memory by the session's table snapshot: the debounce only merges fast typing.
        searchTask = Task { [weak self] in
            do {
                if debounce { try await Task.sleep(for: .milliseconds(30)) }
                let slow = Task { [weak self] in
                    try await Task.sleep(for: .milliseconds(300))
                    if let self, run == searchGeneration { searchIsSlow = true }
                }
                defer { slow.cancel() }
                let page = try await PhaseTiming.measure("vm.firstPage") { try await session.page(text, schema: table.schema, table: table.name, mode: mode, sort: sort,
                                                  offset: offset, limit: .max, expectedSnapshot: expected) }
                // The page's table snapshot (in memory now): a new serial builds the display table again. A failure only leaves
                // the cells computing themselves.
                let snapshot = try? await session.tableSnapshot(schema: table.schema, table: table.name)
                try Task.checkCancellation()
                guard let self, !closed, run == searchGeneration else { return }
                self.page = page; isSearching = false; searchIsSlow = false; tableLoad = nil
                updateDisplayTable(snapshot)
                resolvePage()
                // Keep stable row identity only while the row is still part of the visible page.
                if selection != nil, !page.rows.contains(where: { $0.record.key == selection }) { selection = nil }
                let kept = selectedKeys.intersection(page.rows.map(\.record.key)); if kept != selectedKeys { selectedKeys = kept }
                if let pending = pendingReveal {
                    pendingReveal = nil
                    if page.rows.contains(where: { $0.record.key == pending.id }) { selection = pending.id }
                    else { operationError = "Record \(pending.key.isEmpty ? "without a key" : pending.key) is not on the loaded page; refine the search to select it." }
                }
            } catch is CancellationError {
            } catch {
                guard let self, !closed, run == searchGeneration else { return }
                self.error = String(describing: error); isSearching = false; searchIsSlow = false; tableLoad = nil
            }
        }
    }
    /// A page arrived from `snapshot`: the display table is kept for the same serial and columns, else built again off the main
    /// actor (the old one goes at once: it may show cells a write changed).
    private func updateDisplayTable(_ snapshot: CatalogTableSnapshot?) {
        guard let snapshot else { displayKey = nil; if displayTable != nil { displayTable = nil }; return }
        let columns = tableColumns
        if let displayKey, displayKey.serial == snapshot.serial, displayKey.columns == columns { return }
        displayKey = (snapshot.serial, columns); displayTableBuilds += 1
        if displayTable != nil { displayTable = nil }
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) { CatalogDisplayTable(snapshot, columns: columns.map(\.displayColumn)) }.value
            guard let self, !closed, let key = displayKey, key.serial == built.serial, key.columns == columns else { return }
            displayTable = built
        }
    }
    /// What a Records cell shows: from the display table, else computed (before the table is built, or a row it does not have).
    public func displayCell(_ row: CatalogTableRow, _ column: CatalogTableColumn) -> CatalogDisplayCell {
        displayTable(for: tableColumns)?.cell(row.id, column.id) ?? column.displayCell(row.cell)
    }
    /// The display table only when it was built for these columns (a view asks once per body pass, then reads its cells).
    public func displayTable(for columns: [CatalogTableColumn]) -> CatalogDisplayTable<Int>? {
        displayKey?.columns == columns ? displayTable : nil
    }
    private func cancelSelection() {
        if let task = selectionTask {
            task.cancel()
            let prior = retiringSelection
            retiringSelection = Task { await prior?.value; await task.value }
            selectionTask = nil
        }
    }
    /// @Observable setters invalidate on every assignment, so a selection assigns only what changes (Q-L6).
    private func clearSelectionState() {
        if selected != nil { selected = nil }
        if !resolutions.isEmpty { resolutions = [] }
        if isResolving { isResolving = false }
        if showingPreview { showingPreview = false }
        preview.cancel()
    }
    private func selectRecord() {
        cancelSelection(); selectionGeneration += 1
        clearSelectionState()
        guard !closed, let key = selection, let session else { return }
        let run = selectionGeneration, checkpoint = inspectionCheckpoint
        let inspect = Perf.begin("catalog.inspect")
        selectionTask = Task { [weak self] in
            defer { inspect.end() }
            let signpost = Self.signposter.beginInterval("Record selection")
            defer { Self.signposter.endInterval("Record selection", signpost) }
            do {
                await checkpoint?()
                try Task.checkCancellation()
                let record = try await session.inspect(key)
                try Task.checkCancellation()
                guard let self, !closed, run == selectionGeneration else { return }
                selected = record
                resolveSelection()
            } catch is CancellationError {
            } catch CatalogError.missingRecord {
                if let self, !closed, run == selectionGeneration { selection = nil; selected = nil; resolutions = []; preview.cancel() }
            } catch { if let self, !closed, run == selectionGeneration { self.error = String(describing: error) } }
        }
    }
    /// Extract Sources is writing this IntLib's sources: the tab's spinner, and the command stays off.
    public private(set) var extracting = false
    /// Extract Sources (IntLib tab, Altium's Library > Extract Sources): `LibraryExtraction.extract` into a new folder named
    /// after the IntLib in `parent` (the caller holds its access). A refusal (folder exists) or failure is the tab's error.
    public func extractSources(into parent: URL) async -> LibraryExtraction.Output? {
        guard isIntegrated, !closed, !extracting else { return nil }
        extracting = true; error = nil
        defer { extracting = false }
        // The picked URL: the one this tab holds access to (`url` is the store locator, symlinks resolved).
        do { return try await LibraryExtraction.extract(pickedURL, to: parent.appending(path: pickedURL.deletingPathExtension().lastPathComponent, directoryHint: .isDirectory)) }
        catch {
            let reason = switch error as? CommandError {
            case .refused(let reason)?: reason
            case .invalidArgument(let text)?: text
            default: String(describing: error)
            }
            self.error = "Cannot extract sources: " + reason
            return nil
        }
    }
    public func grantRoot(_ root: URL) async {
        guard !closed, !isIntegrated else { return }
        actionResult = nil
        rootGeneration += 1
        let run = rootGeneration
        // Earlier root leases remain held until close, so in-flight previews never lose their grant.
        if SecurityScopedAccess.platform.start(root) { scopes.hold(root, for: owner) }
        scopes.share(covering: root.path, for: owner)
        do {
            rootLoad?.cancel()
            _ = await rootLoad?.result
            guard !closed, run == rootGeneration else { return }
            let load = Task.detached { try CatalogReferenceResolver(root: root) }
            rootLoad = load
            let resolver = try await load.value
            guard !closed, run == rootGeneration else { return }
            self.resolver = resolver; libraryRoot = root; error = nil; pageResolutions = [:]; listingGeneration += 1
            if selected != nil { resolveSelection() }
            resolvePage(); component?.setResolver(resolver); componentBatch?.setResolver(resolver); draftDetail?.setResolver(resolver)
        } catch { if !closed, run == rootGeneration { self.error = String(describing: error) } }
    }
    /// A row's page resolutions, only while they were resolved for exactly its current references (an edit makes them stale; a folder change clears them).
    func pageResults(_ row: CatalogInspection) -> [CatalogResolution]? {
        guard let results = pageResolutions[row.record.key], results.count == row.references.count,
              zip(results, row.references).allSatisfy({ $0.reference == $1 }) else { return nil }
        return results
    }
    /// One off-main `resolve([...])` for the references of the page's rows not resolved yet for their current references: a new
    /// search or sort over the same rows resolves nothing (once per row, not per page); stale when a newer search starts.
    private func resolvePage() {
        let previous = pageResolveTask; previous?.cancel()
        guard !closed, let resolver, let page = page?.rows else { if !pageResolutions.isEmpty { pageResolutions = [:] }; return }
        let rows = page.filter { pageResults($0) == nil }
        guard !rows.isEmpty else { return }
        let run = searchGeneration, counts = rows.map { ($0.record.key, $0.references.count) }
        let references = rows.flatMap(\.references)
        // Each task first drains its predecessor, so awaiting the latest drains every retired one.
        let resolveStart = ContinuousClock.now
        pageResolveTask = Task { [weak self] in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            let results = try? await resolver.resolve(references)
            guard let self, !closed, run == searchGeneration, !Task.isCancelled else { return }
            guard let results, results.count == references.count else { pageResolutions = [:]; return }
            var next = pageResolutions, start = 0
            for (key, count) in counts {
                let found = Array(results[start..<start + count]); start += count
                next[key] = found
                if CatalogResolution.brokenLinks(found).isEmpty { brokenResolved.remove(key) } else { brokenResolved.insert(key) }
            }
            pageResolutions = next
            PhaseTiming.report("vm.resolvePage", ContinuousClock.now - resolveStart)
        }
    }
    public func resolveSelection() {
        cancelSelection(); selectionGeneration += 1
        if !resolutions.isEmpty { resolutions = [] }
        preview.cancel(); if showingPreview { showingPreview = false }
        guard !closed, let selected, let resolver else { if isResolving { isResolving = false }; return }
        let run = selectionGeneration, references = selected.references
        isResolving = true
        let resolve = Perf.begin("catalog.resolve")
        selectionTask = Task { [weak self] in
            defer { resolve.end() }
            let signpost = Self.signposter.beginInterval("Record resolution")
            defer { Self.signposter.endInterval("Record resolution", signpost) }
            do {
                var results: [CatalogResolution] = []
                for reference in references {
                    try Task.checkCancellation()
                    results.append(try await resolver.resolve(reference))
                }
                guard let self, !closed, run == selectionGeneration, !Task.isCancelled else { return }
                resolutions = results; isResolving = false
            } catch is CancellationError {
            } catch {
                if let self, !closed, run == selectionGeneration { self.error = String(describing: error); isResolving = false }
            }
        }
    }
    public func show(_ resolution: CatalogResolution) {
        // A close in progress refuses too: `closed` is set only after the close coordinator's store awaits.
        guard !closed, !closeInProgress else { return }
        guard [.found, .foundByFallback].contains(resolution.status), let entry = resolution.candidates.first, let resolver else { return }
        var parameters: [String: String] = [:], mapped: [String: CatalogCell] = [:]
        for value in selected?.mapped ?? [] where !value.parameter.hasPrefix("[") {
            let name = value.parameter.uppercased()
            if let prior = mapped[name], prior != value.value {
                preview.cancel(); showingPreview = false
                error = "Ambiguous preview parameter: \(value.parameter). Conflicting mapped values were not applied."
                return
            }
            mapped[name] = value.value
            if value.value != .null { parameters[name] = value.value.display }
        }
        error = nil
        preview.load(entry, resolver: resolver, parameters: parameters); browserPage = .records; showingPreview = true
    }
    @ObservationIgnored private var intLibWatch: Task<Void, Never>?
    /// Edit in place (intlib-impl U4): an embedded library's save replaced this IntLib (`DocumentStore.announceChange`): the
    /// listing reloads and the session reads the file again (`refresh`): its publication re-reads the rows, the selection kept by
    /// identity (the component's position); the links resolve again against the new embedded libraries.
    private func watchIntegratedLibrary(_ resolver: CatalogReferenceResolver) {
        let source = url, locator = DocumentStore.locator(url.path)
        intLibWatch?.cancel()
        intLibWatch = Task { [weak self] in
            for await path in await DocumentStore.shared.libraryEvents() where path == locator {
                guard let listing = try? await resolver.list(source) else { continue }
                guard let self, !self.closed else { return }
                self.listing = listing; self.pageResolutions = [:]
                try? await self.session?.refresh()
            }
        }
    }
    /// Borrow an open browser's exact resolver and grants; opening a picker changes no tab selection.
    public func partSource(scopes: SecurityScopes, owner: DocumentStore.Owner) -> PartCatalogSource? {
        guard !closed else { return nil }
        scopes.share(covering: pickedURL.path, for: owner)
        if let backingCatalogURL { scopes.share(covering: backingCatalogURL.path, for: owner) }
        if let libraryRoot { scopes.share(covering: libraryRoot.path, for: owner) }
        if isIntegrated, let resolver { return .integrated(url, resolver) }
        if let session { return .database(url, session, resolver) }
        return nil
    }
    /// The granted folders a `file:` document link resolves in (DF-977 closed), in order: the DbLib or catalog file's folder (the picked folder too),
    /// the library root, the backing catalog's folder; duplicates dropped.
    public var documentRoots: [URL] {
        let all = [url.deletingLastPathComponent(), pickedURL.hasDirectoryPath ? pickedURL : nil, libraryRoot, backingCatalogURL?.deletingLastPathComponent()].compactMap { $0 }
        var seen = Set<String>()
        return all.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
    /// A document link resolved against `documentRoots` (a few stat calls on the main actor: at most 12 suffixes x 4 roots).
    public func documentTarget(_ value: String) -> CatalogDocumentLink.Target {
        CatalogDocumentLink.target(value, roots: documentRoots) { url in
            var folder: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && !folder.boolValue
        }
    }
    /// Opens a document link with the platform's `open` (the component page; the Records grid later); a file outside the granted folders says so in the status line.
    public func openDocument(_ value: String, open: (URL) -> Void) {
        switch documentTarget(value) {
        case let .web(url), let .file(url): open(url)
        case let .notFound(link): actionResult = "Cannot open \(link): no such file, or not inside a granted folder (grant it in Libraries)"
        }
    }
    public func close() async -> Bool {
        if let closing { return await closing.value }
        guard !closed else { return true }
        let task = Task { await CatalogCloseCoordinator.prepare([self]) { _ in .cancel } }
        closing = task
        let released = await task.value; closing = nil
        if !released, dbLibState?.dirty == true { operationError = "The last mapping change was not saved: undo it, or close the tab to choose Save or Discard." }
        return released
    }
    /// Store's batch already retired/detached all owners; only drain work and scopes here.
    public func finishReservedClose() async {
        closed = true; rootGeneration += 1; searchGeneration += 1; selectionGeneration += 1
        endComponent()  // cancels a running sync: its answer must not publish or edit after close
        publicationTask?.cancel(); integratedLoad?.cancel(); intLibWatch?.cancel(); dbLibLoad?.cancel(); rootLoad?.cancel(); searchTask?.cancel(); selectionTask?.cancel(); pageResolveTask?.cancel()
        usesTask?.cancel(); progressTask?.cancel(); draftDetail?.close()
        for load in navigatorLoads.values { load.cancel() }
        for load in usersTasks.values { load.task.cancel() }
        await preview.close(); await symbolPreview.close(); await footprintPreview.close()
        _ = await integratedLoad?.result; _ = await dbLibLoad?.result; _ = await rootLoad?.result; await intLibWatch?.value
        await searchTask?.value; await pageResolveTask?.value; await selectionTask?.value; await retiringSelection?.value
        await usesTask?.value
        for load in navigatorLoads.values { await load.value }
        for load in usersTasks.values { await load.task.value }
        releaseDbLibEditor()
        selected = nil; resolutions = []; schemaPreview = nil; scopes.release(owner)
    }

}

@MainActor @Observable public final class CatalogPreviewViewer {
    public let controls = CanvasControls()
    public init() {}
    public private(set) var scene: PCBScene?
    public private(set) var entry: CatalogLibraryEntry?
    public private(set) var error: String?
    public private(set) var problems: [String] = []
    public private(set) var isLoading = false
    public private(set) var revision = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var finishing: Task<Void, Never>?
    @ObservationIgnored private var observing: Task<Void,Never>?
    isolated deinit { task?.cancel(); observing?.cancel() }
    /// Settings > Display changed the schematic theme: the shown symbol again.
    public func redraw() { if let shown, entry?.kind == .symbol { refresh(shown.entry, resolver: shown.resolver, parameters: shown.parameters) } }
    @ObservationIgnored private var shown: (entry: CatalogLibraryEntry, resolver: CatalogReferenceResolver, parameters: [String: String])?
    public func load(_ entry: CatalogLibraryEntry, resolver: CatalogReferenceResolver, parameters: [String: String] = [:]) {
        cancel(); self.entry = entry; isLoading = true; shown = (entry, resolver, parameters)
        // The entry's file changed: shown again. An IntLib (an embedded entry; its in-place save announces the IntLib) is
        // listed again first: its entries carry the IntLib's fingerprint, so the old one would read as stale.
        observing = Task { [weak self] in
            var entry = entry
            let stream = await DocumentStore.shared.libraryEvents()
            for await path in stream {
                guard !Task.isCancelled else { return }
                guard path == DocumentStore.locator(entry.source.path) else { continue }
                let fresh = entry.embeddedPath == nil ? nil : try? await resolver.list(entry.source).entries.first(where: {
                    $0.name == entry.name && $0.kind == entry.kind && $0.embeddedPath == entry.embeddedPath })
                guard let self, !Task.isCancelled else { return }
                if let fresh { entry = fresh; self.entry = fresh; shown = (fresh, resolver, parameters) }
                refresh(entry,resolver:resolver,parameters:parameters)
            }
        }
        refresh(entry,resolver:resolver,parameters:parameters)
    }
    private func refresh(_ entry: CatalogLibraryEntry,resolver: CatalogReferenceResolver,parameters: [String:String]) {
        task?.cancel(); generation += 1
        let run = generation
        task = Task { [weak self] in
            do {
                let theme = DisplaySettings.theme
                let result = try await resolver.preview(entry, parameters: parameters, theme: theme)
                try Task.checkCancellation()
                guard let self, run == generation else { return }
                let scene = Self.framed(result.scene, symbol: entry.kind == .symbol, paper: theme.paper)
                self.scene = scene; error = nil; problems = result.diagnostics + scene.issues.map(\.message); isLoading = false; revision += 1
            } catch is CancellationError {
            } catch { guard let self, run == generation else { return }; self.error = String(describing: error); scene = nil; problems = []; revision += 1; isLoading = false }
        }
    }
    /// The scene a preview fits: its bounds the item's drawn objects (text included), a symbol then put on its paper (outside those bounds), so
    /// Fit frames the item, never the paper margin.
    public nonisolated static func framed(_ scene: PCBScene, symbol: Bool, paper: SceneColor) -> PCBScene {
        var scene = scene
        if let drawn = PropertyPreview.bounds(scene.objects) { scene.bounds = drawn }
        return symbol ? LibraryViewer.onPaper(scene, paper) : scene
    }
    public func close() async { cancel(); await finishing?.value }
    public func cancel() {
        observing?.cancel(); observing = nil
        if let pending = task {
            pending.cancel()
            let prior = finishing
            finishing = Task { await prior?.value; await pending.value }
        }
        task = nil; generation += 1
        if scene != nil { scene = nil }
        if entry != nil { entry = nil }
        if error != nil { error = nil }
        if !problems.isEmpty { problems = [] }
        if isLoading { isLoading = false }
        controls.retainedCamera = nil; controls.retainedRenderer = nil
        if !controls.fitAll { controls.fitAll = true }
        if controls.zoom != 1 { controls.zoom = 1 }
    }
}


/// One grid line of the DbLib field mapping card: an explicit `[FieldMap<j>]` row, or a bound snapshot column without one (read-only; same-name implicit mapping).
public enum DbLibMappingLine: Identifiable, Equatable {
    case mapped(DbLibMappingRow), implicit(CatalogColumn)
    public var id: String {
        switch self {
        case let .mapped(row): "m\(row.id)"
        case let .implicit(column): "c\(column.name)"
        }
    }
    /// Snapshot columns in table order (the row-id column is not exposed), each with its explicit rows or one implicit line;
    /// explicit rows naming no snapshot column follow. Without columns (no snapshot) only the explicit rows.
    public static func lines(_ rows: [DbLibMappingRow], columns: [CatalogColumn]?) -> [DbLibMappingLine] {
        guard let columns else { return rows.map(DbLibMappingLine.mapped) }
        return columns.flatMap { column -> [DbLibMappingLine] in
            let own = rows.filter { $0.field == column.name }
            return own.isEmpty ? [.implicit(column)] : own.map(DbLibMappingLine.mapped)
        } + rows.filter { row in !columns.contains { $0.name == row.field } }.map(DbLibMappingLine.mapped)
    }
}

/// `component` is a page only while a component is open (`CatalogViewModel.component`, plan Q2).
public enum CatalogBrowserPage: String, Identifiable, Sendable { case home = "Home", records = "Records", component = "Component"; public var id: Self { self } }

/// One DbLib `[FieldMap<j>]` row of the home page; raw text wherever the value is not a known value.
public struct DbLibMappingRow: Identifiable, Equatable {
    /// Structural fields: the key (`FieldType=0`), `[Library Ref]` and `[Footprint Ref]` / `[Footprint Ref <n>]` (n 0 when unnumbered).
    public enum Role: Equatable {
        case key, symbolRef, footprintRef(Int)
        public var title: String {
            switch self {
            case .key: "Key"
            case .symbolRef: "Symbol Ref"
            case let .footprintRef(n): n == 0 ? "Footprint Ref" : "Footprint Ref \(n)"
            }
        }
    }
    public let id: Int
    /// The `[FieldMap<j>]` section name (`fieldmap7`) and its table's `[Table<i>]` section name (nil without one): edit targets.
    public let section: String
    public let tableSection: String?
    public let table, field, parameter: String
    /// Column type from the bound Local SQLite snapshot; nil without one.
    public let type: String?
    /// `FieldType` when it is neither 0 nor 1.
    public let unknownFieldType: String?
    /// Raw `VisibleOnAdd` (spec default False when absent).
    public let visibleOnAdd: String?
    public let role: Role?
}

@MainActor public struct CatalogReferenceTag: Identifiable {
    public let id: Int
    public let kind: CatalogLibraryReference.Kind
    public let name: String
    /// nil when the page was not resolved (no granted root).
    public let status: CatalogResolution.Status?
    /// A failed footprint of a record where another footprint resolves is not flagged (owner rule R2).
    public var exempt = false
    public init(id: Int, kind: CatalogLibraryReference.Kind, name: String, status: CatalogResolution.Status?, exempt: Bool = false) {
        self.id = id; self.kind = kind; self.name = name; self.status = status; self.exempt = exempt
    }
    public var isIssue: Bool { !exempt && (status.map { ![.found, .foundByFallback].contains($0) } ?? false) }
    public var accessibilityLabel: String {
        "\(kind == .symbol ? "Symbol" : "Footprint") \(name), \(status.map(CatalogViewModel.status) ?? "not checked")"
    }
}
/// A record table column between Key and Symbol / Footprint: one database column of the table.
public struct CatalogTableColumn: Identifiable, Equatable, Sendable {
    /// The column's index in the table (and in each row's cells).
    public let id: Int
    /// The explicit DbLib parameter name without `[` `]`, else the column name.
    public let title: String
    /// The database column name; a Supplier n / Link n pair is also found by it when the mapped `title` is another name.
    public let header: String
    public let isLifecycle: Bool
    /// A merged column: the partner column's id (its cell is shown here) and what the pair is. Both nil for a plain column.
    public let pair: Int?
    public let merge: Merge?
    /// True when this column (the earlier of the pair) holds the part number / URL and `pair` the supplier / description.
    public let swapped: Bool
    /// A folded column's other pairs (single-pair columns, in n order); empty for a plain column.
    public let more: [CatalogTableColumn]
    /// `range`: a `(min)` column (this one) and its `(max)` partner (`pair`) shown as one `min ~ max` cell (PF4).
    public enum Merge: Equatable, Sendable { case supplier, link, range }
    public init(id: Int, title: String, header: String = "", isLifecycle: Bool, pair: Int? = nil, merge: Merge? = nil, swapped: Bool = false, more: [CatalogTableColumn] = []) {
        self.id = id; self.title = title; self.header = header; self.isLifecycle = isLifecycle; self.pair = pair; self.merge = merge; self.swapped = swapped; self.more = more
    }

    /// What a cell shows (pure; the view only draws it).
    public enum Content: Equatable, Sendable {
        case text(String)
        case link(label: String, url: URL)
        /// A link whose path ends in a bitmap image extension: the table shows the picture.
        case image(label: String, url: URL)
        case supplier(name: String, part: String)
    }
    /// Extensions `AsyncImage` decodes (no SVG).
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic"]
    static func linkOrImage(_ label: String, _ url: URL) -> Content {
        imageExtensions.contains(url.pathExtension.lowercased()) ? .image(label: label, url: url) : .link(label: label, url: url)
    }
    /// Folds every `Supplier n` + `Supplier Part Number n` pair into one "Suppliers" column and every `ComponentLink n Description` + `URL`
    /// pair into one "Documents" column (pairs in n order), each at its first pair's place (database order). The column takes the first
    /// pair's lead id (it sorts by it, whichever role it has); the other pairs ride in `more`. The Datasheet column (`isDatasheet`, by title
    /// unless the caller knows the role binding) folds into Documents as a single-column entry, first in it (a lone Datasheet makes the column).
    public static func merged(_ columns: [CatalogTableColumn], isDatasheet: (CatalogTableColumn) -> Bool = { $0.title.caseInsensitiveCompare("Datasheet") == .orderedSame }) -> [CatalogTableColumn] {
        let titles = columns.map { ObjectInfo.Field($0.title, "") }, headers = columns.map { ObjectInfo.Field($0.header, "") }
        // Pairs by the mapped name first, then by the database header for the columns left over (a column mapped to another name).
        func paired(_ find: ([ObjectInfo.Field]) -> [Int: Int]) -> [Int: Int] {
            var result = find(titles)
            let used = Set(result.keys).union(result.values)
            for (a, b) in find(headers) where !used.contains(a) && !used.contains(b) { result[a] = b }
            return result
        }
        // Each pair as a single-pair column (id = lead's id) with its n and its earlier index; the later column is dropped.
        var pairs: [(column: CatalogTableColumn, n: Int, index: Int)] = [], hidden: Set<Int> = []
        func fold(_ primary: Int, _ secondary: Int, _ merge: Merge) {
            let lead = min(primary, secondary), other = max(primary, secondary)
            hidden.insert(lead); hidden.insert(other)
            pairs.append((.init(id: columns[lead].id, title: "", isLifecycle: false, pair: columns[other].id, merge: merge, swapped: secondary < primary),
                          Int(columns[lead].title.filter(\.isNumber)) ?? Int(columns[lead].header.filter(\.isNumber)) ?? 0, lead))
        }
        for (part, supplier) in paired(ParameterPresentation.supplierParts) { fold(supplier, part, .supplier) }
        for (url, description) in paired(ParameterPresentation.componentLinkPairs) { fold(description, url, .link) }
        for (index, column) in columns.enumerated() where isDatasheet(column) && !hidden.contains(index) {
            hidden.insert(index)
            pairs.append((.init(id: column.id, title: "", isLifecycle: false, merge: .link), -1, index))
        }
        // PF4: a `(min)` and `(max)` column of the same name and unit show as one `min ~ max` column at the earlier one's place, headed by the bare name.
        let rest = columns.indices.filter { !hidden.contains($0) }, names = rest.map { columns[$0].header.isEmpty ? columns[$0].title : columns[$0].header }
        var ranges: [Int: CatalogTableColumn] = [:]
        for (a, b) in ValueDisplay.pairs(names) {
            let low = rest[a], high = rest[b]
            hidden.insert(low); hidden.insert(high)
            ranges[min(low, high)] = .init(id: columns[low].id, title: ValueDisplay.label(columns[low].title, folded: true), header: names[a], isLifecycle: false, pair: columns[high].id, merge: .range)
        }
        var folded: [Int: CatalogTableColumn] = [:]  // by the group's first index
        for merge in [Merge.supplier, .link] {
            let group = pairs.filter { $0.column.merge == merge }.sorted { ($0.n, $0.index) < ($1.n, $1.index) }
            guard let first = group.first else { continue }
            folded[group.map(\.index).min()!] = .init(id: first.column.id, title: merge == .supplier ? "Suppliers" : "Documents", isLifecycle: false,
                                                      pair: first.column.pair, merge: merge, swapped: first.column.swapped, more: group.dropFirst().map(\.column))
        }
        // A plain column's title is its cleaned label (PF4); `header` keeps the name its units are parsed from.
        return columns.enumerated().compactMap { index, column in
            folded[index] ?? ranges[index] ?? (hidden.contains(index) ? nil : .init(id: column.id, title: ValueDisplay.label(column.title), header: column.header, isLifecycle: column.isLifecycle))
        }
    }
    /// A folded column's cells, each pair through `content` (`shown`). `cell` reads a cell by column id.
    public func contents(_ cell: (Int) -> CatalogCell) -> [Content] {
        Self.shown(([self] + more).map { $0.content(cell($0.id), $0.pair.map(cell)) })
    }
    /// The Records cell (`cell` reads a cell by column id): a merged column (`merge`) is folded, any other plain.
    public func displayCell(_ cell: (Int) -> CatalogCell) -> CatalogDisplayCell {
        merge != nil ? .init(folded: contents(cell)) : .init(content(cell(id)))
    }
    /// This column in a Records display table: it reads its own cell, its pair's and its folded pairs'.
    public var displayColumn: CatalogDisplayTable<Int>.Column {
        var inputs: [Int] = []
        for read in merge == nil ? [id] : ([self] + more).flatMap({ [$0.id] + ($0.pair.map { [$0] } ?? []) }) where !inputs.contains(read) { inputs.append(read) }
        let slots = Dictionary(uniqueKeysWithValues: inputs.enumerated().map { ($1, $0) })
        return .init(id: id, inputs: inputs) { [self] values in displayCell { slots[$0].map { values[$0] } ?? .null } }
    }
    /// A folded cell's entries: empty ones dropped, and a link or picture whose URL an earlier entry already opens
    /// (a `ComponentLink n` copying the Datasheet or another link).
    public static func shown(_ contents: [Content]) -> [Content] {
        var urls: Set<URL> = []
        return contents.filter {
            switch $0 {
            case .text(""): false
            case let .link(_, url), let .image(_, url): urls.insert(url).inserted
            default: true
            }
        }
    }
    /// A supplier part number worth showing: at least two characters, one of them a letter or digit ("-", "--", "." are not).
    static func isPartNumber(_ value: String) -> Bool {
        value.count >= 2 && value.contains { $0.isLetter || $0.isNumber }
    }
    /// The icon of a Documents entry (owner 2026-11-15), from its description, else its URL path: a datasheet, an environment
    /// document (RoHS, REACH, conflict minerals), a drawing (mechanical, package outline, land pattern), else a file by its extension.
    public enum DocumentKind: Equatable {
        case datasheet, environment, drawing
        /// The URL's file extension, uppercased ("PDF"); nil when it has none.
        case file(String?)
        public var systemImage: String {
            switch self {
            case .datasheet: "doc.text"
            case .environment: "leaf"
            case .drawing: "pencil.and.ruler"
            case .file: "doc"
            }
        }
        public static func of(label: String, url: URL) -> DocumentKind {
            func kind(_ text: String) -> DocumentKind? {
                let text = text.lowercased()
                func has(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
                // ponytail: substring keywords; a word list per language if non-English descriptions show up.
                if has(["rohs", "reach", "conflict mineral", "cmrt", "emrt", "svhc", "environment", "material declaration", "halogen"]) { return .environment }
                if has(["drawing", "outline", "land pattern", "footprint", "mechanical", "dimension"]) { return .drawing }
                if has(["datasheet", "data sheet", "data-sheet"]) { return .datasheet }
                return nil
            }
            let ext = url.pathExtension.uppercased()
            return kind(label) ?? kind(url.path) ?? .file(ext.isEmpty || ext.count > 5 || !ext.allSatisfy { $0.isLetter || $0.isNumber } ? nil : ext)
        }
    }
    /// The cell: a merged pair shows its usable half when the other is empty, `*` or NULL (nothing when neither); a value that is
    /// a web link is a link (the merged link also allows a file URL).
    public func content(_ lead: CatalogCell, _ other: CatalogCell? = nil) -> Content {
        // The cells arrive as this column's and its pair's; the roles (supplier / part, description / URL) do not depend on order.
        let (first, second) = swapped && other != nil ? (other!, lead) : (lead, other)
        func usable(_ cell: CatalogCell) -> String? {
            let value = cell.display.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || value == "*" || value.uppercased() == "NULL" ? nil : value
        }
        func url(_ name: String, _ value: String, file: Bool) -> URL? {
            ObjectInfo.link(name: name, value: value)?.url.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) || file && $0.scheme?.lowercased() == "file" ? $0 : nil }
        }
        let a = usable(first), b = second.flatMap(usable)
        switch pair == nil ? nil : merge {  // a folded Datasheet entry (no pair) reads like a plain link cell
        case .range?:
            // Both sides share the header's unit (`ValueDisplay.pairs`).
            return .text(ValueDisplay.text([a ?? "", b ?? ""], headers: [header, header]))
        case .supplier?:
            // Owner 2026-11-15: no usable part number, nothing to show (a filled supplier name alone is not an entry).
            guard let b, Self.isPartNumber(b) else { return .text("") }
            guard let a else { return .text(b) }
            return .supplier(name: a, part: b)
        case .link?:
            // first is the description, second the URL; a link without a description reads "Link" (as on the component page), never the raw URL.
            if let b, let link = url("ComponentLinkURL", b, file: true) { return Self.linkOrImage(a ?? "Link", link) }
            // A URL that cannot be opened stays readable: both values as text.
            return .text([a, b].compactMap { $0 }.joined(separator: " · "))
        case nil:
            let text = CatalogViewModel.display(first)
            // The Datasheet folded into Documents reads "Datasheet" beside the described links; a plain link column shows its URL.
            if let a, let link = url(merge == .link ? "Datasheet" : title, a, file: title.caseInsensitiveCompare("Thumbnail") == .orderedSame) { return Self.linkOrImage(merge == .link ? "Datasheet" : text, link) }
            return .text(ValueDisplay.text([text], headers: [header]))
        }
    }
}
extension CatalogViewModel {
    /// Role bindings of the current table, from the page's mapping (empty before the first page).
    public var roleBindings: [CatalogRoleBinding] { page?.rows.first.map { CatalogRoles.bindings($0.mapped) } ?? [] }
    /// Every column of the current table's schema in database order, independent of the loaded rows (the DbLib definition's
    /// mapping, else the last row seen of that table), except the key column and columns mapped only as library paths/refs: the Key
    /// and Symbol / Footprint columns show those (each fact once). A column mapped more than once is headed by its first
    /// non-structural parameter.
    public var tableColumns: [CatalogTableColumn] {
        guard let table else { return [] }
        let mappings = dbLib != nil ? draftMappings : tableMappings[Self.tableKey(table.schema, table.name)] ?? []
        let key = mappings.first(where: \.isKey)?.column, lifecycle = roleBindings.first { $0.role == .lifecycle }?.column
        // A DbLib map the inspection dropped as malformed binds nothing (no raw value in the cell help): such a column stays visible, so
        // a structural-only column is hidden only when a loaded row validated its map (none loaded: shown).
        let validated = dbLib != nil ? Set(((selected ?? page?.rows.first)?.mapped ?? []).filter { !$0.isImplicit }.map(\.column)) : nil
        let datasheet = roleBindings.first { $0.role == .datasheet }?.column
        let columns = CatalogTableColumn.merged(table.columns.enumerated().compactMap { index, column in
            let mapped = mappings.filter { $0.column == column.name }, parameter = mapped.first { !CatalogDraft.isStructural($0.parameter) }?.parameter
            guard column.name != key, mapped.isEmpty || parameter != nil || validated.map({ !$0.contains(column.name) }) ?? false else { return nil }
            return .init(id: index, title: parameter?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? column.name, header: column.name, isLifecycle: column.name == lifecycle)
        }, isDatasheet: { table.columns.indices.contains($0.id) && table.columns[$0.id].name == datasheet || datasheet == nil && $0.title.caseInsensitiveCompare("Datasheet") == .orderedSame })
        // Owner 2026-11-15: the part number and the suppliers always lead (after the key column): the MPN column when it is not the key, then Suppliers.
        let mpn = roleBindings.first { $0.role == .manufacturerPartNumber }?.column
        func rank(_ column: CatalogTableColumn) -> Int {
            if table.columns.indices.contains(column.id), table.columns[column.id].name == mpn { return 0 }
            return column.merge == .supplier ? 1 : 2
        }
        return columns.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
    /// The key column's header: its mapped parameter name (the owner's "Manufacturer Part Number"), else its column name; "Key" when none is mapped.
    public var keyTitle: String {
        guard let table else { return "Key" }
        let mappings = dbLib != nil ? draftMappings : tableMappings[Self.tableKey(table.schema, table.name)] ?? []
        guard let key = mappings.first(where: \.isKey)?.column else { return "Key" }
        let parameter = mappings.first { $0.column == key && !CatalogDraft.isStructural($0.parameter) }?.parameter
        return parameter?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? key
    }
    /// The running work the status strip names (owner 2026-11-15): supplier asks, the on-device model, a table read, an IntLib's
    /// Extract Sources; nil when idle.
    public var activity: String? {
        if extracting { return "Extracting sources…" }
        if visiblePage == .component, let batch = componentBatch {
            if let sync = batch.sync, sync.isRunning { return "Asking suppliers: \(sync.proposals.count) of \(sync.total) records" }
            if batch.isSuggesting { return "Apple Intelligence: suggesting mapping…" }
            if batch.isCheckingValues { return "Apple Intelligence: comparing values…" }
        } else if visiblePage == .component, let detail = component {
            if detail.isFetching { return "Asking suppliers: \(detail.answered) of \(detail.suppliers.count) answered" }
            if detail.isSuggesting { return "Apple Intelligence: suggesting mapping…" }
            if detail.isCheckingValues { return "Apple Intelligence: comparing values…" }
        }
        if isSearching { return "Reading records…" }
        return isLoading ? "Reading the catalog…" : nil
    }
    /// The server sort name of a header: the column's database name; nil column is Key, the mapped key column (nil when none is
    /// mapped: the record identity order).
    public func sortName(of column: CatalogTableColumn?) -> String? {
        guard let table else { return nil }
        if let column { return table.columns.indices.contains(column.id) ? table.columns[column.id].name : nil }
        let mappings = dbLib != nil ? draftMappings : tableMappings[Self.tableKey(table.schema, table.name)] ?? []
        return mappings.first(where: \.isKey)?.column
    }
    /// The server sort name of the Symbol / Footprint column: the database column mapped to `[Library Ref]`, or to the first
    /// `[Footprint Ref]` (no suffix, else the lowest `n`); nil when unmapped (the header does not sort). Same reserved-name rule as `mappingRows`.
    public func sortName(ofReference kind: CatalogLibraryReference.Kind) -> String? {
        guard let table else { return nil }
        let mappings = dbLib != nil ? draftMappings : tableMappings[Self.tableKey(table.schema, table.name)] ?? []
        if kind == .symbol { return mappings.first { $0.parameter == "[Library Ref]" }?.column }
        let slots = mappings.compactMap { map -> (Int, String)? in
            guard map.parameter.hasPrefix("[Footprint Ref"), map.parameter.hasSuffix("]") else { return nil }
            let suffix = map.parameter.dropFirst("[Footprint Ref".count).dropLast().trimmingCharacters(in: .whitespaces)
            if suffix.isEmpty { return (0, map.column) }
            return Int(suffix).flatMap { $0 > 0 ? ($0, map.column) : nil }
        }
        return slots.min { $0.0 < $1.0 }?.1
    }
    /// A merged Suppliers / Documents column sorts by the first non-empty field of its group: the group's other database columns
    /// (nil for a plain column, so the saved sort and the query stay as before).
    func mergedSortColumns(of lead: String) -> [String]? {
        guard let table, let merged = tableColumns.first(where: { $0.merge != nil && table.columns.indices.contains($0.id) && table.columns[$0.id].name == lead }) else { return nil }
        let names = ([merged] + merged.more).flatMap { [$0.id] + ($0.pair.map { [$0] } ?? []) }.compactMap { table.columns.indices.contains($0) ? table.columns[$0].name : nil }
        let rest = names.filter { $0 != lead }
        return rest.isEmpty ? nil : rest
    }
    /// A header click: the identity order (nil) has no descending, so a click there cannot leave a descending indicator.
    public func setHeaderSort(column: String?, reversed: Bool) {
        sortColumn = column
        descending = column != nil && reversed
    }
    /// The Symbol / Footprint cell's help (the Mac's All Fields for links): each structural column's raw value (NULL and "" differ),
    /// each link's diagnostics and status, and the path a filename fallback found.
    /// `kind` limits it to the Symbol or the Footprint column (nil: both).
    public func referenceHelp(for record: CatalogInspection, kind: CatalogLibraryReference.Kind? = nil) -> String {
        let raw = record.mapped.filter { !$0.isImplicit && CatalogDraft.isStructural($0.parameter) && (kind == nil || $0.parameter.hasPrefix("[Footprint") == (kind == .footprint)) }.map { "\($0.parameter): \(Self.display($0.value))" }
        let links = record.references.enumerated().filter { kind == nil || $0.element.kind == kind }.map { index, reference in
            let result = pageResults(record)?[index], item = reference.item.map { Self.display(.text($0)) } ?? "NULL"
            var line = "\(reference.kind == .symbol ? "Symbol" : "Footprint") \(item): \(result.map { Self.status($0.status) } ?? "unchecked")"
            if let result, result.status == .foundByFallback, let entry = result.candidates.first { line += " · found \(entry.source.path)" }
            return ([line] + reference.diagnostics).joined(separator: " · ")
        }
        return (raw + links).joined(separator: "\n")
    }
    public func referenceTags(for record: CatalogInspection, kind: CatalogLibraryReference.Kind? = nil) -> [CatalogReferenceTag] {
        let results = pageResults(record), broken = results.map(CatalogResolution.brokenLinks)
        return record.references.enumerated().compactMap { index, reference in
            guard kind == nil || reference.kind == kind else { return nil }
            // An empty footprint (BOM-only part) is no link: no tag.
            guard Self.isBrokenLink(reference) else { return nil }
            let resolution = results?[index]
            let name = resolution?.itemName ?? reference.item ?? reference.path ?? "(unnamed)"
            return CatalogReferenceTag(id: index, kind: reference.kind, name: name, status: resolution?.status, exempt: broken.map { !$0.contains(index) } ?? false)
        }
    }
    /// An IntLib tab's Edit Symbol / Edit Footprint target: the symbol, or the first non-empty footprint, of the one selected record
    /// (Records) or of the component page, when it resolves to an embedded item; nil on any other catalog, or before it resolved.
    public func embeddedEntry(_ kind: CatalogLibraryReference.Kind) -> CatalogLibraryEntry? {
        guard isIntegrated else { return nil }
        let entry: CatalogLibraryEntry?
        switch visiblePage {
        case .component:
            let slot = component?.slots.first { $0.kind == kind && !($0.kind == .footprint && ($0.item ?? "").isEmpty && ($0.library ?? "").isEmpty) }
            entry = slot?.entry ?? slot?.resolution.flatMap { $0.isResolved ? $0.candidates.first : nil }
        case .records:
            guard selectedKeys.count == 1, let row = selected, let results = pageResults(row) else { return nil }
            entry = results.first { $0.reference.kind == kind && !CatalogResolution.isEmptyFootprint($0.reference) }.flatMap { $0.isResolved ? $0.candidates.first : nil }
        case .home: return nil
        }
        return entry.flatMap { $0.embeddedPath != nil && $0.issue == nil ? $0 : nil }
    }
    /// Home | Records; Records only once a Local SQLite session is bound. Other catalogs only have records.
    public var browserPages: [CatalogBrowserPage] { (!isDbLib ? [.records] : summary == nil ? [.home] : [.home, .records]) + (component != nil || componentBatch != nil || componentSeries != nil ? [.component] : []) }
    public var visiblePage: CatalogBrowserPage { browserPages.contains(browserPage) ? browserPage : browserPages[0] }
    /// Mappings of one DbLib table (all tables when nil), in file order; `snapshot` gives a table's bound snapshot for column types.
    /// Field maps name only their table (joins by name); the chosen table keeps its schema, others are the first of that name.
    public static func mappingRows(_ definition: DbLibDefinition, table: DbLibDefinition.Section?, snapshot: (DbLibDefinition.Section) -> CatalogTable? = { _ in nil }) -> [DbLibMappingRow] {
        definition.mappings.enumerated().compactMap { index, map in
            let name = map.value("tablenameonly") ?? "", field = map.value("fieldnameonly") ?? "?", parameter = map.value("parametername") ?? "?"
            guard table == nil || name == table?.value("tablename") else { return nil }
            let owner = table ?? definition.tables.first { $0.value("tablename") == name }
            let fieldType = map.value("fieldtype")
            var role: DbLibMappingRow.Role? = fieldType == "0" ? .key : parameter == "[Library Ref]" ? .symbolRef : nil
            // Same reserved-name rule as the model's reference parser.
            if role == nil, parameter.hasPrefix("[Footprint Ref"), parameter.hasSuffix("]") {
                let suffix = parameter.dropFirst("[Footprint Ref".count).dropLast().trimmingCharacters(in: .whitespaces)
                if suffix.isEmpty { role = .footprintRef(0) } else if let n = Int(suffix), n > 0 { role = .footprintRef(n) }
            }
            let type = owner.flatMap(snapshot)?.columns.first { $0.name == field }?.type
            return DbLibMappingRow(id: index, section: map.name, tableSection: owner?.name, table: name, field: field, parameter: parameter, type: type,
                                   unknownFieldType: ["0", "1", nil].contains(fieldType) ? nil : fieldType,
                                   visibleOnAdd: map.value("visibleonadd"), role: role)
        }
    }
    /// Index of a DbLib table in the listed snapshot (`tableListing`: the bound session's, else the G2 preview's): name, and schema when
    /// the DbLib names one (as `DbLibReader.validate`).
    public func summaryIndex(_ table: DbLibDefinition.Section) -> Int? {
        guard let listing = tableListing, let name = table.value("tablename") else { return nil }
        let schema = table.value("schemaname") ?? ""
        return listing.tables.firstIndex { $0.name == name && (schema.isEmpty || schema == $0.schema) }
    }
    public func recordCount(table: DbLibDefinition.Section) -> Int? {
        guard let listing = tableListing, let index = summaryIndex(table), listing.counts.indices.contains(index) else { return nil }
        return listing.counts[index]
    }
    /// The listed snapshot table of a DbLib table (schema-qualified): the bound or live session's, else the preview's.
    public func snapshotTable(_ table: DbLibDefinition.Section) -> CatalogTable? {
        guard let listing = tableListing, let index = summaryIndex(table) else { return nil }
        return listing.tables[index]
    }
    /// The DbLib table (offset in the definition) Home shows: the one listed at `tableIndex`, or without a listing the definition table at that
    /// index (the first table before any pick, so a live tab opens on a table's mapping).
    public var homeTableOffset: Int? {
        guard let tables = dbLib?.tables, !tables.isEmpty else { return nil }
        guard let tableIndex else { return tableListing == nil ? 0 : nil }
        if tableListing != nil { return tables.firstIndex { summaryIndex($0) == tableIndex } }
        return tables.indices.contains(tableIndex) ? tableIndex : 0
    }
    /// Home's table pick drives `tableIndex`, shared with the sidebar and Records.
    public func selectHomeTable(_ offset: Int) {
        guard let tables = dbLib?.tables, tables.indices.contains(offset) else { return }
        if tableListing == nil { tableIndex = offset } else if let index = summaryIndex(tables[offset]) { tableIndex = index }
    }
    /// Records of the DbLib's matched tables; nil without a listed snapshot.
    public var dbLibRecordCount: Int? { tableListing == nil ? nil : (dbLib?.tables ?? []).compactMap { recordCount(table: $0) }.reduce(0, +) }
    /// Failed links of the loaded page, symbols and footprints counted per link, with the first affected record key;
    /// nil until the page was resolved against a granted library root.
    public var pageBrokenLinks: (symbols: Int, footprints: Int, firstKey: String?)? {
        guard !pageResolutions.isEmpty, let rows = page?.rows else { return nil }
        var symbols = 0, footprints = 0, first: String?
        for row in rows {
            let results = pageResults(row) ?? []
            for index in CatalogResolution.brokenLinks(results).sorted() {
                if results[index].reference.kind == .symbol { symbols += 1 } else { footprints += 1 }
                if first == nil { first = Self.recordKey(row) }
            }
        }
        return (symbols, footprints, first)
    }
    /// Distinct symbol and footprint references (path and item) on the loaded page; empty items are not counted.
    public var pageReferenceCounts: (symbols: Int, footprints: Int)? {
        guard let rows = page?.rows else { return nil }
        func count(_ kind: CatalogLibraryReference.Kind) -> Int {
            Set(rows.flatMap { $0.references.filter { $0.kind == kind && $0.item?.isEmpty == false }.map { [$0.path, $0.item] } }).count
        }
        return (count(.symbol), count(.footprint))
    }
    /// Whether a reference is a link at all: an empty footprint (no path and no item, whatever its diagnostics) is a BOM-only part.
    /// Which links are broken is `CatalogResolution.brokenLinks` (per record, owner rule R2).
    public static func isBrokenLink(_ reference: CatalogLibraryReference) -> Bool { !CatalogResolution.isEmptyFootprint(reference) }
    public static func recordKey(_ record: CatalogInspection) -> String { record.mapped.first(where: \.isKey).map { display($0.value) } ?? "" }
    /// Pure (nonisolated): the display table computes cells off the main actor.
    nonisolated public static func display(_ cell: CatalogCell) -> String {
        switch cell {
        case .null: "NULL"
        case let .integer(value): String(value)
        case let .text(value): value.isEmpty ? "\"\"" : value == "NULL" ? "\"NULL\"" : value
        }
    }
    public static func status(_ status: CatalogResolution.Status) -> String {
        switch status {
        case .found: "Resolved (file and item)"
        case .foundByFallback: "Found by filename fallback · stored path unchanged"
        case .missing: "Missing file or item"
        case .ambiguous: "Ambiguous reference"
        case .outsideRoot: "Outside granted folder"
        case .unsupported: "Unsupported reference"
        case .invalid: "Invalid reference or library"
        case .limit: "Resolution limit reached"
        }
    }
}


extension CatalogViewModel {
    /// Records edit on every backend (Local SQLite and a live DbLib, Q4); each edit commits at once, so a catalog tab has no Save.
    public var canEdit: Bool { session != nil && !isIntegrated && !closed && !closeInProgress && !isMutating && editState?.closing != true }
    /// True while a draft or the delete confirmation is open; the command layer refuses new record commands then.
    public var recordCommandsBlocked: Bool { draft != nil || confirmingDelete || componentBatch?.isMutating == true }
    /// The current table's explicit field mappings, independent of the loaded page on a DbLib tab: the DbLib definition's field maps
    /// for the bound table (as Home lists them); other catalogs have no definition here, so a loaded row's validated mapping.
    public var draftMappings: [CatalogDraftMapping] {
        if let definition = dbLib, let tableIndex, let section = definition.tables.first(where: { summaryIndex($0) == tableIndex }) {
            return Self.validMappings(definition, table: section, columns: snapshotTable(section)?.columns.map(\.name))
        }
        return (selected ?? page?.rows.first).map(Self.explicitMappings) ?? []
    }
    /// The table's field maps the catalog's prepare step accepts (`ComponentCatalog.validFieldMap`); `columns` nil: not checked.
    static func validMappings(_ definition: DbLibDefinition, table: DbLibDefinition.Section, columns: [String]?) -> [CatalogDraftMapping] {
        let name = table.value("tablename") ?? ""
        return Self.mappingRows(definition, table: table).compactMap { row in
            ComponentCatalog.validFieldMap(pairs: definition.mappings[row.id].options, table: name, columns: columns)
                .map { CatalogDraftMapping(column: $0.column, parameter: $0.parameter, isKey: $0.isKey) }
        }
    }
    public static func explicitMappings(_ row: CatalogInspection) -> [CatalogDraftMapping] {
        row.mapped.filter { !$0.isImplicit }.map { CatalogDraftMapping(column: $0.column, parameter: $0.parameter, isKey: $0.isKey) }
    }
    public static func tableKey(_ schema: String, _ table: String) -> String { schema + "." + table }
    /// `base` overrides the summary's snapshot (Create and continue opens on the state its commit published);
    /// `source` opens the new draft on the Add Component step (S1) with that source (nil: the record editor at once).
    public func beginDraft(duplicate: Bool = false, adding: Bool = false, source: AddComponent.Source? = nil, base: CatalogSnapshot? = nil) {
        guard canEdit, !recordCommandsBlocked, let summary, let table else { return }
        let mapped = draftMappings
        if adding {
            let cells: [CatalogCell] = table.columns.map { $0.nullable ? .null : $0.type == "int" ? .integer(0) : .text("") }
            draft = CatalogDraft(base: base ?? summary.snapshot, table: table, mode: .add, cells: cells, mappings: mapped)
        } else if let selected {
            let key = selected.record.key
            draft = CatalogDraft(base: base ?? summary.snapshot, table: table,
                mode: duplicate ? .duplicate(key) : .edit(key), cells: selected.record.cells, mappings: mapped)
        }
        if adding, let source {
            draft?.addStep = AddComponent(source: source, lookup: SupplierLookup(store: supplierCredentials, makeClient: supplierClientFactory))
        }
        draft?.supplierFields = supplierFields
        draft?.namingConvention = namingConvention; draft?.namingStyle = namingStyle
        reloadSupplierFields()
    }
    /// One `CatalogEdit`; `continuing` (Create and continue) then opens a fresh new-record draft.
    public func applyDraft(continuing: Bool = false) async {
        guard canEdit, let session, let draft else { return }
        isMutating = true
        // Plan section 9: an exact duplicate (whole table, checked again now) refuses Create; a failed check does not.
        if draft.isAdding, let found = try? await duplicates(mpn: draft.duplicateQuery.mpn, numbers: draft.duplicateQuery.numbers) {
            draft.duplicates = found
            if let first = found.exact.first { isMutating = false; draft.error = "Already in the library as \(first.key)"; return }
        }
        do {
            let result = try await session.apply([draft.command()], base: draft.base)
            if self.draft === draft { self.draft = nil }
            operationError = nil
            var base: CatalogSnapshot?
            if continuing { base = await session.state().summary.snapshot }
            isMutating = false
            if draft.isAdding { onAdded?(result.changes.added.compactMap(\.catalogKey)) }
            if let base { beginDraft(adding: true, base: base) }
            // A supplier pick (Add Component): the new record's page opens; Enhance there asks the other providers.
            else if draft.opensComponent, let key = result.changes.added.first?.catalogKey { openComponent(key) }
        } catch { isMutating = false; draft.error = String(describing: error) }
    }
    /// The editor's Cancel commits nothing; refused while Save is in flight, so it never hides a committed edit.
    public func cancelDraft() { if !isMutating { draft = nil; onAdded = nil } }
    /// The editor's Duplicate: the open edit becomes a duplicate of its record with the typed values.
    public func duplicateDraft() {
        guard !isMutating, let draft, case let .edit(id) = draft.mode else { return }
        draft.mode = .duplicate(id)
    }
    /// Loads the entry unless the viewer already shows it (a load replaces a pending one; stale results are dropped); nil clears it.
    private func show(_ entry: CatalogLibraryEntry?, in viewer: CatalogPreviewViewer, resolver: CatalogReferenceResolver) {
        if let entry { if viewer.entry?.source != entry.source || viewer.entry?.index != entry.index || viewer.entry?.sourceFingerprint != entry.sourceFingerprint { viewer.load(entry, resolver: resolver) } } else { viewer.cancel() }
    }
    /// Records of the loaded page using an item (by kind and name, case-insensitive).
    public func usage(_ kind: CatalogLibraryReference.Kind, _ name: String) -> Int {
        (page?.rows ?? []).filter { $0.references.contains { $0.kind == kind && $0.item?.caseInsensitiveCompare(name) == .orderedSame } }.count
    }
    /// Whole-table duplicates in the current table (plan section 9), never the loaded page; one statement per check. Exact: the MPN column
    /// (`readColumn(.manufacturerPartNumber)`) equal to `mpn` (trimmed, case-insensitive), or a Supplier Part Number column (every pair) equal to
    /// one of `numbers`. Similar (`AddComponent.similar`): records containing `AddComponent.searchText(mpn)`, exact ones left out.
    /// Exact and stem-equal records come from equality statements (as given, upper, lower case), so they are never past a cap.
    /// ponytail: the prefix statement reads at most 200 rows (a prefix shared by more records lists the first 200 similar); a mixed-case MPN
    /// stored in another case than these three is not found by equality.
    public func duplicates(mpn: String, numbers: [String] = []) async throws -> CatalogDuplicates {
        guard let session, let table else { return CatalogDuplicates() }
        let mappings = draftMappings, mpn = mpn.trimmingCharacters(in: .whitespaces)
        let mpnColumn = SupplierFieldColumns(columns: table.columns, mappings: mappings, overrides: supplierFields, convention: namingConvention).readColumn(.manufacturerPartNumber)
        let mpnIndex = mpnColumn.flatMap { name in table.columns.firstIndex { $0.name == name } }
        func cell(_ row: CatalogInspection) -> String {
            mpnIndex.flatMap { row.record.cells.indices.contains($0) ? row.record.cells[$0].text : nil }?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        func rows(_ predicate: CatalogPredicate) async throws -> [CatalogInspection] { try await session.rows(schema: table.schema, table: table.name, where: predicate) }
        var exact: [CatalogInspection] = [], similar: [CatalogInspection] = []
        func cases(_ texts: [String]) -> [CatalogCell] { Array(Set(texts.flatMap { [$0, $0.uppercased(), $0.lowercased()] })).map { .text($0) } }
        if let mpnColumn, !mpn.isEmpty {
            // Equality on the MPN and its stem (as given, upper, lower case), so the exact row is never past a cap.
            let equal = try await rows(.anyOf(column: mpnColumn, values: cases([mpn, AddComponent.stem(mpn)].filter { !$0.isEmpty })))
            exact = equal.filter { cell($0).caseInsensitiveCompare(mpn) == .orderedSame }
            similar = (try await rows(.text(AddComponent.searchText(mpn), .unicodeFolded, columns: [mpnColumn]))) + equal
            similar = similar.filter { AddComponent.similar(cell($0), mpn) }
        }
        let wanted = Array(Set(numbers.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }))
        if !wanted.isEmpty {
            for pair in SupplierPair.pairs(table.columns.map(\.name), labels: SupplierFieldColumns.labels(mappings)) {
                exact += try await rows(.anyOf(column: pair.number, values: cases(wanted)))
            }
        }
        var seen = Set<CatalogRecordKey>()
        func matches(_ rows: [CatalogInspection]) -> [CatalogDuplicates.Match] {
            rows.filter { seen.insert($0.record.key).inserted }.map { .init(key: Self.recordKey($0), record: $0.record.key, mpn: cell($0)) }
        }
        let exactMatches = matches(exact)
        return CatalogDuplicates(exact: exactMatches, similar: matches(similar))
    }
    /// The record editor's duplicate card: `duplicates` of the draft's MPN and supplier part numbers; nil for an edit or when the check fails.
    public func checkDuplicates(_ draft: CatalogDraft) async {
        guard draft.isNew else { draft.duplicates = nil; return }
        let query = draft.duplicateQuery, found = try? await duplicates(mpn: query.mpn, numbers: query.numbers)
        if !Task.isCancelled { draft.duplicates = found }
    }
    /// S1's library marks: each result's `duplicates` by its MPN and supplier part number, in order.
    /// ponytail: up to 3 statements per result (40 results: 120 short statements); one grouped statement if a live server makes the marks slow.
    public func markResults(_ add: AddComponent) async {
        add.marks = [:]
        for (index, part) in add.lookup.results.enumerated() {
            guard !Task.isCancelled, let found = try? await duplicates(mpn: part.manufacturerPartNumber, numbers: [part.supplierPartNumber ?? ""]),
                  !Task.isCancelled else { return }
            add.marks[index] = found
        }
    }
    public func deleteSelected() async {
        guard canEdit, let session, let selected, let summary else { return }
        isMutating = true; defer { isMutating = false }
        do { _ = try await session.apply([.delete(key: selected.record.key, prior: selected.record.cells)], base: summary.snapshot, label: "Delete record"); operationError = nil }
        catch { operationError = String(describing: error) }
    }
    /// A DbLib tab without a Local SQLite copy reads and writes the live SQL Server (the Libraries rule `RegisteredLibrary.isLive`; a
    /// Local SQLite that failed to open sets `dbLibIssue` instead). Its mapping lives in the DbLib file only.
    public var isLiveDbLib: Bool { isDbLib && backingCatalogURL == nil && dbLibIssue == nil }
    /// A live tab's session: the store's pooled one with the options Libraries saved (login, columns and counts, no row; Settings shares
    /// it). Nil, the tab staying on Home, when the DbLib is not registered and enabled or the connection fails (`liveFailure` says why).
    private func connectLive() async throws -> CatalogSession? {
        guard let entry = await settings.registeredLibrary(at: url), entry.enabled, entry.isLive else { return nil }
        do { return try await store.catalog(at: url, for: owner, connectionOptions: entry.connectionOptions) }
        catch is CancellationError { throw CancellationError() }
        catch { if !closed { liveFailure = (error as? DatabaseConnectionError)?.status ?? .failed(errorClass: "DbLib", message: "\(error)") }; return nil }
    }
    /// Home's Test Connection. A bound tab checks its Local SQLite; a registered, enabled live DbLib is probed on this click (login and column discovery only, Q7).
    public func testDbLibConnection() async {
        guard isDbLib, !isLoading, !closeInProgress else { return }
        actionResult = nil
        defer { if let check = dbLibConnectionCheck { actionResult = check.message } }
        if let backing = backingCatalogURL {
            _ = await refreshDbLibBinding()
            if dbLibBindingConfigured == nil { dbLibConnectionCheck = (false, "Library settings could not be read to check the binding.") }
            else if let bound = await settings.localBindingPath(url) {
                if DocumentStore.locator(bound) != DocumentStore.locator(backing.path) { dbLibConnectionCheck = (false, "Libraries now binds another Local SQLite; reopen this tab.") }
                else if FileManager.default.isReadableFile(atPath: backing.path) {
                    dbLibConnectionCheck = (true, "Local SQLite reachable · \(summary?.tables.count ?? 0) tables")
                } else { dbLibConnectionCheck = (false, "Local SQLite is not readable: \(backing.lastPathComponent)") }
            } else { dbLibConnectionCheck = (false, "Libraries no longer binds a Local SQLite to this DbLib; reopen this tab.") }
            return
        }
        guard let entry = await settings.registeredLibrary(at: url), entry.enabled, entry.isLive else {
            dbLibConnectionCheck = (false, "No connection configured: use Libraries Settings."); return
        }
        // Q7 (owner 2026-11-11): the login and the column discovery only, no row read; the tab's session and State are untouched.
        do {
            let probe = try await probeLive(url, entry.connectionOptions)
            guard !isClosed else { return }
            dbLibConnectionCheck = (true, Self.reachable(probe))
        } catch is CancellationError {
        } catch {
            guard !isClosed else { return }
            dbLibConnectionCheck = (false, ((error as? DatabaseConnectionError)?.status ?? .failed(errorClass: "DbLib", message: "\(error)")).text)
        }
    }
    static func reachable(_ probe: DatabaseLibrary.Probe) -> String {
        "SQL Server reachable · \(probe.host) · \(probe.database) · \(probe.tables.count == 1 ? "1 table" : "\(probe.tables.count) tables") · " + (probe.encrypted ? "encrypted" : "not encrypted")
    }
    /// Home's Refresh Tables: binding, definition, live tables and the loaded page again.
    /// ponytail: an external change to the bound SQLite or the DbLib file is not picked up here (no file re-read); reopen the tab.
    public func refreshDbLibHome() async {
        guard isDbLib, !isLoading, !closeInProgress else { return }
        actionResult = nil
        if isLiveDbLib, session == nil, let reconnect { if reconnect() { actionResult = "Reconnecting…" }; return }
        var failure: String?
        _ = await refreshDbLibBinding()
        await refreshDbLib()
        // ponytail: a live tab whose connection failed reconnects by reopening (a click on its tab does); no in-place bind.
        if isLiveDbLib {
            if let session { do { try await session.refresh() } catch { failure = "Refresh failed: " + ((error as? DatabaseConnectionError)?.status.text ?? "\(error)") } }
            else { failure = "Refresh failed: not connected. Reopen the DbLib to connect again." }
        }
        // A pending search (debounce included: isSearching is set before the sleep) finishes by itself; re-running would cancel it and use the old offset.
        // The links are checked again with the page (a fixed one loses its red cross).
        await resolver?.invalidateCache(); pageResolutions = [:]
        if session != nil, table != nil, !isSearching { search(offset: page?.offset ?? 0, debounce: false) } else { resolvePage() }
        actionResult = failure ?? "Refreshed · \(summary?.tables.count ?? 0) tables"
    }
    /// Home's Verify Links: the resolver caches its folder index and listings, so drop them to really look again.
    public func verifyLinks() async {
        guard !isLoading, !closeInProgress, let resolver else { return }
        actionResult = nil
        await resolver.invalidateCache()
        // Every row is checked again: a fixed link loses its red cross.
        pageResolutions = [:]
        resolvePage()
        await pageResolveTask?.value
        if let broken = pageBrokenLinks {
            actionResult = broken.symbols + broken.footprints == 0 ? "Links verified · no broken links on this page" : "Links verified · \(broken.symbols) symbol and \(broken.footprints) footprint links broken"
        }
    }
    /// The table and explicit maps the lifecycle columns are judged against: the session's current table (Local SQLite or live) with its
    /// validated maps; nil without a session or a picked table.
    private var lifecycleTarget: (table: CatalogTable, explicit: [CatalogDraftMapping])? {
        if let table, session != nil { return (table, lifecycleExplicitMappings(table)) }
        return nil
    }
    /// The live reader's schema choice (DatabaseLibraryLive). ponytail: a DbLib naming no schema gets an unqualified table (the
    /// connecting user's default schema, as the reader's unqualified query).
    private func lifecycleSchema(_ dbLib: DbLibDefinition, _ offset: Int) -> String? {
        func global(_ key: String) -> String? { dbLib.defaults.last { $0.count == 2 && $0[0] == key }?[1] }
        let useTableSchema = !["false", "0", "no"].contains(global("usetableschemaname")?.lowercased() ?? "true")
        return [useTableSchema ? dbLib.tables[offset].value("schemaname") : nil, global("schemaname")].compactMap { $0 }.first { !$0.isEmpty }
    }
    /// The plan D2 lifecycle columns the current table's mapping does not bind: its explicit maps (the catalog's validated ones), then
    /// its same-name columns. A live tab's session gives the server's columns the same way (DF-322); not connected, only its explicit
    /// DbLib maps count and a server column the DbLib does not map still shows missing.
    public var missingLifecycleColumns: [String] {
        if let (table, explicit) = lifecycleTarget {
            let implicit = table.columns.map(\.name).filter { name in !explicit.contains { $0.column == name } }
            return CatalogRoles.missingLifecycleColumns(parameters: explicit.map(\.parameter) + implicit)
        }
        guard isLiveDbLib, let dbLib, let offset = homeTableOffset else { return [] }
        return CatalogRoles.missingLifecycleColumns(parameters: Self.validMappings(dbLib, table: dbLib.tables[offset], columns: nil).map(\.parameter))
    }
    private func lifecycleExplicitMappings(_ table: CatalogTable) -> [CatalogDraftMapping] {
        (dbLib != nil ? draftMappings : tableMappings[Self.tableKey(table.schema, table.name)] ?? []).filter { map in table.columns.contains { $0.name == map.column } }
    }
    /// Missing lifecycle columns that cannot be added: the table already has a column of that name (case-insensitive) mapped to another
    /// parameter, so adding it fails as a duplicate. One message each, naming the mapping to change.
    public var lifecycleCollisions: [String] {
        guard let (table, explicit) = lifecycleTarget else { return [] }
        return missingLifecycleColumns.compactMap { name in
            guard let column = table.columns.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
            let parameter = explicit.first { $0.column == column.name }?.parameter ?? column.name
            return "Column \(column.name) already exists and is mapped to \(parameter): change that mapping to use it as \(name)."
        }
    }
    /// The live tab's statement adding the missing columns to the current table; nil on any other tab or when none is missing.
    public var lifecycleColumnsSQL: String? {
        guard isLiveDbLib, sqlServerProvider, let dbLib, let offset = homeTableOffset, let name = dbLib.tables[offset].value("tablename"),
              let missing = liveAddableColumns else { return nil }
        return try? CatalogRoles.sqlServerAddColumns(schema: lifecycleSchema(dbLib, offset), table: name, columns: missing)
    }
    /// The columns the live statement adds: the missing ones minus those the table already has (mapped to another parameter, a collision
    /// left out as in the Local SQLite path); nil when none.
    private var liveAddableColumns: [String]? {
        let target = lifecycleTarget
        let taken = Set((target?.table.columns ?? []).map { $0.name.lowercased() })
        let missing = missingLifecycleColumns.filter { !taken.contains($0.lowercased()) }
        return missing.isEmpty ? nil : missing
    }
    /// Add Lifecycle Columns: a connected tab (Local SQLite or live, Q17) adds every missing column that does not collide with a
    /// differently mapped column at once (clearing undo history) and reports each collision; a live tab without a session, or one whose
    /// login lacks ALTER permission, shows the statement to run.
    public var canAddLifecycleColumns: Bool {
        canEdit ? !recordCommandsBlocked && !missingLifecycleColumns.isEmpty : isLiveDbLib && !isMutating && !closeInProgress && lifecycleColumnsSQL != nil
    }
    public func addLifecycleColumns() async {
        guard canAddLifecycleColumns else { return }
        // Captured before the ALTER: a permission refusal shows what was attempted.
        let statement = lifecycleColumnsSQL.flatMap { sql in liveAddableColumns.map { ($0, sql) } }
        guard canEdit else {
            if let statement { lifecycleStatement = statement; showingLifecycleSQL = true }
            return
        }
        guard let session, let summary, let table else { return }
        let collisions = lifecycleCollisions, taken = Set(table.columns.map { $0.name.lowercased() })
        let edits = missingLifecycleColumns.filter { !taken.contains($0.lowercased()) }.map { CatalogEdit.addColumn(schema: table.schema, table: table.name, name: $0) }
        guard !edits.isEmpty else { operationError = collisions.joined(separator: "\n"); return }
        isMutating = true; defer { isMutating = false }
        do { _ = try await session.apply(edits, base: summary.snapshot, label: "Add lifecycle columns"); operationError = collisions.isEmpty ? nil : collisions.joined(separator: "\n") }
        catch {
            operationError = String(describing: error)
            if case .permission? = error as? SQLServerCatalogError, let statement { lifecycleStatement = statement; showingLifecycleSQL = true }
        }
    }
    /// Sync with Suppliers: the selected records, else the loaded page's records, those with an MPN (`SupplierSync.targets`), open the component page: several records
    /// the several-components page (6b, its run proposes), exactly one the record's page (6a, which has its own Apply), none says so. The saved mapping is re-read
    /// first (Settings > Libraries can change it while this catalog is open): it decides the column the MPNs are read from.
    /// The naming setting is re-read with it: the run converts values under the effective convention (naming plan 3).
    public func beginSupplierSync() async {
        guard canEdit, !recordCommandsBlocked, page != nil else { return }
        let fresh = await settings.supplierFields(for: url), freshNaming = await settings.naming(for: url)
        guard !closed, canEdit, !recordCommandsBlocked, let page else { return }
        supplierFields = fresh
        if freshNaming != naming { naming = freshNaming }
        let keys = SupplierSync.targets(page.rows, selection: selectedKeys).filter { SupplierSync.mpn($0, fresh) != nil }.map(\.record.key)
        if keys.isEmpty { operationError = SupplierSync.noTargets } else { openComponent(keys: keys, enhance: true) }
    }
    /// Re-reads the saved mapping when a draft opens (Settings > Libraries can remove or reset it while this catalog is open) and hands a changed one to it.
    /// ponytail: a Task after the editor opens, so the first frame may show the old mapping; make the entry point async if that is ever seen.
    public func reloadSupplierFields() {
        Task { [weak self] in
            guard let self else { return }
            let freshNaming = await settings.naming(for: url)
            if !closed, freshNaming != naming { naming = freshNaming; draft?.namingConvention = namingConvention; draft?.namingStyle = namingStyle }
            let fresh = await settings.supplierFields(for: url)
            guard !closed, fresh != supplierFields else { return }
            supplierFields = fresh
            draft?.supplierFields = fresh
        }
    }
    /// The mapping step of the current table, opened from the sync sheet (a draft has `CatalogDraft.mappingStep`), with the suggestions refused there
    /// (`SupplierSync.rejected`, saved by Apply) already Don't map, so Save cannot confirm them behind the refusal.
    /// `sample` is a part the supplier found: its parameters become rows (as in the record editor's Enrich panel).
    public func supplierFieldStep(sample: SupplierPart? = nil) -> SupplierFieldStep? {
        var overrides = supplierFields
        for key in supplierSync?.rejected ?? [] where overrides[key] == nil { overrides[key] = "" }
        return table.map { SupplierFieldStep(table: $0, mappings: draftMappings, overrides: overrides, sample: sample, convention: namingConvention, style: namingStyle) }
    }
    /// The mapping step's Confirm; false (nothing changed) while two fields share a column or when the save failed (`supplierFieldError`).
    /// The step's changes are merged into the library's saved mapping first; then `draft` is filled with the step's part, and an open sync sheet
    /// follows the new mapping from the parts it already holds (`SupplierSync.remap`, no new request; a sync that never started starts).
    /// `accepted` limits what the draft is filled with (`CatalogDraft.fill(from:accepted:)`); the mapping is saved either way.
    @discardableResult public func confirmSupplierFields(_ step: SupplierFieldStep, draft: CatalogDraft? = nil, accepted: Set<String>? = nil) async -> Bool {
        guard step.conflicts.isEmpty else { return false }
        let (changes, undecided) = step.changes
        var fields = supplierFields
        for key in undecided where fields[key] == nil { fields[key] = "" }
        for (key, value) in changes { fields[key] = value }
        supplierFieldError = nil
        do {
            // ponytail: a library with no registry entry keeps its mapping in this view model for the session; give it a store if unregistered files need one.
            if let merged = try await settings.mergeSupplierFields(changes, undecided: undecided, for: url) { fields = merged }
        } catch {
            // Nothing is adopted or filled: the step stays open with the error, to retry or cancel.
            supplierFieldError = "The field mapping could not be saved: \(error)"
            return false
        }
        supplierFields = fields
        componentSeries?.supplierFields = fields
        if let draft {
            draft.supplierFields = fields
            if let part = step.part { draft.fill(from: part, accepted: accepted) }
        } else if let sync = supplierSync {
            componentBatch?.overrides = fields
            sync.remap(overrides: fields); sync.start()
        }
        return true
    }
    /// A connected DbLib tab (bound or live) has both histories: Home's commands are the mapping's, Records' the records'.
    private var historyIsMapping: Bool { dbLibEditor != nil && (session == nil || visiblePage == .home) }
    public func undoEdit() async {
        if historyIsMapping { await dbLibHistory(redo: false); return }
        guard canEdit, let session else { return }
        // A notice (a SQL Server re-insert got a new identity value, Q16) goes to the status line, as the other action results.
        do { let result = try await session.undo(); operationError = nil; if let notice = result.notice { actionResult = notice } } catch { operationError = String(describing: error) }
    }
    public func redoEdit() async {
        if historyIsMapping { await dbLibHistory(redo: true); return }
        guard canEdit, let session else { return }
        do { let result = try await session.redo(); operationError = nil; if let notice = result.notice { actionResult = notice } } catch { operationError = String(describing: error) }
    }
    public func grantCatalogFolder(_ folder: URL) async {
        guard !closed, !isIntegrated else { return }
        actionResult = nil
        let canonical = folder.standardizedFileURL.resolvingSymlinksInPath()
        // A DbLib tab may also grant its own folder: a mapping save writes the DbLib too (bound tabs write both).
        let granted = [backingCatalogURL, dbLibEditor != nil ? url : nil].compactMap { $0 }.first { DocumentStore.locator(canonical.path) == DocumentStore.locator($0.deletingLastPathComponent().path) }
        guard let granted else {
            operationError = dbLibEditor == nil ? "Choose the folder containing this catalog.sqlite file." : backingCatalogURL == nil ? "Choose the folder containing this DbLib file." : "Choose the folder containing this DbLib or its catalog.sqlite file."; return
        }
        do {
            guard try canonical.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw CocoaError(.fileReadUnsupportedScheme) }
            if SecurityScopedAccess.platform.start(folder) { scopes.hold(folder, for: owner, writable: true) }
            scopes.share(covering: granted.path, for: owner)
            if granted == backingCatalogURL || backingCatalogURL == nil { catalogFolderGranted = true }
            operationError = nil
        } catch { operationError = String(describing: error) }
    }

}

/// DbLib navigator loads (L4a); the rest of the navigator model is in DbLibNavigator.swift.
extension CatalogViewModel {
    /// A lazy navigator group (R1).
    public enum NavigatorGroup { case catalog, table(CatalogTable) }
    /// The sidebar opening or closing a group: opening loads it, closing cancels its unfinished load and its child
    /// groups' (finished results stay).
    public func navigatorGroup(_ group: NavigatorGroup, open: Bool) {
        navigatorGroupCalls += 1
        switch group {
        case .catalog: if !open { for load in navigatorLoads.values { load.cancel() } }
        case .table(let table): if open { loadRecords(of: table) } else { navigatorLoads["table:" + table.schema + "." + table.name]?.cancel() }
        }
    }
    /// Refilters `smartViewRows` (`page` calls it as it changes).
    private func updateSmartRows() {
        smartViewRows = [.endOfLife: filteredRows(.endOfLife)].compactMapValues { $0 }
        tableRows = visibleRows.map(CatalogTableRow.init)
    }
    /// The page's rows resolved broken for their current references (`page` and `pageResolutions` call it as they change).
    private func updateBrokenLinks() {
        let broken = brokenResolved.isEmpty ? [] : Set((page?.rows ?? []).filter { brokenResolved.contains($0.record.key) && pageResults($0) != nil }.map(\.record.key))
        if broken != brokenLinkRecords { brokenLinkRecords = broken }
    }
    /// Loads the uses (the counts) once (off the main actor); later content changes reload them, a failure waits for the next request.
    public func requestUses() { if useIndex == nil, usesTask == nil { loadUses() } }
    private func loadUses() {
        let previous = usesTask; previous?.cancel()
        guard !closed, let session else { return }
        usesGeneration += 1; navigatorLoadStarts += 1
        let run = usesGeneration
        usesError = nil
        usesTask = Task { [weak self] in
            _ = await previous?.value
            let signpost = Self.signposter.beginInterval("DbLib uses")
            defer { Self.signposter.endInterval("DbLib uses", signpost) }
            let result: Result<([CatalogReferenceUse], CatalogUseIndex), any Error>
            do {
                try Task.checkCancellation()
                let uses = try await session.referenceUses()
                try Task.checkCancellation()
                let index = await Task.detached { CatalogUseIndex(uses) }.value
                result = .success((uses, index))
            } catch { result = .failure(error) }
            guard let self else { return }
            if run == usesGeneration { usesTask = nil }
            guard !closed, run == usesGeneration else { return }
            switch result {
            case .success(let (uses, index)): referenceUses = uses; useIndex = index
            case .failure(let error): if !(error is CancellationError) { usesError = String(describing: error) }
            }
        }
    }
    /// An item was opened in the navigator: loads the uses (counts) if needed, then that item's records, once (200 at most).
    /// A failure shows in `usesError`; asking again retries.
    public func requestUsers(of item: String, kind: CatalogLibraryReference.Kind, file: String) {
        let key = Self.usersKey(item, kind, file)
        guard !closed, let session, useRecords[key] == nil, usersTasks[key] == nil else { return }
        if useIndex == nil, usesTask == nil { loadUses() }
        usersSerial += 1; usersErrors[key] = nil
        let serial = usersSerial, want = (item: item, kind: kind, file: file)
        usersTasks[key] = (serial, Task { [weak self] in
            defer { if self?.usersTasks[key]?.serial == serial { self?.usersTasks[key] = nil } }
            while let self, !closed, !Task.isCancelled, referenceUses == nil, let scan = usesTask { await scan.value }
            guard let self, !closed, let uses = referenceUses else { return }
            let run = usesGeneration, file = want.file.lowercased(), item = want.item.lowercased()
            do {
                var found: [CatalogReferenceUse.Record] = [], ids = Set<CatalogRecordKey>()
                for use in uses where use.kind == want.kind && CatalogUseIndex.fileName(use.path, item: use.item, kind: use.kind).lowercased() == file && use.item.lowercased() == item {
                    try Task.checkCancellation()
                    found += try await session.referenceRecords(kind: use.kind, path: use.path, item: use.item).filter { ids.insert($0.id).inserted }
                }
                guard !closed, run == usesGeneration else { return }
                useRecords[key] = found; usersErrors[key] = nil
            } catch { if !(error is CancellationError), !Task.isCancelled, run == usesGeneration { usersErrors[key] = String(describing: error) } }
        })
    }
    /// A table group's first page (the browser's 200 rows), off the main actor, once per content snapshot.
    /// The table's `CatalogState.tableRevisions` entry: moves when an action probe found another writer's change to it.
    private func tableRevision(_ table: CatalogTable) -> Int? {
        editState.flatMap { state in state.summary.tables.firstIndex(of: table).map { state.tableRevisions[$0] } }
    }
    public func loadRecords(of table: CatalogTable) {
        let id = table.schema + "." + table.name, key = "table:" + id
        if case .success? = tableRecords[id] { return }
        guard !closed, let session else { return }
        let snapshot = summary?.snapshot, revision = tableRevision(table)
        navigatorLoads[key]?.cancel(); navigatorLoadStarts += 1
        navigatorLoads[key] = Task { [weak self] in
            let signpost = Self.signposter.beginInterval("DbLib table records")
            defer { Self.signposter.endInterval("DbLib table records", signpost) }
            let result: Result<CatalogPage, any Error>
            do {
                try Task.checkCancellation()
                result = .success(try await session.page("", schema: table.schema, table: table.name, mode: .unicodeFolded))
            } catch { result = .failure(error) }
            // Only a page of the content shown now: a content change or the table's revision clears `tableRecords` and the open group loads again.
            guard !Task.isCancelled, let self, !closed, session === self.session, summary?.snapshot == snapshot, tableRevision(table) == revision,
                  ((try? result.get().snapshot) ?? snapshot) == snapshot else { return }
            tableRecords[id] = result
        }
    }
}

/// DbLib mapping edits (L6b, 2026-11-08): the edits through the shared `DbLibEditingSession`, one transaction per gesture, saved at once
/// with undo and redo (Q15, 2026-11-14): an unbound or live tab publishes the DbLib file; a tab bound to its open Local SQLite saves the
/// DbLib and the snapshot together (`CatalogSession.saveMapping`, owner decision 2026-11-08): the two never differ. A failed save
/// reverts the gesture, so an editor stays dirty only when that revert fails too (the close prompt then asks).
extension CatalogViewModel {
    public static let dbLibBoundRefusal = "Editing is unavailable: this tab is not connected to the Local SQLite bound in Libraries, and the mapping must change in both together. Close and reopen the DbLib once its Local SQLite opens."
    /// A bound tab's editor holds edits made before the binding (a vanished scene): saving them is not a mapping transaction of this tab.
    public static let dbLibBoundUnsavedRefusal = "Editing is unavailable: this DbLib has unsaved mapping edits from before its Local SQLite was bound. Close the tab and Discard them first."
    public static let dbLibBoundDraftRefusal = "Editing is unavailable while a record draft is open: Apply or Cancel it first, it was built on this mapping."
    /// Why this DbLib tab's mapping is not editable; nil while editable or still opening. A file on disk changed or read-only, or a live
    /// snapshot, refuse when the edit runs (`saveMapping`), with their reason.
    public var dbLibEditRefusal: String? {
        guard isDbLib else { return nil }
        if dbLibBindingConfigured == nil { return Self.dbLibUnknownBindingRefusal }
        guard backingCatalogURL != nil else { return dbLibBindingConfigured == true ? Self.dbLibBoundRefusal : dbLibEditorIssue }
        guard session != nil, !dbLibBindingMoved else { return Self.dbLibBoundRefusal }
        if let dbLibEditorIssue { return dbLibEditorIssue }
        // This tab's own transaction is dirty for a moment: it is not that refusal. ponytail: another window's tab can show it for that moment.
        if dbLibState?.dirty == true, !isMutating { return Self.dbLibBoundUnsavedRefusal }
        return recordCommandsBlocked ? Self.dbLibBoundDraftRefusal : nil
    }
    public static let dbLibUnknownBindingRefusal = "Editing is unavailable: Library settings could not be read to check for a Local SQLite binding."
    /// Re-reads the binding (resolvable or not) and returns the refusal, nil when this tab may edit or save the mapping.
    public func refreshDbLibBinding() async -> String? {
        dbLibBindingConfigured = await settings.localBindingConfigured(url)
        // Settings moved the binding to another file: this tab's snapshot is no longer the one the DbLib must match.
        if let backingCatalogURL, let bound = await settings.localBindingPath(url) {
            dbLibBindingMoved = DocumentStore.locator(bound) != DocumentStore.locator(backingCatalogURL.path)
        } else { dbLibBindingMoved = false }
        return dbLibEditRefusal
    }
    public var canEditDbLib: Bool {
        dbLibEditor != nil && dbLibEditRefusal == nil && !isClosed && !closeInProgress && !isMutating && dbLibState?.closing != true && dbLibState?.saving != true
    }
    /// The fields of a DbLib table a mapping can read: the bound or connected snapshot's columns; nil when none is known (type the name).
    public func dbLibFields(_ table: DbLibDefinition.Section) -> [String]? {
        snapshotTable(table)?.columns.map(\.name)
    }
    /// The known fields of `table` without a mapping (a new mapping's choices); nil when no field list is known.
    public func dbLibFieldChoices(table: DbLibDefinition.Section) -> [String]? {
        guard let dbLib, let fields = dbLibFields(table) else { return nil }
        let mapped = Set(Self.mappingRows(dbLib, table: table).map { $0.field.lowercased() })
        return fields.filter { !mapped.contains($0.lowercased()) }
    }
    /// The fields `row` can read: its own and the free ones, in database order; nil when no field list is known.
    public func dbLibFieldChoices(_ row: DbLibMappingRow) -> [String]? {
        guard let table = dbLib?.tables.first(where: { $0.name == row.tableSection }), let fields = dbLibFields(table), let free = dbLibFieldChoices(table: table) else { return nil }
        return fields.filter { $0 == row.field || free.contains($0) }
    }
    public func openDbLibEditor() async {
        _ = await refreshDbLibBinding()
        guard !isClosed, dbLibBindingConfigured != nil, dbLibEditorIssue == nil else { return }
        // A binding this tab is not connected to must not strand the unsaved edits of a vanished scene: join that editor (never create
        // one) so close can Save-refuse or Discard; every edit stays refused by `dbLibEditRefusal`.
        let connected = backingCatalogURL == nil ? dbLibBindingConfigured == false : session != nil && !dbLibBindingMoved
        do {
            let editor = try await store.dbLibEditor(at: url, for: owner, existingOnly: !connected)
            let updates = await editor.publications()
            guard !isClosed else { return }
            dbLibEditor = editor
            // Other windows share the editor: their edits, undo and saves refresh this tab too.
            dbLibFollow = Task { [weak self] in for await _ in updates { await self?.refreshDbLib() } }
            await refreshDbLib()
        } catch {
            if !isClosed, connected { dbLibEditorIssue = "Mapping edits are unavailable: \(Self.dbLibReason(error))" }
            interruptedSave?.offer(error) { [weak self] in if let self, !isClosed { dbLibEditorIssue = nil; await openDbLibEditor() } }
        }
    }
    /// The store's close commit already removed this tab from the editor's holders.
    public func releaseDbLibEditor() { dbLibFollow?.cancel(); dbLibFollow = nil; dbLibEditor = nil }
    /// Home, the sidebar tables and the summary read `dbLib`: refreshed from the editor in call order.
    public func refreshDbLib() async {
        guard let editor = dbLibEditor else { return }
        let previous = dbLibRefresh
        let task = Task { [weak self] in
            await previous?.value
            // The version and the definition come from one snapshot, parsed on the editor's actor.
            guard let snapshot = try? await editor.stateAndDefinition(), let self, !isClosed else { return }
            dbLibState = snapshot.state
            // A bound tab keeps the definition validated against its snapshot while the editor holds anything unsaved.
            if backingCatalogURL == nil || !snapshot.state.dirty { dbLib = snapshot.definition; refreshNamingDetection() }
        }
        dbLibRefresh = task
        await task.value
    }
    /// One gesture, one transaction on the version Home showed (`base`: when the gesture began, e.g. the rename alert opened);
    /// a refusal shows its reason on Home.
    @discardableResult public func editDbLib(_ edit: DbLibEdit, label: String, base: VersionToken? = nil) async -> Bool {
        await editDbLib([edit], label: label, base: base)
    }
    /// Several edits in order as one transaction: one Undo step and, on a bound tab, one write. True when it was applied and saved.
    @discardableResult public func editDbLib(_ edits: [DbLibEdit], label: String, base: VersionToken? = nil) async -> Bool {
        guard canEditDbLib, let editor = dbLibEditor, let base = base ?? dbLibState?.version else { return false }
        isMutating = true
        defer { isMutating = false }
        if let refusal = await refreshDbLibBinding() { operationError = refusal; return false }
        var done = false
        do {
            _ = try await editor.apply(edits.map(DbLibCommand.init), base: base, label: label)
            try await saveMapping(editor, reverting: { _ = try await editor.undo() })
            operationError = nil; done = true
        } catch { operationError = Self.dbLibReason(error) }
        await refreshDbLib()
        return done
    }
    /// B1906: the Connection sheet's start, the DbLib's own connection fields as the editor holds them (never the password).
    public func dbLibConnectionFields() async throws -> DbLibConnectionFields {
        guard let editor = dbLibEditor else { throw DbLibWriteError.refused("the DbLib is not open for editing") }
        return try await editor.current.document.connectionFields()
    }
    /// The sheet's Test: the editor's DbLib with `fields` applied, probed as Test Connection probes (login and column discovery), nothing
    /// saved. A certificate pin of another endpoint is left out (Save drops it), so a new endpoint asks for trust again.
    public func testDbLibConnection(_ fields: DbLibConnectionFields) async -> (ok: Bool, message: String) {
        guard let editor = dbLibEditor else { return (false, "The DbLib is not open for editing") }
        let current = await editor.current.document, data: Data
        do { data = try current.connectionFields() == fields ? current.originalData : try DbLibCommand.verified(.setConnection(fields), to: current).text.originalData }
        catch { return (false, "\(error)") }
        var options = await settings.registeredLibrary(at: url)?.connectionOptions ?? .init()
        if options.pinnedCertificateSHA256 != nil, (try? DatabaseLibrary.connection(in: data).certificateEndpoint) != options.pinnedCertificateEndpoint {
            options.pinnedCertificateSHA256 = nil; options.pinnedCertificateEndpoint = nil
        }
        do { return (true, Self.reachable(try await probeLiveData(data, options))) }
        catch is CancellationError { return (false, "Cancelled") }
        catch { return (false, ((error as? DatabaseConnectionError)?.status ?? .failed(errorClass: "DbLib", message: "\(error)")).text) }
    }
    /// The sheet's Save: one DbLib transaction (an Undo step) saved at once, as a mapping edit. Libraries forgets its session and status
    /// and drops a certificate pin of another endpoint (`LibrarySettingsModel.connectionEdited`); a tab reading the server reconnects
    /// through the shell's close/reopen (a bound tab does not use the connection). Nil when saved, else why not.
    public func saveDbLibConnection(_ fields: DbLibConnectionFields) async -> String? {
        guard canEditDbLib else { return dbLibEditRefusal ?? "Editing is unavailable right now; try again" }
        guard await editDbLib(.setConnection(fields), label: "Edit Connection"), let editor = dbLibEditor else { return operationError ?? "The connection was not saved" }
        let endpoint = try? DatabaseLibrary.connection(in: await editor.current.document.originalData).certificateEndpoint
        if let entry = await settings.registeredLibrary(at: url) { await settings.connectionEdited(entry, endpoint: endpoint) }
        dbLibConnectionCheck = nil
        if backingCatalogURL == nil { dbLibConnectionEdited = true; _ = reconnect?() }
        return nil
    }
    /// The edits that copy the explicit mappings of `from` to `to`, in file order, and what was left out and why.
    /// Skipped: the target already maps the column or parameter (case-insensitive, rows added earlier in the plan too), the known `fields`
    /// lack the column, a bracketed parameter is not a known reserved one, or the mapping is incomplete. The key is copied as a plain
    /// mapping (the target keeps its own key); VisibleOnAdd follows when the source has it on.
    public static func dbLibCopyPlan(_ definition: DbLibDefinition, from: DbLibDefinition.Section, to: DbLibDefinition.Section, fields: [String]?)
        -> (edits: [DbLibEdit], copied: Int, skipped: [(parameter: String, reason: String)]) {
        // Used names: every entry of the target's mappings, as the writer's refuseUsed reads them (a map may repeat a key).
        let targetName = to.value("tablename")
        let used = definition.mappings.filter { $0.value("tablenameonly") == targetName }
        func entries(_ key: String) -> Set<String> { Set(used.flatMap { $0.options.filter { $0.count == 2 && $0[0] == key }.map { $0[1].lowercased() } }) }
        var columns = entries("fieldnameonly"), parameters = entries("parametername")
        let tableRefused = !DbLibText.isWritableTableName(targetName ?? "")
        var number = definition.mappings.compactMap { Int($0.name.dropFirst("fieldmap".count)) }.max() ?? 0
        let known = fields.map { Set($0.map { $0.lowercased() }) }
        var edits: [DbLibEdit] = [], copied = 0, skipped: [(parameter: String, reason: String)] = []
        for row in mappingRows(definition, table: from) {
            let column = row.field.lowercased(), parameter = row.parameter.lowercased()
            if tableRefused { skipped.append((row.parameter, "the target table name cannot be written")); continue }
            if row.field == "?" || row.parameter == "?" { skipped.append((row.parameter, "incomplete mapping")); continue }
            if columns.contains(column) || parameters.contains(parameter) { skipped.append((row.parameter, "already mapped")); continue }
            if let known, !known.contains(column) { skipped.append((row.parameter, "no such field")); continue }
            if row.parameter.hasPrefix("["), !DbLibText.isKnownReserved(row.parameter) { skipped.append((row.parameter, "unknown reserved name")); continue }
            if !DbLibText.isWritableName(row.field) || (!DbLibText.isKnownReserved(row.parameter) && !DbLibText.isWritableName(row.parameter)) {
                skipped.append((row.parameter, "name not writable")); continue
            }
            columns.insert(column); parameters.insert(parameter); number += 1; copied += 1
            edits.append(.addFieldMap(table: to.name, column: row.field, parameter: row.parameter))
            if row.visibleOnAdd?.lowercased() == "true" { edits.append(.setVisibleOnAdd(mapping: "fieldmap\(number)", true)) }
        }
        return (edits, copied, skipped)
    }
    /// This version goes to the DbLib now (and to the snapshot on a bound tab), or the editor returns to the version on disk.
    private func saveMapping(_ editor: DbLibEditingSession, reverting: () async throws -> Void) async throws {
        do {
            if let session, !isLiveDbLib { try await session.saveMapping(editor) } else { try await editor.save() }
        }
        catch let conflict as MappingConflict {
            // The DbLib already holds this version: the editor stays on it.
            throw CommandError.refused(reason: conflict.description)
        } catch {
            try? await reverting()
            interruptedSave?.offer(error)
            throw CommandError.refused(reason: "The mapping was not changed: \(Self.dbLibReason(error)). If access is denied, use Folder Access > Grant Save Folder, then try again.")
        }
    }
    fileprivate func dbLibHistory(redo: Bool) async {
        guard canEditDbLib, let editor = dbLibEditor, (redo ? dbLibState?.redoCount : dbLibState?.undoCount) ?? 0 > 0 else { return }
        isMutating = true
        defer { isMutating = false }
        if let refusal = await refreshDbLibBinding() { operationError = refusal; return }
        do {
            _ = try await redo ? editor.redo() : editor.undo()
            try await saveMapping(editor, reverting: { _ = try await redo ? editor.undo() : editor.redo() })
            operationError = nil
        } catch { operationError = Self.dbLibReason(error) }
        await refreshDbLib()
    }
    /// The close prompt's Save of an editor a failed revert left dirty.
    public static func dbLibSaveFailure(_ error: Error) -> String {
        // The session's export/copy advice does not apply: a DbLib tab has no Save a Copy.
        let reason = dbLibReason(error).replacingOccurrences(of: "; export a new copy to retain this work", with: "").replacingOccurrences(of: "; save a copy or reopen", with: "")
        return "Save failed: \(reason). The mapping edits are kept. If access is denied, use Library > Grant DbLib Folder…, then Save again."
    }
    public static func dbLibReason(_ error: Error) -> String {
        if case .staleVersion? = error as? CommandError { return "The DbLib changed in another window; try again" }
        return readableError(String(describing: error))
    }
}

/// The component page (component detail plan 6a, Q2): open on a record, Back, Up/Down; `ComponentDetail` holds the page.
extension CatalogViewModel {
    /// Opens the page on a record of the current table (a double-click, Return, Edit): `browserPage` becomes `.component`, the record is read
    /// (one statement); its suppliers are asked by Enhance. The loaded page's row seeds the page and gives the duplicate-key count.
    public func openComponent(_ key: CatalogRecordKey) { openComponent(keys: [key]) }
    /// Several keys are 6b, the several-components page (at most `SupplierSync.maxRecords`, in the order given): its run proposes the supplier values and
    /// its order is the table's saved one (`componentSupplierOrder`). One key is 6a. The suppliers are asked only with `enhance` (Sync with Suppliers, an
    /// explicit ask; owner 2026-11-15: opening asks nothing, the page's Enhance does). `batch` false (Edit, t21 E): several keys open 6a in multi mode
    /// (`ComponentDetail.isMulti`, same cap), unless `enhance` asks for the review run.
    public func openComponent(keys: [CatalogRecordKey], enhance: Bool = false, batch: Bool = true) {
        guard !closed, let session, let key = keys.first else { return }
        endComponent(); symbolPreview.cancel(); footprintPreview.cancel(); returnedKey = nil
        let seeded = page?.rows ?? []
        func counts(_ rows: [CatalogInspection]) -> [CatalogRecordKey: Int] { Dictionary(rows.map { ($0.record.key, $0.duplicateKeyCount) }) { first, _ in first } }
        if keys.count > 1, !isIntegrated, batch || enhance {  // an IntLib has no supplier sync: the first record opens 6a
            let keys = Array(keys.prefix(SupplierSync.maxRecords)), wanted = Set(keys), rows = seeded.filter { wanted.contains($0.record.key) }
            let batch = ComponentBatch(keys: keys, rows: rows, session: session, resolver: resolver, overrides: supplierFields, convention: namingConvention, style: namingStyle,
                                       duplicateKeyCounts: counts(rows), store: supplierCredentials, makeClient: supplierClientFactory, suggest: Self.supplierSuggester, check: Self.supplierValueChecker,
                                       orderKey: table.map { PartCategoryID(source: url, schema: $0.schema, table: $0.name).settingsKey("componentSupplierOrder") }, preferences: preferences, owner: self)
            componentBatch = batch; browserPage = .component
            batch.start(enhance: enhance)
            return
        }
        let keys = isIntegrated ? [key] : Array(keys.prefix(SupplierSync.maxRecords))
        let rows = keys.compactMap { key in seeded.first { $0.record.key == key } }
        let detail = ComponentDetail(keys: keys, rows: rows, session: session, resolver: resolver, overrides: supplierFields, convention: namingConvention, style: namingStyle,
                                     duplicateKeyCounts: counts(rows), store: supplierCredentials, makeClient: supplierClientFactory, suggest: Self.supplierSuggester, check: Self.supplierValueChecker, owner: self)
        component = detail; browserPage = .component
        detail.start(enhance: enhance)
    }
    /// Show in Library (`BoardViewModel.showInLibrary`): Records on `table` (its name or `schema.name`), the row whose key column is
    /// `key` selected and its component page open, as Edit opens it (an IntLib's read-only page). Returns why not, in one line.
    public func reveal(_ key: String, table: String) async -> String? {
        guard let session, let summary else { return error ?? dbLibIssue ?? "\(name) is not connected." }
        guard let index = summary.tables.firstIndex(where: { $0.name.caseInsensitiveCompare(table) == .orderedSame || ($0.schema + "." + $0.name).caseInsensitiveCompare(table) == .orderedSame })
        else { return "\(name) has no table \(table)." }
        do {
            let keys = try await session.keyedRecords(key, table: summary.tables[index].name)
            guard let found = keys.first, !closed else { return "\(key) is not in \(name) table \(table)." }
            browserPage = .records; tableIndex = index; selection = found
            openComponent(found)
            return nil
        } catch { return "\(name): \(Self.dbLibReason(error))" }
    }
    /// Edit / Return / double-click: `keys` (else the selection) in table order, several in 6a's multi mode; nothing selected opens nothing.
    public func openComponents(_ keys: Set<CatalogRecordKey>? = nil) {
        let wanted = keys ?? selectedKeys
        let ordered = visibleRows.map(\.record.key).filter(wanted.contains)
        if !ordered.isEmpty { openComponent(keys: ordered, batch: false) }
    }
    /// Back from the user: the typed but unsent text is committed first (U4), then `closeComponent`.
    public func back() async {
        if let component, !(await component.flushPending()) { return }
        closeComponent()
    }
    /// Back (toolbar, Cmd-[, Escape): Records with the shown record selected (when it is on the loaded page); the fetch stops.
    public func closeComponent() {
        // Multi mode returns its records selected, as 6b does.
        let key = component?.keys.first, batch = componentBatch?.keys ?? component.flatMap { $0.isMulti ? $0.keys : nil }
        returnedKey = key ?? batch?.first
        if browserPage == .component { browserPage = .records } else { endComponent() }
        if let batch {
            let loaded = Set(page?.rows.map(\.record.key) ?? [])
            selectedKeys = Set(batch.filter { loaded.contains($0) })
        } else if let key, page?.rows.contains(where: { $0.record.key == key }) == true { selection = key }
    }
    func endComponent() {
        componentBatch?.close(); componentBatch = nil
        componentSeries?.picker?.cancel(); componentSeries?.cancel(); componentSeries = nil
        guard let component else { return }
        component.close(); self.component = nil
        symbolPreview.cancel(); footprintPreview.cancel()
    }
    /// Apply's mapping save (`ComponentSuppliers.apply`): merged into the library's saved mapping; returns the mapping now in force.
    func saveSupplierMapping(_ changes: [String: String?]) async throws -> [String: String] {
        var fields = supplierFields
        for (key, value) in changes { fields[key] = value }
        // ponytail: a library with no registry entry keeps its mapping in this view model for the session, as `confirmSupplierFields`.
        if let merged = try await settings.mergeSupplierFields(changes, for: url) { fields = merged }
        supplierFields = fields
        return fields
    }
    /// The rail's Pins and pads previews (the editor's viewers): the record's symbol and `slot`'s footprint; nil clears them. An open draft's form wins (a modal).
    public func previewComponent(_ slot: ComponentDetail.Slot?) {
        guard !closed, let component = draftDetail ?? component, let resolver else { return }
        guard let slot else { symbolPreview.cancel(); footprintPreview.cancel(); return }
        show(component.slots.first { $0.kind == .symbol }?.entry, in: symbolPreview, resolver: resolver)
        show(slot.kind == .footprint ? slot.entry : nil, in: footprintPreview, resolver: resolver)
    }
}

/// The series review page (add-component plan S3, S4): `ComponentSeries` over the current table, opened from Add Component or the component page.
extension CatalogViewModel {
    /// The part the component page's Add Series starts from: the found part (DigiKey preferred) of the open record; nil before Enhance found one.
    public var seriesSeed: SupplierPart? { component.flatMap { $0.parts.first { $0.provider == .digikey } ?? $0.parts.first } }
    /// Ends any draft and component page, then shows the series page and starts its fetch.
    public func openSeries(_ seed: ComponentSeries.Seed) {
        guard !closed, !isMutating, let session, let table, let snapshot = summary?.snapshot else {
            operationError = "A series needs an open table and no save in progress."; return
        }
        endComponent(); symbolPreview.cancel(); footprintPreview.cancel()
        draft = nil
        let series = ComponentSeries(seed: seed, session: session, table: table, mappings: draftMappings, base: snapshot, supplierFields: supplierFields,
                                     namingConvention: namingConvention, namingStyle: namingStyle, generatesKey: session.generatesKey(schema: table.schema, table: table.name),
                                     store: supplierCredentials, makeClient: supplierClientFactory, isSaving: { [weak self] in self?.isMutating ?? false }, templateSuggester: Self.templateSuggester)
        componentSeries = series; browserPage = .component
        series.start()
    }
    /// S4 Symbol / Footprint rows: the picker over the first ticked row's record inspected; a pick sets the series' shared item and the check line, then closes.
    public func openSeriesPicker(_ kind: CatalogLibraryReference.Kind) async {
        guard !closed, let series = componentSeries, let session, let model = series.model(kind) else { return }
        let catalog = await session.definition()
        guard componentSeries === series else { return }
        series.picker?.cancel()
        let picker = ComponentPicker(kind: kind, slot: model.slot, session: session, resolver: { [weak self] in self?.resolver },
                                     rows: { [weak series] in series?.sampleInspection(catalog).map { [$0] } ?? [] }, commit: { [weak self, weak series] candidate in
            guard let series, let picker = series.picker else { return false }
            let item = ComponentSeries.Item(path: candidate.path, item: candidate.item)
            if kind == .symbol { series.symbol = item } else { series.footprint = item }
            series.pickChecks[kind] = picker.results[candidate.id]?.line
            self?.closeSeriesPicker(); return true
        })
        series.picker = picker
        picker.start()
    }
    public func closeSeriesPicker() { componentSeries?.picker?.cancel(); componentSeries?.picker = nil }
    /// Create n records: on success the page reloads (so the new rows are loaded) and 6b opens on them, read only.
    public func createSeries() async {
        guard let series = componentSeries else { return }
        let created = await series.create()
        guard !created.isEmpty, componentSeries === series else { return }
        onAdded?(created)
        search(debounce: false); await searchTask?.value
        // ponytail: a search text or sort that hides the new rows leaves 6b without their loaded rows; the page reads them itself.
        openComponent(keys: created)
    }
}
