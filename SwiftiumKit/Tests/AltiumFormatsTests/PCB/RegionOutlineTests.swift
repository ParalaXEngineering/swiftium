import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// Pcb-properties P4: region outline edits (`Board.setRegionOutline`) saved by the preserving writer with resized Regions6 and
/// ShapeBasedRegions6 records (`PcbPrimitiveFixture.regions`).
@Suite struct RegionOutlineTests {
    private func open(_ shape: Bool, clean: Bool = false) async throws -> PcbDocument {
        try await PcbDocument(data: PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(shape: shape), clean: clean))
    }
    private func v(_ x: Int64, _ y: Int64) -> ShapeVertex { ShapeVertex(x: x, y: y) }
    /// Edges by what they mean: start, and for an arc its centre and direction (unused straight fields ignored).
    private func key(_ o: [ShapeVertex]?) -> [String]? {
        o.map { o in o.indices.map { k in "\(o[k].x),\(o[k].y)" + (o[k].isArc ? "@\(o[k].centerX),\(o[k].centerY),\(Board.isClockwise(o[k], to: o[(k + 1) % o.count]))" : "") } }
    }
    private func ring(_ b: Board, _ slot: UInt32) -> [ContourPoint] { Array(b.contours[b.regions[RegionID(b.document, slot)!]!.contours.lowerBound]) }
    private func streamSize(_ data: Data, _ path: String) throws -> Int { let file = try CompoundFile(data: data); return try file.bytes(of: #require(file.stream(path))).count }

    /// Saves `outline` as region `slot`'s outline and reopens: both saved outlines as edited (the ring exactly), every other row
    /// equal and every other record byte-equal (record-wise stream check). Returns the edited and the reopened board.
    @discardableResult
    private func save(_ document: PcbDocument, _ slot: UInt32, _ outline: [ShapeVertex]) async throws -> (Board, Board) {
        var edited = document
        try edited.board.setRegionOutline(slot, to: outline)
        let bytes = try edited.preservingData()
        try edited.verifyPreservedStreams(bytes)
        let reopened = try await PcbDocument(data: bytes, document: document.board.document).board
        #expect(key(reopened.regionOutline(slot)) == key(outline))
        #expect(ring(reopened, slot) == ring(edited.board, slot))
        #expect(PcbDocument.samePrimitives(reopened, edited.board))
        let delta = ring(edited.board, slot).count - ring(document.board, slot).count
        #expect(try streamSize(bytes, "Regions6/Data") == streamSize(document.source.container.data, "Regions6/Data") + 16 * delta)
        if let shape = edited.board.shapeTwin(of: slot), let before = document.board.shapeTwin(of: slot) {
            #expect(reopened.shapeOutlines[reopened.shapeTwin(of: slot)!.outline] == edited.board.shapeOutlines[shape.outline])
            let grown = edited.board.shapeOutlines[shape.outline].count - document.board.shapeOutlines[before.outline].count
            #expect(try streamSize(bytes, "ShapeBasedRegions6/Data") == streamSize(document.source.container.data, "ShapeBasedRegions6/Data") + 37 * grown)
        }
        return (edited.board, reopened)
    }

    @Test(arguments: [true, false]) func readsOutlinesAndRefusesDisagreeingTwins(shape: Bool) async throws {
        let b = try await open(shape).board
        #expect(key(b.regionOutline(0)) == key([v(0, 0), v(1_000_000, 0), v(1_000_000, 1_000_000), v(0, 1_000_000)]))
        let y: Int64 = 20_000_000
        if shape {
            #expect(key(b.regionOutline(1)) == ["2000000,\(y)@3000000,\(y),true", "3000000,\(y + 1_000_000)", "3000000,\(y)"])
            #expect(b.regionOutline(9) == nil && b.regionOutline(10) == nil)
        } else {
            #expect(b.regionOutline(1)?.count == 6 && b.regionOutline(9) != nil && b.regionOutline(10) == nil)
        }
    }

    /// Add, remove and move a vertex, an arc edge either way and a straightened arc, with both streams and with Regions6 only.
    @Test(arguments: [true, false]) func outlineEditsSaveResizedRecords(shape: Bool) async throws {
        let document = try await open(shape)
        let square = [v(0, 0), v(1_000_000, 0), v(1_000_000, 1_000_000), v(0, 1_000_000)]
        try await save(document, 0, Array(square.prefix(3)) + [v(500_000, 1_200_000), square[3]])
        try await save(document, 0, Array(square.prefix(3)))
        let (moved, _) = try await save(document, 0, [square[0], v(1_100_000, 0), square[2], square[3]])
        // The ring keeps its closing point; a straight shape vertex keeps its unused saved fields.
        #expect(ring(moved, 0).first == ring(moved, 0).last && ring(moved, 0).count == 5)
        if shape {
            let vertex = moved.shapeOutlines[moved.shapeTwin(of: 0)!.outline][1]
            #expect(vertex.x == 1_100_000 && vertex.centerX == 1 && vertex.centerY == 2 && vertex.radius == 3)
        }
        for clockwise in [false, true] {
            let arc = Board.regionArc(x: 0, y: 0, centerX: 500_000, centerY: 0, clockwise: clockwise, to: (1_000_000, 0))
            #expect(arc.radius == 500_000 && arc.startAngle == (clockwise ? 0 : 180) && arc.endAngle == (clockwise ? 180 : 0))
            guard shape else {
                var edited = document
                #expect(throws: PcbWriteError.unsupported(Board.regionArcsWithoutTwin)) { try edited.board.setRegionOutline(0, to: [arc] + square.dropFirst()) }
                continue
            }
            let (edited, _) = try await save(document, 0, [arc] + square.dropFirst())
            // A half circle: 16 steps of 11.25 degrees, the chain on the side the direction takes.
            let chain = ring(edited, 0)[1..<17]
            #expect(chain.count == 16 && chain.allSatisfy { ($0.y.whole < 0) != clockwise })
        }
        guard shape else { return }
        let y: Int64 = 20_000_000
        let (straightened, _) = try await save(document, 1, [v(2_000_000, y), v(3_000_000, y + 1_000_000), v(3_000_000, y)])
        #expect(ring(straightened, 1).count == 3)
        // An unchanged arc keeps its saved chain (three points, not a generated one).
        let original = try await open(true).board
        let arc = try #require(original.regionOutline(1))[0]
        let (kept, _) = try await save(document, 1, [arc, v(3_000_000, y + 1_000_000), v(2_900_000, y)])
        #expect(ring(kept, 1) == Array(ring(original, 1).prefix(5)) + [ContourPoint(x: 2_900_000, y: y)])
    }

    @Test func writerRefusesUncheckedOutlineChanges() async throws {
        // A plain ring edited without its shape twin.
        var document = try await open(true)
        var row = try #require(document.board.regions[RegionID(document.board.document, 0)!])
        row.contours = document.board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 5, y: 0), ContourPoint(x: 5, y: 5)])
        try document.board.regions.update(RegionID(document.board.document, 0)!, to: row)
        #expect(throws: PcbWriteError.unsupported("region outline change has no checked dependency plan")) { try document.preservingData() }
        // A polygon piece and a component's region change with their owner only.
        for slot: UInt32 in [2, 3] {
            var owned = try await open(true)
            let y = Int64(slot) * 20_000_000
            #expect(throws: PcbWriteError.self) { try owned.board.setRegionOutline(slot, to: [v(0, y), v(1_000_000, y), v(1_000_000, y + 1_000_000)]) }
        }
        // poly-mirror U2c: a count change beside an unsaved component move (U1 owns Region(3)) saves, the commit check too (DF-1484);
        // the one-save oracle is `PcbMoveStructuralTests.regionOutlineEditsSaveWithAComponentMove`.
        let opened = try await open(true, clean: true)
        var moved = try MoveComponent(component: ComponentID(opened.board.document, 0)!, deltaX: 10_000, deltaY: 0).moved(opened)
        try moved.board.setRegionOutline(0, to: [v(0, 0), v(1_000_000, 0), v(1_000_000, 1_000_000)])
        _ = try moved.checkWritable()
        let reopened = try await PcbDocument(data: try moved.preservingData(), document: opened.board.document).board
        #expect(ring(reopened, 0) == ring(moved.board, 0) && ring(reopened, 3) == ring(moved.board, 3) && PcbDocument.samePrimitives(reopened, moved.board))
        // The component's region changed otherwise than the move placed it still refuses.
        var owned = try MoveComponent(component: ComponentID(opened.board.document, 0)!, deltaX: 10_000, deltaY: 0).moved(opened)
        var component = try #require(owned.board.regions[RegionID(owned.board.document, 3)!])
        component.contours = owned.board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 5, y: 0), ContourPoint(x: 5, y: 5)])
        try owned.board.regions.update(RegionID(owned.board.document, 3)!, to: component)
        #expect(throws: PcbWriteError.unsupported("region outline change has no checked dependency plan")) { try owned.preservingData() }
    }

    private func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private func replacing(_ streams: [(path: String, bytes: [UInt8])], _ path: String, _ find: [UInt8], with new: [UInt8]) throws -> [(path: String, bytes: [UInt8])] {
        var streams = streams
        let i = try #require(streams.firstIndex { $0.path == path }), bytes = streams[i].bytes
        let at = try #require(bytes.indices.first { $0 + find.count <= bytes.count && Array(bytes[$0..<$0 + find.count]) == find })
        streams[i].bytes.replaceSubrange(at..<at + find.count, with: new)
        return streams
    }

    /// The record-level refusals hold for a direct `setRegionOutline` and save: locked and teardrop throw, the rest refuse at the writer.
    @Test func directEditsOfKeptRegionsAreRefused() async throws {
        let triangle = { (y: Int64) in [self.v(0, y), self.v(1_000_000, y), self.v(1_000_000, y + 1_000_000)] }
        for slot: UInt32 in [4, 7] {
            var document = try await open(true)
            #expect(throws: PcbWriteError.self) { try document.board.setRegionOutline(slot, to: triangle(Int64(slot) * 20_000_000)) }
        }
        for slot: UInt32 in [5, 6, 8, 11] {
            var document = try await open(true)
            try document.board.setRegionOutline(slot, to: triangle(Int64(slot) * 20_000_000))
            #expect(document.regionRecordRefusal(slot) != nil, "\(slot)")
            #expect(throws: PcbWriteError.unsupported("region outline change has no checked dependency plan")) { try document.preservingData() }
        }
        // A fractional plain outline (no twin).
        var plain = try await open(false)
        #expect(plain.board.regionRowRefusal(10) == "Its outline has fractional coordinates, kept as stored")
        #expect(throws: PcbWriteError.self) { try plain.board.setRegionOutline(10, to: triangle(10 * 20_000_000)) }
    }

    /// An arc whose centre changed while its plain ring kept the old chain is refused; set through `setRegionOutline` it saves.
    @Test func changedArcWithOldChainIsRefused() async throws {
        let y: Int64 = 20_000_000
        let opened = try await open(true)
        var arc = try #require(opened.board.regionOutline(1))
        let next = arc[1]
        arc[0] = Board.regionArc(x: arc[0].x, y: arc[0].y, centerX: arc[0].centerX + 100_000, centerY: arc[0].centerY - 100_000, clockwise: Board.isClockwise(arc[0], to: next), to: (next.x, next.y))
        var document = opened
        try document.board.setRegionOutline(1, to: arc)
        #expect(document.board.regionOutlineSavable(1, opened: opened.board))
        _ = try document.preservingData()
        // The same shape outline with the old ring: the chain no longer matches the arc.
        var row = try #require(document.board.regions[RegionID(document.board.document, 1)!])
        row.contours = try #require(opened.board.regions[RegionID(opened.board.document, 1)!]).contours
        try document.board.regions.update(RegionID(document.board.document, 1)!, to: row)
        #expect(!document.board.regionOutlineSavable(1, opened: opened.board))
        #expect(throws: PcbWriteError.self) { try document.preservingData() }
        _ = y
    }

    /// A saved arc vertex whose radius or start angle changed while the ring keeps the old chain is refused.
    @Test func changedArcFieldsWithOldChainAreRefused() async throws {
        let opened = try await open(true)
        for change in [{ (v: inout ShapeVertex) in v.radius += 1_000 }, { (v: inout ShapeVertex) in v.startAngle += 1 }] {
            var document = opened
            let shape = try #require(document.board.shapeTwin(of: 1))
            var vertices = Array(document.board.shapeOutlines[shape.outline])
            change(&vertices[0]); change(&vertices[vertices.count - 1])
            var row = shape
            row.outline = document.board.shapeOutlines.append(vertices)
            try document.board.shapeBasedRegions.update(ShapeBasedRegionID(document.board.document, 1)!, to: row)
            #expect(!document.board.regionOutlineSavable(1, opened: opened.board))
            #expect(throws: PcbWriteError.self) { try document.preservingData() }
        }
    }

    /// A direct edit is checked against the opened row too: a cleared lock, or a fractional outline replaced by a whole-tick one.
    @Test func openedRowRefusalAppliesToDirectEdits() async throws {
        var locked = try await open(true)
        let id = RegionID(locked.board.document, 4)!
        var row = try #require(locked.board.regions[id])
        row.header.flags |= 0x04
        try locked.board.regions.update(id, to: row)
        try locked.board.setRegionOutline(4, to: [v(0, 80_000_000), v(1_000_000, 80_000_000), v(1_000_000, 81_000_000)])
        #expect(throws: PcbWriteError.unsupported("region outline change has no checked dependency plan")) { try locked.preservingData() }
        var plain = try await open(false)
        let plainID = RegionID(plain.board.document, 10)!
        var fractional = try #require(plain.board.regions[plainID])
        fractional.contours = plain.board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 5, y: 0), ContourPoint(x: 5, y: 5)])
        try plain.board.regions.update(plainID, to: fractional)
        #expect(throws: PcbWriteError.unsupported("region outline change has no checked dependency plan")) { try plain.preservingData() }
    }

    /// Resizing a record keeps the stored bytes of its other vertices (a nonzero non-1 is-arc byte).
    @Test func resizedShapeRecordKeepsStoredVertexBytes() async throws {
        let y = 20_000_000
        let arcHead = [1] + le32Array(2_000_000) + le32Array(y)
        let streams = try replacing(PcbPrimitiveFixture.regions(), "ShapeBasedRegions6/Data", arcHead.map { UInt8($0) }, with: [2] + (arcHead.dropFirst().map { UInt8($0) }))
        let document = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: streams))
        var edited = document
        var outline = try #require(document.board.regionOutline(1))
        outline.append(v(2_950_000, 20_000_000 - 100_000))
        try edited.board.setRegionOutline(1, to: outline)
        let bytes = try edited.preservingData()
        let file = try CompoundFile(data: bytes)
        let shape = try file.bytes(of: #require(file.stream("ShapeBasedRegions6/Data")))
        let find = [UInt8(2)] + le32(2_000_000) + le32(y)
        #expect(shape.indices.contains { $0 + find.count <= shape.endIndex && Array(shape[$0..<$0 + find.count]) == find })
    }
    private func le32Array(_ v: Int) -> [Int] { le32(v).map(Int.init) }

    /// Two independently built boards with equal pool indices and different points are not the same (the reopen check's path).
    @Test func samePrimitivesComparesPointsOfUnrelatedBoards() async throws {
        let a = try await open(false)
        var data = PcbPrimitiveFixture.regions(shape: false)
        let one = Array((0..<8).map { UInt8(truncatingIfNeeded: Double(1_000_000).bitPattern >> (8 * UInt64($0))) })
        let other = Array((0..<8).map { UInt8(truncatingIfNeeded: Double(1_000_001).bitPattern >> (8 * UInt64($0))) })
        data = try replacing(data, "Regions6/Data", one, with: other)
        let b = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: data), document: a.board.document)
        let same = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(shape: false)), document: a.board.document).board
        #if DEBUG
        WorkCount.track(a.board.document); defer { WorkCount.untrack(a.board.document) }
        #endif
        #expect(PcbDocument.samePrimitives(a.board, same))
        #if DEBUG
        #expect(WorkCount.count(.rowCompares, a.board.document) == 0)  // equal columns and pools: no row walk
        #endif
        #expect(!PcbDocument.samePrimitives(a.board, b.board))
    }

    /// Ownership of the opened row, and the geometry of a changed outline, are the writer's checks too (a direct board edit).
    @Test func directEditsKeepOwnershipAndGeometry() async throws {
        // An owned region with its owner cleared, a new outline: refused.
        for slot: UInt32 in [2, 3] {
            var owned = try await open(true)
            let id = RegionID(owned.board.document, slot)!
            var row = try #require(owned.board.regions[id])
            row.header.polygon = nil; row.header.component = nil
            try owned.board.regions.update(id, to: row)
            let triangle = [v(0, Int64(slot) * 20_000_000), v(1_000_000, Int64(slot) * 20_000_000), v(1_000_000, Int64(slot) * 20_000_000 + 1_000_000)]
            try owned.board.setRegionOutline(slot, to: triangle)
            #expect(throws: PcbWriteError.self) { try owned.preservingData() }
        }
        // A twinless ring cut to two points, and a ring with a repeated vertex.
        var plain = try await open(false)
        let id = RegionID(plain.board.document, 0)!
        var row = try #require(plain.board.regions[id])
        row.contours = plain.board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 1_000_000, y: 0)])
        try plain.board.regions.update(id, to: row)
        #expect(!plain.board.regionOutlineSavable(0, opened: try await open(false).board))
        #expect(throws: PcbWriteError.self) { try plain.preservingData() }
        // Geometry of the shared check.
        let triangle = [v(0, 0), v(1_000_000, 0), v(1_000_000, 1_000_000)]
        #expect(Board.outlineRefusal(triangle) == nil)
        #expect(Board.outlineRefusal([v(0, 0), v(1, 1)]) != nil)
        #expect(Board.outlineRefusal([v(0, 0), v(0, 0), v(1, 1)]) != nil)
        var huge = triangle
        huge[0] = ShapeVertex(x: 1_000_000_000, y: 1_000_000_000, isArc: true, centerX: -1_000_000_000, centerY: -1_000_000_000, radius: 0, startAngle: 0, endAngle: 0)
        huge[1] = v(1_000_000_000, -1_000_000_000)
        #expect(Board.outlineRefusal(huge)?.contains("radius outside") == true)
        var document = try await open(true)
        #expect(throws: PcbWriteError.self) { try document.board.setRegionOutline(0, to: huge) }
    }
}
