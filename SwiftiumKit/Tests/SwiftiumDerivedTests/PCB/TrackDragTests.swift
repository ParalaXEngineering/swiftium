import SwiftiumModel
import Testing
@testable import SwiftiumDerived

// Editor-ux G3: one test per behaviour, in grid units (layer 1 throughout).
private func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x, y: y) }
private func s(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> TrackDrag.Segment { .init(p(a.0, a.1), p(b.0, b.1), layer: 1) }
private func pad(_ x: Int64, _ y: Int64, layer: UInt32 = 1) -> PCBSceneObject {
    .init(identity: .init(.pads, 0), layer: PcbLayer(layer), geometry: .pad(center: .init(x: Double(x), y: Double(y)), size: .init(x: 4, y: 4), rotation: 0, shape: 2, cornerRadius: 0))
}

@Test func uChainArmsKeepTheirDirection() {
    let r = TrackDrag([s((0, 10), (0, 0)), s((0, 0), (10, 0)), s((10, 0), (10, 10))], anchors: []).drag(.segment(1), by: p(3, -5))
    #expect(r.changed == [0: s((0, 10), (0, -5)), 1: s((0, -5), (10, -5)), 2: s((10, -5), (10, 10))] && r.removed.isEmpty && r.added.isEmpty)
}

@Test func tJointBarHalvesSlideWithTheStem() {
    // The stem's top end is free: it moves fully.
    let r = TrackDrag([s((5, 0), (5, 10)), s((0, 0), (5, 0)), s((5, 0), (10, 0))], anchors: []).drag(.segment(0), by: p(2, 1))
    #expect(r.changed == [0: s((7, 0), (7, 11)), 1: s((0, 0), (7, 0)), 2: s((7, 0), (10, 0))])
}

@Test func collapsedArmsGoAndTheNextSegmentsTakeTheirPlace() {
    let chain = TrackDrag([s((-10, 10), (0, 10)), s((0, 10), (0, 0)), s((0, 0), (10, 0)), s((10, 0), (10, 10)), s((10, 10), (20, 10))], anchors: [])
    let r = chain.drag(.segment(2), by: p(0, 10))
    #expect(r.removed == [1, 3] && r.changed == [2: s((0, 10), (10, 10))] && r.added.isEmpty)
}

@Test func parallelNeighboursGetConnectingSegmentsAt45ElseAt90() {
    let line = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (10, 0)), s((10, 0), (20, 0))], anchors: [])
    let r = line.drag(.segment(1), by: p(0, 2))
    #expect(r.changed == [1: s((2, 2), (8, 2))] && r.added == [.init(segment: s((0, 0), (2, 2)), like: 1), .init(segment: s((10, 0), (8, 2)), like: 1)])
    // No room for two 45 degree segments: 90.
    let tall = line.drag(.segment(1), by: p(0, 5))
    #expect(tall.changed == [1: s((0, 5), (10, 5))] && tall.added.map(\.segment) == [s((0, 0), (0, 5)), s((10, 0), (10, 5))])
    // Schematic wires: 90 always.
    #expect(line.drag(.segment(1), by: p(0, 2), diagonal: false).added.map(\.segment) == [s((0, 0), (0, 2)), s((10, 0), (10, 2))])
}

@Test func anEndOnAPadStaysWithAConnectingSegment() {
    let r = TrackDrag([s((0, 0), (10, 0)), s((10, 0), (10, 10))], anchors: [pad(0, 0)]).drag(.segment(0), by: p(0, 5))
    #expect(r.changed == [0: s((5, 5), (10, 5)), 1: s((10, 5), (10, 10))] && r.added == [.init(segment: s((0, 0), (5, 5)), like: 0)])
    // An end inside the pad, off its centre, joins it too; a pad on another layer does not.
    let off = TrackDrag([s((1, 0), (10, 0)), s((10, 0), (10, 10))], anchors: [pad(0, 0)]).drag(.segment(0), by: p(0, 5))
    #expect(off.added.map(\.segment) == [s((1, 0), (6, 5))])
    let other = TrackDrag([s((0, 0), (10, 0))], anchors: [pad(0, 0, layer: 2)]).drag(.segment(0), by: p(0, 5))
    #expect(other.changed == [0: s((0, 5), (10, 5))] && other.added.isEmpty)
}

