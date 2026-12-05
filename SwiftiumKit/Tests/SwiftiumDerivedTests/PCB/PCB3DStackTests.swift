import AltiumContainer
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumDerived

private let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
private let mil = 10_000.0, mm = 1 / 0.00000254

/// Overlay, mask, L1 35 um, core 0.2 mm, L2 18 um, prepreg 0.1 mm, L3 35 um, mask, overlay.
private func stack() -> [PCB3DParameters.StackLayer] {
    func ticks(_ millimetres: Double) -> Int64 { Int64((millimetres * mm).rounded()) }
    return [.init(name: "Top Overlay", layer: PcbLayer(0x01030006), kind: .overlay, thicknessTicks: nil),
            .init(name: "Top Solder", layer: PcbLayer(0x0103000A), kind: .solderMask, thicknessTicks: ticks(0.02)),
            .init(name: "L1", layer: top, kind: .signal, thicknessTicks: ticks(0.035)),
            .init(name: "Core", layer: PcbLayer(0x01040001), kind: .core, thicknessTicks: ticks(0.2)),
            .init(name: "L2", layer: mid, kind: .signal, thicknessTicks: ticks(0.018)),
            .init(name: "Prepreg", layer: PcbLayer(0x01040002), kind: .prepreg, thicknessTicks: ticks(0.1)),
            .init(name: "L3", layer: bottom, kind: .signal, thicknessTicks: ticks(0.035)),
            .init(name: "Bottom Solder", layer: PcbLayer(0x0103000B), kind: .solderMask, thicknessTicks: ticks(0.02)),
            .init(name: "Bottom Overlay", layer: PcbLayer(0x01030007), kind: .overlay, thicknessTicks: nil)]
}
private let square = [ScenePoint(x: 0, y: 0), .init(x: 10 * mm, y: 0), .init(x: 10 * mm, y: 10 * mm), .init(x: 0, y: 10 * mm)]
private func build(_ board: Board) -> PCB3DStackBuilder.Result {
    var board = board
    for (i, layer) in [top, mid, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    return PCB3DStackBuilder.build(board: board, parameters: .init(stack: stack()), outline: square, origin: .init(x: 5 * mm, y: 5 * mm))
}
private func layer(_ result: PCB3DStackBuilder.Result, _ name: String) throws -> PCB3DStackLayer { try #require(result.layers.first { $0.name == name }) }
/// Area of the upward cap at `z` (millimetres squared).
private func capArea(_ mesh: PCB3DLayerMesh, z: Double) -> Double {
    var area = 0.0
    for i in stride(from: 0, to: mesh.indices.count, by: 3) {
        let p = (0..<3).map { mesh.vertices[Int(mesh.indices[i + $0])] }
        guard p.allSatisfy({ abs(Double($0.z) - z) < 1e-6 }) else { continue }
        area += Double((p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x)) / 2
    }
    return area
}

@Test func threeDStackRowsTakeTheirZRangeFromTheStackup() throws {
    let result = build(Board())
    #expect(result.layers.map(\.name) == stack().map(\.name))
    func range(_ name: String) throws -> (Double, Double) { let l = try layer(result, name); return (l.low, l.high) }
    func near(_ a: (Double, Double), _ b: (Double, Double)) -> Bool { abs(a.0 - b.0) < 1e-5 && abs(a.1 - b.1) < 1e-5 }
    #expect(near(try range("Bottom Solder"), (0, 0.02)))
    #expect(near(try range("L3"), (0.02, 0.055)))
    #expect(near(try range("Prepreg"), (0.055, 0.155)))
    #expect(near(try range("L2"), (0.155, 0.173)))
    #expect(near(try range("Core"), (0.173, 0.373)))
    #expect(near(try range("L1"), (0.373, 0.408)))
    #expect(near(try range("Top Solder"), (0.408, 0.428)))
    #expect(try range("Top Overlay").0 == range("Top Solder").1 && range("Bottom Overlay").1 == 0)
    #expect(try result.thickness == range("Top Solder").1)
    // Explode indices count from the bottom row, and every vertex carries its row's index.
    #expect(result.layers.map(\.index) == Array((0..<9).reversed()))
    for row in result.layers { #expect(row.mesh.vertices.allSatisfy { $0.layer == UInt32(row.index) }) }
    let core = try layer(result, "Core")
    #expect(!core.mesh.vertices.isEmpty && Set(core.mesh.vertices.map(\.z)) == [Float(core.low), Float(core.high)])
    #expect(abs(capArea(core.mesh, z: core.high) - 100) < 1e-3)
}

@Test func threeDBlindViaBarrelSpansOnlyItsRows() throws {
    var board = Board()
    _ = board.vias.append(.init(header: .init(layer: top), x: Int64(3 * mm), y: Int64(3 * mm), diameter: Int64(0.5 * mm), holeSize: Int64(0.25 * mm), startLayer: top, endLayer: mid))
    _ = board.vias.append(.init(header: .init(layer: top), x: Int64(7 * mm), y: Int64(7 * mm), diameter: Int64(0.5 * mm), holeSize: Int64(0.25 * mm), startLayer: top, endLayer: bottom))
    let result = build(board)
    #expect(result.drillHoleCount == 2)
    // Barrel 0 (blind): from the bottom of L2 to the top of L1; its rings move with those rows when exploded.
    let range = try #require(result.barrels.primitives.first { $0.ref == PrimitiveRef(.vias, 0) }?.indices)
    let vertices = result.barrels.indices[range].map { result.barrels.vertices[Int($0)] }
    let l1 = try layer(result, "L1"), l2 = try layer(result, "L2")
    #expect(Set(vertices.map(\.z)) == [Float(l2.low), Float(l1.high)])
    #expect(vertices.allSatisfy { $0.z == Float(l1.high) ? $0.layer == UInt32(l1.index) : $0.layer == UInt32(l2.index) })
    #expect(vertices.allSatisfy { abs(hypot(Double($0.x) + 2, Double($0.y) + 2) - 0.125) < 1e-4 })
    // The core is drilled for both vias, the prepreg only for the through via.
    let drilled = (0.25 + 2 * 0.0254) * mm, ring = PCB3DStackBuilder.ring(.init(center: .init(x: 0, y: 0), size: .init(x: drilled, y: drilled)))
    let hole = abs(SceneTriangulation.area(ring)) / mm / mm, core = try layer(result, "Core"), prepreg = try layer(result, "Prepreg")
    #expect(abs(capArea(core.mesh, z: core.high) - (100 - 2 * hole)) < 2e-3)
    #expect(abs(capArea(prepreg.mesh, z: prepreg.high) - (100 - hole)) < 2e-3)
    // Copper annular rings appear on every row of the via span only.
    #expect(try layer(result, "L1").mesh.primitives.count == 2 && layer(result, "L2").mesh.primitives.count == 2 && layer(result, "L3").mesh.primitives.count == 1)
}

@Test func threeDMechanicalPadsDoNotCreateDrills() throws {
    var board = Board()
    let shape = PadShape(shape: 1, sizeX: Int64(mm), sizeY: Int64(mm))
    let id = board.pads.append(.init(header: .init(layer: PcbLayer(0x01020003)), designator: "", x: Int64(5 * mm), y: Int64(5 * mm),
                                     top: shape, middle: shape, bottom: shape, holeSize: Int64(mm), rotation: 0, plated: true, stackMode: 0))
    let result = build(board)
    #expect(result.drillHoleCount == 0 && result.barrels.indices.isEmpty)
    let core = try layer(result, "Core")
    #expect(abs(capArea(core.mesh, z: core.high) - 100) < 1e-3)
    #expect(!result.issues.contains { $0.contains("unevidenced") })

    // Other single-layer holes are drilled through the stack, as fabrication drills them.
    for singleLayer in [top, PcbLayer(0x01030006)] {
        var pad = board.pads[id]!; pad.header.layer = singleLayer
        try board.pads.update(id, to: pad)
        let drilled = build(board)
        #expect(drilled.drillHoleCount == 1 && !drilled.barrels.indices.isEmpty)
        #expect(!drilled.issues.contains { $0.contains("Pad(0)") })
    }
}

/// pcb-copper C2a: an unpoured polygon draws a selection outline in the viewer scene; the 3D stack does not extrude it as copper.
@Test func threeDUnpouredPolygonOutlineIsNotCopper() throws {
    var board = Board()
    let outline = board.shapeOutlines.append([(2, 2), (8, 2), (8, 8), (2, 8), (2, 2)].map { ShapeVertex(x: Int64($0.0 * mm), y: Int64($0.1 * mm)) })
    _ = board.polygons.append(Polygon(layer: top, net: nil, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: Int64(0.2 * mm), shelved: false, outline: outline))
    #expect(!PCBSceneBuilder.unpouredPolygons(board).isEmpty)
    let l1 = try layer(build(board), "L1")
    #expect(l1.mesh.vertices.isEmpty && l1.mesh.primitives.isEmpty)
}

@Test func threeDPourKeepsItsHoleAndTracksHaveCopperThickness() throws {
    var board = Board()
    let point = { (x: Double, y: Double) in ContourPoint(x: Int64(x * mm), y: Int64(y * mm)) }
    let contours = board.contours.append(outline: [point(1, 1), point(9, 1), point(9, 9), point(1, 9)], holes: [[point(4, 4), point(6, 4), point(6, 6), point(4, 6)]])
    _ = board.regions.append(.init(header: .init(layer: top), kind: 0, contours: contours))
    _ = board.tracks.append(.init(header: .init(layer: bottom), startX: Int64(2 * mm), startY: Int64(2 * mm), endX: Int64(8 * mm), endY: Int64(2 * mm), width: Int64(0.2 * mm)))
    _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006)), x: Int64(2 * mm), y: Int64(7 * mm), height: Int64(1 * mm), strokeWidth: 10_000,
                                 rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "O"))
    let result = build(board)
    let l1 = try layer(result, "L1"), l3 = try layer(result, "L3"), silk = try layer(result, "Top Overlay")
    // A glyph counter stays open: the "O" covers less than its outer contour.
    #expect(silk.mesh.primitives.map(\.ref) == [PrimitiveRef(.texts, 0)])
    let glyph = capArea(silk.mesh, z: silk.high), outer = silk.mesh.vertices.filter { $0.z == Float(silk.high) }
    let width = Double(outer.map(\.x).max()! - outer.map(\.x).min()!), height = Double(outer.map(\.y).max()! - outer.map(\.y).min()!)
    #expect(glyph > 0.05 && glyph < 0.6 * width * height)
    #expect(abs(capArea(l1.mesh, z: l1.high) - 60) < 1e-3)
    #expect(abs(capArea(l1.mesh, z: l1.low) + 60) < 1e-3)
    // Stadium: 6 x 0.2 plus the round caps, within the chord tolerance.
    #expect(abs(capArea(l3.mesh, z: l3.high) - (1.2 + Double.pi * 0.01)) < 3e-3)
    #expect(Set(l3.mesh.vertices.map(\.z)) == [Float(l3.low), Float(l3.high)])
}

