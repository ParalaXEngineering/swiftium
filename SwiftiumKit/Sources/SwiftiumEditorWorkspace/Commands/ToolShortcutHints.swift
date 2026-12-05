import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumSession

/// The status bar's shortcut hint while a tool is active ("Space rotate · Tab properties · Esc cancel"): the one table of the keys
/// a tool handles. Each entry is a canvas key command of `EditorCommand` (its key comes from `CommandCatalog`, its availability and
/// enablement decide whether it works right now), so the hint cannot drift from the binding; a test presses every listed key.
/// Esc is the pointer's cascade (`CanvasPointer.escape`), not a command, so it is the one literal.
@MainActor public enum ToolShortcutHints {
    /// (command id, verb for the active tool; nil hides the entry), most used first.
    static let entries: [(id: String, verb: @Sendable (PlacementTool) -> String?)] = [
        ("rotate", { $0 == .track ? "swap legs" : "rotate" }),
        ("properties", { $0 == .select ? nil : "properties" }),
        // `.` and `,` are one entry: the pair of commands routeArcLarger and routeArcSmaller (`pairs`), available only in an arc corner mode.
        ("routeUndoVertex", { _ in "undo vertex" }),
        ("routeArcLarger", { _ in "arc radius" }),
        ("routeCorner", { $0 == .track ? "corner mode" : "turn back" }),
        ("flipX", { _ in "flip X" }), ("flipY", { _ in "flip Y" }),
        ("nextLayer", { $0 == .track ? "next layer" : nil }), ("previousLayer", { $0 == .track ? "previous layer" : nil }),
    ]

    /// An entry whose second command's key is listed with its own ("." then ",": ". ,").
    static let pairs = ["routeArcLarger": "routeArcSmaller"]

    /// A command's key as the Mac shows it (Space, Tab, Shift+Space); nil for a command without a canvas key.
    static func keyName(_ id: String) -> String? {
        guard var key = CommandCatalog[id]?.sequence else { return nil }
        let shift = key.hasPrefix("⇧"); if shift { key.removeFirst() }
        let name = key == " " ? "Space" : key == "\t" ? "Tab" : key == "\u{7F}" ? "Backspace" : key
        return shift ? "Shift+" + name : name
    }

    /// The hint of the active tab's tool, nil at rest (Select with nothing moving) or without an editing canvas.
    public static func hint(_ context: CommandContext) -> String? {
        guard let editor = context.editor, editor.tool != .select || editor.canTurnPlacement else { return nil }
        let pairs: [(String, String)] = entries.compactMap { entry in
            // A board's X and Y run `turnPlacement(flip:)`, which a board refuses unless a paste floats (DF-1500) or a selection moves in place (U5).
            guard !((editor as? BoardEditController).map { !$0.canFlipPlacement } == true && entry.id.hasPrefix("flip")), let verb = entry.verb(editor.tool), let key = keyName(entry.id),
                  let command = EditorCommand.all.first(where: { $0.id == entry.id }), command.isAvailable(context), command.isEnabled(context)
            else { return nil }
            return (pairs[entry.id].flatMap(keyName).map { key + " " + $0 } ?? key, verb)
        } + [("Esc", "cancel")]
        return pairs.map { "\($0) \($1)" }.joined(separator: " · ")
    }
}
