import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import Testing

#if DEBUG
/// B1210 harness: a board's PCB tab as the app opens it (session, `PcbConstraintsModel`, `PcbViewer` with its editing session),
/// the first live pass, then a via, a track, a fill and a region placed through the board tab's tools, each version's live
/// advance (or full pass) waited, with GPU off and on; last, a Rules-tab Test of the first enabled Clearance rule. Prints
/// `HARNESS <gpu> <stage> ms=<wall> <work counts>`. Runs only with `SWIFTIUM_LIVE_HARNESS=<absolute board path>` (a copy is
/// edited, never the file).
@MainActor @Suite struct PcbLiveCheckHarnessTests {
    @Test(.timeLimit(.minutes(30))) func liveCheckStages() async throws {
        guard let path = ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_HARNESS"], !path.isEmpty else { return }
        for (gpu, late) in [(false, false), (true, false), (false, true)] { try await run(path, gpu: gpu, late: late) }
    }

    private func run(_ path: String, gpu: Bool, late: Bool) async throws {
        PcbDrc.narrowPhase.withLock { $0 = gpu ? MetalNarrowPhase.make() : nil }
        defer { PcbDrc.narrowPhase.withLock { $0 = nil } }
        let label = (gpu ? "gpu" : "cpu") + (late ? "-late" : "")
        let folder = FileManager.default.temporaryDirectory.appending(path: "live-harness-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A folder is a project (copied whole, opened as the app opens a project); a file is opened alone.
        var isFolder: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        let file = folder.appending(path: isFolder.boolValue ? "Project" : "Board.PcbDoc")
        try FileManager.default.copyItem(at: URL(filePath: path), to: file)
        let clock = ContinuousClock()
        var tracked: DocumentID?
        func stage<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
            if let tracked { WorkCount.reset(tracked) }
            let start = clock.now
            let value = try await body()
            let ms = (clock.now - start) / .milliseconds(1)
            let work = tracked.map { PerfBaseline.work($0).filter { $0.value != 0 }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") } ?? ""
            print("HARNESS \(label) \(name) ms=\(String(format: "%.1f", ms)) \(work)")
            return value
        }
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await stage("open") {
            isFolder.boolValue ? try await ProjectSession.open(file) : try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        }
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let model = PcbConstraintsModel(path: tab.path)
        // Pour R2d: no background repour (its work would land in whichever stage runs).
        model.repoursAfterEdits = { false }
        let viewer = PcbViewer(tab: tab, project: project)
        defer { viewer.cancel(); model.cancel() }
        try await stage("load") {
            // `late`: the board editor opens after the tab's first publish (the app starts both at once; either may end first).
            viewer.editor.constraints = model
            if !late { model.start(project) }
            for _ in 0..<4_800 where viewer.board == nil { try await Task.sleep(for: .milliseconds(5)) }
            print("HARNESS \(label) boardShownBeforeEditor=\(model.editor == nil)")
            if late { model.start(project) }
            for _ in 0..<4_800 where model.editor == nil { try await Task.sleep(for: .milliseconds(5)) }
            try #require(viewer.board != nil && model.editor != nil)
        }
        let document = try #require(viewer.model?.document)
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        tracked = document
        await stage("firstPass") { await viewer.liveChecked() }
        try? await Task.sleep(for: .seconds(2))
        print("HARNESS \(label) state \(viewer.liveCheck) (2 s after the first pass's wait)")
        await stage("repour") { _ = await model.repourPours() }
        await stage("rings") { await viewer.loadBoardRings() }

        let b = try #require(viewer.board?.scene.bounds), editor = viewer.editor, controls = viewer.controls
        func at(_ fx: Double, _ fy: Double) -> ScenePoint { ScenePoint(x: (b.minX + b.width * fx).rounded(), y: (b.minY + b.height * fy).rounded()) }
        func undos() async -> Int { await model.editor?.state().undoCount ?? 0 }
        /// One placement: the tool's clicks, then the commit, the tab's reload and the live check of the new version.
        func place(_ name: String, _ tool: PlacementTool, _ points: [ScenePoint], finish: Bool) async throws {
            let before = await undos()
            editor.tool = tool
            await stage(name + ".commit") {
                for p in points { _ = controls.onPick?(p, 1_000, false) }
                if finish { editor.finishObject(doubleClick: false) }
                for _ in 0..<2_400 { if await undos() > before || editor.error != nil { break }; try? await Task.sleep(for: .milliseconds(5)) }
            }
            #expect(editor.error == nil, "\(name): \(editor.error ?? "")")
            await stage(name + ".reload") { viewer.load(); await viewer.waitUntilLoaded() }
            await stage(name + ".live") { await viewer.liveChecked() }
            // A version published without an edit (a restart loop's cause) shows as a token change over one idle second.
            let shown = await model.editor?.current.token
            try? await Task.sleep(for: .seconds(1))
            let later = await model.editor?.current.token
            print("HARNESS \(label) \(name).state \(viewer.liveCheck) idleVersionChange=\(shown != later)")
            editor.tool = .select
        }
        try await place("via", .via, [at(0.11, 0.13)], finish: false)
        try await place("track", .track, [at(0.12, 0.17), at(0.22, 0.17)], finish: true)
        try await place("fill", .fill, [at(0.14, 0.21), at(0.18, 0.25)], finish: false)
        try await place("region", .region, [at(0.24, 0.21), at(0.28, 0.21), at(0.28, 0.25), at(0.24, 0.25)], finish: true)
        await stage("undo") { await model.undo(); viewer.load(); await viewer.waitUntilLoaded(); await viewer.liveChecked() }

        if let rule = viewer.model?.rules.rules.first(where: { $0.enabled && $0.kind == "Clearance" }) {
            _ = await stage("rulesTest") { await model.check(RuleDraft(rule)) }
        }
        await project.close()
    }
}
#endif
