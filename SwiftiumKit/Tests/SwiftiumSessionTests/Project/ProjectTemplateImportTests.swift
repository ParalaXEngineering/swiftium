import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import Testing

/// Import from a project (plan 3.6), on a generated project: three sheets (one with a sheet template), a board, an OutJob and a library.
@Suite struct ProjectTemplateImportTests {
    /// `[0] TOP` (A4, with T.SchDot), `[A] COVER` (A3), `[1] POWER` (A4), Board.PcbDoc, Job.OutJob, Parts.SchLib and a missing Gone.SchLib.
    func project() async throws -> (root: URL, prjPcb: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), dir = root.appending(path: "Proj")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await SheetTemplateGenerator.write(.init(company: "ACME"), to: dir.appending(path: "T.SchDot"))
        try await SheetFile.create(at: dir.appending(path: "[0] TOP.SchDoc"), size: .a4, template: dir.appending(path: "T.SchDot"), projectFolder: dir)
        try await SheetFile.create(at: dir.appending(path: "[A] COVER.SchDoc"), size: .a3)
        try await SheetFile.create(at: dir.appending(path: "[1] POWER.SchDoc"), size: .a4)
        var board = BoardGenerator.Options(standard: .feather)
        board.stackup = try StackupFile.starterProfiles().first { $0.name == "4-layer" }?.file
        board.rules = [try ProjectCreationTests.rul([("Width", "Base_Width", ProjectCreationTests.width)])]
        try await BoardGenerator.write(board, to: dir.appending(path: "Board.PcbDoc"))
        try Data("x".utf8).write(to: dir.appending(path: "Job.OutJob"))
        try await LibraryFile.create(at: dir.appending(path: "Parts.SchLib"))
        var document = try ProjectDocument.newProject()
        for path in ["[0] TOP.SchDoc", "[A] COVER.SchDoc", "[1] POWER.SchDoc", "Board.PcbDoc", "Job.OutJob", "Parts.SchLib", "Gone.SchLib"] {
            document = try document.addingDocument(path: path)
        }
        try document.preservingData().write(to: dir.appending(path: "Proj.PrjPcb"))
        return (root, dir.appending(path: "Proj.PrjPcb"))
    }

    @Test func planReadsSheetsInOrderTheTemplateStackupRulesOutJobsAndLibraries() async throws {
        let (root, prjPcb) = try await project(); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try ProjectTemplate.importPlan(from: prjPcb)
        #expect(plan.sheets.map(\.name) == ["[0] TOP", "[A] COVER", "[1] POWER"])
        #expect(plan.sheets.map(\.kind) == ["top", "cover", nil])
        #expect(plan.sheets.map(\.size) == [.a4, .a3, .a4])
        #expect(plan.sheets.map(\.content) == [false, true, false])
        #expect(plan.sheets.map(\.templateFile) == ["T.SchDot", nil, nil])
        #expect(plan.sheetTemplate?.lastPathComponent == "T.SchDot" && plan.board?.lastPathComponent == "Board.PcbDoc")
        #expect(plan.outJobs.map(\.lastPathComponent) == ["Job.OutJob"])
        #expect(plan.libraries.map { $0.url != nil } == [true, false] && plan.notes == ["Library not found: Gone.SchLib"])
        // Pure: nothing was written beside the project.
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: prjPcb.deletingLastPathComponent().path)).count == 8)
        await #expect(throws: (any Error).self) { try ProjectTemplate.importPlan(from: prjPcb.deletingLastPathComponent().appending(path: "Board.PcbDoc")) }
    }

    @Test func importWritesATemplateThatChecksAndCopiesTickedContentOnly() async throws {
        let (root, prjPcb) = try await project(); defer { try? FileManager.default.removeItem(at: root) }
        var plan = try ProjectTemplate.importPlan(from: prjPcb)
        let made = try await ProjectTemplate.importProject(plan, contentSheets: ["[A] COVER"], name: "Imp", to: root)
        #expect(made == root.appending(path: "Imp.PrjTpl"))
        let template = try ProjectTemplate.load(from: made)
        #expect(template.schematic.sheets.map(\.name) == ["[0] TOP", "[A] COVER", "[1] POWER"] && template.schematic.sheets.map(\.role) == [.root, .function, .function])
        #expect(template.schematic.sheets.map(\.size) == [nil, .a3, nil] && template.schematic.sheets.map(\.kind) == ["top", "cover", nil])
        #expect(template.schematic.sheets.map(\.content) == [nil, "Sheets/[A] COVER.SchDoc", nil] && template.schematic.sheetSize == .a4)
        #expect(template.schematic.sheetTemplate == "Templates/T.SchDot")
        #expect(template.stackups == [.init(path: "Stackups/Board.stackup", isDefault: true)] && template.rules == [.init(path: "Rules/Board.RUL")])
        #expect(template.outputs == [.init(path: "Outputs/Job.OutJob")] && template.library.createLocalLibrary)
        #expect(template.library.links == [.init(path: prjPcb.deletingLastPathComponent().appending(path: "Parts.SchLib").standardizedFileURL.path, mode: .link)])
        #expect(try StackupFile.read(made.appending(path: "Stackups/Board.stackup")).stack.copperLayerCount == 4)
        #expect(try await ProjectTemplate.check(folder: made).allSatisfy { $0.severity != .error })
        #expect(try Data(contentsOf: made.appending(path: "Sheets/[A] COVER.SchDoc")) == Data(contentsOf: plan.sheets[1].url))
        #expect(!FileManager.default.fileExists(atPath: made.appending(path: "Sheets/[1] POWER.SchDoc").path))
        // The template creates a project: the linked library is referenced, not copied.
        let created = try await ProjectTemplate.createProject(from: made, in: root, options: template.defaultOptions(named: "New"))
        // The project's own prefixes are kept, never doubled.
        #expect(created.paths.filter { $0.hasSuffix(".SchDoc") } == ["[0] TOP.SchDoc", "[A] COVER.SchDoc", "[1] POWER.SchDoc"] && !created.paths.contains { $0.hasSuffix("Parts.SchLib") })
        // An existing destination, an unknown sheet and a plan without a sheet template are handled.
        await #expect(throws: (any Error).self) { try await ProjectTemplate.importProject(plan, contentSheets: [], name: "Imp", to: root) }
        await #expect(throws: (any Error).self) { try await ProjectTemplate.importProject(plan, contentSheets: ["Nope"], name: "Imp2", to: root) }
        plan.sheetTemplate = nil
        let bare = try await ProjectTemplate.importProject(plan, contentSheets: [], name: "Bare", to: root)
        #expect(try ProjectTemplate.load(from: bare).schematic.sheetTemplate == nil)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)).filter { $0.hasPrefix(".swiftium-template-") }.isEmpty)
    }

    @Test func aFailedImportLeavesNoFolder() async throws {
        let (root, prjPcb) = try await project(); defer { try? FileManager.default.removeItem(at: root) }
        var plan = try ProjectTemplate.importPlan(from: prjPcb)
        plan.sheets[1].name = "a:b"
        await #expect(throws: (any Error).self) { try await ProjectTemplate.importProject(plan, contentSheets: [], name: "Bad", to: root) }
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) == ["Proj"])
    }
}
