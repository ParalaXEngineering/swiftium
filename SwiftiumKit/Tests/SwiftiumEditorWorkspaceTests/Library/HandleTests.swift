import Foundation
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace

private extension LibraryViewer {
    /// Clicks each point (ticks) with the current tool, ends a path still in progress, then waits until it is added.
    func placeByClicks(_ points: [ScenePoint]) async {
        for p in points { click(p) }
        if placing.inProgress { finishObject() }
        await editsApplied()
    }
}

private func s(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x, y: y) }

@Test func handlesSitOnTheirGeometryAndMoveIt() throws {
    let h = PrimitiveHeader(layer: .init(0x0100_0001))
    let track = LibraryPrimitive.track(.init(header: h, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
    #expect(LibraryHandles.points(track) == [.init(x: 0, y: 0), .init(x: 1_000_000, y: 0)])
    guard case let .track(t)? = LibraryHandles.moved(track, handle: 1, to: s(1_000_000, 500_000)) else { Issue.record("track"); return }
    #expect([t.startX, t.startY, t.endX, t.endY] == [0, 0, 1_000_000, 500_000])
    // An arc: start, end, then the radius halfway along.
    let arc = LibraryPrimitive.arc(.init(header: h, centerX: 0, centerY: 0, radius: 1_000_000, startAngle: 0, endAngle: 90, width: 10_000))
    let points = LibraryHandles.points(arc)
    #expect(points.count == 3 && abs(points[2].x - points[2].y) < 1e-6 && abs(hypot(points[2].x, points[2].y) - 1_000_000) < 1e-6)
    guard case let .arc(a)? = LibraryHandles.moved(arc, handle: 2, to: s(0, 2_000_000)), case let .arc(b)? = LibraryHandles.moved(arc, handle: 1, to: s(-1, 0)) else { Issue.record("arc"); return }
    #expect(a.radius == 2_000_000 && a.startAngle == 0 && a.endAngle == 90 && b.endAngle == 180 && b.radius == 1_000_000)
    #expect(LibraryHandles.moved(arc, handle: 2, to: s(0, 0)) == nil) // no radius
    // A round rectangle's corners, then its X and Y corner radii; a corner dragged past the other side flips the box.
    var round = SchematicNode(recordKind: SchematicRecord.roundRectangle.rawValue, content: .rectangle(s(1_000_000, 600_000)))
    round[coordinate: "CORNERXRADIUS"] = 200_000; round[coordinate: "CORNERYRADIUS"] = 100_000
    #expect(LibraryHandles.points(.node(round)).count == 6 && LibraryHandles.points(.node(round))[4] == .init(x: 200_000, y: 600_000))
    guard case let .node(r)? = LibraryHandles.moved(.node(round), handle: 2, to: s(-500_000, 900_000)),
          case let .node(x)? = LibraryHandles.moved(.node(round), handle: 4, to: s(300_000, 600_000)) else { Issue.record("round"); return }
    #expect(r.location == s(-500_000, 0) && r.content == .rectangle(s(0, 900_000)))
    #expect(x[coordinate: "CORNERXRADIUS"] == 300_000 && x[coordinate: "CORNERYRADIUS"] == 100_000 && x.content == round.content)
    // A line's first point is its location; an ellipse's radii.
    var line = SchematicNode(recordKind: SchematicRecord.line.rawValue, content: .path([s(0, 0), s(100_000, 0)], closed: false))
    line.location = s(0, 0)
    guard case let .node(l)? = LibraryHandles.moved(.node(line), handle: 0, to: s(-100_000, 0)) else { Issue.record("line"); return }
    #expect(l.location == s(-100_000, 0) && l.content == .path([s(-100_000, 0), s(100_000, 0)], closed: false))
    let ellipse = SchematicNode(recordKind: SchematicRecord.ellipse.rawValue, content: .ellipse(radiusX: 200_000, radiusY: 100_000))
    guard case let .node(e)? = LibraryHandles.moved(.node(ellipse), handle: 1, to: s(50_000, -300_000)) else { Issue.record("ellipse"); return }
    #expect(e.content == .ellipse(radiusX: 200_000, radiusY: 300_000))
    // Pins, pads and text have no handles.
    #expect(LibraryHandles.points(.node(.init(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 1, conglomerate: 0, name: "", designator: "1")))).isEmpty)
}

@Test func roundRectangleAndImportedEllipseHandlesSitWhereTheyAreDrawn() {
    // A default 200 mil round rectangle 200 mil high: its Y radius is drawn at half the height, not on the bottom-left corner.
    var round = SchematicNode(recordKind: SchematicRecord.roundRectangle.rawValue, content: .rectangle(s(4_000_000, 2_000_000)))
    round[coordinate: "CORNERXRADIUS"] = 2_000_000; round[coordinate: "CORNERYRADIUS"] = 2_000_000
    #expect(LibraryHandles.points(.node(round))[4...] == [.init(x: 2_000_000, y: 2_000_000), .init(x: 0, y: 1_000_000)])
    guard case let .node(r)? = LibraryHandles.moved(.node(round), handle: 5, to: s(0, -5_000_000)) else { Issue.record("round"); return }
    #expect(r[coordinate: "CORNERYRADIUS"] == 1_000_000) // at most half the side
    // An ellipse without SECONDARYRADIUS (stored 0) is drawn round: its Y handle is on the circle, an X drag writes both.
    let ellipse = SchematicNode(recordKind: SchematicRecord.ellipse.rawValue, content: .ellipse(radiusX: 200_000, radiusY: 0))
    #expect(LibraryHandles.points(.node(ellipse))[1] == .init(x: 0, y: 200_000))
    guard case let .node(e)? = LibraryHandles.moved(.node(ellipse), handle: 0, to: s(300_000, 0)) else { Issue.record("ellipse"); return }
    #expect(e.content == .ellipse(radiusX: 300_000, radiusY: 200_000))
}

/// Waits until the editor has `undoCount` transactions (a drag's commit runs in a task) and its scene is built.
@MainActor private func settled(_ editor: LibraryViewer, undoCount: Int? = nil) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading || editor.isMutating || undoCount.map({ editor.editState?.undoCount != $0 }) == true, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
}

/// One view point is 1 mil here: the viewer's tolerance is 4 points, the handle reach `handleReach` points.
private let tolerance = 40_000.0

@MainActor @Test(.isolatedSettings) func aHandleDragIsOneTransactionWithAPreviewAndCancelLeavesTheDocument() async throws {
    let (model, editor, _, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .track
    await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 1_000_000, y: 0)])
    try await settled(editor)
    #expect(editor.controls.selection?.handles == []) // none while placing
    editor.tool = .select
    let id = try #require(editor.selection.first), before = editor.editState?.undoCount
    #expect(editor.controls.selection?.handles?.count == 2)
    // Cancelled (Esc): nothing changes and the preview goes.
    #expect(editor.beginGesture(.init(x: 1_000_000 + 20_000, y: 0), tolerance: tolerance))
    editor.updateGesture(.init(x: 1_000_000, y: 700_000))
    #expect(!editor.controls.editOverlay.isEmpty)
    editor.cancelGesture()
    #expect(editor.controls.editOverlay.isEmpty && editor.editState?.undoCount == before)
    guard case let .track(unchanged)? = editor.primitive(id) else { Issue.record("track"); return }
    #expect([unchanged.endX, unchanged.endY] == [1_000_000, 0])
    // Dragged: the end follows the snapped pointer through one transaction; the start stays.
    #expect(editor.beginGesture(.init(x: 1_000_000, y: 0), tolerance: tolerance))
    editor.updateGesture(.init(x: 1_000_000, y: 300_000)); editor.updateGesture(.init(x: 1_010_000, y: 690_000))
    editor.endGesture(.init(x: 1_010_000, y: 690_000))
    try await settled(editor, undoCount: (before ?? 0) + 1)
    #expect(editor.editState?.undoCount == (before ?? 0) + 1 && editor.selection == [id])
    guard case let .track(moved)? = editor.primitive(id) else { Issue.record("track"); return }
    #expect([moved.startX, moved.startY, moved.endX, moved.endY] == [0, 0, 1_000_000, 700_000])
    // A press on the middle of the track, away from its handles, still moves it whole.
    #expect(editor.beginGesture(.init(x: 500_000, y: 350_000), tolerance: tolerance))
    editor.endGesture(.init(x: 600_000, y: 350_000)); try await settled(editor, undoCount: (before ?? 0) + 2)
    guard case let .track(whole)? = editor.primitive(id) else { Issue.record("track"); return }
    #expect([whole.startX, whole.endX, whole.endY] == [100_000, 1_100_000, 700_000])
    await editor.undo(); await editor.undo()
    guard case let .track(back)? = editor.primitive(id) else { Issue.record("track"); return }
    #expect([back.endX, back.endY] == [1_000_000, 0])
    await editor.undo()
    #expect(editor.editState?.dirty == false)
    #expect(await model.closeAll())
}

