import Foundation
import SwiftiumSession
import Synchronization


/// Security-scoped URLs, each started once and leased by the owners (projects and free documents, `ProjectSession.owner`,
/// of every window) that depend on it: the one that granted it and any opened later inside it. App-wide (`shared`), like
/// the `DocumentStore` whose sessions read through them: access stops when the last owner releases it.
public final class SecurityScopes: Sendable {
    public typealias Owner = DocumentStore.Owner
    public static let shared = SecurityScopes()
    /// Each held URL's leases keyed by its resolved path (one grant per folder however it was spelled), and each owner's
    /// dependencies (the resolved paths it reads): a URL held later is leased to every owner it covers.
    private struct Grant: Sendable { let heldURL: URL; let writable: Bool; var owners: Set<Owner> }
    private struct State: Sendable { var leases: [String: Grant] = [:], dependencies: [Owner: Set<String>] = [:] }
    private let state = Mutex(State())
    private let stopAccess: @Sendable (URL) -> Void
    public init(stopAccess: @escaping @Sendable (URL) -> Void = { SecurityScopedAccess.platform.stop($0) }) { self.stopAccess = stopAccess }
    /// Adopts a URL whose access the caller started, leased by `owner` and by every owner with a dependency it covers; a URL
    /// already held keeps one start, upgrading a known reader to an explicitly granted writer without losing owners.
    public func hold(_ url: URL, for owner: Owner, writable: Bool = false) {
        let root = Self.resolved(url)
        let ended: URL? = state.withLock { s in
            let prior = s.leases[root]
            let grant: Grant
            let ended: URL?
            // A writable hold is the newest grant (a fresh pick), so it replaces even a prior lease that only claims writable
            // (a restored bookmark may be stale or read-only); a reader reuses any prior lease.
            if let prior, !writable {
                grant = prior; ended = url
            } else {
                // The value owns the actual new security-scoped token.
                grant = Grant(heldURL: url, writable: writable, owners: prior?.owners ?? [])
                ended = prior?.heldURL
            }
            s.leases[root] = grant
            s.leases[root]!.owners.insert(owner)
            for (other, paths) in s.dependencies where paths.contains(where: { Self.covers(root, $0) }) { s.leases[root]!.owners.insert(other) }
            return ended
        }
        if let ended { stopAccess(ended) }
    }
    /// Records that `owner` reads `path`: it leases every held URL that covers it (it or a folder above it), now and when one
    /// is held later. Both sides are compared resolved (`/tmp` and `/private/tmp`, symlinks); the held URL itself is kept for
    /// stopping.
    public func share(covering path: String, for owner: Owner) {
        let path = Self.resolved(URL(filePath: path))
        state.withLock { s in
            s.dependencies[owner, default: []].insert(path)
            for root in s.leases.keys where Self.covers(root, path) { s.leases[root]!.owners.insert(owner) }
        }
    }
    private static func covers(_ root: String, _ path: String) -> Bool { path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
    private static func resolved(_ url: URL) -> String { DocumentStore.locator(url.path) }
    public func release(_ owner: Owner) {
        let ended = state.withLock { s in
            s.dependencies[owner] = nil
            for root in s.leases.keys { s.leases[root]!.owners.remove(owner) }
            let ended = s.leases.filter { $0.value.owners.isEmpty }
            for root in ended.keys { s.leases[root] = nil }
            return ended.values.map(\.heldURL)
        }
        for url in ended { stopAccess(url) }
    }
    /// The owners leasing a URL (any spelling of the held one), for tests.
    public func owners(of url: URL) -> Set<Owner> { state.withLock { $0.leases[Self.resolved(url)]?.owners ?? [] } }
    public func isWritable(_ url: URL) -> Bool { state.withLock { $0.leases[Self.resolved(url)]?.writable == true } }
    deinit { for url in state.withLock({ $0.leases.values.map(\.heldURL) }) { stopAccess(url) } }
}