@Test func aCornerDragKeepsBothAngles() {
    let r = TrackDrag([s((0, -10), (0, 0)), s((0, 0), (10, 0)), s((10, 0), (10, 10)), s((10, 10), (20, 10))], anchors: [])
        .drag(.corner(p(10, 0), layer: 1), by: p(2, 3), diagonal: false)
    #expect(r.changed == [0: s((0, -10), (0, 3)), 1: s((0, 3), (12, 3)), 2: s((12, 3), (12, 10)), 3: s((12, 10), (20, 10))])
}

@Test func aRightAngleCornerChamfersThroughTheDraggedPoint() {
    func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }

    // Every quadrant, endpoint ordering and a rotated corner use the same bisector projection.
    for (a, b, delta, cutA, cutB) in [
        (p(-100, 0), p(0, 100), p(-20, 30), p(-50, 0), p(0, 50)),
        (p(100, 0), p(0, 100), p(20, 30), p(50, 0), p(0, 50)),
        (p(100, 0), p(0, -100), p(20, -30), p(50, 0), p(0, -50)),
        (p(-100, 0), p(0, -100), p(-20, -30), p(-50, 0), p(0, -50)),
        (p(-100, -100), p(-100, 100), p(-50, 0), p(-50, -50), p(-50, 50))
    ] {
        for reversed in [false, true] {
            let first = TrackDrag.Segment(reversed ? p(0, 0) : a, reversed ? a : p(0, 0), layer: 1)
            let second = TrackDrag.Segment(p(0, 0), b, layer: 1)
            let r = TrackDrag([first, second], anchors: []).drag(.corner(p(0, 0), layer: 1), by: delta)
            #expect(r.changed == [0: .init(reversed ? cutA : a, reversed ? a : cutA, layer: 1), 1: .init(cutB, b, layer: 1)])
            #expect(r.added == [.init(segment: .init(cutA, cutB, layer: 1), like: 0)] && r.removed.isEmpty)
            let chamfer = r.added[0].segment
            let lengthSquared = (chamfer.end.x - chamfer.start.x) * (chamfer.end.x - chamfer.start.x) + (chamfer.end.y - chamfer.start.y) * (chamfer.end.y - chamfer.start.y)
            #expect(lengthSquared == (a.y == 0 ? 5_000 : 10_000) * 100_000_000)
        }
    }
}

@Test func aCornerChamferConsumesAShorterArmUpToItsFarEnd() {
    func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }
    func s(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> TrackDrag.Segment { .init(p(a.0, a.1), p(b.0, b.1), layer: 1) }

    // DF-89: the cut stops at the shorter arm's length; that arm goes and the diagonal ends at its far end, where the next track stays.
    let engine = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (0, 20)), s((-10, 0), (-10, -10))], anchors: [])
    let tall = engine.drag(.corner(p(0, 0), layer: 1), by: p(-100, 100))
    #expect(tall.removed == [0] && tall.changed == [1: s((0, 10), (0, 20))] && tall.added == [.init(segment: s((-10, 0), (0, 10)), like: 1)])
    for delta in [p(0, 0), p(10, -10)] {
        #expect(engine.drag(.corner(p(0, 0), layer: 1), by: delta) == .init())
    }
}

@Test func aCornerChamferConsumesBothArmsJoiningTheirFarEnds() {
    func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }
    let both = TrackDrag([.init(p(-10, 0), p(0, 0), layer: 1), .init(p(0, 0), p(0, 10), layer: 1)], anchors: []).drag(.corner(p(0, 0), layer: 1), by: p(-100, 100))
    #expect(both.removed == [0, 1] && both.changed.isEmpty && both.added == [.init(segment: .init(p(-10, 0), p(0, 10), layer: 1), like: 0)])
    // The longer arm 0.5 mil longer: its remainder is under one mil, so it goes too.
    let near = TrackDrag([.init(p(-10, 0), p(0, 0), layer: 1), .init(p(0, 0), .init(x: 0, y: 105_000), layer: 1)], anchors: [])
        .drag(.corner(p(0, 0), layer: 1), by: p(-100, 100))
    #expect(near.removed == [0, 1] && near.added.map(\.segment) == [.init(p(-10, 0), .init(x: 0, y: 105_000), layer: 1)])
}

