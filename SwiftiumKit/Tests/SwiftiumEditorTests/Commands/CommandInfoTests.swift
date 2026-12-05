import SwiftiumEditor
import SwiftiumSession
import Testing

/// The glyph beside the crosshair: Select's own, else the tool's first Place item (any of its `.sch`/`.pcb`/`.sheet` variants).
@Test func placeIconsFollowTheFirstPlaceItemOfTheTool() {
    #expect(CommandInfo.icon(for: .select) == "sw.select")
    #expect(CommandInfo.icon(for: .pad) == "sw.eda-pad")
    // Text has only suffixed items: the first (Text String, schematic) wins; Arc's plain item wins over Drawing Tools'.
    #expect(CommandInfo.icon(for: .text) == "sw.text" && CommandInfo.icon(for: .arc) == "sw.arc-center")
    // Every tool has a Place item today, so none falls back to nil; Arc does not borrow "Arc Edge".
    #expect(PlacementTool.allCases.allSatisfy { CommandInfo.icon(for: $0) != nil })
    #expect(CommandInfo.icon(for: .arcEdge) == "sw.arc-edge")
}

@Test func acceleratorsReadTheSequenceUnderTheMenuLetters() {
    let pad = CommandInfo(id: "pad", title: "Pad", section: .place, sequence: "PP")
    let line = CommandInfo(id: "line", title: "Line", section: .place, sequence: "PDL", submenu: "Drawing Tools")
    let units = CommandInfo(id: "units", title: "Units", section: .view, sequence: "Q")
    #expect(pad.accelerator == "P" && pad.popup == "Place" && pad.submenuLetter == nil)
    #expect(line.accelerator == "L" && line.popup == "Drawing Tools" && line.submenuLetter == "D")
    #expect(units.accelerator == nil && units.popup == "View")
    #expect(KeyShortcut("s").modifiers == .command && KeyShortcut("m", modifiers: .control).modifiers == .control)
}