/// Editor-ux G4: once a drag moves something, only its preview shows it (neither its old place nor its selection there); a cancel
/// shows it again, a commit once the moved scene is built. Symbols keep their paper.
@MainActor @Test(.isolatedSettings) func aMovedObjectIsDrawnOnlyAtThePointer() async throws {
    for schematic in [false, true] {
        let (model, editor, _, folder) = try await toolsEditor(schematic)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.tool = schematic ? .rectangle : .track
        await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 1_000_000, y: 600_000)])
        editor.tool = .select; try await settled(editor)
        let id = try #require(editor.selection.first), item = try #require(editor.item), count = try #require(editor.scene?.objects.count)
        // Shown: in the scene and not hidden on the canvas (the hide mask, `controls.hidden`).
        func shown() -> Bool { editor.scene?.objects.dropFirst(schematic ? 1 : 0).contains { LibraryScene.object($0.identity, in: item) == id && !editor.controls.hidden.contains($0.identity) } == true }
        #expect(shown() && editor.controls.selection != nil)
        #expect(editor.beginGesture(.init(x: 500_000, y: 300_000), tolerance: tolerance))
        #expect(editor.hidden.isEmpty) // a press alone hides nothing
        editor.updateGesture(.init(x: 800_000, y: 300_000))
        #expect(editor.hidden == [id] && !shown() && !editor.controls.editOverlay.isEmpty && editor.controls.selection == nil && !editor.controls.hidden.isEmpty && editor.scene?.objects.count == count)
        if schematic { #expect(editor.scene?.objects.first.map { if case .pad = $0.geometry { !editor.controls.hidden.contains($0.identity) } else { false } } == true) } // the paper, never hidden
        editor.cancelGesture()
        #expect(editor.hidden.isEmpty && shown() && editor.controls.editOverlay.isEmpty)
        #expect(editor.beginGesture(.init(x: 500_000, y: 300_000), tolerance: tolerance))
        editor.endGesture(.init(x: 800_000, y: 300_000))
        #expect(editor.hidden == [id] && !editor.controls.editOverlay.isEmpty) // until the moved scene is built
        try await settled(editor, undoCount: 2)
        #expect(editor.hidden.isEmpty && editor.controls.editOverlay.isEmpty && editor.controls.selection != nil)
        await editor.undo(); await editor.undo()
        #expect(editor.editState?.dirty == false)
        #expect(await model.closeAll())
    }
}

