import Synchronization
import SwiftiumEditor
import Testing

/// Contracts C7 `PreviewRunner`: one running task, the newest wanted input next, results for another version or after a
/// cancel dropped.
@MainActor @Suite struct PreviewRunnerTests {
    /// A work body that records its inputs and the most builds running at once, and waits for `open` while `held`.
    final class Work: Sendable {
        private struct State { var held = false; var seen: [Int] = []; var running = 0, most = 0; var waiting: [CheckedContinuation<Void, Never>] = [] }
        private let state = Mutex(State())
        init(held: Bool) { state.withLock { $0.held = held } }
        var seen: [Int] { state.withLock { $0.seen } }
        var most: Int { state.withLock { $0.most } }
        func open() { for c in state.withLock({ s in s.held = false; defer { s.waiting = [] }; return s.waiting }) { c.resume() } }
        func run(_ input: Int) async -> Int {
            state.withLock { $0.seen.append(input); $0.running += 1; $0.most = max($0.most, $0.running) }
            await withCheckedContinuation { c in
                let held = state.withLock { s -> Bool in if s.held { s.waiting.append(c) }; return s.held }
                if !held { c.resume() }
            }
            try? await Task.sleep(for: .milliseconds(2))
            state.withLock { $0.running -= 1 }
            return input
        }
    }

    private func waitStarted(_ work: Work, _ count: Int) async {
        while work.seen.count < count { try? await Task.sleep(for: .milliseconds(1)) }
    }

    @Test func latestWantedInputRunsNextAndOneTaskAtATime() async {
        let work = Work(held: true)
        var delivered: [Int] = []
        let runner = PreviewRunner<Int, Int, Int>(current: { 1 }, work: { await work.run($0) }, deliver: { delivered.append($0) })
        runner.want(1, version: 1)
        await waitStarted(work, 1)
        for input in 2...4 { runner.want(input, version: 1) }
        work.open()
        await runner.idle()
        #expect(work.seen == [1, 4] && delivered == [1, 4] && work.most == 1 && runner.isIdle)
        for input in 5...20 { runner.want(input, version: 1); try? await Task.sleep(for: .milliseconds(1)) }
        await runner.idle()
        #expect(work.most == 1 && delivered.last == 20)
    }

    @Test func resultForAnotherVersionIsDropped() async {
        let work = Work(held: true)
        var shown = 1, delivered: [Int] = []
        let runner = PreviewRunner<Int, Int, Int>(current: { shown }, work: { await work.run($0) }, deliver: { delivered.append($0) })
        runner.want(1, version: 1)
        await waitStarted(work, 1)
        shown = 2
        work.open()
        await runner.idle()
        #expect(delivered.isEmpty)
        runner.want(2, version: 2)
        await runner.idle()
        #expect(delivered == [2])
    }

    @Test func inputMadeWhenTheRunStarts() async {
        let work = Work(held: true)
        var state = 1, delivered: [Int] = []
        let runner = PreviewRunner<Int, Int, Int>(current: { state }, work: { await work.run($0) }, deliver: { delivered.append($0) })
        runner.want { (state, state) }
        await waitStarted(work, 1)
        runner.want { (state, state) }
        state = 2
        work.open()
        await runner.idle()
        #expect(work.seen == [1, 2] && delivered == [2])
        runner.want { nil }
        await runner.idle()
        #expect(work.seen == [1, 2])
    }

    @Test func cancelDropsTheResultBeingBuiltAndTheWantedInput() async {
        let work = Work(held: true)
        var delivered: [Int] = []
        let runner = PreviewRunner<Int, Int, Int>(current: { 1 }, work: { await work.run($0) }, deliver: { delivered.append($0) })
        runner.want(1, version: 1)
        await waitStarted(work, 1)
        runner.want(2, version: 1)
        runner.cancel()
        work.open()
        await runner.idle()
        #expect(delivered.isEmpty && work.seen == [1])
        runner.want(3, version: 1)
        await runner.idle()
        #expect(delivered == [3])
    }
}
