import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// pcb-copper C2a: polygon move, reshape and removal as one `BoardDelta` that "unpours" the polygon (its pieces removed), one undo
/// step, listed by Needs repour; a move or reshape saves unpoured (C2b), on a `Connections6` board too (D9).
@Suite struct PcbPolygonEditTests {
    /// Polygon 0 (a 200 x 100 mil rectangle with a closing copy) owns hatched Track(1) and solid Region(2) with its twin; 1 is
    /// locked, 2 a split plane, 3 has an arc edge from vertex 0 to 1.
    static let polygons = [
        "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil",
        "|LAYER=TOP|LOCKED=TRUE|NAME=L|VX0=0mil|VY0=0mil|VX1=10mil|VY1=0mil|VX2=10mil|VY2=10mil",
        "|LAYER=TOP|POLYGONTYPE=Split Plane|NAME=S|VX0=0mil|VY0=0mil|VX1=10mil|VY1=0mil|VX2=10mil|VY2=10mil",
        "|LAYER=TOP|NAME=A|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0=180|EA0=360|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil",
    ]

    static func open(_ extra: [(path: String, bytes: [UInt8])] = []) async throws -> (ProjectSession, PcbEditingSession, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-polygon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try fixture(extra: extra).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        return (project, try await project.pcbEditor(at: file.path), file)
    }