@Test func threeDOverlappingMaskOpeningsUnite() throws {
    var board = Board()
    let shape = PadShape(shape: 2, sizeX: Int64(1 * mm), sizeY: Int64(1 * mm))
    for x in [3.0, 3.5] {
        _ = board.pads.append(.init(header: .init(layer: top), designator: "1", x: Int64(x * mm), y: Int64(5 * mm), top: shape, middle: shape, bottom: shape,
                                    holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: .init(solder: 0, solderMode: 2)))
    }
    let result = build(board)
    let mask = try layer(result, "Top Solder")
    // Two overlapping 1 mm openings remove their 1.5 x 1 mm union.
    #expect(abs(capArea(mask.mesh, z: mask.high) - (100 - 1.5)) < 1e-3)
}

@Test func openRexThreeDStackBuildsEveryRowWithinBudget() async throws {
    let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Optional OpenRex V1I1 reference absent under SWIFTIUM_REFS") }
    let document = try await PcbDocument(contentsOf: url)
    let parameters = document.preview3DParameters()
    let outline = try PCB3DScene.outlinePoints(parameters.outline)
    var bounds = SceneBounds.empty; for p in outline { bounds.include(p) }
    let start = ContinuousClock.now
    let result = PCB3DStackBuilder.build(board: document.board, parameters: parameters, outline: outline, origin: bounds.center)
    let elapsed = ContinuousClock.now - start
    #expect(result.drillHoleCount == 2_516)
    #expect(result.layers.count == 23)
    let triangles = result.layers.reduce(result.barrels.triangleCount) { $0 + $1.mesh.triangleCount }
    print("OPENREX_3D_STACK ms=\(elapsed / .milliseconds(1)) triangles=\(triangles) barrels=\(result.barrels.triangleCount)")
}

