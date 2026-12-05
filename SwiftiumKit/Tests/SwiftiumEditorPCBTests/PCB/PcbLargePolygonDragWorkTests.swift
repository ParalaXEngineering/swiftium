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
/// DF-1363: polygon handle drags on the TI board (`ti-tmds62levm`, a copy), through the board controller's canvas hooks as the
/// app's pointer calls them: a corner drag (`pcb-large-polygon-vertex-drag`, `BoardDelta.polygonReshaped`) and a straight edge
/// dragged parallel to itself (`pcb-large-polygon-edge-drag`, `BoardDelta.polygonEdgeMoved`), then the polygon turned at rest
/// (`pcb-large-polygon-rotate`, pcb-rotate R2: `rotate`, `reload`). Drag phases: `press` (the polygon's pour
/// pieces found once), `drag` (10 samples, each preview awaited), `release` (the commit through the constraints model), `reload`
/// (the tab's reload). Then the polygon deleted (`pcb-large-polygon-delete`, DF-1460: `release` the Delete commit, `reload`). Work
/// counts gated against `tools/perf-baseline.json`; timing advisory. Corpus-gated.
@MainActor @Suite struct PcbLargePolygonDragWorkTests {
    @Test(.timeLimit(.minutes(8))) func polygonDragWork() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: PcbLargeBoardWorkTests.board)
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-polygon-" + UUID().uuidString)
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
        model.repoursAfterEdits = { false }   // the repour phase measures it; the release stays the drag commit alone
        model.start(project)
        let deadline = clock.now + .seconds(60)
        while model.stackup == nil, !Task.isCancelled, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.stackup != nil, "constraints model never published its stackup: \(model.error ?? "no error")")
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .pcb })
        let viewer = PcbViewer(tab: tab, project: project); viewer.editor.constraints = model
        defer { viewer.cancel(); model.cancel() }
        await viewer.waitUntilLoaded()
        // One live pass before the drags: the vertex drag's preview computes its markers against that live state. ponytail: the first
        // reload turns the live check off, so the edge drag previews with no live state (a second ~50 s pass to measure it with one).
        await viewer.liveChecked()
        _ = await model.repourPours()
        // B1873: the model's open-time pour engine warm-up (utility priority, started by its first install) too: left running
        // under load, each publication restarts its whole-board build on the newer version, inside a measured phase.
        await model.pourEngineWarmed()
        let controls = viewer.controls

        var phases: [(name: String, elapsed: Duration, timed: Bool)] = [], counts: [String: Int] = [:]
        func phase<T>(_ name: String, timed: Bool = true, _ body: () async throws -> T) async rethrows -> T {
            WorkCount.reset(document)
            let start = clock.now
            let value = try await body()
            phases.append((name, clock.now - start, timed))
            counts.merge(PerfBaseline.work(document, prefix: name + "."), uniquingKeysWith: +)
            return value
        }
        /// One drag of polygon `id` grabbed at `grab`, moved by `offset(step)` over 10 samples, released and reloaded.
        func drag(_ scenario: String, _ id: PolygonID, grab: ScenePoint, offset: (Int) -> ScenePoint) async throws {
            viewer.select(.polygon(id))
            let base = try #require(viewer.board?.version)
            let pressed = await phase("press") { controls.onEditBegin?(grab, 1_000, false) == true }
            try #require(pressed, "\(viewer.editor.error ?? "the press missed the handle")")
            await phase("drag") { for step in 1...10 { controls.onEditChange?(offset(step)); await viewer.editor.previewed() } }
            #expect(!controls.editOverlay.isEmpty && controls.hidden.contains(.polygon(id.slot)))
            await editor.awaitBackgroundWriter()
            await phase("release") {
                controls.onEditEnd?(offset(10))
                let limit = clock.now + .seconds(60)
                while viewer.editor.error == nil, model.shownVersion == base, !Task.isCancelled, clock.now < limit { try? await Task.sleep(for: .milliseconds(2)) }
            }
            try #require(viewer.editor.error == nil && model.shownVersion != base, "\(model.error ?? viewer.editor.error ?? "no commit")")
            await phase("repour", timed: false) { _ = await model.repourPours() }
            viewer.liveCheckEnabled = false  // the reload's publish starts no live task: its row compares stay out of `reload`
            await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
            for p in phases { print(PerfBaseline.line(scenario + "." + p.name, .interactive, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
            PerfBaseline.check(scenario, .interactive, phases.filter(\.timed).reduce(.zero) { $0 + $1.elapsed }, counts)
            phases = []; counts = [:]
        }

        // The first polygon with a straight edge between straight edges (an edge handle); its outline rows from the board.
        func outline(_ id: PolygonID) throws -> [ShapeVertex] {
            let board = try #require(viewer.board).model
            return Array(board.shapeOutlines[try #require(board.polygons[id]).outline])
        }
        // pcb-arcs A2 gave arc edges and their neighbours handles too: the scenario keeps the straight ones between straight edges.
        func straightHandles(_ rows: [ShapeVertex]) -> [(edge: Int, point: ScenePoint)] {
            let c = Array(BoardDelta.polygonCorners(rows))
            return BoardDelta.polygonEdgeHandles(rows).filter { h in [h.edge + c.count - 1, h.edge, h.edge + 1].allSatisfy { !c[$0 % c.count].isArc } }
        }
        let first = try #require(viewer.model).polygons.ids.first { !straightHandles((try? outline($0)) ?? []).isEmpty }
        let id = try #require(first, "no polygon with an edge handle on the board")
        let corners = Array(BoardDelta.polygonCorners(try outline(id)))
        let pieces = BoardDelta.pieces(ofPolygon: id.slot, in: try #require(viewer.model))
        print("PERF-NOTE pcb-large-polygon-drag polygon=\(id.slot) corners=\(corners.count) pieces=\(pieces.count)")

        // Corner 0 dragged diagonally by 10 mil in 10 steps (1 mil each).
        let corner = ScenePoint(x: Double(corners[0].x), y: Double(corners[0].y))
        try await drag("pcb-large-polygon-vertex-drag", id, grab: corner) { ScenePoint(x: corner.x + 10_000 * Double($0), y: corner.y + 10_000 * Double($0)) }

        // The longest handled edge, dragged across itself by 10 mil in 10 steps (outward is not known, the offset's sign is the edge's normal).
        let rows = try outline(id), handles = straightHandles(rows), all = Array(BoardDelta.polygonCorners(rows))
        let edge = try #require(handles.max { a, b in
            func length(_ h: (edge: Int, point: ScenePoint)) -> Double {
                let p = all[h.edge], q = all[(h.edge + 1) % all.count]; return hypot(Double(q.x - p.x), Double(q.y - p.y))
            }
            return length(a) < length(b)
        })
        let p = all[edge.edge], q = all[(edge.edge + 1) % all.count], length = hypot(Double(q.x - p.x), Double(q.y - p.y))
        let normal = (x: -Double(q.y - p.y) / length, y: Double(q.x - p.x) / length)
        try await drag("pcb-large-polygon-edge-drag", id, grab: edge.point) { ScenePoint(x: edge.point.x + normal.x * 10_000 * Double($0), y: edge.point.y + normal.y * 10_000 * Double($0)) }

        // pcb-rotate R2 (`pcb-large-polygon-rotate`): the same polygon turned at rest (Space), one "Rotate" through the queue
        // (`BoardDelta.polygonTurned`): `rotate` (the commit), `reload`.
        viewer.select(.polygon(id))
        let base = try #require(viewer.board?.version)
        await editor.awaitBackgroundWriter()
        await phase("rotate") {
            await viewer.editor.rotateSelection()
            let limit = clock.now + .seconds(60)
            while viewer.editor.error == nil, model.shownVersion == base, !Task.isCancelled, clock.now < limit { try? await Task.sleep(for: .milliseconds(2)) }
        }
        try #require(viewer.editor.error == nil && model.shownVersion != base, "\(model.error ?? viewer.editor.error ?? "no commit")")
        _ = await editor.needsRepour()  // B1445: the reload's repour badge query (once per version) lands outside the phase
        await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
        for p in phases { print(PerfBaseline.line("pcb-large-polygon-rotate." + p.name, .interactive, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
        PerfBaseline.check("pcb-large-polygon-rotate", .interactive, phases.reduce(.zero) { $0 + $1.elapsed }, counts)
        phases = []; counts = [:]

        // DF-1460: `polygon` deleted (Delete on the selection), then the reload; the scenario's `release` and `reload` gated.
        func delete(_ scenario: String, _ polygon: PolygonID) async throws {
            viewer.select(.polygon(polygon))
            let deleteBase = try #require(viewer.board?.version)
            await editor.awaitBackgroundWriter()
            await phase("release") {
                await viewer.editor.deleteSelection()
                let limit = clock.now + .seconds(60)
                while viewer.editor.error == nil, model.shownVersion == deleteBase, !Task.isCancelled, clock.now < limit { try? await Task.sleep(for: .milliseconds(2)) }
            }
            try #require(viewer.editor.error == nil && model.shownVersion != deleteBase, "\(model.error ?? viewer.editor.error ?? "no delete")")
            _ = await editor.needsRepour()  // B1445, as the rotate
            await phase("reload") { viewer.load(); await viewer.waitUntilLoaded() }
            #expect(try #require(viewer.model).polygons[polygon] == nil)
            for p in phases { print(PerfBaseline.line(scenario + "." + p.name, .interactive, p.elapsed).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
            PerfBaseline.check(scenario, .interactive, phases.reduce(.zero) { $0 + $1.elapsed }, counts)
            phases = []; counts = [:]
        }
        // The same polygon, unpoured (no repour has landed on it): no pieces to remove (`pcb-large-polygon-delete`).
        try await delete("pcb-large-polygon-delete", id)

        // DF-1427 (1): the first unlocked polygon with pour pieces (a locked one refuses Delete): its repour lands first (untimed, as the app's Repour Selected, then the viewer's
        // reload shows the pieces), so the delete's reload removes the pieces' rows (`pcb-large-polygon-delete-poured`).
        let board = await editor.state().board
        let scene = try #require(viewer.model)
        let pour = try #require(board.polygons.ids.first { board.polygons[$0]?.locked == false && !BoardDelta.pieces(ofPolygon: $0.slot, in: scene).isEmpty })
        await phase("land", timed: false) {
            await model.repour(pours: PcbConstraintsModel.pours([.polygon(pour)], in: board))
            _ = await editor.needsRepour()
            viewer.load(); await viewer.waitUntilLoaded()
        }
        phases = []; counts = [:]
        print("PERF-NOTE pcb-large-polygon-delete-poured polygon=\(pour.slot) pieces=\(BoardDelta.pieces(ofPolygon: pour.slot, in: try #require(viewer.model)).count)")
        try await delete("pcb-large-polygon-delete-poured", pour)
        await project.close()
    }
}
#endif
