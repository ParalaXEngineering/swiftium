import CoreGraphics
import SwiftiumEditor
import Testing

/// The shell's canvas key rule: every key is consumed while a popup is open, an unknown key passes when none is.
@MainActor @Test func keyRouterConsumesEveryKeyWhileAPopupIsOpen() {
    let commands = [CommandInfo(id: "pad", title: "Pad", section: .place, sequence: "PP"), CommandInfo(id: "units", title: "Units", section: .view, sequence: "Q")]
    let keys = KeyRouter()
    func press(_ key: String, enabled: Bool = true) -> (Bool, String?) { let (consumed, command) = keys.press(key, commands) { _ in enabled }; return (consumed, command?.id) }
    #expect(press("Z") == (false, nil) && keys.popups.isEmpty)
    #expect(press("Q") == (true, "units"))
    // A disabled single key passes on.
    #expect(press("Q", enabled: false) == (false, nil))
    #expect(keys.press("P", commands, at: CGPoint(x: 5, y: 6)) { _ in true }.consumed)
    #expect(keys.popups == ["Place"] && keys.anchor == CGPoint(x: 5, y: 6))
    // Open: an unknown letter is consumed and keeps the popup; the item runs and closes it.
    #expect(press("Z") == (true, nil) && keys.isOpen)
    #expect(press("P") == (true, "pad") && keys.popups.isEmpty)
    // Esc with nothing open passes; the toolbar opens and closes the popup without a key.
    #expect(press("\u{1B}") == (false, nil))
    keys.open("Place"); keys.openSubmenu("Harness")
    #expect(keys.popups == ["Place", "Harness"] && keys.parent == "Place" && keys.menu == "Harness")
    keys.close()
    #expect(!keys.isOpen && keys.popups.isEmpty)
}
