import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumRender
import PDFKit
import SwiftiumTestSupport
import Testing
import SwiftUI
#if os(macOS)
import AppKit
#endif
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

/// Editor-ux H6: a binary sheet with one part (a pin whose hot spot is at 100 mil, 0) and a wire from there to 300 mil, alone or
/// in a project; `extra`: more records.
@MainActor private func openSheet(project: Bool = false, extra: String = "", sheetOptions: String = "|SNAPGRIDSIZE=1|VISIBLEGRIDSIZE=1") async throws -> (model: BoardViewModel, viewer: SheetViewer, url: URL, folder: URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "A.SchDoc")
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31" + sheetOptions + "\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
        + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0\n" + extra).write(to: url)
    let model = BoardViewModel()
    if project {
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
        await model.openProject(folder.appending(path: "P.PrjPcb"))
        let p = try #require(model.projects.first)
        model.open(try #require(p.references.compactMap { DocumentTab(project: p.url, reference: $0) }.first { $0.kind == .schematic }))
    } else { await model.openDocument(url) }
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    #expect(await until { viewer.document != nil && viewer.scene != nil })
    return (model, viewer, url, folder)
}
@MainActor private func until(_ done: () -> Bool) async -> Bool { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }; return done() }
@MainActor private func wires(_ viewer: SheetViewer) -> [[SchematicPoint]] {
    viewer.schematic.map { s in s.drawingOrder.compactMap { id in if s.nodes[id]?.record == .wire, case let .path(p, _)? = s.nodes[id]?.content { p } else { nil } } } ?? []
}
@MainActor private func labels(_ viewer: SheetViewer) -> [String] {
    viewer.schematic.map { s in s.drawingOrder.compactMap { id in if s.nodes[id]?.record == .netLabel, case let .text(t)? = s.nodes[id]?.content { t } else { nil } } } ?? []
}
private func p(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 100_000, y: y * 100_000) }
private func s(_ x: Int64, _ y: Int64) -> ScenePoint { .init(x: Double(x * 100_000), y: Double(y * 100_000)) }

@MainActor @Test func templateGridTracksPublishedOptionsAndUndoRedo() async throws {
    let (model, viewer, url, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    let originalGrid = viewer.grid, originalVisibleGrid = viewer.visibleGrid, originalSnap = viewer.snap, originalShowGrid = viewer.showGrid
    var source = try SchematicDocument.newSheet().schematic
    let root = source.drawingOrder[0]
    var options = source.nodes[root]!
    options.properties["SNAPGRIDSIZE"] = "2"; options.properties["SNAPGRIDSIZE_FRAC"] = "50000"
    options.properties["VISIBLEGRIDSIZE"] = "7"; options.properties["VISIBLEGRIDSIZE_FRAC"] = "50000"
    options.properties["SNAPGRIDON"] = "F"; options.properties["VISIBLEGRIDON"] = "F"
    try source.nodes.update(root, to: options)
    #expect(await viewer.perform([.template(source, filename: "Grid.SchDot")], label: "Template"))
    #expect(await until { viewer.grid == 250_000 && viewer.isCurrent })
    #expect(viewer.visibleGrid == 750_000 && !viewer.snap && !viewer.showGrid && viewer.controls.grid == nil)
    #expect(await viewer.save())
    let saved = try SchematicDocument(contentsOf: url).schematic
    #expect(saved.nodes[saved.drawingOrder[0]]?.properties["SNAPGRIDSIZE_FRAC"] == "50000")
    await viewer.undo()
    #expect(await until { viewer.grid == originalGrid && viewer.visibleGrid == originalVisibleGrid && viewer.snap == originalSnap && viewer.showGrid == originalShowGrid && viewer.isCurrent })
    await viewer.redo()
    #expect(await until { viewer.grid == 250_000 && viewer.isCurrent })
    #expect(viewer.visibleGrid == 750_000 && !viewer.snap && !viewer.showGrid && viewer.controls.grid == nil)
    options.properties["SNAPGRIDSIZE"] = "4"; options.properties["SNAPGRIDSIZE_FRAC"] = "0"
    options.properties["VISIBLEGRIDSIZE"] = "9"; options.properties["VISIBLEGRIDSIZE_FRAC"] = "0"
    options.properties["SNAPGRIDON"] = "T"; options.properties["VISIBLEGRIDON"] = "T"
    try source.nodes.update(root, to: options)
    #expect(await viewer.perform([.template(source, filename: "Replacement.SchDot")], label: "Replace template"))
    #expect(await until { viewer.isCurrent && viewer.grid == 400_000 && viewer.visibleGrid == 900_000 && viewer.snap && viewer.showGrid })
    #expect(viewer.controls.grid == 900_000)
    await viewer.undo()
    #expect(await until { viewer.isCurrent && viewer.grid == 250_000 && viewer.visibleGrid == 750_000 && !viewer.snap && !viewer.showGrid })
    #expect(viewer.controls.grid == nil)
    await viewer.redo()
    #expect(await until { viewer.isCurrent && viewer.grid == 400_000 && viewer.visibleGrid == 900_000 && viewer.snap && viewer.showGrid })
    #expect(viewer.controls.grid == 900_000)
    await viewer.undo()
    #expect(await until { viewer.isCurrent && viewer.grid == 250_000 && viewer.visibleGrid == 750_000 && !viewer.snap && !viewer.showGrid })
    viewer.snap = true; viewer.showGrid = true
    #expect(viewer.controls.grid == 750_000)
    viewer.tool = .netLabel
    viewer.click(.init(x: 140_000, y: 0)); await viewer.editsApplied()
    #expect(await until { viewer.isCurrent && viewer.document?.nodes.ids.contains { viewer.document?.nodes[$0]?.record == .netLabel && viewer.document?.nodes[$0]?.location.x == 250_000 } == true })
    viewer.grid = 700_000 // A user grid change draws the visible grid at it too (schematic-editing).
    #expect(viewer.visibleGrid == 700_000 && viewer.controls.grid == 700_000)
    #expect(await viewer.perform([.parameters(["Title":"Unrelated"])], label: "Parameters"))
    #expect(await until { viewer.isCurrent })
    #expect(viewer.grid == 700_000 && viewer.controls.grid == 700_000)
    #expect(await viewer.save())
    _ = await model.closeAll()
}

/// Editor-ux I6: ⌘A (the canvas's Select All) selects the parts and the wire, not what a part owns, and a part that draws only
/// its designator; a press on an unselected wire selects it and drags it; Problems lists a repeated message once.
@MainActor @Test func sheetSelectAllAndPressDragSelect() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=1|UNIQUEID=BBBBBBBB\n|RECORD=34|OWNERINDEX=5|LOCATION.X=60|TEXT=R2\n")
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.schematic)
    func id(_ record: SchematicRecord) throws -> SchematicNodeID { try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == record }) }
    let parts = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .component }, wire = try id(.wire)
    #expect(parts.count == 2)
    viewer.controls.onSelectAll?()
    #expect(viewer.selection == Set(parts + [wire]))
    viewer.select(nil)
    #expect(viewer.beginGesture(s(20, 0), tolerance: 40_000) && viewer.selection == [wire])
    viewer.cancelGesture()
    #expect(ShellPresentation.listed(["Ellipse", "Line", "Ellipse"]) == ["Ellipse", "Line"])
}

/// The sheet tab routes the shared table to its own tools: Altium's SchDoc letters (P W, P N...), the Drawing Tools,
/// Directives and Harness submenus three letters deep, no library tool; Undo, Delete and Properties reach the sheet.
@MainActor @Test func sheetTabsRouteAltiumPlaceLettersAndSubmenus() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    let context = CommandContext(model: model)
    #expect(context.editor === viewer)
    let commands = EditorCommand.all.filter { $0.isAvailable(context) }
    let place = commands.filter { $0.section == .place }
    #expect(!place.contains { ["place.Pin", "place.Line", "place.Pad"].contains($0.id) } && place.contains { $0.id == "place.Part" })
    var letters = LetterSequence()
    for (keys, tool) in [("PW", PlacementTool.wire), ("PN", .netLabel), ("PO", .powerPort), ("PR", .port), ("PC", .offSheet), ("PB", .bus), ("PU", .busEntry),
                         ("PS", .sheetSymbol), ("PA", .sheetEntry), ("PT", .text), ("PF", .textFrame), ("PDL", .line), ("PDR", .rectangle), ("PDA", .arc),
                         ("PVN", .noERC), ("PVM", .parameterSet), ("PVF", .differentialPair), ("PVL", .blanket), ("PHH", .signalHarness), ("PHC", .harnessConnector), ("PHE", .harnessEntry)] {
        var ran: EditorCommand?
        for key in keys { let (_, command) = letters.press(String(key), commands) { $0.isEnabled(context) }; ran = command ?? ran }
        ran?.run(context)
        #expect(viewer.tool == tool, "\(keys)")
        viewer.escape()
    }
    // A submenu letter opens its popup in place; Esc closes it.
    #expect(letters.press("P", commands) { _ in true }.0 == .opened("Place"))
    #expect(letters.press("D", commands) { _ in true }.0 == .opened("Drawing Tools"))
    #expect(letters.press("\u{1B}", commands) { _ in true }.0 == .closed)
    for id in ["undo", "redo", "delete", "rotate", "properties", "save", "grantSaveFolder", "units", "gridEditor"] { #expect(commands.contains { $0.id == id }, "\(id)") }
    #expect(commands.contains { $0.id == "saveCopy" })
    // Q13: Align, Rotate, Delete and Properties are the selection bar cluster's; the capsule keeps creation, history and modes.
    #expect(EditorCommand.capsule(context).map(\.id) == ["undo", "redo", "placeMenu", "multiSelect", "measure"])
}

/// I3 review: a signal harness's end handle on a pin drags keeping the pin joined (the vertex drag, not a reshape); a bus
/// entry's end handle without ⌥ drags the entry whole, along its bus.
@MainActor @Test func harnessAndBusEntryHandlesKeepTheirConnections() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=218|LOCATIONCOUNT=2|X1=10|Y1=0|X2=10|Y2=30\n|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200\n"
        + "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100\n")
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.grid = 100_000   // 1 mil, whatever grid the defaults hold
    func path(_ record: SchematicRecord) -> [SchematicPoint] {
        viewer.schematic.flatMap { s in s.drawingOrder.lazy.compactMap { id in if s.nodes[id]?.record == record, case let .path(p, _)? = s.nodes[id]?.content { p } else { nil } }.first } ?? []
    }
    func id(_ record: SchematicRecord) throws -> SchematicNodeID { try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == record }) }
    viewer.select(try id(.signalHarness))
    #expect(viewer.beginGesture(s(10, 0), tolerance: 40_000))
    viewer.endGesture(s(20, 0)); await viewer.editsApplied()
    #expect(viewer.error == nil)
    #expect(await until { path(.signalHarness) != [p(10, 0), p(10, 30)] })
    #expect(path(.signalHarness).first == p(10, 0) || path(.signalHarness).last == p(10, 0))
    viewer.select(try id(.busEntry))
    #expect(viewer.beginGesture(s(290, 110), tolerance: 40_000))
    viewer.endGesture(s(290, 130)); await viewer.editsApplied()
    #expect(await until { path(.busEntry) == [p(290, 130), p(300, 120)] })
}

