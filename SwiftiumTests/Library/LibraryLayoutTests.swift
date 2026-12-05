import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftUI
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

extension LibraryViewer {
    /// Clicks each point (ticks) with the current tool, ends a path still in progress, then waits until it is added.
    func placeByClicks(_ points: [ScenePoint]) async {
        for p in points { click(p) }
        if placing.inProgress { finishObject() }
        await editsApplied()
    }
}

@MainActor private func until(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

@MainActor private func openLibraries() async throws -> (model: BoardViewModel, folder: URL, pcbTab: DocumentTab, pcb: LibraryViewer, schTab: DocumentTab, sch: LibraryViewer) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let pcbURL = folder.appendingPathComponent("Generated.PcbLib"), schURL = folder.appendingPathComponent("Generated.SchLib")
    try LibraryFixture.pcb().write(to: pcbURL); try LibraryFixture.schematic().write(to: schURL)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(pcbURL)
    let pcbTab = try #require(model.selectedTab), pcb = try #require(model.libraryViewers[pcbTab])
    await model.openFile(schURL)
    let schTab = try #require(model.selectedTab), sch = try #require(model.libraryViewers[schTab])
    for viewer in [pcb, sch] { await viewer.waitUntilLoaded() }
    try await until { pcb.scene != nil && sch.scene != nil && !pcb.isSceneLoading && !sch.isSceneLoading }
    return (model, folder, pcbTab, pcb, schTab, sch)
}

/// The iPad capsule lists the active tab's editing commands in order and runs the table's own commands.
@MainActor @Test func capsuleRunsTheTableCommands() async throws {
    let (model, folder, pcbTab, pcb, _, sch) = try await openLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    var places = 0
    let context = CommandContext(model: model, place: { places += 1 })
    func ids() -> [String] { EditorCommand.capsule(context).map(\.id) }
    func run(_ id: String) throws { EditorCommand.capsuleRun(try #require(EditorCommand.capsule(context).first { $0.id == id }), context) }
    func enabled(_ id: String) throws -> Bool { EditorCommand.capsuleEnabled(try #require(EditorCommand.all.first { $0.id == id }), context) }

    model.selectedTab = pcbTab
    // Q13: Align, Rotate, Delete and Properties moved to the selection bar's cluster.
    #expect(ids() == ["undo", "redo", "placeMenu", "multiSelect", "measure", "layers"])
    #expect(try !enabled("undo") && !enabled("redo") && !enabled("rotate"))
    // Place opens the shell's popup; a tool adds Stop Placing, which returns to selection.
    try run("placeMenu"); #expect(places == 1)
    pcb.tool = .pad
    #expect(ids().contains("stopPlacing"))
    try run("stopPlacing"); #expect(pcb.tool == .select && !ids().contains("stopPlacing"))
    // Multi-select is a toggle of the active library only.
    try run("multiSelect"); #expect(pcb.extendSelection && !sch.extendSelection && EditorCommand.capsule(context).first { $0.id == "multiSelect" }?.isOn?(context) == true)
    try run("multiSelect"); #expect(!pcb.extendSelection)
    // Rotate (the table's, as the menu runs it), then Undo and Redo through the capsule follow the history.
    let track = try #require(pcb.item?.board?.tracks.ids.first(where: { _ in true }))
    pcb.select(.track(track))
    #expect(try enabled("rotate") && enabled("delete") && enabled("properties"))
    try #require(EditorCommand.all.first { $0.id == "rotate" }).run(context)
    try await until { pcb.editState?.undoCount == 1 }
    #expect(try enabled("undo"))
    // A tap leaves the focused navigator filter focused: the capsule's Undo still undoes the library, while the menu's
    // Undo (Cmd-Z) keeps undoing the text first.
    let text = UndoManager()
    text.groupsByEvent = false; text.beginUndoGrouping(); text.registerUndo(withTarget: text) { _ in }; text.endUndoGrouping()
    do {
        let saved = EditorCommand.textUndo
        defer { EditorCommand.textUndo = saved }
        EditorCommand.textUndo = { text }
        try run("undo")
    }
    try await until { pcb.editState?.dirty == false }
    #expect(try text.canUndo && enabled("redo") && !enabled("undo"))
    do {
        let saved = EditorCommand.textUndo
        defer { EditorCommand.textUndo = saved }
        EditorCommand.textUndo = { text }
        try #require(EditorCommand.all.first { $0.id == "undo" }).run(context)
    }
    #expect(!text.canUndo && pcb.canRedo)
    #expect(await model.closeAll())

    // A PCB tab has Measure and Layers, which widens its layer rail; no tab, no capsule.
    let board = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: board, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: board) }
    try Data("""
        |RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|

        """.utf8).write(to: board.appending(path: "M.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=M.PcbDoc\n".utf8).write(to: board.appending(path: "M.PrjPcb"))
    let boards = BoardViewModel()
    let boardContext = CommandContext(model: boards)
    #expect(EditorCommand.capsule(boardContext).isEmpty)
    await boards.openProject(board.appending(path: "M.PrjPcb"))
    let project = try #require(boards.projects.first)
    boards.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
    #expect(EditorCommand.capsule(boardContext).map(\.id) == ["measure", "layers"])
    let layers = try #require(EditorCommand.capsule(boardContext).first { $0.id == "layers" })
    layers.run(boardContext)
    #expect(boardContext.pcb?.controls.railExpanded == true && layers.isOn?(boardContext) == true)
}

#if os(iOS)
/// A narrow window (a 320 pt Slide Over) scrolls the capsule sideways: placing buttons exceed the visible width.
@MainActor @Test func capsuleFitsANarrowWindow() async throws {
    let (model, folder, pcbTab, pcb, _, _) = try await openLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    model.selectedTab = pcbTab; pcb.tool = .pad
    let context = CommandContext(model: model)
    #expect(EditorCommand.capsule(context).count == 7)
    let host = UIHostingController(rootView: CommandCapsule().environment(\.editorContext, context))
    #expect(host.sizeThatFits(in: CGSize(width: 1000, height: 200)).width > 320)
    #expect(host.sizeThatFits(in: CGSize(width: 320, height: 200)).width <= 320)
    pcb.tool = .select
    #expect(await model.closeAll())
}
#endif
