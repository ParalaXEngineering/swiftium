import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func box(_ minX: Int64, _ minY: Int64, _ maxX: Int64, _ maxY: Int64) -> BoundingBox {
    BoundingBox(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
}

/// Seeded, so a failing rect can be reproduced.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The test's own overlap rule, written apart from `BoundingBox.intersects`: both boxes
/// non-empty (min <= max on each axis) and neither lies wholly past the other on an axis.
private func meets(_ a: BoundingBox, _ b: BoundingBox) -> Bool {
    let nonEmpty = a.minX <= a.maxX && a.minY <= a.maxY && b.minX <= b.maxX && b.minY <= b.maxY
    return nonEmpty && !(a.maxX < b.minX || b.maxX < a.minX || a.maxY < b.minY || b.maxY < a.minY)
}

/// Every live primitive with its layer and box, in ID order: the scan the index must equal.
private func bruteForce(_ board: Board) -> [(layer: PcbLayer, box: BoundingBox, ref: PrimitiveRef)] {
    PrimitiveKind.allCases.flatMap { kind in
        let (table, bounds) = (board.table(kind), PrimitiveBounds.reader(kind, of: board))
        return (0..<table.slotCount).filter(table.isLive).map {
            (table.header.layer[$0], bounds($0), PrimitiveRef(kind, UInt32($0)))
        }
    }
}

/// Runs `count` random rects (log-uniform sizes from 1/1000 of the layer extent to twice
/// it, some off the board) on random layers, plus one layer without primitives, and checks
/// the index against the scan. Returns the total hits.
private func checkAgainstBruteForce(_ board: Board, rects count: Int, seed: UInt64, index: SpatialIndex? = nil) -> Int {
    let index = index ?? SpatialIndex(board)
    let all = bruteForce(board)
    var byLayer: [PcbLayer: [(box: BoundingBox, ref: PrimitiveRef)]] = [:]
    for o in all { byLayer[o.layer, default: []].append((o.box, o.ref)) }
    #expect(index.layers == byLayer.keys.sorted { $0.rawValue < $1.rawValue })
    let layers = index.layers + [PcbLayer(0x0102_03FF)]
    var rng = SplitMix64(state: seed)
    var hits = 0
    for _ in 0..<count {
        let layer = layers.randomElement(using: &rng)!
        let objects = byLayer[layer] ?? []
        var extent = BoundingBox(minX: 0, minY: 0, maxX: 1_000_000, maxY: 1_000_000)
        if !objects.isEmpty {
            extent = .empty
            for o in objects { extent.formUnion(o.box) }
        }
        func span(_ low: Int64, _ high: Int64) -> (Int64, Int64) {
            let width = Double(max(1, high - low))
            let size = width * pow(10, Double.random(in: -3...0.3, using: &rng))
            let start = Double(low) - 0.1 * width + Double.random(in: 0...1.2, using: &rng) * width - size / 2
            return (Int64(start), Int64(start + size))
        }
        let (x0, x1) = span(extent.minX, extent.maxX), (y0, y1) = span(extent.minY, extent.maxY)
        // Every tenth rect is inverted on x (empty) and must meet nothing.
        let rect = rng.next() % 10 == 0 ? box(x1, y0, x0 - 1, y1) : box(x0, y0, x1, y1)
        let expected = objects.filter { meets($0.box, rect) }.map(\.ref)
        let found = LayerRectQuery(layer: layer, rect: rect).run(on: index)
        #expect(found == expected, "layer \(layer.rawValue) rect \(rect)")
        hits += found.count
    }
    return hits
}

@Test func boundsCoverEachKind() throws {
    var board = Board()
    let h = PrimitiveHeader(layer: top)
    let half = try #require(FractionalCoord(exactly: 0.5)), low = try #require(FractionalCoord(exactly: -2.25))
    let regionContours = board.contours.append(outline: [
        ContourPoint(x: half, y: FractionalCoord(0)), ContourPoint(x: 10, y: 0), ContourPoint(x: FractionalCoord(10), y: low),
    ])
    let bodyContours = board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 5, y: 7)])
    let outline = board.shapeOutlines.append([
        ShapeVertex(x: 0, y: 0), ShapeVertex(x: 100, y: 0, isArc: true, centerX: 50, centerY: 0, radius: 50),
    ])
    board.padStacks.append(PadStack(
        innerSizeX: [700], innerSizeY: [10], innerShape: [1], holeShape: 0, slotLength: 0, slotRotation: 0,
        offsetX: [50, 0], offsetY: [-20, 0], roundedRectangle: false, alternativeShape: [], cornerRadius: [],
        removed: [], entries: []))
    let shape = PadShape(shape: 1, sizeX: 600, sizeY: 400)

    board.tracks.append(Track(header: h, startX: 0, startY: 0, endX: 100, endY: -50, width: 11))
    board.arcs.append(Arc(header: h, centerX: 10, centerY: 20, radius: 30, startAngle: 0, endAngle: 90, width: 4))
    board.pads.append(Pad(header: h, designator: "1", x: 1000, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 300, rotation: 0, plated: true, stackMode: 0))
    board.pads.append(Pad(header: h, designator: "2", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 0, rotation: 0, plated: true, stackMode: 2, stack: 0))
    board.vias.append(Via(header: h, x: 5, y: 5, diameter: 501, holeSize: 250, startLayer: top, endLayer: bottom))
    board.fills.append(Fill(header: h, x1: 10, y1: 20, x2: 0, y2: 0, rotation: 360))
    board.fills.append(Fill(header: h, x1: 0, y1: 0, x2: 10, y2: 20, rotation: 30))
    board.regions.append(Region(header: h, kind: 0, contours: regionContours))
    board.shapeBasedRegions.append(ShapeBasedRegion(header: h, kind: 0, outline: outline, holes: 0..<0))
    board.texts.append(PcbText(header: h, x: 0, y: 0, height: 100, strokeWidth: 10, rotation: 0, mirrored: false,
                               kind: 0, font: "", text: "AB"))
    board.bodies.append(ComponentBody(header: h, contours: bodyContours, standoffHeight: 0, overallHeight: 1))

    let found = bruteForce(board).map { "\($0.ref)" + " \($0.box.minX) \($0.box.minY) \($0.box.maxX) \($0.box.maxY)" }
    #expect(found == [
        "Track(0) -6 -56 106 6",  // half width rounded up
        "Arc(0) -22 -12 42 52",  // whole circle
        "Pad(0) 400 -600 1600 600", "Pad(1) -770 -770 770 770",  // stack: size 700 + offset 70
        "Via(0) -246 -246 256 256",
        "Fill(0) 0 0 10 20", "Fill(1) -8 -3 18 23",  // rotated: circle through the corners + 1
        "Region(0) 0 -3 10 0",  // fractions rounded outwards
        "ShapeBasedRegion(0) 0 -50 100 50",  // arc vertex: its circle
        "PcbText(0) -310 -310 310 310", "ComponentBody(0) 0 0 5 7",
    ])
}

