import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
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
@testable import SwiftiumApp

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

@MainActor @Test func templateSnapChangesPreserveUnchangedVisibleGridAndDialogCouplesUserChanges() async throws {
    let (model, viewer, _, folder) = try await openSheet(sheetOptions: "|SNAPGRIDSIZE=1|VISIBLEGRIDSIZE=5|VISIBLEGRIDON=T")
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(viewer.grid == 100_000 && viewer.visibleGrid == 500_000 && viewer.controls.grid == 500_000)
    var source = try SchematicDocument.newSheet().schematic
    let root = source.drawingOrder[0]
    var options = try #require(source.nodes[root])
    options.properties["SNAPGRIDSIZE"] = "2"
    options.properties["VISIBLEGRIDSIZE"] = "5"
    options.properties["VISIBLEGRIDON"] = "T"
    try source.nodes.update(root, to: options)
    #expect(await viewer.perform([.template(source, filename: "Grid.SchDot")], label: "Template"))
    #expect(await until { viewer.isCurrent && viewer.grid == 200_000 })
    #expect(viewer.visibleGrid == 500_000 && viewer.controls.grid == 500_000)
    await viewer.undo()
    #expect(await until { viewer.isCurrent && viewer.grid == 100_000 })
    #expect(viewer.visibleGrid == 500_000 && viewer.controls.grid == 500_000)
    await viewer.redo()
    #expect(await until { viewer.isCurrent && viewer.grid == 200_000 })
    #expect(viewer.visibleGrid == 500_000 && viewer.controls.grid == 500_000)
    let dialog = GridEditor(viewer: viewer)
    var unit = viewer.unit, snap = viewer.snap, showGrid = viewer.showGrid
    let settings = GridSettings(unit: Binding(get: { unit }, set: { unit = $0 }), grid: dialog.gridBinding,
                                snap: Binding(get: { snap }, set: { snap = $0 }), showGrid: Binding(get: { showGrid }, set: { showGrid = $0 }), schematic: true)
    #expect(settings.setStep("30"))
    #expect(viewer.grid == 30 * unit.ticks && viewer.visibleGrid == viewer.grid && viewer.controls.grid == viewer.grid)
    dialog.gridBinding.wrappedValue = 400_000
    #expect(viewer.grid == 400_000 && viewer.visibleGrid == 400_000 && viewer.controls.grid == 400_000)
    await viewer.undo()
    #expect(await until { viewer.isCurrent && !viewer.edited })
    #expect(await model.closeAll())
}

