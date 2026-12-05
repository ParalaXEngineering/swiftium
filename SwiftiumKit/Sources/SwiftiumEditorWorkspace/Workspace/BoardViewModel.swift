import CoreGraphics
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import Foundation
import Observation
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import Synchronization
import SwiftiumEditor
import SwiftiumEditorSchematic

@MainActor @Observable
public final class BoardViewModel {
    /// The quit the model's window belongs to (`prepareQuit` sets it): no window takes document actions or starts a close.
    public var quitState = QuitState.shared
    /// Brings the model's window to the front (Mac: `CatalogWindows.focus`, installed at launch); nothing without a window.
    public static var focusWindow: @MainActor (BoardViewModel) -> Void = { _ in }
    /// Whether Option is held (Mac: `NSEvent.modifierFlags`, installed at launch) for a sheet's Option-click probe.
    public static var optionHeld: @MainActor () -> Bool = { false }
    /// Draws a Net Probe tile of `scene` (tile, width, height, palette, paper), off the main actor: the app's `NetProbeRenderer`,
    /// installed at launch (`BoardViewModel.installProbeTiles()`); without one tiles have no image.
    public typealias TileRenderer = @Sendable (PCBScene, NetProbe.Tile, Int, Int, PCBPalette, SceneColor) -> CGImage?
    public static var tileRenderer: TileRenderer?
    /// The project the next New Schematic Sheet joins instead of the foreground one: set by a Schematics group's Add Schematic,
    /// cleared by New Schematic Sheet and once a sheet is created.
    public var sheetTarget: URL?
    public var recoveryCandidates: [RecoveryCandidate] = []
    public let recoveryOwner = DocumentStore.Owner.make()
    public var recoveredProjectParameters: URL?
    public var variantParameters: VariantParameterRequest?
    public var variantHistory: [URL: VariantHistory] = [:]
    public var projectProperties: ProjectParametersDraft?
    /// One parameter draft per project, shared by the summary and the Properties modal.
    @ObservationIgnored private var parameterDrafts: [URL: ProjectParametersDraft] = [:]
    public var projectParameterEditors: [URL: ProjectParameterEditingSession] = [:]
    public var closePrompt: CatalogClosePrompt?
    public private(set) var preparingClose = false
    private var closingAll = false
    private var closingProject = false
    public var acceptsDocumentActions: Bool {
        #if os(macOS)
        !closingAll && !closingProject && !quitState.active
        #else
        !closingAll && !closingProject
        #endif
    }
    public func revealCatalog(_ catalog: CatalogViewModel) {
        if let tab = catalogs.first(where: { $0.value === catalog })?.key { selectedTab = tab }
        #if os(macOS)
        Self.focusWindow(self)
        #endif
    }
    public func askCatalogClose(_ catalog: CatalogViewModel) async -> CatalogCloseCoordinator.Decision {
        revealCatalog(catalog)
        closePrompt?.finish(.cancel)
        // Only a DbLib mapping a failed gesture save left unsaved is asked: catalog records commit at once.
        return await withCheckedContinuation { closePrompt = CatalogClosePrompt(name: catalog.name, detail: "Save the unsaved mapping change before closing?", continuation: $0) }
    }
    public func revealLibrary(_ editor: LibraryViewer) {
        selectedTab = editor.tab
        #if os(macOS)
        Self.focusWindow(self)
        #endif
    }
    public func askLibraryClose(_ editor: LibraryViewer) async -> CatalogCloseCoordinator.Decision {
        revealLibrary(editor); closePrompt?.finish(.cancel)
        return await withCheckedContinuation { closePrompt = CatalogClosePrompt(name:editor.name,continuation:$0) }
    }
    /// `sheets`: closing projects (nil: the window's when it closes, else none); their sheets are asked with the rest (editor-ux I2).
    /// `closingProject`: the project these sheets belong to closes next (its editors are released, so their reservations stay).
    public func prepareCatalogClose(_ browsers: [CatalogViewModel]? = nil, libraries: [LibraryViewer]? = nil, sheets: [ProjectSession]? = nil, closingProject: URL? = nil) async -> Bool {
        #if os(macOS)
        guard !quitState.active else { return false }
        #endif
        guard !preparingClose else { return false }
        guard !isLoading else { error = "Wait for the current file or project update to finish, then close."; return false }
        preparingClose = true
        defer { preparingClose = false }
        let sheets = sheets ?? (browsers == nil ? projects.map(\.session) : [])
        guard await settleSheets(sheets) else { return false }
        // A window close's fallible snapshot comes before the decisions, which release its projects as owners (B39).
        if browsers == nil {
            do { try await store.snapshotUnsavedWork() } catch { self.error = "Cannot snapshot unsaved work: \(error)"; return false }
        }
        if browsers == nil { closingAll = true; await releasePartPickers() }
        // A window or project close: its Outputs tabs stop editing and land queued edits before the decisions (Q8-ui), and the
        // decisions' reservations last until the editors are released.
        let releasing = browsers == nil || closingProject != nil
        if releasing { await freezeOutputs(closingProject) }
        // Boards with unsaved constraint edits that only the closing projects keep are asked with the project editors, counted
        // inside the close's reservation (B39).
        let editors = await store.projectEditorsClosing(owners: [recoveryOwner], urls: Set(sheets.map(\.url)))
        let boards = { [weak self] () async -> [any ProjectClosingEditor] in
            let boards = await Self.closingBoards(sheets)
            await self?.boardsCounted?()
            return boards
        }
        let result = await CatalogCloseCoordinator.prepare(browsers ?? Array(catalogs.values),libraries:libraries ?? (browsers == nil ? Array(libraryViewers.values) : []),sheets:sheets,projects:editors,boards:boards,projectOwners:[recoveryOwner],keepProjectReservations:releasing,askProject:{ [weak self] url in await self?.askEditorClose(url) ?? .cancel },reveal:revealCatalog,
            revealLibrary:revealLibrary,askLibrary:askLibraryClose,askSheet:askSheetClose,sheetError:showSheetError,failed:{ [interruptedSave] in interruptedSave.offer($0) },ask:askCatalogClose)
        if !result { closingAll = false; if releasing { await freezeOutputs(closingProject, false) } }
        return result
    }
    public var isLoading = false
    /// What the shell's bottom strip says about the shown document being loaded, nil when nothing is. Read in the strip's own
    /// body, so a load invalidates the strip and not the shell. A catalog opening on another tab shows too, as its sidebar row has no progress of its own.
    public var loadingStatus: String? {
        shownDocumentLoadingStatus ?? (catalogs.values.contains { $0.isLoading && $0.summary == nil } ? "Opening catalog…" : nil)
    }
    private var shownDocumentLoadingStatus: String? {
        guard let tab = selectedTab else { return isLoading && activeProject == nil ? "Opening project…" : nil }
        if let v = viewers[tab] { return v.isLoading ? (v.scene == nil ? "Loading sheet…" : "Applying variant…") : nil }
        if let v = pcbViewers[tab] { return v.isLoading && v.board == nil && !v.showing3D ? "Loading board…" : nil }
        if let v = libraryViewers[tab] { return v.showsLoading ? "Loading library geometry…" : nil }
        return nil
    }
    public var error: String?
    /// A finished command's success line (Compile Integrated Library, Extract Sources) and its warnings: shown green with a
    /// checkmark, the warnings in the warning tone; `error` stays the failure channel.
    public var notice: (text: String, warnings: [String])?
    public var schematicOutput: SchematicOutputRequest?
    public var fabricationOutput: FabricationOutputRequest?
    /// The ECO popup (Design > Update PCB Document, Import Changes From).
    public var eco: EcoRequest?
    public var viewExport: ViewExportRequest?
    /// Open projects, in opening order; each is a root of the navigator tree. Changed only by the model's commands (open, close,
    /// grant, membership change): the sidebar derives its rows from it (`navigatorRows`).
    public internal(set) var projects: [OpenProject] = []
    public var variantViewStates: [URL: VariantViewState] = [:]
    /// Cross-select, view state only, by project URL (outside `projects`: a click must not invalidate the shell): the component
    /// selected on one side (sheet or PCB), mirrored on the other side's tabs.
    public var crossSelections: [URL: CrossSelection] = [:]
    /// The app-wide security-scope leases (`SecurityScopes.shared`, like the document store): each open project or free
    /// document of every window leases the grants covering its files, and a grant stops only when no owner leases it. This
    /// window's owners release theirs after closing in the `DocumentStore`, when they close or the window goes away.
    public let projectScopes: SecurityScopes
    /// DF-134: this window's opens and saves refused by an interrupted save, asked in one sheet.
    @ObservationIgnored public let interruptedSave: InterruptedSavePrompt
    @ObservationIgnored public let librarySettings: LibrarySettingsModel
    /// Open document tabs in strip order (also the order of the catalog and template rows); nil selection shows the project
    /// summary. Changed only by the model's commands (`open`, `closeTab`, `removeTab`).
    public internal(set) var tabs: [DocumentTab] = []
    public var selectedTab: DocumentTab? {
        didSet {
            let span = Perf.begin("tab.select"); defer { span.end() }
            if selectedTab != nil { selectedProject = nil }
            if selectedTab != oldValue, let picker = partPicker { cancelPartPicker(picker) }
            if let selectedTab, selectedTab != oldValue { retainRenderers(showing: selectedTab) }
        }
    }

    /// Every navigator row is a native List selection: a project, a document tab, or a child row inside a document.
    public enum NavigatorSelection: Hashable, Sendable {
        case project(URL), document(DocumentTab)
        case libraryItem(DocumentTab, EditableLibraryItemID), libraryPart(DocumentTab, EditableLibraryItemID, Int)
        case catalogTable(DocumentTab, Int), smartView(DocumentTab, CatalogSmartView)
        /// A DbLib record row (`key` is the text `reveal` searches) and a linked library's item (library id, entry index).
        case catalogRecord(DocumentTab, CatalogRecordKey, key: String)
        case templatePage(DocumentTab, ProjectTemplateViewModel.Page)
        /// The document the row belongs to (a project row: none).
        public var tab: DocumentTab? {
            switch self {
            case .project: nil
            case .document(let tab), .libraryItem(let tab, _), .libraryPart(let tab, _, _), .catalogTable(let tab, _), .smartView(let tab, _),
                 .catalogRecord(let tab, _, _), .templatePage(let tab, _): tab
            }
        }
    }
    private var selectedProject: URL?
    public var activeProject: OpenProject? {
        let url = selectedTab?.project ?? selectedProject
        return projects.first { $0.url == url } ?? projects.last
    }
    public var projectToClose: URL? {
        let url = selectedTab?.project ?? selectedProject ?? activeProject?.url
        return projects.first { $0.url == url && !$0.isDocument }?.url
    }
    /// Bumped after every set, so the List re-reads the getter even when a click was rejected or changed nothing (else its own
    /// highlight stays on the clicked row).
    private var navigatorTicks = 0
    /// The row of what is shown, so state changed elsewhere (tab strip, Edit Original, a table picked in the browser) stays right.
    public var navigatorSelection: NavigatorSelection? {
        get {
            _ = navigatorTicks
            guard let tab = selectedTab else { return activeProject.map { .project($0.url) } }
            if let library = libraryViewers[tab], let item = library.selectedItem {
                return library.isSchematic && library.partCount > 1 ? .libraryPart(tab, item, library.part) : .libraryItem(tab, item)
            }
            // A record preview is not its table: the table row must stay clickable to go back (a click on the selected row sets nothing).
            if let catalog = catalogs[tab], catalog.visiblePage == .records, catalog.summary != nil, !catalog.showingPreview {
                return catalog.smartView.map { .smartView(tab, $0) } ?? catalog.tableIndex.map { .catalogTable(tab, $0) } ?? .document(tab)
            }
            if let template = templates[tab] { return .templatePage(tab, template.page) }
            return .document(tab)
        }
        set {
            defer { navigatorTicks += 1 }
            switch newValue {
            case .project(let url):
                guard projects.contains(where: { $0.url == url && !$0.isDocument }) else { return }
                selectedTab = nil; selectedProject = url
            case .document(let tab):
                let shown = selectedTab == tab
                open(tab)
                // The parent row again: the only way a click on it changes anything is back to the Home page.
                if shown, let catalog = catalogs[tab], catalog.browserPages.contains(.home) { catalog.browserPage = .home }
                if shown { templates[tab]?.page = .home }
            case .libraryItem(let tab, let item): show(item, of: tab); libraryViewers[tab]?.controls.keyboardRequest += 1
            case .libraryPart(let tab, let item, let part): show(item, part: part, of: tab); libraryViewers[tab]?.controls.keyboardRequest += 1
            case .catalogTable(let tab, let index):
                open(tab)
                if let catalog = catalogs[tab] { catalog.browserPage = .records; catalog.showingPreview = false; catalog.smartView = nil; catalog.tableIndex = index }
            case .smartView(let tab, let view): open(tab); catalogs[tab]?.showSmartView(view)
            case .catalogRecord(let tab, let record, let key): open(tab); catalogs[tab]?.reveal(record, key: key)
            case .templatePage(let tab, let page): open(tab); templates[tab]?.page = page
            case nil: break
            }
        }
    }
    public func parameterDraft(_ project: URL) -> ProjectParametersDraft {
        if let draft = parameterDrafts[project] { return draft }
        let draft = ProjectParametersDraft(project: project, model: self)
        parameterDrafts[project] = draft
        return draft
    }
    public func showProjectProperties(_ project: URL) {
        projectProperties = parameterDraft(project)
    }

    /// Schematic viewers of open tabs; closing a tab cancels and drops its viewer.
    public private(set) var viewers: [DocumentTab: SheetViewer] = [:]
    /// PCB viewers of open tabs, likewise.
    public private(set) var pcbViewers: [DocumentTab: PcbViewer] = [:]
    /// SchLib and PcbLib viewers of open tabs, likewise.
    @ObservationIgnored private var pickedLibraryURLs: [String:URL] = [:]
    public private(set) var libraryViewers: [DocumentTab: LibraryViewer] = [:]
    /// Catalog browser state stays separate from board/project coordination.
    public private(set) var catalogs: [DocumentTab: CatalogViewModel] = [:]
    /// Open project templates (`.PrjTpl` folders, start-page D7), one per tab.
    public private(set) var templates: [DocumentTab: ProjectTemplateViewModel] = [:]
    // App-state tests can hold a completed close before it updates the tab slot.
    /// Board path -> is a compound file, read once (menus rebuild on every body pass); see `ecoBoards`.
    @ObservationIgnored var compoundBoards: [String: Bool] = [:]
    @ObservationIgnored public var catalogCloseCheckpoint: (@Sendable () async -> Void)?
    /// Tests: runs once a window, project or lone-document close has counted the boards it asks.
    @ObservationIgnored public var boardsCounted: (() async -> Void)?
    /// Constraint editors of open binary PcbDocs (owner decision 2026-10-27): one per board for its PCB, Layer Stack and
    /// Constraint Manager tabs, keyed by `DocumentTab.boardKey`.
    public private(set) var pcbConstraints: [DocumentTab: PcbConstraintsModel] = [:]
    public func pcbConstraints(for tab: DocumentTab) -> PcbConstraintsModel? { tab.boardKey.flatMap { pcbConstraints[$0] } }
    /// Layer stacks of open Layer Stack tabs: nil while loading, else the board editor's current stack or its load error.
    public var stackups: [DocumentTab: Result<StackupContent, Error>?] {
        Dictionary(tabs.filter { $0.kind == .stackup }.compactMap { tab in pcbConstraints(for: tab).map { (tab, $0.stackup) } }) { a, _ in a }
    }
    /// Each board's selected impedance profile (Layer Stack Impedances), by document path; a GUID, so a reload keeps it.
    public var stackupProfiles: [String: ImpedanceFacts.Pick] = [:]

    /// The tab's selected profile in its loaded stack: the chosen one, else the first.
    public func stackupProfileIndex(_ tab: DocumentTab) -> Int? {
        guard case .success(let content)?? = stackups[tab], !content.stack.impedanceProfiles.isEmpty else { return nil }
        return stackupProfiles[tab.path]?.index(in: content.stack.impedanceProfiles) ?? 0
    }

    public func selectStackupProfile(_ index: Int?, in tab: DocumentTab) {
        guard case .success(let content)?? = stackups[tab], let index, content.stack.impedanceProfiles.indices.contains(index) else { return }
        stackupProfiles[tab.path] = ImpedanceFacts.Pick(content.stack.impedanceProfiles, at: index)
    }
    /// Constraint views of open Constraint Manager tabs, likewise.
    public var rules: [DocumentTab: Result<ConstraintsContent, Error>?] {
        Dictionary(tabs.filter { $0.kind == .rules }.compactMap { tab in pcbConstraints(for: tab).map { (tab, $0.constraints) } }) { a, _ in a }
    }
    /// BOM lines of open BOM tabs, likewise; joined again with every compiled project published.
    public private(set) var boms: [DocumentTab: Result<BomTable, Error>?] = [:]
    /// Outputs tabs of open Output Jobs (Q8-ui): each its shared OutJob editor, plan, run and status.
    public private(set) var outputs: [DocumentTab: OutputsModel] = [:]
    public private(set) var outputInspections: [DocumentTab: Result<OutputJob, Error>?] = [:]
    /// The Outputs status cache of an OutJob path (tests keep it beside their fixtures).
    @ObservationIgnored public var outputCacheURL: (String) -> URL = { OutputJobStatus.cacheURL(for: URL(filePath: $0)) }

