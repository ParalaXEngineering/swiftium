import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import AltiumFormats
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

@MainActor private func placementEditor(_ schematic: Bool) async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
    try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    await project.close()
    return (editor, folder)
}

private let a = SchematicPoint(x: 0, y: 0), b = SchematicPoint(x: 100, y: 0), c = SchematicPoint(x: 100, y: 100)

@Test func aPathTakesAPointPerClickAndEndsOnEscOrASecondClickOnItsLastPoint() {
    var line = PlacementSequence(.line)
    #expect(line.click(a) == nil && line.click(b) == nil && line.click(c) == nil && line.points == [a, b, c])
    #expect(line.end() == [a, b, c] && !line.inProgress)
    // Repeat: the next click starts the next object; the second click of a double click on its last point ends it.
    #expect(line.click(b) == nil && line.click(a) == nil && line.click(a) == [b, a])
    #expect(line.click(a) == nil && !line.inProgress) // the double click's third click adds nothing
    #expect(line.click(a) == nil && line.inProgress)
    // Cancelled: too few points place nothing.
    #expect(line.end() == nil && !line.inProgress)
    var region = PlacementSequence(.region)
    _ = region.click(a); _ = region.click(b)
    #expect(region.end() == nil)
    _ = region.click(a); _ = region.click(b); _ = region.click(c)
    #expect(region.end() == [a, b, c])
}

@Test func fixedPointObjectsEndAtTheirLastClick() {
    var rectangle = PlacementSequence(.fill), arc = PlacementSequence(.arc), pad = PlacementSequence(.pad)
    #expect(rectangle.click(a) == nil && rectangle.click(c) == [a, c])
    #expect(arc.click(a) == nil && arc.click(b) == nil && arc.click(c) == [a, b, c])
    #expect(arc.click(a) == nil && arc.click(a) == nil && !arc.inProgress) // a zero radius cancels
    #expect(pad.click(a) == [a] && pad.click(a) == nil && pad.click(b) == [b])
    // The pointer leaving the point a pad was placed on lets a later click there place again.
    #expect(pad.ended?.point == b); pad.ended = nil
    #expect(pad.click(b) == [b])
    #expect(pad.end() == nil && pad.ended?.point == b) // Esc with nothing in progress keeps it
    // Only a double click's twin is dropped: a later click there places again.
    let t = Date.now
    #expect(pad.click(c, at: t) == [c] && pad.click(c, at: t + 0.1) == nil && pad.click(c, at: t + 1) == [c])
    // Done or Esc ends without a double click: a new path starts on the previous one's last point.
    var line = PlacementSequence(.track)
    _ = line.click(a); _ = line.click(b)
    #expect(line.end() == [a, b] && line.ended == nil && line.click(b) == nil && line.points == [b])
}

@Test func anEllipticalArcOrBezierTakesARepeatedPointUnlessItIsADoubleClick() {
    let t = Date.now, d = SchematicPoint(x: 0, y: 100)
    // An elliptical arc starting on its Y radius point (90 degrees) and ending on its start (the whole ellipse).
    var arc = PlacementSequence(.ellipticalArc)
    #expect(arc.click(a, at: t) == nil && arc.click(b, at: t + 1) == nil && arc.click(d, at: t + 2) == nil)
    #expect(arc.click(d, at: t + 3) == nil && arc.click(d, at: t + 4) == [a, b, d, d, d])
    // A double click there still ends it (too few points: nothing).
    #expect(arc.click(a, at: t) == nil && arc.click(b, at: t + 1) == nil && arc.click(d, at: t + 2) == nil && arc.click(d, at: t + 2.1) == nil && !arc.inProgress)
    // Not before the start: a zero X radius ends it.
    #expect(arc.click(a, at: t + 5) == nil && arc.click(a, at: t + 6) == nil && !arc.inProgress)
    // A Bezier control point on its anchor; a double click on the last point ends it.
    var bezier = PlacementSequence(.bezier)
    #expect(bezier.click(a, at: t) == nil && bezier.click(a, at: t + 1) == nil && bezier.click(b, at: t + 2) == nil && bezier.click(c, at: t + 3) == nil)
    #expect(bezier.click(c, at: t + 3.2) == [a, a, b, c])
}

