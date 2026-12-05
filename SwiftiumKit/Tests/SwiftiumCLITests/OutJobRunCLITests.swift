#if os(macOS)
import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class OutJobRunCLIMarker {}
@Suite struct OutJobRunCLITests {
    private func run(_ args: [String]) throws -> TestProcess.Result {
        // Retry the outjob commands once after an external SIGKILL (2026-11-04 exit-9 flake); they rewrite their own outputs.
        // Not sample-project: it needs a new folder and a killed run leaves a partial one.
        try TestProcess.run(Bundle(for: OutJobRunCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), args)
    }

    @Test func layerCatalogueIsAvailableThroughCLI() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gerber-cli-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let result = try run(["outjob", "layers", root.appending(path: "J.OutJob").path, "--project", root.appending(path: "P.PrjPcb").path, "--output", "1", "--json"])
        try #require(result.status == 0, "\(result.err)")
        let boards = try JSONDecoder().decode([GerberBoardLayers].self, from: Data(result.out.utf8))
        #expect(boards.map(\.board) == ["B.PcbDoc"])
        #expect(boards[0].layers.contains { $0.id == .profile })
        #expect(boards[0].layers.filter { $0.group == .copper }.map(\.number) == [1, 2])
    }

    @Test func generatedSamplePlansRunsAndCachesEverySupportedType() async throws {
        let root = Corpus.package.appending(path: ".build/q8a-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let template = root.appending(path: "Blank.SchDot")
        try SchematicDocument.newSheet().originalData.write(to: template)
        let folder = root.appending(path: "Pack")
        let pack = try run(["sample-project", folder.path, "--template", template.path, "--json"])
        try #require(pack.status == 0, "\(pack.err) \(pack.out)")
        let project = folder.appending(path: "Sample.PrjPcb"), job = folder.appending(path: "J.OutJob")
        let board = folder.appending(path: "B.PcbDoc")
        try OutputJobFixture.board().write(to: board)
        _ = try await ProjectFile.add(board, to: project, document: ProjectDocument(contentsOf: project))
        try Data(OutputJobFixture.text().utf8).write(to: job)
        let original = try Data(contentsOf: project), originalJob = try Data(contentsOf: job)
        let command = ["outjob"], inputs = [job.path, "--project", project.path]
        let plan = try run(command + ["plan"] + inputs + ["--json"])
        try #require(plan.status == 0, "\(plan.err)")
        let parsed = try JSONDecoder().decode(OutputJobPlan.self, from: Data(plan.out.utf8))
        #expect(parsed.outputs.count == 8 && parsed.outputs[4].sources.count == 2)
        let cache = root.appending(path: "status.json")
        let generated = try run(command + ["run"] + inputs + ["--cache", cache.path, "--json"])
        try #require(generated.status == 0, "\(generated.err) \(generated.out)")
        let events = try generated.out.split(whereSeparator: \.isNewline).map { try JSONDecoder().decode(OutputJobRun.Progress.self, from: Data($0.utf8)) }
        #expect(events.filter { $0.phase == .written }.count == 7)
        #expect(events.contains { $0.phase == .skipped && $0.output == 8 })
        let pdf = try #require(events.first { $0.phase == .written && $0.output == 5 }?.files.first)
        let reader = try #require(CGPDFDocument(pdf as CFURL))
        #expect(reader.numberOfPages == 2)
        let status = try run(command + ["status"] + inputs + ["--cache", cache.path, "--json"])
        try #require(status.status == 0, "\(status.err)")
        let states = try JSONDecoder().decode([Int: OutputJobStatus.State].self, from: Data(status.out.utf8))
        #expect((1...7).allSatisfy { states[$0] == .upToDate })
        #expect(states[8] == .altiumOnly)
        let output = root.appending(path: "chosen")
        let only = try run(command + ["run"] + inputs + ["--only", "4,6", "--output", output.path, "--cache", cache.path, "--json"])
        #expect(only.status == 0, "\(only.err) \(only.out)")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: output.path)) == Set(["Name4-Sample.csv", "Sample.NET"]))
        #expect(try Data(contentsOf: project) == original && Data(contentsOf: job) == originalJob)
    }

    @Test(arguments: [4, 6], ["B.PcbDoc", "[Project Physical Documents]"])
    func compiledOutputSourcesWithASCIISheetRespectScope(output: Int, source: String) throws {
        let root = Corpus.package.appending(path: ".build/q8a-cli/" + UUID().uuidString)
        let folder = root.appending(path: "Project")
        try OutputJobFixture.create(at: folder)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = folder.appending(path: "J.OutJob"), cache = root.appending(path: "cache.json")
        try Data(OutputJobFixture.text().replacingOccurrences(of: "OutputDocumentPath\(output)=[Project Physical Documents]", with: "OutputDocumentPath\(output)=\(source)").utf8).write(to: job)
        try Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=1\n|RECORD=31\n".utf8).write(to: folder.appending(path: "A.SchDoc"))
        let inputs = [job.path, "--project", folder.appending(path: "P.PrjPcb").path]
        let planned = try run(["outjob", "plan"] + inputs + ["--json"])
        try #require(planned.status == 0, "\(planned.err)")
        let plan = try JSONDecoder().decode(OutputJobPlan.self, from: Data(planned.out.utf8))
        let projectScope = source == "[Project Physical Documents]"
        #expect(plan.outputs[output - 1].sources.map(\.lastPathComponent) == (projectScope ? ["A.SchDoc"] : ["B.PcbDoc"]))
        let generated = try run(["outjob", "run"] + inputs + ["--only", "3,\(output)", "--cache", cache.path, "--json"])
        let events = try generated.out.split(whereSeparator: \.isNewline).map { try JSONDecoder().decode(OutputJobRun.Progress.self, from: Data($0.utf8)) }
        // The wire list also generates from the PcbDoc; the BOM keeps refusing it.
        if projectScope || output == 6 {
            #expect(plan.outputs[output - 1].support == (output == 4
                ? .supported(.bom, notice: nil) : .supported(.wirelist, notice: nil)))
            #expect(generated.status == 0, "\(generated.err) \(generated.out)")
            #expect(events.filter { $0.phase == .written }.count == 2)
        } else {
            #expect(generated.status != 0)
            #expect(events.contains { $0.output == output && $0.phase == .failed && $0.error?.contains("unsupported source scope") == true })
            #expect(!events.contains { $0.output == output && $0.phase == .written })
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "P-outputs/Files/\(plan.outputs[output - 1].type)").path))
        }
        let status = try run(["outjob", "status"] + inputs + ["--cache", cache.path, "--json"])
        try #require(status.status == 0, "\(status.err)")
        let states = try JSONDecoder().decode([Int: OutputJobStatus.State].self, from: Data(status.out.utf8))
        #expect(states[3] == .upToDate)
        if projectScope || output == 6 { #expect(states[output] == .upToDate) }
        else if case let .stale(reason) = states[output] { #expect(reason.contains("unsupported source scope")) }
        else { Issue.record("Unsupported PCB source scope must remain blocked") }
    }

    @Test(arguments: ["present", "missing", "unlisted"])
    func activeBOMSourcePlansCompleteProjectOrRefusesWithoutPublishing(state: String) throws {
        let root = Corpus.package.appending(path: ".build/q8a-cli/" + UUID().uuidString), folder = root.appending(path: "Project")
        try OutputJobFixture.create(at: folder)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = folder.appending(path: "P.PrjPcb"), job = folder.appending(path: "J.OutJob")
        let bom = folder.appending(path: "Parts.BomDoc"), cache = root.appending(path: "cache.json"), destination = root.appending(path: "out")
        if state != "unlisted" {
            try (Data(contentsOf: project) + Data("[Document4]\nDocumentPath=Parts.BomDoc\n".utf8)).write(to: project)
        }
        if state == "present" { try Data("ActiveBOM input".utf8).write(to: bom) }
        try Data(OutputJobFixture.text().replacingOccurrences(of: "OutputDocumentPath4=[Project Physical Documents]", with: "OutputDocumentPath4=[ActiveBOM Document]").utf8).write(to: job)
        let inputs = [job.path, "--project", project.path], original = try Data(contentsOf: job)
        let planned = try run(["outjob", "plan"] + inputs + ["--json"])
        try #require(planned.status == 0, "\(planned.err)")
        let output = try JSONDecoder().decode(OutputJobPlan.self, from: Data(planned.out.utf8)).outputs[3]
        #expect(output.sources == (state == "present" ? [bom] : []))
        let generated = try run(["outjob", "run"] + inputs + ["--only", "4", "--output", destination.path, "--cache", cache.path, "--json"])
        let events = try generated.out.split(whereSeparator: \.isNewline).map { try JSONDecoder().decode(OutputJobRun.Progress.self, from: Data($0.utf8)) }
        let status = try run(["outjob", "status"] + inputs + ["--cache", cache.path, "--json"])
        try #require(status.status == 0, "\(status.err)")
        let states = try JSONDecoder().decode([Int: OutputJobStatus.State].self, from: Data(status.out.utf8))
        #expect(try Data(contentsOf: job) == original)
        if state == "present" {
            // The project's BomDoc stands for the complete BOM, generated from every compiled sheet.
            if case .supported(.bom, _) = output.support {} else { Issue.record("ActiveBOM must plan the complete project BOM") }
            #expect(generated.status == 0, "\(generated.err) \(generated.out)")
            #expect(events.contains { $0.output == 4 && $0.phase == .written })
            #expect(states[4] == .upToDate)
            return
        }
        let reason = "Cannot resolve source"
        if case let .blocked(message) = output.support { #expect(message.contains(reason)) }
        else { Issue.record("Unresolved ActiveBOM must block") }
        #expect(generated.status != 0)
        #expect(events.contains { $0.output == 4 && $0.phase == .failed && $0.error?.contains(reason) == true })
        #expect(!events.contains { $0.phase == .written })
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        if case let .stale(message) = states[4] { #expect(message.contains(reason)) }
        else { Issue.record("Unresolved ActiveBOM source must remain blocked") }
    }

    @Test func setReopenAndRunCanonicalizesVariantCase() throws {
        let root = Corpus.package.appending(path: ".build/q8a-cli/" + UUID().uuidString)
        let folder = root.appending(path: "Project")
        try OutputJobFixture.create(at: folder)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = folder.appending(path: "J.OutJob"), cache = root.appending(path: "cache.json")
        let inputs = [job.path, "--project", folder.appending(path: "P.PrjPcb").path]
        let edited = try run(["outjob", "set"] + inputs + ["--variant", "lite", "--output-variant", "7=lItE"])
        try #require(edited.status == 0, "\(edited.err)")
        let reopened = try OutputJob(contentsOf: job)
        #expect(reopened.groups[0].variantName == "lite" && reopened.groups[0].outputs[6].variantName == "lItE")
        let planned = try run(["outjob", "plan"] + inputs + ["--json"])
        try #require(planned.status == 0, "\(planned.err)")
        let plan = try JSONDecoder().decode(OutputJobPlan.self, from: Data(planned.out.utf8))
        #expect(plan.outputs[6].variant == "Lite")
        let generated = try run(["outjob", "run"] + inputs + ["--only", "7", "--cache", cache.path, "--json"])
        #expect(generated.status == 0, "\(generated.err) \(generated.out)")
        let override = try run(["outjob", "run"] + inputs + ["--only", "7", "--variant", "LITE", "--cache", cache.path, "--json"])
        #expect(override.status == 0, "\(override.err) \(override.out)")
    }

    @Test func folderChoiceOnlyVariantAndBadOptions() throws {
        let root = Corpus.package.appending(path: ".build/q8a-cli/" + UUID().uuidString)
        let folder = root.appending(path: "Project")
        try OutputJobFixture.create(at: folder)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = folder.appending(path: "J.OutJob"), project = folder.appending(path: "P.PrjPcb"), cache = root.appending(path: "status.json")
        try Data(OutputJobFixture.text(base: "=UnknownVariable").utf8).write(to: job)
        let inputs = [job.path, "--project", project.path]
        let refusal = try run(["outjob", "run"] + inputs + ["--only", "4", "--cache", cache.path, "--json"])
        #expect(refusal.status != 0 && refusal.out.contains("Choose an output folder"))
        let result = try run(["outjob", "run"] + inputs + ["--only", "7", "--variant", "Lite", "--output", root.appending(path: "chosen").path, "--cache", cache.path])
        #expect(result.status == 0, "\(result.err) \(result.out)")
        for flags in [["--only", "0"], ["--only", "4,"], ["--only", "99"], ["--variant", "Absent"], ["--bogus"], ["--output"], ["--only", "4", "--cache", project.path]] {
            #expect(try run(["outjob", "run"] + inputs + ["--cache", cache.path] + flags).status != 0)
        }
        #expect(try run(["outjob", "status"] + inputs).status != 0)
        #expect(try run(["outjob", "plan", job.path]).status != 0)
    }
}
#endif