/// Clicks place through `SchematicEdit` (one transaction each, the net label counting on); a part drag keeps its wire on its
/// pin, ⌥ breaks it; the moved part shows only at the pointer meanwhile; Tab edits a label; Undo, Delete and Save act on the sheet.
@MainActor @Test func sheetToolsPlaceDragEditAndSaveThroughTheSheetCommands() async throws {
    let (model, viewer, url, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    let context = CommandContext(model: model)
    // A net label by one click on the wire, the next one counted on.
    viewer.tool = .netLabel
    viewer.click(s(20, 0)); await viewer.editsApplied()
    #expect(await until { labels(viewer) == ["NetLabel1"] })
    // A wire by clicks: the diagonal click turns a right-angled corner, the right-click ends it.
    viewer.tool = .wire
    viewer.click(s(30, 0)); viewer.click(s(40, 10)); viewer.rightClick(); await viewer.editsApplied()
    #expect(await until { wires(viewer).contains { $0.contains(p(40, 0)) && $0.last == p(40, 10) } })
    try #require(EditorCommand.all.first { $0.id == "undo" }).run(context)
    #expect(await until { !wires(viewer).contains { $0.contains(p(40, 10)) } && viewer.redoCount == 1 })
    viewer.escape()
    // Dragging the part by its pin keeps the wire on the pin's hot spot; meanwhile only the preview shows it.
    #expect(viewer.beginGesture(s(5, 0), tolerance: 40_000))
    viewer.updateGesture(s(5, 10)); await viewer.previewed()
    // The canvas hides the moved records by identity (the hide mask), the scene itself unchanged.
    #expect(!viewer.hidden.isEmpty && !viewer.controls.editOverlay.isEmpty && viewer.controls.hidden == Set(viewer.hidden.map(SceneIdentity.schematic)))
    #expect(viewer.scene!.objects.contains { viewer.controls.hidden.contains($0.identity) })
    viewer.endGesture(s(5, 10)); await viewer.editsApplied()
    #expect(await until { wires(viewer).contains { $0.contains(p(10, 10)) } && viewer.hidden.isEmpty })
    // ⌥ moves it alone: no wire reaches the moved hot spot.
    #expect(viewer.beginGesture(s(5, 10), tolerance: 40_000, detached: true))
    viewer.endGesture(s(15, 20)); await viewer.editsApplied()
    #expect(await until { viewer.schematic?.nodes.ids.contains { viewer.schematic?.nodes[$0]?.record == .pin && viewer.schematic?.nodes[$0]?.location == p(10, 20) } == true })
    #expect(!wires(viewer).contains { $0.contains(p(20, 20)) })
    // Tab on the selected label edits it in the bar; Tab again commits one transaction.
    let label = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .netLabel })
    viewer.select(label)
    try #require(EditorCommand.all.first { $0.id == "properties" }).run(context)
    let draft = try #require(viewer.draft)
    draft.fields["Text"] = "VCC"
    await viewer.applyDraft()
    #expect(await until { labels(viewer) == ["VCC"] && viewer.draft == nil })
    // Save writes the sheet; it reopens with the edits.
    #expect(viewer.canSave)
    #expect(await viewer.save())
    #expect(!viewer.edited)
    let saved = try SchematicDocument(data: Data(contentsOf: url)).schematic
    #expect(saved.nodes.ids.contains { if case .text("VCC")? = saved.nodes[$0]?.content { true } else { false } })
    // Delete through the table.
    viewer.select(label)
    try #require(EditorCommand.all.first { $0.id == "delete" }).run(context)
    #expect(await until { labels(viewer).isEmpty })
}

/// I2: Save a Copy As writes the edited sheet elsewhere and keeps it unsaved; a save in one window reaches the sheet's tab in
/// another; the window's error banner shows the sheet's own error while its canvas shows.
@MainActor @Test func sheetSaveACopyKeepsEditsAndSavesReachEveryTab() async throws {
    let (model, viewer, url, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = BoardViewModel()
    await other.openDocument(url)
    let second = try #require(other.selectedTab.flatMap { other.viewers[$0] })
    viewer.tool = .netLabel
    viewer.click(s(20, 0)); await viewer.editsApplied()
    viewer.escape()
    #expect(await until { labels(viewer) == ["NetLabel1"] && second.edited })
    let context = CommandContext(model: model), command = try #require(EditorCommand.all.first { $0.id == "saveCopy" })
    #expect(command.isAvailable(context) && command.isEnabled(context))
    command.run(context)
    #expect(viewer.exportNaming && viewer.exportName == "A-copy")
    // The file itself, by its own name or through a link, is refused: Save would replace it.
    let link = folder.appending(path: "Link.SchDoc")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    for target in [url, link] { #expect(await !viewer.saveCopy(to: target) && viewer.error != nil) }
    let copy = folder.appending(path: "A-copy.SchDoc")
    #expect(await viewer.saveCopy(to: copy))
    #expect(viewer.edited && second.edited)
    func texts(_ file: URL) throws -> [String] {
        let sheet = try SchematicDocument(data: Data(contentsOf: file)).schematic
        return sheet.drawingOrder.compactMap { if sheet.nodes[$0]?.record == .netLabel, case let .text(t)? = sheet.nodes[$0]?.content { t } else { nil } }
    }
    #expect(try texts(copy) == ["NetLabel1"] && texts(url).isEmpty)
    #expect(await viewer.save())
    #expect(await until { !second.edited })
    viewer.error = "Refused"
    #expect(model.canvasError == "Refused")
    model.canvasError = nil
    #expect(viewer.error == nil)
}

/// I1: the drawn scene, the sheet edits apply to and its version are one snapshot. Right after a commit, before its scene is
/// published, a drag on what is still drawn is refused, and the reload shows no progress; once the scene arrives it starts.
@MainActor @Test func gesturesWaitForTheCommittedScene() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let part = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .component })
    // B1876: the commit's scene is held at the checkpoint, so the window between the commit and its scene is there under any
    // load (a 5 s main-actor watch for it missed it when both landed in one turn, or when the commit took longer).
    let gate = SheetDuplicateGate()
    viewer.sceneCheckpoint = { await gate.pause() }
    #expect(await viewer.perform([.move([part], dx: 0, dy: 100_000)], label: "Move"))
    #expect(await until { gate.entered })
    // The commit is known and its scene is not shown yet: a drag is refused.
    #expect(!viewer.isCurrent && !viewer.beginGesture(s(5, 1), tolerance: 40_000))
    gate.resume(); viewer.sceneCheckpoint = nil
    #expect(await until { viewer.isCurrent })
    // A canvas still drawing the previous scene (its renderer being built) refuses it too, until it draws this one.
    viewer.controls.drawnRevision = viewer.revision - 1
    #expect(!viewer.isCurrent && !viewer.beginGesture(s(5, 1), tolerance: 40_000))
    // A canvas showing the tab that has not finished its first frame (a slow first draw, a renderer that failed) too.
    viewer.controls.drawnRevision = -1
    #expect(!viewer.isCurrent && !viewer.beginGesture(s(5, 1), tolerance: 40_000))
    viewer.controls.drawnRevision = viewer.revision
    #expect(!viewer.isLoading && viewer.beginGesture(s(5, 1), tolerance: 40_000))
    viewer.cancelGesture()
}

/// I1: a pointer that never rests still sees the drag preview (a newer step does not discard the one being built), and a
/// placed wire stays drawn after its last click until its scene is shown.
@MainActor @Test func previewsFollowSustainedMotionAndPlacementsStayDrawn() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.snap = false // exact points whatever the Settings grid
    #expect(viewer.beginGesture(s(5, 0), tolerance: 40_000))
    var step = 0
    while viewer.controls.editOverlay.isEmpty, step < 2_000 { step += 1; viewer.updateGesture(s(5, step % 2 == 0 ? 10 : 20)); try await Task.sleep(for: .milliseconds(1)) }
    #expect(!viewer.controls.editOverlay.isEmpty)
    viewer.cancelGesture(); await viewer.previewed()
    viewer.tool = .wire
    viewer.click(s(30, 0)); viewer.click(s(30, 20)); await viewer.previewed()
    #expect(!viewer.controls.editOverlay.isEmpty)
    viewer.finishObject()
    #expect(!viewer.controls.editOverlay.isEmpty)
    #expect(await until { wires(viewer).contains { $0.contains(p(30, 20)) } && viewer.controls.editOverlay.isEmpty })
}

/// I1: a preview built on the sheet before a placement's scene arrived is not drawn over that scene (the placed label would
/// show twice); the object still floating is.
@MainActor @Test func previewsOfTheSheetBeforeAPlacementAreDropped() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.snap = false; viewer.tool = .netLabel
    func shown() -> [String] { viewer.controls.editOverlay.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } }
    // The scene that has the label comes with no overlay built on the sheet before it (the canvas switches both together).
    var step = 0, arrived = false, twice = false
    let publish = viewer.onPublish
    viewer.onPublish = { twice = twice || labels(viewer) == ["NetLabel1"] && shown().contains("NetLabel1"); publish?() }
    viewer.click(s(20, 0))
    // The pointer keeps moving while the label is added and its scene arrives, and after.
    while step < 3_000, !(arrived && step > 300) {
        step += 1; viewer.controls.onHover?(s(40, 10 + Int64(step % 5))); try await Task.sleep(for: .milliseconds(1))
        if !arrived, labels(viewer) == ["NetLabel1"] { await viewer.editsApplied(); arrived = true; step = 0 }
        twice = twice || arrived && shown().contains("NetLabel1")
    }
    await viewer.previewed()
    #expect(arrived && !twice && shown() == ["NetLabel2"])
}

/// The Wire tool snaps to an electrical point within 8 view points (the marker on it), over the grid; a click on another one
/// ends the wire there and the tool stops (Altium).
@MainActor @Test func wireSnapsToPinsAndEndsOnAnotherPin() async throws {
    // A second part whose pin's hot spot is at (1100 mil, 500 mil).
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=1|UNIQUEID=BBBBBBBB\n|RECORD=2|OWNERINDEX=5|LOCATION.X=100|LOCATION.Y=50|PINLENGTH=10|DESIGNATOR=1\n")
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.snap = false
    viewer.controls.ticksPerPoint = 10_000 // 1 mil per view point
    viewer.tool = .wire
    // 5 mil off pin A's hot spot: on it once the snap points are built off the main actor; 20 mil off: not.
    #expect(await until { viewer.controls.onHover?(.init(x: 1_030_000, y: 40_000)); return viewer.controls.snapMarker == ScenePoint(x: 1_000_000, y: 0) })
    viewer.controls.onHover?(.init(x: 1_000_000, y: 200_000))
    #expect(viewer.controls.snapMarker == nil)
    viewer.click(.init(x: 1_030_000, y: 40_000)); viewer.click(s(10, 50))
    #expect(viewer.tool == .wire)
    viewer.click(.init(x: 11_030_000, y: 4_980_000)); await viewer.editsApplied()
    #expect(viewer.tool == .select && viewer.controls.snapMarker == nil)
    #expect(await until { wires(viewer).contains { $0 == [p(10, 0), p(10, 50), p(110, 50)] } }, "\(wires(viewer))")
}

/// I1: a wire being placed holds the project's compile, as a gesture; finishing it, or closing the tab, releases it.
@MainActor @Test func wirePlacementsHoldTheCompile() async throws {
    let (model, viewer, _, folder) = try await openSheet(project: true)
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .wire
    viewer.click(s(30, 10))
    #expect(viewer.compilesHeld.held)
    viewer.click(s(40, 10)); viewer.finishObject()
    #expect(!viewer.compilesHeld.held)
    viewer.click(s(30, 20))
    #expect(viewer.compilesHeld.held)
    model.closeTab(try #require(model.selectedTab))
    #expect(!viewer.compilesHeld.held)
}

/// I1: a sheet read again after its session was evicted is another document, whatever its version number: edits apply to it.
@MainActor @Test func aReopenedSheetReplacesTheEditedDocument() async throws {
    let (model, viewer, url, folder) = try await openSheet(project: true)
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let session = try #require(model.projects.first?.session), before = try #require(viewer.document?.document)
    // Finish startup's compile, scene reload and warm-up before deliberately evicting an open tab.
    #expect(await until { model.projects.first?.compiled != nil })
    await model.background.wait(for: "warm-up " + session.url.path)
    await viewer.waitUntilLoaded()
    model.background.replace("eviction " + session.url.path, with: nil)
    await session.evict(keeping: [])
    #expect(await !session.isOpen(url.path))
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=25|TEXT=N|LOCATION.X=50|LOCATION.Y=0\n").write(to: url)
    viewer.load(from: session, variant: nil)
    #expect(await until { labels(viewer) == ["N"] })
    #expect(viewer.document?.document != before && viewer.document?.document == viewer.schematic?.document)
}

/// A draft from before another window's edit is refused, not written over it; a close waits for its Apply or Cancel.
@MainActor @Test func staleSheetDraftsAreRefusedAndADraftHoldsTheClose() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .netLabel
    viewer.click(s(20, 0)); await viewer.editsApplied()
    #expect(await until { labels(viewer) == ["NetLabel1"] })
    viewer.escape()
    let label = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .netLabel })
    viewer.select(label); viewer.toggleEditing()
    let draft = try #require(viewer.draft)
    draft.fields["Text"] = "VCC"
    #expect(await !model.settleSheets(model.projects.map(\.session)) && viewer.draft != nil)
    // Another window moves the label meanwhile.
    let editor = try await model.projects[0].session.sheetEditor(at: viewer.tab.path)
    _ = try await editor.apply([.move([label], dx: 0, dy: 100_000)], base: await editor.current.token)
    await viewer.applyDraft()
    #expect(draft.error != nil && viewer.draft != nil)
    #expect(await until { labels(viewer) == ["NetLabel1"] && viewer.schematic?.nodes[label]?.location == p(20, 1) })
}

