import SwiftiumEditor
import Testing

/// `EditQueue`: arrival order, `drain` waits for queued work, a closed queue refuses new work, `close` cancels the last.
@MainActor @Suite struct EditQueueTests {
    @Test func runsInArrivalOrderAndDrainWaitsForAll() async {
        let queue = EditQueue()
        var done: [Int] = []
        // The first sleeps longest: without the chain it would end last.
        for (index, delay) in [30, 10, 0].enumerated() {
            queue.enqueue { try? await Task.sleep(for: .milliseconds(delay)); done.append(index) }
        }
        await queue.drain()
        #expect(done == [0, 1, 2])
    }

    @Test func closedQueueRefusesAndCloseCancelsOnlyTheLast() async {
        let queue = EditQueue()
        var cancelled: [Bool] = []
        queue.enqueue { try? await Task.sleep(for: .milliseconds(20)); cancelled.append(Task.isCancelled) }
        queue.enqueue { cancelled.append(Task.isCancelled) }
        queue.close()
        #expect(queue.enqueue {} == nil)
        await queue.drain()
        #expect(cancelled == [false, true])
        queue.closed = false
        #expect(queue.enqueue {} != nil)
    }

    @Test func busyUntilTheLastQueuedTaskEnds() async {
        let queue = EditQueue()
        #expect(!queue.isBusy)
        let first = queue.enqueue {}
        queue.enqueue { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(queue.running == 2)
        await first?.value
        #expect(queue.isBusy && queue.running == 1)
        await queue.drain()
        #expect(!queue.isBusy && queue.running == 0)
    }
}