@Test func threeDStackedBlindViasKeepEachBarrelAndHole() throws {
    var board = Board()
    // Same position and drill, consecutive spans: L1-L2 over L2-L3.
    for (start, end) in [(top, mid), (mid, bottom)] {
        _ = board.vias.append(.init(header: .init(layer: top), x: Int64(5 * mm), y: Int64(5 * mm), diameter: Int64(0.5 * mm), holeSize: Int64(0.25 * mm), startLayer: start, endLayer: end))
    }
    let result = build(board)
    #expect(result.drillHoleCount == 2 && result.barrels.primitives.count == 2)
    let drilled = (0.25 + 2 * 0.0254) * mm, ring = PCB3DStackBuilder.ring(.init(center: .init(x: 0, y: 0), size: .init(x: drilled, y: drilled)))
    let hole = abs(SceneTriangulation.area(ring)) / mm / mm
    for name in ["Core", "Prepreg"] { let row = try layer(result, name); #expect(abs(capArea(row.mesh, z: row.high) - (100 - hole)) < 2e-3) }
}

@Test func threeDSplitPlanesAreSeparateRegionsWithTheirNets() throws {
    var board = Board()
    let plane = PcbLayer(0x01010001)
    var rows = stack()
    rows[4] = .init(name: "L2", layer: plane, kind: .plane, thicknessTicks: rows[4].thicknessTicks)
    let nets = [board.nets.append(Net(name: "GND")), board.nets.append(Net(name: "VCC"))]
    // Left and right halves with a 1 mm split between them.
    for (i, (x0, x1)) in [(0.0, 4.5), (5.5, 10.0)].enumerated() {
        let corners = [(x0, 0.0), (x1, 0.0), (x1, 10.0), (x0, 10.0)].map { ShapeVertex(x: Int64($0.0 * mm), y: Int64($0.1 * mm)) }
        _ = board.polygons.append(Polygon(layer: plane, net: nets[i], name: "Plane \(i)", isSplitPlane: true, hatchStyle: "Solid", trackWidth: 0,
                                          shelved: false, outline: board.shapeOutlines.append(corners)))
    }
    for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let result = PCB3DStackBuilder.build(board: board, parameters: .init(stack: rows), outline: square, origin: .init(x: 5 * mm, y: 5 * mm))
    let l2 = try layer(result, "L2")
    // Two 4.5 x 10 regions, not one board-wide sheet; each vertex carries its plane's net.
    #expect(abs(capArea(l2.mesh, z: l2.high) - 90) < 1e-3)
    #expect(Set(l2.mesh.vertices.map(\.net)) == Set(nets.map(\.slot)))
    #expect(l2.mesh.vertices.allSatisfy { ($0.x < 0) == ($0.net == nets[0].slot) })
}

@Test func threeDOverlappingPlaneAperturesKeepTheCopperBetweenThem() throws {
    var board = Board()
    let plane = PcbLayer(0x01010001)
    var rows = stack()
    rows[4] = .init(name: "L2", layer: plane, kind: .plane, thicknessTicks: rows[4].thicknessTicks)
    // An L of two 4 x 1 mm apertures overlapping at their corner; a hull would also take the copper inside the L.
    for (x1, y1, x2, y2) in [(1.0, 1.0, 5.0, 2.0), (1.0, 1.0, 2.0, 5.0)] {
        _ = board.fills.append(.init(header: .init(layer: plane), x1: Int64(x1 * mm), y1: Int64(y1 * mm), x2: Int64(x2 * mm), y2: Int64(y2 * mm), rotation: 0))
    }
    for (i, layer) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: layer, name: "L\(i + 1)", stackPosition: i)) }
    let result = PCB3DStackBuilder.build(board: board, parameters: .init(stack: rows), outline: square, origin: .init(x: 5 * mm, y: 5 * mm))
    let l2 = try layer(result, "L2")
    #expect(abs(capArea(l2.mesh, z: l2.high) - (100 - 7)) < 1e-3)
}

