import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

/// The Change symbol / footprint explorer's listing (owner 2026-11-15: "select the folders, then the file, then the symbol/footprint"): the library
/// files of a kind under the granted library folder as paths relative to it, and the folders and files the explorer's columns show. Pure; the
/// caller holds the folder's security scope (`CatalogViewModel.grantRoot`) as the resolver's index does.
public enum ComponentLibraryBrowser {
    /// Every .SchLib (symbols) or .PcbLib (footprints) and .IntLib under `root`, relative and in tree order; History, .refs, .git and symbolic
    /// links are skipped as `CatalogReferenceResolver`'s index does.
    public static func files(under root: URL, kind: CatalogLibraryReference.Kind, limit: Int = CatalogReferenceResolver.Limits.folderEntries) -> [String] {
        walk(under: root, kind: kind, limit: limit).files
    }
    /// `files(under:)`, and whether the walk stopped at `limit` (the resolver's index bound: the picker shows it as an issue).
    static func walk(under root: URL, kind: CatalogLibraryReference.Kind, limit: Int = CatalogReferenceResolver.Limits.folderEntries) -> (files: [String], truncated: Bool) {
        let extensions = [kind == .symbol ? "schlib" : "pcblib", "intlib"]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return ([], false) }
        var files: [String] = [], count = 0, truncated = false
        while let url = enumerator.nextObject() as? URL, !Task.isCancelled {
            count += 1
            // ponytail: a folder past `limit` entries lists its first ones only, as the resolver's index bound.
            guard count <= limit else { truncated = true; break }
            if ["history", ".refs", ".git"].contains(url.lastPathComponent.lowercased()) { enumerator.skipDescendants(); continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            guard values?.isDirectory != true, extensions.contains(url.pathExtension.lowercased()) else { continue }
            files.append(relative(url, to: root))
        }
        return (files.sorted(by: treeOrder), truncated)
    }
    /// `walk` off the caller's actor, cancelled with the calling task (a detached task does not inherit its cancellation).
    static func listing(under root: URL, kind: CatalogLibraryReference.Kind) async -> (files: [String], truncated: Bool) {
        let walk = Task.detached { ComponentLibraryBrowser.walk(under: root, kind: kind) }
        return await withTaskCancellationHandler { await walk.value } onCancel: { walk.cancel() }
    }
    /// The folders holding `files` and their parents, in tree order; "" is the library folder itself.
    public static func folders(_ files: [String]) -> [String] {
        var folders: Set<String> = []
        for file in files {
            var parts = file.split(separator: "/").dropLast()
            while true { folders.insert(parts.joined(separator: "/")); if parts.isEmpty { break }; parts.removeLast() }
        }
        return folders.sorted(by: treeOrder)
    }
    /// The files directly in `folder`.
    public static func files(_ files: [String], in folder: String) -> [String] { files.filter { parent($0) == folder } }
    public static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }
    /// One pane of the column browser (`LibraryColumnBrowser`): a folder ("" the library folder), its subfolders and its libraries, in tree order.
    public struct Pane: Equatable, Sendable {
        public let folder: String
        public let folders: [String], files: [String]
    }
    /// The column browser's panes for the selected `folder`, Finder's columns: one per folder from the library folder down to it, so pane n's
    /// selected row is pane n + 1's folder (a leaf adds a pane of libraries only). `files` in tree order (`files(under:)`): one pass per pane, no sort.
    public static func panes(_ files: [String], folder: String) -> [Pane] {
        let parts = folder.split(separator: "/")
        return (0...parts.count).map { depth in
            let path = parts.prefix(depth).joined(separator: "/"), prefix = path.isEmpty ? "" : path + "/"
            var folders: [String] = [], seen = Set<String>(), direct: [String] = []
            for file in files where file.hasPrefix(prefix) {
                let rest = file.dropFirst(prefix.count)
                if let slash = rest.firstIndex(of: "/") {
                    let sub = prefix + rest[..<slash]
                    if seen.insert(sub).inserted { folders.append(sub) }
                } else { direct.append(file) }
            }
            return Pane(folder: path, folders: folders, files: direct)
        }
    }
    /// `panes` without the leading panes that carry no choice (owner 2026-11-24: a blank first column): while a pane holds one folder and no
    /// libraries, the browser starts at that folder. Pane `folder`s stay relative to the library folder; a single pane is kept.
    public static func visiblePanes(_ panes: [Pane]) -> [Pane] {
        var panes = panes[...]
        while panes.count > 1, let first = panes.first, first.files.isEmpty, first.folders.count == 1 { panes.removeFirst() }
        return Array(panes)
    }
    /// The path a pick stores: relative to the library folder, with backslashes when the slot's stored path uses them (Altium's Windows style).
    public static func storedPath(_ relative: String, like current: String?) -> String {
        current?.contains("\\") == true ? relative.replacingOccurrences(of: "/", with: "\\") : relative
    }
    public static func relative(_ url: URL, to root: URL) -> String {
        url.standardizedFileURL.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count).joined(separator: "/")
    }
    private static func treeOrder(_ a: String, _ b: String) -> Bool {
        a.split(separator: "/").lexicographicallyPrecedes(b.split(separator: "/")) { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// Change symbol / footprint (plan "Symbol, footprint, documents and supplier links"), an explorer: the folders under the granted library folder
/// holding libraries of the kind, the libraries of the selected folder, the items of the selected library (`candidates`, filtered by `query`); it
/// opens on the slot's current library. No Suggested group (owner 2026-11-23: often wrong). The visible candidates
/// (`pageSize`, `showMore` adds as many) are checked against the other side of every record of the page in one batched `CatalogCompatibility.check`
/// (a hypothetical inspection per candidate and record; the resolver's pin and pad cache is reused): "passes 3 of 3" for several records.
/// A query change drops the check in flight.
@MainActor @Observable public final class ComponentPicker {
    public struct Candidate: Identifiable, Equatable {
        /// The stored library path and item an association takes.
        public let path, item: String
        public let description: String
        /// Why the library's item cannot be used (its storage is missing or ambiguous): listed, not pickable (owner 2026-11-22: items were dropped silently).
        public var issue: String?
        /// Separators folded: a stored `\\` path and the explorer's `/` path name one candidate.
        public var id: String { path.replacingOccurrences(of: "\\", with: "/").lowercased() + "\u{0}" + item.lowercased() }
    }
    /// A candidate against the records: how many pass and the line ("8 pins fit the footprint", "fails: Pin 4 has no pad", "passes 2 of 3 · fails: …").
    public struct Result: Equatable { public let passes, of: Int; public let line: String }
    public nonisolated static let pageSize = 50
    public let kind: CatalogLibraryReference.Kind, slot: Int
    public var query = "" { didSet { if query != oldValue { limit = Self.pageSize; checkVisible() } } }
    /// The selected library's items.
    public private(set) var candidates: [Candidate] = []
    public private(set) var results: [String: Result] = [:]
    public private(set) var isListing = true
    public private(set) var isChecking = false
    /// The explorer's columns (`ComponentLibraryBrowser`): the folders ("" is the library folder), the selected folder and library.
    public private(set) var folders: [String] = []
    public private(set) var folder: String?
    public private(set) var file: String?
    /// The library folder's name (the "" folder).
    public private(set) var rootName = ""
    public var files: [String] { folder.map { ComponentLibraryBrowser.files(tree, in: $0) } ?? [] }
    /// The selected item's drawing (owner 2026-11-15), loaded by `showPreview`.
    public let preview = CatalogPreviewViewer()
    /// Calls of the batched check, for tests.
    @ObservationIgnored public private(set) var checkCalls = 0
    private var limit = ComponentPicker.pageSize
    /// Every library of the kind, relative and in tree order (`ComponentLibraryBrowser.files(under:)`): the column browser's input.
    public private(set) var tree: [String] = []
    /// The selected library's entries by candidate id: what the preview loads.
    @ObservationIgnored private var entries: [Candidate.ID: CatalogLibraryEntry] = [:]
    /// The slot's stored path: a pick writes its separator style.
    @ObservationIgnored private var stored: String?
    @ObservationIgnored private let resolver: @MainActor () -> CatalogReferenceResolver?
    @ObservationIgnored private let session: CatalogSession
    @ObservationIgnored private let rows: @MainActor () -> [CatalogInspection]
    @ObservationIgnored private let commit: @MainActor (Candidate) async -> Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// The picker over any host: `rows` are the records every candidate is checked against (may be hypothetical: a draft's or a
    /// series row's cells inspected with `CatalogDefinition.inspect`), `commit` stores the pick and returns whether it took (it closes the host's sheet itself).
    public init(kind: CatalogLibraryReference.Kind, slot: Int, session: CatalogSession, resolver: @escaping @MainActor () -> CatalogReferenceResolver?,
                rows: @escaping @MainActor () -> [CatalogInspection], commit: @escaping @MainActor (Candidate) async -> Bool) {
        self.kind = kind; self.slot = slot; self.session = session; self.resolver = resolver; self.rows = rows; self.commit = commit
    }

    /// The filtered candidates shown (at most `limit`).
    public var visible: [Candidate] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let matching = query.isEmpty ? candidates : candidates.filter { $0.item.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query) }
        return Array(matching.prefix(limit))
    }
    public var hasMore: Bool { visible.count == limit }
    /// The library's matching items, for "Show more (50 of 120)".
    public var matchingCount: Int {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? candidates.count : candidates.filter { $0.item.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query) }.count
    }
    /// Why the selected library could not be listed; nil when it was.
    public private(set) var listError: String?
    /// A bound the folder walk or a resolution reached (`CatalogReferenceResolver.Limits.folderEntries`): the explorer lists the first entries only,
    /// or the current item could not be found by name. Shown under the columns; nil otherwise.
    public private(set) var issue: String?
    public func showMore() { limit += Self.pageSize; checkVisible() }
    /// The listed candidate with `id`.
    public func candidate(_ id: Candidate.ID?) -> Candidate? { id.flatMap { id in candidates.first { $0.id == id } } }
    /// The listed library entry of a candidate (Duplicate); nil for an item with an issue.
    public func entry(_ id: Candidate.ID?) -> CatalogLibraryEntry? { id.flatMap { entries[$0] } }
    /// Commits the candidate through the host (6a/6b: in the slot of every record, one apply call; the host closes the picker).
    public func pick(_ candidate: Candidate) async { _ = await commit(candidate) }
    public func cancel() { task?.cancel(); checkTask?.cancel(); generation += 1; preview.cancel() }
    // A host that drops the picker without `cancel()` still stops the folder walk.
    isolated deinit { task?.cancel(); checkTask?.cancel() }
    /// Draws the selected candidate; none, or one with an issue (no entry), clears it.
    public func showPreview(_ id: Candidate.ID?) {
        guard let entry = entry(id), let resolver = resolver() else { preview.cancel(); return }
        if preview.entry?.source != entry.source || preview.entry?.index != entry.index { preview.load(entry, resolver: resolver) }
    }
    /// The resolver the picker lists with: Duplicate's target browser and source preview.
    public var libraryResolver: CatalogReferenceResolver? { resolver() }
    /// After Duplicate (POC 2026-11-22): the copy's library `file` (relative to the library folder, maybe new) is listed again and opened; returns
    /// the copy's id for the sheet to select, its preview follows. The resolver's index is dropped: a new file resolves and checks.
    public func reveal(file: String, item: String) async -> Candidate.ID? {
        guard let resolver = resolver() else { return nil }
        await resolver.invalidateCache()
        if !tree.contains(file) {
            let root = await resolver.root
            let walked = await ComponentLibraryBrowser.listing(under: root, kind: kind)
            tree = walked.files; issue = walked.truncated ? Self.truncatedIssue : nil
            folders = ComponentLibraryBrowser.folders(tree)
        }
        folder = ComponentLibraryBrowser.parent(file); select(file: file)
        await task?.value
        return candidates.first { $0.item.caseInsensitiveCompare(item) == .orderedSame }?.id
    }
    nonisolated static let truncatedIssue = "The library folder holds more than \(CatalogReferenceResolver.Limits.folderEntries.formatted()) entries: only the first are listed."
    static func limitIssue(_ resolution: CatalogResolution) -> String {
        "\(resolution.reference.item ?? "The item") could not be resolved: a bound was reached (\(resolution.diagnostics.last ?? "limit"))."
    }
    /// The records changed (a re-read) or a folder was granted: every result is checked again.
    func recheck() { results = [:]; if !isListing { checkVisible() } }

    /// Lists the folder tree and opens on the first record's current library (resolved as the rail does, a folder-only path by item).
    public func start() {
        task?.cancel()
        guard let resolver = resolver() else { isListing = false; return }
        let kind = kind, slot = slot
        let reference = rows().first?.references.first { $0.kind == kind && $0.index == slot }
        stored = reference?.path
        task = Task { [weak self] in
            let root = await resolver.root
            let walked = await ComponentLibraryBrowser.listing(under: root, kind: kind), tree = walked.files
            var current: String?, issue = walked.truncated ? Self.truncatedIssue : nil
            if let reference, let resolution = try? await resolver.resolve(reference) {
                if let source = resolution.candidates.first?.source { current = ComponentLibraryBrowser.relative(source, to: root) }
                else if resolution.status == .limit { issue = Self.limitIssue(resolution) }
            }
            guard let self, !Task.isCancelled else { return }
            self.tree = tree; self.issue = issue
            folders = ComponentLibraryBrowser.folders(tree); rootName = root.lastPathComponent
            if let current, tree.contains(current) {
                folder = ComponentLibraryBrowser.parent(current); select(file: current)
            } else {
                folder = folders.first; show([])
            }
        }
    }
    public func select(folder: String) {
        guard folder != self.folder || file != nil else { return }
        task?.cancel(); self.folder = folder; file = nil; listError = nil; show([])
    }
    /// Lists the library's items of the kind (`CatalogReferenceResolver.list`, cached).
    public func select(file: String) {
        task?.cancel()
        guard let resolver = resolver() else { return }
        self.file = file; isListing = true
        let kind = kind, path = ComponentLibraryBrowser.storedPath(file, like: stored)
        task = Task { [weak self] in
            let root = await resolver.root
            var failure: String?
            let entries: [CatalogLibraryEntry]
            do { entries = try await resolver.list(root.appending(path: file)).entries } catch { entries = []; failure = String(describing: error) }
            guard let self, !Task.isCancelled else { return }
            listError = failure
            let listed = entries.filter { $0.kind == kind }, usable = listed.filter { $0.issue == nil }
            self.entries = Dictionary(usable.map { (Candidate(path: path, item: $0.name, description: "").id, $0) }, uniquingKeysWith: { first, _ in first })
            show(listed.map { Candidate(path: path, item: $0.name, description: $0.description, issue: $0.issue) })
        }
    }
    /// `items` as the candidates (one per id); results stay by id.
    private func show(_ items: [Candidate]) {
        var seen = Set<String>()
        candidates = items.filter { seen.insert($0.id).inserted }; isListing = false; limit = Self.pageSize
        checkVisible()
    }
    /// One batched check of the visible candidates not checked yet.
    private func checkVisible() {
        checkTask?.cancel(); generation += 1
        let rows = rows()
        guard let resolver = resolver(), !rows.isEmpty else { isChecking = false; return }
        let pending = visible.filter { results[$0.id] == nil }
        guard !pending.isEmpty else { isChecking = false; return }
        let run = generation, session = session, kind = kind, slot = slot
        isChecking = true; checkCalls += 1
        checkTask = Task { [weak self] in
            let catalog = await session.definition()
            // Per candidate, each record with the candidate in the slot; a record without that slot mapped has no probe.
            let probes = pending.map { candidate in rows.compactMap { row -> CatalogInspection? in
                guard let columns = row.associationColumns(kind, index: slot) else { return nil }
                var cells = row.record.cells
                cells[columns.path] = .text(candidate.path); cells[columns.item] = .text(candidate.item)
                return try? catalog.inspect(CatalogRecord(key: row.record.key, cells: cells), duplicateKeyCount: row.duplicateKeyCount)
            } }
            let checked = try? await CatalogCompatibility.check(probes.flatMap { $0 }, resolver: resolver)
            guard let self, run == generation, !Task.isCancelled else { return }
            isChecking = false
            guard let checked else { return }
            var offset = 0
            for (candidate, own) in zip(pending, probes) {
                let records = Array(checked.records[offset..<offset + own.count]); offset += own.count
                results[candidate.id] = own.isEmpty ? Result(passes: 0, of: rows.count, line: "The slot is not mapped") : Self.result(records, kind: kind, slot: slot)
            }
        }
    }
    /// A symbol passes when its record checks ok; a footprint when its slot does.
    static func result(_ checks: [CatalogRecordCheck], kind: CatalogLibraryReference.Kind, slot: Int) -> Result {
        func footprint(_ check: CatalogRecordCheck) -> CatalogFootprintCheck? { kind == .symbol ? check.primaryFootprint : check.footprints.first { $0.index == slot } }
        func passes(_ check: CatalogRecordCheck) -> Bool { kind == .symbol ? check.status == .ok : footprint(check)?.status == .ok }
        let passing = checks.filter(passes).count
        let reason = checks.first { !passes($0) }.map { check in
            (kind == .symbol ? check.displayReasons : check.reasons + (footprint(check)?.reasons ?? [])).first ?? "the check fails"
        }
        guard checks.count == 1 else { return Result(passes: passing, of: checks.count, line: "passes \(passing) of \(checks.count)" + (reason.map { " · fails: " + $0 } ?? "")) }
        if let reason { return Result(passes: 0, of: 1, line: "fails: " + reason) }
        let shown = footprint(checks[0])
        guard let shown, !shown.matrix.isEmpty else { return Result(passes: 1, of: 1, line: shown?.reasons.first ?? "passes") }
        return Result(passes: 1, of: 1, line: "\(shown.matrix.reduce(0) { $0 + $1.pins.count }) pins fit the footprint")
    }
}
