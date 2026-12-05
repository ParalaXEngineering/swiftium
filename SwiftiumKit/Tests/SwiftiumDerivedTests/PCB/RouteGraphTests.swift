import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// Contract C7 (3c): the connected drag's window and its delta. Synthetic boards in mils on Top.
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), mil: Int64 = 10_000

private func board() -> Board {
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    return board
}
@discardableResult private func track(_ board: inout Board, _ a: (Int64, Int64), _ b: (Int64, Int64), _ header: PrimitiveHeader = .init(layer: top)) -> PrimitiveRef {
    .init(.tracks, board.tracks.append(Track(header: header, startX: a.0 * mil, startY: a.1 * mil, endX: b.0 * mil, endY: b.1 * mil, width: 10 * mil)).slot)
}
private func pad(_ board: inout Board, _ x: Int64, _ y: Int64, _ header: PrimitiveHeader = .init(layer: top)) {
    let square = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
    board.pads.append(Pad(header: header, designator: "1", x: x * mil, y: y * mil, top: square, middle: square, bottom: square, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
}
private func window(_ board: Board, _ seeds: [PrimitiveRef]) throws(RouteGraph.Refusal) -> RouteGraph {
    try RouteGraph.window(PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board)), seeds: seeds)
}
private func slots(_ g: RouteGraph) -> [UInt32] { g.tracks.map(\.slot) }

@Suite struct RouteGraphTests {
    @Test func theRunStopsAtAnchorsAndFreeEndsAndTakesItsTees() throws {
        var b = board()
        pad(&b, 0, 0)
        let seed = track(&b, (0, 0), (100, 0))           // 0: from the pad
        track(&b, (100, 0), (100, 100))                   // 1: its corner
        track(&b, (100, 100), (200, 100))                 // 2: to the via
        track(&b, (200, 100), (300, 100))                 // 3: beyond the via
        track(&b, (50, 0), (50, -100))                    // 4: a T on 0
        track(&b, (0, 0), (-100, 0))                      // 5: beyond the pad
        track(&b, (200, 100), (200, 200), .init(layer: bottom)) // 6: the via's bottom side
        track(&b, (500, 500), (600, 500))                 // 7: elsewhere
        b.vias.append(Via(header: .init(layer: PcbLayer(0x0103_000F)), x: 200 * mil, y: 100 * mil, diameter: 30 * mil, holeSize: 10 * mil, startLayer: top, endLayer: bottom))
        let g = try window(b, [seed])
        #expect(slots(g) == [0, 1, 2, 4])
        #expect(Set(g.anchors.map(\.kind)) == [.pads, .vias])
        // The corner track moves across itself; its neighbours slide, their pad and via ends stay.
        let r = g.engine.drag(.segment(1), by: .init(x: 20 * mil, y: 0))
        #expect(Set(r.changed.keys) == [0, 1, 2] && r.removed.isEmpty && r.added.isEmpty)
    }

    @Test func pourPiecesKeepOutsAndOtherNetsAreLeftOut() throws {
        var b = board()
        let a = b.nets.append(Net(name: "A")), other = b.nets.append(Net(name: "B"))
        let pour = b.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Hatched", trackWidth: 0, shelved: false, outline: 0))
        let seed = track(&b, (0, 0), (100, 0), .init(layer: top, net: a))     // 0
        track(&b, (100, 0), (100, 100), .init(layer: top, net: a, polygon: pour)) // 1: pour piece
        track(&b, (100, 0), (200, 0), .init(layer: top, flags: 0x020C))       // 2: keep-out
        track(&b, (100, 0), (100, -100), .init(layer: top, net: other))      // 3: another net
        track(&b, (0, 0), (0, 100))                                           // 4: no net: joins
        track(&b, (0, 100), (50, 100), .init(layer: top, net: other))        // 5: joins 4 (no net)
        b.arcs.append(Arc(header: .init(layer: top, net: a, polygon: pour), centerX: 0, centerY: -50 * mil, radius: 50 * mil, startAngle: 0, endAngle: 180, width: 10 * mil))
        let g = try window(b, [seed])
        #expect(slots(g) == [0, 4, 5])
        #expect(g.anchors.isEmpty) // The pour's arc through (0, 0) is a piece too: no anchor there.
        #expect(throws: RouteGraph.Refusal.self) { try window(b, [.init(.tracks, 1)]) }
        #expect(throws: RouteGraph.Refusal.self) { try window(b, [.init(.tracks, 2)]) }
    }

