import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// save-base: an in-place save rebases the board on the bytes it wrote (`PcbConstraintArchive.rebased`), so a refusal that held
/// "since the open" clears with a save; undo steps back to the versions before it, each saving against its own baseline.
@Suite struct PcbSaveRebaseTests {
    static let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"

    static func open(_ data: Data) async throws -> (ProjectSession, PcbEditingSession, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-rebase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try data.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        return (project, try await project.pcbEditor(at: file.path), file)
    }

    static func outline(_ board: Board, _ id: PolygonID) -> [ShapeVertex] { Array(board.shapeOutlines[board.polygons[id]!.outline]) }

    /// DF-1254: a polygon move and a component move save in one save; or a polygon move, a save (one parse of the saved bytes), then a component
    /// move saves without a reopen and the file holds both. The save leaves the session clean with the pour still badged; an
    /// undo is dirty, a redo clean again; undo to each earlier version saves it.
    @Test func aPolygonEditSavedThenAComponentMoveSaves() async throws {
        let (project, editor, file) = try await Self.open(PcbPrimitiveFixture.board(clean: true, polygons: [Self.outline], headers: true, maskEntry: false))
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, old = opened.document.board, d = old.document, p0 = PolygonID(d, 0)!, u1 = ComponentID(d, 0)!
        _ = try await editor.apply([.delta(try BoardDelta.polygonMoved(p0, by: 1_000_000, 0, in: old))], base: opened.token, label: "Move")
        let moved = await editor.board()
        // DF-1254: in one save with the polygon edit the component move saves too, and reopens with both.
        let both = try PcbEdit.move(BoardDelta(), components: [u1], dx: 1_000_000, dy: 0).apply(to: await editor.current.document)
        let combined = try await PcbDocument(data: try await PcbConstraintArchive(document: d).savedData(both), document: d).board
        #expect(combined.components[u1]?.x == old.components[u1]!.x + 1_000_000 && Self.outline(combined, p0) == Self.outline(moved, p0))
        #expect(await editor.needsRepour() == [p0])
        #if DEBUG
        WorkCount.track(d); defer { WorkCount.untrack(d) }
        #endif
        try await editor.save()
        #if DEBUG
        #expect(WorkCount.count(.parse, d) == 1, "\(WorkCount.counts(d))")
        #endif
        let rebased = await editor.current
        #expect(await !editor.session.isDirty && !rebased.document.primitivesEdited && Self.outline(rebased.document.originalBoard, p0) == Self.outline(moved, p0))
        #expect(await editor.needsRepour() == [p0])
        _ = try await editor.apply([.move(BoardDelta(), components: [u1], dx: 1_000_000, dy: 0)], base: rebased.token, label: "Move")
        try await editor.save()
        var reopened = try await PcbDocument(contentsOf: file, document: d).board
        #expect(reopened.components[u1]?.x == old.components[u1]!.x + 1_000_000 && Self.outline(reopened, p0) == Self.outline(moved, p0))
        _ = try await editor.undo()
        #expect(await editor.session.isDirty)
        _ = try await editor.redo()
        #expect(await !editor.session.isDirty)
        // Undo to the version before the component move, then to the opened one: each saves as itself.
        _ = try await editor.undo()
        try await editor.save()
        reopened = try await PcbDocument(contentsOf: file, document: d).board
        #expect(reopened.components[u1]?.x == old.components[u1]!.x && Self.outline(reopened, p0) == Self.outline(moved, p0))
        _ = try await editor.undo()
        #expect(await editor.session.isDirty)
        try await editor.save()
        reopened = try await PcbDocument(contentsOf: file, document: d).board
        #expect(reopened.components[u1]?.x == old.components[u1]!.x && Self.outline(reopened, p0) == Self.outline(old, p0))
        await project.close()
    }

    /// DF-1541 (1): a badge-only landing (I2: an empty delta B naming the pour) after a save clears the badge and leaves the board
    /// clean (the file is the same); its undo brings the badge back and its redo clears it again, both clean.
    @Test func aBadgeOnlyLandingAfterASaveLeavesTheBoardClean() async throws {
        let (project, editor, file) = try await Self.open(PcbPrimitiveFixture.board(clean: true, polygons: [Self.outline], headers: true, maskEntry: false))
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, old = opened.document.board, p0 = PolygonID(old.document, 0)!
        _ = try await editor.apply([.delta(try BoardDelta.polygonMoved(p0, by: 1_000_000, 0, in: old))], base: opened.token, label: "Move")
        try await editor.save()
        let saved = await editor.current
        func badges() async -> (pours: [PolygonID], dirty: Bool) { (await editor.needsRepour(), await editor.session.isDirty) }
        var now = await badges()
        #expect(now.pours == [p0] && !now.dirty)
        let run = PcbRepourRun(version: saved.token, board: saved.document.board, delta: BoardDelta(), pours: [p0.slot], outcomes: [])
        let landing = try await editor.land(run, joining: false)
        guard case .landed = landing else { Issue.record("not landed: \(landing)"); await project.close(); return }
        #expect(await editor.current.token != saved.token, "the badge change published")
        now = await badges()
        #expect(now.pours.isEmpty && !now.dirty, "badge cleared, clean")
        _ = try await editor.undo()
        now = await badges()
        #expect(now.pours == [p0] && !now.dirty, "undo: badge back, clean")
        _ = try await editor.redo()
        now = await badges()
        #expect(now.pours.isEmpty && !now.dirty, "redo: badge cleared, clean")
        await project.close()
    }