@Test func queryEqualsScanOnASyntheticBoard() throws {
    var board = Board()
    var rng = SplitMix64(state: 1)
    var removed: [TrackID] = []
    for i in 0..<20_000 {
        let layer = [top, bottom, multi][i % 3]
        let (x, y) = (Int64.random(in: -5_000_000...5_000_000, using: &rng), Int64.random(in: 0...3_000_000, using: &rng))
        let id = board.tracks.append(Track(
            header: PrimitiveHeader(layer: layer), startX: x, startY: y, endX: x + Int64.random(in: -90_000...90_000, using: &rng),
            endY: y + Int64.random(in: -90_000...90_000, using: &rng), width: 2_000))
        if i % 7 == 0 { removed.append(id) }
        if i % 5 == 0 {
            board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: x, y: -y, diameter: 20_000, holeSize: 10_000,
                                  startLayer: top, endLayer: bottom))
        }
    }
    for id in removed { try board.tracks.remove(id) }
    #expect(checkAgainstBruteForce(board, rects: 300, seed: 2) > 0)

    let index = SpatialIndex(board)
    let everything = LayerRectQuery(layer: multi, rect: box(.min, .min, .max, .max)).run(on: index)
    #expect(everything.count == bruteForce(board).count { $0.layer == multi })
    #expect(!everything.contains(PrimitiveRef(.tracks, removed[1].slot)), "a removed row is not indexed")
    #expect(LayerRectQuery(layer: top, rect: box(10, 10, 0, 0)).run(on: index).isEmpty, "an empty rect meets nothing")
}

