import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

@Suite struct StackupTextEditTests {
    /// A committed thickness rewrites the layer's key in place; a refused value leaves the text byte-identical.
    @Test func thicknessEditWritesAndRefusalLeavesTheTextAlone() throws {
        var text = try StackupText(data: Data(StackupTextTests.sample.utf8))
        let core = try #require(text.stack.layers.first { $0.kind == .core }), ref = try #require(PcbConstraintEdit.LayerRef(core))
        #expect(text.editRefusal == nil)
        try text.apply(.layerThickness(ref, "40mil"))
        #expect(text.stack.layers.first { $0.kind == .core }?.thicknessTicks == 400_000)
        let before = text.data
        #expect(throws: Error.self) { try text.apply(.layerThickness(ref, "0mil")) }
        #expect(text.data == before)
    }
}
