import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

#if DEBUG
/// Stage 2 work index (plans/stage2-plan.md D3): the work one single-primitive PCB edit does, counted per document by `WorkCount`
/// (writer encodes and verifies, full parses, full scenes, scene patches, index builds, preflights) and checked against the
/// `pcb-via-edit` and `pcb-track-edit` entries of `tools/perf-baseline.json` as `<phase>.<kind>`. Phases: `preflight` and
/// `capability` (the apply on a copy: one commit check each, 1e), `commit` (the preflight's prepared document, no check),
/// `background` (the session's full writer run on the committed version: one encode and verify, counted on `backgroundWork`),
/// `reload` (the board view's `BoardLoad.load`: a scene patch and a full index), `recovery` (`savedData` re-parses the
/// background run's bytes), `undo` and `redo` (each with its reload). Open-time work is outside every count. The timing line is
/// commit plus reload.
@Suite struct PcbEditWorkCountTests {
    private let posix = Locale(identifier: "en_US_POSIX")
    private func folder() -> URL { Corpus.package.appending(path: ".build/pcb-work-count-tests/" + UUID().uuidString) }

    /// The board view's reload of the current version (`BoardLoad.load`).
    private static func reload(_ project: ProjectSession, _ path: String) async throws {
        _ = try await project.pcbInfo(at: path)
        _ = try await project.pcbPicker(at: path)
    }

