import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

#if DEBUG
/// pcb-snap N1: the object snap per mouse move on the medium corpus board (LimeSDR USB 1v4), the Track tool active with nothing
/// in progress (the route head's start: the hover snaps and draws no preview). N hovers, each near a pad centre then 100 mil
/// away, make one snap index query each and at most one marker change each, and build no scene, index or picker
/// (`pcb-snap-hover` in `tools/perf-baseline.json`). Corpus-gated.
@MainActor @Suite struct PcbSnapHoverWorkTests {
    @Test(.timeLimit(.minutes(8))) func snapHoverWork() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("LimeSDR board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-snap-hover-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: file.path)
        model.start(project); viewer.editor.constraints = model
        defer { viewer.cancel(); model.cancel() }
        await viewer.waitUntilLoaded()
        await viewer.liveChecked()
        let load = try #require(viewer.board), board = load.model, controls = viewer.controls, editor = viewer.editor
        controls.ticksPerPoint = 1_000
        // Pads the snap reaches at their own centre (drawn, on the index), the first 40.
        let pads = board.pads.ids.lazy.compactMap { board.pads[$0] }.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
            .filter { p in load.picker.snapPoints(near: p, reach: 1).contains { $0.point == p } }.prefix(40)
        let hovers = Array(pads)
        try #require(hovers.count == 40)
        editor.tool = .track
        WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }
        let queries = editor.snapQueries, sets = controls.snapMarkerSets, clock = ContinuousClock(), start = clock.now
        var snapped = 0
        for p in hovers {
            controls.onHover?(ScenePoint(x: p.x + 1_000, y: p.y + 1_000)); if controls.snapMarker != nil { snapped += 1 }
            controls.onHover?(ScenePoint(x: p.x + 1_000_000, y: p.y + 1_000_000))
        }
        let elapsed = clock.now - start
        var counts = PerfBaseline.work(board.document, prefix: "hover.")
        counts["hover.snapQueries"] = editor.snapQueries - queries; counts["hover.markerSets"] = controls.snapMarkerSets - sets
        #expect(snapped == hovers.count, "every hover near a pad centre marks an object point")
        print("PERF-NOTE pcb-snap-hover hovers=\(2 * hovers.count) snapped=\(snapped) objects=\(load.scene.objects.count)")
        PerfBaseline.check("pcb-snap-hover", .interactive, elapsed, counts)
        editor.tool = .select
        await project.close()
    }
}
#endif
