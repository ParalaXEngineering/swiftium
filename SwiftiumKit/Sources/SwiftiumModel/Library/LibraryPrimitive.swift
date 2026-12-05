import Foundation

/// Typed payload used by GUI drafts and the JSON command path. Region drafts use whole ticks; imported fractions remain exact in Board.contours.
public enum LibraryPrimitive: Codable, Sendable, Equatable {
    case node(SchematicNode), track(Track), arc(Arc), pad(Pad), via(Via), fill(Fill), text(PcbText)
    case region(header: PrimitiveHeader,kind: UInt8,outline: [SchematicPoint],holes: [[SchematicPoint]])
    func store(in item: inout EditableLibraryItem,replacing object: LibraryObjectID?) throws(CommandError) {
        func header(_ h: PrimitiveHeader) throws(CommandError) {
            guard h.net == nil,h.component == nil,h.polygon == nil else { throw .invalidArgument("Library primitives cannot reference board objects") }
        }
        switch (self,object) {
        case let (.node(value),.node(id)):
            guard item.schematic != nil, item.schematic!.nodes[id]?.record == value.record else { throw .invalidArgument("Node identity/kind mismatch") }
            try item.schematic!.nodes.update(id,to:value)
        case let (.node(value),nil):
            guard var sheet = item.schematic,value.record != .component else { throw .invalidArgument("Not a symbol primitive") }
            var value = value
            if value.parent == nil { value.parent = sheet.drawingOrder.first }
            sheet.appendSymbolNode(value); item.schematic = sheet
        case let (.track(value),.track(id)): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.tracks.update(id,to:value)
        case let (.track(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; item.board!.tracks.append(value)
        case let (.arc(value),.arc(id)): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.arcs.update(id,to:value)
        case let (.arc(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; item.board!.arcs.append(value)
        case let (.pad(value),.pad(id)): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.pads.update(id,to:value)
        case let (.pad(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; item.board!.pads.append(value)
        case let (.via(value),.via(id)): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.vias.update(id,to:value)
        case let (.via(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; item.board!.vias.append(value)
        case let (.fill(value),.fill(id)): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; try item.board!.fills.update(id,to:value)
        case let (.fill(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; item.board!.fills.append(value)
        // `shortRecord` is the saved record's, not the payload's (JSON does not carry it): kept on a replace, off for a new text.
        case let (.text(value),.text(id)):
            try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }
            var value = value; value.shortRecord = item.board!.texts[id]?.shortRecord ?? false; try item.board!.texts.update(id,to:value)
        case let (.text(value),nil): try header(value.header); guard item.board != nil else { throw .invalidArgument("Not a footprint") }; var value = value; value.shortRecord = false; item.board!.texts.append(value)
        case let (.region(h,kind,outline,holes),target):
            try header(h)
            guard var board = item.board,outline.count >= 3,holes.allSatisfy({ $0.count >= 3 }) else { throw .invalidArgument("Region contours need three vertices") }
            let contours = board.contours.append(outline:outline.map { ContourPoint(x:$0.x,y:$0.y) },holes:holes.map { $0.map { ContourPoint(x:$0.x,y:$0.y) } })
            let row = Region(header:h,kind:kind,contours:contours)
            if let target {
                guard case let .region(id) = target,let old = board.regions[id] else { throw .invalidArgument("Region identity mismatch") }
                // Another layer drops the stored byte: the writer derives it from the layer (DF-136).
                var row = row; row.layerByte = h.layer == old.header.layer ? old.layerByte : nil; try board.regions.update(id,to:row)
            } else { board.regions.append(row) }
            item.board = board
        default: throw .invalidArgument("Primitive type does not match the target handle")
        }
    }
}

extension Schematic {
    /// Adds a SchLib symbol record and keeps the component's implementation tree last, as Altium writes it: a component stream
    /// that ends with a binary pin makes Altium drop the components stored after it (B213). A
    /// component without the list gets the empty one; pins an older Swiftium appended after the tree move before it.
    @discardableResult public mutating func appendSymbolNode(_ node: SchematicNode) -> SchematicNodeID {
        let tree: Set<SchematicRecord> = [.implementationList, .implementation, .mapDefinerList, .mapDefiner, .implementationParameters]
        // Also a record owned by the tree (an implementation parameter, RECORD=41 under 48 in corpus files).
        func inTree(_ id: SchematicNodeID) -> Bool {
            var next: SchematicNodeID? = id
            for _ in 0..<drawingOrder.count {
                guard let current = next, let node = nodes[current] else { return false }
                if node.record.map(tree.contains) == true { return true }
                next = node.parent
            }
            return false
        }
        let id = nodes.append(node)
        drawingOrder.append(id)
        guard let root = drawingOrder.first, nodes[root]?.record == .component, !inTree(id) else { return id }
        if !drawingOrder.contains(where: { nodes[$0]?.record == .implementationList }) {
            var empty = SchematicNode(recordKind: SchematicRecord.implementationList.rawValue, content: .container)
            empty.part = -1; empty.parent = root
            drawingOrder.append(nodes.append(empty))
        }
        drawingOrder = drawingOrder.filter { !inTree($0) } + drawingOrder.filter(inTree)
        return id
    }
}

extension Via {
    /// Altium's default via (50 mil land, 28 mil hole, Top to Bottom on Multi-Layer, solder mask from the rule with its 4 mil
    /// default cached, not tented), the values a new library via is saved with.
    public static func altiumDefault(x: Int64 = 0, y: Int64 = 0) -> Via {
        Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), x: x, y: y, diameter: 500_000, holeSize: 280_000, startLayer: PcbLayer(0x0100_0001), endLayer: PcbLayer(0x0100_FFFF),
            mask: PCBMaskSettings(solder: 40_000, paste: 0, solderMode: 1, pasteMode: 0, fromHole: false, bottomSolder: 40_000, linked: false))
    }
}

extension SchematicNode {
    public mutating func setPinElectricalType(_ value: SchematicElectricalType) throws(CommandError) {
        guard record == .pin else { throw .invalidArgument("Electrical type belongs to a pin") }
        properties["ELECTRICAL"] = String(value.rawValue)
    }
    public mutating func setPinDescription(_ value: String) throws(CommandError) {
        guard record == .pin else { throw .invalidArgument("Pin description belongs to a pin") }
        properties["DESCRIPTION"] = value
    }
    public mutating func setParameterName(_ value: String) throws(CommandError) {
        guard record == .parameter else { throw .invalidArgument("Parameter name belongs to a parameter") }
        properties["NAME"] = value
    }
}

/// A copied primitive's source template and typed baseline, retained for preserving writers.
public struct CopiedLibraryPrimitive: Sendable, Equatable {
    public var value: LibraryPrimitive
    public var bytes: Data
    /// Relative auxiliary stream paths mapped to the owned property blocks (without count/header).
    public var auxiliary: [String:Data]
    public init(value: LibraryPrimitive, bytes: Data, auxiliary: [String:Data] = [:]) {
        self.value = value; self.bytes = bytes; self.auxiliary = auxiliary
    }
}
