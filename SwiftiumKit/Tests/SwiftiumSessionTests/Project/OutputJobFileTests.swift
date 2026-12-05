import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

@Suite struct OutputJobFileTests {
    @Test func defaultJobHoldsTheReferenceMediaAndOutputsAndReparses() throws {
        let text = try OutputJobText.defaultJob(named: "Default.OutJob")
        #expect(text.authoringIssue() == nil)
        let reparsed = try OutputJobText(data: text.originalData)
        #expect(reparsed.originalData == text.originalData)
        let job = try OutputJob(data: text.originalData), group = try #require(job.groups.first)
        #expect(job.groups.count == 1 && job.problems.isEmpty && group.name == "Default.OutJob" && group.targetMedium == "Production")
        #expect(group.media.map(\.name) == ["Production", "Assembly", "Documentation"] && group.media.map(\.type) == ["GeneratedFiles", "GeneratedFiles", "Publish"])
        // ODB++ and the assembly drawings are Altium-only raw records. Each output on one medium, sources are placeholders (no file names of a given project). Enabled follows the target medium
        // (B212): the Assembly outputs read as disabled while Production is the target, as in the reference job.
        let outputs = group.outputs.map { "\($0.type)|\($0.name)|\($0.media)|\($0.documentPath)|\($0.enabled)" }
        #expect(outputs == ["Gerber X2|Gerber X2 Files|[1]|[PCB Document 1]|true", "NC Drill|NC Drill Files|[1]|[PCB Document 1]|true",
                            "BOM_PartType|Bill of Materials|[2]|[Project]|false", "Pick Place|Pick and Place|[2]|[PCB Document 1]|false",
                            "Schematic Print|Schematic Prints|[3]|[Project Physical Documents]|true",
                            "ODB|ODB++ Files|[1]|[PCB Document 1]|true", "PCB Print|Assembly Drawings|[3]|[PCB Document 1]|true"], "\(outputs)")
        let publish = try #require(job.sections.first { $0.name == "PublishSettings" })
        #expect((1...3).map { publish.value("OutputPathOutputerValue\($0)") } == ["Fabrication", "Assembly", "Documentation"])
        #expect((1...3).allSatisfy { publish.value("OutputBasePath\($0)") == "Outputs\\" && publish.value("OutputPathMedia\($0)") == "=CurrentDate+'_'+ProjectName+'_'+PRJ_Revision" })
    }
}
