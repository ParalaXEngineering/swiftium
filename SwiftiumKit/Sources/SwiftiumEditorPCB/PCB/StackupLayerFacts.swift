import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// What the Layers page says of one stack row (PE5, the owner's StackupIso board), from the stored values only: its label,
/// type, neighbours, reference planes, the impedance profiles with a row on it, its mirror about the stack centre and the stack's
/// symmetry. Display only; nothing here is an Altium result.
public struct StackupLayerFacts {
    public typealias Layer = PcbLayerStack.Layer
    public struct Item: Equatable {
        public var name: String, value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    public let stack: PcbLayerStack
    private let copper: [Layer.ID]
    /// The number format of the shown lengths and weights (tests pass en_US).
    public let locale: Locale

    public init(stack: PcbLayerStack, locale: Locale = .current) {
        self.stack = stack; self.locale = locale
        copper = stack.layers.filter(\.kind.isCopper).map(\.id)
    }

    /// "L3 · In1" for a copper row (by copper position; a row named "L3" stays "L3"), else the row's name.
    public func label(_ layer: Layer) -> String {
        let name = layer.name.trimmingCharacters(in: .whitespaces)
        guard let i = copper.firstIndex(of: layer.id) else { return name.isEmpty ? layer.kind.rawValue : name }
        return name.isEmpty || name == "L\(i + 1)" ? "L\(i + 1)" : "L\(i + 1) · \(name)"
    }

    /// "Signal · inner layer", "Plane · outer layer", "Core dielectric", "Solder Mask".
    public func subtitle(_ layer: Layer) -> String {
        switch layer.kind {
        case .signal, .plane: "\(layer.kind.rawValue) · \(layer.id == copper.first || layer.id == copper.last ? "outer" : "inner") layer"
        case .core, .prepreg: "\(layer.kind.rawValue) dielectric"
        default: layer.kind.rawValue
        }
    }

    /// The rows directly above and below when they are not copper (a copper layer's dielectrics, solder mask included).
    public func dielectrics(around layer: Layer) -> (above: Layer?, below: Layer?) { PcbStackFacts.dielectrics(around: layer, in: stack) }

    /// The nearest copper rows above and below (a dielectric's two copper neighbours).
    public func copper(around layer: Layer) -> (above: Layer?, below: Layer?) { PcbStackFacts.copperNeighbours(of: layer, in: stack) }

    /// The nearest plane rows above and below (a signal layer's reference planes); nil where the stack has none on that side.
    public func referencePlanes(for layer: Layer) -> (above: Layer?, below: Layer?) { PcbStackFacts.referencePlanes(of: layer, in: stack) }

    /// Names of the impedance profiles with a saved row on this copper layer (`PcbStackFacts.profiles`).
    public func profiles(using layer: Layer) -> [String] { PcbStackFacts.profiles(using: layer, in: stack) }

    /// The row mirrored about the stack centre when its type, thickness and material are the same (`PcbStackFacts.mirror`).
    public func mirror(of layer: Layer) -> Layer? { PcbStackFacts.mirror(of: layer, in: stack) }

    /// The outermost mirrored pair that differs (`PcbStackFacts.asymmetry`): "L1 · Top and L6 · Bottom differ in thickness"; nil
    /// for a symmetric stack.
    public var asymmetry: String? { PcbStackFacts.asymmetry(stack).map { "\(label($0.upper)) and \(label($0.lower)) differ in \($0.difference)" } }

    /// "Symmetric stack · total 1.48 mm" or "Not symmetric: <first mismatch> · total 1.48 mm", in the editor unit.
    public func summary(_ unit: LengthUnit) -> String {
        guard !stack.layers.isEmpty else { return "No stack layers" }
        let total = "total " + PropertyFormat.length(stack.totalThicknessTicks, unit, locale: locale)
        return asymmetry.map { "Not symmetric: \($0) · \(total)" } ?? "Symmetric stack · \(total)"
    }

