import AltiumFormats
import CoreGraphics
import Foundation
@testable import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// B3 `BoardEditController` on the generated binary board (`PcbPrimitiveFixture`): Track(0) free at y 0 from x 0 to 100 mil,
/// Track(1) a piece of Polygon(0) at y 50 mil, Track(2) U1's at y 100 mil, Track(3) locked at y 150 mil, Via(0) at (300, 0) mil.
/// Serialized: Copy, Cut and Paste go through one board clipboard shared by every window; a polygon copy from another test's
/// board no longer pastes here (pcb-paste C1), so a concurrent test's Copy would empty a Paste.
@MainActor @Suite(.serialized) struct BoardEditControllerTests {
    @MainActor struct Fixture {
        let folder: URL, project: ProjectSession, viewer: PcbViewer, model: PcbConstraintsModel
        var document: DocumentID { viewer.model!.document }
        func ref(_ kind: PrimitiveKind, _ slot: UInt32) -> ObjectRef { .primitive(document, PrimitiveRef(kind, slot)) }
        func close() async { model.cancel(); viewer.cancel(); await project.close(); try? FileManager.default.removeItem(at: folder) }
    }

    /// The board loaded in a viewer, with its editing session wired (`editing`) or not (read only).
    private func open(_ data: Data = PcbPrimitiveFixture.data, editing: Bool = true) async throws -> Fixture {
        let (folder, _) = try pcbProject(Array(data))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        if editing { model.start(project); viewer.editor.constraints = model }
        for _ in 0..<800 where viewer.board == nil || editing && (model.editor == nil || model.stackup == nil) { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.board != nil && (!editing || model.editor != nil && model.stackup != nil))
        await viewer.liveChecked()  // the first live pass builds a scene in the background: settle it before any test tracks WorkCount
        // B1870: so does the model's open-time pour engine warm-up (started by its first install, before `stackup`); left running
        // under load, a publication moves it to the edited version, whose whole-board scene then lands in a tracked phase.
        await model.pourEngineWarmed()
        return Fixture(folder: folder, project: project, viewer: viewer, model: model)
    }

    private func point(_ x: Double, _ y: Double) -> ScenePoint { ScenePoint(x: x, y: y) }
    private func trackX(_ b: Fixture) -> [Int64]? { b.viewer.model?.tracks[TrackID(b.document, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } }

    @Test func clickRectangleAndExtendSelect() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, polygon = ObjectRef.polygon(PolygonID(b.document, 0)!), component = ObjectRef.component(ComponentID(b.document, 0)!)
        // The click stays the viewer's (`onPick`): select, then Shift adds.
        _ = controls.onPick?(point(500_000, 0), 1_000, false)
        _ = controls.onPick?(point(3_000_000, 0), 1_000, true)
        #expect(b.viewer.selection == [b.ref(.tracks, 0), b.ref(.vias, 0)])
        // A rectangle starts on empty canvas only.
        #expect(controls.onRectangleBegin?(point(-500_000, -500_000), 1_000) == true && controls.onRectangleBegin?(point(500_000, 0), 1_000) == false)
        // Enclosing (left to right): Track(0) only; crossing (right to left): a pour piece selects its polygon, a component's
        // net-less track its component; extending adds.
        controls.onRectangle?(SceneBounds(minX: -200_000, minY: -100_000, maxX: 1_200_000, maxY: 100_000), true, false)
        #expect(b.viewer.selection == [b.ref(.tracks, 0)])
        controls.onRectangle?(SceneBounds(minX: 400_000, minY: 400_000, maxX: 600_000, maxY: 600_000), false, false)
        #expect(b.viewer.selection == [polygon])
        controls.onRectangle?(SceneBounds(minX: 400_000, minY: 950_000, maxX: 600_000, maxY: 1_050_000), false, true)
        #expect(b.viewer.selection == [polygon, component])
        // Enclosing only part of Track(0) selects nothing.
        controls.onRectangle?(SceneBounds(minX: -200_000, minY: -100_000, maxX: 600_000, maxY: 100_000), true, false)
        #expect(b.viewer.selection.isEmpty)
        // A component is enclosed only with all its objects: U1's Track(2) alone (its Pad(0) lies outside) selects nothing, and
        // a rectangle around Track(2) and Pad(0) selects the component.
        controls.onRectangle?(SceneBounds(minX: -200_000, minY: 900_000, maxX: 1_200_000, maxY: 1_100_000), true, false)
        #expect(!b.viewer.selection.contains(component))
        controls.onRectangle?(SceneBounds(minX: -200_000, minY: 900_000, maxX: 1_400_000, maxY: 4_400_000), true, false)
        #expect(b.viewer.selection.contains(component))
    }

