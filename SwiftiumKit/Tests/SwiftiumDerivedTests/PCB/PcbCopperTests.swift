import AltiumFormats
import Foundation
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000

/// A two-layer board with every land kind (nets A and B): tracks (one a keep-out saved on A), an arc, two rotated SMD pads of
/// U1, a Multi-Layer TH pad, a via, a rotated bottom fill, a plain region, a pour piece and a stroke text. Shared with
/// `PcbRuleOracleTests`.
func copperFixtureBoard() -> Board {
    let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
    let u1 = board.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOT"))
    func track(_ y: Int64, _ net: NetID?, width: Int64 = 10, flags: UInt16 = 0x000C, layer: PcbLayer = top) {
        board.tracks.append(Track(header: .init(layer: layer, flags: flags, net: net), startX: 0, startY: y * mil, endX: 100 * mil, endY: y * mil, width: width * mil))
    }
    track(0, a); track(20, b, width: 9); track(40, nil, width: 13); track(-30, a, flags: 0x020C); track(10, b, width: 9, layer: bottom)
    board.arcs.append(Arc(header: .init(layer: top, net: b), centerX: 150 * mil, centerY: 0, radius: 20 * mil, startAngle: 0, endAngle: 180, width: 8 * mil))
    let rect = PadShape(shape: 2, sizeX: 10 * mil, sizeY: 6 * mil), round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
    for (x, net) in [(50 as Int64, a), (62, b)] {
        board.pads.append(Pad(header: .init(layer: top, net: net, component: u1), designator: "\(x)", x: x * mil, y: 60 * mil,
                              top: rect, middle: rect, bottom: rect, holeSize: 0, rotation: 30, plated: false, stackMode: 0))
    }
    board.pads.append(Pad(header: .init(layer: multi, net: b), designator: "1", x: 100 * mil, y: 80 * mil, top: round, middle: round, bottom: round,
                          holeSize: 10 * mil, rotation: 0, plated: true, stackMode: 0))
    board.vias.append(Via(header: .init(layer: multi, net: a), x: 120 * mil, y: 40 * mil, diameter: 10 * mil, holeSize: 4 * mil, startLayer: top, endLayer: bottom))
    board.fills.append(Fill(header: .init(layer: bottom, net: b), x1: 0, y1: 0, x2: 20 * mil, y2: 20 * mil, rotation: 15))
    let triangle = board.contours.append(outline: [.init(x: 200 * mil, y: 0), .init(x: 260 * mil, y: 0), .init(x: 200 * mil, y: 60 * mil)])
    board.regions.append(Region(header: .init(layer: top, net: a), kind: 0, contours: triangle))
    let pour = board.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
    let piece = board.contours.append(outline: [.init(x: 200 * mil, y: 100 * mil), .init(x: 260 * mil, y: 100 * mil), .init(x: 260 * mil, y: 160 * mil)])
    board.regions.append(Region(header: .init(layer: top, net: a, polygon: pour), kind: 0, contours: piece))
    board.texts.append(PcbText(header: .init(layer: top), x: 300 * mil, y: 0, height: 100 * mil, strokeWidth: 10 * mil, rotation: 0, mirrored: false,
                               kind: 0, font: "", text: "I", strokeFont: 1))
    return board
}