/// Sheet edits run on the tab's EditQueue in arrival order; the tab stays busy until the last of two ends, and the
/// close's settle (`settleSheets`) returns only once both applied.
@MainActor @Test func sheetEditsQueueInArrivalOrderAndTheCloseWaitsForThem() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let part = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .component })
    let start = try #require(viewer.schematic?.nodes[part]?.location)
    let editor = try await model.projects[0].session.sheetEditor(at: viewer.tab.path)
    let base = await editor.current.token
    let first = SheetDuplicateGate(), second = SheetDuplicateGate()
    var started = 0
    viewer.queue.beforeEach = { started += 1; await (started == 1 ? first : second).pause() }
    // The first move is based on the opening version: run after the second, it would be refused as stale.
    let a = Task { await viewer.perform([.move([part], dx: 0, dy: 100_000)], base: base, label: "First") }
    #expect(await until { started == 1 })
    let b = Task { await viewer.perform([.move([part], dx: 0, dy: 100_000)], label: "Second") }
    #expect(await until { started == 2 })
    #expect(viewer.isMutating && !viewer.canEdit)
    let settled = Task { await model.settleSheets(model.projects.map(\.session)) }
    first.resume()
    #expect(await a.value)
    #expect(viewer.isMutating && !viewer.canEdit) // the second is still held
    second.resume()
    #expect(await settled.value)
    #expect(viewer.undoCount == 2 && !viewer.isMutating)
    #expect(await b.value)
    #expect(await until { viewer.schematic?.nodes[part]?.location == .init(x: start.x, y: start.y + 200_000) })
    viewer.queue.beforeEach = nil
}

/// Apply sent while an edit runs is queued behind it, not dropped; a second Apply finds the draft gone and does nothing.
@MainActor @Test func applyDuringARunningEditIsQueuedAndAppliesOnce() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .netLabel
    viewer.click(s(20, 0)); await viewer.editsApplied()
    #expect(await until { labels(viewer) == ["NetLabel1"] })
    viewer.escape()
    let label = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .netLabel })
    let part = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .component })
    viewer.select(label); viewer.toggleEditing()
    try #require(viewer.draft).fields["Text"] = "VCC"
    let gate = SheetDuplicateGate()
    viewer.queue.beforeEach = { await gate.pause() }
    let move = Task { await viewer.perform([.move([part], dx: 0, dy: 0)], label: "Move") }
    #expect(await until { viewer.isMutating })
    let first = Task { await viewer.applyDraft() }, second = Task { await viewer.applyDraft() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(viewer.draft != nil)
    viewer.queue.beforeEach = nil
    gate.resume()
    #expect(await move.value)
    await first.value; await second.value
    #expect(viewer.draft == nil)
    #expect(await until { labels(viewer) == ["VCC"] })
    #expect(viewer.undoCount == 2) // place, edit properties: once (the held move changes nothing, so the draft is not stale)
}

/// A wire placed on from another's end shows the merged wire alone; a wire's corner handle drags the wire meeting it there;
/// Tab with nothing clicked edits a default object (a part has none); a sheet symbol's file name and a part's designator are
/// their own objects; the grid starts from Settings.
@MainActor @Test func sheetCornersPlacementDraftsTextsAndGrid() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let first = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .wire })
    viewer.tool = .wire
    viewer.click(s(30, 0)); viewer.click(s(30, 10)); viewer.rightClick(); await viewer.editsApplied()
    #expect(await until { wires(viewer).count == 2 })
    let second = try #require(viewer.schematic?.drawingOrder.last { viewer.schematic?.nodes[$0]?.record == .wire })
    // On from its end (alike, collinear: they merge) the second wire is hidden while the merged one floats.
    viewer.click(s(30, 10)); viewer.controls.onHover?(s(30, 20)); await viewer.previewed()
    #expect(viewer.hidden == [second])
    viewer.controls.onHover?(s(40, 10)); await viewer.previewed()
    #expect(viewer.hidden.isEmpty)
    viewer.escape(); viewer.select(first)
    #expect(viewer.beginGesture(s(30, 0), tolerance: 40_000))
    // The corner keeps its angles: the run from the pin moves up with a stub back to it, the free vertical one goes along.
    viewer.endGesture(s(30, 5)); await viewer.editsApplied()
    #expect(await until { Set(wires(viewer)) == [[p(10, 0), p(10, 5), p(30, 5)], [p(30, 5), p(30, 15)]] }, "\(wires(viewer))")
    viewer.tool = .sheetSymbol; viewer.toggleEditing()
    #expect(viewer.draft != nil)
    viewer.cancelEditing(); viewer.tool = .part
    #expect(!viewer.canToggleEditing) // no SchLib tab shows a symbol
    viewer.tool = .sheetSymbol
    viewer.click(s(50, 0)); viewer.click(s(80, -20)); await viewer.editsApplied()
    let sheet = try #require(await until { viewer.schematic?.nodes.ids.contains { viewer.schematic?.nodes[$0]?.record == .sheetFileName } == true } ? viewer.schematic : nil)
    let file = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .sheetFileName })
    let designator = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .designator })
    #expect(SchematicPicker.owner(of: file, in: sheet) == file && SchematicPicker.owner(of: designator, in: sheet) == designator)
    let settings = TestSettings(), defaults = settings.defaults
    defer { withExtendedLifetime(settings) {} }
    defaults.set(50.0, forKey: EditorSettings.gridKey(.mil))
    #expect(SheetViewer(tab: viewer.tab, defaults: defaults).grid == 500_000)
}

/// Editor-ux D6 (QM-U1): on a sheet, Tab while placing a polygon types its vertices; Done places it as typed and the tool stays.
@MainActor @Test func sheetTabWhilePlacingPlacesTypedVertices() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    func polygons() -> [[SchematicPoint]] {
        guard let sheet = viewer.schematic else { return [] }
        return sheet.drawingOrder.compactMap { id in
            guard let node = sheet.nodes[id], node.record == .polygon, case let .path(points, _) = node.content else { return nil }
            return points
        }
    }
    viewer.tool = .polygon; viewer.toggleEditing()
    let draft = try #require(viewer.draft)
    #expect(draft.properties.first { $0.key == "Vertices" }?.editable == true)
    draft.fields["Vertices"] = "0, 0; 100, 0; 100, 50 mil"
    await viewer.applyDraft(); await viewer.editsApplied()
    #expect(await until { polygons() == [[p(0, 0), p(10, 0), p(10, 5)]] }, "\(polygons())")
    #expect(viewer.draft == nil && viewer.tool == .polygon && !viewer.placing.inProgress)
}

/// DF-1370: an Undo sent while a typed-shape draft applies is dropped (as before the queue), not run before the placement.
@MainActor @Test func undoDuringATypedDraftApplyIsDropped() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let part = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .component })
    #expect(await viewer.perform([.move([part], dx: 0, dy: 100_000)], label: "Move"))
    #expect(await until { viewer.isCurrent && viewer.undoCount == 1 })
    viewer.tool = .polygon; viewer.toggleEditing()
    let draft = try #require(viewer.draft)
    draft.fields["Vertices"] = "0, 0; 100, 0; 100, 50 mil"
    let applying = Task { await viewer.applyDraft() }
    await Task.yield() // the Apply enqueues first, with the draft still set; the Undo then arrives during it
    await viewer.undo(); await applying.value; await viewer.editsApplied()
    #expect(await until { viewer.isCurrent && viewer.undoCount == 2 }, "\(viewer.undoCount)")
}

/// Review 2: a project's sheet tab keeps a draft open through a close; Tab before any click shows the default object without a
/// pointer (touch) and a field that does not parse keeps that preview; a part's Tab edits its designator, which counts on; a
/// parameter set's net class is edited with it, before placing and once placed; a sheet symbol's corner handle resizes it.
@MainActor @Test func sheetDraftsCloseClassesPartsAndBoxHandles() async throws {
    let (model, viewer, url, folder) = try await openSheet(project: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tab = viewer.tab
    viewer.tool = .port; viewer.toggleEditing(); await viewer.previewed()
    let port = try #require(viewer.draft)
    #expect(!viewer.controls.editOverlay.isEmpty)
    #expect(model.closeTab(tab) == nil && model.tabs.contains(tab) && viewer.error != nil)
    port.fields["Width"] = "300"; await viewer.previewed(); let shown = viewer.controls.editRevision
    port.fields["Width"] = "-"; await viewer.previewed()
    #expect(viewer.controls.editRevision == shown)
    viewer.cancelEditing()
    // P P with Tab: the designator, placed as typed; a 2-part symbol places Part A, B, A and counts on only on the wrap (Altium).
    let library = try SchematicLibrary(data: LibraryFixture.schematic(unknown: false)).symbol(named: "Symbol", preservingRoot: true)
    let item = EditableLibraryItem(name: library.name, storage: library.name, schematic: library.schematic, fonts: library.fonts, problems: [])
    viewer.symbol = PlacingPart(item: item, library: "L.SchLib")
    viewer.tool = .part; viewer.toggleEditing()
    let part = try #require(viewer.draft)
    part.fields["Text"] = "R5"; await viewer.applyDraft()
    viewer.click(s(60, 0)); viewer.click(s(60, 40)); viewer.click(s(60, 80)); await viewer.editsApplied()
    #expect(viewer.symbol?.part == 2)
    func texts(_ record: SchematicRecord) -> [String] { viewer.schematic.map { s in s.drawingOrder.compactMap { if s.nodes[$0]?.record == record, case let .text(t)? = s.nodes[$0]?.content { t } else { nil } } } ?? [] }
    func placedParts() -> [String] { viewer.schematic.map { SchematicObjects($0).components.filter { $0.sourceLibrary == "L.SchLib" }.map(\.designator).sorted() } ?? [] }
    #expect(await until { placedParts() == ["R5A", "R5B", "R6A"] }, "\(placedParts())")
    // P V M with Tab: its net class; Tab on the placed set changes it in the same transaction.
    viewer.tool = .parameterSet; viewer.toggleEditing()
    let directiveDraft = try #require(viewer.draft)
    directiveDraft.fields["Net class"] = "SIG"
    directiveDraft.parameterRows.append(.init(name: "Custom", value: "kept", visible: true))
    await viewer.previewed()
    #expect(viewer.controls.editOverlay.contains { if case let .text(t) = $0.geometry { t.text == "kept" } else { false } })
    await viewer.applyDraft()
    #if DEBUG
    await viewer.debugPlace("hover 200,0")
    #endif
    await viewer.previewed()
    #expect(viewer.controls.editOverlay.contains { if case let .text(t) = $0.geometry { t.text == "kept" } else { false } })
    viewer.click(s(20, 0)); await viewer.editsApplied()
    #expect(await until { texts(.parameter).contains("SIG") })
    #expect(await until { texts(.parameter).contains("kept") })
    #expect(await viewer.save())
    let savedDirective = try SchematicDocument(contentsOf: url).schematic
    let custom = try #require(savedDirective.nodes.ids.first { savedDirective.nodes[$0]?.properties["NAME"] == "Custom" })
    #expect(savedDirective.nodes[custom]?.content == .text("kept") && savedDirective.nodes[custom]?.hidden == false)
    await viewer.undo()
    #expect(await until { !texts(.parameter).contains("kept") })
    await viewer.redo()
    #expect(await until { texts(.parameter).contains("kept") })
    viewer.escape()
    let set = try #require(viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .parameterSet })
    viewer.select(set); viewer.toggleEditing()
    try #require(viewer.draft).fields["Net class"] = "PWR"; await viewer.applyDraft()
    #expect(await until { texts(.parameter).contains("PWR") && !texts(.parameter).contains("SIG") })
    // A sheet symbol's top-right handle resizes it, kept from its top-left corner.
    viewer.tool = .sheetSymbol
    viewer.click(s(50, -40)); viewer.click(s(80, -60)); await viewer.editsApplied()
    let box = try #require(await until { viewer.schematic?.nodes.ids.contains { viewer.schematic?.nodes[$0]?.record == .sheetSymbol } == true }
                           ? viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == .sheetSymbol } : nil)
    viewer.escape(); viewer.select(box)
    #expect(viewer.beginGesture(s(80, -40), tolerance: 40_000))
    viewer.endGesture(s(90, -30)); await viewer.editsApplied()
    #expect(await until { viewer.schematic?.nodes[box]?.location == p(50, -30) && viewer.schematic?.nodes[box]?.content == .rectangle(p(90, -60)) })
    viewer.cancelEditing()
    #expect(model.closeTab(tab) == nil && !model.tabs.contains(tab))
}

