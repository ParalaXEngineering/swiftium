import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorWorkspace

private extension LibraryViewer {
    /// Clicks each point (ticks) with the current tool, ends a path still in progress, then waits until it is added.
    func placeByClicks(_ points: [ScenePoint]) async {
        for p in points { click(p) }
        if placing.inProgress { finishObject() }
        await editsApplied()
    }
}

/// A generated library (or the one in `reopening`'s folder) opened in a window's view model, with its viewer, command context
/// and folder. Drawing and handle fixtures use a 10 mil grid for their sub-100 mil geometry.
@MainActor func toolsEditor(_ schematic: Bool, reopening: URL? = nil) async throws -> (BoardViewModel, LibraryViewer, CommandContext, URL) {
    let folder = reopening ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
    if reopening == nil {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb()).write(to: url)
    }
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while viewer.scene == nil || viewer.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    viewer.grid = 100_000
    return (model, viewer, CommandContext(model: model), folder)
}

/// Runs Altium's letter keys (P then the item letter) on the active tab.
@MainActor private func letters(_ keys: String, _ context: CommandContext) -> [LetterSequence.Outcome] {
    var sequence = LetterSequence()
    return keys.map { key in
        let (outcome, command) = sequence.press(String(key), EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }
        command?.run(context); return outcome
    }
}

private func p(_ x: Double, _ y: Double) -> ScenePoint { .init(x: x * 10_000, y: y * 10_000) } // mil

@MainActor @Test(.isolatedSettings) func newSymbolToolsPlaceAltiumRecordsAndSave() async throws {
    let (model, editor, context, folder) = try await toolsEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func placed() throws -> SchematicNode { let id = try #require(editor.selection.first); guard case let .node(n)? = editor.primitive(id) else { throw CommandError.invalidArgument("no node") }; return n }
    #expect(letters("PY", context) == [.opened("Place"), .ran("place.Polygon")] && editor.tool == .polygon)
    await editor.placeByClicks([p(0, 0), p(300, 0), p(300, 200)])
    var n = try placed()
    #expect(n.record == .polygon && n.solid && n.content == .path([.init(), .init(x: 3_000_000), .init(x: 3_000_000, y: 2_000_000)], closed: true))
    #expect(letters("PZ", context).last == .ran("place.Bezier"))
    // Five clicks produce three smoothly joined cubic segments. Two clicks place nothing.
    await editor.placeByClicks([p(0, 400), p(100, 600), p(200, 600), p(300, 400), p(400, 400)])
    n = try placed()
    #expect(n.record == .bezier && n.content == .path(try PlacementSequence.smoothBezier([.init(y: 4_000_000), .init(x: 1_000_000, y: 6_000_000), .init(x: 2_000_000, y: 6_000_000), .init(x: 3_000_000, y: 4_000_000), .init(x: 4_000_000, y: 4_000_000)]), closed: false))
    let count = editor.editState?.undoCount
    await editor.placeByClicks([p(0, 800), p(100, 900)])
    #expect(editor.editState?.undoCount == count)
    #expect(letters("PE", context).last == .ran("place.Ellipse"))
    await editor.placeByClicks([p(600, 0), p(800, 50), p(650, 100)])
    n = try placed()
    #expect(n.record == .ellipse && n.solid && n.location == .init(x: 6_000_000) && n.content == .ellipse(radiusX: 2_000_000, radiusY: 1_000_000))
    editor.tool = .ellipticalArc
    await editor.placeByClicks([p(600, 400), p(800, 400), p(600, 500), p(700, 500), p(400, 400)])
    n = try placed()
    #expect(n.record == .ellipticalArc && !n.solid && n.content == .arc(radiusX: 2_000_000, radiusY: 1_000_000, start: 45, end: 180))
    editor.tool = .pie
    await editor.placeByClicks([p(1000, 0), p(1100, 0), p(1000, 100)])
    n = try placed()
    #expect(n.record == .pie && n.solid && n.content == .arc(radiusX: 1_000_000, radiusY: 1_000_000, start: 0, end: 90))
    editor.tool = .roundRectangle
    await editor.placeByClicks([p(1000, 400), p(1400, 600)])
    n = try placed()
    #expect(n.record == .roundRectangle && n.solid && n.content == .rectangle(.init(x: 14_000_000, y: 6_000_000)) && n[coordinate: "CORNERXRADIUS"] == 2_000_000)
    #expect(letters("PF", context).last == .ran("place.Text Frame"))
    await editor.placeByClicks([p(1500, 0), p(1900, 200)])
    n = try placed()
    #expect(n.record == .textFrame && n.properties["TEXT"] == "Text" && n.properties["WORDWRAP"] == "T" && n.content == .rectangle(.init(x: 19_000_000, y: 2_000_000)))
    #expect(await editor.save())
    #expect(await model.closeAll())
    let (again, reopened, _, _) = try await toolsEditor(true, reopening: folder), sheet = try #require(reopened.item?.schematic)
    #expect(Set([SchematicRecord.polygon, .bezier, .ellipse, .ellipticalArc, .pie, .roundRectangle, .textFrame]).isSubset(of: Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]?.record })))
    #expect(await again.closeAll())
}

@MainActor @Test(.isolatedSettings, arguments: ["rightClick", "doubleClick", "escape"])
func smoothBezierFourClicksFinishAndReopenInSchLib(ending: String) async throws {
    let (model, editor, _, folder) = try await toolsEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.grid = 1_000_000; editor.tool = .bezier
    for point in [p(0, 0), p(100, 200), p(300, 0), p(500, 100)] { editor.click(point) }
    #expect(editor.placing.points.count == 4)
    #expect(!editor.controls.editOverlay.isEmpty)
    switch ending {
    case "rightClick": editor.rightClick()
    case "doubleClick": editor.finishObject(doubleClick: true)
    default: editor.escape()
    }
    await editor.editsApplied()
    let sheet = try #require(editor.item?.schematic)
    let node = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.last { $0.record == .bezier })
    guard case let .path(points, false) = node.content else { Issue.record("Expected Bezier"); return }
    #expect(points.count == 7)
    #expect(editor.editState?.undoCount == 1)
    #expect(await editor.save())
    #expect(await model.closeAll())
    let (again, reopened, _, _) = try await toolsEditor(true, reopening: folder)
    let saved = try #require(reopened.item?.schematic)
    #expect(saved.drawingOrder.compactMap { saved.nodes[$0] }.last { $0.record == .bezier }?.content == .path(points, closed: false))
    #expect(await again.closeAll())
}