@Test func aCornerChamferCarriesAPassedTJointOntoTheDiagonal() {
    func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }
    func s(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> TrackDrag.Segment { .init(p(a.0, a.1), p(b.0, b.1), layer: 1) }

    // The T at (-5, 0) lengthens along itself to the diagonal (its far end stays); one the cut does not pass is untouched.
    let engine = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (0, 20)), s((-5, 0), (-5, -10))], anchors: [])
    let carried = engine.drag(.corner(p(0, 0), layer: 1), by: p(-100, 100))
    #expect(carried.removed == [0] && carried.changed == [1: s((0, 10), (0, 20)), 2: s((-5, 5), (-5, -10))], "\(carried)")
    #expect(carried.added.map(\.segment) == [s((-10, 0), (0, 10))])
    let short = engine.drag(.corner(p(0, 0), layer: 1), by: p(-2, 2))
    #expect(short.changed == [0: s((-10, 0), (-4, 0)), 1: s((0, 4), (0, 20))] && short.removed.isEmpty)
}

@Test func aCornerChamferStopsBeforeATJointItCannotCarry() {
    func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }
    func s(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> TrackDrag.Segment { .init(p(a.0, a.1), p(b.0, b.1), layer: 1) }

    // Inside the corner the T would flip; on a pad it would leave it: the cut keeps one mil before the joint.
    let tracks = [s((-10, 0), (0, 0)), s((0, 0), (0, 20))]
    for (t, anchors) in [(s((-5, 0), (-5, 3)), []), (s((-5, 0), (-5, -10)), [pad(-50_000, 0)])] {
        let r = TrackDrag(tracks + [t], anchors: anchors).drag(.corner(p(0, 0), layer: 1), by: p(-100, 100))
        #expect(r.changed == [0: s((-10, 0), (-4, 0)), 1: s((0, 4), (0, 20))] && r.removed.isEmpty, "\(r)")
    }

    // A T parallel to the chord (here horizontal, the chord of two 45 degree arms) cannot reach the diagonal: no trap, the cut stops
    // before it. A full cut (up 100) and a partial one (up 5, same horizontal chord) both end before the T joint at (-3, 3).
    let arms = [s((-10, 10), (0, 0)), s((0, 0), (10, 10)), s((-3, 3), (-20, 3))]
    for up in [100, 5] as [Int64] {
        let r = TrackDrag(arms, anchors: []).drag(.corner(p(0, 0), layer: 1), by: p(0, up))
        #expect(r.changed[2] == nil && r.removed.isEmpty && r.changed[0] != nil, "\(up) \(r)")
    }
}

@Test func otherCornerAnglesAndSharedAnchorsKeepTheirDragBehavior() {
    let nonRightAngle = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (10, 10))], anchors: [])
        .drag(.corner(p(0, 0), layer: 1), by: p(2, 3))
    #expect(nonRightAngle.changed == [0: s((-8, 3), (2, 3)), 1: s((2, 3), (12, 13))] && nonRightAngle.added.isEmpty)
    // The exact dot product is -1; Double cancellation would classify this large, nearly right corner as perpendicular.
    let almost = TrackDrag([s((2_000_000_000, 1_999_999_999), (0, 0)), s((0, 0), (1_999_999_998, -1_999_999_999))], anchors: [])
        .drag(.corner(p(0, 0), layer: 1), by: p(10, 10))
    #expect(almost.added.isEmpty)
    let anchored = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (0, 10))], anchors: [pad(0, 0)])
    #expect(anchored.grab(end: true, of: 0).map { if case .segment(0) = $0 { true } else { false } } == true)
    let t = TrackDrag([s((-10, 0), (0, 0)), s((0, 0), (0, 10)), s((0, 0), (10, 0))], anchors: [])
        .drag(.corner(p(0, 0), layer: 1), by: p(2, 3))
    #expect(t.changed == [0: s((-8, 3), (2, 3)), 1: s((2, 3), (2, 13)), 2: s((2, 3), (12, 3))] && t.added.isEmpty)
}

@Test func aDraggedPadCarriesItsTracks() {
    let drag = TrackDrag([s((0, 0), (10, 0)), s((10, 0), (10, 10)), s((0, 0), (0, -10))], anchors: [pad(0, 0)])
    let r = drag.drag(.whole(segments: [], anchors: [0]), by: p(0, 5))
    // The horizontal track keeps its angle, its corner sliding up the vertical one; the dangling one moves whole.
    #expect(r.changed == [0: s((0, 5), (10, 5)), 1: s((10, 5), (10, 10)), 2: s((0, 5), (0, -5))])
    #expect(drag.drag(.whole(segments: [], anchors: [0]), by: p(3, 0)).changed == [0: s((3, 0), (10, 0)), 2: s((3, 0), (3, -10))])
}