/// An index patched from an earlier version's (rows moved, grown and shrunk in place) answers every query like a full build;
/// a new slot or a changed layer needs a full build.
@Test func patchedIndexQueriesLikeAFullBuild() throws {
    var board = Board()
    var rng = SplitMix64(state: 7)
    for i in 0..<5_000 {
        let (x, y) = (Int64.random(in: -5_000_000...5_000_000, using: &rng), Int64.random(in: 0...3_000_000, using: &rng))
        board.tracks.append(Track(header: PrimitiveHeader(layer: [top, bottom][i % 2]), startX: x, startY: y, endX: x + 50_000, endY: y, width: 2_000))
        if i % 10 == 0 {
            board.texts.append(PcbText(header: PrimitiveHeader(layer: top), x: x, y: -y, height: 10_000, strokeWidth: 1_000, rotation: 0,
                                       mirrored: false, kind: 0, font: "", text: "T\(i)"))
        }
    }
    let old = board, index = SpatialIndex(board)
    for slot in stride(from: 0, to: 5_000, by: 97) {
        let id = try #require(ID<Track>(board.document, UInt32(slot))), row = try #require(board.tracks[id])
        var moved = row; moved.startX = -row.startX; moved.endX = -row.startX + (slot % 2 == 0 ? 4_000_000 : 1)
        try board.tracks.update(id, to: moved)
    }
    let text = try #require(ID<PcbText>(board.document, 3)), row = try #require(board.texts[text])
    var longer = row; longer.text = String(repeating: "X", count: 40)
    try board.texts.update(text, to: longer)
    let patched = try #require(SpatialIndex(patching: index, from: old, to: board))
    #expect(checkAgainstBruteForce(board, rects: 400, seed: 8, index: patched) > 0)
    #expect(SpatialIndex(patching: patched, from: board, to: board) != nil, "an unchanged version patches nothing")

    // DF-1460: an appended contour or outline (an edit's) patches; a pool whose shared entries differ rebuilds.
    var pooled = board
    _ = pooled.contours.append([ContourPoint(x: 0, y: 0)])
    #expect(SpatialIndex(patching: patched, from: board, to: pooled) != nil, "an appended contour patches")
    var repooled = pooled
    repooled.contours = ContourPool()
    _ = repooled.contours.append([ContourPoint(x: 1, y: 0)])
    #expect(SpatialIndex(patching: patched, from: pooled, to: repooled) == nil, "a changed contour pool rebuilds")
    var outlined = board
    _ = outlined.shapeOutlines.append([ShapeVertex(x: 0, y: 0)])
    #expect(SpatialIndex(patching: patched, from: board, to: outlined) != nil, "an appended shape outline patches")
    var reoutlined = outlined
    reoutlined.shapeOutlines = ShapeOutlinePool()
    _ = reoutlined.shapeOutlines.append([ShapeVertex(x: 1, y: 0)])
    #expect(SpatialIndex(patching: patched, from: outlined, to: reoutlined) == nil, "a changed shape-outline pool rebuilds")
    #expect(SpatialIndex(patching: patched, from: board, to: Board()) == nil, "another document rebuilds")
    var stacked = board
    _ = stacked.layers.append(BoardLayer(layer: PcbLayer(0x0100_0002), name: "Mid 1", stackPosition: 1))
    #expect(SpatialIndex(patching: patched, from: board, to: stacked) == nil, "a changed copper stack rebuilds")
}