@MainActor @Test(.isolatedSettings) func newFootprintToolsPlaceAViaAnEdgeArcAndAFullCircle() async throws {
    let (model, editor, context, folder) = try await toolsEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(letters("PV", context).last == .ran("place.Via") && editor.tool == .via && !editor.canTurnPlacement)
    await editor.placeByClicks([p(100, 200)])
    guard case let .via(via)? = editor.selection.first.flatMap(editor.primitive) else { Issue.record("not a via"); return }
    #expect([via.x, via.y, via.diameter, via.holeSize] == [1_000_000, 2_000_000, 500_000, 280_000] && via.header.layer == Via.altiumDefault().header.layer)
    #expect(letters("PE", context).last == .ran("place.Arc Edge"))
    // From (100, 0) to (0, 100): a quarter turn counterclockwise around the origin.
    await editor.placeByClicks([p(100, 0), p(0, 100)])
    guard case let .arc(edge)? = editor.selection.first.flatMap(editor.primitive) else { Issue.record("not an arc"); return }
    #expect([edge.centerX, edge.centerY, edge.radius] == [0, 0, 1_000_000] && edge.startAngle == 0 && edge.endAngle == 90)
    #expect(letters("PU", context).last == .ran("place.Full Circle"))
    await editor.placeByClicks([p(500, 500), p(500, 550)])
    guard case let .arc(circle)? = editor.selection.first.flatMap(editor.primitive) else { Issue.record("not a circle"); return }
    #expect([circle.centerX, circle.centerY, circle.radius] == [5_000_000, 5_000_000, 500_000] && circle.startAngle == 0 && circle.endAngle == 360)
    #expect(editor.editState?.undoCount == 3)
    #expect(await editor.save())
    #expect(await model.closeAll())
}
