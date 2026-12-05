import SwiftiumModel
import Foundation
import Testing
@testable import AltiumFormats

@Test func outputJobKeyLookupFoldsCaseLikeCaseInsensitiveCompare() throws {
    let job = try OutputJob(data: Data("[OutputJobFile]\n[OutputGroup1]\nName=Job\nDeſcription=first\nDESCRIPTION=last\n".utf8))
    #expect(job.groups.first?.description == "last")
}

@Test func outputJobDecodesGroupsMediaAndOutputsAndKeepsSectionsRaw() throws {
    let job = try OutputJob(data: Data("""
    [OutputJobFile]
    Version=1.0
    [OutputGroup1]
    Name=Job
    TargetOutputMedium=PDF
    VariantName=Production
    OutputMedium1=PDF
    OutputMedium1_Type=Publish
    OutputMedium2=Folder Structure
    OutputMedium2_Type=GeneratedFiles
    OutputType1=Gerber
    OutputName1=Gerber Files
    OutputCategory1=Fabrication
    OutputEnabled1=1
    OutputEnabled1_OutputMedium1=2
    OutputEnabled1_OutputMedium2=1
    OutputType2=Schematic Print
    OutputName2=Schematic Print
    OutputDocumentPath2=[Project Physical Documents]
    OutputEnabled2=0
    Configuration2_Item1=Record=SchPrintView|ShowNoERC=True
    [PublishSettings]
    OutputFileNameMulti1==VariantName
    """.utf8))
    let group = try #require(job.groups.first)
    #expect(job.groups.count == 1 && group.name == "Job" && group.targetMedium == "PDF" && group.variantName == "Production")
    #expect(group.media.map(\.name) == ["PDF", "Folder Structure"] && group.media.map(\.type) == ["Publish", "GeneratedFiles"])
    #expect(group.outputs.map(\.name) == ["Gerber Files", "Schematic Print"] && group.outputs.map(\.enabled) == [true, false])
    #expect(group.outputs[0].media == [1, 2] && group.outputs[1].documentPath == "[Project Physical Documents]")
    #expect(job.sections.last?.value("OutputFileNameMulti1") == "=VariantName")
    #expect(throws: (any Error).self) { try OutputJob(data: Data("[Design]\n".utf8)) }
}

@Test func outputJobDecodesBOMLessUTF8AndWindows1252() throws {
    let header = "[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nName="
    for (name, encoding) in [("Résumé", String.Encoding.utf8), ("90°", .windowsCP1252)] {
        let bytes = try #require((header + name + "\n").data(using: encoding))
        #expect(!bytes.starts(with: [0xEF, 0xBB, 0xBF]))
        let job = try OutputJob(data: bytes)
        #expect(job.groups.first?.name == name && job.problems.isEmpty)
    }
}
