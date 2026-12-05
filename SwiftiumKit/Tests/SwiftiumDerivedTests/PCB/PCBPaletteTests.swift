import SwiftiumModel
import Testing
@testable import SwiftiumDerived

@Test func altiumPaletteGivesAltiumDefaultLayerColours() {
    func rgb(_ layer: UInt32) -> UInt32 {
        let c = PCBPalette.altium.color(for: PcbLayer(layer)) * 255
        return UInt32(c.x.rounded()) << 16 | UInt32(c.y.rounded()) << 8 | UInt32(c.z.rounded())
    }
    #expect(rgb(0x01000001) == 0xFF0000) // Top Layer
    #expect(rgb(0x0100FFFF) == 0x0000FF) // Bottom Layer
    #expect(rgb(0x01030006) == 0xFFFF00) // Top Overlay
    #expect(rgb(0x0103000F) == 0xC0C0C0) // Multi-Layer
    #expect(rgb(0x01000002) == 0xBC8E00) // Mid-Layer 1
    #expect(rgb(0x01020001) == 0xFF00FF) // Mechanical 1
    #expect(rgb(0x01030016) == 0x009190) // Pad Holes
    #expect(PCBPalette.altium.background == SIMD4(0, 0, 0, 1))
    #expect(PCBPalette.altium.color(for: PcbLayer(0x01000001), opacity: 0.75) == SIMD4(1, 0, 0, 0.75))
}

@Test func altiumSoftKeepsHuesOnDarkGrey() {
    let soft = PCBPalette.altiumSoft
    #expect(soft.background.x > 0.1 && soft.background.x == soft.background.y - 0.005)
    let top = soft.color(for: PcbLayer(0x01000001)), bottom = soft.color(for: PcbLayer(0x0100FFFF))
    #expect(top.x > top.y && top.y == top.z && top.x < 1)       // still red, less saturated
    #expect(bottom.z > bottom.x && bottom.x == bottom.y)        // still blue
}

@Test func realisticPaletteIsOpaqueMaterialsAndTheAltiumPalettesKeepTheDisplayOpacity() {
    let r = PCBPalette.realistic, copper = PCBMaterialColor.copper
    #expect(PCBPalette.allCases.contains(.realistic) && r.title == "Realistic")
    for layer in [0x01000001, 0x0100FFFF, 0x01000002, 0x0103000F] as [UInt32] { #expect(r.color(for: PcbLayer(layer), opacity: 0.4) == SIMD4(copper.red, copper.green, copper.blue, 1)) }
    let gold = r.color(for: PcbLayer(0x0103000A)), white = r.color(for: PcbLayer(0x01030007))
    #expect(gold == r.color(for: PcbLayer(0x0103000B)) && gold.x > gold.z + 0.4)
    #expect(white == SIMD3(PCBMaterialColor.overlay.red, PCBMaterialColor.overlay.green, PCBMaterialColor.overlay.blue))
    #expect(r.color(for: PCBViewState.padHoles) == SIMD3(r.background.x, r.background.y, r.background.z))
    #expect(r.color(for: PcbLayer(0x01020001)) == PCBPalette.altiumSoft.color(for: PcbLayer(0x01020001))) // others as Altium Soft
    #expect(r.selection == PCBPalette.altiumSoft.selection && r.highlight == PCBPalette.altiumSoft.highlight)
    #expect(PCBPalette.substrate == PCBMaterialColor.core.rgba && PCBPalette.maskTint.w == PCBMaterialColor.maskAlpha)
    for p in [PCBPalette.altium, .altiumSoft] { #expect(p.alpha(for: PcbLayer(0x01000001)) == nil && p.color(for: PcbLayer(0x01000001), opacity: 0.4).w == 0.4) }
}
