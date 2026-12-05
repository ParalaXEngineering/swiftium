import Foundation
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// The status bar's tool hint (`ToolShortcutHints`) for the active tab, and that every key it lists reaches an enabled command
/// through the canvas key path (`LetterSequence`, as `EditorShell.canvasKey`). Esc is the pointer's cascade, not a command.
@MainActor func toolHint(_ context: CommandContext, sourceLocation: SourceLocation = #_sourceLocation) -> String? {
    guard let hint = ToolShortcutHints.hint(context) else { return nil }
    let canvas = ["Space": " ", "Shift+Space": "⇧ ", "Tab": "\t", "Backspace": "\u{7F}"]
    for part in hint.components(separatedBy: " · ") {
        let name = String(part.prefix { $0 != " " })
        guard name != "Esc" else { continue }
        // ". , arc radius": a pair of keys, both pressed.
        for key in part.hasPrefix(". , ") ? [".", ","] : [name] {
            var letters = LetterSequence()
            let (outcome, command) = letters.press(canvas[key] ?? key, EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }
            #expect(command != nil && outcome != .ignored, "\(key) in \"\(hint)\" reaches no command", sourceLocation: sourceLocation)
        }
    }
    return hint
}