@Test func threeDPourGetsTheHoleOfAForeignDrill() throws {
    var board = Board()
    let point = { (x: Double, y: Double) in ContourPoint(x: Int64(x * mm), y: Int64(y * mm)) }
    _ = board.regions.append(.init(header: .init(layer: bottom), kind: 0, contours: board.contours.append(outline: [point(1, 1), point(9, 1), point(9, 9), point(1, 9)])))
    // A hole-only unplated pad: no copper of its own, but its drill crosses the pour.
    let none = PadShape(shape: 1, sizeX: 0, sizeY: 0)
    _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "", x: Int64(5 * mm), y: Int64(5 * mm), top: none, middle: none, bottom: none,
                                holeSize: Int64(1 * mm), rotation: 0, plated: false, stackMode: 0))
    let result = build(board)
    let l3 = try layer(result, "L3")
    let hole = abs(SceneTriangulation.area(PCB3DStackBuilder.ring(.init(center: .init(x: 0, y: 0), size: .init(x: mm, y: mm))))) / mm / mm
    #expect(abs(capArea(l3.mesh, z: l3.high) - (64 - hole)) < 1e-3)
}

@Test func threeDEdgeCrossingOpeningIsClippedAndIslandsStay() throws {
    var board = Board()
    let shape = PadShape(shape: 2, sizeX: Int64(1 * mm), sizeY: Int64(1 * mm))
    // Half of a 1 mm opening hangs over the board edge.
    _ = board.pads.append(.init(header: .init(layer: top), designator: "1", x: 0, y: Int64(5 * mm), top: shape, middle: shape, bottom: shape,
                                holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: .init(solder: 0, solderMode: 2)))
    // A 2 x 2 mm mask opening drawn as a region with a 1 x 1 mm island of mask left inside.
    let point = { (x: Double, y: Double) in ContourPoint(x: Int64(x * mm), y: Int64(y * mm)) }
    let contours = board.contours.append(outline: [point(6, 6), point(8, 6), point(8, 8), point(6, 8)], holes: [[point(6.5, 6.5), point(7.5, 6.5), point(7.5, 7.5), point(6.5, 7.5)]])
    _ = board.regions.append(.init(header: .init(layer: PcbLayer(0x0103000A)), kind: 0, contours: contours))
    let mask = try layer(build(board), "Top Solder")
    #expect(abs(capArea(mask.mesh, z: mask.high) - (100 - 0.5 - 3)) < 1e-3)
}

