import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumSTEP
import SwiftiumTestSupport
import Testing

private let einsy = Corpus.root.appending(path: "einsy-rambo/design")
private let hasEinsy = FileManager.default.fileExists(atPath: einsy.appending(path: "Einsy_Rambo.PcbDoc").path)
private let ti = Corpus.root.appending(path: "ti-tmds62levm/design")
private let hasTI = FileManager.default.fileExists(atPath: ti.appending(path: "Common Documentation.OutJob").path)

/// The OutJob ExportSTEP output (einsy-rambo Einsy_Rambo.OutJob output 15, Altium's default ExportSTEPView record) runs
/// with the hosts' STEP writer (`STEPModelLoader.boardFile`); without a writer it is blocked.
@Suite struct OutputsSTEPTests {
    private func runner(step: OutputJobRun.STEPWriter?) async throws -> OutputJobRun {
        let project = try await ProjectSession.open(einsy.appending(path: "Einsy_Rambo.PrjPcb"))
        let url = einsy.appending(path: "Einsy_Rambo.OutJob")
        return OutputJobRun(job: try OutputJob(contentsOf: url), url: url, project: project, pdf: { _ in Data() }, step: step)
    }

    @Test(.enabled(if: hasEinsy)) func einsyExportSTEPOutputWritesTheBoardSTEP() async throws {
        let run = try await runner(step: STEPModelLoader.boardFile)
        let output = try #require(run.plan().outputs.first { $0.type == "ExportSTEP" })
        #expect(output.support == .supported(.step, notice: nil) && output.name == "Export STEP")
        let folder = FileManager.default.temporaryDirectory.appending(path: "stepout-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var events: [OutputJobRun.Progress] = []
        for await event in run.run(outputs: [output.index], destination: folder) { events.append(event) }
        #expect(events.filter { $0.phase == .failed }.isEmpty, "\(events.compactMap(\.error))")
        let written = try #require(events.first { $0.phase == .written })
        #expect(written.files.map(\.lastPathComponent) == ["Einsy_Rambo.step"])
        // ExportAsSinglePart=True is the one key einsy's record sets that the export does not honour.
        #expect(written.notices.contains { $0.hasPrefix("ExportAsSinglePart=True not applied") }, "\(written.notices)")
        let parts = try STEPModelLoader.partBounds(Data(contentsOf: folder.appending(path: "Einsy_Rambo.step")))
        #expect(parts.count > 1)
        await run.project.close()
    }

    /// TI Common Documentation.OutJob output 4 without a destination: the file goes to medium 7's default folder
    /// ("Project Outputs for <project>") of a copy of the design; IncludeMechanicalPadHoles=True cuts the holes of TI's
    /// mechanical-layer pads (the plan has more holes than the default export), with no notice. The writer is a stub.
    @Test(.enabled(if: hasTI)) func tiExportSTEPOutputWritesToItsMediumFolderAndCutsMechanicalPadHoles() async throws {
        let copy = FileManager.default.temporaryDirectory.appending(path: "stepout-ti-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: ti, to: copy)
        let name = "PROC181E1-1_SCH_With_Design_Updates..Notes_V1.0"
        let project = try await ProjectSession.open(copy.appending(path: name + ".PrjPcb"))
        let url = copy.appending(path: "Common Documentation.OutJob")
        let holes = Holes()
        let run = OutputJobRun(job: try OutputJob(contentsOf: url), url: url, project: project, pdf: { _ in Data() }) { input, _, options in
            await holes.set(try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters, options: options).holes.count,
                            try PCB3DScene.exportPlan(board: input.board, parameters: input.parameters).holes.count, options.mechanicalPadHoles)
            return (Data("ISO-10303-21;".utf8), [])
        }
        var events: [OutputJobRun.Progress] = []
        for await event in run.run(outputs: [4]) { events.append(event) }
        #expect(events.filter { $0.phase == .failed }.isEmpty, "\(events.compactMap(\.error))")
        let written = try #require(events.first { $0.phase == .written })
        let file = copy.appending(path: "Project Outputs for \(name)/PROC181E1-1_BRD_11_3.step")
        #expect(written.files.map(\.standardizedFileURL.path) == [file.standardizedFileURL.path] && FileManager.default.fileExists(atPath: file.path))
        #expect(!written.notices.contains { $0.contains("IncludeMechanicalPadHoles") }, "\(written.notices)")
        let counts = await holes.value
        #expect(counts.mechanical && counts.cut > counts.drilled, "\(counts)")
        await project.close()
    }
    private actor Holes {
        var value = (cut: 0, drilled: 0, mechanical: false)
        func set(_ cut: Int, _ drilled: Int, _ mechanical: Bool) { value = (cut, drilled, mechanical) }
    }

    @Test(.enabled(if: hasEinsy)) func withoutASTEPWriterTheOutputIsBlocked() async throws {
        let run = try await runner(step: nil)
        let output = try #require(run.plan().outputs.first { $0.type == "ExportSTEP" })
        #expect(output.support == .blocked("no STEP writer"))
        await run.project.close()
    }
}