@Test func designatorsIncrementTheirNumericSuffix() {
    #expect(["1", "A1", "A9", "A09", "009", "GND", ""].map(PlacementSequence.incremented) == ["2", "A2", "A10", "A10", "010", "GND", ""])
    #expect(PlacementSequence.first(after: []) == "1" && PlacementSequence.first(after: ["GND"]) == "1")
    #expect(PlacementSequence.first(after: ["1", "2", "10", "9"]) == "11" && PlacementSequence.first(after: ["A1", "A2", "B1"]) == "B2")
}

@MainActor @Test(.isolatedSettings) func aTrackChainIsOneTransactionAndTheToolRepeatsUntilARightClickWithNothingInProgress() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let before = try #require(editor.item?.board?.tracks.count)
    editor.tool = .track
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0))
    editor.controls.onHover?(.init(x: 1_000_000, y: 1_000_000))
    #expect(editor.controls.editOverlay.count == 2) // the clicked segment and the one following the pointer
    editor.click(.init(x: 1_000_000, y: 1_000_000))
    #expect(editor.placing.points.count == 3 && editor.editState?.undoCount == 0)
    editor.controls.onRightClick?(); await editor.editsApplied()
    #expect(editor.editState?.undoCount == 1 && editor.tool == .track)
    let board = try #require(editor.item?.board)
    let added = board.tracks.ids.compactMap { board.tracks[$0] }.suffix(2).map { [$0.startX, $0.startY, $0.endX, $0.endY] }
    #expect(board.tracks.count == before + 2 && added == [[0, 0, 1_000_000, 0], [1_000_000, 0, 1_000_000, 1_000_000]])
    // Nothing in progress: a right-click leaves the tool.
    editor.controls.onRightClick?()
    #expect(editor.tool == .select)
    await editor.undo()
    #expect(editor.editState?.dirty == false)
}

/// Editor-ux F14: one Esc drops the object in progress, even one with enough points to be placed, and returns to Select.
@MainActor @Test(.isolatedSettings) func oneEscDropsTheObjectInProgressAndReturnsToSelect() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    for tool in [PlacementTool.track, .region, .arc] {
        editor.tool = tool
        editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0)); editor.controls.onHover?(.init(x: 0, y: 1_000_000))
        #expect(editor.placing.inProgress && !editor.controls.editOverlay.isEmpty)
        editor.escape(); await editor.editsApplied()
        #expect(editor.tool == .select && !editor.placing.inProgress && editor.controls.editOverlay.isEmpty && editor.editState?.undoCount == 0)
    }
    // The canvas's Esc (the letter popup closed) takes the same path.
    editor.tool = .pad
    editor.controls.onDeselect?()
    #expect(editor.tool == .select && editor.editState?.dirty == false)
}

@MainActor @Test(.isolatedSettings) func arcsTakeCentreRadiusAndEndClicksAndRegionsTheirVertices() async throws {
    for schematic in [false, true] {
        let (editor, folder) = try await placementEditor(schematic)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.tool = .arc
        // Ended midway by a right-click: too few points, nothing; the tool stays.
        editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0)); editor.controls.onRightClick?(); await editor.editsApplied()
        #expect(editor.editState?.undoCount == 0 && editor.tool == .arc)
        await editor.placeByClicks([.init(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: -500_000, y: 500_000)])
        #expect(editor.editState?.undoCount == 1)
        let id = try #require(editor.selection.first)
        switch editor.primitive(id) {
        case let .arc(arc)?: #expect([arc.centerX, arc.centerY, arc.radius] == [0, 0, 1_000_000] && arc.startAngle == 0 && arc.endAngle == 135)
        case let .node(node)?:
            #expect(node.location == .init(x: 0, y: 0))
            #expect(node.content == .arc(radiusX: 1_000_000, radiusY: 1_000_000, start: 0, end: 135))
        default: Issue.record("not an arc")
        }
        let outline = [SchematicPoint(x: 0, y: 0), .init(x: 2_000_000, y: 0), .init(x: 2_000_000, y: 1_000_000), .init(x: 1_000_000, y: 2_000_000)]
        editor.tool = schematic ? .line : .region
        await editor.placeByClicks(outline.map { ScenePoint(x: Double($0.x), y: Double($0.y)) })
        #expect(editor.editState?.undoCount == 2)
        switch editor.primitive(try #require(editor.selection.first)) {
        case let .region(_, _, points, holes)?: #expect(points == outline && holes.isEmpty)
        case let .node(node)?: #expect(node.record == .polyline && node.content == .path(outline, closed: false))
        default: Issue.record("not a region or polyline")
        }
        #expect(await editor.save())
        #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
    }
}

