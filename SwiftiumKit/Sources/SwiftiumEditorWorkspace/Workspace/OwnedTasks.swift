import Foundation
import Synchronization

/// Tasks cancelled when their owner goes away: dropping a task handle does not cancel the task, and a subscription
/// task would otherwise keep its session (documents, scenes) alive after the window closes.
public final class OwnedTasks: Sendable {
    private let tasks = Mutex<[String: Task<Void, Never>]>([:])
    /// Cancels the task under `key` and keeps `task` there instead.
    public func replace(_ key: String, with task: Task<Void, Never>?) { tasks.withLock { $0[key]?.cancel(); $0[key] = task } }
    public func wait(for key: String) async { await tasks.withLock { $0[key] }?.value }
    public init() {}
    deinit { tasks.withLock { for task in $0.values { task.cancel() } } }
}