/// Review 3: Tab after a box's first click previews the draft's default box, not a collapsed one; a sheet entry is picked,
/// edited, deleted and restored on its own; resizing its box shows it at its new place; a net class edit previews its parameter.
@MainActor @Test func sheetEntriesResizedBoxesClassPreviewsAndPartialTab() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    func record(_ r: SchematicRecord) -> SchematicNodeID? { viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == r } }
    viewer.tool = .sheetSymbol
    viewer.click(s(50, 0)); viewer.toggleEditing(); await viewer.previewed()
    var shown = SceneBounds.empty
    for object in viewer.controls.editOverlay { if case .text = object.geometry {} else { object.geometry.boundsCorners.forEach { shown.include($0) } } }
    #expect(viewer.draft != nil && shown.width >= 3 * viewer.grid && shown.height >= viewer.grid, "\(shown)")
    viewer.cancelEditing(); viewer.escape()
    viewer.tool = .sheetSymbol
    viewer.click(s(50, 0)); viewer.click(s(80, -20)); await viewer.editsApplied()
    viewer.tool = .sheetEntry; viewer.click(s(50, -10)); await viewer.editsApplied()
    #expect(await until { record(.sheetEntry).map { id in viewer.scene?.objects.contains { $0.identity.schematic == id } == true } == true })
    viewer.escape()
    let entry = try #require(record(.sheetEntry)), box = try #require(record(.sheetSymbol))
    var at = SceneBounds.empty
    for object in viewer.scene!.objects where object.identity.schematic == entry { object.geometry.boundsCorners.forEach { at.include($0) } }
    #expect(SchematicPicker.candidates(viewer.scene!, sheet: viewer.schematic!, at: at.center, tolerance: 40_000).first == entry)
    viewer.select(entry)
    viewer.toggleEditing(); try #require(viewer.draft).fields["Name"] = "IN"; await viewer.applyDraft()
    #expect(await until { viewer.schematic?.nodes[entry]?.properties["NAME"] == "IN" })
    await viewer.deleteSelection()
    #expect(await until { record(.sheetEntry) == nil && record(.sheetSymbol) == box })
    await viewer.undo()
    #expect(await until { record(.sheetEntry) == entry })
    // The top-right handle raises the box's top: the entry, kept at its distance from the top, is redrawn moved.
    viewer.select(box)
    #expect(viewer.beginGesture(s(80, 0), tolerance: 40_000))
    viewer.updateGesture(s(90, 10)); await viewer.previewed()
    #expect(viewer.hidden.contains(entry) && viewer.controls.editOverlay.contains { $0.identity.schematic == entry })
    viewer.cancelGesture()
    // A placed set's net class: the edited ClassName parameter is previewed, Esc restores it.
    viewer.tool = .parameterSet; viewer.toggleEditing()
    try #require(viewer.draft).fields["Net class"] = "SIG"; await viewer.applyDraft()
    viewer.click(s(20, 0)); await viewer.editsApplied()
    #expect(await until { record(.parameter) != nil })
    viewer.escape()
    let set = try #require(record(.parameterSet)), parameter = try #require(record(.parameter))
    viewer.select(set); viewer.toggleEditing()
    try #require(viewer.draft).fields["Net class"] = "PWR"; await viewer.previewed()
    #expect(viewer.hidden.contains(parameter))
    viewer.escape()
    #expect(viewer.hidden.isEmpty && viewer.draft == nil)
}

/// DF-135: a selected sheet entry drags along its symbol's edge: the preview hides it and draws it moved (only the slide along
/// the side counts), the release commits one "Drag" that one undo reverts, and a drag past the box's middle puts it on the right side.
@MainActor @Test func aSelectedSheetEntryDragsAlongItsSymbolsEdge() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    func record(_ r: SchematicRecord) -> SchematicNodeID? { viewer.schematic?.drawingOrder.first { viewer.schematic?.nodes[$0]?.record == r } }
    func point() -> SchematicPoint? { viewer.schematic.flatMap { SchematicObjects($0).sheetSymbols.first?.entries.first?.location } }
    viewer.tool = .sheetSymbol
    viewer.click(s(50, 0)); viewer.click(s(80, -20)); await viewer.editsApplied()
    viewer.tool = .sheetEntry; viewer.click(s(50, -10)); await viewer.editsApplied()
    #expect(await until { record(.sheetEntry).map { id in viewer.scene?.objects.contains { $0.identity.schematic == id } == true } == true })
    viewer.escape()
    let entry = try #require(record(.sheetEntry))
    var at = SceneBounds.empty
    for object in viewer.scene!.objects where object.identity.schematic == entry { object.geometry.boundsCorners.forEach { at.include($0) } }
    viewer.select(entry)
    let grab = ScenePoint(x: (at.center.x / 100_000).rounded() * 100_000, y: (at.center.y / 100_000).rounded() * 100_000)
    #expect(viewer.beginGesture(grab, tolerance: 40_000))
    viewer.updateGesture(.init(x: grab.x + 200_000, y: grab.y - 500_000)); await viewer.previewed()
    #expect(viewer.hidden.contains(entry) && viewer.controls.editOverlay.contains { $0.identity.schematic == entry } && point() == p(50, -10))
    viewer.endGesture(.init(x: grab.x + 200_000, y: grab.y - 500_000)); await viewer.editsApplied()
    #expect(await until { point() == p(50, -15) })
    await viewer.undo()
    #expect(await until { point() == p(50, -10) })
    #expect(viewer.beginGesture(grab, tolerance: 40_000))
    viewer.endGesture(.init(x: grab.x + 2_500_000, y: grab.y)); await viewer.editsApplied()
    #expect(await until { point() == p(80, -10) && viewer.schematic?.nodes[entry]?.properties["SIDE"] == "1" })
}

/// DF-135: two selected lone entries (left side at 50,-10 wired from 30,-10, top side at 65,0) dragged by 2,-5 each slide along
/// their own edge (`Schematic.dragSteps`), the wire following: the preview draws both moved, the release commits one drag that
/// one undo reverts.
@MainActor @Test func selectedLoneEntriesDragAlongTheirOwnEdges() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    func points() -> [SchematicPoint] { viewer.schematic.map { SchematicObjects($0).sheetSymbols.first?.entries.map(\.location) ?? [] } ?? [] }
    func bounds(_ id: SchematicNodeID, _ objects: [PCBSceneObject]) -> SceneBounds {
        var b = SceneBounds.empty; for o in objects where o.identity.schematic == id { o.geometry.boundsCorners.forEach { b.include($0) } }; return b
    }
    viewer.tool = .wire
    viewer.click(s(30, -10)); viewer.click(s(50, -10)); viewer.finishObject(); await viewer.editsApplied()
    #expect(await until { wires(viewer).last == [p(30, -10), p(50, -10)] }, "\(wires(viewer))")
    viewer.tool = .sheetSymbol
    viewer.click(s(50, 0)); viewer.click(s(80, -20)); await viewer.editsApplied()
    viewer.tool = .sheetEntry; viewer.click(s(50, -10)); await viewer.editsApplied()
    viewer.click(s(65, 0)); await viewer.editsApplied()
    #expect(await until { points() == [p(50, -10), p(65, 0)] })
    viewer.escape()
    let entries = try #require(viewer.schematic.map { s in s.drawingOrder.filter { s.nodes[$0]?.record == .sheetEntry } })
    #expect(await until { entries.allSatisfy { id in viewer.scene?.objects.contains { $0.identity.schematic == id } == true } })
    let shown = entries.map { bounds($0, viewer.scene!.objects) }
    viewer.selection = Set(entries)
    let grab = ScenePoint(x: (shown[0].center.x / 100_000).rounded() * 100_000, y: (shown[0].center.y / 100_000).rounded() * 100_000)
    #expect(viewer.beginGesture(grab, tolerance: 40_000))
    viewer.updateGesture(.init(x: grab.x + 200_000, y: grab.y - 500_000)); await viewer.previewed()
    let drawn = entries.map { bounds($0, viewer.controls.editOverlay) }
    #expect(entries.allSatisfy(viewer.hidden.contains))
    #expect(abs(drawn[0].center.y - shown[0].center.y + 500_000) < 1 && abs(drawn[0].center.x - shown[0].center.x) < 1)
    #expect(abs(drawn[1].center.x - shown[1].center.x - 200_000) < 1 && abs(drawn[1].center.y - shown[1].center.y) < 1)
    viewer.endGesture(.init(x: grab.x + 200_000, y: grab.y - 500_000)); await viewer.editsApplied()
    #expect(await until { points() == [p(50, -15), p(67, 0)] && wires(viewer).last?.contains(p(50, -15)) == true }, "\(wires(viewer))")
    await viewer.undo()
    #expect(await until { points() == [p(50, -10), p(65, 0)] && wires(viewer).last == [p(30, -10), p(50, -10)] })
}

/// I6: a port floats under the pointer from the tool's start at its default width, as a one-click object does (the crosshair
/// without a glyph), and Space turns it; then it takes two clicks: its end, then its length along the pointer (Tab shows the
/// width read-only), leftwards or downwards too, X and Y keep it upright, and saves so (style too); a wire's crosshair shows
/// its glyph.
@MainActor @Test func portsTakeTwoClicksAndToolsFloatFromTheirStart() async throws {
    let (model, viewer, url, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    func ports() -> [SchematicNode] { viewer.schematic.map { s in s.drawingOrder.compactMap { s.nodes[$0] }.filter { $0.record == .port } } ?? [] }
    func port(_ n: SchematicNode?) -> (width: Int64, style: Int)? { if case let .port(_, w, _, style)? = n?.content { (w, style) } else { nil } }
    func widthEditable() -> Bool? { viewer.draft?.properties.first { $0.key == "Width" }?.editable }
    viewer.grid = 100_000
    viewer.controls.cursor = s(20, 40)
    viewer.tool = .port; await viewer.previewed()
    var shown = SceneBounds.empty
    for object in viewer.controls.editOverlay { if case .text = object.geometry {} else { object.geometry.boundsCorners.forEach { shown.include($0) } } }
    #expect(viewer.controls.placing && viewer.controls.glyph == nil && abs(shown.minX - 2_000_000) < 10_000 && abs(shown.width - 5_000_000) < 20_000, "\(shown)")
    viewer.toggleEditing()
    #expect(widthEditable() == true)
    viewer.cancelEditing()
    viewer.click(s(20, 40)); viewer.controls.onHover?(s(50, 45)); await viewer.previewed()
    #expect(!viewer.controls.editOverlay.isEmpty && ports().isEmpty)
    viewer.toggleEditing()
    #expect(widthEditable() == false)
    viewer.cancelEditing()
    viewer.click(s(50, 45)); await viewer.editsApplied()
    #expect(await until { ports().count == 1 })
    #expect(ports().first?.location == p(20, 40) && port(ports().first)?.width == 3_000_000)
    viewer.click(s(20, 60)); viewer.click(s(0, 60)); await viewer.editsApplied()
    #expect(await until { ports().count == 2 })
    #expect(ports().last?.location == p(0, 60) && port(ports().last)?.width == 2_000_000)
    // Space turns it upright: its top end is stored, whichever way the pointer went.
    viewer.turnPlacement(quarterTurns: 1)
    viewer.click(s(70, 40)); viewer.click(s(70, 10)); await viewer.editsApplied()
    viewer.click(s(90, 10)); viewer.click(s(90, 30)); await viewer.editsApplied()
    // X and Y (Y is X and a half turn) keep the two-ended upright port upright, its anchor at the click.
    viewer.turnPlacement(flip: true); viewer.turnPlacement(quarterTurns: 2, flip: true)
    viewer.click(s(110, 40)); viewer.click(s(110, 20)); await viewer.editsApplied()
    #expect(await until { ports().count == 5 })
    let upright = ports().suffix(3).map { ($0.location, port($0)?.width, port($0).map { $0.style >= 4 }) }
    #expect(upright.map(\.0) == [p(70, 40), p(90, 30), p(110, 40)] && upright.map(\.1) == [3_000_000, 2_000_000, 2_000_000] && upright.allSatisfy { $0.2 == true })
    #expect(await viewer.save())
    let saved = try SchematicDocument(data: Data(contentsOf: url)).schematic
    let reopened = saved.drawingOrder.compactMap { saved.nodes[$0] }.filter { $0.record == .port }
    #expect(reopened.map(\.location) == ports().map(\.location) && reopened.map { port($0)?.width } == ports().map { port($0)?.width }
            && reopened.map { port($0)?.style } == ports().map { port($0)?.style })
    viewer.tool = .wire
    #expect(viewer.controls.glyph == "sw.wire")
    viewer.escape()
    #expect(!viewer.controls.placing && viewer.controls.glyph == nil)
}

