import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumDerived
import SwiftiumFileIO
import SwiftiumModel
import Synchronization

/// Shared close operations for project parameters and referenced OutJob editors.
public protocol ProjectClosingEditor: Actor {
    nonisolated var url: URL { get }
    nonisolated var backingURL: URL { get }
    var closeDirty: Bool { get async }
    func reserveClose() async throws -> UUID
    func cancelClose(_ token: UUID) async
    func saveClose(_ token: UUID) async throws
    func discardClose(_ token: UUID) async throws -> TransactionResult
}

extension EditingSession: ProjectClosingEditor {
    public var closeDirty: Bool { get async { await state().dirty } }
}

/// One close's DbLib reservation (`DocumentStore.reserveDbLibClose`): `items` are the editors only its owners held.
public struct DbLibCloseTicket: Sendable {
    let id: UUID
    let owners: Set<DocumentStore.Owner>
    public internal(set) var items: [(editor: DbLibEditingSession, token: UUID)]
}

/// The app-wide owner of open documents (Architecture 5.2): one authoritative `DocumentSession` (versions, undo history,
/// control lease) per backing file, shared by every project and free document that references it, in every window. Files
/// are told apart by their locator (the path standardized, symlinks resolved), so two spellings of a file are one document.
/// Per-view state (cameras, selections, tabs) stays with the views; values spanning a project (compiles, sheet scenes) stay
/// with each `ProjectSession`.
///
/// Owners (`ProjectSession`) hold a document from their request until their next eviction pass, which releases it unless
/// a tab of theirs shows it. A document is evicted only when no owner holds it, under step 5's rules (idle for the grace,
/// unedited, no transaction in flight, no client in control: `DocumentSession.retire`), and dropped when its last owner
/// closes. Access: every owner checks at open that it can read its documents itself (`ProjectSession.readable`, a lone file's
/// own grant), so a session opened under one owner's security scope stays readable for the others when that owner closes;
/// an owner is closed (`ProjectSession.close()`) before its scopes stop, and the documents only it held go with it.
public actor DocumentStore: CustomReflectable {
    /// The store of the app (every window) and of the CLI; tests may use their own.
    public static let shared = DocumentStore()
    /// No children: a failed `#expect` reflects the objects it names, and the shared store (every open document's columns,
    /// 268 MB of text with the TI board open) held the test's main actor for 85-500 s.
    public nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
    public private(set) var recovery: RecoveryStore?
    /// How a live DbLib binds its session (tests bind a `StubCatalogBackend`); one pooled session per locator either way.
    public typealias LiveConnector = @Sendable (URL, DatabaseConnectionOptions) async throws -> CatalogSession
    let connectLive: LiveConnector
    public init(recovery: RecoveryStore? = nil, connectLive: @escaping LiveConnector = { try await DatabaseLibrary.connect($0, options: $1) }) {
        self.recovery = recovery; self.connectLive = connectLive
    }
    public func enableRecovery(_ recovery: RecoveryStore) { self.recovery = recovery }
    #if DEBUG
    /// Perf tests: the store tracks (`WorkCount`) each document ID it mints for a file read before the parse, so opens are counted.
    public private(set) var tracksWork = false
    private var tracked: [DocumentID] = []
    public func trackWork() { tracksWork = true }
    /// Untracks every ID the store tracked (opens that failed included) and stops tracking.
    public func untrackWork() { tracksWork = false; for id in tracked { WorkCount.untrack(id) }; tracked = [] }
    func newDocumentID() -> DocumentID { let id = DocumentID(); if tracksWork { WorkCount.track(id); tracked.append(id) }; return id }
    #else
    func newDocumentID() -> DocumentID { DocumentID() }
    #endif
    /// The enabled installed PcbLibs (Settings, `LibraryRegistry`) whose footprint names the project compile check reads
    /// besides the project's own (`ProjectSession.snapshot`): names only, never opened as documents. Their owner (the app's
    /// library settings, the CLI's `--library-settings`) sets them and keeps their access while they are set.
    /// `unavailable` are enabled ones whose saved access did not resolve (their paths): the compile reports them. `count`
    /// grows with every publication, so a compile started under an older one is not current.
    public private(set) var installedPcbLibraries: (urls: [URL], unavailable: [String], count: Int) = ([], [], 0)
    public func setInstalledPcbLibraries(_ urls: [URL], unavailable: [String] = []) {
        installedPcbLibraries = (urls, unavailable, installedPcbLibraries.count + 1)
    }
    /// The enabled installed catalogs (Settings DbLibs, Local SQLite catalogs and IntLibs), the ECO footprint lookup's third source
    /// (EC1, `ProjectSession.ecoCatalog`): opened only for a footprint no project or installed PcbLib has. Set, and kept accessible
    /// while set, by the owner of `installedPcbLibraries`.
    public private(set) var installedCatalogs: [ResolvedLibraryLocations] = []
    public func setInstalledCatalogs(_ catalogs: [ResolvedLibraryLocations]) { installedCatalogs = catalogs }
    // ponytail: one editor per visited project until the store closes; add owner eviction if this becomes material.
    private var projectParameterEditors: [String: Task<ProjectParameterEditingSession, Never>] = [:]
    private var outputJobEditors: [String: Task<OutputJobEditingSession, Error>] = [:]
    /// One shared editor per OutJob. `variantNames` are the opening context only: a project whose variants changed since
    /// gets the same editor (its bytes, history and recovery), and passes its current names with each `OutputJobCommand`.
    public func outputJobEditor(at url: URL, variantNames: [String]? = nil) async throws -> OutputJobEditingSession {
        let path = outputJobCanonicalURL(url).path
        if let load = outputJobEditors[path] { return try await load.value }
        let id = newDocumentID()
        let load = Task {
            let editor = try await OutputJobEditingSession.open(at: url, variantNames: variantNames, document: id)
            if let recovery { await editor.enableRecovery(recovery) }
            return editor
        }
        outputJobEditors[path] = load
        do { return try await load.value }
        catch { if outputJobEditors[path] == load { outputJobEditors[path] = nil }; throw error }
    }
    private var bomDocEditors: [String: Task<BomDocEditingSession, Error>] = [:]
    /// One editor per BomDoc the BOM tab edits: Apply, Undo and Redo share its history, and it has crash recovery. A clean editor
    /// whose file was changed elsewhere (the CLI, another save) is dropped and reopened, so an edit never starts from stale bytes.
    /// ponytail: the history ends with `releaseBomDocEditor` (the tab's close, in any window), not per window.
    public func bomDocEditor(at url: URL) async throws -> BomDocEditingSession {
        let path = outputJobCanonicalURL(url).path
        if let load = bomDocEditors[path] {
            let editor = try await load.value, state = await editor.state()
            if state.dirty || (try? Data(contentsOf: url)) == state.document.originalData { return editor }
            if bomDocEditors[path] == load { bomDocEditors[path] = nil }
        }
        if let load = bomDocEditors[path] { return try await load.value }
        let load = Task {
            let editor = try await BomDocEditingSession.open(at: url)
            if let recovery { await editor.enableRecovery(recovery) }
            return editor
        }
        bomDocEditors[path] = load
        do { return try await load.value }
        catch { if bomDocEditors[path] == load { bomDocEditors[path] = nil }; throw error }
    }
    public func releaseBomDocEditor(at url: URL) { bomDocEditors[outputJobCanonicalURL(url).path] = nil }
    /// `owners`: the tabs (every window) holding the editor. `batch`: the close that holds it from reservation to commit/cancel.
    private struct DbLibEntry { let load: Task<DbLibEditingSession, Error>; var owners: Set<Owner> = []; var batch: UUID? }
    private var dbLibEditors: [String: DbLibEntry] = [:]
    /// One shared editor per DbLib until its close completes; a later open gets a fresh one. An open waits while a close
    /// holds the DbLib, so it never joins an editor that close is ending. Recovery is not enabled: its snapshot would copy
    /// the connection string.
    /// `existingOnly`: join the live editor (an orphaned one with unsaved edits) and never create one; refuses when there is none.
    public func dbLibEditor(at url: URL, for owner: Owner? = nil, existingOnly: Bool = false) async throws -> DbLibEditingSession {
        let path = outputJobCanonicalURL(url).path
        while true {
            if let owner, closed.contains(owner) { throw OwnerClosed() }
            guard let entry = dbLibEditors[path] else {
                if existingOnly { throw CommandError.refused(reason: "No open mapping editor") }
                dbLibEditors[path] = DbLibEntry(load: Task { try await DbLibEditingSession.open(at: url) }); continue
            }
            if entry.batch != nil { try await Task.sleep(for: .milliseconds(10)); continue }
            if let owner { dbLibEditors[path]?.owners.insert(owner) }
            do {
                let editor = try await entry.load.value
                guard await editor.isClosed else { return editor }
                if dbLibEditors[path]?.load == entry.load { dbLibEditors[path] = nil }
            } catch { if dbLibEditors[path]?.load == entry.load { dbLibEditors[path] = nil }; throw error }
        }
    }
    /// Reserves, in one actor turn before any decision, every DbLib editor `owners` hold: those only they hold for Save or
    /// Discard (`items`), the others so no other close or open changes their holders until commit or cancel.
    public func reserveDbLibClose(owners: Set<Owner>) async throws -> DbLibCloseTicket {
        let paths = dbLibEditors.keys.filter { !dbLibEditors[$0]!.owners.isDisjoint(with: owners) }.sorted()
        guard paths.allSatisfy({ dbLibEditors[$0]?.batch == nil }) else { throw CommandError.refused(reason: "The DbLib is closing in another window; try again") }
        var ticket = DbLibCloseTicket(id: UUID(), owners: owners, items: [])
        for path in paths { dbLibEditors[path]?.batch = ticket.id }
        for path in paths {
            guard let entry = dbLibEditors[path], entry.owners.isSubset(of: owners), let editor = try? await entry.load.value, !(await editor.isClosed) else { continue }
            do { ticket.items.append((editor, try await editor.reserveClose())) }
            catch { await cancelDbLibClose(ticket); throw error }
        }
        return ticket
    }
    public func cancelDbLibClose(_ ticket: DbLibCloseTicket) async {
        for item in ticket.items { await item.editor.cancelClose(item.token) }
        for path in Array(dbLibEditors.keys) where dbLibEditors[path]?.batch == ticket.id { dbLibEditors[path]?.batch = nil }
    }
    /// After every Save/Discard: ends the reserved editors and removes the closing owners from the others.
    public func commitDbLibClose(_ ticket: DbLibCloseTicket) async throws {
        for item in ticket.items { try await item.editor.completeClose(item.token) }
        for path in Array(dbLibEditors.keys) where dbLibEditors[path]?.batch == ticket.id {
            dbLibEditors[path]?.owners.subtract(ticket.owners); dbLibEditors[path]?.batch = nil
            if dbLibEditors[path]?.owners.isEmpty == true { dbLibEditors[path] = nil }
        }
    }
    /// A tab that goes away without a close (its scene disappeared): a clean editor nobody holds is dropped; unsaved edits
    /// stay for the next open, and quit warns about them (`hasOrphanedEditingWork`).
    public func releaseDbLibEditors(for owner: Owner) async {
        for path in Array(dbLibEditors.keys) {
            while dbLibEditors[path]?.batch != nil { do { try await Task.sleep(for: .milliseconds(10)) } catch { return } }
            guard let entry = dbLibEditors[path], entry.owners.contains(owner) else { continue }
            dbLibEditors[path]?.owners.remove(owner)
            guard dbLibEditors[path]?.owners.isEmpty == true else { continue }
            if let editor = try? await entry.load.value, await editor.state().dirty { continue }
            if dbLibEditors[path]?.load == entry.load, dbLibEditors[path]?.owners.isEmpty == true, dbLibEditors[path]?.batch == nil { dbLibEditors[path] = nil }
        }
    }
    func createOutputJob(at url: URL, settings: OutputJobGroupSettings?, variantNames: [String]?) async throws -> OutputJobEditingSession {
        let path = outputJobCanonicalURL(url).path
        guard outputJobEditors[path] == nil, !reservedProjectEditors.contains(path) else { throw CommandError.refused(reason: "An output job session already owns this destination") }
        let id = newDocumentID()
        let load = Task {
            try await OutputJobFile.writeNew(at: url, settings: settings, variantNames: variantNames)
            do {
                let editor = try await OutputJobEditingSession.open(at: url, variantNames: variantNames, document: id)
                if let recovery { await editor.enableRecovery(recovery) }
                return editor
            } catch { throw CommandError.refused(reason: "Created \(url.path), but could not open it; the new file was kept: \(error)") }
        }
        outputJobEditors[path] = load
        do { return try await load.value }
        catch { if outputJobEditors[path] == load { outputJobEditors[path] = nil }; throw error }
    }
    private var projectEditorOwners: [String: Set<Owner>] = [:]
    private var projectOutputJobs: [String: Set<String>] = [:]
    private var reservedProjectEditors = Set<String>()
    public func retainProjectEditor(at url: URL, for owner: Owner, outputJobs: [URL] = []) async {
        let path = Self.locator(url.path)
        let jobs = Set(outputJobs.map { Self.locator($0.path) })
        while reservedProjectEditors.contains(path) || !reservedProjectEditors.isDisjoint(with: jobs.union(projectOutputJobs[path] ?? [])) {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
        projectEditorOwners[path, default: []].insert(owner)
        // Keep previously referenced jobs in close decisions after a membership change.
        projectOutputJobs[path, default: []].formUnion(jobs)
    }
    public func reserveProjectEditorClose(_ editor: any ProjectClosingEditor, owners: Set<Owner>) async throws -> UUID? {
        let path = Self.locator(editor.backingURL.path)
        guard !reservedProjectEditors.contains(path) else { throw CommandError.refused(reason: "Project is already closing") }
        guard owners.isEmpty || projectEditorHolders(path).isSubset(of: owners) else { return nil }
        reservedProjectEditors.insert(path)
        do { return try await editor.reserveClose() }
        catch { reservedProjectEditors.remove(path); throw error }
    }
    public func cancelProjectEditorClose(_ editor: any ProjectClosingEditor, token: UUID) async {
        await editor.cancelClose(token)
        reservedProjectEditors.remove(Self.locator(editor.backingURL.path))
    }
    /// Reservations a window or project close keeps after its decisions, so nothing edits the editors until its owners
    /// release them (`releaseProjectEditors`), or the close stops (`cancelKeptProjectEditorCloses`).
    private var keptCloses: [String: (editor: any ProjectClosingEditor, token: UUID, owners: Set<Owner>)] = [:]
    public func keepProjectEditorClose(_ editor: any ProjectClosingEditor, token: UUID, owners: Set<Owner>) {
        keptCloses[Self.locator(editor.backingURL.path)] = (editor, token, owners)
    }
    public func cancelKeptProjectEditorCloses(owners: Set<Owner>) async {
        let ended = keptCloses.filter { !$0.value.owners.isDisjoint(with: owners) }
        for (path, kept) in ended { keptCloses[path] = nil; await cancelProjectEditorClose(kept.editor, token: kept.token) }
    }
    private func projectEditorHolders(_ path: String) -> Set<Owner> {
        if URL(filePath: path).pathExtension.lowercased() != "outjob" { return projectEditorOwners[path] ?? [] }
        return projectEditorOwners.reduce(into: Set<Owner>()) { owners, entry in
            if projectOutputJobs[entry.key]?.contains(path) == true { owners.formUnion(entry.value) }
        }
    }
    public func releaseProjectEditors(for owner: Owner, at url: URL? = nil) async {
        let paths = projectEditorOwners.keys.filter { projectEditorOwners[$0]?.contains(owner) == true && (url == nil || Self.locator(url!.path) == $0) }
        let jobs = paths.reduce(into: Set<String>()) { $0.formUnion(projectOutputJobs[$1] ?? []) }
        for path in paths { projectEditorOwners[path]?.remove(owner) }
        // A kept close reservation ends once its closing owners no longer hold the editor (evicted, or reusable on reopen).
        let ended = keptCloses.filter { projectEditorHolders($0.key).isDisjoint(with: $0.value.owners) }
        for path in jobs where projectEditorHolders(path).isEmpty {
            outputJobEditors[path] = nil
        }
        for path in paths where projectEditorOwners[path]?.isEmpty == true { projectOutputJobs[path] = nil }
        for (path, kept) in ended { keptCloses[path] = nil; await cancelProjectEditorClose(kept.editor, token: kept.token) }
    }
    /// Closing one window must leave the shared document and its history with every remaining window.
    public func projectEditorsClosing(owners: Set<Owner>, urls: Set<URL>? = nil) async -> [any ProjectClosingEditor] {
        var result: [any ProjectClosingEditor] = []
        let paths = urls.map { Set($0.map { Self.locator($0.path) }) }
        for (path, task) in projectParameterEditors {
            let holding = projectEditorHolders(path)
            if (paths == nil || paths!.contains(path)), !holding.isEmpty && holding.isSubset(of: owners) { result.append(await task.value) }
        }
        for (path, task) in outputJobEditors {
            let holding = projectEditorHolders(path)
            let projects = projectEditorOwners.filter { !$0.value.isEmpty && projectOutputJobs[$0.key]?.contains(path) == true }
            if (paths == nil || projects.keys.allSatisfy({ paths!.contains($0) })), !holding.isEmpty && holding.isSubset(of: owners), let editor = try? await task.value { result.append(editor) }
        }
        return result
    }
    /// All windows share a project's pending edits, history and recovery callback.
    public func projectParameterEditor(at url: URL, document: ProjectDocument) async -> ProjectParameterEditingSession {
        let locator = Self.locator(url.path), recovery = recovery
        let previous = projectParameterEditors[locator]
        let load = Task {
            if let previous {
                let editor = await previous.value, state = await editor.state()
                if state.dirty || state.document.originalData == document.originalData { return editor }
                // An old window snapshot cannot replace the editor after another window saved it.
                if (try? Data(contentsOf: url)) != document.originalData { return editor }
                // Preserve the shared editor and its subscribers across an immediate membership save.
                try? await editor.adoptSavedProject(document)
                return editor
            }
            let editor = ProjectParameterEditingSession.openProject(at: url, document: document)
            if let recovery { await editor.enableRecovery(recovery) }
            return editor
        }
        projectParameterEditors[locator] = load
        return await load.value
    }
    /// Flush before backgrounding or releasing a scene's owners, while its access grants are still held.
    public func snapshotUnsavedWork() async throws { try await recovery?.flush() }
    public func recover(at url: URL) async throws {
        guard let recovery else { throw CommandError.refused(reason: "No recovery store configured") }
        switch url.pathExtension.lowercased() {
        case "outjob":
            try await outputJobEditor(at: url).recover(from: recovery)
        case "bomdoc":
            try await bomDocEditor(at: url).recover(from: recovery)
        case "schdoc":
            let project = try await ProjectSession.open(document: url, store: self)
            do { try await project.sheetEditor(at: url.path).recover(from: recovery); await project.close() }
            catch { await project.close(); throw error }
        case "pcbdoc":
            let project = try await ProjectSession.open(document: url, store: self)
            do { try await project.pcbEditor(at: url.path).recover(from: recovery); await project.close() }
            catch { await project.close(); throw error }
        case "schlib", "pcblib":
            let owner = Owner.make()
            do { try await library(at: url, for: owner).recover(from: recovery); await release(owner) }
            catch { await release(owner); throw error }
        case "sqlite":
            throw CommandError.refused(reason: "Catalog edits are now saved at once; this recovery snapshot from an older version cannot be restored. Discard it.")
        default: throw CommandError.refused(reason: "Unsupported recovery document")
        }
    }

    /// A project or free document holding documents (and, in the app, security-scope leases): process-unique, never reused
    /// (unlike an object address).
    public struct Owner: Hashable, Sendable, CustomStringConvertible {
        let id: UInt64
        private static let next = Atomic<UInt64>(1)
        public static func make() -> Owner { Owner(id: next.add(1, ordering: .relaxed).oldValue) }
        public var description: String { "owner \(id)" }
    }

    // Catalogs share their facade (and its single version/history actor) across windows.
    private struct CatalogEntry {
        let load: Task<CatalogSession, Error>
        var owners: Set<Owner>
        let connectionOptions: DatabaseConnectionOptions?
        var retiring: Task<Bool, Never>?
        var batch: UUID?
    }
    private var catalogs: [String: CatalogEntry] = [:]
    private var libraryLocators: Set<String> = []
    private var libraryObservers: [UUID:AsyncStream<String>.Continuation] = [:]
    private var libraryBatches: [UUID: LibraryBatch] = [:]
    private var reservedLibraries: [String: UUID] = [:]
    private var abandonedLibraryScopes: [String: [@Sendable () async -> Void]] = [:]
    private struct LibraryBatch {
        let owners: Set<Owner>
        let locators: [String]
        var sessions: [(LibraryEditingSession, UUID)] = []
        var unresolved: Set<ObjectIdentifier> = []
        /// Sheets (editor-ux I2): the closing projects, every sheet they reference (no other batch may close it meanwhile)
        /// and those only they reference, reserved (other owners' requests wait for the batch).
        var sheetOwners: Set<Owner> = []
        var touchedSheets: [String] = []
        var reservedSheets: Set<String> = []
        var sheets: [(SheetEditingSession, UUID)] = []
    }
    private struct CloseBatch {
        let owners: Set<Owner>
        let locators: [String]
        var sessions: [(session: CatalogSession, token: UUID)]
        var unresolved: Set<ObjectIdentifier>
        var reservedLocators: Set<String>
        var failedLocators: Set<String>
        var committing = false
    }
    private var batchWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var closeBatches: [UUID: CloseBatch] = [:]
    private var closingCatalogOwners: Set<Owner> = []
    private var abandonedCatalogScopes: [String: [@Sendable () async -> Void]] = [:]
    private var catalogClosures: [Owner: Task<Bool, Never>] = [:]
    private var catalogLoadCheckpoint: (@Sendable () async -> Void)?
    // Internal checkpoints make mid-load close/cancellation tests deterministic.
    func setCatalogLoadCheckpoint(_ checkpoint: (@Sendable () async -> Void)?) { catalogLoadCheckpoint = checkpoint }
    func catalogOwnerCount(_ url: URL) -> Int { catalogs[Self.locator(url.path)]?.owners.count ?? 0 }
    func catalogBatchWaiterCount(_ url: URL) -> Int { catalogs[Self.locator(url.path)]?.batch.flatMap { batchWaiters[$0]?.count } ?? 0 }
    func catalogIsClosing(_ owner: Owner) -> Bool { closingCatalogOwners.contains(owner) }


    /// The app became active: every open catalog probes every table for another writer's change (`CatalogSession.probeChanges`,
    /// throttled: none while one runs); a changed table's revision moves, so the Records pages showing it and Place Part query again.
    public func probeCatalogChanges() async {
        for entry in catalogs.values where entry.retiring == nil && entry.batch == nil {
            if let session = try? await entry.load.value { await session.probeChanges(throttled: true) }
        }
    }

    /// Callers must release their owner after any thrown load/cancellation result as well as after success.
    public func catalog(at url: URL, for owner: Owner, connectionOptions: DatabaseConnectionOptions? = nil) async throws -> CatalogSession {
        guard !closed.contains(owner), !closingCatalogOwners.contains(owner) else { throw OwnerClosed() }
        let locator = Self.locator(url.path)
        guard catalogs[locator]?.batch == nil else { throw CatalogError.invalid("catalog ownership is reserved for close") }
        if let entry = catalogs[locator], let retirement = entry.retiring {
            let retired = await retirement.value
            await waitForCatalogBatch(locator)
            if catalogs[locator]?.load == entry.load {
                if retired { catalogs[locator] = nil } else { catalogs[locator]?.retiring = nil }
            }
            return try await catalog(at: url, for: owner, connectionOptions: connectionOptions)
        }
        if let entry = catalogs[locator], entry.connectionOptions != connectionOptions { throw CatalogError.invalid("Close the live DbLib before changing its connection policy") }
        if catalogs[locator] == nil {
            let checkpoint = catalogLoadCheckpoint, connectLive = connectLive
            catalogs[locator] = CatalogEntry(load: Task {
                await checkpoint?()
                let session: CatalogSession
                if let connectionOptions { session = try await connectLive(URL(filePath: locator), connectionOptions) }
                else { session = try await CatalogSession.open(URL(filePath: locator)) }
                return session
            }, owners: [], connectionOptions: connectionOptions)
        }
        catalogs[locator]!.owners.insert(owner)
        let load = catalogs[locator]!.load
        let session: CatalogSession
        do { session = try await load.value } catch {
            if catalogs[locator]?.load == load, catalogs[locator]?.retiring == nil, catalogs[locator]?.batch == nil { catalogs[locator] = nil }
            throw error
        }
        await waitForCatalogBatch(locator)
        guard !closed.contains(owner), !closingCatalogOwners.contains(owner), catalogs[locator]?.owners.contains(owner) == true else { throw OwnerClosed() }
        try Task.checkCancellation()
        return session
    }

    /// Close before releasing this owner's file/folder scopes. False keeps ownership for Save/Discard/Cancel.
    public func releaseCatalog(_ owner: Owner) async -> Bool {
        if let task = catalogClosures[owner] { return await task.value }
        if closed.contains(owner) { return true }
        guard !closingCatalogOwners.contains(owner) else { return false }
        closingCatalogOwners.insert(owner)
        let task = Task { await finishCatalogRelease(owner) }
        catalogClosures[owner] = task
        let released = await task.value
        if catalogClosures[owner] == task { catalogClosures[owner] = nil }
        return released
    }
    private func finishCatalogRelease(_ owner: Owner) async -> Bool {
        var refused = false
        for locator in catalogs.keys.sorted() {
            await waitForCatalogBatch(locator)
            guard let entry = catalogs[locator], entry.owners.contains(owner) else { continue }
            if entry.owners.count > 1 { catalogs[locator]?.owners.remove(owner); continue }
            // Register the decision before suspending, so an acquiring window cannot use a retired facade.
            let decision = Task {
                do { let session = try await entry.load.value; return await session.retire() } catch { return true }
            }
            catalogs[locator]?.retiring = decision
            let retired = await decision.value
            await waitForCatalogBatch(locator)
            if catalogs[locator]?.load == entry.load {
                if retired {
                    catalogs[locator] = nil
                    let releases = abandonedCatalogScopes.removeValue(forKey: locator) ?? []
                    for release in releases { await release() }
                } else { catalogs[locator]?.retiring = nil; refused = true }
            }
        }
        closingCatalogOwners.remove(owner)
        if !refused { closed.insert(owner) }
        return !refused
    }

    /// A disappearing scene leaves dirty contents and their grants in the authoritative store.
    /// It is not an owner: a later window still becomes the last owner and must decide close.
    public func abandonCatalog(_ owner: Owner, releaseScopes: @escaping @Sendable () async -> Void) async {
        try? await snapshotUnsavedWork()
        if let closing = catalogClosures[owner] { _ = await closing.value }
        if let id = closeBatches.first(where: { $0.value.owners.contains(owner) })?.key {
            await withCheckedContinuation { batchWaiters[id, default: []].append($0) }
        }
        var retained = false
        for locator in Array(catalogs.keys) {
            await waitForCatalogBatch(locator)
            guard let entry = catalogs[locator], entry.owners.contains(owner) else { continue }
            catalogs[locator]?.owners.remove(owner)
            abandonedCatalogScopes[locator, default: []].append(releaseScopes)
            retained = true
            if catalogs[locator]?.owners.isEmpty == true {
                let decision = Task { do { return await (try entry.load.value).retire() } catch { return true } }
                catalogs[locator]?.retiring = decision
                let retired = await decision.value
                await waitForCatalogBatch(locator)
                if retired {
                    if catalogs[locator]?.load == entry.load { catalogs[locator] = nil }
                    let releases = abandonedCatalogScopes.removeValue(forKey: locator) ?? []
                    for release in releases { await release() }
                } else if catalogs[locator]?.load == entry.load { catalogs[locator]?.retiring = nil }
            }
        }
        closed.insert(owner)
        if !retained { await releaseScopes() }
    }
    /// Quit cannot drop retained work whose forced-away scene has no live presenter.
    public func hasOrphanedCatalogWork() async -> Bool {
        for entry in catalogs.values where entry.owners.isEmpty {
            if let session = try? await entry.load.value, await session.requiresRetention() { return true }
        }
        return false
    }


    private func waitForCatalogBatch(_ locator: String) async {
        while let id = catalogs[locator]?.batch {
            await withCheckedContinuation { batchWaiters[id, default: []].append($0) }
        }
    }
    /// Reserve every owner/session before any Save, Discard, scope release or retirement.
    public func prepareCatalogClose(owners: Set<Owner>) async throws -> CatalogCloseBatch {
        guard owners.isDisjoint(with: closingCatalogOwners), owners.isDisjoint(with: closed) else { throw CatalogError.invalid("an owner is already closing") }
        let locators = catalogs.keys.filter { !(catalogs[$0]!.owners.isDisjoint(with: owners)) }.sorted()
        guard locators.allSatisfy({ catalogs[$0]?.batch == nil && catalogs[$0]?.retiring == nil }) else { throw CatalogError.invalid("a catalog is already closing") }
        let id = UUID()
        closingCatalogOwners.formUnion(owners)
        for locator in locators { catalogs[locator]?.batch = id }
        closeBatches[id] = CloseBatch(owners: owners, locators: locators, sessions: [], unresolved: [], reservedLocators: [], failedLocators: [])
        var items: [CatalogCloseItem] = []
        do {
            for locator in locators {
                guard let entry = catalogs[locator], entry.batch == id else { throw CatalogError.invalid("close reservation cancelled") }
                if entry.owners.isSubset(of: owners) {
                    let session: CatalogSession
                    do { session = try await entry.load.value }
                    catch {
                        // A failed load never published a session or editable contents.
                        closeBatches[id]?.failedLocators.insert(locator)
                        continue
                    }
                    let token: UUID
                    do { token = try await session.reserveClose() }
                    catch { throw CatalogCloseFailure(url: session.url, reason: String(describing: error)) }
                    closeBatches[id]?.sessions.append((session, token))
                    closeBatches[id]?.reservedLocators.insert(locator)
                    // Records have nothing to save or discard: the reservation waited for any commit in flight.
                    items.append(CatalogCloseItem(session: session, state: await session.state()))
                }
            }
            try Task.checkCancellation()
            return CatalogCloseBatch(id: id, items: items)
        } catch { await cancelCatalogClose(CatalogCloseBatch(id: id, items: [])); throw error }
    }
    public func cancelCatalogClose(_ ticket: CatalogCloseBatch) async {
        guard let batch = closeBatches[ticket.id], !batch.committing else { return }
        for reservation in batch.sessions { await reservation.session.cancelClose(reservation.token) }
        for locator in batch.locators where catalogs[locator]?.batch == ticket.id { catalogs[locator]?.batch = nil }
        closingCatalogOwners.subtract(batch.owners)
        closeBatches[ticket.id] = nil
        for waiter in batchWaiters.removeValue(forKey: ticket.id) ?? [] { waiter.resume() }
    }
    /// All possible refusals happened during reservation/prepare. Commit performs no I/O.
    public func commitCatalogClose(_ ticket: CatalogCloseBatch) async throws {
        guard let batch = closeBatches[ticket.id], !batch.committing, batch.unresolved.isEmpty else { throw CatalogError.invalid("close decisions are incomplete") }
        closeBatches[ticket.id]?.committing = true
        for reservation in batch.sessions { await reservation.session.completeClose(reservation.token) }
        var releases: [@Sendable () async -> Void] = []
        for locator in batch.locators {
            guard var entry = catalogs[locator], entry.batch == ticket.id else { continue }
            entry.owners.subtract(batch.owners); entry.batch = nil
            if entry.owners.isEmpty && (batch.reservedLocators.contains(locator) || batch.failedLocators.contains(locator)) {
                catalogs[locator] = nil
                releases += abandonedCatalogScopes.removeValue(forKey: locator) ?? []
            } else { catalogs[locator] = entry }
        }
        closed.formUnion(batch.owners); closingCatalogOwners.subtract(batch.owners)
        closeBatches[ticket.id] = nil
        for waiter in batchWaiters.removeValue(forKey: ticket.id) ?? [] { waiter.resume() }
        for release in releases { await release() }
    }

    private struct Entry {
        /// The open session's load; nil while not open (never opened, failed, evicted).
        var load: Task<any Sendable, any Error>?
        /// The open session with a serial no other session of this store ever gets: a value built from a session is installed
        /// or returned only while that serial is still the document's (not evicted, not reopened meanwhile).
        var live: (serial: Int, session: ObjectIdentifier)?
        /// The `DocumentID` its objects carry and a fingerprint of the bytes it was read from: a document read again from the
        /// same bytes gets the same ID (slots follow the file order, so every object ID is the same and cached compiles,
        /// highlights and selections still name it); other bytes get a new one.
        var incarnation: (id: DocumentID, content: Fingerprint)?
        /// What the compile needs of it once evicted (`SheetConnectivity`, `PCBSide`), with the document ID it was read as
        /// and publication token: a recompile after eviction reads nothing again.
        var kept: (id: DocumentID, version: VersionToken, value: any Sendable)?
        /// The last picker of a PCB, the session (serial) and version it was built for.
        var picker: (serial: Int, version: VersionToken, value: PCBPicker)?
        /// The picker a new version dropped, until the next one is installed: that one reuses its board-wide facts.
        var replacedPicker: (serial: Int, value: PCBPicker)?
        var pickerEpoch = 0
        /// When it was last asked for, and how many times: an eviction drops it only when idle for longer and gives up when
        /// it is asked for while the eviction decides.
        var used = ContinuousClock.now
        var requests = 0
        /// An eviction deciding (the session retiring): requests wait for the decision.
        var retiring: Deciding?
        /// The owners referencing it, by the path each names it with, and those holding it now.
        var owners: [Owner: String] = [:]
        var holders: Set<Owner> = []
        /// Compiler references receive edits but do not keep a dirty library open like another editor tab.
        var libraryCompilers: Set<Owner> = []
        /// An owner compiles it (a project sheet or main PCB): its eviction keeps what the compile needs.
        var compiled = false
        /// Its last load failed after an earlier read succeeded; owners were told once, and are told again only after a load
        /// succeeds (their recompiles read it again and fail the same way).
        var failing = false
    }
    private typealias Kept = (id: DocumentID, version: VersionToken, value: any Sendable)
    private typealias Deciding = (load: Task<any Sendable, any Error>, retired: Task<(retired: Bool, kept: Kept?), Never>)
    private var entries: [String: Entry] = [:]
    /// The owners to tell about new versions and evictions.
    private var projects: [Owner: WeakProject] = [:]
    private struct WeakProject { weak var value: ProjectSession? }
    private var lastSerial = 0
    /// Owners that closed: terminal, they never register or hold again (work of theirs still in flight is refused).
    /// ponytail: one integer per closed project, never trimmed.
    private var closed: Set<Owner> = []

    /// A request of an owner that has closed.
    struct OwnerClosed: Error, CustomStringConvertible { var description: String { "the project was closed" } }

    /// A file's locator: its path standardized with symlinks resolved (`/tmp` and `/private/tmp` are one file).
    public nonisolated static func locator(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path }

    /// Whether the document at `path` has an open session; with `owners`, one no other owner references (closing them closes it).
    public func isOpen(_ path: String, onlyFor owners: Set<Owner>? = nil) -> Bool {
        guard let entry = entries[Self.locator(path)], entry.load != nil else { return false }
        return owners.map { Set(entry.owners.keys).isSubset(of: $0) } ?? true
    }

    /// How many owners reference the document at `path` (tests); 0 once the store forgot it.
    func ownerCount(_ path: String) -> Int { entries[Self.locator(path)]?.owners.count ?? 0 }

    /// The shared session of a document for an owner, opened on first request (by `open`, from the bytes read at `path` and
    /// the document's incarnation ID); a failed load is retried by the next request. The owner holds it until its next
    /// eviction pass; `compiled` marks a document the owner compiles.
    /// `S` is the session the store keeps (a `DocumentSession`, or a sheet's editing session over one: `versions`).
    func session<S: Sendable, D: Sendable>(_ locator: String, path: String, for owner: Owner, project: ProjectSession, compiled: Bool,
                                           versions: @escaping @Sendable (S) -> DocumentSession<D>,
                                           _ open: @escaping @Sendable (Data, DocumentID) async throws -> S) async throws -> S {
        guard !closed.contains(owner) else { throw OwnerClosed() }
        // A sheet reserved by other owners' close (editor-ux I2): wait for it (gone and read again below, or kept).
        while let batch = libraryBatches.first(where: { $0.value.reservedSheets.contains(locator) && !$0.value.sheetOwners.contains(owner) })?.key {
            await withCheckedContinuation { batchWaiters[batch,default:[]].append($0) }
        }
        guard !closed.contains(owner) else { throw OwnerClosed() }
        // An eviction deciding on this document: wait for its decision (kept, or gone and read again below).
        if let deciding = entries[locator]?.retiring { await settle(locator, deciding) }
        // Nothing suspends from this check to the registration: an owner closed meanwhile never registers again.
        guard !closed.contains(owner) else { throw OwnerClosed() }
        // A closing owner reads no sheet again (editor-ux I2): not an evicted one its close touches (no reserved session would
        // refuse the edits), nor one it never asked for (the close would release it unasked).
        if libraryBatches.values.contains(where: { $0.sheetOwners.contains(owner)
            && ($0.touchedSheets.contains(locator) ? entries[locator]?.load == nil : path.lowercased().hasSuffix(".schdoc")) }) {
            throw CommandError.refused(reason: "\(URL(filePath: path).lastPathComponent) is closing")
        }
        projects[owner] = WeakProject(value: project)
        entries[locator, default: Entry()].owners[owner] = path
        entries[locator]!.holders.insert(owner)
        entries[locator]!.used = .now
        entries[locator]!.requests += 1
        if compiled { entries[locator]!.compiled = true }
        if entries[locator]!.load == nil {
            entries[locator]!.kept = nil
            let backups = SafeWrite.backupDirectory
            // The ECO gates (E2 changes, E3 placements, component removals) are task locals (on by default; a test turns them off); the
            // detached load would drop them. pcb-paste C1: so is the polygon paste gate; save-base: so are the remove-and-place and the polygon-arc gates (on by default; a test turns them off).
            let ecoGate = PcbDocument.savesEcoChanges, placeGate = PcbDocument.savesEcoPlacements, removeGate = PcbDocument.savesComponentRemovals
            let addGate = PcbDocument.savesPolygonAdds, bothGate = PcbDocument.savesComponentRemoveAndPlace, arcGate = PcbDocument.savesPolygonArcEdits
            entries[locator]!.load = Task.detached(priority: .userInitiated) { [self] in
                try await PcbDocument.$savesPolygonArcEdits.withValue(arcGate) { try await PcbDocument.$savesComponentRemovals.withValue(removeGate) {
                try await PcbDocument.$savesPolygonAdds.withValue(addGate) { try await PcbDocument.$savesComponentRemoveAndPlace.withValue(bothGate) {
                try await PcbDocument.$savesEcoPlacements.withValue(placeGate) { try await PcbDocument.$savesEcoChanges.withValue(ecoGate) {
                let data: Data
                do { data = try InterruptedSave.read(URL(filePath: path), backups: backups) } catch let pending as InterruptedSave { throw pending } catch {
                    // A file read before that is gone or unreadable now (deleted while evicted): every owner's compile follows.
                    if await hadIncarnation(locator) { await failed(locator) }
                    throw error
                }
                let (id, reread) = await incarnation(of: locator, Fingerprint(data))
                let session: S
                do { session = try await open(data, id) } catch {
                    // Other bytes that cannot be read (a file damaged while evicted): every owner's compile follows, and fails.
                    if reread { await failed(locator) }
                    throw error
                }
                if let sheet = session as? SheetEditingSession, let recovery = await self.recovery { await sheet.enableRecovery(recovery) }
                if let board = session as? PcbEditingSession, let recovery = await self.recovery { await board.enableRecovery(recovery) }
                await watch(locator, versions(session), reread: reread)
                return session as any Sendable
            } } } } } } }
        }
        let load = entries[locator]!.load!
        let opened: any Sendable
        do { opened = try await load.value } catch {
            if entries[locator]?.load == load { entries[locator]!.load = nil }
            throw error
        }
        guard let session = opened as? S else {
            throw LibraryError.malformed("\(URL(filePath: path).lastPathComponent) is open as another document type")
        }
        return session
    }

    /// Libraries use the same file pool and owner/eviction rules as boards and sheets. `lazily` (a library tab): the first open
    /// lists item names and parses an item when it is asked for (`LibraryEditingSession.loadedItem`); later owners share it.
    public func library(at url: URL,for owner: Owner,project: ProjectSession? = nil,lazily: Bool = false) async throws -> LibraryEditingSession {
        let locator = Self.locator(url.path)
        guard !closed.contains(owner), reservedLibraries[locator] == nil else { throw OwnerClosed() }
        libraryLocators.insert(locator)
        if let deciding = entries[locator]?.retiring { await settle(locator,deciding) }
        guard !closed.contains(owner) else { throw OwnerClosed() }
        if let project { projects[owner] = WeakProject(value:project); entries[locator,default:Entry()].libraryCompilers.insert(owner) }
        entries[locator,default:Entry()].owners[owner] = url.path
        entries[locator]!.holders.insert(owner); entries[locator]!.used = .now; entries[locator]!.requests += 1
        if entries[locator]!.load == nil {
            let backups = SafeWrite.backupDirectory
            entries[locator]!.load = Task.detached(priority:.userInitiated) { [self] in
                let data = try InterruptedSave.read(url, backups: backups)
                let session = try await LibraryEditingSession.open(data:data,url:url,backingURL:URL(filePath:locator),loading:lazily ? .names : .items,document:await self.newDocumentID())
                if let recovery = await self.recovery { await session.enableRecovery(recovery) }
                let versions = await session.versionPublications()
                Task { [weak self] in for await version in versions { await self?.changed(locator,version.token) } }
                return session as any Sendable
            }
        }
        let load = entries[locator]!.load!
        let opened: any Sendable
        do { opened = try await load.value } catch {
            if entries[locator]?.load == load { entries[locator]!.load = nil }
            forgetLibrary(locator,owner,load); throw error
        }
        guard opened is LibraryEditingSession else {
            forgetLibrary(locator,owner,load); throw LibraryError.malformed("\(url.lastPathComponent) is open as another document type")
        }
        guard !closed.contains(owner),let session = opened as? LibraryEditingSession else { throw OwnerClosed() }
        announceLibrary(locator)
        try Task.checkCancellation()
        return session
    }
    /// A library that failed to load (or a file open as another type) leaves neither its owner nor the library mark on the
    /// file (editor-ux I2: a sheet behind a `Bad.SchLib` alias stays a sheet, asked on close).
    private func forgetLibrary(_ locator: String,_ owner: Owner,_ load: Task<any Sendable,any Error>) {
        entries[locator]?.owners[owner] = nil; entries[locator]?.holders.remove(owner)
        if entries[locator]?.load == nil || entries[locator]?.load == load { libraryLocators.remove(locator) }
    }
    public func releaseLibraryOwner(_ owner: Owner) async { await release(owner) }

    /// Read-only previews borrow a snapshot, never a hidden owner that changes last-tab close.
    public func existingLibrary(at url: URL) async -> LibraryEditingSession? {
        let locator = Self.locator(url.path)
        guard libraryLocators.contains(locator),let load = entries[locator]?.load else { return nil }
        return try? await load.value as? LibraryEditingSession
    }
    public func libraryEvents() -> AsyncStream<String> {
        let (stream,continuation) = AsyncStream.makeStream(of:String.self,bufferingPolicy:.bufferingNewest(64))
        let id = UUID(); libraryObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeLibraryObserver(id) } }
        return stream
    }
    private func removeLibraryObserver(_ id: UUID) { libraryObservers[id] = nil }
    private func announceLibrary(_ locator: String) { for continuation in libraryObservers.values { continuation.yield(locator) } }
    /// A library file written outside its own session (an IntLib an embedded library's save replaced): its catalog views reload.
    public func announceChange(of file: URL) { announceLibrary(Self.locator(file.path)) }
    /// Reserve last-viewer libraries before any close decision. Non-last viewers detach only at commit. `sheetOwners`: closing
    /// projects; their sheets no other owner references are reserved too, clean ones included (editor-ux I2: no edit lands
    /// between the decisions and the close), and every sheet and PcbDoc they reference stays out of other batches until this
    /// one ends, its owners released (B39: a simultaneous close in another window cannot also count this one as an owner).
    public func prepareLibraryClose(owners: Set<Owner>,sheetOwners: Set<Owner> = []) async throws -> LibraryCloseBatch {
        let closingOwners = owners.union(sheetOwners)
        let locators = libraryLocators.filter { locator in entries[locator]?.owners.keys.contains(where: closingOwners.contains) == true }.sorted()
        // A sheet by the path a closing owner asked for it with (a project's SchDoc reference, a lone SchDoc), not its
        // locator: a symlink `A.SchDoc` to `payload.bin` is a sheet too.
        let sheets = entries.keys.filter { !libraryLocators.contains($0) && entries[$0]!.owners.contains { owner, path in sheetOwners.contains(owner) && [".schdoc", ".pcbdoc"].contains { path.lowercased().hasSuffix($0) } } }.sorted()
        guard owners.isDisjoint(with: closed), locators.allSatisfy({ reservedLibraries[$0] == nil && entries[$0]?.retiring == nil }) else { throw CommandError.refused(reason:"A library is already closing") }
        guard sheets.allSatisfy({ reservedLibraries[$0] == nil }) else { throw CommandError.refused(reason:"A sheet or board is closing in another window; finish that close first") }
        let id = UUID()
        for locator in locators + sheets { reservedLibraries[locator] = id }
        libraryBatches[id] = LibraryBatch(owners:owners,locators:locators,sheetOwners:sheetOwners,touchedSheets:sheets)
        var items: [LibraryCloseItem] = [], sheetItems: [SheetCloseItem] = []
        do {
            for locator in locators {
                guard let entry = entries[locator],
                      Set(entry.owners.keys).subtracting(entry.libraryCompilers).isSubset(of:owners),
                      (!Set(entry.owners.keys).isDisjoint(with:owners) || Set(entry.owners.keys).isSubset(of:closingOwners)),
                      let load = entry.load else { continue }
                let loaded: any Sendable
                do { loaded = try await load.value } catch { continue }
                guard let session = loaded as? LibraryEditingSession else { continue }
                let token: UUID
                do { token = try await session.reserveClose() }
                catch { throw LibraryCloseFailure(url:session.url,reason:String(describing:error)) }
                libraryBatches[id]?.sessions.append((session,token))
                let state = await session.state()
                if state.dirty { libraryBatches[id]?.unresolved.insert(ObjectIdentifier(session)) }
                items.append(.init(session:session,state:state))
            }
            for locator in sheets {
                guard let entry = entries[locator],Set(entry.owners.keys).isSubset(of:sheetOwners),let load = entry.load,
                      let loaded = try? await load.value,
                      let current = entries[locator],Set(current.owners.keys).isSubset(of:sheetOwners),current.load == load else { continue }
                // From here other owners' requests wait (`session`); nothing suspended since the owners were checked. A board
                // waits likewise while the close decides it with the project editors (B39), and is read again after.
                guard let session = loaded as? SheetEditingSession else {
                    if loaded is PcbEditingSession { libraryBatches[id]?.reservedSheets.insert(locator) }
                    continue
                }
                libraryBatches[id]?.reservedSheets.insert(locator)
                let token: UUID
                do { token = try await session.reserveClose() }
                catch { throw LibraryCloseFailure(url:URL(filePath:locator),reason:String(describing:error)) }
                libraryBatches[id]?.sheets.append((session,token))
                let dirty = await session.state().dirty
                if dirty { libraryBatches[id]?.unresolved.insert(ObjectIdentifier(session)) }
                sheetItems.append(.init(session:session,path:locator,dirty:dirty))
            }
            try Task.checkCancellation()
            return .init(id:id,items:items,sheets:sheetItems)
        } catch { await cancelLibraryClose(.init(id:id,items:[],sheets:[])); throw error }
    }
    public func cancelLibraryClose(_ ticket: LibraryCloseBatch) async {
        guard let batch = libraryBatches.removeValue(forKey:ticket.id) else { return }
        for (session,token) in batch.sessions { await session.cancelClose(token) }
        for (session,token) in batch.sheets { await session.cancelClose(token) }
        for locator in batch.locators + batch.touchedSheets { reservedLibraries[locator] = nil }
        for waiter in batchWaiters.removeValue(forKey:ticket.id) ?? [] { waiter.resume() }
    }
    public func saveLibraryClose(_ ticket: LibraryCloseBatch,session: LibraryEditingSession) async throws {
        guard let (_,token) = libraryBatches[ticket.id]?.sessions.first(where: { $0.0 === session }) else { throw CommandError.refused(reason:"Invalid close reservation") }
        try await session.saveClose(token)
        libraryBatches[ticket.id]?.unresolved.remove(ObjectIdentifier(session))
    }
    public func discardLibraryClose(_ ticket: LibraryCloseBatch,session: LibraryEditingSession) async throws {
        guard let (_,token) = libraryBatches[ticket.id]?.sessions.first(where: { $0.0 === session }) else { throw CommandError.refused(reason:"Invalid close reservation") }
        _ = try await session.discardClose(token)
        libraryBatches[ticket.id]?.unresolved.remove(ObjectIdentifier(session))
    }
    /// A sheet of the batch, saved or discarded (back to its saved content, history cleared) under its close reservation.
    public func saveLibraryClose(_ ticket: LibraryCloseBatch,sheet: SheetEditingSession) async throws {
        guard let (_,token) = libraryBatches[ticket.id]?.sheets.first(where: { $0.0 === sheet }) else { throw CommandError.refused(reason:"Invalid close reservation") }
        try await sheet.saveClose(token)
        libraryBatches[ticket.id]?.unresolved.remove(ObjectIdentifier(sheet))
    }
    public func discardLibraryClose(_ ticket: LibraryCloseBatch,sheet: SheetEditingSession) async throws {
        guard let (_,token) = libraryBatches[ticket.id]?.sheets.first(where: { $0.0 === sheet }) else { throw CommandError.refused(reason:"Invalid close reservation") }
        _ = try await sheet.discardClose(token)
        libraryBatches[ticket.id]?.unresolved.remove(ObjectIdentifier(sheet))
    }
    /// The closed sheets leave the store (a waiting request of another owner reads the file again) and the closing projects
    /// leave as owners (`release`) before another close can count them: a sheet another window keeps is its own from here on.
    public func commitLibraryClose(_ ticket: LibraryCloseBatch) async throws {
        guard let batch = libraryBatches[ticket.id],batch.unresolved.isEmpty else { throw CommandError.refused(reason:"Close decisions are incomplete") }
        for (session,token) in batch.sessions {
            let remaining = Set(entries[Self.locator(session.url.path)]?.owners.keys.map { $0 } ?? []).subtracting(batch.owners.union(batch.sheetOwners))
            if remaining.isEmpty { try await session.completeClose(token) }
            else { await session.cancelClose(token) }
        }
        for (session,token) in batch.sheets { try await session.completeClose(token) }
        for locator in batch.reservedSheets {
            // A board the close did not decide (still dirty) stays with its edits; a decided one is read again.
            if let board = (try? await entries[locator]?.load?.value) as? PcbEditingSession, await board.state().dirty { continue }
            entries[locator] = nil
        }
        for owner in batch.sheetOwners { await release(owner) }
        for locator in batch.touchedSheets { reservedLibraries[locator] = nil }
        var releases: [@Sendable () async -> Void] = []
        for locator in batch.locators {
            for owner in batch.owners { entries[locator]?.owners[owner] = nil; entries[locator]?.holders.remove(owner) }
            if entries[locator]?.owners.isEmpty == true {
                entries[locator] = nil; libraryLocators.remove(locator); announceLibrary(locator)
                releases += abandonedLibraryScopes.removeValue(forKey:locator) ?? []
            }
            reservedLibraries[locator] = nil
        }
        closed.formUnion(batch.owners); libraryBatches[ticket.id] = nil
        for waiter in batchWaiters.removeValue(forKey:ticket.id) ?? [] { waiter.resume() }
        for release in releases { await release() }
    }
    public func abandonLibrary(_ owner: Owner,releaseScopes: @escaping @Sendable () async -> Void) async {
        for locator in libraryLocators.sorted() {
            while let batch = reservedLibraries[locator] { await withCheckedContinuation { batchWaiters[batch,default:[]].append($0) } }
        }
        let locators = libraryLocators.filter { entries[$0]?.owners[owner] != nil }
        for locator in locators { abandonedLibraryScopes[locator,default:[]].append(releaseScopes) }
        await release(owner)
        for locator in locators where entries[locator] == nil || entries[locator]?.load == nil {
            for release in abandonedLibraryScopes.removeValue(forKey:locator) ?? [] { await release() }
        }
        if locators.isEmpty { await releaseScopes() }
    }
    /// A library or sheet no owner references any more with unsaved edits (a scene that went away without asking).
    public func hasOrphanedEditingWork() async -> Bool {
        for entry in entries.values where entry.owners.isEmpty {
            guard let load = entry.load,let opened = try? await load.value else { continue }
            if let session = opened as? LibraryEditingSession,await session.state().dirty { return true }
            if let session = opened as? SheetEditingSession,await session.state().dirty { return true }
            if let session = opened as? PcbEditingSession,await session.state().dirty { return true }
        }
        for entry in dbLibEditors.values where entry.owners.isEmpty {
            if let editor = try? await entry.load.value, await editor.state().dirty { return true }
        }
        return false
    }

    private func hadIncarnation(_ locator: String) -> Bool { entries[locator]?.incarnation != nil }

    /// The document ID for bytes read from a document's file: its last incarnation's when the bytes are the same, else a
    /// new one (`reread`: the file changed since an earlier read).
    private func incarnation(of locator: String, _ content: Fingerprint) -> (id: DocumentID, reread: Bool) {
        let old = entries[locator]?.incarnation, same = old?.content == content
        let id = same ? old!.id : newDocumentID()
        entries[locator, default: Entry()].incarnation = (id, content)
        return (id, old != nil && !same)
    }

    /// Forwards a document's new versions to every owner. A file changed on disk while evicted: its owners' scenes, pickers
    /// and compiles follow the new incarnation.
    private func watch<D>(_ locator: String, _ session: DocumentSession<D>, reread: Bool) async {
        lastSerial += 1
        entries[locator, default: Entry()].live = (lastSerial, ObjectIdentifier(session))
        entries[locator]!.failing = false
        let versions = await session.publications()
        Task { [weak self] in for await version in versions { await self?.changed(locator, version.token) } }
        if reread { await changed(locator, await session.current.token) }
    }

    private func changed(_ locator: String, _ token: VersionToken) async {
        if libraryLocators.contains(locator) { announceLibrary(locator) }
        guard let entry = entries[locator] else { return }
        if let replaced = entry.picker, replaced.version != token { entries[locator]?.replacedPicker = (replaced.serial, replaced.value); entries[locator]?.picker = nil }
        for (owner, path) in entry.owners { await projects[owner]?.value?.documentChanged(path, token) }
    }

    private func failed(_ locator: String) async {
        guard let entry = entries[locator], !entry.failing else { return }
        entries[locator]!.failing = true
        for (owner, path) in entry.owners { await projects[owner]?.value?.documentFailed(path) }
    }

    /// The serial of `session` while it is the open session of the document; nil once it was evicted or replaced.
    func serial(of session: any AnyObject & Sendable, at locator: String) -> Int? {
        entries[locator]?.live.flatMap { $0.session == ObjectIdentifier(session) ? $0.serial : nil }
    }

    /// The serial of the document's open session; nil while it is not open.
    func liveSerial(_ locator: String) -> Int? { entries[locator]?.live?.serial }

    /// The ID the document was last read as.
    func incarnationID(_ locator: String) -> DocumentID? { entries[locator]?.incarnation?.id }

    /// What an evicted document left to the compile; nil while it is open. The owner compiling from it registers as one of
    /// its owners (path, compile input) without holding or opening it: its edits reach that owner, and the entry stays while
    /// that owner references it.
    func kept(_ locator: String, path: String, for owner: Owner, project: ProjectSession) throws -> (id: DocumentID, version: VersionToken, value: any Sendable)? {
        guard !closed.contains(owner) else { throw OwnerClosed() }
        guard let entry = entries[locator], entry.load == nil, let kept = entry.kept else { return nil }
        projects[owner] = WeakProject(value: project)
        entries[locator]!.owners[owner] = path
        entries[locator]!.compiled = true
        return kept
    }

    /// The picker built for that session (serial) and version, if it is the last one built.
    func picker(_ locator: String, serial: Int, version: VersionToken) -> PCBPicker? {
        entries[locator]?.picker.flatMap { $0.serial == serial && $0.version == version ? $0.value : nil }
    }
    /// The last picker built for that session, of any version (a new version's picker reuses its board-wide facts).
    func lastPicker(_ locator: String, serial: Int) -> PCBPicker? {
        guard let entry = entries[locator] else { return nil }
        if let kept = entry.picker { return kept.serial == serial ? kept.value : nil }
        return entry.replacedPicker.flatMap { $0.serial == serial ? $0.value : nil }
    }
    func pickerEpoch(_ locator: String, serial: Int) -> Int? {
        guard entries[locator]?.live?.serial == serial else { return nil }
        return entries[locator]?.pickerEpoch
    }
    var retainedPCBPickerCount: Int { entries.values.reduce(0) { $0 + ($1.picker != nil ? 1 : 0) + ($1.replacedPicker != nil ? 1 : 0) } }

    /// A pressure-obsolete picker still answers its requester, but is not retained. A gone session must retry.
    func install(_ picker: PCBPicker, version: VersionToken, at locator: String, serial: Int, epoch: Int) -> Bool {
        guard entries[locator]?.live?.serial == serial else { return false }
        if entries[locator]!.pickerEpoch == epoch { entries[locator]!.picker = (serial, version, picker); entries[locator]!.replacedPicker = nil }
        return true
    }

    /// Trims only already-open PCB sessions. No document is loaded, retired or stripped of its editing/compile state.
    public func trimPCBSceneCaches() async {
        let opened = entries.compactMap { locator, entry -> (String, Int, Task<any Sendable, any Error>)? in
            guard let live = entry.live, let load = entry.load else { return nil }
            return (locator, live.serial, load)
        }
        for (locator, serial, load) in opened {
            guard let loaded = try? await load.value, entries[locator]?.live?.serial == serial, entries[locator]?.load == load else { continue }
            let binary = (loaded as? PcbEditingSession)?.session, ascii = loaded as? DocumentSession<AsciiPcbDocument>
            guard binary != nil || ascii != nil else { continue }
            entries[locator]!.picker = nil; entries[locator]!.replacedPicker = nil; entries[locator]!.pickerEpoch &+= 1
            if let binary { await binary.trimPCBSceneContexts() }
            else if let ascii { await ascii.trimPCBSceneContexts() }
        }
    }

    // MARK: Eviction (step 5)

    /// An owner's eviction pass: it holds the documents in `keeping` (paths as it names them; its open tabs) and releases
    /// the rest; those no owner holds then go when idle for at least `idle` (nil: at once, under memory pressure). A document
    /// asked for while this decides is kept; one edited, with a transaction in flight or a client in control is kept
    /// (`DocumentSession.retire`, atomic: it refuses edits once retired). `checkpoint` (tests) runs before each decision.
    func evict(_ owner: Owner, keeping: Set<String>, idleFor idle: Duration?, checkpoint: (@Sendable (String) async -> Void)?) async {
        guard !closed.contains(owner) else { return }
        var mine: [String] = []
        for (locator, entry) in entries {
            guard let path = entry.owners[owner] else { continue }
            if keeping.contains(path) { entries[locator]!.holders.insert(owner) } else { entries[locator]!.holders.remove(owner); mine.append(locator) }
        }
        await evict(mine, idleFor: idle) { [owner] locator in
            if let path = self.entries[locator]?.owners[owner] { await checkpoint?("evict \(path)") }
        }
    }

    private func evict(_ locators: [String], idleFor idle: Duration?, before decide: (String) async -> Void) async {
        for locator in locators {
            guard let entry = entries[locator], let load = entry.load, entry.retiring == nil else { continue }
            let asked = entry.requests
            func eligible() -> Bool {
                guard let e = entries[locator], e.load == load, e.retiring == nil, e.requests == asked, e.holders.isEmpty else { return false }
                guard let idle else { return true }
                return e.used.duration(to: .now) >= idle
            }
            guard eligible(), let opened = try? await load.value, let session = opened as? any EvictableSession else { continue }
            await decide(locator)
            // From the check to the decision nothing suspends here, and requests meanwhile wait for the decision.
            guard eligible() else { continue }
            let compiled = entries[locator]?.compiled == true
            let deciding: Deciding = (load: load, retired: Task {
                guard await session.retire() else { return (false, nil) }
                // DF-1546: no window holds it any more, so its pour engine build (the open's warm-up) stops here and lets go of the board.
                await (opened as? PcbEditingSession)?.session.dropPourEngine()
                // Capture only after retirement: an edit saved during the decision must leave its actual token and value.
                var keep: Kept?
                if compiled {
                    if let sheet = (opened as? SheetEditingSession)?.session, let connectivity = try? await sheet.connectivity() {
                        keep = (await sheet.current.document.schematic.document, connectivity.version, connectivity.value)
                    } else if let board = (opened as? PcbEditingSession)?.session, let side = try? await board.side() {
                        keep = (await board.current.document.board.document, side.version, side.value)
                    }
                }
                return (true, keep)
            })
            entries[locator]!.retiring = deciding
            await settle(locator, deciding)
        }
    }

    /// Applies an eviction's decision, once (the eviction, or a request waiting on it, whichever resumes first): a retired
    /// session leaves with its picker, and its owners drop their scenes of it; one that could not retire stays.
    private func settle(_ locator: String, _ deciding: Deciding) async {
        let (retired, kept) = await deciding.retired.value
        guard entries[locator]?.retiring?.load == deciding.load else { return }
        entries[locator]!.retiring = nil
        guard retired, entries[locator]!.load == deciding.load else { return }
        entries[locator]!.load = nil; entries[locator]!.live = nil; entries[locator]!.picker = nil; entries[locator]!.replacedPicker = nil
        entries[locator]!.kept = kept
        let owners = entries[locator]!.owners
        if owners.isEmpty { entries[locator] = nil }
        for (owner, path) in owners { await projects[owner]?.value?.documentEvicted(path) }
    }

    /// An owner closed (a project or free document, its window): it holds and references nothing any more, and the documents
    /// no other owner references go at once, as under memory pressure.
    /// ponytail: an edited document no owner references stays (retire refuses) until the editor's save or discard decides.
    func release(_ owner: Owner) async {
        try? await snapshotUnsavedWork()
        closed.insert(owner)
        projects[owner] = nil
        var orphans: [String] = []
        for (locator, entry) in entries where entry.owners[owner] != nil {
            entries[locator]!.owners[owner] = nil
            entries[locator]!.holders.remove(owner)
            entries[locator]!.libraryCompilers.remove(owner)
            if entries[locator]!.owners.isEmpty { orphans.append(locator) }
        }
        await evict(orphans, idleFor: nil) { _ in }
        for locator in orphans where entries[locator]?.owners.isEmpty == true && entries[locator]?.load == nil && entries[locator]?.retiring == nil {
            entries[locator] = nil
        }
    }
}

