import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorWorkspace

@MainActor private func previewEditor() async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.error == nil && editor.scene != nil)
    await project.close()
    return (editor, url)
}

/// Tab into a pad's properties, then five field edits: each shows on the canvas at once (G5), and the overlay, built from the
/// edited pad alone, is what the whole edited item's scene draws of it.
@MainActor @Test(.isolatedSettings) func padFieldEditsPreviewWhatTheWholeItemSceneDraws() async throws {
    let (editor, url) = try await previewEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    editor.select(.pad(pad)); editor.beginProperties()
    let draft = try #require(editor.draft), state = try #require(editor.editState), id = try #require(editor.selectedItem)
    func expected() throws -> [PCBSceneObject] {
        let model = try draft.commands(includingParameters: false).reduce(try #require(editor.library)) { try $1.apply(to: $0) }
        let item = editor.drawn(try #require(model.items[id]))
        let scene = try LibraryScene.build(item, theme: DisplaySettings.theme)
        return (scene.objects + scene.drillOnly).filter { LibraryScene.object($0.identity, in: item) == .pad(pad) }
    }
    let initial = try expected()
    #expect(!initial.isEmpty && editor.controls.editOverlay == initial)
    for size in 61...65 {
        draft.fields["Size X"] = String(size)
        let overlay = editor.controls.editOverlay, want = try expected()
        #expect(overlay == want)
        #expect(overlay.contains { if case let .pad(_, extent, _, _, _) = $0.geometry { extent.x == Double(size) * 10_000 } else { false } })
    }
    editor.cancelEditing()
}