/// DF-1195: a via carried whole and turned 90 and 45 degrees about a point off it (and moved): its tracks to pads that stay keep
/// their direction through its turned centre and rejoin those pads with connectors; its track with a free end turns with it.
/// No turn is the plain drag.
@Test func aTurnedCarriedViaKeepsItsTracksJoined() {
    let drag = TrackDrag([s((0, 0), (100, 0)), s((0, 0), (0, 100)), s((0, 0), (-50, -50))], anchors: [pad(0, 0), pad(100, 0), pad(0, 100)])
    let pivot = p(10, 0)
    for degrees in [90.0, 45] {
        let r = drag.drag(.whole(segments: [], anchors: [0]), by: p(0, 2), turn: (degrees, pivot))
        let (x, y) = BoardDelta.turned(0, 0, degrees: degrees, about: pivot), (fx, fy) = BoardDelta.turned(-50, -50, degrees: degrees, about: pivot)
        let a = r.changed[0], b = r.changed[1]
        #expect(a?.start == p(x, y + 2) && a?.end.y == y + 2 && b?.start == p(x, y + 2) && b?.end.x == x, "\(degrees) \(r)")
        #expect(r.added.contains { $0.segment.start == p(100, 0) && $0.segment.end == a?.end } && r.added.contains { $0.segment.start == p(0, 100) && $0.segment.end == b?.end }, "\(degrees) \(r)")
        #expect(r.changed[2] == s((x, y + 2), (fx, fy + 2)) && r.removed.isEmpty, "\(degrees) \(r)")
    }
    #expect(drag.drag(.whole(segments: [], anchors: [0]), by: p(3, 0), turn: (360, pivot)) == drag.drag(.whole(segments: [], anchors: [0]), by: p(3, 0)))
}

@Test func theOffsetAcrossADraggedSegmentSnapsToTheGrid() {
    let u = TrackDrag([s((0, 100), (0, 0)), s((0, 0), (100, 0)), s((100, 0), (100, 100))], anchors: [])
    #expect(u.drag(.segment(1), by: p(30, 70), grid: 50).changed[1] == s((0, 50), (100, 50)))
    #expect(u.drag(.segment(1), by: p(0, 20), grid: 50).changed.isEmpty)
}

@Test func twoMovedPadsKeepTheCornerBetweenTheirTracks() {
    let r = TrackDrag([s((0, 0), (10, 0)), s((10, 0), (10, 10))], anchors: [pad(0, 0), pad(10, 10)]).drag(.whole(segments: [], anchors: [0, 1]), by: p(2, 3))
    #expect(r.changed == [0: s((2, 3), (12, 3)), 1: s((12, 3), (12, 13))])
}

@Test func aTrackBetweenTwoFollowersSlidesWithBoth() {
    // Both arms move along it: its far end moves too, so it does not collapse.
    let r = TrackDrag([s((0, 10), (0, 0)), s((0, 0), (10, 0)), s((10, 0), (10, 10))], anchors: [pad(0, 10), pad(10, 10)]).drag(.whole(segments: [], anchors: [0, 1]), by: p(20, 0))
    #expect(r.changed == [0: s((20, 10), (20, 0)), 1: s((20, 0), (30, 0)), 2: s((30, 0), (30, 10))] && r.removed.isEmpty && r.added.isEmpty)
}

@Test func aTrackWithNoLengthIsKept() {
    let dot = TrackDrag([s((0, 0), (0, 0))], anchors: [pad(0, 0)])
    let moved = dot.drag(.whole(segments: [], anchors: [0]), by: p(3, 2)), still = dot.drag(.whole(segments: [], anchors: [0]), by: p(0, 0))
    #expect(moved.changed == [0: s((3, 2), (3, 2))] && moved.removed.isEmpty && still.changed.isEmpty && still.removed.isEmpty)
}