extension DocumentStore {
    /// Access changed (a folder granted): the open sheets among `locators` whose linked images could not be read try them
    /// again in place (`SchematicDocument.reloadingLinkedImages`, published by the existing session as a new version that keeps
    /// its tables and object IDs: selections and transactions of other owners stay valid). Every owner hears of it as of any
    /// version. Returns the sheets refreshed; one with a transaction in flight or a client in control is skipped.
    func refreshUnreadableImages(_ locators: [String]) async -> [String] {
        var refreshed: [String] = []
        for locator in locators {
            guard let load = entries[locator]?.load,
                  let sheet = (try? await load.value as? SheetEditingSession)?.session,
                  !(await sheet.current.document.schematic.imageProblems.isEmpty) else { continue }
            // Images resolve next to the file itself (its locator), whichever owner's spelling opened it.
            let source = URL(filePath: locator)
            if await sheet.refresh({ $0.reloadingLinkedImages(sourceURL: source) }) { refreshed.append(locator) }
        }
        return refreshed
    }
}

/// Identifies a file's bytes: their count and the first 64 bits of their SHA-256. Equal fingerprints read the same document
/// again. CryptoKit's code is optimized in every build: a Swift loop over the bytes took 217 ms of the TI board's (60 MB) open
/// in Debug.
struct Fingerprint: Equatable, Sendable {
    let count: Int, hash: UInt64
    init(_ data: Data) {
        count = data.count
        hash = SHA256.hash(data: data).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
    }
}

