import Foundation
import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditorWorkspace

/// The output request itself (`SchematicOutputRequest.data`, PDF) is a hosted app test: it lives in the app.
@MainActor @Test func schematicOutputRequestFollowsTheSelectedSheet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = folder.appending(path: "First.SchDoc"), project = folder.appending(path: "P.PrjPcb")
    try await SheetFile.create(at: first, size: .a4)
    try Data("[Design]\n[Document1]\nDocumentPath=First.SchDoc\n".utf8).write(to: project)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
    #expect(!model.canOutputSchematic)
    await model.openFile(project)
    model.selectedTab = try #require(model.sheetTab(named: first.lastPathComponent, in: project))
    #expect(model.canOutputSchematic)
    model.beginSchematicOutput(printing: true)
    #expect(model.schematicOutput?.printing == true && model.schematicOutput.map { DocumentStore.locator($0.sheet) } == DocumentStore.locator(first.path))
    model.selectedTab = nil
    #expect(!model.canOutputSchematic)
    await model.closeAll()
}