@MainActor @Test(.isolatedSettings) func symbolHandlesEditCornersAndRadiiAndSave() async throws {
    let (model, editor, _, folder) = try await toolsEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .roundRectangle
    await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 4_000_000, y: 3_000_000)])
    editor.tool = .select
    try await settled(editor)
    let id = try #require(editor.selection.first)
    #expect(editor.controls.selection?.handles?.count == 6)
    // The top-right corner, then the X corner radius on the top edge.
    #expect(editor.beginGesture(.init(x: 4_000_000, y: 3_000_000), tolerance: tolerance))
    editor.endGesture(.init(x: 5_000_000, y: 3_500_000)); try await settled(editor, undoCount: 2)
    #expect(editor.beginGesture(.init(x: 2_000_000, y: 3_500_000), tolerance: tolerance))
    editor.endGesture(.init(x: 1_000_000, y: 3_500_000)); try await settled(editor, undoCount: 3)
    guard case let .node(n)? = editor.primitive(id) else { Issue.record("node"); return }
    #expect(n.location == s(0, 0) && n.content == .rectangle(s(5_000_000, 3_500_000)) && n[coordinate: "CORNERXRADIUS"] == 1_000_000 && n[coordinate: "CORNERYRADIUS"] == 2_000_000)
    #expect(editor.editState?.undoCount == 3)
    #expect(await editor.save())
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func stackedHandlesAreToldApartByTheDrag() async throws {
    let (model, editor, _, folder) = try await toolsEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // An elliptical arc starting at 0 degrees: its start handle is on its X radius handle.
    editor.tool = .ellipticalArc
    await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 2_000_000, y: 0), .init(x: 0, y: 1_000_000), .init(x: 2_000_000, y: 0), .init(x: 0, y: 1_000_000)])
    editor.tool = .select
    try await settled(editor)
    let id = try #require(editor.selection.first)
    // Dragged along the axis: the X radius; across it: the start.
    #expect(editor.beginGesture(.init(x: 2_000_000, y: 0), tolerance: tolerance))
    editor.endGesture(.init(x: 3_000_000, y: 0)); try await settled(editor, undoCount: 2)
    guard case let .node(x)? = editor.primitive(id) else { Issue.record("node"); return }
    #expect(x.content == .arc(radiusX: 3_000_000, radiusY: 1_000_000, start: 0, end: 90))
    #expect(editor.beginGesture(.init(x: 3_000_000, y: 0), tolerance: tolerance))
    editor.endGesture(.init(x: 3_000_000, y: 500_000)); try await settled(editor, undoCount: 3)
    guard case let .node(a)? = editor.primitive(id), case let .arc(rx, ry, start, end) = a.content else { Issue.record("node"); return }
    #expect(rx == 3_000_000 && ry == 1_000_000 && abs(start - 9.462) < 1e-9 && end == 90)
    // A square round rectangle: its radii sit on the top-left corner; along an edge a radius, diagonally the corner.
    editor.tool = .roundRectangle
    await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 4_000_000, y: 3_000_000)])
    editor.tool = .select
    try await settled(editor)
    let r = try #require(editor.selection.first)
    guard case var .node(square)? = editor.primitive(r) else { Issue.record("node"); return }
    square[coordinate: "CORNERXRADIUS"] = 0; square[coordinate: "CORNERYRADIUS"] = 0
    #expect(await editor.perform([.replaceObject(try #require(editor.selectedItem), r, .node(square))], label: "Square"))
    try await settled(editor, undoCount: 5)
    #expect(editor.beginGesture(.init(x: 0, y: 3_000_000), tolerance: tolerance))
    editor.endGesture(.init(x: 0, y: 2_000_000)); try await settled(editor, undoCount: 6)
    #expect(editor.beginGesture(.init(x: 0, y: 3_000_000), tolerance: tolerance))
    editor.endGesture(.init(x: -1_000_000, y: 4_000_000)); try await settled(editor, undoCount: 7)
    guard case let .node(n)? = editor.primitive(r) else { Issue.record("node"); return }
    #expect(n[coordinate: "CORNERYRADIUS"] == 1_000_000 && n[coordinate: "CORNERXRADIUS"] == 0)
    #expect(n.location == s(-1_000_000, 0) && n.content == .rectangle(s(4_000_000, 4_000_000)))
    #expect(await editor.save())
    #expect(await model.closeAll())
}

