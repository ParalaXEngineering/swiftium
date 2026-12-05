import SwiftiumEditor
import Testing

/// One test at a time across the whole target: `RecentDocuments` keeps statics (cache, resolution count) that every opened
/// document touches, and SwiftPM runs suites in parallel where the hosted scheme runs serially.
private actor Gate {
    static let shared = Gate()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }
    func leave() { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }
}

/// Scopes `EditorSettings.store` to a private suite for one test and runs it alone (package twin of the hosted trait in
/// SwiftiumTests/App, which only isolates because the hosted scheme is serial).
struct IsolatedSettings: TestTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await Gate.shared.enter()
        do { try await EditorSettings.$testStore.withValue(TestSettings()) { try await function() } } catch { await Gate.shared.leave(); throw error }
        await Gate.shared.leave()
    }
}

extension Trait where Self == IsolatedSettings {
    static var isolatedSettings: Self { Self() }
}
