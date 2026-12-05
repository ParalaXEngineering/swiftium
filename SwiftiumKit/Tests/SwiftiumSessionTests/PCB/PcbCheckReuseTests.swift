@testable import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

#if DEBUG
/// repour-opt I1: the commit check that reuses its last passing check's appended region records (`PcbDocument.checkWritable()`,
/// the opened board's `checkMemo`) answers exactly as the full check (`checkWritable(reusing: false)`) on an Einsy edit
/// sequence: repour, via move, track add, undo and an edit from the earlier version, repour of another pour, then refusals
/// after the repours and an edit whose later pieces change their SUBPOLYINDEX ordinal (no reuse for them). Corpus-gated.
@Suite struct PcbCheckReuseTests {
    private let mil: Int64 = 10_000

    /// `child` checked right after `parent` (whose passing check leaves the memo) gives the full check's answer: the same
    /// refusal text, or both pass. Returns the rows the reusing check encoded (`WorkCount.checkEncodes`) and its answer.
    @discardableResult
    private func agree(_ parent: PcbDocument, _ child: PcbDocument, _ step: String) throws -> (encoded: Int, answer: String) {
        #expect(try parent.checkWritable(), "\(step): the parent passes")
        let document = child.board.document
        WorkCount.track(document)
        let clock = ContinuousClock(), start = clock.now
        let reused = Result { try child.checkWritable() }
        let reusing = clock.now - start
        let encoded = WorkCount.count(.checkEncodes, document)
        WorkCount.untrack(document)
        let fullStart = clock.now
        let full = Result { try child.checkWritable(reusing: false) }
        let fullTime = clock.now - fullStart
        #expect("\(reused)" == "\(full)", "\(step)")
        print("CHECK-REUSE \(step) encoded=\(encoded) reusing=\(reusing) full=\(fullTime) \(reused)")
        return (encoded, "\(reused)")
    }

    /// The check that keeps unchanged body records when the contour pool only grew answers as the bodies' whole walk
    /// (`wholeBodyWalk`). Returns the answer.
    @discardableResult
    private func agreesWithWholeBodyWalk(_ document: PcbDocument, _ step: String) -> String {
        let rowwise = Result { try document.checkWritable(reusing: false) }
        let whole = Result { try document.checkWritable(reusing: false, wholeBodyWalk: true) }
        #expect("\(rowwise)" == "\(whole)", "\(step)")
        print("CHECK-BODIES \(step) \(rowwise)")
        return "\(rowwise)"
    }

    private func landed(_ editor: PcbEditingSession, _ pour: PolygonID) async throws -> PcbDocument {
        let run = try await editor.repour([pour], at: await editor.state().version)
        guard case .poured = try #require(run.outcomes.first).status else { throw CommandError.refused(reason: "\(run.outcomes)") }
        guard case .landed = try await editor.land(run, joining: false) else { throw CommandError.refused(reason: "not landed") }
        return await editor.state().document
    }

    @Test(.timeLimit(.minutes(8))) func reusingCheckAnswersAsTheFullCheck() async throws { try await HeavyTestGate.run { try await body() } }