    @ObservationIgnored public let store: DocumentStore
    public init(scopes: SecurityScopes = .shared, librarySettings: LibrarySettingsModel = .shared, store: DocumentStore = .shared) {
        self.store = store
        projectScopes = scopes
        interruptedSave = InterruptedSavePrompt(scopes: scopes)
        self.librarySettings = librarySettings
        // Memory pressure (posted by the app from the platform's warning): drop what nothing visible needs.
        background.replace("memory pressure", with: Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: MemoryPressure.notification).map({ _ in () }) {
                await self?.relieveMemoryPressure()
            }
        })
    }

    /// The window closed: its projects leave the document store, then release their scope leases.
    isolated deinit {
        pcbNavigationTask?.cancel()
        closePrompt?.finish(.cancel)
        for template in templates.values { template.close() }
        let sessions = projects.map(\.session), scopes = projectScopes, catalogs = Array(catalogs.values),libraries = Array(libraryViewers.values), picker = partPicker
        let store = store, recoveryOwner = recoveryOwner, parameterEditors = Array(projectParameterEditors.values)
        Task { try? await store.snapshotUnsavedWork(); withExtendedLifetime(parameterEditors) {}; await picker?.close(); for catalog in catalogs { _ = await catalog.close() }; for library in libraries { library.cancel() }; for session in sessions { await session.close(); scopes.release(session.owner) }; await store.releaseProjectEditors(for: recoveryOwner); scopes.release(recoveryOwner) }
    }

    /// Closes every project of the window as its deinit does, now (tests).
    @discardableResult public func closeAll(prepared: Bool = false) async -> Bool {
        guard !preparingClose, !closingProject, prepared || !closingAll else { return false }
        closingAll = true
        defer { closingAll = false }
        await releasePartPickers()
        // A prepared close snapshotted unsaved work before its decisions (`prepareCatalogClose`, quit).
        if !prepared { guard await prepareCatalogClose() else { return false } }
        for catalog in catalogs.values { guard await catalog.close() else { await stopClosing(); return false } }
        catalogs = [:]; for template in templates.values { template.close() }; templates = [:]; projectCreation = nil; templateChooser = nil
        selectedTab = nil; selectedProject = nil; projectProperties = nil; tabs = []; viewers = [:]; pcbViewers = [:]; libraryViewers = [:]
        for job in outputs.values { job.cancel() }
        outputs = [:]
        for board in pcbConstraints.values { board.cancel() }
        pcbConstraints = [:]
        let sessions = projects.map(\.session)
        for project in projects { for key in ["project editor ", "navigator nets "] { background.replace(key + project.url.path, with: nil) } }
        projects = []; crossSelections = [:]; projectParameterEditors = [:]; parameterDrafts = [:]; variantHistory = [:]
        pcbNavigationTask?.cancel(); pcbNavigation = nil; pcbNavigationRun = nil; locatingPCBComponent = false
        navigatorBoardNets = [:]; navigatorNetLoads = [:]; boardHighlights = [:]
        await store.releaseProjectEditors(for: recoveryOwner)
        for session in sessions { await session.close(); projectScopes.release(session.owner) }
        return true
    }

    /// A prepared close that stopped: the kept reservations end and the Outputs tabs edit again.
    private func stopClosing() async {
        await store.cancelKeptProjectEditorCloses(owners: [recoveryOwner])
        await freezeOutputs(nil, false)
    }

    /// Outputs tabs of `project` (nil: every one) stop editing, and their queued edits land, while a close collects and applies
    /// its decisions (Q8-ui); `false` lets them edit again.
    public func freezeOutputs(_ project: URL? = nil, _ frozen: Bool = true) async {
        for job in outputs.values where project == nil || job.tab.project == project {
            job.closing = frozen
            if frozen { await job.drainEdits() }
        }
        // Board constraint editors likewise.
        for (key, board) in pcbConstraints where project == nil || key.project == project {
            board.closing = frozen
            if frozen { await board.drain() }
        }
    }

    /// Dirty board editors of `sessions` that no other owner keeps: window, project and quit closes ask them with the rest.
    public static func closingBoards(_ sessions: [ProjectSession]) async -> [any ProjectClosingEditor] {
        let owners = Set(sessions.map(\.owner))
        var result: [any ProjectClosingEditor] = []
        for session in sessions {
            for reference in session.references where reference.kind == "pcbdoc" && reference.status == .found {
                guard let path = reference.candidates.first, ProjectSession.isCompoundFile(path), await session.store.isOpen(path, onlyFor: owners),
                      let editor = try? await session.pcbEditor(at: path), await editor.closeDirty else { continue }
                result.append(editor)
            }
        }
        return result
    }

    /// A close's question for a project editor; a board's shows its tab first.
    public func askEditorClose(_ url: URL) async -> CatalogCloseCoordinator.Decision {
        if let tab = tabs.first(where: { $0.boardKey != nil && DocumentStore.locator($0.path) == DocumentStore.locator(url.path) }) { selectedTab = tab }
        return await askProjectClose(url)
    }

    /// The board editor of a PCB (binary), Layer Stack or Constraint Manager tab, shared by the board's other tabs.
    private func attachConstraints(_ tab: DocumentTab, session: ProjectSession) {
        guard let key = tab.boardKey else { return }
        let board = pcbConstraints[key] ?? {
            let board = PcbConstraintsModel(path: tab.path)
            board.interruptedSave = interruptedSave
            board.textContext = { [weak self] in self?.pcbViewers.first { $0.key.boardKey == key }?.value.board?.scene.textContext ?? .init() }
            board.start(session)
            pcbConstraints[key] = board
            return board
        }()
        if tab.kind == .rules { board.showsRules = true }
    }

    /// Catalog input shares the shell, while loading/selection/query state stays in CatalogViewModel.
    @discardableResult public func openCatalog(_ picked: URL, backingCatalog: URL? = nil, connectionIssue: String? = nil) async -> CatalogViewModel? {
        guard acceptsDocumentActions else { return nil }
        let pending = DocumentStore.Owner.make()
        if SecurityScopedAccess.platform.start(picked) { projectScopes.hold(picked, for: pending) }
        defer { projectScopes.release(pending) }
        let url = URL(filePath: DocumentStore.locator(picked.path))
        let integrated = url.pathExtension.lowercased() == "intlib"
        let tab = DocumentTab(catalog: url, integrated: integrated)
        if let existing = catalogs[tab] {
            if existing.closeInProgress { await existing.waitForCloseDecision() }
            guard acceptsDocumentActions else { return nil }
            if !existing.isClosed && !existing.closeInProgress && !(existing.isDbLib && (existing.session == nil || existing.dbLibConnectionEdited) && !existing.isLoading) {
                selectedTab = tab
                if existing.isDbLib, existing.backingCatalogURL.map({ DocumentStore.locator($0.path) }) != backingCatalog.map({ DocumentStore.locator($0.path) }) {
                    existing.operationError = "Local connection settings changed. Close this tab, then reopen the DbLib to use them. Unsaved work stays in this tab."
                    return nil
                }
                if existing.error == nil { RecentDocuments.remember(picked, name: existing.name, kind: .catalog) }
                return existing
            }
            // A refused close (an open record draft) shows its reason on the kept tab.
            guard await existing.close() else { if acceptsDocumentActions, catalogs[tab] === existing { selectedTab = tab }; return nil }
            guard acceptsDocumentActions else { return nil }
            // Another open may already have replaced the closed browser while this request waited.
            if let current = catalogs[tab], current !== existing { selectedTab = tab; return current }
            if catalogs[tab] === existing { catalogs[tab] = nil }
        }
        let browser = CatalogViewModel(url: url, pickedURL: picked, integrated: integrated, backingCatalog: backingCatalog, connectionIssue: connectionIssue, store: store, scopes: projectScopes, settings: librarySettings)
        browser.interruptedSave = interruptedSave
        browser.reconnect = { [weak self] in
            guard let self, self.acceptsDocumentActions else { return false }
            self.open(tab); return true
        }
        catalogs[tab] = browser; if !tabs.contains(tab) { tabs.append(tab) }; selectedTab = tab
        projectScopes.share(covering: url.path, for: browser.owner)
        await browser.load()
        if let failure = browser.loadFailure {
            interruptedSave.offer(failure, access: [picked] + [backingCatalog].compactMap { $0 }) { [weak self] in _ = await self?.openCatalog(picked, backingCatalog: backingCatalog, connectionIssue: connectionIssue) }
        }
        if browser.error == nil && !browser.isClosed { RecentDocuments.remember(picked, name: browser.name, kind: .catalog) }
        return browser
    }

    /// A `.PrjTpl` folder opens as one template tab on Home (start-page D7); an open one is selected (a failed one reloads).
    /// Its grant is leased to the tab until it closes; a loaded template becomes New Project's last-used one.
    @discardableResult public func openTemplate(_ picked: URL) async -> ProjectTemplateViewModel? {
        guard acceptsDocumentActions else { return nil }
        let url = URL(filePath: DocumentStore.locator(picked.path))
        let tab = DocumentTab(template: url)
        let template = templates[tab] ?? ProjectTemplateViewModel(url: url, pickedURL: picked, scopes: projectScopes)
        if templates[tab] == nil {
            if startAccess(picked) { projectScopes.hold(picked, for: template.owner) }
            projectScopes.share(covering: url.path, for: template.owner)
            templates[tab] = template; tabs.append(tab)
        }
        selectedTab = tab
        Self.templateOpens += 1
        let open = Self.templateOpens
        if template.template == nil, !(await template.load()) { return nil }
        // A tab closed meanwhile, or a newer open, keeps the last-used template as it is.
        guard templates[tab] === template else { return nil }
        if open == Self.templateOpens, template.template != nil, let data = try? SecurityScopedAccess.platform.bookmark(picked, writable: false) {
            EditorSettings.store.set(data, forKey: Self.templateBookmarkKey)
        }
        return template
    }
    public static let templateBookmarkKey = "lastProjectTemplate"
    /// App-wide, like the bookmark: a newer template open in any window wins.
    private static var templateOpens = 0
    /// Where the built-in templates are written on first use (an old `Starter.PrjTpl` there keeps opening; tests point it elsewhere).
    @ObservationIgnored public var builtInTemplates = SessionSupport.url.appending(path: "Templates")
    /// New Project's Choose a template sheet (template-workflow S1); `beginNewProject()` fills it.
    public var templateChooser: TemplateChooser?

    /// Duplicate: copies the tab's template into `parent` as "<Name> Copy.PrjTpl" and opens the copy, which leases the
    /// parent's grant. The write also leases the source's grant, so closing the source tab meanwhile cannot end the read;
    /// a refusal shows on the source's Home (or the window when it closed meanwhile).
    public func duplicateTemplate(_ tab: DocumentTab, into parent: URL) async {
        guard let source = templates[tab] else { return }
        let from = source.url, destination = parent.appending(path: from.deletingPathExtension().lastPathComponent + " Copy.PrjTpl")
        let pending = DocumentStore.Owner.make()
        if startAccess(parent) { projectScopes.hold(parent, for: pending, writable: true) }
        projectScopes.share(covering: from.path, for: pending)
        defer { projectScopes.release(pending) }
        do { try await Task.detached { try ProjectTemplate.duplicate(from: from, to: destination) }.value }
        catch {
            let message = "Cannot duplicate the template: \(error.localizedDescription)"
            if templates[tab] === source { source.error = message; source.page = .home; selectedTab = tab } else { self.error = message }
            return
        }
        await openTemplate(destination)
    }

    /// Extract Sources of an IntLib tab into the picked `parent` (`CatalogViewModel.extractSources`), then opens
    /// `LibraryExtraction.Output.opens` (the LibPkg project) with the folder's grant remembered for it; with nothing to open
    /// (a models-only IntLib) it says where the files went.
    public func extractSources(_ tab: DocumentTab, into parent: URL) async {
        guard let catalog = catalogs[tab], catalog.isIntegrated else { return }
        let pending = DocumentStore.Owner.make()
        if startAccess(parent) { projectScopes.hold(parent, for: pending, writable: true) }
        defer { projectScopes.release(pending) }
        notice = nil
        guard let output = await catalog.extractSources(into: parent) else { return }
        guard let file = output.opens else { notice = ("Extracted to \(output.directory.path)", []); return }
        Self.saveBookmark(parent, for: file)
        await openFile(file)
    }

    /// The running Compile Integrated Library's fraction (0...1) and step, for the LibPkg project's bottom bar; nil when idle.
    public private(set) var compileProgress: (fraction: Double, step: String)?
    /// A Compile Integrated Library is running: set at its start and end only, so the cluster's "Compiling…" (and the shell
    /// region that builds the cluster) does not follow each step; only the bar reads `compileProgress`.
    public private(set) var isCompiling = false
    /// Compile Integrated Library (Altium's Project menu on a LibPkg): `ProjectSession.compileIntegratedLibrary` off the main
    /// actor while `isLoading` (no membership change or open meanwhile), into `Project Outputs for <name>/<name>.IntLib`, its
    /// steps in `compileProgress` (the newest step only: one main-actor hop at a time, however many components). The result
    /// line and the compile's problems go to `notice`; the refusal goes to `error`.
    public func compileIntegratedLibrary(_ project: URL) async {
        guard let opened = projects.first(where: { $0.url == project && $0.isLibraryPackage }) else { return }
        guard !isLoading, acceptsDocumentActions else { error = "Wait for the current file or project update to finish, then compile."; return }
        isLoading = true; isCompiling = true; notice = nil
        let (steps, continuation) = AsyncStream.makeStream(of: (Double, String).self, bufferingPolicy: .bufferingNewest(1))
        let shown = Task { for await step in steps { compileProgress = step } }
        compileProgress = (0, "Compiling…")
        do {
            let output = try await opened.session.compileIntegratedLibrary { fraction, step in continuation.yield((fraction, step)) }
            notice = ("Compiled \(output.components) components into \(output.intLib.path)", output.problems)
        } catch {
            let reason = (error as? CommandError).flatMap { if case .refused(let reason) = $0 { reason } else { nil } } ?? String(describing: error)
            self.error = "Cannot compile \(project.lastPathComponent): \(reason)"
        }
        // Success, failure and cancellation alike: the last queued step lands, then the bar clears.
        continuation.finish(); await shown.value
        compileProgress = nil; isCompiling = false; isLoading = false
    }

    /// Create Project's dialog (start-page S2) for the selected, loaded template tab.
    /// Its location defaults to the last parent a project was created in.
    public var projectCreation: ProjectCreation?
    public func beginProjectCreation(location: URL? = nil) {
        guard let tab = selectedTab, let source = templates[tab], let template = source.template else { return }
        projectCreation = ProjectCreation(template: template, folder: source.url, location: location ?? (try? EditorSettings.folder(forKey: EditorSettings.lastProjectParentKey)))
    }

    /// Writes the dialog's project with `ProjectTemplate.createProject` while the picked parent and the template folder are
    /// leased (closing the template tab meanwhile cannot end the read) and `isLoading` keeps other opens out, then opens it,
    /// and its first sheet when asked. A refusal stays in the dialog; no template information is kept (D6). A dialog or
    /// window closed meanwhile leaves the complete project on disk unopened.
    public func createProject(_ creation: ProjectCreation) async {
        guard let parent = creation.location, !creation.busy else { return }
        guard !isLoading, acceptsDocumentActions else { creation.error = "Wait for the current document to finish opening."; return }
        creation.busy = true; creation.error = nil
        defer { creation.busy = false }
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(parent) { projectScopes.hold(parent, for: pending, writable: true) }
        projectScopes.share(covering: creation.folder.path, for: pending)
        guard let options = creation.createOptions else { creation.error = "The generated board size is not valid"; return }
        let folder = creation.folder, shown = try? creation.template.plan(options, in: creation.folder)
        isLoading = true
        let result = await Task.detached { try await ProjectTemplate.createProject(from: folder, in: parent, options: options) }.result
        isLoading = false
        let created: ProjectTemplate.Created
        do { created = try result.get() } catch { creation.error = "Cannot create the project: \(error.localizedDescription)"; return }
        let file = created.project
        Self.saveBookmark(parent, for: file)
        try? EditorSettings.setFolder(parent, forKey: EditorSettings.lastProjectParentKey)
        guard projectCreation === creation, acceptsDocumentActions else { return }
        await openProject(file)
        guard let project = projects.first(where: { DocumentStore.locator($0.url.path) == DocumentStore.locator(file.path) }) else {
            creation.error = "Created \(file.path) but could not open it." + (error.map { " \($0)" } ?? "")
            return
        }
        if projectCreation === creation { projectCreation = nil }
        // The template tab closes once the project is open, unless it holds work not on disk.
        let source = templates.first { $0.value.url == folder }
        if let source, !source.value.hasUnsavedWork { closeTab(source.key) }
        // The write re-read the template: say so when it no longer matches the list the dialog showed.
        if created.paths != shown { error = "The template changed while the Create Project dialog was open; \(file.lastPathComponent) was created from its current files." }
        navigatorSelection = .project(project.url)
        if creation.openTopSheet,
           let sheet = project.references.lazy.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { $0.kind == .schematic }) { open(sheet) }
    }

    /// Finder open: `openFile` once the window is idle (a cold launch is loading; polled every 50 ms). Refused after `timeout`
    /// (still loading, closing or quitting): says why in `error` and returns false instead of dropping the open silently.
    @discardableResult
    public func openFileWhenIdle(_ url: URL, timeout: Duration = .seconds(15)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isLoading && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard !isLoading, acceptsDocumentActions else {
            error = "Could not open \(url.lastPathComponent): Swiftium is busy or closing."
            return false
        }
        await openFile(url)
        return true
    }

    public func openFile(_ url: URL) async {
        let ext = url.pathExtension.lowercased()
        if ext == "dblib" {
            await librarySettings.openPickedDbLib(url, in: self)
        }
        else if ext == "sqlite" || ext == "intlib" { await openCatalog(url) }
        else if ext == "prjtpl" { await openTemplate(url) }
        else if url.hasDirectoryPath {
            let pending = DocumentStore.Owner.make()
            if SecurityScopedAccess.platform.start(url) { projectScopes.hold(url, for: pending) }
            defer { projectScopes.release(pending) }
            let isBundle = await Task.detached {
                let names = ["catalog.sqlite", "source.json", "report.json", "sanitized-dblib.json"]
                return names.allSatisfy { FileManager.default.fileExists(atPath: url.appending(path: $0).path) }
            }.value
            if isBundle { await openCatalog(url.appending(path: "catalog.sqlite")) }
            else { await openProject(url) }
        } else if ext == "prjpcb" || ext == "libpkg" { await openProject(url) }
        else if ["schdoc", "pcbdoc", "schlib", "pcblib", "bomdoc", "outjob"].contains(ext) { await openDocument(url) }
        else { error = "Choose a project, LibPkg, project template, DbLib, catalog.sqlite, IntLib, SchDoc, PcbDoc, SchLib, PcbLib, BomDoc or OutJob." }
    }

    // MARK: Memory (step 5)

    /// Tabs whose canvas renderers (2D buffers and glyph atlas, 3D geometry) are kept, most recently shown first: at most
    /// `rendererLimit`; a tab shown again past it rebuilds its renderer off the main actor.
    @ObservationIgnored private var rendererTabs: [DocumentTab] = []
    @ObservationIgnored public var rendererLimit = 4
    /// How long a document no tab shows stays open after its last use (tabs, Net Probe, warm-up) before it is evicted.
    @ObservationIgnored public var evictionGrace = Duration.seconds(30)

    private func retainRenderers(showing tab: DocumentTab) {
        rendererTabs.removeAll { $0 == tab }
        rendererTabs.insert(tab, at: 0)
        for old in rendererTabs.dropFirst(rendererLimit) { releaseRenderers(of: old) }
        rendererTabs = Array(rendererTabs.prefix(rendererLimit))
    }

    /// Releases a hidden tab's GPU renderers (never the shown tab's: its canvas draws with them).
    private func releaseRenderers(of tab: DocumentTab) {
        guard tab != selectedTab else { return }
        catalogs[tab]?.preview.controls.retainedRenderer = nil
        viewers[tab]?.controls.retainedRenderer = nil
        libraryViewers[tab]?.controls.retainedRenderer = nil
        libraryViewers[tab]?.board3D.hostSlot?.reset(keepingRenderer: false)
        pcbViewers[tab]?.releaseRenderers()
    }

    /// The tabs whose renderers are kept, for tests.
    public var renderersKept: [DocumentTab] { tabs.filter { tab in
        [viewers[tab]?.controls, libraryViewers[tab]?.controls, pcbViewers[tab]?.controls].contains { $0?.retainedRenderer != nil }
    } }

    /// The documents a project's open tabs show (their sessions are never evicted).
    private func shownDocuments(of project: URL) -> Set<String> { Set(tabs.filter { $0.project == project }.map(\.path)) }

    /// After the grace period, evicts the project's documents that no tab showed or asked for since (closed tabs, probed
    /// sheets, warm-up); a later request opens them again.
    private func scheduleEviction(of project: URL) {
        guard let session = projects.first(where: { $0.url == project })?.session else { return }
        let grace = evictionGrace
        background.replace("eviction " + project.path, with: Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let keeping = self?.shownDocuments(of: project) else { return }
            await session.evict(keeping: keeping, idleFor: grace)
        })
    }

    /// Memory pressure: every hidden tab's renderers and 3D scene, the tile images, and every document session no tab shows
    /// (scenes, pickers, indexes) go at once; the shown tab keeps everything.
    public func relieveMemoryPressure() async {
        for tab in tabs where tab != selectedTab {
            releaseRenderers(of: tab)
            pcbViewers[tab]?.release3D()
            libraryViewers[tab]?.board3D.reset()
        }
        rendererTabs = selectedTab.map { [$0] } ?? []
        tileImages.removeAll()
        await store.trimPCBSceneCaches()
        for project in projects { await project.session.evict(keeping: shownDocuments(of: project.url)) }
    }

    /// Opens a tab, or selects it when already open.
    public func open(_ tab: DocumentTab) {
        guard acceptsDocumentActions else { return }
        if tab.kind == .template {
            if templates[tab] != nil { selectedTab = tab } else { Task { await openFile(URL(filePath: tab.path)) } }
            return
        }
        if tab.kind == .catalog || tab.kind == .integratedLibrary {
            // A click on an open catalog selects it; an idle sessionless DbLib, or one whose connection was edited, then retries through the safe close/reopen.
            if let existing = catalogs[tab], !existing.isClosed, !existing.closeInProgress {
                selectedTab = tab
                if existing.isDbLib && (existing.session == nil || existing.dbLibConnectionEdited) && !existing.isLoading { Task { await openFile(URL(filePath: tab.path)) } }
                return
            }
            Task { await openFile(URL(filePath: tab.path)) }
            return
        }
        if !tabs.contains(tab) {
            tabs.append(tab)
            switch tab.kind {
            case .schematic:
                let viewer = SheetViewer(tab: tab, scopes: projectScopes)
                viewer.interruptedSave = interruptedSave
                #if os(macOS)
                viewer.optionHeld = Self.optionHeld
                #endif
                viewer.openChild = { [weak self] symbol, file in
                    guard let self, let child = childTab(ofSymbol: symbol, in: tab, file: file) ?? sheetTab(named: file, in: tab.project) else { return }
                    open(child)
                }
                viewer.reviewLibraryUpdate = { [weak self, weak viewer] plan in
                    guard let self, let viewer else { return }
                    libraryUpdate = LibraryUpdateReview(plan: plan, viewer: viewer)
                }
                viewers[tab] = viewer; wireProbe(viewer.controls, tab: tab); wireCrossSelect(viewer)
                viewer.netStyle = netStyle(for: tab); reload(viewer)
            case .pcb:
                if let session = projects.first(where: { $0.url == tab.project })?.session {
                    let viewer = PcbViewer(tab: tab, project: session); viewer.interruptedSave = interruptedSave; pcbViewers[tab] = viewer; wireProbe(viewer.controls, tab: tab)
                    wireCrossSelect(viewer); viewer.netStyle = netStyle(for: tab)
                    // A binary board's canvas edits through its board editor (ASCII boards stay read only).
                    if ProjectSession.isCompoundFile(tab.path) { attachConstraints(tab, session: session); viewer.editor.constraints = pcbConstraints(for: tab) }
                }
            case .library:
                if let session = projects.first(where: { $0.url == tab.project })?.session { libraryViewers[tab] = LibraryViewer(tab:tab,project:session,pickedURL:pickedLibraryURLs[DocumentStore.locator(tab.path)],store:store,scopes:projectScopes,settings:librarySettings,interruptedSave:interruptedSave) }
            default: loadTable(tab)
            }
        }
        let controls = viewers[tab]?.controls ?? libraryViewers[tab]?.controls ?? pcbViewers[tab]?.controls
        controls?.onFind = { [weak self] in
            guard let self else { return }
            selectedTab = tab
            find()
        }
        selectedTab = tab
    }

    /// In-flight loads of the Layer Stack, Design Rules, BOM and Output Job tabs; closing or reloading a tab cancels its load,
    /// and only the tab's current load publishes (a closed and reopened tab never shows an older answer).
    @ObservationIgnored private var tableLoads: [DocumentTab: (id: UUID, task: Task<Void, Never>)] = [:]

    /// Loads a table tab off the main actor: the OutJob text, or the BomDoc, then joined with the compiled project's parts
    /// (`joinBom`). Layer Stack and Design Rules follow their board's constraints editor (`attachConstraints`).
    private func loadTable(_ tab: DocumentTab) {
        tableLoads[tab]?.task.cancel()
        // A reopened or reloaded BOM shows its raw lines first: no join is recorded until its own joined table publishes.
        bomJoins[tab] = nil; bomJoinedCompile[tab] = nil
        let path = tab.path
        guard let session = projects.first(where: { $0.url == tab.project })?.session else { return }
        func run<T: Sendable>(_ store: ReferenceWritableKeyPath<BoardViewModel, [DocumentTab: Result<T, Error>?]>,
                              _ work: @escaping @Sendable () async throws -> T) {
            let id = UUID()
            self[keyPath: store][tab] = .some(nil)
            tableLoads[tab] = (id, Task { [weak self] in
                // Cancelling this task (tab closed) cancels the parse too.
                let phase = PerfPhase.begin("read")
                let result = await Result { try await cancellableDetached(work) }
                phase.end()
                guard let self, !Task.isCancelled, tableLoads[tab]?.id == id else { return }
                tableLoads[tab] = nil
                self[keyPath: store][tab] = result
                if case .failure(let error) = result { interruptedSave.offer(error) { [weak self] in self?.loadTable(tab) } }
                if tab.kind == .bom { joinBom(tab) }
            })
        }
        switch tab.kind {
        case .stackup, .rules: attachConstraints(tab, session: session)
        case .outjob:
            if session.url.pathExtension.lowercased() != "prjpcb" {
                run(\.outputInspections) { try session.outputJob(at: path) }
                return
            }
            let previous = outputs[tab]
            previous?.cancel()
            let job = OutputsModel(tab: tab, project: session, cacheURL: outputCacheURL(path))
            job.interruptedSave = interruptedSave
            job.chosenFolder = restoreOutputFolder(for: session)
            job.selection = previous?.selection; job.showingChecklist = previous?.showingChecklist == true
            job.start(store: store)
            outputs[tab] = job
        case .bom: run(\.boms) { try session.bom(at: path) }
        default: break
        }
    }

    /// The BOM tab joins in flight; only a tab's latest join publishes.
    @ObservationIgnored private var bomJoins: [DocumentTab: UUID] = [:]

    /// Joins a loaded BOM tab's lines with its project's compiled parts (designators, quantities, fitting per variant), off
    /// the main actor; runs again with each published compile.
    private func joinBom(_ tab: DocumentTab) {
        guard tab.project.pathExtension.lowercased() == "prjpcb", case .success(let table)?? = boms[tab],
              let project = projects.first(where: { $0.url == tab.project }), let parts = project.variantMatrix else { return }
        let id = UUID(), compile = project.snapshot?.id
        bomJoins[tab] = id
        Task {
            let phase = PerfPhase.begin("join")
            let joined = await Task.detached(priority: .userInitiated) { BomTable(bom: table.bom, parts: parts) }.value
            phase.end()
            guard bomJoins[tab] == id else { return }
            bomJoins[tab] = nil
            boms[tab] = .success(joined)
            bomJoinedCompile[tab] = compile
            applyBomReveal()
        }
    }

    /// The compile each BOM tab's shown lines were last joined with (derived line IDs mean what that join made them mean).
    @ObservationIgnored public private(set) var bomJoinedCompile: [DocumentTab: CompiledSnapshot.ID] = [:]
    /// A Design Probe BOM card's line, revealed once its tab's lines are joined with the card's compile and only when that
    /// line still has the card's catalog identity (`BomViewState.reveal` then selects and centres it).
    @ObservationIgnored public var pendingBomReveal: (tab: DocumentTab, row: ProbeDestinations.BomRow, compile: CompiledSnapshot.ID?)?
    /// A refusal meanwhile (another variant, an edit, a failed compile) or a newer compile discards it; it waits only for the
    /// join of its own compile.
    public func applyBomReveal() {
        guard let pending = pendingBomReveal else { return }
        guard let compile = pending.compile, compileRefusal(pending.tab.project) == nil,
              projects.first(where: { $0.url == pending.tab.project })?.snapshot?.isCurrent(compile) == true else { pendingBomReveal = nil; return }
        guard bomJoinedCompile[pending.tab] == compile, case .success(let table)?? = boms[pending.tab] else { return }
        pendingBomReveal = nil
        guard let line = table.lines.first(where: { $0.id == pending.row.line && $0.catalogID.caseInsensitiveCompare(pending.row.catalogID) == .orderedSame }) else { return }
        bomSelection.ids = [line.id]; bomView.reveal = line.id
    }

    /// The tab of a project sheet by file name (case-insensitive), as a sheet symbol names its child.
    public func sheetTab(named name: String, in project: URL) -> DocumentTab? {
        let file = name.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? name
        return projects.first { $0.url == project }?.references.lazy.compactMap { DocumentTab(project: project, reference: $0) }
            .first { $0.kind == .schematic && $0.name.caseInsensitiveCompare(file) == .orderedSame }
    }

    /// The tab of a compiled sheet instance: its channel copy's tab, or the sheet's tab when the sheet is placed once.
    public func sheetTab(instance i: Int, in project: URL) -> DocumentTab? {
        guard let compiled = projects.first(where: { $0.url == project })?.compiled, compiled.instances.indices.contains(i),
              let tab = sheetTab(named: compiled.instances[i].sheet, in: project) else { return nil }
        return SheetCopy(compiled.instances[i]).map { DocumentTab(copy: $0, of: tab) } ?? tab
    }

    /// The channel copies of a sheet tab placed by a sheet of the given file name (nil: by no sheet), with their sheet symbol
    /// names, in placement order; empty for a sheet placed once.
    public func copyTabs(of tab: DocumentTab, placedBy parent: String?) -> [(tab: DocumentTab, symbol: String)] {
        guard let compiled = projects.first(where: { $0.url == tab.project })?.compiled else { return [] }
        return compiled.instances.compactMap { instance in
            guard instance.sheet.caseInsensitiveCompare(tab.file) == .orderedSame, let copy = SheetCopy(instance),
                  instance.parent.map({ compiled.instances[$0].sheet.caseInsensitiveCompare(parent ?? "") == .orderedSame }) ?? (parent == nil)
            else { return nil }
            return (DocumentTab(copy: copy, of: tab), instance.symbol ?? "")
        }
    }

    /// The tab a sheet symbol on a sheet tab opens: the copy it places when its child is a channel, else the child sheet.
    public func childTab(ofSymbol symbol: SchematicNodeID, in tab: DocumentTab, file: String) -> DocumentTab? {
        guard let child = sheetTab(named: file, in: tab.project) else { return nil }
        guard let compiled = projects.first(where: { $0.url == tab.project })?.compiled else { return child }
        // The tab's own instance: its copy, or the sheet's only instance.
        let mine = viewers[tab]?.instance ?? {
            let all = compiled.instances.indices.filter { compiled.instances[$0].sheet.caseInsensitiveCompare(tab.file) == .orderedSame }
            return all.count == 1 ? all[0] : nil
        }()
        guard let mine, let i = compiled.graph.child(of: mine, symbol: symbol) else { return child }
        return sheetTab(instance: i, in: tab.project) ?? child
    }

    /// Selects Base (nil) or a variant for a project and rebuilds its open sheets.
    public func selectVariant(_ name: String?, of project: URL) {
        guard let index = projects.firstIndex(where: { $0.url == project }), projects[index].selectedVariant != name else { return }
        projects[index].selectedVariant = name
        for viewer in viewers.values where viewer.tab.project == project { reload(viewer) }
        let session = projects[index].session
        Task { await session.select(variant: name) }
    }

    private func reload(_ viewer: SheetViewer) {
        guard let project = projects.first(where: { $0.url == viewer.tab.project }) else { return }
        viewer.load(from: project.session, variant: project.selectedVariant)
    }

    /// Closes a tab; a closed selected tab hands selection to its neighbour, or to the summary after the last one.
    @discardableResult public func closeTab(_ tab: DocumentTab) -> Task<Void, Never>? {
        closeTab(tab, prepared: false)
    }
    private func closeTab(_ tab: DocumentTab, prepared: Bool) -> Task<Void, Never>? {
        guard prepared || (acceptsDocumentActions && !preparingClose) else { return nil }
        if let template = templates.removeValue(forKey: tab) {
            template.close(); removeTab(tab)
            // Its Create Project dialog goes with it: the dialog holds no grant of its own until Create.
            if projectCreation?.folder == template.url { projectCreation = nil }
            return nil
        }
        if prepared { catalogs[tab] = nil; removeTab(tab); return nil }
        if let catalog = catalogs[tab] {
            let checkpoint = catalogCloseCheckpoint
            return Task { [weak self] in
                guard let self, await prepareCatalogClose([catalog]), await catalog.close() else { return }
                await checkpoint?()
                guard catalogs[tab] === catalog else { return }
                catalogs[tab] = nil
                removeTab(tab)
            }
        }
        if let library = libraryViewers[tab] {
            return Task { [weak self] in
                guard let self,await prepareCatalogClose([],libraries:[library]) else { return }
                guard libraryViewers[tab] === library else { return }; removeTab(tab)
            }
        }
        // An Outputs tab with unsaved OutJob edits (Q8-ui): when this window is the editor's only owner, its close reservation
        // (QF1) holds edits while Save / Discard / Cancel is asked; another window still holding the editor keeps the edit,
        // its history and the prompt for its own close.
        if let job = outputs[tab], let editor = job.sharedEditor {
            return Task { [weak self] in
                guard let self else { return }
                job.closing = true
                defer { if outputs[tab] === job { job.closing = false } }
                await job.drainEdits()
                let token: UUID?
                do { token = try await store.reserveProjectEditorClose(editor, owners: [recoveryOwner]) }
                catch { job.error = "Cannot close: \(OutputsModel.readable(String(describing: error)))"; return }
                guard let token else { if outputs[tab] === job { removeTab(tab) }; return }
                var closes = true
                if await editor.closeDirty {
                    selectedTab = tab; closePrompt?.finish(.cancel)
                    let decision = await withCheckedContinuation { closePrompt = CatalogClosePrompt(name: URL(filePath: tab.path).lastPathComponent, continuation: $0) }
                    do {
                        switch decision {
                        case .cancel: closes = false
                        case .save: try await editor.saveClose(token)
                        case .discard: _ = try await editor.discardClose(token)
                        }
                    } catch { job.error = OutputsModel.readable(String(describing: error)); interruptedSave.offer(error); closes = false }
                }
                // The project keeps the editor: its reservation ends whatever the answer.
                await store.cancelProjectEditorClose(editor, token: token)
                if closes, outputs[tab] === job { removeTab(tab) }
            }
        }
        // The last tab of a board with unsaved constraint edits, which no other window keeps: as an Outputs tab, its close
        // reservation (QF1) holds edits while Save / Discard / Cancel is asked. Dirtiness is the editor's after queued edits
        // land, not the published flag (an edit just sent may not show yet).
        if let key = tab.boardKey, let board = pcbConstraints[key], let editor = board.editor,
           !tabs.contains(where: { $0 != tab && $0.boardKey == key }) {
            return Task { [weak self] in
                guard let self else { return }
                board.closing = true
                defer { if pcbConstraints[key] === board { board.closing = false } }
                await board.drain()
                // A lone board's owner leaves with its last tab: closed as a lone sheet, inside the store's close reservation,
                // so a simultaneous close in another window cannot also skip the decision (B39).
                if let free = projects.first(where: { $0.url == tab.project && $0.isDocument }) {
                    if await prepareCatalogClose([], sheets: [free.session]), tabs.contains(tab) { removeTab(tab) }
                    return
                }
                let owners = Set(projects.map(\.session.owner))
                guard await editor.closeDirty, await store.isOpen(tab.path, onlyFor: owners) else { removeTab(tab); return }
                let token: UUID?
                do { token = try await store.reserveProjectEditorClose(editor, owners: [recoveryOwner]) }
                catch { board.error = "Cannot close: \(PcbConstraintsModel.readable(String(describing: error)))"; return }
                guard let token else { removeTab(tab); return }
                var closes = true
                if await editor.closeDirty {
                    selectedTab = tab; closePrompt?.finish(.cancel)
                    let decision = await withCheckedContinuation { closePrompt = CatalogClosePrompt(name: tab.file, continuation: $0) }
                    do {
                        switch decision {
                        case .cancel: closes = false
                        case .save: try await editor.saveClose(token)
                        case .discard: _ = try await editor.discardClose(token)
                        }
                    } catch { board.error = PcbConstraintsModel.readable(String(describing: error)); interruptedSave.offer(error); closes = false }
                }
                await store.cancelProjectEditorClose(editor, token: token)
                if closes, tabs.contains(tab) { removeTab(tab) }
            }
        }
        if let viewer = viewers[tab] {
            // A sheet's property draft would go with its tab (a project's sheet stays open): it is applied or cancelled first.
            guard viewer.draft == nil && !viewer.editingSheet else { selectedTab = tab; viewer.error = "Apply or Cancel the property draft before closing."; return nil }
            // A lone sheet goes with its tab, asked from its editor's own state (the scene may not show an edit yet).
            if let free = projects.first(where: { $0.url == tab.project && $0.isDocument }) {
                return Task { [weak self] in
                    guard let self, await prepareCatalogClose([], sheets: [free.session]), tabs.contains(tab) else { return }
                    removeTab(tab)
                }
            }
        }
        removeTab(tab)
        return nil
    }

    /// Gather every decision before removing tabs, including edited sheets whose tabs already closed.
    public func closeProject(_ url: URL) async {
        guard let project = projects.first(where: { $0.url == url && !$0.isDocument }) else { return }
        guard acceptsDocumentActions, !preparingClose, !isLoading else { error = "Wait for the current document to finish, then close the project."; return }
        closingProject = true
        defer { closingProject = false }
        if partPicker?.tab.project == url { await releasePartPickers() }
        else { await partPickerClosure?.value }
        let affected = tabs.filter { $0.project == url }
        guard await prepareCatalogClose(affected.compactMap { catalogs[$0] }, libraries: affected.compactMap { libraryViewers[$0] }, sheets: [project.session], closingProject: url) else { return }
        for tab in tabs.filter({ $0.project == url }) { await closeTab(tab, prepared: true)?.value }
        await endProject(project).value
    }

    private func removeTab(_ tab: DocumentTab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)
        // The edits a closed sheet tab sent still apply (its queue holds it); a window close waits for them.
        if let viewer = viewers[tab] { sheetEdit = Task { [previous = sheetEdit] in await previous?.value; await viewer.editsApplied() } }
        // A gesture or a placement in progress releases the project's compile hold (editor-ux I1).
        if let viewer = viewers.removeValue(forKey: tab) { viewer.escape(); viewer.cancel() }
        probedObjects[tab] = nil
        pcbViewers.removeValue(forKey: tab)?.cancel()
        libraryViewers.removeValue(forKey: tab)?.cancel()
        tableLoads.removeValue(forKey: tab)?.task.cancel()
        bomJoins[tab] = nil
        if let key = tab.boardKey, !tabs.contains(where: { $0.boardKey == key }) { pcbConstraints.removeValue(forKey: key)?.cancel() }
        boms.removeValue(forKey: tab); bomJoinedCompile[tab] = nil
        if bomEdits.removeValue(forKey: tab) != nil { Task { [store] in await store.releaseBomDocEditor(at: URL(filePath: tab.path)) } }
        outputs.removeValue(forKey: tab)?.cancel()
        outputInspections.removeValue(forKey: tab)
        rendererTabs.removeAll { $0 == tab }
        if selectedTab == tab { selectedTab = tabs.isEmpty ? nil : tabs[max(0, index - 1)] }
        scheduleEviction(of: tab.project)
        // A free document lives as long as its tab: it leaves Free Documents, its subscription, warm-up and access end.
        if let free = projects.first(where: { $0.url == tab.project && $0.isDocument }), !tabs.contains(where: { $0.project == free.url }) {
            endProject(free)
        }
    }

    @discardableResult private func endProject(_ project: OpenProject) -> Task<Void, Never> {
        let url = project.url
        projects.removeAll { $0.url == url }; crossSelections[url] = nil
        pcbNavigationTask?.cancel(); pcbNavigation = nil; pcbNavigationRun = nil; locatingPCBComponent = false
        navigatorBoardNets = navigatorBoardNets.filter { $0.key.project != url }
        navigatorNetLoads = navigatorNetLoads.filter { $0.key.project != url }
        boardHighlights = boardHighlights.filter { $0.key.project != url }
        for key in ["subscription ", "warm-up ", "eviction ", "project editor ", "navigator nets "] { background.replace(key + url.path, with: nil) }
        accessNeeded[url] = nil
        if accessTarget == url { accessTarget = nil; choosingAccess = false }
        if selectedProject == url { selectedProject = nil; selectedTab = tabs.last }
        if projectProperties?.project == url { projectProperties = nil }
        projectParameterEditors[url] = nil; parameterDrafts[url] = nil; variantHistory[url] = nil; variantViewStates[url] = nil
        // The document store first, then its leases.
        let session = project.session, scopes = projectScopes, store = store, owner = recoveryOwner
        return Task { await store.releaseProjectEditors(for: owner, at: url); await session.close(); scopes.release(session.owner) }
    }

    /// A project session plus what the navigator shows of it; the data belongs to the session, this only holds its published values and view state.
    public struct OpenProject: Sendable, Identifiable {
        public let session: ProjectSession
        public var url: URL { session.url }
        public var references: [ProjectReference] { session.references }
        /// The project's variant names; their counts come from `variantMatrix`.
        public var variants: [String] { session.variantNames }
        /// Schematic sheet tree from sheet symbols; nil until loaded (the navigator shows a flat list meanwhile).
        public var sheetTree: [SchematicSheetNode]?
        /// Why there are no schematics to compile (no sheet in the project); nil otherwise.
        public var schematicIssue: String?
        /// Why the last compile for the selected variant failed (a sheet that cannot be read or parsed); nil once one
        /// succeeds. `snapshot` then still holds the last good compile, stale (`isStale`).
        public var compileFailure: String?
        /// A document published a version after the shown compile started: the session's next publication for the selected
        /// variant (compiled or failed) has read it (`ProjectSession.documentChanged` always recompiles; an older compile never
        /// publishes after it). Lives and dies with this project session, so a reopened project starts clean.
        public var editsPending = false
        /// The shown compile is older than a failed one: the navigator says so.
        public var isStale: Bool { compileFailure != nil && snapshot != nil }
        /// Placed parts per sheet copy by Base and each variant, from the published compiled project; nil until compiled.
        public var variantMatrix: VariantMatrix?
        /// View state only: nil is Base.
        public var selectedVariant: String?
        /// The session's compiled project for the selected variant with its inputs and identity; nil until compiled.
        public var snapshot: CompiledSnapshot?
        /// The published compiled project; Net Probe reads only this.
        public var compiled: CompiledProject? { snapshot?.compiled }
        /// The compile `highlightedNets` and `netColors` keys were resolved in: a newer one resolves them again.
        public var highlightCompile: CompiledSnapshot.ID?
        /// Net highlight, view state only (never saved, never read from Altium): the transient highlighted nets (one net, or
        /// every member of a probed bus or harness) and colour overrides, keyed by `CompiledProject.netName`, shared by
        /// every viewer of the project.
        public var highlightedNets: Set<String> = []
        public var netColors: [String: SceneColor] = [:]
        /// Bus and harness colour overrides by upper-cased group name (a name, so a recompile needs no re-resolve); schematic viewers only.
        public var groupColors: [String: SceneColor] = [:]
        /// A part picked on a sheet before the compiled project existed, cross-selected once it is published.
        public var pendingPart: (tab: DocumentTab, part: SchematicNodeID)?
        /// The highlighted net when a single one is.
        public var highlightedNet: String? { highlightedNets.count == 1 ? highlightedNets.first : nil }
        public var id: URL { url }
        /// A free document: a file opened on its own, a one-file project shown under Free Documents (no variants).
        public var isDocument: Bool { !isBoardProject && !isLibraryPackage }
        /// A .PrjPcb: the one project kind with variants, parameters, output jobs, BOM and ECOs.
        public var isBoardProject: Bool { url.pathExtension.lowercased() == "prjpcb" }
        /// A .LibPkg: a project of SchLib/PcbLib members that compiles into an IntLib (Compile Integrated Library).
        public var isLibraryPackage: Bool { url.pathExtension.lowercased() == "libpkg" }
        public var name: String { isDocument ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent }
        /// The navigator's Nets section has something to show: nets, their compile in progress or its failure. A lone library
        /// or a project without schematics has none.
        public var showsNets: Bool {
            guard !session.sheets.isEmpty else { return false }
            guard compileFailure == nil, let nets = compiled?.netList else { return true }
            return !(nets.buses.isEmpty && nets.harnesses.isEmpty && nets.power.isEmpty && nets.named.isEmpty)
        }
    }

    /// The window (Mac) and navigation (iPad) title: the active tab's project, never the tab, which the tab strip names. A free
    /// document or catalog has no project: its folder names the window. A template tab is named by its template.
    public var windowTitle: String {
        if let tab = selectedTab, let template = templates[tab] { return template.name }
        guard let url = selectedTab?.project ?? activeProject?.url else { return "Swiftium" }
        if let project = projects.first(where: { $0.url == url }), !project.isDocument { return project.name }
        return url.deletingLastPathComponent().lastPathComponent
    }

    /// Opens a .PrjPcb file, or the first .PrjPcb inside a chosen folder, as an additional project.
    public func openProject(_ url: URL, openedFrom source: URL? = nil) async {
        guard !isLoading, acceptsDocumentActions else { return }
        isLoading = true
        defer { isLoading = false }
        error = nil
        // Scopes started here are leased at once, before any read, by a pending owner (released when this returns: the
        // session's own leases then keep what it reads, else the grant stops).
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(url) { projectScopes.hold(url, for: pending) }
        do {
            await beforeOpening?(url)
            var session = try await ProjectSession.open(url, store: store)
            let file = session.url
            let from = source ?? url
            guard !projects.contains(where: { DocumentStore.locator($0.url.path) == DocumentStore.locator(file.path) }) else {
                RecentDocuments.remember(from, name: file.lastPathComponent, kind: .project, project: from.standardizedFileURL == file.standardizedFileURL ? nil : file.lastPathComponent)
                return
            }
            // A picked .PrjPcb grants only that file: its documents need the folder above them all, from a saved bookmark or a second pick.
            if !session.readable, restoreAccess(for: file, holding: pending) {
                session = try await session.reopened()
            }
            adopt(session)
            RecentDocuments.remember(from, name: file.lastPathComponent, kind: .project, project: from.standardizedFileURL == file.standardizedFileURL ? nil : file.lastPathComponent)
            let opened = OpenProject(session: session)
            await subscribe(to: session)
            projects.append(opened); loadNavigatorNets(of: opened)
            await store.retainProjectEditor(at: file, for: recoveryOwner, outputJobs: session.outputJobs)
            _ = await projectParameterEditor(for: file)
            if !session.readable {
                accessNeeded[file] = session.accessRoot
                // ponytail: lets the first picker finish dismissing (iPadOS); the sidebar's Grant Access button covers a missed prompt.
                #if DEBUG
                // Screenshots: -accessPrompt NO leaves the notice without opening the folder picker.
                let prompts = EditorSettings.store.string(forKey: "accessPrompt") != "NO"
                #else
                let prompts = true
                #endif
                if prompts { Task { try? await Task.sleep(for: .milliseconds(500)); requestAccess(for: file) } }
            }
            Task { await loadHierarchy(of: opened) }
        } catch {
            self.error = "Cannot open project \(url.lastPathComponent): \(error)"
            interruptedSave.offer(error, access: [url]) { [weak self] in await self?.openProject(url, openedFrom: source) }
        }
    }

    /// Edit: the library tab of `entry`'s library, on the item. An IntLib's embedded item opens its embedded library
    /// (`EmbeddedLibrary`: the same editor; Save recompiles the IntLib), the tab holding the IntLib's grant for that save.
    public func editOriginalLibrary(_ entry: CatalogLibraryEntry) async {
        guard ["schlib","pcblib"].contains(entry.source.pathExtension.lowercased()) || entry.embeddedPath != nil else { error = "Only SchLib, PcbLib and IntLib items can be edited."; return }
        guard !isLoading else { error = "Wait for the current file to finish opening, then edit the library."; return }
        var source = entry.source
        if let stream = entry.embeddedPath {
            do { source = try await EmbeddedLibrary.materialize(entry.source, stream: stream, store: store) }
            catch { self.error = "Cannot open \(stream) of \(entry.source.lastPathComponent): \(error)"; return }
        }
        await openDocument(source)
        if entry.embeddedPath != nil, let viewer = libraryViewer(source), startAccess(entry.source) { projectScopes.hold(entry.source, for: viewer.owner, writable: true) }
        if let reason = await showLibraryItem(entry.name, in: source) { libraryViewer(source)?.error = reason }
    }
    private func libraryViewer(_ url: URL) -> LibraryViewer? { libraryViewers.values.first { DocumentStore.locator($0.tab.path) == DocumentStore.locator(url.path) } }
    /// The open library tab of `url` showing its item `name` (case ignored); why not, else nil.
    private func showLibraryItem(_ name: String, in url: URL) async -> String? {
        guard let viewer = libraryViewer(url) else { return error ?? "Cannot open \(url.lastPathComponent)." }
        await viewer.waitUntilLoaded()
        let matches = viewer.items.filter { $0.value.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1, let match = matches.first else { return "The referenced library item changed; select the intended item." }
        show(match.id, of: viewer.tab); await viewer.waitUntilLoaded()
        return nil
    }
    /// Duplicate (POC 2026-11-22): copies catalog `entry` into the SchLib/PcbLib `target` (created when missing) as `name` with
    /// `description`, saves that library and shows the copy in its tab. `access`: the picked file or folder covering `target`.
    /// A target tab with unsaved edits gets the copy unsaved (its own Save keeps the owner's choice). `reveal` false (the picker's
    /// Duplicate, POC 2026-11-22): no tab comes forward; a target not open in a tab is edited and saved through its own session
    /// (`LibraryFile.duplicate`), a target with unsaved edits is refused. Returns the copy's final name (" Copy" added on a clash).
    @discardableResult
    public func duplicateLibraryItem(_ entry: CatalogLibraryEntry, named name: String, description: String, into target: URL, access: URL, reveal: Bool = true) async throws -> String {
        let ext = entry.kind == .symbol ? "schlib" : "pcblib"
        guard target.pathExtension.lowercased() == ext else { throw CommandError.invalidArgument("Choose a .\(entry.kind == .symbol ? "SchLib" : "PcbLib") library.") }
        try LibraryFile.checkInside(target, access)
        guard !isLoading, acceptsDocumentActions else { throw CommandError.refused(reason: "Wait for the current file to finish opening, then duplicate.") }
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(access) { projectScopes.hold(access, for: pending, writable: true) }
        let copy = try await LibraryFile.copy(of: entry, store: store)
        func open() -> LibraryViewer? { libraryViewers.values.first { DocumentStore.locator($0.tab.path) == DocumentStore.locator(target.path) } }
        // A library this call created goes again when a later step fails and its tab holds no copy: no empty file left behind.
        var created = false, done = false
        defer {
            if created, !done, open()?.editState?.dirty != true {
                if let viewer = open() { closeTab(viewer.tab) }
                try? FileManager.default.removeItem(at: target)
            }
        }
        if !FileManager.default.fileExists(atPath: target.path) {
            try await LibraryFile.create(at: target); created = true
            Self.saveBookmark(access, for: target)
        }
        if !reveal, open() == nil {
            let copied = try await LibraryFile.duplicate(copy, named: name, description: description, into: target, store: store, owner: pending)
            done = true; return copied
        }
        if reveal { await openDocument(target) }
        guard let viewer = open() else {
            throw CommandError.refused(reason: error ?? "Cannot open \(target.lastPathComponent).")
        }
        await viewer.waitUntilLoaded()
        guard let session = viewer.session, let dirty = viewer.editState?.dirty else { throw CommandError.refused(reason: viewer.error ?? "Cannot open \(target.lastPathComponent).") }
        // The picker's copy would sit unsaved in a tab the owner does not see.
        if !reveal, dirty { throw CommandError.refused(reason: "Save \(target.lastPathComponent) first.") }
        let item = try await session.copiedItemDraft(copy, named: name, description: description)
        guard await viewer.perform([.add(item)], label: "Duplicate library item"), let id = viewer.editState?.library.order.last else {
            throw CommandError.refused(reason: viewer.error ?? "Cannot add the copy to \(target.lastPathComponent).")
        }
        if reveal { show(id, of: viewer.tab) }
        if !dirty, !(await viewer.save()) { throw CommandError.refused(reason: viewer.error ?? "Cannot save \(target.lastPathComponent).") }
        done = true; return item.name
    }
    /// Bumped by `show`: the navigator reveals the shown item's row (filters cleared, groups expanded), e.g. after Edit Original.
    public private(set) var reveals = 0
    /// A navigator item (or symbol part) row: its library tab comes forward showing that item.
    public func show(_ item: EditableLibraryItemID,part: Int? = nil,of tab: DocumentTab) {
        guard let viewer = libraryViewers[tab] else { return }
        open(tab); viewer.selectedItem = item; reveals += 1
        if let part { viewer.part = part }
    }
    /// Opens a lone SchDoc, PcbDoc (binary or ASCII), SchLib or PcbLib as a one-file project with its tab, through the
    /// same project session, document session, scenes and publications as a project's documents. A document an open
    /// project references opens in that project instead.
    public func openDocument(_ url: URL) async {
        guard !isLoading, acceptsDocumentActions else { return }
        isLoading = true
        defer { isLoading = false }
        await openDocumentWhileLoading(url)
    }

    private func openDocumentWhileLoading(_ url: URL) async {
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(url) { projectScopes.hold(url, for: pending) }
        if ["schlib","pcblib"].contains(url.pathExtension.lowercased()) { pickedLibraryURLs[DocumentStore.locator(url.path)] = url }
        let path = DocumentStore.locator(url.path)
        for project in projects {
            if let tab = project.references.lazy.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { DocumentStore.locator($0.path) == path }) {
                open(tab)
                if project.isDocument, await documentLoaded(tab) { RecentDocuments.remember(url, name: url.lastPathComponent, kind: .document) }
                return
            }
        }
        error = nil
        do {
            var session = try await ProjectSession.open(document: url.standardizedFileURL, store: store)
            // A file grant does not cover its folder (a SchDoc's linked images): a saved folder bookmark does.
            if !session.readable, restoreAccess(for: session.url, holding: pending) {
                session = try await session.reopened()
            }
            adopt(session)
            let opened = OpenProject(session: session)
            await subscribe(to: session)
            projects.append(opened); loadNavigatorNets(of: opened)
            Task { await loadHierarchy(of: opened) }
            if let tab = session.references.first.flatMap({ DocumentTab(project: session.url, reference: $0) }) {
                open(tab)
                if await documentLoaded(tab) { RecentDocuments.remember(url, name: url.lastPathComponent, kind: .document) }
            }
            if !session.readable, session.url.pathExtension.lowercased() == "schdoc" {
                Task { await askForImageFolder(of: session) }
            }
        } catch {
            self.error = "Cannot open \(url.lastPathComponent): \(error)"
        }
    }

    /// A free document becomes recent only after its viewer has loaded it, while the picked grant is still held.
    private func documentLoaded(_ tab: DocumentTab) async -> Bool {
        if let viewer = libraryViewers[tab] {
            await viewer.waitUntilLoaded()
            return libraryViewers[tab] === viewer && !viewer.isClosed && viewer.session != nil
        }
        if let viewer = viewers[tab] {
            await viewer.waitUntilLoaded()
            return viewers[tab] === viewer && viewer.scene != nil
        }
        if let viewer = pcbViewers[tab] {
            await viewer.waitUntilLoaded()
            return pcbViewers[tab] === viewer && viewer.board != nil
        }
        if let load = tableLoads[tab] { await load.task.value }
        if tab.kind == .bom, case .success?? = boms[tab] { return tabs.contains(tab) }
        if tab.kind == .outjob, case .success?? = outputInspections[tab] { return tabs.contains(tab) }
        return false
    }

    /// A lone SchDoc whose linked images cannot be read without its folder: the navigator offers Grant Access (the
    /// project folder flow), which reopens it with the folder's access.
    private func askForImageFolder(of session: ProjectSession) async {
        guard let sheet = try? await session.sheetScene(at: session.url.path, variant: nil),
              !sheet.schematic.imageProblems.isEmpty, projects.contains(where: { $0.session === session }) else { return }
        accessNeeded[session.url] = session.accessRoot
    }

    public var navigatorSearchRequest = 0
    public var navigatorSearchFocused = false
    public func find() {
        if probe != nil { probeFindRequest += 1; return }
        if canFindSimilar { beginFindSimilar() }
        if findSimilar == nil { navigatorSearchRequest += 1 }
    }

    // MARK: Open Recent

    /// Reopens a recent document, including folder grants and stale bookmarks.
    private func restoreFile(_ file: RecentDocuments.Entry) async -> Bool {
        guard !isLoading, acceptsDocumentActions else { return false }
        guard let url = try? SecurityScopedAccess.platform.resolve(file.bookmark).url else { return false }
        let pending = DocumentStore.Owner.make()
        if startAccess(url) { projectScopes.hold(url, for: pending) }
        defer { projectScopes.release(pending) }
        let opened = projects.count, before = Set(catalogs.keys)
        if let name = file.project { await openProject(url.appending(path: name), openedFrom: url) }
        else { await openFile(url) }
        // A catalog whose load failed leaves its tab behind: removed, and named like a missing file.
        for (tab, catalog) in catalogs where !before.contains(tab) && (catalog.isClosed || catalog.error != nil) { catalogs[tab] = nil; removeTab(tab) }
        let target = file.project.map { url.appending(path: $0) } ?? url
        if let project = projects.first(where: { DocumentStore.locator($0.url.path) == DocumentStore.locator(target.path) }), project.isDocument,
           let tab = project.references.first.flatMap({ DocumentTab(project: project.url, reference: $0) }) { return await documentLoaded(tab) }
        return projects.count > opened || projects.contains { DocumentStore.locator($0.url.path) == DocumentStore.locator(target.path) } ||
            catalogs.values.contains { DocumentStore.locator($0.pickedURL.path) == DocumentStore.locator(url.path) && !$0.isClosed && $0.error == nil }
    }

    public func openRecent(_ entry: RecentDocuments.Entry) async {
        guard !isLoading, acceptsDocumentActions else { return }
        if await restoreFile(entry) {
            if let resolved = entry.resolved(), resolved.standardizedFileURL.path != entry.path { RecentDocuments.remove(entry) }
        } else { error = "Not reopened (moved, deleted or not accessible): " + entry.name }
    }

    /// Launch arguments open files (DEBUG screenshots and UI tests): the recent documents are not written. Tests set
    /// `launchOpensFilesOverride`.
    @TaskLocal public static var launchOpensFilesOverride: Bool?
    public static var launchOpensFiles: Bool {
        launchOpensFilesOverride ?? (["openProject", "openCatalog", "openTemplate"].contains { EditorSettings.store.object(forKey: $0) != nil } || ProcessInfo.processInfo.arguments.contains("UITEST_PCB_DEMO"))
    }

    // MARK: Project folder access (sandbox)

    /// Folders each project still needs, by project file; the navigator shows a Grant Access notice for these.
    public private(set) var accessNeeded: [URL: URL] = [:]
    /// The project the folder picker grants access for; nil when the picker opens projects. Kept after dismissal so its result can be routed.
    public var accessTarget: URL?
    /// The folder Save needs and cannot write (a picked file alone, or a read-only grant): the shell's picker asks for it.
    public var saveAccessFolder: URL?
    @ObservationIgnored fileprivate var saveAccessRequest: (project: URL, save: @MainActor () -> Void)?
    public var choosingAccess = false
    /// Why the last chosen folder was refused, shown in the picker (macOS) and the notice.
    public private(set) var accessIssue: String?

    public func requestAccess(for project: URL) {
        guard accessNeeded[project] != nil else { return }
        accessTarget = project
        choosingAccess = true
    }

    /// Adopts a picked folder when it makes the project's documents readable; remembers it and reloads the project's documents.
    public func grantAccess(_ folder: URL, for project: URL) async {
        guard !isLoading, !preparingClose, acceptsDocumentActions,
              let root = accessNeeded[project], let old = projects.first(where: { $0.url == project }) else { return }
        isLoading = true
        defer { isLoading = false }
        // Leased at once, before the reread: every open owner it covers (other windows too) leases it from now on.
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        // A fresh pick is read-write: held as a writer, so it replaces a restored read-only grant instead of being dropped.
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        await beforeOpening?(project)
        guard let session = try? await old.session.reopened(), session.readable else {
            accessIssue = "“\(folder.lastPathComponent)” does not contain “\(root.lastPathComponent)” (\(root.path)). Choose that folder or one that contains it."
            Task { try? await Task.sleep(for: .milliseconds(500)); requestAccess(for: project) }
            return
        }
        await session.display(DisplaySettings.theme); await session.useMaskDefaults(solder: EditorSettings.solder(), paste: EditorSettings.paste())
        let publications = await session.publications()
        // Only replace the session this grant was asked for; install its subscription and replacement without suspending.
        guard acceptsDocumentActions, let index = projects.firstIndex(where: { $0.session === old.session }) else { await session.close(); return }
        adopt(session)
        Self.saveBookmark(folder, for: project)
        accessNeeded[project] = nil; accessIssue = nil
        var opened = OpenProject(session: session)
        opened.selectedVariant = session.retainedVariant(old.selectedVariant, from: old.session); opened.highlightedNets = old.highlightedNets; opened.netColors = old.netColors; opened.groupColors = old.groupColors
        follow(session, publications)
        projects[index] = opened; loadNavigatorNets(of: opened)
        await store.retainProjectEditor(at: project, for: recoveryOwner, outputJobs: session.outputJobs)
        // The replaced session leaves the store, then drops its leases (the new one leases the same grants and the new folder).
        // Its edited sheets are held by the new session first, so they stay in the store.
        for path in await old.session.editedSheets() { _ = try? await session.sheetEditor(at: path) }
        await old.session.close(); projectScopes.release(old.session.owner)
        // Linked images only load while parsing: sheets that could not read theirs are read again, for every owner.
        await session.retryLinkedResources()
        // Reload what already failed for permission: open tabs, then the hierarchy and the compiled project.
        for tab in tabs where tab.project == project {
            switch tab.kind {
            case .schematic: if let viewer = viewers[tab] { reload(viewer) }
            case .pcb:
                pcbViewers[tab]?.cancel()
                let viewer = PcbViewer(tab: tab, project: session); viewer.interruptedSave = interruptedSave
                viewer.editor.constraints = pcbViewers[tab]?.editor.constraints; pcbViewers[tab] = viewer; wireProbe(viewer.controls, tab: tab)
                wireCrossSelect(viewer)
            case .library: libraryViewers[tab]?.cancel(); libraryViewers[tab] = LibraryViewer(tab:tab,project:session,pickedURL:pickedLibraryURLs[DocumentStore.locator(tab.path)],store:store,scopes:projectScopes,settings:librarySettings,interruptedSave:interruptedSave)
            case .variants: break
            default: loadTable(tab)
            }
        }
        applyNetStyle(to: project)
        await loadHierarchy(of: opened)
    }

    private static let bookmarksKey = "projectFolderBookmarks"

    /// Saves a folder bookmark keyed by project path, writable when the grant allows it (a picked folder does: the app's
    /// user-selected files are read-write), so a relaunch keeps saving without asking again; call while the folder is accessed.
    public static func saveBookmark(_ folder: URL, for project: URL) {
        guard let data = (try? SecurityScopedAccess.platform.bookmark(folder, writable: true)) ?? (try? SecurityScopedAccess.platform.bookmark(folder, writable: false)) else { return }
        var bookmarks = EditorSettings.store.dictionary(forKey: bookmarksKey) ?? [:]
        bookmarks[project.path] = data
        EditorSettings.store.set(bookmarks, forKey: bookmarksKey)
    }

    /// Starts access to the project's saved folder, refreshing a stale bookmark, and leases it at once to `owner` (an open in
    /// progress); false without one. The caller re-checks readability.
    private func restoreAccess(for project: URL, holding owner: DocumentStore.Owner) -> Bool {
        guard let data = EditorSettings.store.dictionary(forKey: Self.bookmarksKey)?[project.path] as? Data else { return false }
        guard case let (folder, stale)? = try? SecurityScopedAccess.platform.resolve(data),
              SecurityScopedAccess.platform.start(folder) else { return false }
        // An older read-only bookmark stays a reader: the first Save asks for the folder once (`saveNeedingAccess`).
        projectScopes.hold(folder, for: owner, writable: SafeWrite.canCreateFiles(in: folder))
        if stale { Self.saveBookmark(folder, for: project) }
        return true
    }

    /// Starts a picked URL's security-scoped access (tests replace it).
    @ObservationIgnored public var startAccess: @MainActor (URL) -> Bool = { SecurityScopedAccess.platform.start($0) }
    /// Tests: pauses background hierarchy/compile while the previous publication stays visible.
    @ObservationIgnored public var beforeProjectCompile: (@MainActor () async -> Void)?
    /// Tests: pauses a refresh after it captures its project and editor snapshots.
    @ObservationIgnored public var beforeProjectRefresh: (@MainActor () async -> Void)?
    /// Tests: pauses project opening, access reopening or library creation after scopes are leased, before file I/O.
    @ObservationIgnored public var beforeOpening: (@MainActor (URL) async -> Void)?

    /// Records what the session reads (its access root, file and references) as the owner's dependencies: it leases every
    /// grant covering them, now and any granted later.
    private func adopt(_ session: ProjectSession) {
        // The documents it references may sit under a narrower grant (a nested folder, a referenced file) than its folder.
        for path in [session.accessRoot.path, session.url.path] + session.references.flatMap(\.candidates) {
            projectScopes.share(covering: path, for: session.owner)
        }
    }

    /// Publishes the session's sheet tree to the navigator, then has the session compile (nets, parts and variants follow
    /// from the published compiled project).
    private func loadHierarchy(of project: OpenProject) async {
        if project.isDocument, ["bomdoc", "outjob"].contains(project.url.pathExtension.lowercased()) { return }
        await beforeProjectCompile?()
        var tree: [SchematicSheetNode]?, issue: String?, failure: String?
        if project.session.sheets.isEmpty {
            issue = "No schematic found in this project."
        } else {
            do { tree = try await project.session.hierarchy() } catch { failure = "\(error)"; interruptedSave.offer(error) }
        }
        // The project may have been replaced (access granted) meanwhile; publish only to the session that computed it.
        guard let index = projects.firstIndex(where: { $0.session === project.session }) else { return }
        projects[index].sheetTree = tree
        projects[index].schematicIssue = issue
        if let failure { projects[index].compileFailure = failure }
        // The session compiles for the selected variant and publishes it (then again after every edit).
        await project.session.select(variant: projects[index].selectedVariant)
    }

    /// Each project's subscription to its session's publications and background scene build; cancelled with the view model
    /// (a window closing), which releases the sessions.
    @ObservationIgnored public let background = OwnedTasks()

    /// Follows the project session: a document's new version reloads its open tabs; a compiled project replaces the
    /// published one and reloads the project's sheet tabs (a copy's designators come from it). View state is kept. Called
    /// before the project is shown (tabs, compile), so the stream is registered before any state is read from the session.
    private func subscribe(to session: ProjectSession) async {
        await session.display(DisplaySettings.theme); await session.useMaskDefaults(solder: EditorSettings.solder(), paste: EditorSettings.paste())
        follow(session, await session.publications())
    }

    /// Settings > Display changed the schematic theme: every project builds its sheets with it, and the open sheets, symbols
    /// and catalog previews are drawn again (PCB canvases read the palette themselves).
    public func display(_ theme: SchematicTheme) {
        let sessions = projects.map(\.session)
        Task {
            for session in sessions { await session.display(theme) }
            for viewer in viewers.values { reload(viewer) }
        }
        for library in libraryViewers.values { library.redraw() }
        for catalog in catalogs.values { catalog.preview.redraw() }
    }

    /// Settings > Editor changed the default mask expansions (G2): every project's boards take them where no rule applies, and
    /// the open boards and footprints are drawn again.
    public func maskDefaultsChanged() {
        let sessions = projects.map(\.session), solder = EditorSettings.solder(), paste = EditorSettings.paste()
        Task {
            for session in sessions { await session.useMaskDefaults(solder: solder, paste: paste) }
            for viewer in pcbViewers.values { viewer.load() }
        }
        for library in libraryViewers.values where !library.isSchematic { library.redraw(pcb: true) }
    }

    /// Installs the subscription task for a session's publication stream (replacing the project's previous one).
    private func follow(_ session: ProjectSession, _ publications: AsyncStream<ProjectSession.Publication>) {
        background.replace("subscription " + session.url.path, with: Task { [weak self] in
            for await publication in publications {
                guard let self else { return }
                guard projects.contains(where: { $0.session === session }) else { continue }
                switch publication {
                case let .version(path, _):
                    if let index = projects.firstIndex(where: { $0.session === session }) { projects[index].editsPending = true }
                    for viewer in viewers.values where viewer.tab.project == session.url && viewer.tab.path == path { reload(viewer) }
                    for viewer in pcbViewers.values where viewer.tab.project == session.url && viewer.tab.path == path { viewer.load() }
                    for job in outputs.values where job.tab.project == session.url { job.refreshStatus() }
                case let .compiled(snapshot, matrix, variant):
                    publish(snapshot, matrix, variant: variant, of: session)
                case let .compileFailed(error, variant):
                    // The last good compile stays shown, marked stale, with the reason.
                    if let index = projects.firstIndex(where: { $0.session === session }), projects[index].selectedVariant == variant {
                        projects[index].compileFailure = "\(error)"; projects[index].editsPending = false
                        interruptedSave.offer(error)
                    }
                }
            }
        })
    }

    /// Publishes the compiled project for the selected variant, then builds every sheet and PCB scene at low priority so
    /// Net Probe tiles and new tabs find them shared.
    private func publish(_ snapshot: CompiledSnapshot, _ matrix: VariantMatrix, variant: String?, of session: ProjectSession) {
        guard let index = projects.firstIndex(where: { $0.session === session }), projects[index].selectedVariant == variant else { return }
        let span = Perf.begin("project.publish"); defer { span.end() }
        let compiled = snapshot.compiled
        projects[index].snapshot = snapshot
        projects[index].compileFailure = nil; projects[index].editsPending = false
        projects[index].variantMatrix = matrix
        // Navigation reads the same elaboration as the compile.
        projects[index].sheetTree = SchematicSheetNode.hierarchy(compiled.graph, files: session.sheets)
        resolveAgain(index)
        for tab in boms.keys where tab.project == session.url { joinBom(tab) }
        for viewer in viewers.values where viewer.tab.project == session.url { reload(viewer) }
        applyNetStyle(to: session.url)
        applyCrossSelection(to: session.url)
        if let pending = projects[index].pendingPart, let instance = Self.instance(of: pending.tab, in: compiled) {
            let key = compiled.pcbComponent(ofPart: pending.part, sheet: pending.tab.file, instance: instance)
            crossSelect(key.map { CrossSelection(uniqueID: $0.uniqueID, designator: $0.designator, fromPCB: false, compile: snapshot.id, source: pending.tab) },
                        from: pending.tab)
        }
        // The open documents' scenes (evicted ones stay closed), then their eviction once idle.
        let url = session.url
        background.replace("warm-up " + url.path, with: Task.detached(priority: .utility) { [weak self] in
            await session.warmUp(variant: variant)
            if !Task.isCancelled { await self?.scheduleEviction(of: url) }
        })
    }

    /// What the project's view state took from an older compile, resolved in the published one: highlight and colour keys
    /// (by name and anchor), the open Net Probe (probed again: its tiles index that compile's sheet instances) and a part
    /// cross-selected on a sheet (its PCB component looked up again from the sheet's selection).
    private func resolveAgain(_ index: Int) {
        guard let snapshot = projects[index].snapshot else { return }
        let compiled = snapshot.compiled
        if !snapshot.isCurrent(projects[index].highlightCompile) {
            // A highlight whose net is gone is dropped; colour overrides stay (an undo brings their net back).
            projects[index].highlightedNets = Set(projects[index].highlightedNets.compactMap { compiled.netName($0) })
            projects[index].netColors = Dictionary(projects[index].netColors.map { (compiled.netName($0.key) ?? $0.key, $0.value) }) { kept, _ in kept }
            projects[index].highlightCompile = snapshot.id
        }
        if let state = probe, state.project == projects[index].url, !snapshot.isCurrent(state.compile) {
            let variant = projects[index].selectedVariant
            background.replace("probe-refresh", with: Task { [weak self] in
                let result = try? await cancellableDetached { state.query(compiled) }
                guard !Task.isCancelled, let self, probe?.id == state.id,
                      projects.first(where: { $0.url == state.project })?.snapshot?.id == snapshot.id else { return }
                probe = result.map { ProbeState(id: state.id, project: state.project, variant: variant, probe: $0,
                    requested: state.requested, compile: snapshot.id, query: state.query, bomLines: state.bomLines) }
            })
        }
        if let cross = crossSelections[projects[index].url], cross.bom != nil, !snapshot.isCurrent(cross.compile) {
            crossSelections[projects[index].url] = nil
            for (tab, viewer) in viewers where tab.project == projects[index].url { viewer.mirror([]) }
            for (tab, viewer) in pcbViewers where tab.project == projects[index].url { viewer.mirror(nil) }
        }
        if let cross = crossSelections[projects[index].url], !cross.fromPCB, !snapshot.isCurrent(cross.compile), let tab = cross.source, let viewer = viewers[tab] {
            crossSelect(selection(of: viewer, in: snapshot), from: tab)
        }
    }

    public var pcbNavigation: PCBComponentNavigationRequest?
    public var locatingPCBComponent = false
    @ObservationIgnored public var pcbNavigationTask: Task<Void, Never>?
    @ObservationIgnored public var pcbNavigationRun: UUID?

    // MARK: Net Probe

    /// The open Net Probe modal.
    public struct ProbeState: Identifiable, Sendable {
        public var id = UUID()
        public let project: URL
        public let variant: String?
        public let probe: NetProbe
        /// When the probe was requested, for the modal open time (data and first tiles).
        public let requested: ContinuousClock.Instant
        /// The compile `probe` comes from (its tiles' sheet instances are that compile's), and the query that probes again.
        public let compile: CompiledSnapshot.ID?
        public let query: @Sendable (CompiledProject) -> NetProbe?
        /// The BOM line numbers a component probe was opened from (empty otherwise).
        public var bomLines: [Int] = []
        public init(id: UUID = UUID(), project: URL, variant: String?, probe: NetProbe, requested: ContinuousClock.Instant, compile: CompiledSnapshot.ID?,
                    query: @escaping @Sendable (CompiledProject) -> NetProbe?, bomLines: [Int] = []) {
            self.id = id; self.project = project; self.variant = variant; self.probe = probe; self.requested = requested; self.compile = compile
            self.query = query; self.bomLines = bomLines
        }
    }
    /// Cmd-F while the probe is open focuses its Find column.
    public var probeFindRequest = 0
    /// The BOM tab's selected lines (the window's one BOM table selection), for Show in Design… from menus.
    @ObservationIgnored public let bomSelection = BomSelection()
    /// The BOM tab's filter and row selection mode, shared by the window toolbar and the table.
    @ObservationIgnored public let bomView = BomViewState()
    /// The BOM tab's authoring model (DF-1145); a save re-reads the tab.
    /// One model per tab, so Edit > Undo reaches it and its session history (`DocumentStore.bomDocEditor`) lives as long as the tab.
    public func bomEditModel(for tab: DocumentTab) -> BomDocEditModel {
        if let model = bomEdits[tab] { return model }
        let model = BomDocEditModel(url: URL(filePath: tab.path), store: store) { [weak self] in self?.loadTable(tab) }
        bomEdits[tab] = model
        return model
    }
    @ObservationIgnored public private(set) var bomEdits: [DocumentTab: BomDocEditModel] = [:]
    public var probe: ProbeState? { didSet {
        if probe == nil {
            background.replace("probe-open", with: nil)
            background.replace("probe-refresh", with: nil)
            if let closed = oldValue { scheduleEviction(of: closed.project) }
        }
    } }
    /// Tile images by `NetProbe.tileKey` (scene version and variant, net, tile, pixel size), the most recently shown
    /// `tileLimit` bytes (64 MB by default).
    @ObservationIgnored public private(set) var tileImages = ByteLRU<String, CGImage>(limit: 64 << 20)
    public var tileLimit: Int { get { tileImages.limit } set { tileImages = ByteLRU(limit: newValue) } }
    @ObservationIgnored private var tilesShown = 0

    /// Opens the Net Probe modal for a net of the last (or given) project; nothing when the name is on no net.
    public func probe(net name: String, in projectURL: URL? = nil) {
        show(probing: { $0.probe(net: name) }, in: projectURL, else: "No net named \(name.prefix { $0 != "\u{1F}" })")
    }

    /// Opens the Net Probe modal for every member net of a bus or harness (as the navigator names it).
    public func probe(group name: String, in projectURL: URL) {
        show(probing: { $0.probe(group: name) }, in: projectURL, else: "No member nets found for \(name)")
    }

    /// Opens the Net Probe modal for a PCB net class or differential pair (its member nets merged, as a bus).
    public func probe(nets names: [String], named name: String, in projectURL: URL) {
        show(probing: { $0.probe(nets: names, named: name) }, in: projectURL, else: "No compiled member nets for \(name)")
    }

    /// The cluster's Probe Net for a selected net object: on a sheet the object's own net in this tab's copy (a sheet-local net
    /// is not another sheet's of the same name), else the net or the bus or harness `name` names.
    public func probe(object: SchematicNodeID?, net name: String, on tab: DocumentTab) {
        let copy = tab.copy?.path, file = tab.file
        show(probing: { compiled in
            object.flatMap { compiled.probe(object: $0, sheet: file, instance: copy.flatMap { compiled.instance(copy: $0, sheet: file) }) }
                ?? compiled.probe(net: name) ?? compiled.probe(group: name)
        }, in: tab.project, else: "No net named \(name)")
    }

    /// Opens the Design Probe for physical references (Q6): their sheet instances and PCB sides.
    public func probe(parts references: [String], in projectURL: URL? = nil, bomLines: [Int] = []) {
        show(probing: { $0.probe(parts: references) }, in: projectURL, else: "Nothing placed for " + (references.isEmpty ? "this selection" : references.joined(separator: ", ")),
             bomLines: bomLines)
    }

    /// The Design Probe for the active tab's selection (BOM lines, sheet parts, a PCB component); nil when it has none.
    public var selectionReferences: (references: [String], project: URL, bom: Bool)? {
        guard let tab = selectedTab, let compiled = projects.first(where: { $0.url == tab.project })?.compiled else { return nil }
        if tab.kind == .bom { return bomSelection.ids.isEmpty ? nil : ([], tab.project, true) }
        var references: [String] = []
        if let viewer = viewers[tab] {
            let parts = Set(viewer.selectedParts)
            references = compiled.components.filter { parts.contains($0.id) && (viewer.instance == nil || $0.instance == viewer.instance) }.map(\.reference)
        } else if case .parts(let parts)? = pcbDesignTarget(on: tab) {
            references = parts
        }
        return references.isEmpty ? nil : (Array(Set(references)).sorted(by: CompiledProject.natural), tab.project, false)
    }
    /// Why navigating from the project's published compile would use stale parts or fitting: none yet, the last compile
    /// failed (the published one is older), it is of another variant than the selected one (the new compile is running), or
    /// a compiled sheet or PCB was edited since; nil when it is current.
    public func compileRefusal(_ project: URL) -> String? {
        guard let open = projects.first(where: { $0.url == project }), let snapshot = open.snapshot else { return "The design is not compiled yet." }
        if let failure = open.compileFailure { return "The last compile failed: \(failure)" }
        if snapshot.variant != open.selectedVariant { return "The design is compiling the selected variant." }
        if open.editsPending { return "The design is compiling the latest edits." }
        return nil
    }

    /// A PCB tab's selection as Show in Design resolves it in the project's published compile (nil: nothing selected). Only
    /// the compiled board resolves: the tab must show the compile's main PCB, the same document and version, else its IDs
    /// and net names could name another board's objects.
    public func pcbDesignTarget(on tab: DocumentTab) -> PcbViewer.DesignTarget? {
        guard let viewer = pcbViewers[tab], !viewer.selection.isEmpty, let board = viewer.model else { return nil }
        if let refusal = compileRefusal(tab.project) { return .unavailable(refusal) }
        guard let snapshot = projects.first(where: { $0.url == tab.project })?.snapshot else { return nil }
        guard let input = snapshot.pcb, input.path == tab.path else {
            return .unavailable("Only the project's compiled PCB" + (snapshot.pcb.map { " (\(URL(filePath: $0.path).lastPathComponent))" } ?? "") + " resolves to the design.")
        }
        guard input.document == board.document, input.version == viewer.board?.version else {
            return .unavailable("The design is compiling this board's latest version.")
        }
        return PcbViewer.designTarget(viewer.selection, in: board, compiled: snapshot.compiled)
    }
    /// Show in Design… is enabled (BOM lines, sheet parts, a PCB selection of components or nets).
    public var canShowSelectionInDesign: Bool {
        if selectionReferences != nil { return true }
        if let tab = selectedTab, case .nets? = pcbDesignTarget(on: tab) { return true }
        return false
    }
    /// Why Show in Design… is disabled for the PCB selection (nil elsewhere).
    public var showInDesignRefusal: String? {
        guard let tab = selectedTab, case .unavailable(let reason)? = pcbDesignTarget(on: tab) else { return nil }
        return reason
    }
    /// Show in Design… (menu bar, BOM rows, canvas context menus, the action cluster).
    public func showSelectionInDesign() {
        guard let tab = selectedTab else { return }
        if case .nets(let names)? = pcbDesignTarget(on: tab) {
            if names.count == 1 { probe(net: names[0], in: tab.project) } else { probe(nets: names, named: names.joined(separator: ", "), in: tab.project) }
            return
        }
        guard let found = selectionReferences else { return }
        if found.bom { revealBOM(bomSelection.ids, in: tab, action: .probe) } else { probe(parts: found.references, in: found.project) }
    }

    /// Opens the modal for what the last (or given) project's compiled project answers; `missing` is shown when nothing.
    private func show(probing query: @escaping @Sendable (CompiledProject) -> NetProbe?, in projectURL: URL?, else missing: String, bomLines: [Int] = []) {
        guard let project = projects.last(where: { projectURL == nil || $0.url == projectURL }), let snapshot = project.snapshot else { return }
        let requested = ContinuousClock.now
        let session = project.session
        background.replace("probe-open", with: Task { [weak self] in
            do {
                let result = try await cancellableDetached { query(snapshot.compiled) }
                guard !Task.isCancelled, let self,
                      let current = projects.first(where: { $0.url == project.url }), current.session === session,
                      current.snapshot?.id == snapshot.id else { return }
                guard let result else { error = missing; return }
                tilesShown = 0
                probe = ProbeState(project: project.url, variant: project.selectedVariant, probe: result, requested: requested, compile: snapshot.id, query: query,
                                   bomLines: bomLines)
            } catch is CancellationError {
            } catch { self?.error = String(describing: error) }
        })
    }

    /// The sheet object each sheet tab's last canvas probe found, with its net key: Probe opens it on the tab's copy, or on
    /// a file tab of a sheet placed several times in every copy (`CompiledProject.probe(object:sheet:instance:)`).
    @ObservationIgnored private var probedObjects: [DocumentTab: (object: SchematicNodeID, key: String)] = [:]

    /// Option-click or the long-press menu's Probe Net on a canvas, for the net `netAt` named there.
    private func probeCanvas(_ tab: DocumentTab, net name: String) {
        if let found = probedObjects[tab], found.key == name {
            // The copy by its path, so the query names it in any compile.
            let copy = tab.copy?.path
            show(probing: { compiled in compiled.probe(object: found.object, sheet: tab.file, instance: copy.flatMap { compiled.instance(copy: $0, sheet: tab.file) }) },
                 in: tab.project, else: "No net named \(name)")
        } else { probe(net: name, in: tab.project) }
    }

    /// A tile's image, rendered off the main actor from the shared scene and cached.
    public func image(for tile: NetProbe.Tile, of state: ProbeState, width: Int, height: Int) async -> CGImage? {
        guard let session = projects.first(where: { $0.url == state.project })?.session else { return nil }
        // The theme now, not when `display(_:)` reaches the session: a tile redrawn on a settings change gets the new one.
        let palette = DisplaySettings.palette, theme = DisplaySettings.theme, paper = theme.paper
        await session.display(theme)
        guard let scene = try? await session.scene(for: tile, variant: state.variant) else { return nil }
        let key = state.probe.tileKey(scene: scene.key + "|" + palette.rawValue, tile: tile.id, width: width, height: height)
        if let cached = tileImages[key] { return cached }
        guard let draw = Self.tileRenderer else { return nil }
        let image = await Task.detached(priority: .userInitiated) { draw(scene.scene, tile, width, height, palette, paper) }.value
        if let image { tileImages.insert(image, for: key, bytes: image.bytesPerRow * image.height) }
        #if DEBUG
        tilesShown += 1
        if tilesShown == min(8, state.probe.tiles.count), probe?.id == state.id {
            print(String(format: "NetProbe %@: %d tiles, first %d shown after %.1f ms", state.probe.net, state.probe.tiles.count, tilesShown,
                         CompiledProject.ms(since: state.requested)))
        }
        #endif
        return image
    }

    /// The Find column's matches (Q9) for a probe's tiles, from the cached index of the probe's compile.
    public func probeMatches(_ query: ProbeSearch.Query, of state: ProbeState) async throws -> ProbeSearch.Result? {
        guard let project = projects.first(where: { $0.url == state.project }), let snapshot = project.snapshot, let compile = state.compile,
              snapshot.isCurrent(compile) else { return nil }
        let index = try await project.session.probeSearchIndex(for: snapshot)
        let result = try await Self.matching(index, query, tiles: state.probe.tiles, snapshot: compile)
        // A compile published meanwhile names other instances: the probe follows it and searches again.
        guard projects.first(where: { $0.url == state.project })?.snapshot?.isCurrent(compile) == true else { throw ProbeSearch.Error.staleSnapshot }
        return result
    }

    /// The index scan on a worker (it is synchronous and grows with the project), cancelled with the caller.
    public nonisolated static func matching(_ index: ProbeSearch.Index, _ query: ProbeSearch.Query, tiles: [NetProbe.Tile],
                                     snapshot: CompiledSnapshot.ID) async throws -> ProbeSearch.Result {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) { try index.matches(query, tiles: tiles, snapshot: snapshot) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Return in the Find column: the current query's matches (searched now when the shown ones are older, as during the
    /// debounce), then selected.
    public func submitProbeFind(_ find: ProbeFind, of state: ProbeState) async {
        let key = find.key(state.compile)
        if find.shown != key {
            guard !key.query.text.isEmpty, let result = try? await probeMatches(key.query, of: state), find.key(state.compile) == key else { return }
            find.show(result, tiles: state.probe.tiles, key: key)
        }
        guard probe?.id == state.id, let tiles = find.tiles else { return }
        selectProbeMatches(tiles, elsewhere: find.others, of: state)
    }

    /// The PCB components whose artwork holds any of these primitives, for cross-selection.
    private func pcbComponents(owning primitives: Set<PrimitiveRef>, in compiled: CompiledProject) -> [BomTable.DesignSelection.Component] {
        guard let pcb = compiled.pcb, !primitives.isEmpty else { return [] }
        // ponytail: components without a unique ID are not reachable from their primitives (PCBSide keys them by slot).
        return pcb.components.filter { !$0.uniqueID.isEmpty && pcb.componentPrimitives[$0.uniqueID]?.contains(where: primitives.contains) == true }
            .map { .init(uniqueID: $0.uniqueID, designator: $0.designator) }
    }

    /// Return in the Find column: selects every match in its tab (as Find Similar applies), opening the first match's sheet
    /// and reusing tabs already open; PCB matches select their components through cross-selection. Closes the modal.
    /// Matches on no tile (`elsewhere`) follow the same rules after the tiles'.
    public func selectProbeMatches(_ matches: [String: [ProbeSearch.Match]], elsewhere: [ProbeFind.Other] = [], of state: ProbeState, dismiss: Bool = true) {
        guard let snapshot = projects.first(where: { $0.url == state.project })?.snapshot, snapshot.isCurrent(state.compile) else { return }
        if dismiss { probe = nil }
        var first: DocumentTab?, primitives = Set<PrimitiveRef>()
        let groups = state.probe.tiles.map { (instance: $0.kind == .sheet ? $0.instance : nil, sheet: $0.kind == .sheet, found: matches[$0.id] ?? []) }
            + elsewhere.map { (instance: $0.instance, sheet: $0.instance != nil, found: $0.matches) }
        for group in groups where !group.found.isEmpty {
            guard group.sheet else { primitives.formUnion(group.found.compactMap(\.object.pcb)); continue }
            guard let tab = group.instance.flatMap({ sheetTab(instance: $0, in: state.project) }), first == nil || tabs.contains(tab) else { continue }
            if first == nil { open(tab); first = tab }
            viewers[tab]?.applyFindSimilar(Set(group.found.compactMap(\.object.schematic)), select: true, clear: true, zoom: false, mask: false)
        }
        let components = pcbComponents(owning: primitives, in: snapshot.compiled)
        if !components.isEmpty {
            let main = projects.first { $0.url == state.project }?.session.mainPCB?.path
            if first == nil, let tab = projects.first(where: { $0.url == state.project })?.references.lazy
                .compactMap({ DocumentTab(project: state.project, reference: $0) }).first(where: { $0.kind == .pcb && $0.path == main }) {
                open(tab); first = tab
            }
            for (tab, viewer) in pcbViewers where tab.project == state.project { viewer.mirror(components: components) }
        }
        if let first { selectedTab = first }
    }

    /// Closes the modal, highlights the net (a bus or harness: all its members) project-wide and shows the tile's sheet or
    /// PCB layer zoomed to it. A component probe selects its parts there instead.
    public func focus(_ tile: NetProbe.Tile, of state: ProbeState) {
        // A tile of an older compile indexes that compile's instances: the current probe's tile of the same title instead.
        var tile = tile
        if let snapshot = projects.first(where: { $0.url == state.project })?.snapshot, !snapshot.isCurrent(state.compile) {
            guard let again = state.query(snapshot.compiled)?.tiles.first(where: { $0.title == tile.title }) else { probe = nil; return }
            tile = again
        }
        probe = nil
        let parts = !state.probe.components.isEmpty
        if !parts { highlight(nets: state.probe.memberKeys.isEmpty ? [state.probe.key] : state.probe.memberKeys, in: state.project) }
        let compiled = projects.first { $0.url == state.project }?.compiled
        let tabs = projects.first { $0.url == state.project }?.references.lazy.compactMap { DocumentTab(project: state.project, reference: $0) }
        switch tile.kind {
        case .sheet:
            guard let tab = tile.instance.flatMap({ sheetTab(instance: $0, in: state.project) })
                    ?? tile.sheet.flatMap({ sheetTab(named: $0, in: state.project) }) else { return }
            open(tab)
            if parts, let compiled {
                let references = Set(state.probe.components)
                viewers[tab]?.reveal(parts: compiled.components.filter { $0.instance == tile.instance && references.contains($0.reference) }.map(\.id))
            } else { viewers[tab]?.showProbe() }
        case .layer:
            let main = projects.first { $0.url == state.project }?.session.mainPCB?.path
            guard let tab = tabs?.first(where: { $0.kind == .pcb && $0.path == main }), let layer = tile.layer else { return }
            open(tab)
            if parts, let compiled {
                pcbViewers[tab]?.mirror(components: pcbComponents(owning: Set(tile.pcbObjects), in: compiled))
                pcbViewers[tab]?.controls.focus += 1
            } else { pcbViewers[tab]?.showProbe(on: layer) }
        }
    }

    /// Option-click and the long-press menu on a canvas probe the net under the point.
    private func wireProbe(_ controls: CanvasControls, tab: DocumentTab) {
        controls.netAt = { [weak self] point, tolerance in self?.net(at: point, tolerance: tolerance, in: tab) }
        controls.onProbe = { [weak self] name in self?.probeCanvas(tab, net: name) }
        controls.onClearHighlight = { [weak self] in
            guard let self else { return }
            highlight(net: nil, in: tab.project)
        }
        // The canvas context menu's Show in Design… (Q6-ui), for the selection of an idle Select tool.
        controls.designProbe = { [weak self] in
            guard let self, selectedTab == tab, viewers[tab].map({ $0.tool == .select && $0.pasted == nil }) ?? true, canShowSelectionInDesign else { return nil }
            return { [weak self] in self?.showSelectionInDesign() }
        }
        controls.libraryShow = { [weak self] in
            guard let self, selectedTab == tab, viewers[tab].map({ $0.tool == .select && $0.pasted == nil }) ?? true, canShowInLibrary else { return nil }
            return { [weak self] in self?.showInLibrary() }
        }
    }

    // MARK: Sheet edits (editor-ux H4, H5)

    /// The last sheet edit run from the app (Annotate, sheet Undo or Redo): a close waits for it.
    @ObservationIgnored private var sheetEdit: Task<Void, Never>?

    /// Before projects close (window, Quit, a lone sheet's tab): the app's pending sheet edits land; false while a sheet tab of
    /// theirs has a property draft (applied or cancelled first, as library and catalog tabs ask). The close coordinator then
    /// reserves and asks their sheets (editor-ux I2).
    /// An iPad scene the system closes snapshots committed edits before releasing its owners.
    public func settleSheets(_ sessions: [ProjectSession]) async -> Bool {
        guard !sessions.isEmpty else { return true }
        await sheetEdit?.value
        if let annotation { annotation.message = "Accept or Cancel annotation before closing."; return false }
        if let projectFind { projectFind.message = "Close Find before closing the project."; return false }
        for viewer in viewers.values { await viewer.editsApplied() }
        let urls = Set(projects.filter { p in sessions.contains { $0 === p.session } }.map(\.url))
        if let (tab, viewer) = viewers.first(where: { urls.contains($0.key.project) && ($0.value.draft != nil || $0.value.editingSheet) }) {
            selectedTab = tab; viewer.error = "Apply or Cancel the property draft before closing."; return false
        }
        return true
    }
    /// Whether a project of this window references the sheet at `path` (a store locator).
    public func hasSheet(_ path: String) -> Bool { projects.contains { $0.session.sheets.contains { DocumentStore.locator($0.path) == path } } }
    /// Shows the sheet at `path` (a store locator) when a tab of this window has it, and the window.
    public func revealSheet(_ path: String?) {
        if let tab = tabs.first(where: { $0.kind == .schematic && DocumentStore.locator($0.path) == path }) { selectedTab = tab }
        #if os(macOS)
        Self.focusWindow(self)
        #endif
    }
    public func askSheetClose(_ path: String) async -> CatalogCloseCoordinator.Decision {
        revealSheet(path); closePrompt?.finish(.cancel)
        return await withCheckedContinuation { closePrompt = CatalogClosePrompt(name: URL(filePath: path).lastPathComponent, continuation: $0) }
    }
    public func showSheetError(_ path: String?, _ message: String) { revealSheet(path); error = message }
    /// The selected library or sheet tab's own error while its canvas shows (without a canvas the canvas says it), or its board
    /// constraints editor's, or its board canvas's refused move (`BoardEditController.error`): the window's error banner shows
    /// it first; nil dismisses it.
    public var canvasError: String? {
        get { selectedTab.flatMap { tab in libraryViewers[tab].flatMap { $0.scene == nil ? nil : $0.error } ?? viewers[tab].flatMap { $0.scene == nil ? nil : $0.error } ?? pcbViewers[tab]?.editor.error ?? pcbConstraints(for: tab)?.error } }
        set { if let tab = selectedTab { libraryViewers[tab]?.error = newValue; viewers[tab]?.error = newValue; pcbViewers[tab]?.editor.error = newValue; pcbConstraints(for: tab)?.error = newValue } }
    }
    /// How many times the selected tab's `canvasError` sources were raised (their `errorRaises`): the status bar's clear timer
    /// restarts when a refusal is raised again with the same text.
    public var canvasErrorRaises: Int {
        guard let tab = selectedTab else { return 0 }
        return (libraryViewers[tab]?.errorRaises ?? 0) &+ (viewers[tab]?.errorRaises ?? 0) &+ (pcbViewers[tab]?.editor.errorRaises ?? 0) &+ (pcbConstraints(for: tab)?.errorRaises ?? 0)
    }

    /// The selected board's route head status (`BoardEditController.routeStatus`), shown under the error banner.
    public var canvasStatus: String? {
        selectedTab.flatMap { tab in pcbViewers[tab]?.editor.routeStatus ?? pcbConstraints(for: tab).flatMap { $0.repouring ? "Repouring..." : $0.repourMessage } }
    }

    public var partPicker: PartPicker? {
        didSet {
            if oldValue !== partPicker, let oldValue {
                partSearch = oldValue.query; partCategory = oldValue.category; partSelection = oldValue.selection; partUnit = oldValue.part
                let previous = partPickerClosure
                partPickerClosure = Task { await previous?.value; await oldValue.close() }
            }
        }
    }
    @ObservationIgnored private var partPickerClosure: Task<Void, Never>?
    public func releasePartPickers() async {
        partPicker = nil
        let pending = partPickerClosure
        await pending?.value
        partPickerClosure = nil
    }
    @ObservationIgnored private var partSearch = ""
    @ObservationIgnored private var partCategory: PartCategoryID?
    @ObservationIgnored private var partSelection: String?
    @ObservationIgnored private var partUnit = 1
    @ObservationIgnored private var partJustAdded: String?
    public var canChoosePart: Bool {
        guard acceptsDocumentActions, partPicker == nil, let tab = selectedTab, let viewer = viewers[tab] else { return false }
        return viewer.canEdit && viewer.draft == nil && !viewer.editingSheet && viewer.pasted == nil
    }
    public func choosePart() {
        guard canChoosePart, let tab = selectedTab else { return }
        partPicker = PartPicker(tab: tab, query: partSearch, category: partCategory, selection: partSelection, part: partUnit, justAdded: partJustAdded, scopes: projectScopes, store: store)
        partJustAdded = nil
    }
    /// "Not in the library? Add…": closes the picker, opens (or reveals) the picked table's catalog on Add Component, and remembers the
    /// created record so the next Place Part selects it with a "Just added" pill.
    /// ponytail: the picker closes (a sheet would hide the catalog tab) and is not reopened; the user opens Place Part again.
    public func addComponent(from picker: PartPicker) async {
        guard partPicker === picker, picker.choose == nil, let category = picker.category, let table = category.table else {
            if partPicker === picker { error = "Add Component: pick a library category first (not available while choosing a symbol)." }
            return
        }
        cancelPartPicker(picker)
        let browser = catalogs.values.first { DocumentStore.locator($0.url.path) == DocumentStore.locator(category.source.path) }
        let opened = browser == nil ? await openCatalog(category.source) : nil
        guard let catalog = browser ?? opened else { return }
        revealCatalog(catalog)
        guard let index = catalog.summary?.tables.firstIndex(where: { candidate in candidate.name == table && category.schema.map { $0.utf8.elementsEqual(candidate.schema.utf8) } ?? true }) else {
            error = "Add Component: table \(table) was not found in that library."; return
        }
        if catalog.tableIndex != index { catalog.tableIndex = index }
        catalog.beginDraft(adding: true, source: .supplier)
        guard catalog.draft != nil else { error = "Add Component: the library cannot take a new record now (read only, busy or not loaded)."; return }
        let schema = catalog.summary?.tables[index].schema
        // One-shot, scoped to the captured table; cancelDraft clears it, "Create and continue" keeps it for the first add only.
        catalog.onAdded = { [weak self, weak catalog] keys in
            guard let key = keys.first, key.table == table, schema.map({ key.schema == $0 }) ?? true else { return }
            catalog?.onAdded = nil
            guard let self else { return }
            partCategory = category; partSearch = ""; partSelection = ComponentCatalog.partID(source: category.source, key: key); partJustAdded = partSelection
        }
    }
    public func cancelPartPicker(_ picker: PartPicker) {
        guard partPicker === picker else { return }
        partPicker = nil
    }
    /// Return starts placing the part; it repeats until Esc or a right-click.
    public func placePart(_ picker: PartPicker) {
        if partPicker === picker, !picker.busy, selectedTab == picker.tab, let choose = picker.choose, let choice = picker.choice {
            choose(choice); cancelPartPicker(picker); return
        }
        guard partPicker === picker, !picker.busy, selectedTab == picker.tab, tabs.contains(picker.tab),
              let viewer = viewers[picker.tab], viewer.canEdit, viewer.draft == nil, !viewer.editingSheet,
              let choice = picker.choice else { return }
        viewer.place(choice); cancelPartPicker(picker)
    }

    public var findSimilar: FindSimilarDialog?
    public var projectFind: ProjectFindDialog?
    public var textProject: ProjectSession? {
        let url = selectedTab?.project ?? activeProject?.url
        return projects.first { $0.url == url }?.session
    }
    public var canProjectText: Bool {
        acceptsDocumentActions && !isLoading && annotation == nil && findSimilar == nil && projectFind == nil && textProject?.sheets.isEmpty == false
    }
    public func findInProject(replacing: Bool) {
        guard canProjectText, let session = textProject else { return }
        let path = selectedTab.flatMap { $0.kind == .schematic ? $0.path : nil }
        projectFind = ProjectFindDialog(session: session, path: path, replacing: replacing)
    }
    private func canApplyProjectText(_ session: ProjectSession) -> Bool {
        acceptsDocumentActions && !viewers.filter { $0.key.project == session.url }.values.contains {
            $0.draft != nil || $0.editingSheet || $0.isMutating || $0.pasted != nil || $0.tool != .select
        }
    }
    public func applyProjectFind(_ dialog: ProjectFindDialog) {
        sheetEdit = Task { [previous = sheetEdit] in
            await previous?.value
            guard self.projectFind === dialog else { return }
            guard self.canApplyProjectText(dialog.session) else { dialog.message = "Finish the sheet tool or property draft before replacing."; return }
            _ = await dialog.apply()
        }
    }
    public func reveal(_ match: ProjectTextMatch, in project: URL) {
        guard let reference = projects.first(where: { $0.url == project })?.references.first(where: { $0.candidates.contains(match.path) }),
              let tab = DocumentTab(project: project, reference: reference) else { return }
        open(tab); viewers[tab]?.reveal(match.id); reveals += 1
    }

    public var annotation: AnnotationDialog?
    /// Design > Synchronize Sheet Entries and Ports (`SheetSyncDialog`): no document changes before Apply.
    public var sheetSync: SheetSyncDialog?
    /// Update from Library's review sheet (`LibraryUpdateReview`, opened by a sheet's `reviewLibraryUpdate`): no document changes before Apply.
    public var libraryUpdate: LibraryUpdateReview?
    /// Design > Update All From Libraries: the active project has compiled placed parts (cached state only: this runs on every
    /// menu refresh) and none of its open tabs has a draft, sheet setup, mutation, paste or non-select tool.
    public var canUpdateAllFromLibraries: Bool {
        guard !isLoading, libraryUpdate == nil, annotation == nil, projectFind == nil, let session = textProject,
              projects.first(where: { $0.url == session.url })?.compiled?.components.isEmpty == false else { return false }
        return canApplyProjectText(session)
    }
    /// Opens the Update from Library review at once (it shows a spinner while the scan runs) over every placed part of every sheet of the active project
    /// (`ProjectSession.updateAllFromLibrariesPlan`, computed by the session off the main actor); a refusal shows in the review. Apply
    /// checks the same guards again, then updates every sheet (one undo step each); open tabs follow the publications.
    public func updateAllFromLibraries() {
        guard canUpdateAllFromLibraries, let session = textProject else { return }
        let review = LibraryUpdateReview { [weak self] plan, skipping in await self?.applyAllFromLibraries(plan, skipping: skipping, in: session) }
        error = nil; libraryUpdate = review
        sheetEdit = Task { [previous = sheetEdit] in
            await previous?.value
            do {
                let plan = try await session.updateAllFromLibrariesPlan()
                review.finish(plan)
            } catch { review.fail(readableError(String(describing: error))) }
        }
    }
    private func applyAllFromLibraries(_ plan: LibraryUpdatePlan, skipping: [String: Set<String>], in session: ProjectSession) async {
        let task = Task { [previous = sheetEdit] in
            await previous?.value
            guard self.canApplyProjectText(session) else { self.error = "Finish the sheet tool or property draft before updating from libraries."; return }
            do {
                _ = try await session.updateFromLibrary(plan, skipping: skipping)
                // ponytail: notes share the error banner, as the sheet's Update from Library.
                self.error = plan.notes.isEmpty ? nil : "Updated from libraries: " + plan.notes.joined(separator: "; ") + ". Wires at the old pin ends stay."
            } catch { self.error = readableError(String(describing: error)) }
        }
        sheetEdit = task
        await task.value
    }
    public func synchronizeSheet(symbol: SchematicNodeID, child: String) {
        guard canAnnotate, let tab = selectedTab, let session = projects.first(where: { $0.url == tab.project })?.session else {
            error = "Synchronize needs an editable sheet with no active tool or property draft."; return
        }
        sheetSync = SheetSyncDialog(session: session, sheet: tab.path, symbol: symbol, child: child)
    }
    public var canAnnotate: Bool {
        guard acceptsDocumentActions, annotation == nil, projectFind == nil, let tab = selectedTab, tab.kind == .schematic,
              projects.contains(where: { $0.url == tab.project }) else { return false }
        return viewers[tab].map { $0.canEdit && $0.draft == nil && !$0.editingSheet && $0.pasted == nil && $0.tool == .select } ?? false
    }
    /// Both menu paths open the same review; no document changes before Accept.
    public func annotate(reset: Bool) {
        guard canAnnotate, let tab = selectedTab, let session = projects.first(where: { $0.url == tab.project })?.session else {
            error = "Annotate needs an editable sheet with no active tool or property draft."; return
        }
        annotation = AnnotationDialog(session: session, path: tab.path, reset: reset)
    }
    public func acceptAnnotation(_ dialog: AnnotationDialog) {
        guard annotation === dialog else { return }
        sheetEdit = Task { [previous = sheetEdit] in
            await previous?.value
            guard self.annotation === dialog else { return }
            let tabs = self.viewers.filter { $0.key.project == dialog.session.url }
            guard !tabs.values.contains(where: { $0.draft != nil || $0.editingSheet || $0.isMutating || $0.pasted != nil || $0.tool != .select }) else {
                dialog.message = "Finish or cancel the sheet tool or property draft before accepting."; return
            }
            if await dialog.accept(), self.annotation === dialog { self.annotation = nil }
        }
    }


    /// A Problems row: opens its object's sheet (the instance's copy tab) and selects it there.
    public func reveal(_ violation: CompiledProject.Violation, in project: URL) {
        guard let tab = sheetTab(instance: violation.instance, in: project) else { return }
        open(tab)
        viewers[tab]?.reveal(violation.id)
    }

    // MARK: Cross-select (view state only, never saved)

    /// The component selected on one side of a project: its PCB unique ID (nil when unlinked) and physical designator.
    public struct CrossSelection: Sendable {
        public var uniqueID: String?
        public var designator: String
        public var fromPCB: Bool
        /// A selection made on a sheet: the compile that named its PCB component, and the sheet tab it was made in.
        public var compile: CompiledSnapshot.ID?
        public var source: DocumentTab?
        public var bom: BomTable.DesignSelection?
    }

    /// Resolve through the shared query, then reuse the same mirrors as sheet/PCB cross-selection.
    public func revealBOM(_ lines: Set<Int>, in tab: DocumentTab, action: BomAction) {
        guard let index = projects.firstIndex(where: { $0.url == tab.project }),
              let compiled = projects[index].compiled, case .success(let table)?? = boms[tab] else { return }
        if action == .probe {
            probe(parts: table.probeReferences(lines, in: compiled), in: tab.project,
                  bomLines: table.lines.filter { lines.contains($0.id) }.map(\.number).sorted())
            return
        }
        // Show in Library: the first line's first part (the shared selection is `lines`: the row menu's or the bar's).
        if action == .library { bomSelection.ids = lines; showInLibrary(); return }
        // Go to Design: the first placed unit, selected and framed on its sheet (mirrored on the PCB).
        let targets = table.designSelection(lines, in: compiled, firstOnly: true)
        guard !targets.sheets.isEmpty else { return }
        crossSelections[tab.project] = CrossSelection(uniqueID: nil, designator: "", fromPCB: false,
            compile: projects[index].snapshot?.id, source: tab, bom: targets)
        if projects[index].pendingPart != nil { projects[index].pendingPart = nil }
        if let first = bomSheetTabs(targets, in: tab.project).first {
            open(first.tab)
            applyCrossSelection(to: tab.project)
            viewers[first.tab]?.reveal(parts: first.parts)
        }
    }

    /// The PCB tab's selected component on the first sheet that places it (the cluster's Show in Schematic): the sheet tab
    /// opens with its parts selected and framed, as BOM Go to Design does.
    public func showInSchematic(from tab: DocumentTab) {
        guard let target = schematicTarget(of: tab) else { return }
        open(target.sheet)
        applyCrossSelection(to: tab.project, only: target.sheet)
        viewers[target.sheet]?.reveal(parts: target.parts)
    }
    public var canShowInSchematic: Bool { selectedTab.flatMap(schematicTarget) != nil }

    /// Show in Library's part: the selected sheet part (one), the first part of the first selected BOM line, or the selected PCB
    /// component's first part (`footprint`: its footprint, not its symbol).
    private var libraryPart: (session: ProjectSession, sheet: String, part: SchematicNodeID, footprint: Bool)? {
        guard let tab = selectedTab, let session = projects.first(where: { $0.url == tab.project })?.session else { return nil }
        if let viewer = viewers[tab] {
            let parts = viewer.selectedParts
            return parts.count == 1 ? (session, tab.path, parts[0], false) : nil
        }
        if tab.kind == .bom {
            guard let compiled = projects.first(where: { $0.url == tab.project })?.compiled, case .success(let table)?? = boms[tab],
                  let first = bomSheetTabs(table.designSelection(bomSelection.ids, in: compiled, firstOnly: true), in: tab.project).first, let part = first.parts.first else { return nil }
            return (session, first.tab.path, part, false)
        }
        guard let target = schematicTarget(of: tab), let part = target.parts.first else { return nil }
        return (session, target.sheet.path, part, true)
    }
    /// On a BOM tab it does not read the BOM selection: the command list and toolbar must not observe it (BomWorkTests
    /// bom-select work); `showInLibrary` names the reason when no selected line resolves.
    public var canShowInLibrary: Bool {
        guard acceptsDocumentActions, !isLoading else { return false }
        return selectedTab?.kind == .bom || libraryPart != nil
    }
    /// Show in Library (owner 2026-11-30; menu bar, canvas context menus, BOM rows, a part's Properties): the part's library source
    /// (`ProjectSession.librarySource`) opened on it: a SchLib or PcbLib tab on the symbol or footprint, a DbLib, Local SQLite or
    /// IntLib tab on the row's component page (Records > Edit's). An installed library opens through Settings > Libraries (its
    /// grants and Local SQLite). What was not found shows in the error banner, in one line.
    public func showInLibrary() {
        guard canShowInLibrary else { return }
        guard let target = libraryPart else {
            error = "Show in Library: select one BOM line with a placed part."
            return
        }
        error = nil
        background.replace("show-in-library", with: Task { [weak self] in
            do {
                let source = try await target.session.librarySource(sheet: target.sheet, part: target.part, footprint: target.footprint)
                guard let self, acceptsDocumentActions else { return }
                if let id = source.installed { await librarySettings.open(id, in: self) }
                else if source.table == nil { await openDocument(source.url) }
                else { await openCatalog(source.url) }
                guard acceptsDocumentActions else { return }
                let reason: String?
                if let table = source.table {
                    let catalog = catalogs.values.first { DocumentStore.locator($0.url.path) == DocumentStore.locator(source.url.path) && !$0.isClosed }
                    if let catalog { reason = await catalog.reveal(source.name, table: table) }
                    else { reason = error ?? "Cannot open \(source.url.lastPathComponent)." }
                } else { reason = await showLibraryItem(source.name, in: source.url) }
                if let reason { error = "Show in Library: " + reason }
            } catch { self?.error = "Show in Library: " + readableError(String(describing: error)) }
        })
    }
    private func schematicTarget(of tab: DocumentTab) -> (sheet: DocumentTab, parts: [SchematicNodeID])? {
        guard let key = pcbViewers[tab]?.selectedComponent, let compiled = projects.first(where: { $0.url == tab.project })?.compiled else { return nil }
        for i in compiled.instances.indices {
            let parts = compiled.parts(ofPCBComponent: key.uniqueID, designator: key.designator, onSheet: compiled.instances[i].sheet, instance: i)
            if !parts.isEmpty, let sheet = sheetTab(instance: i, in: tab.project) { return (sheet, parts) }
        }
        return nil
    }

    /// The Variant Manager tab on the first selected BOM line's first part (the BOM cluster's Variants).
    public func showVariants(bomLines: Set<Int>, in tab: DocumentTab) {
        let line = boms[tab].flatMap { try? $0?.get() }?.lines.filter { bomLines.contains($0.id) }.min { $0.number < $1.number }
        if let designator = line?.designators.first,
           let row = projects.first(where: { $0.url == tab.project })?.variantMatrix?.components.first(where: { $0.reference == designator }) {
            variantViewStates[tab.project, default: .init()].selection = row.id
            variantViewStates[tab.project, default: .init()].reveal = row.id
        }
        open(DocumentTab(variantsOf: tab.project))
    }

    /// Keep the compile's instance order and channel identity for both BOM commands and sheet links.
    public func bomSheetTabs(_ targets: BomTable.DesignSelection, in project: URL) -> [(tab: DocumentTab, parts: [SchematicNodeID])] {
        guard let compiled = projects.first(where: { $0.url == project })?.compiled else { return [] }
        return compiled.instances.indices.compactMap { i in
            let instance = compiled.instances[i]
            guard let sheet = targets.sheets.first(where: { $0.file == instance.sheet }),
                  let parts = sheet.partsByInstance[instance.path], !parts.isEmpty,
                  let tab = sheetTab(instance: i, in: project) else { return nil }
            return (tab, parts)
        }
    }

    /// A part picked on a sheet selects its PCB component in every PCB tab of the project, and a component picked on a PCB its
    /// parts on every sheet tab, matched through the selected variant's compiled project. Other tabs and cameras do not move.
    private func wireCrossSelect(_ viewer: SheetViewer) {
        viewer.onSelect = { [weak self, weak viewer] in
            guard let self, let viewer, let index = projects.firstIndex(where: { $0.url == viewer.tab.project }) else { return }
            let snapshot = projects[index].snapshot, parts = viewer.selectedParts
            crossSelect(snapshot.flatMap { selection(of: viewer, in: $0) }, from: viewer.tab)
            if snapshot == nil {
                if parts.count == 1 { projects[index].pendingPart = (viewer.tab, parts[0]) } else if projects[index].pendingPart != nil { projects[index].pendingPart = nil }
            }
        }
        // Mirrored once each scene is installed: a selection set before then would name no model (and be pruned).
        viewer.onPublish = { [weak self, weak viewer] in
            guard let self, let viewer else { return }
            applyCrossSelection(to: viewer.tab.project, only: viewer.tab)
        }
    }

    /// The PCB component a sheet tab's selected parts name in a compile (a multi-part one too); nil when they name none or
    /// several.
    private func selection(of viewer: SheetViewer, in snapshot: CompiledSnapshot) -> CrossSelection? {
        guard let instance = Self.instance(of: viewer.tab, in: snapshot.compiled) else { return nil }
        let keys = viewer.selectedParts.compactMap { snapshot.compiled.pcbComponent(ofPart: $0, sheet: viewer.tab.file, instance: instance) }
        guard let k = keys.first, keys.allSatisfy({ $0.uniqueID == k.uniqueID && $0.designator == k.designator }) else { return nil }
        return CrossSelection(uniqueID: k.uniqueID, designator: k.designator, fromPCB: false, compile: snapshot.id, source: viewer.tab)
    }

    /// A sheet tab's instance in a compile, by its copy's path (a viewer's `instance` reads the compile it last drew): `.some(nil)`
    /// for a file tab (every copy), nil for a copy this compile no longer has (never another copy).
    public static func instance(of tab: DocumentTab, in compiled: CompiledProject) -> Int?? {
        guard let copy = tab.copy else { return .some(nil) }
        return compiled.instance(copy: copy.path, sheet: tab.file).map { .some($0) } ?? nil
    }

    private func wireCrossSelect(_ viewer: PcbViewer) {
        viewer.onSelect = { [weak self, weak viewer] in
            guard let self, let viewer else { return }
            let key = viewer.selectedComponent
            crossSelect(key.map { CrossSelection(uniqueID: $0.uniqueID, designator: $0.designator, fromPCB: true) }, from: viewer.tab)
        }
        applyCrossSelection(to: viewer.tab.project, only: viewer.tab)
    }

    /// Records a selection made in a tab (nil: nothing, or no component) and mirrors it on the other side's tabs. A previous
    /// cross-selection mirrored on this tab's side is cleared there first (the tab itself keeps its new selection).
    private func crossSelect(_ selection: CrossSelection?, from tab: DocumentTab) {
        let span = Perf.begin("crossSelect"); defer { span.end() }
        guard let index = projects.firstIndex(where: { $0.url == tab.project }) else { return }
        let pcb = tab.kind == .pcb, old = crossSelections[tab.project]
        if projects[index].pendingPart != nil { projects[index].pendingPart = nil }
        guard selection != nil || old != nil else { return }
        if let old, old.fromPCB != pcb || old.bom != nil {
            if pcb { for (other, viewer) in pcbViewers where other.project == tab.project && other != tab { viewer.mirror(nil) } }
            else { for (other, viewer) in viewers where other.project == tab.project && other != tab { viewer.mirror([]) } }
        }
        crossSelections[tab.project] = selection
        applyCrossSelection(to: tab.project, side: !pcb)
    }

    /// Mirrors the project's cross-selection on the tabs of one side (default: the side it did not come from), or on one tab.
    private func applyCrossSelection(to project: URL, side pcb: Bool? = nil, only: DocumentTab? = nil) {
        let span = Perf.begin("crossSelect"); defer { span.end() }
        guard let p = projects.first(where: { $0.url == project }) else { return }
        if let targets = crossSelections[project]?.bom {
            if pcb != false {
                for (tab, viewer) in pcbViewers where tab.project == project && (only == nil || only == tab) {
                    viewer.mirror(components: targets.components)
                }
            }
            if pcb != true {
                for (tab, viewer) in viewers where tab.project == project && (only == nil || only == tab) {
                    let sheet = targets.sheets.first { $0.file == tab.file }
                    viewer.mirror(tab.copy.map { sheet?.partsByInstance[$0.path] ?? [] } ?? sheet?.parts ?? [])
                }
            }
            return
        }
        let cross = crossSelections[project], target = pcb ?? cross.map { !$0.fromPCB }
        guard let target else { return }
        if target {
            for (tab, viewer) in pcbViewers where tab.project == project && (only == nil || only == tab) {
                viewer.mirror(cross.map { ($0.uniqueID, $0.designator) })
            }
        } else {
            for (tab, viewer) in viewers where tab.project == project && (only == nil || only == tab) {
                // A copy this compile no longer has mirrors nothing (never every copy).
                let instance = p.compiled.flatMap { Self.instance(of: tab, in: $0) }
                viewer.mirror(cross.flatMap { c in instance.map { p.compiled?.parts(ofPCBComponent: c.uniqueID, designator: c.designator, onSheet: tab.file, instance: $0) ?? [] } } ?? [])
            }
        }
    }

    /// Saved board memberships, independent of schematic compilation and its single main PCB.
    public struct NavigatorBoardNets: Sendable {
        public var classes: PcbClasses
        public var names: [String]
    }
    public private(set) var navigatorBoardNets: [DocumentTab: Result<NavigatorBoardNets, Error>] = [:]
    @ObservationIgnored private var navigatorNetLoads: [DocumentTab: UUID] = [:]
    /// Work count (tests): board loads started.
    @ObservationIgnored var navigatorNetLoadStarts = 0
    private var boardHighlights: [DocumentTab: Set<String>] = [:]

    /// Loads the saved nets of every PCB the project lists (each once: a PcbDoc listed twice is one board) when its session is
    /// installed, replacing the project's previous load; `endProject` and `closeAll` cancel it. Only this project's boards
    /// reload, so another project's rows never change for it.
    private func loadNavigatorNets(of project: OpenProject) {
        var seen = Set<DocumentTab>()
        let boards = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.filter { $0.kind == .pcb && seen.insert($0).inserted }
        background.replace("navigator nets " + project.url.path, with: Task { [weak self] in
            for board in boards { guard !Task.isCancelled, let self else { return }; await self.loadNavigatorNets(board) }
            // `session.pcb(at:)` keeps each board open: boards no tab shows go after the grace (also after a memory-pressure
            // eviction this load outlived). ponytail: one pass after the last board; per-board if many large boards pile up.
            guard !Task.isCancelled else { return }
            self?.scheduleEviction(of: project.url)
        })
    }

    public func loadNavigatorNets(_ tab: DocumentTab) async {
        guard tab.kind == .pcb, let session = projects.first(where: { $0.url == tab.project })?.session else { return }
        // No reset: the board keeps its last nets until this load publishes (latest wins below), so a reload never
        // swaps its rows for a progress row; `endProject` and `closeAll` drop the entries.
        let request = UUID()
        navigatorNetLoads[tab] = request; navigatorNetLoadStarts += 1
        do {
            let editor = try await session.pcb(at: tab.path), version = await editor.current
            let data = try await cancellableDetached {
                let board = try await session.board(at: tab.path)
                return NavigatorBoardNets(classes: board.classes, names: board.nets.ids.compactMap { board.nets[$0]?.name })
            }
            guard !Task.isCancelled, navigatorNetLoads[tab] == request,
                  projects.first(where: { $0.url == tab.project })?.session === session,
                  await editor.current.token == version.token else { return }
            navigatorBoardNets[tab] = .success(data)
        } catch {
            guard !Task.isCancelled, navigatorNetLoads[tab] == request,
                  projects.first(where: { $0.url == tab.project })?.session === session else { return }
            navigatorBoardNets[tab] = .failure(error); interruptedSave.offer(error)
        }
    }

    public func navigatorNetsMatch(_ query: String, in project: OpenProject) -> Bool {
        func matches(_ text: String) -> Bool { text.localizedCaseInsensitiveContains(query) }
        if let nets = project.compiled?.netList,
           (nets.buses + nets.harnesses + nets.power.map(\.name) + nets.named.map(\.name)).contains(where: matches) { return true }
        for tab in project.references.compactMap({ DocumentTab(project: project.url, reference: $0) }) where tab.kind == .pcb {
            // Keep an unread board visible so its memberships can load and participate in search.
            guard let result = navigatorBoardNets[tab] else { return true }
            if case .success(let data) = result {
                if data.names.contains(where: matches) || data.classes.netClasses.contains(where: { matches($0.name) || $0.members.contains(where: matches) })
                    || data.classes.differentialPairs.contains(where: { matches($0.name) || matches($0.positiveNet) || matches($0.negativeNet) }) { return true }
            }
        }
        return false
    }

    /// Match exact saved names on this PCB, without the main PCB's compiled mappings.
    public func highlight(nets names: [String], onPCB tab: DocumentTab) {
        guard tab.kind == .pcb, projects.contains(where: { $0.url == tab.project }) else { return }
        boardHighlights[tab] = Set(names)
        open(tab)
        guard let viewer = pcbViewers[tab] else { return }
        viewer.selection = []
        viewer.netStyle = netStyle(for: tab)
        viewer.controls.focus += 1
    }

    /// Show on board (rule editor): the board's PCB tab with a rule pane's matched objects lit and the rest dimmed, and its bar
    /// (`PcbConstraintsModel.shownRule`). View state only.
    public func showRuleMatches(_ objects: Set<ObjectRef>, of tab: DocumentTab, framing: SceneBounds? = nil) {
        guard let viewer = prepareRuleView(of: tab) else { return }
        viewer.suppressesNetColors = false
        viewer.ruleHighlight = objects
        frameRule(viewer, framing)
    }

    /// Show on Board of a rule's Test: the board as it is (nothing dimmed, 2D) with a marker on each violation, and the bar.
    /// `framing` (the first violation's bounds) is zoomed to. View state only.
    public func showRuleViolations(_ markers: [ViolationMarker], of tab: DocumentTab, framing: SceneBounds? = nil) {
        guard let viewer = prepareRuleView(of: tab) else { return }
        viewer.showing3D = false
        viewer.suppressesNetColors = true
        viewer.ruleHighlight = []
        viewer.controls.violationMarkers = markers
        frameRule(viewer, framing)
    }

    private func prepareRuleView(of tab: DocumentTab) -> PcbViewer? {
        let pcb = DocumentTab(pcbOf: tab)
        guard projects.contains(where: { $0.url == pcb.project }) else { return nil }
        open(pcb)
        guard let viewer = pcbViewers[pcb] else { return nil }
        // drc-view: Show on Board ends the Rule Violations focus, so the two never mix.
        viewer.focusViolation(nil)
        viewer.selection = []
        viewer.controls.violationMarkers = []
        return viewer
    }

    private func frameRule(_ viewer: PcbViewer, _ framing: SceneBounds?) {
        viewer.ruleFrame = framing.flatMap { $0.isEmpty ? nil : CGRect(x: $0.minX, y: $0.minY, width: $0.maxX - $0.minX, height: $0.maxY - $0.minY) }
        if viewer.ruleFrame != nil { viewer.controls.focus += 1 }
    }

    /// Show Vias on Board (Layer Stack Drills): the board's PCB tab in 2D (the 3D view draws no highlight) with these vias lit, the
    /// rest dimmed and net highlight colours set aside until Clear. True when it switched the tab from 3D.
    @discardableResult public func showVias(_ objects: Set<ObjectRef>, of tab: DocumentTab) -> Bool {
        let pcb = DocumentTab(pcbOf: tab)
        guard projects.contains(where: { $0.url == pcb.project }) else { return false }
        open(pcb)
        guard let viewer = pcbViewers[pcb] else { return false }
        let switched = viewer.showing3D
        viewer.showing3D = false
        showRuleMatches(objects, of: tab)
        viewer.suppressesNetColors = true
        return switched
    }

    /// The bar's Clear: the board as usual (net highlight colours again); the rule's draft stays for its editor.
    public func clearRuleMatches(on tab: DocumentTab) {
        pcbViewers[tab]?.ruleHighlight = []; pcbViewers[tab]?.ruleFrame = nil; pcbViewers[tab]?.suppressesNetColors = false
        pcbViewers[tab]?.controls.violationMarkers = []
        pcbConstraints(for: tab)?.shownRule = nil
    }

    /// The rule editor's OK (applied) or Cancel on a board tab: the Show highlight, its bar and the draft are dropped.
    public func endRuleEditing(of tab: DocumentTab) {
        clearRuleMatches(on: DocumentTab(pcbOf: tab))
        pcbConstraints(for: tab)?.ruleDraft = nil
    }

    /// The bar's Back to rule: the highlight cleared and the Constraint Manager reopening the editor on its draft.
    public func backToRule(from tab: DocumentTab) {
        clearRuleMatches(on: tab)
        pcbConstraints(for: tab)?.reopensRule = pcbConstraints(for: tab)?.ruleDraft != nil
        open(DocumentTab(rulesOf: tab))
    }

    // MARK: Net highlight (view state only, never saved)

    /// Highlights a net (nil clears) in every viewer of the project.
    public func highlight(net name: String?, in project: URL) { highlight(nets: name.map { [$0] } ?? [], in: project) }

    /// Highlights several nets at once (a bus or harness); empty clears.
    public func highlight(nets names: [String], in project: URL) {
        guard let index = projects.firstIndex(where: { $0.url == project }) else { return }
        let keys = Set(names.map { projects[index].compiled?.netName($0) ?? $0 })
        let hadBoardHighlight = boardHighlights.keys.contains { $0.project == project }
        boardHighlights = boardHighlights.filter { $0.key.project != project }
        guard projects[index].highlightedNets != keys || hadBoardHighlight else { return }
        if projects[index].highlightedNets != keys { projects[index].highlightedNets = keys }
        let compile = projects[index].snapshot?.id
        if projects[index].highlightCompile != compile { projects[index].highlightCompile = compile }
        applyNetStyle(to: project)
    }

    /// A net's colour override in the project; nil when it has none.
    public func netColor(_ name: String, in project: URL) -> SceneColor? {
        guard let p = projects.first(where: { $0.url == project }) else { return nil }
        return p.netColors[p.compiled?.netName(name) ?? name]
    }

    /// Sets (nil removes) a net's colour override, drawn by every viewer of the project.
    public func setColor(_ color: SceneColor?, forNet name: String, in project: URL) {
        guard let index = projects.firstIndex(where: { $0.url == project }) else { return }
        projects[index].netColors[projects[index].compiled?.netName(name) ?? name] = color
        projects[index].highlightCompile = projects[index].snapshot?.id
        applyNetStyle(to: project)
    }

    /// A bus or harness colour override in the project; nil when it has none.
    public func groupColor(_ name: String, in project: URL) -> SceneColor? {
        projects.first(where: { $0.url == project })?.groupColors[name.uppercased()]
    }

    /// Sets (nil removes) a bus or harness colour override, drawn by the project's schematic viewers only.
    public func setColor(_ color: SceneColor?, forGroup name: String, in project: URL) {
        guard let index = projects.firstIndex(where: { $0.url == project }) else { return }
        projects[index].groupColors[name.uppercased()] = color
        for (tab, viewer) in viewers where tab.project == project { viewer.netStyle = netStyle(for: tab) }
    }

    /// The project's net highlight for a tab (PCB tabs match it by net name on their own board).
    private func netStyle(for tab: DocumentTab) -> NetStyle {
        guard let p = projects.first(where: { $0.url == tab.project }) else { return NetStyle() }
        return NetStyle(compiled: p.compiled, compiledBoard: tab.kind != .pcb || tab.path == p.session.mainPCB?.path,
                        highlighted: boardHighlights[tab] ?? p.highlightedNets, colors: p.netColors, groupColors: p.groupColors,
                        rawPCBHighlight: boardHighlights[tab] != nil)
    }

    private func applyNetStyle(to project: URL) {
        for (tab, viewer) in viewers where tab.project == project { viewer.netStyle = netStyle(for: tab) }
        for (tab, viewer) in pcbViewers where tab.project == project { viewer.netStyle = netStyle(for: tab) }
    }

    /// The compiled (sheet) or PCB net name of the topmost probed object under a world point.
    private func net(at point: ScenePoint, tolerance: Double, in tab: DocumentTab) -> String? {
        guard let compiled = projects.first(where: { $0.url == tab.project })?.compiled else { return nil }
        if let viewer = viewers[tab], let scene = viewer.scene {
            probedObjects[tab] = SchematicPicker.net(scene, at: point, tolerance: tolerance) { id in
                compiled.netKey(at: id, sheet: tab.file, instance: viewer.instance).map { (id, $0) }
            }
            return probedObjects[tab]?.key
        }
        // The first object under the point with a net, by shape (a pour piece answers with its polygon's net).
        if let viewer = pcbViewers[tab], let picker = viewer.board?.picker,
           let net = picker.net(at: point, tolerance: tolerance, hidden: viewer.controls.hiddenLayers) {
            return picker.board.nets[net]?.name
        }
        return nil
    }
}

