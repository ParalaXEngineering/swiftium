import AltiumFormats
import CoreGraphics
import CoreText
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// Pick rules (E0.4) on a generated board: U1 on top (pad 1, silkscreen above and below, a hidden designator far below, a
/// visible comment above), a GND track on L1 through a drilled via at 3000,0, a GND fill on L2 under it all, a two-piece GND
/// pour on L3 and a free "REV A" on the top overlay.
private struct Fixture {
    static let top = PcbLayer(0x0100_0001), inner = PcbLayer(0x0100_0002), plane = PcbLayer(0x0100_0003), bottom = PcbLayer(0x0100_FFFF)
    static let overlay = PcbLayer(0x0100_0021), multi = PcbLayer(0x0103_000F)
    var board = Board()
    let u1: ComponentID, pour: PolygonID, gnd: NetID

    init() {
        for (i, layer) in [Self.top, Self.inner, Self.plane, Self.bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
        _ = board.layers.append(BoardLayer(layer: Self.overlay, name: "Top Overlay", stackPosition: nil))
        gnd = board.nets.append(Net(name: "GND"))
        u1 = board.components.append(Component(layer: Self.top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "QFN", nameVisible: false, commentVisible: true))
        let shape = PadShape(shape: 2, sizeX: 600, sizeY: 400)
        board.pads.append(Pad(header: .init(layer: Self.top, net: gnd, component: u1), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                              holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        for y: Int64 in [-1000, 1000] {
            board.tracks.append(Track(header: .init(layer: Self.overlay, component: u1), startX: -1000, startY: y, endX: 1000, endY: y, width: 50))
        }
        board.texts.append(PcbText(header: .init(layer: Self.overlay, component: u1), x: 0, y: -4000, height: 500, strokeWidth: 50, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "U1", isDesignator: true))
        board.texts.append(PcbText(header: .init(layer: Self.overlay, component: u1), x: 0, y: 4000, height: 500, strokeWidth: 50, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "QFN", isComment: true))
        board.texts.append(PcbText(header: .init(layer: Self.overlay), x: 5000, y: 5000, height: 500, strokeWidth: 50, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "REV A"))
        board.tracks.append(Track(header: .init(layer: Self.top, net: gnd), startX: 0, startY: 0, endX: 5000, endY: 0, width: 100))
        board.vias.append(Via(header: .init(layer: Self.multi, net: gnd), x: 3000, y: 0, diameter: 400, holeSize: 200, startLayer: Self.top, endLayer: Self.bottom))
        board.fills.append(Fill(header: .init(layer: Self.inner, net: gnd), x1: -3000, y1: -3000, x2: 8000, y2: 3000, rotation: 0))
        pour = board.polygons.append(Polygon(layer: Self.plane, net: gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
        for x: Int64 in [0, 900] {
            let range = board.contours.append(outline: [ContourPoint(x: x, y: 5000), .init(x: x + 1000, y: 5000), .init(x: x + 1000, y: 6000), .init(x: x, y: 6000)])
            board.regions.append(Region(header: .init(layer: Self.plane, polygon: pour), kind: 0, contours: range))
        }
    }

    var picker: PCBPicker { let scene = PCBScene(board); return PCBPicker(scene: scene, board: board, index: SpatialIndex(board)) }
}

private func titles(_ picker: PCBPicker, _ x: Double, _ y: Double, hidden: Set<PcbLayer> = []) -> [String] {
    picker.candidates(at: .init(x: x, y: y), tolerance: 4, hidden: hidden).map(\.title)
}

/// pcb-copper C2a: a polygon with no live piece draws its outline (identity `.polygon`) and is picked on the outline or inside it;
/// the poured polygon of the fixture is not listed as unpoured.
@Test func anUnpouredPolygonIsDrawnAndPicked() throws {
    var fixture = Fixture()
    let outline = fixture.board.shapeOutlines.append([(0, 20_000), (4_000, 20_000), (4_000, 24_000), (0, 24_000), (0, 20_000)].map { ShapeVertex(x: $0.0, y: $0.1) })
    let bare = fixture.board.polygons.append(Polygon(layer: Fixture.top, net: fixture.gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    #expect(PCBSceneBuilder.unpouredPolygons(fixture.board) == [bare.slot])
    let picker = fixture.picker
    let drawn = picker.scene.objects.filter { $0.identity == .polygon(bare.slot) }
    #expect(drawn.count == 5)
    // DF-1250: the translucent tint fill comes first, before the outline tracks; artwork has neither.
    #expect(drawn[0].blendMode == .tint && drawn.dropFirst().allSatisfy { $0.blendMode == .normal })
    if case .polygon = drawn[0].geometry {} else { Issue.record("the fill is not a polygon") }
    #expect(PCBSceneBuilder.polygonFill(bare.slot, in: fixture.board).count == 1)
    #expect(PCBScene(fixture.board, artwork: true).objects.allSatisfy { $0.identity != .polygon(bare.slot) })
    #expect(picker.candidates(at: .init(x: 2_000, y: 22_000), tolerance: 4).first?.object == .polygon(bare))
    #expect(picker.candidates(at: .init(x: 20_000, y: 22_000), tolerance: 4).allSatisfy { $0.object != .polygon(bare) })
    #expect(picker.objects(ownedBy: [], polygons: [bare.slot], texts: false).count == 4)
}

/// An unpoured polygon's arc edge (FLIME convention: the arc vertex starts the arc to the next corner) is drawn along the arc, not as a chord.
@Test func anUnpouredPolygonArcEdgeIsDrawnAsAnArc() throws {
    var fixture = Fixture()
    let arc = ShapeVertex(x: 0, y: 20_000, isArc: true, centerX: 2_000, centerY: 20_000, radius: 2_000, startAngle: 180, endAngle: 360)
    let outline = fixture.board.shapeOutlines.append([arc, ShapeVertex(x: 4_000, y: 20_000), ShapeVertex(x: 4_000, y: 24_000), ShapeVertex(x: 0, y: 24_000)])
    let bare = fixture.board.polygons.append(Polygon(layer: Fixture.top, net: fixture.gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    let ends = PCBSceneBuilder.polygonOutline(bare.slot, in: fixture.board).compactMap { object -> ScenePoint? in
        if case .track(let start, _, _) = object.geometry { return start } else { return nil }
    }
    #expect(ends.count > 4)
    #expect(ends.contains { $0.y < 19_000 })
    #expect(ends.allSatisfy { $0.y >= 20_000 || abs(hypot($0.x - 2_000, $0.y - 20_000) - 2_000) < 2 })
}

/// B1320: a poured polygon moved or reshaped on the canvas loses its pieces; the picker of the new version (reusing the old one
/// or fresh) picks it on its outline and inside it.
@Test func aPolygonUnpouredByAnEditIsPickedAgain() throws {
    var old = Fixture().board
    let outline = old.shapeOutlines.append([(0, 20_000), (4_000, 20_000), (4_000, 24_000), (0, 24_000), (0, 20_000)].map { ShapeVertex(x: $0.0, y: $0.1) })
    let pour = old.polygons.append(Polygon(layer: Fixture.plane, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    old.tracks.append(Track(header: .init(layer: Fixture.plane, polygon: pour), startX: 0, startY: 21_000, endX: 4_000, endY: 21_000, width: 100))
    let previous = PCBPicker(scene: PCBScene(old), board: old, index: SpatialIndex(old))
    let edits = [try BoardDelta.polygonMoved(pour, by: 10_000, 0, in: old), try BoardDelta.polygonVertexMoved(pour, vertex: 2, to: SchematicPoint(x: 5_000, y: 25_000), in: old)]
    for (n, edit) in edits.enumerated() {
        let board = try edit.applied(to: old).board
        #expect(PCBSceneBuilder.unpouredPolygons(board) == [pour.slot], "edit \(n)")
        let scene = PCBScene(board), index = SpatialIndex(board)
        let x = n == 0 ? 12_000.0 : 2_000.0
        for (label, picker) in [("reused", PCBPicker(scene: scene, board: board, index: index, reusing: previous)), ("fresh", PCBPicker(scene: scene, board: board, index: index))] {
            #expect(picker.polygonPieces[pour.slot] == nil, "edit \(n) \(label) pieces")
            #expect(picker.candidates(at: .init(x: x, y: 22_000), tolerance: 4).first?.object == .polygon(pour), "edit \(n) \(label) inside")
            #expect(picker.candidates(at: .init(x: x + 2_000, y: 20_000), tolerance: 4).first?.object == .polygon(pour), "edit \(n) \(label) outline")
            // The selection's highlight (and the handles that hang on it) needs the outline shapes.
            #expect(picker.shapes(of: [.polygon(pour)]).filter { $0.identity == .polygon(pour.slot) }.count == 4, "edit \(n) \(label) selection shapes")
            #expect(picker.candidates(at: .init(x: x, y: 22_000), tolerance: 4, current: Fixture.plane).first?.object == .polygon(pour), "edit \(n) \(label) on its layer")
        }
    }
}

/// DF-1460: a canvas polygon edit (its pieces removed, its outline appended), a repour's piece appended (delta B), their undos and
/// a redo each patch the previous version's scene (equal to the full build, the polygon's tint fill and outline placed between the
/// layer's pieces and its text), its spatial index (the same hits as a fresh one) and its picker (no scan of every scene object).
@Test func polygonEditsPatchSceneIndexAndPicker() throws {
    var old = Fixture().board
    let outline = old.shapeOutlines.append([(0, 20_000), (4_000, 20_000), (4_000, 24_000), (0, 24_000), (0, 20_000)].map { ShapeVertex(x: $0.0, y: $0.1) })
    let pour = old.polygons.append(Polygon(layer: Fixture.top, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    old.tracks.append(Track(header: .init(layer: Fixture.top, polygon: pour), startX: 0, startY: 21_000, endX: 4_000, endY: 21_000, width: 100))
    func ring(_ x: Int64) -> [ContourPoint] { [.init(x: x + 100, y: 20_100), .init(x: x + 3_900, y: 20_100), .init(x: x + 3_900, y: 23_900), .init(x: x + 100, y: 23_900)] }
    let first = old.contours.append(outline: ring(0))
    old.regions.append(Region(header: .init(layer: Fixture.top, polygon: pour), kind: 0, contours: first))
    // Each region's ShapeBasedRegions6 twin at its slot (a removed piece takes its twin with it).
    for s in 0..<old.regions.slotCount {
        let row = old.regions.columns.row(at: s, document: old.document)
        let twin = old.shapeOutlines.append(old.contours[row.contours.lowerBound].map { ShapeVertex(x: $0.x.whole, y: $0.y.whole) })
        old.shapeBasedRegions.append(ShapeBasedRegion(header: row.header, kind: 0, outline: twin, holes: 0..<0))
    }
    old.texts.append(PcbText(header: .init(layer: Fixture.top), x: 9_000, y: 9_000, height: 500, strokeWidth: 50, rotation: 0, mirrored: false, kind: 0, font: "", text: "TOP", strokeFont: 1))
    let moved = try BoardDelta.polygonMoved(pour, by: 10_000, 0, in: old).applied(to: old).board
    let reshaped = try BoardDelta.polygonVertexMoved(pour, vertex: 2, to: SchematicPoint(x: 15_000, y: 25_000), in: moved).applied(to: moved).board
    var repoured = reshaped
    let second = repoured.contours.append(outline: ring(10_000))
    repoured.regions.append(Region(header: .init(layer: Fixture.top, polygon: pour), kind: 0, contours: second))
    // A delete (the slot stays dead in the table; the poured one takes its pieces with it).
    let deletedMoved = try BoardDelta.polygonRemoved(pour, in: moved).applied(to: moved).board, deletedOld = try BoardDelta.polygonRemoved(pour, in: old).applied(to: old).board
    func layers(_ index: SpatialIndex) -> [PcbLayer: Set<PrimitiveRef>] {
        Dictionary(uniqueKeysWithValues: index.layers.map { layer in
            var refs = Set<PrimitiveRef>()
            index.forEach(on: layer, intersecting: BoundingBox(minX: .min / 2, minY: .min / 2, maxX: .max / 2, maxY: .max / 2)) { refs.insert($0) }
            return (layer, refs)
        })
    }
    var scene = PCBScene(old), index = SpatialIndex(old), picker = PCBPicker(scene: scene, board: old, index: index)
    #expect(scene.objects.allSatisfy { $0.identity != .polygon(pour.slot) })
    for (label, a, b, unpoured) in [("move", old, moved, true), ("reshape", moved, reshaped, true), ("repour", reshaped, repoured, false), ("undo repour", repoured, reshaped, true),
                                    ("undo reshape", reshaped, moved, true), ("undo move", moved, old, false), ("redo move", old, moved, true),
                                    ("delete unpoured", moved, deletedMoved, false), ("undo delete unpoured", deletedMoved, moved, true),
                                    ("redo delete unpoured", moved, deletedMoved, false), ("undo delete and move", deletedMoved, old, false),
                                    ("delete poured", old, deletedOld, false), ("undo delete poured", deletedOld, old, false), ("redo delete poured", old, deletedOld, false)] {
        let patched = try #require(PCBScene(patching: scene, from: a, to: b), "\(label) scene fell back"), full = PCBScene(b)
        #expect(patched.objects == full.objects && patched.layers == full.layers && patched.bounds == full.bounds, "\(label) scene")
        #expect(patched.issues.map { "\(String(describing: $0.object)) \($0.message)" } == full.issues.map { "\(String(describing: $0.object)) \($0.message)" }, "\(label) issues")
        #expect(patched.objects.contains { $0.identity == .polygon(pour.slot) } == unpoured, "\(label) outline drawn")
        let patchedIndex = try #require(SpatialIndex(patching: index, from: a, to: b), "\(label) index fell back")
        #expect(layers(patchedIndex) == layers(SpatialIndex(b)), "\(label) index")
        #if DEBUG
        WorkCount.track(b.document)
        #endif
        let reused = PCBPicker(scene: patched, board: b, index: patchedIndex, reusing: picker), fresh = PCBPicker(scene: patched, board: b, index: SpatialIndex(b))
        #if DEBUG
        #expect(WorkCount.count(.pickerScan, b.document) == 0, "\(label) picker scans")
        WorkCount.untrack(b.document)
        #endif
        #expect(reused.layerChoices == fresh.layerChoices && reused.polygonPieces == fresh.polygonPieces && reused.slack == fresh.slack, "\(label) picker facts")
        let refs = PrimitiveKind.allCases.flatMap { kind in (0..<b.table(kind).slotCount).map { PrimitiveRef(kind, UInt32($0)) } }
        #expect(refs.map { Array(reused.objects(of: $0)) } == refs.map { Array(fresh.objects(of: $0)) }, "\(label) picker objects")
        (scene, index, picker) = (patched, patchedIndex, reused)
    }
}

/// DF-1252: a rectangle picks an unpoured polygon: enclosing needs the whole outline inside, crossing an edge or the rectangle
/// inside the polygon; elsewhere or on a hidden layer it does not.
@Test func aRectangleSelectsAnUnpouredPolygon() throws {
    var fixture = Fixture()
    let outline = fixture.board.shapeOutlines.append([(0, 20_000), (4_000, 20_000), (4_000, 24_000), (0, 24_000), (0, 20_000)].map { ShapeVertex(x: $0.0, y: $0.1) })
    let bare = fixture.board.polygons.append(Polygon(layer: Fixture.top, net: fixture.gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    let picker = fixture.picker
    func hit(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, enclosing: Bool, hidden: Set<PcbLayer> = []) -> Bool? {
        picker.unpouredPolygonHits(SceneBounds(minX: x0, minY: y0, maxX: x1, maxY: y1), enclosing: enclosing, hidden: hidden).first { $0.polygon == bare }?.hit
    }
    // The outline is drawn 10,000 wide (1 mil), so the rectangles clear its stroke.
    #expect(hit(-8_000, 12_000, 12_000, 32_000, enclosing: true) == true)
    #expect(hit(-8_000, 12_000, 2_000, 32_000, enclosing: true) == false)
    #expect(hit(3_000, 21_000, 20_000, 22_000, enclosing: false) == true)
    #expect(hit(1_000, 21_000, 2_000, 22_000, enclosing: false) == true)
    #expect(hit(40_000, 21_000, 42_000, 22_000, enclosing: false) == false)
    #expect(hit(-8_000, 12_000, 12_000, 32_000, enclosing: true, hidden: [Fixture.top]) == nil)
}

/// C2: a picker reusing the previous version's after rows were added and removed (a free track, a via, an owned track, a stroke
/// text) equals a fresh picker in its object lists, footprints, opening slack and board-wide facts, without a scan of every
/// scene object; a row added as a pour piece adjusts the piece counts; one removed from a layer it alone used rebuilds the facts.
@Test func pickerReuseFollowsAddedAndRemovedRows() throws {
    let fixture = Fixture(), before = fixture.board
    var added = before
    let track = added.tracks.append(Track(header: .init(layer: Fixture.top, net: fixture.gnd), startX: 0, startY: 2000, endX: 5000, endY: 2000, width: 100))
    _ = added.vias.append(Via(header: .init(layer: Fixture.multi, net: fixture.gnd), x: 6000, y: 2000, diameter: 400, holeSize: 200, startLayer: Fixture.top, endLayer: Fixture.bottom))
    _ = added.tracks.append(Track(header: .init(layer: Fixture.overlay, component: fixture.u1), startX: -2000, startY: -1000, endX: -2000, endY: 1000, width: 50))
    // A known stroke font: an unknown one is a font substitution issue naming the text, which makes the scene patch fall back.
    _ = added.texts.append(PcbText(header: .init(layer: Fixture.overlay), x: 7000, y: 7000, height: 500, strokeWidth: 50, rotation: 0, mirrored: false, kind: 0, font: "", text: "NEW", strokeFont: 1))
    var removed = added
    try removed.tracks.remove(track)
    try removed.tracks.remove(try #require(TrackID(before.document, 0)))
    func expectReuse(_ old: Board, _ new: Board, scans: Int, _ label: String) throws -> PCBPicker {
        let previous = PCBPicker(scene: PCBScene(old), board: old, index: SpatialIndex(old))
        let scene = try #require(PCBScene(patching: previous.scene, from: old, to: new), "\(label) fell back")
        #if DEBUG
        WorkCount.track(new.document); defer { WorkCount.untrack(new.document) }
        #endif
        let picker = PCBPicker(scene: scene, board: new, index: SpatialIndex(new), reusing: previous), fresh = PCBPicker(scene: scene, board: new, index: SpatialIndex(new))
        #if DEBUG
        #expect(WorkCount.count(.pickerScan, new.document) == scans, "\(label) picker scans")
        #endif
        #expect(picker.layerChoices == fresh.layerChoices && picker.polygonPieces == fresh.polygonPieces && picker.copper == fresh.copper && picker.slack == fresh.slack, "\(label) facts")
        #expect(Set(picker.footprints.map { "\($0.component) \($0.layer.rawValue) \($0.bounds)" }) == Set(fresh.footprints.map { "\($0.component) \($0.layer.rawValue) \($0.bounds)" }), "\(label) footprints")
        let refs = PrimitiveKind.allCases.flatMap { kind in (0..<new.table(kind).slotCount).map { PrimitiveRef(kind, UInt32($0)) } }
        #expect(refs.map { Array(picker.objects(of: $0)) } == refs.map { Array(fresh.objects(of: $0)) }, "\(label) object lists")
        // The owner rows (reused when no owner changed, else rebuilt) list what a fresh build lists.
        func owned(_ p: PCBPicker) -> Set<SceneIdentity> { Set(p.objects(ownedBy: [fixture.u1.slot], polygons: [fixture.pour.slot]).map(\.identity)) }
        #expect(owned(picker) == owned(fresh), "\(label) owner rows")
        return picker
    }
    _ = try expectReuse(before, added, scans: 0, "added")
    _ = try expectReuse(added, removed, scans: 0, "removed")
    _ = try expectReuse(added, before, scans: 1, "undone") // the removed via's openings reached as far as the slack: the facts are scanned
    #expect(titles(try expectReuse(before, added, scans: 0, "picks"), 6000, 2000) == ["Via · GND · L1-L4"])
    // A skipped version: an owned track appended and removed between two pickers leaves a dead row, which the owner rows list, and
    // the undo that revives it must find it there.
    var live = before
    let revived = live.tracks.append(Track(header: .init(layer: Fixture.overlay, component: fixture.u1), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
    var dead = live
    try dead.tracks.remove(revived)
    func built(_ board: Board, reusing previous: PCBPicker? = nil) -> PCBPicker { PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board), reusing: previous) }
    let middle = built(dead, reusing: built(before)), chained = built(live, reusing: middle), direct = built(live)
    func ownedBy(_ p: PCBPicker) -> Set<SceneIdentity> { Set(p.objects(ownedBy: [fixture.u1.slot], polygons: []).map(\.identity)) }
    #expect(ownedBy(chained) == ownedBy(direct) && ownedBy(chained).count > ownedBy(middle).count, "revived owned row")
    // A new pour piece changes the piece count (kept facts, the count adjusted); the only object of a layer removed changes the
    // layer menu: the facts are rebuilt.
    var piece = before
    let range = piece.contours.append(outline: [ContourPoint(x: 3000, y: 5000), .init(x: 4000, y: 5000), .init(x: 4000, y: 6000), .init(x: 3000, y: 6000)])
    piece.regions.append(Region(header: .init(layer: Fixture.plane, polygon: fixture.pour), kind: 0, contours: range))
    let pieces = PCBPicker(scene: PCBScene(piece), board: piece, index: SpatialIndex(piece), reusing: PCBPicker(scene: PCBScene(before), board: before, index: SpatialIndex(before)))
    #expect(pieces.polygonPieces[fixture.pour.slot] == 3)
    var alone = before
    let mechanical = alone.tracks.append(Track(header: .init(layer: PcbLayer(0x0102_0003)), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
    var gone = alone
    try gone.tracks.remove(mechanical)
    let previous = PCBPicker(scene: PCBScene(alone), board: alone, index: SpatialIndex(alone))
    #expect(previous.layerChoices.plain.contains(PcbLayer(0x0102_0003)))
    let after = PCBPicker(scene: try #require(PCBScene(patching: previous.scene, from: alone, to: gone)), board: gone, index: SpatialIndex(gone), reusing: previous)
    #expect(!after.layerChoices.plain.contains(PcbLayer(0x0102_0003)) && after.layerChoices == PCBPicker(scene: after.scene, board: gone, index: after.index).layerChoices)
}

@Test func aClickInADrillHoleMissesTheCopperAroundIt() {
    let picker = Fixture().picker
    // The through via's drill spans L1-L4: the track through it (L1) and the fill under it (L2) have no copper in the hole.
    #expect(titles(picker, 3000, 0) == ["Via · GND · L1-L4"])
    #expect(titles(picker, 3050, 30) == ["Via · GND · L1-L4"])
    // On the via's ring everything there is copper again, smallest first.
    #expect(titles(picker, 3150, 0) == ["Via · GND · L1-L4", "Track · GND · L1", "Fill · GND · L2"])
}

/// A blind L1-L2 via drills only its span: in its hole the L2 fill is gone, the L3 fill under it stays.
@Test func aBlindViaLeavesTheCopperBelowItsSpan() {
    var f = Fixture()
    f.board.vias.append(Via(header: .init(layer: Fixture.multi, net: f.gnd), x: 7000, y: 2000, diameter: 400, holeSize: 200, startLayer: Fixture.top, endLayer: Fixture.inner))
    f.board.fills.append(Fill(header: .init(layer: Fixture.plane), x1: 6000, y1: 1000, x2: 8000, y2: 2900, rotation: 0))
    let picker = f.picker
    #expect(picker.drillLayers(PrimitiveRef(.vias, 1)) == [Fixture.top, Fixture.inner, Fixture.multi])
    #expect(titles(picker, 7000, 2000) == ["Via · GND · L1-L2", "Fill · L3"])
    // Off the drill both fills are there again.
    #expect(titles(picker, 7150, 2000) == ["Via · GND · L1-L2", "Fill · L3", "Fill · GND · L2"])
}

@Test func hiddenLayersAreNeverPicked() {
    let picker = Fixture().picker
    #expect(titles(picker, 4000, 0, hidden: [Fixture.top]) == ["Fill · GND · L2"])
    #expect(titles(picker, 4000, 0, hidden: [Fixture.inner]) == ["Track · GND · L1"])
    #expect(titles(picker, 3150, 0, hidden: Set(picker.scene.layers.compactMap(\.pcb))).isEmpty)
}

/// Hidden objects (a designator the component hides) are not in the scene, so neither they nor their component pick there;
/// the visible comment stands for its component, free text lists itself.
@Test func onlyVisibleTextPicks() {
    let picker = Fixture().picker
    #expect(titles(picker, 100, -3900).isEmpty)
    // On the stroke centrelines: the left strokes of the comment's Q and of REV A's R.
    #expect(titles(picker, 0, 4250) == ["Component U1 · Top"])
    #expect(titles(picker, 5000, 5250) == ["Text \"REV A\" · Top Overlay"])
}

/// A selected component highlights and frames its copper only: no silkscreen, and no text (the hidden designator far away, the
/// visible comment) stretching its frame.
@Test func aComponentFrameIsItsCopperWithoutHiddenText() {
    let f = Fixture(), picker = f.picker
    let shapes = picker.shapes(of: [.component(f.u1)])
    #expect(shapes.map(\.identity) == [.pcb(PrimitiveRef(.pads, 0))])
    var frame = SceneBounds.empty
    for shape in shapes { frame.include(SceneHit.bounds(shape.geometry)) }
    #expect(frame == SceneBounds(minX: -300, minY: -200, maxX: 300, maxY: 200))
}

/// DF-811: the owner index lists what a pass over the scene by header columns finds (texts included unless left out).
@Test func ownedObjectsEqualASceneScanByOwner() {
    let f = Fixture(), picker = f.picker
    let headers = PrimitiveKind.allCases.map { f.board.table($0).header }
    func scan(_ owned: (PrimitiveRef, HeaderColumns, Int) -> Bool) -> [SceneIdentity] {
        picker.scene.objects.filter { o in o.identity.pcb.map { owned($0, headers[Int($0.kind.rawValue)], Int($0.slot)) } ?? false }.map(\.identity)
    }
    func same(_ a: [PCBSceneObject], _ b: [SceneIdentity]) -> Bool { a.count == b.count && Set(a.map(\.identity)) == Set(b) }
    let mine = picker.objects(ownedBy: [f.u1.slot])
    #expect(mine.contains { $0.identity == .pcb(PrimitiveRef(.texts, 1)) } && same(mine, scan { $1.component[$2] == f.u1.slot }))
    #expect(same(picker.objects(ownedBy: [f.u1.slot], texts: false), scan { $0.kind != .texts && $1.component[$2] == f.u1.slot }))
    #expect(same(picker.objects(ownedBy: [], polygons: [f.pour.slot]), scan { $1.polygon[$2] == f.pour.slot }))
    #expect(picker.objects(ownedBy: [f.u1.slot + 1]).isEmpty)
}

@Test func componentsPickInsideTheirFootprintAndPoursPickOnce() throws {
    let f = Fixture(), picker = f.picker
    #expect(titles(picker, 0, 0) == ["Pad U1-1 · GND · L1", "Track · GND · L1", "Component U1 · Top", "Fill · GND · L2"])
    #expect(titles(picker, 500, 700) == ["Component U1 · Top", "Fill · GND · L2"])
    #expect(picker.pick(at: .init(x: 500, y: 700), tolerance: 4) == .component(f.u1))
    // Where the two pieces overlap: one entry, the pour selected whole, its net from the polygon.
    let pick = picker.candidates(at: .init(x: 950, y: 5500), tolerance: 4)
    #expect(pick.map(\.title) == ["Polygon · GND · L3"] && pick.first?.object == .polygon(f.pour))
    #expect(picker.net(at: .init(x: 950, y: 5500), tolerance: 4) == f.gnd)
    #expect(picker.shapes(of: [.polygon(f.pour)]).count == 2)
}

/// pcb-perf P2: a selection of over 1,024 objects (flags per scene object, no index list) highlights what its parts do one by one,
/// each shape once, in painter order (a subsequence of the scene).
@Test func largeSelectionsHighlightTheirPartsShapesInPainterOrder() {
    var f = Fixture()
    for i in 0..<1_100 { f.board.tracks.append(Track(header: .init(layer: Fixture.top, net: f.gnd), startX: Int64(i) * 300, startY: 9000, endX: Int64(i) * 300 + 200, endY: 9000, width: 50)) }
    let picker = f.picker, document = f.board.document
    let selection = Set(f.board.tracks.ids.map { ObjectRef.primitive(document, PrimitiveRef(.tracks, $0.slot)) } + [.component(f.u1), .polygon(f.pour)])
    let big = picker.shapes(of: selection), parts = selection.map { picker.shapes(of: [$0]) }
    #expect(selection.count > 1_024 && big.count == parts.reduce(0) { $0 + $1.count })
    #expect(parts.allSatisfy { $0.allSatisfy(big.contains) })
    var scene = picker.scene.objects.makeIterator()
    #expect(big.allSatisfy { shape in while let object = scene.next() { if object == shape { return true } }; return false })
}

/// Equal shapes on two layers: the one drawn last (on top) lists first, in a flipped view too.
@Test func equalShapesListTopmostFirstAndFlipOnlyMirrorsClicks() {
    var board = Board()
    for layer in [Fixture.top, Fixture.bottom] { board.tracks.append(Track(header: .init(layer: layer), startX: 1000, startY: 0, endX: 2000, endY: 0, width: 100)) }
    let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
    #expect(scene.layers.last == .pcb(Fixture.bottom))
    let refs = [PrimitiveRef(.tracks, 1), PrimitiveRef(.tracks, 0)].map { ObjectRef.primitive(board.document, $0) }
    // A 400 x 400 pixel canvas centred on the origin, 10 ticks per pixel: pixel x 350 is world x 1500, or -1500 flipped.
    for flipped in [false, true] {
        let view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 10, flipped: flipped)
        func objects(_ px: Double) -> [ObjectRef] {
            picker.candidates(at: view.worldPoint(at: .init(x: px, y: 200), width: 400, height: 400), tolerance: 40).map(\.object)
        }
        #expect(objects(flipped ? 50 : 350) == refs)
        #expect(objects(flipped ? 350 : 50).isEmpty)
    }
}

/// A scene shape larger than its primitive's index box (a mask opening) still picks: the query grows by the largest overhang.
@Test func shapesBeyondTheirIndexBoxStillPick() {
    let f = Fixture(), base = PCBScene(f.board), mask = PcbLayer(0x0102_0001)
    let opening = PCBSceneObject(identity: PrimitiveRef(.vias, 0), layer: mask, net: f.gnd,
                                 geometry: .pad(center: .init(x: 3000, y: 0), size: .init(x: 1000, y: 1000), rotation: 0, shape: 1, cornerRadius: 0))
    let scene = PCBScene(objects: base.objects + [opening], semanticLayers: base.layers + [.pcb(mask)], bounds: base.bounds, document: f.board.document)
    let picker = PCBPicker(scene: scene, board: f.board, index: SpatialIndex(f.board))
    #expect(picker.candidates(at: .init(x: 3000, y: 450), tolerance: 4, hidden: [Fixture.inner]).map(\.object) == [.primitive(f.board.document, PrimitiveRef(.vias, 0))])
}

@Test func objectIDsRoundTripTheirText() {
    let f = Fixture(), document = f.board.document
    for object: ObjectRef in [.primitive(document, PrimitiveRef(.pads, 3)), .primitive(document, PrimitiveRef(.shapeBasedRegions, 7)), .component(f.u1), .polygon(f.pour)] {
        #expect(ObjectRef(object.description, document: document) == object)
    }
    #expect(ObjectRef.component(f.u1).description == "Component(0)" && ObjectRef("SchematicNode(4)", document: document)?.description == "SchematicNode(4)")
    #expect(ObjectRef("Pad(x)", document: document) == nil && ObjectRef("Bogus(1)", document: document) == nil)
}

/// Net highlight clicks: by shape, not bounds, and a drill is off the net even where only its mask opening is shown.
@Test func netHitUsesShapesNotBoundsAndDrillHolesAreOff() {
    let top = PcbLayer(0x0100_0001), mask = PcbLayer(0x0102_0001)
    let track = PCBSceneObject(identity: PrimitiveRef(.tracks, 0), layer: top, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 1000, y: 1000), width: 20))
    let via = PCBSceneObject(identity: PrimitiveRef(.vias, 0), layer: top, geometry: .pad(center: .init(x: 2000, y: 0), size: .init(x: 400, y: 400), rotation: 0, shape: 1, cornerRadius: 0),
                             holes: [SceneHole(center: .init(x: 2000, y: 0), size: .init(x: 200, y: 200))])
    let opening = PCBSceneObject(identity: PrimitiveRef(.vias, 0), layer: mask, geometry: .pad(center: .init(x: 2000, y: 0), size: .init(x: 500, y: 500), rotation: 0, shape: 1, cornerRadius: 0))
    let scene = PCBScene(objects: [track, via, opening], layers: [top, mask], bounds: .init(minX: 0, minY: -250, maxX: 2250, maxY: 1000), document: DocumentID())
    func hits(_ x: Double, _ y: Double, hidden: Set<PcbLayer> = []) -> Bool { SceneHit.hitsAny(scene, [0, 1, 2], hidden: hidden, at: .init(x: x, y: y), tolerance: 4) }
    #expect(hits(500, 500) && hits(2150, 0) && hits(2150, 0, hidden: [top]))
    #expect(!hits(2000, 0, hidden: [top]))
    #expect(!hits(900, 100) && !hits(2000, 0) && !hits(5000, 5000) && !hits(500, 500, hidden: [top, mask]))
}

@Test func arcsHitOnTheirSweepAndRoundEnds() {
    let arc = PCBSceneObject(identity: PrimitiveRef(.arcs, 0), layer: PcbLayer(1), geometry: .arc(center: .init(x: 0, y: 0), radius: 100, startAngle: 0, endAngle: 90, width: 10))
    #expect(SceneHit.hits(arc, at: .init(x: 70.7, y: 70.7), tolerance: 0))
    #expect(!SceneHit.hits(arc, at: .init(x: -70.7, y: -70.7), tolerance: 0))
    #expect(SceneHit.hits(arc, at: .init(x: 103, y: -3), tolerance: 0) && !SceneHit.hits(arc, at: .init(x: 100, y: -8), tolerance: 0))
}

/// A copper selection highlights the stack's layers and multi-layer, never overlay or mechanical; a Board6 without NEXT links
/// imports a top-only stack, and a bottom component still highlights its bottom pads.
@Test func copperLayersComeFromTheLayerStack() {
    var board = Board()
    _ = board.layers.append(.init(layer: PcbLayer(0x0100_0001), name: "L1", stackPosition: 0))
    _ = board.layers.append(.init(layer: PcbLayer(0x0100_0002), name: "L2", stackPosition: 1))
    _ = board.layers.append(.init(layer: PcbLayer(0x0100_0021), name: "Top Overlay", stackPosition: nil))
    #expect(PCBPicker.copperLayers(board) == [PcbLayer(0x0100_0001), PcbLayer(0x0100_0002), PcbLayer(0x0100_FFFF), PcbLayer(0x0103_000F)])
    #expect(PCBPicker.copperLayers(Board()) == [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF), PcbLayer(0x0103_000F)])
    var bottomOnly = Board()
    _ = bottomOnly.layers.append(.init(layer: Fixture.top, name: "Top", stackPosition: 0))
    let c1 = bottomOnly.components.append(Component(layer: Fixture.bottom, x: 0, y: 0, rotation: 0, designator: "C1", pattern: "0402"))
    let shape = PadShape(shape: 2, sizeX: 100, sizeY: 100)
    bottomOnly.pads.append(Pad(header: .init(layer: Fixture.bottom, component: c1), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                               holeSize: 0, rotation: 0, plated: false, stackMode: 0))
    bottomOnly.tracks.append(Track(header: .init(layer: PcbLayer(0x0100_0022), component: c1), startX: -100, startY: 0, endX: 100, endY: 0, width: 10))
    let picker = PCBPicker(scene: PCBScene(bottomOnly), board: bottomOnly, index: SpatialIndex(bottomOnly))
    #expect(picker.shapes(of: [.component(c1)]).map(\.identity) == [.pcb(PrimitiveRef(.pads, 0))])
}

/// Sheets: topmost owner first (a net label drawn over its wire), pins and bodies select their part, hidden parameters do
/// not pick, lines only on their segments.
@Test func schematicPicksTopmostVisibleOwners() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=1|LOCATION.X=100|LOCATION.Y=100|UNIQUEID=AAAAAAAA
    |RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200
    |RECORD=41|OWNERINDEX=1|LOCATION.X=400|LOCATION.Y=400|NAME=Secret|TEXT=hidden|ISHIDDEN=T
    |RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=500|X2=300|Y2=500
    |RECORD=25|LOCATION.X=50|LOCATION.Y=500|TEXT=SIG
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic, ids = Array(sheet.nodes.ids)
    let scene = SchematicSceneBuilder.build(sheet)
    func pick(_ x: Double, _ y: Double) -> [SchematicNodeID] { SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: x * 100_000, y: y * 100_000), tolerance: 10_000) }
    // The body outline (not solid) selects its part.
    #expect(pick(150, 100.05) == [ids[1]] && pick(150, 150).isEmpty)
    #expect(pick(405, 402).isEmpty)
    #expect(pick(51, 500.05) == [ids[4]]) // Below the label's ink, only the wire is drawn.
    #expect(pick(53, 505) == [ids[5]])
    #expect(pick(250, 500) == [ids[4]] && pick(250, 505).isEmpty)
    #expect(SchematicPicker.owner(of: ids[2], in: sheet) == ids[1] && SchematicPicker.owner(of: ids[0], in: sheet) == nil)
}

/// A resolved one-letter project value is grabbed on ink, including when its bounds' centre misses the glyph.
@Test(arguments: ["B", "C"]) func projectParameterTextDragPointHitsGlyphInk(_ value: String) throws {
    var sheet = try SchematicDocument.newSheet().schematic
    var label = SchematicNode.altiumDefault(.label)
    label.content = .text("=Revision"); label.location = .init(x: 10_000_000, y: 10_000_000)
    let id = sheet.nodes.append(label)
    sheet.drawingOrder.append(id)
    let scene = SchematicSceneBuilder.build(sheet, text: TextResolver(projectParameters: ["Revision": value]))
    let object = try #require(scene.objects.first { $0.identity.schematic == id })
    let outline = SceneHit.outline(object.geometry), ink = outline.boundingBoxOfPath
    let center = ScenePoint(x: ink.midX, y: ink.midY), stroke = outline.currentPoint
    let centerHits = SceneHit.hits(object, at: center, tolerance: 40_000)
    print("H4 project text \(value): ink bounds centre hits glyph: \(centerHits)")
    let start = centerHits ? center : ScenePoint(x: stroke.x, y: stroke.y)
    #expect(!SceneHit.hits(object, at: .init(x: 10_000_000, y: 10_000_000), tolerance: 40_000))
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: start, tolerance: 40_000) == [id])
}

/// Sheets pick by shape: beside a diagonal wire or in the empty corner of an arc's box nothing is selected or probed.
@Test func schematicPicksAndProbesByShapeNotBounds() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=1|LOCATION.X=500|LOCATION.Y=0|UNIQUEID=AAAAAAAA
    |RECORD=12|OWNERINDEX=1|LOCATION.X=500|LOCATION.Y=0|RADIUS=100|STARTANGLE=0|ENDANGLE=90
    |RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=100
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic, ids = Array(sheet.nodes.ids)
    let scene = SchematicSceneBuilder.build(sheet)
    func at(_ x: Double, _ y: Double) -> ScenePoint { .init(x: x * 100_000, y: y * 100_000) }
    func pick(_ x: Double, _ y: Double) -> [SchematicNodeID] { SchematicPicker.candidates(scene, sheet: sheet, at: at(x, y), tolerance: 10_000) }
    // The sheet itself (its paper, ids[0]) names no net.
    func probe(_ x: Double, _ y: Double) -> SchematicNodeID? { SchematicPicker.net(scene, at: at(x, y), tolerance: 10_000) { $0 == ids[0] ? nil : $0 } }
    #expect(pick(50, 50) == [ids[3]] && probe(50, 50) == ids[3])
    #expect(pick(80, 20).isEmpty && probe(80, 20) == nil)
    #expect(pick(570.7, 70.7) == [ids[1]] && pick(510, 10).isEmpty && pick(595, 95).isEmpty)
}


private func titles(_ picker: PCBPicker, _ x: Double, _ y: Double, current: PcbLayer) -> [String] {
    picker.candidates(at: .init(x: x, y: y), tolerance: 4, current: current).map(\.title)
}

/// Editor-ux B7: what is on the current layer wins (the chooser lists only those), Multi-Layer vias count as on it, a component
/// is on its side's layer; with nothing on it the topmost painted object alone.
@Test func theCurrentLayerWinsAndOnlyItsOverlapsNeedTheChooser() {
    let picker = Fixture().picker
    #expect(titles(picker, 4000, 0) == ["Track · GND · L1", "Fill · GND · L2"])
    #expect(titles(picker, 4000, 0, current: Fixture.top) == ["Track · GND · L1"])
    #expect(titles(picker, 4000, 0, current: Fixture.inner) == ["Fill · GND · L2"])
    // The via is Multi-Layer: on L1 it overlaps the track (a chooser); on L2 it overlaps the fill.
    #expect(titles(picker, 3150, 0, current: Fixture.top) == ["Via · GND · L1-L4", "Track · GND · L1"])
    #expect(titles(picker, 3150, 0, current: Fixture.inner) == ["Via · GND · L1-L4", "Fill · GND · L2"])
    #expect(titles(picker, 0, 0, current: Fixture.top) == ["Pad U1-1 · GND · L1", "Track · GND · L1", "Component U1 · Top"])
    // Inside U1's outline off its copper: the component on its own layer, the fill on L2.
    #expect(titles(picker, 500, 700, current: Fixture.top) == ["Component U1 · Top"])
    #expect(titles(picker, 500, 700, current: Fixture.inner) == ["Fill · GND · L2"])
    // Nothing on L4 or L3 there: the topmost painted object (L2 paints above L1) alone, no chooser.
    #expect(titles(picker, 4000, 0, current: Fixture.bottom) == ["Fill · GND · L2"])
    #expect(titles(picker, 4000, 0, current: Fixture.plane) == ["Fill · GND · L2"])
    #expect(titles(picker, 20000, 20000, current: Fixture.top).isEmpty)
}

/// Editor-ux F5 on PCB: a click on ink selects the first object drawn there (current layer, smallest first) without the chooser;
/// a near miss on several lists them; a double-click on a spot of several lists them all.
@Test func aClickOnInkSelectsAtOnceAndANearMissOnSeveralOpensTheChooser() {
    let picker = Fixture().picker
    func spot(_ x: Double, _ y: Double) -> PickSpot<PCBPicker.Candidate> {
        PickSpot(picker.candidates(at: .init(x: x, y: y), tolerance: 4, current: Fixture.top).map { ($0, $0.exact) })
    }
    // On the via's land over the track: both inked, the via (smaller) at once; a double-click lists both.
    let onVia = spot(3150, 0)
    #expect(onVia.direct?.title == "Via · GND · L1-L4" && onVia.chooser.isEmpty && onVia.doubleClickChooser.map(\.title) == ["Via · GND · L1-L4", "Track · GND · L1"])
    // On the pad inside U1: the pad, not the component (its footprint box is not ink).
    #expect(spot(0, 0).direct?.title == "Pad U1-1 · GND · L1" && spot(0, 0).doubleClickChooser.count == 3)
    // Two ticks off the via's land and the track's edge: on neither's ink, so the chooser.
    let near = spot(3195, 52)
    #expect(near.direct == nil && near.chooser.map(\.title) == ["Via · GND · L1-L4", "Track · GND · L1"])
    // One object, even off its ink: selected; nothing: neither.
    #expect(spot(500, 700).direct?.title == "Component U1 · Top" && spot(500, 700).doubleClickChooser.isEmpty)
    #expect(spot(20000, 20000).direct == nil && spot(20000, 20000).chooser.isEmpty)
}

/// Single layer mode with the overlay current hides the copper layers, but not their Multi-Layer via; the Multi-Layer eye does.
@Test func multiLayerObjectsStayPickableWhenSingleLayerModeHidesTheirCopper() {
    let picker = Fixture().picker, copper: Set = [Fixture.top, Fixture.inner, Fixture.plane, Fixture.bottom]
    func pick(_ through: Set<PcbLayer>) -> [String] {
        picker.candidates(at: .init(x: 3150, y: 0), tolerance: 4, hidden: copper, multiLayerHidden: through, current: Fixture.overlay).map(\.title)
    }
    #expect(pick([]) == ["Via · GND · L1-L4"])
    #expect(pick(copper).isEmpty)
}

@Test func ownerExactHitBeatsNearbyGeometryAndRectanglesFollowShapes() {
    var sheet = Schematic()
    let a = sheet.nodes.append(SchematicNode(recordKind: 27, properties: [:]))
    let b = sheet.nodes.append(SchematicNode(recordKind: 27, properties: [:]))
    let objects = [(a, 0.0), (b, 4.0)].map { id, y in
        PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .track(start: .init(x: 0, y: y), end: .init(x: 100, y: y), width: 1))
    }
    let scene = PCBScene(objects: objects, layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 4), document: sheet.document)
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 0), tolerance: 5) == [a])
    #expect(Set(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 2), tolerance: 2)) == [a, b])
    // Editor-ux F5: on a's ink with b in reach, a at once and no chooser; a double-click lists both. Between them, on neither's
    // ink, the chooser.
    let onA = SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 50, y: 0), tolerance: 5)
    #expect(onA.direct == a && onA.chooser.isEmpty && Set(onA.doubleClickChooser) == [a, b])
    let between = SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 50, y: 2), tolerance: 2)
    #expect(between.direct == nil && Set(between.chooser) == [a, b])
    #expect(SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 50, y: 5), tolerance: 1).direct == b)
    let partial = SceneBounds(minX: 40, minY: -2, maxX: 60, maxY: 2)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: partial, enclosing: true).isEmpty)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: partial, enclosing: false) == [a])
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: .init(minX: -1, minY: -1, maxX: 101, maxY: 1), enclosing: true) == [a])
    #expect(SceneHit.intersects(objects[0], rectangle: .init(minX: 40, minY: 0.5, maxX: 60, maxY: 2), enclosing: false))
    var diagonal = objects[0]; diagonal.geometry = .track(start: .init(x: 0, y: 0), end: .init(x: 100, y: 100), width: 1)
    #expect(!SceneHit.intersects(diagonal, rectangle: .init(minX: 70, minY: 10, maxX: 90, maxY: 30), enclosing: false))
    var arc = objects[0]
    arc.geometry = .arc(center: .init(x: 0, y: 0), radius: 50, startAngle: 0, endAngle: 180, width: 2)
    #expect(SceneHit.intersects(arc, rectangle: .init(minX: -5, minY: 51, maxX: 5, maxY: 60), enclosing: false))
    var ring = objects[0]
    ring.geometry = .pad(center: .init(x: 0, y: 0), size: .init(x: 100, y: 100), rotation: 0, shape: 1, cornerRadius: 0)
    #expect(SceneHit.intersects(ring, rectangle: .init(minX: 50, minY: -5, maxX: 60, maxY: 5), enclosing: false))
    ring.holes = [.init(center: .init(x: 0, y: 0), size: .init(x: 50, y: 50), rotation: 0, shape: 0)]
    #expect(!SceneHit.intersects(ring, rectangle: .init(minX: -5, minY: -5, maxX: 5, maxY: 5), enclosing: false))
}

