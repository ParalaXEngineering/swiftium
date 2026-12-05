import Observation
import SwiftiumEditor
import SwiftiumEditorPCB

/// The editor shell's own view state, shared with the commands (their cluster jumps drive it). Observable per property, so a
/// view redraws only for the values it reads.
@MainActor @Observable public final class ShellState {
    /// The Layer Stack tab's view (Layers, Impedances or Drills).
    public var stackPage = StackupPage.layers
    /// The Constraint Manager's view and selected cell or rule.
    public var constraints = ConstraintsState()
    /// The canvas keys and letter popup (Altium accelerators).
    public let keys = KeyRouter()
    /// The navigator's expansion, Show All and search state (`BoardViewModel.navigatorRows` derives the rows from it).
    public var navigator = NavigatorState()
    public init() {}
}

/// The sidebar's view state, per window: which groups are folded or opened, which capped lists show all their rows, and the
/// search. Rows derive from it and the model (`BoardViewModel.navigatorRows(_:)`); a row's `disclosure` names the set it toggles.
public struct NavigatorState: Hashable, Sendable {
    /// The Projects section's own fold (its header), a key in `collapsed` like a group's (`-sidebarCollapsed`, `reveal`).
    public static let projectsSection = "section.projects"
    /// Keys of groups folded away; for groups closed by default (`Disclosure.collapsedByDefault`) the keys of the opened ones,
    /// so `-sidebarCollapsed` can open them too.
    public var collapsed: Set<String> = []
    /// Capped lists (20 rows) showing every row.
    public var showingAll: Set<String> = []
    /// Open saved net classes and pairs (closed by default).
    public var expandedMemberships: Set<String> = []
    /// Channel sheet rows whose copies are dropped down (closed by default).
    public var openChannels: Set<String> = []
    public var query = ""
    public init() {}

    public func isOpen(_ disclosure: NavigatorRow.Disclosure) -> Bool {
        switch disclosure {
        case .expanded(let key): !collapsed.contains(key)
        case .collapsedByDefault(let key): collapsed.contains(key)
        case .channels(let key): openChannels.contains(key)
        case .membership(let key): expandedMemberships.contains(key)
        }
    }

    public mutating func toggle(_ disclosure: NavigatorRow.Disclosure) {
        func flip(_ set: inout Set<String>, _ key: String) { if set.remove(key) == nil { set.insert(key) } }
        switch disclosure {
        case .expanded(let key), .collapsedByDefault(let key): flip(&collapsed, key)
        case .channels(let key): flip(&openChannels, key)
        case .membership(let key): flip(&expandedMemberships, key)
        }
    }
}