/// C3: the index patches added and removed rows and layer changes through per-layer overlays, in both directions (an undo of an
/// append has fewer slots), repacks a layer past 1024 overlay entries and refuses more than 4096 changed rows; every query equals
/// a full build's, and `layers` lists only layers with a live entry.
@Test func patchedIndexFollowsAddsRemovesLayerChangesAndRepacks() throws {
    var board = Board()
    var rng = SplitMix64(state: 11)
    func track(_ layer: PcbLayer) -> Track {
        let (x, y) = (Int64.random(in: -5_000_000...5_000_000, using: &rng), Int64.random(in: 0...3_000_000, using: &rng))
        return Track(header: PrimitiveHeader(layer: layer), startX: x, startY: y, endX: x + 50_000, endY: y, width: 2_000)
    }
    for i in 0..<3_000 { board.tracks.append(track([top, bottom][i % 2])) }
    let mechanical = PcbLayer(0x0102_0001)
    var index = SpatialIndex(board), previous = board
    func patched(_ next: Board, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        index = try #require(SpatialIndex(patching: index, from: previous, to: next), "\(label) fell back", sourceLocation: sourceLocation)
        previous = next
        #expect(checkAgainstBruteForce(next, rects: 200, seed: 12, index: index) > 0, "\(label)", sourceLocation: sourceLocation)
    }
    // Appends, some on a layer without a tree yet; a removal; a dead slot filled again (an undone delete).
    var added = board
    for i in 0..<40 { added.tracks.append(track([top, mechanical][i % 2])) }
    added.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 0, y: 0, diameter: 20_000, holeSize: 10_000, startLayer: top, endLayer: bottom))
    try patched(added, "appended")
    #expect(index.layers.contains(mechanical))
    var removed = added
    for slot in stride(from: 0, to: 3_000, by: 101) { try removed.tracks.remove(try #require(ID<Track>(board.document, UInt32(slot)))) }
    try removed.tracks.remove(try #require(ID<Track>(board.document, 3_001)))
    try patched(removed, "removed")
    // The removed mechanical track was one of two: the layer stays; removing the other empties it.
    var emptied = removed
    for slot in stride(from: 3_003, to: 3_040, by: 2) { try emptied.tracks.remove(try #require(ID<Track>(board.document, UInt32(slot)))) }
    try patched(emptied, "emptied")
    #expect(!index.layers.contains(mechanical), "a layer without live entries is not listed")
    // Layer changes (a removal plus an addition) and moves, mixed.
    var moved = emptied
    for slot in stride(from: 2, to: 3_000, by: 37) {
        let id = try #require(ID<Track>(board.document, UInt32(slot)))
        guard let row = moved.tracks[id] else { continue } // removed above
        var other = row; other.header.layer = slot % 2 == 0 ? mechanical : multi; other.startX += 1_000
        try moved.tracks.update(id, to: other)
    }
    try patched(moved, "relayered")
    // Undo of an append: the older snapshot has fewer slots.
    try patched(added, "undone to the appended version")
    try patched(board, "undone to the first version")
    #expect(index.layers == [top, bottom], "\(index.layers.map { String($0.rawValue, radix: 16) })")
    // More than 1024 overlay entries on Top: that layer is repacked; the others keep their overlays.
    var crowded = board
    for slot in stride(from: 0, to: 3_000, by: 2) {
        let id = try #require(ID<Track>(board.document, UInt32(slot))), row = try #require(crowded.tracks[id])
        var wider = row; wider.width += 1_000
        try crowded.tracks.update(id, to: wider)
    }
    try patched(crowded, "repacked")
    #expect(SpatialIndex(patching: index, from: crowded, to: crowded) != nil, "an unchanged version patches nothing")
    var tooMany = crowded
    for _ in 0..<4_097 { tooMany.tracks.append(track(top)) }
    #expect(SpatialIndex(patching: index, from: crowded, to: tooMany) == nil, "more than 4096 changed rows rebuild")
}

/// C3 `forEachCopper`: the entries filed under a copper layer plus the Multi-Layer pads and vias whose copper reaches it, as the
/// scene builder places them: a via's span minus its removed inner lands, a pad's stack minus removed layers; on Multi-Layer or
/// a layer outside the stack only the plain entries. Kept through a patch (a via re-spanned, a pad added).
@Test func forEachCopperFollowsSpansRemovedLandsAndPadStacks() throws {
    var board = Board()
    let mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003)
    for (i, layer) in [top, mid1, mid2, bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let everything = box(.min / 2, .min / 2, .max / 2, .max / 2)
    func copper(_ layer: PcbLayer, _ index: SpatialIndex) -> [PrimitiveRef] {
        var refs: [PrimitiveRef] = []
        index.forEachCopper(on: layer, intersecting: everything) { refs.append($0) }
        return refs.sorted()
    }
    board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 0, y: 0, diameter: 400, holeSize: 200, startLayer: top, endLayer: bottom)) // 0 through
    board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 1000, y: 0, diameter: 400, holeSize: 200, startLayer: top, endLayer: mid1)) // 1 blind
    board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 2000, y: 0, diameter: 400, holeSize: 200, startLayer: top, endLayer: bottom,
                          removedLands: 1 << 2)) // 2 through, no land on Mid-Layer 2
    board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 3000, y: 0, diameter: 400, holeSize: 200, startLayer: top, endLayer: PcbLayer(0x0100_0009))) // 3 span absent
    let shape = PadShape(shape: 1, sizeX: 600, sizeY: 600)
    board.padStacks.append(PadStack(innerSizeX: Array(repeating: 600, count: 29), innerSizeY: Array(repeating: 600, count: 29), innerShape: Array(repeating: 1, count: 29),
                                    holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: Array(repeating: 0, count: 32), offsetY: Array(repeating: 0, count: 32),
                                    roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [false, true] + Array(repeating: false, count: 30), entries: []))
    board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "1", x: 0, y: 1000, top: shape, middle: shape, bottom: shape, holeSize: 300, rotation: 0, plated: true, stackMode: 2, stack: 0)) // 0 no Mid-Layer 1 land
    board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "2", x: 1000, y: 1000, top: shape, middle: shape, bottom: shape, holeSize: 300, rotation: 0, plated: true, stackMode: 0)) // 1 every layer
    board.pads.append(Pad(header: PrimitiveHeader(layer: top), designator: "3", x: 2000, y: 1000, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)) // 2 Top only
    board.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "4", x: 3000, y: 1000, top: shape, middle: shape, bottom: shape, holeSize: 300, rotation: .infinity, plated: true, stackMode: 0)) // 3 not drawn
    board.tracks.append(Track(header: PrimitiveHeader(layer: mid2), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
    board.tracks.append(Track(header: PrimitiveHeader(layer: multi), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
    let index = SpatialIndex(board)
    let v = { (s: UInt32) in PrimitiveRef(.vias, s) }, p = { (s: UInt32) in PrimitiveRef(.pads, s) }
    #expect(copper(top, index) == [p(0), p(1), p(2), v(0), v(1), v(2)])
    #expect(copper(mid1, index) == [p(1), v(0), v(1), v(2)])
    #expect(copper(mid2, index) == [PrimitiveRef(.tracks, 0), p(0), p(1), v(0)])
    #expect(copper(bottom, index) == [p(0), p(1), v(0), v(2)])
    #expect(copper(multi, index) == [PrimitiveRef(.tracks, 1)], "Multi-Layer itself lists only the plain entries")
    #expect(copper(PcbLayer(0x0102_0001), index) == [])
    // The scene puts exactly those on each copper layer.
    let scene = PCBScene(board)
    for layer in [top, mid1, mid2, bottom] {
        let drawn = Set(scene.objects.filter { $0.layer == layer }.compactMap(\.identity.pcb)).sorted()
        #expect(drawn == copper(layer, index), "layer \(String(layer.rawValue, radix: 16))")
    }
    // Patched: the blind via spans to Bottom, a pad is added, the through via is removed.
    var edited = board
    var deeper = try #require(edited.vias[ViaID(board.document, 1)!]); deeper.endLayer = bottom
    try edited.vias.update(ViaID(board.document, 1)!, to: deeper)
    try edited.vias.remove(ViaID(board.document, 0)!)
    edited.pads.append(Pad(header: PrimitiveHeader(layer: multi), designator: "5", x: 4000, y: 1000, top: shape, middle: shape, bottom: shape, holeSize: 300, rotation: 0, plated: true, stackMode: 0))
    let patched = try #require(SpatialIndex(patching: index, from: board, to: edited))
    #expect(copper(mid2, patched) == [PrimitiveRef(.tracks, 0), p(0), p(1), p(4), v(1)] && copper(bottom, patched) == [p(0), p(1), p(4), v(1), v(2)])
    #expect(copper(mid2, patched) == copper(mid2, SpatialIndex(edited)) && copper(top, patched) == copper(top, SpatialIndex(edited)))
}

/// Corpus boards: the Multi-Layer pads and vias `forEachCopper` lists on each copper layer are those with a scene object there.
@Test(arguments: [Reference.r1, Reference.r2])
func forEachCopperMatchesTheSceneOnReferenceBoards(_ reference: Reference) async throws {
    let board = try await PcbDocument(contentsOf: Corpus.file(reference)).board
    let index = SpatialIndex(board), scene = PCBScene(board), everything = box(.min / 2, .min / 2, .max / 2, .max / 2)
    func masked(_ ref: PrimitiveRef) -> Bool { ref.kind == .vias || ref.kind == .pads && board.pads.header.layer[Int(ref.slot)] == multi }
    var checked = 0
    for layer in board.copperLayers {
        var listed = Set<PrimitiveRef>()
        index.forEachCopper(on: layer, intersecting: everything) { if masked($0) { listed.insert($0) } }
        let drawn = Set(scene.objects.filter { $0.layer == layer }.compactMap(\.identity.pcb).filter(masked))
        #expect(listed == drawn, "\(reference.id) layer \(String(layer.rawValue, radix: 16)): \(listed.subtracting(drawn).sorted().prefix(5)) listed only, \(drawn.subtracting(listed).sorted().prefix(5)) drawn only")
        checked += drawn.count
    }
    #expect(checked > 0)
}

/// An inverted query rect lies inside a track's box, corner for corner; it is empty, so the
/// expected result is written down here: nothing.
@Test func invertedRectMeetsNothing() {
    var board = Board()
    board.tracks.append(Track(header: PrimitiveHeader(layer: top), startX: -1000, startY: -1000, endX: 1000, endY: 1000, width: 10))
    let index = SpatialIndex(board)
    let inside = box(-100, -100, 100, 100)
    #expect(LayerRectQuery(layer: top, rect: inside).run(on: index) == [PrimitiveRef(.tracks, 0)])
    for inverted in [box(100, -100, -100, 100), box(-100, 100, 100, -100), box(100, 100, -100, -100), BoundingBox.empty] {
        #expect(LayerRectQuery(layer: top, rect: inverted).run(on: index) == [], "\(inverted)")
        #expect(inverted.isEmpty && !inverted.intersects(inside) && !inside.intersects(inverted))
    }
}

@Test func emptyAndSingleObjectBoards() {
    var board = Board()
    #expect(SpatialIndex(board).layers.isEmpty)
    board.vias.append(Via(header: PrimitiveHeader(layer: multi), x: 0, y: 0, diameter: 10, holeSize: 5,
                          startLayer: top, endLayer: bottom))
    let index = SpatialIndex(board)
    #expect(index.document == board.document && index.layers == [multi])
    #expect(LayerRectQuery(layer: multi, rect: box(5, 5, 9, 9)).run(on: index) == [PrimitiveRef(.vias, 0)])
    #expect(LayerRectQuery(layer: multi, rect: box(6, 6, 9, 9)).run(on: index).isEmpty)
    #expect(LayerRectQuery(layer: top, rect: box(-9, -9, 9, 9)).run(on: index).isEmpty)
}

/// pcb-perf P2: the packed tree's walk (a node inside the rect lists its leaves without visiting its inner nodes) answers every
/// leaf meeting the rect, empty leaf boxes left out, in descending leaf order as the node-by-node walk did; four levels deep.
@Test func packedTreeWalkListsMeetingLeavesInDescendingOrder() {
    var rng = SplitMix64(state: 7), boxes: [BoundingBox] = [], refs: [PrimitiveRef] = []
    func random(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &rng) }
    for i in 0..<6_000 {
        let (x, y) = (random(0...1_000_000), random(0...1_000_000))
        boxes.append(i % 97 == 0 ? .empty : box(x, y, x + random(0...20_000), y + random(0...20_000)))
        refs.append(PrimitiveRef(.tracks, UInt32(i)))
    }
    let tree = PackedRTree(boxes, refs)
    #expect(tree.levelEnds.count >= 4)
    var rects = [box(-1, -1, 1_100_000, 1_100_000), box(500_000, 500_000, 500_000, 500_000), BoundingBox.empty]
    for _ in 0..<200 { let (x, y) = (random(-100_000...1_000_000), random(-100_000...1_000_000)); rects.append(box(x, y, x + random(0...700_000), y + random(0...700_000))) }
    for rect in rects {
        var walked: [(box: BoundingBox, ref: PrimitiveRef)] = []
        tree.forEachBox(intersecting: rect) { walked.append(($0, $1)) }
        let expected = tree.refs.indices.reversed().filter { meets(tree.boxes[$0], rect) }
        #expect(walked.map(\.ref) == expected.map { tree.refs[$0] }, "\(rect)")
        #expect(walked.map(\.box) == expected.map { tree.boxes[$0] }, "\(rect)")
    }
}

@Test func primitiveRefsPrintAndEncodeByName() throws {
    #expect("\(PrimitiveRef(.texts, 3))" == "PcbText(3)" && PrimitiveKind.shapeBasedRegions.name == "shapeBasedRegions")
    #expect(PrimitiveKind.allCases.map(\.name) == Board().primitiveTables.map(\.kind))
}

/// Verify step of P2.6: 1000 random rects per reference board equal the scan.
@Test(arguments: [Reference.r1, Reference.r2])
func queryEqualsScanOnReferenceBoard(_ reference: Reference) async throws {
    let document = try await PcbDocument(contentsOf: Corpus.file(reference))
    #expect(checkAgainstBruteForce(document.board, rects: 1000, seed: 6) > 1000)
}