@MainActor @Test(.isolatedSettings) func pinsAndPadsNumberOnFromTheHighestAndTurnWhilePlacing() async throws {
    for schematic in [false, true] {
        let (editor, folder) = try await placementEditor(schematic)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.tool = schematic ? .pin : .pad
        editor.turnPlacement(quarterTurns: 1)
        await editor.placeByClicks([.init(x: 0, y: 3_000_000)])
        editor.turnPlacement(flip: true)
        await editor.placeByClicks([.init(x: 1_000_000, y: 3_000_000)])
        await editor.placeByClicks([.init(x: 2_000_000, y: 3_000_000)])
        #expect(editor.editState?.undoCount == 3)
        func placed() -> [(String, Double)] {
            if let sheet = editor.item?.schematic {
                return sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.location.y == 3_000_000 }.compactMap { node in
                    if case let .pin(length, conglomerate, _, designator) = node.content {
                        #expect(length == 2_000_000 && node.location.x % 1_000_000 == 0 && node.location.y % 1_000_000 == 0)
                        return (designator, Double(conglomerate & 3) * 90)
                    } else { return nil }
                }
            }
            guard let pads = editor.item?.board?.pads else { return [] }
            return pads.ids.compactMap { pads[$0] }.filter { $0.y == 3_000_000 }.map { ($0.designator, $0.rotation) }
        }
        // Fixture pins and pads are 1 and 2. Space: a quarter turn; X then flips left-right (a pad at 90 to -90, an up pin stays).
        #expect(placed().map(\.0) == ["3", "4", "5"] && placed().map(\.1) == (schematic ? [90, 90, 90] : [90, 270, 270]))
        editor.turnPlacement(quarterTurns: 1)
        await editor.placeByClicks([.init(x: 3_000_000, y: 3_000_000)])
        #expect(placed().last?.1 == (schematic ? 180 : 0))
        #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
    }
}

/// Editor-ux F2: Tab with a track chain in progress edits the track being placed; applying resumes the chain, whose segments
/// (clicked before and after) take the typed width and layer, which becomes the current one.
@MainActor @Test(.isolatedSettings) func tabWithATrackChainInProgressResumesItWithTheTypedValues() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let before = try #require(editor.item?.board?.tracks.count)
    editor.tool = .track
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0)); editor.controls.onHover?(.init(x: 1_000_000, y: 1_000_000))
    editor.toggleEditing()
    let draft = try #require(editor.draft)
    #expect(draft.object == nil && draft.fields["End Y"]?.hasPrefix("100") == true)
    draft.fields["Width"] = "8"; draft.fields["Layer"] = "Bottom Layer"
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.editState?.undoCount == 0 && editor.placing.points.count == 2 && editor.tool == .track)
    #expect(editor.controls.currentLayer == PcbLayer(0x0100_FFFF))
    editor.click(.init(x: 1_000_000, y: 1_000_000)); editor.controls.onRightClick?(); await editor.editsApplied()
    let board = try #require(editor.item?.board), added = board.tracks.ids.compactMap { board.tracks[$0] }.suffix(2)
    #expect(editor.editState?.undoCount == 1 && board.tracks.count == before + 2)
    #expect(added.allSatisfy { $0.width == 80_000 && $0.header.layer == PcbLayer(0x0100_FFFF) })
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func spaceTurnsTheFloatingPadAndTheCapsuleEndsAPathWithDone() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Generated.PcbLib"); try LibraryFixture.pcb().write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] }), context = CommandContext(model: model)
    await viewer.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while viewer.scene == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    func key(_ key: String) -> LetterSequence.Outcome {
        var letters = LetterSequence()
        let (outcome, command) = letters.press(key, EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }
        command?.run(context); return outcome
    }
    viewer.tool = .pad
    #expect(key(" ") == .ran("rotate") && key("X") == .ran("flipX") && key("Y") == .ran("flipY"))
    await viewer.placeByClicks([.init(x: 0, y: 0)])
    let pads = try #require(viewer.item?.board?.pads)
    #expect(pads.ids.compactMap { pads[$0]?.rotation } == [270]) // a quarter turn, then X and Y: a half turn
    viewer.tool = .track
    #expect(key(" ") == .ignored && key("X") == .ignored)
    #expect(!EditorCommand.capsule(context).contains { $0.id == "endObject" })
    viewer.click(.init(x: 0, y: 0)); viewer.click(.init(x: 1_000_000, y: 0))
    let done = try #require(EditorCommand.capsule(context).first { $0.id == "endObject" })
    EditorCommand.capsuleRun(done, context); await viewer.editsApplied()
    #expect(viewer.editState?.undoCount == 2 && viewer.tool == .track && !EditorCommand.capsule(context).contains { $0.id == "endObject" })
    await viewer.undo(); await viewer.undo()
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func aClickDuringAnUndoIsAddedAfterIt() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .pad
    await editor.placeByClicks([.init(x: 0, y: 3_000_000)])
    var resumeUndo: CheckedContinuation<Void, Never>?
    editor.historyCheckpoint = { await withCheckedContinuation { resumeUndo = $0 } }
    let undo = Task { await editor.undo() }
    let deadline = ContinuousClock.now + .seconds(5)
    while resumeUndo == nil, ContinuousClock.now < deadline { await Task.yield() }
    #expect(editor.isMutating && resumeUndo != nil)
    editor.click(.init(x: 1_000_000, y: 3_000_000))
    resumeUndo?.resume(); editor.historyCheckpoint = nil
    await undo.value; await editor.editsApplied()
    let pads = try #require(editor.item?.board?.pads)
    #expect(pads.ids.compactMap { pads[$0] }.filter { $0.y == 3_000_000 }.map(\.x) == [1_000_000] && editor.editState?.undoCount == 1)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