    /// B1320: the polygon a session move or reshape unpoured is a pick candidate again, on a picker reusing the old one or fresh.
    @Test func aMovedPolygonIsPickedAgain() async throws {
        let (project, editor, file) = try await Self.open()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, old = opened.document.board, p0 = PolygonID(old.document, 0)!
        let previous = PCBPicker(scene: PCBScene(old), board: old, index: SpatialIndex(old))
        let move = try BoardDelta.polygonMoved(p0, by: 1_000_000, -20_000, in: old)
        _ = try await editor.apply([PcbEdit.delta(move)], base: opened.token, label: "Move")
        let board = await editor.board()
        let scene = PCBScene(patching: previous.scene, from: old, to: board) ?? PCBScene(board) // as the viewer
        for (label, picker) in [("reused", PCBPicker(scene: scene, board: board, index: SpatialIndex(board), reusing: previous)),
                                ("fresh", PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))] {
            // An arc of the fixture lies inside it: the polygon is one of the candidates.
            #expect(picker.candidates(at: .init(x: 2_000_000, y: 480_000), tolerance: 40_000).contains { $0.object == .polygon(p0) }, "\(label) inside")
            #expect(picker.candidates(at: .init(x: 1_000_000, y: -20_000), tolerance: 40_000).contains { $0.object == .polygon(p0) }, "\(label) outline")
            #expect(!picker.shapes(of: [.polygon(p0)]).isEmpty, "\(label) selection shapes")
        }
        await project.close()
    }

    @Test func moveReshapeAndRemoveUnpourInOneUndoStep() async throws {
        let (project, editor, file) = try await Self.open()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, old = opened.document.board, d = old.document, p0 = PolygonID(d, 0)!
        let pieces = BoardDelta.pieces(ofPolygon: 0, in: old)
        #expect(pieces.contains(.init(.tracks, 1)) && pieces.contains(.init(.regions, 2)) && pieces.contains(.init(.shapeBasedRegions, 2)), "\(pieces)")
        let outline = Array(old.shapeOutlines[old.polygons[p0]!.outline])
        #expect(outline.count == 5)

        // Move: pieces gone, outline translated, ChangeSet names the polygon, Needs repour lists it; undo exact, redo.
        let move = try BoardDelta.polygonMoved(p0, by: 1_000_000, -20_000, in: old)
        #expect(move.refusal(in: opened.document) == nil)
        let moved = try await editor.apply([PcbEdit.delta(move)], base: opened.token, label: "Move")
        #expect(moved.changes.changed.contains { $0.kind == "Polygon" && $0.slot == 0 })
        let board = await editor.board()
        #expect(BoardDelta.pieces(ofPolygon: 0, in: board).isEmpty && !board.tracks.isLive(1) && !board.regions.isLive(2) && !board.shapeBasedRegions.isLive(2))
        #expect(Array(board.shapeOutlines[board.polygons[p0]!.outline]) == outline.map { var v = $0; v.x += 1_000_000; v.y -= 20_000; return v })
        // Polygon 3 overlaps the removed Track(1), so it is listed too.
        #expect(await editor.needsRepour().contains(p0))
        _ = try await editor.undo()
        let undone = await editor.board()
        #expect(undone.polygons[p0] == old.polygons[p0] && undone.tracks.isLive(1) && undone.regions.isLive(2) && PcbDocument.samePrimitives(undone, old))
        #expect(await editor.needsRepour().isEmpty)
        _ = try await editor.redo()
        #expect(await editor.board().polygons[p0] == board.polygons[p0])
        _ = try await editor.undo()

        // Vertex drag: vertex 0 moves its closing copy too.
        let base = await editor.current
        let reshape = try BoardDelta.polygonVertexMoved(p0, vertex: 0, to: SchematicPoint(x: -100_000, y: -100_000), in: old)
        let shaped = Array(reshape.changedPolygons[0]!.outline)
        let corner = ShapeVertex(x: -100_000, y: -100_000)
        #expect(shaped.first == corner && shaped.last == corner && shaped[1] == outline[1])
        _ = try await editor.apply([PcbEdit.delta(reshape)], base: base.token, label: "Reshape")
        #expect(await editor.needsRepour().contains(p0))
        _ = try await editor.undo()

        // Remove: the polygon and its pieces, one undo step back.
        let removal = try BoardDelta.polygonRemoved(p0, in: old)
        _ = try await editor.apply([PcbEdit.delta(removal)], base: await editor.current.token, label: "Delete")
        let removed = await editor.board()
        #expect(removed.polygons[p0] == nil && !removed.tracks.isLive(1))
        _ = try await editor.undo()
        let restored = await editor.board()
        #expect(PcbDocument.samePrimitives(restored, old) && restored.polygons[p0] == old.polygons[p0])
        await project.close()
    }

    @Test func refusalsNameTheirReason() async throws {
        let (project, editor, file) = try await Self.open()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, board = opened.document.board, d = board.document
        let outline = Array(board.shapeOutlines[board.polygons[PolygonID(d, 0)!]!.outline])
        let cases: [(BoardDelta, String)] = [
            (try BoardDelta.polygonMoved(PolygonID(d, 1)!, by: 10, 0, in: board), "is locked"),
            (try BoardDelta.polygonRemoved(PolygonID(d, 2)!, in: board), "Split planes cannot be edited"),
            (try BoardDelta.polygonReshaped(PolygonID(d, 0)!, outline: Array(outline.prefix(2)), in: board), "at least three vertices"),
        ]
        for (delta, reason) in cases {
            #expect(delta.refusal(in: opened.document)?.contains(reason) == true, "\(reason): \(delta.refusal(in: opened.document) ?? "applied")")
        }
        // A translation keeps the arc; a vertex away from it reshapes.
        #expect(try BoardDelta.polygonMoved(PolygonID(d, 3)!, by: 10, 10, in: board).refusal(in: opened.document) == nil)
        #expect(try BoardDelta.polygonVertexMoved(PolygonID(d, 3)!, vertex: 2, to: SchematicPoint(x: 1_200_000, y: 1_000_000), in: board).refusal(in: opened.document) == nil)
        // A piece alone still refuses.
        #expect(BoardDelta(removed: [.init(.tracks, 1)]).refusal(in: opened.document)?.contains("piece of a polygon pour") == true)
        await project.close()
    }

    /// poly-handles P2: an edge moves parallel to itself by the pointer's offset across it; its corners slide along the neighbour
    /// edges' lines (a parallel neighbour: by the offset across), whole ticks, the closing copy following corner 0. A zero-length
    /// edge or a self-crossing outline refuses, for vertex drags too; an edge index past the corners throws.
    @Test func anEdgeMovesParallelToItself() async throws {
        let shapes = [
            Self.polygons[0],   // 0: the 200 x 100 mil rectangle, closing copy
            "|LAYER=TOP|NAME=T|VX0=0mil|VY0=0mil|VX1=300mil|VY1=0mil|VX2=250mil|VY2=100mil|VX3=50mil|VY3=100mil",   // 1: acute sides (slope 2)
            "|LAYER=TOP|NAME=C|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=200mil|VY2=0mil|VX3=200mil|VY3=100mil|VX4=0mil|VY4=100mil",   // 2: edges 0, 1 collinear
            "|LAYER=TOP|NAME=H|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=100mil|VY3=150mil|VX4=0mil|VY4=100mil",   // 3: a house
            Self.polygons[3],   // 4: an arc edge from vertex 0 to 1
        ]
        let document = try await PcbDocument(data: Self.fixture(polygons: shapes)), board = document.board
        func id(_ slot: UInt32) -> PolygonID { PolygonID(board.document, slot)! }
        func edge(_ slot: UInt32, _ k: Int, _ dx: Int64, _ dy: Int64) throws -> BoardDelta { try BoardDelta.polygonEdgeMoved(id(slot), edge: k, by: dx, dy, in: board) }
        func corners(_ delta: BoardDelta, _ slot: UInt32) -> [[Int64]] { BoardDelta.polygonCorners(delta.changedPolygons[slot]!.outline).map { [$0.x, $0.y] } }
        let rectangle = BoardDelta.polygonEdgeHandles(Array(board.shapeOutlines[board.polygons[id(0)]!.outline]))
        #expect(rectangle.map(\.edge) == [0, 1, 2, 3] && rectangle.map(\.point) == [.init(x: 1_000_000, y: 0), .init(x: 2_000_000, y: 500_000), .init(x: 1_000_000, y: 1_000_000), .init(x: 0, y: 500_000)])

        // A rectangle side out and in (perpendicular neighbours); the part along the edge is dropped.
        let out = try edge(0, 1, 300_000, 999)
        #expect(corners(out, 0) == [[0, 0], [2_300_000, 0], [2_300_000, 1_000_000], [0, 1_000_000]] && out.refusal(in: document) == nil)
        #expect(corners(try edge(0, 1, -300_000, 0), 0) == [[0, 0], [1_700_000, 0], [1_700_000, 1_000_000], [0, 1_000_000]])
        #expect(try edge(0, 0, 500_000, 0).isEmpty)
        // The closing copy follows corner 0.
        let left = Array(try edge(0, 3, -200_000, 5).changedPolygons[0]!.outline)
        #expect(left.count == 5 && left.first == ShapeVertex(x: -200_000, y: 0) && left.last == left.first && left[3] == ShapeVertex(x: -200_000, y: 1_000_000))
        // Acute neighbours: the corners slide along them, exact on ticks, half ticks rounded away from zero.
        #expect(corners(try edge(1, 0, 123_456, 100_000), 1) == [[50_000, 100_000], [2_950_000, 100_000], [2_500_000, 1_000_000], [500_000, 1_000_000]])
        #expect(corners(try edge(1, 0, 0, 33_333), 1) == [[16_667, 33_333], [2_983_334, 33_333], [2_500_000, 1_000_000], [500_000, 1_000_000]])
        // A collinear neighbour: that corner moves by the offset across.
        let collinear = try edge(2, 1, 77, -500_000)
        #expect(corners(collinear, 2) == [[0, 0], [1_000_000, -500_000], [2_000_000, -500_000], [2_000_000, 1_000_000], [0, 1_000_000]] && collinear.refusal(in: document) == nil)

        // Refusals: a zero-length edge (the bottom pushed onto the top), a self-crossing outline (the house's floor pushed through its
        // roof; a vertex dragged across the far side).
        #expect(try edge(0, 0, 0, 1_000_000).refusal(in: document) == "A polygon edge cannot have zero length.")
        #expect(try edge(3, 0, 0, 1_200_000).refusal(in: document) == "A polygon outline cannot cross itself.")
        #expect(try BoardDelta.polygonVertexMoved(id(0), vertex: 0, to: SchematicPoint(x: 3_000_000, y: 500_000), in: board).refusal(in: document) == "A polygon outline cannot cross itself.")
        #expect(throws: CommandError.self) { try edge(4, 4, 0, 10_000) }
    }

    /// pcb-arcs A2 (DF-1360, DF-1362): every edge takes a handle, an arc edge at its arc's midpoint (counter-clockwise and
    /// clockwise). A bulge drag keeps both ends, its sweep 4 atan(sagitta / half chord) from the offset across the chord; pushed
    /// onto the chord it is straight, past it it turns the other way. A straight edge next to an arc moves its corner on the arc by
    /// the offset across, the arc keeping its signed sweep on the new chord (the commit check passes). A nearly collinear neighbour
    /// slides its corner only up to its own length, beyond it the corner moves by the offset across.
    @Test func arcEdgesTakeHandlesBulgeAndFollowAnEdgeDrag() async throws {
        let shapes = [
            Self.polygons[3],   // 0: vertex 0 (0, 0) starts a CCW half circle about (50, 0) mil to vertex 1 (100, 0), bulging down
            "|LAYER=TOP|NAME=W|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0=0|EA0=180|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil",   // 1: clockwise, bulging up
            "|LAYER=TOP|NAME=N|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=210mil|VY2=1mil|VX3=210mil|VY3=100mil|VX4=0mil|VY4=100mil",   // 2: edge 1 nearly collinear with edge 0
            "|LAYER=TOP|NAME=O|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0.0002mil|R0=50mil|SA0=180|EA0=360|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil",   // 3: stored arc midpoint 2 ticks off the ideal
            "|LAYER=TOP|NAME=C|VX0=100mil|VY0=0mil|VX1=900mil|VY1=0mil|VX2=1000mil|VY2=100mil|VX3=1000mil|VY3=900mil|VX4=900mil|VY4=1000mil|VX5=100mil|VY5=1000mil|VX6=0mil|VY6=900mil|VX7=0mil|VY7=100mil",   // 4: octagon, 45 degree chamfers
        ]
        let document = try await PcbDocument(data: Self.fixture(polygons: shapes)), board = document.board
        func id(_ slot: UInt32) -> PolygonID { PolygonID(board.document, slot)! }
        func edge(_ slot: UInt32, _ k: Int, _ dx: Int64, _ dy: Int64) throws -> BoardDelta { try BoardDelta.polygonEdgeMoved(id(slot), edge: k, by: dx, dy, in: board) }
        func outline(_ delta: BoardDelta, _ slot: UInt32) -> [ShapeVertex] { delta.changedPolygons[slot]!.outline }
        func corners(_ o: [ShapeVertex]) -> [[Int64]] { BoardDelta.polygonCorners(o).map { [$0.x, $0.y] } }
        func near(_ p: ScenePoint?, _ x: Double, _ y: Double, _ ticks: Double = 1e-3) -> Bool { p.map { abs($0.x - x) <= ticks && abs($0.y - y) <= ticks } == true }
        func sweep(_ v: ShapeVertex, _ degrees: Double) -> Bool { BoardDelta.arcSweep(v).map { abs($0 - degrees) < 1e-6 } == true }
        let stored = Array(board.shapeOutlines[board.polygons[id(0)]!.outline]), cw = Array(board.shapeOutlines[board.polygons[id(1)]!.outline])

        // Handles: the arc's midpoint, then the straight edges' midpoints.
        let handles = BoardDelta.polygonEdgeHandles(stored)
        #expect(handles.map(\.edge) == [0, 1, 2, 3] && near(handles[0].point, 500_000, -500_000) && near(handles[1].point, 1_000_000, 500_000) && near(handles[3].point, 0, 500_000))
        #expect(near(BoardDelta.polygonEdgeHandles(cw).first?.point, 500_000, 500_000))

        // Bulges: 50 mil further out (sagitta 100 mil on the 50 mil half chord), 25 mil in, onto the chord, 20 mil past it.
        let out = outline(try edge(0, 0, 0, -500_000), 0)
        #expect(corners(out) == corners(stored) && sweep(out[0], 4 * atan(2.0) * 180 / .pi) && (out[0].centerX, out[0].centerY, out[0].radius) == (500_000, -375_000, 625_000))
        #expect(near(BoardDelta.polygonEdgeHandles(out).first?.point, 500_000, -1_000_000, 1) && Array(out[1...]) == Array(stored[1...]))
        #expect(try edge(0, 0, 0, -500_000).refusal(in: document) == nil)
        let inward = try edge(0, 0, 0, 250_000)
        #expect(sweep(outline(inward, 0)[0], 4 * atan(0.5) * 180 / .pi) && inward.refusal(in: document) == nil)
        let flat = try edge(0, 0, 0, 500_000)
        #expect(outline(flat, 0)[0] == ShapeVertex(x: 0, y: 0) && flat.refusal(in: document) == nil)
        #expect(sweep(outline(try edge(0, 0, 0, 700_000), 0)[0], -4 * atan(0.4) * 180 / .pi))
        #expect(sweep(outline(try edge(1, 0, 0, 500_000), 1)[0], -4 * atan(2.0) * 180 / .pi))
        #expect(try edge(0, 0, 123, 0).isEmpty)
        // A drop on the chord goes straight even when the stored midpoint is ticks off the ideal one (the grabbed point rules).
        let offIdeal = try edge(3, 0, 0, 499_998)
        #expect(outline(offIdeal, 3)[0] == ShapeVertex(x: 0, y: 0) && offIdeal.refusal(in: document) == nil)

        // Straight edges next to the arc: the corner on the arc moves by the offset across, the arc keeps its sweep (CCW and CW).
        let right = try edge(0, 1, 100_000, 7)
        let r = outline(right, 0)
        #expect(corners(r) == [[0, 0], [1_100_000, 0], [1_100_000, 1_000_000], [0, 1_000_000]] && sweep(r[0], 180) && (r[0].centerX, r[0].centerY, r[0].radius) == (550_000, 0, 550_000))
        #expect(right.refusal(in: document) == nil)
        let left = try edge(1, 3, -100_000, 0)
        let l = outline(left, 1)
        #expect(corners(l) == [[-100_000, 0], [1_000_000, 0], [1_000_000, 1_000_000], [-100_000, 1_000_000]] && sweep(l[0], -180) && (l[0].centerX, l[0].centerY, l[0].radius) == (450_000, 0, 550_000))
        #expect(left.refusal(in: document) == nil)

        // DF-1362: corner 1's neighbour (10 x 1 mil) is nearly collinear: a 0.5 mil drag slides it half its length, a 10 mil drag
        // moves it straight down instead of 100 mil along it.
        #expect(corners(outline(try edge(2, 0, 0, -5_000), 2))[1] == [1_950_000, -5_000])
        // A 45 degree chamfer neighbour keeps its exact slide even when longer than the neighbour edge (170 mil on a 141 mil edge).
        #expect(corners(outline(try edge(4, 0, 0, -1_200_000), 4)).prefix(2).map { $0 } == [[2_200_000, -1_200_000], [7_800_000, -1_200_000]])
        let spike = try edge(2, 0, 0, -100_000)
        #expect(corners(outline(spike, 2)) == [[0, -100_000], [2_000_000, -100_000], [2_100_000, 10_000], [2_100_000, 1_000_000], [0, 1_000_000]] && spike.refusal(in: document) == nil)
    }

    /// Altium often stores several closing copies of vertex 0, and accepts spikes: both are normal outlines to drag.
    @Test func doubleClosingCopiesFollowCornerZeroAndOldSpikesDoNotRefuse() async throws {
        let shapes = [
            "|LAYER=TOP|NAME=D|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil|VX5=0mil|VY5=0mil",
            "|LAYER=TOP|NAME=S|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=150mil|VY2=0mil|VX3=100mil|VY3=0mil|VX4=100mil|VY4=100mil|VX5=0mil|VY5=100mil",   // a spike at corner 2
        ]
        let document = try await PcbDocument(data: Self.fixture(polygons: shapes)), board = document.board
        func id(_ slot: UInt32) -> PolygonID { PolygonID(board.document, slot)! }
        func stored(_ delta: BoardDelta) -> [[Int64]] { delta.changedPolygons[0]!.outline.map { [$0.x, $0.y] } }
        #expect(BoardDelta.polygonCorners(Array(board.shapeOutlines[board.polygons[id(0)]!.outline])).count == 4)
        let corner1 = try BoardDelta.polygonVertexMoved(id(0), vertex: 1, to: SchematicPoint(x: 2_500_000, y: 0), in: board)
        #expect(corner1.refusal(in: document) == nil)
        let origin = try BoardDelta.polygonVertexMoved(id(0), vertex: 0, to: SchematicPoint(x: -100_000, y: 0), in: board)
        #expect(stored(origin) == [[-100_000, 0], [2_000_000, 0], [2_000_000, 1_000_000], [0, 1_000_000], [-100_000, 0], [-100_000, 0]])
        let out = try BoardDelta.polygonEdgeMoved(id(0), edge: 0, by: 0, -300_000, in: board)
        #expect(stored(out) == [[0, -300_000], [2_000_000, -300_000], [2_000_000, 1_000_000], [0, 1_000_000], [0, -300_000], [0, -300_000]] && out.refusal(in: document) == nil)
        let back = try BoardDelta.polygonEdgeMoved(id(0), edge: 2, by: 0, 200_000, in: board)
        #expect(stored(back).count == 6 && back.refusal(in: document) == nil)
        // The pre-existing spike (corner 2 doubles back over edge 1): a drag of corner 3 along the spike refuses new and old alike, so it goes through.
        let spiked = try BoardDelta.polygonVertexMoved(id(1), vertex: 3, to: SchematicPoint(x: 900_000, y: 0), in: board)
        let oldCorners = Array(BoardDelta.polygonCorners(Array(board.shapeOutlines[board.polygons[id(1)]!.outline])))
        #expect(BoardDelta.outlineRefusal(Array(BoardDelta.polygonCorners(spiked.changedPolygons[1]!.outline)), changed: [3]) != nil)
        #expect(BoardDelta.outlineRefusal(oldCorners, changed: [3]) != nil)
        #expect(spiked.refusal(in: document) == nil)
    }

    /// DF-1440 (1): a corner dragged or inserted onto a neighbour corner (corner 0 too, whose closing copy `polygonCorners` would
    /// drop) gives an empty delta: the drag is dropped. Built by hand, the same outline still refuses as a zero-length edge.
    @Test func aCornerDroppedOnANeighbourIsDropped() async throws {
        let shapes = [
            "|LAYER=TOP|NAME=R|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil",
            "|LAYER=TOP|NAME=O|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil",
        ]
        let document = try await PcbDocument(data: Self.fixture(polygons: shapes)), board = document.board
        for slot in [UInt32(0), 1] {
            let id = PolygonID(board.document, slot)!
            #expect(try BoardDelta.polygonVertexMoved(id, vertex: 3, to: SchematicPoint(x: 0, y: 0), in: board).isEmpty)
            #expect(try BoardDelta.polygonVertexMoved(id, vertex: 1, to: SchematicPoint(x: 2_000_000, y: 1_000_000), in: board).isEmpty)
            #expect(try BoardDelta.polygonVertexInserted(id, edge: 3, at: SchematicPoint(x: 0, y: 0), in: board).isEmpty)
            #expect(try BoardDelta.polygonVertexInserted(id, edge: 0, at: SchematicPoint(x: 2_000_000, y: 0), in: board).isEmpty)
            var outline = Array(board.shapeOutlines[board.polygons[id]!.outline])
            outline[3].y = 0
            #expect(try BoardDelta.polygonReshaped(id, outline: outline, in: board).refusal(in: document) == "A polygon edge cannot have zero length.")
        }
    }

    /// DF-1251: a corner inserted on a straight edge (before the closing copy on the last edge) or removed (corner 0: the closing
    /// copy follows the new corner 0) passes the edit refusal; an arc edge's insert or corner, a removal below three corners and an
    /// insert that crosses the outline refuse; a count change made without the helpers next to an arc edge refuses too.
    @Test func cornersAreInsertedAndRemoved() async throws {
        let document = try await PcbDocument(data: Self.fixture()), board = document.board
        func id(_ slot: UInt32) -> PolygonID { PolygonID(board.document, slot)! }
        func stored(_ delta: BoardDelta, _ slot: UInt32 = 0) -> [[Int64]] { delta.changedPolygons[slot]!.outline.map { [$0.x, $0.y] } }
        func insert(_ slot: UInt32, _ edge: Int, _ x: Int64, _ y: Int64) throws -> BoardDelta {
            try BoardDelta.polygonVertexInserted(id(slot), edge: edge, at: SchematicPoint(x: x, y: y), in: board)
        }
        func remove(_ slot: UInt32, _ k: Int) throws -> BoardDelta { try BoardDelta.polygonVertexRemoved(id(slot), vertex: k, in: board) }
        let out = try insert(0, 1, 2_500_000, 500_000)
        #expect(stored(out) == [[0, 0], [2_000_000, 0], [2_500_000, 500_000], [2_000_000, 1_000_000], [0, 1_000_000], [0, 0]] && out.refusal(in: document) == nil)
        #expect(out.removed == BoardDelta.pieces(ofPolygon: 0, in: board))
        #expect(stored(try insert(0, 3, -500_000, 500_000)) == [[0, 0], [2_000_000, 0], [2_000_000, 1_000_000], [0, 1_000_000], [-500_000, 500_000], [0, 0]])
        let corner2 = try remove(0, 2)
        #expect(stored(corner2) == [[0, 0], [2_000_000, 0], [0, 1_000_000], [0, 0]] && corner2.refusal(in: document) == nil)
        let corner0 = try remove(0, 0)
        #expect(stored(corner0) == [[2_000_000, 0], [2_000_000, 1_000_000], [0, 1_000_000], [2_000_000, 0]] && corner0.refusal(in: document) == nil)
        // Refusals.
        let three = "A polygon outline needs at least three vertices."
        #expect(throws: CommandError.invalidArgument(three)) { try remove(1, 0) }
        #expect(try insert(0, 0, 1_000_000, 1_500_000).refusal(in: document) == "A polygon outline cannot cross itself.")
        // Next to the arc edge (corner 2 removed, a corner on edge 1 inserted) is fine.
        #expect(try remove(3, 2).refusal(in: document) == nil && insert(3, 1, 1_500_000, 500_000).refusal(in: document) == nil)
        // pcb-arcs A1: a count change made without the helpers that leaves an arc off its end corner refuses.
        var withoutArcEnd = Array(board.shapeOutlines[board.polygons[id(3)]!.outline])
        withoutArcEnd.remove(at: 1)
        #expect(try BoardDelta.polygonReshaped(id(3), outline: withoutArcEnd, in: board).refusal(in: document) == BoardDelta.inconsistentArcRefusal)
    }

    /// pcb-arcs A1 (DF-1251): polygon 3's arc edge (vertex 0 at 180 degrees on a 50 mil circle about (50, 0) mil, counter-clockwise
    /// to vertex 1 at 360) edited. A drag of its end corner keeps the 180-degree sweep (centre and radius from the new chord); a
    /// corner inserted on it splits it on its circle at the press (the drag then moves the new corner, both halves keeping their
    /// sweep); removing that corner merges the halves back exactly; removing a corner of the arc leaves a straight edge. Each passes
    /// the commit check; a hand-built arc off its circle refuses.
    @Test func arcEdgesAreDraggedSplitMergedAndStraightened() async throws {
        let document = try await PcbDocument(data: Self.fixture()), board = document.board, p3 = PolygonID(board.document, 3)!
        let stored = Array(board.shapeOutlines[board.polygons[p3]!.outline])
        func arc(_ x: Int64, _ y: Int64, c: (Int64, Int64), r: Int64, _ sa: Double, _ ea: Double) -> ShapeVertex {
            ShapeVertex(x: x, y: y, isArc: true, centerX: c.0, centerY: c.1, radius: r, startAngle: sa, endAngle: ea)
        }
        // Ticks exact, angles to 1e-9 degree (atan2 in degrees).
        func same(_ a: ShapeVertex?, _ b: ShapeVertex) -> Bool {
            guard let a else { return false }
            return (a.x, a.y, a.isArc, a.centerX, a.centerY, a.radius) == (b.x, b.y, b.isArc, b.centerX, b.centerY, b.radius) && abs(a.startAngle - b.startAngle) < 1e-9 && abs(a.endAngle - b.endAngle) < 1e-9
        }
        #expect(stored[0] == arc(0, 0, c: (500_000, 0), r: 500_000, 180, 360) && BoardDelta.arcSweep(stored[0]) == 180 && BoardDelta.arcSweep(stored[1]) == nil)

        // The end corner dragged 100 mil right: a half circle on the 200 mil chord.
        let drag = try BoardDelta.polygonVertexMoved(p3, vertex: 1, to: SchematicPoint(x: 2_000_000, y: 0), in: board)
        let dragged = drag.changedPolygons[3]!.outline
        #expect(same(dragged[0], arc(0, 0, c: (1_000_000, 0), r: 1_000_000, 180, 0)) && dragged[1] == ShapeVertex(x: 2_000_000, y: 0) && Array(dragged[2...]) == Array(stored[2...]))
        #expect(drag.refusal(in: document) == nil)
        // A clockwise arc keeps its turn: vertex 0 sits at the stored end angle.
        let cw = arc(0, 0, c: (500_000, 0), r: 500_000, 0, 180)
        #expect(BoardDelta.arcSweep(cw) == -180 && same(BoardDelta.arcVertex(from: (0, 0), to: (2_000_000, 0), sweep: -180), arc(0, 0, c: (1_000_000, 0), r: 1_000_000, 0, 180)))
        #expect(same(BoardDelta.arcVertex(from: (0, 0), to: (1_000_000, 0), sweep: 90), arc(0, 0, c: (500_000, 500_000), r: 707_107, 225, 315)))
        #expect(BoardDelta.arcVertex(from: (0, 0), to: (0, 0), sweep: 90) == nil && BoardDelta.arcVertex(from: (0, 0), to: (10, 0), sweep: 360) == nil)

        // A corner inserted at the arc's bottom (the press), then not moved: two quarter arcs on the same circle.
        let split = try BoardDelta.polygonVertexInserted(p3, edge: 0, at: SchematicPoint(x: 500_000, y: -500_000), in: board)
        let halves = split.changedPolygons[3]!.outline
        #expect(same(halves[0], arc(0, 0, c: (500_000, 0), r: 500_000, 180, 270)) && same(halves[1], arc(500_000, -500_000, c: (500_000, 0), r: 500_000, 270, 360)))
        #expect(Array(halves[2...]) == Array(stored[1...]) && split.refusal(in: document) == nil)
        // The press projects on the circle; the insert drag moves the new corner, each half keeping its quarter sweep.
        let pressed = try BoardDelta.polygonVertexInserted(p3, edge: 0, at: SchematicPoint(x: 500_000, y: -500_000), press: SchematicPoint(x: 500_000, y: -400_000), in: board)
        #expect(pressed.changedPolygons[3]!.outline == halves)
        let pulled = try BoardDelta.polygonVertexInserted(p3, edge: 0, at: SchematicPoint(x: 500_000, y: -1_000_000), press: SchematicPoint(x: 500_000, y: -500_000), in: board)
        let p = pulled.changedPolygons[3]!.outline
        #expect(p[1].x == 500_000 && p[1].y == -1_000_000 && BoardDelta.arcSweep(p[0]).map { abs($0 - 90) < 0.01 } == true && BoardDelta.arcSweep(p[1]).map { abs($0 - 90) < 0.01 } == true)
        #expect(pulled.refusal(in: document) == nil)
        // The new corner removed again: the halves merge back into the stored arc exactly.
        let splitBoard = try split.applied(to: board).board
        let merged = try BoardDelta.polygonVertexRemoved(p3, vertex: 1, in: splitBoard)
        #expect(merged.changedPolygons[3]!.outline == stored)
        // A corner of the arc removed: the edge from the corner before to the corner after is straight.
        let straightened = try BoardDelta.polygonVertexRemoved(p3, vertex: 1, in: board).changedPolygons[3]!.outline
        #expect(straightened == [ShapeVertex(x: 0, y: 0), stored[2], stored[3]])
        let start = try BoardDelta.polygonVertexRemoved(p3, vertex: 0, in: board)
        #expect(start.changedPolygons[3]!.outline == Array(stored[1...]) && start.refusal(in: document) == nil)
        // A hand-built arc off its circle refuses.
        var off = stored
        off[0].radius = 400_000
        #expect(try BoardDelta.polygonReshaped(p3, outline: off, in: board).refusal(in: document) == BoardDelta.inconsistentArcRefusal)
    }

    /// DF-1440 (2): Altium's closing copy is vertex 0 with KIND 0 and vertex 0's arc fields (corpus: 23 of 23 arc polygons); it keeps
    /// that form when vertex 0 changes (an arc recomputed, a new corner 0 that starts an arc). A copy of another form follows x/y only.
    @Test func closingCopiesKeepTheirForm() async throws {
        let shapes = [
            // 0: vertex 0 starts the arc, its copy holds its arc fields at KIND 0.
            "|LAYER=TOP|NAME=A|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0=180|EA0=360|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil|CX4=50mil|CY4=0mil|R4=50mil|SA4=180|EA4=360",
            // 1: vertex 1 starts the arc; the copy is a plain vertex 0.
            "|LAYER=TOP|NAME=B|VX0=0mil|VY0=100mil|VX1=0mil|VY1=0mil|KIND1=1|CX1=50mil|CY1=0mil|R1=50mil|SA1=180|EA1=360|VX2=100mil|VY2=0mil|VX3=100mil|VY3=100mil|VX4=0mil|VY4=100mil",
        ]
        let document = try await PcbDocument(data: Self.fixture(polygons: shapes)), board = document.board
        func id(_ slot: UInt32) -> PolygonID { PolygonID(board.document, slot)! }
        func copy(of v: ShapeVertex) -> ShapeVertex { var c = v; c.isArc = false; return c }
        let dragged = try BoardDelta.polygonVertexMoved(id(0), vertex: 1, to: SchematicPoint(x: 2_000_000, y: 0), in: board).changedPolygons[0]!.outline
        #expect(dragged.count == 5 && dragged[0].centerX == 1_000_000 && dragged[4] == copy(of: dragged[0]))
        let removed = try BoardDelta.polygonVertexRemoved(id(1), vertex: 0, in: board)
        let o = removed.changedPolygons[1]!.outline
        #expect(o.count == 4 && o[0].isArc && o[3] == copy(of: o[0]) && removed.refusal(in: document) == nil)
    }

    /// DF-1251, on the archive: a count change applies with the vertex-count gate off (the commit check skips it, no recovery
    /// snapshot, the save refuses with the sentence); with it on it passes the commit check and saves, the reopened outline as drawn.
    @Test func aVertexCountChangeSavesOnlyWithItsGate() async throws {
        let data = Self.fixture()
        let off = try await PcbDocument.$savesPolygonVertexCounts.withValue(false) { try await PcbDocument(data: data) }, board = off.board, p0 = PolygonID(board.document, 0)!
        let delta = try BoardDelta.polygonVertexInserted(p0, edge: 1, at: SchematicPoint(x: 2_500_000, y: 500_000), in: board)
        var edited = off
        edited.board = try delta.applied(to: board).board
        let archive = PcbConstraintArchive(document: board.document)
        #expect(edited.polygonEditBlocker == PcbDocument.polygonVertexCountRefusal && archive.recoveryUnavailable(edited))
        try PcbConstraintArchive.checked(edited)
        await #expect(throws: PcbWriteError.unsupported(PcbDocument.polygonVertexCountRefusal)) { _ = try await archive.savedData(edited) }

        let on = try await PcbDocument.$savesPolygonVertexCounts.withValue(true) { try await PcbDocument(data: data) }, q0 = PolygonID(on.board.document, 0)!
        for change in [try BoardDelta.polygonVertexInserted(q0, edge: 1, at: SchematicPoint(x: 2_500_000, y: 500_000), in: on.board),
                       try BoardDelta.polygonVertexRemoved(q0, vertex: 0, in: on.board)] {
            var saved = on
            saved.board = try change.applied(to: on.board).board
            #expect(saved.polygonEditBlocker == nil)
            try PcbConstraintArchive.checked(saved)
            let reopened = try await PcbDocument(data: try await PcbConstraintArchive(document: on.board.document).savedData(saved)).board
            #expect(Array(reopened.shapeOutlines[reopened.polygons[PolygonID(reopened.document, 0)!]!.outline]) == change.changedPolygons[0]!.outline)
        }
    }

    /// DF-1381, C2b gate off, on the archive (a session open cannot take the task-local): a polygon move passes the commit check
    /// (skipped while the blocker stands), has no recovery snapshot, and its save refuses with `polygonEditRefusal`; an edit on top
    /// of it commits too (the ponytail in `checked`); the version before it (the undo target) is clean and saves.
    @Test func gateOffRefusesAMovedPolygonOnlyAtSave() async throws {
        let data = Self.fixture()
        let off = try await PcbDocument.$savesPolygonEdits.withValue(false) { try await PcbDocument(data: data) }, old = off.board, p0 = PolygonID(old.document, 0)!
        let archive = PcbConstraintArchive(document: old.document)
        var moved = off
        moved.board = try BoardDelta.polygonMoved(p0, by: 12_345_678, -20_000, in: old).applied(to: old).board
        #expect(moved.polygonEditBlocker == PcbDocument.polygonEditRefusal && archive.recoveryUnavailable(moved))
        try PcbConstraintArchive.checked(moved)
        await #expect(throws: PcbWriteError.unsupported(PcbDocument.polygonEditRefusal)) { _ = try await archive.savedData(moved) }
        var again = moved
        again.board = try BoardDelta.polygonMoved(p0, by: 1_000, 0, in: moved.board).applied(to: moved.board).board
        try PcbConstraintArchive.checked(again)
        #expect(again.polygonEditBlocker == PcbDocument.polygonEditRefusal)
        #expect(off.polygonEditBlocker == nil && !archive.recoveryUnavailable(off))
        _ = try await archive.savedData(off)
    }

    /// pcb-arcs A1, on the archive: an arc polygon stored as Altium does (every vertex KIND VX VY CX CY SA EA R, angles in the Delphi
    /// real form, the closing copy vertex 0 at KIND 0) with its arc reshaped five ways (its end corner dragged, a corner inserted on
    /// it and dragged, its end corner removed, a bulge drag, the edge into its start dragged). With `savesPolygonArcEdits` off each applies and the save refuses with the sentence
    /// (a drag away from the arc saves); with it on (the default) each saves and reopens as drawn.
    @Test func reshapedArcsSaveOnlyWithTheirGate() async throws {
        func vertex(_ i: Int, _ kind: Int, _ x: Int, _ y: Int, _ cx: Int = 0, _ cy: Int = 0, _ sa: String = " 0.00000000000000E+0000", _ ea: String = " 0.00000000000000E+0000", _ r: Int = 0) -> String {
            "|KIND\(i)=\(kind)|VX\(i)=\(x)mil|VY\(i)=\(y)mil|CX\(i)=\(cx)mil|CY\(i)=\(cy)mil|SA\(i)=\(sa)|EA\(i)=\(ea)|R\(i)=\(r)mil"
        }
        let (sa, ea) = (" 1.80000000000000E+0002", " 3.60000000000000E+0002")
        var polygons = Self.polygons
        polygons[3] = "|LAYER=TOP|NAME=A" + vertex(0, 1, 0, 0, 50, 0, sa, ea, 50) + vertex(1, 0, 100, 0) + vertex(2, 0, 100, 100) + vertex(3, 0, 0, 100) + vertex(4, 0, 0, 0, 50, 0, sa, ea, 50)
        let data = Self.fixture(polygons: polygons)
        func edits(_ board: Board) throws -> [BoardDelta] {
            let p3 = PolygonID(board.document, 3)!
            return [try BoardDelta.polygonVertexMoved(p3, vertex: 1, to: SchematicPoint(x: 1_500_000, y: -123_457), in: board),
                    try BoardDelta.polygonVertexInserted(p3, edge: 0, at: SchematicPoint(x: 400_000, y: -700_000), press: SchematicPoint(x: 500_000, y: -500_000), in: board),
                    try BoardDelta.polygonVertexRemoved(p3, vertex: 1, in: board),
                    // pcb-arcs A2: a bulge drag of the arc, and the straight edge into corner 0 dragged (the closing copy follows).
                    try BoardDelta.polygonEdgeMoved(p3, edge: 0, by: 0, -200_000, in: board),
                    try BoardDelta.polygonEdgeMoved(p3, edge: 3, by: -100_000, 0, in: board)]
        }
        let off = try await PcbDocument.$savesPolygonArcEdits.withValue(false) { try await PcbDocument(data: data) }, archive = PcbConstraintArchive(document: off.board.document)
        #expect(off.board.shapeOutlines[off.board.polygons[PolygonID(off.board.document, 3)!]!.outline].first?.startAngle == 180)
        for change in try edits(off.board) {
            var edited = off
            edited.board = try change.applied(to: off.board).board
            #expect(change.refusal(in: off) == nil && edited.polygonEditBlocker == PcbDocument.polygonArcEditRefusal)
            await #expect(throws: PcbWriteError.unsupported(PcbDocument.polygonArcEditRefusal)) { _ = try await archive.savedData(edited) }
        }
        var away = off
        away.board = try BoardDelta.polygonVertexMoved(PolygonID(off.board.document, 3)!, vertex: 2, to: SchematicPoint(x: 1_200_000, y: 1_100_000), in: off.board).applied(to: off.board).board
        #expect(away.polygonEditBlocker == nil)
        _ = try await archive.savedData(away)

        let on = try await PcbDocument(data: data)
        for change in try edits(on.board) {
            var saved = on
            saved.board = try change.applied(to: on.board).board
            #expect(saved.polygonEditBlocker == nil)
            try PcbConstraintArchive.checked(saved)
            let reopened = try await PcbDocument(data: try await PcbConstraintArchive(document: on.board.document).savedData(saved)).board
            #expect(Array(reopened.shapeOutlines[reopened.polygons[PolygonID(reopened.document, 3)!]!.outline]) == change.changedPolygons[3]!.outline)
        }
    }

    /// A touch at a repeated corner position (keyhole, doubled closing copy, duplicate consecutive corner) is not a crossing; a real
    /// crossing on the same outlines still refuses.
    @Test func repeatedCornersAreNotCrossings() {
        func pts(_ xy: [(Int64, Int64)]) -> [ShapeVertex] { xy.map { ShapeVertex(x: $0.0, y: $0.1) } }
        let crossing = "A polygon outline cannot cross itself."
        let keyhole: [(Int64, Int64)] = [(0, 0), (10, 10), (20, 10), (20, 20), (10, 10), (0, 30)]
        func withCorner(_ xy: [(Int64, Int64)], _ k: Int, _ to: (Int64, Int64)) -> [ShapeVertex] { var c = xy; c[k] = to; return pts(c) }
        #expect(BoardDelta.outlineRefusal(withCorner(keyhole, 2, (25, 10)), changed: [2]) == nil)
        #expect(BoardDelta.outlineRefusal(withCorner(keyhole, 2, (-5, 10)), changed: [2]) == crossing)
        let doubled: [(Int64, Int64)] = [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0), (0, 0)]
        #expect(BoardDelta.outlineRefusal(withCorner(doubled, 1, (120, 0)), changed: [1]) == nil)
        #expect(BoardDelta.outlineRefusal(withCorner(doubled, 1, (100, 150)), changed: [1]) == crossing)
        let duplicate: [(Int64, Int64)] = [(0, 0), (100, 0), (100, 0), (100, 100), (0, 100)]
        #expect(BoardDelta.outlineRefusal(withCorner(duplicate, 3, (120, 100)), changed: [3]) == nil)
        #expect(BoardDelta.outlineRefusal(withCorner(duplicate, 3, (-50, 50)), changed: [3]) == crossing)
    }

    /// Window close and Quit flush the recovery store first: a polygon deletion saves (gate on since 2026-11-20), so the flush keeps a
    /// snapshot that holds it. With the gate off the deletion has no snapshot and the flush must not throw (archive-level check
    /// `aVertexCountChangeSavesOnlyWithItsGate`: `recoveryUnavailable`; a session open cannot take the task-local).
    @Test func recoveryFlushWithAPolygonEditDoesNotFail() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-polygon-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let streams = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12)), ("Polygons6/Header", le(Self.polygons.count))]
        let file = folder.appending(path: "Board.PcbDoc")
        try PcbPrimitiveFixture.board(streams: streams, polygons: Self.polygons, headers: true, maskEntry: false).write(to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        var track = try #require(board.tracks[TrackID(board.document, 0)!])
        track.startX += 10_000; track.endX += 10_000
        _ = try await editor.apply([PcbEdit.delta(BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(track)]))], base: opened.token, label: "Track")
        try await recovery.flush()
        #expect(try await recovery.candidates().count == 1)
        let removal = try BoardDelta.polygonRemoved(PolygonID(board.document, 0)!, in: board)
        _ = try await editor.apply([PcbEdit.delta(removal)], base: await editor.current.token, label: "Delete")
        try await recovery.flush()
        #expect(try await recovery.candidates().count == 1)
        await project.close()
    }

    /// The owner's boards store Connections6 records: the session saves a polygon move (pieces removed), the stream byte for byte.
    @Test func connections6BoardSavesAMovedPolygon() async throws {
        let connection = PcbPrimitiveFixture.connection(net: 0, polygon: 0, from: (0, 0), to: (1_000_000, 0))
        let (project, editor, file) = try await Self.open([("Connections6/Data", connection)])
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, board = opened.document.board
        let move = try BoardDelta.polygonMoved(PolygonID(board.document, 0)!, by: 100_000, 0, in: board)
        #expect(move.refusal(in: opened.document) == nil)
        _ = try await editor.apply([PcbEdit.delta(move)], base: opened.token, label: "Move")
        try await editor.save()
        await project.close()
        let saved = try await PcbDocument(data: try Data(contentsOf: file))
        #expect(!Self.records(saved, "Connections6/Data").isEmpty && Self.records(saved, "Connections6/Data") == Self.records(opened.document, "Connections6/Data"))
        #expect(BoardDelta.pieces(ofPolygon: 0, in: saved.board).isEmpty && saved.board.tracks.count == board.tracks.count - 1)
    }

    static func records(_ d: PcbDocument, _ path: String) -> [Data] {
        guard let s = d.source.stream(path) else { return [] }
        return s.records.map { Data(s.bytes[s.bytes.startIndex + $0.lowerBound..<s.bytes.startIndex + $0.upperBound]) }
    }
    /// The `open` board's bytes: no mask entry naming Track(4), so Track(1), polygon 0's track piece, can be removed at save.
    static func fixture(polygons: [String] = Self.polygons, extra: [(path: String, bytes: [UInt8])] = [], maskEntry: Bool = false) -> Data {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let streams = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12)), ("Polygons6/Header", le(polygons.count))] + extra
        return PcbPrimitiveFixture.board(streams: streams, polygons: polygons, headers: true, maskEntry: maskEntry)
    }

    /// DF-1381, C2b gate on: a polygon move or reshape whose pour-piece removal the writer refuses (here a `SharedUnion` stream names
    /// primitives; a mask side table entry is renumbered since B1838) is refused at commit (`PcbEditingSession.checked`) with the writer's sentence; nothing
    /// applies in memory (the version, the polygon and its pieces stay).
    @Test func aPolygonEditTheWriterRefusesIsRefusedAtCommit() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-polygon-mask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc")
        let union = Array("|UNIONINDEX=1|PRIMITIVEINDEX=3".utf8) + [0]
        try Self.fixture(extra: [("SharedUnion/Header", [1, 0, 0, 0]), ("SharedUnion/Data", [UInt8(union.count), 0, 0, 0] + union)]).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, old = opened.document.board, p0 = PolygonID(old.document, 0)!
        #expect(opened.document.polygonEditBlocker == nil)
        let edits = [try BoardDelta.polygonMoved(p0, by: 1_000_000, -20_000, in: old),
                     try BoardDelta.polygonVertexMoved(p0, vertex: 2, to: SchematicPoint(x: 30_000_000, y: 25_000_000), in: old)]
        for edit in edits {
            var message = ""
            do { _ = try await editor.apply([PcbEdit.delta(edit)], base: opened.token, label: "Move") } catch { message = "\(error)" }
            #expect(message.contains("Removing a track is not saved yet: SharedUnion/Data names primitives"), "\(message)")
            let board = await editor.board()
            #expect(PcbDocument.samePrimitives(board, old) && board.polygons[p0] == old.polygons[p0] && board.tracks.isLive(1))
        }
        await project.close()
    }
    /// The board read with the C2b gate on: `PcbDocument.savesPolygonEditsAtOpen` keeps it for every version and detached run.
    /// ponytail: the session's own open reads the file in a task without the test's task-local, so these checks run on the
    /// archive (`checked`, `recoveryUnavailable`, `savedData`: what the commit, the recovery snapshot and the save call).
    static func gateOn(_ data: Data) async throws -> PcbDocument {
        try await PcbDocument.$savesPolygonEdits.withValue(true) { try await PcbDocument.$savesPolygonRemovals.withValue(true) { try await PcbDocument(data: data) } }
    }

    /// pcb-copper C2b, on the archive (`checked`, `recoveryUnavailable`, `savedData`: what the commit, the recovery snapshot and
    /// the save call): a move (coordinates resized, `POURED=FALSE` where stored, Track(1) and Region(2) with its twin
    /// removed) passes the commit check, has a recovery snapshot, saves (`savedData`: the writer, `verifyPreservedStreams` and
    /// the reopen check) and reopens equal, every other record byte for byte; a reshape of the saved polygon saves; so does a
    /// removal (DF-1253).
    @Test func gateOnSavesAMovedThenReshapedPolygon() async throws {
        var polygons = Self.polygons
        polygons[0] += "|POURED=TRUE"
        let source = try await PcbDocument(data: Self.fixture(polygons: polygons)), old = source.board, p0 = PolygonID(old.document, 0)!
        let archive = PcbConstraintArchive(document: old.document)
        let outline = Array(old.shapeOutlines[old.polygons[p0]!.outline])
        var moved = source
        moved.board = try BoardDelta.polygonMoved(p0, by: 12_345_678, -20_000, in: old).applied(to: old).board
        #expect(moved.polygonEditBlocker == nil && !archive.recoveryUnavailable(moved))
        try PcbConstraintArchive.checked(moved)
        let saved = try await Self.gateOn(try await archive.savedData(moved)), b = saved.board
        #expect(Array(b.shapeOutlines[b.polygons[PolygonID(b.document, 0)!]!.outline]) == outline.map { var v = $0; v.x += 12_345_678; v.y -= 20_000; return v })
        #expect(BoardDelta.pieces(ofPolygon: 0, in: b).isEmpty && b.tracks.count == old.tracks.count - 1
                && b.regions.count == old.regions.count - 1 && b.shapeBasedRegions.count == old.shapeBasedRegions.count - 1)
        let before = Self.records(source, "Polygons6/Data"), after = Self.records(saved, "Polygons6/Data")
        #expect(after.count == before.count && Array(after.dropFirst()) == Array(before.dropFirst()))
        let record = String(decoding: after[0], as: UTF8.self)
        #expect(record.contains("|POURED=FALSE") && record.contains("|VX0=1234.5678mil|VY0=-2mil|"), "\(record)")
        var tracks = Self.records(source, "Tracks6/Data")
        tracks.remove(at: 1)
        #expect(Self.records(saved, "Tracks6/Data") == tracks)
        #expect(Self.records(saved, "Pads6/Data") == Self.records(source, "Pads6/Data") && Self.records(saved, "Nets6/Data") == Self.records(source, "Nets6/Data"))

        // The saved polygon (no pieces left) reshapes: vertex 2 only.
        let reshape = try BoardDelta.polygonVertexMoved(PolygonID(b.document, 0)!, vertex: 2, to: SchematicPoint(x: 30_000_000, y: 25_000_000), in: b)
        var reshaped = saved
        reshaped.board = try reshape.applied(to: b).board
        let again = try await PcbDocument(data: try await PcbConstraintArchive(document: b.document).savedData(reshaped)).board
        #expect(Array(again.shapeOutlines[again.polygons[PolygonID(again.document, 0)!]!.outline]) == reshape.changedPolygons[0]!.outline)

        // DF-1253: a removal saves (its record dropped, the later ones byte for byte: no piece names them) with a recovery snapshot.
        var removed = saved
        removed.board = try BoardDelta.polygonRemoved(PolygonID(b.document, 0)!, in: b).applied(to: b).board
        #expect(removed.polygonEditBlocker == nil && !PcbConstraintArchive(document: b.document).recoveryUnavailable(removed))
        try PcbConstraintArchive.checked(removed)
        let gone = try await PcbDocument(data: try await PcbConstraintArchive(document: b.document).savedData(removed))
        #expect(gone.board.polygons.count == b.polygons.count - 1 && Self.records(gone, "Polygons6/Data") == Array(Self.records(saved, "Polygons6/Data").dropFirst()))
        #expect(Self.records(gone, "Tracks6/Data") == Self.records(saved, "Tracks6/Data") && Self.records(gone, "Regions6/Data") == Self.records(saved, "Regions6/Data"))
    }

    /// DF-1254: every gate is on by default, so a board opened plainly has its recovery snapshot for a polygon move, and the
    /// snapshot's bytes reopen with the move.
    @Test func defaultGatesGiveAMovedPolygonItsRecoverySnapshot() async throws {
        let source = try await PcbDocument(data: Self.fixture(polygons: Self.polygons)), old = source.board, p0 = PolygonID(old.document, 0)!
        let archive = PcbConstraintArchive(document: old.document)
        var moved = source
        moved.board = try BoardDelta.polygonMoved(p0, by: 12_345_678, -20_000, in: old).applied(to: old).board
        #expect(moved.polygonEditBlocker == nil && !archive.recoveryUnavailable(moved))
        let b = try await PcbDocument(data: try await archive.savedData(moved)).board
        #expect(b.shapeOutlines[b.polygons[PolygonID(b.document, 0)!]!.outline].first?.x == old.shapeOutlines[old.polygons[p0]!.outline].first.map { $0.x + 12_345_678 })
    }

    /// DF-1253, gate on: polygon 0 deleted with its pieces (Track(1), Region(2) and its twin) saves from the opened board.
    @Test func gateOnSavesADeletedPolygonWithItsPieces() async throws {
        let source = try await Self.gateOn(Self.fixture(polygons: Self.polygons)), old = source.board
        var removed = source
        removed.board = try BoardDelta.polygonRemoved(PolygonID(old.document, 0)!, in: old).applied(to: old).board
        try PcbConstraintArchive.checked(removed)
        let b = try await PcbDocument(data: try await PcbConstraintArchive(document: old.document).savedData(removed)).board
        #expect(b.polygons.count == 3 && b.tracks.count == old.tracks.count - 1 && b.regions.count == old.regions.count - 1
                && b.shapeBasedRegions.count == old.shapeBasedRegions.count - 1 && BoardDelta.pieces(ofPolygon: 0, in: b).isEmpty)
    }
}
