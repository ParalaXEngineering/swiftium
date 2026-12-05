import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// Pour R2d: the board editor's automatic repour (`PcbConstraintsModel.scheduleRepour`) on `simple`'s one pour, and the
/// Repour Selected / Repour All helpers.
@MainActor @Suite struct PcbRepourSchedulerTests {
    static let simple = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")

    private func opened(repours: Bool = true) async throws -> (project: ProjectSession, model: PcbConstraintsModel, editor: PcbEditingSession, pour: PolygonID, folder: URL) {
        guard FileManager.default.fileExists(atPath: Self.simple.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let (folder, file) = try pcbProject(Array(try Data(contentsOf: Self.simple)))
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let model = PcbConstraintsModel(path: file.path)
        model.repoursAfterEdits = { repours }
        model.start(project)
        let deadline = ContinuousClock.now + .seconds(60)
        while model.board == nil || model.editor == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let editor = try #require(model.editor)
        let pour = try #require(Array(await editor.state().board.polygons.ids).first)
        return (project, model, editor, pour, folder)
    }

    /// A track along the pour's first outline edge, through the model's queue (as a canvas placement).
    private func addTrack(_ model: PcbConstraintsModel, _ editor: PcbEditingSession, _ pour: PolygonID, dy: Int64 = 0) async throws {
        let state = await editor.state(), board = state.board, polygon = try #require(board.polygons[pour])
        let points = Array(board.shapeOutlines[polygon.outline]).prefix(2).map { SchematicPoint(x: $0.x, y: $0.y + dy) }
        let made = await model.commit(try BoardDelta.placing(.track, points: points, layer: polygon.layer), base: state.version, label: "Track")
        #expect(made != nil, "\(model.error ?? "")")
    }

    /// Holds every queued task after the first (the test's own edit) until `release()`: a run that ends early has its landing
    /// wait, so the stop under test always comes first and the generation guard is what drops it.
    @MainActor private final class LandingHold {
        private var starts = 0, released = false
        func install(on model: PcbConstraintsModel) {
            model.beforeEdit = { [self] in
                starts += 1
                guard starts > 1 else { return }
                while !released { try? await Task.sleep(for: .milliseconds(10)) }
            }
        }
        func release() { released = true }
    }

    @Test(.timeLimit(.minutes(8))) func anEditNextToAPourRepoursItInTheBackgroundAndOneUndoRevertsBoth() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().board
        try await addTrack(model, editor, pour)
        await model.settleRepour(within: .seconds(300))
        #expect(await model.repourPours().isEmpty, "repoured: off the badge")
        let state = await editor.state()
        #expect(state.undoCount == 1, "B joined the edit's step")
        #expect(!PcbDocument.samePrimitives(state.board, start))
        await model.undo()
        #expect(PcbDocument.samePrimitives(await editor.state().board, start), "one undo reverts the edit and its repour")
        await project.close()
    }

    /// pcb-rotate R2: the pour turned a quarter turn about its outline's centre (Rotate Selection's `PcbEdit.turn` with
    /// `BoardDelta.polygonTurned`, its pieces removed) is stale; the automatic run repours it into the "Rotate" step, and one undo
    /// restores the outline and its old pieces.
    @Test(.timeLimit(.minutes(8))) func aRotatedPourRepoursInTheBackground() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().board, outline = start.shapeOutlines[try #require(start.polygons[pour]).outline]
        let xs = outline.map(\.x), ys = outline.map(\.y)
        let centre = SchematicPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
        let made = await model.commit(label: "Rotate", edit: { board in
            .turn(try BoardDelta.polygonTurned(pour, quarterTurns: 1, about: centre, in: board), components: [], about: centre, degrees: 90)
        })
        #expect(made != nil, "\(model.error ?? "")")
        await model.settleRepour(within: .seconds(300))
        #expect(await model.repourPours().isEmpty, "repoured: off the badge")
        let state = await editor.state()
        #expect(state.undoCount == 1 && Array(state.board.shapeOutlines[state.board.polygons[pour]!.outline]) != Array(outline))
        await model.undo()
        #expect(PcbDocument.samePrimitives(await editor.state().board, start), "one undo reverts the turn and its repour")
        await project.close()
    }