    /// The detail strip's facts for a row. `tracks`: tracks per copper layer ID, nil while they are being counted.
    public func items(_ layer: Layer, unit: LengthUnit, tracks: [UInt32: Int]?) -> [Item] {
        let none = ImpedanceFacts.none
        func length(_ l: Layer) -> String { l.thicknessTicks.map { PropertyFormat.length($0, unit, locale: locale) } ?? none }
        func dielectric(_ l: Layer?) -> String { l.map { [Self.material($0) ?? $0.kind.rawValue, length($0)].joined(separator: " · ") } ?? "None" }
        let mirror = mirror(of: layer).map { $0.id == layer.id ? "Stack centre" : label($0) } ?? "No mirror match"
        guard layer.kind.isCopper else {
            let (above, below) = copper(around: layer)
            return [Item(name: "Thickness", value: length(layer)), Item(name: "Material", value: Self.material(layer) ?? none),
                    Item(name: "Copper above", value: above.map(label) ?? "None"), Item(name: "Copper below", value: below.map(label) ?? "None"),
                    Item(name: "Symmetric of", value: mirror)]
        }
        let weight = stack.xmlLayer(layer)?.weight.map { " · " + Self.ounces($0, locale: locale) } ?? ""
        let (above, below) = dielectrics(around: layer)
        var items = [Item(name: "Copper", value: length(layer) + weight),
                     Item(name: "Dielectric above", value: dielectric(above)), Item(name: "Dielectric below", value: dielectric(below))]
        if layer.kind == .signal {
            let planes = referencePlanes(for: layer)
            let text = [planes.above.map { "above " + label($0) }, planes.below.map { "below " + label($0) }].compactMap { $0 }.joined(separator: ", ")
            items.append(Item(name: "Reference planes", value: text.isEmpty ? "None" : text.prefix(1).uppercased() + text.dropFirst()))
        }
        let profiles = profiles(using: layer)
        items.append(Item(name: "Impedance profiles", value: profiles.isEmpty ? "None" : profiles.joined(separator: ", ")))
        let count = layer.layerID.map { id in tracks.map { String($0[id] ?? 0) } ?? "…" } ?? none
        items.append(Item(name: "Routed tracks", value: count))
        items.append(Item(name: "Symmetric of", value: mirror))
        return items
    }

    /// The selection bar for a row: label, type and position, the detail facts, then the former layer bar's facts
    /// (`ObjectInfo.stackLayer`: Dk, derived weight, placement, orientation, Layer ID) less the ones the facts already give (type,
    /// thickness, material), and the row's own keys as its record.
    public func info(_ layer: Layer, unit: LengthUnit, tracks: [UInt32: Int]?) -> ObjectInfo {
        let base = ObjectInfo.stackLayer(layer, position: (index(layer) ?? 0) + 1)
        var info = ObjectInfo(kind: "Layer", title: label(layer), subtitle: subtitle(layer))
        info.notes = base.notes
        info.properties = items(layer, unit: unit, tracks: tracks).map { .init($0.name, $0.value) }
        let named = Set(info.properties.map(\.name) + ["Type", "Thickness"])
        info.properties += base.properties.filter { !named.contains($0.name) }
        info.parameters = base.parameters
        return info
    }

    // MARK: Add and Delete Layer (PE6 in the cluster)