    /// The canvas keeps the edit overlay until it draws the scene of the viewer's newest revision (G4), so the viewer tells it.
    @Test func theCanvasIsToldTheSceneRevision() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        #expect(b.viewer.revision > 0 && b.viewer.controls.sceneRevision == b.viewer.revision)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.controls.sceneRevision == b.viewer.revision)
    }

    @Test func movePreviewsEscapeRestoresAndBuildsNoSceneOrIndex() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, track = b.ref(.tracks, 0), version = b.viewer.board?.version
        b.viewer.select(track); b.viewer.editor.snap = false
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true && b.viewer.editor.error == nil)
        for step in 1...5 { controls.onEditChange?(point(500_000 + 20_000 * Double(step), 6_000 * Double(step))) }
        await b.viewer.editor.previewed()
        #if DEBUG
        let work = PerfBaseline.work(b.document)
        #expect(work["work.scene"] == 0 && work["work.index"] == 0 && work["work.scenePatch"] == 0, "\(work)")
        #endif
        #expect(controls.hidden == [.pcb(PrimitiveRef(.tracks, 0))])
        #expect(!controls.editOverlay.isEmpty && controls.editOverlay.allSatisfy { $0.identity == .pcb(PrimitiveRef(.tracks, 0)) })
        let moved = controls.editOverlay.compactMap { if case let .track(start, end, _) = $0.geometry { [start.x, start.y, end.x, end.y] } else { nil } }
        #expect(moved.contains([100_000, 30_000, 1_100_000, 30_000]), "\(moved)")
        // The selection highlight follows the preview.
        #expect(controls.selection?.shapes.allSatisfy { $0.identity == .pcb(PrimitiveRef(.tracks, 0)) } == true && controls.selection?.shapes.count == controls.editOverlay.count)
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty && b.viewer.board?.version == version && !b.model.dirty)
        #expect(b.viewer.selection == [track])
    }

    @Test func commitThenUndoThroughTheConstraintsModel() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, before = try #require(b.viewer.board?.version)
        b.viewer.select(b.ref(.tracks, 0)); b.viewer.editor.snap = false
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditChange?(point(550_000, 10_000))
        controls.onEditEnd?(point(600_000, 30_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.model.dirty)
        // Until the viewer shows the version the commit made, the preview stays (never at both places, nor at neither).
        #expect(controls.hidden == [.pcb(PrimitiveRef(.tracks, 0))] && !controls.editOverlay.isEmpty)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.board?.version != before && trackX(b) == [100_000, 30_000, 1_100_000, 30_000])
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty && b.viewer.editor.error == nil)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(trackX(b) == [0, 0, 1_000_000, 0] && !b.model.dirty)
    }

    /// 3b (E1a): with the Track tool, three clicks (the first on Track(0), GND) then Done place a two-segment chain as one
    /// "Place Track" commit (one undo step removes both); the object in progress is previewed up to the pointer on a fork (the
    /// shown version's track slots unchanged until the commit, no scene or index build); Escape drops the object in progress
    /// and commits nothing, a second Escape returns to Select; the Place tools are offered on an editable board only.
    @Test func aTrackChainPlacesAsOneCommitAndEscapeDropsIt() async throws {
        // Structural edits need the record-count headers (`headers: true`, pitfalls).
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, before = try #require(b.viewer.board?.version), slots = try #require(b.viewer.model?.tracks.slotCount)
        #expect(editor.tools == [.select, .track, .arc, .via, .pad, .fill, .region, .text] && controls.currentLayer == PcbLayer(0x0100_0001))
        editor.tool = .track
        #expect(controls.placing && editor.placing.count == nil && !editor.placing.inProgress)
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        // Clicks on the 5 mil grid; a press starts no move or rectangle while a tool is active.
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == false && controls.onRectangleBegin?(point(500_000, 0), 1_000) == false)
        #expect(controls.onPick?(point(500_000, 0), 1_000, false).isEmpty == true && editor.error == nil)
        controls.onHover?(point(500_000, 300_000))
        await editor.previewed()
        #expect(editor.placing.points == [.init(x: 500_000, y: 0)])
        #expect(segments(controls.editOverlay) == [[500_000, 0, 500_000, 300_000]] && controls.hidden.isEmpty, "\(segments(controls.editOverlay))")
        #expect(b.viewer.model?.tracks.slotCount == slots && b.viewer.board?.version == before && !b.model.dirty, "the preview consumes no live slot")
        _ = controls.onPick?(point(500_000, 300_000), 1_000, false)
        _ = controls.onPick?(point(800_000, 300_000), 1_000, false)
        await editor.previewed()
        #expect(editor.placing.points.count == 3 && segments(controls.editOverlay) == [[500_000, 0, 500_000, 300_000], [500_000, 300_000, 800_000, 300_000]])
        #if DEBUG
        let work = PerfBaseline.work(b.document)
        #expect(work["work.scene"] == 0 && work["work.index"] == 0 && work["work.scenePatch"] == 0, "\(work)")
        #endif
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.model.dirty && editor.tool == .track && !editor.placing.inProgress && editor.error == nil, "\(editor.error ?? "no error") / \(b.model.error ?? "no model error")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let model = try #require(b.viewer.model)
        #expect(model.tracks.count == 10 && model.tracks[TrackID(b.document, 8)!]?.header.net?.slot == 0 && model.tracks[TrackID(b.document, 8)!]?.header.layer == PcbLayer(0x0100_0001))
        #expect(model.tracks[TrackID(b.document, 9)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [500_000, 300_000, 800_000, 300_000])
        let undos = await b.model.editor?.state().undoCount
        #expect(undos == 1 && controls.editOverlay.isEmpty)
        // Escape drops the object in progress (nothing commits); a second Escape leaves the tool.
        _ = controls.onPick?(point(0, 1_000_000), 1_000, false)
        #expect(editor.placing.inProgress)
        controls.onDeselect?()
        #expect(!editor.placing.inProgress && editor.tool == .track && controls.editOverlay.isEmpty)
        controls.onDeselect?()
        #expect(editor.tool == .select && !controls.placing)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let left = await b.model.editor?.state().undoCount
        #expect(b.viewer.model?.tracks.count == 8 && !b.model.dirty && left == 0)
    }

    /// DF-1116: a click while a placement's commit settles is kept and placed once the committed version shows.
    @Test func aClickDuringTheSettleIsQueuedAndPlaced() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        let vias = try #require(b.viewer.model).vias.count
        editor.tool = .via
        _ = controls.onPick?(point(0, 1_000_000), 1_000, false)
        _ = controls.onPick?(point(2_000_000, 1_000_000), 1_000, false)
        for _ in 0..<3 { b.viewer.load(); await b.viewer.waitUntilLoaded(); try await Task.sleep(for: .milliseconds(100)) }
        #expect(b.viewer.model?.vias.count == vias + 2 && editor.error == nil)
    }

    /// 3d (E2): the Track tool is a route head. From a click on Fill(0) (VCC) the head to the pointer shows the 45 degree corner,
    /// then the modes Shift+Space (`cycleCornerMode`) and Space (`turnPlacement`) give, with the violation markers of the live
    /// state where the run crosses GND's Track(0) (DF-1115 closed) and no live slot consumed; `+` (`switchLayer`) moves the current
    /// layer to Mid-Layer 1 and the finished route is one commit of a Top track, a via at the switch and a Mid-Layer 1 track, all on
    /// VCC and 6 mil wide (no Width rule, a fill under the first click); undo removes all of it.
    @Test func aRouteCornersSwitchesLayerWithAViaAndPreviewsViolationsAsOneCommit() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, before = try #require(b.viewer.board?.version), top = PcbLayer(0x0100_0001), mid = PcbLayer(0x0100_0002)
        #expect(!editor.switchLayer(by: 1) && controls.currentLayer == top, "no head: the rail cycles as usual")
        editor.tool = .track
        #expect(editor.cornerMode == .diagonal && !editor.cornerSwapped && editor.canTurnPlacement && !editor.switchLayer(by: 1))
        _ = controls.onPick?(point(4_300_000, 150_000), 1_000, false)
        controls.onHover?(point(500_000, 0))
        await editor.previewed()
        #expect(segments(controls.editOverlay) == [[4_300_000, 150_000, 650_000, 150_000], [650_000, 150_000, 500_000, 0]], "\(segments(controls.editOverlay))")
        #expect(!controls.previewMarkers.isEmpty, "the run onto Track(0) (GND) violates Clearance against the live state")
        #expect(b.viewer.board?.version == before && !b.model.dirty && b.viewer.model?.tracks.slotCount == 8, "the preview consumes no live slot")
        #expect(editor.routeStatus == "Route: 45 degrees")
        editor.cycleCornerMode()
        #expect(editor.routeStatus == "Route: 45 degrees, arc corners")
        await editor.previewed()
        #expect(editor.cornerMode == .diagonalArc && controls.editOverlay.contains { if case .arc = $0.geometry { true } else { false } }, "the corner is an arc")
        editor.cornerMode = .orthogonal
        editor.turnPlacement(quarterTurns: 1, flip: false)
        #expect(editor.routeStatus == "Route: 90 degrees, legs swapped")
        await editor.previewed()
        #expect(editor.cornerSwapped && segments(controls.editOverlay) == [[4_300_000, 150_000, 4_300_000, 0], [4_300_000, 0, 500_000, 0]], "\(segments(controls.editOverlay))")
        editor.turnPlacement(quarterTurns: 1, flip: false)
        // Up to (430, 100) mil, then `+`: the next run goes on Mid-Layer 1 with a via at the last click.
        _ = controls.onPick?(point(4_300_000, 1_000_000), 1_000, false)
        #expect(editor.switchLayer(by: 1) && controls.currentLayer == mid)
        controls.onHover?(point(5_000_000, 1_000_000))
        await editor.previewed()
        #expect(controls.editOverlay.contains { $0.identity.pcb?.kind == .vias } && controls.editOverlay.contains { $0.layer.pcb == mid }, "the via and the Mid-Layer 1 run preview")
        _ = controls.onPick?(point(5_000_000, 1_000_000), 1_000, false)
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && editor.tool == .track && !editor.placing.inProgress && editor.error == nil, "\(editor.error ?? "no error") / \(b.model.error ?? "no model error")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let model = try #require(b.viewer.model), d = b.document
        #expect(model.tracks.count == 10 && model.vias.count == 3 && model.arcs.count == 1)
        let first = model.tracks[TrackID(d, 8)!], second = model.tracks[TrackID(d, 9)!], via = model.vias[ViaID(d, 2)!]
        #expect(first?.header.layer == top && first?.header.net?.slot == 1 && first?.width == 60_000 && first.map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [4_300_000, 150_000, 4_300_000, 1_000_000])
        #expect(second?.header.layer == mid && second?.header.net?.slot == 1 && second.map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [4_300_000, 1_000_000, 5_000_000, 1_000_000])
        #expect(via?.x == 4_300_000 && via?.y == 1_000_000 && via?.header.net?.slot == 1 && via?.startLayer == top && via?.endLayer == PcbLayer(0x0100_FFFF))
        #expect(await b.model.editor?.state().undoCount == 1)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.tracks.count == 8 && b.viewer.model?.vias.count == 2 && !b.model.dirty)
    }

    /// Backspace (`undoVertex`) removes the last placed route vertex down to the start point; the route stays active, Delete at rest is unchanged.
    @Test func backspaceRemovesTheLastRouteVertexDownToTheStart() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        editor.tool = .track
        #expect(!editor.canUndoVertex)
        for p in [(6_000_000.0, 6_000_000.0), (7_000_000, 6_000_000), (7_000_000, 7_000_000)] { _ = controls.onPick?(point(p.0, p.1), 1_000, false) }
        #expect(editor.placing.points.count == 3 && editor.canUndoVertex)
        let second = editor.placing.points[1]
        editor.undoVertex()
        #expect(editor.placing.points.count == 2 && editor.placing.points.last == second)
        editor.undoVertex()
        #expect(editor.placing.points.count == 1 && editor.placing.inProgress && !editor.canUndoVertex, "the head stays active at the start")
        editor.undoVertex()
        #expect(editor.placing.points.count == 1)
        editor.tool = .select
        #expect(!editor.canUndoVertex)
    }

    /// DF-1447: Backspace over a layer-switch vertex puts the layer rail back on the layer the head leaves the new last point on.
    @Test func backspaceOverALayerSwitchRestoresTheLayerRail() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, top = PcbLayer(0x0100_0001), mid = PcbLayer(0x0100_0002)
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        _ = controls.onPick?(point(7_000_000, 6_000_000), 1_000, false)
        #expect(editor.switchLayer(by: 1) && controls.currentLayer == mid)
        _ = controls.onPick?(point(7_000_000, 7_000_000), 1_000, false)
        editor.undoVertex()
        #expect(controls.currentLayer == mid, "the switch point stays")
        editor.undoVertex()
        #expect(controls.currentLayer == top, "the switch went with its vertex")
    }

    /// DF-1210: `.` and `,` (`sizeArc`) change the arc corners' radius by 5 mil from the default (twice the 6 mil width, at least 10
    /// mil: 12 mil) down to 1 mil and only in an arc mode; the status shows it; Tab's Corner mode and Arc radius fields set both
    /// on Done and change nothing on Cancel.
    @Test func theArcRadiusTakesStepsAndTabSetsItWithTheCornerMode() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        func radius() async -> Double? {
            await editor.previewed()
            return controls.editOverlay.compactMap { if case let .arc(_, r, _, _, _) = $0.geometry { r } else { nil } }.first
        }
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        controls.onHover?(point(7_000_000, 6_500_000))
        editor.sizeArc(by: 1)
        #expect(editor.arcRadius == nil && !editor.canSizeArc, "a non-arc mode: the keys change nothing")
        editor.cycleCornerMode()
        #expect(editor.canSizeArc && editor.routeStatus == "Route: 45 degrees, arc corners", "the keys are in the tool hint (ToolShortcutHints), not the route status")
        #expect(await radius() == 120_000)
        editor.sizeArc(by: 1); editor.sizeArc(by: 1)
        #expect(editor.arcRadius == 220_000 && editor.routeStatus == "Route: 45 degrees, arc corners 22 mil", "\(editor.routeStatus ?? "")")
        #expect(await radius() == 220_000)
        for _ in 0..<10 { editor.sizeArc(by: -1) }
        #expect(editor.arcRadius == 10_000)
        // Tab: 90 degrees with arcs and 15 mil; Cancel changes nothing.
        editor.toggleEditing()
        let draft = try #require(editor.draft)
        #expect(draft.fields["Corner mode"] == "45 degrees, arc" && draft.fields["Arc radius"] == "1 mil")
        draft.edit("Corner mode", "90 degrees"); draft.edit("Arc radius", "15 mil")
        editor.cancelEditing()
        #expect(editor.cornerMode == .diagonalArc && editor.arcRadius == 10_000)
        editor.toggleEditing()
        let again = try #require(editor.draft)
        again.edit("Corner mode", "90 degrees, arc"); again.edit("Arc radius", "15 mil")
        await editor.applyDraft()
        #expect(editor.draft == nil && editor.cornerMode == .orthogonalArc && editor.arcRadius == 150_000, "\(editor.error ?? "")")
        #expect(await radius() == 150_000)
        editor.toggleEditing()
        let auto = try #require(editor.draft)
        auto.edit("Arc radius", "Auto")
        await editor.applyDraft()
        #expect(editor.arcRadius == nil)
    }

    /// DF-1119: with Online DRC off the route head's width comes from the session's rule oracle (built off the main actor once
    /// asked): once it is ready, the head over empty board is the Width rule's preferred 12 mil, not the 6 mil template.
    @Test func withOnlineDRCOffTheRouteTakesTheRuleWidthOnceTheOracleIsBuilt() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=12mil"
        let b = try await open(PcbPrimitiveFixture.board(headers: true, rules: [width])); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.liveCheckEnabled = false
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        controls.onHover?(point(7_000_000, 6_000_000))
        await editor.routeOracleBuilt()
        await editor.previewed()
        let widths = controls.editOverlay.compactMap { if case let .track(_, _, w) = $0.geometry { w } else { nil } }
        #expect(!widths.isEmpty && widths.allSatisfy { $0 == 120_000 }, "\(widths)")
    }

    /// DF-1186: a route finished at once (the oracle not awaited) waits for it and commits the Width rule's preferred 12 mil.
    @Test func aRouteFinishedBeforeTheOracleLandsCommitsTheRuleWidth() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=12mil"
        let b = try await open(PcbPrimitiveFixture.board(headers: true, rules: [width])); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.liveCheckEnabled = false
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        _ = controls.onPick?(point(7_000_000, 6_000_000), 1_000, false)
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let track = b.viewer.model?.tracks[TrackID(b.document, 8)!]
        #expect(track?.width == 120_000, "\(String(describing: track)) / \(editor.error ?? "no error")")
    }

    /// DF-1332: a route finished while the oracle is held; a tool change or Escape releases the wait at once (`canClearFilter` is
    /// Select with nothing settling) and nothing is committed once the oracle lands; a version shown during the wait says why.
    @Test(arguments: [false, true]) func theOracleWaitIsReleasedByAToolChangeOrEscapeAndAStaleVersionSaysWhy(escape: Bool) async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=12mil"
        let b = try await open(PcbPrimitiveFixture.board(headers: true, rules: [width])); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        b.viewer.liveCheckEnabled = false
        func finishRoute() {
            editor.tool = .track
            _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
            _ = controls.onPick?(point(7_000_000, 6_000_000), 1_000, false)
            editor.finishObject(doubleClick: false)
        }
        finishRoute()
        if escape { editor.escape() } else { editor.tool = .select }
        #expect(editor.tool == .select && editor.canClearFilter, "the wait is released at once")
        await editor.routeOracleBuilt()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!b.model.canUndo && editor.error == nil, "the dropped route commits nothing")
        // A board changed under the route (before or during the wait) drops it with the stale-board message, never silently.
        // ponytail: the oracle cannot be held across the commit here, so this covers the message, not which of the two paths shows it.
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        _ = controls.onPick?(point(7_000_000, 6_000_000), 1_000, false)
        let edit = PcbPrimitiveEdit(b.ref(.tracks, 0), ["Width": "20mil"], locale: Locale(identifier: "en_US_POSIX"))
        #expect(await b.model.commit(edit, base: await session.current.token, label: "Width") != nil)
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where editor.error == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(editor.error == PcbConstraintsModel.placedBoard)
    }

    /// DF-187: Tab with the Via tool opens the draft of its template (no Tab in Select); Done with a 40 mil diameter makes the
    /// next via 40 mil, Cancel after typing 70 mil changes nothing.
    @Test func tabWithTheViaToolEditsTheNextViaAndCancelChangesNothing() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, vias = try #require(b.viewer.model).vias.count
        #expect(!editor.canToggleEditing, "Select keeps the copper cycle and PCB Properties")
        editor.tool = .via
        #expect(editor.canToggleEditing)
        editor.toggleEditing()
        let draft = try #require(editor.draft)
        guard case let .via(shown) = draft.original.primitive else { Issue.record("not a via: \(draft.original.primitive)"); return }
        #expect(shown.diameter == 500_000 && draft.properties.first { $0.key == "X" }?.editable == false)
        draft.fields["Diameter"] = "40 mil"
        await editor.applyDraft()
        #expect(editor.draft == nil && editor.tool == .via && editor.error == nil, "\(draft.error ?? "")")
        func place(_ p: ScenePoint, count: Int) async throws -> Via? {
            _ = controls.onPick?(p, 1_000, false)
            for _ in 0..<40 where b.viewer.model?.vias.count != count { b.viewer.load(); await b.viewer.waitUntilLoaded(); try await Task.sleep(for: .milliseconds(50)) }
            return b.viewer.model?.vias[ViaID(b.document, UInt32(count - 1))!]
        }
        #expect(try await place(point(0, 1_000_000), count: vias + 1)?.diameter == 400_000)
        editor.toggleEditing(); editor.draft?.fields["Diameter"] = "70 mil"; editor.cancelEditing()
        #expect(editor.draft == nil && editor.tool == .via)
        #expect(try await place(point(2_000_000, 1_000_000), count: vias + 2)?.diameter == 400_000)
    }

    /// DF-1117: Tab with the Pad tool edits the fields Properties edits on a stackless pad: Stack mode Simple / Top-Middle-Bottom
    /// (no Full Stack) with per-part shape and size; the hole shape is read-only Round with its reason and no offsets are listed
    /// (both need a sub-block 6). Done with Top-Middle-Bottom and a 40 mil rectangular middle places the next pad so, stackless.
    @Test func tabWithThePadToolPlacesATopMiddleBottomPadAndKeepsTheHoleRound() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, pads = try #require(b.viewer.model).pads.count
        editor.tool = .pad
        editor.toggleEditing()
        let draft = try #require(editor.draft)
        func property(_ key: String) -> LibraryProperty? { draft.properties.first { $0.key == key } }
        #expect(property("Stack mode")?.kind == .choice(["Simple", "Top-Middle-Bottom"]) && property("Stack mode")?.editable == true)
        #expect(property("Hole shape")?.editable == false && property("Hole shape")?.reason?.contains("sub-block 6") == true && property("Offset X") == nil)
        draft.fields["Stack mode"] = "Top-Middle-Bottom"; draft.refresh()
        #expect(property("Middle size X")?.editable == true && property("Middle shape")?.editable == true, "\(draft.keys)")
        draft.fields["Middle size X"] = "40 mil"; draft.fields["Middle shape"] = "Rectangular"
        await editor.applyDraft()
        #expect(editor.draft == nil && editor.tool == .pad && editor.error == nil, "\(draft.error ?? "")")
        _ = controls.onPick?(point(0, 1_000_000), 1_000, false)
        for _ in 0..<40 where b.viewer.model?.pads.count != pads + 1 { b.viewer.load(); await b.viewer.waitUntilLoaded(); try await Task.sleep(for: .milliseconds(50)) }
        let pad = try #require(b.viewer.model?.pads[PadID(b.document, UInt32(pads))!], "\(editor.error ?? "no error")")
        #expect(pad.stackMode == 1 && pad.middle == PadShape(shape: 2, sizeX: 400_000, sizeY: 600_000) && pad.top == PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
                && pad.bottom == pad.top && pad.stack == nil, "\(pad)")
    }

    /// DF-187: Tab mid-route shows the head's width (the Width rule's preferred 10 mil) with the route's layer read-only; Done with
    /// 12 mil redraws the head at 12 mil (the user's choice beats the rule) and the route commits 12 mil wide.
    @Test func tabMidRouteSetsTheHeadsWidthOverTheRule() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"
        let b = try await open(PcbPrimitiveFixture.board(headers: true, rules: [width])); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.liveCheckEnabled = false
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        controls.onHover?(point(7_000_000, 6_000_000))
        await editor.routeOracleBuilt()
        await editor.previewed()
        func widths() -> [Double] { controls.editOverlay.compactMap { if case let .track(_, _, w) = $0.geometry { w } else { nil } } }
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 100_000 }, "\(widths())")
        editor.toggleEditing()
        let draft = try #require(editor.draft)
        guard case let .track(shown) = draft.original.primitive else { Issue.record("not a track"); return }
        #expect(shown.width == 100_000 && draft.properties.first { $0.key == "Layer" }?.editable == false && draft.properties.first { $0.key == "Width" }?.editable == true)
        draft.fields["Width"] = "12 mil"
        await editor.applyDraft()
        await editor.previewed()
        #expect(editor.draft == nil && editor.placing.inProgress && widths().allSatisfy { $0 == 120_000 } && !widths().isEmpty, "\(widths())")
        _ = controls.onPick?(point(7_000_000, 6_000_000), 1_000, false)
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let track = b.viewer.model?.tracks[TrackID(b.document, 8)!]
        #expect(track?.width == 120_000 && track.map { [$0.startX, $0.endX] } == [6_000_000, 7_000_000], "\(String(describing: track))")
    }

    /// DF-1233: while Tab's modal is open the typed values preview on the canvas (a typed width and corner mode redraw the head),
    /// Cancel puts the tool's state back; the layer field lists the board's own layer names.
    @Test func tabPreviewsTypedValuesLiveAndCancelRestores() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.liveCheckEnabled = false
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        controls.onHover?(point(7_000_000, 6_000_000))
        await editor.previewed()
        func widths() -> [Double] { controls.editOverlay.compactMap { if case let .track(_, _, w) = $0.geometry { w } else { nil } } }
        let before = widths()
        editor.toggleEditing()
        let draft = try #require(editor.draft)
        let names = draft.properties.first { $0.key == "Layer" }.map { p -> [String] in if case let .choice(c) = p.kind { c } else { [] } } ?? []
        #expect(names.contains("Top Layer"), "\(names)")
        draft.fields["Width"] = "12 mil"
        await editor.previewed()
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 120_000 } && editor.draft != nil, "\(widths())")
        editor.cancelEditing()
        await editor.previewed()
        #expect(editor.draft == nil && widths() == before, "\(widths()) vs \(before)")
    }

    /// DF-1233: Tab "Width from rule" Yes gives the Width rule's preferred width back after a typed one; a typed width is held to
    /// the rule's min and max with a status warning.
    @Test func tabWidthFromRuleAndTheRulesClamp() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"
        let b = try await open(PcbPrimitiveFixture.board(headers: true, rules: [width])); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.liveCheckEnabled = false
        editor.tool = .track
        _ = controls.onPick?(point(6_000_000, 6_000_000), 1_000, false)
        controls.onHover?(point(7_000_000, 6_000_000))
        await editor.routeOracleBuilt()
        await editor.previewed()
        func widths() -> [Double] { controls.editOverlay.compactMap { if case let .track(_, _, w) = $0.geometry { w } else { nil } } }
        func tab(_ set: [String: String]) async {
            editor.toggleEditing()
            for (k, v) in set { editor.draft?.fields[k] = v }
            await editor.applyDraft(); await editor.previewed()
        }
        await tab(["Width": "15 mil"])
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 150_000 } && editor.widthNote == nil, "\(widths())")
        editor.toggleEditing()
        #expect(editor.draft?.properties.first { $0.key == "Width from rule" }?.value == "No")
        await tab(["Width from rule": "Yes"])
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 100_000 }, "\(widths())")
        await tab(["Width": "50 mil"])
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 200_000 }, "\(widths())")
        #expect(editor.routeStatus?.hasSuffix("Width 50 mil clamped to the rule's maximum 20 mil") == true, "\(editor.routeStatus ?? "")")
        await tab(["Width": "2 mil"])
        #expect(!widths().isEmpty && widths().allSatisfy { $0 == 50_000 }, "\(widths())")
        #expect(editor.widthNote == "Width 2 mil clamped to the rule's minimum 5 mil", "\(editor.widthNote ?? "")")
    }

    /// 3b (E1b): with the Region tool four clicks then Done place one region (and its shape twin) as one "Place Region" commit on
    /// GND, previewed as its twin's polygon on a fork; with the Pad tool one click on Track(0) places one Multi-Layer through pad as
    /// one "Place Pad" commit on GND; a double click's open after that click keeps the committed pad's preview until its version shows
    /// (E1a limit fix a); a commit on a version another edit replaced is refused with the placement's text, not the move's (fix b);
    /// undo removes each object (the region with its twin).
    @Test func aRegionOfFourClicksAndAPadClickEachPlaceAsOneCommit() async throws {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let regions = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))]
        let b = try await open(PcbPrimitiveFixture.board(streams: regions, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        #expect(editor.tools == [.select, .track, .arc, .via, .pad, .fill, .region, .text])
        editor.tool = .region
        #expect(controls.placing && editor.placing.count == nil && editor.placing.minimum == 3)
        for (x, y) in [(500_000, 0), (700_000, 0), (700_000, 200_000)] { _ = controls.onPick?(point(Double(x), Double(y)), 1_000, false) }
        controls.onHover?(point(500_000, 200_000))
        await editor.previewed()
        #expect(editor.placing.points.count == 3 && controls.editOverlay.contains { $0.identity.pcb?.kind == .shapeBasedRegions } && controls.hidden.isEmpty, "the region in progress previews as its twin")
        #expect(b.viewer.model?.regions.count == 12 && !b.model.dirty, "the preview consumes no live slot")
        _ = controls.onPick?(point(500_000, 200_000), 1_000, false)
        editor.finishObject(doubleClick: false)
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && editor.tool == .region && !editor.placing.inProgress && editor.error == nil, "\(editor.error ?? "no error") / \(b.model.error ?? "no model error")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        var model = try #require(b.viewer.model)
        #expect(model.regions.count == 13 && model.shapeBasedRegions.count == 13 && model.regions[RegionID(b.document, 12)!]?.header.net?.slot == 0
                && model.regions[RegionID(b.document, 12)!]?.header.layer == PcbLayer(0x0100_0001))
        #expect(await session.state().undoCount == 1 && controls.editOverlay.isEmpty)
        // One click places a pad; the open of a double click right after keeps its preview until the new version shows.
        editor.tool = .pad
        #expect(editor.placing.count == 1)
        _ = controls.onPick?(point(500_000, 0), 1_000, false)
        await editor.previewed()
        #expect(!editor.placing.inProgress && !controls.editOverlay.isEmpty, "the committed pad is previewed while its commit settles")
        editor.finishObject(doubleClick: true)
        #expect(!controls.editOverlay.isEmpty, "fix a: a double click's open after the pad click keeps the preview")
        for _ in 0..<400 { if await session.state().undoCount >= 2 { break }; try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        model = try #require(b.viewer.model)
        let placed = model.pads[PadID(b.document, 5)!]
        #expect(model.pads.count == 6 && placed?.header.layer == PcbLayer(0x0103_000F) && placed?.holeSize == 300_000 && placed?.header.net?.slot == 0 && placed?.designator == "0" && placed?.stack == nil)
        await editor.previewed()
        #expect(await session.state().undoCount == 2 && editor.error == nil && controls.editOverlay.contains { $0.identity.pcb?.kind == .pads }, "the next pad floats at the pointer")
        // Fix b: an edit the viewer has not shown yet makes the next placement's version stale: refused with the placement's text.
        let width = PcbPrimitiveEdit(b.ref(.tracks, 0), ["Width": "20mil"], locale: Locale(identifier: "en_US_POSIX"))
        #expect(await b.model.commit(width, base: await session.current.token, label: "Width") != nil)
        editor.tool = .via
        _ = controls.onPick?(point(0, 1_000_000), 1_000, false)
        for _ in 0..<400 where editor.error == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(editor.error == PcbConstraintsModel.placedBoard && editor.error != PcbConstraintsModel.movedBoard)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.vias.count == 2 && editor.tool == .via && !editor.placing.inProgress, "nothing placed; the tool stays")
        #expect(await session.state().undoCount == 3)
        for _ in 0..<3 { await b.model.undo() }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        model = try #require(b.viewer.model)
        #expect(model.pads.count == 5 && model.regions.count == 12 && model.shapeBasedRegions.count == 12 && !b.model.dirty)
    }

    /// Another edit published during a move ends it: the preview goes and the release commits nothing.
    @Test func aNewVersionEndsTheMove() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor)
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditChange?(point(600_000, 0))
        await b.viewer.editor.previewed()
        #expect(!controls.hidden.isEmpty)
        let width = PcbPrimitiveEdit(b.ref(.tracks, 0), ["Width": "20mil"], locale: Locale(identifier: "en_US_POSIX"))
        #expect(await b.model.commit(width, base: await editor.current.token, label: "Width") != nil)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty)
        controls.onEditEnd?(point(700_000, 0))
        #expect(await editor.state().undoCount == 1 && trackX(b) == [0, 0, 1_000_000, 0])
    }

    @Test func refusalsNameTheirReason() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func refusal(_ object: ObjectRef, at p: ScenePoint) -> String? {
            b.viewer.select(object)
            return controls.onEditBegin?(p, 1_000, false) == false ? b.viewer.editor.error : "moved"
        }
        // The one selected locked track falls to the in-place Move, whose refusal names the reason at the press.
        #expect(refusal(b.ref(.tracks, 3), at: point(500_000, 1_500_000))?.contains("Locked") == true)
        #expect(refusal(b.ref(.tracks, 1), at: point(500_000, 500_000))?.contains("polygon pour") == true)
        // A component's track, or the component, moves the component; the locked U2 refuses with its reason.
        #expect(refusal(b.ref(.tracks, 2), at: point(500_000, 1_000_000)) == "moved"); controls.onEditCancel?()
        #expect(refusal(.component(ComponentID(b.document, 0)!), at: point(500_000, 1_000_000)) == "moved"); controls.onEditCancel?()
        b.viewer.select([.component(ComponentID(b.document, 0)!), .component(ComponentID(b.document, 1)!)], extending: false)
        #expect(controls.onEditBegin?(point(500_000, 1_000_000), 1_000, false) == false && b.viewer.editor.error?.contains("U2 is locked") == true)
        // A press off the selection is a click: no move, no reason.
        #expect(refusal(b.ref(.tracks, 0), at: point(-500_000, -500_000)) == nil)
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty && !b.model.dirty)

        let regions = try await open(PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions())); defer { Task { await regions.close() } }
        // Selected as a click selects it (a region with a shape twin is drawn, and picked, as the twin).
        _ = regions.viewer.controls.onPick?(point(200_000, 200_000), 1_000, false)
        #expect(regions.viewer.selection.count == 1)
        // DF-1101: it moves (its Regions6 row with the twin), no refusal.
        #expect(regions.viewer.controls.onEditBegin?(point(200_000, 200_000), 1_000, false) == true && regions.viewer.editor.error == nil)
        regions.viewer.controls.onEditCancel?()
    }

    /// I1: a press on U1's Pad(0) (off the selection) drags U1: the preview is its children (Track(2), Pad(0), Texts 0, 1, 3)
    /// translated on a fork, the originals hidden, no scene or index build; Escape commits nothing; the release is one Move
    /// through `MoveComponent` (origin and every child by the exact offset), undone and redone. An arrow key on U1 with the free
    /// Track(0) moves both as one more Move.
    @Test func aPressOnAComponentsPadMovesTheComponent() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!
        b.viewer.editor.snap = false
        func placed() -> [Int64]? {
            guard let m = b.viewer.model, let c = m.components[u1], let pad = m.pads[PadID(d, 0)!], let t = m.tracks[TrackID(d, 2)!], let text = m.texts[TextID(d, 0)!] else { return nil }
            return [c.x, c.y, pad.x, pad.y, t.startX, t.startY, text.x, text.y]
        }
        let before: [Int64] = [10_000_000, 20_000_000, 1_000_000, 4_000_000, 0, 1_000_000, 5_000_000, 0]
        let after = zip(before, [100_000, -50_000, 100_000, -50_000, 100_000, -50_000, 100_000, -50_000] as [Int64]).map { $0 + $1 }
        #expect(placed() == before)
        #if DEBUG
        WorkCount.track(d); defer { WorkCount.untrack(d) }
        #endif
        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(1_100_000, 3_950_000))
        await b.viewer.editor.previewed()
        #if DEBUG
        let work = PerfBaseline.work(d)
        #expect(work["work.scene"] == 0 && work["work.index"] == 0 && work["work.scenePatch"] == 0, "\(work)")
        #endif
        let children: Set<SceneIdentity> = Set([PrimitiveRef(.tracks, 2), PrimitiveRef(.pads, 0), PrimitiveRef(.texts, 0), PrimitiveRef(.texts, 1), PrimitiveRef(.texts, 3)].map(SceneIdentity.pcb))
        #expect(controls.hidden == children, "\(controls.hidden)")
        #expect(!controls.editOverlay.isEmpty && controls.editOverlay.allSatisfy { children.contains($0.identity) })
        #expect(segments(controls.editOverlay).contains([100_000, 950_000, 1_100_000, 950_000]), "\(segments(controls.editOverlay))")
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty && !b.model.dirty)

        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true)
        controls.onEditEnd?(point(1_100_000, 3_950_000))
        for _ in 0..<400 { if await editor.state().undoCount == 1 || b.viewer.editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.viewer.editor.error == nil && b.model.dirty, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed() == after && controls.hidden.isEmpty && controls.editOverlay.isEmpty, "\(placed() ?? [])")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed() == before && !b.model.dirty)
        await b.model.redo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed() == after)

        b.viewer.select([.component(u1), b.ref(.tracks, 0)], extending: false)
        #expect(controls.onNudge?(0, 1) == true)
        for _ in 0..<400 { if await editor.state().undoCount == 2 || b.viewer.editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed()?[1] == after[1] + 50_000 && trackX(b) == [0, 50_000, 1_000_000, 50_000])
    }

    /// DF-1231: a press on U1's designator Text(0) drags that text alone, as Altium: the preview hides Text(0) only, the release
    /// is one Move that leaves U1 and its other rows in place and sets NAMEAUTOPOSITION 0 (Manual); undo restores both. The
    /// comment Text(1) the same with COMMENTAUTOPOSITION (`PcbEdit.componentText`); the save reopens with both texts moved and both Manual.
    @Test func aPressOnADesignatorMovesTheTextAlone() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true, u1: "|NAMEAUTOPOSITION=1|COMMENTAUTOPOSITION=3")); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!
        editor.snap = false
        func placed(_ board: Board?) -> [Int64]? {
            guard let m = board, let c = m.components[u1], let pad = m.pads[PadID(d, 0)!], let name = m.texts[TextID(d, 0)!], let comment = m.texts[TextID(d, 1)!] else { return nil }
            return [c.x, c.y, pad.x, pad.y, name.x, name.y, comment.x, comment.y, Int64(c.nameAutoPosition), Int64(c.commentAutoPosition)]
        }
        let before: [Int64] = [10_000_000, 20_000_000, 1_000_000, 4_000_000, 5_000_000, 0, 5_000_000, 1_000_000, 1, 3]
        #expect(placed(b.viewer.model) == before)
        /// A press near the text's left edge (20 mil reach), dragged by (100, -50) mil and released.
        func drag(_ text: UInt32, from p: ScenePoint, undoCount: Int) async throws {
            #expect(controls.onEditBegin?(p, 50_000, false) == true && editor.error == nil, "\(editor.error ?? "")")
            #expect(!editor.canTurnPlacement)
            controls.onEditChange?(point(p.x + 1_000_000, p.y - 500_000))
            await editor.previewed()
            #expect(controls.hidden == [.pcb(PrimitiveRef(.texts, text))], "\(controls.hidden)")
            controls.onEditEnd?(point(p.x + 1_000_000, p.y - 500_000))
            for _ in 0..<400 { if await session.state().undoCount == undoCount || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
            #expect(editor.error == nil && b.model.dirty, "\(editor.error ?? "")")
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        try await drag(0, from: point(5_050_000, 300_000), undoCount: 1)
        let named: [Int64] = [10_000_000, 20_000_000, 1_000_000, 4_000_000, 6_000_000, -500_000, 5_000_000, 1_000_000, 0, 3]
        #expect(placed(b.viewer.model) == named, "\(placed(b.viewer.model) ?? [])")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed(b.viewer.model) == before && !b.model.dirty)
        await b.model.redo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        // The fixture's comment is hidden (COMMENTON=F), so not pickable: its edit is committed directly.
        #expect(await b.model.commit(.componentText(PrimitiveRef(.texts, 1), dx: 1_000_000, dy: -500_000), base: await session.current.token, label: "Move") != nil)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let both: [Int64] = [10_000_000, 20_000_000, 1_000_000, 4_000_000, 6_000_000, -500_000, 6_000_000, 500_000, 0, 0]
        #expect(placed(b.viewer.model) == both, "\(placed(b.viewer.model) ?? [])")
        #expect(await editor.save(to: nil))
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")), document: d).board
        #expect(placed(reopened) == both, "\(placed(reopened) ?? [])")
    }

    /// DF-1230: Space during the drag of U1 alone turns it about its origin as `MoveComponent` turns it (preview and commit);
    /// Shift+Space turns back; the release is one Move at the dragged offset turned 180 degrees, undone in one step. U1 with a
    /// free row turns about the grabbed point as Rotate Selection turns them.
    @Test func spaceTurnsAComponentDraggedAloneAboutItsOrigin() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, model = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!
        editor.snap = false
        func placed() -> [Double]? {
            guard let m = b.viewer.model, let c = m.components[u1], let pad = m.pads[PadID(d, 0)!], let t = m.tracks[TrackID(d, 2)!], let text = m.texts[TextID(d, 0)!] else { return nil }
            return [Double(c.x), Double(c.y), c.rotation, Double(pad.x), Double(pad.y), pad.rotation, Double(t.startX), Double(t.startY), Double(text.x), Double(text.y), text.rotation]
        }
        let before = try #require(placed())
        func turnedHalf(_ a: Double) -> Double { (a + 180).truncatingRemainder(dividingBy: 360) }
        // p' = 2c + d - p: half a turn about the origin c moved by d = (100, -50) mil.
        let after: [Double] = [10_100_000, 19_950_000, turnedHalf(before[2]), 19_100_000, 35_950_000, turnedHalf(before[5]),
                               20_100_000, 38_950_000, 15_100_000, 39_950_000, turnedHalf(before[10])]
        func padCentres() -> [[Double]] {
            controls.editOverlay.compactMap { o in
                guard o.identity == .pcb(PrimitiveRef(.pads, 0)), case let .pad(center, _, _, _, _) = o.geometry else { return nil }
                return [center.x, center.y]
            }
        }

        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
        controls.onEditChange?(point(1_100_000, 3_950_000))
        editor.turnPlacement(quarterTurns: 1, flip: false); editor.turnPlacement(quarterTurns: 1, flip: false)
        await editor.previewed()
        #expect(segments(controls.editOverlay).contains([20_100_000, 38_950_000, 19_100_000, 38_950_000]), "\(segments(controls.editOverlay))")
        #expect(!padCentres().isEmpty && padCentres().allSatisfy { $0 == [19_100_000, 35_950_000] }, "\(padCentres())")
        // Shift+Space twice: back to the plain translation.
        editor.turnPlacement(quarterTurns: -1, flip: false); editor.turnPlacement(quarterTurns: -1, flip: false)
        await editor.previewed()
        #expect(segments(controls.editOverlay).contains([100_000, 950_000, 1_100_000, 950_000]) && padCentres().allSatisfy { $0 == [1_100_000, 3_950_000] }, "\(segments(controls.editOverlay))")
        editor.turnPlacement(quarterTurns: 1, flip: false); editor.turnPlacement(quarterTurns: 1, flip: false)
        controls.onEditEnd?(point(1_100_000, 3_950_000))
        for _ in 0..<400 { if await model.state().undoCount == 1 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(editor.error == nil && b.model.dirty, "\(editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed() == after && controls.editOverlay.isEmpty, "\(placed() ?? [])")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(placed() == before && !b.model.dirty && !b.model.canUndo)

        // DF-1230: U1 with a free row turns as one about the grabbed point g (U1's origin, the press on its pad): at 90 the
        // release where pressed commits what Rotate Selection's edit (`PcbEdit.turn`) about g makes.
        let original = await model.state().document, g = SchematicPoint(x: 10_000_000, y: 20_000_000), track = try #require(original.board.tracks[TrackID(d, 0)!])
        let rotated = try PcbEdit.turn(BoardDelta(changed: [PrimitiveRef(.tracks, 0): BoardDelta.turned(.track(track), 1, about: g)]), components: [u1], about: g, degrees: 90).apply(to: original).board
        b.viewer.select([.component(u1), b.ref(.tracks, 0)], extending: false)
        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true && editor.canTurnPlacement)
        editor.turnPlacement(quarterTurns: 1, flip: false)
        controls.onEditEnd?(point(1_000_000, 4_000_000))
        for _ in 0..<400 { if await model.state().undoCount == 1 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        let turned = await model.state().board
        #expect(editor.error == nil && PcbDocument.samePrimitives(turned, rotated) && turned.tracks[TrackID(d, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [30_000_000, 10_000_000, 30_000_000, 11_000_000],
                "\(editor.error ?? "") \(turned.tracks[TrackID(d, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } ?? [])")
    }

    /// DF-1230, DF-1486, DF-1487: at a 45 degree step Space turns U1, an unlocked U2, Track(0) and the free Pad(1) as one about the
    /// grabbed point g (U1's origin): each origin to g + R(o - g) and turned 45 (U1's Pad(0) with it), the track's ends and the
    /// pad's centre rounded to ticks, the pad turned 45; the drag's offset after it, one Move. The preview shows what it commits.
    @Test func spaceAtAStepOf45TurnsComponentsAndFreeRowsAboutTheGrabbedPoint() async throws {
        let u2 = "|LAYER=TOP|X=3000.0000mil|Y=1000.0000mil|ROTATION= 0.00000000000000E+0000|SOURCEDESIGNATOR=U2|NAMEON=T|COMMENTON=F"
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true, u2: u2)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, model = try #require(b.model.editor), d = b.document, ids = [ComponentID(d, 0)!, ComponentID(d, 1)!]
        editor.snap = false; editor.rotationStep = { 45 }
        let before = await model.state().board, (dx, dy): (Int64, Int64) = (100_000, -50_000)
        func placed(_ x: Int64, _ y: Int64) -> [Int64] {
            let c = 0.5.squareRoot(), rx = Double(x - 10_000_000), ry = Double(y - 20_000_000)
            return [10_000_000 + Int64((c * (rx - ry)).rounded()) + dx, 20_000_000 + Int64((c * (rx + ry)).rounded()) + dy]
        }
        func centre(_ slot: UInt32) -> [Double]? {
            controls.editOverlay.lazy.compactMap { o -> [Double]? in
                guard o.identity == .pcb(PrimitiveRef(.pads, slot)), case let .pad(c, _, _, _, _) = o.geometry else { return nil }
                return [c.x, c.y]
            }.first
        }
        b.viewer.select([.component(ids[0]), .component(ids[1]), b.ref(.tracks, 0), b.ref(.pads, 1)], extending: false)
        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
        editor.turnPlacement(quarterTurns: 1, flip: false)
        controls.onEditChange?(point(1_100_000, 3_950_000))
        await editor.previewed()
        let shownTracks = segments(controls.editOverlay), shownPads = [centre(0), centre(1)]
        controls.onEditEnd?(point(1_100_000, 3_950_000))
        for _ in 0..<400 { if await model.state().undoCount == 1 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        let after = await model.state().board, labels = await model.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Move"], "\(labels) \(editor.error ?? "")")
        for id in ids {
            let o = try #require(before.components[id]), n = try #require(after.components[id])
            #expect([n.x, n.y] == placed(o.x, o.y) && n.rotation == 45, "\(id) \([n.x, n.y]) \(n.rotation)")
        }
        let t = try #require(before.tracks[TrackID(d, 0)!]), tn = try #require(after.tracks[TrackID(d, 0)!])
        #expect([tn.startX, tn.startY, tn.endX, tn.endY] == placed(t.startX, t.startY) + placed(t.endX, t.endY), "\([tn.startX, tn.startY, tn.endX, tn.endY])")
        let p = try #require(before.pads[PadID(d, 1)!]), pn = try #require(after.pads[PadID(d, 1)!])
        #expect([pn.x, pn.y] == placed(p.x, p.y) && pn.rotation == 45, "\([pn.x, pn.y]) \(pn.rotation)")
        // The preview: the same track ends and pad centres (U1's Pad(0) turned with U1).
        #expect(shownTracks.contains([tn.startX, tn.startY, tn.endX, tn.endY].map(Double.init)), "\(shownTracks)")
        let pads = [after.pads[PadID(d, 0)!], pn].map { $0.map { [Double($0.x), Double($0.y)] } }
        #expect(shownPads == pads, "\(shownPads) \(pads)")
    }

    /// DF-1486: Polygon(0), whose first edge is an arc, and the far Track(6) moved together at a 45 degree step: Space turns the
    /// outline about the grabbed point g (Track(6)'s end (3100, 3000) mil) as Rotate Selection turns it (`BoardDelta.turned`: the
    /// arc's angles plus 45, radius kept) and the drag's offset carries it; its pour piece Track(1) goes, one Move.
    @Test func spaceAtAStepOf45TurnsAPolygonInAMove() async throws {
        let arc = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0= 1.80000000000000E+0002|EA0= 3.60000000000000E+0002"
            + "|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let b = try await open(PcbPrimitiveFixture.board(clean: true, polygons: [arc], runs: [[30_000_000, 30_000_000, 31_000_000, 30_000_000]], headers: true, maskEntry: false))
        defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let controls = b.viewer.controls, editor = b.viewer.editor, model = try #require(b.model.editor), d = b.document, id = PolygonID(d, 0)!
        editor.snap = false; editor.rotationStep = { 45 }
        func outline(_ board: Board) -> [ShapeVertex] { Array(board.shapeOutlines[board.polygons[id]!.outline]) }
        let before = await model.state().board, g = SchematicPoint(x: 31_000_000, y: 30_000_000)
        b.viewer.select([.polygon(id), b.ref(.tracks, 6)], extending: false)
        #expect(controls.onEditBegin?(point(30_700_000, 30_000_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
        editor.turnPlacement(quarterTurns: 1, flip: false)
        controls.onEditEnd?(point(30_800_000, 29_950_000))
        for _ in 0..<400 { if await model.state().undoCount == 1 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        let after = await model.state().board
        let expected = BoardDelta.translated(BoardDelta.turned(outline(before), degrees: 45, about: g), by: 100_000, -50_000)
        #expect(editor.error == nil && outline(after) == expected && after.tracks[TrackID(d, 1)!] == nil, "\(editor.error ?? "") \(outline(after))")
        #expect(expected[0].startAngle == 225 && expected[0].endAngle == 45 && expected[0].radius == outline(before)[0].radius)
        let c = 0.5.squareRoot(), (rx, ry) = (Double(1_000_000 - g.x), Double(1_000_000 - g.y))   // vertex 2, (100, 100) mil
        #expect([expected[2].x, expected[2].y] == [g.x + Int64((c * (rx - ry)).rounded()) + 100_000, g.y + Int64((c * (rx + ry)).rounded()) - 50_000])
    }

    /// A whole polygon dragged alone turns on Space about the press (the grab) like one carried with other rows: at a 45 degree step
    /// once, then twice (90); the committed outline is `BoardDelta.turned` about the press plus the offset, one Move each.
    @Test func spaceTurnsAPolygonDraggedAlone() async throws {
        let arc = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0= 1.80000000000000E+0002|EA0= 3.60000000000000E+0002"
            + "|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let b = try await open(PcbPrimitiveFixture.board(clean: true, polygons: [arc], headers: true, maskEntry: false))
        defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let controls = b.viewer.controls, editor = b.viewer.editor, model = try #require(b.model.editor), d = b.document, id = PolygonID(d, 0)!
        editor.snap = false; editor.rotationStep = { 45 }
        func outline(_ board: Board) -> [ShapeVertex] { Array(board.shapeOutlines[board.polygons[id]!.outline]) }
        let before = await model.state().board, g = SchematicPoint(x: 500_000, y: 500_000)
        for (presses, undos) in [(1, 1), (2, 1)] {
            b.viewer.select(.polygon(id))
            #expect(controls.onEditBegin?(point(500_000, 500_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
            for _ in 0..<presses { editor.turnPlacement(quarterTurns: 1, flip: false) }
            controls.onEditEnd?(point(500_000, 500_000))   // no offset: the turn alone commits
            for _ in 0..<400 { if await model.state().undoCount == undos || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
            let after = await model.state().board
            #expect(editor.error == nil && outline(after) == BoardDelta.turned(outline(before), degrees: Double(45 * presses), about: g), "\(editor.error ?? "") \(outline(after))")
            await b.model.undo()
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
    }

    /// DF-810: a board tab starts at 5 mil with Snap on; the grabbed point (here Track(0)'s end nearer the press) lands on the
    /// grid, not the raw offset; with Snap off the offset is the pointer's, in whole ticks.
    @Test func snapPutsTheGrabbedPointOnTheGrid() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        #expect(editor.snap && editor.grid == 50_000)
        func preview(snap: Bool) async -> [[Double]] {
            editor.snap = snap; editor.grid = 300_000
            b.viewer.select([b.ref(.tracks, 0), b.ref(.vias, 0)], extending: false) // 2 selected: the in-place move
            #expect(controls.onEditBegin?(point(700_000, 0), 1_000, false) == true)
            controls.onEditChange?(point(820_000, 40_000))
            await editor.previewed()
            defer { controls.onEditCancel?() }
            return controls.editOverlay.compactMap { if case let .track(start, end, _) = $0.geometry { [start.x, start.y, end.x, end.y] } else { nil } }
        }
        // The end (1000, 0) mil plus (12, 4) mil snaps to (1200, 0) mil on a 30 mil grid; the raw offset alone would snap to 0.
        let snapped = await preview(snap: true)
        #expect(snapped.contains([200_000, 0, 1_200_000, 0]), "\(snapped)")
        let raw = await preview(snap: false)
        #expect(raw.contains([120_000, 40_000, 1_120_000, 40_000]), "\(raw)")
    }

    /// DF-850: the grabbed point (Track(0)'s end (1000, 0) mil) lands exactly on Pad(1)'s centre (2000, 4000 mil) within 5 points,
    /// else on the 30 mil grid; with the Pad centres toggle off, on the grid only.
    @Test func objectSnapPutsTheGrabbedPointOnAPadCentre() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        let store = editor.snapStore
        // The grid fallback: Pad(1)'s y within 8 ticks would lock y through an axis guide (DF-1330, BoardSnapTests).
        EditorSettings.setSnap(.axis, enabled: false, schematic: false, store: store)
        defer { EditorSettings.setSnap(.pads, enabled: true, schematic: false, store: store); EditorSettings.setSnap(.axis, enabled: true, schematic: false, store: store) }
        func preview(_ dx: Double, pads: Bool = true) async -> [[Double]] {
            EditorSettings.setSnap(.pads, enabled: pads, schematic: false, store: store)
            editor.grid = 300_000
            b.viewer.select([b.ref(.tracks, 0), b.ref(.vias, 0)], extending: false)
            #expect(controls.onEditBegin?(point(700_000, 0), 1, false) == true)
            controls.onEditChange?(point(700_000 + 1_000_000 + dx, 3_999_997))
            await editor.previewed()
            defer { controls.onEditCancel?() }
            return controls.editOverlay.compactMap { if case let .track(start, end, _) = $0.geometry { [start.x, start.y, end.x, end.y] } else { nil } }
        }
        let near = await preview(2)
        #expect(near.contains([1_000_000, 4_000_000, 2_000_000, 4_000_000]), "\(near)")
        let far = await preview(20)
        #expect(far.contains([1_100_000, 3_900_000, 2_100_000, 3_900_000]), "\(far)")
        let off = await preview(2, pads: false)
        #expect(off.contains([1_100_000, 3_900_000, 2_100_000, 3_900_000]), "\(off)")
    }

    /// DF-850: a connected via drag snaps the via's centre to another via's centre (Via(1) at (3000, 1000 mil)).
    @Test func aViaDragSnapsToAViaCentre() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[3_000_000, 0, 4_000_000, 0], [3_000_000, 0, 3_000_000, -1_000_000, 2]]))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls
        b.viewer.editor.grid = 300_000
        #expect(controls.onEditBegin?(point(2_850_000, 150_000), 1, false) == true)
        controls.onEditChange?(point(2_850_002, 1_149_997))
        controls.onEditEnd?(point(2_850_002, 1_149_997))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let via = b.viewer.model?.vias[ViaID(b.document, 0)!]
        #expect(via?.x == 3_000_000 && via?.y == 1_000_000, "\(String(describing: via?.x)) \(String(describing: via?.y))")
    }

    /// DF-820: a move next to a pour gives it a "Needs repour" badge at its outline's top-left corner; undo removes it.
    @Test func aStalePourGetsABadge() async throws {
        let pour = "|LAYER=TOP|NAME=P|NET=0|VX0=-10mil|VY0=-10mil|VX1=110mil|VY1=-10mil|VX2=110mil|VY2=10mil|VX3=-10mil|VY3=10mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [pour])); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        #expect(controls.repourBadges.isEmpty)
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditEnd?(point(550_000, 0))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        for _ in 0..<400 where controls.repourBadges.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(controls.repourBadges == [point(-100_000, 100_000)])
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        for _ in 0..<400 where !controls.repourBadges.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(controls.repourBadges.isEmpty)
    }

    /// Show on Board markers on a new version (B plan conflict 8): a marker whose objects are unchanged stays, one on a moved
    /// object goes; the frame goes with the last marker.
    @Test func markersSurviveAnUnrelatedEditAndDropOnATouchedObject() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, frame = CGRect(x: 0, y: 0, width: 10, height: 10)
        let onVia = ViolationMarker(location: point(3_000_000, 0), objects: [b.ref(.vias, 0)])
        controls.violationMarkers = [onVia, ViolationMarker(location: point(500_000, 0), objects: [b.ref(.tracks, 0)])]
        b.viewer.ruleFrame = frame
        func move(_ object: ObjectRef, at p: ScenePoint) async throws {
            let before = b.viewer.board?.version
            b.viewer.select(object)
            #expect(controls.onEditBegin?(p, 1_000, false) == true)
            controls.onEditEnd?(point(p.x + 100_000, p.y))
            for _ in 0..<400 where b.model.shownVersion == before { try await Task.sleep(for: .milliseconds(25)) }
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            #expect(b.viewer.board?.version != before)
        }
        try await move(b.ref(.tracks, 0), at: point(500_000, 0))
        #expect(controls.violationMarkers == [onVia] && b.viewer.ruleFrame == frame)
        try await move(b.ref(.vias, 0), at: point(3_000_000, 0))
        #expect(controls.violationMarkers.isEmpty && b.viewer.ruleFrame == nil)
    }

    /// Batch D live checks: the tab's live state marks its violations by key (Track(0) on GND moved onto locked netless
    /// Track(3) adds one; undo drops it and the others stay), and a drag previews it before the release (gone on Escape).
    @Test func liveMarkersByKeyAndDragPreview() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        await b.viewer.liveChecked()
        func keys() -> Set<PcbRuleCheck.Violation.Key?> { Set(controls.liveMarkers.map(\.key)) }
        let before = keys(), state = try #require(await b.model.liveCheck()?.state)
        #expect(before == Set(state.violations.keys.map { Optional($0) }) && b.viewer.liveCheck == .done(violations: before.count))
        let key = PcbRuleCheck.Violation.Key(rule: 0, layer: PcbLayer(0x0100_0001), PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 3))
        #expect(!before.contains(key))
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditChange?(point(500_000, 1_450_000)); await b.viewer.editor.previewed()
        #expect(controls.previewMarkers.map(\.key).contains(key), "\(controls.previewMarkers.map(\.key))")
        #expect(controls.previewRatsnest != nil, "the drag previews the ratsnest it would leave (DF-1107)")
        controls.onEditCancel?()
        #expect(controls.previewMarkers.isEmpty && controls.previewRatsnest == nil)
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditEnd?(point(500_000, 1_450_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded(); await b.viewer.liveChecked()
        #expect(keys().contains(key) && controls.previewMarkers.isEmpty, "\(keys())")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded(); await b.viewer.liveChecked()
        #expect(keys() == before)
    }

    /// B1210: the live check (the repour badges and the route oracle alike) asked before `start`'s board editor has opened, as a tab's first publish
    /// often is, waits for it and answers; before, it answered nil and the tab showed "Checking rules..." with no pass asked
    /// until the next edit.
    @Test func theLiveCheckWaitsForTheBoardEditorToOpen() async throws {
        let (folder, _) = try pcbProject(Array(PcbPrimitiveFixture.data))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let model = PcbConstraintsModel(path: tab.path)
        defer { model.cancel(); Task { await project.close(); try? FileManager.default.removeItem(at: folder) } }
        model.start(project)
        #expect(model.editor == nil)
        let state = await model.liveCheck()
        #expect(state != nil, "the live check waited for the editor")
    }

    /// The Online DRC switch: off clears the live state and a new version's publish starts no live task (no lands built); on
    /// refreshes the shown version at once.
    @Test func liveCheckEnabledSwitch() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        await b.viewer.liveChecked()
        b.viewer.liveCheckEnabled = false
        #expect(b.viewer.liveCheck == .off && controls.liveMarkers.isEmpty)
        // The model's pour-engine warm-up of the opened version builds the whole-board lands too (shared `PcbCopper`): let it end before tracking.
        await b.model.pourEngineWarmed()
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true)
        controls.onEditEnd?(point(500_000, 1_450_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        let before = b.viewer.board?.version
        b.viewer.load(); await b.viewer.waitUntilLoaded(); await b.viewer.liveChecked()
        #expect(b.viewer.board?.version != before && b.viewer.liveCheck == .off && controls.liveMarkers.isEmpty)
        #if DEBUG
        #expect(PerfBaseline.work(b.document)["work.drcLands"] ?? 0 == 0)
        #endif
        b.viewer.liveCheckEnabled = true
        await b.viewer.liveChecked()
        #expect(b.viewer.liveCheck != .off && b.viewer.liveCheck != .checking && !controls.liveMarkers.isEmpty)
    }

    /// DF-1109: the status text of the four live states (zero shows only after a manual run).
    @Test func liveCheckTextOfTheFourStates() {
        #expect(PcbViewer.liveCheckText(.off, ranManually: true) == nil)
        #expect(PcbViewer.liveCheckText(.checking, ranManually: false) == "Checking rules...")
        #expect(PcbViewer.liveCheckText(.done(violations: 0), ranManually: false) == nil)
        #expect(PcbViewer.liveCheckText(.done(violations: 0), ranManually: true) == "No rule violations")
        #expect(PcbViewer.liveCheckText(.done(violations: 1), ranManually: false) == "1 rule violation")
        #expect(PcbViewer.liveCheckText(.done(violations: 2), ranManually: true) == "2 rule violations")
    }

    /// DF-1109: Tools > Design Rule Check runs a full pass of the shown version (every land built again, not an advance), shows the
    /// same count the live check did, and also runs with Online DRC off (the markers stay until the next publish).
    @Test func designRuleCheckRunsAFullPass() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let n = b.viewer.controls.liveMarkers.count
        #expect(n > 0 && b.viewer.liveCheckText == "\(n) rule violation\(n == 1 ? "" : "s")" && !b.viewer.ranCheckManually)
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        b.viewer.runDesignRuleCheck()
        #expect(b.viewer.liveCheck == .checking && b.viewer.ranCheckManually)
        await b.viewer.liveChecked()
        #expect(b.viewer.liveCheck == .done(violations: n) && b.viewer.controls.liveMarkers.count == n)
        #if DEBUG
        #expect(PerfBaseline.work(b.document)["work.drcLands"] ?? 0 > 0, "a full pass builds every land")
        #endif
        b.viewer.liveCheckEnabled = false
        #expect(b.viewer.liveCheck == .off && b.viewer.controls.liveMarkers.isEmpty)
        b.viewer.runDesignRuleCheck(); await b.viewer.liveChecked()
        #expect(b.viewer.liveCheck == .done(violations: n) && b.viewer.controls.liveMarkers.count == n)
    }

    /// Q2: a live violation naming a piece of a pour that needs a repour (Track(1), Polygon(0)'s) gets no marker; the filter
    /// is at display, the violation stays in the state. (The fixture's netless tracks cannot be moved next to a pour: the
    /// writer refuses them, so the violation is built here.)
    @Test func aStalePoursViolationsAreNotMarked() async throws {
        let b = try await open(editing: false); defer { Task { await b.close() } }
        let board = try #require(b.viewer.model), top = PcbLayer(0x0100_0001)
        func violation(_ x: PrimitiveRef, _ y: PrimitiveRef) -> PcbRuleCheck.Violation {
            .init(key: .init(rule: 0, layer: top, x, y), rule: "Clearance", objects: [], layer: top, measured: 0, required: 100_000,
                  location: point(0, 0), bounds: SceneBounds(minX: 0, minY: 0, maxX: 1, maxY: 1))
        }
        let onPour = violation(PrimitiveRef(.tracks, 4), PrimitiveRef(.tracks, 1)), free = violation(PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 3))
        let pour = try #require(PolygonID(board.document, 0))
        #expect(ViolationMarker.live([onPour, free], on: board, hiding: []).map(\.key) == [free.key, onPour.key])
        #expect(ViolationMarker.live([onPour, free], on: board, hiding: [pour]).map(\.key) == [free.key])
        // UnpouredPolygon (B3 drc-run U2): a polygon-keyed violation is marked at its location, after the primitive keys of its
        // rule, and hidden with its stale pour.
        var unpoured = violation(PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 3))
        unpoured.key = .init(rule: 0, layer: top, polygon: 0); unpoured.location = point(5, 5)
        let marked = ViolationMarker.live([unpoured, free], on: board, hiding: [])
        #expect(marked.map(\.key) == [free.key, unpoured.key] && marked.last?.location == point(5, 5))
        #expect(ViolationMarker.live([unpoured, free], on: board, hiding: [pour]).map(\.key) == [free.key])
        // Length (B3 drc-lengths A1): net-keyed violations are marked at their locations, in net order after the primitive keys,
        // and no pour hides them.
        var clk = unpoured, data = unpoured
        clk.key = .init(rule: 0, layer: top, net: 1); clk.location = point(7, 7)
        data.key = .init(rule: 0, layer: top, net: 0)
        let nets = ViolationMarker.live([clk, data, free], on: board, hiding: [pour])
        #expect(nets.map(\.key) == [free.key, data.key, clk.key] && nets.last?.location == point(7, 7))
    }

    /// C3 3c start: free Top tracks without a net, an L run Track(8) (0, 600)-(100, 600) mil and Track(9) up to (100, 700) mil,
    /// and Track(10) from Pad(1)'s centre (200, 400) mil up to (200, 500) mil.
    /// U1 with the UNIQUEID every Altium component stores: a pasted copy's record rewrites it (`placedComponentRecord`).
    private static let savedU1 = "|UNIQUEID=FIXTUREU"
    private static let runs = PcbPrimitiveFixture.board(runs: [[0, 6_000_000, 1_000_000, 6_000_000], [1_000_000, 6_000_000, 1_000_000, 7_000_000],
                                                             [2_000_000, 4_000_000, 2_000_000, 5_000_000]], headers: true)
    private func segments(_ objects: [PCBSceneObject]) -> [[Double]] {
        objects.compactMap { if case let .track(start, end, _) = $0.geometry { [start.x, start.y, end.x, end.y] } else { nil } }
    }

    /// A press on a track off the selection drags its run (`RouteGraph`): the pressed track moves across itself (its offset on
    /// the 5 mil grid), its neighbour slides; both are hidden and previewed, with no scene or index build; Escape restores.
    @Test func aConnectedDragPreviewsTheRunAndEscapeRestores() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        #expect(controls.onEditBegin?(point(500_000, 6_000_000), 1_000, false) == true && b.viewer.editor.error == nil)
        controls.onEditChange?(point(500_000, 6_203_000))
        await b.viewer.editor.previewed()
        #if DEBUG
        let work = PerfBaseline.work(b.document)
        #expect(work["work.scene"] == 0 && work["work.index"] == 0 && work["work.pickerScan"] == 0, "\(work)")
        #endif
        #expect(controls.hidden == [.pcb(PrimitiveRef(.tracks, 8)), .pcb(PrimitiveRef(.tracks, 9))])
        let moved = segments(controls.editOverlay)
        #expect(moved.contains([0, 6_200_000, 1_000_000, 6_200_000]) && moved.contains([1_000_000, 6_200_000, 1_000_000, 7_000_000]), "\(moved)")
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty && !b.model.dirty && b.viewer.selection.isEmpty)
    }

    /// A changes-only drag commits one "Drag" through the constraints model; undo restores both tracks.
    @Test func aChangesOnlyDragCommitsAndUndoes() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls, before = try #require(b.viewer.board?.version)
        func rows() -> [[Int64]] { [8, 9].compactMap { s in b.viewer.model?.tracks[TrackID(b.document, s)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } } }
        #expect(controls.onEditBegin?(point(500_000, 6_000_000), 1_000, false) == true)
        controls.onEditEnd?(point(500_000, 6_203_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.model.dirty && b.viewer.editor.error == nil)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.board?.version != before && rows() == [[0, 6_200_000, 1_000_000, 6_200_000], [1_000_000, 6_200_000, 1_000_000, 7_000_000]])
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(rows() == [[0, 6_000_000, 1_000_000, 6_000_000], [1_000_000, 6_000_000, 1_000_000, 7_000_000]] && !b.model.dirty)
    }

    /// A drag whose pad end stays needs a connector (an added track): previewed, committed with the run as one "Drag", saved
    /// (the reopened file holds it) and removed again by undo. A press on a locked, component or pour-piece track pans.
    @Test func aConnectorDragCommitsSavesAndUndoes() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func rows(_ board: Board?) -> [[Int64]] {
            guard let board else { return [] }
            var found: [[Int64]] = []
            for id in board.tracks.ids { if let t = board.tracks[id], t.startY >= 4_000_000, t.startY < 6_000_000 { found.append([t.startX, t.startY, t.endX, t.endY]) } }
            return found
        }
        #expect(controls.onEditBegin?(point(2_000_000, 4_600_000), 1_000, false) == true)
        controls.onEditChange?(point(2_200_000, 4_600_000))
        await b.viewer.editor.previewed()
        // The connector (drawn from the fork's added row) leaves the pad at 45 degrees.
        #expect(segments(controls.editOverlay).contains([2_000_000, 4_000_000, 2_200_000, 4_200_000]), "\(segments(controls.editOverlay))")
        controls.onEditEnd?(point(2_200_000, 4_600_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let dragged: Set<[Int64]> = [[2_000_000, 4_000_000, 2_200_000, 4_200_000], [2_200_000, 4_200_000, 2_200_000, 5_000_000]]
        #expect(Set(rows(b.viewer.model)) == dragged && controls.hidden.isEmpty && controls.editOverlay.isEmpty, "\(rows(b.viewer.model))")
        #expect(await b.viewer.editor.save(to: nil))
        let saved = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc"))).board
        #expect(Set(rows(saved)) == dragged, "\(rows(saved))")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(rows(b.viewer.model) == [[2_000_000, 4_000_000, 2_000_000, 5_000_000]] && b.viewer.model.map { Array($0.tracks.ids).count } == 11)

        // DF-1112: a press on a locked or pour-piece track is false (the canvas pans) with the window's refusal on the press; on
        // a component's track it moves the component.
        for (y, reason) in [(1_500_000.0, "Locked"), (500_000, "polygon pour")] {
            #expect(controls.onEditBegin?(point(500_000, y), 1_000, false) == false && b.viewer.editor.error?.contains(reason) == true, "\(b.viewer.editor.error ?? "")")
        }
        #expect(controls.onEditBegin?(point(500_000, 1_000_000), 1_000, false) == true && b.viewer.editor.error == nil)
        controls.onEditCancel?()
        #expect(controls.hidden.isEmpty && controls.editOverlay.isEmpty)
    }

    /// On a board whose `Connections6/Data` holds a record, a drag with connectors (adds and changes, no removal) commits and
    /// the stream saves byte for byte (D9, pcb-copper 2026-11-19).
    @Test func aConnectorDragOnAConnections6BoardCommits() async throws {
        let connection = PcbPrimitiveFixture.connection(net: 0, from: (2_000_000, 4_000_000), to: (3_000_000, 0))
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Connections6/Data", connection)], runs: [[2_000_000, 4_000_000, 2_000_000, 5_000_000]], headers: true))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls
        #expect(controls.onEditBegin?(point(2_000_000, 4_600_000), 1_000, false) == true)
        controls.onEditEnd?(point(2_200_000, 4_600_000))
        for _ in 0..<400 where !b.model.canUndo && b.viewer.editor.error == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        #expect(await b.viewer.editor.save(to: nil))
        let saved = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")))
        #expect(saved.source.stream("Connections6/Data").map { Data($0.bytes) } == Data(connection) && saved.board.tracks.count == 10)
    }

    /// A press on a free via drags it with its tracks on two layers (Top and Mid-Layer 1: the fixture's byte-32 tracks are not
    /// on the via's Bottom, 0x0100FFFF) as `.whole`: one "Drag" moves the via and both tracks.
    @Test func aViaDragMovesItsTracksOnBothLayers() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[3_000_000, 0, 4_000_000, 0], [3_000_000, 0, 3_000_000, -1_000_000, 2]]))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func rows() -> [[Int64]] { [8, 9].compactMap { s in b.viewer.model?.tracks[TrackID(b.document, s)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } } }
        #expect(controls.onEditBegin?(point(2_850_000, 150_000), 1_000, false) == true)
        controls.onEditChange?(point(2_850_000, 352_000))
        await b.viewer.editor.previewed()
        #expect(controls.hidden.isSuperset(of: [.pcb(PrimitiveRef(.vias, 0)), .pcb(PrimitiveRef(.tracks, 8)), .pcb(PrimitiveRef(.tracks, 9))]), "\(controls.hidden)")
        controls.onEditEnd?(point(2_850_000, 352_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let via = b.viewer.model?.vias[ViaID(b.document, 0)!]
        #expect(via?.x == 3_000_000 && via?.y == 200_000)
        #expect(rows() == [[3_000_000, 200_000, 4_000_000, 200_000], [3_000_000, 200_000, 3_000_000, -800_000]], "\(rows())")
    }

    /// A keep-out track is not dragged either (the press pans), and the seed is what a click picks: with a Top and a Bottom
    /// track crossing, the current layer's.
    @Test func theSeedIsTheCurrentLayersTrackAndAKeepOutPans() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[0, 6_000_000, 1_000_000, 6_000_000], [500_000, 5_500_000, 500_000, 6_500_000, 32, 0x0C],
                                                               [0, 8_000_000, 1_000_000, 8_000_000, 1, 0x020C]]))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls, cross = point(500_000, 6_000_000)
        #expect(controls.onEditBegin?(point(500_000, 8_000_000), 1_000, false) == false && b.viewer.editor.error?.contains("Keep-out") == true)
        for (layer, slot) in [(PcbViewer.topLayer, 8), (PcbLayer(0x0100_0020), 9)] {
            controls.currentLayer = layer
            #expect(controls.onEditBegin?(cross, 1_000, false) == true)
            controls.onEditChange?(point(500_000 + (slot == 8 ? 0 : 203_000), 6_000_000 + (slot == 8 ? 203_000 : 0)))
            await b.viewer.editor.previewed()
            #expect(controls.hidden == [.pcb(PrimitiveRef(.tracks, UInt32(slot)))], "\(layer) \(controls.hidden)")
            controls.onEditCancel?()
            await b.viewer.editor.previewed()
        }
    }

    /// Which press drags the run: the one selected track does (select it, then drag it); a selection of 2 or more free tracks is
    /// carried whole (DF-1112), both rows translating.
    @Test func aPressOnTheOneSelectedTrackDragsItsRun() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        b.viewer.select(b.ref(.tracks, 8))
        #expect(controls.onEditBegin?(point(500_000, 6_000_000), 1_000, false) == true)
        controls.onEditChange?(point(500_000, 6_203_000))
        await b.viewer.editor.previewed()
        #expect(controls.hidden == [.pcb(PrimitiveRef(.tracks, 8)), .pcb(PrimitiveRef(.tracks, 9))], "\(controls.hidden)")
        #expect(segments(controls.editOverlay).contains { $0[3] == 7_000_000 })
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        b.viewer.select([b.ref(.tracks, 8), b.ref(.tracks, 9)], extending: false)
        #expect(controls.onEditBegin?(point(500_000, 6_000_000), 1_000, false) == true)
        controls.onEditChange?(point(500_000, 6_203_000))
        await b.viewer.editor.previewed()
        // Carried whole both rows translate (Track(9)'s far end leaves (1000000, 7000000)); a run keeps it (checked above).
        #expect(!segments(controls.editOverlay).contains { $0[3] == 7_000_000 }, "\(segments(controls.editOverlay))")
        controls.onEditCancel?()
    }

    /// DF-1112: a press at the L's shared end grabs the corner (45 degrees: the two tracks chamfer); at a free end only that end
    /// moves; a press on Track(8) with Track(10) also selected carries both whole, so Track(10) leaves Pad(1) with a connector
    /// and Track(9) follows (in place it would move off the pad).
    @Test func endCornerAndSelectionGrabs() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func drag(_ from: ScenePoint, to: ScenePoint) async -> [[Double]] {
            #expect(controls.onEditBegin?(from, 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
            controls.onEditChange?(to)
            await b.viewer.editor.previewed()
            defer { controls.onEditCancel?() }
            return segments(controls.editOverlay)
        }
        let corner = await drag(point(1_001_000, 6_001_000), to: point(801_000, 6_201_000))
        #expect(corner.contains([600_000, 6_000_000, 1_000_000, 6_400_000]) && corner.contains([0, 6_000_000, 600_000, 6_000_000]), "\(corner)")
        let end = await drag(point(1_000, 6_000_000), to: point(1_000, 6_300_000))
        #expect(end.contains([0, 6_300_000, 1_000_000, 6_000_000]) && !end.contains { $0[2] == 1_000_000 && $0[3] == 7_000_000 }, "\(end)")
        b.viewer.select([b.ref(.tracks, 8), b.ref(.tracks, 10)], extending: false)
        #expect(controls.onEditBegin?(point(500_000, 6_000_000), 1_000, false) == true)
        controls.onEditChange?(point(700_000, 6_000_000))
        await b.viewer.editor.previewed()
        let whole = segments(controls.editOverlay)
        #expect(controls.hidden.isSuperset(of: [.pcb(PrimitiveRef(.tracks, 8)), .pcb(PrimitiveRef(.tracks, 9)), .pcb(PrimitiveRef(.tracks, 10))]), "\(controls.hidden)")
        #expect(whole.contains([2_000_000, 4_000_000, 2_200_000, 4_200_000]) && whole.contains([1_200_000, 6_000_000, 1_200_000, 7_000_000]), "\(whole)")
        controls.onEditCancel?()
    }

    /// DF-89: a corner chamfer past the 50 mil arm Track(9) removes it, the diagonal ending at its far end (100, 650) mil, as one
    /// "Drag": the save reopens with Track(9) gone and one undo restores both arms.
    @Test func aConsumingChamferCommitsSavesAndUndoes() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[0, 6_000_000, 1_000_000, 6_000_000], [1_000_000, 6_000_000, 1_000_000, 6_500_000]], headers: true))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func rows(_ board: Board?) -> Set<[Int64]> {
            guard let board else { return [] }
            return Set(board.tracks.ids.compactMap { board.tracks[$0] }.filter { $0.startY >= 6_000_000 }.map { [$0.startX, $0.startY, $0.endX, $0.endY] })
        }
        #expect(controls.onEditBegin?(point(1_001_000, 6_001_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditEnd?(point(601_000, 6_401_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let chamfered: Set<[Int64]> = [[0, 6_000_000, 500_000, 6_000_000], [500_000, 6_000_000, 1_000_000, 6_500_000]]
        #expect(rows(b.viewer.model) == chamfered && b.viewer.model?.tracks[TrackID(b.document, 9)!] == nil, "\(rows(b.viewer.model))")
        #expect(await b.viewer.editor.save(to: nil))
        let saved = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc"))).board
        #expect(rows(saved) == chamfered, "\(rows(saved))")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(rows(b.viewer.model) == [[0, 6_000_000, 1_000_000, 6_000_000], [1_000_000, 6_000_000, 1_000_000, 6_500_000]], "\(rows(b.viewer.model))")
    }

    /// DF-1197: one selected track shows start, end and middle handles (none for an arc or two tracks); a press 5 px (outside the
    /// 4 px pick tolerance, inside the 6 px handle reach) from its free end reshapes that end only, 5 px from the middle drags the segment.
    @Test func aSelectedTrackShowsHandlesWithAWiderReach() async throws {
        let b = try await open(Self.runs); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        b.viewer.select(b.ref(.tracks, 8))
        #expect(controls.selection?.handles == [point(0, 6_000_000), point(1_000_000, 6_000_000), point(500_000, 6_000_000)], "\(String(describing: controls.selection?.handles))")
        b.viewer.select(b.ref(.arcs, 0))
        #expect(controls.selection?.handles == nil)
        b.viewer.select([b.ref(.tracks, 8), b.ref(.tracks, 10)], extending: false)
        #expect(controls.selection?.handles == nil)
        b.viewer.select(b.ref(.tracks, 8))
        #expect(controls.onEditBegin?(point(5_000, 6_000_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(5_000, 6_300_000))
        await b.viewer.editor.previewed()
        let end = segments(controls.editOverlay)
        #expect(end.contains([0, 6_300_000, 1_000_000, 6_000_000]), "\(end)")
        controls.onEditCancel?()
        #expect(controls.onEditBegin?(point(505_000, 6_000_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(505_000, 6_300_000))
        await b.viewer.editor.previewed()
        let whole = segments(controls.editOverlay)
        #expect(controls.hidden.contains(.pcb(PrimitiveRef(.tracks, 8))) && !whole.contains([0, 6_000_000, 1_000_000, 6_000_000]) && !whole.contains([0, 6_300_000, 1_000_000, 6_000_000]), "\(whole)")
        controls.onEditCancel?()
    }

    /// DF-1113: Space during a move turns the moving rows a quarter turn about the grabbed point (Track(0)'s end (1000, 0) mil),
    /// previewed at once and committed on release; object snap skips objects on no shown layer.
    @Test func spaceTurnsTheMoveAboutTheGrabbedPoint() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        #expect(!editor.canTurnPlacement)
        b.viewer.select([b.ref(.tracks, 0), b.ref(.vias, 0)], extending: false)
        #expect(controls.onEditBegin?(point(700_000, 0), 1_000, false) == true && editor.canTurnPlacement)
        editor.turnPlacement(quarterTurns: 1, flip: false)
        await editor.previewed()
        #expect(segments(controls.editOverlay).contains([1_000_000, -1_000_000, 1_000_000, 0]), "\(segments(controls.editOverlay))")
        controls.onEditEnd?(point(700_000, 0))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let via = b.viewer.model?.vias[ViaID(b.document, 0)!]
        #expect(trackX(b) == [1_000_000, -1_000_000, 1_000_000, 0] && via?.x == 1_000_000 && via?.y == 2_000_000, "\(trackX(b) ?? []) \(b.viewer.editor.error ?? "")")
        #expect(!editor.canTurnPlacement)

        let picker = try #require(b.viewer.board?.picker), pad = point(2_000_000, 4_000_000)
        let layers = Set(picker.scene.objects.compactMap { $0.layer.pcb })
        #expect(picker.snapPoints(near: pad, reach: 1_000).contains { $0.ref == PrimitiveRef(.pads, 1) })
        #expect(!picker.snapPoints(near: pad, reach: 1_000, hidden: layers).contains { $0.ref == PrimitiveRef(.pads, 1) })
    }

    /// DF-1195: Pad(1) and Track(8) on it, selected, drag as a run carried whole; Space turns them one step (90, 45) about the
    /// grabbed point (Track(8)'s free end (200, 500) mil) and the copper outside stays joined: Track(9) (down from the pad)
    /// keeps its direction through the pad's turned centre, Track(10) (right from Track(9)'s end) slides along itself to meet it.
    /// The release commits what the preview showed.
    @Test(arguments: [90.0, 45]) func spaceTurnsARunCarriedWholeAndItsOutsideTracksFollow(degrees: Double) async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[2_000_000, 4_000_000, 2_000_000, 5_000_000], [2_000_000, 4_000_000, 2_000_000, 3_000_000],
                                                               [2_000_000, 3_000_000, 4_000_000, 3_000_000]], headers: true))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        editor.rotationStep = { degrees }
        b.viewer.select([b.ref(.pads, 1), b.ref(.tracks, 8)], extending: false)
        #expect(controls.onEditBegin?(point(2_000_000, 4_900_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
        editor.turnPlacement(quarterTurns: 1, flip: false)
        await editor.previewed()
        let (x, y) = BoardDelta.turned(2_000_000, 4_000_000, degrees: degrees, about: SchematicPoint(x: 2_000_000, y: 5_000_000))
        let expected: [[Int64]] = [[x, y, 2_000_000, 5_000_000], [x, y, x, 3_000_000], [x, 3_000_000, 4_000_000, 3_000_000]]
        let preview = segments(controls.editOverlay)
        #expect(expected.allSatisfy { preview.contains($0.map(Double.init)) } && editor.error == nil, "\(preview) \(editor.error ?? "")")
        controls.onEditEnd?(point(2_000_000, 4_900_000))
        for _ in 0..<400 where !b.model.canUndo && editor.error == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.model.canUndo && editor.error == nil, "\(editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let rows = [8, 9, 10].compactMap { s in b.viewer.model?.tracks[TrackID(b.document, s)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } }
        let pad = b.viewer.model?.pads[PadID(b.document, 1)!]
        #expect(rows == expected && pad?.x == x && pad?.y == y, "\(rows)")
    }

    /// DF-1195: a region turns with its `ShapeBasedRegions6` twin. Rotate Selection a quarter turn of Region(1) (its twin's first
    /// edge a quarter arc) and Space during a move of Region(0) (a square with a hole) turn the saved rings exactly (holes too) and
    /// the twin with them, arc centre and angles included; the file saves and reopens equal. A step of 45 refuses with the reason.
    @Test func aRegionTurnsWithItsShapeTwin() async throws {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let regions = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))]
        let b = try await open(PcbPrimitiveFixture.board(streams: regions, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        func rings(_ board: Board, _ slot: UInt32) -> [[ContourPoint]] { board.regions[RegionID(board.document, slot)!]!.contours.map { Array(board.contours[$0]) } }
        func twin(_ board: Board, _ slot: UInt32) -> (outline: [ShapeVertex], holes: [[ContourPoint]]) {
            let t = board.shapeBasedRegions[ShapeBasedRegionID(board.document, slot)!]!
            return (Array(board.shapeOutlines[t.outline]), t.holes.map { Array(board.contours[$0]) })
        }
        /// Region `slot` of `new` is `old`'s turned a quarter turn and moved by whole ticks, rings and twin alike.
        func quarterTurned(_ old: Board, _ new: Board, _ slot: UInt32) -> Bool {
            let was = twin(old, slot).outline, now = twin(new, slot), origin = SchematicPoint(x: 0, y: 0)
            let (x, y) = BoardDelta.turned(was[0].x, was[0].y, 1, about: origin), (dx, dy) = (now.outline[0].x - x, now.outline[0].y - y)
            let turned = rings(old, slot).map { $0.map { p in
                var p = p; (p.x.fixed, p.y.fixed) = (-p.y.fixed + (Int128(dx) << 64), p.x.fixed + (Int128(dy) << 64)); return p
            } }
            return rings(new, slot) == turned && now.holes == Array(turned.dropFirst()) && now.outline == BoardDelta.translated(BoardDelta.turned(was, degrees: 90, about: origin), by: dx, dy)
        }
        let opened = await session.board()
        b.viewer.select(b.ref(.shapeBasedRegions, 1))
        editor.rotationStep = { 45 }
        await editor.rotateSelection()
        #expect(editor.error?.contains("multiple of 90") == true, "\(editor.error ?? "none")")
        editor.rotationStep = { 90 }
        await editor.rotateSelection()
        #expect(editor.error == nil, "\(editor.error ?? "")")
        let rotated = await session.board()
        #expect(twin(opened, 1).outline.contains(where: \.isArc) && quarterTurned(opened, rotated, 1))

        b.viewer.load(); await b.viewer.waitUntilLoaded()
        editor.snap = false
        b.viewer.select(b.ref(.shapeBasedRegions, 0))
        #expect(controls.onEditBegin?(point(200_000, 200_000), 1_000, false) == true && editor.canTurnPlacement, "\(editor.error ?? "")")
        editor.turnPlacement(quarterTurns: 1, flip: false)
        controls.onEditEnd?(point(300_000, 200_000))
        for _ in 0..<400 { if await session.state().undoCount == 2 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(editor.error == nil, "\(editor.error ?? "")")
        let moved = await session.board()
        #expect(rings(opened, 0).count == 2 && quarterTurned(opened, moved, 0) && twin(moved, 0).outline[0].x != twin(opened, 0).outline[0].x)
        #expect(await editor.save(to: nil))
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc"))).board
        for slot: UInt32 in [0, 1] {
            #expect(rings(reopened, slot) == rings(moved, slot) && twin(reopened, slot).outline == twin(moved, slot).outline && twin(reopened, slot).holes == twin(moved, slot).holes, "\(slot)")
        }
    }

    /// U5 (DF-72, Mac check 3): X then Space during a move of Region(1) (its twin's first edge a quarter arc) mirror it left-right
    /// and turn it a quarter about the grabbed point: the saved rings and the twin mirrored, turned and moved alike (the arc centre
    /// reflected, its sweep (180 - end, 180 - start) then plus 90), one Move; it saves and reopens equal. X during a move of a
    /// component refuses with the reason.
    @Test func xAndSpaceDuringAMoveMirrorAndTurnAnArcRegion() async throws {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let regions = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))]
        let b = try await open(PcbPrimitiveFixture.board(streams: regions, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        func rings(_ board: Board) -> [[ContourPoint]] { board.regions[RegionID(board.document, 1)!]!.contours.map { Array(board.contours[$0]) } }
        func twin(_ board: Board) -> [ShapeVertex] { Array(board.shapeOutlines[board.shapeBasedRegions[ShapeBasedRegionID(board.document, 1)!]!.outline]) }
        let opened = await session.board(), origin = SchematicPoint(x: 0, y: 0)
        editor.snap = false
        b.viewer.select(b.ref(.shapeBasedRegions, 1))
        #expect(controls.onEditBegin?(point(2_800_000, 20_200_000), 1_000, false) == true && editor.canFlipPlacement, "\(editor.error ?? "")")
        controls.onEditChange?(point(3_300_000, 20_200_000))
        editor.turnPlacement(quarterTurns: 0, flip: true); editor.turnPlacement(quarterTurns: 1, flip: false)
        #expect(editor.error == nil, "\(editor.error ?? "")")
        controls.onEditEnd?(point(3_300_000, 20_200_000))
        for _ in 0..<400 { if await session.state().undoCount == 1 || editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(editor.error == nil && b.model.dirty, "\(editor.error ?? "")")
        let moved = await session.board(), was = twin(opened), turned = BoardDelta.turned(BoardDelta.mirrored(was, about: origin), degrees: 90, about: origin)
        let (dx, dy) = (twin(moved)[0].x - turned[0].x, twin(moved)[0].y - turned[0].y)
        // M then R(90): (x, y) to (-y, -x), then the offset.
        let expected = rings(opened).map { $0.map { p in var p = p; (p.x.fixed, p.y.fixed) = (-p.y.fixed + (Int128(dx) << 64), -p.x.fixed + (Int128(dy) << 64)); return p } }
        #expect(was[0].isArc && twin(moved) == BoardDelta.translated(turned, by: dx, dy) && rings(moved) == expected, "\(twin(moved)) \(rings(moved))")
        #expect(twin(moved)[0].isArc && (twin(moved)[0].startAngle, twin(moved)[0].endAngle) == (90, 180), "\(twin(moved)[0])")
        #expect(await editor.save(to: nil), "\(editor.error ?? "")")
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc"))).board
        #expect(rings(reopened) == rings(moved) && twin(reopened) == twin(moved))
        // U1 pressed on its pad (100, 400) mil of the default fixture.
        let u = try await open(); defer { Task { await u.close() } }
        u.viewer.select([.component(ComponentID(u.document, 0)!)], extending: false)
        #expect(u.viewer.controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true, "\(u.viewer.editor.error ?? "")")
        u.viewer.editor.turnPlacement(quarterTurns: 0, flip: true)
        #expect(u.viewer.editor.error == BoardEditController.componentMoveMirrorRefusal, "\(u.viewer.editor.error ?? "none")")
        u.viewer.controls.onEditEnd?(point(1_000_000, 4_000_000))
    }

    @Test func withoutAnEditingSessionTheBoardIsReadOnly() async throws {
        let b = try await open(editing: false); defer { Task { await b.close() } }
        b.viewer.select(b.ref(.tracks, 0))
        #expect(b.viewer.controls.onEditBegin?(point(500_000, 0), 1_000, false) == false && b.viewer.editor.error == nil)
        b.viewer.controls.onRectangle?(SceneBounds(minX: -200_000, minY: -100_000, maxX: 1_200_000, maxY: 100_000), true, false)
        #expect(b.viewer.selection == [b.ref(.tracks, 0)])
        #expect(b.viewer.controls.onNudge?(0, 1) == false)
    }

    /// Arrow keys (`onNudge`, grid steps; the canvas sends 10 for Shift): the selection moves by the 5 mil grid, Up +Y, one
    /// Move per press. A press while the last commit settles is queued and committed on the version it shows (key repeat).
    /// Undo restores; nothing selected is not handled; a locked track and a locked component refuse with the drag's reason.
    @Test func arrowKeysMoveTheSelectionByTheGrid() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor)
        func shown(_ undos: Int) async throws {
            for _ in 0..<400 { if await editor.state().undoCount == undos { break }; try await Task.sleep(for: .milliseconds(25)) }
            try #require(await editor.state().undoCount == undos)
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        #expect(controls.onNudge?(0, 1) == false)
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onNudge?(0, 1) == true)
        try await shown(1)
        #expect(trackX(b) == [0, 50_000, 1_000_000, 50_000] && b.viewer.editor.error == nil)
        // Shift-Right twice at once: the second waits for the first's version, then commits on it.
        #expect(controls.onNudge?(10, 0) == true && controls.onNudge?(10, 0) == true)
        try await shown(2)
        try await shown(3)
        #expect(trackX(b) == [1_000_000, 50_000, 2_000_000, 50_000] && b.viewer.selection == [b.ref(.tracks, 0)])
        await b.model.undo(); await b.model.undo(); await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(trackX(b) == [0, 0, 1_000_000, 0] && !b.model.dirty)
        b.viewer.select(b.ref(.tracks, 3))
        #expect(controls.onNudge?(0, 1) == true && b.viewer.editor.error?.contains("Locked") == true)
        b.viewer.select(.component(ComponentID(b.document, 1)!))
        #expect(controls.onNudge?(1, 0) == true && b.viewer.editor.error?.contains("U2 is locked") == true)
        #expect(await editor.state().undoCount == 0 && !b.model.dirty)
    }

    /// DF-1101: a region, selected as its drawn shape twin, moves with an arrow key as one Move: its Regions6 row and the twin at
    /// the same slot move together (`BoardDelta.applied`), no "cannot be moved" refusal.
    @Test func anArrowKeyMovesARegionWithItsShapeTwin() async throws {
        func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let regions = PcbPrimitiveFixture.regions() + [("Regions6/Header", le(12)), ("ShapeBasedRegions6/Header", le(12))]
        let b = try await open(PcbPrimitiveFixture.board(streams: regions, headers: true)); defer { Task { await b.close() } }
        let editor = try #require(b.model.editor)
        b.viewer.select(b.ref(.shapeBasedRegions, 0))
        #expect(b.viewer.controls.onNudge?(0, 1) == true)
        for _ in 0..<400 { if await editor.state().undoCount == 1 || b.viewer.editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.viewer.editor.error == nil, "\(b.viewer.editor.error ?? "")")
        let board = await editor.board(), d = board.document
        let region = try #require(board.regions[RegionID(d, 0)!]), twin = try #require(board.shapeBasedRegions[ShapeBasedRegionID(d, 0)!])
        #expect(board.contours[region.contours.lowerBound].first == ContourPoint(x: 0, y: 50_000))
        #expect(board.shapeOutlines[twin.outline].first.map { [$0.x, $0.y] } == [0, 50_000])
    }

    /// Delete (`controls.onDelete`, as the menu item and the keys reach it): a free track and a via go as one "Delete" commit, undo
    /// restores both and redo removes them; a component child and a component refuse with the reason and commit nothing;
    /// `canDelete` is false with no selection and in a tool, while `canChangeSelection` (rotate, arrange) stays false.
    @Test func deleteRemovesTheSelectionAsOneUndoableCommit() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        func shown(_ undos: Int) async throws {
            for _ in 0..<400 { if await session.state().undoCount == undos { break }; try await Task.sleep(for: .milliseconds(25)) }
            let made = await session.state().undoCount
            if made != undos { Issue.record("\(editor.error ?? "no error") / \(b.model.error ?? "no model error") / \(editor.canDelete) \(b.viewer.selection)") }
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        #expect(!editor.canDelete && controls.canDelete?() == false && !editor.canChangeSelection)
        b.viewer.select([b.ref(.tracks, 6), b.ref(.vias, 1)] as Set, extending: false)
        #expect(editor.canDelete && controls.canDelete?() == true && !editor.canChangeSelection)
        editor.tool = .track
        #expect(!editor.canDelete)
        editor.tool = .select
        b.viewer.select(b.ref(.tracks, 2))
        controls.onDelete?()
        try await until { editor.error != nil }
        let none = await session.state().undoCount
        #expect(editor.error?.contains("belongs to a component") == true && none == 0 && !b.model.dirty, "\(editor.error ?? "no error")")
        // DF-1232: a locked component (U2) refuses; an unlocked one deletes (`aSelectedComponentDeletesWithItsRows`).
        b.viewer.select(.component(ComponentID(b.document, 1)!))
        controls.onDelete?()
        try await until { editor.error?.contains("U2 is locked") == true }
        let still = await session.state().undoCount
        #expect(editor.error?.contains("U2 is locked") == true && still == 0, "\(editor.error ?? "no error")")
        b.viewer.select([b.ref(.tracks, 6), b.ref(.vias, 1)] as Set, extending: false)
        controls.onDelete?()
        try await shown(1)
        #expect(editor.error == nil && b.viewer.selection.isEmpty, "\(editor.error ?? "no error")")
        #expect(b.viewer.model?.tracks[TrackID(b.document, 6)!] == nil && b.viewer.model?.vias[ViaID(b.document, 1)!] == nil && b.model.dirty)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.tracks[TrackID(b.document, 6)!] != nil && b.viewer.model?.vias[ViaID(b.document, 1)!] != nil && !b.model.dirty)
        await b.model.redo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.tracks[TrackID(b.document, 6)!] == nil && b.viewer.model?.vias[ViaID(b.document, 1)!] == nil)
    }

    /// pcb-copper C2a: Polygon(0) is a 200 x 100 mil outline owning Track(1) (no mask entry naming Track(4), so the commit check
    /// passes its removal since C2b saves polygon edits). Selected alone, a press on it drags it whole, a press
    /// at a corner drags that vertex, an arrow key moves it; each previews as the outline without a live id and commits once
    /// (the pieces are removed: "unpour"), and Undo restores.
    @Test func aSelectedPolygonMovesReshapesAndNudges() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [outline], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor), polygon = ObjectRef.polygon(PolygonID(b.document, 0)!)
        func outlineRows() async -> [ShapeVertex] { let board = await editor.board(); return Array(board.shapeOutlines[board.polygons[PolygonID(board.document, 0)!]!.outline]) }
        func committed(_ undos: Int) async throws {
            for _ in 0..<400 { if await editor.state().undoCount == undos { break }; try await Task.sleep(for: .milliseconds(25)) }
            try #require(await editor.state().undoCount == undos, "\(b.viewer.editor.error ?? "")")
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        let first = await outlineRows(), live = await editor.state().undoCount
        #expect(live == 0 && first.count == 5)
        b.viewer.select(polygon)
        // A press off the polygon is not its move; on its piece it is; the preview draws the outline, hides the pieces.
        #expect(controls.onEditBegin?(point(5_000_000, 5_000_000), 1_000, false) == false)
        #expect(controls.onEditBegin?(point(1_000_000, 500_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(1_200_000, 500_000))
        await b.viewer.editor.previewed()
        #expect(segments(controls.editOverlay).contains([200_000, 0, 2_200_000, 0]), "\(segments(controls.editOverlay))")
        #expect(controls.hidden.contains(.polygon(0)) && controls.hidden.contains(.pcb(PrimitiveRef(.tracks, 1))), "\(controls.hidden)")
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        #expect(await editor.state().undoCount == 0)
        controls.onEditBegin?(point(1_000_000, 500_000), 1_000, false)
        controls.onEditChange?(point(1_200_000, 500_000))
        await b.viewer.editor.previewed()
        controls.onEditEnd?(point(1_200_000, 500_000))
        try await committed(1)
        #expect(await outlineRows().first == ShapeVertex(x: first[0].x + 200_000, y: first[0].y))
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await outlineRows() == first)
        // A corner press drags that vertex (and its closing copy).
        b.viewer.select(polygon)
        #expect(controls.onEditBegin?(point(1_000, 1_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(-299_000, -399_000))
        await b.viewer.editor.previewed()
        controls.onEditEnd?(point(-299_000, -399_000))
        try await committed(1)
        let shaped = await outlineRows()
        #expect(shaped.first == ShapeVertex(x: -300_000, y: -400_000) && shaped.last == shaped.first && shaped[1] == first[1], "\(shaped)")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        // An arrow key moves the polygon by the grid; Undo restores.
        b.viewer.select(polygon)
        #expect(controls.onNudge?(0, 1) == true)
        try await committed(1)
        #expect(await outlineRows().first == ShapeVertex(x: first[0].x, y: first[0].y + 50_000), "\(b.viewer.editor.error ?? "")")
    }

    /// poly-handles P1: a polygon vertex drag snaps like any drag: the corner lands on a pad centre within reach (Pad(1) at
    /// (2000, 4000) mil) with the snap marker shown, else on the grid (Snap on) with no marker; the release commits that point.
    @Test func aPolygonVertexDragSnapsToAnObjectThenTheGrid() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [outline], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor), polygon = ObjectRef.polygon(PolygonID(b.document, 0)!)
        b.viewer.editor.grid = 300_000
        b.viewer.select(polygon)
        #expect(controls.onEditBegin?(point(1_000, 1_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        // The query (2_000_002, 3_999_997) is within reach of Pad(1)'s centre.
        controls.onEditChange?(point(2_001_002, 4_000_997))
        await b.viewer.editor.previewed()
        #expect(controls.snapMarker == point(2_000_000, 4_000_000), "\(String(describing: controls.snapMarker))")
        #expect(segments(controls.editOverlay).contains { $0.starts(with: [2_000_000, 4_000_000]) || $0.suffix(2) == [2_000_000, 4_000_000] }, "\(segments(controls.editOverlay))")
        // The handles stay during the drag, the dragged one on the snap (4 corners, 4 edge midpoints).
        #expect(controls.selection?.handles?.contains(point(2_000_000, 4_000_000)) == true && controls.selection?.handles?.count == 8, "\(String(describing: controls.selection?.handles))")
        // Far from every object: the 300_000 grid (query (-310_000, -410_000) rounds to (-300_000, -300_000)).
        controls.onEditChange?(point(-309_000, -409_000))
        await b.viewer.editor.previewed()
        #expect(controls.snapMarker == nil)
        controls.onEditEnd?(point(-309_000, -409_000))
        for _ in 0..<400 { if await editor.state().undoCount == 1 { break }; try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let board = await editor.board(), first = board.shapeOutlines[board.polygons[PolygonID(board.document, 0)!]!.outline].first
        #expect(first?.x == -300_000 && first?.y == -300_000, "\(String(describing: first))")
    }

    /// poly-handles P2: the selected polygon's handles include its edge midpoints. A press on the top edge's midpoint drags that
    /// edge parallel to itself, its line through Pad(1)'s centre (2_000_000, 4_000_000) within reach (marker shown; the sides
    /// stretch); the release commits one undo step and Undo restores. Polygon 1, a house, refuses its floor pushed through its
    /// roof: the reason in `error`, the outline unchanged.
    @Test func aPolygonEdgeDragMovesTheEdgeParallelSnapsAndRefusesACrossing() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        let house = "|LAYER=TOP|NAME=H|VX0=0mil|VY0=-1000mil|VX1=200mil|VY1=-1000mil|VX2=200mil|VY2=-900mil|VX3=100mil|VY3=-850mil|VX4=0mil|VY4=-900mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [outline, house], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor)
        func rows(_ slot: UInt32) async -> [[Int64]] {
            let board = await editor.board()
            return board.shapeOutlines[board.polygons[PolygonID(board.document, slot)!]!.outline].map { [$0.x, $0.y] }
        }
        let first = await rows(0)
        b.viewer.select(.polygon(PolygonID(b.document, 0)!))
        let handles = controls.selection?.handles ?? []
        #expect(handles.count == 8 && [point(1_000_000, 0), point(2_000_000, 500_000), point(1_000_000, 1_000_000), point(0, 500_000)].allSatisfy(handles.contains), "\(handles)")
        #expect(controls.onEditBegin?(point(1_000_500, 1_000_500), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        // The query (2_000_002, 3_999_997) is within reach of Pad(1)'s centre: the top edge's line goes through it.
        controls.onEditChange?(point(2_000_502, 4_000_497))
        await b.viewer.editor.previewed()
        #expect(controls.snapMarker == point(2_000_000, 4_000_000), "\(String(describing: controls.snapMarker))")
        #expect(segments(controls.editOverlay).contains([2_000_000, 4_000_000, 0, 4_000_000]) && controls.hidden.contains(.polygon(0)), "\(segments(controls.editOverlay))")
        #expect(controls.selection?.handles?.contains(point(1_000_000, 4_000_000)) == true, "\(String(describing: controls.selection?.handles))")
        controls.onEditEnd?(point(2_000_502, 4_000_497))
        for _ in 0..<400 { if await editor.state().undoCount == 1 { break }; try await Task.sleep(for: .milliseconds(25)) }
        try #require(await editor.state().undoCount == 1, "\(b.viewer.editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let moved = await rows(0)
        #expect(moved == [[0, 0], [2_000_000, 0], [2_000_000, 4_000_000], [0, 4_000_000], [0, 0]], "\(moved)")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await rows(0) == first)

        // The house's floor (midpoint (1_000_000, -10_000_000)) pushed up 120 mil crosses its roof: refused, nothing committed.
        let roof = await rows(1)
        b.viewer.select(.polygon(PolygonID(b.document, 1)!))
        #expect(controls.onEditBegin?(point(1_000_000, -10_000_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(1_000_000, -8_800_000))
        await b.viewer.editor.previewed()
        controls.onEditEnd?(point(1_000_000, -8_800_000))
        for _ in 0..<400 { if b.viewer.editor.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
        #expect(b.viewer.editor.error == "A polygon outline cannot cross itself.", "\(b.viewer.editor.error ?? "none")")
        let after = await rows(1), undos = await editor.state().undoCount
        #expect(undos == 0 && after == roof)
    }

    /// DF-1251: a press on a straight edge of the selected polygon (off its corner and midpoint handles) breaks it: a new corner
    /// dragged on the grid, one undo step. Delete while a corner is held removes it (one undo step; the release adds nothing);
    /// below three corners it refuses; Esc or Delete during an insert drag commits nothing (DF-1440). On Polygon(1), a press on its
    /// arc's midpoint handle bulges the arc (pcb-arcs A2), a press elsewhere on its arc edge splits the arc and Delete on the arc's
    /// end corner straightens the edge (pcb-arcs A1).
    @Test func aPolygonEdgePressInsertsACornerAndDeleteRemovesAHeldOne() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        func vertex(_ i: Int, _ kind: Int, _ x: Int, _ y: Int, _ cx: Int = 0, _ cy: Int = 0, _ sa: String = " 0.00000000000000E+0000", _ ea: String = " 0.00000000000000E+0000", _ r: Int = 0) -> String {
            "|KIND\(i)=\(kind)|VX\(i)=\(x)mil|VY\(i)=\(y)mil|CX\(i)=\(cx)mil|CY\(i)=\(cy)mil|SA\(i)=\(sa)|EA\(i)=\(ea)|R\(i)=\(r)mil"
        }
        // Stored as Altium does (every vertex one block of keys, angles in the Delphi real form): the arc gate is on by default.
        let arc = "|LAYER=TOP|NAME=A" + vertex(0, 1, 0, -1000, 50, -1000, " 1.80000000000000E+0002", " 3.60000000000000E+0002", 50) + vertex(1, 0, 100, -1000) + vertex(2, 0, 100, -900) + vertex(3, 0, 0, -900)
        let b = try await open(PcbPrimitiveFixture.board(polygons: [outline, arc], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor), board = b.viewer.editor
        func rows(_ slot: UInt32) async -> [[Int64]] {
            let board = await editor.board()
            return board.shapeOutlines[board.polygons[PolygonID(board.document, slot)!]!.outline].map { [$0.x, $0.y] }
        }
        func committed(_ undos: Int) async throws {
            for _ in 0..<400 { if await editor.state().undoCount == undos { break }; try await Task.sleep(for: .milliseconds(25)) }
            try #require(await editor.state().undoCount == undos, "\(board.error ?? "")")
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        func refused(_ reason: String) async throws {
            for _ in 0..<400 { if board.error != nil { break }; try await Task.sleep(for: .milliseconds(25)) }
            #expect(board.error == reason, "\(board.error ?? "none")")
        }
        b.viewer.select(.polygon(PolygonID(b.document, 0)!))
        // The right edge, 30 mil up: a new corner dragged out 50 mil (on the 5 mil grid).
        #expect(controls.onEditBegin?(point(2_000_500, 300_000), 1_000, false) == true, "\(board.error ?? "")")
        #expect(board.canDelete && !board.canRotate)
        controls.onEditChange?(point(2_500_300, 300_000))
        await board.previewed()
        #expect(segments(controls.editOverlay).contains([2_000_000, 0, 2_500_000, 300_000]), "\(segments(controls.editOverlay))")
        controls.onEditEnd?(point(2_500_300, 300_000))
        try await committed(1)
        #expect(await rows(0) == [[0, 0], [2_000_000, 0], [2_500_000, 300_000], [2_000_000, 1_000_000], [0, 1_000_000], [0, 0]])
        // Corner 3 (200, 100 mil) held, Delete: removed in one step; the release commits nothing more.
        b.viewer.select(.polygon(PolygonID(b.document, 0)!))
        #expect(controls.onEditBegin?(point(2_000_500, 1_000_500), 1_000, false) == true, "\(board.error ?? "")")
        controls.onDelete?()
        try await committed(2)
        controls.onEditEnd?(point(2_000_500, 1_000_500))
        try await Task.sleep(for: .milliseconds(100))
        let held = await rows(0), afterRelease = await editor.state().undoCount
        #expect(afterRelease == 2 && held == [[0, 0], [2_000_000, 0], [2_500_000, 300_000], [0, 1_000_000], [0, 0]], "\(held)")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await rows(0) == [[0, 0], [2_000_000, 0], [2_500_000, 300_000], [2_000_000, 1_000_000], [0, 1_000_000], [0, 0]])
        // Three corners left: Delete refuses.
        for (k, vertex) in [point(2_500_000, 300_000), point(2_000_000, 1_000_000)].enumerated() {
            b.viewer.select(.polygon(PolygonID(b.document, 0)!))
            #expect(controls.onEditBegin?(vertex, 1_000, false) == true)
            controls.onDelete?()
            try await committed(2 + k)
        }
        #expect(await rows(0) == [[0, 0], [2_000_000, 0], [0, 1_000_000], [0, 0]])
        b.viewer.select(.polygon(PolygonID(b.document, 0)!))
        #expect(controls.onEditBegin?(point(0, 1_000_000), 1_000, false) == true)
        controls.onDelete?()
        try await refused("A polygon outline needs at least three vertices.")
        controls.onEditCancel?()

        // DF-1440 (3): an insert drag ended by Esc, or by Delete (the new corner goes with the drag), commits nothing.
        let kept = await rows(0), undos = await editor.state().undoCount
        for end in [{ controls.onEditCancel?() }, { controls.onDelete?() }] {
            b.viewer.select(.polygon(PolygonID(b.document, 0)!))
            #expect(controls.onEditBegin?(point(500_000, 500), 1_000, false) == true, "\(board.error ?? "")")
            controls.onEditChange?(point(500_000, -300_000))
            await board.previewed()
            end()
            // `onDelete` runs in a Task: let it end the drag before the release, as a key press does before a later mouse-up.
            try await Task.sleep(for: .milliseconds(100))
            controls.onEditEnd?(point(500_000, -300_000))
            try await Task.sleep(for: .milliseconds(100))
            let now = await rows(0), count = await editor.state().undoCount
            #expect(now == kept && count == undos, "\(now)")
        }

        // pcb-arcs A2 (DF-1360), Polygon(1): a press on its arc's midpoint handle (the lowest point) bulges it 50 mil further down,
        // both ends kept (sagitta 100 mil on the 50 mil half chord); the drag's handles are the preview outline's (corners, the
        // moved arc midpoint). One undo step; Undo restores.
        let before = await rows(1)
        b.viewer.select(.polygon(PolygonID(b.document, 1)!))
        #expect(controls.selection?.handles?.contains { hypot($0.x - 500_000, $0.y + 10_500_000) < 1 } == true, "\(String(describing: controls.selection?.handles))")
        #expect(controls.onEditBegin?(point(500_500, -10_500_000), 1_000, false) == true, "\(board.error ?? "")")
        controls.onEditChange?(point(500_000, -11_000_000))
        await board.previewed()
        let dragHandles = controls.selection?.handles ?? []
        #expect(dragHandles.count == 8 && dragHandles.contains { hypot($0.x - 500_000, $0.y + 11_000_000) < 2 } && dragHandles.contains(point(1_000_000, -10_000_000)), "\(dragHandles)")
        controls.onEditEnd?(point(500_000, -11_000_000))
        try await committed(undos + 1)
        let bulged = await editor.board(), bulge = bulged.shapeOutlines[bulged.polygons[PolygonID(bulged.document, 1)!]!.outline]
        #expect(await rows(1) == before)
        #expect(bulge.first.flatMap(BoardDelta.arcSweep).map { abs($0 - 4 * atan(2.0) * 180 / .pi) < 1e-6 } == true, "\(Array(bulge))")
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await rows(1) == before)
        #expect(await editor.state().undoCount == undos)

        // pcb-arcs A1, Polygon(1): a press on its arc edge (at 225 degrees, off the midpoint handle) splits it there and drags the
        // new corner to 50 mil below the arc (one undo step); Delete on the arc's end corner held removes it, the new corner's arc
        // edge becoming straight.
        b.viewer.select(.polygon(PolygonID(b.document, 1)!))
        #expect(controls.onEditBegin?(point(146_447, -10_353_553), 1_000, false) == true, "\(board.error ?? "")")
        controls.onEditChange?(point(500_000, -11_000_000))
        await board.previewed()
        controls.onEditEnd?(point(500_000, -11_000_000))
        try await committed(undos + 1)
        func arcs() async -> [Bool] { let board = await editor.board(); return board.shapeOutlines[board.polygons[PolygonID(board.document, 1)!]!.outline].map(\.isArc) }
        #expect(await rows(1) == [[0, -10_000_000], [500_000, -11_000_000], [1_000_000, -10_000_000], [1_000_000, -9_000_000], [0, -9_000_000]])
        #expect(await arcs() == [true, true, false, false, false])
        b.viewer.select(.polygon(PolygonID(b.document, 1)!))
        #expect(controls.onEditBegin?(point(1_000_000, -10_000_000), 1_000, false) == true)
        controls.onDelete?()
        try await committed(undos + 2)
        #expect(await rows(1) == [[0, -10_000_000], [500_000, -11_000_000], [1_000_000, -9_000_000], [0, -9_000_000]])
        #expect(await arcs() == [true, false, false, false])
    }

    /// Delete and an arrow key on a selection holding Polygon(0) and Track(0): one commit each (the polygon with its pour piece
    /// removed, or moved by the grid with the track), and Undo restores.
    @Test func aPolygonInAMixedSelectionDeletesAndMovesWithTheRest() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], polygons: [outline], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor), polygonID = PolygonID(b.document, 0)!
        let both: Set<ObjectRef> = [.polygon(polygonID), b.ref(.tracks, 0)]
        func settle(_ undos: Int) async throws {
            for _ in 0..<400 { if await editor.state().undoCount == undos { break }; try await Task.sleep(for: .milliseconds(25)) }
            try #require(await editor.state().undoCount == undos, "\(b.viewer.editor.error ?? "")")
            b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        let first = await editor.board().polygons[polygonID]!.outline
        b.viewer.select(both, extending: false)
        #expect(controls.onNudge?(0, 1) == true)
        try await settle(1)
        #expect(trackX(b) == [0, 50_000, 1_000_000, 50_000])
        let moved = await editor.board()
        #expect(moved.shapeOutlines[moved.polygons[polygonID]!.outline].first?.y == 50_000)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        b.viewer.select(both, extending: false)
        controls.onDelete?()
        try await settle(1)
        #expect(b.viewer.editor.error == nil && b.viewer.selection.isEmpty && trackX(b) == nil && b.viewer.model?.tracks[TrackID(b.document, 1)!] == nil)
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await editor.board().polygons[polygonID]?.outline == first && trackX(b) != nil && b.viewer.model?.tracks[TrackID(b.document, 1)!] != nil)
    }

    /// DF-1232: Delete on a selected dimension removes it as one "Delete" commit (gate on: it saves); Undo restores it; Cut refuses it with Copy's sentence; a locked one refuses.
    @Test func aSelectedDimensionDeletesAsOneStep() async throws {
        func record(_ text: String) -> [UInt8] {
            let t = Array(text.utf8), n = t.count + 1
            return [UInt8(text.firstMatch(of: /DIMENSIONKIND=([0-9]+)/).flatMap { UInt8($0.1) } ?? 0), 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + t + [0]
        }
        let dims = record(StackFixture.dimensions[0]) + record(StackFixture.dimensions[1])
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Dimensions6/Header", [2, 0, 0, 0]), ("Dimensions6/Data", dims)], headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        let free = ObjectRef.dimension(DimensionID(b.document, 0)!), locked = ObjectRef.dimension(DimensionID(b.document, 1)!)
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        b.viewer.select(free)
        controls.onCut?(); await editor.clipboardApplied()
        #expect(editor.error == "Dimensions cannot be copied on the canvas yet.", "\(editor.error ?? "none")")
        b.viewer.select(free)   // alone: the fixture's track removal does not save, and the gate is on
        controls.onDelete?()
        try await until { await labels() == ["Delete"] }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let deleted = await session.board()
        #expect(editor.error == nil && deleted.removedDimensions == [0] && b.viewer.selection.isEmpty, "\(editor.error ?? "")")
        #expect(await session.current.document.polygonEditBlocker == nil)   // the gate is on by default: the delete saves
        await b.model.undo()
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await session.board().removedDimensions.isEmpty)
        b.viewer.select(locked)
        controls.onDelete?()
        try await until { editor.error != nil }
        let kept = await session.board().removedDimensions
        #expect(editor.error?.contains("Dimension(1) is locked") == true && kept.isEmpty, "\(editor.error ?? "none")")
    }

    /// DF-1232: Delete on selected U1 removes it with its five rows and a free track as one "Delete" commit (gate on, the default: the save has no blocker); Undo restores them all.
    @Test func aSelectedComponentDeletesWithItsRows() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true, maskEntry: false)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, session = try #require(b.model.editor), u1 = ComponentID(b.document, 0)!
        b.viewer.select([.component(u1), b.ref(.tracks, 0)], extending: false)
        controls.onDelete?()
        try await until { await session.session.undoHistory.map(\.label) == ["Delete"] }
        let deleted = await session.board()
        #expect(b.viewer.editor.error == nil && deleted.components[u1] == nil && deleted.tracks.count == 6 && deleted.texts.count == 2 && deleted.pads.count == 4, "\(b.viewer.editor.error ?? "")")
        #expect(await session.current.document.polygonEditBlocker == nil)
        await b.model.undo()
        let restored = await session.board()
        #expect(restored.components[u1] != nil && restored.tracks.count == 8 && restored.texts.count == 5 && restored.pads.count == 5)
    }

    /// A queued arrow press belongs to the selection it was pressed on: a selection changed while the commit settles drops it.
    @Test func aQueuedArrowPressIsDroppedWhenTheSelectionChanges() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = try #require(b.model.editor)
        func track1() -> [Int64]? { b.viewer.model?.tracks[TrackID(b.document, 1)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } }
        let before = track1()
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onNudge?(0, 1) == true && controls.onNudge?(0, 1) == true)
        b.viewer.select(b.ref(.tracks, 1))
        for _ in 0..<400 { if await editor.state().undoCount == 1 { break }; try await Task.sleep(for: .milliseconds(25)) }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await editor.state().undoCount == 1)
        #expect(trackX(b) == [0, 50_000, 1_000_000, 50_000] && track1() == before)
    }

    /// Holds every queued board edit (`beforeEdit`) until `open`.
    @MainActor final class Hold {
        var open = false, arrivals = 0, drained = false
        func pass() async { arrivals += 1; while !open { try? await Task.sleep(for: .milliseconds(10)) } }
    }
    private func until(_ done: () async -> Bool) async throws {
        for _ in 0..<400 { if await done() { return }; try await Task.sleep(for: .milliseconds(25)) }
        Issue.record("timed out")
    }

    /// A Delete sent while an arrow-key Move is held on the board's queue lands after it (both in the history, in
    /// order), a close's `drain` returns only once that Delete is committed, and an Undo sent while a Delete is held undoes it.
    @Test func deleteAndUndoQueueBehindARunningEdit() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), hold = Hold()
        b.model.beforeEdit = { await hold.pass() }
        defer { hold.open = true; b.model.beforeEdit = nil }
        b.viewer.select(b.ref(.tracks, 0))
        #expect(controls.onNudge?(0, 1) == true)
        try await until { hold.arrivals == 1 }
        b.viewer.select(b.ref(.tracks, 6))
        #expect(editor.canDelete)
        controls.onDelete?()
        try await until { hold.arrivals == 2 }
        let draining = Task { await b.model.drain(); hold.drained = true }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!hold.drained)
        hold.open = true
        await draining.value
        let labels = await session.session.undoHistory.map(\.label)
        #expect(labels == ["Move", "Delete"], "\(labels) \(editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(trackX(b) == [0, 50_000, 1_000_000, 50_000] && b.viewer.model?.tracks[TrackID(b.document, 6)!] == nil && b.viewer.selection.isEmpty)
        hold.open = false; hold.arrivals = 0
        b.viewer.select(b.ref(.vias, 1))
        controls.onDelete?()
        try await until { hold.arrivals == 1 }
        let undoing = Task { await editor.undo() }
        try await until { hold.arrivals == 2 }
        hold.open = true
        await undoing.value
        let undos = await session.session.undoHistory.map(\.label), redos = await session.session.redoHistory.map(\.label)
        #expect(undos == ["Move", "Delete"] && redos == ["Delete"], "\(undos) \(redos)")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.vias[ViaID(b.document, 1)!] != nil)
    }

    /// DF-1400: an Undo sent while the first Delete of a board with no history runs still undoes it once it lands (the check is
    /// made on the queue, not at arrival, when `canUndo` is still false).
    @Test func undoQueuesBehindTheFirstDelete() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), hold = Hold()
        b.model.beforeEdit = { await hold.pass() }
        defer { hold.open = true; b.model.beforeEdit = nil }
        b.viewer.select(b.ref(.vias, 1))
        controls.onDelete?()
        try await until { hold.arrivals == 1 }
        #expect(!editor.canUndo)
        let undoing = Task { await editor.undo() }
        try await until { hold.arrivals == 2 }
        hold.open = true
        await undoing.value
        let undos = await session.session.undoHistory.map(\.label), redos = await session.session.redoHistory.map(\.label)
        #expect(undos.isEmpty && redos == ["Delete"], "\(undos) \(redos)")
    }

    /// DF-1400: Rotate, Copy and Cut with no drawn selection bounds yet refuse with the changed-selection reason (no anchor at
    /// (0,0), no silent nothing).
    @Test func missingSelectionBoundsRefuse() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        b.viewer.select(b.ref(.tracks, 0))
        controls.selection = nil
        await editor.rotateSelection()
        #expect(editor.error == "The selection changed; select it again.", "\(editor.error ?? "none")")
        editor.error = nil
        controls.onCopy?(); await editor.clipboardApplied()
        #expect(editor.error == "The selection changed; select it again.", "\(editor.error ?? "none")")
        editor.error = nil
        controls.onCut?(); await editor.clipboardApplied()
        let undos = await session.session.undoHistory.map(\.label)
        #expect(editor.error == "The selection changed; select it again." && undos.isEmpty, "\(editor.error ?? "none") \(undos)")
    }

    /// DF-1400: the paste preview builds the board's net-name table once per shown version, not per hover.
    @Test func pastePreviewBuildsNetTableOncePerVersion() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        b.viewer.select(b.ref(.tracks, 0))
        controls.onCopy?(); await editor.clipboardApplied()
        controls.onPaste?(); await editor.clipboardApplied()
        for i in 1...4 { controls.onHover?(point(Double(i) * 1_000_000, 8_000_000)); await editor.previewed() }
        #expect(editor.pasteNetBuilds == 1, "\(editor.pasteNetBuilds)")
    }

    /// Rotate Selection (Space at rest): Track(0) (0 to 100 mil at y 0) turns a quarter turn counterclockwise about its centre
    /// (50, 0) mil as one "Rotate"; a locked polygon is refused as the move refuses it (pcb-rotate R2) and commits nothing.
    @Test func rotateTurnsTheSelectionAboutItsCentre() async throws {
        let locked = "|LAYER=TOP|NAME=P|NET=0|LOCKED=TRUE|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [locked], headers: true)); defer { Task { await b.close() } }
        let editor = b.viewer.editor, session = try #require(b.model.editor)
        #expect(!editor.canRotate)
        b.viewer.select(.polygon(PolygonID(b.document, 0)!))
        #expect(editor.canRotate)
        await editor.rotateSelection()
        let none = await session.state().undoCount
        #expect(editor.error == "Locked objects cannot be moved; unlock them in Properties first." && none == 0, "\(editor.error ?? "none")")
        b.viewer.select(b.ref(.tracks, 0))
        await editor.rotateSelection()
        let labels = await session.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Rotate"], "\(labels) \(editor.error ?? "")")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(trackX(b) == [500_000, -500_000, 500_000, 500_000], "\(trackX(b) ?? [])")
    }

    /// pcb-rotate R1: Rotate Selection of U1 alone is `MoveComponent`'s quarter turn about its origin (children and designator
    /// with it) as one "Rotate"; undo restores the opened rows exactly, redo turns it again, and the in-place save reopens as
    /// the edited board (the preserving writer's component move).
    @Test func rotateTurnsOneComponentAboutItsOrigin() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let editor = b.viewer.editor, session = try #require(b.model.editor), u1 = ComponentID(b.document, 0)!
        let original = await session.state().document
        let expected = try MoveComponent(component: u1, deltaX: 0, deltaY: 0, degrees: 90).moved(original).board
        b.viewer.select(.component(u1))
        // B1445: the publish starts the live check and the repour scheduler (drcLands, rowCompares 0/5 by timing); neither is measured here.
        b.viewer.liveCheckEnabled = false; b.model.repoursAfterEdits = { false }
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        let start = ContinuousClock.now
        await editor.rotateSelection()
        // `pcb-rotate-component` (tools/perf-baseline.json): the queued commit's work, `rotate.<kind>`.
        #if DEBUG
        PerfBaseline.check("pcb-rotate-component", .interactive, ContinuousClock.now - start, PerfBaseline.work(b.document, prefix: "rotate."))
        #endif
        let turned = await session.state().board, labels = await session.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Rotate"], "\(labels) \(editor.error ?? "")")
        #expect(PcbDocument.samePrimitives(turned, expected) && turned.components[u1]?.rotation == 90 && turned.components[u1]?.x == 10_000_000)
        await b.model.undo()
        let undone = await session.state().board
        #expect(PcbDocument.samePrimitives(undone, original.board) && !b.model.dirty)
        await b.model.redo()
        let redone = await session.state().board
        #expect(PcbDocument.samePrimitives(redone, expected))
        let saved = await editor.save(to: nil)
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")), document: b.document).board
        #expect(saved && PcbDocument.samePrimitives(reopened, expected))
    }

    /// pcb-rotate R1: U1, an unlocked U2 at (3000, 1000) mil and a free track from (3000, 3000) to (3100, 3000) mil turn as one
    /// "Rotate" about the centre of the selection's drawn bounds P: each origin to P + R(o - P) and turned 90 degrees (U1's
    /// Pad(0) with it), the track turned. (The far track keeps the turned origins positive: the preserving writer keeps a
    /// coordinate property's text length, so "1000mil" cannot become "-1750mil".)
    @Test func rotateTurnsComponentsAndRowsAboutTheSelectionCentre() async throws {
        let u2 = "|LAYER=TOP|X=3000mil|Y=1000mil|ROTATION= 0.00000000000000E+0000|SOURCEDESIGNATOR=U2|NAMEON=T|COMMENTON=F"
        let b = try await open(PcbPrimitiveFixture.board(clean: true, runs: [[30_000_000, 30_000_000, 31_000_000, 30_000_000]], headers: true, u2: u2))
        defer { Task { await b.close() } }
        let editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document, ids = [ComponentID(d, 0)!, ComponentID(d, 1)!]
        let before = await session.state().board
        b.viewer.select([.component(ids[0]), .component(ids[1]), b.ref(.tracks, 6)], extending: false)
        let drawn = try #require(b.viewer.controls.selection), p = try #require(editor.snapped(drawn.bounds.center))
        await editor.rotateSelection()
        let after = await session.state().board, labels = await session.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Rotate"], "\(labels) \(editor.error ?? "")")
        func turned(_ x: Int64, _ y: Int64) -> [Int64] { [p.x - (y - p.y), p.y + (x - p.x)] }
        for id in ids {
            let o = try #require(before.components[id]), n = try #require(after.components[id])
            #expect([n.x, n.y] == turned(o.x, o.y) && n.rotation == 90, "\(id) \([n.x, n.y]) \(n.rotation)")
        }
        let pad = try #require(before.pads[PadID(d, 0)!]), padAfter = try #require(after.pads[PadID(d, 0)!])
        #expect([padAfter.x, padAfter.y] == turned(pad.x, pad.y), "\([padAfter.x, padAfter.y])")
        #expect(after.tracks[TrackID(d, 6)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == turned(30_000_000, 30_000_000) + turned(31_000_000, 30_000_000))
    }

    /// pcb-rotate R1: Shift+Space at rest (`rotateSelection(quarterTurns: -1)`) turns U1 clockwise (`MoveComponent` at 270
    /// degrees); the locked U2, alone or with U1, refuses with the move's sentence and commits nothing.
    @Test func rotateClockwiseAndALockedComponent() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let editor = b.viewer.editor, session = try #require(b.model.editor), u1 = ComponentID(b.document, 0)!, u2 = ComponentID(b.document, 1)!
        for selection: Set<ObjectRef> in [[.component(u2)], [.component(u1), .component(u2)]] {
            b.viewer.select(selection, extending: false)
            await editor.rotateSelection()
            let none = await session.state().undoCount
            #expect(editor.error == "U2 is locked; unlock it in Properties first." && none == 0, "\(editor.error ?? "none")")
        }
        let expected = try MoveComponent(component: u1, deltaX: 0, deltaY: 0, degrees: 270).moved(await session.state().document).board
        b.viewer.select(.component(u1))
        await editor.rotateSelection(quarterTurns: -1)
        let turned = await session.state().board
        #expect(editor.error == nil && PcbDocument.samePrimitives(turned, expected) && turned.components[u1]?.rotation == 270, "\(editor.error ?? "")")
    }

    /// DF-1270: each refusal raised counts (the status bar's clear timer restarts on it), a reset to nil does not.
    @Test func aRefusalRaisedAgainCountsAndNilDoesNot() {
        let editor = BoardEditController(tab: DocumentTab(pcbOf: DocumentTab(template: URL(filePath: "/B.PcbDoc"))))
        editor.error = "A"
        editor.error = nil
        #expect(editor.errorRaises == 1)
        editor.error = "A"
        #expect(editor.errorRaises == 2)
    }

    /// DF-1480: the rotation step defaults to 90 and any value outside (0, 360) reads as 90.
    @Test func rotationStepDefaultsToNinety() {
        let store = UserDefaults(suiteName: "rotation-step-\(UUID().uuidString)")!
        #expect(EditorSettings.rotationStep(store) == 90)
        for (value, read) in [(45.0, 45.0), (0, 90), (-30, 90), (360, 90), (400, 90), (30.5, 30.5)] {
            store.set(value, forKey: EditorSettings.rotationStepKey)
            #expect(EditorSettings.rotationStep(store) == read, "\(value)")
        }
    }

    /// DF-1480: at a 45 degree step U1 alone turns as `MoveComponent(degrees: 45)` about its origin; Shift+Space turns it back
    /// (315 on the board is 45 less than 0 again after two counts); undo restores the opened rows exactly.
    @Test func rotateAtAStepOf45TurnsOneComponent() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let editor = b.viewer.editor, session = try #require(b.model.editor), u1 = ComponentID(b.document, 0)!
        editor.rotationStep = { 45 }
        let original = await session.state().document
        let expected = try MoveComponent(component: u1, deltaX: 0, deltaY: 0, degrees: 45).moved(original).board
        b.viewer.select(.component(u1))
        await editor.rotateSelection()
        let turned = await session.state().board
        #expect(editor.error == nil && PcbDocument.samePrimitives(turned, expected) && turned.components[u1]?.rotation == 45, "\(editor.error ?? "")")
        await b.model.undo()
        #expect(PcbDocument.samePrimitives(await session.state().board, original.board) && !b.model.dirty)
        await editor.rotateSelection(quarterTurns: -1)
        #expect(await session.state().board.components[u1]?.rotation == 315)
    }

    /// DF-1480, DF-1486, DF-1487: at 45 degrees Track(0) turns about the centre P of its drawn bounds with each end rounded to a
    /// tick (the `ComponentPlacement` rule); undo restores it exactly. The free Pad(1) alone turns 45 about its centre. Polygon(0),
    /// whose first edge is an arc, turns 45 about its bounds centre with its piece Track(1) removed: vertices and the arc's centre
    /// rounded to ticks, its angles plus 45 (SA 180 to 225, EA 360 to 45), radius kept; the in-place save reopens as it.
    @Test func rotateAtAStepOf45TurnsAFreeTrackAPadAndAPolygon() async throws {
        let arc = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0= 1.80000000000000E+0002|EA0= 3.60000000000000E+0002"
            + "|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [arc], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let editor = b.viewer.editor, session = try #require(b.model.editor), id = PolygonID(b.document, 0)!
        editor.rotationStep = { 45 }
        let before = await session.state().board
        func outline(_ board: Board) -> [ShapeVertex] { Array(board.shapeOutlines[board.polygons[id]!.outline]) }
        b.viewer.select(b.ref(.pads, 1))
        await editor.rotateSelection()
        let pad = await session.state().board.pads[PadID(b.document, 1)!]
        #expect(editor.error == nil && pad.map { [Double($0.x), Double($0.y), $0.rotation] } == [2_000_000, 4_000_000, 45], "\(editor.error ?? "")")
        await b.model.undo()
        b.viewer.select(b.ref(.tracks, 0))
        let drawn = try #require(b.viewer.controls.selection), p = try #require(editor.snapped(drawn.bounds.center))
        await editor.rotateSelection()
        let after = await session.state().board
        func turned(_ x: Int64, _ y: Int64) -> [Int64] {
            let c = 0.5.squareRoot() , dx = Double(x - p.x), dy = Double(y - p.y)
            return [p.x + Int64((c * (dx - dy)).rounded()), p.y + Int64((c * (dx + dy)).rounded())]
        }
        let start = before.tracks[TrackID(b.document, 0)!]!
        #expect(editor.error == nil && after.tracks[TrackID(b.document, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == turned(start.startX, start.startY) + turned(start.endX, start.endY))
        await b.model.undo()
        #expect(PcbDocument.samePrimitives(await session.state().board, before) && !b.model.dirty)
        b.viewer.select(.polygon(id))
        let shape = try #require(b.viewer.controls.selection), q = try #require(editor.snapped(shape.bounds.center))
        await editor.rotateSelection()
        let rotated = await session.state().board, expected = BoardDelta.turned(outline(before), degrees: 45, about: q)
        #expect(editor.error == nil && outline(rotated) == expected && rotated.tracks[TrackID(b.document, 1)!] == nil, "\(editor.error ?? "") \(outline(rotated))")
        #expect(expected[0].startAngle == 225 && expected[0].endAngle == 45 && expected[0].radius == outline(before)[0].radius)
        let saved = await editor.save(to: nil)
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")), document: b.document).board
        #expect(saved && outline(reopened) == expected, "\(b.model.error ?? "") \(outline(reopened))")
    }

    /// pcb-rotate R2: Polygon(0), a 100 x 100 mil outline whose first edge is an arc bulging down to y -50 mil, owning Track(1),
    /// selected alone turns a quarter turn about the centre of its drawn bounds P as one "Rotate": each vertex and the arc's
    /// centre to P + R(v - P), the arc's angles plus 90 (EA 360 to 90), radius kept; its piece removed. Undo restores the outline
    /// and the piece exactly; redo and the in-place save reopen as the turned outline (SA and EA in their stored lexeme).
    /// Automatic repour off: `PcbRepourSchedulerTests.aRotatedPourRepoursInTheBackground` covers it.
    @Test func rotateTurnsAPolygonAboutItsBoundsCentre() async throws {
        let arc = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0= 1.80000000000000E+0002|EA0= 3.60000000000000E+0002"
            + "|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let b = try await open(PcbPrimitiveFixture.board(polygons: [arc], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let editor = b.viewer.editor, session = try #require(b.model.editor), id = PolygonID(b.document, 0)!
        func outline(_ board: Board) -> [ShapeVertex] { Array(board.shapeOutlines[board.polygons[id]!.outline]) }
        let before = await session.state().board
        #expect(before.tracks[TrackID(b.document, 1)!] != nil && outline(before)[0].isArc)
        b.viewer.select(.polygon(id))
        let drawn = try #require(b.viewer.controls.selection), p = try #require(editor.snapped(drawn.bounds.center))
        await editor.rotateSelection()
        let after = await session.state().board, labels = await session.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Rotate"], "\(labels) \(editor.error ?? "")")
        func turned(_ x: Int64, _ y: Int64) -> (Int64, Int64) { (p.x - (y - p.y), p.y + (x - p.x)) }
        let expected = outline(before).map { v in
            var v = v
            (v.x, v.y) = turned(v.x, v.y)
            if v.isArc { (v.centerX, v.centerY) = turned(v.centerX, v.centerY); v.startAngle = 270; v.endAngle = 90 }
            return v
        }
        #expect(outline(after) == expected && after.tracks[TrackID(b.document, 1)!] == nil, "\(outline(after))")
        await b.model.undo()
        let undone = await session.state().board
        #expect(outline(undone) == outline(before) && undone.tracks[TrackID(b.document, 1)!] != nil && !b.model.dirty)
        await b.model.redo()
        let saved = await editor.save(to: nil)
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")), document: b.document).board
        // The saved file drops the piece's record: one track fewer (the later ones renumbered).
        #expect(saved && outline(reopened) == expected && reopened.tracks.count == before.tracks.count - 1, "\(b.model.error ?? "")")
    }

    /// pcb-rotate R2: U1, Track(0) and Polygon(0) (200 x 100 mil, a closing copy) turn as one "Rotate" about the centre of the
    /// selection's drawn bounds P: U1's origin to P + R(o - P) and turned 90, the track's ends, every outline vertex (the closing
    /// copy with vertex 0). The save carries both (DF-1254); undo restores.
    @Test func rotateTurnsAMixedSelectionWithAPolygonAsOne() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil|VX3=0mil|VY3=100mil|VX4=0mil|VY4=0mil"
        let b = try await open(PcbPrimitiveFixture.board(clean: true, polygons: [outline], headers: true, maskEntry: false)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!, id = PolygonID(d, 0)!
        let before = await session.state().board
        b.viewer.select([.component(u1), b.ref(.tracks, 0), .polygon(id)], extending: false)
        let drawn = try #require(b.viewer.controls.selection), p = try #require(editor.snapped(drawn.bounds.center))
        await editor.rotateSelection()
        let after = await session.state().board, labels = await session.session.undoHistory.map(\.label)
        #expect(editor.error == nil && labels == ["Rotate"], "\(labels) \(editor.error ?? "")")
        func turned(_ x: Int64, _ y: Int64) -> [Int64] { [p.x - (y - p.y), p.y + (x - p.x)] }
        let o = try #require(before.components[u1]), n = try #require(after.components[u1])
        #expect([n.x, n.y] == turned(o.x, o.y) && n.rotation == 90, "\([n.x, n.y]) \(n.rotation)")
        #expect(after.tracks[TrackID(d, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == turned(0, 0) + turned(1_000_000, 0))
        let vertices = after.shapeOutlines[after.polygons[id]!.outline].map { [$0.x, $0.y] }
        #expect(vertices == before.shapeOutlines[before.polygons[id]!.outline].map { turned($0.x, $0.y) } && vertices.first == vertices.last, "\(vertices)")
        // DF-1254: the component move and the polygon turn save together; the file reopens with both turned.
        let saved = await editor.save(to: nil)
        let reopened = try await PcbDocument(data: Data(contentsOf: b.folder.appending(path: "B.PcbDoc")), document: d).board
        #expect(saved && reopened.components[u1].map { [$0.x, $0.y] } == [n.x, n.y] && reopened.components[u1]?.rotation == 90, "\(b.model.error ?? "")")
        #expect(reopened.shapeOutlines[reopened.polygons[id]!.outline].map { [$0.x, $0.y] } == vertices)
        await b.model.undo()
        #expect(PcbDocument.samePrimitives(await session.state().board, before))
    }

    /// DF-1400: Esc, a right click or a tool change while a Paste waits behind a queued Copy drops it: once the queue is released
    /// nothing floats and no Paste commits.
    @Test func interruptedPasteDoesNotFloat() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), hold = Hold()
        b.viewer.select(b.ref(.tracks, 0))
        controls.onCopy?(); await editor.clipboardApplied()
        #expect(controls.canPaste?() == true)
        b.model.beforeEdit = { await hold.pass() }
        defer { hold.open = true; b.model.beforeEdit = nil }
        let interruptions: [@MainActor () -> Void] = [{ controls.onDeselect?() }, { controls.onRightClick?() },{ editor.tool = .track }, { _ = controls.onPick?(point(0, 0), 1_000, false) }]
        for (i, interrupt) in interruptions.enumerated() {
            hold.open = false; hold.arrivals = 0
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(b.ref(.tracks, UInt32(6 - i)))
            controls.onDelete?()   // a running Delete holds the queue; the Copy and the Paste wait behind it
            try await until { hold.arrivals == 1 }
            b.viewer.select(b.ref(.tracks, 0))
            controls.onCopy?()
            controls.onPaste?()
            interrupt()
            hold.open = true
            await editor.clipboardApplied()
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            #expect(controls.editOverlay.isEmpty, "interruption \(i) floats")
            editor.tool = .select
        }
        let labels = await session.session.undoHistory.map(\.label)
        #expect(!labels.contains("Paste"), "\(labels)")
    }

    /// DF-1400: the click placing a floating paste while another Paste's commit settles is kept and places the rows at the
    /// clicked point once that version shows; Esc or a tool change before then drops it (nothing floats, no second Paste).
    @Test func aPasteClickDuringTheSettleIsQueued() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), hold = Hold()
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        b.viewer.select(b.ref(.tracks, 0))
        controls.onCopy?(); await editor.clipboardApplied()
        b.model.beforeEdit = { await hold.pass() }
        defer { hold.open = true; b.model.beforeEdit = nil }
        let interruptions: [(@MainActor () -> Void)?] = [nil, { controls.onDeselect?() }, { editor.tool = .track }]
        for (i, interrupt) in interruptions.enumerated() {
            hold.open = false; hold.arrivals = 0
            let y = Double(2_000_000 * (i + 1)), before = await labels().count
            controls.onPaste?(); await editor.clipboardApplied()
            _ = controls.onPick?(point(8_000_000, y), 1_000, false)   // the first Paste, held on the queue
            try await until { hold.arrivals == 1 }
            controls.onPaste?(); await editor.clipboardApplied()
            _ = controls.onPick?(point(4_000_000, y), 1_000, false)   // queued: the first one settles
            interrupt?()
            hold.open = true
            try await until { await labels().count == before + 1 }
            b.viewer.load(); await b.viewer.waitUntilLoaded()   // the first Paste shows: the queued click places (no interruption)
            if i == 0 { try await until { await labels().count == before + 2 }; b.viewer.load(); await b.viewer.waitUntilLoaded() }
            editor.tool = .select
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            let board = await session.board(), placed = board.tracks.ids.compactMap { board.tracks[$0] }.filter { $0.startY == Int64(y) && $0.startX >= 3_500_000 }
            let expected: [[Int64]] = [[7_500_000, Int64(y), 8_500_000, Int64(y)]] + (i == 0 ? [[3_500_000, Int64(y), 4_500_000, Int64(y)]] : [])
            #expect(Set(placed.map { [$0.startX, $0.startY, $0.endX, $0.endY] }) == Set(expected) && controls.editOverlay.isEmpty, "interruption \(i): \(placed.map { [$0.startX, $0.endX] })")
        }
        #expect(await labels() == ["Paste", "Paste", "Paste", "Paste"])
    }

    /// DF-1400: a press right after Delete or Rotate, before the new version shows, is held (no refusal): released before then it
    /// does nothing; dragged on, it moves the rows of the new version once it shows (Track(0) turned, then dragged right).
    @Test func aPressWhileDeleteOrRotateSettlesIsHeld() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), hold = Hold()
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        editor.snap = false
        b.model.beforeEdit = { await hold.pass() }
        defer { hold.open = true; b.model.beforeEdit = nil }
        // Delete Via(0) at (300, 0) mil; a press on it while the Delete is held, released before its version shows.
        b.viewer.select(b.ref(.vias, 0))
        controls.onDelete?()
        try await until { hold.arrivals == 1 }
        #expect(controls.onEditBegin?(point(3_000_000, 0), 1_000, false) == true && editor.error == nil)
        controls.onEditChange?(point(3_200_000, 0))
        controls.onEditEnd?(point(3_200_000, 0))
        hold.open = true
        try await until { await labels() == ["Delete"] }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(await labels() == ["Delete"] && editor.error == nil && controls.editOverlay.isEmpty, "\(editor.error ?? "")")
        // Rotate Track(0) (0 to 100 mil at y 0) about its centre (50, 0) mil; a press there while it is held, dragged 20 mil right.
        hold.open = false; hold.arrivals = 0
        b.viewer.select(b.ref(.tracks, 0))
        let rotating = Task { await editor.rotateSelection() }
        try await until { hold.arrivals == 1 }
        #expect(controls.onEditBegin?(point(500_000, 0), 1_000, false) == true && editor.error == nil)
        controls.onEditChange?(point(700_000, 0))
        hold.open = true
        await rotating.value
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        controls.onEditEnd?(point(700_000, 0))
        try await until { await labels().count == 3 }
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let made = await labels()
        #expect(editor.error == nil && trackX(b) == [700_000, -500_000, 700_000, 500_000], "\(editor.error ?? "") \(trackX(b) ?? []) \(made)")
    }

    /// Copy then Paste: Track(0) floats with its anchor (its centre, (50, 0) mil) at the pointer; a click adds it once at the
    /// offset with its net (one "Paste"); Cut removes Track(6) as one "Cut". (Components copy since pcb-paste C2: `copyPasteAComponent`.)
    /// B1891: Copy and Cut also write the picture of the copied objects alone (`BoardEditController.Pasteboard`) for other apps.
    @Test func copyPasteAndCut() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        let system = PcbFakePasteboard(document: b.document)
        BoardEditController.systemPasteboard = system.hook; defer { BoardEditController.systemPasteboard = nil }
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        b.viewer.select(b.ref(.tracks, 0))
        let net = try #require(b.viewer.model?.tracks[TrackID(b.document, 0)!]?.header.net)
        #expect(controls.canCopy?() == true)
        controls.onCopy?(); await editor.clipboardApplied(); await BoardEditController.picture?.value
        #expect(system.written == [PcbFakePasteboard.ids([.pcb(PrimitiveRef(.tracks, 0))])], "\(system.written)")
        #expect(editor.error == nil && controls.canPaste?() == true)
        controls.onPaste?(); await editor.clipboardApplied()
        #expect(b.viewer.selection.isEmpty && controls.floating)   // drc-view U2: a bubble click must not take the placing click
        controls.onHover?(point(8_000_000, 8_000_000))
        await editor.previewed()
        #expect(!controls.editOverlay.isEmpty)
        _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
        try await until { await labels() == ["Paste"] }
        #expect(!controls.floating)
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        let board = await session.board(), pasted = board.tracks.ids.compactMap { board.tracks[$0] }.filter { $0.startY == 8_000_000 }
        #expect(pasted.map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [[7_500_000, 8_000_000, 8_500_000, 8_000_000]] && pasted.first?.header.net == net)
        #expect(controls.editOverlay.isEmpty && editor.error == nil)
        b.viewer.select(b.ref(.tracks, 6))
        controls.onCut?(); await editor.clipboardApplied(); await BoardEditController.picture?.value
        let cut = await labels()
        #expect(cut == ["Paste", "Cut"], "\(cut) \(editor.error ?? "")")
        #expect(system.written.count == 2 && system.written.last == PcbFakePasteboard.ids([.pcb(PrimitiveRef(.tracks, 6))]), "\(system.written)")
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        #expect(b.viewer.model?.tracks[TrackID(b.document, 6)!] == nil && b.viewer.selection.isEmpty)
    }

    /// pcb-paste C1 (`pcb-paste-polygon`, tools/perf-baseline.json): the work of a polygon Paste on the fixture board, phases `paste`
    /// (the click to the version shown) and `reload`; the repour is the scheduler's (off here: `PcbRepourSchedulerTests` count it
    /// apart). Hovering the floating polygon builds the net table once and no other table.
    @Test func pastePolygonWork() async throws {
        let p = "|LAYER=TOP|NAME=P|NET=0|POURINDEX=1|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0=180|EA0=360|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], polygons: [p], headers: true)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        var counts: [String: Int] = [:], total = Duration.zero
        func phase(_ name: String, _ body: () async throws -> Void) async rethrows {
            #if DEBUG
            WorkCount.reset(b.document)
            #endif
            let start = ContinuousClock.now
            try await body()
            total += ContinuousClock.now - start
            #if DEBUG
            counts.merge(PerfBaseline.work(b.document, prefix: name + "."), uniquingKeysWith: +)
            #endif
        }
        func names() async -> [String] { let board = await session.board(); return board.polygons.ids.compactMap { board.polygons[$0]?.name } }
        // The board clipboard is shared by every board window, so another test's Copy may land between this Copy and its Paste:
        // a Paste that did not add P_1 is undone and the round runs again.
        for _ in 0..<5 {
            b.viewer.select(.polygon(PolygonID(b.document, 0)!))
            controls.onCopy?(); await editor.clipboardApplied()
            let builds = editor.pasteNetBuilds
            controls.onPaste?(); await editor.clipboardApplied()
            for i in 1...4 { controls.onHover?(point(Double(i) * 1_000_000, 8_000_000)); await editor.previewed() }
            #expect(editor.pasteNetBuilds - builds <= 1 && !controls.editOverlay.isEmpty, "\(editor.pasteNetBuilds - builds)")
            counts = [:]; total = .zero
            await b.viewer.liveChecked()
            b.viewer.liveCheckEnabled = false  // the live check's full pass (scene, lands) is a late build of the shown version, not the paste's or the reload's work (DF-1661)
            let before = await session.session.undoHistory.count
            try await phase("paste") {
                _ = controls.onPick?(point(4_000_000, 8_000_000), 1_000, false)
                try await until { await session.session.undoHistory.count > before }
            }
            await phase("reload") { b.viewer.load(); await b.viewer.waitUntilLoaded() }
            b.viewer.liveCheckEnabled = true; await b.viewer.liveChecked()
            if await names() == ["P", "P_1"] { break }
            await b.model.undo(); b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        #expect(await names() == ["P", "P_1"])
        #if DEBUG
        PerfBaseline.check("pcb-paste-polygon", .interactive, total, counts)
        #endif
    }

    /// pcb-paste C1: Cut of polygon P (an arc edge) is one "Cut"; with its source gone the Paste floats its outline, a click adds it
    /// as one "Paste" translated exactly (arc centre too), named "P_1", POURINDEX 1, on its net, without pieces, listed for repour;
    /// undo removes it, redo restores it. A Cut of the locked polygon refuses with Delete's sentence and leaves the clipboard; a
    /// mixed Copy (polygon and Track(0)) pastes both in one "Paste"; a split plane refuses Copy.
    @Test func cutPasteAPolygon() async throws {
        let p = "|LAYER=TOP|NAME=P|NET=0|POURINDEX=4|VX0=0mil|VY0=0mil|KIND0=1|CX0=50mil|CY0=0mil|R0=50mil|SA0=180|EA0=360|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil"
        let locked = "|LAYER=TOP|NAME=L|LOCKED=TRUE|POURINDEX=5|VX0=0mil|VY0=0mil|VX1=10mil|VY1=0mil|VX2=10mil|VY2=10mil"
        let split = "|LAYER=TOP|NAME=S|POLYGONTYPE=Split Plane|VX0=0mil|VY0=0mil|VX1=10mil|VY1=0mil|VX2=10mil|VY2=10mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [3, 0, 0, 0])], polygons: [p, locked, split], headers: true, maskEntry: false))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        func named(_ name: String, in board: Board) -> PolygonID? { board.polygons.ids.first { board.polygons[$0]?.name == name } }
        let opened = await session.board(), source = try #require(opened.polygons[PolygonID(b.document, 0)!])
        let sourceOutline = Array(opened.shapeOutlines[source.outline])
        // The board clipboard is shared by every board window: a concurrent test's Copy landing between this Cut and its Paste
        // makes the round run again (both undone).
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(.polygon(PolygonID(b.document, 0)!))
            controls.onCut?(); await editor.clipboardApplied()
            #expect(await labels() == ["Cut"] && editor.error == nil, "\(editor.error ?? "")")
            controls.onPaste?(); await editor.clipboardApplied()
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            #expect(!controls.editOverlay.isEmpty)
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await labels() == ["Cut", "Paste"] }
            if named("P_1", in: await session.board()) != nil { break }
            await b.model.undo(); await b.model.undo()
        }
        let board = await session.board(), id = try #require(named("P_1", in: board))
        let pasted = try #require(board.polygons[id]), outline = Array(board.shapeOutlines[pasted.outline])
        let dx = outline[0].x - sourceOutline[0].x, dy = outline[0].y - sourceOutline[0].y
        #expect(outline == sourceOutline.map { v in var v = v; v.x += dx; v.y += dy; if v.isArc { v.centerX += dx; v.centerY += dy }; return v })
        #expect(dx != 0 && outline[0].isArc && pasted.pourIndex == 6 && pasted.net == source.net && BoardDelta.pieces(ofPolygon: id.slot, in: board).isEmpty)
        #expect(PcbRepour.needsRepour(board, since: opened).contains(id))
        await b.model.undo()
        #expect(await session.board().polygons[id] == nil)
        await b.model.redo()
        #expect(await session.board().polygons[id]?.name == "P_1")
        // The gate is on by default: the paste saves (no blocker).
        #expect(await session.state().document.polygonEditBlocker == nil)
        // A locked polygon's Cut refuses as Delete; the board and the clipboard stay.
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        b.viewer.select(.polygon(PolygonID(b.document, 1)!))
        controls.onCut?(); await editor.clipboardApplied()
        let afterLocked = await labels()
        #expect(editor.error?.contains("is locked") == true && afterLocked == ["Cut", "Paste"], "\(editor.error ?? "none")")
        #expect(await session.board().polygons[PolygonID(b.document, 1)!] != nil)
        // Mixed: polygon P_1 and Track(0) in one Paste.
        editor.error = nil
        let tracks = await session.board().tracks.count
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select([.polygon(id), b.ref(.tracks, 0)], extending: false)
            controls.onCopy?(); await editor.clipboardApplied()
            #expect(editor.error == nil, "\(editor.error ?? "")")
            let before = await labels().count
            controls.onPaste?(); await editor.clipboardApplied()
            controls.onHover?(point(20_000_000, 8_000_000)); await editor.previewed()
            _ = controls.onPick?(point(20_000_000, 8_000_000), 1_000, false)
            try await until { await labels().count == before + 1 }
            if named("P_2", in: await session.board()) != nil { break }
            await b.model.undo()
        }
        let mixed = await session.board()
        #expect(mixed.tracks.count == tracks + 1 && named("P_2", in: mixed) != nil)
        // A split plane refuses Copy.
        b.viewer.load(); await b.viewer.waitUntilLoaded()
        b.viewer.select(.polygon(PolygonID(b.document, 2)!))
        controls.onCopy?(); await editor.clipboardApplied()
        #expect(editor.error == "Split planes cannot be copied on the canvas yet.", "\(editor.error ?? "none")")
    }

    /// pcb-paste C2: Copy of U1 (eight owned rows and a 3D body) floats it; a click adds it once as one "Paste": U3 (U1 and U2
    /// live), its origin and rows moved by one offset, its pad on GND, its body placed with it, a new UNIQUEID, SOURCEUNIQUEID
    /// empty. Undo removes it with every row and body, redo restores it; the gate on (the default), the save has no blocker.
    @Test func copyPasteAComponent() async throws {
        let b = try await open(PcbPrimitiveFixture.board(owned: true, headers: true, u1: Self.savedU1)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        let opened = await session.board(), source = try #require(opened.components[u1])
        // The board clipboard is shared by every board window: a Paste that did not add U3 is undone and the round runs again.
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(.component(u1))
            controls.onCopy?(); await editor.clipboardApplied()
            #expect(editor.error == nil, "\(editor.error ?? "")")
            let before = await labels().count
            controls.onPaste?(); await editor.clipboardApplied()
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            #expect(!controls.editOverlay.isEmpty)
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await labels().count == before + 1 }
            if await session.board().components.count == 3 { break }
            await b.model.undo()
        }
        let board = await session.board(), id = try #require(Array(board.components.ids).last), pasted = try #require(board.components[id])
        let dx = pasted.x - source.x, dy = pasted.y - source.y, last = await labels().last
        #expect(last == "Paste" && pasted.designator == "U3" && pasted.sourceDesignator == "U3" && pasted.pattern == source.pattern && dx != 0)
        #expect(!pasted.uniqueID.isEmpty && pasted.sourceUniqueID.isEmpty && board.placedComponentRecords[id.slot] != nil)
        let rows = BoardDelta.rows(ofComponents: [id.slot], in: board)
        #expect(rows.count == 9, "\(rows.sorted())")
        let pad = try #require(rows.first { $0.kind == .pads }).slot, sourcePad = try #require(opened.pads[PadID(d, 0)!])
        #expect(board.pads[PadID(d, pad)!].map { [$0.x, $0.y] } == [sourcePad.x + dx, sourcePad.y + dy] && board.pads[PadID(d, pad)!]?.header.net == sourcePad.header.net)
        let body = try #require(rows.first { $0.kind == .bodies }).slot, sourceBody = try #require(Array(opened.bodies.ids).first)
        let outline = board.contours[board.bodies[ComponentBodyID(d, body)!]!.contours.lowerBound].map { [$0.x.whole, $0.y.whole] }
        #expect(outline == opened.contours[opened.bodies[sourceBody]!.contours.lowerBound].map { [$0.x.whole + dx, $0.y.whole + dy] } && board.placedBodies[body] != nil)
        await b.model.undo()
        let undone = await session.board()
        #expect(undone.components[id] == nil && BoardDelta.rows(ofComponents: [id.slot], in: undone).isEmpty && undone.bodies.count == opened.bodies.count)
        await b.model.redo()
        #expect(await session.board().components[id]?.designator == "U3")
        #expect(await session.state().document.ecoPlacementBlocker == nil)
    }

    /// pcb-paste C2: Cut of the locked U2 refuses with Delete's sentence and commits nothing; Cut of U1 is one "Cut". Its Paste
    /// commits as one "Paste" after it (a deletion and a placement in one save: `savesComponentRemoveAndPlace`).
    @Test func cutOfALockedComponentRefuses() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true, maskEntry: false, u1: Self.savedU1)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        b.viewer.select([.component(ComponentID(d, 1)!), b.ref(.tracks, 0)], extending: false)   // U2 owns no row: no bounds alone
        controls.onCut?(); await editor.clipboardApplied()
        let none = await labels(), kept = await session.board().components[ComponentID(d, 1)!]
        #expect(editor.error == "U2 is locked; unlock it in Properties first." && none.isEmpty && kept != nil, "\(editor.error ?? "none")")
        func pasteAt() async { controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed(); _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false) }
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(.component(ComponentID(d, 0)!))
            controls.onCut?(); await editor.clipboardApplied()
            #expect(await labels() == ["Cut"], "\(editor.error ?? "")")
            controls.onPaste?(); await editor.clipboardApplied()
            await pasteAt()
            try? await until { await labels() == ["Cut", "Paste"] }
            if await labels() == ["Cut", "Paste"] { break }
            await b.model.undo()
        }
        #expect(await labels() == ["Cut", "Paste"] && editor.error == nil, "\(editor.error ?? "none")")
        let board = await session.board()
        #expect(board.components[ComponentID(d, 0)!] == nil && board.components.count == 2)
    }

    /// save-base: a save that rebases replaces the board with its reparse (`PcbViewer.reconciled`): after a structural save
    /// (Track(0) removed: the later tracks renumbered) the selected Track(2) follows its live ordinal to Track(1), with the
    /// component and the polygon; a table whose live count differs drops its objects; another document clears. A
    /// save of a plain row edit (a width) does not rebase, so its board and selection stay.
    @Test func aRebasedBoardKeepsItsSelectionByLiveOrdinal() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil"
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], clean: true, polygons: [outline], headers: true, maskEntry: false, u1: Self.savedU1)), d = opened.board.document
        let archive = PcbConstraintArchive(document: d)
        let component = ComponentID(d, 0)!, polygon = PolygonID(d, 0)!
        let selected: Set<ObjectRef> = [.primitive(d, .init(.tracks, 2)), .component(component), .polygon(polygon)]
        let removed = try PcbEdit.delta(BoardDelta(removed: [.init(.tracks, 0)])).apply(to: opened)
        let rebased = try #require(try await archive.rebased(removed, saved: try await archive.savedData(removed), reopened: nil))
        #expect(PcbViewer.reconciled(selected, from: removed.board, to: rebased.board) == [.primitive(d, .init(.tracks, 1)), .component(component), .polygon(polygon)])
        // The saved board has one track fewer than the unedited one: that table's objects are dropped, the others kept.
        #expect(PcbViewer.reconciled(selected, from: opened.board, to: rebased.board) == [.component(component), .polygon(polygon)])
        #expect(PcbViewer.reconciled(selected, from: removed.board, to: Board()).isEmpty)
        let widened = try PcbEdit.primitive(PcbPrimitiveEdit(try #require(ObjectRef("Track(0)", document: d)), ["Width": "25"], locale: Locale(identifier: "en_US_POSIX"))).apply(to: opened)
        #expect(!widened.rebasesOnSave)
        #expect(try await archive.rebased(widened, saved: try await archive.savedData(widened), reopened: nil) == nil)
    }

    /// Undo across a rebasing save publishes another lineage of the same document: equal live counts but a different track at
    /// the selected ordinal (a remove + append) drops the selection; the same track (renumbered IDs aside) is kept.
    @Test func aRebasedSelectionIsKeptOnlyForTheSameObject() throws {
        let top = PcbLayer(0x0100_0001)
        func board(_ document: DocumentID?, _ ys: [Int64]) -> Board {
            var b = document.map { Board(document: $0) } ?? Board()
            for y in ys { b.tracks.append(Track(header: .init(layer: top), startX: 0, startY: y, endX: 100, endY: y, width: 10)) }
            return b
        }
        let old = board(nil, [0, 100]), a = board(old.document, [0, 100]), b = board(old.document, [0, 200])
        let selected: Set<ObjectRef> = [.primitive(old.document, .init(.tracks, 1))]
        #expect(PcbViewer.reconciled(selected, from: old, to: a) == selected)
        #expect(PcbViewer.reconciled(selected, from: old, to: b).isEmpty)
    }

    /// A reparse renumbers the pools a row points into (pad stacks, contours): the same pad, region and body stay selected when
    /// the stack or points are equal at other indices (and a nil layer byte equals the reopened one); other content drops them.
    @Test func aRebasedSelectionComparesPoolContentNotIndices() {
        let top = PcbLayer(0x0100_0001)
        func stack(_ x: Int64) -> PadStack { PadStack(innerSizeX: [x], innerSizeY: [10], innerShape: [1], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [0], offsetY: [0], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: []) }
        let shape = PadShape(shape: 1, sizeX: 600, sizeY: 400)
        func board(_ document: DocumentID?, lead: Bool, _ size: Int64, wide: Bool) -> Board {
            var b = document.map { Board(document: $0) } ?? Board()
            if lead { b.padStacks.append(stack(1)); _ = b.contours.append(outline: [.init(x: 5, y: 5), .init(x: 6, y: 5), .init(x: 5, y: 6)]) }
            b.padStacks.append(stack(size))
            let c = b.contours.append(outline: [.init(x: 0, y: 0), .init(x: wide ? 11 : 10, y: 0), .init(x: 0, y: 10)])
            b.pads.append(Pad(header: .init(layer: top), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 2, stack: lead ? 1 : 0))
            b.regions.append(Region(header: .init(layer: top), kind: 0, contours: c, layerByte: lead ? 1 : nil))
            b.bodies.append(ComponentBody(header: .init(layer: PcbLayer(57)), contours: c, standoffHeight: 0, overallHeight: 10, layerByte: lead ? 1 : nil))
            return b
        }
        let old = board(nil, lead: false, 7, wide: false), same = board(old.document, lead: true, 7, wide: false), other = board(old.document, lead: true, 8, wide: true)
        let selected: Set<ObjectRef> = [.primitive(old.document, .init(.pads, 0)), .primitive(old.document, .init(.regions, 0)), .primitive(old.document, .init(.bodies, 0))]
        #expect(PcbViewer.reconciled(selected, from: old, to: same) == selected)
        #expect(PcbViewer.reconciled(selected, from: old, to: other).isEmpty)
    }

    /// pcb-paste C2: U1, Polygon(0) and Track(0) copied together paste as one "Paste" (U3 with its rows, "P_1" and the track). On
    /// another board the component and the polygon refuse with the component sentence and the track still floats.
    @Test func mixedPaste() async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], clean: true, polygons: [outline], headers: true, maskEntry: false, u1: Self.savedU1)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor), d = b.document
        let selection: Set<ObjectRef> = [.component(ComponentID(d, 0)!), .polygon(PolygonID(d, 0)!), b.ref(.tracks, 0)]
        func labels() async -> [String] { await session.session.undoHistory.map(\.label) }
        let opened = await session.board()
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(selection, extending: false)
            controls.onCopy?(); await editor.clipboardApplied()
            #expect(editor.error == nil, "\(editor.error ?? "")")
            let before = await labels().count
            controls.onPaste?(); await editor.clipboardApplied()
            controls.onHover?(point(20_000_000, 8_000_000)); await editor.previewed()
            _ = controls.onPick?(point(20_000_000, 8_000_000), 1_000, false)
            try await until { await labels().count == before + 1 }
            if await session.board().components.count == 3 { break }
            await b.model.undo()
        }
        let mixed = await session.board(), last = await labels().last
        #expect(last == "Paste" && mixed.components.count == opened.components.count + 1 && mixed.polygons.count == opened.polygons.count + 1)
        #expect(mixed.tracks.count == opened.tracks.count + 2 && mixed.polygons.ids.contains { mixed.polygons[$0]?.name == "P_1" })   // Track(0) and U1's Track(2)
        let other = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await other.close() } }
        for _ in 0..<5 {
            b.viewer.select(selection, extending: false)
            controls.onCopy?(); await editor.clipboardApplied()
            other.viewer.controls.onPaste?(); await other.viewer.editor.clipboardApplied()
            if other.viewer.editor.error == PcbClipboard.componentOtherBoardRefusal { break }
        }
        other.viewer.controls.onHover?(point(8_000_000, 8_000_000)); await other.viewer.editor.previewed()
        #expect(other.viewer.editor.error == PcbClipboard.componentOtherBoardRefusal && !other.viewer.controls.editOverlay.isEmpty, "\(other.viewer.editor.error ?? "none")")
    }

    /// B1889 (Altium): Tab while Track(0)'s paste floats opens the floating track's page; Cancel keeps the copy as it was, Done
    /// floats the edited copy on and the click places it as edited; a paste of two tracks opens the shared page and floats on.
    @Test func tabEditsAFloatingPaste() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        // The board clipboard is shared by every board window: a Paste that did not add the edited track is undone and runs again.
        var landed = false
        for _ in 0..<5 where !landed {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(b.ref(.tracks, 0))
            controls.onCopy?(); await editor.clipboardApplied()
            controls.onPaste?(); await editor.clipboardApplied()
            #expect(controls.floating && editor.canToggleEditing)
            editor.toggleEditing()
            let first = try #require(editor.draft), width = first.fields["Width"]
            #expect(!first.isMultiple)
            first.edit("Width", "20 mil")
            editor.cancelEditing()
            #expect(editor.draft == nil && controls.floating)
            editor.toggleEditing()
            let draft = try #require(editor.draft)
            #expect(draft.fields["Width"] == width)
            draft.edit("Width", "20 mil")
            await editor.applyDraft()
            #expect(editor.draft == nil && controls.floating && editor.error == nil, "\(editor.error ?? "")")
            let before = await session.session.undoHistory.count
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await session.session.undoHistory.count > before }
            let board = await session.board()
            landed = board.tracks.ids.contains { board.tracks[$0].map { $0.startY == 8_000_000 && $0.startX == 7_500_000 && $0.width == 200_000 } == true }
            if !landed { await b.model.undo() }
        }
        #expect(landed, "the edited paste never landed")
        landed = false
        for _ in 0..<5 where !landed {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            let before = Set((await session.board()).tracks.ids)
            b.viewer.select([b.ref(.tracks, 0), b.ref(.tracks, 6)], extending: false)
            controls.onCopy?(); await editor.clipboardApplied()
            controls.onPaste?(); await editor.clipboardApplied()
            editor.toggleEditing()
            guard let shared = editor.draft, shared.isMultiple else { editor.cancelEditing(); controls.onDeselect?(); continue }
            shared.edit("Width", "20 mil")
            await editor.applyDraft()
            #expect(editor.draft == nil && controls.floating && editor.error == nil, "\(editor.error ?? "")")
            let count = await session.session.undoHistory.count
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await session.session.undoHistory.count > count }
            let board = await session.board(), added = board.tracks.ids.filter { !before.contains($0) }
            landed = added.count == 2 && added.allSatisfy { board.tracks[$0]?.width == 200_000 }
            if !landed { await b.model.undo() }
        }
        #expect(landed, "the shared page's Width never landed on both tracks")
    }

    /// B1889 (M1): Tab on HELLO's (Text(2)) paste turned (Space, 90) or mirrored (X) shows it as it floats (Rotation 90, Mirrored
    /// Yes); typing Rotation 0 (Mirrored No) places it so (the edit goes back through the floating transform).
    @Test(arguments: [false, true]) func tabEditsATurnedFloatingPaste(mirror: Bool) async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        editor.rotationStep = { 90 }
        let key = mirror ? "Mirrored" : "Rotation", shown = mirror ? "Yes" : PropertyFormat.angle(90), typed = mirror ? "No" : PropertyFormat.angle(0)
        var landed = false
        for _ in 0..<5 where !landed {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            let before = Set((await session.board()).texts.ids)
            b.viewer.select(b.ref(.texts, 2))
            controls.onCopy?(); await editor.clipboardApplied()
            controls.onPaste?(); await editor.clipboardApplied()
            editor.turnPlacement(quarterTurns: mirror ? 0 : 1, flip: mirror)
            editor.toggleEditing()
            let draft = try #require(editor.draft)
            #expect(draft.fields[key] == shown && draft.error == nil, "\(draft.fields[key] ?? "none") \(draft.error ?? "")")
            draft.edit(key, typed)
            await editor.applyDraft()
            #expect(editor.draft == nil && controls.floating && editor.error == nil, "\(editor.error ?? "")")
            let count = await session.session.undoHistory.count
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await session.session.undoHistory.count > count }
            let board = await session.board()
            landed = board.texts.ids.contains { !before.contains($0) && board.texts[$0].map { $0.text == "HELLO" && $0.rotation == 0 && !$0.mirrored } == true }
            if !landed { await b.model.undo() }
        }
        #expect(landed, "the edited turned paste never landed")
    }

    /// DF-1500: Space while Track(0)'s paste floats turns it one step (90, 45) about its anchor (500, 0) mil; the hover previews it
    /// turned at the pointer and the click commits what the preview showed.
    @Test(arguments: [90.0, 45]) func spaceTurnsAFloatingPaste(degrees: Double) async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        editor.rotationStep = { degrees }
        let anchor = SchematicPoint(x: 500_000, y: 0)
        func at(_ x: Int64, _ y: Int64) -> [Int64] { let (tx, ty) = BoardDelta.turned(x, y, degrees: degrees, about: anchor); return [tx + 7_500_000, ty + 8_000_000] }
        let expected = at(0, 0) + at(1_000_000, 0)
        // The board clipboard is shared by every board window: a Paste that did not add the turned track is undone and runs again.
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(b.ref(.tracks, 0))
            controls.onCopy?(); await editor.clipboardApplied()
            controls.onPaste?(); await editor.clipboardApplied()
            #expect(editor.canTurnPlacement && editor.canFlipPlacement)
            editor.turnPlacement(quarterTurns: 1, flip: false)
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            let preview = segments(controls.editOverlay)
            #expect(preview.contains(expected.map(Double.init)) && editor.error == nil, "\(preview) \(editor.error ?? "")")
            let before = await session.session.undoHistory.count
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await session.session.undoHistory.count > before }
            let board = await session.board()
            if board.tracks.ids.contains(where: { board.tracks[$0].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == expected }) { return }
            await b.model.undo()
        }
        Issue.record("the turned paste never landed")
    }

    /// DF-1500: X while Track(8)'s paste floats (a diagonal, its centre the anchor) mirrors it left-right about the pointer, Y then
    /// top-bottom (the two make a half turn): the preview shows each and the click commits both.
    @Test func xAndYMirrorAFloatingPaste() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[0, 2_000_000, 1_000_000, 3_000_000]], headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        let (px, py, half): (Int64, Int64, Int64) = (8_000_000, 8_000_000, 500_000)
        let mirrored = [px + half, py - half, px - half, py + half], turned = [px + half, py + half, px - half, py - half]
        for _ in 0..<5 {
            b.viewer.load(); await b.viewer.waitUntilLoaded()
            b.viewer.select(b.ref(.tracks, 8))
            controls.onCopy?(); await editor.clipboardApplied()
            controls.onPaste?(); await editor.clipboardApplied()
            controls.onHover?(point(8_000_000, 8_000_000)); await editor.previewed()
            editor.turnPlacement(quarterTurns: 0, flip: true); await editor.previewed()
            let x = segments(controls.editOverlay)
            editor.turnPlacement(quarterTurns: 2, flip: true); await editor.previewed()
            let y = segments(controls.editOverlay)
            #expect(x.contains(mirrored.map(Double.init)) && y.contains(turned.map(Double.init)) && editor.error == nil, "\(x) \(y) \(editor.error ?? "")")
            let before = await session.session.undoHistory.count
            _ = controls.onPick?(point(8_000_000, 8_000_000), 1_000, false)
            try await until { await session.session.undoHistory.count > before }
            let board = await session.board()
            if board.tracks.ids.contains(where: { board.tracks[$0].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == turned }) { return }
            await b.model.undo()
        }
        Issue.record("the mirrored paste never landed")
    }

    /// DF-1500: `BoardDelta.mirrored` reflects Arc(0)'s centre and sweep ((180 - end, 180 - start)); twice it is the row again.
    @Test func mirroringAnArcReflectsItsSweep() async throws {
        let board = try await PcbDocument(data: PcbPrimitiveFixture.board(headers: true)).board, pivot = SchematicPoint(x: 1_000, y: 0)
        let arc = try #require(BoardDelta.row(PrimitiveRef(.arcs, 0), in: board))
        guard case let .arc(a) = arc, case let .arc(m) = BoardDelta.mirrored(arc, about: pivot) else { Issue.record("no arc"); return }
        #expect(m.centerX == 2_000 - a.centerX && m.centerY == a.centerY && m.startAngle == BoardDelta.normalised(degrees: 180 - a.endAngle), "\(a) \(m)")
        #expect(BoardDelta.mirrored(.arc(m), about: pivot) == arc)
    }

    /// DF-1500: a floating paste of U1 and Polygon(0) turned one step (90, 45) about its anchor: the hover's delta (`naming` off) places
    /// them as the commit's (the outline turned then moved; U1's origin turned, its rotation plus the step, its rows turned by
    /// `ComponentPlacement`), and that "Paste" lands. Mirrored, the component refuses with its reason.
    @Test(arguments: [90.0, 45]) func aFloatingPasteTurnsAComponentAndAPolygon(degrees: Double) async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=200mil|VY1=0mil|VX2=200mil|VY2=100mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], clean: true, polygons: [outline], headers: true, maskEntry: false, u1: Self.savedU1))
        defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let session = try #require(b.model.editor), d = b.document, u1 = ComponentID(d, 0)!, p0 = PolygonID(d, 0)!
        let state = await session.state(), board = state.board, anchor = SchematicPoint(x: 1_000_000, y: 500_000), at = SchematicPoint(x: 8_000_000, y: 8_000_000)
        var copied = try BoardEditController.copied([.component(u1), .polygon(p0)], in: state, anchor: anchor)
        copied.degrees = degrees
        let preview = try BoardEditController.pasting(copied, at: at, on: board, naming: false), commit = try BoardEditController.pasting(copied, at: at, on: board)
        let (dx, dy) = (at.x - anchor.x, at.y - anchor.y), source = try #require(board.components[u1])
        let (x, y) = BoardDelta.turned(source.x, source.y, degrees: degrees, about: anchor)
        let sourceOutline = Array(board.shapeOutlines[try #require(board.polygons[p0]).outline])
        for delta in [preview, commit] {
            let c = try #require(delta.addedComponents.first)
            #expect(c.component.x == x + dx && c.component.y == y + dy && c.component.rotation == BoardDelta.normalised(degrees: source.rotation + degrees))
            #expect(delta.addedPolygons.first?.outline == BoardDelta.translated(BoardDelta.turned(sourceOutline, degrees: degrees, about: anchor), by: dx, dy))
        }
        // The hover is the commit: the same rows, the designator text (named at the commit) aside.
        func geometry(_ rows: [BoardDelta.Added]) -> [LibraryPrimitive] { rows.compactMap { if case .text = $0.row { nil } else { $0.row } } }
        #expect(geometry(preview.addedComponents[0].rows) == geometry(commit.addedComponents[0].rows) && !geometry(commit.addedComponents[0].rows).isEmpty)
        let turned = copied
        let made = await b.model.commit(label: "Paste") { try BoardEditController.pasting(turned, at: at, on: $0) }
        let pasted = await session.board()
        #expect(made != nil && pasted.components.ids.contains { pasted.components[$0].map { $0.x == x + dx && $0.y == y + dy } == true }, "\(b.model.error ?? "")")
        copied.mirrored = true
        do { _ = try BoardEditController.pasting(copied, at: at, on: board, naming: false); Issue.record("a mirrored component pasted") }
        catch { #expect("\(error)".contains(PcbClipboard.componentMirrorRefusal), "\(error)") }
    }

    /// DF-1500: a floating paste of a polygon with arc edges mirrored, X (0) and Y (X then a half turn, 180): the hover's delta
    /// (`naming` off) places its outline as the commit's (`BoardDelta.mirrored`, turned, moved), and that "Paste" lands.
    @Test(arguments: [0.0, 180]) func aFloatingPasteMirrorsAnArcPolygon(degrees: Double) async throws {
        let outline = "|LAYER=TOP|NAME=P|NET=0|VX0=0mil|VY0=0mil|VX1=80mil|VY1=0mil|KIND1=1|CX1=80mil|CY1=20mil|R1=20mil|SA1=270|EA1=360"
            + "|VX2=100mil|VY2=20mil|VX3=100mil|VY3=100mil|KIND3=1|CX3=50mil|CY3=100mil|R3=50mil|SA3=180|EA3=360|VX4=0mil|VY4=100mil"
        let b = try await open(PcbPrimitiveFixture.board(streams: [("Polygons6/Header", [1, 0, 0, 0])], clean: true, polygons: [outline], headers: true, maskEntry: false))
        defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let session = try #require(b.model.editor), p0 = PolygonID(b.document, 0)!
        let state = await session.state(), board = state.board, anchor = SchematicPoint(x: 500_000, y: 500_000), at = SchematicPoint(x: 8_000_000, y: 8_000_000)
        var copied = try BoardEditController.copied([.polygon(p0)], in: state, anchor: anchor)
        copied.mirrored = true; copied.degrees = degrees
        let preview = try BoardEditController.pasting(copied, at: at, on: board, naming: false), commit = try BoardEditController.pasting(copied, at: at, on: board)
        let source = Array(board.shapeOutlines[try #require(board.polygons[p0]).outline])
        let want = BoardDelta.translated(BoardDelta.turned(BoardDelta.mirrored(source, about: anchor), degrees: degrees, about: anchor), by: at.x - anchor.x, at.y - anchor.y)
        #expect(want.contains(where: \.isArc) && preview.addedPolygons.map(\.outline) == [want] && commit.addedPolygons.map(\.outline) == [want])
        let pasting = copied
        let made = await b.model.commit(label: "Paste") { try BoardEditController.pasting(pasting, at: at, on: $0) }
        let pasted = await session.board()
        #expect(made != nil && pasted.polygons.ids.contains { pasted.polygons[$0].map { Array(pasted.shapeOutlines[$0.outline]) == want } == true }, "\(b.model.error ?? "")")
    }

    /// DF-1500 Paste Special: Keep net names off pastes Track(0) and U1's rows on no net; Duplicate designators keeps "U1" (its
    /// designator text too); the pasted component joins its source's user classes at the commit only (no refusal). The hover's
    /// free rows are the commit's.
    @Test func pasteSpecialOptions() async throws {
        let b = try await open(PcbPrimitiveFixture.board(owned: true, headers: true, u1: Self.savedU1)); defer { Task { await b.close() } }
        let session = try #require(b.model.editor), d = b.document, state = await session.state(), board = state.board, at = SchematicPoint(x: 8_000_000, y: 8_000_000)
        var copied = try BoardEditController.copied([b.ref(.tracks, 0), .component(ComponentID(d, 0)!)], in: state, anchor: .init(x: 0, y: 0))
        func nets(_ delta: BoardDelta) -> [NetID?] { (delta.added.map(\.row) + delta.addedComponents.flatMap { $0.rows.map(\.row) }).map { $0.boardHeader?.net } }
        let plain = try BoardEditController.pasting(copied, at: at, on: board)
        #expect(nets(plain).contains { $0 != nil } && plain.addedComponents.first?.component.designator != "U1")
        copied.options = .init(keepNets: false, duplicateDesignators: true)
        let hover = try BoardEditController.pasting(copied, at: at, on: board, naming: false), commit = try BoardEditController.pasting(copied, at: at, on: board)
        #expect(nets(hover).allSatisfy { $0 == nil } && nets(commit).allSatisfy { $0 == nil } && hover.added == commit.added)
        let named = commit.addedComponents.first
        #expect(named?.component.designator == "U1" && named?.rows.contains { if case let .text(t) = $0.row { t.isDesignator && t.text == "U1" } else { false } } == true)
        // The pasted component joins the user classes its source (U1) is in, at the commit only; a source in none: no change.
        var classed = board
        classed.classes.componentClasses.append(.init(name: "C", members: ["R9", "U1"]))
        classed.classes.componentClasses.append(.init(name: "Other", members: ["R9"]))
        copied.options = .init(joinsSourceClasses: true)
        let joined = try #require(try BoardEditController.pasting(copied, at: at, on: classed).classes?.componentClasses)
        let pastedName = try #require(plain.addedComponents.first?.component.designator)
        #expect(joined.first { $0.name == "C" }?.members == ["R9", "U1", pastedName] && joined.first { $0.name == "Other" }?.members == ["R9"])
        #expect(try BoardEditController.pasting(copied, at: at, on: classed, naming: false).classes == nil)
        copied.options = .init()
        #expect(try BoardEditController.pasting(copied, at: at, on: classed).classes == nil)
        copied.options = .init(joinsSourceClasses: true)
        #expect(try BoardEditController.pasting(copied, at: at, on: board).classes == nil)
    }

    /// Paste on current layer: off, a copied track and polygon keep their layers; on, they take the layer (a pad keeps its own).
    @Test func pasteOnCurrentLayer() async throws {
        let b = try await open(PcbPrimitiveFixture.board(owned: true, headers: true, u1: Self.savedU1)); defer { Task { await b.close() } }
        let session = try #require(b.model.editor), d = b.document, state = await session.state(), board = state.board, at = SchematicPoint(x: 8_000_000, y: 8_000_000)
        var copied = try BoardEditController.copied([b.ref(.tracks, 0), .polygon(PolygonID(d, 0)!)], in: state, anchor: .init(x: 0, y: 0))
        let target = PcbLayer(0x0100_0063)
        let kept = try BoardEditController.pasting(copied, at: at, on: board)
        #expect(kept.added.first?.row.boardHeader?.layer != target && kept.addedPolygons.first?.row.layer != target)
        copied.layer = target
        let moved = try BoardEditController.pasting(copied, at: at, on: board)
        #expect(moved.added.first?.row.boardHeader?.layer == target && moved.addedPolygons.first?.row.layer == target)
    }

    /// pcb-paste C2 (`pcb-paste-component`, tools/perf-baseline.json): the work of a component Paste (U1 with its rows and body) on
    /// the fixture board, phases `paste` (the click to the version shown) and `reload`. Hovering builds the net table once and no
    /// designator, UNIQUEID or body work (`PcbClipboard.added`'s `naming`). The repour is the scheduler's (off here, as
    /// `pastePolygonWork`). B1445: the reload's publish starts the live check and the repour badges' query (`needsRepour`), which by
    /// timing ended in `paste`, in `reload` or after it: the reload runs with the live check off, the query derived before it.
    @Test func pasteComponentWork() async throws {
        let b = try await open(PcbPrimitiveFixture.board(owned: true, headers: true, u1: Self.savedU1)); defer { Task { await b.close() } }
        b.model.repoursAfterEdits = { false }
        let controls = b.viewer.controls, editor = b.viewer.editor, session = try #require(b.model.editor)
        #if DEBUG
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        #endif
        var counts: [String: Int] = [:], total = Duration.zero
        func phase(_ name: String, _ body: () async throws -> Void) async rethrows {
            #if DEBUG
            WorkCount.reset(b.document)
            #endif
            let start = ContinuousClock.now
            try await body()
            total += ContinuousClock.now - start
            #if DEBUG
            counts.merge(PerfBaseline.work(b.document, prefix: name + "."), uniquingKeysWith: +)
            #endif
        }
        for _ in 0..<5 {
            b.viewer.select(.component(ComponentID(b.document, 0)!))
            controls.onCopy?(); await editor.clipboardApplied()
            let builds = editor.pasteNetBuilds
            controls.onPaste?(); await editor.clipboardApplied()
            for i in 1...4 { controls.onHover?(point(Double(i) * 1_000_000, 8_000_000)); await editor.previewed() }
            #expect(editor.pasteNetBuilds - builds <= 1 && !controls.editOverlay.isEmpty, "\(editor.pasteNetBuilds - builds)")
            counts = [:]; total = .zero
            let before = await session.session.undoHistory.count
            try await phase("paste") {
                _ = controls.onPick?(point(4_000_000, 8_000_000), 1_000, false)
                try await until { await session.session.undoHistory.count > before }
            }
            _ = await session.needsRepour(); b.viewer.liveCheckEnabled = false
            await phase("reload") { b.viewer.load(); await b.viewer.waitUntilLoaded() }
            b.viewer.liveCheckEnabled = true; await b.viewer.liveChecked()
            if await session.board().components.count == 3 { break }
            await b.model.undo(); b.viewer.load(); await b.viewer.waitUntilLoaded()
        }
        #expect(await session.board().components.count == 3)
        #if DEBUG
        PerfBaseline.check("pcb-paste-component", .interactive, total, counts)
        #endif
    }
}

/// B1891: a system pasteboard that keeps, per picture board Copy writes for `document`, the identities drawn (another suite's
/// board copies render nothing, so they write nothing).
@MainActor private final class PcbFakePasteboard {
    let document: DocumentID
    var written: [String] = []
    init(document: DocumentID) { self.document = document }
    nonisolated static func ids(_ identities: [SceneIdentity]) -> String { Set(identities.map { "\($0)" }).sorted().joined(separator: ",") }
    var hook: BoardEditController.Pasteboard {
        .init(write: { [self] in written.append(String(decoding: $0["ids"] ?? Data(), as: UTF8.self)) }, render: { [document] scene, _, _, _ in
            scene.document == document ? ["ids": Data(Self.ids(scene.objects.map(\.identity)).utf8)] : [:]
        })
    }
}
