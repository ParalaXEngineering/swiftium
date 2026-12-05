import Foundation
import Observation
import SwiftiumEditor
import SwiftiumSession

/// App preferences only; bookmarks are captured while the picked file or folder is still accessed.
@MainActor public struct RecentDocuments {
    public static let key = "recentDocuments"
    public struct Entry: Codable, Identifiable, Equatable {
        public enum Kind: String, Codable { case project, document, catalog }
        public let path: String
        public let name: String
        public let kind: Kind
        public let bookmark: Data
        public var project: String?
        public var id: String { path }
        /// Cached per refresh (`RecentDocuments.refresh()`): never resolves a bookmark.
        @MainActor public var isAvailable: Bool { RecentDocuments.available(self) }
        @MainActor fileprivate var checkAvailable: Bool {
            guard let url = resolved() else { return false }
            let accessed = SecurityScopedAccess.platform.start(url)
            defer { if accessed { SecurityScopedAccess.platform.stop(url) } }
            return FileManager.default.fileExists(atPath: project.map { url.appending(path: $0).path } ?? url.path)
        }
        @MainActor public var title: String { name + (isAvailable ? "" : " (not found)") }
        @MainActor public func resolved() -> URL? {
            #if DEBUG
            RecentDocuments.resolutions += 1
            #endif
            return try? SecurityScopedAccess.platform.resolve(bookmark).url
        }
    }
    #if DEBUG
    public static var resolutions = 0
    #endif
    /// Decoded list and each entry's availability, rebuilt only when the stored Data differs or on `refresh()`; `generation` counts rebuilds.
    private static var cache: (data: Data?, entries: [Entry], available: [String: Bool]) = (nil, [], [:])
    public private(set) static var generation = 0
    /// Bumped by `refresh()` and `save`, outside view updates: menus and the recent list read it to redraw.
    @MainActor @Observable public final class Changes { public static let shared = Changes(); public var count = 0 }
    private static func load(force: Bool = false) -> [Entry] {
        let data = EditorSettings.store.data(forKey: key)
        if force || data != cache.data {
            let entries = data.flatMap { try? PropertyListDecoder().decode([Entry].self, from: $0) } ?? []
            cache = (data, entries, Dictionary(entries.map { ($0.id, $0.checkAvailable) }, uniquingKeysWith: { $1 }))
            generation += 1
        }
        return cache.entries
    }
    public static var entries: [Entry] { load() }
    fileprivate static func available(_ entry: Entry) -> Bool { _ = load(); return cache.available[entry.id] ?? entry.checkAvailable }
    /// Checks the files again (the app became active).
    public static func refresh() { _ = load(force: true); Changes.shared.count += 1 }
    public static func remember(_ url: URL, name: String, kind: Entry.Kind, project: String? = nil, bookmark: Data? = nil) {
        guard !BoardViewModel.launchOpensFiles, let bookmark = bookmark ?? (try? SecurityScopedAccess.platform.bookmark(url, writable: false)) else { return }
        let path = url.standardizedFileURL.path
        let entry = Entry(path: path, name: name, kind: kind, bookmark: bookmark, project: project)
        save(Array(([entry] + entries.filter { $0.path != path }).prefix(10)))
    }
    public static func remove(_ entry: Entry) { save(entries.filter { $0.id != entry.id }) }
    public static func clear() { save([]) }
    private static func save(_ entries: [Entry]) { EditorSettings.store.set(try? PropertyListEncoder().encode(entries), forKey: key); Changes.shared.count += 1 }
}
