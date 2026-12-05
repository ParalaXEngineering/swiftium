import AltiumFormats
import Foundation
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000

/// I3: an engine advanced by a change (`PcbPour.advanced`) has the lands of a fresh full build, in the same order, and rebuilds
/// the pours around the change to the same pieces; a change it cannot follow gives nil. On Einsy (corpus).
@Suite struct PcbPourAdvanceTests {
    struct Einsy {
        let board: Board, outline: [ShapeVertex], oracle: PcbRuleOracle, base: PcbPour, pour: PolygonID, ring: [P64]
        func engine(_ board: Board) -> PcbPour {
            PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)),
                    oracle: PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: outline)
        }
    }

    static func einsy() async throws -> Einsy {
        let url = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PcbDoc")
        guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil, FileManager.default.fileExists(atPath: url.path) else {
            try Test.cancel("Einsy_Rambo.PcbDoc absent under SWIFTIUM_CORPUS")
        }
        let document = try await PcbDocument(contentsOf: url), board = document.board, outline = document.preview3DParameters().outline
        let oracle = PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled))
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.name == "BOT GND large pour" })
        let ring = board.shapeOutlines[try #require(board.polygons[pour]).outline].map { P64($0.x, $0.y) }
        let base = PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)), oracle: oracle, boardOutline: outline)
        return Einsy(board: board, outline: outline, oracle: oracle, base: base, pour: pour, ring: ring)
    }

    /// The first land that differs (ref, layer, net, polygon, component, kind, bars, shapes, in order), nil when none.
    static func mismatch(_ a: PcbPour, _ b: PcbPour) -> String? {
        guard a.lands.count == b.lands.count else { return "\(a.lands.count) lands, fresh \(b.lands.count)" }
        for (i, (l, r)) in zip(a.lands, b.lands).enumerated() where !(l.ref == r.ref && l.layer == r.layer && l.net == r.net && l.polygon == r.polygon
            && l.component == r.component && l.kind == r.kind && l.bars == r.bars && l.shapes == r.shapes) {
            return "land \(i): \(l.ref) on \(l.layer.rawValue), fresh \(r.ref) on \(r.layer.rawValue)"
        }
        return nil
    }

    static func pieces(_ engine: PcbPour, _ id: PolygonID) -> [PcbPour.Piece]? { if case let .pieces(p) = engine.rebuild(id) { p } else { nil } }

    /// `changed` from `from` advanced from `engine` equals a fresh build: lands, and the pieces of `pours`. Returns the advanced engine.
    @discardableResult
    static func expectAdvanced(_ e: Einsy, _ engine: PcbPour, to board: Board, pours: [PolygonID], _ label: String) throws -> PcbPour {
        let clock = ContinuousClock(), began = clock.now
        let advanced = try #require(engine.advanced(to: board, boardOutline: e.outline), "\(label): refused")
        let built = clock.now, fresh = e.engine(board)
        print("PCB-POUR-ADVANCE \(label): advanced in \(built - began), fresh build \(clock.now - built)")
        #expect(mismatch(advanced, fresh) == nil, "\(label): \(mismatch(advanced, fresh) ?? "")")
        for id in pours {
            let (a, f) = (pieces(advanced, id), pieces(fresh, id))
            #expect(a != nil && a == f, "\(label): \(PcbRepour.name(id, in: board)) pieces \(a?.count ?? -1), fresh \(f?.count ?? -1)")
        }
        return advanced
    }

    @Test(.timeLimit(.minutes(8))) func viaMoveTrackAddAndDeleteLandedRepourAndUndoAdvanceAsAFreshBuild() async throws {
        let e = try await Self.einsy(), board = e.board, polygon = try #require(board.polygons[e.pour])
        // Canonical order: one land per ref and layer on Einsy (the tie-break on the builder's order never applies here).
        let keys = e.base.lands.map { "\($0.ref)/\($0.layer.rawValue)" }
        #expect(Set(keys).count == keys.count, "colliding land keys: \(Dictionary(grouping: keys, by: { $0 }).filter { $0.value.count > 1 }.keys.prefix(5))")
        // A 10 mil move of an other-net via inside BOT GND large pour (as PcbRepourWorkTests).
        let via = try #require(board.vias.ids.first { id in
            let v = board.vias[id]!
            return v.header.net != nil && v.header.net != polygon.net && PcbPour.contains([e.ring], P64(v.x, v.y)) && PcbPour.contains([e.ring], P64(v.x + 10 * mil, v.y))
        })
        let ref = PrimitiveRef(.vias, via.slot)
        let moved = try BoardDelta(changed: [ref: BoardDelta.moved(try #require(BoardDelta.row(ref, in: board)), by: 10 * mil, 0)]).applied(to: board).board
        let movedEngine = try Self.expectAdvanced(e, e.base, to: moved, pours: [e.pour], "via move")
        // An other-net track of the pour's layer inside it: a copy 10 mil to the right added, then the track deleted.
        let track = try #require(board.tracks.ids.first { id in
            let t = board.tracks[id]!
            return t.header.layer == polygon.layer && t.header.polygon == nil && t.header.net != nil && t.header.net != polygon.net
                && PcbPour.contains([e.ring], P64(t.startX, t.startY))
        })
        var added = board, copy = try #require(board.tracks[track])
        copy.startX += 10 * mil; copy.endX += 10 * mil
        _ = added.tracks.append(copy)
        try Self.expectAdvanced(e, e.base, to: added, pours: [e.pour], "track add")
        var deleted = board
        try deleted.tracks.remove(track)
        try Self.expectAdvanced(e, e.base, to: deleted, pours: [e.pour], "track delete")
        // A landed delta B (BOT GND repoured): its region rows advance; the pours it names rebuild alike.
        let poured = try #require(Self.pieces(e.base, e.pour))
        let landed = try #require(PcbPour.delta(e.pour, pieces: poured, on: board)).applied(to: board).board
        let named = PcbRepour.touched(landed, since: board)
        try Self.expectAdvanced(e, e.base, to: landed, pours: Array((named.isEmpty ? [e.pour] : named).prefix(1)), "landed B")
        // The undo of the via move: the moved engine advanced back to the opened board equals the opened engine.
        let undone = try #require(movedEngine.advanced(to: board, boardOutline: e.outline), "undo: refused")
        #expect(Self.mismatch(undone, e.base) == nil, "undo: \(Self.mismatch(undone, e.base) ?? "")")
        #expect(Self.pieces(undone, e.pour) == poured, "undo: BOT GND pieces")
    }

    /// A free region (no polygon) of another net inside the pour lands as both twins; the engine judges it on its Regions6 row.
    @Test(.timeLimit(.minutes(8))) func anOtherNetFreeRegionInsideAPourAdvancesAsAFreshBuild() async throws {
        let e = try await Self.einsy(), board = e.board, polygon = try #require(board.polygons[e.pour])
        let via = try #require(board.vias.ids.first { id in
            let v = board.vias[id]!
            return v.header.net != nil && v.header.net != polygon.net && PcbPour.contains([e.ring], P64(v.x, v.y))
        })
        let v = try #require(board.vias[via]), r = 20 * mil
        let square = [(-r, -r), (r, -r), (r, r), (-r, r)].map { SchematicPoint(x: v.x + $0.0, y: v.y + $0.1) }
        let row = LibraryPrimitive.region(header: PrimitiveHeader(layer: polygon.layer, net: v.header.net), kind: 0, outline: square, holes: [])
        let added = try BoardDelta(added: [.init(row)]).applied(to: board).board
        let advanced = try Self.expectAdvanced(e, e.base, to: added, pours: [e.pour], "free region")
        // The twin path: the new shape row is judged on its Regions6 twin's row.
        let s = UInt32(added.shapeBasedRegions.slotCount - 1)
        #expect(added.shapeBasedRegions.slotCount > board.shapeBasedRegions.slotCount && added.regions.slotCount == added.shapeBasedRegions.slotCount)
        #expect(advanced.rows[PrimitiveRef(.shapeBasedRegions, s)] != nil && advanced.rows[PrimitiveRef(.shapeBasedRegions, s)] == advanced.rows[PrimitiveRef(.regions, s)])
        // Region tables of different slot counts (a shape row with no Regions6 slot): a full build (nil), never a trap.
        var skewed = board
        let live = try #require((0..<board.shapeBasedRegions.slotCount).first { board.shapeBasedRegions.isLive($0) })
        _ = skewed.shapeBasedRegions.append(board.shapeBasedRegions.columns.row(at: live, document: board.document))
        #expect(skewed.shapeBasedRegions.slotCount > skewed.regions.slotCount)
        #expect(e.base.advanced(to: skewed, boardOutline: e.outline) == nil, "skewed region tables")
    }

    @Test(.timeLimit(.minutes(8))) func aComponentMoveARuleEditAndANetRenameAreRefused() async throws {
        let e = try await Self.einsy(), board = e.board
        var component = board, net = board, rules = board
        let cid = try #require(Array(board.components.ids).first)
        var row = try #require(board.components[cid]); row.x += 10 * mil
        try component.components.update(cid, to: row)
        let nid = try #require(Array(board.nets.ids).first)
        try net.nets.update(nid, to: Net(name: "RENAMED"))
        rules.rules.rules[0].enabled.toggle()
        #expect(e.base.advanced(to: component, boardOutline: e.outline) == nil, "component move")
        #expect(e.base.advanced(to: net, boardOutline: e.outline) == nil, "net rename")
        #expect(e.base.advanced(to: rules, boardOutline: e.outline) == nil, "rule edit")
        #expect(e.base.advanced(to: board, boardOutline: []) == nil, "another outline")
        #expect(e.base.advanced(to: board, boardOutline: e.outline) != nil, "the same board")
    }
}
