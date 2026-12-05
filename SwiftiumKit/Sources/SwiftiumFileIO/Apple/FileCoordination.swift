import Foundation

extension SafeWrite {
    /// Runs `body` as a coordinated replacement of `url`, so coordinated writers (Finder, iCloud, other apps' file presenters)
    /// wait for it and it waits for them; uncoordinated writers can still race. Synchronous and blocking: never nest it for
    /// the same URL (a second coordinator on this thread waits for the first) and keep long work outside.
    public static func coordinateWrite<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { granted in outcome = Result { try body(granted) } }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        return try outcome.get()
    }
    /// As `coordinateWrite`, for inspection: writers of `url` wait for it and it waits for them.
    public static func coordinateRead<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { granted in outcome = Result { try body(granted) } }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileReadUnknown) }
        return try outcome.get()
    }
}
