import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// A corpus board with a pour and a track of its layer inside the pour's outline box, for the repour tests.
enum PcbRepourCorpus {
    static let boards = ["urukul/design/PCB/Urukul.PcbDoc", "einsy-rambo/design/Einsy_Rambo.PcbDoc", "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc",
                         "oak-dm3370-rae/design/PCB/DM3370.PcbDoc", "goomba-sb0041b/design/SB0041B.PCBDOC", "bunny-brain/design/bunny_brain_D.PCBdoc"]
    static let posix = Locale(identifier: "en_US_POSIX")

    /// The first board of `boards` with a live pour, and a track on its layer, not one of its pieces, whose box meets the pour's.
    static func find() async throws -> (source: URL, track: UInt32, pourName: String)? {
        for path in boards {
            let source = Corpus.root.appending(path: path)
            guard FileManager.default.fileExists(atPath: source.path), let board = try? await PcbDocument(contentsOf: source).board else { continue }
            let header = board.tracks.header, reader = PrimitiveBounds.reader(.tracks, of: board)
            for id in board.polygons.ids {
                guard let pour = board.polygons[id], !pour.shelved else { continue }
                var box = BoundingBox.empty
                for v in board.shapeOutlines[pour.outline] { box.formUnion(BoundingBox(minX: v.x, minY: v.y, maxX: v.x, maxY: v.y)) }
                guard !box.isEmpty else { continue }
                for s in 0..<board.tracks.slotCount where board.tracks.isLive(s) && header.layer[s] == pour.layer && header.polygon[s] == .max && reader(s).intersects(box) {
                    return (source, UInt32(s), PcbRepour.name(id, in: board))
                }
            }
        }
        return nil
    }

    /// A copy of `source` in a folder of its own (samples are read-only).
    static func copy(_ source: URL, to folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        return file
    }
}

@Suite struct PcbRepourTests {
    private func folder() -> URL { Corpus.package.appending(path: ".build/pcb-repour-tests/" + UUID().uuidString) }

