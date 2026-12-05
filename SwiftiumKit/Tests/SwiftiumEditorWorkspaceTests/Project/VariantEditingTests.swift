import AltiumFormats
import SwiftiumEditorLibrary
import SwiftiumEditor
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor @Suite(.serialized) struct VariantEditingAppTests {
    @Test(.isolatedSettings) func notFittedEditChangesBOMSheetAndUndoWithoutSavingBase() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "S.SchDoc")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"])
        try bytes.write(to: sheet)
        let original = try await ProjectFile.create(at: file)
        _ = try await ProjectFile.add(sheet, to: file, document: original)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        #expect(await model.editVariant(.create("Lite"), project: file))
        model.selectVariant("Lite", of: file)
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        func ready(after revision: Int = -1) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while (viewer.isLoading || viewer.scene == nil || viewer.revision <= revision || model.projects[0].compiled?.variant != "Lite"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!viewer.isLoading && viewer.scene != nil && viewer.revision > revision && model.projects[0].compiled?.variant == "Lite")
        }
        try await ready()
        let scene = try #require(viewer.scene)
        #expect(try await model.projects[0].session.billOfMaterials(variant: "Lite").lines.filter(\.fitted).reduce(0) { $0 + $1.quantity } == 1)
        let revision = viewer.revision
        #expect(await model.editVariant(.unfit("Lite", designator: "R1", path: "\\PART0001"), project: file))
        try await ready(after: revision)
        let after = try #require(viewer.scene)
        #expect(after.objects.map(\.color) != scene.objects.map(\.color))
        #expect(model.projects[0].variantMatrix?.components.first?.fitting == [.notFitted])
        #expect(try await model.projects[0].session.billOfMaterials(variant: "Lite").lines.filter(\.fitted).reduce(0) { $0 + $1.quantity } == 0)
        #expect(model.variantHistory[file]?.dirty == true)
        #expect(try ProjectDocument(contentsOf: file).variantNames.isEmpty)
        model.open(DocumentTab(variantsOf: file))
        let context = CommandContext(model: model)
        try #require(EditorCommand.all.first { $0.id == "undo" }).run(context)
        let deadline = ContinuousClock.now + .seconds(15)
        while (model.variantHistory[file]?.undoCount != 1 || model.projects[0].variantMatrix?.components.first?.fitting != [.fitted]), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.projects[0].variantMatrix?.components.first?.fitting == [.fitted])
        let save = try #require(EditorCommand.all.first { $0.id == "save" })
        #expect(save.isEnabled(context))
        save.run(context)
        let savedDeadline = ContinuousClock.now + .seconds(10)
        while model.variantHistory[file]?.dirty != false, ContinuousClock.now < savedDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.variantHistory[file]?.dirty == false)
        #expect(try ProjectDocument(contentsOf: file).variantNames == ["Lite"])
        #expect(try Data(contentsOf: sheet) == bytes)
        #expect(await model.closeAll())
    }
}

extension VariantEditingAppTests {
    @Test(.isolatedSettings) func projectDiscardThenSheetCancelRetainsBothDrafts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31"]).write(to: sheet)
        let original = try await ProjectFile.create(at: file)
        _ = try await ProjectFile.add(sheet, to: file, document: original)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        #expect(await model.editVariant(.create("Lite"), project: file))
        let project = try #require(model.projects.first?.session), editor = try await project.sheetEditor(at: sheet.path)
        var label = SchematicNode.altiumDefault(.netLabel); label.content = .text("Unsaved")
        _ = try await editor.apply([.add(label)], base: await editor.current.token)
        let closing = Task { await model.closeAll() }
        func prompt(except previous: UUID? = nil) async throws -> CatalogClosePrompt {
            let deadline = ContinuousClock.now + .seconds(10)
            while (model.closePrompt == nil || model.closePrompt?.id == previous), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let prompt = try #require(model.closePrompt)
            try #require(prompt.id != previous)
            return prompt
        }
        let first = try await prompt(); #expect(first.name == "P.PrjPcb"); first.finish(.discard)
        let second = try await prompt(except: first.id); #expect(second.name == "S.SchDoc"); second.finish(.cancel)
        #expect(!(await closing.value))
        #expect(model.projects.count == 1)
        let parameters = try #require(await model.projectParameterEditor(for: file))
        #expect(await parameters.state().dirty)
        #expect(await editor.state().dirty)
        #expect(await parameters.current.document.variantNames == ["Lite"])
        _ = try await parameters.discard(); _ = try await editor.discard()
        let document = await parameters.current.document.originalData
        try await wait { !model.isLoading && model.projects[0].session.document.originalData == document }
        #expect(await model.closeAll())
    }
}

