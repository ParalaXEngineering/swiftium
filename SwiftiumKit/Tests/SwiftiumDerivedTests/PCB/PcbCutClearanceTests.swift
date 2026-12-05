import AltiumFormats
import Foundation
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B1806/B1807 (/<id>, Altium 26.1.1): an unplated pad's hole and a board cutout against pour copper, on a
// generated board: Clearance, Short-Circuit and Board Outline Clearance in the check, and the pour clears them.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
private let square = [ShapeVertex(x: 0, y: 0), ShapeVertex(x: 1000 * mil, y: 0), ShapeVertex(x: 1000 * mil, y: 1000 * mil), ShapeVertex(x: 0, y: 1000 * mil)]

private func rule(_ kind: String, _ priority: Int, _ fields: [String: String] = [:]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: kind, enabled: true, priority: priority, comment: "",
                          scope1: "All", scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// Clearance 4 mil, Short-Circuit, Board Outline Clearance 8 mil: positions 0 to 2.
private let rules = [rule("Clearance", 1, ["GAP": "4mil"]), rule("ShortCircuit", 2), rule("BoardOutlineClearance", 3, ["GAP": "8mil"])]

/// A two-layer board with net A, a Top pour of net A over (100, 100)-(900, 900) mil, an unplated 40 mil hole with a 20 mil land
/// at (300, 300) (J2-MH1's shape) and a board cutout (600, 600)-(700, 700). `pieces`: the pour's stored copper (outer, holes).
private func board(pieces: [([ContourPoint], [[ContourPoint]])]) -> (Board, PolygonID) {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let a = b.nets.append(Net(name: "A"))
    let outline = b.shapeOutlines.append([ShapeVertex(x: 100 * mil, y: 100 * mil), ShapeVertex(x: 900 * mil, y: 100 * mil),
                                          ShapeVertex(x: 900 * mil, y: 900 * mil), ShapeVertex(x: 100 * mil, y: 900 * mil)])
    let pour = b.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    let land = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
    b.pads.append(Pad(header: .init(layer: multi), designator: "MH1", x: 300 * mil, y: 300 * mil, top: land, middle: land, bottom: land,
                      holeSize: 40 * mil, rotation: 0, plated: false, stackMode: 0))
    let cut = [ContourPoint(x: 600 * mil, y: 600 * mil), ContourPoint(x: 700 * mil, y: 600 * mil), ContourPoint(x: 700 * mil, y: 700 * mil), ContourPoint(x: 600 * mil, y: 700 * mil)]
    let slot = b.regions.append(Region(header: .init(layer: multi), kind: 0, contours: b.contours.append(outline: cut)))
    b.boardCutoutRegions.insert(slot.slot)
    for (outer, holes) in pieces {
        b.regions.append(Region(header: .init(layer: top, net: a, polygon: pour), kind: 0, contours: b.contours.append(outline: outer, holes: holes)))
    }
    return (b, pour)
}

private func square(_ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64) -> [ContourPoint] {
    [ContourPoint(x: x0 * mil, y: y0 * mil), ContourPoint(x: x1 * mil, y: y0 * mil), ContourPoint(x: x1 * mil, y: y1 * mil), ContourPoint(x: x0 * mil, y: y1 * mil)]
}

private func run(_ b: Board) -> PcbRuleCheck.Report {
    PcbRuleCheck.run(b, scene: PCBScene(b), rules: rules, boardOutline: square)
}

@Suite struct PcbCutClearanceTests {
    /// Pour copper stored over the whole pour outline (the hole and the cutout under it, as Swiftium's repour before B1806/B1807
    /// left): Clearance pairs Pad(0)-piece (the hole, gap 0) and cutout-piece on Top only, both also Short-Circuits (net A
    /// against no net), and the piece lies in the cutout (Board Outline Clearance, measured 0). Nothing on Bottom (no copper).
    @Test func holeAndCutoutUnderPourCopperAreReported() throws {
        let (b, _) = board(pieces: [(square(100, 100, 900, 900), [])])
        let r = run(b).results
        let piece = PrimitiveRef(.regions, 1), hole = PrimitiveRef(.pads, 0), cutout = PrimitiveRef(.regions, 0)
        let clearance = Set(r[0].violations.map { Set([$0.key.a, $0.key.b]) })
        #expect(clearance == [Set([hole, piece]), Set([cutout, piece])], "\(r[0].violations.map(\.key))")
        #expect(r[0].violations.allSatisfy { $0.layer == top && $0.measured == 0 })
        #expect(Set(r[1].violations.map { Set([$0.key.a, $0.key.b]) }) == clearance, "\(r[1].violations.map(\.key))")
        #expect(r[2].violationCount == 1 && r[2].violations.first?.key.a == piece && r[2].violations.first?.measured == 0)
    }

    /// A saved waiver of the cutout-piece pair takes its cut Short-Circuit out of the open list (as for any pair), the hole's stays.
    @Test func aWaivedCutShortIsNotReported() throws {
        var (b, _) = board(pieces: [(square(100, 100, 900, 900), [])])
        b.waivedViolations = [PCBWaivedViolation(rule: 2, objects: [.init(kind: "Region", index: 0), .init(kind: "Region", index: 1)])]
        let r = run(b).results[1]
        #expect(r.violationCount == 1 && r.waivedCount == 1 && r.violations.first?.key.a == PrimitiveRef(.pads, 0), "\(r.violations.map(\.key)) \(r.waivedCount)")
        // The advance (a far net-A track added) keeps the same open and waived lists as a fresh run.
        let net = try #require(b.nets.ids.first(where: { _ in true }))
        let next = try BoardDelta(added: [.init(.track(track(800, 800, 850, 800, net: net)))]).applied(to: b).board
        func fresh(_ b: Board) -> PcbDrc { PcbDrc(b, scene: PCBScene(b), rules: rules, index: SpatialIndex(b), boardOutline: square) }
        let advanced = try #require(fresh(b).advanced(to: next, index: SpatialIndex(next), boardOutline: square)), reference = fresh(next)
        expectSameViolations(advanced.violations, reference.violations, "advanced")
        #expect(advanced.reportedWaived.count == reference.reportedWaived.count && advanced.reportedViolations.count == reference.reportedViolations.count)
    }

    /// The hole 2 mil inside the Clearance gap of the copper around it (a 24 mil wide void: copper 2 mil from the 40 mil hole,
    /// clear of its 20 mil land by 12 mil): one Clearance violation measured 2 mil, no short (J9-0 at 0.052 mm).
    @Test func holeEdgeIsMeasured() throws {
        let ring = (0..<64).map { k -> ContourPoint in
            let a = Double(k) * .pi / 32
            return ContourPoint(x: 300 * mil + Int64(22.0 * Double(mil) * cos(a)), y: 300 * mil + Int64(22.0 * Double(mil) * sin(a)))
        }
        // The piece: the pour outline with the round void and a square void well clear of the cutout.
        let (b, _) = board(pieces: [(square(100, 100, 900, 900), [ring.reversed(), square(580, 580, 720, 720).reversed()])])
        let r = run(b).results
        #expect(r[0].violationCount == 1, "\(r[0].violations.map(\.key))")
        #expect(abs((r[0].violations.first?.measured ?? 0) - 2 * Double(mil)) < Double(mil) / 10)
        #expect(r[1].violationCount == 0 && r[2].violationCount == 0)
    }

    /// The pour clears the unplated hole by the Clearance gap (not only its smaller land) and the cutout by the board-edge pull-back:
    /// the rebuilt copper, stored back, gives no Clearance, Short-Circuit or Board Outline Clearance violation.
    @Test func pourClearsTheHoleAndTheCutout() throws {
        let (b, pour) = board(pieces: [])
        let engine = PcbPour(b, copper: PcbCopper(b, scene: PCBScene(b, triangulates: false)), oracle: PcbRuleOracle(b, rules: rules), boardOutline: square)
        guard case let .pieces(pieces) = engine.rebuild(pour) else { Issue.record("not rebuilt"); return }
        #expect(pieces.count == 1 && pieces[0].holes.count == 2, "the hole's void (holding the land's) and the cutout's: \(pieces.map(\.holes.count))")
        let rings = [pieces[0].outer] + pieces[0].holes
        // 2 mil beyond the hole's edge (inside the 4 mil gap): no copper; 2 mil inside the 8.67 mil cutout pull-back: none.
        #expect(!PcbPour.contains(rings, P64(300 * mil + 22 * mil, 300 * mil)))
        #expect(!PcbPour.contains(rings, P64(705 * mil, 650 * mil)))
        #expect(PcbPour.contains(rings, P64(300 * mil + 30 * mil, 300 * mil)))
        func points(_ ring: [P64]) -> [ContourPoint] { ring.map { ContourPoint(x: $0.x, y: $0.y) } }
        let (stored, _) = board(pieces: pieces.map { (points($0.outer), $0.holes.map(points)) })
        let r = run(stored).results
        #expect(r.map(\.violationCount) == [0, 0, 0], "\(r.map { $0.violations.map(\.key) })")
    }

    /// A live advance meets the board cutout's cut land: moving a track to 1 mil of the cutout, and away again, equals a fresh run
    /// (the cutout is a Multi-Layer region the copper index never lists).
    @Test func advancedEqualsAFreshRunNearACutout() throws {
        var (b, _) = board(pieces: [])
        let net = try #require(b.nets.ids.first(where: { _ in true }))
        b.tracks.append(track(800, 800, 850, 800, net: net))
        func fresh(_ b: Board) -> PcbDrc { PcbDrc(b, scene: PCBScene(b), rules: rules, index: SpatialIndex(b), boardOutline: square) }
        var state = fresh(b), current = b
        for (label, y, x0) in [("into the cutout clearance", 706, 620), ("away again", 800, 800)] as [(String, Int64, Int64)] {
            let next = try BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(track(x0, y, x0 + 50, y, net: net))]).applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next), boardOutline: square), "\(label)"), reference = fresh(next)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            if y == 706 { #expect(reference.violations.keys.contains { $0.rule == 0 }, "the fixture must violate the cutout clearance") }
            state = advanced; current = next
        }
    }
}
