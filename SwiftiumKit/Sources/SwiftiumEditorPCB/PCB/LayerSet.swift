import Foundation
import SwiftiumEditor
import SwiftiumDerived
import SwiftiumModel

/// Editor-ux F11, Altium's layer sets: the layers a set shows (the rail's others are hidden) and the layer it makes current.
/// Built-in, the board's own (Board6) or the user's (app preferences under `key`, shared by PCB and footprint tabs).
public struct LayerSet: Codable, Equatable, Sendable {
    public var name: String
    public var layers: [PcbLayer]
    public var current: PcbLayer?
    public static let key = "layerSets"
    public init(name: String, layers: [PcbLayer], current: PcbLayer?) { self.name = name; self.layers = layers; self.current = current }

    /// The built-in sets that have layers of `rail`, in its order: Altium's All, Signal (with Multi-Layer, as Altium's), Plane,
    /// Non-Signal and Mechanical, then Top Side and Bottom Side (that side's copper, overlay, paste and solder, and Multi-Layer).
    public static func builtIn(_ rail: [PcbLayer]) -> [LayerSet] {
        let multi: UInt32 = 0x0103_000F
        let top: Set<UInt32> = [0x0100_0001, 0x0103_0006, 0x0103_0008, 0x0103_000A, multi], bottom: Set<UInt32> = [0x0100_FFFF, 0x0103_0007, 0x0103_0009, 0x0103_000B, multi]
        let sets: [(String, (UInt32) -> Bool, UInt32?)] = [
            ("All", { _ in true }, nil), ("Signal", { $0 >> 16 == 0x0100 || $0 == multi }, nil), ("Plane", { $0 >> 16 == 0x0101 }, nil),
            ("Non-Signal", { $0 >> 16 == 0x0103 }, nil), ("Mechanical", { $0 >> 16 == 0x0102 }, nil),
            ("Top Side", top.contains, 0x0100_0001), ("Bottom Side", bottom.contains, 0x0100_FFFF),
        ]
        return sets.compactMap { name, member, current in
            let layers = rail.filter { member($0.rawValue) }
            return layers.isEmpty ? nil : LayerSet(name: name, layers: layers, current: current.map(PcbLayer.init))
        }
    }
    /// The board's own sets, without Altium's built-in ones it stores too (the built-in list has them).
    public static func file(_ sets: [PcbLayerStack.LayerSet]) -> [LayerSet] {
        sets.filter { !$0.locked }.map { LayerSet(name: $0.name, layers: $0.layers, current: $0.activeLayer) }
    }
    public static func decode(_ data: Data) -> [LayerSet] { (try? JSONDecoder().decode([LayerSet].self, from: data)) ?? [] }
    public static func encode(_ sets: [LayerSet]) -> Data { (try? JSONEncoder().encode(sets)) ?? Data() }
}

extension [LayerSet] {
    /// Adds `set`, or replaces the user's set of that name.
    public mutating func save(_ set: LayerSet) { if let i = firstIndex(where: { $0.name == set.name }) { self[i] = set } else { append(set) } }
    /// Renames a set unless another one has the new name.
    public mutating func rename(_ name: String, to new: String) {
        guard !contains(where: { $0.name == new }), let i = firstIndex(where: { $0.name == name }) else { return }
        self[i].name = new
    }
    public mutating func delete(_ name: String) { removeAll { $0.name == name } }
}

/// Saving, applying and matching sets against the canvas controls.
extension LayerSet {
    /// The rail's shown layers and current layer, as a set named `name`.
    @MainActor public static func saving(_ name: String, _ rail: [PcbLayer], _ controls: CanvasControls) -> LayerSet {
        LayerSet(name: name, layers: rail.filter { !controls.hiddenLayers.contains($0) }, current: controls.currentLayer)
    }
    /// Shows the set's layers of `rail` and hides the others; the current layer becomes the set's, else stays when shown, else
    /// the first shown.
    @MainActor public func apply(_ rail: [PcbLayer], _ controls: CanvasControls) {
        let shown = rail.filter(layers.contains)
        controls.hiddenLayers = Set(rail).subtracting(shown)
        if let current, shown.contains(current) { controls.currentLayer = current }
        else if !(controls.currentLayer.map(shown.contains) ?? false), let first = shown.first { controls.currentLayer = first }
    }
    /// The rail shows exactly this set's layers, and its current layer as current when the rail shows it.
    @MainActor public func isShown(_ rail: [PcbLayer], _ controls: CanvasControls) -> Bool {
        rail.allSatisfy { layers.contains($0) != controls.hiddenLayers.contains($0) }
            && current.map { !rail.contains($0) || !layers.contains($0) || controls.currentLayer == $0 } ?? true
    }
    /// The set the rail shows: `chosen` (last applied) while it matches, as several sets can, else the first that does.
    @MainActor public static func shown(_ sets: [LayerSet], chosen: LayerSet?, _ rail: [PcbLayer], _ controls: CanvasControls) -> LayerSet? {
        let matching = sets.filter { $0.isShown(rail, controls) }
        return matching.first { $0 == chosen } ?? matching.first
    }
}
