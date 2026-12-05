import Foundation
import SwiftiumSession

/// One command's data, as the menu bar, the toolbar and the canvas letter popup show it; the app adds what it does
/// (`EditorCommand`). Table commands come from `CommandCatalog`.
public struct CommandInfo: Sendable, Equatable, Identifiable {
    /// Where the menu bar shows it; `menu` titles the letter popup. `system`: the system's own Edit item (Delete) reaches the
    /// canvas through the responder chain, so text fields keep it; the table keeps the canvas key. `touch`: only the iPad
    /// capsule shows it (touch has no Shift, Esc or toolbar Place).
    public enum Section: Sendable { case open, file, history, system, edit, align, report, view, grid, place, design, tools, touch
        public var menu: String {
            switch self { case .open, .file: "File"; case .history, .system, .edit: "Edit"; case .align: "Align"; case .report: "Reports"; case .view: "View"; case .grid: "Snap Grid"; case .place: "Place"; case .design: "Design"; case .tools: "Tools"; case .touch: "Touch" }
        }
        /// Altium's canvas letter that opens this menu's popup.
        public var letter: Character? { switch self { case .align: "A"; case .report: "R"; case .view: "V"; case .grid: "G"; case .place: "P"; case .design: "D"; case .tools: "T"; default: nil } }
    }
    public let id: String
    public let title: String
    public let icon: String?
    public let section: Section
    public let shortcut: KeyShortcut?
    /// Altium canvas keys, no modifier: the section's letter then the item letter ("PP"), with a submenu's letter between
    /// ("PDL"), or one key run at once ("Q", " " Space, "\u{7F}" Delete, "+", "⇧S" Shift-S, "\t" Tab).
    public let sequence: String?
    /// The menu's submenu that lists it (Altium's Place > Drawing Tools, Directives, Harness); its letter is the sequence's second.
    public let submenu: String?

    public init(id: String, title: String, icon: String? = nil, section: Section, shortcut: KeyShortcut? = nil, sequence: String? = nil, submenu: String? = nil) {
        self.id = id; self.title = title; self.icon = icon; self.section = section; self.shortcut = shortcut; self.sequence = sequence; self.submenu = submenu
    }

    /// The popup's accelerator letter: the sequence's last key under its menu (and submenu) letters.
    public var accelerator: Character? { sequence.flatMap { $0.count == (submenu == nil ? 2 : 3) && $0.first == section.letter ? $0.last : nil } }
    /// The popup (menu or submenu) that lists it.
    public var popup: String { submenu ?? section.menu }
    /// Its submenu's letter in the menu's popup.
    public var submenuLetter: Character? { submenu == nil ? nil : sequence.flatMap { $0.count == 3 ? Array($0)[1] : nil } }

    /// The tool's Place icon (the first of its items), the glyph beside the crosshair while it places (I6).
    public static func icon(for tool: PlacementTool) -> String? {
        if tool == .select { return "sw.select" }
        return CommandCatalog.place.first { $0.info.id == "place." + tool.rawValue || $0.info.id.hasPrefix("place." + tool.rawValue + ".") }?.info.icon
    }
}

/// A menu key equivalent, without a UI framework: `key` ("\r" for Return) with `modifiers` (Command by default).
public struct KeyShortcut: Sendable, Equatable {
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1), shift = Modifiers(rawValue: 2), option = Modifiers(rawValue: 4), control = Modifiers(rawValue: 8)
    }
    public let key: Character
    public let modifiers: Modifiers
    public init(_ key: Character, modifiers: Modifiers = .command) { self.key = key; self.modifiers = modifiers }
}

/// What `LetterSequence` and `KeyRouter` read of a command: a `CommandInfo` itself or the app's command around one.
public protocol CommandInfoProviding { var info: CommandInfo { get } }
extension CommandInfo: CommandInfoProviding { public var info: CommandInfo { self } }
