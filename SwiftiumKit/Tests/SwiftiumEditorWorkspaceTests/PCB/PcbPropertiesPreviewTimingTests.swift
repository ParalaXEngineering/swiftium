import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
@testable import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The PCB Properties modal's preview latency (perf-check P2), as the sheet drives it without SwiftUI: each keystroke
/// (`PcbObjectProperties` `.task(id: draft?.changes)`) cancels the previous `refreshPreview` task and starts a new one with the
/// real pause; the scenario runs from the last keystroke to `previewImage` for the final draft, drawn by the app's renderer
/// (`NetProbeRenderer.thumbnail`, installed as at launch). Prints `PERF pcb-<large|small>-preview-<field>` and the `PerfPhase`
/// steps as `PERF-PHASE` lines; the large board also prints `pcb-large-properties-open` (Tab: info, draft load and the opened
/// image, run concurrently as the sheet's two tasks). Target: every preview scenario under 200 ms in Debug (owner); the Tab is
/// advisory. `pcb-large-dimension-edit` (`largeBoardDimensionEdit`) types a From X into a dimension's draft (`renderDimensions`) and
/// also checks the work the keystrokes do (`preview.*` counts: no scene, index or parse). Corpus-gated: cancels without the board, fails then under `SWIFTIUM_QUALIFY_GATES=1`. Wall times: run alone, under the build lock.
@MainActor @Suite(.serialized) struct PcbPropertiesPreviewTimingTests {
    static let large = "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc"
    /// The small board: NewAE CW308T STM32F415 target (2.8 MB; free tracks, vias, pads and texts).
    static let small = "cw308t-stm32f/design/altium_src/CW308T_STM32F415.PcbDoc"
    /// The field typed per scenario, and the table its object comes from.
    static let fields: [(name: String, kind: PrimitiveKind, key: String)] = [
        ("track-width", .tracks, "Width"), ("via-size", .vias, "Diameter"), ("pad-size", .pads, "Size X"), ("text-height", .texts, "Height"),
    ]
    /// `refreshPreview`'s and `draftPreview`'s marks, in run order.
    static let steps = ["debounce", "section", "preflight-wait", "preflight", "edited", "render", "render.queue", "render.old", "render.primitives", "render.scene", "render.draw"]
    private let posix = Locale(identifier: "en_US_POSIX")

    @Test func largeBoardPreview() async throws { try await measure("large", Self.large, open: true) }
    @Test func smallBoardPreview() async throws { try await measure("small", Self.small, open: false) }

