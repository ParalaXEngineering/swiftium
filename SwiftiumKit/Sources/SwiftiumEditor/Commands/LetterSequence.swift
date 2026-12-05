import CoreGraphics
import Foundation

/// Altium's canvas letter keys: a section's letter opens that menu's popup, the item's letter runs it, Esc closes. A key run
/// at once (Q, Space, Delete) needs no menu. While the popup is open every key is consumed; an unknown letter keeps it open,
/// as a Windows menu does.
public struct LetterSequence: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable { case opened(String), ran(String), closed, ignored }
    /// The open popup's menu title; with a submenu open, `parent` is its menu, still shown beside it (a cascade, I6).
    public private(set) var menu: String?
    public private(set) var parent: String?
    /// Mac: where the pointer was, in canvas points; nil centres the popup.
    public private(set) var anchor: CGPoint?

    public init() {}
    public var isOpen: Bool { menu != nil }
    public mutating func open(_ menu: String, at anchor: CGPoint? = nil) { self.menu = menu; parent = nil; self.anchor = anchor }
    /// A submenu beside its menu, which stays (another of its submenus replaces the open one).
    public mutating func openSubmenu(_ sub: String) { parent = parent ?? menu; menu = sub }
    public mutating func close() { menu = nil; parent = nil; anchor = nil }

    /// `key` is a canvas key (`BoardCanvasView.canvasKey`: an uppercase letter, "⇧S", " ", "+", "-", "\u{7F}" Delete, "\t" Tab)
    /// or "\u{1B}" (Esc), or "⌃M" (Measure); `commands` are those the active tab shows; `point` anchors a menu the key opens (a
    /// submenu keeps its menu's). Returns the outcome and the command to run.
    public mutating func press<C: CommandInfoProviding>(_ key: String, _ commands: [C], at point: CGPoint? = nil, enabled: (C) -> Bool) -> (Outcome, C?) {
        if key == "⌃M" {
            close()
            guard let command = commands.first(where: { $0.info.id == "measure" }), enabled(command) else { return (.ignored, nil) }
            return (.ran(command.info.id), command)
        }
        if key == "\u{1B}" { guard isOpen else { return (.ignored, nil) }; close(); return (.closed, nil) }
        if let menu {
            if let hit = commands.first(where: { $0.info.popup == menu && $0.info.accelerator.map(String.init) == key && enabled($0) }) { close(); return (.ran(hit.info.id), hit) }
            // A submenu's letter opens its popup beside the menu (P D: Drawing Tools); its keys then pick in the submenu, or
            // open a sibling submenu in its place (P D H: Harness).
            guard let sub = commands.first(where: { $0.info.section.menu == parent ?? menu && $0.info.submenuLetter.map(String.init) == key })?.info.submenu else { return (.ignored, nil) }
            openSubmenu(sub); return (.opened(sub), nil)
        }
        if let hit = commands.first(where: { $0.info.sequence == key }) { return enabled(hit) ? (.ran(hit.info.id), hit) : (.ignored, nil) }
        guard let section = commands.first(where: { $0.info.section.letter.map(String.init) == key })?.info.section else { return (.ignored, nil) }
        open(section.menu, at: point); return (.opened(section.menu), nil)
    }
}
