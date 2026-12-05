import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp

@MainActor @Test func pcbComponentParametersReachTheSelectionBarAndProperties() async throws {
    let (folder, file) = try pcbProject(Array(PCBViewerFixture.board()))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.model == nil { try await Task.sleep(for: .milliseconds(25)) }
    let board = try #require(viewer.model), id = try #require(board.components.ids.first(where: { _ in true }))
    viewer.selection = [.component(id)]
    let info = try #require(viewer.selectionInfo)
    #expect(info.parameters == [.init("Comment", "Controller"), .init("ComponentLink1URL", "https://example.com/part.pdf"), .init("Maker", "Müller")])
    let bar = SelectionBar.Display(info)
    #expect(bar.parameters.map(\.field) == [.init("Maker", "Müller")])
    #expect(bar.info.links.map(\.target) == ["https://example.com/part.pdf"])
    #expect(SelectionBar.secondTitle(info.kind).title == "Parameters")
    #expect(PcbObjectProperties(info: info).info.parameters == info.parameters)
    #expect(ObjectInfo.pcb(.component(id), in: board, layerName: viewer.name(of:))?.parameters == info.parameters)
    #expect(viewer.board?.has3D == true && file.lastPathComponent == "B.PcbDoc")
    await project.close()
}
