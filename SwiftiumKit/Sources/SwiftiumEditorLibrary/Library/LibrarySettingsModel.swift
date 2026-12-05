import Foundation
import Observation
import Synchronization
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

@MainActor @Observable public final class LibrarySettingsModel {
    /// A fingerprint in groups of four hex digits.
    public static func groupedFingerprint(_ fingerprint: String) -> String {
        let hex = Array(fingerprint.replacingOccurrences(of: ":", with: "").uppercased())
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<min($0 + 4, hex.count)]) }.joined(separator: " ")
    }
    public static let shared: LibrarySettingsModel = {
        #if DEBUG
        if let path = EditorSettings.store.string(forKey: "librarySettingsPath") { return LibrarySettingsModel(url: URL(filePath: path)) }
        #endif
        return LibrarySettingsModel()
    }()
    public private(set) var libraries: [RegisteredLibraryStatus] = []
    public var error: String?
    public private(set) var busy = false
    public var notice: String?
    public var selection: UUID?
    public var pendingOpen: UUID?
    /// Live DbLib statuses (N6) by library: only what the session's status carries, never credentials.
    public private(set) var connections: [UUID: DatabaseConnectionStatus] = [:]
    public private(set) var connecting: UUID?
    @ObservationIgnored private var live: (id: UUID, owner: DocumentStore.Owner, source: URL, started: Bool, session: CatalogSession, options: DatabaseConnectionOptions)?
    @ObservationIgnored public var catalogStore = DocumentStore.shared
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored public var openLive: @MainActor (DocumentStore, URL, DocumentStore.Owner, DatabaseConnectionOptions) async throws -> CatalogSession = {
        try await $0.catalog(at: $1, for: $2, connectionOptions: $3)
    }
    @ObservationIgnored private var registry: LibraryRegistry?
    @ObservationIgnored private var loading: Task<LibraryRegistry, Error>?
    @ObservationIgnored private let configurationURL: URL
    @ObservationIgnored public var startLocationAccess: @MainActor (URL) -> Bool = { SecurityScopedAccess.platform.start($0) }
    public init(url: URL? = nil, stopLocationAccess: @escaping @Sendable (URL) -> Void = { SecurityScopedAccess.platform.stop($0) }) {
        templateScopes = SecurityScopes(stopAccess: stopLocationAccess)
        configurationURL = url ?? (EditorSettings.isTesting
            ? FileManager.default.temporaryDirectory.appending(path: "SwiftiumTests-" + UUID().uuidString, directoryHint: .isDirectory)
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appending(path: "Swiftium", directoryHint: .isDirectory).appending(path: "libraries.json")
    }
    public func load() async {
        do { _ = try await store(); await refresh() }
        catch { self.error = "\(error)" }
    }
    public func reload() async {
        guard !busy else { return }
        await serialized {
            self.registry = nil
            self.loading?.cancel(); self.loading = nil
            await self.load()
            await self.reconcileTemplateRoots()
            await self.publishFootprints()
        }
    }
    /// Gives `catalogStore` the enabled installed PcbLibs, whose footprint names the project compile check reads
    /// (`DocumentStore.installedPcbLibraries`): at start and after every settings change. A library keeps its access while it
    /// stays enabled at the same path (an in-flight compile may still read it); a disabled, removed or relinked one is
    /// released. A source whose saved access does not resolve is published as unavailable (the compile reports it).
    public func publishFootprintLibraries() async { await serialized { await self.publishFootprints() } }
    @ObservationIgnored private var footprintLeases: [UUID: (owner: DocumentStore.Owner, path: String)] = [:]
    private func publishFootprints() async {
        var urls: [URL] = [], unavailable: [String] = [], enabled = Set<UUID>()
        // An unreadable or invalid settings file keeps the last publication and leases; a missing one is an empty registry.
        guard let registry = try? await store() else { return }
        for entry in await registry.libraries(enabledOnly: true) where entry.kind == .pcblib {
            guard let url = try? await registry.resolveLocations(entry.id).urls[.source] else {
                unavailable.append(entry.locations[.source] ?? entry.id.uuidString)
                if let old = footprintLeases.removeValue(forKey: entry.id) { templateScopes.release(old.owner) }
                continue
            }
            enabled.insert(entry.id)
            urls.append(url)
            if footprintLeases[entry.id]?.path == url.path { continue }
            if let old = footprintLeases.removeValue(forKey: entry.id) { templateScopes.release(old.owner) }
            // Recorded only when access started, so a failed start is retried at the next publication.
            if startLocationAccess(url) { let owner = DocumentStore.Owner.make(); footprintLeases[entry.id] = (owner, url.path); templateScopes.hold(url, for: owner) }
        }
        // The enabled catalogs (ECO footprint lookup, EC1): all their locations leased as one, keyed like the PcbLibs.
        var catalogs: [ResolvedLibraryLocations] = []
        for entry in await registry.libraries(enabledOnly: true) where [.dblib, .sqlite, .intlib].contains(entry.kind) {
            guard let locations = try? await registry.resolveLocations(entry.id), locations.urls[.source] != nil,
                  !(entry.kind == .dblib && locations.unavailable.contains(.catalog)) else { continue }
            enabled.insert(entry.id)
            catalogs.append(locations)
            let path = locations.urls.values.map(\.path).sorted().joined(separator: "\n")
            if footprintLeases[entry.id]?.path == path { continue }
            if let old = footprintLeases.removeValue(forKey: entry.id) { templateScopes.release(old.owner) }
            let started = locations.urls.values.filter { startLocationAccess($0) }
            if !started.isEmpty { let owner = DocumentStore.Owner.make(); footprintLeases[entry.id] = (owner, path); for url in started { templateScopes.hold(url, for: owner) } }
        }
        await catalogStore.setInstalledPcbLibraries(urls, unavailable: unavailable)
        await catalogStore.setInstalledCatalogs(catalogs)
        for id in Array(footprintLeases.keys) where !enabled.contains(id) {
            if let old = footprintLeases.removeValue(forKey: id) { templateScopes.release(old.owner) }
        }
    }
    public func store() async throws -> LibraryRegistry {
        if let registry { return registry }
        if loading == nil { let url = configurationURL; loading = Task.detached { try LibraryRegistry(url: url) } }
        let task = loading!
        do {
            let result = try await task.value
            guard loading == task else { return try await store() }
            registry = result; loading = nil; error = nil
            return result
        } catch { if loading == task { loading = nil }; throw error }
    }
    public func refresh() async { if let registry { libraries = await registry.statuses() } }
    /// Whether Libraries binds a Local SQLite to this DbLib, its bookmark resolvable or not; nil while the settings are unreadable.
    public func localBindingConfigured(_ source: URL) async -> Bool? {
        guard let registry = try? await store() else { return nil }
        return await registry.library(at: source)?.locations[.catalog] != nil
    }
    /// The registered library for `source` (its id connects a live DbLib); nil when it is not registered or the settings are unreadable.
    public func registeredLibrary(at source: URL) async -> RegisteredLibrary? {
        guard let registry = try? await store() else { return nil }
        return await registry.library(at: source)
    }
    /// The connection status stored for the library registered at `source`, with or without a live session (a failed first connection holds none); nil when unregistered or never tried.
    public func connectionStatus(for source: URL) async -> DatabaseConnectionStatus? {
        guard let id = await registeredLibrary(at: source)?.id else { return nil }
        return connections[id]
    }
    /// The Local SQLite path Libraries binds to `source`; nil when none is known.
    public func localBindingPath(_ source: URL) async -> String? {
        guard let registry = try? await store() else { return nil }
        return await registry.library(at: source)?.locations[.catalog]
    }
    /// The supplier field mapping saved for `source`; empty when it is not registered or the settings are unreadable.
    public func supplierFields(for source: URL) async -> [String: String] {
        guard let registry = try? await store() else { return [:] }
        return await registry.supplierFields(at: source) ?? [:]
    }
    /// Merges the changes into the saved mapping (the registry actor serializes it; no location or lease changes, so no `change`); nil when `source` is not registered.
    public func mergeSupplierFields(_ changes: [String: String?], undecided: Set<String> = [], for source: URL) async throws -> [String: String]? {
        let merged = try await store().mergeSupplierFields(changes, undecided: undecided, at: source)
        if merged != nil { supplierFieldsVersion += 1 }
        return merged
    }
    /// Drops the saved mapping of `source` whole, in one registry turn (Settings > Libraries Reset); nil when it is not registered.
    public func resetSupplierFields(for source: URL) async throws -> [String: String]? {
        let reset = try await store().resetSupplierFields(at: source)
        if reset != nil { supplierFieldsVersion += 1 }
        return reset
    }
    /// The naming setting saved for `source`; the default (Automatic) when it is not registered or the settings are unreadable.
    public func naming(for source: URL) async -> NamingSetting {
        guard let registry = try? await store() else { return NamingSetting() }
        return await registry.naming(at: source) ?? NamingSetting()
    }
    /// Saves the naming setting of `source` (bumps `supplierFieldsVersion`; open catalog tabs re-read it at a draft's open and at Sync with Suppliers, and DbLib Home on the bump); a no-op when it is not registered.
    public func setNaming(_ setting: NamingSetting, for source: URL) async throws {
        if try await store().setNaming(setting, at: source) { supplierFieldsVersion += 1 }
    }
    /// The last detection (naming plan 5.3) of each library this session, by `DocumentStore.locator` of its source path: fed by an open catalog tab and a live DbLib connect.
    /// ponytail: a closed tab keeps its last detection (headers rarely change; DF-1214); a reconnect or a reopened tab replaces it.
    public private(set) var namingDetections: [String: NamingDetection] = [:]
    public func noteNamingDetection(_ detection: NamingDetection, for source: URL) {
        let key = DocumentStore.locator(source.path)
        if namingDetections[key] != detection { namingDetections[key] = detection }
    }
    /// A live connect or refresh detects over the enabled tables with columns (`DatabaseLibraryLive.discoveredTables`), keyed by the registered source path
    /// (what Settings reads), not the resolved one: a moved source keeps its detection line.
    private func noteLiveDetection(_ session: CatalogSession, entry: RegisteredLibrary, fallback: URL) async {
        let tables = await session.tables()
        guard tables.contains(where: { !$0.columns.isEmpty }) else { return }
        noteNamingDetection(NamingDetection.detect(tables), for: entry.locations[.source].map { URL(fileURLWithPath: $0) } ?? fallback)
    }
    public func namingDetection(for source: URL) -> NamingDetection? { namingDetections[DocumentStore.locator(source.path)] }
    /// Bumped by every mapping save made through this model (Map Fields, Apply, Settings), so Settings > Libraries re-reads the mapping it lists.
    public private(set) var supplierFieldsVersion = 0
    @discardableResult private func change(_ action: @escaping @MainActor (LibraryRegistry) async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true; defer { busy = false }
        // Queued behind any template listing, so no lease is taken while the mutation and reconcile run.
        return await serialized {
            do { try await action(self.store()); self.error = nil; await self.refresh(); await self.reconcileTemplateRoots(); await self.publishFootprints(); return true }
            catch { self.error = "\(error)"; await self.reconcileTemplateRoots(); return false }
        }
    }
    public func add(_ urls: [URL]) async {
        await change { registry in self.selection = try await registry.add(urls).first?.id }
    }
    public func setEnabled(_ entry: RegisteredLibrary, _ enabled: Bool) async {
        await change { try await $0.setEnabled(entry.id, enabled: enabled) }
    }
    public func remove(_ entry: RegisteredLibrary) async {
        await forget(entry.id)
        await change { try await $0.remove(entry.id); if self.selection == entry.id { self.selection = nil } }
    }
    public func pickerFailed(_ error: any Error) {
        let error = error as NSError
        if error.domain != NSCocoaErrorDomain || error.code != NSUserCancelledError { self.error = "Cannot access the selected location. Choose it again." }
    }
    public func setLocation(_ id: UUID, role: LibraryLocationRole, url: URL) async {
        await forget(id)
        if await change({ registry in try await registry.setLocation(id, role: role, url: url); if role == .libraryRoot { self.releaseTemplateRoot(id) } }) {
            notice = "Open the library to apply these settings. A tab showing only DbLib mappings reloads automatically. Close an open catalog before changing its connection; unsaved work stays in that tab."
        }
    }
    public func clearLocation(_ id: UUID, role: LibraryLocationRole) async {
        await forget(id)
        if await change({ try await $0.clearLocation(id, role: role) }) {
            notice = "Location removed. Open the library to apply the change; existing catalog tabs keep their work and access."
        }
    }
    // MARK: Live DbLib (N6)

    /// Selecting an enabled live DbLib connects it once; Refresh reconnects on demand.
    public func connectIfNeeded(_ id: UUID?) async {
        guard let id, connections[id] == nil, let entry = libraries.first(where: { $0.library.id == id })?.library, entry.enabled, entry.isLive else { return }
        await connect(id)
    }
    /// Connects a live DbLib with its saved options, or refreshes the session already held with them (the store's pooled session, which
    /// an open live tab shares: its status rows are the sum of the table counts, and a failure is the failed status, never a cached copy).
    public func connect(_ id: UUID) async {
        guard connecting == nil else { return }
        connecting = id
        let work = Task { await self.connectNow(id) }
        pending = work
        await work.value
        if pending == work { pending = nil }
        connecting = nil
    }
    private func connectNow(_ id: UUID) async {
        do {
            let resolved = try await store().resolveLocations(id), options = resolved.library.connectionOptions
            if let live, live.id == id, live.options == options {
                do { try await live.session.refresh() } catch {}
                connections[id] = await live.session.connectionStatus
                await noteLiveDetection(live.session, entry: resolved.library, fallback: live.source)
                return
            }
            await releaseHeld()
            guard resolved.library.isLive, let source = resolved.urls[.source] else {
                throw LibrarySettingsError.invalid("Source library access is unavailable. Relink Source.")
            }
            let owner = DocumentStore.Owner.make(), started = startLocationAccess(source)
            do {
                let session = try await openLive(catalogStore, source, owner, options)
                live = (id, owner, source, started, session, options)
                connections[id] = await session.connectionStatus
                await noteLiveDetection(session, entry: resolved.library, fallback: source)
            } catch { await release(owner, source: source, started: started); throw error }
        } catch is CancellationError {} catch {
            connections[id] = (error as? DatabaseConnectionError)?.status ?? .failed(errorClass: "DbLib", message: "\(error)")
        }
    }
    public func allowUnencrypted(_ entry: RegisteredLibrary, _ allow: Bool) async {
        if await change({ try await $0.setEncryption(entry.id, allow ? .allowUnencrypted : .required) }) { await connect(entry.id) }
    }
    public func trustCertificate(_ entry: RegisteredLibrary, fingerprint: String) async {
        await setConnectionOptions(entry.id, encryption: entry.encryption, pin: fingerprint)
    }
    /// The app's only `setConnectionOptions` call that reconnects (`connectionEdited` only drops a pin).
    private func setConnectionOptions(_ id: UUID, encryption: LibraryEncryption, pin: String?) async {
        if await change({ try await $0.setConnectionOptions(id, encryption: encryption, pinnedCertificateSHA256: pin) }) { await connect(id) }
    }
    /// B1906: Home's Connection sheet saved this DbLib's connection string. The held session and status are stale; a certificate pin of
    /// another endpoint is dropped, as a new Source drops it (no reconnect here: the tab reconnects with the new string).
    public func connectionEdited(_ entry: RegisteredLibrary, endpoint: LibraryCertificateEndpoint?) async {
        await forget(entry.id)
        guard entry.pinnedCertificateSHA256 != nil, entry.pinnedCertificateEndpoint != endpoint else { return }
        await change { try await $0.setConnectionOptions(entry.id, encryption: entry.encryption, pinnedCertificateSHA256: nil) }
    }
    /// Settings closed: pending connection or refresh work finishes first, so a late session is released with its grant, not leaked.
    public func releaseConnection() async {
        await pending?.value
        await releaseHeld()
    }
    /// The live session Settings holds for library `id`, if connected.
    func liveSession(_ id: UUID) -> CatalogSession? { live?.id == id ? live?.session : nil }
    private func releaseHeld() async {
        guard let held = live else { return }
        live = nil
        await release(held.owner, source: held.source, started: held.started)
    }
    /// A changed source, binding or removal makes the known status stale.
    private func forget(_ id: UUID) async {
        if live?.id == id || connecting == id { await releaseConnection() }
        connections[id] = nil
    }
    private func release(_ owner: DocumentStore.Owner, source: URL, started: Bool) async {
        let stop: @Sendable () async -> Void = { if started { SecurityScopedAccess.platform.stop(source) } }
        if await catalogStore.releaseCatalog(owner) { await stop() } else { await catalogStore.abandonCatalog(owner, releaseScopes: stop) }
    }

    public func configure(_ source: URL) async throws -> RegisteredLibrary {
        let registry = try await store()
        let added = try await registry.add([source], enabled: false); await refresh()
        return added[0]
    }
    /// The picker borrows configured grants for its lifetime, without opening tabs or enabling libraries.
    public func partLocations(scopes: SecurityScopes, owner: DocumentStore.Owner) async throws -> [ResolvedLibraryLocations] {
        let registry = try await store()
        var result: [ResolvedLibraryLocations] = []
        for entry in await registry.libraries(enabledOnly: true) where [.schlib, .intlib, .dblib, .sqlite].contains(entry.kind) {
            let locations = try await registry.resolveLocations(entry.id)
            for url in locations.urls.values {
                if startLocationAccess(url) { scopes.hold(url, for: owner) }
                scopes.share(covering: url.path, for: owner)
            }
            result.append(locations)
        }
        return result
    }
    /// The `.xlsx`/`.xltx` workbooks in the enabled libraries' `Templates` folders: in the library folder, one level below it
    /// (`<library folder>/ParalaX/Templates`), or beside the library file. Library folder access stays open, so a chosen
    /// template can be bookmarked (Output Settings starts and bookmarks it, and the output run reads it through that
    /// bookmark), until the library is disabled, removed or relinked, a listing no longer finds that root, or the model goes. A listing
    /// runs serialized with settings changes and reloads, so it never starts a lease for a stale root.
    public func templateFiles() async -> [URL] {
        guard !Task.isCancelled else { return [] }
        let cancelled = Mutex(false)
        let (found, listedRoots) = await withTaskCancellationHandler {
            await serialized { () -> ([URL], [(id: UUID, root: URL)]) in
            guard let registry = try? await self.store() else { return ([], []) }
            var roots: [(id: UUID, root: URL)] = [], folders: [URL] = []
            for entry in await registry.libraries(enabledOnly: true) {
                guard let locations = try? await registry.resolveLocations(entry.id) else { continue }
                if let root = locations.urls[.libraryRoot] { roots.append((entry.id, root)); folders.append(root) }
                if let source = locations.urls[.source] { folders.append(source.deletingLastPathComponent()) }
            }
            let listed = Set(roots.map(\.id))
            // The unstructured queue task does not inherit cancellation: a cancelled caller starts no lease.
            let skip = cancelled.withLock { $0 }
            for (id, root) in roots where !skip && self.templateRoots[id]?.path != root.path {
                self.releaseTemplateRoot(id)
                let owner = DocumentStore.Owner.make()
                self.templateRoots[id] = (owner, root.path)
                if self.startLocationAccess(root) { self.templateScopes.hold(root, for: owner) }
            }
            for id in self.templateRoots.keys where !listed.contains(id) { self.releaseTemplateRoot(id) }
            let scan = folders
            return (await Task.detached { Self.templates(in: scan) }.value, roots)
            }
        } onCancel: { cancelled.withLock { $0 = true } }
        guard !Task.isCancelled else { return [] }
        // A queued disable/clear may have released a root after the scan: drop templates under roots no longer leased.
        // A template under a held root stays: another library may still lease the folder it sits in.
        let dropped = listedRoots.filter { templateRoots[$0.id]?.path != $0.root.path }.map { $0.root.standardizedFileURL.path + "/" }
        let held = templateRoots.values.map { URL(filePath: $0.path).standardizedFileURL.path + "/" }
        return found.filter { url in held.contains { url.path.hasPrefix($0) } || !dropped.contains { url.path.hasPrefix($0) } }
    }
    /// Runs `body` after every earlier serialized body finished (FIFO). All template-lease work goes through here, so a
    /// listing, a settings change and a reload never interleave. A body must not call `serialized` (deadlock).
    @ObservationIgnored private var serialTail: Task<Void, Never>?
    private func serialized<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
        let previous = serialTail
        let task = Task { @MainActor in await previous?.value; return await body() }
        serialTail = Task { _ = await task.value }
        return await task.value
    }
    /// Each library's root access `templateFiles` started (one lease owner per library, so repeated listings never stack
    /// starts); the scopes stop it when that owner is released, or all of it when the model goes.
    @ObservationIgnored private var templateRoots: [UUID: (owner: DocumentStore.Owner, path: String)] = [:]
    @ObservationIgnored private let templateScopes: SecurityScopes
    /// Releases every held lease whose library is no longer enabled, lost its library root or moved it. Runs serialized, so
    /// nothing leases meanwhile. A root that fails to resolve is left as is; an unavailable registry holds nothing.
    private func reconcileTemplateRoots() async {
        guard let registry = try? await store() else { for id in Array(templateRoots.keys) { releaseTemplateRoot(id) }; return }
        var enabled = Set<UUID>()
        for entry in await registry.libraries(enabledOnly: true) {
            enabled.insert(entry.id)
            guard let locations = try? await registry.resolveLocations(entry.id) else { continue }
            if locations.urls[.libraryRoot]?.path != templateRoots[entry.id]?.path { releaseTemplateRoot(entry.id) }
        }
        for id in Array(templateRoots.keys) where !enabled.contains(id) { releaseTemplateRoot(id) }
    }
    private func releaseTemplateRoot(_ id: UUID) {
        if let held = templateRoots.removeValue(forKey: id) { templateScopes.release(held.owner) }
    }
    public nonisolated static func templates(in folders: [URL]) -> [URL] {
        let files = FileManager.default
        func list(_ folder: URL) -> [URL] { (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] }
        let candidates = folders.flatMap { folder in [folder, folder.appending(path: "Templates")] + list(folder).map { $0.appending(path: "Templates") } }
            .filter { $0.lastPathComponent.caseInsensitiveCompare("Templates") == .orderedSame }
        let found = Set(candidates.flatMap(list).filter { ["xlsx", "xltx"].contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix("~$") }.map(\.standardizedFileURL))
        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    public func rememberLibrarySaveFolder(source: URL,folder: URL) async {
        do { let registry = try await store(); if let entry = await registry.library(at:source) { try await registry.setLocation(entry.id,role:.catalogFolder,url:folder); await reload() } }
        catch { self.error = String(describing:error) }
    }
    public func refreshLibraryBookmark(_ source: URL) async {
        do { let registry = try await store(); if let entry = await registry.library(at:source) { try await registry.setLocation(entry.id,role:.source,url:source); await reload() } }
        catch { notice = "Saved successfully; choose the source again in Libraries if its saved access needs renewal. \(error)" }
    }
}

