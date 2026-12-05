import Foundation
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing

/// The Outputs page of a template tab: rows read from the OutJobs and the summary.
@MainActor @Suite struct ProjectTemplateOutputsTests {
    @Test func rowsCountOutputsAndSummaryCountsActiveJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "O.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        var template = try ProjectTemplate.load(from: url)
        template.outputs = [.init(path: "Outputs/Fab.OutJob"), .init(path: "Outputs/Off.OutJob", include: false)]
        try template.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        try FileManager.default.createDirectory(at: url.appending(path: "Outputs"), withIntermediateDirectories: true)
        let job = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nName=Fab\nOutputType1=Gerber\nOutputName1=Gerber\nOutputType2=NCDrill\nOutputName2=Drill\n"
        try Data(job.utf8).write(to: url.appending(path: "Outputs/Fab.OutJob"))
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        #expect(model.outputRows.map(\.name) == ["Fab.OutJob", "Off.OutJob"] && model.outputPage.selection == 0)
        #expect(model.outputRows[0].countText == "2 outputs" && model.outputRows[1].error != nil)
        func cell(_ name: String) -> String? { model.outputSummary.first { $0.name == name }?.value }
        #expect(cell("Outputs") == "1 active job of 2" && cell("Copied at creation") == "1 file")
    }

    /// The page's editor: the Outputs tab's model on the template's file, with no variants; an edit is saved in place and the
    /// page's facts are read again.
    @Test func editorModelSavesEditsToTheTemplateFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "O.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        var template = try ProjectTemplate.load(from: url)
        template.outputs = [.init(path: "Outputs/Fab.OutJob")]
        try template.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        try FileManager.default.createDirectory(at: url.appending(path: "Outputs"), withIntermediateDirectories: true)
        let file = url.appending(path: "Outputs/Fab.OutJob")
        try Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputName1=Doc\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=1".utf8).write(to: file)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        let job = try await model.outputsModel(model.outputRows[0], store: DocumentStore())
        defer { job.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while job.job == nil, job.failure == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(job.failure == nil && job.project.variantNames.isEmpty && job.outputs.map(\.enabled) == [true])
        job.setEnabled(1, false)
        await model.saveOutputJob(job)
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("OutputEnabled1=0"))
        #expect(model.outputRows[0].outputs.map(\.enabled) == [false])
    }

    /// A template with one OutJob, its model loaded and the job's editor model ready.
    private func openJob(_ root: URL) async throws -> (model: ProjectTemplateViewModel, job: OutputsModel, file: URL) {
        let url = root.appending(path: "O.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        var template = try ProjectTemplate.load(from: url)
        template.outputs = [.init(path: "Outputs/Fab.OutJob")]
        try template.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        try FileManager.default.createDirectory(at: url.appending(path: "Outputs"), withIntermediateDirectories: true)
        let file = url.appending(path: "Outputs/Fab.OutJob")
        try Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputName1=Doc\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=1".utf8).write(to: file)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        let job = try await model.outputsModel(model.outputRows[0], store: DocumentStore())
        let deadline = ContinuousClock.now + .seconds(10)
        while job.job == nil, job.failure == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return (model, job, file)
    }

    /// A job with no edits is not written.
    @Test func cleanJobWritesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, job, file) = try await openJob(root)
        defer { job.cancel() }
        let before = try Data(contentsOf: file)
        await model.saveOutputJob(job)
        #expect(try Data(contentsOf: file) == before && model.error == nil)
    }

    /// A refused save (the file changed on disk) shows as the template's error after the reload.
    @Test func refusedSaveSetsTheTemplateError() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, job, file) = try await openJob(root)
        defer { job.cancel() }
        job.setEnabled(1, false)
        try Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nOutputType1=Print\r\nOutputName1=Other\r\nOutputEnabled1=1\r\n".utf8).write(to: file)
        await model.saveOutputJob(job)
        #expect(model.error?.hasPrefix("Cannot save Fab.OutJob") == true)
    }
}
