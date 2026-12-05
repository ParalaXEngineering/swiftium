import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct OutputSettingsTests {
    @Test func staleSourceRepairNeedsOneCaseInsensitiveFileNameMatch() {
        let sources = ["Sheets/Power.SchDoc", "Main.SchDoc", "A/Dup.SchDoc", "B/dup.schdoc"]
        #expect(OutputGenerationSettings.repairedSource("C:\\Old\\POWER.schdoc", in: sources) == "Sheets/Power.SchDoc")
        #expect(OutputGenerationSettings.repairedSource("/old/dir/main.SCHDOC", in: sources) == "Main.SchDoc")
        #expect(OutputGenerationSettings.repairedSource("C:\\x/Dup.SchDoc", in: sources) == nil)
        #expect(OutputGenerationSettings.repairedSource("Gone.SchDoc", in: sources) == nil)
    }

    @Test func gerberSelectionKeepsOldProfilesAndRejectsStaleBoardsOrLayers() throws {
        let project = URL(filePath: "/work/P.PrjPcb")
        let catalogue = [GerberBoardLayers(board: "B.PcbDoc", layers: [.init(id: .pcb(0x0100_0001), name: "Top", group: .copper, number: 1), .init(id: .profile, name: "Outline", group: .contour)])]
        var legacy = OutputGenerationSettings(); legacy.includeCopper = false
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        json.removeValue(forKey: "gerberLayers")
        let decoded = try JSONDecoder().decode(OutputGenerationSettings.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.gerberLayers == nil && !decoded.gerberDefaultIncludes(catalogue[0].layers[0]))
        #expect(try decoded.resolvedGerberLayers(catalogue, relativeTo: project) == nil)
        var selected = decoded; selected.gerberLayers = [.init(board: "./B.PcbDoc", layers: [.profile])]
        #expect(try selected.resolvedGerberLayers(catalogue, relativeTo: project)?["B.PcbDoc"] == [.profile])
        selected.gerberLayers = [.init(board: "Old/B.PcbDoc", layers: [.profile])]
        #expect(throws: CommandError.self) { try selected.resolvedGerberLayers(catalogue, relativeTo: project) }
        selected.gerberLayers = [.init(board: "B.PcbDoc", layers: [.pcb(99)])]
        #expect(throws: CommandError.self) { try selected.resolvedGerberLayers(catalogue, relativeTo: project) }
        selected.gerberLayers = [.init(board: "B.PcbDoc", layers: [.profile, .profile])]
        #expect(throws: CommandError.self) { try selected.validated() }
    }

    @Test func explicitGerberLayersAreBoardQualifiedAndManifestMatchesFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gerber-selection-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let nested = root.appending(path: "Other/B.PcbDoc")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try OutputJobFixture.board().write(to: nested)
        let projectURL = root.appending(path: "P.PrjPcb")
        var projectBytes = try Data(contentsOf: projectURL); projectBytes += Data("[Document4]\nDocumentPath=Other/B.PcbDoc\n".utf8); try projectBytes.write(to: projectURL)
        let project = try await ProjectSession.open(projectURL, store: DocumentStore())
        let catalogue = try await project.gerberLayerCatalogue()
        #expect(Set(catalogue.map(\.board)) == ["B.PcbDoc", "Other/B.PcbDoc"])
        var settings = OutputGenerationSettings(); settings.includeDrill = false; settings.folder = "selected"
        settings.gerberLayers = [.init(board: "B.PcbDoc", layers: [.pcb(0x0100_0001)]), .init(board: "Other/B.PcbDoc", layers: [.profile])]
        let url = root.appending(path: "J.OutJob")
        let original = try OutputJobText(data: Data(contentsOf: url))
        let text = try original.replacing(.setSource(output: 1, "[Project Physical Documents]")).replacing(.setGenerationSettings(output: 1, settings))
        let job = try OutputJob(data: text.originalData)
        let runner = OutputJobRun(job: job, url: url, project: project, pdf: { _ in Data() })
        var written: [URL] = []
        for await event in runner.run(outputs: [1]) { #expect(event.phase != .failed, "\(event.error ?? "")"); if event.phase == .written { written += event.files } }
        #expect(Set(written.filter { $0.pathExtension == "gbr" }.map(\.lastPathComponent)) == ["Board-L1.gbr", "Board-Profile.gbr"])
        for manifest in written.filter({ $0.pathExtension == "gbrjob" }) {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            let attrs = try #require(object["FilesAttributes"] as? [[String: Any]])
            let paths = Set(attrs.compactMap { $0["Path"] as? String })
            #expect(paths == Set(written.filter { $0.deletingLastPathComponent() == manifest.deletingLastPathComponent() && $0.pathExtension == "gbr" }.map(\.lastPathComponent)))
        }
        let draft = OutputJobPlan(job: job, project: project, sourceOverrides: [1: "Other/B.PcbDoc"]).outputs[0]
        #expect(draft.sources.count == 1 && draft.sources.first?.lastPathComponent == "B.PcbDoc")
        let one = try await project.gerberLayerCatalogue(sources: draft.sources.map(\.path))
        #expect(one.map(\.board) == ["Other/B.PcbDoc"])
        #expect(throws: CommandError.self) { try settings.resolvedGerberLayers(one, relativeTo: projectURL) }
        #expect(try Data(contentsOf: url) == original.originalData)
        await project.close()
    }

    @Test func settingsGenerateExcelAndJSONAndTrackTemplateContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "output-settings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let project = try await ProjectSession.open(root.appending(path: "P.PrjPcb"), store: DocumentStore())
        let url = root.appending(path: "J.OutJob")
        var text = try OutputJobText(data: Data(contentsOf: url))
        var bom = OutputGenerationSettings(); bom.bomFormat = .xlsx; bom.folder = "exports"; bom.filename = "Assembly"; bom.columns = ["Quantity", "Designators"]
        text = try text.replacing(.setGenerationSettings(output: 4, bom))
        var net = OutputGenerationSettings(); net.netlist = .json; net.folder = "exports"; net.filename = "Connectivity"
        text = try text.replacing(.setGenerationSettings(output: 6, net))
        let runner = OutputJobRun(job: try OutputJob(data: text.originalData), url: url, project: project, pdf: { _ in Data() })
        let plan = runner.plan()
        #expect(plan.outputs[3].folders == [.resolved(root.appending(path: "exports"))])
        var failures: [String] = [], files: [URL] = []
        for await event in runner.run(outputs: [4, 6]) {
            if event.phase == .failed { failures.append(event.error ?? "failure") }
            if event.phase == .written { files += event.files }
        }
        #expect(failures.isEmpty)
        #expect(Set(files.map(\.lastPathComponent)) == ["Assembly.xlsx", "Connectivity.json"])
        #expect(try Data(contentsOf: root.appending(path: "exports/Assembly.xlsx")).prefix(4) == Data([0x50, 0x4b, 3, 4]))
        #expect(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "exports/Connectivity.json"))) is [String: Any])
        await project.close()
    }

    @Test func customFabricationFolderRefusesUnrelatedFilesAndQualifiedMissingSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "output-safety-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let project = try await ProjectSession.open(root.appending(path: "P.PrjPcb"), store: DocumentStore())
        let url = root.appending(path: "J.OutJob")
        let original = try OutputJobText(data: Data(contentsOf: url))
        var settings = OutputGenerationSettings(); settings.folder = "exports"; settings.filename = "Release"
        let text = try original.replacing(.setGenerationSettings(output: 1, settings))
        let directory = root.appending(path: "exports/Release-1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keep = directory.appending(path: "owner-notes.txt"), bytes = Data("Keep these notes".utf8)
        try bytes.write(to: keep)
        let runner = OutputJobRun(job: try OutputJob(data: text.originalData), url: url, project: project, pdf: { _ in Data() })
        var failed = false
        for await event in runner.run(outputs: [1]) { if event.phase == .failed { failed = true } }
        #expect(failed); #expect(try Data(contentsOf: keep) == bytes)
        for path in ["Old/B.PcbDoc", "/old/B.PcbDoc", "C:\\old\\B.PcbDoc"] {
            let changed = try text.replacing(.setSource(output: 1, path))
            let plan = OutputJobPlan(job: try OutputJob(data: changed.originalData), project: project)
            if case .blocked = plan.outputs[0].support {} else { Issue.record("Qualified missing source must not fall back by basename") }
        }
        let fixed = try text.replacing(.setSource(output: 1, "B.PcbDoc"))
        let repaired = OutputJobPlan(job: try OutputJob(data: fixed.originalData), project: project).outputs[0]
        #expect(repaired.sources.map { $0.resolvingSymlinksInPath() } == [root.appending(path: "B.PcbDoc").resolvingSymlinksInPath()])
        await project.close()
    }


    @Test func templateChangesInvalidateFingerprintAndTemplateCannotBeOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "output-template-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let project = try await ProjectSession.open(root.appending(path: "P.PrjPcb"), store: DocumentStore())
        let url = root.appending(path: "J.OutJob"), target = root.appending(path: "BOM.xlsx")
        try BOMWorkbook.write(columns: ["Column=Quantity"], rows: [], fields: [:]).write(to: target)
        var settings = OutputGenerationSettings(); settings.bomFormat = .xlsx; settings.folder = "."; settings.filename = "BOM"; settings.template = "BOM.xlsx"
        let text = try OutputJobText(data: Data(contentsOf: url)).replacing(.setGenerationSettings(output: 4, settings))
        let runner = OutputJobRun(job: try OutputJob(data: text.originalData), url: url, project: project, pdf: { _ in Data() })
        let output = runner.plan().outputs[3], first = try await runner.fingerprint(for: runner.plan().outputs[3])
        let changed = try BOMWorkbook.write(columns: ["Column=Quantity", "Column=Designators"], rows: [], fields: [:])
        try changed.write(to: target)
        #expect(try await runner.fingerprint(for: output) != first)
        var refused = false
        for await event in runner.run(outputs: [4]) { if event.phase == .failed, event.error?.contains("overwrite") == true { refused = true } }
        #expect(refused); #expect(try Data(contentsOf: target) == changed)
        await project.close()
    }

    @Test func qualifiedSourceDistinguishesSameNamedBoards() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "output-sources-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try OutputJobFixture.create(at: root)
        let nested = root.appending(path: "Other/B.PcbDoc")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try OutputJobFixture.board().write(to: nested)
        let projectURL = root.appending(path: "P.PrjPcb")
        var data = try Data(contentsOf: projectURL); data += Data("[Document4]\nDocumentPath=Other/B.PcbDoc\n".utf8); try data.write(to: projectURL)
        let project = try await ProjectSession.open(projectURL, store: DocumentStore())
        let job = try OutputJobText(data: Data(contentsOf: root.appending(path: "J.OutJob")))
        let changed = try job.replacing(.setSource(output: 1, "Other/B.PcbDoc"))
        let output = OutputJobPlan(job: try OutputJob(data: changed.originalData), project: project).outputs[0]
        #expect(output.sources.map { $0.resolvingSymlinksInPath() } == [nested.resolvingSymlinksInPath()])
        #expect(output.support == .supported(.gerber, notice: nil))
        var settings = OutputGenerationSettings(); settings.folder = "exports"; settings.filename = "Release"
        let both = try job.replacing(.setSource(output: 1, "[Project Physical Documents]")).replacing(.setGenerationSettings(output: 1, settings))
        let url = root.appending(path: "J.OutJob")
        let run = OutputJobRun(job: try OutputJob(data: both.originalData), url: url, project: project, pdf: { _ in Data() })
        var written: [URL] = []
        for await event in run.run(outputs: [1]) { if event.phase == .written { written += event.files }; #expect(event.phase != .failed) }
        #expect(written.contains { $0.deletingLastPathComponent().lastPathComponent == "Release-2" })
        let before = try written.map { try Data(contentsOf: $0) }
        let one = try both.replacing(.setSource(output: 1, "B.PcbDoc"))
        let rerun = OutputJobRun(job: try OutputJob(data: one.originalData), url: url, project: project, pdf: { _ in Data() })
        var refused = false
        for await event in rerun.run(outputs: [1]) { if event.phase == .failed { refused = true } }
        #expect(refused)
        #expect(try written.map { try Data(contentsOf: $0) } == before)
        await project.close()
    }
    @Test func relativePathsKeepFolderIdentity() throws {
        let project = URL(filePath: "/work/board/P.PrjPcb"), target = URL(filePath: "/work/templates/BOM.xlsx")
        #expect(OutputGenerationSettings.relativePath(target, to: project) == "../templates/BOM.xlsx")
        #expect(OutputGenerationSettings.relativePath(project.deletingLastPathComponent(), to: project) == ".")
        #expect(try OutputGenerationSettings.path(".", relativeTo: project) == project.deletingLastPathComponent().standardizedFileURL)
        #expect(try OutputGenerationSettings.path("../templates/BOM.xlsx", relativeTo: project) == target)
        #expect(try OutputGenerationSettings.path("BOM [v2].xlsx", relativeTo: project).lastPathComponent == "BOM [v2].xlsx")
        #expect(throws: (any Error).self) { try OutputGenerationSettings.path("C:\\old\\BOM.xlsx", relativeTo: project) }
    }
}