public extension RegisteredLibrary {
    /// A DbLib without a Local SQLite override reads its SQL Server tables live.
    var isLive: Bool { kind == .dblib && locations[.catalog] == nil }
}

public extension DatabaseConnectionStatus {
    var text: String {
        switch self {
        case let .connected(host, database, time, tables, rows, encrypted):
            "Connected to \(host) · \(database) · \(tables == 1 ? "1 table" : "\(tables) tables"), \(rows == 1 ? "1 row" : "\(rows.formatted()) rows") · "
                + (encrypted ? "encrypted" : "not encrypted") + " · " + time.formatted(date: .abbreviated, time: .shortened)
        case let .failed(kind, message): "\(kind): \(message)"
        case .needsCertificateTrust: "Certificate: the server's certificate is not trusted"
        }
    }
    /// The status line of a failed connection; nil when connected.
    var failure: String? { switch self { case .failed, .needsCertificateTrust: text; default: nil } }
    var shortText: String {
        switch self { case .connected: "Live"; case let .failed(kind, _): kind; case .needsCertificateTrust: "Certificate needs trust" }
    }
}

/// What Settings > Naming's "Convert to Swiftium convention..." works on (DF-1114): the library's catalog session (its Local SQLite, its
/// SQLite source, or the live session Settings holds), the DbLib whose field maps follow, and the other registered DbLibs bound to the
/// same Local SQLite (they keep the old names, so they break; never edited). `release` ends the hold.
public struct LibraryNamingTarget: Sendable {
    public let session: CatalogSession
    public let dbLib: URL?
    public let otherDbLibs: [String]
    public let isLive: Bool
    /// What an interrupted earlier conversion or mapping save needed at this open, already done (`MappingRepair.notice`).
    public let repaired: String?
    public let release: @Sendable @MainActor () async -> Void
}

