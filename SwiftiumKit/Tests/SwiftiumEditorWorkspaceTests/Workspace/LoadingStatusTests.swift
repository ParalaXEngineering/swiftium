import Testing
import SwiftiumEditorWorkspace

/// The shell's bottom strip text: nothing loading says nothing; a project opening with nothing shown says "Opening project…".
@MainActor @Suite struct LoadingStatusTests {
    @Test func loadingStatusFollowsTheLoadFlag() {
        let model = BoardViewModel()
        #expect(model.loadingStatus == nil)
        model.isLoading = true
        #expect(model.loadingStatus == "Opening project…")
    }
}
