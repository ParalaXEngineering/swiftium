import Testing

// MainActor tests still interleave at awaits; only one test can own the foreground accessibility window.
struct HostedWindow: TestTrait, TestScoping {
    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? { testCase == nil ? self : nil }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await HostedWindowLock.shared.acquire()
        do { try await function() }
        catch { await HostedWindowLock.shared.release(); throw error }
        await HostedWindowLock.shared.release()
    }
}

extension Trait where Self == HostedWindow {
    static var hostedWindow: Self { Self() }
}

private actor HostedWindowLock {
    static let shared = HostedWindowLock()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if held { await withCheckedContinuation { waiting.append($0) } }
        else { held = true }
    }
    func release() {
        if waiting.isEmpty { held = false }
        else { waiting.removeFirst().resume() }
    }
}