/// Editor-ux F5 on sheets: a click on ink selects the owner whose inked part under the point is painted front-most, judged by
/// that part, not by the smallest part of each owner in reach. The chooser order is unchanged.
@Test func aSheetClickOnInkSelectsTheFrontMostInkedOwner() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=1|UNIQUEID=AAAAAAAA
    |RECORD=14|OWNERINDEX=1
    |RECORD=13|OWNERINDEX=1
    |RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=NF
    |RECORD=14
    |RECORD=14
    |RECORD=15
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic
    func node(_ record: SchematicRecord, _ k: Int = 0) -> SchematicNodeID { sheet.drawingOrder.filter { sheet.nodes[$0]?.record == record }[k] }
    let part = node(.component), body = node(.rectangle), edge = node(.line), parameter = node(.parameter)
    let small = node(.rectangle, 1), large = node(.rectangle, 2), symbol = node(.sheetSymbol)
    func box(_ id: SchematicNodeID, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> PCBSceneObject {
        .init(identity: .schematic(id), layer: .schematic, geometry: .pad(center: .init(x: x, y: y), size: .init(x: w, y: h), rotation: 0, shape: 2, cornerRadius: 0))
    }
    let nf = PCBSceneObject(identity: .schematic(parameter), layer: .schematic, geometry: .text(.init(anchor: .init(x: 0, y: 0), height: 100, strokeWidth: 0,
                                                                                                        rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "NF", justification: 0)))
    // A part: its filled body, a body edge line, then its parameter text "NF" painted over the body.
    let objects = [box(body, 100, 50, 400, 300),
                   PCBSceneObject(identity: .schematic(edge), layer: .schematic, geometry: .track(start: .init(x: -100, y: -10), end: .init(x: 300, y: -10), width: 1)),
                   nf,
                   // A large sheet rectangle painted over a small one; a sheet symbol painted over the large rectangle.
                   box(small, 5000, 0, 20, 20), box(large, 5000, 0, 400, 400), box(symbol, 5100, 100, 100, 100)]
    let scene = PCBScene(objects: objects, layers: [], bounds: .empty, document: sheet.document)
    #expect(SchematicPicker.owner(of: parameter, in: sheet) == parameter && SchematicPicker.owner(of: edge, in: sheet) == part)
    let glyph = try #require((0..<200).lazy.map { ScenePoint(x: Double($0), y: 30) }.first { SceneHit.hits(nf, at: $0, tolerance: 0) })
    // On the text's ink over the body, with the edge line in reach (the part's smallest part): the parameter.
    let onText = SchematicPicker.spot(scene, sheet: sheet, at: glyph, tolerance: 50)
    #expect(onText.direct == parameter && onText.chooser.isEmpty && Set(onText.doubleClickChooser) == [part, parameter])
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: glyph, tolerance: 50).first == parameter)
    // Off the text's ink, on the body: the part.
    #expect(SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 250, y: 150), tolerance: 50).direct == part)
    // The large rectangle painted in front of the small one hides it there: the large one, though the small one is smaller.
    let front = SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 5000, y: 0), tolerance: 1)
    #expect(front.direct == large && front.doubleClickChooser == [small, large])
    // The sheet symbol in front of what lies behind it.
    #expect(SchematicPicker.spot(scene, sheet: sheet, at: .init(x: 5100, y: 100), tolerance: 1).direct == symbol)
}

