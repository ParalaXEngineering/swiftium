import Foundation
import Testing

/// B37: a test whose synchronous hook (a command, validator, build or SafeWrite checkpoint) parks its thread on a
/// semaphore holds a cooperative worker until another task of the same test signals it. Run in parallel, enough of them
/// fill the cooperative pool (one worker per core) and the signalling tasks are never scheduled. This trait admits only a
/// few such tests at once; each blocks at most one worker at a time, so most of the pool stays free.
struct ThreadBlockingLimit: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    /// Test cases only, once each: a suite scope or a nested one (a tagged test in a tagged suite) runs inside its slot.
    /// ponytail: a cancelled test still waits for its slot; make `acquire` cancellation-aware if tests get time limits.
    @TaskLocal static var holdsSlot = false

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil, !Self.holdsSlot else { return try await function() }
        await ThreadBlockingSlots.shared.acquire()
        do { try await Self.$holdsSlot.withValue(true) { try await function() } } catch { await ThreadBlockingSlots.shared.release(); throw error }
        await ThreadBlockingSlots.shared.release()
    }
}

extension Trait where Self == ThreadBlockingLimit {
    /// Apply to every test that parks a thread on a semaphore while its other tasks must still run.
    static var blocksAThread: Self { Self() }
}

/// An async counting limiter: waiters suspend, never block a thread.
private actor ThreadBlockingSlots {
    static let shared = ThreadBlockingSlots()
    private var free = max(1, ProcessInfo.processInfo.activeProcessorCount / 4)
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { free += 1 } else { waiters.removeFirst().resume() }
    }
}
