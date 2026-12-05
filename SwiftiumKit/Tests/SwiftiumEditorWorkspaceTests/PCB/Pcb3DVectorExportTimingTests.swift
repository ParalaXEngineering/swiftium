import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumSTEP
import SwiftiumTestSupport
import Testing

/// The hybrid vector 3D export (`CoreGraphicsPCB3DRenderer.vector`, straight orthographic top preset, 1024 x 768) of the Einsy-Rambo
/// board with its STEP bodies, PDF and SVG: Debug time and work counts (`pcb-export3d-vector-pdf`, `-svg`; `scene` 1 proves the
/// flat scene is built once, `vectorTriangles` the kept body triangles, `vectorPaths` the merged paths). Corpus-gated (needs OCCT
/// for the bodies); fails then under `SWIFTIUM_QUALIFY_GATES=1`. Wall times: run alone, under the build lock.
@Suite struct Pcb3DVectorExportTimingTests {
    private let clock = ContinuousClock()

    @Test(.timeLimit(.minutes(8))) func einsyTopVectorExport() async throws { try await HeavyTestGate.run { try await einsyTopVectorExportBody() } }

    private func einsyTopVectorExportBody() async throws {
        let source = Corpus.root.appending(path: "einsy-rambo/design/Einsy_Rambo.PcbDoc")
        guard FileManager.default.fileExists(atPath: source.path) else {
            let reason = "Einsy board missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-export3d-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let input = try await project.input3D(at: file.path).input
        let scene = try await PCB3DLoader.build(input)
        // A single STEP failure is recorded in `scene.issues` and the load continues: a partial scene would pass with smaller counts.
        let failure = scene.issues.first { $0.hasPrefix("Embedded models") || ($0.hasPrefix("Model ") && $0.hasSuffix("saved envelope used when available.")) }
        guard !scene.models.isEmpty, failure == nil else {
            let reason = failure.map { "Einsy 3D scene loaded partially: \($0)" } ?? "Einsy 3D scene has no placed bodies"
            await project.close()
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        var view = PCB3DViewState(); view.reset(radius: scene.radiusMillimetres); view.topView(bottom: false)
        for format in [PCBVectorFormat.pdf, .svg] {
            #if DEBUG
            WorkCount.track(input.board.document); defer { WorkCount.untrack(input.board.document) }
            #endif
            let start = clock.now
            let data = try CoreGraphicsPCB3DRenderer.vector(format, scene: scene, board: input.board, parameters: input.parameters, view: view, width: 1024, height: 768)
            let elapsed = clock.now - start
            #expect(!data.isEmpty)
            #if DEBUG
            let work = PerfBaseline.work(input.board.document)  // limits are upper bounds only: a dropped record call must fail here
            #expect((work["work.vectorTriangles"] ?? 0) > 0 && (work["work.vectorPaths"] ?? 0) > 0 && work["work.scene"] == 1, "\(work)")
            PerfBaseline.check("pcb-export3d-vector-\(format.rawValue)", .loading, elapsed, work)
            #else
            print(PerfBaseline.line("pcb-export3d-vector-\(format.rawValue)", .loading, elapsed))
            #endif
        }
        await project.close()
    }
}