@Suite(.serialized) @MainActor struct SheetClipboardTests {
    @Test func sceneGateReleasesAllReloadsAndStaysOpen() async throws {
        let gate = SheetDuplicateGate()
        defer { gate.resume() }
        var resumed = 0
        let first = Task { await gate.pause(); resumed += 1 }
        try #require(await until { gate.entered })
        gate.entered = false
        let second = Task { await gate.pause(); resumed += 1 }
        try #require(await until { gate.entered })
        gate.resume()
        try #require(await until { resumed == 2 })
        await first.value; await second.value
        await gate.pause()
        #expect(resumed == 2)
    }

    @Test(.isolatedSettings) func pasteAndDuplicateUseTheCurrentGridWithoutChangingCopiedGeometry() async throws {
        let (model, viewer, url, folder) = try await openSheet(sheetOptions: "")
        defer { SheetViewer.clipboard = nil; try? FileManager.default.removeItem(at: folder) }
        #expect(viewer.grid == 1_000_000 && viewer.visibleGrid == 1_000_000 && viewer.snap)
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        for duplicate in [false, true] {
            await viewer.copySelection(duplicate: duplicate)
            if !duplicate { viewer.pasteSelection(); await viewer.clipboardApplied() }
            viewer.controls.onHover?(.init(x: 4_400_000, y: -5_500_000)); await viewer.previewed()
            viewer.click(.init(x: 4_400_000, y: -5_500_000)); await viewer.editsApplied()
            #expect(await until { viewer.isCurrent && viewer.undoCount == 1 })
            let sheet = try #require(viewer.document)
            let added = try #require(sheet.drawingOrder.last { sheet.nodes[$0]?.record == .component })
            #expect(sheet.nodes[added]?.location == .init(x: 4_000_000, y: -6_000_000))
            let pin = try #require(sheet.all(SchematicPin.init).first { $0.owner == added })
            #expect(pin.length == 1_000_000 && pin.hotspot == .init(x: 5_000_000, y: -6_000_000))
            #expect(await viewer.save())
            #expect(try SchematicObjects(SchematicDocument(contentsOf: url).schematic).components.count == 2)
            await viewer.undo(); #expect(await until { viewer.isCurrent && viewer.undoCount == 0 })
            viewer.select(part)
        }
        #expect(await viewer.save())
        #expect(await model.closeAll())
    }

    @Test(arguments: [false, true]) func duplicateAwaitRespectsEscapeAndClose(close: Bool) async throws {
        let (model, viewer, _, folder) = try await openSheet()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = SheetDuplicateGate()
        viewer.duplicateCheckpoint = { await gate.pause() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        let duplicate = Task { await viewer.copySelection(duplicate: true) }
        #expect(await until { gate.entered })
        if close {
            let tab = try #require(model.selectedTab)
            await model.closeTab(tab)?.value
            #expect(!model.tabs.contains(tab))
        } else { viewer.escape() }
        gate.resume(); await duplicate.value; await viewer.previewed(); await viewer.compilesHeld.task?.value
        #expect(viewer.pasted == nil && !viewer.controls.placing && viewer.controls.editOverlay.isEmpty)
        #expect(!viewer.compilesHeld.held && viewer.undoCount == 0 && !viewer.edited)
        if !close { #expect(await model.closeAll()) }
    }

    @Test(arguments: [false, true]) func pasteWaitsForDelayedCrossDocumentCopyAndCut(cut: Bool) async throws {
        let (model, viewer, _, folder) = try await openSheet()
        let (otherModel, other, _, otherFolder) = try await openSheet()
        defer {
            SheetViewer.clipboard = nil
            try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder)
        }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.clipboardCheckpoint = { await gate.pause() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        if cut { viewer.controls.onCut?() } else { viewer.controls.onCopy?() }
        #expect(await until { gate.entered })
        #expect(other.canPaste)
        other.controls.onPaste?()
        #expect(other.pasted == nil)
        gate.resume(); await other.clipboardApplied(); await other.previewed()
        #expect(other.pasted?.fragment.nodes.count == 3)
        #expect(viewer.undoCount == (cut ? 1 : 0))
        other.escape()
        if cut { await viewer.undo(); #expect(await until { viewer.isCurrent && viewer.undoCount == 0 }) }
        #expect(await model.closeAll()); #expect(await otherModel.closeAll())
    }

    @Test func newerCrossDocumentCopyFollowsPausedOlderCut() async throws {
        let (model, viewer, _, folder) = try await openSheet()
        let (otherModel, other, _, otherFolder) = try await openSheet(extra: "|RECORD=25|TEXT=Newer clipboard selection\n")
        defer {
            SheetViewer.clipboard = nil
            try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder)
        }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.clipboardCheckpoint = { await gate.pause() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        let label = try #require(other.document?.drawingOrder.first { other.document?.nodes[$0]?.record == .netLabel })
        let otherCount = try #require(other.document).nodes.count
        viewer.select(part); viewer.controls.onCut?()
        #expect(await until { gate.entered })
        other.select(label); other.controls.onCopy?(); other.controls.onPaste?()
        #expect(SheetViewer.clipboard == nil && other.pasted == nil)
        gate.resume(); await other.clipboardApplied(); await other.previewed()
        let copied = try #require(SheetViewer.clipboard).fragment
        #expect(copied.nodes.count == 1 && copied.nodes[copied.drawingOrder[0]]?.content == .text("Newer clipboard selection"))
        #expect(other.pasted?.fragment.nodes.count == 1)
        #expect(await until { viewer.isCurrent })
        #expect(viewer.undoCount == 1 && viewer.document?.nodes[part] == nil)
        #expect(other.undoCount == 0 && other.document?.nodes.count == otherCount && other.document?.nodes[label]?.content == .text("Newer clipboard selection"))
        other.escape(); await viewer.undo()
        #expect(await until { viewer.isCurrent && viewer.undoCount == 0 })
        #expect(await model.closeAll()); #expect(await otherModel.closeAll())
    }

    @Test(arguments: [false, true]) func queuedPasteRespectsEscapeAndClose(close: Bool) async throws {
        let (model, viewer, _, folder) = try await openSheet()
        let (otherModel, other, _, otherFolder) = try await openSheet()
        defer {
            SheetViewer.clipboard = nil
            try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder)
        }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.clipboardCheckpoint = { await gate.pause() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part); viewer.controls.onCopy?()
        #expect(await until { gate.entered })
        other.controls.onPaste?()
        if close {
            await otherModel.closeTab(try #require(otherModel.selectedTab))?.value
        } else { other.escape() }
        gate.resume(); await other.clipboardApplied(); await other.previewed()
        #expect(other.pasted == nil && other.controls.editOverlay.isEmpty && other.undoCount == 0)
        #expect(await model.closeAll())
        if !close { #expect(await otherModel.closeAll()) }
    }

    @Test func undrawnPasteDoesNotBlockAnotherDocumentsCopy() async throws {
        let (model, viewer, _, folder) = try await openSheet()
        let (otherModel, other, _, otherFolder) = try await openSheet(extra: "|RECORD=25|TEXT=Later copy\n")
        defer {
            SheetViewer.clipboard = nil
            try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder)
        }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.sceneCheckpoint = { await gate.pause() }
        viewer.controls.drawnRevision = viewer.revision
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part); viewer.controls.onCut?()
        #expect(await until { gate.entered && viewer.undoCount == 1 })
        await viewer.clipboardApplied()
        viewer.controls.onPaste?()
        gate.resume()
        #expect(await until { viewer.document?.nodes[part] == nil })
        #expect(!viewer.isCurrent && viewer.pasted == nil)
        let label = try #require(other.document?.drawingOrder.first { other.document?.nodes[$0]?.record == .netLabel })
        other.select(label)
        var copied = false
        let copy = Task { await other.copySelection(); copied = true }
        for _ in 0..<50 where !copied { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(copied && !viewer.isCurrent && viewer.pasted == nil)
        if copied {
            let fragment = try #require(SheetViewer.clipboard).fragment
            #expect(fragment.nodes.count == 1 && fragment.nodes[fragment.drawingOrder[0]]?.content == .text("Later copy"))
        }
        viewer.controls.drawnRevision = viewer.revision
        await copy.value; await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted?.fragment.nodes.count == 3)
        viewer.escape(); viewer.sceneCheckpoint = nil
        await viewer.undo()
        #expect(await until { viewer.undoCount == 0 })
        #expect(await model.closeAll()); #expect(await otherModel.closeAll())
    }

    @Test(arguments: ["paste", "escape", "close", "timeout"]) func sameSheetCutPasteWaitsForPublishedAndDrawnCanvas(action: String) async throws {
        let (model, viewer, _, folder) = try await openSheet()
        defer { SheetViewer.clipboard = nil; try? FileManager.default.removeItem(at: folder) }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.sceneCheckpoint = { await gate.pause() }
        viewer.controls.drawnRevision = viewer.revision
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        viewer.controls.onCut?()
        #expect(await until { gate.entered && viewer.undoCount == 1 })
        await viewer.clipboardApplied()
        #expect(viewer.canPaste)
        viewer.controls.onPaste?()
        #expect(viewer.pasted == nil)
        gate.resume()
        #expect(await until { viewer.document?.nodes[part] == nil })
        #expect(!viewer.isCurrent && viewer.pasted == nil)
        if action == "escape" { viewer.escape() }
        if action == "close" {
            viewer.sceneCheckpoint = nil
            let tab = try #require(model.selectedTab)
            let closing = try #require(model.closeTab(tab))
            #expect(await until { model.closePrompt != nil })
            model.closePrompt?.finish(.discard); model.closePrompt = nil
            await closing.value
            #expect(model.tabs.isEmpty)
        }
        if action == "timeout" {
            await viewer.clipboardApplied()
            #expect(viewer.pasted == nil && viewer.error?.contains("Paste timed out") == true)
            #expect(viewer.undoCount == 1 && viewer.document?.nodes[part] == nil)
        }
        viewer.controls.drawnRevision = viewer.revision
        if action == "timeout" { viewer.controls.onPaste?() }
        await viewer.clipboardApplied(); await viewer.previewed()
        #expect((viewer.pasted != nil) == (action == "paste" || action == "timeout"))
        if action == "timeout" { #expect(viewer.error == nil && viewer.undoCount == 1) }
        if action != "close" {
            viewer.escape(); viewer.sceneCheckpoint = nil
            await viewer.undo()
            #expect(await until { viewer.undoCount == 0 })
            #expect(await model.closeAll())
        }
    }

    @Test(arguments: [false, true]) func immediateCopyPasteUsesTheNewSelection(cut: Bool) async throws {
        let (model, viewer, _, folder) = try await openSheet()
        defer { SheetViewer.clipboard = nil; try? FileManager.default.removeItem(at: folder) }
        SheetViewer.clipboard = nil
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        if cut { viewer.controls.onCut?() } else { viewer.controls.onCopy?() }
        viewer.controls.onPaste?()
        await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted?.fragment.nodes.count == 3 && viewer.undoCount == (cut ? 1 : 0))
        viewer.escape()
        if cut { await viewer.undo(); #expect(await until { viewer.isCurrent && viewer.undoCount == 0 }) }
        #expect(await model.closeAll())
    }

    /// An Undo sent while a Cut's delete is on the sheet's queue runs after it, not dropped.
    @Test func undoDuringACutRunsAfterIt() async throws {
        let (model, viewer, _, folder) = try await openSheet()
        defer { SheetViewer.clipboard = nil; withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
        SheetViewer.clipboard = nil
        let gate = SheetDuplicateGate()
        viewer.queue.beforeEach = { await gate.pause() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part); viewer.controls.onCut?()
        #expect(await until { gate.entered && viewer.isMutating })
        let undo = Task { await viewer.undo() }
        #expect(await until { viewer.queue.running == 2 })
        gate.resume()
        await viewer.clipboardApplied(); await undo.value
        #expect(SheetViewer.clipboard != nil && viewer.undoCount == 0 && viewer.redoCount == 1 && !viewer.isMutating)
        #expect(await until { viewer.isCurrent && viewer.document?.nodes[part] != nil })
        viewer.queue.beforeEach = nil
    }

    #if os(macOS)
    /// B1890: the item Copy writes lists Swiftium's payload, then PNG, then PDF (`SheetViewer.pasteboardOrder`; the app's
    /// `SheetViewer.write(_:to:)` declares the types in it), so `NSImage(pasteboard:)` (what Chromium-based apps such as
    /// OnlyOffice read, then rasterize at the image's point size) takes the PNG at its pixel size, not the PDF at 72 dpi;
    /// the PDF stays readable by type. A private pasteboard, written as the app's writer does: the user's clipboard is untouched.
    @Test @MainActor func copyWritesPNGBeforePDFSoImageReadersGetFullPixels() throws {
        let page = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 144, height: 72)
        let pdf = try #require(CGDataConsumer(data: page).flatMap { CGContext(consumer: $0, mediaBox: &box, nil) })
        pdf.beginPDFPage(nil); pdf.stroke(box.insetBy(dx: 4, dy: 4)); pdf.endPDFPage(); pdf.closePDF()
        let bitmap = try #require(CGContext(data: nil, width: 600, height: 300, bitsPerComponent: 8, bytesPerRow: 2400, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let encoded = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, bitmap, nil)
        #expect(CGImageDestinationFinalize(destination))
        let board = NSPasteboard(name: .init("swiftium.test.\(UUID().uuidString)")); defer { board.releaseGlobally() }
        #expect(SheetViewer.pasteboardOrder == [SchematicSelection.pasteboardType, "public.png", "com.adobe.pdf"])
        let items = [SchematicSelection.pasteboardType: Data([1]), "com.adobe.pdf": page as Data, "public.png": encoded as Data]
        let types = SheetViewer.pasteboardOrder.map { NSPasteboard.PasteboardType($0) }
        board.declareTypes(types, owner: nil)
        for t in types { _ = board.setData(items[t.rawValue], forType: t) }
        let image = try #require(NSImage(pasteboard: board))
        #expect(image.size == CGSize(width: 600, height: 300) && board.data(forType: .pdf) == page as Data, "\(image.size)")
    }
    #endif

    /// DF-60: Copy and Cut write Swiftium's payload to the system pasteboard; Paste takes it when another process wrote last.
    @Test func systemPasteboardCarriesCopiesBetweenProcesses() async throws {
        let (model, viewer, _, folder) = try await openSheet()
        let board = SheetFakePasteboard()
        defer { SheetViewer.systemPasteboard = nil; SheetViewer.clipboard = nil; try? FileManager.default.removeItem(at: folder) }
        SheetViewer.clipboard = nil
        let sheet = try #require(viewer.document)
        let part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
        let wire = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .wire })
        viewer.select(wire); await viewer.copySelection()
        let foreign = try #require(SheetViewer.clipboard).pasteboardData()
        SheetViewer.clipboard = nil
        SheetViewer.systemPasteboard = board.hook
        board.put(foreign)
        #expect(viewer.canPaste && board.reads == 0)
        viewer.pasteSelection(); await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted?.fragment.nodes.count == 1 && board.reads == 1)
        viewer.escape()
        viewer.select(part); await viewer.copySelection()
        #expect(try SchematicSelection(pasteboardData: #require(board.data)).fragment.nodes.count == 3)
        // B1832: the same item carries a one-page PDF and a PNG of the part for other apps.
        #expect(Set(board.items.keys) == [SchematicSelection.pasteboardType, "com.adobe.pdf", "public.png"])
        let clip = try #require(board.items["com.adobe.pdf"])
        #expect(PDFDocument(data: clip)?.pageCount == 1)
        board.data = foreign
        viewer.pasteSelection(); await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted?.fragment.nodes.count == 3 && board.reads == 1)
        viewer.escape()
        let written = board.count
        viewer.select(part); await viewer.copySelection(duplicate: true); await viewer.previewed()
        #expect(viewer.pasted?.fragment.nodes.count == 3 && board.count == written)
        viewer.escape()
        board.put(Data("not a sheet".utf8))
        viewer.pasteSelection(); await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted == nil && viewer.error != nil && viewer.undoCount == 0 && board.reads == 2)
        #expect(await model.closeAll())
    }
    /// B1887 (Altium): Tab while a paste floats opens the copy's Properties; Esc keeps the copy as it was, Apply floats the edited
    /// copy on and the click places it as edited; several top records share the multi-object page.
    @Test func tabEditsTheFloatingPaste() async throws {
        let (model, viewer, _, folder) = try await openSheet()
        defer { SheetViewer.clipboard = nil; try? FileManager.default.removeItem(at: folder) }
        SheetViewer.clipboard = nil
        let sheet = try #require(viewer.document)
        let part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
        let wire = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .wire })
        func designators() -> [String] {
            (viewer.schematic.map { s in s.drawingOrder.compactMap { s.nodes[$0] }.filter { $0.record == .designator } } ?? []).compactMap { if case let .text(t) = $0.content { t } else { nil } }
        }
        viewer.select(part); await viewer.copySelection()
        viewer.pasteSelection(); await viewer.clipboardApplied(); await viewer.previewed()
        #expect(viewer.pasted != nil && viewer.canToggleEditing)
        viewer.toggleEditing()
        try #require(viewer.draft).fields["Designator"] = "R7"
        viewer.escape()
        #expect(viewer.draft == nil && viewer.pasted != nil)
        viewer.toggleEditing()
        try #require(viewer.draft).fields["Designator"] = "R7"
        await viewer.applyDraft()
        #expect(viewer.draft == nil && viewer.pasted != nil && viewer.error == nil)
        viewer.click(s(50, 50)); await viewer.editsApplied()
        #expect(await until { designators().sorted() == ["R1", "R7"] })
        viewer.escape()
        // A part and a wire: the multi-object page, the paste still floating after Apply.
        viewer.select(part); viewer.select(wire, extending: true)
        await viewer.copySelection()
        viewer.pasteSelection(); await viewer.clipboardApplied(); await viewer.previewed()
        viewer.toggleEditing()
        #expect(viewer.draft?.isMultiple == true)
        await viewer.applyDraft()
        #expect(viewer.draft == nil && viewer.pasted?.fragment.drawingOrder.count == 4 && viewer.error == nil)
        viewer.escape()
        // The placed paste is undone first: an edited sheet's close waits on the unsaved-changes prompt.
        await viewer.undo()
        #expect(await until { viewer.undoCount == 0 })
        #expect(await model.closeAll())
    }
}

