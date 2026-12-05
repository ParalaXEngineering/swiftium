import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB

/// pcb-snap N1 (DF-850): object snap on a board tab, on the generated board (`PcbPrimitiveFixture`): Pad(1) a free Top pad at
/// (2000000, 4000000), Via(0) at (3000000, 0), Via(1) at (3000000, 1000000) ticks. One view point is 1000 ticks
/// (`ticksPerPoint`), so the reach (`snapReach`, 8 points) is 8000 ticks; the grid is 30 mil (300000) so no target is on it.
@MainActor @Suite struct BoardSnapTests {
    @MainActor struct Fixture {
        let folder: URL, project: ProjectSession, viewer: PcbViewer, model: PcbConstraintsModel
        var document: DocumentID { viewer.model!.document }
        func close() async { model.cancel(); viewer.cancel(); await project.close(); try? FileManager.default.removeItem(at: folder) }
    }

    // ponytail: a copy of BoardEditControllerTests' open (private there), without the read-only case.
    private func open(_ data: Data, keepGrid: Bool = false) async throws -> Fixture {
        let (folder, _) = try pcbProject(Array(data))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        model.start(project); viewer.editor.constraints = model
        for _ in 0..<800 where viewer.board == nil || model.editor == nil { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.board != nil && model.editor != nil)
        await viewer.liveChecked()
        viewer.controls.ticksPerPoint = 1_000; if !keepGrid { viewer.editor.grid = 300_000 }
        return Fixture(folder: folder, project: project, viewer: viewer, model: model)
    }

    private func point(_ x: Double, _ y: Double) -> ScenePoint { ScenePoint(x: x, y: y) }
    private func segments(_ objects: [PCBSceneObject]) -> [[Double]] {
        objects.compactMap { if case let .track(start, end, _) = $0.geometry { [start.x, start.y, end.x, end.y] } else { nil } }
    }
    private let pad = ScenePoint(x: 2_000_000, y: 4_000_000)