@Test func ownerTextHitsUseInkInsteadOfConservativeCharacterCells() throws {
    var sheet = Schematic()
    let wire = sheet.nodes.append(SchematicNode(recordKind: 27, properties: [:]))
    let label = sheet.nodes.append(SchematicNode(recordKind: 4, properties: [:]))
    let text = SceneText(anchor: .init(x: 0, y: 0), height: 100, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "I", justification: 0)
    let objects = [
        PCBSceneObject(identity: .schematic(wire), layer: .schematic, geometry: .track(start: .init(x: 60, y: 20), end: .init(x: 90, y: 20), width: 2)),
        PCBSceneObject(identity: .schematic(label), layer: .schematic, geometry: .text(text))]
    let scene = PCBScene(objects: objects, layers: [], bounds: .empty, document: sheet.document)
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 75, y: 20), tolerance: 5) == [wire])
    #expect(!SceneHit.hits(objects[1], at: .init(x: 75, y: 20), tolerance: 0))
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: .init(minX: 70, minY: 10, maxX: 80, maxY: 30), enclosing: false) == [wire])
    // A tight box around the drawn letter encloses it; the 100-tick character estimate does not fit.
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: .init(minX: -1, minY: -1, maxX: 30, maxY: 101), enclosing: true) == [label])
    let empty = PCBSceneObject(identity: .schematic(label), layer: .schematic, geometry: .text(.init(anchor: .init(x: 0, y: 0), height: 100, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "   ")))
    #expect(!SceneHit.hits(empty, at: .init(x: 10, y: 10), tolerance: 5))
    #expect(!SceneHit.intersects(empty, rectangle: .init(minX: -1, minY: -1, maxX: 400, maxY: 101), enclosing: true))
}

