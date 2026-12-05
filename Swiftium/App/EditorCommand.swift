import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A plain key: `@Entry` warns that a stored closure is never equal, which this handler accepts (the shell sets it once).
private struct CanvasKeyHandler: EnvironmentKey { static let defaultValue: (@MainActor (String, CGPoint?) -> Bool)? = nil }

extension EnvironmentValues {
    /// The shell's handler of canvas keys (letter popup, single-key commands and Ctrl-M); true when consumed.
    var canvasKey: (@MainActor (String, CGPoint?) -> Bool)? {
        get { self[CanvasKeyHandler.self] } set { self[CanvasKeyHandler.self] = newValue }
    }
    /// The open letter popups, drawn over the shown canvas: the menu, then the submenu open beside it.
    @Entry var letterPopups: [LetterPopup] = []
    /// The window's command context, for the iPad capsule drawn by the canvas.
    @Entry var editorContext: CommandContext?
    /// The width at the canvas's right edge the layer rail covers: the capsule, popups and bars stay clear of it (0 without a rail).
    @Entry var canvasTrailingInset: CGFloat = 0
}

/// Keeps an overlay (a capsule, a bar) clear of the layer rail covering the canvas's right edge.
private struct ClearOfRail: ViewModifier {
    @Environment(\.canvasTrailingInset) private var inset
    func body(content: Content) -> some View { content.padding(.trailing, inset) }
}
extension View {
    func clearOfRail() -> some View { modifier(ClearOfRail()) }
}

/// The letter popup as the canvas draws it: the menu's items with their accelerator letters.
struct LetterPopup {
    struct Item: Identifiable {
        let id: String
        let letter: Character?
        let title: String
        let icon: String?
        /// A checkmark item that is on (current tool, grid step, shown grid).
        let isOn: Bool
        let enabled: Bool
        /// Opens a submenu's popup (a trailing chevron); `opened`: that popup is shown beside this one (the row stays highlighted).
        var submenu = false
        var opened = false
        let run: @MainActor () -> Void
    }
    let title: String
    let items: [Item]
    /// Canvas points under the Mac pointer; nil centres it (iPad, toolbar).
    let anchor: CGPoint?
}

extension FocusedValues {
    /// The focused editor window's command context; nil when no editor window is key (Settings, no window).
    @Entry var commandContext: CommandContext?
}

/// The app part of `EditorCommand`: menu key equivalents and the platform calls its commands make.
extension EditorCommand {
    var shortcut: KeyboardShortcut? { info.shortcut.map(KeyboardShortcut.init) }

    /// At launch: the focused text field's undo manager, the Mac's key window close and Finder reveal.
    @MainActor static func installPlatform() {
        textUndo = {
            #if os(macOS)
            guard let responder = NSApp.keyWindow?.firstResponder, responder is NSText else { return nil }
            #else
            guard let responder = UIResponder.first, responder is UITextInput else { return nil }
            #endif
            return responder.undoManager
        }
        #if os(macOS)
        closeKeyWindow = { NSApp.keyWindow?.performClose(nil) }
        revealInFinder = { NSWorkspace.shared.activateFileViewerSelecting($0) }
        #endif
    }
}

extension KeyboardShortcut {
    /// The catalog's neutral shortcut as a menu key equivalent.
    init(_ shortcut: KeyShortcut) {
        var modifiers: EventModifiers = []
        if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
        if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
        if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
        self.init(KeyEquivalent(shortcut.key), modifiers: modifiers)
    }
}

#if os(iOS)
extension UIResponder {
    /// The first responder, found by sending it an action (UIKit has no public accessor).
    static var first: UIResponder? { found = nil; UIApplication.shared.sendAction(#selector(probeFirst(_:)), to: nil, from: nil, for: nil); return found }
    private static weak var found: UIResponder?
    @objc private func probeFirst(_ sender: Any?) { Self.found = self }
}
#endif
