import Testing
import SwiftiumModel
import SwiftiumSession

@Test func footprintHistoryCountsViasShapeRegionsAndDeletedPadStacksAndTrims() async throws {
    var model = EditableLibrary(kind: .pcb), board = Board()
    let header = PrimitiveHeader(layer: PcbLayer(0x01000001)), count = 5000
    for i in 0..<count {
        _ = board.vias.append(Via(header: header, x: Int64(i), y: 0, diameter: 600_000, holeSize: 300_000, startLayer: header.layer, endLayer: PcbLayer(0x01000020)))
        _ = board.shapeBasedRegions.append(ShapeBasedRegion(header: header, kind: 0, outline: 0, holes: 0..<0))
    }
    board.padStacks = Array(repeating: PadStack(innerSizeX: [1_000_000], innerSizeY: [1_000_000], innerShape: [1], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: []), count: 4)
    let id = model.items.append(.init(name: "Heavy", storage: "Heavy", board: board)); model.order = [id]
    func replacing(_ board: Board) throws -> EditableLibrary {
        var item = model.items[id]!; item.board = board
        return try LibraryEdit.replace(id, item).apply(to: model)
    }
    var vias = board, shapes = board, stacks = board
    for id in board.vias.ids { var row = board.vias[id]!; row.x += 1; try vias.vias.update(id, to: row) }
    for id in board.shapeBasedRegions.ids { var row = board.shapeBasedRegions[id]!; row.kind = 1; try shapes.shapeBasedRegions.update(id, to: row) }
    stacks.padStacks[0].slotLength = 1
    let viaBytes = count * (MemoryLayout<Via>.stride + MemoryLayout<SourceRecord>.stride + 1)
    let shapeBytes = count * (MemoryLayout<ShapeBasedRegion>.stride + MemoryLayout<SourceRecord>.stride + 1)
    let stackBytes = board.padStacks.count * 4096
    #expect(try model.historyCost(comparedTo: replacing(vias)) >= viaBytes)
    // The per-slot revisions of the edited pages stay with the snapshots: two pages here.
    let pageBytes = Column<Bool>.pageSize * MemoryLayout<UInt64>.stride, revisions = 2 * pageBytes
    #expect(vias.vias.slotVersionBytes(ofPage: 0) + vias.vias.slotVersionBytes(ofPage: 1) == revisions)
    #expect(try model.historyCost(comparedTo: replacing(vias)) >= viaBytes + revisions)
    #expect(try model.historyCost(comparedTo: replacing(shapes)) >= shapeBytes)
    #expect(try model.historyCost(comparedTo: replacing(stacks)) >= stackBytes)
    var changed = vias; changed.shapeBasedRegions = shapes.shapeBasedRegions; changed.padStacks = stacks.padStacks
    let next = try replacing(changed), deleted = try LibraryEdit.remove(id).apply(to: model)
    #expect(model.historyCost(comparedTo: next) >= viaBytes + shapeBytes + stackBytes)
    #expect(model.historyCost(comparedTo: deleted) >= viaBytes + shapeBytes + stackBytes)
    let session = DocumentSession(model, historyLimit: 100, historyCost: { $0.historyCost(comparedTo: $1) }, equal: { $0.hasSameContent(as: $1) })
    _ = try await session.apply(.init("Change geometry", base: await session.current.token, commands: [LibraryEdit.replace(id, next.items[id]!)]))
    _ = try await session.apply(.init("Delete footprint", base: await session.current.token, commands: [LibraryEdit.remove(id)]))
    #expect(await session.trimmedHistory == 0)  // no byte cap: both steps stay
    #expect(await session.undoHistory.count == 2)
    #expect(await session.historyBytes >= viaBytes + shapeBytes + stackBytes)
}