@Test func ownerSheetRectangleExcludesDesignatorBeyondItsInk() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=1|UNIQUEID=AAAAAAAA
    |RECORD=34|OWNERINDEX=1|TEXT=R1
    |RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1
    |RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0
    |RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=100|X2=30|Y2=100
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic
    let scene = SchematicSceneBuilder.build(sheet)
    let wires = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .wire }
    let partial = SceneBounds(minX: 1_500_000, minY: -20_000, maxX: 2_500_000, maxY: 20_000)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: partial, enclosing: true).isEmpty)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: partial, enclosing: false) == [wires[0]])
    let second = SceneBounds(minX: 900_000, minY: 9_900_000, maxX: 3_100_000, maxY: 10_100_000)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: second, enclosing: true) == [wires[1]])
}

@Test func ownerTextHitsFollowJustificationRotationMirrorAndClip() throws {
    let text = SceneText(anchor: .init(x: 300, y: 400), height: 100, strokeWidth: 0, rotation: 90, mirrored: true, kind: 1, font: "Arial", text: "HH", justification: 8)
    let line = text.coreTextLine(pixelHeight: text.height), offset = text.anchorOffset(line)
    let advance = CTLineGetOffsetForStringIndex(line, 1, nil)
    // H's crossbar has ink halfway across either cell, halfway up its cap height.
    var glyph: CGGlyph = 0, letter = [UniChar(72)]
    let font = text.coreTextFont(pixelHeight: text.height)
    #expect(CTFontGetGlyphsForCharacters(font, &letter, &glyph, 1))
    var ink = CGRect.zero
    CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, &ink, 1)
    let local = CGPoint(x: offset.x + advance / 2, y: offset.y + ink.midY)
    func world(_ p: CGPoint) -> ScenePoint { .init(x: text.anchor.x - p.y, y: text.anchor.y - p.x) }
    func object(_ value: SceneText) -> PCBSceneObject { .init(identity: PrimitiveRef(.texts, 0), layer: PcbLayer(1), geometry: .text(value)) }
    let first = world(local), second = world(.init(x: local.x + advance, y: local.y))
    #expect(SceneHit.hits(object(text), at: first, tolerance: 0))
    #expect(SceneHit.hits(object(text), at: second, tolerance: 0))
    var clipped = text
    clipped.clipBounds = .init(minX: offset.x, minY: -100, maxX: offset.x + advance, maxY: 0)
    #expect(SceneHit.hits(object(clipped), at: first, tolerance: 0))
    #expect(!SceneHit.hits(object(clipped), at: second, tolerance: 0))
    let outside = SceneBounds(minX: second.x-1, minY: second.y-1, maxX: second.x+1, maxY: second.y+1)
    #expect(!SceneHit.intersects(object(clipped), rectangle: outside, enclosing: false))
    let visible = SceneHit.bounds(object(clipped).geometry)
    #expect(SceneHit.intersects(object(clipped), rectangle: .init(minX: visible.minX-1, minY: visible.minY-1, maxX: visible.maxX+1, maxY: visible.maxY+1), enclosing: true))
    // A changed value must not reuse the unclipped text's cached geometry.
    #expect(SceneHit.hits(object(text), at: second, tolerance: 0))
}

