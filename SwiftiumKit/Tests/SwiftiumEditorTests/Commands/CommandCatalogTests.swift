import SwiftiumEditor
import SwiftiumSession
import Testing

@Test func catalogIDsAreUniqueAndResolve() {
    let ids = CommandCatalog.all.map(\.id)
    #expect(Set(ids).count == ids.count, "\(Dictionary(grouping: ids) { $0 }.filter { $0.value.count > 1 }.keys.sorted())")
    #expect(CommandCatalog.all.allSatisfy { CommandCatalog[$0.id] == $0 } && CommandCatalog["missing"] == nil)
    // Generated entries keep their id rules.
    #expect(CommandCatalog.arrange(.verticalCenters) == CommandCatalog["arrange.verticalCenters"] && CommandCatalog["arrange.verticalCenters"]?.sequence == "AD")
    #expect(CommandCatalog.gridStep(.mil, value: 10, title: "10 mil").id == "grid.mil.10.0")
    #expect(CommandCatalog.recentOpen("a", title: "A", project: true).icon == "folder" && CommandCatalog.recentRemove("a", name: "A").title == "Remove A")
    #expect(CommandCatalog.place.contains { $0.tool == .text && $0.schematic == true && $0.info.id == "place.Text.sch" })
    #expect(CommandCatalog.place.contains { $0.tool == .arc && $0.sheet == true && $0.info.id == "place.Arc.sheet" && $0.info.submenu == "Drawing Tools" })
    #expect(CommandCatalog.place.first { $0.tool == .track }?.info.title == "Track" && CommandCatalog.place.first { $0.tool == .line }?.info.title == "Line")
}

/// A canvas letter sequence ("PP", "PDL") starts with its menu's letter, so the popup lists it.
@Test func letterSequencesStartWithTheirMenuLetter() {
    let lettered = CommandCatalog.all.filter { $0.sequence.map { (2...3).contains($0.count) && $0.allSatisfy(\.isLetter) } == true }
    #expect(lettered.count > 40)
    for command in lettered { #expect(command.sequence?.first == command.section.letter && command.accelerator != nil, "\(command.id)") }
    // Design's D (eco-sync) is no other menu's letter or key: D U and D I are the only D sequences.
    #expect(CommandCatalog.all.filter { $0.sequence?.first == "D" }.map(\.id) == ["eco.update", "eco.import"])
}