/// Tab keeps a partly clicked arc or region (only the missing points are made up); the clicked points are read-only (the clicks
/// set them), the rest becomes the template of the object placed with those clicks.
@MainActor @Test(.isolatedSettings) func tabKeepsAPartlyClickedArcOrRegionAndItsClickedGeometry() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .arc
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 0, y: 1_000_000))
    editor.toggleEditing()
    let draft = try #require(editor.draft)
    guard case let .arc(arc) = try draft.value() else { Issue.record("not an arc"); return }
    #expect([arc.centerX, arc.centerY, arc.radius] == [0, 0, 1_000_000] && arc.startAngle == 90 && arc.endAngle == 180)
    #expect(draft.properties.filter(\.editable).map(\.key) == ["Locked", "Keepout", "Layer", "Width", "Radius", "Start angle", "End angle"])
    draft.fields["Width"] = "8"
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.placing.points.count == 2)
    editor.click(.init(x: -1_000_000, y: 0)); await editor.editsApplied()
    let board = try #require(editor.item?.board), placed = try #require(board.arcs.ids.compactMap { board.arcs[$0] }.last)
    #expect([placed.centerX, placed.centerY, placed.radius, placed.width] == [0, 0, 1_000_000, 80_000] && placed.startAngle == 90 && placed.endAngle == 180)
    editor.tool = .region
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0))
    editor.toggleEditing()
    guard case let .region(_, _, outline, _)? = try editor.draft?.value() else { Issue.record("not a region"); return }
    #expect(outline == [.init(x: 0, y: 0), .init(x: 1_000_000, y: 0), .init(x: 0, y: 1_000_000)])
    editor.escape()
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

/// Editor-ux D6 (QM-U1): Tab while placing types the radius and angles; Done adds the arc as typed in one step (the next clicks
/// would replace them) and the next arc starts from the clicks again.
@MainActor @Test(.isolatedSettings) func tabWhilePlacingTypesTheShapeAndDoneAddsItAsTyped() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .arc
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 0, y: 1_000_000))
    editor.toggleEditing()
    let draft = try #require(editor.draft)
    #expect(draft.properties.first { $0.key == "Center X" }?.editable == false)
    draft.fields["Radius"] = "200mil"; draft.fields["End angle"] = "270°"
    #expect(LibraryPrimitiveDraft.typesShape(draft))
    await editor.applyDraft(); await editor.editsApplied()
    #expect(editor.draft == nil && editor.tool == .arc && !editor.placing.inProgress && editor.editState?.undoCount == 1)
    let board = try #require(editor.item?.board), placed = try #require(board.arcs.ids.compactMap { board.arcs[$0] }.last)
    #expect([placed.centerX, placed.centerY, placed.radius] == [0, 0, 2_000_000] && placed.startAngle == 90 && placed.endAngle == 270)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