@Test func ownerLibraryPressAndClickSlopFixturesHaveRealOverlap() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let library = archive.original, itemID = try #require(library.order.first), item = try #require(library.items[itemID])
    let scene = try LibraryScene.build(item)
    let middle = ScenePoint(x: 30, y: 40)
    let hits = scene.objects.filter { SceneHit.hits($0, at: middle, tolerance: 0) }
    #expect(hits.count == 2)
    let sorted = hits.sorted { SceneHit.bounds($0.geometry).width * SceneHit.bounds($0.geometry).height < SceneHit.bounds($1.geometry).width * SceneHit.bounds($1.geometry).height }
    #expect(sorted.first?.identity.kind == .tracks)
    var track = try #require(item.board?.tracks.ids.first(where: { _ in true }).flatMap { item.board?.tracks[$0] })
    track.startX = 0; track.endX = 100; track.startY = 30; track.endY = 30
    let originalID = try #require(item.board?.tracks.ids.first(where: { _ in true }))
    let one = try LibraryEdit.replaceObject(itemID, .track(originalID), .track(track)).apply(to: library)
    let overlapping = try LibraryEdit.insertObject(itemID, .track(track)).apply(to: one)
    let duplicateScene = try LibraryScene.build(try #require(overlapping.items[itemID]))
    for x in [49.0, 53.0] {
        #expect(duplicateScene.objects.filter { $0.identity.kind == .tracks && SceneHit.hits($0, at: .init(x: x, y: 30), tolerance: 0) }.count == 2)
    }
}

