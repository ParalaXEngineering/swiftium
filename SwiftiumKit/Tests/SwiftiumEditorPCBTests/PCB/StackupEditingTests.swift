import Testing
import SwiftiumModel
@testable import SwiftiumEditorPCB

@MainActor @Suite struct StackupEditingTests {
    /// A standalone file's editor reports the write's refusal as its error and reads as saved on success.
    @Test func fileEditorSurfacesTheWritersRefusal() async {
        let editor = StackupFileEditor(stackRefusal: nil) { _ in "no" }
        #expect(await !editor.apply([], label: "Layer Thickness") && editor.error == "no")
        let ok = StackupFileEditor(stackRefusal: nil) { _ in nil }
        #expect(await ok.apply([], label: "Layer Thickness") && ok.error == nil)
        #expect(ok.viaGroups == [] && ok.layerRefusals.isEmpty && ok.layerWork == nil)
    }
}
