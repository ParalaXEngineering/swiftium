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
/// pcb-rotate R4 (DF-1481, DF-1482): one component turned at rest on a large corpus board without the dependency streams
/// `MoveComponent` refuses (`openrex-v1i1`, a copy), through the app path (`rotateSelection()`, the queued "Rotate" commit,
/// `PcbEdit.turn` -> `MoveComponent`): `rotate` (until the shown version changes), `reload` (the tab's reload). Work counts
/// gated against `tools/perf-baseline.json` (`pcb-large-rotate-component`); timing advisory. Corpus-gated.
@MainActor @Suite struct PcbLargeComponentRotateWorkTests {
    static let board = "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc"

    @Test(.timeLimit(.minutes(8))) func componentRotateWork() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: Self.board)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-rotate-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let clock = ContinuousClock()
        let editor = try await project.pcbEditor(at: file.path)
        let document = await editor.current.document.board.document
        _ = try await project.pcb(at: file.path).run(derived: LayerRectQuery(layer: PcbLayer(0x0100_0001), rect: BoundingBox(minX: 0, minY: 0, maxX: 0, maxY: 0)))
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let model = PcbConstraintsModel(path: file.path)
        model.repoursAfterEdits = { false }   // only the rotate is counted
        model.start(project)
        let deadline = clock.now + .seconds(60)
        while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.stackup != nil, "constraints model never published its stackup: \(model.error ?? "no error")")
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project); viewer.editor.constraints = model
        defer { viewer.cancel(); model.cancel() }
        await viewer.waitUntilLoaded()
        await viewer.liveChecked()  // the initial full live-check pass must end before the counters reset
        viewer.liveCheckEnabled = false  // no live task: its row compares stay out of the phases

        // The first component `MoveComponent` accepts (unlocked, children decoded), found once outside the measured phases.
        let opened = await editor.current.document
        let all = try #require(viewer.model).components.ids
        let accepted = all.first { (try? MoveComponent(component: $0, deltaX: 0, deltaY: 0, degrees: 90).moved(opened)) != nil }
        let id = try #require(accepted, "MoveComponent refuses every component of the board")
        print("PERF-NOTE pcb-large-rotate-component component=\(id.slot)")
        viewer.select(.component(id))
        let base = try #require(viewer.board?.version)
        await editor.awaitBackgroundWriter()

        var phases: [(name: String, elapsed: Duration)] = [], counts: [String: Int] = [:]
        func phase<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
            WorkCount.reset(document)
            let start = clock.now
            let value = try await body()
            phases.append((name, clock.now - start))
            counts.merge(PerfBaseline.work(document, prefix: name + "."), uniquingKeysWith: +)
            return value
        }
        await phase("rotate") {
            await viewer.editor.rotateSelection()
            let limit = clock.now + .seconds(60)
            while viewer.editor.error == nil, model.shownVersion == base, !Task.isCancelled, clock.now < limit { try? await Task.sleep(for: .milliseconds(2)) }
        }
        try #require(viewer.editor.error == nil && model.shownVersion != base, "\(model.error ?? viewer.editor.error ?? "no commit")")
        // B1445: the reload's publish starts the repour badges' query (`needsRepour`, derived once per version, its row compares
        // the edit's rows), which ended inside the phase or after it by timing; derived here, outside both phases, it is cached.
        _ = await editor.needsRepour()
        await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
        for p in phases { print(PerfBaseline.line("pcb-large-rotate-component." + p.name, .interactive, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
        PerfBaseline.check("pcb-large-rotate-component", .interactive, phases.reduce(.zero) { $0 + $1.elapsed }, counts)
        await project.close()
    }
}
#endif
