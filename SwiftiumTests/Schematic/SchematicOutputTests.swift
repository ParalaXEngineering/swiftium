import Foundation
import SwiftiumEditorSchematic
import SwiftiumEditor
import SwiftiumEditorLibrary
import CoreGraphics
import PDFKit
import Testing
import SwiftiumSession
import SwiftiumModel
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor @Test func schematicOutputCommandsCaptureCurrentTabAndExportProject() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = folder.appending(path: "First.SchDoc"), second = folder.appending(path: "Second.SchDoc"), project = folder.appending(path: "P.PrjPcb")
    try await SheetFile.create(at: first, size: .a4)
    try await SheetFile.create(at: second, size: .a3)
    try Data("[Design]\n[Document1]\nDocumentPath=First.SchDoc\n[Document2]\nDocumentPath=Second.SchDoc\n".utf8).write(to: project)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
    let context = CommandContext(model: model)
    let export = try #require(EditorCommand.all.first { $0.id == "exportPDF" }), printCommand = try #require(EditorCommand.all.first { $0.id == "print" })
    #expect(!export.isAvailable(context) && !printCommand.isAvailable(context))
    await model.openFile(project)
    let tab = try #require(model.sheetTab(named: second.lastPathComponent, in: project))
    model.selectedTab = tab
    #expect(export.isAvailable(context) && printCommand.isAvailable(context))
    export.run(context)
    let request = try #require(model.schematicOutput)
    #expect(request.sheet == second.path && !request.printing)
    model.selectedTab = model.sheetTab(named: first.lastPathComponent, in: project)
    let current = try #require(PDFDocument(data: try await request.data(currentSheet: true, monochrome: true)))
    let currentPage = try #require(current.page(at: 0))
    #expect(current.pageCount == 1 && abs(currentPage.bounds(for: .mediaBox).width - 1116) < 0.01)
    let all = try #require(PDFDocument(data: try await request.data(currentSheet: false, monochrome: false)))
    #expect(all.pageCount == 2)
    #if os(iOS)
    let provider = SchematicOutputRequest.shareProvider(data: try await request.data(currentSheet: true, monochrome: false), name: "Second")
    #expect(provider.suggestedName == "Second.pdf" && provider.registeredTypeIdentifiers.contains("com.adobe.pdf"))
    #endif
    #expect(abs(try #require(all.page(at: 0)).bounds(for: .mediaBox).width - 828) < 0.01)
    printCommand.run(context)
    #expect(model.schematicOutput?.printing == true && model.schematicOutput?.sheet == first.path)
    model.schematicOutput = nil
    model.selectedTab = nil
    #expect(!export.isAvailable(context))
    await model.closeAll()
}