@Test func aSelectedTrackOnAPadThatStaysKeepsItsJoint() {
    // Moved with something else (the pad not): it follows, its end on the pad joined by a 45 degree segment.
    let r = TrackDrag([s((0, 0), (10, 0))], anchors: [pad(0, 0)]).drag(.whole(segments: [0], anchors: []), by: p(3, 2))
    #expect(r.changed == [0: s((2, 2), (13, 2))] && r.added == [.init(segment: s((0, 0), (2, 2)), like: 0)])
    // With its pad: whole.
    #expect(TrackDrag([s((0, 0), (10, 0))], anchors: [pad(0, 0)]).drag(.whole(segments: [0], anchors: [0]), by: p(3, 2)).changed == [0: s((3, 2), (13, 2))])
}

@Test func anEndHandleOnAPadDragsTheSegmentAtAJointTheCorner() {
    let drag = TrackDrag([s((0, 0), (10, 0)), s((10, 0), (10, 10)), s((10, 10), (20, 10))], anchors: [pad(0, 0)])
    #expect(drag.grab(end: false, of: 0).map { if case .segment(0) = $0 { true } else { false } } == true)
    #expect(drag.grab(end: true, of: 0).map { if case .corner(p(10, 0), layer: 1) = $0 { true } else { false } } == true)
    #expect(drag.grab(end: true, of: 2) == nil)
}

/// The anchors as the footprint's scene draws them: copper layers only, real shapes, along arcs, bad arcs left out.
@Test func footprintAnchorsFollowTheScene() {
    var board = Board()
    let top = PrimitiveHeader(layer: PcbLayer(0x0100_0001)), overlay = PrimitiveHeader(layer: PcbLayer(0x0100_0021)), round = PadShape(shape: 1, sizeX: 4, sizeY: 4)
    _ = board.pads.append(Pad(header: .init(layer: PcbLayer(0x0103_000F)), designator: "1", x: 0, y: 0, top: round, middle: round, bottom: round, holeSize: 2, rotation: 0, plated: true, stackMode: 0))
    _ = board.arcs.append(Arc(header: top, centerX: 0, centerY: 40, radius: 10, startAngle: 0, endAngle: 360, width: 2))
    _ = board.arcs.append(Arc(header: top, centerX: 0, centerY: 0, radius: 10, startAngle: .nan, endAngle: 90, width: 2))
    for (a, b, h) in [((0, 0), (20, 0), top), ((0, 0), (0, -20), overlay), ((-2, 2), (-20, 20), top), ((0, 50), (0, 60), top)] as [((Int64, Int64), (Int64, Int64), PrimitiveHeader)] {
        _ = board.tracks.append(Track(header: h, startX: a.0, startY: a.1, endX: b.0, endY: b.1, width: 1))
    }
    let f = TrackDrag.footprint(board), pad = Set(f.anchors.indices.filter { f.anchors[$0] == .pad(Array(board.pads.ids)[0]) })
    // The copper track on the pad follows it (through its hole); the overlay one and the one off the round pad's corner stay.
    #expect(Set(f.drag.drag(.whole(segments: [], anchors: pad), by: p(0, 5)).changed.keys) == [0])
    // The track touching the full circle's top follows the circle.
    let circle = Set(f.anchors.indices.filter { f.anchors[$0] == .arc(Array(board.arcs.ids)[0]) })
    #expect(f.drag.drag(.whole(segments: [], anchors: circle), by: p(3, 0)).changed == [3: .init(p(3, 50), p(3, 60), layer: 0x0100_0001)])
}

@Test func aMaskOpeningIsNoAnchor() {
    // A Top Solder track ending in the pad's 24 wide opening, off its copper, stays.
    var board = Board()
    let square = PadShape(shape: 2, sizeX: 4, sizeY: 4), solder = PrimitiveHeader(layer: PcbLayer(0x0103_000A))
    _ = board.pads.append(Pad(header: .init(layer: PcbLayer(0x0100_0001)), designator: "1", x: 0, y: 0, top: square, middle: square, bottom: square, holeSize: 0, rotation: 0, plated: false, stackMode: 0, mask: .init(solder: 10, solderMode: 2)))
    _ = board.tracks.append(Track(header: solder, startX: 8, startY: 0, endX: 30, endY: 0, width: 1))
    let f = TrackDrag.footprint(board)
    #expect(PCBScene(board).objects.contains { $0.layer == solder.layer })
    #expect(f.drag.drag(.whole(segments: [], anchors: Set(f.anchors.indices)), by: p(0, 5)).changed.isEmpty)
}