    @Test func lockedAndComponentTracksAreFixedAnchors() throws {
        var b = board()
        let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOT"))
        let seed = track(&b, (0, 0), (100, 0))                                   // 0
        track(&b, (100, 0), (200, 0), .init(layer: top, flags: 0x0008))           // 1: locked, in line
        track(&b, (0, 0), (0, -100), .init(layer: top, component: u1))           // 2: a component's
        track(&b, (200, 0), (300, 0))                                             // 3: beyond the locked one
        track(&b, (50, 100), (50, 0), .init(layer: top, flags: 0x0008))          // 4: a locked stem on 0
        let g = try window(b, [seed])
        #expect(slots(g) == [0, 1, 2, 4])
        let delta = g.drag(.segment(0), by: .init(x: 0, y: 20 * mil))
        // The fixed tracks stay; both ends of the dragged one and the locked stem get a connector.
        #expect(Set(delta.changed.keys) == [.init(.tracks, 0)] && delta.removed.isEmpty && delta.added.count == 3)
        #expect(throws: RouteGraph.Refusal(reason: "Locked objects cannot be moved; unlock them in Properties first.")) { try window(b, [.init(.tracks, 1)]) }
        #expect(throws: RouteGraph.Refusal(reason: "This object belongs to a component; move the component instead.")) { try window(b, [.init(.tracks, 2)]) }
        #expect(throws: RouteGraph.Refusal.self) { try window(b, [.init(.pads, 0)]) }
    }

    @Test func arcsAreFixedAnchors() throws {
        var b = board()
        let seed = track(&b, (0, 0), (100, 0))
        track(&b, (100, 0), (100, 100))
        b.arcs.append(Arc(header: .init(layer: top), centerX: 100 * mil, centerY: 50 * mil, radius: 50 * mil, startAngle: 0, endAngle: 360, width: 10 * mil))
        let g = try window(b, [seed])
        // The arc passes through (100, 0) and (100, 100): the corner is on it, so the run stops at the seed.
        #expect(slots(g) == [0] && g.anchors == [.init(.arcs, 0)])
        // The arc stays (no row change) but the delta names it: the preview redraws it, `applied` needs it live.
        let delta = g.drag(.segment(0), by: .init(x: 0, y: 20 * mil))
        #expect(delta.anchors == [.init(.arcs, 0)] && delta.changed[.init(.arcs, 0)] == nil && delta.touched.contains(.init(.arcs, 0)) && !delta.added.isEmpty)
        var gone = b; try gone.arcs.remove(ArcID(b.document, 0)!)
        #expect(throws: CommandError.self) { try delta.applied(to: gone) }
    }

