import AltiumFormats
import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor private func annotationReady(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}
private func annotationData(_ designator: String) -> Data {
    schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)"])
}
private func annotationValues(_ sheet: Schematic) -> [String] {
    sheet.nodes.ids.compactMap { id in
        guard let node = sheet.nodes[id], node.record == .designator, case let .text(text) = node.content else { return nil }
        return text
    }
}

/// The actual Tools command opens a review, covers all project sheets and applies one history step to each.
@MainActor @Test func annotationMenuReviewsProjectAndCurrentSheet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let a = folder.appending(path: "A.SchDoc"), b = folder.appending(path: "B.SchDoc")
    try annotationData("R?").write(to: a); try annotationData("R?").write(to: b)
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = BoardViewModel(), context = CommandContext(model: model)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
    #expect(await annotationReady { model.canAnnotate })
    let command = try #require(EditorCommand.all.first { $0.id == "annotate" })
    #expect(command.isAvailable(context) && command.isEnabled(context))
    command.run(context)
    let dialog = try #require(model.annotation); await dialog.refresh()
    #expect(dialog.order == .acrossThenDown && !dialog.currentSheet)
    #expect(dialog.plan?.changes.map(\.proposed) == ["R1", "R2"])
    let first = try await project.session.sheetEditor(at: a.path), second = try await project.session.sheetEditor(at: b.path)
    #expect(await first.state().undoCount == 0)
    dialog.currentSheet = true
    #expect(!dialog.canAccept && dialog.plan == nil)
    await dialog.update()
    #expect(dialog.plan?.changes.map(\.proposed) == ["R1"])
    dialog.currentSheet = false; await dialog.update()
    model.acceptAnnotation(dialog)
    #expect(await annotationReady { model.annotation == nil })
    #expect(annotationValues(await first.current.document.schematic) == ["R1"])
    #expect(annotationValues(await second.current.document.schematic) == ["R2"])
    #expect(await first.state().undoCount == 1)
    #expect(await second.state().undoCount == 1)
    _ = try await first.undo(); _ = try await second.undo()
    #expect(await model.closeAll())
}

/// Reset menu and Reset All propose changes; Cancel is clean, Update after Reset All numbers again, stale Accept refuses.
@MainActor @Test func annotationResetCancelRenumberAndStaleReview() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "A.SchDoc"), original = annotationData("R9")
    try original.write(to: url)
    let model = BoardViewModel(), context = CommandContext(model: model)
    await model.openDocument(url)
    #expect(await annotationReady { model.canAnnotate })
    let project = try #require(model.projects.first), tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
    let editor = try await project.session.sheetEditor(at: url.path)
    let reset = try #require(EditorCommand.all.first { $0.id == "annotateAll" }), annotate = try #require(EditorCommand.all.first { $0.id == "annotate" })
    reset.run(context)
    let cancelled = try #require(model.annotation); await cancelled.refresh()
    #expect(cancelled.plan?.changes.map(\.proposed) == ["R?"])
    model.annotation = nil
    #expect(await !editor.state().dirty)
    reset.run(context)
    let clearing = try #require(model.annotation); await clearing.refresh(); model.acceptAnnotation(clearing)
    #expect(await annotationReady { model.annotation == nil })
    #expect(annotationValues(await editor.current.document.schematic) == ["R?"])
    #expect(await annotationReady { model.canAnnotate })
    annotate.run(context)
    let numbering = try #require(model.annotation); await numbering.refresh(); model.acceptAnnotation(numbering)
    #expect(await annotationReady { model.annotation == nil })
    #expect(annotationValues(await editor.current.document.schematic) == ["R1"])
    _ = try await editor.undo(); _ = try await editor.undo()
    #expect(await annotationReady { model.canAnnotate })
    annotate.run(context)
    let renumbering = try #require(model.annotation); await renumbering.refresh()
    #expect(renumbering.message == "No designators need changes.")
    await renumbering.resetAll()
    #expect(renumbering.plan?.changes.map(\.proposed) == ["R?"])
    await renumbering.update()
    #expect(renumbering.plan?.changes.map(\.proposed) == ["R1"])
    #expect(annotationValues(await editor.current.document.schematic) == ["R9"])
    let current = await editor.current.document.schematic
    let id = try #require(current.nodes.ids.first { current.nodes[$0]?.record == .designator })
    var node = current.nodes[id]!; node.content = .text("R8")
    _ = try await editor.apply([.replace(id, node)], base: await editor.current.token)
    model.acceptAnnotation(renumbering)
    #expect(await annotationReady { renumbering.message?.contains("Sheets changed") == true })
    #expect(model.annotation === renumbering && !renumbering.canAccept)
    #expect(annotationValues(await editor.current.document.schematic) == ["R8"])
    await renumbering.update(); model.acceptAnnotation(renumbering)
    #expect(await annotationReady { model.annotation == nil })
    #expect(annotationValues(await editor.current.document.schematic) == ["R1"])
    _ = try await editor.undo(); _ = try await editor.undo()
    #expect(await annotationReady { model.canAnnotate })
    viewer.tool = .wire
    #expect(!annotate.isEnabled(context))
    annotate.run(context)
    #expect(model.error?.contains("no active tool") == true)
    viewer.tool = .select
    #expect(try Data(contentsOf: url) == original)
    #expect(await model.closeAll())
}

/// Refusal is exposed in the modal, with no edits, through the menu path for an incomplete project.
@MainActor @Test func annotationMenuShowsMissingSheetRefusal() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = URL(filePath: String(cString: realpath(folder.path, nil))).appending(path: "A.SchDoc"); try annotationData("R?").write(to: url)
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=Lost.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = BoardViewModel(); await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path == url.path }))
    #expect(await annotationReady { model.canAnnotate })
    try #require(EditorCommand.all.first { $0.id == "annotate" }).run(CommandContext(model: model))
    let dialog = try #require(model.annotation); await dialog.refresh()
    #expect(dialog.message?.contains("Lost.SchDoc") == true && !dialog.canAccept)
    let editor = try await project.session.sheetEditor(at: url.path)
    #expect(await !editor.state().dirty)
    #expect(!(await model.closeAll()) && dialog.message == "Accept or Cancel annotation before closing.")
    model.annotation = nil
    #expect(await model.closeAll())
}

/// A package spanning sheets refuses current-sheet scope visibly before any mutation.
@MainActor @Test func annotationMenuShowsUnnumberedPackageScopeRefusal() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for (name, part) in [("A.SchDoc", 1), ("B.SchDoc", 2)] {
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA|PARTCOUNT=3|LIBREFERENCE=Dual|CURRENTPARTID=\(part)",
                              "|RECORD=34|OWNERINDEX=1|TEXT=U?"]).write(to: folder.appending(path: name))
    }
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let model = BoardViewModel(), context = CommandContext(model: model)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
    #expect(await annotationReady { model.canAnnotate })
    try #require(EditorCommand.all.first { $0.id == "annotate" }).run(context)
    let dialog = try #require(model.annotation); await dialog.refresh()
    dialog.currentSheet = true; await dialog.update()
    #expect(dialog.message?.contains("parts on another sheet") == true)
    #expect(!dialog.canAccept && dialog.plan == nil)
    for name in ["A.SchDoc", "B.SchDoc"] {
        let editor = try await project.session.sheetEditor(at: folder.appending(path: name).path)
        #expect(annotationValues(await editor.current.document.schematic) == ["U?"])
        #expect(await editor.state().undoCount == 0)
    }
    model.annotation = nil
    #expect(await model.closeAll())
}
