import AltiumFormats
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

/// A part's graphics select the part; a graphic on the sheet itself selects itself (editor-ux H6).
@Test func pickResolvesPartFromItsBodyAndFreeGraphicsThemselves() {
    var sheet = Schematic()
    func add(_ kind: Int, parent: SchematicNodeID? = nil, _ properties: [String: String] = [:]) -> SchematicNodeID {
        var node = SchematicNode(recordKind: kind, properties: properties); node.parent = parent
        return sheet.nodes.append(node)
    }
    let part = add(1)
    _ = add(34, parent: part, ["NAME": "Designator", "TEXT": "U3"])
    _ = add(41, parent: part, ["NAME": "Comment", "TEXT": "=Value"])
    _ = add(41, parent: part, ["NAME": "Value", "TEXT": "STM32"])
    let body = add(14, parent: part), line = add(13) // a free line: selected itself
    let objects = [body, line].map {
        PCBSceneObject(identity: .schematic($0), layer: .schematic, geometry: .track(start: .init(x: 0, y: 0), end: .init(x: 100, y: 0), width: 1))
    }
    let scene = PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 0), document: sheet.document)
    let picked = SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 2), tolerance: 4)
    #expect(picked == [line, part])
    let info = ObjectInfo.schematic(part, in: sheet, sheetName: "A.SchDoc")
    #expect(info?.kind == "Part" && info?.title == "U3" && info?.subtitle == "STM32" && info?.parameters.count == 2)
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 20), tolerance: 4).isEmpty)
}

@Test func wiresAndBusEntriesPickOnTheirSegmentsAndDescribeThemselves() {
    var sheet = Schematic()
    var wireNode = SchematicNode(recordKind: 27, properties: [:]); wireNode.content = .path([.init(x: 0, y: 0), .init(x: 1000, y: 0), .init(x: 1000, y: 500)], closed: false)
    var entryNode = SchematicNode(recordKind: 37, properties: [:]); entryNode.content = .path([.init(x: 2000, y: 0), .init(x: 2100, y: 100)], closed: false)
    let wire = sheet.nodes.append(wireNode), entry = sheet.nodes.append(entryNode)
    let objects = [(wire, ScenePoint(x: 0, y: 0), ScenePoint(x: 1000, y: 0)), (wire, .init(x: 1000, y: 0), .init(x: 1000, y: 500)),
                   (entry, .init(x: 2000, y: 0), .init(x: 2100, y: 100))].map {
        PCBSceneObject(identity: .schematic($0.0), layer: .schematic, geometry: .track(start: $0.1, end: $0.2, width: 10))
    }
    let scene = PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 2100, maxY: 500), document: sheet.document)
    func pick(_ x: Double, _ y: Double) -> SchematicNodeID? { SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: x, y: y), tolerance: 8).first }
    #expect(pick(500, 9) == wire && pick(1006, 300) == wire && pick(2050, 52) == entry)
    // Inside the diagonal bus entry's bounds but off its segment, or beside the wire: nothing.
    #expect(pick(2080, 10) == nil && pick(500, 30) == nil)
    let info = ObjectInfo.schematic(wire, in: sheet, sheetName: "A.SchDoc", locale: Locale(identifier: "en_US_POSIX"))
    #expect(info?.kind == "Wire" && info?.properties.first { $0.name == "Segments" }?.value == "2" && info?.properties.first { $0.name == "Length" }?.value == "0.15 mil")
}

/// Harness entries on all four sides draw their name inside the box in their text font and colour, and pick as entries.
@Test func harnessEntriesDrawOnEverySideAndPick() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Times New Roman|SIZE2=10|FONTNAME2=Arial
    |RECORD=215|LOCATION.X=100|LOCATION.Y=500|XSIZE=300|YSIZE=300|COLOR=255
    |RECORD=216|OWNERINDEX=1|SIDE=0|DISTANCEFROMTOP=1|NAME=L|COLOR=255|FONTID=1|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=1|DISTANCEFROMTOP=1|NAME=R|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=2|DISTANCEFROMTOP=10|NAME=T|TEXTCOLOR=16711680|TEXTFONTID=2
    |RECORD=216|OWNERINDEX=1|SIDE=3|DISTANCEFROMTOP=2|NAME=B|TEXTCOLOR=16711680|TEXTFONTID=2
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic, ids = Array(sheet.nodes.ids)
    let scene = SchematicSceneBuilder.build(sheet)
    func label(_ i: Int) -> SceneText? {
        scene.objects.lazy.compactMap { o -> SceneText? in if case let .text(t) = o.geometry, o.identity == .schematic(ids[i]) { t } else { nil } }.first
    }
    let l = try #require(label(2)), r = try #require(label(3)), t = try #require(label(4)), b = try #require(label(5))
    #expect([l, r, t, b].allSatisfy { $0.font == "Arial" })
    #expect(scene.objects.first { $0.identity == .schematic(ids[2]) }?.color == .init(red: 0, green: 0, blue: 1))
    #expect(l.rotation == 0 && l.justification == 3 && l.anchor == .init(x: 10_500_000, y: 49_000_000))
    #expect(r.rotation == 0 && r.justification == 5 && r.anchor == .init(x: 39_500_000, y: 49_000_000))
    #expect(t.rotation == 90 && t.justification == 5 && t.anchor == .init(x: 20_000_000, y: 49_500_000))
    #expect(b.rotation == 90 && b.justification == 3 && b.anchor == .init(x: 12_000_000, y: 20_500_000))
    // Clicking a name selects its entry; the box outline selects the connector.
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 10_600_000, y: 49_000_000), tolerance: 10_000).first == ids[2])
    #expect(!SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 10_700_000, y: 49_000_000), tolerance: 10_000).contains(ids[2]))
    #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 25_000_000, y: 50_000_000), tolerance: 10_000).first == ids[1])
}

