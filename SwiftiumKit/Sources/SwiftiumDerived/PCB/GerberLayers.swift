import SwiftiumModel

/// The export catalogue reads metadata and live primitive headers, without plotting or triangulating artwork.
public enum GerberLayers {
    public static func available(in board: Board) -> [GerberLayer] {
        let copper = board.copperLayers
        var names: [PcbLayer: String] = [:]
        for id in board.layers.ids {
            if let row = board.layers[id], !row.name.isEmpty, names[row.layer] == nil { names[row.layer] = row.name }
        }
        var mechanical = Set<PcbLayer>()
        let tables: [(PrimitiveKind, any PrimitiveTable)] = [(.tracks, board.tracks), (.arcs, board.arcs), (.fills, board.fills), (.pads, board.pads), (.regions, board.regions), (.shapeBasedRegions, board.shapeBasedRegions), (.texts, board.texts)]
        for (kind, table) in tables {
            for slot in 0..<table.slotCount where table.isLive(slot) {
                let header = table.header, layer = header.layer[slot]
                guard layer.rawValue >> 16 == 0x0102, header.flags[slot] & 0x0200 == 0 else { continue }
                if let polygon = PolygonID(board.document, header.polygon[slot]), board.polygons[polygon]?.shelved == true { continue }
                if kind == .texts, let id = TextID(board.document, UInt32(slot)), let text = board.texts[id], let owner = text.header.component, let component = board.components[owner],
                   text.isDesignator && !component.nameVisible || text.isComment && !component.commentVisible { continue }
                mechanical.insert(layer)
            }
        }
        for dimension in board.dimensions where dimension.layer.rawValue >> 16 == 0x0102 { mechanical.insert(dimension.layer) }
        let auxiliary: [(UInt32, String)] = [(6, "Top overlay"), (7, "Bottom overlay"), (8, "Top paste"), (9, "Bottom paste"), (10, "Top solder mask"), (11, "Bottom solder mask")]
        return copper.enumerated().map { index, layer in
            .init(id: .pcb(layer.rawValue), name: names[layer] ?? "Unnamed copper layer", group: .copper, number: index + 1)
        } + mechanical.sorted { $0.rawValue < $1.rawValue }.map { layer in
            .init(id: .pcb(layer.rawValue), name: names[layer] ?? "Mechanical \(layer.rawValue & 0xFFFF)", group: .mechanical, number: Int(layer.rawValue & 0xFFFF))
        } + [.init(id: .profile, name: "Board profile", group: .contour)] + auxiliary.map { number, fallback in
            let layer = PcbLayer(0x0103_0000 + number)
            return .init(id: .pcb(layer.rawValue), name: names[layer] ?? fallback, group: .other)
        }
    }
}
