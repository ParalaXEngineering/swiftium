/// A canvas preview built off the main actor (contracts C7, the `SheetViewer.show` loop): one wanted input, one running task,
/// the newest wanted input next (those wanted meanwhile are skipped). A result is delivered only while `current()` still is
/// the version its input was wanted for and no `cancel()` came since; otherwise (or when `work` gives nil) it is dropped.
@MainActor public final class PreviewRunner<Input: Sendable, Version: Equatable, Output: Sendable> {
    private let current: @MainActor () -> Version?
    private let work: @Sendable (Input) async -> Output?
    private let deliver: @MainActor (Output) -> Void
    private var wanted: (@MainActor () -> (input: Input, version: Version)?)?
    private var running: Task<Void, Never>?
    private var run = 0

    /// `current`: the version shown now; `work` runs on a detached task; `deliver` gets each result that still applies.
    public init(current: @escaping @MainActor () -> Version?, work: @escaping @Sendable (Input) async -> Output?, deliver: @escaping @MainActor (Output) -> Void) {
        self.current = current; self.work = work; self.deliver = deliver
    }

    /// Builds `input`, wanted for `version`, once the running build ends (at once when none runs).
    public func want(_ input: Input, version: Version) { want { (input, version) } }

    /// Like `want(_:version:)`, with the input and version taken by `make` on the main actor when the build starts, so what
    /// finished meanwhile is in it; nil (nothing to build) skips the build.
    public func want(_ make: @escaping @MainActor () -> (input: Input, version: Version)?) {
        wanted = make
        guard running == nil else { return }
        running = Task { [weak self] in
            while let self, let make = self.wanted {
                self.wanted = nil
                guard let next = make() else { continue }
                let run = self.run, work = self.work, input = next.input
                let output = await Task.detached(priority: .userInitiated) { await work(input) }.value
                guard run == self.run, self.current() == next.version, let output else { continue }
                self.deliver(output)
            }
            self?.running = nil
        }
    }

    /// Drops the wanted input and the result being built.
    public func cancel() { run &+= 1; wanted = nil }

    public var isIdle: Bool { running == nil }
    /// Waits until nothing is wanted or running (tests).
    public func idle() async { while let task = running { await task.value } }
}
