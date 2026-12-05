import SwiftiumDerived
import SwiftiumModel
import Testing
@testable import SwiftiumRender

@Test func renderStyleDrawsWithItsPalette() {
    // The default style draws with the Altium palette at its opacity.
    let style = PCBRenderStyle()
    #expect(style.background == SIMD4(0, 0, 0, 1) && style.color(for: PcbLayer(0x01000001)) == SIMD4(1, 0, 0, Float(style.opacity)))
    let soft = PCBPalette.altiumSoft
    #expect(PCBRenderStyle(palette: soft).background == soft.background)
}
