import Foundation
import CryptoKit
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

public struct CatalogLibraryEntry: Codable, Sendable {
    /// Source file + entry index + embedded path distinguish same-named components.
    public let source: URL
    public let sourceFingerprint: String
    public let index: Int
    public let name, description: String
    public let kind: CatalogLibraryReference.Kind
    public let embeddedPath: String?
    public let issue: String?
}
public struct CatalogLibraryListing: Codable, Sendable {
    public let source: URL
    public let sourceFingerprint: String
    public let entries: [CatalogLibraryEntry]
    /// IntLib cross-reference entries are separate provenance, never merged by name.
    public let integratedComponents: [IntegratedComponent]?
}
public struct CatalogResolution: Codable, Sendable {
    public enum Status: String, Codable, Sendable { case found, foundByFallback, missing, ambiguous, outsideRoot, unsupported, invalid, limit }
    public let reference: CatalogLibraryReference
    public let status: Status
    public let candidates: [CatalogLibraryEntry]
    public let diagnostics: [String]
    /// The item name to show, without its library path: the library's own spelling once matched.
    public var itemName: String? { candidates.first?.name ?? reference.item }
    public var isResolved: Bool { status == .found || status == .foundByFallback }
    /// An association with neither path nor item: for a footprint, a BOM-only part (any slot, whatever its mapping diagnostics).
    public static func isEmptyFootprint(_ reference: CatalogLibraryReference) -> Bool {
        reference.kind == .footprint && (reference.path ?? "").isEmpty && (reference.item ?? "").isEmpty
    }
    /// The one broken-link rule (owner rule R2), per record: positions in `resolutions` (one record's, in reference order) that are broken.
    /// A symbol is broken unless it resolves (an empty symbol never does). Empty footprints are never broken; the non-empty ones are
    /// broken only when none of them resolves, so a record with one good footprint has no broken footprint link.
    public static func brokenLinks(_ resolutions: [CatalogResolution]) -> Set<Int> {
        let footprints = resolutions.indices.filter { resolutions[$0].reference.kind == .footprint && !isEmptyFootprint(resolutions[$0].reference) }
        let footprintsBroken = !footprints.isEmpty && !footprints.contains { resolutions[$0].isResolved }
        return Set(resolutions.indices.filter { index in
            let resolution = resolutions[index]
            return resolution.reference.kind == .symbol ? !resolution.isResolved : footprintsBroken && footprints.contains(index)
        })
    }
}
public struct CatalogPreview: Sendable {
    public let entry: CatalogLibraryEntry
    public let scene: SemanticScene
    public let diagnostics: [String]
}

