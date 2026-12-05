/// The process-wide Copy/Cut/Paste clipboard of one editor kind: a FIFO chain plus a count of operations not
/// finished. Each viewer type holds one in a `static let` (Swift has no stored statics in generic types).
@MainActor public final class EditorClipboard<Selection> {
    /// The last copied or cut selection.
    public var content: Selection?
    /// Queued operations not ended yet; Paste stays enabled while one is pending.
    public private(set) var operations = 0
    /// The last queued operation: a Paste captures it synchronously and waits for exactly that one.
    public private(set) var tail: Task<Void, Never>?

    public init() {}

    /// All windows enqueue synchronously so Paste observes every preceding Copy or Cut: `work` runs after the earlier ones.
    @discardableResult public func enqueue(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        operations += 1
        let task = Task { [self] in
            await previous?.value
            await work()
            operations -= 1
        }
        tail = task
        return task
    }

    /// Waits for the last queued operation (and so every earlier one).
    public func applied() async { await tail?.value }
}
