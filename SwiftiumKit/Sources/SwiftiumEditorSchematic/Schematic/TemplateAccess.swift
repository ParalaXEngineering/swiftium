import Foundation
import SwiftiumSession
import SwiftiumEditor

/// A picked template and its containing-folder grant, held until its linked bytes have been loaded.
@MainActor public final class TemplateAccess {
    public let url: URL
    private let scopes: SecurityScopes
    private let owner = DocumentStore.Owner.make()
    private let store: UserDefaults
    private let start: (URL) -> Bool
    private let readDirectory: (URL) throws -> Void
    public private(set) var needsFolder: Bool
    private static func key(_ url: URL) -> String { "schematicTemplateFolder:" + DocumentStore.locator(url.deletingLastPathComponent().path) }

    public init(_ url: URL, store: UserDefaults = EditorSettings.store,
         start: @escaping (URL) -> Bool = { SecurityScopedAccess.platform.start($0) },
         stop: @escaping @Sendable (URL) -> Void = { SecurityScopedAccess.platform.stop($0) },
         readDirectory: @escaping (URL) throws -> Void = { _ = try FileManager.default.contentsOfDirectory(atPath: $0.path) }) throws {
        guard url.pathExtension.lowercased() == "schdot" else { throw CocoaError(.fileReadUnknown) }
        self.url = url; self.store = store; self.start = start; self.readDirectory = readDirectory; scopes = SecurityScopes(stopAccess: stop)
        needsFolder = false
        if start(url) { scopes.hold(url, for: owner) }
        needsFolder = try SchematicEdit.templateHasLinkedImages(contentsOf: url)
        if needsFolder, let data = store.data(forKey: Self.key(url)) {
            if let folder = try? SecurityScopedAccess.platform.resolve(data).url {
                try? grant(folder)
            }
        }
    }

    public func grant(_ folder: URL) throws {
        guard DocumentStore.locator(folder.path) == DocumentStore.locator(url.deletingLastPathComponent().path) else { throw CocoaError(.fileReadNoPermission) }
        let held = start(folder)
        defer { if held { scopes.hold(folder, for: owner) } }
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw CocoaError(.fileReadNoPermission) }
        // A false start can mean an accessible app-container folder; require a real directory read in either case.
        try readDirectory(folder)
        let data = try SecurityScopedAccess.platform.bookmark(folder, writable: false)
        store.set(data, forKey: Self.key(url))
        needsFolder = false
    }
}