extension BoardViewModel {
    public func grantProjectSaveFolder(_ folder: URL, for project: URL) {
        guard let opened = projects.first(where: { $0.url == project }), folder.resolvingSymlinksInPath().standardizedFileURL == project.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL else { error = "Choose the folder containing the project file."; return }
        if startAccess(folder) { projectScopes.hold(folder, for: opened.session.owner, writable: true); Self.saveBookmark(folder, for: project) }
    }


    /// Runs `save` when the selected document's folder can be written; otherwise asks for that folder first. The grant is
    /// remembered as a writable bookmark, so each folder is asked once, as macOS apps ask for Documents or Downloads.
    public func saveNeedingAccess(_ save: @escaping @MainActor () -> Void) {
        guard let tab = selectedTab, !tab.path.isEmpty else { save(); return }
        let folder = URL(filePath: tab.path).deletingLastPathComponent()
        guard !SafeWrite.canCreateFiles(in: folder) else { save(); return }
        saveAccessRequest = (tab.project, save)
        saveAccessFolder = folder
    }

    /// Adopts the picked folder for the pending save: held writable by the document's project (or free document), remembered
    /// for the next launch, then the save runs. A folder that does not contain the document, or still cannot be written, refuses.
    public func grantSaveAccess(_ picked: URL) {
        guard let folder = saveAccessFolder, let request = saveAccessRequest else { return }
        saveAccessFolder = nil; saveAccessRequest = nil
        let root = DocumentStore.locator(picked.path), path = DocumentStore.locator(folder.path)
        guard path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { error = "Choose \(folder.path) or a folder containing it to save."; return }
        guard let opened = projects.first(where: { $0.url == request.project }), startAccess(picked) else { error = "Swiftium could not open \(picked.path) for writing."; return }
        projectScopes.hold(picked, for: opened.session.owner, writable: true)
        guard SafeWrite.canCreateFiles(in: folder) else { error = "Swiftium still cannot write to \(folder.path): check its permissions in the Finder."; return }
        Self.saveBookmark(picked, for: request.project)
        request.save()
    }