    /// A save rebases against the version's own baseline, not the disk: delete U1, save, undo, delete U1 again, save writes the
    /// same bytes as the disk but still rebases (the document is clean, not "edited since the open").
    @Test func aRepeatedEditSavingTheSameBytesStillRebases() async throws {
        let (project, editor, file) = try await Self.open(PcbPrimitiveFixture.board(clean: true, polygons: [Self.outline], headers: true, maskEntry: false))
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, board = opened.document.board, u1 = ComponentID(board.document, 0)!
        func remove(_ base: VersionToken) async throws {
            let delta = BoardDelta(removed: BoardDelta.rows(ofComponents: [u1.slot], in: board), removedComponents: [u1.slot])
            _ = try await editor.apply([.delta(delta)], base: base, label: "Delete")
        }
        try await remove(opened.token)
        try await editor.save()
        _ = try await editor.undo()
        try await remove(await editor.current.token)
        try await editor.save()
        let again = await editor.current
        #expect(await !editor.session.isDirty && !again.document.primitivesEdited, "the second save rebased")
        await project.close()
    }

    /// `pendingRepours` across a structural save: polygon 3 moved and saved (badged), then polygon 0 deleted and saved: the moved
    /// pour still needs its repour, at its new slot (the save renumbers).
    @Test func aStructuralSaveKeepsThePendingPourAtItsNewSlot() async throws {
        let (project, editor, file) = try await PcbPolygonEditTests.open()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let opened = await editor.current, board = opened.document.board, d = board.document, p0 = PolygonID(d, 0)!, p1 = PolygonID(d, 3)!
        _ = try await editor.apply([.delta(try BoardDelta.polygonMoved(p1, by: 1_000_000, 0, in: board))], base: opened.token, label: "Move")
        try await editor.save()
        #expect(await editor.needsRepour() == [p1])
        _ = try await editor.apply([.delta(try BoardDelta.polygonRemoved(p0, in: await editor.board()))], base: await editor.current.token, label: "Delete")
        try await editor.save()
        let saved = await editor.board()
        #expect(await editor.needsRepour() == [PolygonID(saved.document, 2)!])
        await project.close()
    }

