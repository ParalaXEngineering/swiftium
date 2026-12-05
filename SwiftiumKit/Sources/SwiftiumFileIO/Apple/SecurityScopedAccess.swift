import Foundation

/// Apple security scopes: macOS bookmarks carry the scope (read-only unless writable); iOS bookmarks need no options.
public struct SecurityScopedAccess: FileAccess {
    public init() {}
    public func start(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
    public func stop(_ url: URL) { url.stopAccessingSecurityScopedResource() }
    public func bookmark(_ url: URL, writable: Bool) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = writable ? [.withSecurityScope] : [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    public func resolve(_ bookmark: Data, quiet: Bool) throws -> (url: URL, isStale: Bool) {
        #if os(macOS)
        var options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        var options: URL.BookmarkResolutionOptions = []
        #endif
        if quiet { options.formUnion([.withoutUI, .withoutMounting]) }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
        return (url, stale)
    }
}
