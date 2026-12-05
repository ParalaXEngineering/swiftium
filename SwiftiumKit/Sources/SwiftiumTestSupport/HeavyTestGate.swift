import Foundation
import Synchronization

/// Runs heavy corpus tests (large boards, big OutJob projects) one at a time within the test process, so parallel suites do
/// not starve each other's cooperative threads and main actor. Releases on throw and on cancellation (a `.timeLimit` that
/// fires while waiting leaves the queue; one that fires while running ends the body, then releases).
public enum HeavyTestGate {
    private struct State { var busy = false; var next = 0; var waiters: [(id: Int, resume: CheckedContinuation<Void, Error>)] = [] }
    private static let state = Mutex(State())

    @MainActor public static func run<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await body()
    }

    private static func acquire() async throws {
        let id = state.withLock { $0.next += 1; return $0.next }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let now = state.withLock { s -> Bool in
                    if !s.busy { s.busy = true; return true }
                    s.waiters.append((id, c)); return false
                }
                if now { c.resume() }
                else if Task.isCancelled { cancel(id) }
            }
        } onCancel: { cancel(id) }
    }

    private static func cancel(_ id: Int) {
        let c = state.withLock { s -> CheckedContinuation<Void, Error>? in
            guard let i = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return s.waiters.remove(at: i).resume
        }
        c?.resume(throwing: CancellationError())
    }

    private static func release() {
        let c = state.withLock { s -> CheckedContinuation<Void, Error>? in
            if s.waiters.isEmpty { s.busy = false; return nil }
            return s.waiters.removeFirst().resume
        }
        c?.resume()
    }
}