    /// A via seed is carried (`whole`): its tracks on both layers follow, the via row moves, a track whose far end is on a pad
    /// stays joined there by a connector. A free pad is carried the same way; a component's pad refuses.
    @Test func aViaOrFreePadSeedCarriesItsTracksOnEveryLayer() throws {
        var b = board()
        pad(&b, 100, 100)
        track(&b, (100, 100), (200, 100))                                   // 0: pad to via, Top
        track(&b, (200, 100), (200, 200), .init(layer: bottom))             // 1: from the via, Bottom, free end
        track(&b, (500, 500), (600, 500))                                   // 2: elsewhere
        b.vias.append(Via(header: .init(layer: PcbLayer(0x0103_000F)), x: 200 * mil, y: 100 * mil, diameter: 30 * mil, holeSize: 10 * mil, startLayer: top, endLayer: bottom))
        let via = PrimitiveRef(.vias, 0), g = try window(b, [via])
        #expect(slots(g) == [0, 1] && g.anchors.filter { $0 == via }.count == 2)
        let delta = g.drag(g.whole(via), by: .init(x: 0, y: 20 * mil))
        guard case let .via(v)? = delta.changed[via], case let .track(bottomTrack)? = delta.changed[.init(.tracks, 1)],
              case let .track(topTrack)? = delta.changed[.init(.tracks, 0)] else { Issue.record("\(delta)"); return }
        #expect(v.x == 200 * mil && v.y == 120 * mil)
        #expect([bottomTrack.startX, bottomTrack.startY, bottomTrack.endX, bottomTrack.endY] == [200 * mil, 120 * mil, 200 * mil, 220 * mil])
        #expect(topTrack.endX == 200 * mil && topTrack.endY == 120 * mil && delta.added.count == 1 && delta.removed.isEmpty)
        _ = try delta.applied(to: b)

        let free = try window(b, [.init(.pads, 0)])
        #expect(slots(free) == [0])
        guard case let .pad(p)? = free.drag(free.whole(.init(.pads, 0)), by: .init(x: 10 * mil, y: 0)).changed[.init(.pads, 0)] else { Issue.record("no pad row"); return }
        #expect(p.x == 110 * mil)
        let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOT"))
        pad(&b, 900, 900, .init(layer: top, component: u1))
        #expect(throws: RouteGraph.Refusal(reason: "This object belongs to a component; move the component instead.")) { try window(b, [.init(.pads, 1)]) }
    }

    @Test func theSizeCapRefuses() throws {
        var b = board()
        for i in 0...Int64(RouteGraph.maxTracks) { track(&b, (i * 10, 0), ((i + 1) * 10, 0)) }
        #expect(throws: RouteGraph.Refusal.self) { try window(b, [.init(.tracks, 0)]) }
        var short = board()
        for i in 0..<Int64(RouteGraph.maxTracks) { track(&short, (i * 10, 0), ((i + 1) * 10, 0)) }
        #expect(try window(short, [.init(.tracks, 0)]).tracks.count == RouteGraph.maxTracks)
    }

    @Test func dragMapsTheResultOneToOne() throws {
        // A U whose arms collapse (removed) and a straight pair on a pad (connector added).
        var b = board()
        let net = b.nets.append(Net(name: "N"))
        let h = PrimitiveHeader(layer: top, net: net)
        for (a, z) in [((-10, 10), (0, 10)), ((0, 10), (0, 0)), ((0, 0), (10, 0)), ((10, 0), (10, 10)), ((10, 10), (20, 10))] as [((Int64, Int64), (Int64, Int64))] {
            track(&b, (a.0 * 10, a.1 * 10), (z.0 * 10, z.1 * 10), h)
        }
        pad(&b, 400, 0); track(&b, (400, 0), (500, 0), h); track(&b, (500, 0), (500, 100), h)
        let g = try window(b, [.init(.tracks, 2), .init(.tracks, 5)])
        #expect(g.tracks.count == 7)
        for (grab, by) in [(TrackDrag.Grab.segment(2), SchematicPoint(x: 0, y: 100 * mil)), (.segment(5), .init(x: 0, y: 50 * mil))] {
            let r = g.engine.drag(grab, by: by), delta = g.drag(grab, by: by)
            func ref(_ i: Int) -> PrimitiveRef { .init(.tracks, g.tracks[i].slot) }
            func row(_ s: TrackDrag.Segment, like i: Int) -> LibraryPrimitive {
                var t = b.tracks[g.tracks[i]]!; t.startX = s.start.x; t.startY = s.start.y; t.endX = s.end.x; t.endY = s.end.y; return .track(t)
            }
            #expect(!r.changed.isEmpty && (!r.removed.isEmpty || !r.added.isEmpty))
            #expect(delta.changed == Dictionary(uniqueKeysWithValues: r.changed.map { (ref($0.key), row($0.value, like: $0.key)) }))
            #expect(delta.removed == Set(r.removed.map(ref)))
            #expect(delta.added == r.added.map { .init(row($0.segment, like: $0.like), like: ref($0.like)) })
            // The delta applies: rows only changed, removed and appended.
            _ = try delta.applied(to: b)
        }
    }