    /// Why Add Layer Above (or `below`) cannot start on `layer`, from what is cheap to know (nil: the writer decides): a
    /// read-only stack (`readOnly`, the editor's reason), a row that is not copper or has no saved identity, the outer edge, a
    /// stack with 30 Mid-Layers and 16 planes already.
    public func addRefusal(_ layer: Layer, below: Bool, readOnly: String?) -> String? {
        if let readOnly { return readOnly }
        guard layer.kind.isCopper else { return "Select a copper layer." }
        if layer.guid == nil { return "This layer has no saved identity to edit." }
        if !below, layer.id == copper.first { return "Nothing can be added above the top layer." }
        if below, layer.id == copper.last { return "Nothing can be added below the bottom layer." }
        if !canAdd(plane: false), !canAdd(plane: true) { return "The stack already has 30 Mid-Layers and 16 Internal Planes." }
        return nil
    }
    /// Whether a layer of that kind has a free id (30 Mid-Layers, 16 Internal Planes).
    public func canAdd(plane: Bool) -> Bool {
        let inner = stack.layers.filter { $0.kind.isCopper && $0.id != copper.first && $0.id != copper.last }
        return plane ? inner.count { $0.kind == .plane } < 16 : inner.count { $0.kind == .signal } < 30
    }
    /// Why Delete Layer cannot start on `layer` (nil: the writer decides, scanning what uses it).
    public func deleteRefusal(_ layer: Layer, readOnly: String?) -> String? {
        if let readOnly { return readOnly }
        guard layer.kind.isCopper else { return "Select a copper layer." }
        if layer.guid == nil { return "This layer has no saved identity to edit." }
        if layer.id == copper.first || layer.id == copper.last { return "The top and bottom layers cannot be deleted." }
        return nil
    }
    /// Why Move Up (or down) cannot start on `layer` (nil: the writer decides): an inner copper layer swaps with the next inner
    /// copper layer; the top and bottom layers keep their places.
    public func moveRefusal(_ layer: Layer, up: Bool, readOnly: String?) -> String? {
        if let readOnly { return readOnly }
        guard let i = copper.firstIndex(of: layer.id) else { return "Select a copper layer." }
        if layer.guid == nil { return "This layer has no saved identity to edit." }
        let j = up ? i - 1 : i + 1
        guard copper.indices.contains(j) else { return up ? "The top layer cannot move up." : "The bottom layer cannot move down." }
        return min(i, j) == 0 || max(i, j) == copper.count - 1 ? "The top and bottom layers keep their places." : nil
    }
    /// The stack as Move Up (or down) leaves it, shown at once while the edit runs (B1799): `layer` and the next copper layer
    /// swap places, each row numbered by its new position; the dielectrics stay. Nil for the outer layers (`moveRefusal`).
    public func moved(_ layer: Layer, up: Bool) -> PcbLayerStack? {
        guard let i = copper.firstIndex(of: layer.id) else { return nil }
        let j = up ? i - 1 : i + 1
        guard min(i, j) > 0, max(i, j) < copper.count - 1, let x = stack.layers.firstIndex(where: { $0.id == layer.id }),
              let y = stack.layers.firstIndex(where: { $0.id == copper[j] }) else { return nil }
        var moved = stack
        moved.layers.swapAt(x, y); (moved.layers[x].row, moved.layers[y].row) = (stack.layers[x].row, stack.layers[y].row)
        return moved
    }
    /// A Move Up / Move Down still in flight (B1799) and the row order it led to when last shown.
    public struct Move: Sendable {
        public let id = UUID(); public var layer: Identity; public var up: Bool; public var order: [Identity] = []
        public init(layer: Identity, up: Bool) { self.layer = layer; self.up = up }
    }
    /// A version's `stack` with the moves in flight it does not have yet: the last move whose order is `stack`'s has landed, with
    /// every move before it; the others apply on it, their orders recomputed (a refused move drops out, the next ones follow).
    /// ponytail: an undo or another window's edit while moves are in flight can show a wrong order until the last one lands.
    public static func pending(_ stack: PcbLayerStack, _ moves: inout [Move]) -> PcbLayerStack {
        var shown = stack
        let landed = moves.lastIndex { $0.order == stack.layers.map(Identity.init) }.map { $0 + 1 } ?? 0
        for i in moves.indices.dropFirst(landed) {
            let facts = StackupLayerFacts(stack: shown)
            if let layer = shown.layers.first(where: moves[i].layer.matches), let moved = facts.moved(layer, up: moves[i].up) { shown = moved }
            moves[i].order = shown.layers.map(Identity.init)
        }
        return shown
    }
    /// Why the Symmetry action cannot run (nil: it toggles the lock): a read-only stack, or turning the lock on while the stack
    /// is not symmetric (the writer's message, names as saved). Turning it off is always allowed.
    public func symmetryRefusal(readOnly: String?) -> String? {
        if let readOnly { return readOnly }
        guard !stack.symmetricLock, let a = stack.asymmetry() else { return nil }
        return "The stack is not symmetric: \(a.upper.name) and \(a.lower.name) differ in \(a.difference)."
    }
    /// A stack row's saved identity, which survives new versions (row ids are positions): its `ID` GUID, else its V7 layer id,
    /// else (a row saving neither) its position.
    public enum Identity: Hashable, Sendable {
        case guid(String), layerID(UInt32), row(Int)
        public init(_ layer: Layer) { self = layer.guid.map(Self.guid) ?? layer.layerID.map(Self.layerID) ?? .row(layer.row) }
        public func matches(_ layer: Layer) -> Bool { Identity(layer) == self }
    }
    /// A selection kept by identity: the layer, then the copper neighbours to fall back to (below, then above) when it goes.
    public struct Selection: Equatable, Sendable {
        public var layer: Identity
        public var fallbacks: [Identity]
    }
    public func selection(of id: Layer.ID?) -> Selection? {
        guard let layer = stack.layers.first(where: { $0.id == id }) else { return nil }
        let (above, below) = copper(around: layer)
        return Selection(layer: Identity(layer), fallbacks: [below, above].compactMap { $0.map(Identity.init) })
    }
    /// The row a kept selection names in this version.
    public func row(of selection: Selection?) -> Layer.ID? { selection.flatMap { s in stack.layers.first(where: s.layer.matches)?.id } }
    /// A kept selection carried to this version: the same layer (its neighbours refreshed), else the nearest surviving copper
    /// neighbour (as a selection of its own), else none.
    public func carried(_ selection: Selection?) -> Selection? {
        guard let selection else { return nil }
        if let id = row(of: selection) { return self.selection(of: id) }
        return selection.fallbacks.lazy.compactMap { f in self.stack.layers.first(where: f.matches) }.first.flatMap { self.selection(of: $0.id) }
    }

