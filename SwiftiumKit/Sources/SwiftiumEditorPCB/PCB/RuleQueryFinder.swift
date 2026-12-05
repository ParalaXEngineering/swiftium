import Foundation

/// The finders of a query pane's toolbar (⌘1…7), and the Function menu.
public enum RuleQueryFinder: Int, CaseIterable, Identifiable {
    case net = 1, netClass, pair, component, layer, object, function
    public var id: Int { rawValue }
    public var title: String { ["Net", "Class", "Pair", "Component", "Layer", "Object", "Function"][rawValue - 1] }
    public var icon: String { ["sw.net-label", "sw.net-class", "sw.diff-pair", "sw.footprint", "square.3.layers.3d", "sw.track", "function"][rawValue - 1] }
    /// The keyword a list finder inserts.
    public var keyword: String? { ["InNet", "InNetClass", "InDifferentialPair", "InComponent", "OnLayer", nil, nil][rawValue - 1] }
}
