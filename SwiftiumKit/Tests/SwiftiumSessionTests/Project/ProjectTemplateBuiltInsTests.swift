import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSession
import Testing

@Suite struct ProjectTemplateBuiltInsTests {
    @Test func builtInsAreWrittenOnceLoadAndPassCheck() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "builtins-\(UUID().uuidString)/Templates")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["Empty.PrjTpl", "Swiftium Default.PrjTpl"])
        for builtIn in ProjectTemplate.BuiltIn.allCases {
            let url = folder.appending(path: builtIn.folderName)
            let template = try ProjectTemplate.load(from: url)
            #expect(template.name == builtIn.rawValue && template.schematic.sheetSize == .a4 && template.library.createLocalLibrary)
            #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
        }
        let pages = try ProjectTemplate.load(from: folder.appending(path: "Swiftium Default.PrjTpl")).schematic.sheets
        #expect(pages.map(\.name) == ["TOP", "MAIN", "COVER", "BLOC", "HARNESS", "MECHANICAL", "REVISION", "CLASSES"])
        #expect(pages.map(\.role) == [.root, .function, .function, .function, .interfaces, .mechanical, .function, .function])
        #expect(try ProjectTemplate.load(from: folder.appending(path: "Empty.PrjTpl")).schematic.sheets.map(\.name) == ["Top"])
        // A removed built-in is regenerated; an existing one is refused by writeBuiltIn.
        try FileManager.default.removeItem(at: folder.appending(path: "Empty.PrjTpl"))
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Empty.PrjTpl/template.json").path))
        await #expect(throws: (any Error).self) { try await ProjectTemplate.writeBuiltIn(.empty, to: folder.appending(path: "Empty.PrjTpl")) }
    }

    private static func tempFolder() -> URL { FileManager.default.temporaryDirectory.appending(path: "builtins-\(UUID().uuidString)/Templates") }

    @Test func swiftiumDefaultContentAndCreatedProject() async throws {
        let folder = Self.tempFolder(), root = folder.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        let url = folder.appending(path: "Swiftium Default.PrjTpl"), template = try ProjectTemplate.load(from: url)
        #expect(template.builtIn?.name == "Swiftium Default" && template.builtIn?.revision == 5 && template.isBuiltIn)
        #expect(template.schematic.sheets.map(\.kind) == ["top", nil, "cover", "block", "harness", "mechanical", "revision", "classes"])
        #expect(template.schematic.sheets.map(\.content) == ["Sheets/TOP.SchDoc", nil, "Sheets/COVER.SchDoc", "Sheets/BLOC.SchDoc", "Sheets/HARNESS.SchDoc",
                                                             "Sheets/MECHANICAL.SchDoc", "Sheets/REVISION.SchDoc", "Sheets/CLASSES.SchDoc"])
        #expect(template.schematic.sheetSize == .a4 && template.schematic.titleBlock?.company == "" && template.library.createLocalLibrary && template.library.links.isEmpty)
        let sheetTemplate = try #require(template.schematic.sheetTemplate)
        #expect(FileManager.default.fileExists(atPath: url.appending(path: sheetTemplate).path))
        #expect(template.boards.map(\.path) == ["Boards/80x60.PcbDoc"] && ProjectTemplateCatalog.row(url).defaultBoard == "Boards/80x60.PcbDoc")
        #expect(template.stackups.map(\.path) == ["Stackups/eurocircuits-4L-1.55.stackup"] && template.stackups.first?.isDefault == true)
        #expect(template.rules.first?.path == "Rules/eurocircuits-6C.RUL" && template.vias == "Vias/Vias.PvLib")
        #expect(template.outputs.map(\.path) == ["Outputs/Default.OutJob"] && template.outputs[0].include)
        let job = try Data(contentsOf: url.appending(path: "Outputs/Default.OutJob"))
        #expect(try job == OutputJobText.defaultJob(named: "Default.OutJob").originalData)
        #expect(ProjectTemplate.readOutputs(template, issues: [], in: url)["Outputs/Default.OutJob"]?.job?.groups.first?.outputs.count == 7)
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
        let options = template.defaultOptions(named: "Demo")
        let created = try await ProjectTemplate.createProject(from: url, in: root, options: options)
        let dir = created.project.deletingLastPathComponent()
        let sheets = ["[0] TOP", "[1] MAIN", "[A] COVER", "[B] BLOC", "[C] HARNESS", "[D] MECHANICAL", "[E] REVISION", "[F] CLASSES"].map { $0 + ".SchDoc" }
        #expect(created.paths.filter { $0.hasSuffix(".SchDoc") } == sheets && created.paths.contains("80x60.PcbDoc") && created.paths.contains("Stackups/eurocircuits-4L-1.55.stackup") && created.paths.contains { $0.hasSuffix("6C.RUL") }, "\(created.paths)")
        // The project receives the job as a member with its template placeholders bound: every PCB output on the
        // board, the BOM on the project, schematic prints on the whole project. Its folders resolve in the new project (an empty
        // PRJ_Revision writes its own name, as Altium does: 2026-11-17).
        let createdJob = try Data(contentsOf: dir.appending(path: "Default.OutJob"))
        #expect(try created.paths.contains("Default.OutJob") && createdJob == OutputJobText(data: job).bindingTemplateSources(board: "80x60.PcbDoc").originalData)
        #expect(!String(decoding: createdJob, as: UTF8.self).contains("[PCB Document 1]"))
        #expect(try OutputJob(data: createdJob).groups[0].outputs.map(\.documentPath) == ["80x60.PcbDoc", "80x60.PcbDoc", "[Project]", "80x60.PcbDoc", "[Project Physical Documents]", "80x60.PcbDoc", "80x60.PcbDoc"])
        let project = try await ProjectSession.open(created.project, store: DocumentStore())
        let plan = OutputJobPlan(job: try OutputJob(data: createdJob), project: project)
        let today = Date.ISO8601FormatStyle(timeZone: .current).year().month().day().format(Date())
        #expect(plan.outputs.prefix(6).map(\.folders) == ["Fabrication", "Fabrication", "Assembly", "Assembly", "Documentation", "Fabrication"].map { [.resolved(dir.appending(path: "Outputs/\(today)_Demo_PRJ_Revision/\($0)"))] }, "\(plan.outputs.map(\.folders))")
        // PCB Print sits on the Publish medium, which has no GeneratedFiles folder in the plan (the runner skips it anyway).
        #expect(plan.outputs.last?.folders == [.needsFolder("No linked GeneratedFiles medium")])
        // ODB++ and PCB Print are Altium-only (no Swiftium generator, no sources); the five others resolve sources.
        #expect(plan.outputs.map { if case .altiumOnly = $0.support { true } else { false } } == [false, false, false, false, false, true, true], "\(plan.outputs.map(\.support))")
        #expect(plan.outputs.filter { if case .altiumOnly = $0.support { false } else { true } }.allSatisfy { !$0.sources.isEmpty }, "\(plan.outputs.map(\.sources))")
        await project.close()
        let cover = try SchematicDocument(contentsOf: dir.appending(path: "[A] COVER.SchDoc")).schematic
        let kind = cover.drawingOrder.compactMap { cover.nodes[$0] }.first { $0.record == .parameter && $0.properties["NAME"] == ProjectTemplate.sheetKindParameter }
        #expect(kind?.properties["TEXT"] == "cover")
        // Every fixed page has its content under the sheet template; TOP's symbols name created files.
        for name in sheets where name != "[1] MAIN.SchDoc" {
            let sheet = try SchematicDocument(contentsOf: dir.appending(path: name)).schematic
            #expect(sheet.drawingOrder.contains { sheet.nodes[$0]?.record == .template } && sheet.drawingOrder.count(where: { [.line, .label, .sheetSymbol].contains(sheet.nodes[$0]?.record) }) > 20, "\(name)")
        }
        let top = try SchematicDocument(contentsOf: dir.appending(path: "[0] TOP.SchDoc")).schematic
        let files = top.drawingOrder.compactMap { top.nodes[$0] }.filter { $0.record == .sheetFileName }.compactMap { if case let .text(value) = $0.content { value } else { nil } }
        #expect(files.count == 7 && files.allSatisfy { FileManager.default.fileExists(atPath: dir.appending(path: $0).path) }, "\(files)")
    }

    @Test func olderRevisionIsRegeneratedSameRevisionAndForeignFoldersAreLeft() async throws {
        let folder = Self.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        let url = folder.appending(path: "Swiftium Default.PrjTpl"), marker = url.appending(path: "marker.txt")
        // Same revision: untouched.
        try Data("x".utf8).write(to: marker)
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        // Older revision (stored by hand, as an old app wrote it): regenerated, the marker is gone.
        let manifest = url.appending(path: "template.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        object["builtIn"] = ["name": "Swiftium Default", "revision": 1]
        try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        #expect(try !FileManager.default.fileExists(atPath: marker.path) && ProjectTemplate.load(from: url).builtIn?.revision == 5)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Empty.PrjTpl", "Swiftium Default.PrjTpl"])
        // A folder of that name without the built-in mark is the user's: never replaced.
        object["builtIn"] = nil
        try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        try Data("x".utf8).write(to: marker)
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        #expect(try FileManager.default.fileExists(atPath: marker.path) && ProjectTemplate.load(from: url).builtIn == nil)
    }

    @Test func builtInsAreReadOnlyAndDuplicateIsEditable() async throws {
        let folder = Self.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try await ProjectTemplate.ensureBuiltIns(in: folder)
        let url = folder.appending(path: "Swiftium Default.PrjTpl"), before = try Data(contentsOf: url.appending(path: "template.json"))
        let message = "Built-in template: duplicate it to edit"
        await #expect { try await ProjectTemplate.addSheet(name: "Power", in: url) } throws: { "\($0)".contains(message) }
        #expect { try ProjectTemplate.setCreateLocalLibrary(false, in: url) } throws: { "\($0)".contains(message) }
        #expect { try ProjectTemplate.removeSheet("Cover", in: url) } throws: { "\($0)".contains(message) }
        #expect { try ProjectTemplate.setDefaultVia(named: nil, in: url) } throws: { "\($0)".contains(message) }
        #expect(try Data(contentsOf: url.appending(path: "template.json")) == before)
        // The file-writing statics refuse first: the folder tree (paths and bytes) is unchanged.
        func tree() throws -> [String: Data] {
            var files: [String: Data] = [:]
            for case let file as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)! where !file.hasDirectoryPath {
                files[file.path] = try Data(contentsOf: file)
            }
            return files
        }
        let snapshot = try tree()
        await #expect { _ = try await ProjectTemplate.setSheetTemplate(.generate(.init()), fileName: "New", in: url) } throws: { "\($0)".contains(message) }
        await #expect { _ = try await ProjectTemplate.addStackup(.starter("x"), named: "New", to: url) } throws: { "\($0)".contains(message) }
        await #expect { _ = try await ProjectTemplate.addBoard(.init(standard: .feather), named: "New", to: url) } throws: { "\($0)".contains(message) }
        #expect { try ProjectTemplate.addVia(.init(name: "New", drill: 0.3, pad: 0.6), to: url) } throws: { "\($0)".contains(message) }
        #expect(try tree() == snapshot)
        let copy = folder.appending(path: "Mine.PrjTpl")
        try ProjectTemplate.duplicate(from: url, to: copy)
        #expect(try !ProjectTemplate.load(from: copy).isBuiltIn)
        try await ProjectTemplate.addSheet(name: "Power", in: copy)
        #expect(try ProjectTemplate.load(from: copy).schematic.sheets.count == 9)
    }
}