/// Edit mode pauses the canvas: a right-click, a double click or Done (the capsule's, hidden then) neither ends nor leaves the object in progress.
@MainActor @Test(.isolatedSettings) func inEditModeNothingEndsTheObjectInProgress() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .track
    editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0))
    editor.toggleEditing()
    let draft = try #require(editor.draft)
    editor.controls.onRightClick?(); editor.controls.onOpen?(); editor.finishObject(); await editor.editsApplied()
    #expect(editor.draft === draft && editor.tool == .track && editor.placing.points.count == 2 && editor.editState?.undoCount == 0)
    editor.escape()
    #expect(editor.draft == nil && editor.tool == .track && editor.placing.points.count == 2)
}

@MainActor @Test(.isolatedSettings) func symbolTextFlipsMirrorItsJustificationAndTypedPartsRepeat() async throws {
    let (editor, folder) = try await placementEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func last() -> SchematicNode? { editor.selection.first.flatMap { if case let .node(n)? = editor.primitive($0) { n } else { nil } } }
    editor.tool = .text
    editor.turnPlacement(flip: true) // X: bottom left to bottom right
    editor.controls.onHover?(.init(x: 0, y: 0))
    #expect(!editor.controls.editOverlay.isEmpty)
    await editor.placeByClicks([.init(x: 0, y: 3_000_000)])
    #expect(last()?.justification == 2 && last()?.orientation == 0)
    editor.turnPlacement(quarterTurns: 2, flip: true) // Y: bottom right to top right, drawn as bottom left turned half
    await editor.placeByClicks([.init(x: 0, y: 4_000_000)])
    #expect(last()?.justification == 0 && last()?.orientation == 2)
    // Part: All Parts typed in Tab stays for the next pins; an untyped part follows the shown one.
    editor.tool = .pin
    editor.beginInsertDraft()
    let draft = try #require(editor.draft)
    draft.fields["Part"] = "All Parts"
    await editor.applyDraft()
    await editor.placeByClicks([.init(x: 0, y: 5_000_000)])
    #expect(last()?.part == 0 && last()?.displayMode == editor.displayMode)
    editor.tool = .text
    editor.part = 2
    await editor.placeByClicks([.init(x: 0, y: 6_000_000)])
    #expect(last()?.part == 2)
    #expect(await editor.save())
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func boxToolsGuideTheFirstCornerUntilCompletionOrCancel() async throws {
    let (editor, folder) = try await placementEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let start = ScenePoint(x: 0, y: 0), end = ScenePoint(x: 2_000_000, y: -1_000_000)
    for tool in [PlacementTool.rectangle, .roundRectangle, .textFrame] {
        editor.tool = tool
        #expect(editor.controls.placementBox == nil)
        editor.click(start); editor.controls.onHover?(end)
        #expect(editor.controls.placementBox == .init(minX: 0, minY: -1_000_000, maxX: 2_000_000, maxY: 0))
        editor.escape()
        #expect(editor.controls.placementBox == nil)
    }
    let identity = SceneIdentity.schematic(SchematicNodeID(DocumentID(), 0)!)
    let guide = SelectionOverlay(identity: identity, boxes: [.init(minX: 0, minY: 0, maxX: 100, maxY: 100)], handles: [], schematic: true)
    let lines = guide.decorations(unit: 1)
    #expect(lines.count > 4 && lines.allSatisfy { if case let .track(_, _, width) = $0.geometry { width == 1 } else { false } })
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .discard })
}