    @Test(.timeLimit(.minutes(8))) func aTrackEditedNextToAPourListsIt() async throws {
        guard let found = try await PcbRepourCorpus.find() else { try Test.cancel("no corpus board with a pour and a track in it") }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbRepourCorpus.copy(found.source, to: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        #expect(await editor.needsRepour().isEmpty, "none before the edit")
        #expect(await editor.repourNames().isEmpty)
        let state = await editor.state(), ref = try #require(ObjectRef("Track(\(found.track))", document: state.board.document))
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit([ref], ["Width": "37.25mil"], unit: .mil, locale: PcbRepourCorpus.posix))], base: state.version, label: "Width")
        #expect(await !editor.needsRepour().isEmpty)
        #expect(await editor.repourNames().contains(found.pourName))
        _ = try await editor.undo()
        #expect(await editor.needsRepour().isEmpty, "undo back to clean")
        await project.close()
    }

    // MARK: - Pour R2c: repour, land, rebase

    static let simple = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")

    /// `simple` (or `data`) copied and opened as an editing session, with its one pour.
    private func opened(_ data: Data? = nil) async throws -> (project: ProjectSession, editor: PcbEditingSession, pour: PolygonID, folder: URL) {
        guard FileManager.default.fileExists(atPath: Self.simple.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try (data ?? Data(contentsOf: Self.simple)).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let pour = try #require(Array(await editor.state().document.board.polygons.ids).first)
        return (project, editor, pour, folder)
    }

    /// A track on the pour's layer along its first outline edge (`near`), or 2000 mil right of its outline (not near).
    private func addTrack(_ editor: PcbEditingSession, _ pour: PolygonID, near: Bool) async throws -> VersionToken {
        let state = await editor.state(), board = state.document.board, polygon = try #require(board.polygons[pour])
        let ring = Array(board.shapeOutlines[polygon.outline]), shift: Int64 = near ? 0 : (ring.map(\.x).max()! - ring.map(\.x).min()!) + 20_000_000
        let points = ring.prefix(2).map { SchematicPoint(x: $0.x + shift, y: $0.y) }
        return try await editor.apply([.delta(BoardDelta.placing(.track, points: points, layer: polygon.layer))], base: state.version, label: "Track").version
    }

    @Test(.timeLimit(.minutes(8))) func aRepourJoinsTheEditsUndoStepAndLeavesTheBadge() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().document.board
        let edited = try await addTrack(editor, pour, near: true)
        #expect(await editor.needsRepour() == [pour])
        let run = try await editor.repour([pour], at: edited)
        guard case .poured = try #require(run.outcomes.first).status else { Issue.record("\(run.outcomes)"); await project.close(); return }
        guard case let .landed(version, chained) = try await editor.land(run) else { Issue.record("not landed"); await project.close(); return }
        #expect(chained.isEmpty && version != edited)
        #expect(await editor.state().undoCount == 1, "B joined the edit's step")
        #expect(await editor.needsRepour().isEmpty, "repoured: off the badge")
        let poured = await editor.state().document.board
        _ = try await editor.undo()
        #expect(PcbDocument.samePrimitives(await editor.state().document.board, start), "one undo reverts the edit and its repour")
        _ = try await editor.redo()
        #expect(PcbDocument.samePrimitives(await editor.state().document.board, poured), "one redo replays both")
        #expect(await editor.needsRepour().isEmpty, "the repoured set came back with the version")
        _ = try await addTrack(editor, pour, near: true)
        #expect(await editor.needsRepour() == [pour], "a later delta names it again")
        await project.close()
    }

    /// I2: a rebuild equal to the stored pieces lands no rows but still clears the badge. A track edit next to the pour lands rows;
    /// a second identical track leaves the copper as it was, so its repour adds and removes nothing and still lands.
    @Test(.timeLimit(.minutes(8))) func anIdenticalRebuildLandsNoRowsAndClearsTheBadge() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await editor.repour([pour], at: addTrack(editor, pour, near: true))
        guard case .poured = try #require(first.outcomes.first).status else { Issue.record("\(first.outcomes)"); await project.close(); return }
        #expect(!first.delta.added.isEmpty, "a real edit lands rows")
        guard case .landed = try await editor.land(first) else { Issue.record("not landed"); await project.close(); return }
        let landed = await editor.state().document.board
        let edited = try await addTrack(editor, pour, near: true)
        #expect(await editor.needsRepour() == [pour])
        let run = try await editor.repour([pour], at: edited)
        #expect(run.delta.added.isEmpty && run.delta.removed.isEmpty && run.pours == [pour.slot], "identical: no rows, the pour named")
        guard case .landed = try await editor.land(run) else { Issue.record("not landed"); await project.close(); return }
        #expect(await editor.needsRepour().isEmpty, "the badge cleared")
        let after = await editor.state().document.board
        #expect(after.regions.columns == landed.regions.columns, "every region row as the first landing left it")
        await project.close()
    }

    /// Pour-fields P1: a pour setting edit (Remove dead copper) lists the pour (`needsRepour`); its repour rebuilds it once and
    /// joins the edit's step, so one undo restores the old setting and the old copper. On `simple`, saved and reopened as edited.
    @Test(.timeLimit(.minutes(8))) func aPourSettingEditRepoursThePourInItsUndoStep() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().document.board, document = start.document
        let flipped = start.polygons[pour]?.pour.removeDead == true ? "No" : "Yes"
        let edit = PcbPrimitiveEdit(.polygon(pour), ["Remove dead copper": flipped], locale: Locale(identifier: "en_US_POSIX"))
        let edited = try await editor.apply([.primitive(edit)], base: await editor.current.token).version
        #expect(await editor.needsRepour() == [pour])
        #if DEBUG
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        let run = try await editor.repour([pour], at: edited)
        #if DEBUG
        #expect(PerfBaseline.work(document)["work.pourRebuilds"] == 1, "\(PerfBaseline.work(document))")
        #endif
        guard case .poured = try #require(run.outcomes.first).status else { Issue.record("\(run.outcomes)"); await project.close(); return }
        guard case .landed = try await editor.land(run) else { Issue.record("not landed"); await project.close(); return }
        #expect(await editor.state().undoCount == 1, "the repour joined the edit's step")
        #expect(await editor.needsRepour().isEmpty)
        let saved = folder.appending(path: "Saved.PcbDoc")
        try await editor.save(to: saved)
        let reopened = try await PcbDocument(data: Data(contentsOf: saved)).board
        #expect(reopened.polygons[PolygonID(reopened.document, pour.slot)!]?.pour.removeDead == (flipped == "Yes"))
        _ = try await editor.undo()
        let undone = await editor.state().document.board
        #expect(PcbDocument.samePrimitives(undone, start) && undone.polygons[pour] == start.polygons[pour], "one undo restores the setting and the copper")
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func aStaleRepourLandsOnlyWhenNoDeltaSinceNamesThePour() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let stamp = try await addTrack(editor, pour, near: true)
        let run = try await editor.repour([pour], at: stamp)
        let far = try await addTrack(editor, pour, near: false)
        guard case let .landed(version, _) = try await editor.land(run) else { Issue.record("an unrelated edit refused B"); await project.close(); return }
        #expect(version != far)
        #expect(await editor.needsRepour().isEmpty)
        let again = try await editor.repour([pour], at: version)
        _ = try await addTrack(editor, pour, near: true)
        #expect(try await editor.land(again) == .stale([pour]), "B never lands on copper it did not see")
        await project.close()
    }

    /// An undo between the stamp and the landing: B would join a step it did not start from and drop the redo, so it is refused
    /// (`undone`), nothing published, the redo intact. Once redone (no redo left), the top step's result is the live board again
    /// and B, built on the same content, joins it.
    @Test(.timeLimit(.minutes(8))) func aRepourAfterAnUndoDoesNotLand() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let run = try await editor.repour([pour], at: edited)
        let undone = try await editor.undo().version
        #expect(try await editor.land(run) == .undone)
        let state = await editor.state()
        #expect(state.version == undone && state.redoCount == 1 && state.undoCount == 0)
        _ = try await editor.redo()
        #expect(await editor.needsRepour() == [pour], "the redo replays the edit, still unpoured")
        guard case .landed = try await editor.land(run) else { Issue.record("not landed after the redo"); await project.close(); return }
        #expect(await editor.state().undoCount == 1)
        #expect(await editor.needsRepour().isEmpty)
        await project.close()
    }

    /// R2c verifier Lows (pour R2d): an edit far from the pour undone before B lands leaves a redo, so B is refused `.undone`; the
    /// fixpoint then reports the pour not landed (cancelled), never poured.
    @Test(.timeLimit(.minutes(8))) func undoingAFarEditBeforeTheLandingIsUndone() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let run = try await editor.repour([pour], at: edited)
        _ = try await addTrack(editor, pour, near: false)
        _ = try await editor.undo()
        #expect(try await editor.land(run) == .undone)
        #expect(await editor.state().redoCount == 1)
        let outcomes = try await editor.repourSettling([pour])
        #expect(outcomes.map(\.status) == [.cancelled], "rebuilt but not landed")
        #expect(await editor.needsRepour() == [pour])
        await project.close()
    }

    /// R2c verifier Low (pour R2d): a stale landing names all of B's pours (B is dropped whole), so the fixpoint retries both, not
    /// only the one the delta since names. A corpus board: a track next to a pour, and another pour.
    @Test(.timeLimit(.minutes(8))) func aStaleLandingNamesEveryPourOfB() async throws {
        guard let found = try await PcbRepourCorpus.find() else { try Test.cancel("no corpus board with a pour and a track in it") }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbRepourCorpus.copy(found.source, to: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), board = state.board, ref = try #require(ObjectRef("Track(\(found.track))", document: board.document))
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit([ref], ["Width": "37.25mil"], unit: .mil, locale: PcbRepourCorpus.posix))], base: state.version, label: "Width")
        let touched = PcbRepour.touched(await editor.state().board, since: board)
        let near = try #require(touched.first)
        let other = try #require(board.polygons.ids.first { !touched.contains($0) && board.polygons[$0]?.shelved == false })
        // B stamped before the edit, repouring both (its delta is not reached: the rebase refuses first).
        let run = PcbRepourRun(version: state.version, board: board, delta: BoardDelta(), pours: [near.slot, other.slot], outcomes: [])
        #expect(try await editor.land(run) == .stale(board.polygons.ids.filter { $0 == near || $0 == other }))
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func aCancelledRepourLeavesTheBoardUnchanged() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let task = Task { try await editor.repourSettling([pour]) }
        task.cancel()
        _ = try await task.value
        #expect(await editor.state().version == edited)
        #expect(await editor.needsRepour() == [pour])
        await project.close()
    }

    /// No trust guard (owner decision 2026-11-21): `simple` saved with its pour's pieces replaced by one small triangle; reopened,
    /// its rebuild is far from that stored copper, and the repour still rebuilds it with Swiftium's engine.
    @Test(.timeLimit(.minutes(8))) func aPourFarFromItsStoredCopperIsRepoured() async throws {
        guard FileManager.default.fileExists(atPath: Self.simple.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        var document = try await PcbDocument(contentsOf: Self.simple)
        let board = document.board, pour = try #require(Array(board.polygons.ids).first)
        let engine = PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)),
                             oracle: PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: document.preview3DParameters().outline)
        guard case let .pieces(pieces) = engine.rebuild(pour) else { Issue.record("not rebuilt"); return }
        let ring = pieces[0].outer, n = ring.count
        var triangle = pieces[0]; triangle.outer = [ring[0], ring[n / 3], ring[2 * n / 3]]; triangle.holes = []
        document.board = try #require(PcbPour.delta(pour, pieces: [triangle], on: board)).applied(to: board).board
        let (project, editor, reopened, folder) = try await opened(try document.verifiedPreservingData()); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, reopened, near: true)
        let run = try await editor.repour([reopened], at: edited)
        guard case .poured = try #require(run.outcomes.first).status else { Issue.record("\(run.outcomes)"); await project.close(); return }
        #expect(run.pours == [reopened.slot] && !run.delta.isEmpty)
        await project.close()
    }

    // MARK: - DF-1420: shared flight, early refusals, sentences

    @Test func everyRefusalReasonHasASentenceNotTheCaseText() {
        let reasons: [PcbPour.Reason] = [.notLive, .notSignalLayer, .splitPlane, .shelved, .hatched("45Degree"), .outline, .unmodelledRule("Connect"), .geometry]
        for reason in reasons {
            #expect(!reason.sentence.isEmpty && reason.sentence != "\(reason)" && !reason.sentence.contains("hatched(") && !reason.sentence.contains("unmodelledRule("), "\(reason)")
        }
    }

    /// Two windows asking for the same pours of one version get one run: equal outcomes, one engine, one rebuild.
    @Test(.timeLimit(.minutes(8))) func concurrentRepoursOfTheSamePoursShareOneRun() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        #if DEBUG
        let document = await editor.state().document.board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        async let first = editor.repour([pour], at: edited), second = editor.repour([pour], at: edited)
        let (a, b) = try await (first, second)
        #expect(a.outcomes == b.outcomes && a.pours == b.pours && a.pours == [pour.slot])
        guard case .poured = try #require(a.outcomes.first).status else { Issue.record("\(a.outcomes)"); await project.close(); return }
        #if DEBUG
        #expect(WorkCount.count(.pourRebuilds, document) == 1 && WorkCount.count(.scene, document) == 1, "\(PerfBaseline.work(document))")
        #endif
        await project.close()
    }

    /// A run stops only when no caller waits for it: one of two cancelled leaves the other poured; both cancelled leave no flight behind.
    @Test(.timeLimit(.minutes(8))) func aSharedRunStopsOnlyWhenEveryWaiterIsCancelled() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let kept = Task { try? await editor.repour([pour], at: edited) }, dropped = Task { try? await editor.repour([pour], at: edited) }
        dropped.cancel()
        guard case .poured = try #require(await kept.value?.outcomes.first).status else { Issue.record("kept waiter not poured"); await project.close(); return }
        let one = Task { try? await editor.repour([pour], at: edited) }, two = Task { try? await editor.repour([pour], at: edited) }
        one.cancel(); two.cancel()
        _ = await (one.value, two.value)
        guard case .poured = try #require(try await editor.repour([pour], at: edited).outcomes.first).status else { Issue.record("a later call did not rerun"); await project.close(); return }
        await project.close()
    }

    /// A pour whose row alone refuses it never builds an engine: refused with its reason, no scene.
    @Test(.timeLimit(.minutes(8))) func aPourRefusedByItsRowBuildsNoEngine() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let state = await editor.state(), board = state.document.board
        var hatched = try #require(board.polygons[pour])
        (hatched.hatchStyle, hatched.trackWidth) = ("45Degree", 0)  // a hatched pour with no track width: the row alone refuses it
        let change = BoardDelta(changedPolygons: [pour.slot: BoardDelta.PolygonChange(hatched, outline: Array(board.shapeOutlines[hatched.outline]))])
        let edited = try await editor.apply([.delta(change)], base: state.version, label: "Hatch").version
        let row = try #require(await editor.state().document.board.polygons[pour])
        let reason = try #require(PcbPour.refusal(of: row), "the edit leaves a pour the row alone refuses: \(row.hatchStyle) \(row.trackWidth) \(String(describing: row.pour.gridSize))")
        #if DEBUG
        let document = await editor.state().document.board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        let run = try await editor.repour([pour], at: edited)
        #expect(run.outcomes == [PcbRepourOutcome(pour: pour, status: .refused(.engine(reason)), milliseconds: 0)] && run.pours.isEmpty)
        if case .hatched = reason {} else { Issue.record("expected hatched, got \(reason)") }
        #if DEBUG
        #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.pourRebuilds, document) == 0, "\(PerfBaseline.work(document))")
        #endif
        await project.close()
    }

    // MARK: - drc-final G1: the pour state (`Polygon.pourStale`)

    /// The generated polygon fixture (`PcbPolygonEditTests`, polygon 0 a 200 x 100 mil rectangle owning Track(1) and Region(2))
    /// stored solid, with `tail` appended to polygon 0's record, opened as an editing session.
    private func openedFixture(_ tail: String = "") async throws -> (project: ProjectSession, editor: PcbEditingSession, pour: PolygonID, folder: URL, file: URL) {
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        var polygons = PcbPolygonEditTests.polygons
        polygons[0] += "|HATCHSTYLE=Solid" + tail  // a solid pour (the fixture's stores no fill: `PcbPour.refusal(of:)`)
        try PcbPolygonEditTests.fixture(polygons: polygons).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        return (project, editor, PolygonID(await editor.state().board.document, 0)!, folder, file)
    }

    /// UnpouredPolygon on `board` (one rule, All): the polygon slots it reports.
    private func modified(_ board: Board) -> [UInt32] {
        var r = PcbRules.Rule(index: 1, kind: "UnpouredPolygon", category: .init(kind: "UnpouredPolygon"), name: "Poly", enabled: true, priority: 1,
                              comment: "", scope1: "All", scope2: "All", constraints: [], raw: [])
        r.native = [.init(key: "RULEKIND", value: "UnpouredPolygon", type: .text)]
        return PcbRuleCheck.run(board, scene: PCBScene(board), rules: [r]).results[0].violations.compactMap(\.key.polygon)
    }

    /// One prepared region piece (`x0`...`x1`, 10...90 mil) of `pour` on the live version, repoured and landed as its own step.
    private func repoured(_ editor: PcbEditingSession, _ pour: PolygonID, x0: Int64, x1: Int64) async throws -> PcbRepourLanding {
        let state = await editor.state(), mil: Int64 = 10_000
        let piece = PcbPour.Piece(outer: [SIMD2(x0 * mil, 10 * mil), SIMD2(x1 * mil, 10 * mil), SIMD2(x1 * mil, 90 * mil), SIMD2(x0 * mil, 90 * mil)], holes: [])
        let prepared = PcbRepourPrepared(version: state.version, pour: pour, polygon: try #require(state.board.polygons[pour]), pieces: [piece])
        let run = try await editor.repour([pour], at: state.version, prepared: prepared)
        #expect(run.pours == [pour.slot] && !run.delta.isEmpty, "\(run.outcomes)")
        return try await editor.land(run, joining: false)
    }

    /// F1 (via2: COPPERINVALIDATE=TRUE on a poured pour, Modified Polygon in Altium): the stale record is one UnpouredPolygon
    /// violation; a Swiftium repour clears it in the session (dirty, the live board clean), the save stores the record poured
    /// (POURED=TRUE, COPPERINVALID=FALSE, COPPERINVALIDATE=FALSE where stored, every other byte as stored) and the reopen reads clean.
    @Test(.timeLimit(.minutes(8))) func aRepourClearsAStaleRecordAndTheSaveStoresItPoured() async throws {
        for (stored, saved) in [("|POURED=TRUE|COPPERINVALID=FALSE|COPPERINVALIDATE=TRUE", "|POURED=TRUE|COPPERINVALID=FALSE|COPPERINVALIDATE=FALSE"),
                                ("|POURED=F|COPPERINVALID=TRUE", "|POURED=T|COPPERINVALID=FALSE")] {
            let (project, editor, pour, folder, _) = try await openedFixture(stored); defer { try? FileManager.default.removeItem(at: folder) }
            let opened = await editor.state().document
            #expect(opened.board.polygons[pour]?.pourStale == true && modified(opened.board) == [0], "\(stored)")
            guard case .landed = try await repoured(editor, pour, x0: 10, x1: 190) else { Issue.record("\(stored): not landed"); await project.close(); continue }
            let live = await editor.state()
            #expect(live.board.polygons[pour]?.pourStale == false && modified(live.board).isEmpty && live.dirty, "\(stored)")
            let copy = folder.appending(path: "Saved.PcbDoc")
            try await editor.save(to: copy)
            let reopened = try await PcbDocument(data: Data(contentsOf: copy))
            #expect(reopened.board.polygons[PolygonID(reopened.board.document, 0)!]?.pourStale == false && modified(reopened.board).isEmpty, "\(stored)")
            let before = PcbPolygonEditTests.records(opened, "Polygons6/Data"), after = PcbPolygonEditTests.records(reopened, "Polygons6/Data")
            func text(_ d: Data) -> String { String(String(decoding: d, as: UTF8.self).drop { $0 != "|" }) }
            #expect(text(after[0]) == text(before[0]).replacingOccurrences(of: stored, with: saved) && Array(after.dropFirst()) == Array(before.dropFirst()), "\(text(after[0]))")
            await project.close()
        }
    }

    /// L2: a poured pour moved in the session is stale (`BoardDelta.applied`): UnpouredPolygon lists it and the copper counts it
    /// unpoured (the copper kinds partial) until its repour lands; a pour empty at open with no state key stays clean.
    @Test(.timeLimit(.minutes(8))) func aMovedPourIsModifiedUntilItsRepour() async throws {
        let (project, editor, pour, folder, _) = try await openedFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let opened = await editor.state(), old = opened.board
        #expect(modified(old).isEmpty && PcbCopper(old, scene: PCBScene(old)).unpoured == 0, "poured, and empty pours, clean at open")
        _ = try await editor.apply([PcbEdit.delta(try BoardDelta.polygonMoved(pour, by: 1_000_000, 0, in: old))], base: opened.version, label: "Move")
        let moved = await editor.state().board
        #expect(moved.polygons[pour]?.pourStale == true && modified(moved) == [0] && PcbCopper(moved, scene: PCBScene(moved)).unpoured == 1)
        guard case .landed = try await repoured(editor, pour, x0: 110, x1: 290) else { Issue.record("not landed"); await project.close(); return }
        let poured = await editor.state().board
        #expect(poured.polygons[pour]?.pourStale == false && modified(poured).isEmpty && PcbCopper(poured, scene: PCBScene(poured)).unpoured == 0)
        await project.close()
    }

    // MARK: - DF-1542: prepared pieces

    /// One small triangle of `pour`'s rebuild (not what is stored: it lands rows), as the Polygon modal's drawn preview.
    private func triangle(_ editor: PcbEditingSession, _ pour: PolygonID, at version: VersionToken) async throws -> [PcbPour.Piece] {
        let engine = try #require(await editor.pourEngine(at: version))
        guard case let .pieces(pieces) = engine.rebuild(pour), var piece = pieces.first else { try Test.cancel("pour not rebuilt") }
        let ring = piece.outer, n = ring.count
        piece.outer = [ring[0], ring[n / 3], ring[2 * n / 3]]; piece.holes = []
        return [piece]
    }

    /// A prepared pour takes its pieces at 0 ms and builds nothing; the other pour of the run is rebuilt; one delta carries both.
    @Test(.timeLimit(.minutes(8))) func aPreparedPourIsLandedWithoutARebuildAndTheRestIsRebuiltInTheSameRun() async throws {
        guard let found = try await PcbRepourCorpus.find() else { try Test.cancel("no corpus board with a pour and a track in it") }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbRepourCorpus.copy(found.source, to: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state(), board = state.board
        let live = board.polygons.ids.filter { board.polygons[$0].map { !$0.shelved && PcbPour.refusal(of: $0) == nil } == true }
        guard live.count >= 2 else { try Test.cancel("no corpus board with two rebuildable pours") }
        let (drawn, other) = (live[0], live[1])
        let pieces = try await triangle(editor, drawn, at: state.version)
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        let prepared = PcbRepourPrepared(version: state.version, pour: drawn, polygon: try #require(board.polygons[drawn]), pieces: pieces)
        let run = try await editor.repour([drawn, other], at: state.version, prepared: prepared)
        let byPour = Dictionary(uniqueKeysWithValues: run.outcomes.map { ($0.pour, $0) })
        #expect(byPour[drawn] == PcbRepourOutcome(pour: drawn, status: .poured(pieces: 1), milliseconds: 0))
        #expect(run.pours.contains(drawn.slot) && !run.delta.isEmpty, "the drawn pieces are in the delta")
        #if DEBUG
        #expect(WorkCount.count(.pourRebuilds, document) == 1, "only the other pour is rebuilt: \(PerfBaseline.work(document))")
        #endif
        // A prepared pour alone builds no engine at all.
        #if DEBUG
        WorkCount.reset(document)
        #endif
        _ = try await editor.repour([drawn], at: state.version, prepared: prepared)
        #if DEBUG
        #expect(WorkCount.count(.pourRebuilds, document) == 0, "\(PerfBaseline.work(document))")
        #endif
        await project.close()
    }

    /// A prepared pour whose polygon row is not the board's, or whose version is not the repour's, is ignored: the pour is rebuilt.
    @Test(.timeLimit(.minutes(8))) func aPreparedPourOfAnotherRowOrVersionIsRebuilt() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let state = await editor.state(), board = state.document.board
        let pieces = try await triangle(editor, pour, at: edited)
        var other = try #require(board.polygons[pour]); other.name += "x"
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        #endif
        for prepared in [PcbRepourPrepared(version: edited, pour: pour, polygon: other, pieces: pieces),
                         PcbRepourPrepared(version: VersionToken(0), pour: pour, polygon: try #require(board.polygons[pour]), pieces: pieces)] {
            #if DEBUG
            WorkCount.reset(document)
            #endif
            let run = try await editor.repour([pour], at: edited, prepared: prepared)
            guard case .poured = try #require(run.outcomes.first).status else { Issue.record("\(run.outcomes)"); break }
            #if DEBUG
            #expect(WorkCount.count(.pourRebuilds, document) == 1, "ignored, rebuilt: \(PerfBaseline.work(document))")
            #endif
        }
        await project.close()
    }

    /// `repourSettling` lands a valid prepared pour in its first round without rebuilding it.
    @Test(.timeLimit(.minutes(8))) func repourSettlingLandsAPreparedPourWithoutARebuild() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let edited = try await addTrack(editor, pour, near: true)
        let pieces = try await triangle(editor, pour, at: edited)
        let board = await editor.state().document.board
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        #endif
        let prepared = PcbRepourPrepared(version: edited, pour: pour, polygon: try #require(board.polygons[pour]), pieces: pieces)
        let outcomes = try await editor.repourSettling([pour], newStep: true, prepared: prepared)
        #expect(outcomes.map(\.status) == [.poured(pieces: 1)], "\(outcomes)")
        #if DEBUG
        #expect(WorkCount.count(.pourRebuilds, document) == 0, "\(PerfBaseline.work(document))")
        #endif
        #expect(await editor.needsRepour().isEmpty)
        await project.close()
    }

    /// Engine builds a test controls: the first lasts until cancelled, any later one fails at once; `count` counts them all.
    private actor SlowEngine {
        var count = 0
        func next() -> Int { count += 1; return count }
        static func install(on session: DocumentSession<PcbDocument>) async -> SlowEngine {
            let engine = SlowEngine()
            await session.derive(DerivedKey<PcbPour>("PcbPourEngine")) { _ in
                guard await engine.next() == 1 else { throw CommandError.refused(reason: "a later build") }
                try await Task.sleep(for: .seconds(600))
                throw CancellationError()
            }
            return engine
        }
    }

    /// DF-1541: `pourEngine(at:)` of a version an edit replaced answers nil once that version's build stops, and never starts
    /// (nor waits for) the newer version's build.
    @Test(.timeLimit(.minutes(2))) func anOldVersionsPourEngineAnswersNilWithoutTheNewerBuild() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state().version, waiting = await editor.session.derivedWaitCount
        let engine = await SlowEngine.install(on: editor.session)
        let asked = Task { await editor.pourEngine(at: start) }
        while await editor.session.derivedWaitCount == waiting { await Task.yield() }
        _ = try await addTrack(editor, pour, near: true)
        #expect(await asked.value == nil)
        #expect(await engine.count == 1, "the newer version's engine is not built for the old version's caller")
        await project.close()
    }

    /// DF-1546 (7): the session's eviction (no window holds it: here the project's close) stops the pour engine build, and the
    /// warm-up's wait-through ask answers nil instead of waiting for it.
    @Test(.timeLimit(.minutes(2))) func theEvictionStopsThePourEngineBuild() async throws {
        let (project, editor, _, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let waiting = await editor.session.derivedWaitCount
        _ = await SlowEngine.install(on: editor.session)
        let warm = Task { await editor.pourEngine() }
        while await editor.session.derivedWaitCount == waiting { await Task.yield() }
        await project.close()
        #expect(await warm.value == nil)
    }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// DF-1546 (6): an engine build whose task is cancelled stops at its scene (no copper lands built) and is not kept: the next
    /// build of the same board is a full one (one scene), not an advance.
    @Test(.timeLimit(.minutes(2))) func aCancelledPourEngineBuildStopsEarlyAndIsNotKept() async throws {
        let (project, editor, _, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let document = await editor.state().document, id = document.board.document
        let build = pcbPourEngineBuilder(editor.session)
        WorkCount.track(id); defer { WorkCount.untrack(id) }
        let cancelled = Task { () async throws -> PcbPour in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await build(document)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(WorkCount.count(.drcLands, id) == 0, "stopped before the copper: \(PerfBaseline.work(id))")
        WorkCount.reset(id)
        _ = try await build(document)
        #expect(WorkCount.count(.scene, id) == 1, "a full build: \(PerfBaseline.work(id))")
        await project.close()
    }
    /// I3: the session's pour engine is built once per version (one scene) and, with `PcbPour.advances` on, advanced on the next
    /// (no scene) to the lands of a fresh build; a stale version answers nil; a build a newer version cancels is not kept.
    @Test(.timeLimit(.minutes(8))) func thePourEngineIsBuiltOncePerVersion() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state(), document = start.document.board.document
        func fresh() async -> PcbPour {
            let document = await editor.state().document, board = document.board
            return PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)),
                           oracle: PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: document.preview3DParameters().outline)
        }
        func same(_ a: PcbPour, _ b: PcbPour) -> Bool {
            a.lands.count == b.lands.count && zip(a.lands, b.lands).allSatisfy { $0.ref == $1.ref && $0.layer == $1.layer && $0.net == $1.net && $0.kind == $1.kind && $0.shapes == $1.shapes }
        }
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        _ = try #require(await editor.pourEngine(at: start.version))
        _ = try #require(await editor.pourEngine(at: start.version))
        #expect(WorkCount.count(.scene, document) == 1, "one build for the version: \(PerfBaseline.work(document))")
        let edited = try await addTrack(editor, pour, near: true)
        WorkCount.reset(document)
        let advanced = try #require(await editor.pourEngine(at: edited))
        #expect(WorkCount.count(.scene, document) == (PcbPour.advances ? 0 : 1), "advanced (full build while advances is off): \(PerfBaseline.work(document))")
        #expect(await editor.pourEngine(at: start.version) == nil, "a stale version")
        #expect(same(advanced, await fresh()))
        let next = try await addTrack(editor, pour, near: false)
        let asked = Task { await editor.pourEngine(at: next) }
        let last = try await addTrack(editor, pour, near: true)
        _ = await asked.value
        let engine = try #require(await editor.pourEngine(at: last))
        #expect(same(engine, await fresh()), "after a cancelled build")
        await project.close()
    }

    /// DF-1426: the live check's full pass and the pour engine's full build share one scene and land build per version
    /// (`wholeCopper()`): the engine built after the live check builds no scene and no land, and rebuilds the pour as a fresh build.
    @Test(.timeLimit(.minutes(8))) func thePourEngineTakesTheLiveChecksLands() async throws {
        let (project, editor, pour, folder) = try await opened(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = await editor.state(), document = start.document.board.document, board = start.board
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let check = try #require(await editor.liveCheck())
        #expect(WorkCount.count(.scene, document) == 1, "the live check's full pass: \(PerfBaseline.work(document))")
        WorkCount.reset(document)
        let engine = try #require(await editor.pourEngine(at: start.version))
        #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.drcLands, document) == 0, "\(PerfBaseline.work(document))")
        let fresh = PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)),
                            oracle: PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: start.document.preview3DParameters().outline)
        #expect(engine.lands.count == fresh.lands.count && engine.lands.count == check.landCount)
        #expect(zip(engine.lands, fresh.lands).allSatisfy { $0.ref == $1.ref && $0.layer == $1.layer && $0.net == $1.net && $0.kind == $1.kind && $0.shapes == $1.shapes })
        #expect(engine.rebuild(pour) == fresh.rebuild(pour))
        await project.close()
    }
    #endif
}