    /// The Via tool's hover and click land on Pad(1)'s centre within reach (the marker on it), on the grid beyond (no marker);
    /// the placed via sits on the pad centre; Escape clears the marker.
    @Test func placementHoverAndClickSnapToAPadCentre() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, vias = try #require(b.viewer.model).vias.count
        editor.tool = .via
        controls.onHover?(point(2_003_000, 3_998_000))
        #expect(controls.snapMarker == pad)
        controls.onHover?(point(2_100_000, 4_000_000))
        #expect(controls.snapMarker == nil)
        controls.onHover?(point(2_003_000, 3_998_000))
        _ = controls.onPick?(point(2_003_000, 3_998_000), 1_000, false)
        for _ in 0..<3 { b.viewer.load(); await b.viewer.waitUntilLoaded(); try await Task.sleep(for: .milliseconds(100)) }
        let model = try #require(b.viewer.model)
        #expect(model.vias.count == vias + 1 && editor.error == nil, "\(editor.error ?? "")")
        #expect(model.vias.ids.contains { model.vias[$0].map { $0.x == 2_000_000 && $0.y == 4_000_000 } == true })
        controls.onHover?(point(2_003_000, 3_998_000))
        #expect(controls.snapMarker == pad)
        controls.onDeselect?()
        #expect(editor.tool == .select && controls.snapMarker == nil)
    }

    /// DF-1330: Shift+E (`cycleSnapScope`) cycles All Layers, Current Layer, Off. Current Layer ignores Pad(1) (Top) with Bottom
    /// current but keeps the Multi-Layer Pad(0) (1000000, 4000000); Off leaves the grid only.
    @Test func theSnapScopeCyclesAndCurrentLayerIgnoresOtherLayers() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        defer { EditorSettings.setSnapScope(.allLayers, store: editor.snapStore) }
        editor.tool = .via
        let thruPad = point(1_000_000, 4_000_000), nearTop = point(2_003_000, 3_998_000), nearThru = point(1_003_000, 3_998_000)
        #expect(editor.snapScope == .allLayers && editor.routeStatus == nil)
        controls.currentLayer = PcbLayer(0x0100_FFFF)
        controls.onHover?(nearTop)
        #expect(controls.snapMarker == pad)
        editor.cycleSnapScope()
        #expect(editor.snapScope == .currentLayer && EditorSettings.snapScope(editor.snapStore) == .currentLayer)
        controls.onHover?(nearTop)
        #expect(controls.snapMarker == nil)
        controls.onHover?(nearThru)
        #expect(controls.snapMarker == thruPad)
        controls.currentLayer = PcbViewer.topLayer
        controls.onHover?(nearTop)
        #expect(controls.snapMarker == pad)
        editor.cycleSnapScope()
        #expect(editor.snapScope == .off && editor.routeStatus?.hasSuffix("Snap objects: Off") == true)
        controls.onHover?(nearTop)
        #expect(controls.snapMarker == nil)
        editor.cycleSnapScope()
        #expect(editor.snapScope == .allLayers)
    }

    /// DF-1330's board: U1 owns a body (11000000..12000000, 19000000..21000000) and its origin is (10000000, 20000000); the
    /// Board6 outline has P (5000000, 6000000), Q (5100000, 6100000), an arc vertex (9000000, 6000000) centred (9000000, 6500000)
    /// from 270 to 90 degrees (its end (9000000, 7000000) is no stored vertex) and (5000000, 7000000).
    private func openDF1330() async throws -> Fixture {
        let outline = "|VX0=500mil|VY0=600mil|VX1=510mil|VY1=610mil|VX2=900mil|VY2=600mil|KIND2=1|CX2=900mil|CY2=650mil|R2=50mil|SA2=270|EA2=90|VX3=500mil|VY3=700mil"
        let b = try await open(PcbPrimitiveFixture.board(owned: true, headers: true, boardProps: outline))
        await b.viewer.loadBoardRings()
        try #require(b.viewer.boardOutline.count == 4)
        b.viewer.editor.tool = .via
        return b
    }
    private let midpoint = ScenePoint(x: 500_000, y: 2_000_000), nearMidpoint = ScenePoint(x: 503_000, y: 2_002_000)
    private let vertexP = ScenePoint(x: 5_000_000, y: 6_000_000), nearP = ScenePoint(x: 5_003_000, y: 6_002_000)
    private let arcEnd = ScenePoint(x: 9_000_000, y: 7_000_000), nearArcEnd = ScenePoint(x: 9_003_000, y: 7_002_000)
    private let origin = ScenePoint(x: 10_000_000, y: 20_000_000), nearOrigin = ScenePoint(x: 10_050_000, y: 20_050_000)

    /// DF-1330: a hover snaps to Track(4)'s middle, an outline vertex, an outline arc's end and (zoomed out so U1's body meets the
    /// guide window: 20000 ticks a point) U1's origin; each toggle off gives none. One index query per hover.
    @Test func theNewTargetsSnapAndTheirTogglesRemoveThem() async throws {
        let b = try await openDF1330(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        func hover(_ p: ScenePoint, zoomedOut: Bool = false) -> ScenePoint? {
            controls.ticksPerPoint = zoomedOut ? 20_000 : 1_000; controls.onHover?(p); return controls.snapMarker
        }
        EditorSettings.$testStore.withValue(TestSettings()) {
            #if DEBUG
            let queries = editor.snapQueries
            #endif
            #expect(hover(nearMidpoint) == midpoint)
            #expect(hover(nearP) == vertexP)
            #expect(hover(nearArcEnd) == arcEnd)
            #expect(hover(nearOrigin, zoomedOut: true) == origin)
            #if DEBUG
            #expect(editor.snapQueries - queries == 4)
            #endif
            for target in [EditorSettings.SnapTarget.midpoints, .outline, .origins] { EditorSettings.setSnap(target, enabled: false, schematic: false) }
            #expect(hover(nearMidpoint) == nil)
            #expect(hover(nearP) == nil)
            #expect(hover(nearArcEnd) == nil)
            #expect(hover(nearOrigin, zoomedOut: true) == nil)
        }
    }

    /// DF-1330: with no object point within reach, Pad(1)'s x (then y) within reach of the hover's locks it, the other coordinate
    /// on the grid, a guide from the pad to the result and no marker; P's x and Q's y lock both. A point within reach wins; the
    /// toggle off or Escape leaves no guide.
    @Test func theAxisGuidesLockXYAndBoth() async throws {
        let b = try await openDF1330(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        EditorSettings.$testStore.withValue(TestSettings()) {
            #if DEBUG
            let queries = editor.snapQueries
            #endif
            controls.onHover?(point(2_003_000, 3_950_000))
            #expect(controls.snapMarker == nil && controls.snapGuides == [pad, point(2_000_000, 3_900_000)], "\(controls.snapGuides)")
            controls.onHover?(point(2_060_000, 4_003_000))
            #expect(controls.snapMarker == nil && controls.snapGuides == [pad, point(2_100_000, 4_000_000)], "\(controls.snapGuides)")
            controls.onHover?(point(5_003_000, 6_103_000))
            let both = point(5_000_000, 6_100_000)
            #expect(controls.snapMarker == nil && controls.snapGuides == [vertexP, both, point(5_100_000, 6_100_000), both], "\(controls.snapGuides)")
            controls.onHover?(point(2_003_000, 3_998_000))
            #expect(controls.snapMarker == pad && controls.snapGuides.isEmpty)
            #if DEBUG
            #expect(editor.snapQueries - queries == 4)
            #endif
            controls.onHover?(point(2_003_000, 3_950_000))
            controls.onDeselect?()
            #expect(controls.snapGuides.isEmpty)
            editor.tool = .via
            EditorSettings.setSnap(.axis, enabled: false, schematic: false)
            controls.onHover?(point(2_003_000, 3_950_000))
            #expect(controls.snapMarker == nil && controls.snapGuides.isEmpty)
        }
    }

    /// DF-1330: Current Layer with Bottom current drops Track(4)'s middle (Top) and U1's origin (its body and Top rows are on
    /// other layers; Pad(0) is outside the window) but keeps the outline (on every layer); Off drops all.
    @Test func theSnapScopeFiltersTheNewTargets() async throws {
        let b = try await openDF1330(); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        EditorSettings.$testStore.withValue(TestSettings()) {
            controls.currentLayer = PcbLayer(0x0100_FFFF)
            editor.snapScope = .currentLayer
            controls.onHover?(nearMidpoint)
            #expect(controls.snapMarker == nil)
            controls.onHover?(nearP)
            #expect(controls.snapMarker == vertexP)
            controls.ticksPerPoint = 20_000; controls.onHover?(nearOrigin)
            #expect(controls.snapMarker == nil)
            controls.ticksPerPoint = 1_000
            editor.snapScope = .off
            controls.onHover?(nearP)
            #expect(controls.snapMarker == nil)
            #expect(EditorSettings.snapScope() == .off)
        }
    }

    /// A board tab opens with Board6 SNAPGRIDSIZE (1/10000 mil) when it is usable, else 5 mil.
    @Test func theTabOpensAtTheFilesSnapGrid() async throws {
        let stored = try await open(PcbPrimitiveFixture.board(headers: true, boardProps: "|SNAPGRIDSIZE=100000.000000"), keepGrid: true)
        #expect(stored.viewer.editor.grid == 100_000)
        await stored.close()
        let absent = try await open(PcbPrimitiveFixture.board(headers: true), keepGrid: true)
        #expect(absent.viewer.editor.grid == 50_000)
        await absent.close()
        let invalid = try await open(PcbPrimitiveFixture.board(headers: true, boardProps: "|SNAPGRIDSIZE=0"), keepGrid: true)
        #expect(invalid.viewer.editor.grid == 50_000)
        await invalid.close()
    }

    /// The route head's click and its rubber band end snap to via centres (Via(0), then Via(1)).
    @Test func theRouteHeadSnapsToViaCentres() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor
        editor.tool = .track
        _ = controls.onPick?(point(3_002_000, 2_000), 1_000, false)
        #expect(editor.placing.points == [.init(x: 3_000_000, y: 0)])
        controls.onHover?(point(3_001_000, 1_002_500))
        await editor.previewed()
        #expect(controls.snapMarker == point(3_000_000, 1_000_000))
        #expect(segments(controls.editOverlay) == [[3_000_000, 0, 3_000_000, 1_000_000]], "\(segments(controls.editOverlay))")
        controls.onDeselect?()
        #expect(!editor.placing.inProgress && controls.snapMarker == nil)
    }

    /// A connected drag of a segment whose both ends join other tracks goes through Via(1)'s centre within reach (from the
    /// press's foot on its line: the press is 2000 ticks off it), and its move across itself snaps to the grid beyond.
    @Test func aSegmentDragGoesThroughAViaCentre() async throws {
        let b = try await open(PcbPrimitiveFixture.board(runs: [[2_000_000, 1_500_000, 4_000_000, 1_500_000], [2_000_000, 1_500_000, 2_000_000, 2_500_000],
                                                               [4_000_000, 1_500_000, 4_000_000, 2_500_000]]))
        defer { Task { await b.close() } }
        let controls = b.viewer.controls
        func drag(to p: ScenePoint) async -> [[Double]] {
            #expect(controls.onEditBegin?(point(3_000_000, 1_502_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
            controls.onEditChange?(p)
            await b.viewer.editor.previewed()
            return segments(controls.editOverlay)
        }
        let near = await drag(to: point(3_002_000, 1_003_000))
        #expect(near.contains([2_000_000, 1_000_000, 4_000_000, 1_000_000]) && controls.snapMarker == point(3_000_000, 1_000_000), "\(near)")
        controls.onEditCancel?()
        #expect(controls.snapMarker == nil)
        let far = await drag(to: point(3_002_000, 1_100_000))
        #expect(far.contains([2_000_000, 1_200_000, 4_000_000, 1_200_000]) && controls.snapMarker == nil, "\(far)")
        controls.onEditCancel?()
    }

    /// A component drag snaps its origin (U1 at (10000000, 20000000), pressed on its Pad(0)) to Pad(1)'s centre: its Track(2)
    /// previews moved by (-8000000, -16000000).
    @Test func aComponentDragSnapsItsOrigin() async throws {
        let b = try await open(PcbPrimitiveFixture.board(clean: true, headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls
        #expect(controls.onEditBegin?(point(1_000_000, 4_000_000), 1_000, false) == true, "\(b.viewer.editor.error ?? "")")
        controls.onEditChange?(point(-6_998_000, -12_003_000))
        await b.viewer.editor.previewed()
        #expect(segments(controls.editOverlay).contains([-8_000_000, -15_000_000, -7_000_000, -15_000_000]) && controls.snapMarker == pad, "\(segments(controls.editOverlay))")
        controls.onEditCancel?()
        #expect(controls.snapMarker == nil)
    }

    /// No snap to an object on no drawn layer, nor with its toggle off (Grid and Snap dialog): the hover stays on the grid.
    @Test func aHiddenLayerOrAToggleOffGivesTheGrid() async throws {
        let b = try await open(PcbPrimitiveFixture.board(headers: true)); defer { Task { await b.close() } }
        let controls = b.viewer.controls, editor = b.viewer.editor, near = point(2_003_000, 3_998_000)
        editor.tool = .via
        EditorSettings.$testStore.withValue(TestSettings()) {
            EditorSettings.setSnap(.pads, enabled: false, schematic: false)
            controls.onHover?(near)
            #expect(controls.snapMarker == nil)
            EditorSettings.setSnap(.pads, enabled: true, schematic: false)
            controls.onHover?(point(2_100_000, 4_000_000)); controls.onHover?(near)
            #expect(controls.snapMarker == pad)
        }
        let picker = try #require(b.viewer.board?.picker)
        controls.hiddenLayers = Set(picker.scene.objects.compactMap { $0.layer.pcb })
        controls.onHover?(point(2_100_000, 4_000_000)); controls.onHover?(near)
        #expect(controls.snapMarker == nil)
    }
}