/// Shift- or Command-click extends a PCB tab's selection: a click selects one object, an extending click adds or removes one
/// (from the chooser too), an extending click on empty board keeps the set, a plain one clears it; the selection bar sums up
/// several objects and selected components dim the rest.
@MainActor @Test func extendingClicksBuildAMultiSelection() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("""
        |RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|
        |RECORD=Component|ID=0|LAYER=TOP|X=0mil|Y=0mil|SOURCEDESIGNATOR=U1|UNIQUEID=PCBU1|
        |RECORD=Track|LAYER=TOP|COMPONENT=0|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=500mil|X2=100mil|Y2=500mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=1000mil|X2=100mil|Y2=1000mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=1500mil|X2=100mil|Y2=1500mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=1500mil|X2=100mil|Y2=1500mil|WIDTH=10mil|

        """.utf8).write(to: folder.appending(path: "M.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=M.PcbDoc\n".utf8).write(to: folder.appending(path: "M.PrjPcb"))
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "M.PrjPcb"))
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    model.open(tab)
    let viewer = try #require(model.pcbViewers[tab])
    for _ in 0..<400 where viewer.model == nil { try? await Task.sleep(for: .milliseconds(25)) }
    let board = try #require(viewer.model), pick = try #require(viewer.controls.onPick)
    func click(_ x: Double, _ y: Double, extend: Bool = false) -> [PickChoice] { pick(.init(x: x * 10_000, y: y * 10_000), 100, extend) }
    func track(_ slot: UInt32) -> ObjectRef { .primitive(board.document, PrimitiveRef(.tracks, slot)) }
    let u1 = ObjectRef.component(try #require(Array(board.components.ids).first))

    #expect(click(50, 500).isEmpty && viewer.selection == [track(1)])
    _ = click(50, 1000, extend: true)
    #expect(viewer.selection == [track(1), track(2)])
    #expect(viewer.selectionInfo?.title == "2 objects" && viewer.selectionInfo?.subtitle == "2 Track")
    _ = click(5000, 5000, extend: true)
    #expect(viewer.selection == [track(1), track(2)])
    _ = click(50, 500, extend: true)
    #expect(viewer.selection == [track(2)] && viewer.selectionInfo?.kind == "Track")
    // Two tracks on the current layer (F5): a click on their ink takes the topmost at once, a double-click there lists both.
    #expect(click(50, 1500, extend: true).isEmpty && viewer.selection == [track(2), track(4)] && viewer.controls.spotChoices.count == 2)
    _ = click(50, 1500, extend: true)
    // A near miss (0.02 mil off their edge, inside the 0.04 mil reach): the chooser keeps the selection and adds the chosen one.
    let choices = click(50, 1505.02, extend: true)
    #expect(choices.count == 2 && viewer.selection == [track(2)])
    choices[0].select()
    #expect(viewer.selection == [track(2), track(4)])
    // The component (its net-less track stands for it) joins and dims the rest; a plain click on empty board clears all.
    _ = click(50, 0, extend: true)
    #expect(viewer.selection == [track(2), track(4), u1] && viewer.controls.netDim != nil && viewer.selectedComponent?.designator == "U1")
    _ = click(5000, 5000)
    #expect(viewer.selection.isEmpty && viewer.controls.netDim == nil && viewer.selectionInfo == nil)
}

