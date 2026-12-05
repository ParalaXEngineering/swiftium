import Foundation

/// Serializes requests across every caller of one instance and waits `interval` after each one completes before the next starts.
/// Mouser allows 30 requests per minute, so `shared` (2 s) paces every `MouserClient` in the process.
public actor RequestPacer {
    public static let shared = RequestPacer(interval: .seconds(2))
    /// A pacer that never waits (tests of other behavior).
    public static let none = RequestPacer(interval: .zero)

    private let interval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private var lastEnd: ContinuousClock.Instant?
    private var tail: Task<Void, Never>?

    public init(interval: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.interval = interval; self.now = now; self.sleep = sleep
    }

    /// Runs `operation` alone: callers are serialized in arrival order and each starts at least `interval` after the previous operation
    /// COMPLETED (returned or threw), so any two real request starts are `interval` apart whatever the scheduling. A cancelled waiter
    /// leaves the queue without consuming a slot; cancelling a running one cancels its operation, which still records its end.
    public func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let turn = Task<T, Error> { [self] in
            await previous?.value
            try Task.checkCancellation()
            if let last = lastEnd {
                let delay = last + interval - now()
                if delay > .zero { try await sleep(delay) }
            }
            defer { lastEnd = now() }
            return try await operation()
        }
        tail = Task { _ = try? await turn.value }
        return try await withTaskCancellationHandler { try await turn.value } onCancel: { turn.cancel() }
    }
}