@Suite struct PcbCopperTests {
    /// Every land against the scene that draws it: on its object's signal layer with its net (none for a keep-out), the kernel
    /// shapes covering the outline the gap test reads (within the one-tick rounding), and the row geometry of tracks, arcs,
    /// fills, vias and pads equal to the scene's wherever the row gives one. Returns (row geometries equal, rows giving none).
    @discardableResult
    private func checkLands(_ board: Board, _ scene: PCBScene, _ name: String) -> (equal: Int, none: Int) {
        let copper = PcbCopper(board, scene: scene)
        var nets: [String: NetID?] = [:], equal = 0, none = 0
        let rowKinds: Set<PrimitiveKind> = [.tracks, .arcs, .fills, .vias, .pads]
        // A Keep-Out Layer object has a keep-out land on every signal layer (B1442).
        var keepOutLayer = Set<PrimitiveRef>()
        for object in scene.objects {
            if let ref = object.identity.pcb, object.layer.pcb == PcbLayer(0x0103_000D) { keepOutLayer.insert(ref) }
            guard let ref = object.identity.pcb, let layer = object.layer.pcb, PcbRuleCheck.signal(layer) else { continue }
            nets["\(ref)@\(layer.rawValue)"] = object.net
            guard rowKinds.contains(ref.kind) else { continue }
            if let g = PcbCopper.rowGeometry(ref, on: layer, of: board) {
                #expect(g == object.geometry, "\(name) \(ref): row \(g) scene \(object.geometry)")
                equal += 1
            } else { none += 1 }
        }
        for land in copper.lands {
            #expect(PcbRuleCheck.signal(land.layer) && !land.shapes.isEmpty, "\(name) \(land.ref)")
            if let net = nets["\(land.ref)@\(land.layer.rawValue)"] { #expect(land.net == (land.bars == nil ? net : nil), "\(name) \(land.ref) net") }
            else if keepOutLayer.contains(land.ref) { #expect(land.net == nil && land.bars != nil, "\(name) \(land.ref) Keep-Out Layer") }
            else { Issue.record("\(name) \(land.ref) on \(land.layer) is not a scene object") }
            let lo = land.shapes.map(\.bounds.min).reduce(P64(.max, .max)) { pointwiseMin($0, $1) }
            let hi = land.shapes.map(\.bounds.max).reduce(P64(.min, .min)) { pointwiseMax($0, $1) }
            let o = land.outline.bounds
            #expect(Double(lo.x) <= o.minX + 1 && Double(lo.y) <= o.minY + 1 && Double(hi.x) >= o.maxX - 1 && Double(hi.y) >= o.maxY - 1,
                    "\(name) \(land.ref) \(land.kind): shapes \(lo)-\(hi) outline \(o)")
        }
        return (equal, none)
    }

    @Test func generatedBoardLands() throws {
        let board = copperFixtureBoard(), scene = PCBScene(board), copper = PcbCopper(board, scene: scene)
        let (equal, none) = checkLands(board, scene, "fixture")
        #expect(none == 0 && equal == 13)  // 5 tracks, an arc, 2 SMD pads, the TH pad and via lands on both layers, a fill
        #expect(Set(copper.lands.map(\.kind)) == Set(PcbCopper.Kind.allCases))
        let keepout = try #require(copper.lands.first { $0.ref == PrimitiveRef(.tracks, 3) })
        #expect(keepout.bars == 0x1F && keepout.net == nil && keepout.kind.bit == 0x02)
        // Multi-Layer reach (`SpatialIndex.copperMask`): the via and TH pad on Top and Bottom.
        #expect(copper.lands.filter { $0.ref.kind == .vias }.map(\.layer.rawValue).sorted() == [0x0100_0001, 0x0100_FFFF])
        #expect(copper.lands.filter { $0.ref == PrimitiveRef(.pads, 2) }.map(\.kind) == [.thPad, .thPad])
        // Shapes: a track is a swept segment, the arc an arc core, a rotated pad a convex ring with a rounding error, the text one
        // round-pen segment per stroke.
        #expect(copper.lands[0].shapes == [Shape(.segment(P64(0, 0), P64(100 * mil, 0)), radius: 5 * mil)])
        let arc = try #require(copper.lands.first { $0.kind == .arc })
        #expect(arc.shapes == [Shape(.arc(center: P64(150 * mil, 0), radius: 20 * mil, startDegrees: 0, endDegrees: 180), radius: 4 * mil)])
        let pad = try #require(copper.lands.first { $0.kind == .smdPad })
        guard case .convex(let ring) = pad.shapes.first?.core else { Issue.record("\(pad.shapes)"); return }
        #expect(ring.count == 4 && pad.shapes[0].error == 1)
        let text = try #require(copper.lands.first { $0.kind == .text })
        #expect(text.shapes.count >= 1 && text.shapes.allSatisfy { if case .segment = $0.core { true } else { false } })
        #expect(copper.lands.first { $0.kind == .poly }?.polygon == 0)
        #expect(copper.reasons == ["1 keep-out objects on signal layers save no restrictions and are checked against all copper"])
    }

    /// Corpus boards (the four sizes `PcbRuleCheckTests.corpusBoards` reads): every land covers its scene object and every row
    /// geometry the scene draws is the scene's.
    @Test func corpusLands() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        guard !files.isEmpty else { try Test.cancel("no binary PcbDoc under \(Corpus.root.path)") }
        for url in [files.count - 1, files.count / 2, files.count / 4, 0].filter(files.indices.contains).map({ files[$0] }) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let (equal, none) = checkLands(board, PCBScene(board), url.lastPathComponent)
            print("copper \(url.lastPathComponent): \(equal) row lands equal to the scene's, \(none) from the scene")
        }
    }
}