@Test func aJointLeftPartwayStaysJoinedOnTheNextDrag() {
    // The diagonal meets the moved track partway (a T); dragging it again carries the diagonal along.
    let first = TrackDrag([s((0, 0), (20, 0)), s((0, 0), (0, -10)), s((0, 0), (-10, -10)), s((20, 0), (20, -10))], anchors: []).drag(.segment(0), by: p(0, 5))
    #expect(first.changed == [0: s((0, 5), (20, 5)), 1: s((0, 5), (0, -10)), 2: s((5, 5), (-10, -10)), 3: s((20, 5), (20, -10))])
    let again = TrackDrag((0..<4).map { first.changed[$0]! }, anchors: [])
    #expect(again.drag(.segment(0), by: p(0, 5)).changed == [0: s((0, 10), (20, 10)), 1: s((0, 10), (0, -10)), 2: s((10, 10), (-10, -10)), 3: s((20, 10), (20, -10))])
    // The diagonal dragged (its far end free: fully) slides its end along the track; its handle there grabs it.
    #expect(again.drag(.segment(2), by: p(-3, 3)).changed == [2: s((-1, 5), (-13, -7))])
    #expect(again.grab(end: false, of: 2).map { if case .segment(2) = $0 { true } else { false } } == true)
}

@Test func aDraggedDiagonalSnapsOnlyItsOffsetAcrossItself() {
    // The pointer's offset (60, 40) is about 14 across the 45 degree segment: under half the grid, it stays.
    let z = TrackDrag([s((0, -200), (0, 0)), s((0, 0), (500, 500)), s((500, 500), (500, 700))], anchors: [])
    #expect(z.drag(.segment(1), by: p(60, 40), grid: 100).changed.isEmpty)
    // A free end: each axis snaps.
    #expect(TrackDrag([s((0, 0), (500, 500))], anchors: []).drag(.segment(0), by: p(60, 40), grid: 100).changed == [0: s((100, 0), (600, 500))])
}

// Editor-ux I5.
@Test func aTJointBeyondTheMovedEndsStaysJoined() {
    // The branch meets the moved trunk past its end: the trunk lengthens to it.
    let r = TrackDrag([s((0, 0), (10, 0)), s((5, 0), (15, 10))], anchors: []).drag(.segment(0), by: p(0, 8))
    #expect(r.changed == [0: s((0, 8), (13, 8)), 1: s((13, 8), (15, 10))] && r.added.isEmpty)
    // A branch passing its far end goes; its pad there connects to the trunk.
    let gone = TrackDrag([s((0, 0), (10, 0)), s((5, 0), (5, 5))], anchors: [pad(5, 5)]).drag(.segment(0), by: p(0, 8))
    #expect(gone.changed == [0: s((0, 8), (10, 8))] && gone.removed == [1] && gone.added == [.init(segment: s((5, 5), (8, 8)), like: 0)])
    // A branch on a pad partway along the trunk stays there; a connecting segment reaches the moved trunk.
    let pinned = TrackDrag([s((0, 0), (10, 0)), s((5, 0), (5, -10))], anchors: [pad(5, 0)]).drag(.segment(0), by: p(0, 8))
    #expect(pinned.changed == [0: s((0, 8), (13, 8))] && pinned.removed.isEmpty && pinned.added == [.init(segment: s((5, 0), (13, 8)), like: 0)])
    // Review 2: the pad moved instead, the branch goes with it and a segment joins it back to the trunk.
    let carried = TrackDrag([s((0, 0), (10, 0)), s((5, 0), (5, -10))], anchors: [pad(5, 0)]).drag(.whole(segments: [], anchors: [0]), by: p(0, -8))
    #expect(carried.changed == [1: s((5, -8), (5, -18))] && carried.added == [.init(segment: s((5, 0), (5, -8)), like: 1)])
    // Review 3: the trunk carried whole (with another object), the branch stays on its pad, joined to the moved trunk.
    let whole = TrackDrag([s((0, 0), (10, 0)), s((5, 0), (5, -10))], anchors: [pad(5, 0)]).drag(.whole(segments: [0], anchors: []), by: p(0, 8))
    #expect(whole.changed == [0: s((0, 8), (10, 8))] && whole.added == [.init(segment: s((5, 0), (5, 8)), like: 1)])
}

