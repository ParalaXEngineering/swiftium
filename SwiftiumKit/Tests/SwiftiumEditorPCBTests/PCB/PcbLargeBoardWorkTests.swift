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
/// The TI board (60 MB, `ti-tmds62levm`): what a PCB tab's open, a text's Properties Done and a save do on a large board, through
/// the calls the app makes (`ProjectSession.pcbEditor`, `BoardLoad.load`, `PcbConstraintsModel` start, commit and save), counted
/// per document by `WorkCount` against the `pcb-large-open`, `pcb-large-text-edit` and `pcb-large-save` entries of
/// `tools/perf-baseline.json`, with `PERF-PHASE` wall times per phase (advisory); last, a canvas move drag on a tab's viewer
/// (`pcb-large-move-drag`). Corpus-gated: cancels when the board is absent.
@MainActor @Suite struct PcbLargeBoardWorkTests {
    static let board = "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc"
    private let posix = Locale(identifier: "en_US_POSIX")

    @Test(.timeLimit(.minutes(8))) func largeBoardWork() async throws { try await HeavyTestGate.run { try await largeBoardWorkBody() } }

    private func largeBoardWorkBody() async throws {
        let source = Corpus.root.appending(path: Self.board)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-board-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let clock = ContinuousClock()
        var phases: [(name: String, elapsed: Duration, timed: Bool)] = [], counts: [String: Int] = [:]
        var tracked: DocumentID?
        /// One phase's wall time and its work counts as `<phase>.<kind>`; `timed: false` (the preflight, run while typing) is
        /// left out of the scenario's timing line.
        func phase<T>(_ name: String, timed: Bool = true, _ body: () async throws -> T) async rethrows -> T {
            if let tracked { WorkCount.reset(tracked) }
            let start = clock.now
            let value = try await body()
            phases.append((name, clock.now - start, timed))
            if let tracked { counts.merge(PerfBaseline.work(tracked, prefix: name + "."), uniquingKeysWith: +) }
            return value
        }
        func report(_ scenario: String, _ kind: PerfBaseline.Class, gated: Bool = true) {
            for p in phases { print(PerfBaseline.line(scenario + "." + p.name, kind, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
            // ponytail: an ungated scenario (no baseline entry yet) prints its counts; the baseline owner adds the entry.
            if !gated {
                let total = phases.filter(\.timed).reduce(.zero) { $0 + $1.elapsed }
                print("PERF-NOTE \(scenario) total=\(total) " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            } else { PerfBaseline.check(scenario, kind, phases.filter(\.timed).reduce(.zero) { $0 + $1.elapsed }, counts) }
            phases = []; counts = [:]
        }

        // Open: the parse is uncounted (the document ID is the store's, made by the open); the rest as a PCB tab does it (the
        // picker's spatial index is derived from the parse on, so it is not counted either).
        let editor = try await phase("parse") { try await project.pcbEditor(at: file.path) }
        let document = await editor.current.document.board.document
        // The index derive starts at the parse, on its own task: wait for it, or under load it records `.index` after the tracking.
        _ = try await project.pcb(at: file.path).run(derived: LayerRectQuery(layer: PcbLayer(0x0100_0001), rect: BoundingBox(minX: 0, minY: 0, maxX: 0, maxY: 0)))
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.track(editor.backgroundWork); defer { WorkCount.untrack(editor.backgroundWork) }
        tracked = document
        /// The last commit's full writer run off the actor (plan D7, 1e): untimed, its counts on the session's `backgroundWork` id.
        func background() async {
            let start = clock.now
            await editor.awaitBackgroundWriter()
            phases.append(("background", clock.now - start, false))
            counts.merge(PerfBaseline.work(editor.backgroundWork, prefix: "background."), uniquingKeysWith: +)
            WorkCount.reset(editor.backgroundWork)
            #expect(await editor.state().writerFailure == nil)
        }
        _ = try await phase("info") { try await project.pcbInfo(at: file.path) }
        _ = try await phase("picker") { try await project.pcbPicker(at: file.path) }
        let model = PcbConstraintsModel(path: file.path)
        // Pour R2d: no background repour of the TI pours its edits name (its work and Save's wait would land in any phase).
        model.repoursAfterEdits = { false }
        await phase("constraints") {
            model.start(project)
            let deadline = clock.now + .seconds(60)
            while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        }
        try #require(model.stackup != nil, "constraints model never published its stackup within 60 s: \(model.error ?? "no error")")
        // Repour plan item 3: the model's open-time pour engine build is background work that would end inside whichever window
        // follows, so it is waited here (untimed, its counts under `warmup.`; DF-1546).
        await phase("warmup", timed: false) { await model.pourEngineWarmed() }
        report("pcb-large-open", .loading)

        // Properties Done on a free text: the draft's preflight (while typing), then the commit (`PcbPropertiesDraft.submit`: the
        // modal closes when it returns), then the tab's reload of the new version (`BoardLoad.load`).
        let state = await editor.state(), board = state.board
        let slot = try #require(board.texts.ids.first { board.texts[$0]?.header.component == nil && board.texts[$0]?.text.isEmpty == false }?.slot)
        let ref = try #require(ObjectRef("PcbText(\(slot))", document: document))
        let values = ["Text": (board.texts[ID<PcbText>(document, slot)!]!.text) + "X"]
        let refusal = await phase("preflight", timed: false) { state.preflight([ref], setting: values, unit: .mil, locale: posix) }
        #expect(refusal == nil)
        let made = await phase("commit") { await model.commit(PcbPrimitiveEdit([ref], values, unit: .mil, locale: posix), base: state.version, label: "Text Properties") }
        #expect(made != nil, "\(model.error ?? "")")
        _ = try await phase("reload") { try await BoardLoad.load(file, project: project) }
        await background()
        report("pcb-large-text-edit", .interactive)

        await phase("save") { await model.save() }
        #expect(model.error == nil, "\(model.error ?? "")")
        report("pcb-large-save", .loading)

        // Multi-select edit (the B210 path): one property on 50 pads at once (free pads first), as the Properties modal's Done does:
        // the preflight (while typing, untimed), the commit and the tab's reload.
        let padState = await editor.state(), padBoard = padState.board
        let free = padBoard.pads.ids.filter { padBoard.pads[$0]?.header.component == nil }, owned = padBoard.pads.ids.filter { padBoard.pads[$0]?.header.component != nil }
        let padRefs = (free + owned).prefix(50).compactMap { ObjectRef("Pad(\($0.slot))", document: document) }
        #expect(padRefs.count == 50)
        let padValues = ["Locked": "Yes"]
        let padRefusal = await phase("preflight", timed: false) { padState.preflight(padRefs, setting: padValues, unit: .mil, locale: posix) }
        #expect(padRefusal == nil, "\(padRefusal ?? "")")
        let padMade = await phase("commit") { await model.commit(PcbPrimitiveEdit(padRefs, padValues, unit: .mil, locale: posix), base: padState.version, label: "Pad Properties") }
        #expect(padMade != nil, "\(model.error ?? "")")
        _ = try await phase("reload") { try await BoardLoad.load(file, project: project) }
        await background()
        report("pcb-large-multi-pad-edit", .interactive)

        // Track edit, then its undo and redo, each with the tab's reload.
        let trackState = await editor.state(), trackBoard = trackState.board
        let trackSlot = try #require(trackBoard.tracks.ids.first { trackBoard.tracks[$0]?.header.component == nil && trackBoard.tracks[$0]?.header.polygon == nil }?.slot)
        let trackRef = try #require(ObjectRef("Track(\(trackSlot))", document: document))
        let trackMade = await model.commit(PcbPrimitiveEdit([trackRef], ["Width": "21mil"], unit: .mil, locale: posix), base: trackState.version, label: "Track Properties")
        #expect(trackMade != nil, "\(model.error ?? "")")
        _ = try await BoardLoad.load(file, project: project)
        await phase("undo") { await model.undo() }
        _ = try await phase("reload") { try await BoardLoad.load(file, project: project) }
        report("pcb-large-track-undo", .interactive)
        await phase("redo") { await model.redo() }
        _ = try await phase("reload") { try await BoardLoad.load(file, project: project) }
        report("pcb-large-track-redo", .interactive)

        // Gerber output of the saved board: the Output Job's capture (`fabricationOutput`: validation, geometry, drills) and the
        // files' write. Loading class, no work counts (a fresh capture parses nothing).
        let gerberStart = clock.now
        let output = try await project.fabricationOutput(at: file.path)
        print(PerfBaseline.line("pcb-large-gerber.capture", .loading, clock.now - gerberStart).replacingOccurrences(of: "PERF ", with: "PERF-PHASE "))
        let writeStart = clock.now
        try output.write(to: folder.appending(path: "Gerber"))
        print(PerfBaseline.line("pcb-large-gerber.write", .loading, clock.now - writeStart).replacingOccurrences(of: "PERF ", with: "PERF-PHASE "))
        print(PerfBaseline.line("pcb-large-gerber", .loading, clock.now - gerberStart))
        print("PERF-NOTE pcb-large-gerber files=\(output.files.count)")

        // Move drag (B3): free tracks selected on the tab, dragged through the board controller's canvas hooks (each sample's
        // preview awaited), then released: one Move commit through the constraints model and the tab's reload. The samples build
        // no full scene or spatial index (`drag.scene`, `drag.index` 0); their scene patches and row work are the limits.
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project); viewer.editor.constraints = model
        defer { viewer.cancel() }
        await viewer.waitUntilLoaded()
        // Batch D: the tab's first publish starts the live check's full pass (background); waited here, out of the phases, so
        // the drags preview against it (`drag.drcLands`: the moved rows' lands per sample) and each reload advances it.
        await viewer.liveChecked()
        // DF-853: each viewer publish starts the repour badges' scan (`refreshRepourBadges`: `PcbRepour.needsRepour` compares
        // every row edited since the open, unawaited). Waiting for that version's derived scan here keeps it out of the drag
        // (the viewer's own ask is then a cache hit); before each reload below, the new version's scan is its own `repour` phase.
        _ = await model.repourPours()
        let moveBoard = try #require(viewer.model)
        // DF-1112: a selection of free tracks, vias and pads drags connected; this scenario keeps the in-place move, so 4 tracks
        // and one free arc, fill or text (a mixed selection). The connected selection drag is `pcb-large-selection-drag`.
        let other = [PrimitiveKind.arcs, .fills, .texts].lazy.flatMap { kind -> [ObjectRef] in
            let table = moveBoard.primitiveTables[Int(kind.rawValue)].table
            return (0..<table.header.flags.count).filter { table.isLive($0) }.prefix(200).map { ObjectRef.primitive(moveBoard.document, PrimitiveRef(kind, UInt32($0))) }
        }.first { BoardEditController.refusal([$0], in: moveBoard) == nil }
        var refs = Array(moveBoard.tracks.ids.lazy.map { ObjectRef.primitive(moveBoard.document, PrimitiveRef(.tracks, $0.slot)) }
            .filter { BoardEditController.refusal([$0], in: moveBoard) == nil }.prefix(4))
        try #require(refs.count == 4 && other != nil, "no free arc, fill or text to make the selection mixed")
        refs.append(other!)
        guard case let .primitive(_, firstRef) = refs[0], let first = TrackID(moveBoard.document, firstRef.slot).flatMap({ moveBoard.tracks[$0] }) else { return }
        let press = ScenePoint(x: Double(first.startX + first.endX) / 2, y: Double(first.startY + first.endY) / 2), samples = 10
        viewer.select(Set(refs), extending: false)
        let controls = viewer.controls, moveBase = try #require(viewer.board?.version)
        let began = controls.onEditBegin?(press, 1_000, false) == true
        try #require(began, "\(viewer.editor.error ?? "the press missed the selection")")
        await phase("drag") {
            for step in 1...samples { controls.onEditChange?(ScenePoint(x: press.x + 10_000 * Double(step), y: press.y)); await viewer.editor.previewed() }
        }
        #expect(!controls.editOverlay.isEmpty && controls.hidden.count == refs.count)
        // The earlier edits' background writer runs are done before the commit's own is counted (`background`, 1e).
        await editor.awaitBackgroundWriter(); WorkCount.reset(editor.backgroundWork)
        await phase("commit") {
            controls.onEditEnd?(ScenePoint(x: press.x + 10_000 * Double(samples), y: press.y))
            let deadline = clock.now + .seconds(60)
            while model.shownVersion == moveBase, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        }
        #expect(model.shownVersion != moveBase, "\(model.error ?? viewer.editor.error ?? "")")
        await phase("repour", timed: false) { _ = await model.repourPours() }
        viewer.liveCheckEnabled = false  // the reload's publish starts no live task: its row compares stay out of `reload`
        await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
        await phase("livecheck", timed: false) { viewer.liveCheckEnabled = true; await viewer.liveChecked() }  // the live check's own row compares, not the reload's
        #expect(viewer.board?.version == model.shownVersion && controls.hidden.isEmpty && controls.editOverlay.isEmpty)
        await background()
        report("pcb-large-move-drag", .interactive)

        // Connected drag (C3 3c start): a press on an unselected free track builds its `RouteGraph` window (`press`, DF-1112: a
        // refusal shows on the click); none of 10 samples across it builds a scene, index or picker (`drag`, each preview awaited); the release commits the delta, connectors
        // included (`release`, then `reload`), unless a refusal stops it (no commit, no reload; a Connections6 stream that does not cut into whole records refuses removals). The track: what a press at a track's
        // middle picks (the current layer's first, as a click), first free one with a run of more than one
        // track, from the first 400 tracks (a pick is about 30 ms in Debug on this board).
        viewer.select([], extending: false)
        let dragLoad = try #require(viewer.board), dragBoard = dragLoad.model
        let pick = dragBoard.tracks.ids.prefix(400).lazy.compactMap { id -> (press: ScenePoint, row: Track, graph: RouteGraph)? in
            guard let row = dragBoard.tracks[id], row.startX == 8_309_168 else { return nil }  // ponytail: pinned to the baseline's pick on this board (the first-pick drifts with the move drag's rows)
            let mid = ScenePoint(x: Double(row.startX + row.endX) / 2, y: Double(row.startY + row.endY) / 2)
            guard case let .primitive(_, ref)? = dragLoad.picker.candidates(at: mid, tolerance: 4_000, current: controls.currentLayer).first?.object, ref.kind == .tracks,
                  BoardEditController.refusal([.primitive(dragBoard.document, ref)], in: dragBoard) == nil,
                  let graph = try? RouteGraph.window(dragLoad.picker, seeds: [ref]), graph.tracks.count > 1,
                  let picked = TrackID(dragBoard.document, ref.slot).flatMap({ dragBoard.tracks[$0] }) else { return nil }
            return (mid, picked, graph)
        }.first
        let (dragPress, dragRow, window) = try #require(pick.map { ($0.press, $0.row, $0.graph) })
        let length = hypot(Double(dragRow.endX - dragRow.startX), Double(dragRow.endY - dragRow.startY))
        let normal = (x: -Double(dragRow.endY - dragRow.startY) / length, y: Double(dragRow.endX - dragRow.startX) / length)
        func across(_ step: Int) -> ScenePoint { ScenePoint(x: dragPress.x + normal.x * 10_000 * Double(step), y: dragPress.y + normal.y * 10_000 * Double(step)) }
        let dragBase = dragLoad.version
        let pressed = await phase("press") { controls.onEditBegin?(dragPress, 1_000, false) == true }
        try #require(pressed, "\(viewer.editor.error ?? "the press missed the track")")
        await phase("drag") {
            for step in 1...samples { controls.onEditChange?(across(step)); await viewer.editor.previewed() }
        }
        let dragHidden = controls.hidden.count
        #expect(!controls.editOverlay.isEmpty && dragHidden > 0)
        await phase("release") {
            controls.onEditEnd?(across(samples))
            let deadline = clock.now + .seconds(60)
            while viewer.editor.error == nil, model.shownVersion == dragBase, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        }
        let committed = viewer.editor.error == nil
        #expect(committed ? model.shownVersion != dragBase : viewer.editor.error?.contains("Connections6") == true, "\(model.error ?? viewer.editor.error ?? "")")
        if committed {
            await phase("repour", timed: false) { _ = await model.repourPours() }
            viewer.liveCheckEnabled = false
            await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
            await phase("livecheck", timed: false) { viewer.liveCheckEnabled = true; await viewer.liveChecked() }
        }
        report("pcb-large-track-drag", .interactive)
        print("PERF-NOTE pcb-large-track-drag window=\(window.tracks.count) anchors=\(window.anchors.count) hidden=\(dragHidden) samples=\(samples) committed=\(committed)")

        // DF-1112: a selection of 5 free tracks drags as one connected `.whole` (the copper they meet follows); same phases as the
        // move drag. Gated (`pcb-large-selection-drag`).
        viewer.select([], extending: false)
        let selBoard = try #require(viewer.board).model, selBase = try #require(viewer.board?.version)
        let selRefs = Array(selBoard.tracks.ids.lazy.map { PrimitiveRef(.tracks, $0.slot) }.filter { BoardEditController.draggable($0, in: selBoard) }.prefix(5))
        try #require(selRefs.count == 5)
        guard let selFirst = TrackID(selBoard.document, selRefs[0].slot).flatMap({ selBoard.tracks[$0] }) else { return }
        let selPress = ScenePoint(x: Double(selFirst.startX + selFirst.endX) / 2, y: Double(selFirst.startY + selFirst.endY) / 2)
        viewer.select(Set(selRefs.map { ObjectRef.primitive(selBoard.document, $0) }), extending: false)
        let selPressed = await phase("press") { controls.onEditBegin?(selPress, 1_000, false) == true }
        try #require(selPressed, "\(viewer.editor.error ?? "the press missed the selection")")
        await phase("drag") {
            for step in 1...samples { controls.onEditChange?(ScenePoint(x: selPress.x + 10_000 * Double(step), y: selPress.y)); await viewer.editor.previewed() }
        }
        await phase("release") {
            controls.onEditEnd?(ScenePoint(x: selPress.x + 10_000 * Double(samples), y: selPress.y))
            let deadline = clock.now + .seconds(60)
            while viewer.editor.error == nil, model.shownVersion == selBase, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        }
        if viewer.editor.error == nil {
            await phase("repour", timed: false) { _ = await model.repourPours() }
            viewer.liveCheckEnabled = false
            await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
            await phase("livecheck", timed: false) { viewer.liveCheckEnabled = true; await viewer.liveChecked() }
        }
        report("pcb-large-selection-drag", .interactive)

        // DF-811: an enclosing rectangle around the whole board (every component an owner: the pass's worst case), timed
        // whole and by phase (`selectRectangle`): the
        // objects meeting it, then the owners' other objects (the picker's owner index), then the select (its overlay and
        // highlight). Its work counts are gated (`pcb-large-rect-enclose`, DF-851); timing advisory. For comparison
        // (`scenePass`), `shapes(of:)` for the components selected.
        let b = try #require(viewer.board?.scene.bounds), picker = try #require(viewer.board?.picker)
        let around = SceneBounds(minX: b.minX - b.width / 10, minY: b.minY - b.height / 10, maxX: b.maxX + b.width / 10, maxY: b.maxY + b.height / 10)
        PerfPhase.reset()
        let rectStart = clock.now
        _ = await phase("select") { controls.onRectangle?(around, true, false) }
        let rectTime = clock.now - rectStart, rectPhases = PerfPhase.durations()
        report("pcb-large-rect-enclose", .interactive)
        let owners = viewer.selection.filter { if case .component = $0 { true } else { false } }
        let scanStart = clock.now
        _ = picker.shapes(of: owners)
        /// The rectangle's phases: setup, meeting, owners, then the select (the selection's overlay and highlight within it).
        func split(_ p: [String: Duration]) -> String {
            [("setup", "board.rectangle.setup"), ("meeting", "board.rectangle.meeting"), ("owners", "board.rectangle.owners"), ("select", "board.rectangle.select"),
             ("overlay", "pcb.selection.overlay"), ("highlight", "pcb.selection.highlight")].map { "\($0.0)=\(p[$0.1].map { "\($0)" } ?? "-")" }.joined(separator: " ")
        }
        print("PERF-NOTE pcb-large-rect-enclose total=\(rectTime) \(split(rectPhases)) scenePass=\(clock.now - scanStart) selected=\(viewer.selection.count) components=\(owners.count) objects=\(viewer.board?.scene.objects.count ?? 0)")

        // DF-811: an enclosing rectangle around one component (the first with drawn objects; its objects' bounds plus 10 mil),
        // against the 16 ms bar. Advisory.
        let component = try #require(owners.sorted { $0.description < $1.description }.lazy.map { (ref: $0, shapes: picker.shapes(of: [$0])) }.first { !$0.shapes.isEmpty })
        let corners = component.shapes.flatMap(\.geometry.boundsCorners), margin = 100_000.0
        let one = SceneBounds(minX: corners.map(\.x).min()! - margin, minY: corners.map(\.y).min()! - margin,
                              maxX: corners.map(\.x).max()! + margin, maxY: corners.map(\.y).max()! + margin)
        // From no selection: replacing the whole-board one would time dropping its 156k highlights.
        viewer.select([], extending: false)
        PerfPhase.reset()
        let oneStart = clock.now
        controls.onRectangle?(one, true, false)
        let oneTime = clock.now - oneStart, onePhases = PerfPhase.durations()
        #expect(viewer.selection.contains(component.ref))
        print("PERF-NOTE pcb-large-rect-one-component total=\(oneTime) \(split(onePhases)) selected=\(viewer.selection.count) component=\(component.ref)")

        // save-base (DF-1570): a save after a component move rebases the document on the saved bytes (`rebasesOnSave`): one parse
        // of the saved file. A second copy of the board, opened fresh: on the one above the saved text edits (no rebase) keep a
        // text length change standing since the open, which a component move refuses to save beside. The move is outside the
        // phase (its writer run is waited, its counts dropped); the phase is the session's save.
        let file2 = folder.appending(path: "Board2.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file2)
        let project2 = try await ProjectSession.open(document: file2, store: DocumentStore())
        let editor2 = try await project2.pcbEditor(at: file2.path)
        let current = await editor2.current, board2 = current.document.board
        WorkCount.track(board2.document); defer { WorkCount.untrack(board2.document) }
        WorkCount.track(editor2.backgroundWork); defer { WorkCount.untrack(editor2.backgroundWork) }
        tracked = board2.document
        let movable = try #require(board2.components.ids.first { board2.components[$0]?.locked == false })
        _ = try await editor2.apply([.move(BoardDelta(), components: [movable], dx: 1_000_000, dy: 0)], base: current.token, label: "Move")
        await editor2.awaitBackgroundWriter(); WorkCount.reset(editor2.backgroundWork)
        try await phase("save") { try await editor2.save() }
        report("pcb-large-component-move-save", .loading)
        await project2.close()
        model.cancel()
        await project.close()
    }
}
#endif