@Test func ownerHarnessEntriesPickVisibleInkAndMissWhitespace() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Times New Roman|SIZE2=10|FONTNAME2=Arial
    |RECORD=215|LOCATION.X=100|LOCATION.Y=500|XSIZE=300|YSIZE=300|COLOR=255
    |RECORD=216|OWNERINDEX=1|SIDE=0|DISTANCEFROMTOP=1|NAME=L|COLOR=255|FONTID=1|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=1|DISTANCEFROMTOP=1|NAME=R|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=2|DISTANCEFROMTOP=10|NAME=T|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=3|DISTANCEFROMTOP=2|NAME=B|TEXTCOLOR=16711680|TEXTFONTID=2
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic, ids = Array(sheet.nodes.ids)
    let scene = SchematicSceneBuilder.build(sheet)
    func label(_ i: Int) -> SceneText? {
        scene.objects.lazy.compactMap { o -> SceneText? in if case let .text(t) = o.geometry, o.identity == .schematic(ids[i]) { t } else { nil } }.first
    }
    let l = try #require(label(2)), r = try #require(label(3)), t = try #require(label(4)), b = try #require(label(5))
    #expect([l, r, t, b].allSatisfy { $0.font == "Arial" })
    #expect(scene.objects.first { $0.identity == .schematic(ids[2]) }?.color == .init(red: 0, green: 0, blue: 1))
    #expect(l.rotation == 0 && l.justification == 3 && l.anchor == .init(x: 10_500_000, y: 49_000_000))
    #expect(r.rotation == 0 && r.justification == 5 && r.anchor == .init(x: 39_500_000, y: 49_000_000))
    #expect(t.rotation == 90 && t.justification == 5 && t.anchor == .init(x: 20_000_000, y: 49_500_000))
    #expect(b.rotation == 90 && b.justification == 3 && b.anchor == .init(x: 12_000_000, y: 20_500_000))
    // Clicking a name selects its entry; the box outline selects the connector.
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 10_600_000, y: 49_000_000), tolerance: 10_000).first == ids[2])
    #expect(!SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 10_700_000, y: 49_000_000), tolerance: 10_000).contains(ids[2]))
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 25_000_000, y: 50_000_000), tolerance: 10_000).first == ids[1])
}


@Test func ownerSheetEnclosingIgnoresWhitespaceInk() throws {
    var sheet = Schematic()
    let owner = sheet.nodes.append(SchematicNode(recordKind: 1, properties: [:]))
    var pinNode = SchematicNode(recordKind: 2, properties: [:]); pinNode.parent = owner
    let pin = sheet.nodes.append(pinNode)
    var frameNode = SchematicNode(recordKind: 209, properties: [:]); frameNode.parent = owner
    let frame = sheet.nodes.append(frameNode)
    let objects = [
        PCBSceneObject(identity: .schematic(pin), layer: .schematic, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 100, y: 0), width: 2)),
        PCBSceneObject(identity: .schematic(pin), layer: .schematic, geometry: .text(.init(anchor: .init(x: 500, y: 500), height: 100, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "   "))),
        PCBSceneObject(identity: .schematic(frame), layer: .schematic, geometry: .text(.init(anchor: .init(x: 600, y: 600), height: 100, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "   "))),
        PCBSceneObject(identity: .schematic(frame), layer: .schematic, geometry: .text(.init(anchor: .init(x: 900, y: 900), height: 100, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "Clipped", clipBounds: .init(minX: 10_000, minY: 10_000, maxX: 11_000, maxY: 11_000))))]
    let scene = PCBScene(objects: objects, layers: [], bounds: .empty, document: sheet.document)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: .init(minX: -2, minY: -2, maxX: 102, maxY: 2), enclosing: true) == [owner])
    let empty = PCBScene(objects: Array(objects.dropFirst()), layers: [], bounds: .empty, document: sheet.document)
    #expect(SchematicPicker.rectangle(empty, sheet: sheet, bounds: .init(minX: -1000, minY: -1000, maxX: 1000, maxY: 1000), enclosing: true).isEmpty)
}

@Test func ownerTextBroadBoundsContainTransformedInk() {
    for value in ["Italic fj", "H H", "🙂", "é", "   "] {
        for angle in [0.0, 90.0, 37.0] {
            for justification in 0...8 {
                let text = SceneText(anchor: .init(x: 300, y: 400), height: 100, strokeWidth: 0, rotation: angle, mirrored: true, kind: 1, font: "Arial", text: value, justification: justification, italic: true)
                let bounds = text.hitBounds(), ink = text.hitPath().boundingBoxOfPath
                if !ink.isNull && !ink.isEmpty {
                    #expect(bounds.minX <= ink.minX + 0.01 && bounds.minY <= ink.minY + 0.01 && bounds.maxX >= ink.maxX - 0.01 && bounds.maxY >= ink.maxY - 0.01)
                }
                let object = PCBSceneObject(identity: PrimitiveRef(.texts, 0), layer: PcbLayer(1), geometry: .text(text))
                #expect(!SceneHit.near(object, .init(x: 1e9, y: 1e9), 5))
            }
        }
    }
}

#if DEBUG
@Test func distantClippedTextSkipsCrossingPathsAndRetainsEmptyInkAfterPathEviction() {
    var sheet = Schematic()
    let owner = sheet.nodes.append(SchematicNode(recordKind: 1, properties: [:]))
    var child = SchematicNode(recordKind: 2, properties: [:]); child.parent = owner
    let pin = sheet.nodes.append(child)
    let text = SceneText(anchor: .init(x: 12345, y: 67890), height: 100, strokeWidth: 0, rotation: 0,
                         mirrored: false, kind: 1, font: "Arial", text: "F3 clipped cache regression",
                         clipBounds: .init(minX: 10000, minY: 10000, maxX: 11000, maxY: 11000))
    let scene = PCBScene(objects: [
        .init(identity: .schematic(pin), layer: .schematic, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 100, y: 0), width: 2)),
        .init(identity: .schematic(pin), layer: .schematic, geometry: .text(text))
    ], layers: [], bounds: .empty, document: sheet.document)
    let box = SceneBounds(minX: -2, minY: -2, maxX: 102, maxY: 2)
    #expect(!text.hasCachedHitPath)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: box, enclosing: false) == [owner])
    #expect(!text.hasCachedHitPath)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: box, enclosing: true) == [owner])
    #expect(text.hasCachedHitPath)
    text.evictHitPath()
    #expect(!text.hasCachedHitPath)
    #expect(SchematicPicker.rectangle(scene, sheet: sheet, bounds: box, enclosing: true) == [owner])
    #expect(!text.hasCachedHitPath)
}
#endif

@Test func namedPCBAndDimensionFontsKeepIdentityGeometryAndSizing() throws {
    var board = Board()
    board.texts.append(PcbText(header: .init(layer: PcbLayer(0x0100_0001)), x: 0, y: 0, height: 1000, strokeWidth: 0,
                               rotation: 0, mirrored: false, kind: 1, font: "TimesNewRomanPSMT", text: "WiWi"))
    board.dimensions = [.init(layer: PcbLayer(0x0100_0001), lines: [.init(start: .init(x: 0, y: 0), end: .init(x: 1000, y: 0), width: 10)], text: "100 mm", textPosition: .init(x: 0, y: 0),
                              textHeight: 1000, textWidth: 10, textAngle: 0, mirrored: false)]
    let texts = PCBScene(board).objects.compactMap { object -> SceneText? in
        if case .text(let text) = object.geometry { text } else { nil }
    }
    #expect(texts.count == 2)
    for text in texts {
        // PCB TrueType height is the font cell, ascent + descent (Altium 26.1.1 native Gerbers); dimension text keeps the em.
        let em = CTFontCreateWithName(text.font as CFString, 1000, nil)
        let expected = text.cellHeight ? CTFontCreateWithName(text.font as CFString, 1000 * 1000 / (CTFontGetAscent(em) + CTFontGetDescent(em)), nil) : em
        let font = text.coreTextFont(pixelHeight: 1000)
        #expect(text.cellHeight == (text.text == "WiWi"))
        #expect(CTFontCopyPostScriptName(expected) as String != "Helvetica")
        #expect(CTFontCopyPostScriptName(font) == CTFontCopyPostScriptName(expected))
        #expect(abs(CTFontGetSize(font) - CTFontGetSize(expected)) < 0.001)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text.text, attributes: [.init(kCTFontAttributeName as String): expected]))
        #expect(abs(CTLineGetTypographicBounds(text.coreTextLine(pixelHeight: 1000), nil, nil, nil) - CTLineGetTypographicBounds(line, nil, nil, nil)) < 0.001)
        #expect(!text.outlinePolygons().isEmpty)
    }
    var schematic = try #require(texts.first)
    schematic.justification = 0
    let cellFont = schematic.coreTextFont(pixelHeight: 1000)
    #expect(abs(CTFontGetAscent(cellFont) + CTFontGetDescent(cellFont) - 1000) < 0.001)
    schematic.justification = nil; schematic.kind = 0
    #expect(CTFontCopyPostScriptName(schematic.coreTextFont(pixelHeight: 1000)) as String == "Helvetica")
}

