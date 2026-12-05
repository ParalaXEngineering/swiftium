import Testing
import SwiftiumModel

private func rows<S>(_ table: Table<S>) -> [S.Row] { table.ids.map { table[$0]! } }

/// Verify step of P2.7 at the 100k / 2M scale: counts, one board-covering pour and routed
/// tracks on each of the 50 layers.
@Test func syntheticBoardHasTheSpecifiedCountsAndCoverage() throws {
    let board = Board.synthetic(.k100)
    #expect(board.primitiveTables.reduce(0) { $0 + $1.table.slotCount } == 100_000)
    #expect(board.layers.count == 51 && board.polygons.count == 50 && board.nets.count == 256)
    #expect(board.vias.count == 2_496 && board.tracks.count == 89_454)

    let (w, h, pull) = (Board.syntheticWidth, Board.syntheticHeight, Board.syntheticPullback)
    var pourPoints = 0, fractional = 0
    var pourLayers: [PcbLayer] = []
    for region in rows(board.regions) {
        pourLayers.append(region.header.layer)
        #expect(region.contours.count == 1 + 2_496, "outline + one hole per via")
        let outline = board.contours[region.contours.lowerBound]
        #expect(outline.map(\.x.whole).min() == pull && outline.map(\.x.whole).max() == w - pull)
        #expect(outline.map(\.y.whole).min() == pull && outline.map(\.y.whole).max() == h - pull)
        for c in region.contours {
            pourPoints += board.contours[c].count
            fractional += board.contours[c].count { $0.x.fraction != 0 || $0.y.fraction != 0 }
        }
        #expect(board.polygons[region.header.polygon!]?.layer == region.header.layer)
    }
    #expect(pourPoints == 2_000_000 && fractional > 1_000_000)
    #expect(pourLayers == Board.syntheticLayers.map(\.layer))

    // Tracks on every layer; total track area at least 30% of the 50 layers' area, so
    // they overlap each other as well as the pours.
    var perLayer: [PcbLayer: Int] = [:]
    var area = 0.0, onBoard = true
    for t in rows(board.tracks) {
        perLayer[t.header.layer, default: 0] += 1
        let (dx, dy) = (Double(t.endX - t.startX), Double(t.endY - t.startY))
        area += (dx * dx + dy * dy).squareRoot() * Double(t.width)
        onBoard = onBoard && (0...w).contains(t.endX) && (0...h).contains(t.endY)
    }
    #expect(onBoard)
    #expect(Set(perLayer.keys) == Set(pourLayers) && perLayer.values.min()! > 1_700)
    #expect(area / (50 * Double(w) * Double(h)) > 0.3)
}

@Test func syntheticBoardIsDeterministic() {
    let scale = SyntheticScale(primitives: 3_000, pourPoints: 50 * 1_000)
    let document = DocumentID()
    let (a, b) = (Board.synthetic(scale, seed: 7, document: document), Board.synthetic(scale, seed: 7, document: document))
    #expect(rows(a.tracks) == rows(b.tracks) && rows(a.vias) == rows(b.vias) && rows(a.arcs) == rows(b.arcs))
    #expect(rows(a.pads) == rows(b.pads) && rows(a.fills) == rows(b.fills) && rows(a.texts) == rows(b.texts))
    #expect(rows(a.regions) == rows(b.regions) && a.contours.chunks == b.contours.chunks)
    #expect(rows(Board.synthetic(scale, seed: 8, document: document).tracks) != rows(a.tracks))
    // 1,000 points per layer: a 72-point outline and 58 holes.
    #expect(a.vias.count == 58 && a.primitiveTables.reduce(0) { $0 + $1.table.slotCount } == 3_000)
}