/// Editor-ux G3: dragging a track keeps its pad and its neighbour connected in one transaction, ⌥ moves it alone, and the
/// footprint saves and reopens as dragged.
@MainActor @Test(.isolatedSettings) func aDraggedTrackStaysConnectedAndSaves() async throws {
    let (model, editor, _, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = try #require(editor.selectedItem), h = PrimitiveHeader(layer: .init(0x0100_0001)), shape = PadShape(shape: 2, sizeX: 200_000, sizeY: 200_000)
    func track(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> LibraryPrimitive { .track(.init(header: h, startX: a.0, startY: a.1, endX: b.0, endY: b.1, width: 100_000)) }
    #expect(await editor.perform([.insertObject(item, .pad(.init(header: h, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))),
                                  .insertObject(item, track((0, 0), (1_000_000, 0))), .insertObject(item, track((1_000_000, 0), (1_000_000, 1_000_000)))], label: "Add"))
    try await settled(editor, undoCount: 1)
    func ends(_ e: LibraryViewer) -> Set<[Int64]> { Set(e.item?.board.map { b in b.tracks.ids.compactMap { b.tracks[$0] }.filter { $0.width == 100_000 }.map { [$0.startX, $0.startY, $0.endX, $0.endY] } } ?? []) }
    let id = try #require(editor.item?.board.flatMap { b in b.tracks.ids.first { b.tracks[$0]?.startX == 0 && b.tracks[$0]?.endY == 0 } })
    editor.snap = false; editor.select(.track(id))
    #expect(editor.beginGesture(.init(x: 500_000, y: 0), tolerance: tolerance))
    editor.updateGesture(.init(x: 500_000, y: 500_000))
    #expect(editor.controls.editOverlay.count >= 3 && editor.hidden.count == 2) // the two tracks hidden, three previewed
    editor.endGesture(.init(x: 500_000, y: 500_000)); try await settled(editor, undoCount: 2)
    let dragged: Set<[Int64]> = [[500_000, 500_000, 1_000_000, 500_000], [1_000_000, 500_000, 1_000_000, 1_000_000], [0, 0, 500_000, 500_000]]
    #expect(ends(editor) == dragged && editor.selection == [.track(id)])
    // ⌥: the track alone.
    #expect(editor.beginGesture(.init(x: 750_000, y: 500_000), tolerance: tolerance, detached: true))
    editor.endGesture(.init(x: 750_000, y: 600_000)); try await settled(editor, undoCount: 3)
    #expect(ends(editor).contains([500_000, 600_000, 1_000_000, 600_000]) && ends(editor).contains([1_000_000, 500_000, 1_000_000, 1_000_000]))
    await editor.undo(); try await settled(editor, undoCount: 2)
    #expect(await editor.save())
    #expect(await model.closeAll())
    let (again, reopened, _, _) = try await toolsEditor(false, reopening: folder)
    #expect(ends(reopened) == dragged)
    #expect(await again.closeAll())
}