extension VariantEditingAppTests {
    private func fixture(multipart: Bool = false) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var records = ["|RECORD=31"]
        for unit in 1...(multipart ? 2 : 1) {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(unit)|LIBREFERENCE=DUAL|PARTCOUNT=\(multipart ? 3 : 2)|CURRENTPARTID=\(unit)|LOCATION.X=100|LOCATION.Y=100",
                "|RECORD=34|OWNERINDEX=\(owner)|TEXT=U1", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=Base",
                "|RECORD=14|OWNERINDEX=\(owner)|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"]
        }
        try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite").originalData.write(to: file)
        return file
    }
    private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }
    @Test(.isolatedSettings) func propertiesCancelPreservesPendingVariantsAndHistory() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        #expect(await model.editVariant(.unfit("Lite", designator: "U1", path: "\\PART0001"), project: file))
        let editor = try #require(await model.projectParameterEditor(for: file)), before = await editor.state()
        model.showProjectProperties(file)
        let draft = try #require(model.projectProperties)
        await draft.load(); draft.rows.append(.init(name: "Cancelled", value: "Draft"))
        await draft.cancel(); model.projectProperties = nil
        let after = await editor.state()
        #expect(after.document.originalData == before.document.originalData && after.version == before.version)
        #expect(after.dirty && after.undoCount == before.undoCount && after.redoCount == before.redoCount)
        #expect(model.projects[0].session.document.originalData == before.document.originalData)
        #expect(await model.editVariant(nil, project: file, history: false))
        #expect(try await editor.current.document.variant(named: "Lite").notFittedPaths.isEmpty)
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func windowsFollowSharedVariantsAndOnlyLastWindowMayDiscard() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = DocumentStore(), scopes = SecurityScopes()
        let first = BoardViewModel(scopes: scopes, store: store), second = BoardViewModel(scopes: scopes, store: store)
        await first.openProject(file); await second.openProject(file)
        second.selectVariant("Lite", of: file)
        let tab = try #require(second.sheetTab(named: "S.SchDoc", in: file)); second.open(tab)
        let viewer = try #require(second.viewers[tab])
        try await wait { viewer.scene != nil && second.projects[0].compiled?.variant == "Lite" }
        let revision = viewer.revision
        #expect(await first.editVariant(.unfit("Lite", designator: "U1", path: "\\PART0001"), project: file))
        try await wait { !second.isLoading && second.projects[0].variantMatrix?.components.first?.fitting == [.notFitted] && viewer.revision > revision }
        #expect(try await second.projects[0].session.billOfMaterials(variant: "Lite").lines.filter(\.fitted).isEmpty)
        #expect(second.variantHistory[file]?.dirty == true)
        #expect(await first.editVariant(.rename("Lite", to: "Small"), project: file))
        try await wait { !second.isLoading && second.projects[0].session.variantNames == ["Small"] && second.projects[0].selectedVariant == "Small" }
        #expect(await first.saveVariants(file))
        try await wait { second.variantHistory[file]?.dirty == false }
        let editor = try #require(await first.projectParameterEditor(for: file))
        #expect(await second.projectParameterEditor(for: file) === editor)
        #expect(await second.editVariant(.duplicate("Small", as: "Copy"), project: file))
        try await wait { !first.isLoading && first.projects[0].session.variantNames == ["Small", "Copy"] }
        let history = await editor.state().undoCount
        #expect(await first.closeAll())
        #expect(first.closePrompt == nil && second.projects.count == 1)
        let retained = await editor.state()
        #expect(retained.dirty && retained.undoCount == history)
        let closing = Task { await second.closeAll() }
        defer { second.closePrompt?.finish(.cancel); closing.cancel() }
        try await wait { second.closePrompt != nil }
        second.closePrompt?.finish(.discard)
        #expect(await closing.value)
        let discarded = await editor.state()
        #expect(!discarded.dirty && discarded.undoCount == 0)
        #expect(try ProjectDocument(contentsOf: file).variantNames == ["Small"])
    }
    @Test(.isolatedSettings, arguments: ["save", "discard", "cancel"], ["J.OutJob", "OutputJobs/J.OutJob"])
    func sharedOutJobClosePromptsLastWindowAndReleases(decision: String, relative: String) async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let job = file.deletingLastPathComponent().appending(path: relative)
        let bytes = Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=3\r\n".utf8)
        try FileManager.default.createDirectory(at: job.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: job)
        try ProjectDocument(contentsOf: file).addingDocument(path: relative.replacingOccurrences(of: "/", with: "\\")).originalData.write(to: file)
        let store = DocumentStore(), scopes = SecurityScopes()
        let first = BoardViewModel(scopes: scopes, store: store), second = BoardViewModel(scopes: scopes, store: store)
        await first.openProject(file); await second.openProject(file)
        let editor = try await store.outputJobEditor(at: job)
        _ = try await editor.apply([.init(.setEnabled(output: 1, false))], base: await editor.current.token)
        #expect(await first.closeAll())
        #expect(first.closePrompt == nil && second.projects.count == 1)
        #expect(try await store.outputJobEditor(at: job) === editor)
        let closing = Task { await second.closeProject(file) }
        defer { second.closePrompt?.finish(.cancel); closing.cancel() }
        try await wait { second.closePrompt != nil }
        #expect(second.closePrompt?.name == "J.OutJob")
        second.closePrompt?.finish(decision == "save" ? .save : decision == "discard" ? .discard : .cancel)
        await closing.value
        if decision == "cancel" {
            let pending = await editor.state()
            #expect(second.projects.count == 1 && pending.dirty)
            second.closePrompt = nil
            #expect(try await store.outputJobEditor(at: job) === editor)
            let discard = Task { await second.closeAll() }
            defer { second.closePrompt?.finish(.cancel); discard.cancel() }
            try await wait { second.closePrompt != nil }
            second.closePrompt?.finish(.discard)
            #expect(await discard.value)
        } else { #expect(second.projects.isEmpty) }
        let expected = decision == "save" ? Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "OutputEnabled1=1", with: "OutputEnabled1=0").utf8) : bytes
        #expect(try Data(contentsOf: job) == expected)
        let reopened = try await store.outputJobEditor(at: job)
        #expect(reopened !== editor)
        #expect(try await reopened.outputJob().groups[0].outputs[0].enabled == (decision != "save"))
    }
    @Test(.isolatedSettings) func multipartSheetActionChangesWholePackageAndUndo() async throws {
        let file = try fixture(multipart: true); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file); model.selectVariant("Lite", of: file)
        let tab = try #require(model.sheetTab(named: "S.SchDoc", in: file)); model.open(tab)
        let viewer = try #require(model.viewers[tab])
        try await wait { viewer.schematic != nil && model.projects[0].compiled?.variant == "Lite" }
        let schematic = try #require(viewer.schematic)
        viewer.select(try #require(SchematicObjects(schematic).components.first?.id))
        let part = try #require(model.selectedVariantComponent())
        #expect(await model.editVariant(.unfit("Lite", designator: part.reference, path: part.uniqueID), project: file))
        #expect(try await model.projects[0].session.billOfMaterials(variant: "Lite").lines.filter(\.fitted).isEmpty)
        #expect(try await model.projects[0].session.compiled(variant: "Lite").components.allSatisfy { !$0.fitted })
        #expect(await model.editVariant(nil, project: file, history: false))
        #expect(try await model.projects[0].session.billOfMaterials(variant: "Lite").lines.filter(\.fitted).map(\.quantity) == [1])
        #expect(await model.editVariant(.alternate("Lite", designator: part.reference, path: part.uniqueID,
            part: .init(comment: "Alternate", symbol: "Other", library: "L.SchLib", footprint: "FP")), project: file))
        #expect(try await model.projects[0].session.billOfMaterials(variant: "Lite").lines.map(\.comment) == ["Alternate"])
        #expect(try await model.projects[0].session.compiled(variant: "Lite").components.allSatisfy { $0.libraryReference == "Other" })
        #expect(await model.editVariant(nil, project: file, history: false))
        #expect(await model.closeAll())
    }
}


