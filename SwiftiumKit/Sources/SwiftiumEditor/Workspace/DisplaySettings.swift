import Foundation
import SwiftiumDerived

/// Settings > Display, kept in the app's preferences (never in design files): the PCB palette and the schematic theme.
public enum DisplaySettings {
    public static let paletteKey = "pcbPalette", themeKey = "schematicTheme", netNamesKey = "pcbNetNames"
    public static var netNames: Bool { EditorSettings.store.object(forKey: netNamesKey) as? Bool ?? true }
    public static var palette: PCBPalette { EditorSettings.store.string(forKey: paletteKey).flatMap(PCBPalette.init) ?? .altium }
    public static var theme: SchematicTheme { EditorSettings.store.string(forKey: themeKey).flatMap(SchematicTheme.init) ?? .altium }

    /// The system accent colour, which the app installs at launch (Altium's green until then); called per use, so a changed
    /// system accent applies.
    @MainActor public static var accent: @MainActor () -> SceneColor = { SelectionOverlay.green }

    /// The schematic selection colour: Altium's green, or the system accent colour in the Swiftium theme.
    @MainActor public static func selection(_ theme: SchematicTheme) -> SceneColor {
        theme == .swiftium ? accent() : SelectionOverlay.green
    }
}
