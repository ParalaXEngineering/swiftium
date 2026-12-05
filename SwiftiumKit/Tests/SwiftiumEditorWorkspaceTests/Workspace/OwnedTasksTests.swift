import SwiftiumEditorWorkspace
import Testing

private func sleeper() -> Task<Void, Never> { Task { try? await Task.sleep(for: .seconds(60)) } }

/// Replacing a key cancels the task it held; releasing the owner cancels every task it still holds.
@Test func ownedTasksCancelOnReplaceAndOnRelease() async {
    var tasks: OwnedTasks? = OwnedTasks()
    let first = sleeper(), second = sleeper(), other = sleeper()
    tasks?.replace("a", with: first); tasks?.replace("b", with: other)
    tasks?.replace("a", with: second)
    await first.value
    #expect(first.isCancelled && !second.isCancelled && !other.isCancelled)
    tasks = nil
    await second.value; await other.value
    #expect(second.isCancelled && other.isCancelled)
}