/// A new version keeps the selection while the board is edited (its IDs name the same objects), drops what is gone, and
/// clears it when the board was replaced wholesale. The sheet half is in SwiftiumEditorSchematicTests (`SheetViewerTests`).
@Test func pcbSelectionsSurviveEditsAndClearOnReplacement() throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001)
    for y: Int64 in [0, 100] { board.tracks.append(Track(header: .init(layer: top), startX: 0, startY: y, endX: 100, endY: y, width: 10)) }
    let u1 = board.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: ""))
    let tracks = (0..<2).map { ObjectRef.primitive(board.document, PrimitiveRef(.tracks, UInt32($0))) }
    var moved = board
    try moved.tracks.remove(try #require(TrackID(board.document, 1)))
    #expect(PcbViewer.reconciled(Set(tracks + [.component(u1)]), from: board, to: moved) == [tracks[0], .component(u1)])
    var reloaded = Board(document: board.document)
    for y: Int64 in [0, 100] { reloaded.tracks.append(Track(header: .init(layer: top), startX: 0, startY: y, endX: 100, endY: y, width: 10)) }
    #expect(PcbViewer.reconciled(Set(tracks), from: board, to: reloaded) == Set(tracks))   // a rebase: the same document, the same counts
    #expect(PcbViewer.reconciled(Set(tracks), from: board, to: Board()).isEmpty)
}


/// H4, H5: Tools > Annotate on a sheet tab numbers its part as one undoable step; the recompiled project's ERC follows and a
/// Problems row selects its object's part on the sheet; the iPad capsule undoes and redoes it, and closing asks to discard it
/// (Discard really discards, also when the tab closes before the scene shows the edit).
@MainActor @Test func toolsAnnotateAndERCRowsFollowTheSheet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "A.SchDoc")
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R?\n"
        + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n").write(to: url)
    func until(_ done: () -> Bool) async -> Bool { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }; return done() }
    let model = BoardViewModel(), context = CommandContext(model: model)
    await model.openDocument(url)
    let tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
    // The lone untyped (Input) pin is also a floating-input net (ERCDrivingSourceTests); this test follows the unconnected row.
    func messages() -> [String] { model.projects.last?.compiled?.violations.filter { $0.kind != "Nets containing floating input pins" }.map(\.message) ?? [] }
    #expect(await until { messages() == ["Unconnected pin R?-1"] })
    let annotate = try #require(EditorCommand.all.first { $0.id == "annotate" })
    #expect(annotate.isAvailable(context) && annotate.sequence == "TA")
    annotate.run(context)
    let proposal = try #require(model.annotation); await proposal.refresh()
    #expect(proposal.plan?.changes.map(\.proposed) == ["R1"])
    model.acceptAnnotation(proposal)
    #expect(await until { messages() == ["Unconnected pin R1-1"] })
    let v = try #require(model.projects.last?.compiled?.violations.first { $0.message == "Unconnected pin R1-1" })
    model.reveal(v, in: tab.project)
    #expect(viewer.selection == [viewer.schematic!.drawingOrder[1]])
    try #require(EditorCommand.all.first { $0.id == "undo" }).run(context)
    #expect(await until { messages() == ["Unconnected pin R?-1"] })
    // The iPad capsule has the sheet's Undo and Redo once it has history.
    #expect(await until { viewer.redoCount == 1 })
    let capsule = EditorCommand.capsule(context)
    #expect(capsule.map(\.id).prefix(2) == ["undo", "redo"] && !EditorCommand.capsuleEnabled(capsule[0], context) && EditorCommand.capsuleEnabled(capsule[1], context))
    EditorCommand.capsuleRun(capsule[1], context)
    #expect(await until { messages() == ["Unconnected pin R1-1"] && viewer.edited })
    // Closing with the edited sheet asks to save it: Cancel keeps it, Discard closes.
    for decision in [CatalogCloseCoordinator.Decision.cancel, .discard] {
        let closing = Task { await model.closeAll() }
        #expect(await until { model.closePrompt != nil })
        #expect(model.closePrompt?.name == "A.SchDoc")
        model.closePrompt?.finish(decision); model.closePrompt = nil
        #expect(await closing.value == (decision == .discard) && model.projects.isEmpty == (decision == .discard))
    }
    // Discard went back to the saved sheet: reopened, it is not annotated.
    await model.openDocument(url)
    #expect(await until { messages() == ["Unconnected pin R?-1"] })
    // Closing its tab right after Annotate, before the scene shows the edit, still asks; Discard closes it.
    let lone = try #require(model.selectedTab)
    annotate.run(context)
    let again = try #require(model.annotation); await again.refresh(); model.acceptAnnotation(again)
    #expect(await until { model.annotation == nil })
    let close = try #require(model.closeTab(lone))
    #expect(await until { model.closePrompt?.name == "A.SchDoc" })
    model.closePrompt?.finish(.discard); model.closePrompt = nil
    await close.value
    #expect(model.projects.isEmpty)
    model.selectedTab = nil
    #expect(!annotate.isAvailable(context))
}