/// Q10: the part Properties modal's Variants tab replaces the selection bar's Variants menu.
extension VariantEditingAppTests {
    /// Properties open in one window follow a fitting changed in another (a variant-only publication).
    @Test(.isolatedSettings) func openPartPropertiesFollowAnotherWindowsVariantEdit() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = DocumentStore(), scopes = SecurityScopes()
        let first = BoardViewModel(scopes: scopes, store: store), second = BoardViewModel(scopes: scopes, store: store)
        await first.openProject(file); await second.openProject(file)
        let tab = try #require(first.sheetTab(named: "S.SchDoc", in: file)); first.open(tab)
        let viewer = try #require(first.viewers[tab])
        try await wait { viewer.schematic != nil && viewer.canEdit && first.projects.first?.variantMatrix != nil }
        viewer.select(try #require(SchematicObjects(try #require(viewer.schematic)).components.first?.id))
        viewer.beginProperties()
        let draft = try #require(viewer.draft)
        defer { viewer.cancelEditing() }
        let part = try #require(first.partVariants()?.component)
        #expect(part.fitting == [.fitted])
        #expect(await second.editVariant(.unfit("Lite", designator: part.reference, path: part.uniqueID), project: file))
        try await wait { !first.isLoading && first.partVariants()?.component.fitting == [.notFitted] && first.variantHistory[file]?.undoCount == 1 }
        #expect(viewer.draft === draft && first.error == nil)
        #expect(await second.editVariant(nil, project: file, history: false))
        try await wait { !first.isLoading && first.partVariants()?.component.fitting == [.fitted] }
        #expect(viewer.draft === draft)
        viewer.cancelEditing()
        #expect(await first.closeAll())
        #expect(await second.closeAll())
    }
}
