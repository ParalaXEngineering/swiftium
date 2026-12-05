import AltiumFormats
import Foundation
import SwiftiumGeometry
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

@Test func clipperBridgeUnionsAndSubtractsInIntegerTicks() throws {
    func square(_ x: Double, _ y: Double, _ side: Double) -> [ScenePoint] { [.init(x: x, y: y), .init(x: x + side, y: y), .init(x: x + side, y: y + side), .init(x: x, y: y + side)] }
    func area(_ polygons: [[[ScenePoint]]]) -> Double { polygons.flatMap { $0 }.reduce(0) { $0 + SceneTriangulation.area($1) } }
    // Two 10 x 10 squares overlapping by 5 x 5: one outline of area 175.
    let union = try #require(PolygonBoolean.run(.union, [square(0, 0, 10), square(5, 5, 10)]))
    #expect(union.count == 1 && union[0].count == 1 && area(union) == 175)
    // Square minus an inner square: one polygon with one clockwise hole.
    let ring = try #require(PolygonBoolean.run(.difference, [square(0, 0, 10)], [square(3, 3, 4)]))
    #expect(ring.count == 1 && ring[0].count == 2 && area(ring) == 84 && SceneTriangulation.area(ring[0][1]) < 0)
}

private let mil = 10_000.0

/// A counter-clockwise square in ticks; `clockwise` for a hole under non-zero fill.
private func square(_ x: Int64, _ y: Int64, _ side: Int64, clockwise: Bool = false) -> [P64] {
    let ring = [P64(x, y), P64(x + side, y), P64(x + side, y + side), P64(x, y + side)]
    return clockwise ? ring.reversed() : ring
}

private func filled(_ rings: [[P64]]) -> Double { rings.reduce(0) { $0 + PolygonBoolean.area($1) } }

@Test func clipperOffsetsASquareWithRoundedCorners() throws {
    let side = 100 * mil, d = 10 * mil, tolerance = 0.01 * mil
    let s = square(0, 0, Int64(side))
    // Grown: the square, four side strips and four quarter circles.
    let grown = try #require(PolygonBoolean.offset([s], by: d, arcTolerance: tolerance))
    let expectedGrown = side * side + 4 * side * d + .pi * d * d
    #expect(grown.count == 1 && abs(filled(grown) - expectedGrown) / expectedGrown < 1e-4)
    // Shrunk: a square of side - 2 d (inner corners stay sharp).
    let shrunk = try #require(PolygonBoolean.offset([s], by: -d, arcTolerance: tolerance))
    let expectedShrunk = (side - 2 * d) * (side - 2 * d)
    #expect(shrunk.count == 1 && abs(filled(shrunk) - expectedShrunk) / expectedShrunk < 1e-6)
}

@Test func clipperOffsetsAnOpenSegmentIntoACapsuleOrABar() throws {
    let length = 200 * mil, r = 5 * mil, segment = [P64(0, 0), P64(Int64(length), 0)]
    // Chords lose about (2/3) * arc tolerance * circumference: 7.5e-5 of the area at 0.001 mil.
    let capsule = try #require(PolygonBoolean.offset(openPaths: [segment], by: r, end: .round, arcTolerance: 0.001 * mil))
    let expectedCapsule = 2 * r * length + .pi * r * r
    #expect(capsule.count == 1 && abs(filled(capsule) - expectedCapsule) / expectedCapsule < 2e-4)
    let bar = try #require(PolygonBoolean.offset(openPaths: [segment], by: r, end: .butt, arcTolerance: 0.01 * mil))
    #expect(bar.count == 1 && abs(filled(bar) - 2 * r * length) / (2 * r * length) < 1e-6)
}

@Test func clipperTreeFlattensNestedIslands() throws {
    // A 100-tick square with a 60-tick hole holding a 20-tick island: outer, hole, then the island as an outer again.
    let tree = try #require(PolygonBoolean.tree(.union, [square(0, 0, 100), square(20, 20, 60, clockwise: true), square(40, 40, 20)]))
    #expect(tree.holes == [false, true, false])
    #expect(tree.rings.map { abs(PolygonBoolean.area($0)) } == [10_000, 3_600, 400])
    #expect(PolygonBoolean.area(tree.rings[0]) > 0 && PolygonBoolean.area(tree.rings[1]) < 0 && PolygonBoolean.area(tree.rings[2]) > 0)
    #expect(tree.area == 10_000 - 3_600 + 400 && tree.islandCount == 2)
}

@Test func clipperXorsTwoOverlappingSquares() throws {
    // Two 10 x 10 squares overlapping by 5 x 5: 200 - 2 * 25.
    let xor = try #require(PolygonBoolean.tree(.xor, [square(0, 0, 10)], [square(5, 5, 10)]))
    #expect(xor.area == 150)
}

@Test func clipperRefusesCoordinatesOutsideItsRange() {
    let far = Int64.max >> 1
    #expect(PolygonBoolean.tree(.union, [[P64(0, 0), P64(far, 0), P64(0, 10)]]) == nil)
    #expect(PolygonBoolean.offset([[P64(0, 0), P64(far, 0), P64(0, 10)]], by: 1, arcTolerance: 0) == nil)
    #expect(PolygonBoolean.offset(openPaths: [[P64(0, 0), P64(far, 0)]], by: 1, end: .round, arcTolerance: 0) == nil)
    #expect(PolygonBoolean.offset([square(0, 0, 10)], by: .infinity, arcTolerance: 0) == nil)
}

/// The one pour of the `simple` fixture: its stored pieces, unioned through the tree boolean, survive an offset by +1 mil and
/// back by -1 mil with the same area (within 0.1 %) and island count.
@Test func clipperRoundTripsTheSimpleFixturePour() async throws {
    let url = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
    let board = try await PcbDocument(contentsOf: url).board
    let pieces = PcbCopper(board, scene: PCBScene(board, triangulates: false)).lands.filter { $0.kind == .poly }
    #expect(Set(pieces.map(\.polygon)).count == 1)
    var rings: [[P64]] = []
    for land in pieces {
        for shape in land.shapes {
            guard case let .polygon(pieceRings, nonZero) = shape.core else { Issue.record("pour piece is not a polygon"); continue }
            rings += try #require(PolygonBoolean.tree(.union, pieceRings, evenOdd: !nonZero)).rings
        }
    }
    let stored = try #require(PolygonBoolean.tree(.union, rings))
    let grown = try #require(PolygonBoolean.offset(stored.rings, by: mil, arcTolerance: 0.1 * mil))
    let back = try #require(PolygonBoolean.offset(grown, by: -mil, arcTolerance: 0.1 * mil))
    let round = try #require(PolygonBoolean.tree(.union, back))
    #expect(stored.area > 0 && abs(round.area - stored.area) / stored.area < 1e-3)
    #expect(round.islandCount == stored.islandCount)
}
