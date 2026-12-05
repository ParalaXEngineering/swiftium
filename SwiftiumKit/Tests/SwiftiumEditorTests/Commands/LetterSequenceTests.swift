import CoreGraphics
import SwiftiumEditor
import Testing

// Moved from the hosted CommandTests; the popup placement checks (`DocumentCanvas`) stay hosted.

private func command(_ id: String, _ section: CommandInfo.Section, _ sequence: String?, submenu: String? = nil) -> CommandInfo {
    .init(id: id, title: id, section: section, sequence: sequence, submenu: submenu)
}

@Test func letterSequenceOpensMenuRunsItemAndCloses() {
    let commands = [command("pad", .place, "PP"), command("line", .place, "PL"), command("param", .place, nil), command("fit", .view, "VF"), command("units", .view, "Q"),
                    command("grid.1", .grid, nil)]
    var letters = LetterSequence()
    // P then P: the Place popup, then its Pad item.
    #expect(letters.press("P", commands) { _ in true }.0 == .opened("Place") && letters.menu == "Place")
    #expect(letters.press("P", commands) { _ in true }.0 == .ran("pad") && !letters.isOpen)
    // P then Esc closes; Esc with nothing open is not consumed.
    _ = letters.press("P", commands) { _ in true }
    #expect(letters.press("\u{1B}", commands) { _ in true }.0 == .closed && !letters.isOpen)
    #expect(letters.press("\u{1B}", commands) { _ in true }.0 == .ignored)
    // An unknown item letter keeps the popup open; an unknown first letter opens nothing.
    _ = letters.press("P", commands) { _ in true }
    #expect(letters.press("Z", commands) { _ in true }.0 == .ignored && letters.isOpen)
    #expect(letters.press("L", commands) { _ in true }.0 == .ran("line"))
    #expect(letters.press("Z", commands) { _ in true }.0 == .ignored && !letters.isOpen)
    // A single key runs at once; V F reaches the View menu; a disabled item does not run.
    #expect(letters.press("Q", commands) { _ in true }.0 == .ran("units"))
    _ = letters.press("V", commands) { _ in true }
    #expect(letters.press("F", commands) { _ in true }.0 == .ran("fit"))
    _ = letters.press("P", commands) { _ in true }
    #expect(letters.press("P", commands) { $0.id != "pad" }.0 == .ignored && letters.isOpen)
    // The toolbar Place button opens the popup without a letter; item letters still run.
    letters.close(); letters.open("Place")
    #expect(letters.press("L", commands) { _ in true }.0 == .ran("line"))
    #expect(commands[0].accelerator == "P" && commands[2].accelerator == nil && commands[4].accelerator == nil)
    // G opens the Snap Grid popup although its steps have no letters (they are clicked); its letters run nothing.
    #expect(letters.press("G", commands) { _ in true }.0 == .opened("Snap Grid"))
    #expect(letters.press("P", commands) { _ in true }.0 == .ignored && letters.menu == "Snap Grid")
    // No section of the tab: no popup.
    #expect(letters.press("\u{1B}", commands) { _ in true }.0 == .closed && letters.press("G", Array(commands.prefix(5))) { _ in true }.0 == .ignored)
}

/// I6: a submenu opens beside its menu, which stays shown; another of its submenus replaces it; Esc or a pick closes both.
@Test func letterSubmenusCascadeBesideTheirMenu() {
    let commands = [command("pad", .place, "PP"), command("line", .place, "PDL", submenu: "Drawing Tools"), command("wire", .place, "PHW", submenu: "Harness")]
    var letters = LetterSequence()
    // The menu stays where its letter was typed: the submenu's letter, typed elsewhere, does not move it.
    _ = letters.press("P", commands, at: CGPoint(x: 10, y: 20)) { _ in true }
    #expect(letters.press("D", commands, at: CGPoint(x: 300, y: 200)) { _ in true }.0 == .opened("Drawing Tools") && letters.parent == "Place")
    #expect(letters.press("H", commands, at: CGPoint(x: 400, y: 300)) { _ in true }.0 == .opened("Harness"))
    #expect(letters.menu == "Harness" && letters.parent == "Place" && letters.anchor == CGPoint(x: 10, y: 20))
    #expect(letters.press("W", commands) { _ in true }.0 == .ran("wire") && letters.parent == nil && !letters.isOpen)
    _ = letters.press("P", commands) { _ in true }; _ = letters.press("D", commands) { _ in true }
    #expect(letters.press("\u{1B}", commands) { _ in true }.0 == .closed && letters.parent == nil)
}