@MainActor private final class SheetFakePasteboard {
    var data: Data?, count = 0, reads = 0, items: [String: Data] = [:]
    func put(_ bytes: Data?) { data = bytes; count += 1 }
    var hook: SheetViewer.Pasteboard {
        .init(write: { [self] in items = $0; put($0[SchematicSelection.pasteboardType]) }, read: { [self] in reads += 1; return data },
              holdsSelection: { [self] in data != nil }, changeCount: { [self] in count }, render: { scene in
            guard let clip = try? CoreGraphicsPCBRenderer.schematicClip(scene) else { return [:] }
            return ["com.adobe.pdf": clip.pdf, "public.png": clip.png]
        })
    }
}

@MainActor private final class SheetDuplicateGate {
    var entered = false
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func pause() async {
        guard !released else { return }
        entered = true
        await withCheckedContinuation { continuations.append($0) }
    }
    func resume() {
        released = true
        let waiting = continuations; continuations = []
        for continuation in waiting { continuation.resume() }
    }
}

/// J5: the prepared pointer indexes follow each published version, including parameter text used by a placement draft.
@MainActor @Test func preparedPreviewsFollowPublishedParameterValues() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=41|OWNERINDEX=0|NAME=Title|TEXT=First\n")
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let parameter = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.properties["NAME"] == "Title" })
    for value in ["Second", "Third"] {
        viewer.escape()
        var node = try #require(viewer.document?.nodes[parameter]); node.content = .text(value)
        #expect(await viewer.perform([.replace(parameter, node)], label: "Title"))
        #expect(await until { viewer.isCurrent })
        viewer.tool = .text; viewer.toggleEditing()
        let draft = try #require(viewer.draft); draft.fields["Text"] = "=Title"
        await viewer.previewed()
        #expect(viewer.controls.editOverlay.contains { if case let .text(text) = $0.geometry { text.text == value } else { false } })
    }
    viewer.escape()
}


/// J5: entry placement reads the latest session's owner index even before that version's scene has arrived.
@MainActor @Test func entryPlacementUsesTheLatestPublishedOwners() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    var box = SchematicNode.altiumDefault(.sheetSymbol)
    box.location = p(50, 50); box.content = .rectangle(p(80, 20))
    #expect(await viewer.perform([.add(box)], label: "Sheet symbol"))
    viewer.tool = .sheetEntry; viewer.click(s(50, 40)); await viewer.editsApplied()
    #expect(await until { viewer.schematic?.drawingOrder.contains { viewer.schematic?.nodes[$0]?.record == .sheetEntry } == true })
    #expect(viewer.error == nil)
}

@MainActor @Test func ownerSheetRectangleAndPressDeferDragPreparation() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=100|X2=30|Y2=100\n")
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.schematic)
    let wires = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .wire }
    #expect(wires.count == 2)
    viewer.select(wires[1])
    #expect(viewer.beginGesture(s(20, 100), tolerance: 40_000))
    #expect(!viewer.compilesHeld.held && viewer.prepared == nil && viewer.controls.editOverlay.isEmpty)
    viewer.cancelGesture()
    viewer.selectRectangle(.init(minX: 1_500_000, minY: -20_000, maxX: 2_500_000, maxY: 20_000), enclosing: true, extending: false)
    #expect(viewer.selection.isEmpty)
    viewer.selectRectangle(.init(minX: 1_500_000, minY: -20_000, maxX: 2_500_000, maxY: 20_000), enclosing: false, extending: false)
    #expect(viewer.selection == [wires[0]])
    viewer.selectRectangle(.init(minX: 900_000, minY: 9_900_000, maxX: 3_100_000, maxY: 10_100_000), enclosing: true, extending: true)
    #expect(viewer.selection == Set(wires) && viewer.selectionInfo?.subtitle == "2 Wire")
    viewer.select(wires[1])
    #expect(viewer.beginGesture(s(20, 100), tolerance: 40_000))
    viewer.updateGesture(s(20, 110)); await viewer.previewed()
    #expect(viewer.compilesHeld.held && !viewer.controls.editOverlay.isEmpty)
    let preparation = try #require(viewer.prepared)
    viewer.updateGesture(s(20, 120)); await viewer.previewed()
    #expect(viewer.prepared == preparation)
    viewer.updateGesture(s(20, 100)); await viewer.previewed()
    viewer.endGesture(s(20, 100)); await viewer.editsApplied()
    #expect(viewer.undoCount == 0 && !viewer.edited && !viewer.compilesHeld.held)
}

