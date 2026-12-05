import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000

private func pourRule(_ kind: String, _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: 1, kind: kind, category: .init(kind: kind), name: kind, enabled: true, priority: 1, comment: "",
                          scope1: "All", scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// `PcbPour` (DF-1410 R2a): the solid pour engine against generated boards and the corpus.
@Suite struct PcbPourTests {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)

    static func engine(_ board: Board, outline: [ShapeVertex] = []) -> PcbPour {
        PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)),
                oracle: PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: outline)
    }

    /// A two-layer board with net A and a 200 mil square solid pour on the top layer (net A unless `change` says otherwise).
    static func board(_ change: (inout Polygon) -> Void = { _ in }) -> (board: Board, pour: PolygonID, net: NetID) {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
        let a = board.nets.append(Net(name: "A"))
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), ShapeVertex(x: 200 * mil, y: 0), ShapeVertex(x: 200 * mil, y: 200 * mil),
                                                  ShapeVertex(x: 0, y: 200 * mil)])
        var polygon = Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline)
        change(&polygon)
        let pour = board.polygons.append(polygon)
        return (board, pour, a)
    }

    @Test func anUnpouredPourWithNothingAroundFillsItsOutline() throws {
        let (board, pour, _) = Self.board()
        guard case let .pieces(pieces) = Self.engine(board).rebuild(pour) else { Issue.record("not rebuilt"); return }
        #expect(pieces.count == 1 && pieces[0].holes.isEmpty)
        #expect(abs(PolygonBoolean.area(pieces[0].outer)) == Double(200 * mil * 200 * mil))
    }

    /// The pour of `board(change)` with `pieces` stored 5 mil triangles.
    static func rebuilt(pieces: Int = 0, _ change: (inout Polygon) -> Void) -> PcbPour.Result {
        let made = Self.board(change)
        var board = made.board
        for i in 0..<pieces {
            let x = Int64(i % 10) * 15 * mil + 5 * mil, y = Int64(i / 10) * 15 * mil + 5 * mil
            let piece = board.contours.append(outline: [.init(x: x, y: y), .init(x: x + 5 * mil, y: y), .init(x: x + 5 * mil, y: y + 5 * mil)])
            board.regions.append(Region(header: .init(layer: top, net: board.polygons[made.pour]?.net, polygon: made.pour), kind: 0, contours: piece))
        }
        return engine(board).rebuild(made.pour)
    }

    @Test func splitPlanesHatchedAndShelvedPoursAreRefused() {
        #expect(Self.rebuilt { $0.isSplitPlane = true } == .refused(.splitPlane))
        #expect(Self.rebuilt { $0.hatchStyle = "45Degree" } == .refused(.hatched("45Degree")))
        #expect(Self.rebuilt { $0.shelved = true } == .refused(.shelved))
        // a no-net pour stored as many small pieces (Urukul `balancing_top`) is an ordinary solid pour: Altium repours it solid.
        #expect(Self.pieces(Self.rebuilt(pieces: 101) { $0.net = nil })?.count == 1)
    }

    /// an advanced-mode PolygonConnect rule (`SMDPAD.`/`THPAD.`/`VIA.` keys, no plain `CONNECTSTYLE`) gives each land kind
    /// its own style: the SMD pad is relieved (four voids around it), the via is connected directly (no void).
    @Test func anAdvancedConnectRuleStylesEachLandKind() throws {
        let made = Self.board(), round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
        var board = made.board
        board.pads.append(Pad(header: .init(layer: Self.top, net: made.net), designator: "1", x: 60 * mil, y: 100 * mil, top: round, middle: round, bottom: round,
                              holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        var via = Via.altiumDefault(x: 140 * mil, y: 100 * mil); via.header.net = made.net
        board.vias.append(via)
        var fields: [String: String] = [:]
        for (prefix, style) in [("SMDPAD.", "Relief"), ("THPAD.", "Direct"), ("VIA.", "Direct")] {
            fields[prefix + "CONNECTSTYLE"] = style
            (fields[prefix + "RELIEFCONDUCTORWIDTH"], fields[prefix + "AIRGAPWIDTH"], fields[prefix + "RELIEFENTRIES"]) = ("10mil", "10mil", "4")
        }
        board.rules = PcbRules(rules: [pourRule("PolygonConnect", fields)], issues: [])
        let pieces = try #require(Self.pieces(Self.engine(board).rebuild(made.pour)))
        #expect(pieces.count == 1)
        let holes = pieces.first?.holes ?? []
        #expect(holes.count == 4)
        for hole in holes { #expect(hole.allSatisfy { hypot(Double($0.x - 60 * mil), Double($0.y - 100 * mil)) <= Double(20 * mil) + 2_000 }) }
    }

    /// with POUROVERSTYLE 0 or 2 the pour keeps the Clearance rule's gap to its own net's tracks; with 1 it pours over them.
    @Test(arguments: [0, 1, 2]) func pourOverStyleZeroAndTwoClearSameNetTracks(style: Int) throws {
        let made = Self.board { $0.pour.pourOverStyle = style }
        var board = made.board
        board.tracks.append(Track(header: .init(layer: Self.top, net: made.net), startX: 100 * mil, startY: -10 * mil, endX: 100 * mil, endY: 210 * mil, width: 10 * mil))
        board.rules = PcbRules(rules: [pourRule("Clearance", ["GAP": "10mil", "GENERICCLEARANCE": "10mil"])], issues: [])
        let pieces = try #require(Self.pieces(Self.engine(board).rebuild(made.pour)))
        let copper = pieces.flatMap { [$0.outer] + $0.holes }
        let band = try #require(PolygonBoolean.offset(openPaths: [[P64(100 * mil, -10 * mil), P64(100 * mil, 210 * mil)]], by: 14.9 * Double(mil), end: .round, arcTolerance: 1_000))
        let covered = try #require(PolygonBoolean.tree(.intersection, copper, band)).area
        if style != 1 {
            #expect(pieces.count == 2 && covered == 0, "pieces \(pieces.count), \(covered / 1e8) mil2 within 9.9 mil of the track")
        } else {
            #expect(pieces.count == 1 && covered > 0)
        }
    }

    /// the pour stays `edgeFloor` (8.67 mil) back from the board edge without a BoardOutlineClearance rule or with a smaller
    /// one, and the rule's gap when it is larger.
    @Test(arguments: [nil, "0mil", "20mil"]) func theBoardEdgePullBackHasAFloor(rule: String?) throws {
        let made = Self.board(), pour = made.pour
        var board = made.board
        if let rule { board.rules = PcbRules(rules: [pourRule("BoardOutlineClearance", ["GAP": rule])], issues: []) }
        let edge = [ShapeVertex(x: 0, y: 0), ShapeVertex(x: 200 * mil, y: 0), ShapeVertex(x: 200 * mil, y: 200 * mil), ShapeVertex(x: 0, y: 200 * mil)]
        let pieces = try #require(Self.pieces(Self.engine(board, outline: edge).rebuild(pour)))
        let (lo, hi) = PcbPour.bounds(try #require(pieces.first?.outer))
        let gap = rule == "20mil" ? 20 * Double(mil) : PcbPour.edgeFloor
        // The inset runs at gap + the arc tolerance (0.1 mil); Clipper rounds to whole ticks.
        for d in [Double(lo.x), Double(lo.y), Double(200 * mil - hi.x), Double(200 * mil - hi.y)] { #expect(abs(d - gap - 1_000) <= 2, "\(d) for \(gap)") }
    }

    /// A same-net round pad under a Relief PolygonConnect rule: the pour gets one hole per gap between spokes (4 entries: four
    /// quadrants; 2 entries: two halves), and the island stays whole.
    @Test(arguments: [4, 2]) func aRelievedPadGetsOneVoidPerGapBetweenSpokes(entries: Int) throws {
        let (made, round) = (Self.board(), PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil))
        var board = made.board
        let (pour, a) = (made.pour, made.net)
        board.pads.append(Pad(header: .init(layer: Self.top, net: a), designator: "1", x: 100 * mil, y: 100 * mil, top: round, middle: round, bottom: round,
                              holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        board.rules = PcbRules(rules: [pourRule("PolygonConnect", ["CONNECTSTYLE": "Relief", "RELIEFCONDUCTORWIDTH": "10mil", "AIRGAPWIDTH": "10mil",
                                                                   "RELIEFENTRIES": "\(entries)", "POLYGONRELIEFANGLE": "90 Angle"])], issues: [])
        guard case let .pieces(pieces) = Self.engine(board).rebuild(pour) else { Issue.record("not rebuilt"); return }
        #expect(pieces.count == 1)
        #expect(pieces.first?.holes.count == entries)
        // Each void lies within the 20 mil air-gap circle around the pad centre, grown by the arc tolerance so its chords hold it.
        for hole in pieces.first?.holes ?? [] {
            #expect(hole.allSatisfy { hypot(Double($0.x - 100 * mil), Double($0.y - 100 * mil)) <= Double(20 * mil) + 2_000 })
        }
        // An unknown style is refused, not guessed.
        board.rules = PcbRules(rules: [pourRule("PolygonConnect", ["CONNECTSTYLE": "Spiral"])], issues: [])
        #expect(Self.engine(board).rebuild(pour) == .refused(.unmodelledRule("PolygonConnect")))
    }

    /// R3c verifier High 2: rebuilt copper keeps the full Clearance gap to other-net copper (a via, a rectangular pad, a track,
    /// an arc): the round joins and ends of the grown obstacles used to cut up to the arc tolerance (0.1 mil) into it, so the
    /// DRC listed every repoured piece 0.1 mil short. The plain and the tiled path.
    @Test(arguments: [1, 3], [false, true]) func rebuiltCopperKeepsTheFullClearanceGap(grid: Int, necks: Bool) throws {
        let made = Self.board { $0.pour.removeNecks = necks; $0.pour.neckWidthThreshold = 12 * mil }
        var board = made.board
        let b = board.nets.append(Net(name: "B")), rect = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 12 * mil)
        var via = Via.altiumDefault(x: 50 * mil, y: 50 * mil); via.header.net = b
        board.vias.append(via)
        board.pads.append(Pad(header: .init(layer: Self.top, net: b), designator: "1", x: 150 * mil, y: 50 * mil, top: rect, middle: rect, bottom: rect,
                              holeSize: 0, rotation: 30, plated: false, stackMode: 0))
        board.tracks.append(Track(header: .init(layer: Self.top, net: b), startX: 20 * mil, startY: 120 * mil, endX: 90 * mil, endY: 170 * mil, width: 10 * mil))
        board.arcs.append(Arc(header: .init(layer: Self.top, net: b), centerX: 150 * mil, centerY: 150 * mil, radius: 25 * mil, startAngle: 10, endAngle: 250, width: 8 * mil))
        let clearance = pourRule("Clearance", ["GAP": "10mil", "GENERICCLEARANCE": "10mil"])
        board.rules = PcbRules(rules: [clearance], issues: [])
        var engine = Self.engine(board)
        engine.grid = grid
        guard case let .pieces(pieces) = engine.rebuild(made.pour) else { Issue.record("not rebuilt"); return }
        let (after, _) = try #require(PcbPour.delta(made.pour, pieces: pieces, on: board)).applied(to: board)
        let result = PcbRuleCheck.run(after, scene: PCBScene(after), rules: [clearance], cap: .max).results[0]
        #expect(result.violationCount == 0, "\(result.violations.prefix(3).map { ($0.required, $0.measured) })")
        // The check sees the pieces: 0.2 mil more gap than the pour kept lists them.
        let wider = pourRule("Clearance", ["GAP": "10.2mil", "GENERICCLEARANCE": "10.2mil"])
        #expect(PcbRuleCheck.run(after, scene: PCBScene(after), rules: [wider], cap: .max).results[0].violationCount == (necks ? 6 : 4), "each object's nearest piece (neck removal adds 2 pieces to list)")
    }

    @Test func aCancelledTaskReturnsTheCancelledResult() async {
        let made = Self.board(), pour = made.pour
        var board = made.board
        board.tracks.append(Track(header: .init(layer: Self.top), startX: 0, startY: 100 * mil, endX: 200 * mil, endY: 100 * mil, width: 10 * mil))
        let engine = Self.engine(board)
        let result = await Task.detached { () -> PcbPour.Result in
            withUnsafeCurrentTask { $0?.cancel() }
            return engine.rebuild(pour)
        }.value
        #expect(result == .cancelled)
    }

    /// The Clipper bridge clamps a tolerance far below the offset to |delta| * 1e-6 (else its steps per turn overflow).
    @Test func aTinyArcToleranceOnAHugeOffsetIsClamped() throws {
        let square: [P64] = [P64(0, 0), P64(10, 0), P64(10, 10), P64(0, 10)]
        let grown = try #require(PolygonBoolean.offset([square], by: 1e12, arcTolerance: 1e-9))
        #expect(grown.count == 1 && grown[0].count < 10_000)
    }

    @Test func polygonPourFieldsAreReadAndNilWhenAbsent() async throws {
        let records = ["|LAYER=TOP|NAME=P|NET=0",
                       "|LAYER=TOP|NAME=Q|NET=0|REMOVENECKS=TRUE|NECKWIDTHTHRESHOLD=4.7244mil|NECKWIDTHFROMRULE=FALSE|REMOVEISLANDSBYAREA=TRUE"
                       + "|AREATHRESHOLD=250000000000.000000|REMOVEDEAD=FALSE|ARCRESOLUTION=0.5mil|POUROVER=TRUE|POUROVERSTYLE=0|OBEYPOLYGONCUTOUT=TRUE"
                       + "|GRIDSIZE=20mil|MINPRIMLENGTH=3mil|USEOCTAGONS=FALSE"]
        let board = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: records)).board
        let rows = board.polygons.ids.compactMap { board.polygons[$0] }
        #expect(rows.count == 2)
        #expect(rows.first?.pour == PolygonPour())
        var q = PolygonPour()
        q.removeNecks = true; q.neckWidthThreshold = 47_244; q.neckWidthFromRule = false; q.removeIslandsByArea = true; q.areaThreshold = 2.5e11
        q.removeDead = false; q.arcResolution = 5_000; q.pourOver = true; q.pourOverStyle = 0; q.obeyPolygonCutout = true
        q.gridSize = 200_000; q.minPrimLength = 30_000; q.useOctagons = false
        #expect(rows.last?.pour == q)
    }

    /// The one pour of the `simple` fixture matches Altium's stored copper (plan match table: 0.003 %, one island).
    @Test func theSimpleFixturePourMatchesItsStoredCopper() async throws {
        let url = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let document = try await PcbDocument(contentsOf: url), board = document.board
        let engine = Self.engine(board, outline: document.preview3DParameters().outline)
        let pour = try #require(Array(board.polygons.ids).first)
        #expect(board.polygons[pour]?.pour.arcResolution == 3_937 && board.polygons[pour]?.pour.removeNecks == true)
        guard case let .pieces(pieces) = engine.rebuild(pour) else { Issue.record("not rebuilt"); return }
        let match = try #require(engine.compare(pieces, with: pour))
        #expect(match.xorRatio < 1e-4, "xor \(match.xorRatio * 100) %")
        #expect(match.islands == match.storedIslands)
    }

    /// R3a: the tiled path (3 by 3 tiles, seams at 66.7 and 133.3 mil) gives the plain path's copper. Seams cross a 10 mil neck
    /// between two other-net track ends (removed at 12 mil, so the pour splits in two), a relieved same-net pad and a diagonal track.
    @Test func tiledCopperMatchesThePlainPath() throws {
        let made = Self.board { $0.pour.removeNecks = true; $0.pour.neckWidthThreshold = 12 * mil }
        var board = made.board
        let b = board.nets.append(Net(name: "B")), round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
        for (y0, y1) in [(Int64(0), 90 * mil), (110 * mil, 200 * mil)] {
            board.tracks.append(Track(header: .init(layer: Self.top, net: b), startX: 66 * mil, startY: y0, endX: 66 * mil, endY: y1, width: 10 * mil))
        }
        board.tracks.append(Track(header: .init(layer: Self.top, net: b), startX: 100 * mil, startY: 10 * mil, endX: 190 * mil, endY: 190 * mil, width: 8 * mil))
        board.pads.append(Pad(header: .init(layer: Self.top, net: made.net), designator: "1", x: 1_333_333, y: 100 * mil, top: round, middle: round, bottom: round,
                              holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        board.rules = PcbRules(rules: [pourRule("PolygonConnect", ["CONNECTSTYLE": "Relief", "RELIEFCONDUCTORWIDTH": "10mil", "AIRGAPWIDTH": "10mil",
                                                                   "RELIEFENTRIES": "4", "POLYGONRELIEFANGLE": "90 Angle"])], issues: [])
        var engine = Self.engine(board)
        engine.grid = 1
        let plain = try #require(Self.pieces(engine.rebuild(made.pour)))
        engine.grid = 3
        let tiled = try #require(Self.pieces(engine.rebuild(made.pour)))
        func rings(_ p: [PcbPour.Piece]) -> [[P64]] { p.flatMap { [$0.outer] + $0.holes } }
        let xor = try #require(PolygonBoolean.tree(.xor, rings(plain), rings(tiled))), area = try #require(PolygonBoolean.tree(.union, rings(plain))).area
        #expect(plain.count >= 2 && tiled.count == plain.count, "islands \(plain.count) / \(tiled.count)")
        let holes: (Int, Int) = (rings(tiled).count, rings(plain).count)
        #expect(holes.0 == holes.1)
        #expect(xor.area / area < 1e-6, "xor \(xor.area / area)")
    }

    /// G4: the islands of a flat union (holes placed in Swift) are the PolyTree's, as sets: islands, outers and holes.
    static func flatMatchesTree(_ rings: [[P64]]) throws -> Bool {
        func canonical(_ p: [PcbPour.Piece]) -> [[[P64]]] {
            func less(_ a: [P64], _ b: [P64]) -> Bool { a.lexicographicallyPrecedes(b) { ($0.x, $0.y) < ($1.x, $1.y) } }
            return p.map { [$0.outer] + $0.holes.sorted(by: less) }.sorted { less($0[0], $1[0]) }
        }
        let tree = try #require(PolygonBoolean.tree(.union, rings)), union = try #require(PolygonBoolean.tree(.union, rings, nested: false))
        // nil = a hole several outers could own: production then takes the PolyTree itself.
        guard let flat = PcbPour.islands(flat: union) else { return true }
        return canonical(flat) == canonical(PcbPour.islands(tree))
    }

    /// G4: an island inside another island's hole, itself with a hole (that hole's box lies in both outers' boxes): the flat
    /// placement declines (nil, production falls back to the PolyTree); without the nested island it places the holes.
    @Test func aFlatUnionPlacesNestedHolesAsThePolyTree() throws {
        func square(_ a: Int64, _ b: Int64, hole: Bool = false) -> [P64] {
            let r = [P64(a, a), P64(b, a), P64(b, b), P64(a, b)]
            return hole ? r.reversed() : r
        }
        let rings = [square(0, 100), square(20, 80, hole: true), square(30, 70), square(40, 60, hole: true), square(200, 300)].map { $0.map { $0 &* 1_000 } }
        let union = try #require(PolygonBoolean.tree(.union, rings, nested: false))
        #expect(PcbPour.islands(flat: union) == nil)
        let simple = [rings[0], rings[1], rings[4]]
        let simpleUnion = try #require(PolygonBoolean.tree(.union, simple, nested: false))
        let flat = try #require(PcbPour.islands(flat: simpleUnion))
        #expect(flat.count == 2 && flat.map(\.holes.count).sorted() == [0, 1])
        #expect(try Self.flatMatchesTree(simple))
    }

    /// Per corpus board, the XOR of every solid, poured, not refused pour against Altium's stored copper: median under 1 % on the
    /// four large boards and the mean no worse than the plan's match table (+0.25 point of arc noise). Takes minutes: runs only
    /// with SWIFTIUM_POUR_CORPUS=1 (Release recommended); SWIFTIUM_POUR_BOARD keeps the boards whose path contains it.
    @Test func corpusPoursMatchTheirStoredCopper() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SWIFTIUM_POUR_CORPUS"] == "1" else { try Test.cancel("set SWIFTIUM_POUR_CORPUS=1 to run the pour corpus") }
        guard FileManager.default.fileExists(atPath: Corpus.root.path) else { try Test.cancel("SWIFTIUM_CORPUS absent") }
        // Path, plan mean %, whether the median must be under 1 %.
        let boards: [(String, Double, Bool)] = [
            ("openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc", 0.65, true), ("oak-dm3370-rae/design/PCB/DM3370.PcbDoc", 2.37, true),
            ("ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc", 3.25, true), ("einsy-rambo/design/Einsy_Rambo.PcbDoc", 4.14, true),
            ("fixtures/design/thesourcerer8_altium2kicad/via2.PcbDoc", 6.79, false), ("cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc", 0.85, false),
            ("goomba-sb0041b/design/SB0041B.PCBDOC", 8.19, false),
        ]
        for (path, planMean, medianUnder1) in boards where env["SWIFTIUM_POUR_BOARD"].map({ path.contains($0) }) ?? true {
            let url = Corpus.root.appending(path: path)
            guard FileManager.default.fileExists(atPath: url.path) else { Issue.record("\(path) absent"); continue }
            let document = try await PcbDocument(contentsOf: url), board = document.board
            let engine = Self.engine(board, outline: document.preview3DParameters().outline)
            var xors: [Double] = [], refused = 0, islands = 0, storedIslands = 0, slowest = ("", 0.0)
            for id in board.polygons.ids {
                // As the spike: only pours with stored region pieces can be compared.
                let stored = engine.pieces[id.slot] ?? []
                guard !stored.isEmpty, stored.allSatisfy({ if case .polygon = engine.lands[$0].shapes.first?.core { true } else { false } }) else { continue }
                let start = ContinuousClock.now
                let result = engine.rebuild(id)
                let time = (ContinuousClock.now - start).components
                let ms = Double(time.seconds) * 1e3 + Double(time.attoseconds) / 1e15
                guard case let .pieces(pieces) = result else { refused += 1; continue }
                if ms > slowest.1 { slowest = (board.polygons[id]?.name ?? "", ms) }
                let match = try #require(engine.compare(pieces, with: id))
                #expect(try Self.flatMatchesTree(pieces.flatMap { [$0.outer] + $0.holes }), "\(path) '\(board.polygons[id]?.name ?? "")': flat union islands differ (G4)")
                xors.append(100 * match.xorRatio)
                islands += match.islands; storedIslands += match.storedIslands
            }
            let sorted = xors.sorted(), mean = xors.reduce(0, +) / Double(max(1, xors.count))
            let median = sorted.isEmpty ? 0 : sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            print(String(format: "POUR-CORPUS %@ pours=%d refused=%d mean%%=%.3f median%%=%.3f plan_mean%%=%.2f islands=%d/%d slowest='%@' ms=%.1f",
                         url.deletingPathExtension().lastPathComponent, xors.count, refused, mean, median, planMean, islands, storedIslands, slowest.0, slowest.1))
            #expect(!xors.isEmpty, "\(path): no comparable pour")
            #expect(mean <= planMean + 0.25, "\(path): mean \(mean) % over the plan's \(planMean) %")
            if medianUnder1 { #expect(median < 1, "\(path): median \(median) %") }
        }
    }

    // MARK: - R2b: delta B and its save

    static let simpleURL = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")

    static func pieces(_ result: PcbPour.Result) -> [PcbPour.Piece]? { if case let .pieces(p) = result { p } else { nil } }

    /// Live region slots whose header polygon is slot `pour`.
    static func pieceSlots(_ board: Board, _ pour: UInt32) -> [UInt32] {
        board.regions.ids.filter { board.regions[$0]?.header.polygon?.slot == pour }.map(\.slot)
    }

    /// area(rebuilt XOR the region pieces of polygon slot `pour` on `board`) / area(rebuilt).
    static func xor(_ pieces: [PcbPour.Piece], _ board: Board, _ pour: UInt32) throws -> Double {
        let stored = board.regions.ids.compactMap { board.regions[$0] }.filter { $0.header.polygon?.slot == pour }.flatMap { r in
            PolygonBoolean.tree(.union, r.contours.map { board.contours[$0].map { P64(Int64($0.x.doubleValue.rounded()), Int64($0.y.doubleValue.rounded())) } }, evenOdd: true)?.rings ?? []
        }
        let rebuilt = pieces.flatMap { [$0.outer] + $0.holes }
        let difference = try #require(PolygonBoolean.tree(.xor, rebuilt, stored)), area = try #require(PolygonBoolean.tree(.union, rebuilt)).area
        return difference.area / area
    }

    static func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(file.streams.map { ($0.path.lowercased(), file.bytes(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// `document` (opened from `data`, maybe edited) with pour `pour` rebuilt and delta B applied, saved through the production
    /// path into a temp directory (`checkWritable`, `savePreserving` with `verifySaved`, then `verifyPreservedStreams`) and
    /// reopened. Every stream but the region tables, their side streams, `Polygons6` unchanged (POURED as stored) and `edited`
    /// is byte for byte the opened one.
    static func repourSaved(_ document: PcbDocument, data: Data, _ pour: PolygonID, edited: Set<String> = []) async throws -> (pieces: [PcbPour.Piece], reopened: Board) {
        let result = Self.engine(document.board, outline: document.preview3DParameters().outline).rebuild(pour)
        let pieces = try #require(Self.pieces(result), "\(result)")
        var repoured = document
        repoured.board = try #require(PcbPour.delta(pour, pieces: pieces, on: document.board)).applied(to: document.board).board
        #expect(try repoured.checkWritable())
        let dir = FileManager.default.temporaryDirectory.appending(path: "pour-r2b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "repoured.PcbDoc")
        try await repoured.savePreserving(to: url)
        let saved = try Data(contentsOf: url)
        try repoured.verifyPreservedStreams(saved)
        let before = try Self.streams(data), after = try Self.streams(saved)
        #expect(Set(before.keys) == Set(after.keys))
        let changed = before.keys.filter { after[$0] != before[$0] }.sorted()
        let allowed = edited.union(["regions6", "shapebasedregions6", "primitiveguids", "uniqueidprimitiveinformation", "extendedprimitiveinformation"])
        #expect(changed.allSatisfy { allowed.contains(String($0.split(separator: "/")[0])) }, "changed streams \(changed)")
        #expect(before["polygons6/data"] != nil && after["polygons6/data"] == before["polygons6/data"])
        print("R2b changed streams: \(changed)")
        // The appended region pieces (the last records of both tables) are numbered 0..<n, as Altium numbers one pour's pieces.
        let regions = pieces.count(where: { $0.width == 0 })
        for table in ["regions6/data", "shapebasedregions6/data"] where regions > 0 {
            let text = String(decoding: try #require(after[table]).map { $0 == 0 ? 1 : $0 }, as: UTF8.self)
            let values = text.components(separatedBy: "SUBPOLYINDEX=").dropFirst().map { $0.prefix { $0 != "|" } }.suffix(regions)
            #expect(values.map(String.init) == (0..<regions).map(String.init), "\(table) \(values)")
        }
        return (pieces, try await PcbDocument(data: saved).board)
    }

    /// Delta B of `simple`'s rebuilt pour: the old pieces (regions and their twins) removed, one region and twin per rebuilt piece
    /// owned by the pour, each cloning the pour's old piece's record (`like`, kept by `applied`); the applied board's pieces are the
    /// rebuilt ones (XOR 0, same islands).
    @Test func theSimpleFixtureDeltaReplacesThePoursPieces() async throws {
        guard FileManager.default.fileExists(atPath: Self.simpleURL.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let document = try await PcbDocument(contentsOf: Self.simpleURL), board = document.board
        let pour = try #require(Array(board.polygons.ids).first)
        let pieces = try #require(Self.pieces(Self.engine(board, outline: document.preview3DParameters().outline).rebuild(pour)))
        let delta = try #require(PcbPour.delta(pour, pieces: pieces, on: board))
        let old = Self.pieceSlots(board, pour.slot)
        #expect(!old.isEmpty && delta.removed == Set(old.map { PrimitiveRef(.regions, $0) }) && delta.added.count == pieces.count)
        let (after, refs) = try delta.applied(to: board)
        #expect(Self.pieceSlots(after, pour.slot) == refs.map(\.slot))
        #expect(old.allSatisfy { !after.regions.isLive(Int($0)) && !after.shapeBasedRegions.isLive(Int($0)) })
        let template = board.regions.source(of: RegionID(board.document, old[0])!)
        for ref in refs {
            let row = try #require(after.regions[RegionID(after.document, ref.slot)!])
            #expect(row.kind == 0 && row.header.layer == board.polygons[pour]?.layer && row.header.net == board.polygons[pour]?.net)
            #expect(row.header.flags == board.regions[RegionID(board.document, old[0])!]?.header.flags)
            #expect(after.shapeBasedRegions[ShapeBasedRegionID(after.document, ref.slot)!]?.header.polygon == pour)
            #expect(after.regions.source(of: RegionID(after.document, ref.slot)!) == template)
        }
        let match = try #require(Self.engine(after).compare(pieces, with: pour))
        #expect(match.xorRatio < 1e-9 && match.islands == match.storedIslands, "\(match)")
        #expect(try Self.xor(pieces, after, pour.slot) < 1e-9)
    }

    /// `simple` repoured and saved: the reopened pour's pieces are the rebuilt ones (XOR under 0.01 %, same count), POURED and
    /// every other stream as stored.
    @Test func theSimpleFixtureRepourSavesAndReopens() async throws {
        guard FileManager.default.fileExists(atPath: Self.simpleURL.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let data = try Data(contentsOf: Self.simpleURL), document = try await PcbDocument(data: data)
        let pour = try #require(Array(document.board.polygons.ids).first)
        let (pieces, reopened) = try await Self.repourSaved(document, data: data, pour)
        let ratio = try Self.xor(pieces, reopened, pour.slot)
        print("R2b simple RESULT: pieces \(pieces.count), reopened \(Self.pieceSlots(reopened, pour.slot).count), xor \(ratio * 100) %")
        #expect(ratio < 1e-4 && Self.pieceSlots(reopened, pour.slot).count == pieces.count)
        #expect(reopened.shapeBasedRegions.ids.filter { reopened.shapeBasedRegions[$0]?.header.polygon?.slot == pour.slot }.count == pieces.count)
    }

    /// The plan's commit-tier example on a copy of Einsy_Rambo: one other-net via moved 10 mil inside `BOT GND large pour`, only
    /// that pour rebuilt, delta B applied, saved and reopened: the reopened pieces are the rebuilt ones (XOR under 0.01 %).
    @Test func einsyRepourAfterAViaMoveSavesAndReopens() async throws {
        let url = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PcbDoc")
        guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil, FileManager.default.fileExists(atPath: url.path) else {
            try Test.cancel("Einsy_Rambo.PcbDoc absent under SWIFTIUM_CORPUS")
        }
        let data = try Data(contentsOf: url)
        var document = try await PcbDocument(data: data)
        let board = document.board
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.name == "BOT GND large pour" })
        let polygon = try #require(board.polygons[pour])
        let ring = board.shapeOutlines[polygon.outline].map { P64($0.x, $0.y) }
        let via = try #require(board.vias.ids.first { id in
            let v = board.vias[id]!
            return v.header.net != nil && v.header.net != polygon.net && PcbPour.contains([ring], P64(v.x, v.y)) && PcbPour.contains([ring], P64(v.x + 10 * mil, v.y))
        })
        var row = try #require(board.vias[via]); row.x += 10 * mil
        try document.board.vias.update(via, to: row)
        let (pieces, reopened) = try await Self.repourSaved(document, data: data, pour, edited: ["vias6"])
        let ratio = try Self.xor(pieces, reopened, pour.slot)
        print("R2b Einsy RESULT: via \(via.slot) moved 10 mil, pieces \(pieces.count), reopened \(Self.pieceSlots(reopened, pour.slot).count), xor \(ratio * 100) %")
        #expect(ratio < 1e-4 && Self.pieceSlots(reopened, pour.slot).count == pieces.count)
    }

    // MARK: - R3b: hatched pours

    /// `PcbPrimitiveFixture` (clean, no mask entry, with its regions) whose polygon 0 is a hatched GND pour (`style`, 8 mil tracks,
    /// 20 mil grid, `extra` keys): the rectangle (40, 340)-(260, 480) mil around Pad(0) (GND, relieved by a 10 mil Relief rule),
    /// Pad(1) (no net) and a no-net 10 mil track crossing it at x = `trackX` ticks (Track(6)). It owns Track(1), Region(2) and its twin.
    static func hatchedData(_ style: String = "45Degree", width: String = "8mil", extra: String = "", trackX: Int = 1_500_000) -> Data {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let polygon = "|LAYER=TOP|NAME=P|NET=0|POLYGONTYPE=Polygon|HATCHSTYLE=\(style)|TRACKWIDTH=\(width)|GRIDSIZE=20mil\(extra)"
            + "|VX0=40mil|VY0=340mil|VX1=260mil|VY1=340mil|VX2=260mil|VY2=480mil|VX3=40mil|VY3=480mil|POURED=T"
        let rule = "|SELECTION=FALSE|RULEKIND=PolygonConnect|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=PolygonConnect"
            + "|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=POLYCONN|CONNECTSTYLE=Relief|RELIEFCONDUCTORWIDTH=10mil|AIRGAPWIDTH=10mil|RELIEFENTRIES=4|POLYGONRELIEFANGLE=90 Angle"
        let streams = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12)), ("Polygons6/Header", le(1))]
        return PcbPrimitiveFixture.board(streams: streams, clean: true, polygons: [polygon], runs: [[trackX, 3_200_000, trackX, 5_000_000]], headers: true,
                                         rules: [rule], maskEntry: false)
    }

    /// The hatched fixture's pour 0 rebuilt: the board, the pour and its tracks.
    static func hatched(_ style: String = "45Degree", extra: String = "") async throws -> (board: Board, pour: PolygonID, tracks: [PcbPour.Piece]) {
        let board = try await PcbDocument(data: hatchedData(style, extra: extra)).board
        let pour = try #require(Array(board.polygons.ids).first)
        let result = engine(board).rebuild(pour)
        return (board, pour, try #require(pieces(result), "\(result)"))
    }

    /// R3b: a 45Degree pour's tracks, 8 mil wide, stroked, lie inside its outline and keep the Clearance gap to the no-net pad and
    /// track (no violation names one); both diagonals are hatched. None gives the outline tracks alone (the same ones), 90Degree
    /// only horizontal and vertical lines beside them, MINPRIMLENGTH drops the short ones, and an unknown style or a zero track
    /// width is refused.
    @Test func hatchedPourTracksStayInsideAndClear() async throws {
        let (board, pour, tracks) = try await Self.hatched()
        #expect(!tracks.isEmpty && tracks.allSatisfy { $0.width == 80_000 && $0.outer.count == 2 && $0.holes.isEmpty })
        let strokes = tracks.flatMap { PolygonBoolean.offset(openPaths: [$0.outer], by: 40_000, end: .round, arcTolerance: 1_000) ?? [] }
        let outline = PcbPour.rect((P64(40 * mil, 340 * mil), P64(260 * mil, 480 * mil)))
        let outside = try #require(PolygonBoolean.tree(.difference, strokes, [outline]))
        #expect(outside.area < 1e6, "stroked area outside the outline \(outside.area)")
        func diagonal(_ t: PcbPour.Piece, _ sign: Int64) -> Bool {
            let dx = t.outer[1].x - t.outer[0].x, dy = t.outer[1].y - t.outer[0].y
            return abs(abs(dx) - abs(dy)) <= 2 && dx * dy * sign > 0 && abs(dx) > 10 * mil
        }
        #expect(tracks.contains { diagonal($0, 1) } && tracks.contains { diagonal($0, -1) })
        let delta = try #require(PcbPour.delta(pour, pieces: tracks, on: board))
        let (after, refs) = try delta.applied(to: board)
        let clearance = try #require(board.rules.rules.first { $0.kind == "Clearance" })
        // The fixture's rule is AnyNet: pairs of the pour's own tracks and the same-net Pad(0) are listed too; only the other-net
        // objects count (Pad(1), Track(6), anything else near).
        let added = Set(refs)
        let violations = PcbRuleCheck.run(after, scene: PCBScene(after), rules: [clearance], cap: .max).results[0].violations.filter { v in
            guard let b = v.key.b, added.contains(v.key.a) != added.contains(b) else { return false }
            return (added.contains(b) ? v.key.a : b) != PrimitiveRef(.pads, 0)
        }
        #expect(violations.isEmpty, "\(violations.count): \(violations.prefix(3).map { ($0.key.a, $0.key.b, $0.measured, $0.required, $0.location) })")
        // None: the outline tracks alone; 90Degree: those and axis-parallel lines.
        let none = try await Self.hatched("None").tracks, square = try await Self.hatched("90Degree").tracks
        #expect(!none.isEmpty && none.count < tracks.count && none.allSatisfy { tracks.contains($0) })
        let lines = square.filter { !none.contains($0) }
        #expect(!lines.isEmpty && lines.allSatisfy { $0.outer[0].x == $0.outer[1].x || $0.outer[0].y == $0.outer[1].y })
        #expect(lines.contains { $0.outer[0].x == $0.outer[1].x } && lines.contains { $0.outer[0].y == $0.outer[1].y })
        func length(_ t: PcbPour.Piece) -> Double { hypot(Double(t.outer[1].x - t.outer[0].x), Double(t.outer[1].y - t.outer[0].y)) }
        #expect(tracks.contains { length($0) < 50_000 })
        let long = try await Self.hatched(extra: "|MINPRIMLENGTH=5mil").tracks
        #expect(!long.isEmpty && long.allSatisfy { length($0) >= 50_000 } && long.count == tracks.count(where: { length($0) >= 50_000 }))
        for (data, reason) in [(Self.hatchedData("Spiral"), "Spiral"), (Self.hatchedData(width: "0mil"), "45Degree")] {
            let refused = try await PcbDocument(data: data).board
            #expect(Self.engine(refused).rebuild(try #require(Array(refused.polygons.ids).first)) == .refused(.hatched(reason)))
        }
    }

    /// DF-1686: 10 mil relief spokes under 12 mil hatch tracks vanish in the inset; each spoke the solid pour keeps (left, up, down:
    /// Track(6)'s clearance bars the right one) becomes one 10 mil track, so Pad(0) joins the hatch (no island more with it); the
    /// spoke tracks stay inside the solid copper or the pad's air gap and keep the Clearance gap. Under 8 mil tracks (the default
    /// fixture) the 10 mil spokes survive the inset and add none.
    @Test func thinReliefSpokesBecomeTracksAndKeepThePadConnected() async throws {
        let board = try await PcbDocument(data: Self.hatchedData(width: "12mil")).board
        let pour = try #require(Array(board.polygons.ids).first)
        let tracks = try #require(Self.pieces(Self.engine(board).rebuild(pour)))
        let spokes = tracks.filter { $0.width == 100_000 }, hatch = tracks.filter { $0.width == 120_000 }
        #expect(spokes.count == 3 && hatch.count + spokes.count == tracks.count, "\(spokes.count) spoke tracks of \(tracks.count)")
        func stroked(_ t: [PcbPour.Piece]) -> [[P64]] { t.flatMap { PolygonBoolean.offset(openPaths: [$0.outer], by: Double($0.width) / 2, end: .round, arcTolerance: 1_000) ?? [] } }
        func islands(_ rings: [[P64]]) throws -> Int { try #require(PolygonBoolean.tree(.union, rings)).islandCount }
        let pad = PcbPour.rect((P64(70 * mil, 370 * mil), P64(130 * mil, 430 * mil)))
        // The hatch is two halves (either side of Track(6)); without the spoke tracks the pad (with the tiny ring track the inset
        // leaves where its spokes meet over it) is a third island.
        let (unjoined, joined) = (try islands(stroked(hatch) + [pad]), try islands(stroked(tracks) + [pad]))
        #expect(unjoined == 3 && joined == 2, "with the pad \(unjoined) islands, with the spoke tracks too \(joined)")
        let solidBoard = try await PcbDocument(data: Self.hatchedData("Solid", width: "12mil")).board
        let solidPour = try #require(Array(solidBoard.polygons.ids).first)
        let solid = try #require(Self.pieces(Self.engine(solidBoard).rebuild(solidPour))).flatMap { [$0.outer] + $0.holes }
        let gap = try #require(PolygonBoolean.offset([pad], by: 10.1 * Double(mil), arcTolerance: 1_000))
        let allowed = try #require(PolygonBoolean.tree(.union, solid + gap)).rings
        let outside = try #require(PolygonBoolean.tree(.difference, stroked(spokes), allowed))
        #expect(outside.area < 1e6, "stroked spoke area outside the solid copper and the air gap \(outside.area)")
        let (after, refs) = try #require(PcbPour.delta(pour, pieces: tracks, on: board)).applied(to: board)
        let clearance = try #require(board.rules.rules.first { $0.kind == "Clearance" }), added = Set(refs)
        let violations = PcbRuleCheck.run(after, scene: PCBScene(after), rules: [clearance], cap: .max).results[0].violations.filter { v in
            guard let b = v.key.b, added.contains(v.key.a) != added.contains(b) else { return false }
            return (added.contains(b) ? v.key.a : b) != PrimitiveRef(.pads, 0)
        }
        #expect(violations.isEmpty, "\(violations.count): \(violations.prefix(3).map { ($0.key.a, $0.key.b, $0.measured, $0.required) })")
        let wide = try await Self.hatched().tracks
        #expect(wide.allSatisfy { $0.width == 80_000 })
    }

    /// DF-1710: under 12 mil hatch tracks the right spoke's 10 mil track ends 6.1 mil past the air gap (x = 140.1 mil), its round
    /// cap 11.1 mil past it. Track(6) at x = 166.17 mil puts its clearance edge 0.03 mil short of that tip (an area of the cap
    /// below the old width x 40 bound) and leaves the solid pour's band free, so the spoke is kept: its track is dropped and no
    /// spoke track breaks the Clearance gap. Track(6) outside the pour (x = 300 mil) keeps the right spoke's track.
    @Test func spokeTrackEndCapKeepsTheClearance() async throws {
        func spokes(_ x: Int) async throws -> (board: Board, tracks: [PcbPour.Piece], spokes: [PcbPour.Piece]) {
            let board = try await PcbDocument(data: Self.hatchedData(width: "12mil", trackX: x)).board
            let pour = try #require(Array(board.polygons.ids).first)
            let tracks = try #require(Self.pieces(Self.engine(board).rebuild(pour)))
            return (board, tracks, tracks.filter { $0.width == 100_000 })
        }
        func right(_ t: PcbPour.Piece) -> Bool { t.outer[1].x - t.outer[0].x > 10 * mil }
        let near = try await spokes(1_661_700)
        #expect(near.spokes.count == 3 && !near.spokes.contains(where: right), "\(near.spokes.map(\.outer))")
        let pour = try #require(Array(near.board.polygons.ids).first)
        let (after, refs) = try #require(PcbPour.delta(pour, pieces: near.tracks, on: near.board)).applied(to: near.board)
        let clearance = try #require(near.board.rules.rules.first { $0.kind == "Clearance" }), added = Set(refs)
        let violations = PcbRuleCheck.run(after, scene: PCBScene(after), rules: [clearance], cap: .max).results[0].violations.filter { v in
            guard let b = v.key.b, added.contains(v.key.a) != added.contains(b) else { return false }
            return (added.contains(b) ? v.key.a : b) != PrimitiveRef(.pads, 0)
        }
        #expect(violations.isEmpty, "\(violations.count): \(violations.prefix(3).map { ($0.key.a, $0.key.b, $0.measured, $0.required) })")
        let far = try await spokes(3_000_000).spokes
        #expect(far.count == 4 && far.contains(where: right), "\(far.map(\.outer))")
    }

    /// R3b delta B: the hatched pour's owned pieces (Track(1), Region(2), whose twin `applied` removes with it) go, and each track
    /// piece is one track row of the pour (its layer, net and width) cloning Track(1)'s record.
    @Test func hatchedDeltaReplacesOwnedPiecesWithTracks() async throws {
        let (board, pour, tracks) = try await Self.hatched()
        let delta = try #require(PcbPour.delta(pour, pieces: tracks, on: board))
        #expect(delta.removed == [PrimitiveRef(.tracks, 1), PrimitiveRef(.regions, 2)])
        #expect(delta.added.count == tracks.count && delta.added.allSatisfy { $0.like == PrimitiveRef(.tracks, 1) })
        let (after, refs) = try delta.applied(to: board)
        #expect(!after.tracks.isLive(1) && !after.regions.isLive(2) && !after.shapeBasedRegions.isLive(2))
        for (ref, t) in zip(refs, tracks) {
            let row = try #require(after.tracks[TrackID(after.document, ref.slot)!])
            #expect(row.header.polygon == pour && row.header.layer == Self.top && row.header.net == board.polygons[pour]?.net && row.width == 80_000)
            #expect(P64(row.startX, row.startY) == t.outer[0] && P64(row.endX, row.endY) == t.outer[1])
            #expect(after.tracks.source(of: TrackID(after.document, ref.slot)!) == board.tracks.source(of: TrackID(board.document, 1)!))
        }
    }

    /// R3b save (owner decision B: saved by default behind the C2b gate): the hatched repour saves through the production path and
    /// reopens with the pour's tracks (polygon index 0) where the engine put them, no old piece, POURED and Polygons6 as stored.
    @Test func hatchedRepourSavesAndReopens() async throws {
        let data = Self.hatchedData(), document = try await PcbDocument(data: data)
        let pour = try #require(Array(document.board.polygons.ids).first)
        let (tracks, reopened) = try await Self.repourSaved(document, data: data, pour, edited: ["tracks6"])
        let owned = reopened.tracks.ids.compactMap { reopened.tracks[$0] }.filter { $0.header.polygon?.slot == pour.slot }
        print("R3b hatched RESULT: tracks \(tracks.count), reopened \(owned.count)")
        #expect(owned.count == tracks.count && Self.pieceSlots(reopened, pour.slot).isEmpty)
        #expect(owned.map { [P64($0.startX, $0.startY), P64($0.endX, $0.endY)] } == tracks.map(\.outer) && owned.allSatisfy { $0.width == 80_000 })
    }

    /// DF-1686: a hatched pour owning tracks only (the MINPRIMLENGTH=1000mil fixture repoured with the default fixture's tracks,
    /// saved and reopened) rebuilds no track: its delta B only removes the tracks (nothing appended, so the pour is not repoured)
    /// and the save refuses with the pour-piece sentence, as a solid repour to no piece does.
    @Test func hatchedRepourToNoTrackRefuses() async throws {
        let document = try await PcbDocument(data: Self.hatchedData(extra: "|MINPRIMLENGTH=1000mil"))
        let pour = try #require(Array(document.board.polygons.ids).first), tracks = try await Self.hatched().tracks
        var repoured = document
        repoured.board = try #require(PcbPour.delta(pour, pieces: tracks, on: document.board)).applied(to: document.board).board
        let reopened = try await PcbDocument(data: try repoured.preservingData()), b = reopened.board
        let id = try #require(Array(b.polygons.ids).first)
        #expect(Self.pieceSlots(b, id.slot).isEmpty && b.tracks.ids.count { b.tracks[$0]?.header.polygon == id } == tracks.count)
        let result = Self.engine(b).rebuild(id)
        let none = try #require(Self.pieces(result), "\(result)")
        #expect(none.isEmpty)
        var zero = reopened
        zero.board = try #require(PcbPour.delta(id, pieces: none, on: b)).applied(to: b).board
        #expect(throws: PcbWriteError.unsupported(PcbDocument.pourPieceRefusal)) { try zero.preservingData() }
    }

    /// DF-1686: one owned track (Track(1)) of the live, not repoured hatched pour removed refuses the save; the free Track(6)
    /// removed saves. A deleted pour with its tracks saves (PolygonSaveTests `deletedPolygonSavesWithAComponentMove`).
    @Test func removedPourTrackRefuses() async throws {
        let document = try await PcbDocument(data: Self.hatchedData()), d = document.board.document
        var owned = document, free = document
        try owned.board.tracks.remove(TrackID(d, 1)!)
        #expect(throws: PcbWriteError.unsupported(PcbDocument.pourPieceRefusal)) { try owned.preservingData() }
        #expect(document.board.tracks[TrackID(d, 6)!]?.header.polygon == nil)
        try free.board.tracks.remove(TrackID(d, 6)!)
        _ = try free.preservingData()
    }
}