/// QM-S3 carry-over: typed fill dimensions use the same preview and Done path as typed arc geometry.
@MainActor @Test(.isolatedSettings) func tabWhilePlacingFillKeepsTypedDimensionsThroughPreviewUndoAndSave() async throws {
    let (editor, folder) = try await placementEditor(false)
    defer { try? FileManager.default.removeItem(at: folder) }
    editor.tool = .fill
    editor.click(.init(x: 1_000_000, y: 1_000_000))
    editor.controls.onHover?(.init(x: 2_000_000, y: 2_000_000))
    editor.toggleEditing()
    let draft = try #require(editor.draft)
    draft.fields["Width"] = "400 mil"; draft.fields["Height"] = "300 mil"
    #expect(LibraryPrimitiveDraft.typesShape(draft))
    let preview = editor.controls.editOverlay.flatMap { $0.geometry.boundsCorners(textAdvance: 0.62) }
    let minX = try #require(preview.map(\.x).min()), maxX = try #require(preview.map(\.x).max())
    let minY = try #require(preview.map(\.y).min()), maxY = try #require(preview.map(\.y).max())
    #expect(maxX - minX == 4_000_000 && maxY - minY == 3_000_000)
    let count = editor.item?.board?.fills.count
    await editor.applyDraft(); await editor.editsApplied()
    #expect(editor.error == nil && editor.draft == nil && !editor.placing.inProgress && editor.editState?.undoCount == 1)
    let id = try #require(editor.selection.first)
    guard case let .fill(fill)? = editor.primitive(id) else { Issue.record("Expected fill"); return }
    #expect(abs(fill.x2 - fill.x1) == 4_000_000 && abs(fill.y2 - fill.y1) == 3_000_000)
    await editor.undo(); #expect(editor.item?.board?.fills.count == count)
    await editor.redo(); #expect(editor.primitive(id) == .fill(fill))
    #expect(await editor.save())
    let reopened = try await EditableLibraryArchive(data: Data(contentsOf: folder.appending(path: "Generated.PcbLib")), kind: .pcb)
    let board = try #require(reopened.original.items[reopened.original.order[0]]?.board)
    #expect(board.fills.ids.compactMap { board.fills[$0] }.contains(fill))
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

/// The status bar's tool hint: nothing at rest, the pad's turn and flip keys, no Space for a track chain.
@MainActor @Test(.isolatedSettings) func theStatusBarHintListsTheKeysOfTheActiveLibraryTool() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Generated.PcbLib"); try LibraryFixture.pcb().write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] }), context = CommandContext(model: model)
    await viewer.waitUntilLoaded()
    #expect(toolHint(context) == nil)
    viewer.tool = .pad
    #expect(toolHint(context) == "Space rotate · Tab properties · Shift+Space turn back · X flip X · Y flip Y · Esc cancel")
    viewer.tool = .track
    #expect(toolHint(context) == "Tab properties · + next layer · - previous layer · Esc cancel")
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func tabWhilePlacingAPinSetsParametersEveryPlacedPinOwnsInOneUndo() async throws {
    let (editor, folder) = try await placementEditor(true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func owned(_ editor: LibraryViewer) -> [(owner: SchematicNodeID, node: SchematicNode)] {
        guard let sheet = editor.item?.schematic else { return [] }
        return sheet.drawingOrder.compactMap { id in
            guard let node = sheet.nodes[id], node.record == .parameter, node.properties["NAME"] == "Rule", let parent = node.parent, sheet.nodes[parent]?.record == .pin else { return nil }
            return (parent, node)
        }
    }
    editor.tool = .pin
    editor.beginInsertDraft()
    let draft = try #require(editor.draft)
    #expect(draft.supportsParameters)
    draft.parameterRows.append(.init(name: "Rule", value: "A", visible: false))
    await editor.applyDraft()
    // Cancelled drafts leave the template as it was.
    editor.beginInsertDraft(); editor.draft?.parameterRows.removeAll(); editor.draft = nil
    let clean = editor.editState?.undoCount ?? 0
    await editor.placeByClicks([.init(x: 0, y: 5_000_000)])
    await editor.placeByClicks([.init(x: 0, y: 6_000_000)])
    let both = owned(editor)
    #expect(both.count == 2 && Set(both.map(\.owner)).count == 2 && Set(both.map(\.node.uniqueID)).count == 2 && both.allSatisfy { $0.node.hidden && $0.node.properties["TEXT"] == "A" })
    #expect(both.allSatisfy { pair in editor.item?.schematic?.nodes[pair.owner]?.location == pair.node.location })
    // The next pin's Tab shows the rows again.
    editor.beginInsertDraft(); #expect(editor.draft?.parameterRows.map(\.name) == ["Rule"]); editor.draft = nil
    #expect(await editor.save())
    let url = folder.appendingPathComponent("Generated.SchLib")
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let reopened = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await reopened.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while reopened.scene == nil, reopened.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    await project.close()
    #expect(owned(reopened).count == 2)
    // One undo removes a pin with its parameters, the second the other; the library is clean again.
    await editor.undo(); #expect(owned(editor).count == 1)
    await editor.undo(); #expect(owned(editor).isEmpty && editor.editState?.undoCount == clean)
}
