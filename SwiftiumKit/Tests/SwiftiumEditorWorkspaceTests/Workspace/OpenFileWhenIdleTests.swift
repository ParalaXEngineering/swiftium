import Foundation
import Testing
import SwiftiumEditorWorkspace

/// Finder open during launch waits for the window to be idle; a window that stays busy says why instead of dropping the open.
@MainActor @Suite struct OpenFileWhenIdleTests {
    @Test func busyWindowRefusesWithAVisibleReason() async {
        let model = BoardViewModel()
        model.isLoading = true
        let opened = await model.openFileWhenIdle(URL(filePath: "/tmp/Board.PcbDoc"), timeout: .milliseconds(120))
        #expect(!opened)
        #expect(model.error == "Could not open Board.PcbDoc: Swiftium is busy or closing.")
    }

    @Test func waitsUntilIdleThenOpens() async {
        let model = BoardViewModel()
        model.isLoading = true
        Task { try? await Task.sleep(for: .milliseconds(100)); model.isLoading = false }
        // An unsupported extension still reaches openFile, which reports its own error: proves the open ran after the wait.
        let opened = await model.openFileWhenIdle(URL(filePath: "/tmp/notes.txt"), timeout: .seconds(5))
        #expect(opened)
        #expect(model.error?.hasPrefix("Choose a project") == true)
    }
}