/// A document session of any document type, as the store keeps them (eviction asks whether one was edited).
protocol EvictableSession: Sendable { func retire() async -> Bool }
extension DocumentSession: EvictableSession {}


public struct CatalogCloseItem: Sendable {
    public let session: CatalogSession
    public let state: CatalogState
}
public struct CatalogCloseBatch: Sendable {
    let id: UUID
    public let items: [CatalogCloseItem]
}

public struct CatalogCloseFailure: Error, CustomStringConvertible, Sendable {
    public let url: URL
    public let reason: String
    public var description: String { "Cannot close \(url.lastPathComponent): \(reason)" }
}

public struct LibraryCloseItem: Sendable {
    public let session: LibraryEditingSession
    public let state: LibraryEditingState
}
public struct LibraryCloseBatch: Sendable {
    let id: UUID
    public let items: [LibraryCloseItem]
    public let sheets: [SheetCloseItem]
}
/// A reserved sheet of a close batch; `path`: its locator.
public struct SheetCloseItem: Sendable {
    public let session: SheetEditingSession
    public let path: String
    public let dirty: Bool
}

public struct LibraryCloseFailure: Error, CustomStringConvertible, Sendable {
    public let url: URL
    public let reason: String
    public var description: String { "\(url.lastPathComponent): \(reason)" }
}
