import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumDerived

extension PCBMaskTests {
    @Test func curvedRegionMasksRequireCompleteTangentTwins() throws {
        for quadrant in 0..<4 {
            for reversed in [false, true] {
                for damage in ["none", "clockwise", "arcFirst", "endpoint", "straight", "tangent", "missing", "radius", "angle", "endFlag", "header", "closingFlag", "closingArc", "unclosed", "nearbyRadius", "largeRadius", "finerSpacing", "largeRadiusFinerSpacing", "unevenSpacing", "multipleArcs"] {
                    var board = Board()
                    let radius = ["largeRadius", "largeRadiusFinerSpacing"].contains(damage) ? 100_000_000.0 : (damage == "nearbyRadius" ? 403_544.0 : 403_543.0)
                    let steps = ["finerSpacing", "largeRadiusFinerSpacing"].contains(damage) ? 16 : 8
                    let rotation = Double(quadrant) * .pi/2
                    func point(_ x: Double, _ y: Double) -> ContourPoint {
                        let (x, y) = damage == "clockwise" ? (y, x) : (x, y)
                        return .init(x: FractionalCoord(Int64((x*cos(rotation)-y*sin(rotation)).rounded())),
                              y: FractionalCoord(Int64((x*sin(rotation)+y*cos(rotation)).rounded())))
                    }
                    var corners = [point(radius,-radius), point(radius,0), point(0,radius), point(-radius,radius), point(-radius,-radius)]
                    if damage == "multipleArcs" { corners[4] = point(-radius,0); corners.append(point(0,-radius)) }
                    var vertices = corners.map { ShapeVertex(x: $0.x.whole, y: $0.y.whole) }
                    vertices[1].isArc = true; vertices[1].radius = Int64(radius)
                    vertices[1].startAngle = Double(quadrant*90); vertices[1].endAngle = Double(quadrant*90+90)
                    var ring = Array(corners.prefix(2))
                    var tangents = (0...steps).map { Double($0) * .pi/Double(2*steps) }
                    if damage == "unevenSpacing" {
                        for i in 1..<steps where !i.isMultiple(of: 2) { tangents[i] += .pi/180 }
                    }
                    for i in 0..<steps {
                        let angle = (tangents[i]+tangents[i+1])/2, r = radius/cos((tangents[i+1]-tangents[i])/2)
                        ring.append(point(r*cos(angle), r*sin(angle)))
                    }
                    ring += corners.dropFirst(2)
                    if damage == "multipleArcs" {
                        vertices[4].isArc = true; vertices[4].radius = Int64(radius)
                        vertices[4].startAngle = Double(quadrant*90+180); vertices[4].endAngle = Double(quadrant*90+270)
                        for i in 0..<8 {
                            let angle = .pi + (Double(i)+0.5) * .pi/16, r = radius/cos(.pi/32)
                            ring.insert(point(r*cos(angle), r*sin(angle)), at: ring.count-1)
                        }
                    }
                    // Saved Regions6 can repeat an arc endpoint, and either cyclic order is accepted.
                    ring.insert(corners[2], at: steps+2)
                    if damage == "endpoint" { vertices[0].x += 3 }
                    if damage == "straight" { ring[0].x = FractionalCoord(ring[0].x.whole+100) }
                    if damage == "tangent" { ring[5].x = FractionalCoord(ring[5].x.whole+100) }
                    if damage == "missing" { ring.remove(at: 5) }
                    if damage == "radius" { vertices[1].radius += 10 }
                    if damage == "angle" { vertices[1].endAngle += 90 }
                    if damage == "endFlag" { vertices[1].isArc = false; vertices[2].isArc = true; vertices[2].radius = Int64(radius) }
                    if reversed { ring.reverse(); ring.append(ring.removeFirst()) }
                    let header = PrimitiveHeader(layer: PcbLayer(0x01000001))
                    let contours = board.contours.append(outline: ring)
                    _ = board.regions.append(.init(header: header, kind: 0, contours: contours))
                    var twin = header
                    if damage == "header" { twin.layer = PcbLayer(0x0100FFFF) }
                    if ["arcFirst", "closingArc"].contains(damage) { vertices.append(vertices.removeFirst()) }
                    var closed = vertices + [vertices[0]]
                    if damage == "closingFlag" { closed[closed.count-1].isArc = true }
                    if damage == "closingArc" { closed[closed.count-1].centerX += 1 }
                    if damage == "unclosed" { closed.removeLast() }
                    let outline = board.shapeOutlines.append(closed)
                    _ = board.shapeBasedRegions.append(.init(header: twin, kind: 0, outline: outline, holes: 0..<0))
                    board.primitiveMasks = ["Region": [0: .init(solder: .manual(0))]]
                    let matched = ["none", "clockwise", "arcFirst"].contains(damage)
                    #expect(PCBSceneBuilder.maskRegionPairMatches(board, slot: 0) == matched, "\(quadrant) \(reversed) \(damage)")
                    let scene = PCBScene(board)
                    #expect(!scene.issues.contains { $0.message.contains("opening") })
                    // Matched or not, the opening is the Regions6 contour (an unmatched twin is not the mask's source).
                    let mask = scene.objects.filter { $0.layer.rawValue == 0x0103000A }
                    #expect(mask.count == 1)
                    if case let .polygon(contours, _) = mask.first?.geometry {
                        #expect(contours == [ring.map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }])
                    }
                }
            }
        }
    }