    @MainActor private func body() async throws {
        let source = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PcbDoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Einsy absent under SWIFTIUM_CORPUS") }
        let folder = Corpus.package.appending(path: ".build/pcb-check-reuse-tests/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbRepourCorpus.copy(source, to: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.state().document, board = opened.board
        func pour(_ name: String) throws -> PolygonID { try #require(board.polygons.ids.first { board.polygons[$0]?.name == name }) }
        let bottom = try pour("BOT GND large pour"), top = try pour("Top GND large pour")

        // Repour: every piece appended, nothing to reuse yet.
        let poured = try await landed(editor, bottom)
        try agree(opened, poured, "repour")

        // The pools grew, every body unchanged (kept rowwise) or one changed: the bodies' whole walk answers the same.
        #expect(poured.board.contours.count > opened.board.contours.count)
        #expect(agreesWithWholeBodyWalk(poured, "pool growth") == "success(true)")
        let body = try #require(poured.board.bodies.ids.first { _ in true })
        var raised = poured, lifted = try #require(raised.board.bodies[body])
        lifted.standoffHeight += mil
        try raised.board.bodies.update(body, to: lifted)
        agreesWithWholeBodyWalk(raised, "body height after pool growth")
        var reshaped = poured, outlined = try #require(reshaped.board.bodies[body])
        let corners = Array(reshaped.board.contours[outlined.contours.lowerBound])  // mirrored below: other points
        outlined.contours = reshaped.board.contours.append(corners.map { ContourPoint(x: $0.y, y: $0.x) })..<UInt32(reshaped.board.contours.count)
        try reshaped.board.bodies.update(body, to: outlined)
        #expect(agreesWithWholeBodyWalk(reshaped, "body outline after pool growth").contains("body outline change has no checked dependency plan"))

        // A via of another net moved 10 mil: only the via is encoded, every piece reused.
        let polygon = try #require(board.polygons[bottom]), ring = Array(board.shapeOutlines[polygon.outline])
        let via = try #require(board.vias.ids.first { board.vias[$0]!.header.net.map { $0 != polygon.net } ?? false })
        let ref = PrimitiveRef(.vias, via.slot)
        let move = BoardDelta(changed: [ref: BoardDelta.moved(try #require(BoardDelta.row(ref, in: poured.board)), by: 10 * mil, 0)])
        _ = try await editor.apply([.delta(move)], base: await editor.state().version, label: "Move")
        let moved = await editor.state().document
        let viaMove = try agree(poured, moved, "via move")
        #expect(viaMove.encoded == 1, "the via alone")

        // A track added: the via and the track.
        func track(_ dx: Int64) async throws -> PcbDocument {
            let points = [SchematicPoint(x: ring[0].x + dx, y: ring[0].y), SchematicPoint(x: ring[0].x + dx + 50 * mil, y: ring[0].y)]
            _ = try await editor.apply([.delta(BoardDelta.placing(.track, points: points, layer: polygon.layer))], base: await editor.state().version, label: "Track")
            return await editor.state().document
        }
        let tracked = try await track(0)
        #expect(try agree(moved, tracked, "track add").encoded == 2)

        // Undo back to the moved version (checked after the tracked one), then an edit from it.
        _ = try await editor.undo()
        let undone = await editor.state().document
        try agree(tracked, undone, "undo")
        let edited = try await track(100 * mil)
        try agree(undone, edited, "edit after undo")

        // Repour of another pour: the first pour's pieces reused, the new ones encoded.
        let second = try await landed(editor, top)
        let other = try agree(edited, second, "repour of another pour")
        #expect(other.encoded < second.board.regions.count, "the first pour's pieces reused")

        // Refusals after the repours. The pieces appended since the open, by pour, in slot order.
        let appended = (0..<second.board.regions.slotCount).filter { second.board.regions.isLive($0) && !opened.board.regions.isLive($0) }
        let pieces = appended.filter { second.board.regions.columns.row(at: $0, document: second.board.document).header.polygon == bottom }
        #expect(pieces.count >= 2)
        let first = try #require(RegionID(second.board.document, UInt32(pieces[0])))
        // The twin rule: a piece removed from Regions6 only.
        var twin = second
        try twin.board.regions.remove(first)
        #expect(try agree(second, twin, "twin rule").answer.contains("Regions6 and ShapeBasedRegions6 tables do not hold the same regions"))
        // An invalid contour reference on an appended piece.
        var broken = second
        var row = try #require(broken.board.regions[first])
        row.contours = UInt32(broken.board.contours.count)..<UInt32(broken.board.contours.count + 1)
        try broken.board.regions.update(first, to: row)
        #expect(try agree(second, broken, "invalid contour reference").answer.contains("invalid region contour reference"))

        // No reuse where an input beyond the row changed: the pour's first piece removed (both twins), so each later piece of
        // that pour takes another SUBPOLYINDEX and is encoded again (twice: Regions6 and ShapeBasedRegions6).
        var renumbered = second
        try renumbered.board.regions.remove(first)
        try renumbered.board.shapeBasedRegions.remove(try #require(ShapeBasedRegionID(second.board.document, first.slot)))
        let ordinals = try agree(second, renumbered, "ordinal change")
        #expect(ordinals.answer == "success(true)")
        #expect(ordinals.encoded >= 2 * (pieces.count - 1), "the later pieces re-encoded")
        await project.close()
    }
}
#endif