/// P7: Space during a move drag turns the preview (the original hidden, even before any movement, so it never shows twice)
/// and the drop commits the move and the quarter turn about the drop point as one transaction.
@MainActor @Test(.isolatedSettings) func spaceDuringAMoveDragTurnsThePreviewAndCommitsOnce() async throws {
    let (model, editor, _, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = try #require(editor.selectedItem), h = PrimitiveHeader(layer: .init(0x0100_0001))
    #expect(await editor.perform([.insertObject(item, .track(.init(header: h, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000)))], label: "Add"))
    try await settled(editor, undoCount: 1)
    let id = try #require(editor.item?.board.flatMap { b in b.tracks.ids.first { b.tracks[$0]?.width == 100_000 } })
    editor.snap = false; editor.select(.track(id))
    #expect(editor.beginGesture(.init(x: 500_000, y: 0), tolerance: tolerance, detached: true))
    await editor.rotateSelection()
    #expect(editor.hidden == [.track(id)] && !editor.controls.editOverlay.isEmpty)
    editor.endGesture(.init(x: 500_000, y: 500_000)); try await settled(editor, undoCount: 2)
    let track = try #require(editor.item?.board?.tracks[id])
    #expect(Set([[track.startX, track.startY], [track.endX, track.endY]]) == [[500_000, 0], [500_000, 1_000_000]], "\(track)")
    await editor.undo(); await editor.undo(); try await settled(editor, undoCount: 0)
    #expect(await model.closeAll())
}

/// Editor-ux G3: a track's end handle on a pad moves the track and keeps the pad joined; back at the start only it stays hidden.
@MainActor @Test(.isolatedSettings) func anEndHandleOnAPadKeepsItJoined() async throws {
    let (model, editor, _, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = try #require(editor.selectedItem), h = PrimitiveHeader(layer: .init(0x0100_0001)), shape = PadShape(shape: 2, sizeX: 200_000, sizeY: 200_000)
    #expect(await editor.perform([.insertObject(item, .pad(.init(header: h, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))),
                                  .insertObject(item, .track(.init(header: h, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000)))], label: "Add"))
    try await settled(editor, undoCount: 1)
    let id = try #require(editor.item?.board.flatMap { b in b.tracks.ids.first { b.tracks[$0]?.width == 100_000 } })
    editor.snap = false; editor.select(.track(id))
    #expect(editor.beginGesture(.init(x: 0, y: 0), tolerance: tolerance))
    editor.updateGesture(.init(x: 0, y: 500_000)); #expect(editor.hidden == [.track(id)] && editor.controls.editOverlay.count >= 2)
    editor.updateGesture(.init(x: 0, y: 0)); #expect(editor.hidden == [.track(id)])
    editor.endGesture(.init(x: 0, y: 500_000)); try await settled(editor, undoCount: 2)
    let ends = Set(editor.item?.board.map { b in b.tracks.ids.compactMap { b.tracks[$0] }.filter { $0.width == 100_000 }.map { [$0.startX, $0.startY, $0.endX, $0.endY] } } ?? [])
    #expect(ends == [[0, 0, 500_000, 500_000], [500_000, 500_000, 1_000_000, 500_000]])
    await editor.undo(); await editor.undo(); try await settled(editor, undoCount: 0)
    #expect(editor.editState?.dirty == false)
    #expect(await model.closeAll())
}