    /// The Dimension modal's preview on the large board: three From X values typed 50 ms apart on the first dimension whose
    /// From X lists editable; the keystrokes' `WorkCount`s are the gate (the preview builds no scene).
    @Test func largeBoardDimensionEdit() async throws {
        let source = Corpus.root.appending(path: Self.large)
        guard FileManager.default.fileExists(atPath: source.path) else {
            let reason = "large board missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        PcbViewer.thumbnails = { NetProbeRenderer.thumbnail($0, in: $1, current: $2, palette: $3, flipped: $4, pixels: $5, component: $6) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-properties-preview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appending(path: "B.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        model.start(project)
        await viewer.waitUntilLoaded()
        let deadline = ContinuousClock.now + .seconds(600)
        while model.editor == nil || model.stackup == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(viewer.model != nil && viewer.board != nil && model.editor != nil)
        // B1871: the model's open-time pour engine warm-up builds the whole-board scene in the background (utility priority);
        // under load it ended inside the keystrokes' counts (preview.sceneSlots 66369). Settled here, as `openLargePour` does.
        await model.pourEngineWarmed()
        let board = try #require(viewer.model)
        var found: (ref: ObjectRef, value: Double)?
        for slot in board.dimensionRecords.indices {
            guard let id = DimensionID(board.document, UInt32(slot)) else { continue }
            let ref = ObjectRef.dimension(id)
            guard let draft = PcbPropertiesDraft([ref], editor: model, unit: .mil, locale: posix) else { continue }
            await draft.load()
            if let p = draft.properties.first(where: { $0.key == "From X" && $0.editable && !$0.mixed }),
               let value = PropertyFormat.parse(draft.numericText(p), locale: posix) { found = (ref, value); break }
        }
        guard let (ref, value) = found else { Issue.record("pcb-large-dimension-edit: no dimension with an editable From X"); return }
        viewer.selection = [ref]
        let draft = try #require(PcbPropertiesDraft([ref], editor: model, unit: .mil, locale: posix, renderDimensions: viewer.dimensionPreview()))
        await draft.load()
        let target = Int(value.rounded(.down)) + 1
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        try await keystrokes("pcb-large-dimension-edit", draft, "From X", ["\(target + 2) mil", "\(target + 1) mil", "\(target) mil"]) { PerfBaseline.work(document, prefix: "preview.") }
        #else
        try await keystrokes("pcb-large-dimension-edit", draft, "From X", ["\(target + 2) mil", "\(target + 1) mil", "\(target) mil"])
        #endif
        model.cancel()
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func largeBoardPolygonEdit() async throws { try await HeavyTestGate.run { try await largeBoardPolygonEditBody() } }

    /// Pour-fields P4a, `pcb-large-polygon-preview`: the Polygon modal's live repour on the large board's largest unlocked pour
    /// (`L3-SIG-DGND`): three Fill choices 50 ms apart into a draft drawn by `pourPreview()`; the debounce drops the first two, the
    /// last prepares the engine once (one scene) and repours once, detached. Class background (a repour: 15 s in Debug, 2026-11-21);
    /// the keystrokes' `WorkCount`s are the gate.
    private func largeBoardPolygonEditBody() async throws {
        guard case let (project, viewer, model, board, pour)? = try await openLargePour("pcb-large-polygon-preview") else { return }
        let draft = try #require(PcbPropertiesDraft([.polygon(pour)], editor: model, unit: .mil, locale: posix, renderPour: viewer.pourPreview()))
        await draft.load()
        try #require(draft.previewImage != nil, "no stored-copper image")
        let fill = draft.properties.first { $0.key == "Fill" }
        try #require(fill?.editable == true, "Fill not editable: \(String(describing: fill))")
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        try await keystrokes("pcb-large-polygon-preview", draft, "Fill", ["90 Degree", "Horizontal", "45 Degree"], kind: .background) { PerfBaseline.work(document, prefix: "preview.") }
        #else
        try await keystrokes("pcb-large-polygon-preview", draft, "Fill", ["90 Degree", "Horizontal", "45 Degree"], kind: .background)
        #endif
        model.cancel()
        await project.close()
    }

    @Test(.timeLimit(.minutes(8))) func largeBoardPolygonHatchDone() async throws { try await HeavyTestGate.run { try await largeBoardPolygonHatchDoneBody() } }

    /// DF-1542 (3), `pcb-large-polygon-hatch-done`: Fill 45 Degree on `L3-SIG-DGND` (~14.5k hatch tracks), the preview drawn, then
    /// Done with "Repour polygons after modification" on: from Done to the landed version installed (U3 lands the drawn pieces).
    private func largeBoardPolygonHatchDoneBody() async throws {
        guard case let (project, viewer, model, board, pour)? = try await openLargePour("pcb-large-polygon-hatch-done") else { return }
        model.repoursAfterEdits = { true }
        let draft = try #require(PcbPropertiesDraft([.polygon(pour)], editor: model, unit: .mil, locale: posix, renderPour: viewer.pourPreview()))
        await draft.load()
        draft.edit("Fill", "45 Degree")
        await draft.refreshPreview(after: .zero)
        let clock = ContinuousClock(), start = clock.now
        #if DEBUG
        let document = board.document
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        #endif
        #expect(await draft.commit(), "\(String(describing: draft.error))")
        let committed = clock.now
        await model.settleRepour(within: .seconds(400))
        let landed = clock.now
        #expect(await model.editor?.needsRepour() == [], "the automatic repour landed")
        phase("pcb-large-polygon-hatch-done.commit", committed - start)
        phase("pcb-large-polygon-hatch-done.land", landed - committed)
        #if DEBUG
        PerfBaseline.check("pcb-large-polygon-hatch-done", .background, landed - start, PerfBaseline.work(document))
        #else
        PerfBaseline.check("pcb-large-polygon-hatch-done", .background, landed - start, [:])
        #endif
        model.cancel()
        await project.close()
    }

    /// The large board opened as a PCB tab with its editor settled, and its unlocked pour with the largest outline box; nil when
    /// the corpus lacks the board (cancelled, or an issue under qualifying gates).
    private func openLargePour(_ scenario: String) async throws -> (ProjectSession, PcbViewer, PcbConstraintsModel, Board, PolygonID)? {
        let source = Corpus.root.appending(path: Self.large)
        guard FileManager.default.fileExists(atPath: source.path) else {
            let reason = "large board missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return nil }
            try Test.cancel("\(reason)")
        }
        PcbViewer.thumbnails = { NetProbeRenderer.thumbnail($0, in: $1, current: $2, palette: $3, flipped: $4, pixels: $5, component: $6) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-properties-preview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appending(path: "B.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        model.start(project)
        await viewer.waitUntilLoaded()
        let deadline = ContinuousClock.now + .seconds(600)
        while model.editor == nil || model.stackup == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await model.pourEngineWarmed()
        let board = try #require(viewer.model)
        // The unlocked pour with the largest outline box (the board's pours are mostly locked, `TOP-DGND 2` too).
        func box(_ id: PolygonID) -> Double {
            guard let p = board.polygons[id], !p.locked, !p.isSplitPlane, !p.shelved, p.outline < UInt32(board.shapeOutlines.count) else { return 0 }
            let ring = board.shapeOutlines[p.outline]
            guard let x0 = ring.map(\.x).min(), let x1 = ring.map(\.x).max(), let y0 = ring.map(\.y).min(), let y1 = ring.map(\.y).max() else { return 0 }
            return Double(x1 - x0) * Double(y1 - y0)
        }
        let pour = try #require(board.polygons.ids.max { box($0) < box($1) })
        print("PERF-NOTE \(scenario) pour \(board.polygons[pour]?.name ?? "") box \(Int(box(pour) / 1e8)) mil²")
        viewer.selection = [.polygon(pour)]
        return (project, viewer, model, board, pour)
    }

    private func measure(_ size: String, _ path: String, open: Bool) async throws {
        let source = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: source.path) else {
            let reason = "\(size) board missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        PcbViewer.thumbnails = { NetProbeRenderer.thumbnail($0, in: $1, current: $2, palette: $3, flipped: $4, pixels: $5, component: $6) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-properties-preview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appending(path: "B.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        // As a PCB tab opens: the viewer's scene and the board editor (its background facts settle before timing).
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        model.start(project)
        await viewer.waitUntilLoaded()
        let deadline = ContinuousClock.now + .seconds(600)
        while model.editor == nil || model.stackup == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(viewer.model != nil && viewer.board != nil && model.editor != nil)

        for field in Self.fields {
            let scenario = "pcb-\(size)-preview-\(field.name)"
            // A pad of a component with Lock primitives refuses edits (owner 2026-11-06): unlock its component first, as a user does (untimed).
            if field.kind == .pads { try await unlockPadComponent(viewer, model) }
            let board = try #require(viewer.model)
            guard let found = try await object(field.kind, field.key, board, model) else {
                Issue.record("\(scenario): no object with an editable \(field.key)"); continue
            }
            let (ref, value) = found
            if open, field.kind == .tracks { try await properties("pcb-\(size)-properties-open", ref, viewer, model) }
            viewer.selection = [ref]
            let draft = try #require(PcbPropertiesDraft([ref], editor: model, unit: .mil, locale: posix, render: viewer.draftPreview()))
            await draft.load()
            // Three successive valid values 50 ms apart, ending one mil above the listed value (rounded down).
            let target = Int(value.rounded(.down)) + 1
            try await keystrokes(scenario, draft, field.key, ["\(target + 2) mil", "\(target + 1) mil", "\(target) mil"])
        }
        model.cancel()
        await project.close()
    }

    /// Unlocks the component of the first pad `object` would pick (own or no stack) when it locks its primitives: the commit through the
    /// model, then waits for the viewer to load the new version.
    private func unlockPadComponent(_ viewer: PcbViewer, _ model: PcbConstraintsModel) async throws {
        let board = try #require(viewer.model)
        let stacks = Dictionary(board.pads.ids.compactMap { board.pads[$0]?.stack }.map { ($0, 1) }, uniquingKeysWith: +)
        guard let owner = board.pads.ids.lazy.filter({ id in board.pads[id]?.stack.map { stacks[$0, default: 0] < 2 } ?? true })
            .compactMap({ board.pads[$0]?.header.component }).first(where: { board.components[$0]?.primitivesLocked == true }) else { return }
        let state = try #require(await model.editor?.state())
        let made = await model.commit(PcbPrimitiveEdit([.component(owner)], ["Lock primitives": "No"], unit: .mil, locale: posix), base: state.version, label: "Component Properties")
        try #require(made != nil, "unlock failed: \(model.error ?? "")")
        viewer.load()  // as the tab does after a new version is published
        await viewer.waitUntilLoaded()
        try #require(viewer.model?.components[owner]?.primitivesLocked == false, "viewer never loaded the unlocked component")
    }

    /// The first object of `kind` (free ones first) whose `key` lists editable, with its listed value in mil.
    private func object(_ kind: PrimitiveKind, _ key: String, _ board: Board, _ model: PcbConstraintsModel) async throws -> (ObjectRef, Double)? {
        func refs<S: PrimitiveStorage>(_ table: Table<S>, _ editable: (ID<S.Row>) -> Bool = { _ in true }) -> [ObjectRef] {
            let free = table.ids.filter { table[$0]?.header.component == nil && table[$0]?.header.polygon == nil && editable($0) }
            let owned = table.ids.filter { table[$0]?.header.component != nil && editable($0) }
            return (free.prefix(20) + owned.prefix(20)).map { .primitive(board.document, PrimitiveRef(kind, $0.slot)) }
        }
        let stacks = kind == .pads ? Dictionary(board.pads.ids.compactMap { board.pads[$0]?.stack }.map { ($0, 1) }, uniquingKeysWith: +) : [:]
        let candidates = switch kind {
        case .tracks: refs(board.tracks)
        case .vias: refs(board.vias)
        // A pad sharing a per-layer stack refuses a size edit (`PcbProperties`): pads with none or their own.
        case .pads: refs(board.pads) { id in board.pads[id]?.stack.map { stacks[$0, default: 0] < 2 } ?? true }
        case .texts: refs(board.texts)
        default: [ObjectRef]()
        }
        for ref in candidates {
            guard let draft = PcbPropertiesDraft([ref], editor: model, unit: .mil, locale: posix) else { continue }
            await draft.load()
            if let p = draft.properties.first(where: { $0.key == key && $0.editable && !$0.mixed }),
               let value = PropertyFormat.parse(draft.numericText(p), locale: posix) { return (ref, value) }
        }
        return nil
    }

    /// Tab on `ref`: the sheet's request (info, opened-image closure, draft), then its two tasks at once: the draft's `load` and
    /// the opened image (`propertiesPreview`); ends when both are done.
    private func properties(_ scenario: String, _ ref: ObjectRef, _ viewer: PcbViewer, _ model: PcbConstraintsModel) async throws {
        let clock = ContinuousClock(), start = clock.now
        viewer.selection = [ref]
        _ = try #require(viewer.selectionInfo)
        let preview = viewer.propertiesPreview()
        let draft = try #require(PcbPropertiesDraft([ref], editor: model, unit: .mil, locale: posix, render: viewer.draftPreview()))
        let request = clock.now
        let loading = Task { await draft.load(); return clock.now }
        let drawing = Task { (await preview?(), clock.now) }
        let loaded = await loading.value, (image, drawn) = await drawing.value
        let end = max(loaded, drawn)
        try #require(image != nil && !draft.properties.isEmpty, "\(scenario): no opened image or fields")
        phase(scenario + ".request", request - start)
        phase(scenario + ".load", loaded - request)
        phase(scenario + ".image", drawn - request)
        PerfBaseline.check(scenario, .interactive, end - start, [:])
    }

    /// Each text as one keystroke: the previous refresh task cancelled, the field edited, a new task with the default pause.
    private func keystrokes(_ scenario: String, _ draft: PcbPropertiesDraft, _ key: String, _ texts: [String], kind: PerfBaseline.Class = .interactive,
                            counts: () -> [String: Int] = { [:] }) async throws {
        let clock = ContinuousClock()
        #if DEBUG
        PerfPhase.reset()
        #endif
        var task: Task<Void, Never>?, last = clock.now
        for (i, text) in texts.enumerated() {
            if i > 0 { try await Task.sleep(for: .milliseconds(50)) }
            task?.cancel()
            draft.edit(key, text)
            last = clock.now
            task = Task { await draft.refreshPreview() }
        }
        // To `previewImage` (the writer's preflight for the refusal text runs after it, in the same task).
        let shown = draft.previewImage
        let watch = Task { while draft.previewImage === shown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }; return clock.now }
        await task?.value
        watch.cancel()
        let elapsed = await watch.value - last
        #if DEBUG
        let durations = PerfPhase.durations()
        #else
        let durations: [String: Duration] = [:]  // Release records no phases
        #endif
        // A silent nil (refused draft, no renderer) must never read as fast: no PERF line, the steps reached say where it stopped.
        guard draft.previewImage != nil else {
            let reached = Self.steps.filter { durations["preview." + $0] != nil }
            print("PERF-NOTE \(scenario) no image: \(draft.objects) \(key)=\(texts.last ?? "") preflight=\(draft.preflight ?? "accepted") steps=\(reached)")
            Issue.record("\(scenario): no preview image (preflight: \(draft.preflight ?? "accepted"), steps reached: \(reached))"); return
        }
        for step in Self.steps { if let d = durations["preview." + step] { phase(scenario + "." + step, d) } }
        PerfBaseline.check(scenario, kind, elapsed, counts())
        // Timings are advisory (workflow "Performance"): the perf check flags an interactive scenario over 200 ms.
        if kind == .interactive, elapsed > .milliseconds(200) { print("PERF-NOTE \(scenario) over 200 ms: \(Int(elapsed / .milliseconds(1))) ms") }
    }

    private func phase(_ name: String, _ d: Duration) {
        print(PerfBaseline.line(name, .interactive, d).replacingOccurrences(of: "PERF ", with: "PERF-PHASE "))
    }
}
