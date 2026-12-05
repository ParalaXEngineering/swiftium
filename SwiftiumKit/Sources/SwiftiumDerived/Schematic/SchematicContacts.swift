import SwiftiumModel

/// The geometry a port can face, indexed once per displayed version and updated only for touched records.
public struct SchematicContacts: Sendable {
    private var index = SchematicSegmentIndex()
    private var ids: [SchematicNodeID] = []
    private var current: [SchematicNodeID: Int] = [:]

    public init(_ sheet: Schematic, objects: SchematicObjects) {
        for id in sheet.nodes.ids { read(id, in: sheet, objects: objects) }
    }

    public func updating(to sheet: Schematic, touched: Set<SchematicNodeID>, objects: SchematicObjects) -> Self {
        var result = self
        var records = touched
        for id in touched where sheet.nodes[id]?.record == .component {
            records.formUnion(objects.children(of: id).filter { sheet.nodes[$0]?.record == .pin })
        }
        for id in records { result.current[id] = nil; result.read(id, in: sheet, objects: objects) }
        return result
    }

    public func touches(_ point: SchematicPoint) -> Bool {
        var hit = false
        index.touching(SchematicSegmentIndex.snapped(point)) { i in hit = hit || current[ids[i]] == i }
        return hit
    }

    /// The colour of the first (lowest index) harness line touching the point, read from the sheet at draw time.
    public func harnessColor(at point: SchematicPoint, in sheet: Schematic) -> UInt32? {
        var first: Int?
        index.touching(SchematicSegmentIndex.snapped(point)) { i in
            if current[ids[i]] == i, sheet.nodes[ids[i]]?.record == .signalHarness, i < first ?? .max { first = i }
        }
        return first.flatMap { sheet.nodes[ids[$0]]?.color }
    }

    private mutating func read(_ id: SchematicNodeID, in sheet: Schematic, objects: SchematicObjects) {
        guard let node = sheet.nodes[id] else { return }
        let points: [SchematicPoint]
        if let wire = SchematicWire(id, node) { points = wire.vertices }
        else if let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) { points = [pin.hotspot, pin.hotspot] }
        else if let connector = objects.harnessConnector(id) {
            let p = SheetConnectivity.primaryPoint(connector, node); points = [p, p]
        } else { return }
        current[id] = ids.count; index.add(points.map(SchematicSegmentIndex.snapped), line: ids.count); ids.append(id)
    }
}