/// B35: a buried via whose every land is removed is drawn as its hole alone (`drillOnly`, with its net); a click in that hole picks
/// the via and its drill empties the copper it spans (the L2 track), not the layers outside it (the L1 track). It is on a current
/// layer, and shown, only within its L2-L3 span.
@Test func aCopperlessBuriedViaPicksInItsHole() {
    var board = Board()
    let l1 = Fixture.top, l2 = Fixture.inner, l3 = Fixture.plane, gnd = board.nets.append(Net(name: "GND"))
    for (i, layer) in [l1, l2, l3, Fixture.bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    board.vias.append(Via(header: .init(layer: Fixture.multi, net: gnd), x: 0, y: 0, diameter: 400, holeSize: 200, startLayer: l2, endLayer: l3, removedLands: 1 << 1 | 1 << 2))
    for layer in [l1, l2] { board.tracks.append(Track(header: .init(layer: layer), startX: -1000, startY: 0, endX: 1000, endY: 0, width: 100)) }
    let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
    #expect(scene.drillOnly.count == 1 && !scene.objects.contains { $0.identity.pcb?.kind == .vias })
    let via = ObjectRef.primitive(board.document, PrimitiveRef(.vias, 0)), track = ObjectRef.primitive(board.document, PrimitiveRef(.tracks, 0))
    func pick(hidden: Set<PcbLayer> = [], current: PcbLayer? = nil) -> [PCBPicker.Candidate] { picker.candidates(at: .init(x: 40, y: 0), tolerance: 4, hidden: hidden, current: current) }
    #expect(pick().map(\.object) == [via, track] && pick().first?.net == gnd)
    #expect(pick(current: l1).map(\.object) == [track] && pick(current: l2).map(\.object) == [via])
    #expect(pick(hidden: [l2, l3, Fixture.bottom]).map(\.object) == [track])
}

/// B35: a blind L1-L3 via whose L2 and L3 lands are removed keeps only its Top land; with L2 shown alone a click in its hole
/// still picks the via, whose drill empties the L2 track there, while L4 (outside the drill) keeps its track.
@Test func aViaPicksInItsHoleOnLayersWhoseLandIsRemoved() {
    var board = Board()
    let l1 = Fixture.top, l2 = Fixture.inner, l3 = Fixture.plane, l4 = Fixture.bottom
    for (i, layer) in [l1, l2, l3, l4].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    board.vias.append(Via(header: .init(layer: Fixture.multi), x: 0, y: 0, diameter: 400, holeSize: 200, startLayer: l1, endLayer: l3, removedLands: 1 << 1 | 1 << 2))
    for layer in [l2, l4] { board.tracks.append(Track(header: .init(layer: layer), startX: -1000, startY: 0, endX: 1000, endY: 0, width: 100)) }
    let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
    #expect(scene.objects.filter { $0.identity.pcb?.kind == .vias }.map(\.layer) == [.pcb(l1)] && scene.drillOnly.isEmpty)
    func pick(_ hidden: Set<PcbLayer>) -> [String] { picker.candidates(at: .init(x: 40, y: 0), tolerance: 4, hidden: hidden).map(\.title) }
    #expect(pick([l1, l3, l4]) == ["Via · L1-L3"])
    #expect(pick([l1, l2, l3]) == ["Track · L4"])
}

/// N13: showing an overlay alone hides Multi-Layer although it is no scene layer (through-hole pads sit on copper layers), so a
/// pad without copper (a mounting hole, `drillOnly`) is not picked there. Showing Top alone hides the copper stack too, also L2 and
/// L3, which carry nothing but a drill-only buried via and so are no scene layers: that via is not picked on Top, only on L2.
@Test func oneLayerAloneHidesCopperlessHolesOutsideIt() {
    var board = Board()
    for (i, layer) in [Fixture.top, Fixture.inner, Fixture.plane, Fixture.bottom].enumerated() { _ = board.layers.append(BoardLayer(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let none = PadShape(shape: 1, sizeX: 0, sizeY: 0)
    board.pads.append(Pad(header: .init(layer: Fixture.multi), designator: "1", x: 0, y: 0, top: none, middle: none, bottom: none, holeSize: 200, rotation: 0, plated: false, stackMode: 0))
    board.vias.append(Via(header: .init(layer: Fixture.multi), x: 3000, y: 0, diameter: 400, holeSize: 200, startLayer: Fixture.inner, endLayer: Fixture.plane, removedLands: 1 << 1 | 1 << 2))
    board.tracks.append(Track(header: .init(layer: Fixture.overlay), startX: -1000, startY: 1000, endX: 1000, endY: 1000, width: 50))
    board.tracks.append(Track(header: .init(layer: Fixture.top), startX: -1000, startY: 2000, endX: 1000, endY: 2000, width: 50))
    let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board)), layers = scene.layers.compactMap(\.pcb)
    #expect(scene.drillOnly.count == 2 && !layers.contains(Fixture.multi) && !layers.contains(Fixture.inner) && !layers.contains(Fixture.plane))
    func pick(_ x: Double, showing layer: PcbLayer) -> Int {
        picker.candidates(at: .init(x: x, y: 0), tolerance: 4, hidden: PCBViewState.hiddenLayers(showingOnly: [layer], of: layers, copper: board.copperLayers)).count
    }
    let hidden = PCBViewState.hiddenLayers(showingOnly: [Fixture.overlay], of: layers, copper: board.copperLayers)
    #expect(hidden.contains(Fixture.multi) && !hidden.contains(Fixture.overlay))
    #expect(picker.candidates(at: .init(x: 0, y: 0), tolerance: 4).count == 1 && pick(0, showing: Fixture.overlay) == 0)
    #expect(pick(3000, showing: Fixture.top) == 0 && pick(3000, showing: Fixture.inner) == 1)
}

/// P6: a dimension is picked on its drawn lines and text by its record slot (`Dimension(3)`), on shown layers only, and its
/// selection highlights the drawn shapes; the id parses back.
@Test func dimensionsArePickedByRecordSlot() throws {
    var board = Board()
    let mechanical = PcbLayer(0x0102_0001)
    board.dimensionRecords = (0...3).map { .init(slot: $0, prefix: 1, properties: [], values: { var v = PCBDimensionRecord.Values(); v.kind = 1; return v }()) }
    board.dimensions = [.init(layer: mechanical, lines: [.init(start: .init(x: 0, y: 0), end: .init(x: 100_000, y: 0), width: 1000)], text: "10.00",
                              textPosition: .init(x: 0, y: 50_000), textHeight: 10_000, textWidth: 1000, textAngle: 0, mirrored: false, slot: 3)]
    let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
    #expect(scene.objects.allSatisfy { $0.identity == .dimension(3) })
    let id = try #require(DimensionID(board.document, 3))
    let hit = picker.candidates(at: .init(x: 50_000, y: 200), tolerance: 100)
    #expect(hit.map(\.object) == [.dimension(id)] && hit.first?.title == "Linear Dimension · \(picker.layerName(mechanical))")
    #expect(picker.candidates(at: .init(x: 50_000, y: 20_000), tolerance: 100).isEmpty)
    #expect(picker.candidates(at: .init(x: 50_000, y: 200), tolerance: 100, hidden: [mechanical]).isEmpty)
    #expect(picker.shapes(of: [.dimension(id)]).count == 2)
    // A multi-selection: each selected slot yields its own shapes once; a slot without geometry yields none.
    let other = try #require(DimensionID(board.document, 1)), none = try #require(DimensionID(board.document, 2))
    board.dimensions.insert(.init(layer: mechanical, lines: [.init(start: .init(x: 0, y: 0), end: .init(x: 1000, y: 0), width: 10)], text: "1",
                                  textPosition: .init(x: 0, y: 500), textHeight: 100, textWidth: 10, textAngle: 0, mirrored: false, slot: 1), at: 0)
    let both = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
    let shapes = both.shapes(of: [.dimension(id), .dimension(other), .dimension(none)])
    #expect(shapes.count == 4 && Set(shapes.map(\.identity)) == [.dimension(1), .dimension(3)])
    #expect(ObjectRef("Dimension(3)", document: board.document) == .dimension(id) && ObjectRef.dimension(id).description == "Dimension(3)")
}

/// P6: the scene paints a dimension after the tracks of its layer, so with no candidate on the current layer the fallback
/// picks the dimension over a track it overlaps.
@Test func aDimensionOverATrackWinsTheFallbackPick() throws {
    var board = Board()
    let mechanical = PcbLayer(0x0102_0001)
    board.tracks.append(Track(header: .init(layer: mechanical), startX: 0, startY: 0, endX: 100_000, endY: 0, width: 1000))
    board.dimensionRecords = [.init(slot: 0, prefix: 1, properties: [], values: { var v = PCBDimensionRecord.Values(); v.kind = 1; return v }())]
    board.dimensions = [.init(layer: mechanical, lines: [.init(start: .init(x: 0, y: 0), end: .init(x: 100_000, y: 0), width: 1000)], text: "10.00",
                              textPosition: .init(x: 0, y: 50_000), textHeight: 10_000, textWidth: 1000, textAngle: 0, mirrored: false, slot: 0)]
    let picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
    let id = try #require(DimensionID(board.document, 0))
    let hit = picker.candidates(at: .init(x: 50_000, y: 0), tolerance: 100, current: Fixture.top)
    #expect(hit.map(\.object) == [.dimension(id)])
}

// MARK: - Picking on the kernel (batch B2)

/// Today's point pick before B2: drill holes by their CG path, then the Double test, which stays the fallback inside the band.
private func doubleHits(_ object: PCBSceneObject, _ p: ScenePoint, _ t: Double) -> Bool {
    guard !object.holes.contains(where: { SceneHit.holePath($0)?.contains(CGPoint(x: p.x, y: p.y)) == true }) else { return false }
    if case .text = object.geometry, !SceneHit.near(object, p, t) { return false }
    return SceneHit.approximateHits(object.geometry, at: p, tolerance: t)
}

/// Today's rectangle crossing before B2: the CG outline against the rectangle grown by 0.001 tick, holes by their CG path.
private func doubleCrosses(_ object: PCBSceneObject, _ r: SceneBounds) -> Bool {
    let b = SceneHit.bounds(object.geometry)
    guard !b.isEmpty, b.minX <= r.maxX, r.minX <= b.maxX, b.minY <= r.maxY, r.minY <= b.maxY else { return false }
    let box = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height)
    guard SceneHit.outline(object.geometry).intersects(CGPath(rect: box.insetBy(dx: -0.001, dy: -0.001), transform: nil), using: .evenOdd) else { return false }
    let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
    return !object.holes.contains { hole in SceneHit.holePath(hole).map { path in corners.allSatisfy { path.contains($0) } } ?? false }
}

/// Points and boxes sampled per object (seeded, so every run draws the same): random ones in the bounds grown by the largest
/// tolerance, and on rays from the center, at fixed offsets around every crossing of today's boundary (holes included) and of
/// that boundary grown by each tolerance. `SceneHit.hits` and `intersects` must equal today's answers at every sample, except
/// a crossing today misses while a corner of the box hits by today's point test (CG wrong, counted apart); the counts say how
/// many the kernel decided without the Double fallback.
private struct Agreement: CustomStringConvertible {
    var points = 0, pointsDecided = 0, boxes = 0, boxesDecided = 0, boxesTodayWrong = 0
    var mismatches: [String] = []
    var description: String {
        "points \(pointsDecided)/\(points) kernel-decided, boxes \(boxesDecided)/\(boxes) kernel-decided, \(boxesTodayWrong) boxes where CG was wrong, \(mismatches.count) differ"
    }

    mutating func compare(_ objects: [PCBSceneObject], tolerances: [Double], random: Int, rays: Int, steps: Int) {
        var seed: UInt64 = 0x5EED
        func next() -> Double { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Double(seed >> 11) / 0x1p53 }
        let offsets = [-3, -1, -0.5, -0.01, 0, 0.01, 0.5, 1, 3], reach = (tolerances.max() ?? 0) + 10
        for (k, object) in objects.enumerated() {
            let b = SceneHit.bounds(object.geometry)
            guard !b.isEmpty else { continue }
            var samples = (0..<random).map { _ in ScenePoint(x: b.minX - reach + next() * (b.width + 2 * reach), y: b.minY - reach + next() * (b.height + 2 * reach)) }
            let c = b.center, length = hypot(b.width, b.height) / 2 + reach
            for ray in 0..<rays {
                let angle = (Double(ray) + next()) * 2 * .pi / Double(rays), d = ScenePoint(x: cos(angle), y: sin(angle))
                func at(_ s: Double) -> ScenePoint { .init(x: c.x + s * d.x, y: c.y + s * d.y) }
                var last = doubleHits(object, c, 0), s0 = 0.0
                for step in 1...steps {
                    let s1 = length * Double(step) / Double(steps), now = doubleHits(object, at(s1), 0)
                    defer { last = now; s0 = s1 }
                    guard now != last else { continue }
                    var (lo, hi) = (s0, s1)
                    for _ in 0..<48 { let m = (lo + hi) / 2; if doubleHits(object, at(m), 0) == last { lo = m } else { hi = m } }
                    // The boundary grown by t lies t further out: beyond the crossing when the ray leaves the shape there.
                    for t in tolerances { samples += offsets.map { at(hi + (last ? t : -t) + $0) } }
                }
            }
            for p in samples {
                for t in tolerances {
                    points += 1
                    if SceneHit.decide(object.geometry, against: SceneHit.probe(p), need: Int64(t) + 1, reach: t, region: .init(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y), strokes: false) != nil { pointsDecided += 1 }
                    let picked = SceneHit.hits(object, at: p, tolerance: t), double = doubleHits(object, p, t)
                    if picked != double, mismatches.count < 20 { mismatches.append("object \(k) \(String(describing: object.geometry).prefix(160)) holes \(object.holes) point \(p) t \(t): picked \(picked), Double \(double)") }
                    // The band rule: the samples sit on and around the boundaries, where `clearHits` must leave the kernel its say.
                    if picked != SceneHit.hits(object, at: p, tolerance: t, alwaysKernel: true), mismatches.count < 20 { mismatches.append("object \(k) point \(p) t \(t): band rule \(picked) differs from always-kernel") }
                }
                for h in [0, 0.25, 3, 0.1 * b.width + 1] {
                    let r = SceneBounds(minX: p.x - h, minY: p.y - h, maxX: p.x + h, maxY: p.y + h)
                    boxes += 1
                    if SceneHit.decide(object.geometry, against: SceneHit.probe(r), need: 0, reach: 0, region: r, strokes: true) != nil { boxesDecided += 1 }
                    let kernel = SceneHit.intersects(object, rectangle: r, enclosing: false), double = doubleCrosses(object, r)
                    // Today wrong: CG's crossing misses a box with a corner on the copper (a zero-size box far from the origin).
                    let corners = [ScenePoint(x: r.minX, y: r.minY), .init(x: r.maxX, y: r.minY), .init(x: r.maxX, y: r.maxY), .init(x: r.minX, y: r.maxY)]
                    if kernel, !double, corners.contains(where: { doubleHits(object, $0, 0) }) { boxesTodayWrong += 1; continue }
                    if kernel != double, mismatches.count < 20 { mismatches.append("object \(k) \(String(describing: object.geometry).prefix(160)) holes \(object.holes) box \(r): kernel \(kernel), Double \(double)") }
                }
            }
        }
    }
}

/// B2 on generated shapes (no corpus): every pad shape code at whole and odd rotations, small and large (CG's Bezier slack
/// grows with the radius), with round, square and slot holes; tracks and arcs with half-tick widths and fractional ends, an arc
/// across 0 degrees, a full circle and one wider than its radius; polygons with a hole ring, fractional vertices and a
/// two-point contour.
@Test func kernelPicksEqualTheDoubleTestOnGeneratedShapes() {
    let layer = PcbLayer(0x0100_0001)
    var geometries: [(SceneGeometry, [SceneHole])] = [
        (.track(start: .init(x: 0, y: 0), end: .init(x: 5000, y: 0), width: 100), []),
        (.track(start: .init(x: 0.5, y: 0.25), end: .init(x: 1234.75, y: 987.5), width: 33), []),
        (.track(start: .init(x: -400, y: 300), end: .init(x: -400, y: 300), width: 50), []),
        (.arc(center: .init(x: 0, y: 0), radius: 1000, startAngle: 0, endAngle: 90, width: 100), []),
        (.arc(center: .init(x: 10.5, y: -3), radius: 777.5, startAngle: 350, endAngle: 10, width: 40.5), []),
        (.arc(center: .init(x: 0, y: 0), radius: 300, startAngle: 0, endAngle: 360, width: 20), []),
        (.arc(center: .init(x: 0, y: 0), radius: 100, startAngle: 30, endAngle: 300, width: 300), []),
        (.polygon(contours: [[.init(x: 0, y: 0), .init(x: 10_000, y: 0), .init(x: 10_000, y: 10_000), .init(x: 0, y: 10_000)],
                             [.init(x: 3000.25, y: 3000), .init(x: 7000, y: 3000.5), .init(x: 7000, y: 7000), .init(x: 3000, y: 7000)],
                             [.init(x: 12_000, y: 0), .init(x: 13_000, y: 500)]], mesh: .init(vertices: [], indices: [])), []),
        (.polygon(contours: [[.init(x: 0.5, y: 0), .init(x: 900.75, y: 33.3), .init(x: 450, y: 800.125)]], mesh: .init(vertices: [], indices: [])), []),
    ]
    for kind: UInt8 in [1, 2, 3, 9, 10] {
        for rotation in [0, 30, 90, 137.25] {
            for size in [ScenePoint(x: 600, y: 400), ScenePoint(x: 400, y: 601), ScenePoint(x: 600_000, y: 600_000)] {
                let center = ScenePoint(x: 1000.5, y: -2000)
                let holes = [SceneHole(center: center, size: .init(x: size.y / 3, y: size.y / 3)), SceneHole(center: center, size: .init(x: size.y / 2, y: size.y / 4), rotation: rotation, shape: 1),
                             SceneHole(center: center, size: .init(x: size.y / 2, y: size.y / 5), rotation: 45, shape: 2)][Int(kind) % 3]
                geometries.append((.pad(center: center, size: size, rotation: rotation, shape: kind, cornerRadius: min(size.x, size.y) / 4), kind == 3 ? [] : [holes]))
            }
        }
    }
    let objects = geometries.enumerated().map { i, g in
        var object = PCBSceneObject(identity: PrimitiveRef(.pads, UInt32(i)), layer: layer, geometry: g.0)
        object.holes = g.1
        return object
    }
    var agreement = Agreement()
    agreement.compare(objects, tolerances: [0, 4, 1000.5], random: 64, rays: 12, steps: 64)
    print("PICK-AGREEMENT generated \(agreement)")
    #expect(agreement.mismatches.isEmpty, "\(agreement.mismatches.joined(separator: "\n"))")
    #expect(agreement.pointsDecided * 2 > agreement.points && agreement.boxesDecided * 2 > agreement.boxes)
}

/// B2 on corpus boards: about 600 copper and outline objects of each board (every n-th, text and images left out, which keep
/// their paths), each at its sampled points and boxes. Cancels when resources/boards is missing.
@Test(arguments: [Reference.r2, Reference.r7])
func kernelPicksEqualTheDoubleTestOnCorpusBoards(_ reference: Reference) async throws {
    let board = try await PcbDocument(contentsOf: Corpus.file(reference)).board
    let shapes = PCBScene(board).objects.filter { if case .text = $0.geometry { false } else if case .image = $0.geometry { false } else { true } }
    let step = max(1, shapes.count / 600)
    var agreement = Agreement()
    agreement.compare(stride(from: 0, to: shapes.count, by: step).map { shapes[$0] }, tolerances: [0, 4, 2500], random: 8, rays: 4, steps: 24)
    print("PICK-AGREEMENT \(reference.id) \(agreement)")
    #expect(agreement.mismatches.isEmpty, "\(agreement.mismatches.joined(separator: "\n"))")
}

/// The band rule of `SceneHit.hits` (`clearHits`, DF-801) on the large TI board (PcbLargeBoardRenderTimingTests): a 12 x 12 grid
/// of clicks over its copper at three tolerances, every track, arc and polygon near each (pads, text and images take the kernel
/// path either way), the same hits as the always-kernel path (pours make it slow: the kernel walks their rings). Cancels when
/// the board is missing.
@Test(.timeLimit(.minutes(8))) func bandRuleKeepsTheKernelHitsOnTheLargeBoard() async throws { try await HeavyTestGate.run { try await bandRuleBody() } }
private func bandRuleBody() async throws {
    let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("TI board missing: \(url.path)") }
    let scene = PCBScene(try await PcbDocument(contentsOf: url).board)
    let objects = scene.objects.filter {
        switch $0.geometry { case .track, .arc, .polygon: true; default: false }
    }
    let boxes = objects.map { SceneHit.bounds($0.geometry) }, n = 12, tolerances = [0, 4, 30_000.0], reach = 30_000.0
    // The grid spans the copper with a net, not the scene bounds, which reach far past the board (drawing frames).
    var b = SceneBounds.empty
    for (object, box) in zip(objects, boxes) where object.net != nil { b.include(box) }
    var compared = 0, inBand = 0, hits = 0, mismatches: [String] = []
    for i in 0..<n {
        let x = b.minX + (Double(i) + 0.37) * b.width / Double(n)
        let column = boxes.indices.filter { boxes[$0].minX - reach <= x && x <= boxes[$0].maxX + reach }
        for j in 0..<n {
            let p = ScenePoint(x: x, y: b.minY + (Double(j) + 0.61) * b.height / Double(n))
            let near = column.filter { boxes[$0].minY - reach <= p.y && p.y <= boxes[$0].maxY + reach }
            for t in tolerances {
                for k in near where SceneHit.near(objects[k], p, t) {
                    let object = objects[k], band = SceneHit.hits(object, at: p, tolerance: t), kernel = SceneHit.hits(object, at: p, tolerance: t, alwaysKernel: true)
                    compared += 1
                    if band { hits += 1 }
                    if SceneHit.clearHits(object.geometry, at: p, tolerance: t) == nil { inBand += 1 }
                    if band != kernel, mismatches.count < 20 { mismatches.append("object \(k) point \(p) t \(t): band rule \(band), kernel \(kernel)") }
                }
            }
        }
    }
    print("PICK-BAND large board: \(compared) object-click pairs, \(hits) hits, \(inBand) in the band, \(mismatches.count) differ")
    #expect(compared > 1000)
    #expect(mismatches.isEmpty, "\(mismatches.joined(separator: "\n"))")
}

