import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The board names the query finders and completions offer: nets with their class and track count, net classes,
/// pairs and pair classes, component designators, component classes, footprints and layer names.
public struct RuleQueryNames: Sendable, Equatable {
    public struct Item: Sendable, Hashable {
        public var name: String, detail = "", group = ""
        public init(name: String, detail: String = "", group: String = "") { self.name = name; self.detail = detail; self.group = group }
    }
    public var nets: [Item] = [], classes: [Item] = [], pairs: [Item] = [], components: [Item] = [], layers: [Item] = []
    public var pairClasses: [Item] = [], componentClasses: [Item] = [], footprints: [Item] = []

    /// What a keyword's name argument names, for the keywords whose argument the board lists; nil for any other.
    public enum Domain: Sendable { case nets, netClasses, pairs, pairClasses, components, componentClasses, footprints, layers }
    public nonisolated static func domain(_ keyword: String) -> Domain? {
        switch PcbQuery.keyword(named: keyword)?.name ?? keyword {
        case "InNet": .nets
        case "InNetClass": .netClasses
        case "InDifferentialPair": .pairs
        case "InDifferentialPairClass": .pairClasses
        case "InComponent": .components
        case "InComponentClass": .componentClasses
        case "HasFootprint": .footprints
        case "OnLayer", "ExistsOnLayer": .layers
        default: nil
        }
    }

    public init() {}
    public init(_ board: Board) {
        let saved = board.classes, tracks = board.tracks.columns.header.net
        var counts: [UInt32: Int] = [:]
        for s in 0..<board.tracks.slotCount where board.tracks.isLive(s) { counts[tracks[s], default: 0] += 1 }
        let userClasses = saved.netClasses.filter { !$0.builtIn }
        nets = board.nets.ids.compactMap { id -> Item? in
            guard let name = board.nets[id]?.name, !name.isEmpty else { return nil }
            let owner = userClasses.first { $0.members.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }?.name
            let n = counts[id.slot] ?? 0
            return Item(name: name, detail: [owner, "\(n) track\(n == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · "), group: owner ?? "Other nets")
        }.sorted { ($0.group == "Other nets" ? 1 : 0, $0.group, $0.name) < ($1.group == "Other nets" ? 1 : 0, $1.group, $1.name) }
        classes = saved.netClasses.map { Item(name: $0.name, detail: "\($0.members.count) nets", group: $0.builtIn ? "Built-in" : "Net classes") }
        pairs = saved.differentialPairs.map { Item(name: $0.name, detail: "\($0.positiveNet) · \($0.negativeNet)", group: "Differential pairs") }
        let c = board.components.columns
        components = board.components.ids.map { Item(name: c.designator[Int($0.slot)], detail: c.pattern[Int($0.slot)], group: "Components") }
            .filter { !$0.name.isEmpty }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        layers = board.layers.ids.compactMap { board.layers[$0] }.filter { !$0.name.isEmpty }.map { Item(name: $0.name, group: "Layers") }
        pairClasses = saved.differentialPairClasses.map { Item(name: $0.name, detail: "\($0.members.count) pairs", group: "Pair classes") }
        componentClasses = saved.componentClasses.map { Item(name: $0.name, detail: "\($0.members.count) components", group: "Component classes") }
        footprints = Set(components.map(\.detail)).filter { !$0.isEmpty }.sorted().map { Item(name: $0, group: "Footprints") }
    }

    /// The names a keyword's argument takes (`HasFootprint` footprints, `InComponentClass` component classes); empty when the
    /// board does not list them.
    public func items(for keyword: String) -> [Item] {
        switch Self.domain(keyword) {
        case .nets: nets
        case .netClasses: classes
        case .pairs: pairs
        case .pairClasses: pairClasses
        case .components: components
        case .componentClasses: componentClasses
        case .footprints: footprints
        case .layers: layers
        case nil: []
        }
    }
}