@MainActor @Test func ownerWireAndBusPreviewsMatchPlacedGeometry() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    for (tool, record) in [(PlacementTool.wire, SchematicRecord.wire), (.bus, .bus), (.signalHarness, .signalHarness)] {
        viewer.escape(); viewer.tool = tool
        viewer.click(s(100, 100))
        viewer.controls.onHover?(s(120, 110)); await viewer.previewed()
        let expected = SheetViewer.orthogonal([p(100, 100), p(120, 110)])
        #expect(viewer.controls.editOverlay.contains { object in
            guard case let .track(a, b, _) = object.geometry else { return false }
            return a == s(100, 100) && b == s(120, 100)
        })
        viewer.click(s(120, 110)); viewer.rightClick(); await viewer.editsApplied()
        #expect(await until {
            viewer.schematic?.drawingOrder.contains { id in
                guard let node = viewer.schematic?.nodes[id], node.record == record, case let .path(points, _) = node.content else { return false }
                return points == expected
            } == true
        })
    }
}

@MainActor @Test func sheetBoxToolsGuideBothCornersWithoutChangingTheDocument() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { withExtendedLifetime(model) {}; try? FileManager.default.removeItem(at: folder) }
    let before = viewer.schematic?.drawingOrder
    for tool in [PlacementTool.rectangle, .roundRectangle, .textFrame, .sheetSymbol, .harnessConnector, .note] {
        viewer.tool = tool
        viewer.click(s(50, 50)); viewer.controls.onHover?(s(80, 20))
        #expect(viewer.controls.placementBox == .init(minX: 5_000_000, minY: 2_000_000, maxX: 8_000_000, maxY: 5_000_000))
        viewer.escape()
        #expect(viewer.controls.placementBox == nil && viewer.schematic?.drawingOrder == before)
    }
}

@MainActor @Test func propertyModalPartParametersPreserveIdentityThroughConfirmCancelAndReopen() async throws {
    let (model, viewer, url, folder) = try await openSheet(extra:
        "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=4|LOCATION.Y=5\n" +
        "|RECORD=41|OWNERINDEX=1|NAME=A|TEXT=first|LOCATION.X=11|LOCATION.Y=12|CUSTOM=keepA\n" +
        "|RECORD=41|OWNERINDEX=1|NAME=B|TEXT=middle|LOCATION.X=21|LOCATION.Y=22|CUSTOM=keepB\n" +
        "|RECORD=41|OWNERINDEX=1|NAME=C|TEXT=last|LOCATION.X=31|LOCATION.Y=32|CUSTOM=keepC\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.document), part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
    let originalC = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.properties["NAME"] == "C" })
    let c = try #require(sheet.nodes[originalC])
    viewer.select(part); viewer.beginProperties()
    var draft = try #require(viewer.draft)
    #expect(draft.fields["Designator"] == "R1" && draft.fields["Comment"] == "10k")
    #expect(draft.parameterRows.map(\.name) == ["A", "B", "C"])
    draft.fields["Designator"] = "R9"; draft.parameterRows.remove(at: 1); draft.parameterRows[1].value = "edited"
    viewer.cancelEditing()
    #expect(viewer.draft == nil && viewer.undoCount == 0 && viewer.document?.nodes[originalC] == c)
    viewer.beginProperties(); draft = try #require(viewer.draft)
    draft.fields["Designator"] = "R9"; draft.fields["Comment"] = "22k"
    draft.parameterRows.remove(at: 1); draft.parameterRows[1].value = "edited"; draft.parameterRows[1].visible = true
    draft.parameterRows.append(.init(name: "D", value: "added", visible: false))
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    let editedC = try #require(viewer.document?.nodes[originalC])
    #expect(editedC.location == c.location && editedC.properties["CUSTOM"] == "keepC" && editedC.content == .text("edited") && !editedC.hidden)
    #expect(!viewer.document!.nodes.ids.contains { viewer.document?.nodes[$0]?.properties["NAME"] == "B" })
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    let saved = try #require(reopened.nodes.ids.first { reopened.nodes[$0]?.properties["NAME"] == "C" })
    #expect(reopened.nodes[saved]?.location == c.location && reopened.nodes[saved]?.properties["CUSTOM"] == "keepC" && reopened.nodes[saved]?.content == .text("edited"))
    await viewer.undo()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.document?.nodes[originalC] == c && viewer.undoCount == 0)
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func propertyModalPortParametersConfirmCancelSaveReopenAndPlacement() async throws {
    let (model, viewer, url, folder) = try await openSheet(extra:
        "|RECORD=18|NAME=Signal|LOCATION.X=100|LOCATION.Y=100|WIDTH=50|HEIGHT=10|STYLE=3\n" +
        "|RECORD=41|OWNERINDEX=5|NAME=A|TEXT=first|LOCATION.X=101|LOCATION.Y=102|ISHIDDEN=T|CUSTOM=keepA\n" +
        "|RECORD=41|OWNERINDEX=5|NAME=B|TEXT=remove|LOCATION.X=103|LOCATION.Y=104\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.document)
    let port = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .port })
    let originalID = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.properties["NAME"] == "A" })
    let original = try #require(sheet.nodes[originalID])
    viewer.select(port); viewer.beginProperties()
    var draft = try #require(viewer.draft)
    #expect(draft.supportsParameters && draft.parameterRows.map(\.name) == ["A", "B"] && !draft.parameterRows[0].visible)
    draft.parameterRows[0].value = "cancelled"; draft.parameterRows.remove(at: 1)
    draft.parameterRows.append(.init(name: "Cancelled", value: "unused", visible: true))
    viewer.cancelEditing()
    #expect(viewer.document?.nodes[originalID] == original && viewer.undoCount == 0)
    #expect(viewer.document?.nodes.count == sheet.nodes.count)
    viewer.beginProperties(); draft = try #require(viewer.draft)
    draft.parameterRows[0].value = "edited"; draft.parameterRows[0].visible = true
    draft.parameterRows.remove(at: 1); draft.parameterRows.append(.init(name: "C", value: "added", visible: false))
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    let edited = try #require(viewer.document?.nodes[originalID])
    #expect(edited.parent == port && edited.location == original.location && edited.properties["CUSTOM"] == "keepA" && edited.content == .text("edited") && !edited.hidden)
    #expect(!viewer.document!.nodes.ids.contains { viewer.document?.nodes[$0]?.properties["NAME"] == "B" })
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    let savedPort = try #require(reopened.nodes.ids.first { reopened.nodes[$0]?.record == .port })
    let saved = reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.parent == savedPort && $0.record == .parameter }
    #expect(saved.map { $0.properties["NAME"] } == ["A", "C"])
    #expect(saved[0].content == .text("edited") && !saved[0].hidden && saved[0].location == original.location && saved[0].properties["CUSTOM"] == "keepA")
    #expect(saved[1].content == .text("added") && saved[1].hidden)
    await viewer.undo(); #expect(await until { viewer.isCurrent })
    #expect(viewer.document?.nodes[originalID] == original && viewer.undoCount == 0)
    viewer.tool = .port; viewer.toggleEditing()
    draft = try #require(viewer.draft)
    draft.parameterRows.append(.init(name: "Placed", value: "kept", visible: false))
    await viewer.applyDraft()
    viewer.click(s(200, 200)); viewer.click(s(250, 200)); await viewer.editsApplied()
    #expect(await until { viewer.isCurrent })
    let placed = try #require(viewer.document?.nodes.ids.first { viewer.document?.nodes[$0]?.properties["NAME"] == "Placed" })
    #expect(viewer.document?.nodes[placed]?.content == .text("kept") && viewer.document?.nodes[placed]?.parent != port)
    #expect(viewer.document?.nodes[placed]?.parent.flatMap { viewer.document?.nodes[$0]?.record } == .port)
    viewer.tool = .select
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func wireCompiledNetMatchesSelectionBarAndPropertyModal() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=17|LOCATION.X=20|LOCATION.Y=0|TEXT=GND|STYLE=4\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let wire = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .wire })
    viewer.select(wire)
    #expect(await until { viewer.selectionInfo?.properties.first { $0.name == "Net" }?.value == "GND" })
    let net = try #require(viewer.selectionInfo?.properties.first { $0.name == "Net" })
    #expect(net.value == "GND")
    viewer.beginProperties()
    let field = try #require(viewer.draft?.properties.first { $0.key == net.name })
    #expect(field.value == net.value && !field.editable)
    viewer.cancelEditing()
    #expect(viewer.undoCount == 0)
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func explicitSheetSnapOptionWinsOverGlobalPreference() async throws {
    let settings = TestSettings()
    try await EditorSettings.$testStore.withValue(settings) {
        for enabled in [false, true] {
            settings.defaults.set(!enabled, forKey: EditorSettings.snapKey(.grid, schematic: true))
            let (model, viewer, _, folder) = try await openSheet(sheetOptions: "|SNAPGRIDON=" + (enabled ? "T" : "F"))
            #expect(viewer.snap == enabled)
            #expect(settings.defaults.bool(forKey: EditorSettings.snapKey(.grid, schematic: true)) == !enabled)
            try? FileManager.default.removeItem(at: folder)
            _ = model
        }
    }
}

@MainActor @Test func j7SheetPlacementDraftKeepsFontsAcrossUndo() async throws {
    let (model, viewer, url, folder) = try await openSheet(sheetOptions: "|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman")
    defer { try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .text; viewer.toggleEditing()
    let draft = try #require(viewer.draft)
    draft.fields["Font"] = "Courier New 13 Bold"
    await viewer.applyDraft()
    #expect(viewer.draft == nil && !viewer.edited)
    for undo in [true, false] {
        viewer.click(s(100, 100)); await viewer.editsApplied()
        #expect(await until { viewer.isCurrent && viewer.schematic?.drawingOrder.contains { viewer.schematic?.nodes[$0]?.record == .label } == true })
        let sheet = try #require(viewer.schematic)
        let node = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.last { $0.record == .label })
        guard case let .sheet(_,_,fonts)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
        #expect(fonts[node.font - 1] == .init(name: "Courier New", size: 13, bold: true))
        if undo {
            await viewer.undo()
            #expect(await until { viewer.isCurrent && !viewer.edited })
        }
    }
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    let node = try #require(reopened.drawingOrder.compactMap { reopened.nodes[$0] }.last { $0.record == .label })
    guard case let .sheet(_,_,fonts)? = reopened.nodes[reopened.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
    #expect(fonts[node.font - 1] == .init(name: "Courier New", size: 13, bold: true))
    #expect(await model.closeAll())
}


/// The Image board's Choose (editor-ux I7): the open modal's edits apply, the file is replaced as its own undoable step and
/// the modal reopens on the image with the new file name.
@MainActor @Test func imageBoardChooseReplacesTheFileAndReopensTheModal() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    var bytes = Data([0x42, 0x4D])
    func word<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
    word(UInt32(58)); word(UInt32(0)); word(UInt32(54)); word(UInt32(40)); word(Int32(1)); word(Int32(1))
    word(UInt16(1)); word(UInt16(24)); word(UInt32(0)); word(UInt32(4))
    for _ in 0..<4 { word(UInt32(0)) }; bytes += Data([0, 0, 255, 0])
    viewer.grid = 1_000_000
    viewer.prepareImage(try SheetImage(data: bytes, filename: "Logo.bmp"), embedded: true, keepAspect: true)
    viewer.click(s(100, 100)); viewer.click(s(400, 300)); await viewer.editsApplied()
    viewer.tool = .select
    #expect(await until { viewer.isCurrent && viewer.document?.drawingOrder.contains { viewer.document?.nodes[$0]?.record == .image } == true })
    let id = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .image })
    viewer.selection = [id]; viewer.beginProperties()
    #expect(viewer.draft?.properties.first { $0.key == "File name" }?.value == "Logo.bmp")
    var replacement = bytes; replacement[54] = 255; replacement[56] = 0
    let url = folder.appending(path: "Replacement.bmp"); try replacement.write(to: url)
    await viewer.chooseImage(id, from: url)
    #expect(viewer.document?.embeddedImages["Replacement.bmp"] == replacement)
    #expect(viewer.draft?.properties.first { $0.key == "File name" }?.value == "Replacement.bmp")
    viewer.cancelEditing()
    await viewer.undo()
    #expect(await until { viewer.isCurrent && viewer.document?.embeddedImages["Logo.bmp"] == bytes })
    // A dirty sheet's close asks Save/Discard/Cancel.
    #expect(await viewer.save())
    #expect(await model.closeAll())
}

