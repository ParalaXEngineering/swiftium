import Foundation

/// The platform's file grants: security-scoped access and the bookmarks that persist it. Callers pair every successful
/// `start` with one `stop`; a persisted path is never an authorization, only a resolved bookmark is.
public protocol FileAccess: Sendable {
    /// Starts access to a granted URL; false when the URL needs none or the grant is gone (a read still decides).
    func start(_ url: URL) -> Bool
    func stop(_ url: URL)
    /// A bookmark that restores the grant later; read-only unless `writable`.
    func bookmark(_ url: URL, writable: Bool) throws -> Data
    /// Resolves a bookmark; `quiet` never shows UI or mounts a volume.
    func resolve(_ bookmark: Data, quiet: Bool) throws -> (url: URL, isStale: Bool)
}

extension FileAccess {
    public func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool) { try resolve(bookmark, quiet: false) }
}

extension FileAccess where Self == SecurityScopedAccess {
    public static var platform: SecurityScopedAccess { .init() }
}
