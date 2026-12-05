import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// A via drawn as a cross-section through the board's layer stack (the PCB Properties modal), from saved values only.
public struct PcbViaSection: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public enum Kind: Sendable, Equatable { case copper, dielectric }
        public var name: String
        /// "L1 Top", "L4 Bottom" for copper rows; the row name otherwise.
        public var label: String
        public var kind: Kind
        /// The copper layer (colour and span key); nil for dielectric rows.
        public var layer: PcbLayer?
        /// Saved copper thickness or dielectric height, 1/10000 mil; nil when the stack does not save it.
        public var thicknessTicks: Int64?
        /// The pad's diameter on this copper layer, 1/10000 mil; nil outside the span or when the land is removed.
        public var padDiameterTicks: Int64?
        public var inSpan: Bool
    }
    /// Top to bottom.
    public var rows: [Row]
    /// Indices into `rows` of the copper rows the via starts and ends on (start above end).
    public var startRow: Int, endRow: Int
    public var diameterTicks: Int64, holeTicks: Int64
    public var tentedTop: Bool, tentedBottom: Bool
    /// The via saves a diameter per layer (`Via.layerDiameters`): each pad is drawn at its own slot's diameter. Read-only.
    public var perLayerDiameters: Bool
    /// A start or end layer is not in the stack: the span is drawn through the whole stack.
    public var spanAssumed: Bool
    public var copperCount: Int { rows.lazy.filter { $0.kind == .copper }.count }
    /// Whether every row has a saved positive thickness, so the drawing may scale them.
    public var thicknessKnown: Bool { rows.allSatisfy { ($0.thicknessTicks ?? 0) > 0 } }
}

extension EditingState where Document == PcbDocument {
    /// The cross-section of the via `object` with the draft `values` applied (`edited`: a private copy, nothing published); a
    /// refused draft shows the version's via. nil unless `object` is a via of this board.
    public func viaSection(of object: ObjectRef, setting values: [String: String] = [:], unit: LengthUnit, locale: Locale = .current) -> PcbViaSection? {
        guard case let .primitive(id, ref) = object, id == board.document, ref.kind == .vias else { return nil }
        let value = (try? edited([object], setting: values, unit: unit, locale: locale))?.first?.value
            ?? PcbProperties.libraryObject(ref, in: board)?.primitive
        guard case let .via(via)? = value else { return nil }
        return PcbViaSection(via, in: board)
    }
}

extension PcbViaSection {
    init(_ via: Via, in board: Board) {
        let copperIDs = board.copperLayers
        func layerName(_ layer: PcbLayer) -> String {
            board.layers.ids.lazy.compactMap { board.layers[$0] }.first { $0.layer == layer && !$0.name.isEmpty }?.name ?? String(format: "Layer 0x%08X", layer.rawValue)
        }
        var rows: [Row] = []
        func copper(_ name: String, _ layer: PcbLayer?, _ thickness: Int64?) {
            let n = rows.lazy.filter { $0.kind == .copper }.count
            rows.append(Row(name: name, label: "L\(n + 1) " + name.replacingOccurrences(of: " Layer", with: ""), kind: .copper, layer: layer, thicknessTicks: thickness, padDiameterTicks: nil, inSpan: false))
        }
        let stack = board.layerStack.layers
        if stack.contains(where: { $0.kind.isCopper }) {
            for row in stack {
                if row.kind.isCopper {
                    let k = rows.lazy.filter { $0.kind == .copper }.count
                    copper(row.name, row.layerID.map(PcbLayer.init) ?? (k < copperIDs.count ? copperIDs[k] : nil), row.thicknessTicks)
                } else if [.core, .prepreg, .dielectric].contains(row.kind) {
                    rows.append(Row(name: row.name, label: row.name, kind: .dielectric, layer: nil, thicknessTicks: row.thicknessTicks, padDiameterTicks: nil, inSpan: false))
                }
            }
        } else {
            // No saved stack: the copper layers alone, equally spaced.
            for layer in copperIDs { copper(layerName(layer), layer, nil) }
        }
        let coppers = rows.indices.filter { rows[$0].kind == .copper }
        func position(_ layer: PcbLayer) -> Int? { coppers.first { rows[$0].layer == layer } }
        // The outer layers sit at the ends of the stack whatever it lists; any other unknown layer spans the stack, as the drills do.
        let a = position(via.startLayer) ?? (via.startLayer == PcbLayer(0x0100_FFFF) ? coppers.last : coppers.first)
        let b = position(via.endLayer) ?? (via.endLayer == PcbLayer(0x0100_0001) ? coppers.first : coppers.last)
        let known = position(via.startLayer) != nil || [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF)].contains(via.startLayer)
        let knownEnd = position(via.endLayer) != nil || [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF)].contains(via.endLayer)
        // Either end unknown: the whole stack (what `spanAssumed` says).
        let assumed = !(known && knownEnd)
        let first = assumed ? coppers.first ?? 0 : min(a ?? 0, b ?? 0), last = assumed ? coppers.last ?? 0 : max(a ?? 0, b ?? 0)
        for i in coppers where (first...last).contains(i) {
            rows[i].inSpan = true
            if let layer = rows[i].layer, via.landRemoved(on: layer) != true {
                // A saved slot holding 0 is a layer the via has no land on (older records).
                let saved = via.layerDiameters.flatMap { d in Via.slot(layer).flatMap { $0 < d.count ? d[Int($0)] : nil } }
                rows[i].padDiameterTicks = saved ?? via.diameter
                if saved == 0 { rows[i].padDiameterTicks = nil }
            }
        }
        self.init(rows: rows, startRow: first, endRow: last, diameterTicks: via.diameter, holeTicks: via.holeSize,
                  tentedTop: via.header.tentTop, tentedBottom: via.header.tentBottom,
                  perLayerDiameters: via.layerDiameters != nil, spanAssumed: !(known && knownEnd))
    }
}