@MainActor @Test func imagePlacementSaveReopenAndEditableInspector() async throws {
    let (model, viewer, url, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    var bytes = Data([0x42, 0x4D])
    func word<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
    word(UInt32(58)); word(UInt32(0)); word(UInt32(54)); word(UInt32(40)); word(Int32(1)); word(Int32(1))
    word(UInt16(1)); word(UInt16(24)); word(UInt32(0)); word(UInt32(4))
    for _ in 0..<4 { word(UInt32(0)) }; bytes += Data([0, 0, 255, 0])
    let image = try SheetImage(data: bytes, filename: "Logo.bmp")
    viewer.grid = 1_000_000
    viewer.prepareImage(image, embedded: true, keepAspect: true)
    #expect(viewer.tools.contains(.image) && viewer.tool == .image)
    viewer.click(s(100, 100)); viewer.click(s(400, 300)); await viewer.editsApplied()
    #expect(await until { viewer.isCurrent && viewer.edited })
    #expect(await viewer.save())
    let saved = try SchematicDocument(contentsOf: url).schematic
    #expect(saved.embeddedImages == ["Logo.bmp": bytes])
    let liveID = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .image })
    let original = try #require(viewer.document?.nodes[liveID]), order = viewer.document?.drawingOrder
    var replacement = bytes; replacement[54] = 255; replacement[56] = 0
    let replacementURL = folder.appending(path: "Replacement.bmp"); try replacement.write(to: replacementURL)
    #expect(await viewer.replaceImage(nodeID: liveID, from: replacementURL))
    #expect(await until { viewer.isCurrent && viewer.document?.embeddedImages["Replacement.bmp"] == replacement })
    #expect(viewer.document?.nodes[liveID]?.location == original.location && viewer.document?.nodes[liveID]?.content == original.content)
    #expect(viewer.document?.drawingOrder == order)
    #expect(await viewer.save())
    #expect(try SchematicDocument(contentsOf: url).schematic.embeddedImages["Replacement.bmp"] == replacement)
    await viewer.undo()
    #expect(await until { viewer.isCurrent && viewer.document?.nodes[liveID] == original })
    #expect(await viewer.save())
    let id = try #require(saved.drawingOrder.first { saved.nodes[$0]?.record == .image })
    let fields = LibraryProperties.fields(.init(.node(try #require(saved.nodes[id]))), LibraryProperties.context(.mil))
    for key in ["Width", "Height", "File name", "Embedded", "Keep aspect", "Show border", "Color"] {
        #expect(fields.first { $0.key == key }?.editable == true)
    }
    #expect(await model.closeAll())
    let reopened = BoardViewModel(); await reopened.openDocument(url)
    let shown = try #require(reopened.selectedTab.flatMap { reopened.viewers[$0] })
    #expect(await until { shown.scene != nil && shown.document != nil })
    #expect(shown.document?.embeddedImages == ["Logo.bmp": bytes])
    #expect(shown.scene?.objects.contains { if case .image = $0.geometry { true } else { false } } == true)
    #expect(await reopened.closeAll())
}

@MainActor @Test(arguments: ["X", "Y", "Orientation"]) func propertyModalExplicitChildValueWinsAfterOwnerTransform(key: String) async throws {
    let (model, viewer, url, folder) = try await openSheet(extra:
        "|RECORD=1|UNIQUEID=BBBBBBBB|LOCATION.X=10|LOCATION.Y=10\n" +
        "|RECORD=34|OWNERINDEX=5|TEXT=R2|LOCATION.X=20|LOCATION.Y=20|ORIENTATION=1\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let bytes = try Data(contentsOf: url), sheet = try #require(viewer.document)
    let part = sheet.drawingOrder[5], label = sheet.drawingOrder[6]
    viewer.selection = [part, label]; viewer.beginProperties()
    let draft = try #require(viewer.draft)
    draft.edit(key, key == "Orientation" ? "90°" : "200 mil"); draft.refresh()
    draft.refresh()
    #expect(draft.error == nil)
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    for index in [5, 6] {
        let node = try #require(reopened.nodes[reopened.drawingOrder[index]])
        if key == "X" { #expect(node.location.x == 2_000_000) }
        if key == "Y" { #expect(node.location.y == 2_000_000) }
        if key == "Orientation" { #expect(node.orientation == 1) }
    }
    await viewer.undo()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.document?.hasSameContent(as: sheet) == true)
    #expect(await viewer.save())
    #expect(try Data(contentsOf: url) == bytes)
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func propertyModalMixedPartAndDesignatorKeepsTransformedPosition() async throws {
    let (model, viewer, url, folder) = try await openSheet(extra:
        "|RECORD=1|UNIQUEID=BBBBBBBB|LOCATION.X=100|LOCATION.Y=100\n" +
        "|RECORD=34|OWNERINDEX=5|TEXT=R2|LOCATION.X=100|LOCATION.Y=200\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let bytes = try Data(contentsOf: url), sheet = try #require(viewer.document)
    let part = sheet.drawingOrder[5], label = sheet.drawingOrder[6]
    viewer.selection = [part, label]; viewer.beginProperties()
    let draft = try #require(viewer.draft)
    #expect(draft.isMultiple)
    draft.edit("Orientation", "90°"); draft.refresh()
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    #expect(viewer.document?.nodes[label]?.location == .init(x: 0, y: 10_000_000))
    #expect(viewer.document?.nodes[label]?.orientation == 1)
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    #expect(reopened.nodes[reopened.drawingOrder[6]]?.location == .init(x: 0, y: 10_000_000))
    #expect(reopened.nodes[reopened.drawingOrder[6]]?.orientation == 1)
    await viewer.undo()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.document?.hasSameContent(as: sheet) == true)
    #expect(await viewer.save())
    #expect(try Data(contentsOf: url) == bytes)
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test(arguments: [false, true]) func propertyModalPartTransformsUseSharedCommands(multiple: Bool) async throws {
    let (model, viewer, _, folder) = try await openSheet(extra:
        "|RECORD=1|UNIQUEID=BBBBBBBB|LOCATION.X=100|ORIENTATION=1\n" +
        "|RECORD=34|OWNERINDEX=5|TEXT=R2|LOCATION.X=100|LOCATION.Y=100\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.document)
    let parts = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .component }
    let ids = multiple ? parts : [parts[0]]
    viewer.selection = Set(ids); viewer.beginProperties()
    let draft = try #require(viewer.draft)
    #expect(draft.isMultiple == multiple)
    for key in ["X", "Y", "Orientation", "Mirrored", "Description"] {
        #expect(draft.properties.first { $0.key == key }?.editable == true)
    }
    #expect(!draft.keys.contains("CURRENTPARTID"))
    draft.edit("X", "1000 mil"); draft.edit("Y", "500 mil")
    draft.edit("Orientation", "90°"); draft.edit("Mirrored", "Yes"); draft.edit("Description", "Edited")
    var context = LibraryPropertyContext(unit: .mil); context.editingComponent = true
    let edits = try SheetInteraction.properties(ids, in: sheet,
        fields: ["X": "1000 mil", "Y": "500 mil", "Orientation": "90°", "Mirrored": "Yes", "Description": "Edited"], context: context)
    let expected = try edits.reduce(sheet) { try $1.apply(to: $0) }
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    for id in sheet.drawingOrder { #expect(viewer.document?.nodes[id] == expected.nodes[id]) }
    await viewer.undo()
    #expect(await until { viewer.isCurrent })
    for id in sheet.drawingOrder { #expect(viewer.document?.nodes[id] == sheet.nodes[id]) }
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func propertyModalSheetSymbolEditsOwnedNameAndFileTexts() async throws {
    let (model, viewer, url, folder) = try await openSheet(extra:
        "|RECORD=15|UNIQUEID=SHEET001|LOCATION.X=500|XSIZE=300|YSIZE=200\n" +
        "|RECORD=32|OWNERINDEX=5|TEXT=Child|LOCATION.X=500|LOCATION.Y=300\n" +
        "|RECORD=33|OWNERINDEX=5|TEXT=Child.SchDoc|LOCATION.X=500\n" +
        "|RECORD=41|OWNERINDEX=5|NAME=Other|TEXT=kept\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.document), symbol = sheet.drawingOrder[5]
    viewer.select(symbol); viewer.beginProperties()
    var draft = try #require(viewer.draft)
    #expect(draft.fields["Designator"] == "Child" && draft.fields["File name"] == "Child.SchDoc")
    #expect(draft.parameterRows.map(\.name) == ["Other"])
    draft.fields["Designator"] = "Cancelled"; viewer.cancelEditing()
    #expect(viewer.document?.nodes[sheet.drawingOrder[6]]?.content == .text("Child"))
    viewer.beginProperties(); draft = try #require(viewer.draft)
    draft.fields["Designator"] = "Renamed"; draft.fields["File name"] = "New.SchDoc"
    draft.parameterRows[0].value = "changed"
    await viewer.applyDraft()
    #expect(await until { viewer.isCurrent })
    #expect(viewer.draft == nil && viewer.undoCount == 1)
    #expect(await viewer.save())
    let reopened = try SchematicDocument(contentsOf: url).schematic
    #expect(reopened.nodes[reopened.drawingOrder[6]]?.content == .text("Renamed"))
    #expect(reopened.nodes[reopened.drawingOrder[7]]?.content == .text("New.SchDoc"))
    #expect(reopened.nodes[reopened.drawingOrder[8]]?.content == .text("changed"))
    await viewer.undo()
    #expect(await until { viewer.isCurrent })
    for id in sheet.drawingOrder { #expect(viewer.document?.nodes[id] == sheet.nodes[id]) }
    #expect(await model.closeAll(prepared: true))
}

@MainActor @Test func unchangedTabDraftAvoidsOverlayRebuildAndTransaction() async throws {
    let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=25|TEXT=VDD|LOCATION.X=50|LOCATION.Y=20\n")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try #require(viewer.document)
    let label = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .netLabel })
    viewer.selection = [label]
    await viewer.previewed()
    let project = try #require(model.projects.first)
    let editor = try await project.session.sheetEditor(at: viewer.tab.path)
    let version = await editor.current.token
    let editRevision = viewer.controls.editRevision, revision = viewer.revision
    let started = ContinuousClock.now
    viewer.toggleEditing()
    let draft = try #require(viewer.draft)
    await viewer.previewed()
    #expect(viewer.draftPreview(for: draft)?.isEmpty == false)
    #expect(viewer.controls.editRevision == editRevision)
    await viewer.applyDraft()
    #expect(viewer.draft == nil && viewer.revision == revision)
    #expect(await editor.current.token == version)
    #expect(viewer.draftPreview(for: draft)?.isEmpty == false, "Dismissal still owns the displayed draft preview")
    #expect(viewer.controls.editRevision == editRevision)
    print("Unchanged TAB open/apply: \(started.duration(to: .now))")
    #expect(await model.closeAll())
}

@MainActor @Test func placementTabKeepsPreviewDuringDismissalAndInvalidInput() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    viewer.tool = .port
    viewer.toggleEditing(); await viewer.previewed()
    let draft = try #require(viewer.draft)
    draft.fields["Width"] = "300"; await viewer.previewed()
    let before = viewer.controls.editRevision
    #expect(viewer.draftPreview(for: draft)?.isEmpty == false)
    draft.fields["Width"] = "-"; await viewer.previewed()
    #expect(viewer.controls.editRevision == before)
    await viewer.applyDraft()
    #expect(viewer.draft === draft && draft.error != nil)
    draft.fields["Width"] = "300"; await viewer.previewed()
    await viewer.applyDraft(); await viewer.previewed()
    #expect(viewer.draft == nil)
    #expect(viewer.draftPreview(for: draft)?.isEmpty == false, "No pointer on touch must not blank the dismissing modal")
    #expect(await model.closeAll())
}

/// The status bar's tool hint on a sheet: nothing at rest, the floating part's keys while a placement tool floats.
@MainActor @Test func theStatusBarHintListsTheKeysOfTheActiveSheetTool() async throws {
    let (model, viewer, _, folder) = try await openSheet()
    defer { try? FileManager.default.removeItem(at: folder) }
    let context = CommandContext(model: model)
    #expect(toolHint(context) == nil)
    viewer.tool = .wire
    #expect(toolHint(context) == "Tab properties · Esc cancel")
    viewer.tool = .netLabel
    #expect(toolHint(context) == "Space rotate · Tab properties · Shift+Space turn back · X flip X · Y flip Y · Esc cancel")
}
