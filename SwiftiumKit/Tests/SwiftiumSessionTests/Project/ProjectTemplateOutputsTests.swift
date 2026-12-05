import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

/// The Outputs page's Session side: the `.OutJob` reader.
@Suite struct ProjectTemplateOutputsTests {
    static let job = """
    [OutputJobFile]
    Version=1.0
    [OutputGroup1]
    Name=Fabrication
    TargetOutputMedium=Generated Files
    VariantName=
    OutputMedium1=Generated Files
    OutputMedium1_Type=GeneratedFiles
    OutputType1=Gerber
    OutputName1=Gerber Files
    OutputCategory1=Fabrication
    OutputEnabled1_OutputMedium1=1
    OutputType2=NCDrill
    OutputName2=NC Drill Files
    OutputCategory2=Fabrication
    OutputEnabled2_OutputMedium1=0
    """

    @Test func readsEachJobAndReportsMissingAndMalformedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "Outputs"), withIntermediateDirectories: true)
        try Data(Self.job.utf8).write(to: root.appending(path: "Outputs/Fab.OutJob"))
        try Data("not an outjob".utf8).write(to: root.appending(path: "Outputs/Bad.OutJob"))
        var template = try ProjectTemplate.decode(Data(ProjectTemplateTests.sample.utf8))
        template.outputs = ["Outputs/Fab.OutJob", "Outputs/Bad.OutJob", "Outputs/Gone.OutJob"].map { .init(path: $0) }
        let issues = [ProjectTemplate.Issue(severity: .error, path: "Outputs/Gone.OutJob", message: "Missing: Outputs/Gone.OutJob")]
        let reads = ProjectTemplate.readOutputs(template, issues: issues, in: root)
        let outputs = try #require(reads["Outputs/Fab.OutJob"]?.job?.groups.first?.outputs)
        #expect(outputs.map(\.name) == ["Gerber Files", "NC Drill Files"] && outputs.map(\.enabled) == [true, false])
        #expect(reads["Outputs/Bad.OutJob"]?.error != nil && reads["Outputs/Bad.OutJob"]?.job == nil)
        #expect(reads["Outputs/Gone.OutJob"]?.error == "Missing: Outputs/Gone.OutJob")
    }
}
