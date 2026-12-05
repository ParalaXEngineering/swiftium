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
/// repour-scene U1: the viewer's scene patch after a Repour Selected on the TI board (`pcb-repour-viewer-patch`). The pour is
/// repoured through the constraints model as the app's command does, then `viewer.load()` (the publish that patches the scene)
/// is timed. Work counts gated against `tools/perf-baseline.json`; timing advisory. Corpus-gated.
@MainActor @Suite struct PcbRepourViewerPatchWorkTests {
    @Test(.timeLimit(.minutes(8))) func repourViewerPatch() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: PcbLargeBoardWorkTests.board)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-repour-viewer-" + UUID().uuidString)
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
        let model = PcbConstraintsModel(path: file.path)
        model.repoursAfterEdits = { false }
        model.start(project)
        let deadline = clock.now + .seconds(60)
        while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.stackup != nil, "constraints model never published its stackup: \(model.error ?? "no error")")
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project); viewer.editor.constraints = model
        defer { viewer.cancel(); model.cancel() }
        // Off before the first publish: the live check is a full scene and land pass per version (`pcbLiveCheckBuilder`), and one
        // started by the initial load would still be running inside the measured block. The app runs it per repour with the
        // switch on; here only the repour and the viewer's patch are measured.
        viewer.liveCheckEnabled = false
        await viewer.waitUntilLoaded()
        await model.settleRepour(within: .seconds(300))
        await model.drain()
        await model.pourEngineWarmed()
        let board = await editor.state().board
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.name == "TOP-DGND 2" })

        WorkCount.track(document); defer { WorkCount.untrack(document) }
        PerfPhase.reset()
        let start = clock.now
        await model.repour(pours: PcbConstraintsModel.pours([.polygon(pour)], in: board))
        await editor.awaitBackgroundWriter()
        var counts = PerfBaseline.work(document)   // `work.*`: the repour alone
        _ = await editor.needsRepour()  // B1445: the reload's repour badge query (once per version) lands outside the phase
        WorkCount.reset(document)
        let reloadStart = clock.now
        viewer.load(); await viewer.waitUntilLoaded()   // `reload.*` (DF-1460): the publish that lands the repour in the scene
        let reloadElapsed = clock.now - reloadStart
        let elapsed = clock.now - start
        counts.merge(PerfBaseline.work(document, prefix: "reload."), uniquingKeysWith: +)
        for (name, d) in PerfPhase.durations().sorted(by: { $0.key < $1.key }) {
            print("PERF-PHASE pcb-repour-viewer-patch.\(name) ms=\(Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))")
        }
        print("PERF-PHASE pcb-repour-viewer-patch.reload ms=\(Int(reloadElapsed.components.seconds * 1000 + reloadElapsed.components.attoseconds / 1_000_000_000_000_000))")
        #expect(model.repourMessage == "Repoured 1 pour", "\(model.error ?? "")")
        // No full scene (the pour engine's was warmed at open, repour plan item 3) and exactly one patch: the viewer's publish.
        #expect(counts["reload.scenePatch"] == 1 && counts["reload.scene"] == 0 && counts["work.scene"] == 0, "the viewer's scene came from a patch, no full build: \(counts)")
        PerfBaseline.check("pcb-repour-viewer-patch", .background, elapsed, counts)
        await project.close()
    }
}
#endif
