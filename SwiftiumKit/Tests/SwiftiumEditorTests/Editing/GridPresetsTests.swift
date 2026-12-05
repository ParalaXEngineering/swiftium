import Foundation
import Testing
import SwiftiumSession
import SwiftiumEditor

// Moved from the hosted `CommandTests`.

/// Editor-ux F5: the grid presets of each unit are added, edited and removed, and kept in the app's preferences; the metric
/// defaults are exact (the mil steps' equivalents land on whole 1/10000 mil).
@MainActor @Test func gridPresetsAreEditedAndKeptInPreferences() throws {
    let name = UserDefaults.testSuite("GridPresetsTests.")
    let store = try #require(UserDefaults(suiteName: name))
    defer { UserDefaults.removeSuite(name) }
    let presets = GridPresets(store: store)
    #expect(presets[.mil] == [1, 5, 10, 20, 25, 50, 100])
    #expect(presets[.mm] == [0.0254, 0.127, 0.254, 0.508, 1.27, 2.54, 0.05, 0.1, 0.25, 0.5, 1])
    #expect(presets[.mm].prefix(6).map { GridPresets.ticks($0, .mm) } == [10_000, 50_000, 100_000, 200_000, 500_000, 1_000_000])
    #expect(GridPresets.ticks(1.27, .mm) == GridPresets.ticks(50, .mil) && GridPresets.ticks(0.05, .mm) == 19_685.039)
    #expect(PropertyFormat.length(measured: GridPresets.ticks(0.05, .mm), .mm, locale: Locale(identifier: "en_US")) == "0.05 mm")
    // Add, edit, remove; a listed, non-positive or over-limit (10 inch) step is refused.
    #expect(presets.set(2.5, .mil) && !presets.set(2.5, .mil) && !presets.set(0, .mil) && !presets.set(20_000, .mil))
    #expect(presets.set(15, .mil, at: 2) && !presets.set(5, .mil, at: 2) && !presets.set(7, .mil, at: 99))
    presets.remove(at: 0, .mil); presets.remove(at: 99, .mil)
    #expect(presets[.mil] == [5, 15, 20, 25, 50, 100, 2.5])
    // Kept: a new reader of the same preferences has them; the other unit is untouched.
    let reread = GridPresets(store: store)
    #expect(reread[.mil] == [5, 15, 20, 25, 50, 100, 2.5] && reread[.mm] == GridPresets.standard[.mm])
    // A typed step: in the tab's unit or the unit it names.
    #expect(GridPresets.ticks("12.5", .mil) == 125_000 && GridPresets.ticks("0.25mm", .mil) == GridPresets.ticks(0.25, .mm) && GridPresets.ticks(" 2 mil", .mm) == 20_000)
    #expect(GridPresets.ticks("-1", .mm) == nil && GridPresets.ticks("x", .mm) == nil && GridPresets.ticks("300mm", .mil) == nil)
    // A typed preset (the rows and the Add field), with or without its unit.
    #expect(presets.set("7.5 mil", .mil, at: 0) && presets.set("3", .mil) && !presets.set("3", .mil) && !presets.set("1 mm", .mil) && !presets.set("x", .mil))
    #expect(presets[.mil] == [7.5, 15, 20, 25, 50, 100, 2.5, 3])
}
