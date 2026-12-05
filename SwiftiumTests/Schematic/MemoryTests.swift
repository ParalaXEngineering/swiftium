import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic
@testable import SwiftiumApp

/// A project of `sheets` sheets; sheet `s` holds `nets` resistors, each pin 1 on its own power port `N<s>_<i>`.
private func writeSheets(_ sheets: Int, nets: Int = 1) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for s in 0..<sheets {
        var records = ["|RECORD=31"]
        for i in 0..<nets {
            let owner = records.count, x = i * 100
            records += ["|RECORD=1|UNIQUEID=\(String(format: "%04d%04d", s, i))", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(i + 1)",
                        "|RECORD=2|OWNERINDEX=\(owner)|LOCATION.X=\(x)|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
                        "|RECORD=17|TEXT=N\(s)_\(i)|LOCATION.X=\(x + 10)|LOCATION.Y=0"]
        }
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: folder.appending(path: "S\(s).SchDoc"))
    }
    try Data(("[Design]\n" + (0..<sheets).map { "[Document\($0 + 1)]\nDocumentPath=S\($0).SchDoc\n" }.joined()).utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

@MainActor private func open(_ folder: URL) async throws -> (BoardViewModel, BoardViewModel.OpenProject) {
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    #expect(await until { model.projects.first?.compiled != nil })
    return (model, project)
}

private func tabs(of project: BoardViewModel.OpenProject) -> [DocumentTab] {
    project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
}

/// Only the `rendererLimit` most recently shown tabs keep their canvas renderers; memory pressure keeps the shown tab's only.
@MainActor @Test func onlyRecentlyShownTabsKeepTheirRenderers() async throws {
    let folder = try writeSheets(6)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project) = try await open(folder)
    let sheets = tabs(of: project)
    for tab in sheets {
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        #expect(await until { viewer.scene != nil })
        // The tab's canvas, as the shell shows it: it starts the tab's retained renderer build.
        BoardCanvasView(scene: try #require(viewer.scene), controls: viewer.controls, revision: viewer.revision).stop()
        #expect(model.renderersKept.count <= model.rendererLimit)
    }
    #expect(Set(model.renderersKept) == Set(sheets.suffix(model.rendererLimit)))
    // Shown again: it builds a renderer anew and becomes the most recent.
    model.selectedTab = sheets[0]
    let viewer = try #require(model.viewers[sheets[0]])
    BoardCanvasView(scene: try #require(viewer.scene), controls: viewer.controls, revision: viewer.revision).stop()
    #expect(model.renderersKept.count == model.rendererLimit && model.renderersKept.contains(sheets[0]) && !model.renderersKept.contains(sheets[2]))
    await model.relieveMemoryPressure()
    #expect(model.renderersKept == [sheets[0]])
}
