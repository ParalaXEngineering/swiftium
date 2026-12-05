import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp

@MainActor private func refreshWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(predicate())
}
@MainActor private func refreshEditor(_ bytes: Data, schematic: Bool = false) async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib"); try bytes.write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    try await refreshWait { (editor.scene != nil && !editor.isSceneLoading) || editor.error != nil }
    #expect(editor.error == nil)
    await project.close()
    return (editor, url)
}

/// Tab then Esc on a pad: the canvas hides the pad through the scene renderer's hide mask (`controls.hidden`, set with the edit
/// overlay) and shows it again the same way, with no scene revision, no renderer build and no frame of the scene without the
/// pad (F2, F7, G4).
@MainActor @Test func escapeFromPadEditModeShowsTheUnhiddenRendererWithoutABuild() async throws {
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    let (editor, url) = try await refreshEditor(LibraryFixture.pcb(stackPads: true))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canvas = BoardCanvasView(scene: try #require(editor.scene), controls: editor.controls, revision: editor.revision)
    defer { canvas.stop() }
    let base = editor.revision
    try await refreshWait { canvas.drawnRevision == base }
    let baseBuild = try #require(editor.controls.retainedRenderer?.build), baseRenderer = canvas.renderer

    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    editor.select(.pad(pad)); editor.beginProperties()
    #expect(editor.hidden == [.pad(pad)] && editor.revision == base && editor.controls.hidden == [.pcb(.init(.pads, pad.slot))])
    canvas.refreshSelection()
    #expect(canvas.hiddenShown == editor.controls.hidden && !canvas.editShown.isEmpty && (baseRenderer?.hidden ?? canvas.hiddenShown) == canvas.hiddenShown) // no Metal renderer on the simulator fallback, which filters by hiddenShown
    #expect(editor.controls.retainedRenderer?.build === baseBuild && canvas.renderer === baseRenderer && canvas.drawnRevision == base)

    editor.cancelEditing()
    #expect(editor.hidden.isEmpty && editor.revision == base && editor.controls.hidden.isEmpty)
    canvas.refreshSelection()
    // Shown again in the same update, by the renderer built before Tab.
    #expect(canvas.hiddenShown.isEmpty && canvas.editShown.isEmpty && baseRenderer?.hidden ?? [] == [])
    #expect(editor.controls.retainedRenderer?.build === baseBuild && canvas.renderer === baseRenderer && canvas.drawnRevision == base)
}