@Test func anOverlapStaysJoinedAt45Degrees() {
    let overlap = TrackDrag([s((0, 0), (20, 0)), s((10, 0), (30, 0))], anchors: [])
    let r = overlap.drag(.segment(0), by: p(0, 5))
    #expect(r.changed == [0: s((0, 5), (15, 5))] && r.added == [.init(segment: s((20, 0), (15, 5)), like: 0)])
    // Inside a longer one: one connecting segment.
    let inside = TrackDrag([s((0, 0), (30, 0)), s((10, 0), (20, 0))], anchors: []).drag(.segment(0), by: p(0, 5))
    #expect(inside.changed == [0: s((0, 5), (30, 5))] && inside.added == [.init(segment: s((10, 0), (15, 5)), like: 0)])
    // An end both partway along one track and at another's end: one connecting segment.
    let chain = TrackDrag([s((0, 0), (20, 0)), s((10, 0), (30, 0)), s((20, 0), (40, 0))], anchors: []).drag(.segment(0), by: p(0, 5))
    #expect(chain.changed == [0: s((0, 5), (15, 5))] && chain.added == [.init(segment: s((20, 0), (15, 5)), like: 0)])
}

@Test func aTrackWithNoLengthOnAPadThatStaysIsJoinedToIt() {
    let dot = TrackDrag([s((0, 0), (0, 0))], anchors: [pad(0, 0)])
    #expect(dot.grab(end: false, of: 0).map { if case .segment(0) = $0 { true } else { false } } == true)
    let r = dot.drag(.segment(0), by: p(3, 2))
    #expect(r.changed == [0: s((3, 2), (3, 2))] && r.added.map(\.segment) == [s((0, 0), (1, 0)), s((1, 0), (3, 2))])
}

@Test func anEndOnTwoPadsKeepsTheOneThatStays() {
    // Either pad moved alone: the track stays on the other, a segment reaching the moved one; both: it follows.
    let two = TrackDrag([s((0, 0), (10, 0))], anchors: [pad(0, 0), pad(0, 0)])
    for moved in [0, 1] {
        let r = two.drag(.whole(segments: [], anchors: [moved]), by: p(0, 5))
        #expect(r.changed.isEmpty && r.added == [.init(segment: s((0, 0), (0, 5)), like: 0)])
    }
    #expect(two.drag(.whole(segments: [], anchors: [0, 1]), by: p(0, 5)).changed == [0: s((0, 5), (10, 5))])
}

@Test func cornerChamferConsumesAnArmWithinOneGridStep() {
    let tracks = [s((-100_000, 0), (0, 0)), s((0, 0), (0, 200_000))]
    let engine = TrackDrag(tracks, anchors: [])
    // A 30 000 remainder is kept on a 25 000 grid, a 20 000 one is consumed (as is any cut of an arm shorter than one step).
    #expect(engine.drag(.corner(p(0, 0), layer: 1), by: p(-35_000, 35_000), grid: 25_000).changed[0] == s((-100_000, 0), (-70_000, 0)))
    for (delta, grid) in [(p(-40_000, 40_000), 25_000.0), (p(-1_000_000, 1_000_000), 25_000), (p(-10_000, 10_000), 100_000)] {
        let r = engine.drag(.corner(p(0, 0), layer: 1), by: delta, grid: grid)
        #expect(r.removed == [0] && r.changed == [1: s((0, 100_000), (0, 200_000))], "\(r)")
    }
}

#if DEBUG
@Test func aGrabWithTheDrawnSceneBuildsNone() {
    var board = Board()
    let top = PrimitiveHeader(layer: PcbLayer(0x0100_0001)), round = PadShape(shape: 1, sizeX: 4, sizeY: 4)
    _ = board.pads.append(Pad(header: .init(layer: PcbLayer(0x0103_000F)), designator: "1", x: 0, y: 0, top: round, middle: round, bottom: round, holeSize: 2, rotation: 0, plated: true, stackMode: 0))
    _ = board.tracks.append(Track(header: top, startX: 0, startY: 0, endX: 20, endY: 0, width: 1))
    let scene = PCBScene(board), built = TrackDrag.footprint(board)
    WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }
    let grabbed = TrackDrag.footprint(board, scene: scene)
    #expect(WorkCount.count(.scene, board.document) == 0)
    #expect(grabbed.anchors == built.anchors && grabbed.tracks == built.tracks)
    _ = TrackDrag.footprint(board)
    #expect(WorkCount.count(.scene, board.document) == 1)
}
#endif
