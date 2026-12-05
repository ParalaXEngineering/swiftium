import CoreGraphics
import AltiumFormats
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditor
import SwiftiumEditorWorkspace

@Suite @MainActor struct ProjectParameterEditingTests {
    @Test(.isolatedSettings) func closingSceneWithProjectPropertiesOpenReleasesModel() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        weak var released: BoardViewModel?
        let draft: ProjectParametersDraft
        do {
            let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
            await model.createProject(in: folder, named: "Lifetime")
            model.showProjectProperties(try #require(model.projects.first).url)
            draft = try #require(model.projectProperties)
            await draft.load()
            try #require(draft.editor != nil)
            released = model
            // Scene teardown drops its model without closing the Properties draft first.
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while released != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
        #expect(draft.model == nil)
        #expect(!(await draft.save()))
    }


    @Test(.isolatedSettings, arguments: ["=Revision", "=missing+Revision", "=\"Revision\"", "=''+\"revision\""])
    func openSheetRefreshesProjectTextAndKeepsItDuringEditing(_ raw: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Text.PrjPcb"), sheetURL = folder.appending(path: "Sheet.SchDoc")
        let original = try SchematicDocument.newSheet()
        var label = SchematicNode.altiumDefault(.label)
        label.content = .text(raw); label.location = .init(x: 10_000_000, y: 10_000_000)
        try original.preservingData(SchematicEdit.add(label).apply(to: original.schematic)).write(to: sheetURL)
        let document = try await ProjectFile.create(at: url, parameters: [.init(name: "Revision", value: "A")])
        _ = try await ProjectFile.add(sheetURL, to: url, document: document)
        let model = BoardViewModel()
        await model.openProject(url)
        let project = try #require(model.projects.first)
        model.open(try #require(project.references.compactMap { DocumentTab(project: url, reference: $0) }.first))
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        @MainActor func wait(_ done: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            return done()
        }
        try #require(await wait { viewer.isCurrent && viewer.document != nil })
        let id = try #require(viewer.document?.nodes.ids.first { viewer.document?.nodes[$0]?.content == .text(raw) })
        // Border zones also contain A, B and C; wait for the edited label itself.
        func texts(_ objects: [PCBSceneObject]) -> [String] {
            objects.compactMap { object in
                guard object.identity.schematic == id, case let .text(text) = object.geometry else { return nil }
                return text.text
            }
        }
        try #require(await wait { texts(viewer.scene?.objects ?? []).contains("A") })
        let draft = ProjectParametersDraft(project: url, model: model)
        await draft.load()
        for value in ["B", "C"] {
            let version = viewer.setupVersion
            draft.rows[0].value = value
            #expect(await draft.save())
            try #require(await wait { texts(viewer.scene?.objects ?? []).contains(value) })
            #expect(viewer.setupVersion == version)
            let location = try #require(viewer.document?.nodes[id]?.location)
            // Grab rendered ink; the bounds' centre can lie in a glyph's hole or opening.
            let object = try #require(viewer.scene?.objects.first { $0.identity.schematic == id })
            let outline = SceneHit.outline(object.geometry), ink = outline.boundingBoxOfPath
            let center = ScenePoint(x: ink.midX, y: ink.midY), stroke = outline.currentPoint
            let start = SceneHit.hits(object, at: center, tolerance: 40_000) ? center : ScenePoint(x: stroke.x, y: stroke.y)
            #expect(SceneHit.hits(object, at: start, tolerance: 40_000))
            let end = ScenePoint(x: start.x + 1_000_000, y: start.y)
            viewer.select(id)
            try #require(viewer.beginGesture(start, tolerance: 40_000))
            viewer.updateGesture(end); await viewer.previewed()
            #expect(texts(viewer.controls.editOverlay).contains(value))
            #expect(!texts(viewer.controls.editOverlay).contains(raw))
            if value == "B" {
                // A parameter no text reads keeps the sheet's scene (DF-354): no reload under the drag.
                let revision = viewer.revision
                draft.rows.append(.init(name: "Custom", value: "Added during drag"))
                #expect(await draft.save())
                await viewer.previewed()
                #expect(viewer.revision == revision)
                #expect(texts(viewer.controls.editOverlay).contains(value))
            }
            viewer.endGesture(end); await viewer.editsApplied()
            try #require(await wait { viewer.isCurrent && viewer.document?.nodes[id]?.location.x == location.x + 1_000_000 })
            let sceneTexts = texts(viewer.scene?.objects ?? [])
            #expect(sceneTexts.contains(value))
        }
        #expect(await draft.save(history: false))
        #expect(await wait { texts(viewer.scene?.objects ?? []).contains("B") })
        #expect(await draft.save(history: true))
        #expect(await wait { texts(viewer.scene?.objects ?? []).contains("C") })
        viewer.grantSaveFolder(folder)
        #expect(await viewer.save())
        let reopened = try SchematicDocument(contentsOf: sheetURL).schematic
        #expect(reopened.nodes.ids.contains { reopened.nodes[$0]?.content == .text(raw) })
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func parameterDialogCommitsOneTransactionAndUndoRedoReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Properties")
        let project = try #require(model.projects.first), bytes = try Data(contentsOf: project.url)
        let draft = ProjectParametersDraft(project: project.url, model: model)
        await draft.load()
        draft.rows[0].name = "Renamed"; draft.rows[0].value = "A"; draft.rows.removeLast(); draft.rows.append(.init(name: "Custom", value: "value"))
        #expect(await draft.save())
        #expect(draft.undoCount == 1)
        #expect(model.projects.first?.session.parameters["RENAMED"] == "A")
        #expect(try ProjectDocument(contentsOf: project.url).parameters["CUSTOM"] == "value")
        let reopened = ProjectParametersDraft(project: project.url, model: model)
        await reopened.load()
        #expect(reopened.undoCount == 1)
        #expect(await reopened.save(history: false))
        #expect(try Data(contentsOf: project.url) == bytes)
        #expect(await reopened.save(history: true))
        #expect(model.projects.first?.session.parameters["RENAMED"] == "A")
        let saved = try Data(contentsOf: project.url)
        reopened.rows.append(.init(name: "Cancelled"))
        await reopened.cancel()
        #expect(try Data(contentsOf: project.url) == saved)
        _ = await model.closeAll()
    }

    @Test(.isolatedSettings) func failedParameterSaveKeepsDraftAndExternalFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Conflict")
        let project = try #require(model.projects.first)
        let draft = ProjectParametersDraft(project: project.url, model: model)
        await draft.load(); draft.rows[0].value = "Retain this draft"
        let external = try Data(contentsOf: project.url) + Data("; external change\n".utf8)
        try external.write(to: project.url)
        #expect(!(await draft.save()))
        #expect(draft.rows[0].value == "Retain this draft")
        #expect(model.error != nil)
        #expect(try Data(contentsOf: project.url) == external)
        await draft.cancel()
        #expect(try Data(contentsOf: project.url) == external)
        _ = try await draft.editor?.discard()
        let document = await draft.editor?.current.document.originalData, refreshed = ContinuousClock.now + .seconds(5)
        while (model.isLoading || model.projects.first?.session.document.originalData != document), ContinuousClock.now < refreshed { try await Task.sleep(for: .milliseconds(10)) }
        _ = await model.closeAll()
    }

    @Test(.isolatedSettings) func failedParameterSaveRetryKeepsInvalidTableEdits() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BoardViewModel()
        await model.createProject(in: folder, named: "Retry")
        let project = try #require(model.projects.first), bytes = try Data(contentsOf: project.url)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: project.url.path) }
        let draft = ProjectParametersDraft(project: project.url, model: model)
        await draft.load()
        draft.rows[0].value = "First attempt"
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: project.url.path)
        #expect(!(await draft.save()))
        #expect(draft.needsSave && draft.undoCount == 1)
        let pending = draft.saved, base = draft.base
        draft.rows[0].value = "Keep this later edit"
        draft.rows.append(.init(name: "", value: "Keep this unnamed row"))
        let invalid = draft.rows
        #expect(!(await draft.save()))
        #expect(draft.rows == invalid && draft.saved == pending && draft.base == base)
        #expect(draft.needsSave && draft.undoCount == 1 && model.error != nil)
        #expect(try Data(contentsOf: project.url) == bytes)
        #expect(await draft.editor?.parameterState().rows == pending)
        draft.rows[draft.rows.count - 1].name = "NewParameter"
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: project.url.path)
        #expect(await draft.save())
        #expect(!draft.needsSave && draft.undoCount == 2)
        let reopened = try ProjectDocument(contentsOf: project.url)
        #expect(reopened.parameterRows == draft.rows)
        #expect(reopened.parameters["NEWPARAMETER"] == "Keep this unnamed row")
        #expect(reopened.parameterRows[0].value == "Keep this later edit")
        #expect(await model.closeAll())
    }

}
