import SwiftiumEditor
import Testing

/// `EditorClipboard`: FIFO order, and `operations` counts each queued operation until it ends.
@MainActor @Suite struct EditorClipboardTests {
    @Test func runsInEnqueueOrderEvenWhenTheFirstSuspends() async {
        let clipboard = EditorClipboard<Int>()
        var done: [Int] = []
        clipboard.enqueue { try? await Task.sleep(for: .milliseconds(30)); clipboard.content = 1; done.append(1) }
        clipboard.enqueue { done.append(2); clipboard.content = 2 }
        await clipboard.applied()
        #expect(done == [1, 2] && clipboard.content == 2)
    }

    @Test func operationsCountUntilEachEndsAndAppliedWaitsForTheLast() async {
        let clipboard = EditorClipboard<Int>()
        var seen: [Int] = []
        clipboard.enqueue { try? await Task.sleep(for: .milliseconds(20)); seen.append(clipboard.operations) }
        clipboard.enqueue { seen.append(clipboard.operations) }
        #expect(clipboard.operations == 2)
        await clipboard.applied()
        #expect(seen == [2, 1] && clipboard.operations == 0)
    }
}