    /// A second edit before the first run lands: the first lands nothing (it would have joined the first edit's step), the run
    /// on the second version lands into the second step.
    @Test(.timeLimit(.minutes(8))) func aNewerEditCancelsTheRunningRepour() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().board, polygon = try #require(start.polygons[pour])
        let ring = Array(start.shapeOutlines[polygon.outline]).prefix(2)
        func track(_ dy: Int64) throws -> BoardDelta { try BoardDelta.placing(.track, points: ring.map { SchematicPoint(x: $0.x, y: $0.y + dy) }, layer: polygon.layer) }
        let (one, two) = (try track(0), try track(10_000))
        // Both queued before the first runs: the first edit's run can only queue its landing after the second edit.
        let first = Task { await model.commit(label: "Track") { _ in one } }
        let second = Task { await model.commit(label: "Track") { _ in two } }
        let (made1, made2) = (await first.value, await second.value)
        #expect(made1 != nil && made2 != nil, "\(model.error ?? "")")
        await model.settleRepour(within: .seconds(300))
        #expect(await editor.state().undoCount == 2)
        #expect(await model.repourPours().isEmpty)
        await model.undo()
        #expect(await editor.state().undoCount == 1)
        #expect(await model.repourPours() == [pour], "the first edit's step holds no repour; redo stands: no automatic repour")
        await model.undo()
        #expect(PcbDocument.samePrimitives(await editor.state().board, start))
        await project.close()
    }

    /// Save's bound passed at once: the run is cancelled without being waited for and lands nothing, then or later.
    @Test(.timeLimit(.minutes(8))) func saveSBoundCancelsTheRunAndItLandsNothing() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let hold = LandingHold(); hold.install(on: model)
        try await addTrack(model, editor, pour)
        #expect(await model.settleRepour(within: .zero), "cancelled")
        hold.release()
        try await Task.sleep(for: .seconds(3))
        await model.drain()
        #expect(await model.repourPours() == [pour])
        #expect(await editor.state().undoCount == 1)
        await project.close()
    }

    /// A close lands nothing; a cancelled close asks again, and B joins the edit's step.
    @Test(.timeLimit(.minutes(8))) func aCloseLandsNothingAndACancelledCloseRepoursAgain() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let hold = LandingHold(); hold.install(on: model)
        try await addTrack(model, editor, pour)
        model.closing = true
        hold.release()
        try await Task.sleep(for: .seconds(3))
        await model.drain()
        #expect(await model.repourPours() == [pour])
        #expect(await editor.state().undoCount == 1)
        model.closing = false
        let deadline = ContinuousClock.now + .seconds(300)
        while await model.repourPours() == [pour], ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await model.repourPours().isEmpty, "repoured after the close stopped")
        #expect(await editor.state().undoCount == 1)
        await project.close()
    }

    /// The automatic run shows `repouring` while it rebuilds (the status bar's "Repouring...") and lowers it when it ends.
    @Test(.timeLimit(.minutes(8))) func theAutomaticRunRaisesRepouringAndLowersIt() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!model.repouring)
        try await addTrack(model, editor, pour)
        let deadline = ContinuousClock.now + .seconds(60)
        while !model.repouring, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.repouring)
        await model.settleRepour(within: .seconds(300))
        while model.repouring, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.repouring)
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func theSettingOffLeavesThePourUnpoured() async throws {
        let (project, model, editor, pour, folder) = try await opened(repours: false); defer { try? FileManager.default.removeItem(at: folder) }
        try await addTrack(model, editor, pour)
        await model.settleRepour(within: .seconds(300))
        #expect(await model.repourPours() == [pour])
        #expect(await editor.state().undoCount == 1)
        await project.close()
    }

    /// Repour All as its own "Repour" step: one undo leaves the edit, unpoured.
    @Test(.timeLimit(.minutes(8))) func repourAllIsAStepOfItsOwn() async throws {
        let (project, model, editor, pour, folder) = try await opened(repours: false); defer { try? FileManager.default.removeItem(at: folder) }
        try await addTrack(model, editor, pour)
        let edited = await editor.state().board
        #expect(!model.repouring)
        // Up from the call's synchronous start (the command flag), down once it ends.
        var ended = false
        let running = Task { await model.repour(pours: PcbConstraintsModel.allPours(in: edited)); ended = true }
        while !model.repouring, !ended { await Task.yield() }
        #expect(model.repouring)
        await running.value
        #expect(!model.repouring)
        #expect(model.repourMessage == "Repoured 1 pour", "\(model.error ?? "")")
        #expect(await editor.state().undoCount == 2)
        #expect(await model.repourPours().isEmpty)
        await model.undo()
        #expect(PcbDocument.samePrimitives(await editor.state().board, edited))
        await project.close()
    }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// DF-1542 (1): with the setting off, the Polygon modal's Repour after a drawn Done lands the drawn pieces: no rebuild.
    @Test(.timeLimit(.minutes(8))) func repourWithTheSettingOffLandsTheDrawnPreview() async throws {
        let (project, model, editor, pour, folder) = try await opened(repours: false); defer { try? FileManager.default.removeItem(at: folder) }
        let state = await editor.state(), board = state.board, document = board.document
        var row = try #require(board.polygons[pour])
        let flipped = row.pour.removeDead != true
        row.pour.removeDead = flipped
        let engine = try #require(await editor.pourEngine(at: state.version))
        guard case let .pieces(pieces) = engine.rebuild(pour) else { Issue.record("not rebuilt"); await project.close(); return }
        let edit = PcbPrimitiveEdit(.polygon(pour), ["Remove dead copper": flipped ? "Yes" : "No"], locale: Locale(identifier: "en_US_POSIX"))
        let made = await model.commit(edit, base: state.version, label: "Pour", preview: (pour, row, pieces))
        #expect(made != nil, "\(model.error ?? "")")
        #expect(await model.repourPours() == [pour], "setting off: stale until the command")
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        await model.repour(pours: [pour])
        #expect(WorkCount.count(.pourRebuilds, document) == 0, "\(PerfBaseline.work(document))")
        #expect(await model.repourPours().isEmpty)
        await project.close()
    }

    /// DF-1546 (1): a version the engine's advance refuses (a rule edit) has its pour engine built in the background without
    /// anyone asking (asking it then builds nothing); a version it advances to (a track far from the pour) warms nothing.
    @Test(.timeLimit(.minutes(8))) func aRuleEditWarmsThePourEngineAndAFarTrackDoesNot() async throws {
        let (project, model, editor, pour, folder) = try await opened(repours: false); defer { try? FileManager.default.removeItem(at: folder) }
        await model.pourEngineWarmed()
        let board = await editor.state().board, document = board.document, rule = try #require(board.rules.rules.first)
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        #expect(await model.apply([.ruleEnabled(PcbConstraintEdit.RuleRef(rule), !rule.enabled)], label: "Edit Rule"), "\(model.error ?? "")")
        await model.pourEngineWarmed()
        #expect(WorkCount.count(.scene, document) == 1, "the rule edit's engine is built: \(PerfBaseline.work(document))")
        WorkCount.reset(document)
        #expect(await editor.pourEngine(at: await editor.state().version) != nil)
        #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.drcLands, document) == 0, "already built: \(PerfBaseline.work(document))")
        try await addTrack(model, editor, pour, dy: 2_000_000_000)
        await model.pourEngineWarmed()
        #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.drcLands, document) == 0, "no engine asked: \(PerfBaseline.work(document))")
        await project.close()
    }

    /// DF-1541 (3): the Polygon modal's load asks the session's pour engine of its version in the background (here an advance
    /// from the rule-free open's: the far track's lands), so its first pour-setting preview finds it.
    @Test(.timeLimit(.minutes(8))) func aPolygonDraftLoadAsksThePourEngine() async throws {
        let (project, model, editor, pour, folder) = try await opened(repours: false); defer { try? FileManager.default.removeItem(at: folder) }
        await model.pourEngineWarmed()
        try await addTrack(model, editor, pour, dy: 2_000_000_000)
        await model.pourEngineWarmed()
        let document = await editor.state().board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        let made = PcbPropertiesDraft([.polygon(pour)], editor: model, unit: .mil, renderPour: { _, _ in nil })
        let draft = try #require(made)
        await draft.load()
        let deadline = ContinuousClock.now + .seconds(120)
        while WorkCount.count(.drcLands, document) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(WorkCount.count(.drcLands, document) > 0 && WorkCount.count(.scene, document) == 0, "advanced at load: \(PerfBaseline.work(document))")
        await project.close()
    }
    #endif

    /// DF-1420: an engine refusal (here a hatched fill with no grid) is declined with a sentence, and the decline survives a save:
    /// the next edit that does not name the pour does not ask the engine for it again (no new message).
    @Test(.timeLimit(.minutes(8))) func anEngineRefusalStaysDeclinedAfterASave() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let message = try await refuse(model, editor, pour)
        #expect(message.contains("not repoured") && message.contains("hatch style") && !message.contains("hatched("), "\(message)")
        #expect(await model.save(), "\(model.error ?? "")")
        // A track far from the pour: its edit names no pour, and the pour is still stale but declined.
        try await addTrack(model, editor, pour, dy: 2_000_000_000)
        await model.settleRepour(within: .seconds(300))
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.repourMessage == nil, "the engine was not asked again: \(model.repourMessage ?? "")")
        await project.close()
    }

    /// DF-1620 (a): a decline recorded after an undo across a save does not carry to the saved board Revert returns to (not a
    /// version of the declined board, nor its content read back): the automatic run repours the saved board's stale pour.
    @Test(.timeLimit(.minutes(8))) func aDeclineBeforeARevertDoesNotCarryToTheSavedBoard() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        var repours = false
        model.repoursAfterEdits = { repours }
        try await addTrack(model, editor, pour)
        #expect(await model.save(), "\(model.error ?? "")")  // a record appended: the save rebases; the pour stays stale
        #expect(await model.repourPours() == [pour])
        repours = true
        await model.undo()
        _ = try await refuse(model, editor, pour)
        _ = try await editor.discard()
        try await waitRepoured(model, pour)
        await project.close()
    }

    /// DF-1620 (b): another window's (or the CLI's) edits and save while the tab's follow loop is busy (here the main actor held):
    /// the tab's next version is the rebase of a board it never showed; the decline does not carry by ordinal and the automatic
    /// run repours the pour the new board makes stale.
    @Test(.timeLimit(.minutes(8))) func aDeclineDoesNotCarryToTheSaveOfAnotherBoard() async throws {
        let (project, model, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().board, solid = try #require(start.polygons[pour]), outline = Array(start.shapeOutlines[solid.outline])
        _ = try await refuse(model, editor, pour)
        func track(_ dy: Int64) throws -> BoardDelta {
            try BoardDelta.placing(.track, points: outline.prefix(2).map { SchematicPoint(x: $0.x, y: $0.y + dy) }, layer: solid.layer)
        }
        let (far, near) = (try track(2_000_000_000), try track(0))
        let unhatch = BoardDelta(changedPolygons: [pour.slot: BoardDelta.PolygonChange(solid, outline: outline)])
        let done = DispatchSemaphore(value: 0)
        let edits = Task.detached {
            defer { done.signal() }
            for (delta, label) in [(far, "Far"), (unhatch, "Solid"), (near, "Track")] {
                _ = try await editor.apply([.delta(delta)], base: await editor.state().version, label: label)
            }
            try await editor.save()
        }
        // The stream keeps the newest: the follow loop takes at most the far track (it names no pour) before the save's rebase.
        Self.block(done)
        try await edits.value
        try await waitRepoured(model, pour)
        await project.close()
    }

    /// The hatch refusal (a hatched pour with no track width: the engine refuses it) on the editor's current version; its status line.
    private func refuse(_ model: PcbConstraintsModel, _ editor: PcbEditingSession, _ pour: PolygonID) async throws -> String {
        let state = await editor.state(), board = state.board
        var hatched = try #require(board.polygons[pour])
        (hatched.hatchStyle, hatched.trackWidth) = ("45Degree", 0)
        let change = BoardDelta(changedPolygons: [pour.slot: BoardDelta.PolygonChange(hatched, outline: Array(board.shapeOutlines[hatched.outline]))])
        _ = try await editor.apply([.delta(change)], base: state.version, label: "Hatch")
        let deadline = ContinuousClock.now + .seconds(120)
        while model.repourMessage == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return try #require(model.repourMessage)
    }
    private func waitRepoured(_ model: PcbConstraintsModel, _ pour: PolygonID) async throws {
        let deadline = ContinuousClock.now + .seconds(120)
        while await model.repourPours() == [pour], ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await model.repourPours().isEmpty, "the pour was asked again, not skipped as declined")
    }
    private nonisolated static func block(_ done: DispatchSemaphore) { _ = done.wait(timeout: .now() + 120) }

    @Test func repourSelectedTakesAPieceAsItsPour() throws {
        let (board, pour) = Self.board()
        #expect(PcbConstraintsModel.pours([.polygon(pour)], in: board) == [pour])
        #expect(PcbConstraintsModel.pours([.primitive(board.document, PrimitiveRef(.tracks, 0))], in: board) == [pour], "a piece")
        #expect(PcbConstraintsModel.pours([.primitive(board.document, PrimitiveRef(.tracks, 1))], in: board) == [], "free copper")
        #expect(PcbConstraintsModel.allPours(in: board) == [pour])
        let refused = [PcbRepourOutcome(pour: pour, status: .refused(.engine(.splitPlane)), milliseconds: 0)]
        #expect(PcbConstraintsModel.repourSummary(refused, in: board, command: true) == "Repoured 0 pours; 1 not repoured (P: split planes are not repoured)")
        #expect(PcbConstraintsModel.refused(refused) == [pour.slot], "declined: skipped until an edit names it")
        #expect(PcbConstraintsModel.repourSummary([PcbRepourOutcome(pour: pour, status: .poured(pieces: 1), milliseconds: 0)], in: board, command: false) == nil)
    }

    /// A pour "P" with one piece (track 0) and one free track (track 1).
    static func board() -> (Board, PolygonID) {
        var board = Board()
        let outline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), ShapeVertex(x: 1_000_000, y: 0), ShapeVertex(x: 1_000_000, y: 1_000_000)])
        let layer = PcbLayer(0x0100_0001)
        let pour = board.polygons.append(Polygon(layer: layer, net: nil, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
        board.tracks.append(Track(header: PrimitiveHeader(layer: layer, polygon: pour), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
        board.tracks.append(Track(header: PrimitiveHeader(layer: layer), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
        return (board, pour)
    }
}
