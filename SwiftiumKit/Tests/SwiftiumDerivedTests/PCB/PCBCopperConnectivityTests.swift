import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// Tab's connected copper on generated boards: geometric contact, never the net name (all copper here is GND).
private struct CopperBoard {
    static let top = PcbLayer(0x0100_0001), inner = PcbLayer(0x0100_0002), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
    var board = Board()
    let gnd: NetID
    init() {
        for (i, layer) in [Self.top, Self.inner, Self.bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
        gnd = board.nets.append(Net(name: "GND"))
    }
    /// Mil to ticks.
    static func m(_ v: Int64) -> Int64 { v * 10_000 }
    @discardableResult mutating func track(_ layer: PcbLayer, _ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, flags: UInt16 = 0) -> ObjectRef {
        let id = board.tracks.append(Track(header: .init(layer: layer, flags: flags, net: gnd), startX: Self.m(x1), startY: Self.m(y1), endX: Self.m(x2), endY: Self.m(y2), width: Self.m(10)))
        return .primitive(board.document, PrimitiveRef(.tracks, id.slot))
    }
    @discardableResult mutating func pad(_ layer: PcbLayer, _ x: Int64, _ y: Int64, hole: Int64 = 0, plated: Bool = true) -> ObjectRef {
        let shape = PadShape(shape: 2, sizeX: Self.m(40), sizeY: Self.m(40))
        let id = board.pads.append(Pad(header: .init(layer: layer, net: gnd), designator: "1", x: Self.m(x), y: Self.m(y), top: shape, middle: shape, bottom: shape,
                                       holeSize: Self.m(hole), rotation: 0, plated: hole > 0 && plated, stackMode: 0))
        return .primitive(board.document, PrimitiveRef(.pads, id.slot))
    }
    @discardableResult mutating func via(_ x: Int64, _ y: Int64) -> ObjectRef {
        let id = board.vias.append(Via(header: .init(layer: Self.multi, net: gnd), x: Self.m(x), y: Self.m(y), diameter: Self.m(40), holeSize: Self.m(20), startLayer: Self.top, endLayer: Self.bottom))
        return .primitive(board.document, PrimitiveRef(.vias, id.slot))
    }
    func connected(_ seed: ObjectRef..., level: PCBCopperConnectivity.Level) -> PCBCopperConnectivity.Result {
        let scene = PCBScene(board)
        return PCBCopperConnectivity.connected(from: Set(seed), level: level, in: PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
    }
}

@Test func trackRunFollowsTJunctionsAndStopsAtPads() {
    var b = CopperBoard(), t = CopperBoard.top
    let first = b.track(t, 0, 0, 100, 0), joined = b.track(t, 100, 0, 200, 0), branch = b.track(t, 150, 0, 150, 100)
    let pad = b.pad(t, 200, 0), beyond = b.track(t, 200, 0, 300, 0)
    let apart = b.track(t, 500, 0, 600, 0), other = b.track(CopperBoard.inner, 0, 0, 100, 0)
    let run = b.connected(first, level: .trackRun)
    #expect(run.objects == [first, joined, branch] && run.uncertain == 0)
    let copper = b.connected(first, level: .copper)
    // Same net, not touching (apart) or on another layer without a via (other): never by net name.
    #expect(copper.objects == [first, joined, branch, pad, beyond])
    #expect(!copper.objects.contains(apart) && !copper.objects.contains(other))
    // A pad seed: its own runs.
    #expect(b.connected(pad, level: .trackRun).objects == [pad, joined, beyond, first, branch])
}

@Test func copperCrossesLayersThroughViasAndThroughHolePads() {
    var b = CopperBoard()
    let top = b.track(CopperBoard.top, 0, 0, 100, 0), via = b.via(100, 0), bottom = b.track(CopperBoard.bottom, 100, 0, 200, 0)
    let hole = b.pad(CopperBoard.multi, 200, 0, hole: 20), inner = b.track(CopperBoard.inner, 200, 0, 300, 0)
    // Inside the drill void only: no contact with the land around it.
    let void = b.track(CopperBoard.inner, 99, 0, 101, 0)
    #expect(b.connected(top, level: .trackRun).objects == [top])
    let result = b.connected(top, level: .copper)
    #expect(result.objects == [top, via, bottom, hole, inner])
    #expect(!result.objects.contains(void))
}

@Test func fillsRegionsAndPoursConnectByContact() throws {
    var b = CopperBoard(), t = CopperBoard.top
    let seed = b.track(t, 0, 0, 100, 0)
    let fill = b.board.fills.append(Fill(header: .init(layer: t, net: b.gnd), x1: CopperBoard.m(90), y1: CopperBoard.m(-50), x2: CopperBoard.m(300), y2: CopperBoard.m(50), rotation: 0))
    // A two-island pour: one island touches the fill, the other is apart.
    let pour = b.board.polygons.append(Polygon(layer: t, net: b.gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
    for x: Int64 in [250, 800] {
        let range = b.board.contours.append(outline: [ContourPoint(x: CopperBoard.m(x), y: CopperBoard.m(-20)), .init(x: CopperBoard.m(x + 100), y: CopperBoard.m(-20)),
                                                      .init(x: CopperBoard.m(x + 100), y: CopperBoard.m(20)), .init(x: CopperBoard.m(x), y: CopperBoard.m(20))])
        b.board.regions.append(Region(header: .init(layer: t, polygon: pour), kind: 0, contours: range))
    }
    let d = b.board.document
    let island = ObjectRef.primitive(d, PrimitiveRef(.regions, 0))
    let result = b.connected(seed, level: .copper)
    #expect(result.objects == [seed, .primitive(d, PrimitiveRef(.fills, fill.slot)), island])
    // The whole pour as a seed reaches both islands and reports itself whole.
    let whole = try #require(PolygonID(d, pour.slot))
    #expect(b.connected(.polygon(whole), level: .copper).objects.contains(.polygon(whole)))
}

@Test func uncertainContactsAndKeepOutsAreExcluded() {
    var b = CopperBoard(), t = CopperBoard.top
    let seed = b.track(t, 0, 0, 100, 0)
    // Keep-out copper (flags 0x0200) is no copper.
    let keepOut = b.track(t, 100, 0, 200, 0, flags: 0x0200)
    // An octagonal pad edge within the chord tolerance of the track's round end: undecided, left out and counted.
    let shape = PadShape(shape: 3, sizeX: CopperBoard.m(40), sizeY: CopperBoard.m(40))
    let edge = Double(CopperBoard.m(105)) + Double(CopperBoard.m(20)) + 50
    let octagon = b.board.pads.append(Pad(header: .init(layer: t, net: b.gnd), designator: "2", x: Int64(edge), y: 0, top: shape, middle: shape, bottom: shape,
                                          holeSize: 0, rotation: 0, plated: false, stackMode: 0))
    let result = b.connected(seed, level: .copper)
    #expect(result.objects == [seed])
    #expect(result.uncertain == 1)
    #expect(!result.objects.contains(keepOut) && !result.objects.contains(.primitive(b.board.document, PrimitiveRef(.pads, octagon.slot))))
    #expect(!PCBCopperConnectivity.isCopper(keepOut, in: PCBPicker(scene: PCBScene(b.board), board: b.board, index: SpatialIndex(b.board))))
}

@Test func arcsJoinTrackRunsAtTheirEnds() {
    var b = CopperBoard(), t = CopperBoard.top
    let seed = b.track(t, 0, 0, 100, 0)
    // A quarter arc from (100,0) round to (200,100), then a track on from there.
    let arc = b.board.arcs.append(Arc(header: .init(layer: t, net: b.gnd), centerX: CopperBoard.m(100), centerY: CopperBoard.m(100), radius: CopperBoard.m(100),
                                      startAngle: 270, endAngle: 360, width: CopperBoard.m(10)))
    let after = b.track(t, 200, 100, 200, 200)
    // Inside the arc's bend, clear of its stroke.
    let inside = b.track(t, 120, 80, 130, 80)
    let result = b.connected(seed, level: .trackRun)
    #expect(result.objects == [seed, .primitive(b.board.document, PrimitiveRef(.arcs, arc.slot)), after])
    #expect(!result.objects.contains(inside) && result.uncertain == 0)
}

/// A non-plated pad's top and bottom lands are separate copper: reaching one never crosses to the other layer.
@Test func nonPlatedPadsDoNotJoinLayers() {
    var b = CopperBoard()
    let top = b.track(CopperBoard.top, 0, 0, 100, 0), npth = b.pad(CopperBoard.multi, 100, 0, hole: 20, plated: false)
    let bottom = b.track(CopperBoard.bottom, 100, 0, 200, 0)
    #expect(b.connected(top, level: .copper).objects == [top, npth])
    #expect(b.connected(bottom, level: .copper).objects == [bottom, npth])
}

/// A shelved pour is drawn but no copper: never reached, never a seed.
@Test func shelvedPoursAreNoCopper() throws {
    var b = CopperBoard(), t = CopperBoard.top
    let seed = b.track(t, 0, 0, 100, 0)
    let pour = b.board.polygons.append(Polygon(layer: t, net: b.gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: true, outline: 0))
    let range = b.board.contours.append(outline: [ContourPoint(x: CopperBoard.m(50), y: CopperBoard.m(-20)), .init(x: CopperBoard.m(150), y: CopperBoard.m(-20)),
                                                  .init(x: CopperBoard.m(150), y: CopperBoard.m(20)), .init(x: CopperBoard.m(50), y: CopperBoard.m(20))])
    b.board.regions.append(Region(header: .init(layer: t, polygon: pour), kind: 0, contours: range))
    #expect(b.connected(seed, level: .copper).objects == [seed])
    let picker = PCBPicker(scene: PCBScene(b.board), board: b.board, index: SpatialIndex(b.board))
    #expect(!PCBCopperConnectivity.isCopper(.polygon(try #require(PolygonID(b.board.document, pour.slot))), in: picker))
    #expect(!PCBCopperConnectivity.isCopper(.primitive(b.board.document, PrimitiveRef(.regions, 0)), in: picker))
}

/// A long chain is reached once per land; a cancelled traversal stops at its seeds (the session then throws).
/// A free Multi-Layer track touches copper on every copper layer, like a plated pad land.
@Test func freeMultiLayerPrimitivesTouchEveryCopperLayer() {
    var b = CopperBoard()
    let top = b.track(CopperBoard.top, 0, 0, 100, 0), multi = b.track(CopperBoard.multi, 100, 0, 200, 0)
    let bottom = b.track(CopperBoard.bottom, 200, 0, 300, 0), inner = b.track(CopperBoard.inner, 150, 0, 150, 100)
    let apart = b.track(CopperBoard.bottom, 0, 500, 100, 500)
    let result = b.connected(top, level: .copper)
    #expect(result.objects == [top, multi, bottom, inner])
    #expect(!result.objects.contains(apart))
    // From the other side too.
    #expect(b.connected(bottom, level: .copper).objects == [top, multi, bottom, inner])
}

/// Stroke text on a copper layer is copper (reached by its drawn strokes, under the text's identity).
@Test func copperTextIsFollowedByItsStrokes() {
    var b = CopperBoard()
    let seed = b.track(CopperBoard.top, -100, 0, 0, 0)
    b.board.texts.append(.init(header: .init(layer: CopperBoard.top, net: b.gnd), x: CopperBoard.m(3), y: CopperBoard.m(-5), height: CopperBoard.m(40), strokeWidth: CopperBoard.m(6), rotation: 0, mirrored: false, kind: 0, font: "", text: "A", strokeFont: 1))
    let far = b.board.texts.append(.init(header: .init(layer: CopperBoard.top, net: b.gnd), x: CopperBoard.m(800), y: 0, height: CopperBoard.m(40), strokeWidth: CopperBoard.m(6), rotation: 0, mirrored: false, kind: 0, font: "", text: "A", strokeFont: 1))
    let d = b.board.document, text = ObjectRef.primitive(d, PrimitiveRef(.texts, 0))
    let result = b.connected(seed, level: .copper)
    #expect(result.objects == [seed, text] && !result.objects.contains(.primitive(d, PrimitiveRef(.texts, far.slot))))
}

/// A TrueType text is several pieces of copper: a track on one letter reaches the text and the tracks on that letter, not a
/// track on another letter.
@Test func trueTypeTextIsReachedGlyphByGlyph() throws {
    var b = CopperBoard()
    b.board.texts.append(.init(header: .init(layer: CopperBoard.top, net: b.gnd), x: 0, y: 0, height: CopperBoard.m(100), strokeWidth: CopperBoard.m(6), rotation: 0, mirrored: false, kind: 1, font: "Helvetica", text: "I    I", strokeFont: nil))
    let object = try #require(PCBScene(b.board).objects.first { $0.identity.pcb?.kind == .texts })
    let glyphs = PCBCopperConnectivity.glyphShapes(object)
    try #require(glyphs.count == 2)
    func track(at p: ScenePoint) -> ObjectRef {
        let t = Int64(p.x), u = Int64(p.y)
        let id = b.board.tracks.append(Track(header: .init(layer: CopperBoard.top, net: b.gnd), startX: t, startY: u, endX: t, endY: u + 20_000, width: CopperBoard.m(2)))
        return .primitive(b.board.document, PrimitiveRef(.tracks, id.slot))
    }
    func middle(_ g: PCBManufacturingConnectivity.Shape) -> ScenePoint { .init(x: (g.bounds.minX + g.bounds.maxX) / 2, y: (g.bounds.minY + g.bounds.maxY) / 2) }
    let first = track(at: middle(glyphs[0])), firstToo = track(at: middle(glyphs[0])), last = track(at: middle(glyphs[1]))
    let text = ObjectRef.primitive(b.board.document, PrimitiveRef(.texts, 0))
    let result = b.connected(first, level: .copper)
    #expect(result.objects.isSuperset(of: [first, firstToo, text]) && !result.objects.contains(last))
}

/// A chain that reaches a second glyph after the text was processed requeues the text: the track on that glyph's far end is
/// reached, one on a third glyph is not, and the traversal ends.
@Test func aSecondGlyphReachedLaterRequeuesTheText() throws {
    var b = CopperBoard()
    b.board.texts.append(.init(header: .init(layer: CopperBoard.top, net: b.gnd), x: 0, y: 0, height: CopperBoard.m(100), strokeWidth: CopperBoard.m(6), rotation: 0, mirrored: false, kind: 1, font: "Helvetica", text: "I    I    I", strokeFont: nil))
    let object = try #require(PCBScene(b.board).objects.first { $0.identity.pcb?.kind == .texts })
    let glyphs = PCBCopperConnectivity.glyphShapes(object)
    try #require(glyphs.count == 3)
    func add(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> ObjectRef {
        let id = b.board.tracks.append(Track(header: .init(layer: CopperBoard.top, net: b.gnd), startX: Int64(x1), startY: Int64(y1), endX: Int64(x2), endY: Int64(y2), width: CopperBoard.m(2)))
        return .primitive(b.board.document, PrimitiveRef(.tracks, id.slot))
    }
    func mid(_ g: PCBManufacturingConnectivity.Shape) -> ScenePoint { .init(x: (g.bounds.minX + g.bounds.maxX) / 2, y: (g.bounds.minY + g.bounds.maxY) / 2) }
    let m0 = mid(glyphs[0]), m1 = mid(glyphs[1]), h = glyphs[1].bounds.maxY - glyphs[1].bounds.minY
    let seed = add(m0.x, m0.y, m0.x, m0.y + 1000), bridge = add(m0.x, m0.y, m1.x, m1.y)
    let down = add(m1.x, glyphs[1].bounds.minY + 0.1 * h, m1.x, glyphs[1].bounds.minY + 0.2 * h)
    let m2 = mid(glyphs[2]), third = add(m2.x, m2.y, m2.x, m2.y + 1000)
    let text = ObjectRef.primitive(b.board.document, PrimitiveRef(.texts, 0))
    let result = b.connected(seed, level: .copper)
    #expect(result.objects.isSuperset(of: [seed, bridge, down, text]) && !result.objects.contains(third))
}

@Test func cancelledTraversalStopsAtTheSeeds() async {
    var b = CopperBoard()
    let first = b.track(CopperBoard.top, 0, 0, 10, 0)
    for x: Int64 in stride(from: 10, to: 2000, by: 10) { b.track(CopperBoard.top, x, 0, x + 10, 0) }
    let board = b.board, picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
    #expect(PCBCopperConnectivity.connected(from: [first], level: .copper, in: picker).objects.count == 200)
    let cancelled = Task { () -> PCBCopperConnectivity.Result in
        withUnsafeCurrentTask { $0?.cancel() }
        return PCBCopperConnectivity.connected(from: [first], level: .copper, in: picker)
    }
    #expect(await cancelled.value.objects == [first])
}

/// 2000 overlapping tracks on one layer: every land leaves the candidate pool once reached, so the traversal stays near-linear;
/// a cancellation seen inside the first scan stops there.
@Test func denseCopperIsNearLinearAndCancelsInsideAScan() async {
    var b = CopperBoard()
    let first = b.track(CopperBoard.top, 0, 0, 200, 0)
    for k: Int64 in 1..<2000 { b.track(CopperBoard.top, k % 100, k % 10, 200 + k % 100, k % 10) }
    let board = b.board, picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
    let clock = ContinuousClock(), start = clock.now
    #expect(PCBCopperConnectivity.connected(from: [first], level: .copper, in: picker).objects.count == 2000)
    #expect(PCBCopperConnectivity.connected(from: [first], level: .trackRun, in: picker).objects.count == 2000)
    #expect(clock.now - start < .seconds(10))
    let cancelled = Task { () -> PCBCopperConnectivity.Result in
        withUnsafeCurrentTask { $0?.cancel() }
        return PCBCopperConnectivity.connected(from: [first], level: .copper, in: picker)
    }
    #expect(await cancelled.value.objects == [first])
}

/// Flip Board in 3D: a half turn about the board's Y axis through the target (X and height change sign), zoom and target kept;
/// flipping twice is the original side.
@Test func flipped3DCameraViewsTheOtherSide() {
    var view = PCB3DViewState(); view.reset(radius: 20); view.pan(dx: 3, dy: 4)
    let flipped = view.flipped, a = view.position, b = flipped.position
    #expect(!view.showsBottom && flipped.showsBottom && flipped.distance == view.distance && flipped.targetX == 3 && flipped.targetY == 4)
    #expect(abs((b.x - 3) + (a.x - 3)) < 1e-9 && abs(b.y - a.y) < 1e-9 && abs(b.z + a.z) < 1e-9)
    #expect(!flipped.flipped.showsBottom && abs(flipped.flipped.position.x - a.x) < 1e-9)
}

/// Measurement for batch D (not asserted): on three small corpus boards with nets, Tab level 2 from a few copper seeds (netted
/// tracks outside pours, pads, vias) against the island of the seed in `PcbDrc`'s graph (contact edges from the rule check's pass,
/// barrels, planes). Prints both sizes and the symmetric difference of their primitive sets, one line per board.
@Test(.timeLimit(.minutes(8))) func islandsAgainstTabOnCorpusBoards() async throws {
    let names: Set<String> = ["bunny_brain_d.pcbdoc", "sb0041b.pcbdoc"]  // the two smallest: DM3370 cost minutes in Debug
    var ran = 0
    for url in Corpus.files(keys: [.fileSizeKey]) where names.contains(url.lastPathComponent.lowercased()) {
        guard (try? FileHandle(forReadingFrom: url).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) else { continue }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && $0.kind == "Clearance" }
        guard !rules.isEmpty else { continue }
        let scene = PCBScene(board), index = SpatialIndex(board), picker = PCBPicker(scene: scene, board: board, index: index)
        let drc = PcbDrc(board, scene: scene, rules: rules, index: index)
        var seeds: [PrimitiveRef] = board.tracks.ids.filter { board.tracks[$0]?.header.net != nil && board.tracks[$0]?.header.polygon == nil }.prefix(3).map { PrimitiveRef(.tracks, $0.slot) }
        seeds += board.pads.ids.filter { board.pads[$0]?.header.net != nil }.prefix(3).map { PrimitiveRef(.pads, $0.slot) }
        seeds += board.vias.ids.filter { board.vias[$0]?.header.net != nil }.prefix(2).map { PrimitiveRef(.vias, $0.slot) }
        guard !seeds.isEmpty else { continue }
        ran += 1
        var onlyTab = 0, onlyIsland = 0, tabTotal = 0, islandTotal = 0, noNode = 0
        for ref in seeds {
            let tab = PCBCopperConnectivity.connected(from: [.primitive(board.document, ref)], level: .copper, in: picker)
            let tabRefs = Set(tab.objects.compactMap { if case let .primitive(_, r) = $0 { r } else { nil } })
            guard let node = drc.connectivity.ids.keys.first(where: { switch $0 { case let .land(r, _), let .barrel(r): r == ref; case .plane, .splitPlane: false } }),
                  let island = drc.connectivity.island(of: node) else { noNode += 1; continue }
            let islandRefs = Set((drc.connectivity.members[island] ?? []).compactMap { i -> PrimitiveRef? in
                guard drc.connectivity.infos[i].live else { return nil }
                switch drc.connectivity.infos[i].node { case let .land(r, _), let .barrel(r): return r; case .plane, .splitPlane: return nil }
            })
            tabTotal += tabRefs.count; islandTotal += islandRefs.count
            onlyTab += tabRefs.subtracting(islandRefs).count; onlyIsland += islandRefs.subtracting(tabRefs).count
        }
        print("tab-vs-islands \(url.lastPathComponent): \(seeds.count) seeds (\(noNode) without a node), tab \(tabTotal) objects, islands \(islandTotal) primitives, only tab \(onlyTab), only island \(onlyIsland)")
    }
    if ran == 0 { try Test.cancel("no binary PcbDoc with a Clearance rule and nets among bunny_brain_D, SB0041B under \(Corpus.root.path)") }
}
