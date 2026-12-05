import AltiumFormats
import Foundation
import Metal
import SwiftiumDerived
import SwiftiumEditor
@testable import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The owner's Debug targets on the TI board (60 MB, 18556 texts, 265k tracks), through the app's calls up to a drawable
/// renderer (`MetalBoardCanvas`: `MetalPCBRenderer(scene:textPreparation: .interactive, patching:)`), which
/// `PcbLargeBoardWorkTests` cannot reach (no Render dependency): open < 2 s, a text's Properties Done < 200 ms, save < 2 s.
/// A target not met yet is a known issue naming the measured time (the suite stays green, the gap stays visible; remove the
/// wrapper once met, never raise a target). Prints `PERF pcb-large-target-<open|update|pad-edit|save>` and `PERF-PHASE` lines; the update and pad edit check the patched renderer's work
/// counts (`renderer.<kind>`). Corpus-gated: cancels without
/// the board or a Metal device, fails then under `SWIFTIUM_QUALIFY_GATES=1`. Wall times: run alone, under the build lock.
@MainActor @Suite struct PcbLargeBoardRenderTimingTests {
    private let clock = ContinuousClock()

    private func ms(_ d: Duration) -> Int { Int(d / .milliseconds(1)) }
    private func perf(_ name: String, _ kind: PerfBaseline.Class, _ d: Duration, phase: Bool = false) {
        let line = PerfBaseline.line(name, kind, d)
        print(phase ? line.replacingOccurrences(of: "PERF ", with: "PERF-PHASE ") : line)
    }

    /// The canvas's renderer of `scene` patched from the drawn one, off the main actor, and its work counts as `renderer.<kind>`.
    private static func patchedRenderer(_ scene: PCBScene, from drawn: MetalPCBRenderer) async throws -> (MetalPCBRenderer, [String: Int]) {
        #if DEBUG
        WorkCount.track(scene.document); defer { WorkCount.untrack(scene.document) }
        #endif
        let renderer = try await Task.detached { try MetalPCBRenderer(scene: scene, textPreparation: .interactive, patching: drawn) }.value
        #if DEBUG
        return (renderer, PerfBaseline.work(scene.document, prefix: "renderer."))
        #else
        return (renderer, [:])
        #endif
    }

    /// The time limit includes the wait for `HeavyTestGate` (the heavy suites run one at a time).
    @Test(.timeLimit(.minutes(8))) func largeBoardTargets() async throws { try await HeavyTestGate.run { try await largeBoardTargetsBody() } }

