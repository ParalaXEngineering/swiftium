import Foundation
import SwiftiumSession

// MARK: Library page (S7)

extension ProjectTemplateViewModel {
    /// One link of the page: its manifest path and the status read with the template.
    public struct LibraryRow: Identifiable, Sendable {
        public let link: ProjectTemplate.LibraryLinkStatus
        public var id: String { link.path }
        public var name: String { (link.path as NSString).lastPathComponent }
        public var kind: String { (link.path as NSString).pathExtension.lowercased() }
        public var isDbLib: Bool { kind == "dblib" }
        /// "Found", "Missing", or for a DbLib "connection not checked" (a database is never connected from the template).
        public var status: (text: String, ok: Bool) { !link.found ? ("Missing", false) : isDbLib ? ("Found; connection not checked", true) : ("Found", true) }
    }

    public var libraryRows: [LibraryRow] { libraryLinks.map(LibraryRow.init(link:)) }

    /// The page's summary: Links, Copied, Linked, Local library.
    public var librarySummary: [(name: String, value: String)] {
        let copied = libraryLinks.count { $0.mode == .copy }
        return [("Links", "\(libraryLinks.count)"), ("Copied", "\(copied)"), ("Linked", "\(libraryLinks.count - copied)"),
                ("Local library", template?.library.createLocalLibrary == true ? "Created with the project" : "None")]
    }

    /// Adds a picked library file (its access is started for the read); selects the new link.
    public func addLibraryLink(_ url: URL, mode: ProjectTemplate.Link.Mode) async {
        await editLibrary { folder in
            let scoped = SecurityScopedAccess.platform.start(url)
            defer { if scoped { SecurityScopedAccess.platform.stop(url) } }
            _ = try ProjectTemplate.addLibraryLink(url, mode: mode, in: folder)
        }
    }
    public func removeLibraryLink(_ path: String) async { await editLibrary { try ProjectTemplate.removeLibraryLink(path: path, in: $0) } }
    public func setLibraryLinkMode(_ path: String, _ mode: ProjectTemplate.Link.Mode) async {
        await editLibrary { _ = try ProjectTemplate.setLibraryLinkMode(path: path, mode: mode, in: $0) }
    }
    public func setCreateLocalLibrary(_ on: Bool) async { await editLibrary { try ProjectTemplate.setCreateLocalLibrary(on, in: $0) } }

    private func editLibrary(_ edit: @escaping @Sendable (URL) async throws -> Void) async {
        let before = Set(libraryLinks.map(\.path))
        await editRules(error: \.libraryError, edit)
        // The selection follows an added link or a mode change (the link's path changes); else it stays or falls to the first.
        if let added = libraryLinks.first(where: { !before.contains($0.path) }) { librarySelection = added.path }
        else if !libraryLinks.contains(where: { $0.path == librarySelection }) { librarySelection = libraryLinks.first?.path }
    }
}
