#if os(macOS)
import AppKit
#endif
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
@testable import SwiftiumRender
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp

/// B3 the shell on a board tab (`BoardEditController` as `CommandContext.editor`), on the generated binary board
/// (`PcbPrimitiveFixture`): Track(0) free at y 0 from x 0 to 100 mil, Via(0) at (300, 0) mil.
@MainActor @Suite struct BoardEditingTests {
    private struct Opened { let model: BoardViewModel, folder: URL, file: URL, pcb: DocumentTab, viewer: PcbViewer, board: PcbConstraintsModel }

    private func until(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready(), sourceLocation: sourceLocation)
    }

    /// The board's project with its PCB tab open and selected, the viewer and its board editor loaded.
    private func open() async throws -> Opened {
        let (folder, file) = try pcbProject(Array(PcbPrimitiveFixture.data)), url = folder.appending(path: "P.PrjPcb")
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb]), board = try #require(model.pcbConstraints(for: pcb))
        try await until { viewer.board != nil && !viewer.isLoading && board.editor != nil && board.stackup != nil }
        return Opened(model: model, folder: folder, file: file, pcb: pcb, viewer: viewer, board: board)
    }

    private func close(_ b: Opened) async {
        let answering = Task { while !Task.isCancelled { b.model.closePrompt?.finish(.discard); b.model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
        defer { answering.cancel() }
        #expect(await b.model.closeAll())
        try? FileManager.default.removeItem(at: b.folder)
    }

    private func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
    private func track(_ board: Board?) -> [Int64]? { board.flatMap { b in TrackID(b.document, 0).flatMap { b.tracks[$0] }.map { [$0.startX, $0.startY, $0.endX, $0.endY] } } }
    private func trackRef(_ b: Opened) throws -> ObjectRef { .primitive(try #require(b.viewer.model?.document), PrimitiveRef(.tracks, 0)) }

    /// A move through the controller, then the menu's Undo, Redo and Save: all on the board's one editing session, the one the
    /// Layer Stack and Rules tabs and Properties use; the saved file reopens with the move.
    @Test func menuSaveUndoAndRedoActOnTheBoardsOneSession() async throws {
        let b = try await open()
        let context = CommandContext(model: b.model), controls = b.viewer.controls, before = try #require(b.viewer.board?.version)
        #expect((context.editor as? BoardEditController) === b.viewer.editor && b.viewer.editor.constraints === b.board)
        #expect(b.model.pcbConstraints(for: DocumentTab(stackupOf: b.pcb)) === b.board && b.model.pcbConstraints(for: DocumentTab(rulesOf: b.pcb)) === b.board)
        b.viewer.select(try trackRef(b))
        #expect(controls.onEditBegin?(ScenePoint(x: 500_000, y: 0), 1_000, false) == true)
        controls.onEditChange?(ScenePoint(x: 550_000, y: 10_000))
        controls.onEditEnd?(ScenePoint(x: 600_000, y: 30_000))
        // Snap on at 5 mil (DF-810): the grabbed start (0, 0) plus (10, 3) mil lands on (10, 5) mil.
        let moved: [Int64] = [100_000, 50_000, 1_100_000, 50_000], original: [Int64] = [0, 0, 1_000_000, 0]
        try await until { b.board.canUndo && b.viewer.board?.version != before && b.viewer.board?.version == b.board.shownVersion }
        #expect(track(b.viewer.model) == moved && track(b.board.board) == moved)
        #expect(try command("save").isEnabled(context) && context.editor?.canSave == true && context.editor?.canUndo == true)
        // Properties keeps the PCB Properties modal on a board tab.
        b.viewer.select(try trackRef(b))
        var opened = false
        let properties = CommandContext(model: b.model, pcbProperties: { opened = true })
        #expect(try command("properties").isAvailable(properties) && command("properties").isEnabled(properties))
        try command("properties").run(properties)
        #expect(opened)

        try command("undo").run(context)
        try await until { track(b.viewer.model) == original && b.viewer.board?.version == b.board.shownVersion }
        #expect(b.board.canRedo && context.editor?.canRedo == true && track(b.board.board) == original)
        try command("redo").run(context)
        try await until { track(b.viewer.model) == moved && b.viewer.board?.version == b.board.shownVersion }
        try command("save").run(context)
        try await until { !b.board.dirty }
        #expect(b.board.error == nil && b.viewer.editor.error == nil)
        let reopened = try await ProjectSession.open(b.folder.appending(path: "P.PrjPcb"), store: DocumentStore())
        let saved = try await reopened.pcbEditor(at: b.file.path).state().board
        #expect(track(saved) == moved)
        await reopened.close()
        await close(b)
    }

    /// A drag start, its samples and Escape change only the edit overlay and the hide mask on a board: no renderer is built and
    /// the board version stays.
    @Test func aBoardDragAndEscapeBuildNoRenderer() async throws {
        try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
        let b = try await open()
        let shown = try #require(b.viewer.board), controls = b.viewer.controls
        let canvas = BoardCanvasView(scene: shown.scene, controls: controls, revision: b.viewer.revision)
        defer { canvas.stop() }
        try await until { canvas.drawnRevision == b.viewer.revision }
        let build = controls.retainedRenderer?.build, renderer = canvas.renderer
        b.viewer.select(try trackRef(b))
        Perf.resetCounts()
        #expect(controls.onEditBegin?(ScenePoint(x: 500_000, y: 0), 1_000, false) == true)
        for step in 1...5 { controls.onEditChange?(ScenePoint(x: 500_000 + 20_000 * Double(step), y: 6_000 * Double(step))) }
        await b.viewer.editor.previewed()
        canvas.refreshSelection()
        #expect(!controls.hidden.isEmpty && canvas.hiddenShown == controls.hidden && !canvas.editShown.isEmpty)
        controls.onEditCancel?()
        await b.viewer.editor.previewed()
        canvas.refreshSelection()
        #expect(controls.hidden.isEmpty && canvas.hiddenShown.isEmpty && canvas.editShown.isEmpty)
        #expect((Perf.counts()["canvas.renderer"] ?? 0) == 0, "\(Perf.counts())")
        #expect(controls.retainedRenderer?.build === build && canvas.renderer === renderer)
        #expect(b.viewer.board?.version == shown.version && !b.board.dirty)
        await close(b)
    }

    /// An arrow key on the canvas (the Mac's key event, the iPad's arrow entry `pressesBegan` calls) moves the selected track one
    /// 5 mil grid step up, as one Move that the menu's Undo restores.
    @Test func anArrowKeyMovesTheSelectionOneGridStep() async throws {
        try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
        let b = try await open()
        let context = CommandContext(model: b.model), controls = b.viewer.controls
        let canvas = BoardCanvasView(scene: try #require(b.viewer.board).scene, controls: controls, revision: b.viewer.revision)
        defer { canvas.stop() }
        try await until { canvas.drawnRevision == b.viewer.revision }
        b.viewer.select(try trackRef(b))
        #if os(macOS)
        let up = String(Character(try #require(UnicodeScalar(NSUpArrowFunctionKey))))
        canvas.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                           characters: up, charactersIgnoringModifiers: up, isARepeat: false, keyCode: 126)))
        #else
        #expect(canvas.arrowKey(0, 1, shift: false))
        #endif
        try await until { track(b.viewer.model) == [0, 50_000, 1_000_000, 50_000] && b.viewer.board?.version == b.board.shownVersion }
        #expect(b.board.canUndo && b.viewer.editor.error == nil)
        try command("undo").run(context)
        try await until { track(b.viewer.model) == [0, 0, 1_000_000, 0] && b.viewer.board?.version == b.board.shownVersion }
        await close(b)
    }

    /// `CommandContext.editor` is the board controller on a binary board's 2D view (with grid and snap (DF-810), the
    /// board's Place tools (track, arc, via, pad, fill, region, text) and the capsule's Undo, Redo, Place and Multi-select), nil in 3D and on an ASCII board; a refused press shows in the
    /// window's banner (DF-812).
    @Test func theShellEditorIsTheBoardControllerOnABinaryBoardOnly() async throws {
        let b = try await open()
        let context = CommandContext(model: b.model)
        #expect(context.editor is BoardEditController && context.drawingEditor == nil)
        #expect(EditorShell(model: b.model).gridCommand != nil)
        #expect(try command("grid").isAvailable(context) && command("snap").isAvailable(context) && !command("saveCopy").isAvailable(context) && !command("rotate").isAvailable(context))
        let placeable = Set(EditorCommand.all.filter { $0.id.hasPrefix("place.") && $0.isAvailable(context) }.map(\.id))
        #expect(placeable == Set(BoardDelta.placementTools.map { "place." + $0.rawValue + ($0 == .text ? ".pcb" : "") }), "\(placeable)")
        #expect(EditorCommand.all.contains { $0.id.hasPrefix("grid.") && $0.isAvailable(context) })
        // A press on a locked track refuses the move, and the banner says why.
        b.viewer.select(.primitive(try #require(b.viewer.model?.document), PrimitiveRef(.tracks, 3)))
        #expect(b.viewer.controls.onEditBegin?(ScenePoint(x: 500_000, y: 1_500_000), 1_000, false) == false)
        #expect(b.model.canvasError?.contains("Locked") == true)
        b.model.canvasError = nil; b.viewer.select(Set(), extending: false)
        let capsule = EditorCommand.capsule(context).map(\.id)
        #expect(capsule.contains("undo") && capsule.contains("redo") && capsule.contains("multiSelect") && capsule.contains("placeMenu"), "\(capsule)")
        // Multi-select: a click adds to the selection without Shift.
        try command("multiSelect").run(context)
        #expect(b.viewer.editor.extendSelection)
        _ = b.viewer.controls.onPick?(ScenePoint(x: 500_000, y: 0), 1_000, false)
        _ = b.viewer.controls.onPick?(ScenePoint(x: 3_000_000, y: 0), 1_000, false)
        let document = try #require(b.viewer.model?.document)
        #expect(b.viewer.selection == [.primitive(document, PrimitiveRef(.tracks, 0)), .primitive(document, PrimitiveRef(.vias, 0))])
        b.viewer.showing3D = true
        #expect(context.editor == nil)
        b.viewer.showing3D = false
        await close(b)

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ascii = folder.appending(path: "Board.PcbDoc")
        try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8).write(to: ascii)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openFile(ascii)
        let viewer = try #require(model.selectedTab.flatMap { model.pcbViewers[$0] })
        #expect(viewer.editor.constraints == nil && CommandContext(model: model).editor == nil)
        #expect(await model.closeAll())
    }
}
