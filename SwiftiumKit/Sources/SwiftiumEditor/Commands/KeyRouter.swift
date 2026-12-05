import CoreGraphics
import Foundation
import Observation

/// The window's canvas keys: the letter popup's state machine (`LetterSequence`) and the command a key names, which the shell
/// runs with its context. Observers see a change only when the popups change.
@MainActor @Observable public final class KeyRouter {
    public private(set) var letters = LetterSequence()
    public init() {}

    public var isOpen: Bool { letters.isOpen }
    public var menu: String? { letters.menu }
    public var parent: String? { letters.parent }
    public var anchor: CGPoint? { letters.anchor }
    /// The shown popups: the menu, then the submenu open beside it.
    public var popups: [String] { [letters.parent, letters.menu].compactMap { $0 } }

    public func open(_ menu: String, at anchor: CGPoint? = nil) { update { $0.open(menu, at: anchor) } }
    public func openSubmenu(_ sub: String) { update { $0.openSubmenu(sub) } }
    public func close() { update { $0.close() } }

    /// A canvas key (see `LetterSequence.press`) on the active tab's `commands`: whether it is consumed (every key while a popup
    /// is open) and the command to run.
    public func press<C: CommandInfoProviding>(_ key: String, _ commands: [C], at point: CGPoint? = nil, enabled: (C) -> Bool) -> (consumed: Bool, command: C?) {
        let wasOpen = letters.isOpen
        let (outcome, command) = update { $0.press(key, commands, at: point, enabled: enabled) }
        return (wasOpen || outcome != .ignored, command)
    }

    /// Writes `letters` only when it changes, so a key that changes nothing does not redraw the shell.
    private func update<T>(_ change: (inout LetterSequence) -> T) -> T {
        var next = letters
        let result = change(&next)
        if next != letters { letters = next }
        return result
    }
}