/// Editor-ux G3: a connected diagonal track snaps only its offset across itself, from the pointer's (not the X/Y-snapped one).
@MainActor @Test(.isolatedSettings) func aDiagonalTrackSnapsItsOffsetAcrossItselfOnce() async throws {
    let (model, editor, _, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = try #require(editor.selectedItem), h = PrimitiveHeader(layer: .init(0x0100_0001))
    func track(_ a: (Int64, Int64), _ b: (Int64, Int64)) -> LibraryPrimitive { .track(.init(header: h, startX: a.0, startY: a.1, endX: b.0, endY: b.1, width: 100_000)) }
    #expect(await editor.perform([track((0, -200_000), (0, 0)), track((0, 0), (500_000, 500_000)), track((500_000, 500_000), (500_000, 700_000))].map { .insertObject(item, $0) }, label: "Add"))
    try await settled(editor, undoCount: 1)
    let id = try #require(editor.item?.board.flatMap { b in b.tracks.ids.first { b.tracks[$0]?.endX == 500_000 && b.tracks[$0]?.startY == 0 } })
    editor.grid = 100_000; editor.snap = true; editor.select(.track(id))
    // About 14 000 across: under half the grid, nothing moves (X/Y snapped first it was (100 000, 0), 100 000 across).
    #expect(editor.beginGesture(.init(x: 250_000, y: 250_000), tolerance: tolerance))
    editor.endGesture(.init(x: 310_000, y: 290_000)); try await settled(editor, undoCount: 1)
    #expect(editor.item?.board?.tracks[id].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [0, 0, 500_000, 500_000])
    await editor.undo(); try await settled(editor, undoCount: 0)
    #expect(await model.closeAll())
}
