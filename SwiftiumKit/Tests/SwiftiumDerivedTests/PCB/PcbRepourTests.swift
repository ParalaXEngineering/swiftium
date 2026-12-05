import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// `PcbRepour.needsRepour`: copper changed since the file was opened, next to a pour on its layer (the outline's box grown by the
/// largest Clearance gap), is listed once per pour; a pour's own pieces and shelved pours are not.
@Suite struct PcbRepourTests {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
    static let side: Int64 = 1_000_000

    static func track(x: Int64, y: Int64 = 500_000, layer: PcbLayer = top, polygon: PolygonID? = nil) -> Track {
        Track(header: PrimitiveHeader(layer: layer, polygon: polygon), startX: x, startY: y, endX: x + 100, endY: y, width: 10)
    }

    /// A pour "P" on `layer` over 0...side, plus the tracks it is given.
    static func board(pourLayer: PcbLayer = top, shelved: Bool = false, tracks: [Track]) -> (board: Board, pour: PolygonID) {
        var board = Board()
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), ShapeVertex(x: side, y: 0), ShapeVertex(x: side, y: side), ShapeVertex(x: 0, y: side)])
        let pour = board.polygons.append(Polygon(layer: pourLayer, net: nil, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: shelved, outline: outline))
        for t in tracks { board.tracks.append(t) }
        return (board, pour)
    }

    static func edited(_ board: Board, track slot: UInt32, _ change: (inout Track) -> Void) throws -> Board {
        var next = board, id = TrackID(board.document, slot)!, row = try #require(board.tracks[id])
        change(&row)
        try next.tracks.update(id, to: row)
        return next
    }

    static func clearance(_ gap: String) -> PcbRules {
        var rule = PcbRules.Rule(index: 1, kind: "Clearance", category: .electrical, name: "C", enabled: true, priority: 1, comment: "", scope1: "All", scope2: "All", constraints: [], raw: [])
        rule.native = [.init(key: "GAP", value: gap, type: .text)]
        return PcbRules(rules: [rule], issues: [])
    }

    @Test func aTrackEditedInsideNextToOrAwayFromAPour() throws {
        let (board, pour) = Self.board(tracks: [Self.track(x: 100_000), Self.track(x: 1_000_005), Self.track(x: 5_000_000)])
        #expect(PcbRepour.needsRepour(board, since: board) == [], "unedited")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [pour], "inside")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 1) { $0.endY += 1 }, since: board) == [pour], "touching the outline box")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 2) { $0.endY += 1 }, since: board) == [], "away")
        // Moved out of the pour: the old side counts.
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.startX = 5_000_000; $0.endX = 5_000_100 }, since: board) == [pour], "moved away")
        #expect(PcbRepour.name(pour, in: board) == "P")
    }

    @Test func aTrackOnAnotherLayerIsNotListed() throws {
        let (board, _) = Self.board(tracks: [Self.track(x: 100_000, layer: Self.bottom)])
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [])
    }

    @Test func addedAndRemovedRows() throws {
        let (board, pour) = Self.board(tracks: [Self.track(x: 100_000)])
        var added = board
        added.tracks.append(Self.track(x: 200_000))
        #expect(PcbRepour.needsRepour(added, since: board) == [pour], "added")
        var removed = board
        try removed.tracks.remove(TrackID(board.document, 0)!)
        #expect(PcbRepour.needsRepour(removed, since: board) == [pour], "removed")
        var far = board
        far.tracks.append(Self.track(x: 5_000_000))
        #expect(PcbRepour.needsRepour(far, since: board) == [], "added away")
    }

    @Test func undoBackToCleanListsNothing() throws {
        let (board, _) = Self.board(tracks: [Self.track(x: 100_000)])
        let next = try Self.edited(board, track: 0) { $0.endY += 1 }
        let back = try Self.edited(next, track: 0) { $0.endY -= 1 }
        #expect(!PcbRepour.needsRepour(next, since: board).isEmpty && PcbRepour.needsRepour(back, since: board).isEmpty)
    }

    @Test func theNotchOfAnLShapedPourIsNotNextToItsCopper() throws {
        var (board, pour) = Self.board(tracks: [Self.track(x: 800_000, y: 800_000), Self.track(x: 450_000, y: 480_000)])
        // L over the box 0...side: the notch is x > 400_000, y > 400_000.
        board.shapeOutlines = ShapeOutlinePool()
        let l = [(0, 0), (Self.side, 0), (Self.side, 400_000), (400_000, 400_000), (400_000, Self.side), (0, Self.side)]
        let outline = board.shapeOutlines.append(l.map { ShapeVertex(x: Int64($0.0), y: Int64($0.1)) })
        var row = try #require(board.polygons[pour]); row.outline = outline
        try board.polygons.update(pour, to: row)
        board.rules = Self.clearance("10mil")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [], "deep in the notch, past the gap")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 1) { $0.endY += 1 }, since: board) == [pour], "within the gap of the inner corner")
    }

    /// A diagonal track whose box corner meets a triangular pour, the track itself well clear of it, is not listed.
    @Test func aDiagonalTrackIsTestedByItsShapeNotItsBox() throws {
        var (board, pour) = Self.board(tracks: [Track(header: PrimitiveHeader(layer: Self.top), startX: 100_000, startY: 300_000, endX: 300_000, endY: 500_000, width: 10)])
        board.shapeOutlines = ShapeOutlinePool()
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), ShapeVertex(x: Self.side, y: 0), ShapeVertex(x: Self.side, y: Self.side)])
        var row = try #require(board.polygons[pour]); row.outline = outline
        try board.polygons.update(pour, to: row)
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [], "box corner on the diagonal, track 141k ticks above it")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endX = 900_000; $0.endY = 100_000 }, since: board) == [pour], "moved across it")
    }

    /// Copper between an arc edge's chords and the true arc is next to the pour (the chords' sagitta is slack).
    @Test func copperBetweenTheChordsAndTheTrueArcIsListed() throws {
        let r = Self.side
        var (board, pour) = Self.board(tracks: [])
        board.shapeOutlines = ShapeOutlinePool()
        // The upper half disk: (r, 0), an arc to (-r, 0), the diameter back.
        let outline = board.shapeOutlines.append([ShapeVertex(x: r, y: 0), ShapeVertex(x: -r, y: 0, isArc: true, centerX: 0, centerY: 0, radius: r, startAngle: 0, endAngle: 180)])
        var row = try #require(board.polygons[pour]); row.outline = outline
        try board.polygons.update(pour, to: row)
        // Mid-chord of the first chord, halfway between the chord and the arc (as `approximateShapeOutline` cuts it).
        let step = min(Double.pi / 8, 2 * acos(1 - 100 / Double(r))), segments = ceil(Double.pi / step), half = Double.pi / segments / 2
        let sagitta = Double(r) * (1 - cos(half)), at = Double(r) - sagitta / 2
        let x = Int64((at * cos(half)).rounded()), y = Int64((at * sin(half)).rounded())
        board.tracks.append(Track(header: PrimitiveHeader(layer: Self.top), startX: x, startY: y, endX: x, endY: y, width: 10))
        #expect(sagitta > 60, "\(sagitta)")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.width = 12 }, since: board) == [pour])
    }

    @Test func aShelvedPourIsNotListed() throws {
        let (board, _) = Self.board(shelved: true, tracks: [Self.track(x: 100_000)])
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [])
    }

    @Test func aClearanceGrowsTheReach() throws {
        var (board, pour) = Self.board(tracks: [Self.track(x: 1_100_000)])
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [], "no rule: outside")
        board.rules = Self.clearance("10mil")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [pour], "inside the 10 mil gap")
        board.rules = Self.clearance("1mil")
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [], "outside a 1 mil gap")
    }

    @Test func anInt64MaxMatrixCellDoesNotTrap() throws {
        var (board, pour) = Self.board(tracks: [Self.track(x: 1_100_000)])
        var rule = PcbRules.Rule(index: 1, kind: "Clearance", category: .electrical, name: "C", enabled: true, priority: 1, comment: "", scope1: "All", scope2: "All", constraints: [], raw: [])
        rule.native = [.init(key: "OBJECTCLEARANCES", value: "ClearanceObj_Track-ClearanceObj_Track:9223372036854775807", type: .text)]
        board.rules = PcbRules(rules: [rule], issues: [])
        #expect(PcbRepour.needsRepour(try Self.edited(board, track: 0) { $0.endY += 1 }, since: board) == [pour])
    }

    @Test func viasReachThePoursOfTheirSpan() throws {
        func via(end: PcbLayer) -> Via {
            var v = Via.altiumDefault(x: 500_000, y: 500_000)
            v.endLayer = end
            return v
        }
        for (end, listed) in [(Self.bottom, true), (Self.top, false)] {
            var (board, pour) = Self.board(pourLayer: Self.bottom, tracks: [])
            board.vias.append(via(end: end))
            var next = board
            let id = ViaID(board.document, 0)!
            var row = try #require(board.vias[id]); row.x += 1
            try next.vias.update(id, to: row)
            #expect(PcbRepour.needsRepour(next, since: board) == (listed ? [pour] : []), "via ending on \(end)")
        }
    }

    @Test func aPoursOwnPiecesAreSkippedForIt() throws {
        var (board, a) = Self.board(tracks: [])
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), ShapeVertex(x: Self.side, y: 0), ShapeVertex(x: Self.side, y: Self.side)])
        var pb = Polygon(layer: Self.top, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline)
        pb.pourIndex = 1 // pours after A (no POURINDEX): A's pieces count for it (the chain rule)
        let b = board.polygons.append(pb)
        // Inside B's triangle (below its diagonal): the outline now decides, not the box.
        board.tracks.append(Self.track(x: 600_000, polygon: a))
        var next = board
        let id = TrackID(board.document, 0)!
        var row = try #require(board.tracks[id]); row.endY += 1
        try next.tracks.update(id, to: row)
        #expect(PcbRepour.needsRepour(next, since: board) == [b], "pour A's own piece changes: A is not listed, B is")
        #expect(PcbRepour.name(b, in: board) == "(unnamed)")
    }

    /// Pour R2c's per-delta trigger: X (POURINDEX 1, net A) and Y (POURINDEX 2, net B) over the same square.
    static func chained() -> (board: Board, x: PolygonID, y: PolygonID) {
        var (board, x) = Self.board(tracks: [])
        let (a, b) = (board.nets.append(Net(name: "A")), board.nets.append(Net(name: "B")))
        var px = try! #require(board.polygons[x]); px.net = a; px.pourIndex = 1
        try! board.polygons.update(x, to: px)
        var py = px; py.net = b; py.pourIndex = 2; py.name = "Y"
        let y = board.polygons.append(py)
        return (board, x, y)
    }

    @Test func thePerDeltaTriggerSkipsAPoursOwnPiecesAndNamesOnlyLaterOtherNetPours() throws {
        let (board, x, y) = Self.chained()
        var own = board
        own.tracks.append(Self.track(x: 100_000, polygon: x))
        #expect(PcbRepour.touched(own, since: board) == [y], "X's new piece: Y (later, other net) is named, X is not")
        var later = board
        later.tracks.append(Self.track(x: 100_000, polygon: y))
        #expect(PcbRepour.touched(later, since: board) == [], "Y's new piece names neither Y nor the earlier X")
        var free = board
        free.tracks.append(Self.track(x: 100_000))
        #expect(PcbRepour.touched(free, since: board) == [x, y], "a free row names both")
        #expect(PcbRepour.touched(board, since: board) == [])
    }

    /// R2c verifier Low (pour R2d): a piece of an earlier pour of the same net does not name a later pour (`counts`); of another
    /// net it does.
    @Test func anEarlierSameNetPoursPieceDoesNotNameALaterPour() throws {
        let (board, x, y) = Self.chained()
        let a = try #require(board.polygons[x]?.net)
        var piece = Self.track(x: 100_000, polygon: x); piece.header.net = a
        var other = board
        other.tracks.append(piece)
        #expect(PcbRepour.touched(other, since: board) == [y], "Y of another net is named")
        var same = board, py = try #require(board.polygons[y]); py.net = a
        try same.polygons.update(y, to: py)
        var own = same
        own.tracks.append(piece)
        #expect(PcbRepour.touched(own, since: same) == [], "X's piece on X's net: Y of the same net is not named")
    }

    /// R3c verifier High 1: the opened-board list (badge, DRC stale-pour filter, editor scheduler) applies the chain rule too: a
    /// repoured X's new piece names Y (another net, later) only, not a same-net pour nor an other-net one with a lower or equal
    /// POURINDEX.
    @Test func theOpenedBoardListAppliesTheChainRuleToAnotherPoursPieces() throws {
        var (board, x, y) = Self.chained()
        let px = try #require(board.polygons[x]), a = try #require(px.net), b = try #require(board.polygons[y]?.net)
        var same = px; same.pourIndex = 3; same.name = "same net"
        var lower = px; lower.net = b; lower.pourIndex = 0; lower.name = "lower"
        var equal = px; equal.net = b; equal.name = "equal"
        for p in [same, lower, equal] { _ = board.polygons.append(p) }
        var piece = Self.track(x: 100_000, polygon: x); piece.header.net = a
        var next = board
        next.tracks.append(piece)
        #expect(PcbRepour.needsRepour(next, since: board) == [y])
        #expect(PcbRepour.touched(next, since: board) == [y], "badge and per-delta trigger agree")
    }

    @Test func thePerDeltaTriggerNamesAMovedViaAndAnEditedPolygon() throws {
        var (board, x, y) = Self.chained()
        board.vias.append(Via.altiumDefault(x: 5_000_000, y: 500_000))
        var next = board
        let id = ViaID(board.document, 0)!
        var row = try #require(board.vias[id]); row.x = 500_000
        try next.vias.update(id, to: row)
        #expect(PcbRepour.touched(next, since: board) == [x, y], "a via moved into the pours")
        var renamed = board, py = try #require(board.polygons[y]); py.name = "Z"
        try renamed.polygons.update(y, to: py)
        #expect(PcbRepour.touched(renamed, since: board) == [y], "an edited polygon row")
        // Repoured since: settled until a later delta names it again.
        var piece = next
        piece.tracks.append(Self.track(x: 100_000, polygon: y))
        #expect(PcbRepour.needsRepour(piece, since: board, repoured: [(piece, [y.slot])]) == [x])
        var again = piece
        let moved = ViaID(board.document, 0)!
        var v = try #require(piece.vias[moved]); v.y += 1
        try again.vias.update(moved, to: v)
        #expect(PcbRepour.needsRepour(again, since: board, repoured: [(piece, [y.slot])]) == [x, y])
    }

    /// pcb-paste C1: a pasted polygon (a slot the opened board does not hold) is listed, so the scheduler repours it; a shelved one
    /// is not; the per-delta trigger names it too.
    @Test func aPastedPolygonIsListed() throws {
        let (board, pour) = Self.board(tracks: [])
        func pasted(shelved: Bool) throws -> Board {
            var row = try #require(board.polygons[pour]); row.shelved = shelved
            let outline = BoardDelta.translated(Array(board.shapeOutlines[row.outline]), by: 3 * Self.side, 0)
            var delta = BoardDelta()
            delta.addedPolygons = [BoardDelta.AddedPolygon(row, outline: outline, placed: PlacedPolygon(record: Data(), row: row, outline: outline))]
            return try delta.applied(to: board).board
        }
        let after = try pasted(shelved: false), added = PolygonID(after.document, 1)!
        #expect(PcbRepour.needsRepour(after, since: board) == [added])
        #expect(PcbRepour.touched(after, since: board).contains(added))
        #expect(PcbRepour.needsRepour(try pasted(shelved: true), since: board).isEmpty)
    }
}