    /// The dielectric that goes with a deleted copper layer: the row directly below it, when it is not copper.
    public func dielectricBelow(_ layer: Layer) -> Layer? { index(layer).flatMap { i in i + 1 < stack.layers.count && !stack.layers[i + 1].kind.isCopper ? stack.layers[i + 1] : nil } }

    private func index(_ layer: Layer) -> Int? { stack.layers.firstIndex { $0.id == layer.id } }

    /// A saved copper weight in ounces for display: "0.5oz" as "0.5 oz", a gram weight ("28.34952g", 28.349523125 g per oz) as
    /// "1 oz"; other text as saved. The saved text itself is never changed.
    public static func ounces(_ weight: String, locale: Locale = .current) -> String {
        let text = weight.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("oz") { return text.dropLast(2).trimmingCharacters(in: .whitespaces) + " oz" }
        if text.hasSuffix("g"), let grams = Double(text.dropLast().trimmingCharacters(in: .whitespaces)), grams.isFinite, grams >= 0 {
            return PropertyFormat.number(grams / 28.349523125, digits: 2, locale: locale) + " oz"
        }
        return weight
    }

    private static func material(_ layer: Layer) -> String? {
        layer.material.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: Layer table fields
/// A Layer Stack table column and what it shows and edits for a row.
public enum StackupField: String, CaseIterable {
    case name = "Name", type = "Type", material = "Material", thickness = "Thickness", dk = "Dk", df = "Df", weight = "Weight"

    /// A row's field as the table shows it: thickness in the editor unit, the copper weight as saved (else derived, "≈").
    public static func text(_ layer: PcbLayerStack.Layer, _ field: StackupField, _ stack: PcbLayerStack, unit: LengthUnit, locale: Locale = .current) -> String {
        let none = ImpedanceFacts.none
        switch field {
        case .name: return layer.name
        case .type: return layer.kind.rawValue
        case .material: return layer.material.flatMap { $0.isEmpty ? nil : $0 } ?? none
        case .thickness: return layer.thicknessTicks.map { PropertyFormat.length($0, unit, locale: locale) } ?? none
        case .dk: return layer.dielectricConstant.map { PropertyFormat.number($0, digits: 3, locale: locale) } ?? none
        case .df: return layer.lossTangent.map { PropertyFormat.number($0, digits: 4, locale: locale) } ?? none
        case .weight:
            if layer.kind.isCopper, let saved = stack.xmlLayer(layer)?.weight { return saved }
            return layer.approximateCopperOunces.map { "≈" + $0.formatted(.number.precision(.fractionLength(1)).locale(locale)) + " oz" } ?? none
        }
    }

    /// Whether the writer edits `field` of rows like `layer`: names everywhere, thickness of copper, dielectric and
    /// solder mask, material and dielectric values of dielectric and mask (not a library material), weight of copper with stack XML.
    public static func edits(_ layer: PcbLayerStack.Layer, _ field: StackupField, _ stack: PcbLayerStack) -> Bool {
        let dielectric = [.core, .prepreg, .dielectric, .solderMask].contains(layer.kind)
        switch field {
        case .name: return true
        case .type: return PcbConstraintEdit.dielectricKinds.contains(layer.kind)
        case .thickness: return layer.kind.isCopper || dielectric
        case .material: return dielectric && stack.xmlLayer(layer)?.materialIsReference != true
        case .dk, .df: return dielectric
        case .weight: return layer.kind.isCopper && stack.xmlLayer(layer)?.weight != nil
        }
    }

    /// The edit a typed value makes; nil when it is not the field's kind of value.
    public static func edit(_ field: StackupField, _ ref: PcbConstraintEdit.LayerRef, _ typed: String, unit: LengthUnit) -> PcbConstraintEdit? {
        switch field {
        case .name: .layerName(ref, typed)
        case .type: PcbConstraintEdit.dielectricKinds.first { $0.rawValue == typed }.map { .layerType(ref, $0) }
        case .material: .layerMaterial(ref, typed)
        case .thickness: PcbConstraintsModel.length(typed, unit).map { .layerThickness(ref, $0) }
        case .dk: PcbConstraintsModel.decimal(typed).map { .layerDielectricConstant(ref, $0) }
        case .df: PcbConstraintsModel.decimal(typed).map { .layerLossTangent(ref, $0) }
        case .weight: .copperWeight(ref, typed.replacingOccurrences(of: " ", with: ""))
        }
    }
}