    private static func describe(_ document: DocumentID) -> String {
        PerfBaseline.work(document, prefix: "").sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " ")
    }

    /// One edit, then its undo and redo, each with the board view's reload; the recovery capture and a preflight apart.
    private func run(_ scenario: String, _ text: String, _ values: [String: String]) async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, document = opened.document.board.document
        _ = try await Self.reload(project, file.path)
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let background = editor.backgroundWork
        WorkCount.track(background); defer { WorkCount.untrack(background) }
        let edit = PcbEdit.primitive(PcbPrimitiveEdit(try #require(ObjectRef(text, document: document)), values, locale: posix))
        let objects = [try #require(ObjectRef(text, document: document))]
        var counts: [String: Int] = [:], elapsed = Duration.zero
        let clock = ContinuousClock()
        /// `of`: the counted id, the board's or the background run's.
        func measure(_ phase: String, timed: Bool = false, of counted: DocumentID? = nil, _ body: () async throws -> Void) async rethrows {
            WorkCount.reset(document); WorkCount.reset(background)
            let start = clock.now
            try await body()
            if timed { elapsed += clock.now - start }
            counts.merge(PerfBaseline.work(counted ?? document, prefix: phase + "."), uniquingKeysWith: +)
        }

        let state = await editor.state()
        await measure("preflight") { #expect(state.preflight(objects, setting: values, unit: .mil, locale: posix) == nil) }
        await measure("capability") { #expect(await editor.capability([edit], base: opened.token) == nil) }
        try await measure("commit", timed: true) { _ = try await editor.apply([edit], base: opened.token, label: "Edit") }
        await measure("background", of: background) { await editor.awaitBackgroundWriter() }
        try await measure("reload", timed: true) { try await Self.reload(project, file.path) }
        try await measure("recovery") { try await recovery.flush(path: file.path) }
        try await measure("undo") { _ = try await editor.undo(); try await Self.reload(project, file.path) }
        try await measure("redo") { _ = try await editor.redo(); try await Self.reload(project, file.path) }
        PerfBaseline.check(scenario, .interactive, elapsed, counts)
        await project.close()
    }

    @Test func viaEditWork() async throws {
        try await run("pcb-via-edit", "Via(0)", ["Diameter": "60mil"])
    }

    @Test func trackEditWork() async throws {
        try await run("pcb-track-edit", "Track(0)", ["Width": "20mil"])
    }

    /// C2/C3: a structural version (a track appended, through a transaction on the board's session, then its undo and redo):
    /// the board view's reload patches the scene (`scenePatch` 1, no full `scene`) and patches the index (no full `index`).
    /// `pad`: a pad appended with its own new pad stack instead (DF-751: the grown stack list patches too).
    @Test(arguments: [false, true]) func structuralVersionPatchesSceneAndIndex(pad: Bool) async throws {
        struct AppendTrack: Command {
            let pad: Bool
            func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
                var next = document
                if pad {
                    guard let id = PadID(next.board.document, 0), var row = next.board.pads[id], let stack = row.stack else { throw .invalidArgument("no pad") }
                    row.x += 4_000_000; row.stack = UInt32(next.board.padStacks.count)
                    next.board.padStacks.append(next.board.padStacks[Int(stack)])
                    next.board.pads.append(row)
                    return next
                }
                guard let id = next.board.tracks.ids.first(where: { _ in true }), var row = next.board.tracks[id] else { throw .invalidArgument("no track") }
                row.startY += 4_000_000; row.endY = row.startY
                next.board.tracks.append(row)
                return next
            }
        }
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let session = try await project.pcb(at: file.path)
        let document = await session.current.document.board.document
        try await Self.reload(project, file.path)
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        for step in ["append", "undo", "redo"] {
            WorkCount.reset(document)
            switch step {
            case "append": _ = try await session.apply(Transaction("Append", base: await session.current.token, commands: [AppendTrack(pad: pad)]))
            case "undo": _ = try await session.undo()
            default: _ = try await session.redo()
            }
            try await Self.reload(project, file.path)
            #expect(WorkCount.count(.scenePatch, document) == 1 && WorkCount.count(.scene, document) == 0, "\(step): scene patched, \(Self.describe(document))")
            #expect(WorkCount.count(.index, document) == 0, "\(step): index patched, \(Self.describe(document))")
            let picker = try await project.pcbPicker(at: file.path).value
            PCBScenePatchTests.expectEqual(picker.scene, PCBScene(picker.board, text: picker.scene.textContext), step)
            PCBScenePatchTests.expectSamePicker(picker, PCBPicker(scene: picker.scene, board: picker.board, index: SpatialIndex(picker.board)), step)
        }
        let board = await session.current.document.board
        #expect(pad ? board.pads.count == 6 && board.padStacks.count == 3 : board.tracks.count == 9)
        await project.close()
    }

    /// DF-226: a component X move commit (`PcbPrimitiveEdit.apply`: `MoveComponent.moved`, then the one commit check; the full
    /// writer follows in the background), the `pcb-component-move` entry of `tools/perf-baseline.json` as `commit.<kind>`.
    @Test func componentMoveWork() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Clean.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, document = opened.document.board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let edit = PcbEdit.primitive(PcbPrimitiveEdit(try #require(ObjectRef("Component(0)", document: document)), ["X": "1010mil"], locale: posix))
        WorkCount.track(editor.backgroundWork); defer { WorkCount.untrack(editor.backgroundWork) }
        WorkCount.reset(document)
        let start = ContinuousClock.now
        _ = try await editor.apply([edit], base: opened.token, label: "Edit")
        let elapsed = ContinuousClock.now - start
        await editor.awaitBackgroundWriter()
        #expect(await editor.state().writerFailure == nil)
        PerfBaseline.check("pcb-component-move", .interactive, elapsed, PerfBaseline.work(document, prefix: "commit.").merging(PerfBaseline.work(editor.backgroundWork, prefix: "background.")) { $0 + $1 })
        await project.close()
    }

    /// Report only: wall time of each phase of one via and one track edit on the largest sample board. Never a gate.
    @Test func largestBoardTiming() async throws {
        let source = try Corpus.file(.r1)
        for (kind, key) in [("Via", "Diameter"), ("Track", "Width")] {
            let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "Board.PcbDoc")
            try FileManager.default.copyItem(at: source, to: file)
            let clock = ContinuousClock()
            func ms(_ d: Duration) -> String { String(format: "%.0f ms", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }
            let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
            var open = Duration.zero
            let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
            let editor: PcbEditingSession
            do {
                let start = clock.now
                editor = try await project.pcbEditor(at: file.path)
                try await Self.reload(project, file.path)
                open = clock.now - start
            }
            let opened = await editor.current, board = opened.document.board, document = board.document
            WorkCount.track(document); defer { WorkCount.untrack(document) }
            // Free primitives only: no component, no polygon.
            let slots: [UInt32] = kind == "Via"
                ? board.vias.ids.filter { board.vias[$0]?.header.component == nil && board.vias[$0]?.header.polygon == nil }.map(\.slot)
                : board.tracks.ids.filter { board.tracks[$0]?.header.component == nil && board.tracks[$0]?.header.polygon == nil }.map(\.slot)
            var applied = false
            for slot in slots.prefix(2000) {
                let text = "\(kind)(\(slot))"
                guard let ref = ObjectRef(text, document: document) else { continue }
                let value: Int64 = kind == "Via" ? board.vias[ID<Via>(document, slot)!]!.diameter : board.tracks[ID<Track>(document, slot)!]!.width
                let values = [key: "\(value / 10_000 + 1)mil"]
                let edit = PcbEdit.primitive(PcbPrimitiveEdit(ref, values, locale: posix))
                let state = await editor.state()
                WorkCount.reset(document)
                let t0 = clock.now
                guard state.preflight([ref], setting: values, unit: .mil, locale: posix) == nil else { continue }
                let preflight = clock.now - t0, pc = Self.describe(document)
                let before = try await project.pcbPicker(at: file.path).value
                WorkCount.reset(document)
                let t1 = clock.now
                _ = try await editor.apply([edit], base: opened.token, label: "Edit")
                let apply = clock.now - t1, ac = Self.describe(document)
                WorkCount.reset(document)
                let t2 = clock.now
                try await Self.reload(project, file.path)
                let picker = clock.now - t2, rc = Self.describe(document)
                WorkCount.reset(document)
                let t3 = clock.now
                try await recovery.flush(path: file.path)
                let capture = clock.now - t3, cc = Self.describe(document)
                print("WTIME \(text) open-to-first-picker \(ms(open))")
                print("WTIME \(text) preflight \(ms(preflight)) [\(pc)]")
                print("WTIME \(text) apply \(ms(apply)) [\(ac)]")
                print("WTIME \(text) new-version-picker \(ms(picker)) [\(rc)]")
                print("WTIME \(text) recovery-capture \(ms(capture)) [\(cc)]")
                print("WTIME \(text) commit-to-picker \(ms(apply + picker))")
                // Q-P1: the reload's patched scene is the full build's; what a full scene and a full index take on their own.
                let after = try await project.pcbPicker(at: file.path).value
                let t4 = clock.now
                let patched = PCBScene(patching: before.scene, from: before.board, to: after.board)
                let t5 = clock.now
                let full = PCBScene(after.board, text: after.scene.textContext)
                let t6 = clock.now
                _ = SpatialIndex(after.board)
                let t7 = clock.now
                print("WTIME \(text) scene-patch \(ms(t5 - t4)) full-scene \(ms(t6 - t5)) full-index \(ms(t7 - t6))")
                #expect(patched != nil, "\(text) scene patch fell back")
                PCBScenePatchTests.expectEqual(after.scene, full, "\(text) reload")
                if let patched { PCBScenePatchTests.expectEqual(patched, full, "\(text) patch") }
                applied = true
                break
            }
            #expect(applied, "no \(kind) edit accepted")
            await project.close()
        }
    }
}
#endif