/// A caller explicitly grants this root. No root is inferred from untrusted metadata.
/// The bounded cache contains directory/item catalogs, never retained geometry.
public actor CatalogReferenceResolver {
    public struct Limits: Sendable {
        /// The library folder walk's entry bound, shared by the index and the picker's explorer (`ComponentLibraryBrowser.files`):
        /// past it a by-item reference resolves `.limit` and the explorer lists the first entries with an issue.
        public static let folderEntries = 200_000
        public var indexedEntries = folderEntries
        public var fileBytes = 64 * 1024 * 1024
        public var cachedLibraries = 32
        public var cachedCatalogBytes = 8 * 1024 * 1024
        public var catalogEntries = 100000
        public var embeddedBytes = 128 * 1024 * 1024
        public var candidateFiles = 64
        public var resolutionBytes = 128 * 1024 * 1024
        public init() {}
    }
    public let root: URL
    let limits: Limits
    private let fileOnly: Bool
    private var index: [String: [URL]]?
    private var cache: [URL: (stamp: CatalogFileStamp, listing: CatalogLibraryListing)] = [:]
    private var cachedBytes = 0
    /// Library files read and parsed (cache misses), for tests.
    private(set) var listingReads = 0
    /// Pin/pad designator lists by source fingerprint + stream + item (`CatalogCompatibility`), bounded by `cachedCatalogBytes`.
    var itemCache: [CatalogItemKey: CatalogItemDesignators] = [:]
    var itemCacheBytes = 0
    /// Library files read for designators (cache misses), for tests.
    var itemReads = 0
    public init(root: URL, limits: Limits = .init()) throws {
        try Self.checkExclusions(root.standardizedFileURL)
        let resolved = root.standardizedFileURL.resolvingSymlinksInPath()
        try Self.checkExclusions(resolved)
        guard try resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
              limits.indexedEntries > 0, limits.fileBytes > 0, limits.cachedLibraries > 0, limits.cachedCatalogBytes > 0, limits.catalogEntries > 0, limits.embeddedBytes > 0, limits.candidateFiles > 0, limits.resolutionBytes > 0 else { throw CatalogError.invalid("granted library root/limits") }
        self.root = resolved; self.limits = limits; fileOnly = false
    }
    /// Lists/previews exactly one picked file, without statting or granting its parent folder.
    public init(file: URL, limits: Limits = .init()) throws {
        try Self.checkExclusions(file.standardizedFileURL)
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        try Self.checkExclusions(resolved)
        guard limits.fileBytes > 0, limits.cachedLibraries > 0, limits.cachedCatalogBytes > 0,
              limits.catalogEntries > 0, limits.embeddedBytes > 0 else { throw CatalogError.invalid("granted library file/limits") }
        root = resolved; self.limits = limits; fileOnly = true
    }
    // Deliberately refuse History ancestors too: a granted archive is not a live source tree.
    private static func checkExclusions(_ url: URL) throws {
        guard !url.pathComponents.contains(where: { ["history", ".refs", ".git"].contains($0.lowercased()) }) else { throw CatalogError.invalid("excluded library directory") }
    }
    static func fingerprint(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    public func invalidateCache() { index = nil; cache.removeAll(); cachedBytes = 0; itemCache.removeAll(); itemCacheBytes = 0 }
    private func contained(_ url: URL) throws -> URL {
        try Self.checkExclusions(url.standardizedFileURL)
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        try Self.checkExclusions(resolved)
        guard resolved.path == root.path || (!fileOnly && resolved.path.hasPrefix(root.path + "/")) else { throw CatalogError.outsideRoot }
        let parts = resolved.pathComponents.dropFirst(root.pathComponents.count)
        guard !parts.contains(where: { ["history", ".refs", ".git"].contains($0.lowercased()) }) else { throw CatalogError.invalid("excluded library directory") }
        return resolved
    }
    private func checkedFile(_ url: URL) throws -> (url: URL, size: Int, modified: Date?, identifier: NSObject?) {
        let url = try contained(url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= limits.fileBytes else { throw CatalogError.limit("library file bytes") }
        return (url, size, values.contentModificationDate, values.fileResourceIdentifier as? NSObject)
    }
    func data(_ url: URL) throws -> Data {
        let file = try checkedFile(url)
        try Task.checkCancellation()
        let data = try Data(contentsOf: file.url)
        guard data.count <= limits.fileBytes else { throw CatalogError.limit("library file bytes") }
        try Task.checkCancellation()
        return data
    }
    public func list(_ url: URL) throws -> CatalogLibraryListing {
        let file = try checkedFile(url)
        let stamp = CatalogFileStamp(size: file.size, modified: file.modified, identifier: file.identifier)
        // No disk watching: explicit invalidation refreshes listings; previews always verify bytes.
        if stamp.modified != nil, stamp.identifier != nil, let saved = cache[file.url], saved.stamp == stamp { return saved.listing }
        let bytes = try data(file.url)
        listingReads += 1
        let fingerprint = Self.fingerprint(bytes)
        var entries: [CatalogLibraryEntry] = []
        func append(_ items: [LibraryItem], kind: CatalogLibraryReference.Kind, embedded: String? = nil) throws {
            guard items.count <= limits.catalogEntries - entries.count else { throw CatalogError.limit("library catalog entries") }
            for item in items { entries.append(.init(source: file.url, sourceFingerprint: fingerprint, index: entries.count, name: item.name, description: item.description, kind: kind, embeddedPath: embedded, issue: item.issue)) }
        }
        var components: [IntegratedComponent]?
        switch file.url.pathExtension.lowercased() {
        case "schlib": try append(try SchematicLibrary(data: bytes).items, kind: .symbol)
        case "pcblib": try append(try PcbLibrary(data: bytes).items, kind: .footprint)
        case "intlib":
            let library = try IntegratedLibrary(data: bytes); components = library.components
            var remaining = limits.embeddedBytes
            for path in library.embeddedPaths {
                try Task.checkCancellation()
                let kind = URL(filePath: path).pathExtension.lowercased()
                guard ["schlib", "pcblib"].contains(kind) else { continue }
                guard remaining > 0 else { throw CatalogError.limit("embedded library bytes") }
                let data = try library.embeddedData(at: path, maximumBytes: remaining); remaining -= data.count
                if kind == "schlib" { try append(try SchematicLibrary(data: data).items, kind: .symbol, embedded: path) }
                else { try append(try PcbLibrary(data: data).items, kind: .footprint, embedded: path) }
            }
        default: throw CatalogError.invalid("unsupported library type")
        }
        try Task.checkCancellation()
        let listing = CatalogLibraryListing(source: file.url, sourceFingerprint: fingerprint, entries: entries, integratedComponents: components)
        // Charge catalog values conservatively; raw library bytes/geometry are never retained.
        let cost = Self.cost(listing)
        if cache[file.url] != nil || cache.count >= limits.cachedLibraries || cost > limits.cachedCatalogBytes - cachedBytes { cache.removeAll(keepingCapacity: true); cachedBytes = 0 }
        if cost <= limits.cachedCatalogBytes { cache[file.url] = (stamp, listing); cachedBytes += cost }
        return listing
    }
    private static func cost(_ listing: CatalogLibraryListing) -> Int {
        listing.entries.reduce(0) { $0 + 192 + $1.name.utf8.count + $1.description.utf8.count + ($1.embeddedPath?.utf8.count ?? 0) }
            + (listing.integratedComponents ?? []).reduce(0) { $0 + 192 + $1.name.utf8.count + $1.description.utf8.count + $1.symbolPath.utf8.count + $1.sourcePath.utf8.count + $1.models.reduce(0) { $0 + 128 + $1.name.utf8.count + $1.type.utf8.count + ($1.path?.utf8.count ?? 0) + ($1.sourcePath?.utf8.count ?? 0) } }
    }
    private func buildIndex() throws -> [String: [URL]] {
        guard !fileOnly else { throw CatalogError.outsideRoot }
        if let index { return index }
        var traversalError: (any Error)?
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [], errorHandler: { _, error in traversalError = error; return false }) else { throw CatalogError.invalid("cannot index root") }
        var result: [String: [URL]] = [:], count = 0
        while let path = enumerator.nextObject() as? URL {
            try Task.checkCancellation(); count += 1
            guard count <= limits.indexedEntries else { throw CatalogError.limit("library index entries") }
            if ["history", ".refs", ".git"].contains(path.lastPathComponent.lowercased()) { enumerator.skipDescendants(); continue }
            let values = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            guard values.isDirectory != true, ["schlib", "pcblib", "intlib"].contains(path.pathExtension.lowercased()) else { continue }
            let safe = try contained(path)
            result[safe.lastPathComponent.lowercased(), default: []].append(safe)
        }
        if traversalError != nil { throw CatalogError.invalid("library index could not read every directory") }
        index = result
        return result
    }
    public func resolve(_ reference: CatalogLibraryReference) throws -> CatalogResolution {
        var listings = BatchListings()
        return try resolve(reference, listings: &listings)
    }
    /// A page of references, one status each in order. Each library file is listed at most once for the
    /// whole batch while those listings fit `cachedCatalogBytes`; beyond that the oldest are dropped and may be listed again.
    public func resolve(_ references: [CatalogLibraryReference]) throws -> [CatalogResolution] {
        var listings = BatchListings()
        var results: [CatalogResolution] = []
        for reference in references { results.append(try resolve(reference, listings: &listings)) }
        return results
    }
    private func resolve(_ reference: CatalogLibraryReference, listings: inout BatchListings) throws -> CatalogResolution {
        func result(_ status: CatalogResolution.Status, _ message: String) -> CatalogResolution { .init(reference: reference, status: status, candidates: [], diagnostics: reference.diagnostics + [message]) }
        // A file-only grant resolves a reference whose path is its own file's name (an IntLib tab's records, `IntegratedCatalogBackend`).
        let ownFile = fileOnly && reference.path?.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(root.lastPathComponent) == .orderedSame
        guard !fileOnly || ownFile else { return result(.outsideRoot, "File-only grant supports listing and preview, not folder reference resolution") }
        guard reference.diagnostics.isEmpty else { return result(.invalid, "Association mapping has diagnostics") }
        // Windows (and so Altium) ignores trailing spaces and dots in file names; SQL cells often carry padding,
        // a line break or a no-break space. `reference` stays raw so page results still match their cells.
        let raw = reference.path.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).reversed().drop { $0 == "." || $0.isWhitespace }.reversed()) }
        let item = reference.item?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty, let item, !item.isEmpty else { return result(.missing, "Path or item is empty/NULL") }
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), !normalized.contains(":"), !normalized.contains("\0") else { return result(.outsideRoot, "Absolute/drive/URI path refused") }
        let pathExtension = URL(filePath: normalized).pathExtension.lowercased()
        // A folder ("Symbols/IC/") or a bare name names no library file: Altium then searches the DbLib's library search path for
        // the item. The Swiftium convention names each library after its item, so the fallback looks up `<item>.SchLib|PcbLib|IntLib`.
        let byItem = pathExtension.isEmpty || normalized.hasSuffix("/")  // a folder may carry a dot ("Altium 1.0/")
        guard byItem || ["schlib", "pcblib", "intlib"].contains(pathExtension) else { return result(.unsupported, "Unsupported library extension") }
        var direct = root, exists = false
        // ponytail: an item name in two embedded libraries of one IntLib is ambiguous; the component's own stream path would settle it.
        if ownFile { direct = root; exists = true }
        else if !byItem {
            do { direct = try contained(root.appending(path: normalized)) } catch CatalogError.outsideRoot { return result(.outsideRoot, "Reference escapes the granted root") }
            catch { return result(.invalid, "Excluded reference directory") }
            exists = FileManager.default.fileExists(atPath: direct.path)
        }
        let names = byItem ? [reference.kind == .symbol ? "schlib" : "pcblib", "intlib"].map { "\(item.lowercased()).\($0)" } : [direct.lastPathComponent.lowercased()]
        let candidates: [URL]
        do { candidates = exists ? [direct] : try names.flatMap { try buildIndex()[$0] ?? [] }.sorted { $0.path < $1.path } }
        catch is CancellationError { throw CancellationError() }
        catch CatalogError.limit(let message) { return result(.limit, message) }
        catch { return result(.invalid, "Incomplete library index") }
        if candidates.isEmpty { return result(.missing, "Searched 0 filename candidates under the granted root; library file is missing") }
        guard candidates.count <= limits.candidateFiles else { return result(.limit, "Library candidate count") }
        var remaining = limits.resolutionBytes
        var matches: [CatalogLibraryEntry] = [], issues: [String] = []
        for path in candidates {
            try Task.checkCancellation()
            do {
                remaining -= try checkedFile(path).size
                guard remaining >= 0 else { return result(.limit, "Aggregate candidate bytes") }
                let read = listings.reads[path] ?? Result { try list(path) }
                if listings.reads[path] == nil { listings.keep(path, read, cost: (try? read.get()).map(Self.cost) ?? 64, limit: limits.cachedCatalogBytes) }
                let listing = try read.get()
                matches += listing.entries.filter { $0.kind == reference.kind && $0.name.caseInsensitiveCompare(item) == .orderedSame }
            } catch is CancellationError { throw CancellationError() }
            catch { issues.append("Unreadable/unsupported candidate: \(path.lastPathComponent)") }
        }
        let status: CatalogResolution.Status = matches.count > 1 ? .ambiguous : matches.isEmpty ? (issues.isEmpty ? .missing : .invalid) : matches[0].issue != nil ? .invalid : (exists ? .found : .foundByFallback)
        // A partial index/read failure never makes a unique match authoritative.
        let finalStatus: CatalogResolution.Status = !issues.isEmpty && (status == .found || status == .foundByFallback) ? .invalid : status
        let fallback = exists ? [] : [finalStatus == .foundByFallback ? "Matched by bounded filename fallback under granted root" : "Searched \(candidates.count) filename candidates under granted root"]
        return .init(reference: reference, status: finalStatus, candidates: matches,
                     diagnostics: reference.diagnostics + issues + fallback + (matches.isEmpty ? ["Item not found in library"] : matches.compactMap(\.issue)))
    }
    /// Loads all parts and model links, rather than the display-only preview fragment.
    public func placementSymbol(_ entry: CatalogLibraryEntry) async throws -> EditableLibraryItem {
        guard entry.kind == .symbol else { throw CatalogError.invalid("Selected entry is not a symbol") }
        let source = try contained(entry.source)
        if entry.embeddedPath == nil, let session = await DocumentStore.shared.existingLibrary(at: source) {
            // A library tab's lazy session parses the item on demand.
            let model = await session.current.document
            let matches = model.order.filter { model.items[$0]?.name == entry.name }
            guard matches.count == 1 else { throw CatalogError.invalid("The selected symbol was renamed or removed") }
            return try await session.loadedItem(matches[0])
        }
        let listing = try list(source)
        guard let current = listing.entries.first(where: { $0.index == entry.index }),
              current.sourceFingerprint == entry.sourceFingerprint, current.name == entry.name,
              current.embeddedPath == entry.embeddedPath, current.issue == nil else { throw CatalogError.invalid("stale/invalid library entry") }
        var bytes = try data(source)
        guard Self.fingerprint(bytes) == entry.sourceFingerprint else { invalidateCache(); throw CatalogError.invalid("library source changed before placement") }
        if let embedded = entry.embeddedPath { bytes = try IntegratedLibrary(data: bytes).embeddedData(at: embedded, maximumBytes: limits.embeddedBytes) }
        let model = try await EditableLibraryArchive(data: bytes, kind: .schematic, sourceURL: entry.embeddedPath == nil ? source : nil).original
        let matches = model.order.compactMap { model.items[$0] }.filter { $0.name == entry.name }
        guard matches.count == 1 else { throw CatalogError.invalid("ambiguous library symbol") }
        return matches[0]
    }
    /// The footprints the ECO places (eco-sync EC1 third source), in `entries` order: name, board and 3D bodies, or why one cannot
    /// be read. Revalidated as `placementSymbol`: an open library tab's session first (its unsaved edits), else today's listing and
    /// the bytes' fingerprint, an IntLib's embedded stream; each library (file and stream) parsed once, counted in `parses`.
    public func placementFootprints(_ entries: [CatalogLibraryEntry]) async -> (footprints: [Result<(name: String, board: Board, bodies: [PlacedBody]), any Error>], parses: Int) {
        var libraries: [String: Result<(library: PcbLibrary, first: Int), any Error>] = [:], parses = 0
        var out: [Result<(name: String, board: Board, bodies: [PlacedBody]), any Error>] = []
        for entry in entries {
            do {
                guard entry.kind == .footprint else { throw CatalogError.invalid("Selected entry is not a footprint") }
                let source = try contained(entry.source)
                if entry.embeddedPath == nil, let session = await DocumentStore.shared.existingLibrary(at: source) {
                    out.append(.success(try await Self.openFootprint(entry.name, in: session))); continue
                }
                let key = source.path + "\n" + (entry.embeddedPath ?? "")
                if libraries[key] == nil { parses += 1; libraries[key] = Result { try placementLibrary(entry, source) } }
                // The revalidated entry by its index in its library (an IntLib's stream starts at `first`), not by name.
                let (library, first) = try libraries[key]!.get(), at = entry.index - first
                guard library.items.indices.contains(at), library.items[at].name == entry.name else { throw CatalogError.invalid("stale/invalid library entry") }
                let f = try await library.footprint(at: at)
                out.append(.success((f.name, f.board, f.board.bodies.count > 0 ? try library.placementBodies(f) : [])))
            } catch { out.append(.failure(error)) }
        }
        return (out, parses)
    }
    /// An open library tab's footprint of `name` (its unsaved edits), with its 3D bodies.
    private static func openFootprint(_ name: String, in session: LibraryEditingSession) async throws -> (name: String, board: Board, bodies: [PlacedBody]) {
        let model = await session.current.document
        let matches = model.order.filter { model.items[$0]?.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1 else { throw CatalogError.invalid("The footprint \(name) was renamed or removed") }
        let item = try await session.loadedItem(matches[0])
        guard let board = item.board, item.issue == nil else { throw CatalogError.invalid("Footprint \(item.name) cannot be read: \(item.issue ?? "no storage")") }
        return (item.name, board, board.bodies.count > 0 ? try await session.placementBodies(matches[0]) : [])
    }
    /// The PcbLib (or IntLib stream) of `entry`, revalidated against today's listing and the bytes' fingerprint, with the listing index
    /// of its first item.
    private func placementLibrary(_ entry: CatalogLibraryEntry, _ source: URL) throws -> (library: PcbLibrary, first: Int) {
        let listing = try list(source)
        guard let current = listing.entries.first(where: { $0.index == entry.index }), current.sourceFingerprint == entry.sourceFingerprint,
              current.name == entry.name, current.embeddedPath == entry.embeddedPath, current.issue == nil else { throw CatalogError.invalid("stale/invalid library entry") }
        var bytes = try data(source)
        guard Self.fingerprint(bytes) == entry.sourceFingerprint else { invalidateCache(); throw CatalogError.invalid("library source changed before placement") }
        if let embedded = entry.embeddedPath { bytes = try IntegratedLibrary(data: bytes).embeddedData(at: embedded, maximumBytes: limits.embeddedBytes) }
        return (try PcbLibrary(data: bytes), listing.entries.firstIndex { $0.embeddedPath == entry.embeddedPath } ?? 0)
    }
    /// Entry is revalidated against today's catalog before reading geometry. No scene cache
    /// accumulates every item; clients retain only the previews they display.
    public func preview(_ entry: CatalogLibraryEntry, part: Int = 1, displayMode: Int = 0, parameters: [String: String] = [:],
                        theme: SchematicTheme = .altium) async throws -> CatalogPreview {
        let source = try contained(entry.source)
        var overrides: [String:String] = [:]
        for name in parameters.keys.sorted() {
            let key = name.uppercased(),value = parameters[name]!
            if let prior = overrides[key],prior != value { throw CatalogError.invalid("ambiguous preview parameter: \(name)") }
            overrides[key] = value
        }
        if entry.embeddedPath == nil,let session = await DocumentStore.shared.existingLibrary(at:source) {
            let state = await session.state()
            let matches = state.library.order.filter { state.library.items[$0]?.name.caseInsensitiveCompare(entry.name) == .orderedSame }
            guard matches.count == 1,let row = state.library.items[matches[0]] else { throw CatalogError.invalid("The open library item was renamed or removed; resolve its reference again") }
            let item = row.isLoaded ? row : try await session.loadedItem(matches[0])
            return .init(entry:entry,scene:try LibraryScene.build(item,part:part,displayMode:displayMode,parameters:overrides,theme:theme),diagnostics:item.problems + (state.dirty ? ["Showing the shared library’s unsaved working version."] : []))
        }
        let listing = try list(entry.source)
        guard let current = listing.entries.first(where: { $0.index == entry.index }), current.name == entry.name, current.kind == entry.kind, current.embeddedPath == entry.embeddedPath, current.sourceFingerprint == entry.sourceFingerprint, current.issue == nil else { throw CatalogError.invalid("stale/invalid library entry") }
        guard listing.entries.count(where: { $0.kind == entry.kind && $0.embeddedPath == entry.embeddedPath && $0.name.caseInsensitiveCompare(entry.name) == .orderedSame }) == 1 else { throw CatalogError.invalid("ambiguous library item name within stream") }
        var bytes = try data(entry.source)
        guard Self.fingerprint(bytes) == entry.sourceFingerprint else { invalidateCache(); throw CatalogError.invalid("library source changed before preview") }
        if let embedded = entry.embeddedPath { bytes = try IntegratedLibrary(data: bytes).embeddedData(at: embedded, maximumBytes: limits.embeddedBytes) }
        if entry.kind == .symbol {
            let symbol = try SchematicLibrary(data: bytes, sourceURL: entry.embeddedPath == nil ? source : nil).symbol(named: entry.name, part: part, displayMode: displayMode)
            try Task.checkCancellation()
            var resolver = TextResolver(); resolver.parameterOverrides = overrides
            return .init(entry: entry, scene: SchematicSceneBuilder.build(symbol.schematic, fonts: symbol.fonts, text: resolver, theme: theme), diagnostics: symbol.problems.map(\.message))
        }
        let footprint = try await PcbLibrary(data: bytes).footprint(named: entry.name)
        try Task.checkCancellation()
        return .init(entry: entry, scene: PCBScene(footprint.board, text: .init(resolveSpecialStrings: false)), diagnostics: footprint.problems.map(\.description))
    }
}

/// One batch's listings (failures too), oldest dropped first to stay within the catalog byte bound.
private struct BatchListings {
    var reads: [URL: Result<CatalogLibraryListing, any Error>] = [:]
    private var order: [(url: URL, cost: Int)] = []
    private var bytes = 0
    mutating func keep(_ url: URL, _ read: Result<CatalogLibraryListing, any Error>, cost: Int, limit: Int) {
        guard cost <= limit else { return }
        while bytes + cost > limit, !order.isEmpty { let old = order.removeFirst(); reads[old.url] = nil; bytes -= old.cost }
        reads[url] = read; order.append((url, cost)); bytes += cost
    }
}
private struct CatalogFileStamp: Equatable { let size: Int; let modified: Date?; let identifier: NSObject? }
