import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditorLibrary
import SwiftUI
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
@testable import SwiftiumApp

@MainActor @Suite struct FindSimilarAppTests {
    private func workspaceFixture() async throws -> (BoardViewModel, DesignProbeWorkspace, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["A", "B"] {
            try schematicFixture(["|RECORD=31", "|RECORD=13|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
                "|RECORD=13|LOCATION.X=200|LOCATION.Y=0|CORNER.X=300|CORNER.Y=100"])
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        let file = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        try #require(await ready { model.projects.first?.snapshot != nil })
        let project = try #require(model.projects.first), tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        model.open(tab)
        let objects = try await project.session.similarObjects(), seed = try #require(objects.first { $0.match.kind == "Line" })
        let dialog = FindSimilarDialog(tab: tab, seed: seed)
        return (model, DesignProbeWorkspace(dialog: dialog), folder)
    }

    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func unifiedWorkspaceGeneratedLeftAndRightScreenshots() async throws {
        let (model, workspace, folder) = try await workspaceFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        workspace.dialog?.scope = .project; await workspace.refresh(model)
        let key = "designProbe.criteriaOnLeft", old = EditorSettings.store.object(forKey: key)
        defer { if let old { EditorSettings.store.set(old, forKey: key) } else { EditorSettings.store.removeObject(forKey: key) } }
        for left in [false, true] {
            EditorSettings.store.set(left, forKey: key)
            try await shot(DesignProbeView(model: model, workspace: workspace), size: .init(width: 1100, height: 760), name: "unified-probe-\(left ? "left" : "right")")
        }
        #expect(await model.closeAll())
    }
    private func ready(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
        return done()
    }
}