/// DF-971: `rectangleHits` (index boxes inside the rectangle skip the shape test) answers as the per-object test over
/// `objects(meeting:)` does, enclosing and crossing, around the whole board and across parts of it, with a hidden layer and a
/// hidden Multi-Layer layer; with an arc, a rotated Multi-Layer pad with a solder opening, a track with a primitive mask (its
/// opening reaches far past its box) and the case copper hidden, mask shown (the openings carry the copper rows' identities).
@Test func rectangleHitsMatchThePerObjectTest() throws {
    var fixture = Fixture()
    fixture.board.arcs.append(Arc(header: .init(layer: Fixture.top, net: fixture.gnd), centerX: 2000, centerY: -2500, radius: 800, startAngle: 20, endAngle: 250, width: 80))
    let wide = PadShape(shape: 2, sizeX: 700, sizeY: 300)
    fixture.board.pads.append(Pad(header: .init(layer: Fixture.multi, net: fixture.gnd), designator: "2", x: 5500, y: -2500, top: wide, middle: wide, bottom: wide,
                                  holeSize: 100, rotation: 30, plated: true, stackMode: 0, mask: .init(solder: 200, solderMode: 2)))
    fixture.board.tracks.append(Track(header: .init(layer: Fixture.top, net: fixture.gnd), startX: 500, startY: 2000, endX: 4000, endY: 2000, width: 100))
    fixture.board.primitiveMasks = ["Track": [2: .init(solder: .manual(2000))]] // slot 2 is the free track of `Fixture`, 3 the one just added
    fixture.board.primitiveMasks["Track"]![3] = .init(solder: .manual(2000))
    let picker = fixture.picker, b = picker.scene.bounds
    #expect(picker.scene.objects.contains { $0.layer.rawValue == 0x0103_000A && $0.identity.pcb?.kind == .pads })
    #expect(picker.scene.objects.contains { $0.layer.rawValue == 0x0103_000A && $0.identity.pcb?.kind == .tracks })
    let rects = [SceneBounds(minX: b.minX - 1000, minY: b.minY - 1000, maxX: b.maxX + 1000, maxY: b.maxY + 1000),
                 SceneBounds(minX: -1500, minY: -1500, maxX: 3500, maxY: 1500), SceneBounds(minX: 500, minY: 4500, maxX: 2500, maxY: 6500),
                 SceneBounds(minX: -200, minY: -4500, maxX: 6000, maxY: 1200),
                 SceneBounds(minX: -500, minY: 1000, maxX: 5000, maxY: 3000), // encloses the masked track's box, not its opening
                 SceneBounds(minX: 4800, minY: -3200, maxX: 6200, maxY: -1800)] // around the rotated pad's copper
    // DF-971: also every tree's layer hidden (its whole tree skipped, the Multi-Layer copper still drawn), then every layer.
    let all = picker.index.layers, every = Array(Set(all).union(picker.copper))
    for rect in rects { for enclosing in [true, false] { for (hidden, through) in [([PcbLayer](), [PcbLayer]()), ([Fixture.inner], [Fixture.top]), (all, []), (every, every)] {
        var expected: [PrimitiveRef: Bool] = [:]
        for object in picker.objects(meeting: rect) {
            guard let layer = object.layer.pcb, !Set(object.multiLayer ? through : hidden).contains(layer), let ref = object.identity.pcb else { continue }
            let hit = SceneHit.intersects(object, rectangle: rect, enclosing: enclosing)
            expected[ref] = enclosing ? (expected[ref] ?? true) && hit : (expected[ref] ?? false) || hit
        }
        let hits = picker.rectangleHits(rect, enclosing: enclosing, hidden: Set(hidden), multiLayerHidden: Set(through))
        #expect(Dictionary(uniqueKeysWithValues: hits.map { ($0.ref, $0.hit) }) == expected, "\(rect) enclosing=\(enclosing) hidden=\(hidden)")
        // Copper hidden, mask shown: the openings are still drawn and select their rows.
        #expect(hidden != all || rect != rects[0] || !expected.isEmpty)
    } } }
    // The whole board encloses every shape.
    let whole = picker.rectangleHits(rects[0], enclosing: true, hidden: [], multiLayerHidden: [])
    #expect(!whole.contains { !$0.hit })
}