@Suite(.serialized) @MainActor struct SheetClipboardTests {
    @Test func nativeCanvasClipboardPreviewsCrossDocumentsCancelsAndUndoes() async throws {
        let (model, viewer, _, folder) = try await openSheet(extra: "|RECORD=25|LOCATION.X=20|LOCATION.Y=0|TEXT=Signal\n")
        let (otherModel, other, _, otherFolder) = try await openSheet()
        defer {
            SheetViewer.clipboard = nil
            try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder)
        }
        let canvas = BoardCanvasView(scene: try #require(viewer.scene), controls: viewer.controls)
        let targetCanvas = BoardCanvasView(scene: try #require(other.scene), controls: other.controls)
        viewer.controls.drawnRevision = nil
        other.controls.drawnRevision = nil
        defer { canvas.stop(); targetCanvas.stop() }
        let part = try #require(viewer.document?.drawingOrder.first { viewer.document?.nodes[$0]?.record == .component })
        viewer.select(part)
        canvas.copy(nil)
        #expect(await until { SheetViewer.clipboard != nil })
        let count = try #require(other.document).nodes.count
        targetCanvas.paste(nil); await other.clipboardApplied(); await other.previewed()
        #expect(other.pasted != nil && other.undoCount == 0 && other.document?.nodes.count == count)
        #expect(!other.controls.editOverlay.isEmpty)
        other.controls.onHover?(s(100, 100)); await other.previewed()
        let first = other.controls.editOverlay.first?.geometry.boundsCorners
        other.controls.onHover?(s(200, 200)); await other.previewed()
        #expect(other.controls.editOverlay.first?.geometry.boundsCorners != first)
        other.escape(); await other.previewed()
        #expect(other.pasted == nil && other.undoCount == 0 && other.document?.nodes.count == count && other.controls.editOverlay.isEmpty)
        targetCanvas.paste(nil); await other.clipboardApplied(); other.click(s(100, 100)); await other.editsApplied()
        #expect(await until { other.undoCount == 1 && other.isCurrent && other.document?.nodes.count == count + 3 })
        let copies = try #require(other.document).drawingOrder.filter { other.document?.nodes[$0]?.record == .component }
        #expect(copies.count == 2 && other.document?.nodes[copies.last!]?.location == p(100, 100))
        let designators = try #require(other.document).drawingOrder.compactMap { id -> String? in
            guard other.document?.nodes[id]?.record == .designator, case let .text(text)? = other.document?.nodes[id]?.content else { return nil }; return text
        }
        #expect(designators == ["R1", "R?"])
        await other.undo(); #expect(await until { other.undoCount == 0 && other.isCurrent && other.document?.nodes.count == count })
        await other.redo(); #expect(await until { other.undoCount == 1 && other.isCurrent && other.document?.nodes.count == count + 3 })
        // Cut uses the native responder and one delete transaction, including pins/designator.
        canvas.cut(nil)
        #expect(await until { viewer.undoCount == 1 && viewer.isCurrent && viewer.document?.nodes[part] == nil })
        await viewer.undo(); #expect(await until { viewer.undoCount == 0 && viewer.isCurrent && viewer.document?.nodes[part] != nil })
        viewer.select(part)
        let context = CommandContext(model: model), duplicate = try #require(EditorCommand.all.first { $0.id == "duplicate" })
        #expect(duplicate.shortcut?.key == "d" && duplicate.isEnabled(context))
        let textUndo = EditorCommand.textUndo
        EditorCommand.textUndo = { UndoManager() }
        #expect(!duplicate.isEnabled(context))
        EditorCommand.textUndo = textUndo
        duplicate.run(context); #expect(await until { viewer.pasted != nil })
        #expect(viewer.undoCount == 0)
        viewer.click(s(200, 200)); await viewer.editsApplied()
        #expect(await until { viewer.undoCount == 1 && viewer.isCurrent })
        await viewer.undo(); #expect(await until { viewer.undoCount == 0 && viewer.isCurrent })
        // A stale preview cannot silently rebase onto a later edit.
        viewer.pasteSelection(); await viewer.clipboardApplied()
        #expect(await viewer.perform([.parameters(["Changed":"yes"])], label: "Other edit"))
        #expect(await until { viewer.isCurrent })
        let before = try #require(viewer.document).nodes.count
        viewer.click(s(300, 300)); await viewer.editsApplied()
        #expect(viewer.error != nil && viewer.document?.nodes.count == before && viewer.undoCount == 1)
        await viewer.undo(); #expect(await until { viewer.undoCount == 0 && viewer.isCurrent })
        // Closing while a clipboard preview holds compiles releases the hold.
        viewer.pasteSelection(); await viewer.clipboardApplied(); #expect(viewer.pasted != nil)
        let tab = try #require(model.selectedTab)
        await model.closeTab(tab)?.value
        await viewer.compilesHeld.task?.value
        #expect(!model.tabs.contains(tab) && viewer.pasted == nil && !viewer.controls.placing)
        #expect(!viewer.compilesHeld.held)
        await other.undo(); #expect(await until { other.undoCount == 0 && other.isCurrent })
        #expect(await otherModel.closeAll())
    }
}

#if os(macOS)
@MainActor @Test func ownerNativeSelectAllBuildsOverlayAndInfoThroughProject() async throws {
    let (model, viewer, _, folder) = try await openSheet(project: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let scene = try #require(viewer.scene), sheet = try #require(viewer.schematic)
    #expect(await until { model.projects.first?.snapshot != nil })
    try #require(viewer.onSelect != nil)
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
    let canvas = BoardCanvasView(scene: scene, controls: viewer.controls)
    defer { canvas.stop() }
    canvas.frame = try #require(window.contentView).bounds
    window.contentView?.addSubview(canvas); canvas.layout()
    try #require(window.makeFirstResponder(canvas))
    viewer.select(nil)
    #expect(window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil) == true)
    let expected = Set(sheet.drawingOrder.filter { [.component, .wire].contains(sheet.nodes[$0]?.record) })
    #expect(viewer.selection == expected && expected.count == 2)
    #expect(viewer.controls.selection != nil && viewer.selectionInfo?.title == "2 objects")
    _ = await model.closeAll()
}
#endif

@MainActor @Test func sheetGridSnapPreferenceOnlyFillsAbsentSheetOption() async throws {
    let settings = TestSettings()
    try await EditorSettings.$testStore.withValue(settings) {
        let key = EditorSettings.snapKey(.grid, schematic: true)
        settings.defaults.set(false, forKey: key)
        let (model, viewer, _, folder) = try await openSheet()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!viewer.snap && viewer.document != nil)
        GridEditor(viewer: viewer).gridBinding.wrappedValue = 25_000
        #expect(viewer.visibleGrid == 25_000)
        var source = try SchematicDocument.newSheet().schematic
        let root = source.drawingOrder[0]
        var options = source.nodes[root]!
        options.properties["SNAPGRIDON"] = "T"
        try source.nodes.update(root, to: options)
        #expect(await viewer.perform([.template(source, filename: "Grid.SchDot")], label: "Template"))
        #expect(await until { viewer.snap && viewer.isCurrent })
        #expect(settings.defaults.object(forKey: key) as? Bool == false)
        await viewer.undo()
        #expect(settings.defaults.object(forKey: key) as? Bool == false)
        _ = model
    }
}