    /// The ECO net refusal ("Save the polygon edit before adding or removing a net"): refused beside a polygon move, it applies on
    /// the version the save rebased, and the file holds both.
    @Test func aPolygonEditSavedThenANetRemovalApplies() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.board(nets: ["GND", "VCC", "TMP"], streams: [("Nets6/Header", [3, 0, 0, 0])],
                                                                         polygons: [Self.outline], headers: true, maskEntry: false))
        let d = opened.board.document, p0 = PolygonID(d, 0)!, archive = PcbConstraintArchive(document: d)
        let removal = PcbEdit.delta(BoardDelta(removedNets: [2]))
        let moved = try PcbEdit.delta(try BoardDelta.polygonMoved(p0, by: 1_000_000, 0, in: opened.board)).apply(to: opened)
        #expect(throws: (any Error).self) { _ = try removal.apply(to: moved) }
        let (bytes, read) = try await archive.savedDocument(moved, verified: nil)
        let rebased = try #require(try await archive.rebased(moved, saved: bytes, reopened: read))
        let next = try removal.apply(to: rebased)
        let r = try await PcbDocument(data: try await archive.savedData(next), document: d).board
        #expect(r.nets.ids.map { r.nets[$0]!.name } == ["GND", "VCC"] && Self.outline(r, p0) == Self.outline(moved.board, p0))
    }

    /// DF-1254: a polygon edit and a component move (U1 100 mil right) in one save: polygon move then component move, component
    /// move then polygon reshape, both in one mixed move. Each version has its recovery snapshot and reopens as edited; a stream
    /// only the polygon save changes is that save's bytes, one only the move save changes the move's, and Tracks6 (both: U1's
    /// track moved, the pour piece Track 1 removed) holds the move save's records less Track 1.
    @Test func aPolygonEditAndAComponentMoveSaveInOneSave() async throws {
        let fixture = PcbPrimitiveFixture.board(clean: true, polygons: [Self.outline], headers: true, maskEntry: false), opened = try await PcbDocument(data: fixture)
        let old = opened.board, d = old.document, p0 = PolygonID(d, 0)!, u1 = ComponentID(d, 0)!, archive = PcbConstraintArchive(document: d)
        var corner = Self.outline(old, p0)
        corner[2].x += 500_000; corner[2].y += 500_000
        let polygonMove = try BoardDelta.polygonMoved(p0, by: 1_000_000, 0, in: old), reshape = try BoardDelta.polygonReshaped(p0, outline: corner, in: old)
        let move = PcbEdit.move(BoardDelta(), components: [u1], dx: 1_000_000, dy: 0)
        func streams(_ data: Data) async throws -> (streams: [String: Data], tracks: [Data]) {
            let s = try await PcbDocument(data: data, document: d).source
            let all = Dictionary(s.streams.map { ($0.path, $0.bytes.withUnsafeBytes { Data($0) }) }, uniquingKeysWith: { a, _ in a })
            let t = try #require(s.stream("Tracks6/Data"))
            return (all, t.records.map { r in t.bytes.withUnsafeBytes { Data($0[r]) } })
        }
        let source = try await streams(fixture), moveOnly = try await streams(try await archive.savedData(try move.apply(to: opened)))
        let movedFirst = try move.apply(to: opened)
        let cases: [(String, BoardDelta, PcbDocument)] = [
            ("polygon then component", polygonMove, try move.apply(to: try PcbEdit.delta(polygonMove).apply(to: opened))),
            ("component then polygon", reshape, try PcbEdit.delta(try BoardDelta.polygonReshaped(p0, outline: corner, in: movedFirst.board)).apply(to: movedFirst)),
            ("one mixed move", polygonMove, try PcbEdit.move(polygonMove, components: [u1], dx: 1_000_000, dy: 0).apply(to: opened)),
        ]
        for (name, polygon, edited) in cases {
            #expect(!archive.recoveryUnavailable(edited), "\(name)")
            let data = try await archive.savedData(edited), saved = try await streams(data)
            let polygonOnly = try await streams(try await archive.savedData(try PcbEdit.delta(polygon).apply(to: opened)))
            let reopened = try await PcbDocument(data: data, document: d).board
            #expect(PcbDocument.samePrimitives(reopened, edited.board, pourState: false) && reopened.components[u1]?.x == old.components[u1]!.x + 1_000_000, "\(name)")
            #expect(Self.outline(reopened, p0) == Self.outline(edited.board, p0) && reopened.tracks.count == old.tracks.count - 1, "\(name)")
            #expect(Set(saved.streams.keys) == Set(source.streams.keys), "\(name)")
            for (path, bytes) in saved.streams where path != "Tracks6/Data" {
                let want = polygonOnly.streams[path] == source.streams[path] ? moveOnly.streams[path] : polygonOnly.streams[path]
                #expect(moveOnly.streams[path] == source.streams[path] || polygonOnly.streams[path] == source.streams[path], "\(name) \(path) both")
                #expect(bytes == want, "\(name) \(path)")
            }
            var tracks = moveOnly.tracks
            tracks.remove(at: 1)
            #expect(saved.tracks == tracks && moveOnly.tracks != source.tracks, "\(name)")
        }
    }

    /// DF-1641: a deleted free track (Track 4) beside a component move saves in one move, alone and with a polygon move: the
    /// reopen has U1 moved and Track 4 gone (`PcbMoveStructuralTests` compares the bytes with two saves).
    @Test func aComponentMoveWithAnotherStructuralEditSaves() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.board(clean: true, polygons: [Self.outline], headers: true, maskEntry: false))
        let d = opened.board.document, u1 = ComponentID(d, 0)!, archive = PcbConstraintArchive(document: d)
        var polygon = try BoardDelta.polygonMoved(PolygonID(d, 0)!, by: 1_000_000, 0, in: opened.board)
        polygon.removed.insert(PrimitiveRef(.tracks, 4))
        for delta in [BoardDelta(removed: [PrimitiveRef(.tracks, 4)]), polygon] {
            let edited = try PcbEdit.move(delta, components: [u1], dx: 1_000_000, dy: 0).apply(to: opened)
            let reopened = try await PcbDocument(data: try await archive.savedData(edited), document: d).board
            #expect(PcbDocument.samePrimitives(reopened, edited.board, pourState: false) && reopened.components[u1]?.x == opened.board.components[u1]!.x + 1_000_000)
            #expect(reopened.tracks.count == edited.board.tracks.count && edited.board.tracks.count < opened.board.tracks.count)
        }
    }
}