extension LibrarySettingsModel {
    public func namingTarget(for source: URL) async throws -> LibraryNamingTarget {
        let registry = try await store()
        guard let entry = await registry.library(at: source) else { throw LibrarySettingsError.invalid("This library is not registered") }
        let resolved = try await registry.resolveLocations(entry.id)
        if entry.isLive {
            // B1888: Settings holds a live session only for the DbLib selected on its Libraries page; Naming joins the store's
            // pooled session (the one an open Home or Records tab of that DbLib uses) by connecting it here.
            if liveSession(entry.id) == nil { await pending?.value; await connect(entry.id) }
            guard let live = liveSession(entry.id), let dbLib = resolved.urls[.source] else {
                let reason = connections[entry.id]?.failure ?? "Database connection failed"
                throw LibrarySettingsError.invalid("Cannot connect this DbLib (\(reason)). Check its connection in Settings > Libraries")
            }
            let repair = try await live.repairInterruptedMapping(dbLib: dbLib)
            return LibraryNamingTarget(session: live, dbLib: dbLib, otherDbLibs: [], isLive: true, repaired: repair?.notice, release: {})
        }
        guard let catalog = resolved.urls[entry.kind == .dblib ? .catalog : .source] else { throw LibrarySettingsError.invalid("The library's catalog is not available: relink it") }
        let dbLib = entry.kind == .dblib ? resolved.urls[.source] : nil
        if entry.kind == .dblib, dbLib == nil { throw LibrarySettingsError.invalid("The DbLib is not available: relink Source") }
        let owner = DocumentStore.Owner.make(), started = [catalog, dbLib].compactMap { $0 }.filter { startLocationAccess($0) }
        let store = catalogStore
        let release: @Sendable @MainActor () async -> Void = {
            if !(await store.releaseCatalog(owner)) { await store.abandonCatalog(owner, releaseScopes: {}) }
            for url in started { SecurityScopedAccess.platform.stop(url) }
        }
        do {
            let session = try await store.catalog(at: catalog, for: owner)
            var repair: MappingRepair?
            if let dbLib {
                repair = try await session.repairInterruptedMapping(dbLib: dbLib)
                try await DatabaseLibrary.validate(try await DatabaseLibrary.definition(at: dbLib), session: session)
            }
            let path = DocumentStore.locator(catalog.path)
            let others = libraries.filter { $0.library.id != entry.id && $0.library.kind == .dblib && $0.library.locations[.catalog].map(DocumentStore.locator) == path }
                .compactMap { $0.library.locations[.source].map { URL(fileURLWithPath: $0).lastPathComponent } }
            return LibraryNamingTarget(session: session, dbLib: dbLib, otherDbLibs: others, isLive: false, repaired: repair?.notice, release: release)
        } catch { await release(); throw error }
    }
}
