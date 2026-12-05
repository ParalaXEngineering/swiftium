#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class OutJobCLIMarker {}
@Suite struct OutJobCLITests {
    @Test func outputVariantCLISeparatesInheritanceBaseAndNamedBase() throws {
        let folder = Corpus.package.appending(path: ".build/outjob-variant-cli/" + UUID().uuidString)
        try OutputJobFixture.create(at: folder); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob"), project = folder.appending(path: "P.PrjPcb")
        try (Data(contentsOf: project) + Data("\n[ProjectVariant2]\nDescription=Base\n".utf8)).write(to: project)
        let result = try run(["outjob", "set", file.path, "--project", project.path, "--variant", "Lite", "--output-variant", "1=", "--output-variant", "2=[No Variations]", "--output-variant", "3=Base"])
        #expect(result.status == 0, "\(result.out)")
        let group = try #require(OutputJob(contentsOf: file).groups.first)
        #expect(group.variantName == "Lite" && group.outputs.prefix(3).map(\.variantName) == ["Lite", "[No Variations]", "Base"])
    }
    @Test func renamingGroupRetainsPaddedTargetWithoutExplicitTargetOption() throws {
        let folder = Corpus.package.appending(path: ".build/outjob-padded-target-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob")
        let job = try OutputJobText.newJob(.init(name: "Original")).replacing(.addGeneratedFilesMedium(name: "Assembly", folder: "assembly"))
        let raw = String(decoding: job.originalData, as: UTF8.self).replacingOccurrences(of: "TargetOutputMedium=Files", with: "TargetOutputMedium= ASSEMBLY ")
        try Data(raw.utf8).write(to: file)
        let result = try run(["outjob", "set-group", file.path, "--name", "Renamed"])
        #expect(result.status == 0, "\(result.out)")
        let group = try #require(OutputJob(contentsOf: file).groups.first)
        #expect(group.name == "Renamed" && group.targetMediumIndex == 2)
        #expect(group.targetMedium == " ASSEMBLY ")
    }
    @Test func structuralCommandsMatchSharedBytePreservingActionsAndCreateAttaches() throws {
        let folder = Corpus.package.appending(path: ".build/outjob-structure-cli/" + UUID().uuidString)
        try OutputJobFixture.create(at: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "New.OutJob"), project = folder.appending(path: "P.PrjPcb")
        let create = try run(["outjob", "create", file.path, "--project", project.path, "--name", "CLI", "--description", "Production", "--variant", "Lite", "--json"])
        #expect(create.status == 0, "\(create.out)")
        #expect(create.out.contains("CLI") && create.out.contains("Production"))
        #expect(try ProjectDocument(contentsOf: project).sections.contains { $0.value("DocumentPath") == "New.OutJob" })
        var expected = try OutputJobText.newJob(.init(name: "CLI", description: "Production", variant: "Lite"), variantNames: ["Lite"])
        #expect(try Data(contentsOf: file) == expected.originalData)
        func change(_ args: [String], _ edits: [OutputJobEdit]) throws {
            let result = try run(["outjob"] + args.prefix(1) + [file.path] + args.dropFirst() + ["--project", project.path, "--json"])
            #expect(result.status == 0, "\(args): \(result.out)")
            for edit in edits { expected = try expected.replacing(edit) }
            #expect(try Data(contentsOf: file) == expected.originalData)
        }
        try change(["add-output", "--type", "Gerber X2", "--name", "Copper", "--source", "B.PcbDoc"], [.addOutput(generator: .gerberX2, name: "Copper", source: "B.PcbDoc", medium: nil)])
        try change(["add-output", "--type", "BOM_PartType", "--name", "Parts"], [.addOutput(generator: .bom, name: "Parts", source: "[Project]", medium: nil)])
        try change(["add-medium", "--name", "Assembly", "--folder", "exports"], [.addGeneratedFilesMedium(name: "Assembly", folder: "exports")])
        try change(["set-medium", "--medium", "2", "--outputs", "2,1", "--name", "Review", "--folder", "review"], [.renameMedium(medium: 2, "Review"), .setGeneratedFilesFolder(medium: 2, "review"), .setMediumOutputs(medium: 2, outputs: [2, 1])])
        try change(["rename-output", "--output", "1", "--name", "Fabrication"], [.renameOutput(output: 1, "Fabrication")])
        try change(["move-output", "--output", "1", "--to", "2"], [.moveOutput(output: 1, to: 2)])
        try change(["move-in-medium", "--output", "2", "--medium", "2", "--to", "1"], [.moveInMedium(output: 2, medium: 2, to: 1)])
        try change(["move-medium", "--medium", "2", "--to", "1"], [.moveMedium(medium: 2, to: 1)])
        try change(["set-group", "--name", "Renamed", "--description", "Updated", "--no-variant", "--no-target-medium"], [.setGroup(.init(name: "Renamed", description: "Updated"))])
        #expect(try OutputJob(contentsOf: file).groups[0].targetMedium.isEmpty)
        try change(["set-medium", "--medium", "1", "--outputs", ""], [.setMediumOutputs(medium: 1, outputs: [])])
        try change(["delete-output", "--output", "1"], [.deleteOutput(1)])
        try change(["delete-medium", "--medium", "1"], [.deleteMedium(1)])
        let saved = try Data(contentsOf: file), projectBytes = try Data(contentsOf: project)
        for args in [["create", "--name", "Overwrite"], ["add-output", "--type", "Gerber X2", "--source", "Wrong/B.PcbDoc"], ["add-output", "--type", "BOM_PartType", "--source", "A.SchDoc"], ["move-output", "--output", "1", "--to", "99"], ["move-in-medium", "--output", "1", "--medium", "1", "--to", "99"], ["set-medium", "--medium", "1", "--outputs", "1,1"], ["set-group", "--variant", "Lite", "--no-variant"], ["set-group", "--target-medium", "1", "--no-target-medium"]] {
            let result = try run(["outjob"] + args.prefix(1) + [file.path] + args.dropFirst() + ["--project", project.path])
            #expect(result.status != 0)
            #expect(try Data(contentsOf: file) == saved && Data(contentsOf: project) == projectBytes)
        }
        let kept = folder.appending(path: "Kept.OutJob")
        // Existing membership makes attachment fail after exclusive creation; the new document remains inspectable.
        let listed = try ProjectDocument(contentsOf: project).addingDocument(path: "Kept.OutJob")
        try listed.preservingData().write(to: project)
        let failedAttach = try run(["outjob", "create", kept.path, "--project", project.path])
        #expect(failedAttach.status != 0 && failedAttach.out.contains("new file was kept"), "\(failedAttach.out)")
        #expect(try OutputJobText(data: Data(contentsOf: kept)).authoringIssue() == nil)
        #expect(try Data(contentsOf: project) == listed.preservingData())
        let metadata = try run(["outjob", "generators", "--json"])
        #expect(metadata.status == 0 && metadata.out.contains("Gerber X2") && metadata.out.contains("BOM_PartType"))
    }
    @Test func setReadAndRefuseAtomically() throws {
        let folder = Corpus.package.appending(path: ".build/q8b-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob"), project = folder.appending(path: "P.PrjPcb")
        let original = Data("[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nVariantName=\nOutputMedium1=PDF\nOutputType1=Print\nOutputVariantName1=\nOutputEnabled1=0\nOutputEnabled1_OutputMedium1=2\nOutputType2=BOM\nOutputEnabled2=1\nOutputEnabled2_OutputMedium1=3\n".utf8)
        try original.write(to: file)
        try Data("[Design]\n[ProjectVariant1]\nDescription=Production\n".utf8).write(to: project)
        let result = try run(["outjob", file.path, "--json"])
        #expect(result.status == 0 && result.out.contains("Print"))
        let command = ["outjob", "set", file.path]
        #expect(try run(command + ["--enable", "1", "2", "--disable", "2", "--variant", "Production", "--output-variant", "1=Production", "--project", project.path]).status == 0)
        let job = try OutputJob(contentsOf: file)
        #expect(job.groups[0].outputs.map(\.enabled) == [true, false])
        #expect(job.groups[0].variantName == "Production" && job.groups[0].outputs[0].variantName == "Production")
        #expect(try run(command + ["--no-variant", "--output-variant", "1=", "--project", project.path]).status == 0)
        var settings = OutputGenerationSettings(); settings.folder = "exports"; settings.bomFormat = .xlsx
        let settingsFile = folder.appending(path: "settings.json")
        try JSONEncoder().encode(settings).write(to: settingsFile)
        #expect(try run(command + ["--source", "1=boards/Main.PcbDoc", "--settings", "2=" + settingsFile.path]).status == 0)
        let configured = try OutputJob(contentsOf: file)
        #expect(configured.groups[0].outputs[0].documentPath == "boards/Main.PcbDoc")
        let encoded = try #require(configured.sections.first { $0.name == "OutputGroup1" }?.value("SwiftiumSettings2"))
        #expect(try JSONDecoder().decode(OutputGenerationSettings.self, from: #require(Data(base64Encoded: encoded))) == settings)
        let saved = try Data(contentsOf: file)
        for flags in [["--disable", "1", "--enable", "99"], ["--variant", "Absent", "--project", project.path], ["--output-variant", "1=Absent", "--project", project.path], ["--variant", "Production", "--no-variant"], ["--enable"], ["--enable", "0"], ["--output-variant", "bad"], ["--bogus"], []] {
            #expect(try run(command + flags).status != 0)
            #expect(try Data(contentsOf: file) == saved)
        }
        let missing = folder.appending(path: "New.OutJob")
        #expect(try run(["outjob", "set", missing.path, "--enable", "1"]).status != 0)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
    private func run(_ args: [String]) throws -> TestProcess.Result {
        try TestProcess.run(Bundle(for: OutJobCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), args, mergeStandardError: true)
    }
}
#endif
