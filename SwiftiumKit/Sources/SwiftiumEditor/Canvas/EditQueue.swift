import Observation

/// One canvas's edits in arrival order (extracted from `PcbConstraintsModel.run`): each runs after the earlier ones;
/// a close drains it. The board's constraints, the sheet and the library editor use it (plan steps 2-4).
@MainActor @Observable public final class EditQueue {
    /// A close has begun: `enqueue` refuses new work until it ends or stops (the owner clears it again).
    public var closed = false
    /// Queued tasks not ended yet: each counts from `enqueue` until its work returns, so the first of two to end leaves it busy.
    public private(set) var running = 0
    public var isBusy: Bool { running > 0 }
    /// Tests: runs as each queued task starts, before it waits for the earlier ones.
    @ObservationIgnored public var beforeEach: (() async -> Void)?
    @ObservationIgnored private var tail: Task<Void, Never>?

    public init() {}

    /// Queues `work` after the earlier work; nil (nothing queued) once `closed`.
    @discardableResult public func enqueue(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !closed else { return nil }
        let previous = tail
        running += 1
        let task = Task { [self] in
            await beforeEach?()
            _ = await previous?.value
            await work()
            running -= 1
        }
        tail = task
        return task
    }

    /// Waits until every queued task has ended, including those queued meanwhile.
    public func drain() async { while let pending = tail { await pending.value; if tail == pending { tail = nil } } }

    /// Closes the queue and cancels the last queued task only (its `work` sees `Task.isCancelled`); earlier ones still run.
    public func close() { closed = true; tail?.cancel() }
}