    private func largeBoardTargetsBody() async throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: source.path), MTLCreateSystemDefaultDevice() != nil else {
            let reason = "TI board or Metal device missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-render-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let posix = Locale(identifier: "en_US_POSIX")

        // Open: what must finish before the board is drawn. The tab attaches its board editor (`PcbConstraintsModel.start`)
        // at the same time and finishes in the background (layer refusals, track counts, via groups, stack content); the 3D
        // view builds only when shown.
        var start = clock.now
        let model = PcbConstraintsModel(path: file.path)
        // Pour R2d: no background repour of the TI pours its edits name (its work and Save's wait would land in any phase).
        model.repoursAfterEdits = { false }
        model.start(project)
        _ = try await project.pcbEditor(at: file.path)
        perf("pcb-large-target-open.parse", .loading, clock.now - start, phase: true)
        var mark = clock.now
        let opened = try await BoardLoad.load(file, project: project)
        perf("pcb-large-target-open.load", .loading, clock.now - mark, phase: true)
        // The canvas's staged build (`RendererBuild`): copper first, then the overlays and the other layers, each stage patching
        // the one before; the board shows at the first.
        mark = clock.now
        let openScene = opened.scene, stages = MetalPCBRenderer.openStages(of: openScene, view: PCBViewState())
        var latest: MetalPCBRenderer?, notes: [String] = []
        for (k, only) in stages.enumerated() {
            let stageStart = clock.now, before = latest
            let stage = try await Task.detached { try MetalPCBRenderer(scene: openScene, textPreparation: .interactive, patching: before, only: stages.count > 1 ? only : nil) }.value
            if k == 0 { perf("pcb-large-target-open.firstStage", .loading, clock.now - start, phase: true) }
            notes.append("stage\(k)=\(ms(clock.now - stageStart))ms/\(stage.builtGroups)groups/\(stage.builtObjects)objects")
            latest = stage
        }
        let drawn = try #require(latest)
        #expect(drawn.pendingGroups == 0)
        print("PERF-NOTE pcb-large-target-open renderer \(notes.joined(separator: " "))")
        perf("pcb-large-target-open.renderer", .loading, clock.now - mark, phase: true)
        let open = clock.now - start
        perf("pcb-large-target-open", .loading, open)
        PerfBaseline.expectWithin("pcb-large-target-open", open, .milliseconds(4000)) // owner 2026-11-18: 3.5 s -> 4.0 s (loading action)

        let deadline = clock.now + .seconds(60)
        while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard model.stackup != nil else { Issue.record("constraints model never published its stackup within 60 s: \(model.error ?? "no error")"); model.cancel(); await project.close(); return }
        // Repour plan item 3: the open-time pour engine build ends before the measured edits (the open's own timing is above).
        await model.pourEngineWarmed()

        // Properties Done on a free text, until the canvas can draw the new text: the draft's preflight runs while typing
        // (untimed), then the commit (the modal closes when it returns), the tab's reload of the new version and the
        // renderer patched from the drawn one.
        let editor = try await project.pcbEditor(at: file.path), state = await editor.state(), board = state.board
        let slot = try #require(board.texts.ids.first { board.texts[$0]?.header.component == nil && board.texts[$0]?.text.isEmpty == false }?.slot)
        let ref = try #require(ObjectRef("PcbText(\(slot))", document: board.document))
        let values = ["Text": board.texts[ID<PcbText>(board.document, slot)!]!.text + "X"]
        #expect(state.preflight([ref], setting: values, unit: .mil, locale: posix) == nil)
        start = clock.now
        let made = await model.commit(PcbPrimitiveEdit([ref], values, unit: .mil, locale: posix), base: state.version, label: "Text Properties")
        #expect(made != nil, "\(model.error ?? "")")
        perf("pcb-large-target-update.commit", .interactive, clock.now - start, phase: true)
        mark = clock.now
        let reloaded = try await BoardLoad.load(file, project: project)
        perf("pcb-large-target-update.reload", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        let (patched, updateCounts) = try await Self.patchedRenderer(reloaded.scene, from: drawn)
        perf("pcb-large-target-update.renderer", .interactive, clock.now - mark, phase: true)
        let update = clock.now - start
        print("PERF-NOTE pcb-large-target-update renderer reusedGroups=\(patched.reusedGroups) patchedGroups=\(patched.patchedGroups) builtGroups=\(patched.builtGroups)")
        PerfBaseline.check("pcb-large-target-update", .interactive, update, updateCounts)
        PerfBaseline.expectWithin("pcb-large-target-update", update, .milliseconds(200))

        // Properties Done on one pad's size (the first pad the preflight accepts), through the same commit, reload and patched
        // renderer: its copper on each layer it spans and its drill hole are the only objects the renderer encodes.
        let padState = await editor.state(), padBoard = padState.board, padValues = ["Size X": "41mil"]
        let padRef = try #require(padBoard.pads.ids.lazy.compactMap { ObjectRef("Pad(\($0.slot))", document: padBoard.document) }
            .prefix(200).first { padState.preflight([$0], setting: padValues, unit: .mil, locale: posix) == nil })
        start = clock.now
        let padMade = await model.commit(PcbPrimitiveEdit([padRef], padValues, unit: .mil, locale: posix), base: padState.version, label: "Pad Properties")
        #expect(padMade != nil, "\(model.error ?? "")")
        perf("pcb-large-target-pad-edit.commit", .interactive, clock.now - start, phase: true)
        mark = clock.now
        let padReloaded = try await BoardLoad.load(file, project: project)
        perf("pcb-large-target-pad-edit.reload", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        let (padPatched, padCounts) = try await Self.patchedRenderer(padReloaded.scene, from: patched)
        perf("pcb-large-target-pad-edit.renderer", .interactive, clock.now - mark, phase: true)
        let padEdit = clock.now - start
        print("PERF-NOTE pcb-large-target-pad-edit \(padRef) renderer reusedGroups=\(padPatched.reusedGroups) patchedGroups=\(padPatched.patchedGroups) builtGroups=\(padPatched.builtGroups)")
        PerfBaseline.check("pcb-large-target-pad-edit", .interactive, padEdit, padCounts)
        PerfBaseline.expectWithin("pcb-large-target-pad-edit", padEdit, .milliseconds(200))

        start = clock.now
        await model.save()
        let save = clock.now - start
        #expect(model.error == nil, "\(model.error ?? "")")
        perf("pcb-large-target-save", .loading, save)
        PerfBaseline.expectWithin("pcb-large-target-save", save, .seconds(2))

        // The tab's view model on the saved version (`PcbViewer`, its second load is the viewer's own, not a board open), then the
        // interactions the canvas forwards to it and the frames it prepares. Pad picked for the clicks: the middle one with a net.
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        mark = clock.now
        let viewer = PcbViewer(tab: tab, project: project)
        await viewer.waitUntilLoaded()
        perf("pcb-large-viewer.load", .loading, clock.now - mark, phase: true)
        let picker = try #require(viewer.board?.picker), scene = picker.scene, bounds = scene.bounds
        let pads = scene.objects.filter { if case .pad = $0.geometry { $0.net != nil } else { false } }
        let pad = try #require(pads.isEmpty ? nil : pads[pads.count / 2])
        guard case let .pad(center, _, _, _, _) = pad.geometry else { return }
        var far = PCBViewState(); far.fit(bounds, width: 1600, height: 1000)
        var mid = far, near = far
        mid.center = center; mid.ticksPerPixel = far.ticksPerPixel / 8
        near.center = center; near.ticksPerPixel = far.ticksPerPixel / 64

        // Click selection of one pad at the middle zoom (`CanvasControls.onPick`: candidates, selection, highlight overlay).
        mark = clock.now
        let choices = viewer.controls.onPick?(center, mid.ticksPerPixel, false)
        perf("pcb-large-click-select", .interactive, clock.now - mark)
        print("PERF-NOTE pcb-large-click-select chooser=\(choices?.count ?? -1) selected=\(viewer.selection.count)")
        // DF-50: the canvas rebuilds the selection decorations (constant-pixel frames, dashes and handles, in board ticks) at each
        // zoom step (`MetalBoardCanvas.refreshSelection`), on the main actor: their objects and their small overlay renderer. A
        // PCB selection has none outside edit mode; the worst case is a dashed schematic box of 2,000 dashes an edge, with handles.
        do {
            let unit = mid.ticksPerPixel * 2, side = 1_999 * 7 * unit
            let box = SceneBounds(minX: center.x - side / 2, minY: center.y - side / 2, maxX: center.x + side / 2, maxY: center.y + side / 2)
            let selected = SelectionOverlay(identity: .schematic(.init(scene.document, 0)!), boxes: [box], schematic: true, color: SelectionOverlay.green)
            mark = clock.now
            let decorations = selected.decorations(unit: unit)
            let layers = decorations.map(\.layer).reduce(into: [SceneLayer]()) { if !$0.contains($1) { $0.append($1) } }
            let overlay = PCBScene(objects: decorations, semanticLayers: layers, bounds: bounds, document: scene.document)
            _ = try MetalPCBRenderer(scene: overlay, device: patched.device, objectColors: true, textPreparation: .interactive)
            perf("pcb-large-zoom-step.decorations", .interactive, clock.now - mark, phase: true)
            print("PERF-NOTE pcb-large-zoom-step decorations=\(decorations.count)")
        }
        viewer.select(nil)

        // Net highlight: the net's name resolved on the scene (colours, dim, frame), then the overlay renderer the canvas builds off
        // the main actor from `controls.netOverlayObjects` (`rebuildNetOverlay`).
        let netName = try #require(pad.net.flatMap { viewer.model?.nets[$0]?.name })
        start = clock.now; mark = start
        viewer.netStyle = NetStyle(highlighted: [netName], rawPCBHighlight: true)
        perf("pcb-large-net-highlight.resolve", .interactive, clock.now - mark, phase: true)
        mark = clock.now
        // The canvas draws the objects `resolveNets` supplied (`controls.netOverlayObjects`), so no scene rescan here.
        let lit = try #require(viewer.controls.netOverlayObjects), device = patched.device
        let overlay = try await Task.detached {
            let overlay = PCBScene(objects: lit, semanticLayers: scene.layers, bounds: bounds, document: scene.document)
            _ = try MetalPCBRenderer(scene: overlay, device: device, objectColors: true, textPreparation: .interactive)
            return lit.count
        }.value
        perf("pcb-large-net-highlight.overlay", .interactive, clock.now - mark, phase: true)
        perf("pcb-large-net-highlight", .interactive, clock.now - start)
        print("PERF-NOTE pcb-large-net-highlight net=\(netName) litObjects=\(overlay)")
        viewer.netStyle = NetStyle()

        // S3: today's per-overlay renderer on 1,000 objects spread evenly over the scene (cost of an overlay of that size).
        do {
            let stride = max(1, scene.objects.count / 1_000)
            let picked = Array(scene.objects.enumerated().filter { $0.offset % stride == 0 }.prefix(1_000).map(\.element))
            let began = clock.now
            mark = began
            let overlay = PCBScene(objects: picked, semanticLayers: scene.layers, bounds: bounds, document: scene.document)
            let renderer = try MetalPCBRenderer(scene: overlay, device: patched.device, objectColors: true, textPreparation: .interactive)
            perf("pcb-large-overlay-1000.build", .interactive, clock.now - mark, phase: true)
            let overlayTarget = try renderer.makeTarget(width: 1600, height: 1000)
            _ = try renderer.draw(to: overlayTarget, view: far)
            mark = clock.now
            _ = try renderer.draw(to: overlayTarget, view: far)
            perf("pcb-large-overlay-1000.draw", .interactive, clock.now - mark, phase: true)
            perf("pcb-large-overlay-1000", .interactive, clock.now - began)
            print("PERF-NOTE pcb-large-overlay-1000 objects=\(picked.count)")
        }

        // Frame preparation (CPU: culling and encoding; the command buffer is never committed, the GPU is not measured) at three
        // zoom levels, after one unmeasured frame; then a copper layer hidden and shown again, each with its frame.
        let target = try patched.makeTarget(width: 1600, height: 1000)
        _ = try patched.draw(to: target, view: far)
        for (name, view) in [("far", far), ("mid", mid), ("near", near)] {
            mark = clock.now
            let frame = try patched.draw(to: target, view: view)
            perf("pcb-large-frame-" + name, .interactive, clock.now - mark)
            print("PERF-NOTE pcb-large-frame-\(name) cpuEncodeMs=\(String(format: "%.1f", frame.cpuEncodeMilliseconds)) drawCalls=\(patched.lastDrawCalls)")
        }
        let top = PcbLayer(0x0100_0001)
        start = clock.now
        viewer.controls.hiddenLayers = [top]
        var hidden = mid; hidden.hiddenLayers = viewer.controls.hiddenLayers
        _ = try patched.draw(to: target, view: hidden)
        perf("pcb-large-layer-toggle.hide", .interactive, clock.now - start, phase: true)
        mark = clock.now
        viewer.controls.hiddenLayers = []
        _ = try patched.draw(to: target, view: mid)
        perf("pcb-large-layer-toggle.show", .interactive, clock.now - mark, phase: true)
        perf("pcb-large-layer-toggle", .interactive, clock.now - start)

        model.cancel()
        await project.close()
    }
    /// The medium board (LimeSDR USB 1v4) opened as the TI board's tab does: the editor's parse with the constraints model, the
    /// scene load and the first renderer. Measurement only (`pcb-medium-open`).
    @Test(.timeLimit(.minutes(8))) func mediumBoardOpen() async throws { try await HeavyTestGate.run { try await mediumBoardOpenBody() } }

    private func mediumBoardOpenBody() async throws {
        let source = Corpus.root.appending(path: "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc")
        guard FileManager.default.fileExists(atPath: source.path), MTLCreateSystemDefaultDevice() != nil else {
            let reason = "LimeSDR board or Metal device missing: \(source.path)"
            if Corpus.qualifyingGates { Issue.record("\(reason)"); return }
            try Test.cancel("\(reason)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-medium-render-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let start = clock.now
        let model = PcbConstraintsModel(path: file.path)
        model.start(project)
        _ = try await project.pcbEditor(at: file.path)
        perf("pcb-medium-open.parse", .loading, clock.now - start, phase: true)
        var mark = clock.now
        let opened = try await BoardLoad.load(file, project: project)
        perf("pcb-medium-open.load", .loading, clock.now - mark, phase: true)
        mark = clock.now
        _ = try await Task.detached { try MetalPCBRenderer(scene: opened.scene, textPreparation: .interactive) }.value
        perf("pcb-medium-open.renderer", .loading, clock.now - mark, phase: true)
        perf("pcb-medium-open", .loading, clock.now - start)
        // DF-1546 (3): the open's background pour engine build (started at the model's first install, beside the parse, load
        // and renderer above): what is left of it after the open, and its end from the start.
        mark = clock.now
        await model.pourEngineWarmed()
        perf("pcb-medium-open.warmup", .loading, clock.now - mark, phase: true)
        print("PERF-NOTE pcb-medium-open objects=\(opened.scene.objects.count) warmed=\(clock.now - start)")
        model.cancel()
        await project.close()
    }
}
