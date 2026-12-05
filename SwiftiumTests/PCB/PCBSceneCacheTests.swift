import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Test func memoryPressureDropsPCBContextRetentionWhileShownCanvasAndDocumentStayLive() async throws {
    let (folder, file) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appending(path: "Hidden.PcbDoc")
    try Data(oneTrackBoard()).write(to: other)
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n[Document2]\nDocumentPath=Hidden.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let store = DocumentStore(), model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)
    await model.openProject(folder)
    let project = try #require(model.projects.first), tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path == file.path })
    model.open(tab)
    let viewer = try #require(model.pcbViewers[tab])
    await viewer.waitUntilLoaded()
    let shown = try #require(viewer.board)
    let canvas = BoardCanvasView(scene: shown.scene, controls: viewer.controls, revision: viewer.revision)
    defer { canvas.stop() }
    let session = try await project.session.pcb(at: file.path)
    for index in 0..<4 { _ = try await session.scene(maskDefaults: (Int64(index), 0), text: .init(parameters: ["context": String(index)])) }
    #expect(await session.pcbSceneCacheState.idleContexts == 2)
    // The project's navigator nets load opens every listed board; let it finish so it cannot reopen Hidden after the evict.
    await model.background.wait(for: "navigator nets " + project.url.path)
    _ = try await project.session.pcb(at: other.path)
    await project.session.evict(keeping: [file.path])
    #expect(!(await project.session.isOpen(other.path)))
    let serial = await store.liveSerial(DocumentStore.locator(file.path)), version = await session.current.token, revision = viewer.revision
    await model.relieveMemoryPressure()
    let state = await session.pcbSceneCacheState
    #expect(state.idleContexts == 0 && state.builders == 0 && state.results == 0)
    #expect(await store.retainedPCBPickerCount == 0)
    #expect(await store.liveSerial(DocumentStore.locator(file.path)) == serial)
    #expect(!(await project.session.isOpen(other.path)))
    #expect(await session.current.token == version)
    #expect(!(await session.isRetired))
    #expect(viewer.revision == revision && canvas.scene.document == shown.scene.document)
    #expect(canvas.scene.objects.map(\.identity) == shown.scene.objects.map(\.identity))
    #expect(await model.closeAll())
}