    @Test func nativeFLIMECurvedMaskPairsStayAccepted() async throws {
        // Optional private corpus file R1 (FLIME): cancels with a reason when absent.
        let url = try Corpus.file(.r1)
        let document = try await PcbDocument(contentsOf: url)
        for slot in [368, 369, 370, 371, 911, 912, 913, 914, 915, 916, 917] {
            #expect(PCBSceneBuilder.maskRegionPairMatches(document.board, slot: slot), "FLIME Region \(slot)")
        }
    }
}

extension GerberTests {
    /// R1: an outline the 3D board shape rejects is written as saved, with the 3D viewer's `Board outline rejected` issue.
    @Test func crossingAndDisconnectedBoardOutlinesExportAsSaved() throws {
        let outline: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 1000, y: 1000), .init(x: 1000, y: 0), .init(x: 0, y: 800)]
        let crossing = try PCBFabrication(board: Board(), outline: outline, origin: .init(x: 0, y: 0), name: "Crossing")
        #expect(crossing.warnings.contains { $0.hasPrefix("Board outline rejected:") })
        let profile = String(decoding: try #require(crossing.files.first { $0.name == "Crossing-Profile.gbr" }).data, as: UTF8.self)
        #expect(profile.contains("X2540Y2540D01*"))
        let split: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100), .init(x: 0, y: 0),
            .init(x: 200, y: 0), .init(x: 300, y: 0), .init(x: 300, y: 100), .init(x: 200, y: 100), .init(x: 200, y: 0), .init(x: 0, y: 0)]
        let parts = try PCBFabrication(board: Board(), outline: split, origin: .init(x: 0, y: 0), name: "Split")
        #expect(parts.warnings.contains { $0.hasPrefix("Board outline rejected:") && $0.contains("Saved Board6 outline splits, empties") })
    }
}

extension PCBMaskTests {
    /// Pcb-properties P4: a quarter circle added by a region outline edit gets FLIME's Regions6 tangent chain, so the
    /// pair check accepts the edited twins, either way round.
    @Test func regionOutlineEditGeneratesFlimeTangentChain() throws {
        for clockwise in [false, true] {
            var board = Board()
            let r: Int64 = 403_543, header = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
            let square = [ShapeVertex(x: r, y: -r), ShapeVertex(x: r, y: r), ShapeVertex(x: -r, y: r), ShapeVertex(x: -r, y: -r)]
            _ = board.regions.append(.init(header: header, kind: 0, contours: board.contours.append(outline: square.map { ContourPoint(x: $0.x, y: $0.y) })))
            _ = board.shapeBasedRegions.append(.init(header: header, kind: 0, outline: board.shapeOutlines.append(square + [square[0]]), holes: 0..<0))
            var outline = [ShapeVertex(x: r, y: -r), Board.regionArc(x: r, y: 0, centerX: 0, centerY: 0, clockwise: false, to: (0, r)),
                           ShapeVertex(x: 0, y: r), ShapeVertex(x: -r, y: r), ShapeVertex(x: -r, y: -r)]
            if clockwise {
                outline = [ShapeVertex(x: -r, y: -r), ShapeVertex(x: -r, y: r), Board.regionArc(x: 0, y: r, centerX: 0, centerY: 0, clockwise: true, to: (r, 0)),
                           ShapeVertex(x: r, y: 0), ShapeVertex(x: r, y: -r)]
            }
            try board.setRegionOutline(0, to: outline)
            let id = try #require(RegionID(board.document, 0))
            #expect(board.contours[board.regions[id]!.contours.lowerBound].count == 13)
            #expect(PCBSceneBuilder.maskRegionPairMatches(board, slot: 0), "clockwise \(clockwise)")
        }
    }
}
