import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumGeometry
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

#if DEBUG
/// Pour R3c: the editor's automatic repour and Repour Selected on corpus boards, through the calls the app makes
/// (`PcbConstraintsModel.commit` / `repour(pours:)`), timed from the edit's start to the landing and counted per document by
/// `WorkCount` against the `pcb-repour-after-via-move` and `pcb-repour-large` entries of `tools/perf-baseline.json`.
/// Corpus-gated: cancels when a board is absent.
@MainActor @Suite struct PcbRepourWorkTests {
    private let mil: Int64 = 10_000

    /// The board opened in a model (repour setting `repours`), its repour at open settled, counting from here on.
    private func opened(_ path: String, repours: Bool) async throws -> (project: ProjectSession, model: PcbConstraintsModel, editor: PcbEditingSession, document: DocumentID, folder: URL) {
        let source = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("\(path) absent under SWIFTIUM_CORPUS") }
        let (folder, file) = try pcbProject(Array(try Data(contentsOf: source)))
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let model = PcbConstraintsModel(path: file.path)
        model.repoursAfterEdits = { repours }
        model.start(project)
        let deadline = ContinuousClock.now + .seconds(120)
        // The stackup is set after the Layer Stack probe (a Board6 decode counted in the window otherwise).
        while model.board == nil || model.editor == nil || model.stackup == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let editor = try #require(model.editor)
        await model.settleRepour(within: .seconds(300))
        await model.drain()
        // Repour plan item 3: the version's pour engine, warmed in the background at open, is built before the measured edit.
        await model.pourEngineWarmed()
        let document = await editor.current.document.board.document
        return (project, model, editor, document, folder)
    }

    /// `body`'s wall time, ended when the repour it started has landed, and its counts (`work.`, and `background.` for the writer
    /// run the landing starts, untimed).
    private func measured(_ editor: PcbEditingSession, _ document: DocumentID, _ body: () async -> Void) async -> (elapsed: Duration, counts: [String: Int]) {
        WorkCount.track(document); WorkCount.track(editor.backgroundWork)
        let start = ContinuousClock.now
        await body()
        let elapsed = ContinuousClock.now - start
        await editor.awaitBackgroundWriter()
        var counts = PerfBaseline.work(document)
        counts.merge(PerfBaseline.work(editor.backgroundWork, prefix: "background."), uniquingKeysWith: +)
        WorkCount.untrack(document); WorkCount.untrack(editor.backgroundWork)
        return (elapsed, counts)
    }

    @Test(.timeLimit(.minutes(8))) func repourAfterAViaMove() async throws { try await HeavyTestGate.run { try await repourAfterAViaMoveBody() } }

    /// Einsy: one other-net via moved 10 mil inside `BOT GND large pour` (as `PcbPourTests.einsyRepourAfterAViaMoveSavesAndReopens`),
    /// committed through the model; the automatic repour rebuilds the pours the move names and lands them in the edit's step.
    /// A first 10 mil move (unmeasured) warms up; the second move of the same via is measured: each named pour rebuilt, then the
    /// later pours their copper reaches (the chain rule).
    private func repourAfterAViaMoveBody() async throws {
        let (project, model, editor, document, folder) = try await opened("einsy-rambo/design/Einsy_Rambo.PcbDoc", repours: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = await editor.state(), board = state.board
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.name == "BOT GND large pour" })
        let polygon = try #require(board.polygons[pour])
        let ring = board.shapeOutlines[polygon.outline].map { P64($0.x, $0.y) }
        let via = try #require(board.vias.ids.first { id in
            let v = board.vias[id]!
            return v.header.net != nil && v.header.net != polygon.net && PcbPour.contains([ring], P64(v.x, v.y)) && PcbPour.contains([ring], P64(v.x + 10 * mil, v.y))
        })
        let ref = PrimitiveRef(.vias, via.slot)
        func move(from board: Board) throws -> BoardDelta { BoardDelta(changed: [ref: BoardDelta.moved(try #require(BoardDelta.row(ref, in: board)), by: 10 * mil, 0)]) }
        let warmUp = await model.commit(try move(from: board), base: state.version, label: "Move")
        #expect(warmUp != nil, "\(model.error ?? "")")
        await model.settleRepour(within: .seconds(300))
        await model.drain()
        let second = await editor.state(), delta = try move(from: second.board)
        let named = PcbRepour.touched(try delta.applied(to: second.board).board, since: second.board)
        var made: VersionToken?
        // repour-opt I1: the move's own commit (its check reuses the landed pieces' records: the via alone is encoded),
        // counted before its repour lands (scenario `pcb-check-after-repour`).
        var commit: (elapsed: Duration, counts: [String: Int]) = (.zero, [:])
        let (elapsed, counts) = await measured(editor, document) {
            let start = ContinuousClock.now
            made = await model.commit(delta, base: second.version, label: "Move")
            commit = (ContinuousClock.now - start, ["work.check": WorkCount.count(.check, document), "work.checkEncodes": WorkCount.count(.checkEncodes, document)])
            await model.settleRepour(within: .seconds(300))
            await model.drain()
        }
        #expect(made != nil, "\(model.error ?? "")")
        #expect(await editor.state().undoCount == 2, "the repour joined the move's step")
        // Every named pour is rebuilt; their new copper may reach later pours (the chain rule), rebuilt in later rounds.
        #expect((counts["work.pourRebuilds"] ?? 0) >= named.count, "named \(named.count): \(counts)")
        PerfBaseline.check("pcb-repour-after-via-move", .background, elapsed, counts)
        PerfBaseline.check("pcb-check-after-repour", .interactive, commit.elapsed, commit.counts)
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func repourSelectedLarge() async throws { try await HeavyTestGate.run { try await repourSelectedLargeBody() } }

    /// TI: Repour Selected of `TOP-DGND 2` (the slowest corpus pour), the command's path (`PcbConstraintsModel.repour(pours:)`).
    private func repourSelectedLargeBody() async throws {
        let (project, model, editor, document, folder) = try await opened("ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc", repours: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = await editor.state().board
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.name == "TOP-DGND 2" })
        let (elapsed, counts) = await measured(editor, document) {
            await model.repour(pours: PcbConstraintsModel.pours([.polygon(pour)], in: board))
        }
        #expect(model.repourMessage == "Repoured 1 pour", "\(model.error ?? "")")
        #expect(await editor.state().undoCount == 1, "a Repour step of its own")
        // One rebuild and no scene: the warmed engine is reused, 0 full engine builds (the scene was the engine's, item 3).
        #expect(counts["work.pourRebuilds"] == 1 && counts["work.scene"] == 0, "\(counts)")
        PerfBaseline.check("pcb-repour-large", .background, elapsed, counts)
        await project.close()
    }
}
#endif
