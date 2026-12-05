import Foundation
import SwiftiumModel

/// The Layers page's facts of a board version (PE5), from stored values only: tracks and routed differential pairs per copper
/// layer, and the stack's symmetry about its centre. Pure; run off the main actor. `swiftium stackup layers` prints them.
public enum PcbStackFacts {
    /// Tracks (Tracks6 primitives) per layer ID.
    public static func trackCounts(_ board: Board) -> [UInt32: Int] {
        var counts: [UInt32: Int] = [:]
        let tracks = board.tracks, layer = tracks.columns.header.layer
        for s in 0..<tracks.slotCount where tracks.isLive(s) { counts[layer[s].rawValue, default: 0] += 1 }
        return counts
    }

    /// The board's saved differential pairs (DifferentialPairs6) routed on each layer: a pair counts on a layer where both of
    /// its nets have a track. A pair naming a net the board lacks is `unresolved`; with any, or class decode issues, the
    /// counts are partial.
    public struct PairRouting: Equatable, Sendable {
        /// Pair names by layer ID, in saved order.
        public var routed: [UInt32: [String]]
        public var pairs: Int, unresolved: Int
        public var partial: Bool
        public init(routed: [UInt32: [String]] = [:], pairs: Int = 0, unresolved: Int = 0, partial: Bool = false) {
            self.routed = routed; self.pairs = pairs; self.unresolved = unresolved; self.partial = partial
        }
    }

    public static func pairRouting(_ board: Board) -> PairRouting {
        let classes = board.classes
        var result = PairRouting(pairs: classes.differentialPairs.count, partial: !classes.issues.isEmpty)
        guard !classes.differentialPairs.isEmpty else { return result }
        var slots: [String: UInt32] = [:]
        for id in board.nets.ids { if let name = board.nets[id]?.name { slots[name] = id.slot } }
        var layers: [UInt32: Set<UInt32>] = [:]
        let tracks = board.tracks, header = tracks.columns.header
        for s in 0..<tracks.slotCount where tracks.isLive(s) && header.net[s] != .max { layers[header.net[s], default: []].insert(header.layer[s].rawValue) }
        for pair in classes.differentialPairs {
            guard let p = slots[pair.positiveNet], let n = slots[pair.negativeNet] else { result.unresolved += 1; continue }
            for layer in layers[p, default: []].intersection(layers[n, default: []]) { result.routed[layer, default: []].append(pair.name) }
        }
        result.partial = result.partial || result.unresolved > 0
        return result
    }

    /// The rows directly above and below when they are not copper (a copper layer's dielectrics, solder mask included).
    public static func dielectrics(around layer: PcbLayerStack.Layer, in stack: PcbLayerStack) -> (above: PcbLayerStack.Layer?, below: PcbLayerStack.Layer?) {
        guard let i = stack.layers.firstIndex(where: { $0.id == layer.id }) else { return (nil, nil) }
        let rows = stack.layers
        return (i > 0 && !rows[i - 1].kind.isCopper ? rows[i - 1] : nil, i + 1 < rows.count && !rows[i + 1].kind.isCopper ? rows[i + 1] : nil)
    }

    /// The nearest copper rows above and below a row (a dielectric's two copper neighbours); nil where the stack has none on that side.
    public static func copperNeighbours(of layer: PcbLayerStack.Layer, in stack: PcbLayerStack) -> (above: PcbLayerStack.Layer?, below: PcbLayerStack.Layer?) {
        nearest(layer, in: stack) { $0.kind.isCopper }
    }

    /// The nearest plane rows above and below a row (a signal layer's reference planes); nil where the stack has none on that side.
    public static func referencePlanes(of layer: PcbLayerStack.Layer, in stack: PcbLayerStack) -> (above: PcbLayerStack.Layer?, below: PcbLayerStack.Layer?) {
        nearest(layer, in: stack) { $0.kind == .plane }
    }

    private static func nearest(_ layer: PcbLayerStack.Layer, in stack: PcbLayerStack, _ match: (PcbLayerStack.Layer) -> Bool)
        -> (above: PcbLayerStack.Layer?, below: PcbLayerStack.Layer?) {
        guard let i = stack.layers.firstIndex(where: { $0.id == layer.id }) else { return (nil, nil) }
        return (stack.layers[..<i].last(where: match), stack.layers[(i + 1)...].first(where: match))
    }

    /// An impedance profile's name: its display name, else its name, else "Unnamed profile".
    public static func profileName(_ p: PcbLayerStack.ImpedanceProfile) -> String {
        [p.displayName, p.name].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "Unnamed profile"
    }

    /// Names of the impedance profiles with a saved row (trace solution, enabled or not) on this copper layer, in stack order.
    public static func profiles(using layer: PcbLayerStack.Layer, in stack: PcbLayerStack) -> [String] {
        guard let id = layer.layerID else { return [] }
        return stack.impedanceProfiles.filter { $0.solutions.contains { $0.layer?.rawValue == id } }.map(profileName)
    }

    /// The row mirrored about the stack centre when its type, thickness and material are the same (itself at the centre), else nil.
    public static func mirror(of layer: PcbLayerStack.Layer, in stack: PcbLayerStack) -> PcbLayerStack.Layer? {
        guard let i = stack.layers.firstIndex(where: { $0.id == layer.id }) else { return nil }
        let other = stack.layers[stack.layers.count - 1 - i]
        return PcbLayerStack.difference(layer, other) == nil ? other : nil
    }

    /// The outermost mirrored pair of rows that differs and what differs ("type", "thickness", "material"); nil for a symmetric
    /// stack (`PcbLayerStack.asymmetry`, which the writers' Symmetry check uses).
    public static func asymmetry(_ stack: PcbLayerStack) -> (upper: PcbLayerStack.Layer, lower: PcbLayerStack.Layer, difference: String)? {
        stack.asymmetry()
    }
}

extension PcbLayerStack {
    /// The notice for an Add Layer that put a copper layer between an impedance line and one of its references (the writer keeps
    /// the line's references and width and drops its saved solve, DF-205); nil when no line is crossed. Same test as the writer:
    /// the new layer goes directly above the copper layer `c` (the anchor, or the next copper below it), so a line is crossed
    /// when its layer and a reference lie on either side of the copper row before `c`.
    public func addLayerNotice(anchor: Layer, below: Bool, newLayer: String) -> String? {
        let copper = layers.filter(\.kind.isCopper)
        guard let position = copper.firstIndex(where: { $0.id == anchor.id }) else { return nil }
        let pc = (below ? position + 1 : position) - 1
        func index(_ layer: PcbLayer?) -> Int? { layer.flatMap { id in copper.firstIndex { $0.layerID == id.rawValue } } }
        var lines: [String] = []
        for profile in impedanceProfiles {
            for solution in profile.solutions {
                guard let layer = index(solution.layer), [solution.topReference, solution.bottomReference].contains(where: {
                    guard let r = index($0) else { return false }
                    return min(r, layer) <= pc && max(r, layer) > pc
                }) else { continue }
                lines.append("\(PcbStackFacts.profileName(profile)) on \(copper[layer].name): width kept, reference skips the new layer \(newLayer); the line is unsolved.")
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
