import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

#if DEBUG
/// pcb-perf P1 (DF-1484): one component of the OpenRex board (24 MB, a copy) moved by 5 mil through the canvas commit path
/// (`PcbConstraintsModel.commit(_:moving:by:)`, `PcbEdit.move`, the commit check), `pcb-large-component-move`. Phases: `move` (the
/// commit until the model shows its version), `reload` (the tab's reload). The live check runs once before, then stays off;
/// automatic repour off. Work counts gated against `tools/perf-baseline.json`; timing advisory. Corpus-gated.
@MainActor @Suite struct PcbLargeComponentMoveWorkTests {
    static let board = "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc"

    @Test(.timeLimit(.minutes(8))) func componentMoveWork() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: Self.board)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("OpenRex board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-component-move-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let clock = ContinuousClock()
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current.document, document = opened.board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let model = PcbConstraintsModel(path: file.path)
        model.repoursAfterEdits = { false }
        model.start(project)
        let deadline = clock.now + .seconds(60)
        while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.stackup != nil, "constraints model never published its stackup: \(model.error ?? "no error")")
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project); viewer.editor.constraints = model
        defer { viewer.cancel(); model.cancel() }
        await viewer.waitUntilLoaded()
        await viewer.liveChecked()  // the initial live pass stays out of the phases
        viewer.liveCheckEnabled = false

        // The first component `MoveComponent` accepts (no lock, union, poured child or movement dependency), found outside the phases.
        let step: Int64 = 50_000
        let found = opened.board.components.ids.first { (try? MoveComponent(component: $0, deltaX: step, deltaY: 0).moved(opened)) != nil }
        let id = try #require(found, "no movable component on the board")
        print("PERF-NOTE pcb-large-component-move component=\(id.slot) \(opened.board.components[id]!.designator)")
        await editor.awaitBackgroundWriter()

        var phases: [(name: String, elapsed: Duration)] = [], counts: [String: Int] = [:]
        func phase(_ name: String, _ body: () async throws -> Void) async rethrows {
            WorkCount.reset(document)
            let start = clock.now
            try await body()
            phases.append((name, clock.now - start))
            counts.merge(PerfBaseline.work(document, prefix: name + "."), uniquingKeysWith: +)
        }
        let base = await editor.current.token
        var made: VersionToken?
        await phase("move") {
            made = await model.commit(BoardDelta(), moving: [id], by: (step, 0), base: base, label: "Move")
            let limit = clock.now + .seconds(60)
            while made != nil, model.shownVersion != made, !Task.isCancelled, clock.now < limit { try? await Task.sleep(for: .milliseconds(2)) }
        }
        try #require(made != nil, "\(model.error ?? "no commit")")
        await editor.awaitBackgroundWriter()
        #expect(await editor.state().writerFailure == nil)
        _ = await editor.needsRepour()  // B1445: the repour badges' query, outside the phases (`PcbLargeComponentRotateWorkTests`)
        await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
        for p in phases { print(PerfBaseline.line("pcb-large-component-move." + p.name, .interactive, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
        PerfBaseline.check("pcb-large-component-move", .interactive, phases.reduce(.zero) { $0 + $1.elapsed }, counts)
        await project.close()
    }
}
#endif
