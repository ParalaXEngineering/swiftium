import Foundation
import Metal
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The most complex SchDoc of the corpus (LimeSDR-USB 10_FPGA_misc: 10418 records, 144 parts, 2735 pins) opened as a tab of
/// its project, timed headless in Debug through the app's calls: `BoardViewModel.openProject`, `open(tab)` (the tab's
/// `SheetViewer.load`) up to the scene the canvas draws and its Metal renderer (`DocumentCanvas` -> `RendererBuild`); a part
/// dragged one grid step through the canvas gesture (`beginGesture` / `updateGesture` / `endGesture`); a part's Comment
/// through its Properties draft (`applyDraft`); `SheetViewer.save`; the tab and project close. Prints `PERF doc-sheet-*`,
/// `PERF-PHASE` slices and `PERF-NOTE` input counts; no time assertions. Debug work counts of the `doc-sheet-*` scenarios are
/// checked against `tools/perf-baseline.json` (`PerfBaseline.check`); the sub-steps' `PERF-COUNTS` only print.
/// Corpus-gated (cancels without the corpus or a Metal device, fails then under `SWIFTIUM_QUALIFY_GATES=1`).
@MainActor @Suite struct LargeSheetTimingTests {
    private let clock = ContinuousClock()

    private func perf(_ name: String, _ kind: PerfBaseline.Class, _ d: Duration, phase: Bool = false) {
        let line = PerfBaseline.line(name, kind, d)
        print(phase ? line.replacingOccurrences(of: "PERF ", with: "PERF-PHASE ") : line)
    }
    private func counts(_ name: String, _ document: DocumentID) {
        #if DEBUG
        print("PERF-COUNTS \(name) " + PerfBaseline.work(document).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        WorkCount.reset(document)
        #endif
    }
    /// A baseline scenario: its timing line and its work counts checked (Debug), then reset.
    /// Not checked (printed only) when the minute changed since `minute`: a loaded run passed the guard's margin (DF-454).
    private func check(_ name: String, _ kind: PerfBaseline.Class, _ d: Duration, _ document: DocumentID, minute: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        #if DEBUG
        if Int(Date.now.timeIntervalSince1970 / 60) != minute {
            print("PERF-NOTE \(name) counts not checked: a minute boundary passed since the open (DF-454)")
            perf(name, kind, d)
            counts(name, document)
            return
        }
        PerfBaseline.check(name, kind, d, PerfBaseline.work(document), sourceLocation: sourceLocation)
        WorkCount.reset(document)
        #else
        perf(name, kind, d)
        #endif
    }
    /// The sheet's texts read `=CurrentTime`: a scene asked for in a later minute than it was built is built again, in full (the
    /// clock is a scene input, `ProjectSession.projection`). Waits until `needed` is left in the minute, so the measured steps
    /// from the open to the text edit see one minute.
    private func clearOfMinuteBoundary(_ needed: TimeInterval = 30) async throws {
        let left = 60 - Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
        if left < needed { try await Task.sleep(for: .seconds(left + 0.1)) }
    }
    /// Polls every millisecond (the measured error) for at most `limit`.
    private func until(_ limit: Duration = .seconds(300), _ done: () -> Bool) async throws -> Bool {
        let deadline = clock.now + limit
        while !done(), clock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        return done()
    }
    /// The first time the tab's built scene reached the main actor (`SheetViewer.sceneCheckpoint`).
    @MainActor final class Mark { var at: ContinuousClock.Instant? }

    @Test(.isolatedSettings) func largeSheetTimings() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            if Corpus.qualifyingGates { Issue.record("No Metal device"); return }
            try Test.cancel("No Metal device")
        }
        guard let folder = try LimeSDRCopy.make("doc-sheet") else { return }
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: LimeSDRCopy.project), file = folder.appending(path: "Schematics/10_FPGA_misc.SchDoc")
        let original = try Data(contentsOf: file)
        let store = DocumentStore(recovery: RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600)))
        #if DEBUG
        await store.trackWork()
        defer { Task { await store.untrackWork() } }
        #endif
        let model = BoardViewModel(scopes: SecurityScopes(stopAccess: { _ in }), store: store)

        // Open: the project (navigator), then the sheet tab until its scene is published and its renderer built. The project's
        // hierarchy and compile start with the project and run meanwhile, as in the app.
        try await clearOfMinuteBoundary()
        let minute = Int(Date.now.timeIntervalSince1970 / 60)
        let opening = Finishes()
        defer { opening.cancel() }
        opening.watch("compile") { await Finishes.poll { model.projects.first?.snapshot != nil || model.projects.first?.compileFailure != nil } }
        opening.watch("warmup") {
            guard await Finishes.poll({ model.projects.first?.snapshot != nil || model.projects.first?.compileFailure != nil }) else { return false }
            await model.background.wait(for: "warm-up " + url.path)
            return true
        }
        var start = opening.start
        await model.openProject(url)
        let project = try #require(model.projects.first { $0.url == url }, "\(model.error ?? "")")
        perf("doc-sheet-open.project", .loading, clock.now - start, phase: true)
        let reference = try #require(project.references.first { $0.path.hasSuffix("10_FPGA_misc.SchDoc") })
        let tab = try #require(DocumentTab(project: url, reference: reference))
        var mark = clock.now
        model.open(tab)
        let viewer = try #require(model.viewers[tab]), built = Mark()
        viewer.sceneCheckpoint = { if built.at == nil { built.at = ContinuousClock.now } }
        try #require(try await until { viewer.scene != nil || viewer.error != nil }, "scene not built")
        let shown = try #require(viewer.scene, "\(viewer.error ?? "")")
        let scened = try #require(built.at)
        perf("doc-sheet-open.scene", .loading, scened - mark, phase: true)
        perf("doc-sheet-open.publish", .loading, clock.now - scened, phase: true)
        mark = clock.now
        var drawn = try await Task.detached { try MetalPCBRenderer(scene: shown, textPreparation: .interactive) }.value
        perf("doc-sheet-open.renderer", .loading, clock.now - mark, phase: true)
        let opened = clock.now - start
        let sheet = try #require(viewer.document), document = sheet.document
        var records = 0, parts = 0, pins = 0
        for id in sheet.nodes.ids {
            records += 1
            if sheet.nodes[id]?.record == .component { parts += 1 } else if sheet.nodes[id]?.record == .pin { pins += 1 }
        }
        print("PERF-NOTE doc-sheet input records=\(records) parts=\(parts) pins=\(pins) sceneObjects=\(shown.objects.count) sheets=\(project.session.sheets.count)")
        // Not awaited before first paint: the compile's publication (which loads the tab again) and the warm-up of every sheet.
        // Each is timed from the open start.
        try #require(await opening.all(["compile", "warmup"]), "background open steps did not finish")
        for name in ["compile", "warmup"] { perf("doc-sheet-open.background.\(name)", .loading, opening.elapsed(name), phase: true) }
        try #require(try await until { viewer.isCurrent && !viewer.isLoading }, "tab not current after the compile")
        // The store tracked the sheet's ID when it minted it (`trackWork`): the open's counts include the parse and the warm-ups.
        check("doc-sheet-open", .loading, opened, document, minute: minute)
        // The canvas builds a renderer patching the drawn one for each scene shown (`RendererBuild(scene:patching:)`): a scene
        // built again meanwhile (the compile's reload in a later minute) is the one the drag's renderer patches. Print-only.
        if let now = viewer.scene, now.objects != shown.objects {
            let previous = drawn
            drawn = try await Task.detached { try MetalPCBRenderer(scene: now, textPreparation: .interactive, patching: previous) }.value
            print("PERF-NOTE doc-sheet-open scene shown again after the background steps")
            counts("doc-sheet-open.repatch", document)
        }

        // Edit: a two-pin part dragged one grid step, from the release until the moved part's scene is shown and the renderer
        // drawing the previous one is patched. The drag's graph and preview are built while the pointer moves (before the release).
        let part = try #require(sheet.drawingOrder.first { id in
            sheet.nodes[id]?.record == .component && sheet.drawingOrder.count { sheet.nodes[$0]?.parent == id && sheet.nodes[$0]?.record == .pin } == 2
        })
        let grab = try #require(shown.objects.lazy.compactMap { object -> ScenePoint? in
            guard let id = object.identity.schematic, SchematicPicker.owner(of: id, in: sheet) == part, case let .track(a, _, _) = object.geometry else { return nil }
            return a
        }.first)
        let from = try #require(sheet.nodes[part]?.location), step = viewer.grid
        viewer.select(part)
        mark = clock.now
        try #require(viewer.beginGesture(grab, tolerance: 40_000))
        let to = ScenePoint(x: grab.x + step, y: grab.y)
        viewer.updateGesture(to)
        await viewer.previewed()
        perf("doc-sheet-edit.drag-preview", .interactive, clock.now - mark, phase: true)
        counts("doc-sheet-edit.drag-preview", document)
        // The post-edit compile and warm-up are waited for by identity (the snapshot shown before the release is replaced by a
        // new compile). The watchers start before the release, which is the edit's start.
        let before = model.projects.first?.snapshot?.id
        let after = Finishes()
        defer { after.cancel() }
        after.watch("compile") { await Finishes.poll { model.projects.first?.snapshot?.id != before } }
        after.watch("warmup") {
            guard await Finishes.poll({ model.projects.first?.snapshot?.id != before }) else { return false }
            await model.background.wait(for: "warm-up " + url.path)
            return true
        }
        start = after.start
        viewer.endGesture(to)
        await viewer.editsApplied()
        perf("doc-sheet-edit.commit", .interactive, clock.now - start, phase: true)
        mark = clock.now
        try #require(try await until { viewer.isCurrent && viewer.document?.nodes[part]?.location != from }, "moved part never shown")
        perf("doc-sheet-edit.reload", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        let moved = try #require(viewer.scene)
        let patched = try await Task.detached { try MetalPCBRenderer(scene: moved, textPreparation: .interactive, patching: drawn) }.value
        perf("doc-sheet-edit.renderer", .interactive, clock.now - mark, phase: true)
        check("doc-sheet-edit", .interactive, clock.now - start, document, minute: minute)
        print("PERF-NOTE doc-sheet-edit renderer reusedGroups=\(patched.reusedGroups) builtGroups=\(patched.builtGroups)")
        try #require(viewer.document?.nodes[part]?.location == SchematicPoint(x: from.x + Int64(step), y: from.y), "\(viewer.error ?? "")")
        // The project compiles again after the edit (its publication loads the tab once more); timed from the release.
        try #require(await after.all(["compile", "warmup"]), "background edit steps did not finish")
        for name in ["compile", "warmup"] { perf("doc-sheet-edit.background.\(name)", .background, after.elapsed(name), phase: true) }
        try #require(try await until { viewer.isCurrent && !viewer.isLoading }, "tab not current after the compile")
        counts("doc-sheet-edit.background", document)

        // A text edit: the same part's Comment through its Properties draft (Done).
        viewer.select(part); viewer.beginProperties()
        let draft = try #require(viewer.draft)
        draft.fields["Comment"] = "DOCPERF"
        // As for the drag: the snapshot shown now must be replaced by the text edit's compile, then its warm-up.
        let beforeText = model.projects.first?.snapshot?.id
        let afterText = Finishes()
        defer { afterText.cancel() }
        afterText.watch("compile") { await Finishes.poll { model.projects.first?.snapshot?.id != beforeText } }
        afterText.watch("warmup") {
            guard await Finishes.poll({ model.projects.first?.snapshot?.id != beforeText }) else { return false }
            await model.background.wait(for: "warm-up " + url.path)
            return true
        }
        start = clock.now
        await viewer.applyDraft()
        perf("doc-sheet-edit-text.commit", .interactive, clock.now - start, phase: true)
        mark = clock.now
        func comment() -> String? {
            viewer.document.flatMap { s in s.drawingOrder.lazy.compactMap { id -> String? in
                guard s.nodes[id]?.parent == part, s.nodes[id]?.properties["NAME"]?.caseInsensitiveCompare("Comment") == .orderedSame else { return nil }
                if case let .text(t)? = s.nodes[id]?.content { return t }
                return s.nodes[id]?.properties["TEXT"]
            }.first }
        }
        try #require(try await until { viewer.isCurrent && viewer.draft == nil && comment() == "DOCPERF" }, "\(viewer.error ?? "") \(comment() ?? "nil")")
        perf("doc-sheet-edit-text.reload", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        let texted = try #require(viewer.scene)
        _ = try await Task.detached { try MetalPCBRenderer(scene: texted, textPreparation: .interactive, patching: patched) }.value
        perf("doc-sheet-edit-text.renderer", .interactive, clock.now - mark, phase: true)
        check("doc-sheet-edit-text", .interactive, clock.now - start, document, minute: minute)
        try #require(await afterText.all(["compile", "warmup"]), "background text edit steps did not finish")
        try #require(try await until { viewer.isCurrent && !viewer.isLoading }, "tab not current after the text edit's compile")
        counts("doc-sheet-edit-text.background", document)

        // Save: File > Save (the preserving SchDoc writer, in place).
        start = clock.now
        try #require(await viewer.save(), "\(viewer.error ?? "")")
        check("doc-sheet-save", .loading, clock.now - start, document, minute: minute)
        #expect(!viewer.edited)
        #expect(try Data(contentsOf: file) != original)

        // Close: the tab, then its project.
        start = clock.now
        await model.closeTab(tab)?.value
        perf("doc-sheet-close.tab", .loading, clock.now - start, phase: true)
        mark = clock.now
        await model.closeProject(url)
        perf("doc-sheet-close.project", .loading, clock.now - mark, phase: true)
        check("doc-sheet-close", .loading, clock.now - start, document, minute: minute)
        #expect(model.projects.isEmpty && model.tabs.isEmpty)
        #expect(await project.session.isClosed)

        // The tab's scene request split into its session calls, on a fresh store (file cache warm): the sheet's parse, the
        // variant context (it reads the hierarchy of every sheet) and the scene build.
        let split = try await ProjectSession.open(url, store: DocumentStore(recovery: RecoveryStore(directory: folder.appending(path: "Recovery2"), delay: .seconds(3600))))
        mark = clock.now
        _ = try await split.sheetEditor(at: file.path)
        perf("doc-sheet-open-split.parse", .loading, clock.now - mark, phase: true)
        mark = clock.now
        _ = try await split.schematicContext(variant: nil, sheet: file.path)
        perf("doc-sheet-open-split.context", .loading, clock.now - mark, phase: true)
        mark = clock.now
        _ = try await split.sheetScene(at: file.path, variant: nil)
        perf("doc-sheet-open-split.scene", .loading, clock.now - mark, phase: true)
        await split.close()
    }
}
