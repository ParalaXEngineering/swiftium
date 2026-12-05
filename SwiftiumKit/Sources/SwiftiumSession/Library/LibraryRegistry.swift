import SwiftiumFileIO
import Foundation
import AltiumFormats
import SwiftiumModel

/// Persisted app-wide library configuration. Opaque grants stay private; public snapshots contain paths and status only.
public actor LibraryRegistry {
    private struct Location: Codable, Sendable { let path: String; let bookmark: Data }
    private struct Entry: Codable, Sendable {
        let id: UUID
        var kind: RegisteredLibraryKind
        var encryption: LibraryEncryption?
        var pinnedCertificateSHA256: String?
        var pinnedCertificateEndpoint: LibraryCertificateEndpoint?
        var enabled: Bool
        var locations: [LibraryLocationRole: Location]
        /// The supplier field mapping: field name to column, "" for Don't map (the editor layer owns the meaning). Optional, so the
        /// file stays version 1: a file without it loads, and an older reader ignores it and keeps every entry.
        var supplierFields: [String: String]?
        /// The naming convention setting (naming plan 4.1); optional for the same reason, and nil when it is the default.
        var naming: NamingSetting?
        var value: RegisteredLibrary { .init(id: id, kind: kind, enabled: enabled, locations: locations.mapValues(\.path), encryption: encryption ?? .required, pinnedCertificateSHA256: pinnedCertificateSHA256, pinnedCertificateEndpoint: pinnedCertificateEndpoint) }
    }
    private struct Configuration: Codable { let version: Int; let entries: [Entry] }
    public let url: URL
    private var entries: [Entry]
    private var diskData: Data?
    private let fileLimit = 16 * 1024 * 1024
    // Deterministic stale-bookmark renewal coverage; production uses the platform's staleness flag.
    private var forceStaleForTesting = false
    func setStaleBookmarksForTesting(_ stale: Bool) { forceStaleForTesting = stale }

    public init(url: URL) throws {
        guard url.isFileURL else { throw LibrarySettingsError.invalid("configuration must be a local file") }
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Self.readConfiguration(url)
            do {
                let config = try JSONDecoder().decode(Configuration.self, from: data)
                guard config.version == 1, config.entries.count <= 1000,
                      Set(config.entries.map(\.id)).count == config.entries.count,
                      config.entries.allSatisfy({ $0.locations[.source] != nil && $0.locations.values.allSatisfy { !$0.bookmark.isEmpty } }) else {
                    throw LibrarySettingsError.invalid("unsupported or invalid configuration; existing file was preserved")
                }
                entries = config.entries; diskData = data
            } catch { throw LibrarySettingsError.invalid("cannot decode configuration; existing file was preserved") }
        } else { entries = []; diskData = nil }
    }

    public func libraries(enabledOnly: Bool = false) -> [RegisteredLibrary] { entries.filter { !enabledOnly || $0.enabled }.map(\.value) }
    public func library(at source: URL) -> RegisteredLibrary? {
        entries.first { Self.matches($0.locations[.source]!, source) }?.value
    }
    /// The supplier field mapping saved for the library at `source`; nil when it has no entry.
    public func supplierFields(at source: URL) -> [String: String]? {
        entries.first { Self.matches($0.locations[.source]!, source) }.map { $0.supplierFields ?? [:] }
    }
    /// Applies `changes` (a nil value removes the key) and the `undecided` keys, set to Don't map only where absent, to the saved mapping of the library at `source` in one actor turn, so two views of
    /// one library keep each other's choices. Returns the merged mapping; nil (nothing written) when it has no entry.
    public func mergeSupplierFields(_ changes: [String: String?], undecided: Set<String> = [], at source: URL) throws -> [String: String]? {
        var next = entries
        guard let index = next.firstIndex(where: { Self.matches($0.locations[.source]!, source) }) else { return nil }
        var fields = next[index].supplierFields ?? [:]
        for key in undecided where fields[key] == nil { fields[key] = "" }
        for (key, value) in changes { fields[key] = value }
        next[index].supplierFields = fields
        try persist(next)
        return fields
    }
    /// The naming setting saved for the library at `source`; nil when it has no entry (a default setting is stored as nil, read back as `NamingSetting()` by the model).
    public func naming(at source: URL) -> NamingSetting? {
        entries.first { Self.matches($0.locations[.source]!, source) }.map { $0.naming ?? NamingSetting() }
    }
    /// Saves the naming setting of the library at `source`; a default setting is stored as nil. Returns false (nothing written) when it has no entry.
    @discardableResult public func setNaming(_ setting: NamingSetting, at source: URL) throws -> Bool {
        var next = entries
        guard let index = next.firstIndex(where: { Self.matches($0.locations[.source]!, source) }) else { return false }
        next[index].naming = setting.isDefault ? nil : setting
        try persist(next)
        return true
    }
    /// Drops the whole saved mapping of the library at `source` in one actor turn (Settings > Libraries Reset: keys saved since the list was shown go too); nil when it has no entry.
    public func resetSupplierFields(at source: URL) throws -> [String: String]? {
        var next = entries
        guard let index = next.firstIndex(where: { Self.matches($0.locations[.source]!, source) }) else { return nil }
        next[index].supplierFields = nil
        try persist(next)
        return [:]
    }
    /// Resolve only a bookmark originally supplied by a caller. A persisted path is never a fallback authorization.
    public func resolve(_ id: UUID, role: LibraryLocationRole = .source) throws -> URL {
        try resolveLocation(id, role: role).url
    }
    /// One actor turn captures a coherent configuration; callers lease the returned URLs before reading files.
    public func resolveLocations(_ id: UUID) throws -> ResolvedLibraryLocations {
        guard let entry = entries.first(where: { $0.id == id }) else { throw LibrarySettingsError.invalid("library was removed") }
        var urls: [LibraryLocationRole: URL] = [:], unavailable: [LibraryLocationRole] = []
        for role in LibraryLocationRole.allCases where entry.locations[role] != nil {
            do { urls[role] = try resolveLocation(id, role: role).url }
            catch { unavailable.append(role) }
        }
        return .init(library: entries.first { $0.id == id }!.value, urls: urls, unavailable: unavailable)
    }
    private func resolveLocation(_ id: UUID, role: LibraryLocationRole) throws -> (url: URL, stale: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }), let location = entries[index].locations[role] else { throw LibrarySettingsError.invalid("location is not configured") }
        var stale: Bool
        let resolved: URL
        do { (resolved, stale) = try SecurityScopedAccess.platform.resolve(location.bookmark, quiet: true) }
        catch { throw LibrarySettingsError.invalid("saved access is unavailable; relink this location") }
        stale = stale || forceStaleForTesting
        if stale {
            let access = SecurityScopedAccess.platform.start(resolved)
            defer { if access { SecurityScopedAccess.platform.stop(resolved) } }
            do {
                var next = entries
                next[index].locations[role] = try Self.location(resolved, role: role)
                try persist(next)
                stale = false
            } catch { /* Successful access remains usable when best-effort bookmark renewal cannot be saved. */ }
        }
        return (resolved, stale)
    }
    public func statuses() -> [RegisteredLibraryStatus] {
        entries.map { entry in
            let locations: [LibraryLocationStatus] = LibraryLocationRole.allCases.compactMap { role in
                guard let location = entry.locations[role] else { return nil }
                do {
                    let (url, stale) = try resolveLocation(entry.id, role: role)
                    let access = SecurityScopedAccess.platform.start(url)
                    defer { if access { SecurityScopedAccess.platform.stop(url) } }
                    let exists = FileManager.default.fileExists(atPath: url.path)
                    let readable = FileManager.default.isReadableFile(atPath: url.path)
                    return .init(role: role, path: url.path, state: !exists ? .missing : !readable ? .unavailable : stale ? .stale : .ready)
                } catch { return .init(role: role, path: location.path, state: .unavailable) }
            }
            return .init(library: entries.first { $0.id == entry.id }!.value, locations: locations)
        }
    }

    @discardableResult public func add(_ urls: [URL], enabled: Bool = true) throws -> [RegisteredLibrary] {
        var next = entries, result: [UUID] = []
        guard !urls.isEmpty, urls.count <= 1000 else { throw LibrarySettingsError.invalid("choose one or more libraries") }
        for url in urls {
            guard let kind = RegisteredLibraryKind(url: url) else { throw LibrarySettingsError.invalid("choose DbLib, SchLib, PcbLib, IntLib or a Swiftium SQLite catalog") }
            let location = try Self.location(url, role: .source)
            if let index = next.firstIndex(where: { Self.matches($0.locations[.source]!, url) }) {
                next[index].locations[.source] = location; result.append(next[index].id)
            } else {
                let id = UUID(); next.append(.init(id: id, kind: kind, enabled: enabled, locations: [.source: location])); result.append(id)
            }
        }
        guard next.count <= 1000 else { throw LibrarySettingsError.invalid("too many registered libraries") }
        try persist(next)
        return result.compactMap { id in entries.first(where: { $0.id == id })?.value }
    }
    public func remove(_ id: UUID) throws {
        guard entries.contains(where: { $0.id == id }) else { throw LibrarySettingsError.invalid("library was removed") }
        try persist(entries.filter { $0.id != id })
    }
    public func setEnabled(_ id: UUID, enabled: Bool) throws {
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibrarySettingsError.invalid("library was removed") }
        next[index].enabled = enabled; try persist(next)
    }
    /// Changes transport policy without renewing certificate approval for the current source endpoint.
    public func setEncryption(_ id: UUID, _ encryption: LibraryEncryption) throws {
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }), next[index].kind == .dblib else { throw LibrarySettingsError.invalid("choose a DbLib") }
        next[index].encryption = encryption; try persist(next)
    }
    public func setConnectionOptions(_ id: UUID, encryption: LibraryEncryption, pinnedCertificateSHA256: String? = nil) throws {
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }), next[index].kind == .dblib else { throw LibrarySettingsError.invalid("choose a DbLib") }
        if let pin = pinnedCertificateSHA256 {
            let hex = pin.replacingOccurrences(of: ":", with: "")
            guard hex.count == 64, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
                throw LibrarySettingsError.invalid("certificate pin must be SHA-256")
            }
        }
        var endpoint: LibraryCertificateEndpoint?
        if pinnedCertificateSHA256 != nil {
            let source = try resolve(id)
            let access = SecurityScopedAccess.platform.start(source)
            defer { if access { SecurityScopedAccess.platform.stop(source) } }
            endpoint = try DatabaseLibrary.input(source).0.certificateEndpoint
        }
        next[index].encryption = encryption; next[index].pinnedCertificateSHA256 = pinnedCertificateSHA256
        next[index].pinnedCertificateEndpoint = endpoint
        try persist(next)
    }
    public func clearLocation(_ id: UUID, role: LibraryLocationRole) throws {
        guard role != .source else { throw LibrarySettingsError.invalid("the source cannot be disconnected; remove the library instead") }
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibrarySettingsError.invalid("library was removed") }
        next[index].locations[role] = nil
        if role == .catalog { next[index].locations[.catalogFolder] = nil }
        try persist(next)
    }
    public func setLocation(_ id: UUID, role: LibraryLocationRole, url: URL) throws {
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibrarySettingsError.invalid("library was removed") }
        let entry = next[index]
        if role == .source {
            guard RegisteredLibraryKind(url: url) == entry.kind else { throw LibrarySettingsError.invalid("relink with the same library format") }
            guard !next.contains(where: { $0.id != id && Self.matches($0.locations[.source]!, url) }) else {
                throw LibrarySettingsError.invalid("library is already registered")
            }
        } else if role == .catalog {
            guard entry.kind == .dblib, url.pathExtension.lowercased() == "sqlite" else { throw LibrarySettingsError.invalid("local SQLite binding is available for DbLib files") }
        } else {
            guard entry.kind == .dblib || entry.kind == .sqlite || (role == .catalogFolder && (entry.kind == .schlib || entry.kind == .pcblib)) else { throw LibrarySettingsError.invalid("choose a supported library save folder") }
        }
        let location = try Self.location(url, role: role)
        next[index].locations[role] = location
        if role == .source {
            next[index].pinnedCertificateSHA256 = nil; next[index].pinnedCertificateEndpoint = nil
        }
        if next[index].kind == .dblib, role == .source || role == .catalog {
            try Self.validateBinding(next[index])
        }
        if role == .catalog || (role == .source && [.sqlite,.schlib,.pcblib].contains(entry.kind)), let folder = next[index].locations[.catalogFolder],
           !Self.matches(folder, url.resolvingSymlinksInPath().deletingLastPathComponent()) {
            next[index].locations[.catalogFolder] = nil
        }
        if role == .catalogFolder {
            let catalogRole: LibraryLocationRole = entry.kind == .dblib ? .catalog : .source
            if let catalog = next[index].locations[catalogRole], let resolved = try? Self.resolved(catalog) {
                let access = SecurityScopedAccess.platform.start(resolved)
                defer { if access { SecurityScopedAccess.platform.stop(resolved) } }
                if FileManager.default.fileExists(atPath: resolved.path), !Self.sameFile(url, resolved.resolvingSymlinksInPath().deletingLastPathComponent()) {
                    throw LibrarySettingsError.invalid("choose the folder containing the configured catalog or library")
                }
            }
        }
        try persist(next)
    }

    private static func validateBinding(_ entry: Entry) throws {
        guard let source = entry.locations[.source], let catalog = entry.locations[.catalog] else { return }
        guard let sourceURL = try? resolved(source), let catalogURL = try? resolved(catalog) else { return }
        let sourceAccess = SecurityScopedAccess.platform.start(sourceURL), catalogAccess = SecurityScopedAccess.platform.start(catalogURL)
        defer {
            if sourceAccess { SecurityScopedAccess.platform.stop(sourceURL) }
            if catalogAccess { SecurityScopedAccess.platform.stop(catalogURL) }
        }
        guard FileManager.default.isReadableFile(atPath: sourceURL.path), FileManager.default.isReadableFile(atPath: catalogURL.path) else { return }
        try DbLibReader.validate(DbLibReader.read(sourceURL), catalog: ComponentCatalogReader.read(catalogURL.standardizedFileURL.resolvingSymlinksInPath()))
    }
    private static func resolved(_ location: Location) throws -> URL {
        try SecurityScopedAccess.platform.resolve(location.bookmark, quiet: true).url
    }
    private static func matches(_ location: Location, _ url: URL) -> Bool {
        guard let saved = try? resolved(location) else { return DocumentStore.locator(location.path) == DocumentStore.locator(url.path) }
        let access = SecurityScopedAccess.platform.start(saved)
        defer { if access { SecurityScopedAccess.platform.stop(saved) } }
        return sameFile(saved, url)
    }
    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let firstAccess = SecurityScopedAccess.platform.start(a), secondAccess = SecurityScopedAccess.platform.start(b)
        defer { if firstAccess { SecurityScopedAccess.platform.stop(a) }; if secondAccess { SecurityScopedAccess.platform.stop(b) } }
        if DocumentStore.locator(a.path) == DocumentStore.locator(b.path) { return true }
        guard let first = try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
              let second = try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject else { return false }
        return first.isEqual(second)
    }
    private static func location(_ url: URL, role: LibraryLocationRole) throws -> Location {
        guard url.isFileURL else { throw LibrarySettingsError.invalid("choose a local file or folder") }
        let access = SecurityScopedAccess.platform.start(url)
        defer { if access { SecurityScopedAccess.platform.stop(url) } }
        let values = try url.standardizedFileURL.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        let directory = role == .libraryRoot || role == .catalogFolder
        guard directory ? values.isDirectory == true : values.isRegularFile == true else { throw LibrarySettingsError.invalid(directory ? "choose a folder" : "choose a library file") }
        do {
            // Browsing needs only read access; saving gets its writable grant from the save folder.
            return .init(path: url.path, bookmark: try SecurityScopedAccess.platform.bookmark(url, writable: role == .catalogFolder))
        } catch { throw LibrarySettingsError.invalid("cannot persist access; choose the location again: \(error)") }
    }
    private static func readConfiguration(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024 else { throw LibrarySettingsError.invalid("configuration size or type") }
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let data = try file.read(upToCount: 16 * 1024 * 1024 + 1) ?? Data()
        guard data.count <= 16 * 1024 * 1024 else { throw LibrarySettingsError.invalid("configuration size") }
        return data
    }
    private func persist(_ next: [Entry]) throws {
        let current = FileManager.default.fileExists(atPath: url.path) ? try Self.readConfiguration(url) : nil
        guard current == diskData else { throw LibrarySettingsError.invalid("configuration changed externally; reopen Settings before editing") }
        let data = try JSONEncoder().encode(Configuration(version: 1, entries: next))
        guard data.count <= fileLimit else { throw LibrarySettingsError.invalid("configuration size") }
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try SafeWrite.write(data, to: url, replacing: current != nil)
        entries = next; diskData = data
    }
}
