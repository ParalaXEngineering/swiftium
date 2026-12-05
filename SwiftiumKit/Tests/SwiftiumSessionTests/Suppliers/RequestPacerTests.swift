import Foundation
import Synchronization
import Testing
@testable import SwiftiumSession

/// Virtual clock: sleeps advance it, reads advance it a little. Operations never overlap and each starts >= previous end + interval.
@Test func requestPacerSerializesAndWaitsIntervalAfterCompletion() async throws {
    let base = ContinuousClock.now, ticks = Mutex(Duration.zero), running = Mutex(0), overlapped = Mutex(false)
    let spans = Mutex<[(start: Duration, end: Duration)]>([])
    let read: @Sendable () -> Duration = { ticks.withLock { $0 += .milliseconds(7); return $0 } }
    let pacer = RequestPacer(interval: .milliseconds(100), now: { base + read() }, sleep: { d in ticks.withLock { $0 += d } })
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask {
                try await pacer.run {
                    if running.withLock({ $0 += 1; return $0 }) > 1 { overlapped.withLock { $0 = true } }
                    let start = read()
                    try await Task.sleep(for: .milliseconds(5))  // a real suspension while "in flight"
                    ticks.withLock { $0 += .milliseconds(50) }   // response time on the virtual clock
                    let end = read()
                    running.withLock { $0 -= 1 }
                    spans.withLock { $0.append((start, end)) }
                }
            }
        }
        try await group.waitForAll()
    }
    let s = spans.withLock { $0 }
    #expect(s.count == 4)
    #expect(!overlapped.withLock { $0 })
    for (a, b) in zip(s, s.dropFirst()) { #expect(b.start - a.end >= .milliseconds(100)) }
}

/// A throwing operation still records its end: the next one waits the interval after the failure.
@Test func requestPacerWaitsAfterAFailedOperation() async throws {
    struct Boom: Error {}
    let base = ContinuousClock.now, ticks = Mutex(Duration.zero), waits = Mutex<[Duration]>([])
    let pacer = RequestPacer(interval: .seconds(2), now: { base + ticks.withLock { $0 } },
                             sleep: { d in ticks.withLock { $0 += d }; waits.withLock { $0.append(d) } })
    _ = try? await pacer.run { throw Boom() }
    try await pacer.run {}
    let w = waits.withLock { $0 }
    #expect(w.count == 1)
    #expect(w.allSatisfy { $0 <= .seconds(2) })
}

/// A cancelled waiter leaves the queue; the next caller is not blocked behind it.
@Test func requestPacerCancelledWaiterDoesNotBlockOthers() async throws {
    let pacer = RequestPacer(interval: .seconds(2), sleep: { try await Task.sleep(for: .milliseconds($0 == .zero ? 0 : 1)) })
    try await pacer.run {}
    let cancelled = Task { try await pacer.run {} }
    cancelled.cancel()
    _ = try? await cancelled.value
    try await pacer.run {}
}
