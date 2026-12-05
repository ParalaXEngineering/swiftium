import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace

@MainActor @Suite(.serialized) struct ProjectERCOptionsAppTests {
    @Test(.isolatedSettings) func projectOptionsRaiseMatrixWarningToErrorAndCompile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
            "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=4|TEXT=U2",
            "|RECORD=2|OWNERINDEX=4|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10"]).write(to: folder.appending(path: "S.SchDoc"))
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        #expect(try await model.projects[0].session.compiled().violations.first { $0.message.contains("conflicts with") }?.severity == .warning)
        model.showProjectProperties(file)
        let draft = try #require(model.projectProperties); await draft.load()
        let changed = draft.options.setConnectionLevel("E", row: 1, column: 2); #expect(changed)
        #expect(await draft.save())
        #expect(try await model.projects[0].session.compiled().violations.first { $0.message.contains("conflicts with") }?.severity == .error)
        #expect(try ProjectDocument(contentsOf: file).ercOptions == draft.options)
        for level: Character in ["W", "N"] {
            let changed = draft.options.setConnectionLevel(level, row: 1, column: 2); #expect(changed)
            #expect(await draft.save())
            let conflicts = try await model.projects[0].session.compiled().violations.filter { $0.message.contains("conflicts with") }
            #expect(conflicts.count == (level == "N" ? 0 : 1))
            if level == "W" { #expect(conflicts.first?.severity == .warning) }
        }
        model.projectProperties = nil
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func projectOptionsDraftingLevelsDisableAndEscalateCompileMessages() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100",
            "|RECORD=25|TEXT=A|LOCATION.X=100|LOCATION.Y=100", "|RECORD=25|TEXT=B|LOCATION.X=300|LOCATION.Y=100",
            "|RECORD=25|TEXT=FLOAT|LOCATION.X=500|LOCATION.Y=100"])
            .write(to: folder.appending(path: "S.SchDoc"))
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").originalData.write(to: file)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        model.showProjectProperties(file)
        let draft = try #require(model.projectProperties); await draft.load()
        #expect(draft.options.levels.isEmpty)
        #expect(ProjectERCOptions.violations.contains { $0.key == "Type14" && $0.name == "Nets with multiple names" })
        #expect(try await model.projects[0].session.compiled().violations.first { $0.kind == "Nets with multiple names" }?.severity == .warning)
        #expect(try await model.projects[0].session.compiled().violations.first { $0.kind == "Floating net labels" }?.severity == .warning)
        for (level, severity) in [(2, "error"), (0, ""), (3, "fatal")] {
            draft.options.levels["Type14"] = level
            draft.options.levels["Type57"] = level
            #expect(await draft.save())
            let findings = try await model.projects[0].session.compiled().violations
            for kind in ["Nets with multiple names", "Floating net labels"] {
                let named = findings.filter { $0.kind == kind }
                #expect(named.count == (level == 0 ? 0 : 1))
                if level != 0 { #expect(named.first?.severity.rawValue == severity) }
            }
            #expect(try ProjectDocument(contentsOf: file).ercOptions == draft.options)
        }
        model.projectProperties = nil
        #expect(await model.closeAll())
    }
    @Test(.isolatedSettings) func delayedRefreshBetweenLibraryCreationsKeepsMembershipAndFootprints() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        _ = try await ProjectFile.create(at: file)
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(file)
        await model.createLibrary(in: folder, named: "A", kind: .schematic)
        let editor = try #require(await model.projectParameterEditor(for: file))
        var waiting: CheckedContinuation<Void, Never>?
        model.beforeProjectRefresh = {
            model.beforeProjectRefresh = nil
            await withCheckedContinuation { waiting = $0 }
        }
        let delayed = Task { await model.refreshSharedProject(file, editor: editor) }
        defer { model.beforeProjectRefresh = nil; delayed.cancel(); waiting?.resume() }
        let deadline = ContinuousClock.now + .seconds(10)
        while waiting == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(waiting != nil)
        await model.createLibrary(in: folder, named: "B", kind: .pcb)
        waiting?.resume(); waiting = nil; await delayed.value
        try #require(model.error == nil)
        #expect(model.projects.first { $0.url == file }?.references.count == 2)
        #expect(try ProjectDocument(contentsOf: file).resolveDocuments(relativeTo: folder).count == 2)
        #expect(await model.projectParameterEditor(for: file) === editor)
        #expect(await editor.current.document.resolveDocuments(relativeTo: folder).count == 2)
        let viewer = try #require(model.libraryViewers.values.first { DocumentStore.locator($0.tab.path) == DocumentStore.locator(folder.appending(path: "B.PcbLib").path) })
        await viewer.waitUntilLoaded()
        #expect(viewer.editState?.library.kind == .pcb)
        #expect(await model.closeAll())
    }
}
