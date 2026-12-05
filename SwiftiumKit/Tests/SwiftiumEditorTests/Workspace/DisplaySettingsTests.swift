import Foundation
import SwiftiumDerived
import SwiftiumEditor
import Testing

/// Settings > Display lives in the app's preferences: unset or unknown values read as the Altium palette and theme.
/// The hosted app installs the system accent colour at launch; here the test installs its own.
@MainActor @Test func displaySettingsReadTheAppPreferences() {
    let accent = DisplaySettings.accent
    defer { DisplaySettings.accent = accent }
    DisplaySettings.accent = { SceneColor(red: 0, green: 0.4, blue: 1) }
    EditorSettings.$testStore.withValue(TestSettings()) {
        let defaults = EditorSettings.store
        defaults.removeObject(forKey: DisplaySettings.paletteKey); defaults.set("unknown", forKey: DisplaySettings.themeKey)
        #expect(DisplaySettings.palette == .altium && DisplaySettings.theme == .altium)
        #expect(DisplaySettings.selection(.altium) == SelectionOverlay.green)
        defaults.set(PCBPalette.altiumSoft.rawValue, forKey: DisplaySettings.paletteKey); defaults.set(SchematicTheme.swiftium.rawValue, forKey: DisplaySettings.themeKey)
        #expect(DisplaySettings.palette == .altiumSoft && DisplaySettings.theme == .swiftium)
        #expect(DisplaySettings.selection(.swiftium) != SelectionOverlay.green)
    }
}
