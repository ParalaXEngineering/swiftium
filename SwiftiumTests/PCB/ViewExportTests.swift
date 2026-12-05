import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp

@MainActor @Test func viewExportCommandRendersPDFAndSVGAndRefusesPerspective3D() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
    let url = try PcbPrimitiveFixture.write(in: folder)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let command = try #require(EditorCommand.all.first { $0.id == "exportView" }), context = CommandContext(model: model)
    #expect(command.submenu == "Export" && !command.isAvailable(context))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.pcbViewers[$0] })
    for _ in 0..<400 where viewer.board == nil || viewer.isLoading { try await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.board != nil && command.isAvailable(context))
    func pages(_ data: Data) -> Int? { CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init)?.numberOfPages }

    command.run(context)
    var request = try #require(model.viewExport)
    #expect(request.refusal == nil && request.fileName.hasSuffix("-Top"))
    #expect(pages(try await request.data(.pdf)) == 1)
    #expect(String(decoding: try await request.data(.svg).prefix(80), as: UTF8.self).contains("<svg"))

    viewer.showing3D = true
    model.viewExport = nil
    command.run(context)
    request = try #require(model.viewExport)
    // Loading comes first: before the scene is built the camera is not the one the canvas will show.
    #expect(request.refusal == "Wait for the 3D view to finish loading" && request.fileName.hasSuffix("-3D-Top"))
    await #expect(throws: (any Error).self) { try await request.data(.pdf) }

    viewer.board3D.view.topView(bottom: false)
    model.viewExport = nil
    command.run(context)
    request = try #require(model.viewExport)
    #expect(request.refusal == "Wait for the 3D view to finish loading")
    await viewer.build3D()
    model.viewExport = nil
    command.run(context)
    request = try #require(model.viewExport)
    #expect(request.refusal == nil && request.solidPage == (1600, 1200))
    #expect(pages(try await request.data(.pdf)) == 1)

    viewer.board3D.explode = 0.5
    model.viewExport = nil
    command.run(context)
    request = try #require(model.viewExport)
    #expect(request.refusal == "Set Explode to 0 to export")
    await #expect(throws: (any Error).self) { try await request.data(.svg) }

    viewer.board3D.explode = 0
    viewer.board3D.canvasSize = CGSize(width: 500, height: 1000)
    viewer.board3D.view.orbit(dx: 0, dy: 0.2)
    model.viewExport = nil
    command.run(context)
    request = try #require(model.viewExport)
    #expect(request.refusal == "Use Orthographic Top View without tilting to export" && request.solidPage == (800, 1600))
    #expect(await model.closeAll())
}