/// A hole-only unplated pad on every copper row with a square drill of `side` mm at (`x`, `y`).
private func squareDrill(_ board: inout Board, x: Double, y: Double, side: Double) {
    board.padStacks.append(.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 1, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                                 roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: []))
    let none = PadShape(shape: 1, sizeX: 0, sizeY: 0)
    _ = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "", x: Int64(x * mm), y: Int64(y * mm), top: none, middle: none, bottom: none,
                                holeSize: Int64(side * mm), rotation: 0, plated: false, stackMode: 0, stack: UInt32(board.padStacks.count - 1)))
}

@Test func threeDPourHalfCoveredByAForeignSquareDrillKeepsTheCut() throws {
    var board = Board()
    let point = { (x: Double, y: Double) in ContourPoint(x: Int64(x * mm), y: Int64(y * mm)) }
    _ = board.regions.append(.init(header: .init(layer: bottom), kind: 0, contours: board.contours.append(outline: [point(4, 4), point(6, 4), point(6, 6), point(4, 6)])))
    // The 2 mm square drill takes the right half: the remainder still has four vertices.
    squareDrill(&board, x: 6, y: 5, side: 2)
    let l3 = try layer(build(board), "L3")
    #expect(abs(capArea(l3.mesh, z: l3.high) - 2) < 1e-6)
}

@Test func threeDRoundPadAroundASquareDrillLosesTheSquare() throws {
    var board = Board()
    squareDrill(&board, x: 5, y: 5, side: 0.5)
    let round = PadShape(shape: 1, sizeX: Int64(1 * mm), sizeY: Int64(1 * mm))
    _ = board.pads.append(.init(header: .init(layer: top), designator: "1", x: Int64(5 * mm), y: Int64(5 * mm), top: round, middle: round, bottom: round,
                                holeSize: 0, rotation: 0, plated: false, stackMode: 0))
    let l1 = try layer(build(board), "L1")
    let disc = abs(SceneTriangulation.area(PCB3DStackBuilder.padRing(.init(x: 0, y: 0), .init(x: mm, y: mm), 0, 1, 0))) / mm / mm
    #expect(abs(capArea(l1.mesh, z: l1.high) - (disc - 0.25)) < 1e-4)
}

@Test func threeDNestedFallbackOpeningUsesEvenOdd() throws {
    var board = Board()
    // Nested squares 4/3.2/2.4/1.6 mm cannot triangulate as outer plus holes; even-odd opens 16 - 10.24 + 5.76 - 2.56 mm².
    let point = { (x: Double, y: Double) in ContourPoint(x: Int64((x * mm).rounded()), y: Int64((y * mm).rounded())) }
    let squares = [4.0, 3.2, 2.4, 1.6].map { side in [point(5 - side / 2, 5 - side / 2), point(5 + side / 2, 5 - side / 2), point(5 + side / 2, 5 + side / 2), point(5 - side / 2, 5 + side / 2)] }
    let contours = board.contours.append(outline: squares[0], holes: Array(squares.dropFirst()))
    _ = board.regions.append(.init(header: .init(layer: PcbLayer(0x0103000A)), kind: 0, contours: contours))
    let mask = try layer(build(board), "Top Solder")
    #expect(abs(capArea(mask.mesh, z: mask.high) - (100 - 8.96)) < 1e-3)
}