    public func cancelSaveAccess() { saveAccessFolder = nil; saveAccessRequest = nil }

    /// Membership edits save at once; documents remain in their shared store and are never deleted.
    public func createProject(in folder: URL, named name: String) async {
        guard !isLoading, acceptsDocumentActions else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains(where: { $0 == "/" || $0 == "\\" || "<>\"|?*:".contains($0) || $0.isNewline || $0 == "\0" }) else { error = "Choose a project filename without path separators."; return }
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        let file = folder.appendingPathComponent(name.lowercased().hasSuffix(".prjpcb") ? name : name + ".PrjPcb")
        do {
            _ = try await ProjectFile.create(at: file, parameters: EditorSettings.projectParameters())
            await openProject(file)
            if let open = projects.first(where: { DocumentStore.locator($0.url.path) == DocumentStore.locator(file.path) }) { navigatorSelection = .project(open.url) }
            Self.saveBookmark(folder, for: file)
        } catch { self.error = "Cannot create project: \(error)" }
    }

    public func createLibrary(in folder: URL, named name: String, kind: EditableLibrary.Kind) async {
        guard !isLoading, acceptsDocumentActions else { error = "Wait for the current file or project update to finish, then create the library."; return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains(where: { $0 == "/" || $0 == "\\" || "<>\"|?*:".contains($0) || $0.isNewline || $0 == "\0" }) else { error = "Choose a library filename without path separators."; return }
        isLoading = true
        defer { isLoading = false }
        error = nil
        let ext = kind == .schematic ? "SchLib" : "PcbLib"
        let file = folder.appendingPathComponent(name.lowercased().hasSuffix("." + ext.lowercased()) ? name : name + "." + ext)
        let project = selectedTab?.project ?? activeProject?.url
        let target = projects.first { $0.url == project && !$0.isDocument }?.url ?? projects.last(where: { !$0.isDocument })?.url
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        do {
            await beforeOpening?(file)
            try await LibraryFile.create(at: file)
            Self.saveBookmark(folder, for: file)
            if let target { await changeProjectWhileLoading(target, adding: file) }
            let membershipError = error
            await openDocumentWhileLoading(file)
            if let membershipError { error = membershipError }
        } catch { self.error = "Cannot create library: \(error)" }
    }

    /// The project a new sheet joins: `sheetTarget` (a project's Schematics group, Add Schematic, B1820) while it is open, else
    /// the foreground one, never a background project behind a lone document's tab, nor a LibPkg.
    public var newSheetProject: URL? {
        let project = sheetTarget.flatMap { target in projects.contains { $0.url == target } ? target : nil } ?? selectedTab?.project ?? activeProject?.url
        return projects.first { $0.url == project && $0.isBoardProject }?.url
    }

    /// The folder New Schematic Sheet uses without asking: the joined project's, once it can be written. Nil: the folder picker
    /// asks (no project, or a project folder held read-only, whose pick grants the write access).
    public var newSheetFolder: URL? {
        newSheetProject.map { $0.deletingLastPathComponent() }.flatMap { SafeWrite.canCreateFiles(in: $0) ? $0 : nil }
    }

    /// Whether a picked folder may hold the new sheet: any when no project is in front, else only the project's own folder (the sheet joins by relative path).
    public func acceptsSheetFolder(_ url: URL) -> Bool {
        newSheetProject.map { DocumentStore.locator($0.deletingLastPathComponent().path) == DocumentStore.locator(url.path) } ?? true
    }

    public func createSheet(in folder: URL, named name: String, size requestedSize: SchematicSheetSize? = nil) async {
        guard !isLoading, acceptsDocumentActions else { error = "Wait for the current file or project update to finish, then create the sheet."; return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains(where: { $0 == "/" || $0 == "\\" || "<>\"|?*:".contains($0) || $0.isNewline || $0 == "\0" }) else { error = "Choose a sheet filename without path separators."; return }
        isLoading = true
        defer { isLoading = false }
        error = nil
        let ext = "SchDoc"
        let file = folder.appendingPathComponent(name.lowercased().hasSuffix("." + ext.lowercased()) ? name : name + "." + ext)
        let target = newSheetProject, project = target ?? selectedTab?.project ?? activeProject?.url
        sheetTarget = nil
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        do {
            await beforeOpening?(file)
            let template = try EditorSettings.template()
            let access = try template.map { try TemplateAccess($0) }
            defer { withExtendedLifetime(access) {} }
            guard access?.needsFolder != true else { throw CocoaError(.fileReadNoPermission, userInfo: [NSLocalizedDescriptionKey: "Choose the default template again in Settings and grant its containing folder for linked images."]) }
            let size = requestedSize ?? EditorSettings.store.string(forKey: EditorSettings.sheetSizeKey).flatMap(SchematicSheetSize.init(rawValue:)) ?? .a4
            try await SheetFile.create(at: file, size: size, template: template, projectFolder: project?.deletingLastPathComponent())
            Self.saveBookmark(folder, for: file)
            if let target { await changeProjectWhileLoading(target, adding: file) }
            let membershipError = error
            await openDocumentWhileLoading(file)
            if let membershipError { error = membershipError }
        } catch {
            self.error = Self.sheetCreationMessage(error, folder: folder)
        }
    }

    /// A permission error names the path that was denied; the "choose that folder" advice stays only when that is the picked folder.
    static func sheetCreationMessage(_ error: Error, folder: URL) -> String {
        guard SafeWrite.permissionDenied(error) else { return "Cannot create sheet: \(error)" }
        let denied = (error as NSError).userInfo[NSFilePathErrorKey] as? String ?? folder.path
        guard DocumentStore.locator(denied) == DocumentStore.locator(folder.path) else { return "Cannot create sheet: no write access to \(denied), inside \(folder.path)." }
        return "Cannot create sheet: no write access to \(folder.path). Run New Schematic Sheet again and choose that folder."
    }

    /// B1886: the name Rename… proposes: the sheet's current file name without its extension, read from the project as it is
    /// now (nil when the sheet cannot be renamed: not a schematic sheet found on disk).
    public func sheetRenameProposal(section: String, in project: URL) -> String? {
        guard let reference = projects.first(where: { $0.url == project && $0.isBoardProject })?.references.first(where: { $0.section == section }),
              reference.kind == "schdoc", reference.status == .found, let path = reference.candidates.first else { return nil }
        return URL(filePath: path).deletingPathExtension().lastPathComponent
    }

    /// B1819: Rename from a sheet's sidebar menu: the file on disk, the PrjPcb entry (`ProjectFile.renameSheet`) and every sheet
    /// symbol of the project naming it, those parent sheets saved with it (a failure rolls all back; no undo for the rename: rename
    /// back = Rename again). An edited sheet or an edited parent naming it is refused (save it first); its open tab reopens renamed.
    public func renameSheet(section: String, in project: URL, to name: String) async {
        guard !isLoading, acceptsDocumentActions else { error = "Wait for the current file or project update to finish, then rename the sheet."; return }
        // Blocks every edit from here: nothing slips in between the checks and the close of the sheet's tab.
        isLoading = true
        defer { isLoading = false }
        guard let opened = projects.first(where: { $0.url == project && $0.isBoardProject }), let reference = opened.references.first(where: { $0.section == section }),
              reference.kind == "schdoc", reference.status == .found, let path = reference.candidates.first else { error = "Only a sheet of an open project found on disk can be renamed."; return }
        let locator = DocumentStore.locator(path), oldName = URL(filePath: path).lastPathComponent
        let sheetTabs = tabs.filter { $0.project == project && DocumentStore.locator($0.path) == locator }
        guard !sheetTabs.contains(where: { viewers[$0]?.edited == true }), !(await opened.session.editedSheets()).contains(where: { DocumentStore.locator($0) == locator }) else {
            error = "Save \(oldName) before renaming it."; return
        }
        if let editor = projectParameterEditors[project], await editor.state().dirty { error = "Save project changes before renaming a sheet."; return }
        // An invalid or taken name is refused with its reason before anything changes.
        let target: (old: URL, new: URL, path: String, caseOnly: Bool)
        do { target = try ProjectFile.sheetRenameTarget(section: section, to: name, in: project, document: opened.session.document) }
        catch { self.error = if case let .refused(reason) = error { reason + "." } else { "Cannot rename the sheet: \(error)" }; return }
        // The rename is one file-level operation: the parents' symbols are saved with it, so a parent with unsaved edits refuses it.
        let parents: [ProjectSession.SymbolParent]
        do { parents = try await opened.session.symbolParents(naming: oldName, to: target.new.lastPathComponent, excluding: target.old) }
        catch { self.error = "Cannot rename the sheet: \(error)"; return }
        if let dirty = parents.first(where: \.dirty) { error = "Save \(dirty.file) before renaming \(oldName): its sheet symbols name it."; return }
        error = nil
        let folder = URL(filePath: path).deletingLastPathComponent(), pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        var renamed: URL?
        await changeProjectWhileLoading(project, updating: { [self] in
            try await ProjectSession.saveRenamedSymbols(parents)
            // Only a failed rename rolls the parents back: once the project is written the new name is on disk.
            let outcome = await Result { try await ProjectFile.renameSheet(section: section, to: name, in: project, document: opened.session.document) }
            if case .failure = outcome { await ProjectSession.rollBackSymbols(parents) }
            let result = try outcome.get()
            renamed = result.file
            for tab in sheetTabs { removeTab(tab) }
            return try await ProjectSession.open(project, document: result.document, store: opened.session.store)
        })
        guard let renamed, renamed.lastPathComponent != oldName, let current = projects.first(where: { $0.url == project }) else { return }
        if !sheetTabs.isEmpty, let moved = current.references.first(where: { $0.candidates.contains { DocumentStore.locator($0) == DocumentStore.locator(renamed.path) } }),
           let tab = DocumentTab(project: project, reference: moved) { open(tab) }
    }

    public func changeProject(_ project: URL, adding file: URL? = nil, removing section: String? = nil) async {
        guard !isLoading, acceptsDocumentActions else { error = "Wait for the current file or project update to finish, then change the project."; return }
        isLoading = true
        defer { isLoading = false }
        await changeProjectWhileLoading(project, adding: file, removing: section)
    }

    public func projectParameterEditor(for project: URL) async -> ProjectParameterEditingSession? {
        guard let opened = projects.first(where: { $0.url == project && $0.isBoardProject }) else { return nil }
        if let editor = projectParameterEditors[project] {
            if await editor.state().dirty { return editor }
            if await editor.matchesProject(opened.session) { return editor }
        }
        let editor = await store.projectParameterEditor(at: project, document: opened.session.document)
        if projectParameterEditors[project] === editor { return editor }
        projectParameterEditors[project] = editor
        let publications = await editor.publications()
        background.replace("project editor " + project.path, with: Task { [weak self] in
            await self?.refreshSharedProject(project, editor: editor)
            for await _ in publications {
                guard !Task.isCancelled else { return }
                await self?.refreshSharedProject(project, editor: editor)
            }
        })
        return editor
    }

    /// The dialog commits its whole table once; history and verified saves use the shared session.
    public func saveProjectParameters(_ project: URL, editor: ProjectParameterEditingSession, rows: [ProjectParameter], base: VersionToken, history: Bool? = nil, options: ProjectERCOptions? = nil) async -> Bool {
        guard !isLoading else { error = "Wait for the current file or project update to finish before applying project parameters."; return false }
        guard acceptsDocumentActions, let old = projects.first(where: { $0.url == project }) else { return false }
        isLoading = true; error = nil
        defer { isLoading = false }
        await changeProjectWhileLoading(project, updating: {
            let action: ProjectParameterAction
            if let history { action = history ? .redo : .undo }
            else { action = .edit(options.map { .properties(rows, $0) } ?? .replace(rows)) }
            let document = try await editor.saveParameters(action, base: base)
            return try await ProjectSession.open(project, document: document, store: old.session.store)
        })
        return error == nil
    }

    /// `keepingDrafts`: a variant edit leaves every sheet unchanged, so an open part Properties modal (Q10 Variants tab) stays.
    public func changeProjectWhileLoading(_ project: URL, adding file: URL? = nil, removing section: String? = nil, updating: (() async throws -> ProjectSession)? = nil,
                                   keepingDrafts: Bool = false) async {
        guard let old = projects.first(where: { $0.url == project }) else { error = "\(project.lastPathComponent) is no longer open, so the project was not changed."; return }
        // A lone document has no project file to change.
        guard !old.isDocument else { return }
        if updating == nil, let editor = projectParameterEditors[project], await editor.state().dirty {
            error = "Save project changes before changing membership."; return
        }
        let affected = tabs.filter { $0.project == project }
        let affectedOutputs = affected.compactMap { outputs[$0] }
        var pausedOutputs: [OutputsModel] = []
        defer { for output in pausedOutputs { output.resumeAfterProjectChange() } }
        for output in affectedOutputs {
            guard await output.pauseForProjectChange() else { error = "Finish the current output job operation before changing project membership or parameters."; return }
            pausedOutputs.append(output)
        }
        guard !affected.contains(where: { viewers[$0].map { $0.draft != nil && !keepingDrafts || $0.editingSheet || $0.isMutating || $0.reserved } ?? false }),
              !affected.contains(where: { libraryViewers[$0].map { $0.draft != nil || $0.componentDraft != nil || $0.footprintDraft != nil || $0.isMutating || $0.reservedClose } ?? false }) else {
            error = "Finish the current document operation before changing project membership or parameters."; return
        }
        await sheetEdit?.value
        for tab in affected { await viewers[tab]?.editsApplied() }
        let editedSheets = await old.session.editedSheets()
        if let section, let reference = old.references.first(where: { $0.section == section }) {
            let locators = Set(reference.candidates.map(DocumentStore.locator))
            guard !editedSheets.contains(where: { locators.contains(DocumentStore.locator($0)) }),
                  !affected.contains(where: { locators.contains(DocumentStore.locator($0.path)) && (viewers[$0]?.edited == true || libraryViewers[$0]?.editState?.dirty == true) }) else {
                error = "Save or close the edited document before removing it from the project."; return
            }
        }
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if let file, startAccess(file) { projectScopes.hold(file, for: pending) }
        var sheetReservation: (SheetEditingSession, UUID)?
        var libraryReservation: (LibraryEditingSession, UUID)?
        do {
            if let section, let reference = old.references.first(where: { $0.section == section }), let path = reference.candidates.first,
               await old.session.store.isOpen(path) {
                if reference.kind == "schdoc" {
                    let editor = try await old.session.sheetEditor(at: path), token = try await editor.reserveClose()
                    sheetReservation = (editor, token)
                    guard !(await editor.state().dirty) else { throw CommandError.refused(reason: "Save the edited sheet before removing it") }
                } else if ["schlib", "pcblib"].contains(reference.kind) {
                    let editor = try await old.session.library(at: path), token = try await editor.reserveClose()
                    libraryReservation = (editor, token)
                    guard !(await editor.state().dirty) else { throw CommandError.refused(reason: "Save the edited library before removing it") }
                }
            }
            let session: ProjectSession
            if let updating { session = try await updating() }
            else if let file {
                let document = try await ProjectFile.add(file, to: project, document: old.session.document)
                session = try await ProjectSession.open(project, document: document, store: old.session.store)
            } else if let section {
                let document = try await ProjectFile.remove(section: section, from: project, document: old.session.document)
                session = try await ProjectSession.open(project, document: document, store: old.session.store)
            } else { return }
            let sameDocuments = old.references.elementsEqual(session.references) {
                $0.section == $1.section && $0.path == $1.path && $0.kind == $1.kind &&
                    $0.status == $1.status && $0.candidates == $1.candidates
            }
            await session.display(DisplaySettings.theme)
            await session.useMaskDefaults(solder: EditorSettings.solder(), paste: EditorSettings.paste())
            // Acquire every open retained sheet before releasing the prior owner, including a commit arriving during save.
            let retainedPaths = Set(session.references.flatMap(\.candidates).map(DocumentStore.locator))
            for sheet in old.session.sheets where retainedPaths.contains(DocumentStore.locator(sheet.path)) {
                if await old.session.store.isOpen(sheet.path) { _ = try await session.sheetEditor(at: sheet.path) }
            }
            // DF-354: the open boards and libraries the compile reads likewise, else closing the prior owner releases them and
            // the next compile parses them again (every footprint of a PcbLib: seconds). Only a cache: a failure is the compile's.
            for reference in session.references where reference.status == .found && ["pcbdoc", "pcblib"].contains(reference.kind) {
                guard let path = reference.candidates.first, await old.session.store.isOpen(path) else { continue }
                if reference.kind == "pcblib" { _ = try? await session.library(at: path) }
                else if ProjectSession.isCompoundFile(path) { _ = try? await session.pcb(at: path) }
                else { _ = try? await session.asciiPcb(at: path) }
            }
            // Its sheet scenes too: one whose texts read no changed value keeps its key (tabs are not redrawn).
            await session.adoptScenes(from: old.session)
            // Boards with a constraints editor likewise (their unsaved edits stay with the shared editor).
            for key in pcbConstraints.keys where key.project == project && retainedPaths.contains(DocumentStore.locator(key.path)) {
                if await old.session.store.isOpen(key.path) { _ = try await session.pcbEditor(at: key.path) }
            }
            if sameDocuments {
                for tab in affected where tab.kind == .pcb && pcbViewers[tab] != nil {
                    guard await old.session.store.isOpen(tab.path) else { continue }
                    if ProjectSession.isCompoundFile(tab.path) { _ = try await session.pcb(at: tab.path) }
                    else { _ = try await session.asciiPcb(at: tab.path) }
                }
            }
            let publications = await session.publications()
            guard let index = projects.firstIndex(where: { $0.session === old.session }) else { await session.close(); throw CommandError.refused(reason: "Project closed during membership change") }
            adopt(session)
            var opened = OpenProject(session: session)
            if sameDocuments {
                opened.sheetTree = old.sheetTree; opened.schematicIssue = old.schematicIssue
                opened.snapshot = old.snapshot; opened.variantMatrix = old.variantMatrix; opened.compileFailure = old.compileFailure
                opened.pendingPart = old.pendingPart
                opened.highlightCompile = old.highlightCompile
            } else { crossSelections[old.url] = nil }
            opened.selectedVariant = session.retainedVariant(old.selectedVariant, from: old.session); opened.netColors = old.netColors; opened.groupColors = old.groupColors; opened.highlightedNets = old.highlightedNets
            // The retained snapshot is the old session's (and `old` was captured before the awaits above, so its flag may
            // miss an edit made meanwhile): pending until this session publishes its selected variant's compile or failure
            // (`loadHierarchy` selects it below).
            opened.editsPending = true
            follow(session, publications)
            projects[index] = opened; loadNavigatorNets(of: opened)
            await store.retainProjectEditor(at: project, for: recoveryOwner, outputJobs: session.outputJobs)
            if updating == nil { _ = await projectParameterEditor(for: project) }
            if !sameDocuments { await session.select(variant: opened.selectedVariant) }
            accessNeeded[project] = session.readable ? nil : session.accessRoot
            accessIssue = nil
            if let section, let reference = old.references.first(where: { $0.section == section }) {
                let paths = Set(reference.candidates.map(DocumentStore.locator))
                for tab in tabs where tab.project == project && paths.contains(DocumentStore.locator(tab.path)) { removeTab(tab) }
            }
            for tab in tabs where tab.project == project {
                if sameDocuments {
                    viewers[tab]?.rebind(to: session)
                    pcbViewers[tab]?.rebind(to: session)
                    // An Outputs tab runs on its project session: it follows the new one.
                    if tab.kind == .outjob { loadTable(tab) }
                    continue
                }
                switch tab.kind {
                case .schematic: if let viewer = viewers[tab] { reload(viewer) }
                case .pcb:
                    pcbViewers[tab]?.cancel()
                    let viewer = PcbViewer(tab: tab, project: session); viewer.interruptedSave = interruptedSave
                    viewer.editor.constraints = pcbViewers[tab]?.editor.constraints; pcbViewers[tab] = viewer; wireProbe(viewer.controls, tab: tab); wireCrossSelect(viewer)
                case .library: break // Library viewers own their shared editor independently of the project owner.
                case .variants: break
                default: loadTable(tab)
                }
            }
            await old.session.close(); projectScopes.release(old.session.owner)
            Task { await loadHierarchy(of: opened) }
        } catch { self.error = "Cannot change project: \(error)"; interruptedSave.offer(error) }
        if let (editor, token) = sheetReservation { await editor.cancelClose(token) }
        if let (editor, token) = libraryReservation { await editor.cancelClose(token) }
    }
}