    /// Corpus boards (four binary PcbDoc sizes, smallest to three quarters): for sampled free tracks, the window's drag equals the one
    /// `TrackDrag.footprint` gives on the whole board, and every track that one touches is in the window. Seeds whose whole-board
    /// drag touches a track the filters take out (locked, a component's, a pour piece, a keep-out) are skipped and counted.
    @Test func theWindowIsTheRunTheFootprintDragGrabs() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        guard !files.isEmpty else { try Test.cancel("no binary PcbDoc under \(Corpus.root.path)") }
        var compared = 0
        for url in [files.count * 3 / 4, files.count / 2, files.count / 4, 0].filter(files.indices.contains).map({ files[$0] }) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
            let whole = TrackDrag.footprint(board, scene: scene), h = board.tracks.columns.header
            func free(_ s: Int) -> Bool { h.polygon[s] == .max && h.flags[s] & 0x0204 == 0x0004 && h.component[s] == .max }
            let candidates = whole.tracks.indices.filter { free(Int(whole.tracks[$0].slot)) && whole.drag.segments[$0].start != whole.drag.segments[$0].end }
            var equal = 0, skipped = 0, refused = 0
            for i in stride(from: 0, to: candidates.count, by: max(1, candidates.count / 25)).map({ candidates[$0] }) {
                let id = whole.tracks[i]
                guard let g = try? RouteGraph.window(picker, seeds: [.init(.tracks, id.slot)]) else { refused += 1; continue }
                let k = g.tracks.firstIndex(of: id)!
                var grabs: [(TrackDrag.Grab, TrackDrag.Grab)] = [(.segment(i), .segment(k))]
                if case let .corner(p, layer)? = whole.drag.grab(end: true, of: i) { grabs.append((.corner(p, layer: layer), .corner(p, layer: layer))) }
                for (a, b) in grabs {
                    let by = SchematicPoint(x: 7 * mil, y: 13 * mil)
                    let r = whole.drag.drag(a, by: by), w = g.engine.drag(b, by: by)
                    let touched = Set(r.changed.keys).union(r.removed).union(r.added.map(\.like)).map { whole.tracks[$0] }
                    if touched.contains(where: { !free(Int($0.slot)) }) { skipped += 1; continue }
                    #expect(Set(touched).isSubset(of: g.tracks), "\(url.lastPathComponent) track \(id.slot)")
                    let mine = (Dictionary(uniqueKeysWithValues: w.changed.map { (g.tracks[$0.key], $0.value) }), Set(w.removed.map { g.tracks[$0] }), w.added.map { ($0.segment, g.tracks[$0.like]) })
                    let theirs = (Dictionary(uniqueKeysWithValues: r.changed.map { (whole.tracks[$0.key], $0.value) }), Set(r.removed.map { whole.tracks[$0] }), r.added.map { ($0.segment, whole.tracks[$0.like]) })
                    let same = mine.0 == theirs.0 && mine.1 == theirs.1 && mine.2.elementsEqual(theirs.2) { $0.0 == $1.0 && $0.1 == $1.1 }
                    #expect(same, "\(url.lastPathComponent) track \(id.slot) \(a)")
                    if same { equal += 1 }
                }
            }
            compared += equal
            print("route graph \(url.lastPathComponent): \(equal) drags equal, \(skipped) skipped (filtered tracks), \(refused) refused")
        }
        #expect(compared > 0)
    }
}
