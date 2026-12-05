import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor @Suite struct ProjectSummaryTests {

    @Test(.isolatedSettings) func loadingRefusesParameterWritesWithReasonAndRetainsTheDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.createProject(in: folder, named: "Loading")
        let project = try #require(model.projects.first), bytes = try Data(contentsOf: project.url)
        model.showProjectProperties(project.url)
        let draft = try #require(model.projectProperties)
        await draft.load()
        draft.rows[0].value = "Keep this edit"
        let other = folder.appending(path: "Other.PrjPcb")
        _ = try await ProjectFile.create(at: other)
        let gate = AsyncStream<Void>.makeStream()
        var entered = false
        model.beforeOpening = { _ in entered = true; for await _ in gate.stream { break } }
        let opening = Task { await model.openProject(other) }
        defer { gate.continuation.finish() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(entered && model.isLoading)
        #expect(!(await draft.save()))
        #expect(model.error?.contains("Wait for the current file or project update") == true)
        #expect(draft.rows[0].value == "Keep this edit" && draft.undoCount == 0)
        #expect(try Data(contentsOf: project.url) == bytes)
        gate.continuation.finish(); await opening.value
        model.beforeOpening = nil
        #expect(!model.isLoading)
        #expect(await draft.save())
        #expect(!model.isLoading && model.error == nil && draft.undoCount == 1)
        let parameters = try #require(model.projects.first { $0.url == project.url }).session.parameters
        #expect(parameters[draft.rows[0].name.uppercased()] == "Keep this edit")
        model.projectProperties = nil
        #expect(await model.closeAll())
    }

}
