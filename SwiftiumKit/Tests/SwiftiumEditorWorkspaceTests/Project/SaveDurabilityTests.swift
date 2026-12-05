import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor @Suite struct AppSaveDurabilityTests {
    @Test(arguments: [SafeWrite.Step.write, .sync, .replace, .directorySync])
    func sheetSaveReportsFailureAndKeepsDirtyWorkAndRecovery(step: SafeWrite.Step) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery")
        try await SheetFile.create(at: file, size: .a4)
        let original = try Data(contentsOf: file), recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore(recovery: recovery))
        await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        for _ in 0..<400 where !viewer.isCurrent || !viewer.canEdit { try await Task.sleep(for: .milliseconds(25)) }
        #expect(await viewer.perform([.size(.a3)], label: "Change size"))
        // B1874: the edit's scene and compile land first; each reloads the tab, which clears its error, so one landing after
        // the failed save (under load) erased "Save failed".
        let settled = ContinuousClock.now + .seconds(60)
        while !viewer.isCurrent || model.projects.contains(where: \.editsPending), ContinuousClock.now < settled { try await Task.sleep(for: .milliseconds(25)) }
        #expect(viewer.isCurrent && !model.projects.contains(where: \.editsPending))
        try await recovery.flush()
        let snapshot = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let captured = try Data(contentsOf: snapshot)
        let destination = URL(filePath: DocumentStore.locator(file.path))
        await SafeWrite.$checkpoint.withValue({ at, target in if target == destination && at == step { throw POSIXError(.EIO) } }) {
            #expect(await !viewer.save())
        }
        #expect(viewer.edited && viewer.error?.contains("Save failed") == true)
        #expect(try Data(contentsOf: file) == original && Data(contentsOf: snapshot) == captured)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".swiftium-") })
        #expect(await viewer.save())
        #expect(!viewer.edited && viewer.error == nil)
        #expect(try SchematicDocument(contentsOf: file).preservingData() == Data(contentsOf: file))
        #expect(try await recovery.candidates().isEmpty)
        #expect(await model.closeAll())
    }
}