@Test func threeDMaskDefaultsExpandRulePadsAndKeepExplicitOpenings() throws {
    var board = Board()
    let shape = PadShape(shape: 2, sizeX: Int64(mm), sizeY: Int64(mm))
    for (x, mask) in [(2.0, PCBMaskSettings()), (5.0, PCBMaskSettings(solder: 0, solderMode: 2))] {
        _ = board.pads.append(.init(header: .init(layer: top), designator: "1", x: Int64(x * mm), y: Int64(5 * mm),
                                   top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: mask))
    }
    _ = board.fills.append(.init(header: .init(layer: PcbLayer(0x0103000A)), x1: Int64(7 * mm), y1: Int64(4 * mm),
                                x2: Int64(8 * mm), y2: Int64(5 * mm), rotation: 0))
    let expansion: Int64 = 50_000
    let drawn = board.withMaskDefaults(solder: expansion, paste: 0)
    let mask = try layer(build(drawn), "Top Solder")
    let side = 1 + 2 * Double(expansion) / mm
    #expect(abs(capArea(mask.mesh, z: mask.high) - (100 - side * side - 1 - 1)) < 1e-3)
    #expect(board.maskRules.isEmpty)
}

@Test func threeDBoardCutoutAndBoardShapeSlotRemoveTheExpectedBodyArea() async throws {
    let document = try await PcbDocument(data: PCBViewerFixture.board()), parameters = document.preview3DParameters()
    #expect(parameters.cutouts.count == 2)
    let scene = PCB3DScene.build(board: document.board, parameters: parameters)
    let dielectric = try #require(scene.stack.first { $0.kind == .dielectric })
    // 1000 x 1000 mil board, two separate 200 x 200 mil through-cuts.
    let expected = (1000.0 * 1000 - 2 * 200 * 200) * 0.0254 * 0.0254
    #expect(abs(capArea(dielectric.mesh, z: dielectric.high) - expected) < 0.001)
    for row in scene.stack where row.kind == .solderMask {
        #expect(abs(capArea(row.mesh, z: row.high) - expected) < 0.001)
    }
    // No cap triangle may cover either centre; the hole walls must exist at both Z surfaces.
    for x in [-5.08, 5.08] {
        let point = ScenePoint(x: x, y: -5.08)
        for i in stride(from: 0, to: dielectric.mesh.indices.count, by: 3) {
            let p = (0..<3).map { dielectric.mesh.vertices[Int(dielectric.mesh.indices[i + $0])] }
            guard p.allSatisfy({ abs(Double($0.z) - dielectric.high) < 1e-6 }) else { continue }
            let a = p.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            let crosses = (0..<3).map { SceneTriangulation.cross(a[$0], a[($0 + 1) % 3], point) }
            #expect(!(crosses.allSatisfy { $0 >= 0 } || crosses.allSatisfy { $0 <= 0 }))
        }
        #expect(dielectric.mesh.vertices.contains { abs(Double($0.x) - (x - 2.54)) < 1e-5 && abs(Double($0.y) + 7.62) < 1e-5 })
    }
    #expect(!scene.issues.contains { $0.contains("failed") || $0.contains("without its holes") })
}

@Test func threeDPasteLayersNeverProduceRowsOrGeometry() {
    var parameters = PCB3DParameters(stack: stack())
    parameters.stack.insert(.init(name: "Top Paste", layer: PcbLayer(0x01030008), kind: .paste, thicknessTicks: 100_000), at: 0)
    var board = Board()
    _ = board.fills.append(.init(header: .init(layer: PcbLayer(0x01030008)), x1: 0, y1: 0, x2: 100_000, y2: 100_000, rotation: 0))
    let scene = PCB3DStackBuilder.build(board: board, parameters: parameters, outline: square, origin: .init(x: 0, y: 0))
    #expect(scene.layers.map(\.name) == stack().map(\.name))
    #expect(!scene.layers.contains { $0.layer == PcbLayer(0x01030008) })
}
