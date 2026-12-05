import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct ProjectCreationTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// Files below `folder` as relative paths; `.git` counts once as `.git/`.
    func tree(_ folder: URL) -> Set<String> {
        let base = folder.resolvingSymlinksInPath().path + "/"
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var paths = Set<String>()
        for case let url as URL in enumerator {
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
            if path == ".git" { paths.insert(".git/"); enumerator.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true { paths.insert(path) }
        }
        return paths
    }
    func names(_ folder: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
    func write(_ bytes: Data, _ path: String, in folder: URL) throws {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }
    static let width = RuleFileTests.width
    /// A rule file of (kind, name, extra keys) rules, priority 1 each.
    static func rul(_ rules: [(String, String, String)]) throws -> RuleFile {
        try RuleFileTests.file(rules.enumerated().map { RuleFileTests.line($1.0, $1.1, priority: 1, id: "ZZZZZZ" + String(UnicodeScalar(UInt8(65 + $0))) + "A", $1.2) })
    }
    /// Every resource category, with an excluded missing board and rule that must not block or be copied.
    func fullTemplate(in root: URL) async throws -> (URL, ProjectTemplate) {
        let dir = root.appending(path: "Full.PrjTpl")
        let sheet = try SchematicDocument.newSheet()
        try write(try sheet.preservingData(sheet.schematic), "Templates/A4.SchDot", in: dir)
        try FileManager.default.createDirectory(at: dir.appending(path: "Library"), withIntermediateDirectories: true)
        try await LibraryFile.create(at: dir.appending(path: "Library/Parts.SchLib"))
        try write(Data("[OutputDatabaseLinkFile]\nVersion=1.1\n[DatabaseLinks]\n".utf8), "Library/Parts.DbLib", in: dir)
        try FileManager.default.createDirectory(at: dir.appending(path: "Stackups"), withIntermediateDirectories: true)
        for (name, file) in try StackupFile.starterProfiles().prefix(2) { try await StackupFile.write(file, to: dir.appending(path: "Stackups/\(name).stackup")) }
        try write(Data(RuleEditorBoard.bytes), "Boards/Small.PcbDoc", in: dir)
        try write(Self.rul([("Width", "Base_Width", Self.width)]).data, "Rules/Base.RUL", in: dir)
        try write(Data("x".utf8), "Outputs/Fab.OutJob", in: dir)
        try write(PadViaLibrary(name: "Standard.PvLib").encoded(), "Vias/Standard.PvLib", in: dir)
        var template = ProjectTemplate.starter(named: "Full")
        template.schematic.sheetTemplate = "Templates/A4.SchDot"
        template.schematic.sheets.append(.init(name: "Power", role: .power))
        template.library.links = [.init(path: "Library/Parts.SchLib"), .init(path: "Library/Parts.DbLib")]
        template.stackups = [.init(path: "Stackups/2-layer.stackup"), .init(path: "Stackups/4-layer.stackup", isDefault: true)]
        template.boards = [.init(path: "Boards/Small.PcbDoc", isDefault: true), .init(path: "Boards/Missing.PcbDoc", include: false)]
        template.rules = [.init(path: "Rules/Base.RUL"), .init(path: "Rules/Missing.RUL", include: false)]
        template.outputs = [.init(path: "Outputs/Fab.OutJob")]
        template.vias = "Vias/Standard.PvLib"
        try write(try template.encoded(), ProjectTemplate.manifestName, in: dir)
        return (dir, template)
    }

    @Test func sheetFileNamesTakeKindLettersDigitsInOrderAndKeepAnExistingPrefix() {
        let sheets: [ProjectTemplate.Sheet] = [.init(name: "TOP", role: .root), .init(name: "Power", role: .function), .init(name: "COVER", role: .function, kind: "cover"),
                                               .init(name: "BLOC", role: .function, kind: "block"), .init(name: "HARNESS", role: .interfaces, kind: "harness"),
                                               .init(name: "MECHANICAL", role: .mechanical, kind: "mechanical"), .init(name: "REVISION", role: .function, kind: "revision"),
                                               .init(name: "CLASSES", role: .function, kind: "classes"), .init(name: "[2] IO", role: .function), .init(name: "Sensors", role: .function, kind: "custom"),
                                               .init(name: "[A] Old cover", role: .function, kind: "cover")]
        #expect(ProjectTemplate.sheetFileNames(sheets) == ["[0] TOP", "[1] Power", "[A] COVER", "[B] BLOC", "[C] HARNESS", "[D] MECHANICAL", "[E] REVISION", "[F] CLASSES",
                                                           "[2] IO", "[3] Sensors", "[A] Old cover"])
    }

    @Test func starterCreatesProjectSheetAndLocalLibraries() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: source)
        let template = try ProjectTemplate.load(from: source), options = template.defaultOptions(named: "Demo")
        #expect(options.name == "Demo" && options.stackup == nil && options.board == nil && options.generate == nil && !options.gitInit)
        let plan = try template.plan(options)
        #expect(plan == ["Demo.PrjPcb", "[0] Top.SchDoc", "Libraries/Demo.SchLib", "Libraries/Demo.PcbLib"])
        let created = try await ProjectTemplate.createProject(from: source, in: root, options: options), url = created.project
        #expect(created.paths == plan)
        #expect(url == root.appending(path: "Demo/Demo.PrjPcb"))
        #expect(tree(root.appending(path: "Demo")) == Set(plan))
        #expect(try names(root) == ["Starter.PrjTpl", "Demo"])
        let project = try ProjectDocument(data: Data(contentsOf: url))
        let references = project.resolveDocuments(relativeTo: url.deletingLastPathComponent())
        #expect(references.map(\.path) == ["[0] Top.SchDoc", "Libraries\\Demo.SchLib", "Libraries\\Demo.PcbLib"])
        #expect(references.allSatisfy { $0.status == .found })
        #expect(project.parameterRows.map(\.name) == ProjectParameter.defaults.map(\.name))
    }

    /// DF-203: a copied DbLib takes its relative database file along (path kept); absolute, SQL Server, missing and leaving ones copy nothing.
    @Test func aCopiedDbLibTakesItsRelativeDatabaseAlong() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appending(path: "Db.PrjTpl")
        func dblib(_ text: String) -> Data { Data("[OutputDatabaseLinkFile]\r\nVersion=1.1\r\n[DatabaseLinks]\r\nConnectionString=Provider=ACE;\(text)\r\n".utf8) }
        let names = ["Mdb": "Data Source=Data\\parts.mdb", "Sqlite": "DBQ=parts.sqlite", "Share": "Data Source=Data/parts.mdb", "Leave": "Data Source=..\\..\\outside.mdb",
                     "Gone": "Data Source=gone.accdb", "Abs": "Data Source=C:\\data\\a.mdb", "Srv": "Data Source=192.0.2.10"]
        for (name, text) in names { try write(dblib(text), "Library/\(name).DbLib", in: dir) }
        try write(Data("mdb bytes".utf8), "Library/Data/parts.mdb", in: dir)
        try write(Data("sqlite bytes".utf8), "Library/parts.sqlite", in: dir)
        try write(Data("outside".utf8), "outside.mdb", in: root)
        var template = ProjectTemplate.starter(named: "Db")
        template.library.links = ["Mdb", "Sqlite", "Share", "Leave", "Gone", "Abs", "Srv"].map { .init(path: "Library/\($0).DbLib") }
        template.library.createLocalLibrary = false
        try write(try template.encoded(), ProjectTemplate.manifestName, in: dir)
        let notes = try ProjectTemplate.load(from: dir).libraryStatus(in: dir).map(\.note)
        #expect(notes == [nil, nil, nil, "database path leaves the project folder", "database file not found", nil, nil])
        let options = template.defaultOptions(named: "Demo")
        let plan = try template.plan(options, in: dir)
        #expect(plan.filter { $0.hasPrefix("Libraries/") } == ["Libraries/Mdb.DbLib", "Libraries/Data/parts.mdb", "Libraries/Sqlite.DbLib", "Libraries/parts.sqlite", "Libraries/Share.DbLib",
                                                              "Libraries/Leave.DbLib", "Libraries/Gone.DbLib", "Libraries/Abs.DbLib", "Libraries/Srv.DbLib"])
        let created = try await ProjectTemplate.createProject(from: dir, in: root, options: options)
        #expect(created.paths == plan)
        let project = root.appending(path: "Demo")
        #expect(try Data(contentsOf: project.appending(path: "Libraries/Data/parts.mdb")) == Data("mdb bytes".utf8))
        #expect(try Data(contentsOf: project.appending(path: "Libraries/parts.sqlite")) == Data("sqlite bytes".utf8))
        #expect(tree(project).filter { !$0.hasSuffix(".DbLib") && !$0.hasSuffix(".PrjPcb") && !$0.hasSuffix(".SchDoc") }.sorted() == ["Libraries/Data/parts.mdb", "Libraries/parts.sqlite"])
    }

    @Test func twoDbLibsWithOneTargetAndDifferentFilesAreRefused() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appending(path: "Clash.PrjTpl")
        func dblib(_ text: String) -> Data { Data("[OutputDatabaseLinkFile]\r\nVersion=1.1\r\n[DatabaseLinks]\r\nConnectionString=Provider=ACE;\(text)\r\n".utf8) }
        try write(dblib("Data Source=parts.mdb"), "A/One.DbLib", in: dir)
        try write(dblib("Data Source=parts.mdb"), "B/Two.DbLib", in: dir)
        try write(Data("one".utf8), "A/parts.mdb", in: dir)
        try write(Data("two".utf8), "B/parts.mdb", in: dir)
        var template = ProjectTemplate.starter(named: "Clash")
        template.library.links = ["A/One.DbLib", "B/Two.DbLib"].map { .init(path: $0) }
        template.library.createLocalLibrary = false
        try write(try template.encoded(), ProjectTemplate.manifestName, in: dir)
        let options = template.defaultOptions(named: "Demo")
        #expect(throws: ProjectTemplate.Failure.self) { try template.plan(options, in: dir) }
        await #expect(throws: ProjectTemplate.Failure.self) { try await ProjectTemplate.createProject(from: dir, in: root, options: options) }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Demo").path))
    }

    @Test func fullTemplateCopiesChosenResourcesAndDefaults() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let (source, template) = try await fullTemplate(in: root)
        let options = template.defaultOptions(named: "Demo")
        #expect(options.stackup == "Stackups/4-layer.stackup" && options.board == "Boards/Small.PcbDoc")
        let plan = try template.plan(options)
        #expect(plan == ["Demo.PrjPcb", "[0] Top.SchDoc", "[1] Power.SchDoc", "Templates/A4.SchDot", "Libraries/Parts.SchLib", "Libraries/Parts.DbLib",
                         "Libraries/Demo.SchLib", "Libraries/Demo.PcbLib", "Small.PcbDoc", "Stackups/4-layer.stackup", "Rules/Base.RUL", "Fab.OutJob", "Standard.PvLib"])
        let url = try await ProjectTemplate.createProject(from: source, in: root, options: options).project
        let created = url.deletingLastPathComponent()
        #expect(tree(created) == Set(plan))
        // The included rule file is imported into the board; the copied rule file keeps its bytes.
        #expect(try await PcbDocument(contentsOf: created.appending(path: "Small.PcbDoc")).board.rules.rules.map(\.name).contains("Base_Width"))
        #expect(try Data(contentsOf: created.appending(path: "Rules/Base.RUL")) == Self.rul([("Width", "Base_Width", Self.width)]).data)
        let references = try ProjectDocument(data: Data(contentsOf: url)).resolveDocuments(relativeTo: created)
        #expect(references.map(\.path) == ["[0] Top.SchDoc", "[1] Power.SchDoc", "Libraries\\Parts.SchLib", "Libraries\\Parts.DbLib", "Libraries\\Demo.SchLib",
                                           "Libraries\\Demo.PcbLib", "Small.PcbDoc", "Fab.OutJob"])
        #expect(references.allSatisfy { $0.status == .found })
        // The sheet template is stored relative to the project, not to the template or the stage.
        let sheet = try SchematicDocument(contentsOf: created.appending(path: "[1] Power.SchDoc")).schematic
        #expect(sheet.nodes[sheet.drawingOrder[0]]?.properties["TEMPLATEFILENAME"] == "Templates\\A4.SchDot")
        #expect(!(try String(decoding: Data(contentsOf: url), as: UTF8.self)).contains("PrjTpl"))
        // Explicit none, and the non-default stackup.
        var other = options
        other.board = nil; other.stackup = "Stackups/2-layer.stackup"
        #expect(try !template.plan(other).contains("Small.PcbDoc") && template.plan(other).contains("Stackups/2-layer.stackup"))
        other.stackup = nil
        #expect(try !template.plan(other).contains { $0.hasPrefix("Stackups/") })
    }

    /// a template job's `[PCB Document 1]` (OutputDocumentPath or a configuration item) names the created board, a BOM on
    /// `[Project Physical Documents]` moves to `[Project]`, schematic prints keep the whole project; without a board PCB outputs are
    /// unbound. Line endings (CRLF, as Altium writes) are kept.
    @Test func createdOutputJobBindsTemplatePlaceholders() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let (source, template) = try await fullTemplate(in: root)
        func output(_ n: Int, _ type: String, _ path: String, _ item: String?) -> String {
            "OutputType\(n)=\(type)\r\nOutputName\(n)=O\(n)\r\nOutputCategory\(n)=Fabrication\r\nOutputDocumentPath\(n)=\(path)\r\nOutputVariantName\(n)=\r\nOutputEnabled\(n)=1\r\nOutputEnabled\(n)_OutputMedium1=\(n)\r\n"
                + (item.map { "Configuration\(n)_Name1=OutputConfigurationParameter1\r\nConfiguration\(n)_Item1=\($0)\r\n" } ?? "")
        }
        let job = "[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nName=Fab\r\nVariantName=[No Variations]\r\nOutputMedium1=Files\r\nOutputMedium1_Type=GeneratedFiles\r\n"
            + output(1, "Gerber X2", "[PCB Document 1]", "Record=GerberX2View|DocumentPath=[PCB Document 1]|GerberUnit=Metric")
            + output(2, "BOM_PartType", "[Project Physical Documents]", "OpenExported=False")
            + output(3, "Schematic Print", "[Project Physical Documents]", "Record=SchPrintView|DocumentPath=[Project Physical Documents]")
            + output(4, "ODB", "[PCB Document 1]", nil) + output(5, "PCB Print", "", "Record=PcbPrintView|DocumentPath=[PCB Document 1]")
            + "[PublishSettings]\r\n[GeneratedFilesSettings]\r\nRelativeOutputPath1=Project Outputs\r\n"
        try write(Data(job.utf8), "Outputs/Fab.OutJob", in: source)
        var options = template.defaultOptions(named: "Demo")
        for board in ["Small.PcbDoc", ""] {
            let created = try await ProjectTemplate.createProject(from: source, in: root, options: options).project.deletingLastPathComponent()
            let text = try String(decoding: Data(contentsOf: created.appending(path: "Fab.OutJob")), as: UTF8.self)
            #expect(!text.contains("[PCB Document 1]") && text.components(separatedBy: "\r\n").count == text.components(separatedBy: "\n").count, "\(text)")
            #expect(try OutputJob(data: Data(text.utf8)).groups[0].outputs.map(\.documentPath) == [board, "[Project]", "[Project Physical Documents]", board, board])
            #expect(text.contains("Configuration1_Item1=Record=GerberX2View|DocumentPath=\(board)|GerberUnit=Metric\r\n") && text.contains("Configuration5_Item1=Record=PcbPrintView|DocumentPath=\(board)\r\n"))
            #expect(text.contains("Configuration3_Item1=Record=SchPrintView|DocumentPath=[Project Physical Documents]\r\n"))
            options.name = "Bare"; options.board = nil
        }
    }

    @Test func refusesBadNamesChoicesCollisionsAndDestinations() async throws {
        let template = ProjectTemplate.starter()
        for bad in ["", "  ", " Demo", "Demo ", ".hidden", ".", "..", "a/b", "a\\b", "a:b", "a\0b", "a\u{7}b", "CON", "Demo."] {
            #expect(throws: ProjectTemplate.Failure.self) { try template.plan(.init(name: bad)) }
        }
        var full = template
        full.boards = [.init(path: "Boards/A.PcbDoc"), .init(path: "Boards/B.PcbDoc", include: false)]
        #expect { try full.plan(.init(name: "Demo", board: "Boards/B.PcbDoc")) } throws: { "\($0)".contains("is not an included board") }
        #expect { try full.plan(.init(name: "Demo", stackup: "Boards/A.PcbDoc")) } throws: { "\($0)".contains("is not an included stackup") }
        full.rules = [.init(path: "Rules/A/Base.RUL"), .init(path: "Rules/B/base.rul")]
        #expect { try full.plan(.init(name: "Demo")) } throws: { "\($0)".contains("both be created as Rules/base.rul") }
        full.rules = []
        full.library.links = [.init(path: "Library/demo.schlib")]
        #expect { try full.plan(.init(name: "Demo")) } throws: { "\($0)".contains("Libraries/Demo.SchLib") }
        full.library.links = []
        full.outputs = [.init(path: "Outputs/Libraries")]
        #expect { try full.plan(.init(name: "Demo")) } throws: { "\($0)".contains("Libraries") }

        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: source)
        try FileManager.default.createDirectory(at: root.appending(path: "Demo"), withIntermediateDirectories: false)
        await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: .init(name: "Demo")) } throws: { "\($0)".contains("already exists") }
        await #expect { try await ProjectTemplate.createProject(from: source, in: source, options: .init(name: "Inside")) } throws: { "\($0)".contains("outside the template folder") }
        #expect(try names(root) == ["Starter.PrjTpl", "Demo"] && names(source) == [ProjectTemplate.manifestName])
    }

    @Test func failureDuringFillOrPublicationLeavesNothing() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let (source, template) = try await fullTemplate(in: root)
        let options = template.defaultOptions(named: "Demo")
        // A chosen file the check reports missing blocks before any write.
        var missing = options
        try FileManager.default.moveItem(at: source.appending(path: "Rules/Base.RUL"), to: root.appending(path: "Base.RUL"))
        await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: missing) } throws: { "\($0)".contains("Missing: Rules/Base.RUL") }
        try FileManager.default.moveItem(at: root.appending(path: "Base.RUL"), to: source.appending(path: "Rules/Base.RUL"))
        // A board that is not a PcbDoc fails after the sheets and copies are staged.
        try Data("not a board".utf8).write(to: source.appending(path: "Boards/Small.PcbDoc"))
        await #expect(throws: (any Error).self) { try await ProjectTemplate.createProject(from: source, in: root, options: options) }
        #expect(try names(root) == ["Full.PrjTpl"])
        missing.board = nil
        // A failing publication after a complete, verified fill.
        try await SafeWrite.$checkpoint.withValue({ step, url in
            if step == .replace, url.lastPathComponent == "Demo" { throw CocoaError(.fileWriteUnknown) }
        }) {
            await #expect(throws: CocoaError.self) { try await ProjectTemplate.createProject(from: source, in: root, options: missing) }
        }
        #expect(try names(root) == ["Full.PrjTpl"])
        _ = try await ProjectTemplate.createProject(from: source, in: root, options: missing)
        #expect(try names(root) == ["Full.PrjTpl", "Demo"])
    }

    /// A template with the rule-editor board and the given rule files (manifest order; `false` = excluded).
    func rulesTemplate(in root: URL, _ files: [(String, RuleFile, Bool)], board: Bool = true) throws -> URL {
        let dir = root.appending(path: "Rules.PrjTpl")
        var template = ProjectTemplate.starter(named: "Rules")
        if board {
            try write(Data(RuleEditorBoard.bytes), "Boards/B.PcbDoc", in: dir)
            template.boards = [.init(path: "Boards/B.PcbDoc", isDefault: true)]
        }
        for (name, file, include) in files {
            try write(file.data, "Rules/\(name).RUL", in: dir)
            template.rules.append(.init(path: "Rules/\(name).RUL", include: include))
        }
        try write(try template.encoded(), ProjectTemplate.manifestName, in: dir)
        return dir
    }

    @Test func includedRuleFilesAreImportedIntoTheChosenBoard() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let base = try Self.rul([("Clearance", "Clearance", RuleFileTests.gap), ("Width", "Base_Width", Self.width)])
        let second = try Self.rul([("Clearance", "clearance", RuleFileTests.gap.replacingOccurrences(of: "12mil", with: "20mil")), ("Width", "Second_Width", Self.width)])
        let third = try Self.rul([("Width", "Third_Width", Self.width)])
        let source = try rulesTemplate(in: root, [("Base", base, true), ("Second", second, true), ("Third", third, false)])
        let options = try ProjectTemplate.load(from: source).defaultOptions(named: "Demo")
        let project = try await ProjectTemplate.createProject(from: source, in: root, options: options).project.deletingLastPathComponent()
        #expect(try names(project.appending(path: "Rules")) == ["Base.RUL", "Second.RUL"])
        #expect(try Data(contentsOf: project.appending(path: "Rules/Base.RUL")) == base.data && Data(contentsOf: project.appending(path: "Rules/Second.RUL")) == second.data)
        let rules = try await PcbDocument(contentsOf: project.appending(path: "B.PcbDoc")).board.rules.rules
        // Imported first (dense priorities per kind), then the board's remaining rules; the same-named board rule is replaced.
        let rows = rules.sorted { ($0.priority ?? 0) < ($1.priority ?? 0) }.map { "\($0.kind) \($0.name) \($0.priority ?? 0)" }
        #expect(rows.filter { $0.hasPrefix("Clearance") } == ["Clearance Clearance 1", "Clearance Clearance_HV 2", "Clearance USB_Power_Clearance 3"])
        #expect(rows.filter { $0.hasPrefix("Width") } == ["Width Base_Width 1", "Width Second_Width 2", "Width Width_Power 3", "Width Width 4"])
        #expect(!rows.contains { $0.contains("Third") })
        // Competing same-named rules: the manifest-first file (12 mil) wins over the later file (20 mil) and over the board's own rule.
        let winner = try #require(rules.first { $0.name == "Clearance" })
        #expect(winner.summary.contains("12") && !winner.summary.contains("20"), "\(winner.summary)")
        #expect(rules.filter { $0.name.lowercased() == "clearance" }.count == 1)
        // The project lists the rewritten board and verifies.
        let references = try ProjectDocument(data: Data(contentsOf: project.appending(path: "Demo.PrjPcb"))).resolveDocuments(relativeTo: project)
        #expect(references.contains { $0.path == "B.PcbDoc" && $0.status == .found })
    }

    /// DF-204: a generated board of the asked size, with the chosen stackup and the template's rules, and the template untouched.
    @Test func aGeneratedBoardIsCreatedWithTheChosenStackupAndTheTemplateRules() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try rulesTemplate(in: root, [("Base", try Self.rul([("Width", "Base_Width", Self.width)]), true)], board: false)
        let two = try #require(StackupFile.starterProfiles().first { $0.name == "2-layer" })
        try FileManager.default.createDirectory(at: source.appending(path: "Stackups"), withIntermediateDirectories: true)
        try await StackupFile.write(two.file, to: source.appending(path: "Stackups/Two.stackup"))
        try await StackupFile.write(try #require(StackupFile.starterProfiles().first { $0.name == "4-layer" }).file, to: source.appending(path: "Stackups/Four.stackup"))
        var template = try ProjectTemplate.load(from: source)
        template.stackups = [.init(path: "Stackups/Two.stackup"), .init(path: "Stackups/Four.stackup")]
        try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
        let before = tree(source)
        func size(_ project: URL) async throws -> (w: Double, h: Double, copper: Int, rules: [String]) {
            let document = try await PcbDocument(contentsOf: project.appending(path: "Gen.PcbDoc")), outline = document.preview3DParameters().outline
            let xs = outline.map(\.x), ys = outline.map(\.y)
            return (Double(xs.max()! - xs.min()!) * 2.54e-6, Double(ys.max()! - ys.min()!) * 2.54e-6, document.board.layerStack.copperLayerCount, document.board.rules.rules.map(\.name))
        }
        var options = ProjectTemplate.CreateOptions(name: "Gen", stackup: "Stackups/Two.stackup", generate: .init(width: 40, height: 30))
        let plan = try template.plan(options)
        #expect(plan.contains("Gen.PcbDoc") && plan.contains("Stackups/Two.stackup"))
        let custom = try await ProjectTemplate.createProject(from: source, in: root, options: options).project.deletingLastPathComponent()
        let made = try await size(custom)
        #expect(abs(made.w - 40) < 0.01 && abs(made.h - 30) < 0.01 && made.copper == 2 && made.rules.contains("Base_Width"))
        #expect(tree(custom).contains("Gen.PcbDoc"))
        let references = try ProjectDocument(data: Data(contentsOf: custom.appending(path: "Gen.PrjPcb"))).resolveDocuments(relativeTo: custom)
        #expect(references.contains { $0.path == "Gen.PcbDoc" && $0.status == .found })
        // the template stackup's impedance profiles come with the generated board.
        options.stackup = "Stackups/Four.stackup"
        let four = try await ProjectTemplate.createProject(from: source, in: try folder(), options: options).project.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: four.deletingLastPathComponent()) }
        #expect(try await PcbDocument(contentsOf: four.appending(path: "Gen.PcbDoc")).board.layerStack.impedanceProfiles.map(\.displayName) == ["S50", "D90"])
        // A standard, no stackup chosen: the generator default (4 layers).
        options = .init(name: "Gen", generate: .init(standard: .feather))
        let standard = try await ProjectTemplate.createProject(from: source, in: try folder(), options: options).project.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: standard.deletingLastPathComponent()) }
        let feather = try await size(standard)
        #expect(abs(feather.w - 50.8) < 0.01 && abs(feather.h - 22.86) < 0.01 && feather.copper == 4)
        #expect(tree(source) == before)
    }

    @Test func aGeneratedBoardRefusesATemplateBoardTooAndABadSize() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try rulesTemplate(in: root, [])
        let template = try ProjectTemplate.load(from: source)
        #expect(throws: (any Error).self) { try template.plan(.init(name: "Gen", board: "Boards/B.PcbDoc", generate: .init(width: 40, height: 30))) }
        do { _ = try template.plan(.init(name: "Gen", generate: .init(width: -1, height: 30))); Issue.record("a bad size was planned") } catch {
            #expect(String(describing: error).contains("Board width and height must be positive"))
        }
        #expect(try template.plan(.init(name: "Gen", generate: .init(width: 40, height: 30))).contains("Gen.PcbDoc"))
    }

    /// DF-475: the chosen board caches the included vias (library order, record bytes but LIBRARYID) and its board-wide RoutingVias
    /// rule names them in template mode, default first, limits widened to every included via; the narrower rule keeps its priority.
    @Test func includedViaTemplatesAreAppliedToTheChosenBoard() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        var library = PadViaLibrary(name: "Vias.PvLib")
        library.templates = [library.newVia(hole: 0.3, top: 0.6), library.newVia(hole: 0.2, top: 0.45), library.newVia(hole: 0.4, top: 1.0)]
        let ids = library.templates.map { $0["TEMPLATE.TEMPLATEID"]! }, names = library.templates.map { $0["TEMPLATE.TEMPLATENAME"]! }
        let vias = "|HOLEWIDTH=12mil|WIDTH=24mil|VIASTYLE=Through Hole|MINHOLEWIDTH=10mil|MINWIDTH=20mil|MAXHOLEWIDTH=12mil|MAXWIDTH=24mil"
        let rules = try RuleFileTests.file([RuleFileTests.line("RoutingVias", "RV_Net", priority: 1, id: "ZZZZZZAA", scope: "InNet('GND')", vias),
                                            RuleFileTests.line("RoutingVias", "RV_All", priority: 2, id: "ZZZZZZBA", vias), RuleFileTests.line("Width", "Base_Width", priority: 1, id: "ZZZZZZCA", Self.width)])
        let source = try rulesTemplate(in: root, [("Base", rules, true)])
        try write(library.encoded(), "Vias/Vias.PvLib", in: source)
        var template = try ProjectTemplate.load(from: source)
        template.vias = "Vias/Vias.PvLib"
        var settings = ViaSettings()
        settings.vias = [names[1]: .init(isDefault: true), names[2]: .init(include: false)]
        template.viaSettings = settings
        try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
        func created(_ name: String) async throws -> (cache: PadViaLibrary?, rules: [PcbRules.Rule]) {
            let url = try await ProjectTemplate.createProject(from: source, in: root, options: template.defaultOptions(named: name)).project.deletingLastPathComponent().appending(path: "B.PcbDoc")
            return (try PcbViaTemplates.read(Data(contentsOf: url))[.cache], try await PcbDocument(contentsOf: url).board.rules.rules)
        }
        func keys(_ rule: PcbRules.Rule) -> [String] { rule.native.map(\.key).filter { $0.contains("WIDTH") || $0.contains("VIATEMPLATE") } }
        func values(_ rule: PcbRules.Rule) -> [String: String] { Dictionary(rule.native.map { ($0.key, $0.value) }) { a, _ in a } }
        let (cache, rows) = try await created("Demo")
        let stored = try #require(cache).templates
        #expect(stored.map { $0["TEMPLATE.TEMPLATEID"]! } == Array(ids.prefix(2)))
        for (got, want) in zip(stored, library.templates) { #expect(got.properties.filter { $0.key != "TEMPLATE.LIBRARYID" } == want.properties.filter { $0.key != "TEMPLATE.LIBRARYID" }) }
        let all = try #require(rows.first { $0.name == "RV_All" }), net = try #require(rows.first { $0.name == "RV_Net" })
        #expect(net.priority == 1 && all.priority == 2 && values(net)["USEVIATEMPLATES"] == nil)
        #expect(keys(all) == ["HOLEWIDTH", "WIDTH", "MINHOLEWIDTH", "MINWIDTH", "MAXHOLEWIDTH", "MAXWIDTH", "USEVIATEMPLATES",
                              "VIATEMPLATEGUID#1", "VIATEMPLATEGUID#2", "VIATEMPLATENAME#1", "VIATEMPLATENAME#2"], "\(keys(all))")
        let v = values(all)
        #expect(v["USEVIATEMPLATES"] == "TRUE" && v["VIATEMPLATEGUID#1"] == ids[1] && v["VIATEMPLATEGUID#2"] == ids[0])
        #expect(v["VIATEMPLATENAME#1"] == names[1] && v["VIATEMPLATENAME#2"] == names[0])
        // The default via's sizes preferred; limits widened to 0.45-0.6 mm pads and 0.2-0.3 mm holes, never narrowed.
        #expect([v["WIDTH"], v["HOLEWIDTH"], v["MINWIDTH"], v["MAXWIDTH"], v["MINHOLEWIDTH"], v["MAXHOLEWIDTH"]] == ["17.7165mil", "7.874mil", "17.7165mil", "24mil", "7.874mil", "12mil"])
        #expect(rows.contains { $0.name == "Base_Width" })

        // Without rule files: the board's lack of a RoutingVias rule gets one, named RoutingVias, covering exactly the included vias.
        template.rules = []
        try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
        let added = try #require(try await created("Bare").rules.first { $0.kind == "RoutingVias" })
        let a = values(added)
        #expect(added.name == "RoutingVias" && added.scope1 == "All" && added.scope2 == "All" && a["USEVIATEMPLATES"] == "TRUE")
        #expect([a["WIDTH"], a["HOLEWIDTH"], a["MINWIDTH"], a["MAXWIDTH"], a["MINHOLEWIDTH"], a["MAXHOLEWIDTH"]] == ["17.7165mil", "7.874mil", "17.7165mil", "23.622mil", "7.874mil", "11.811mil"])

        // No included via: nothing applied, no RoutingVias rule.
        settings.vias = Dictionary(uniqueKeysWithValues: names.map { ($0, ViaSettings.Entry(include: false)) })
        template.viaSettings = settings
        try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
        let none = try await created("None")
        #expect(none.cache == nil && !none.rules.contains { $0.kind == "RoutingVias" })
    }

    @Test func withoutABoardTheRuleFilesAreOnlyCopied() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        // Not even readable rules: nothing reads them without a board.
        let source = try rulesTemplate(in: root, [], board: false)
        try write(Data("x".utf8), "Rules/Raw.RUL", in: source)
        var template = try ProjectTemplate.load(from: source)
        template.rules = [.init(path: "Rules/Raw.RUL")]
        try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
        let project = try await ProjectTemplate.createProject(from: source, in: root, options: .init(name: "Demo")).project.deletingLastPathComponent()
        #expect(try Data(contentsOf: project.appending(path: "Rules/Raw.RUL")) == Data("x".utf8))
        #expect(tree(project) == ["Demo.PrjPcb", "[0] Top.SchDoc", "Libraries/Demo.SchLib", "Libraries/Demo.PcbLib", "Rules/Raw.RUL"])
    }

    @Test func aRefusedRuleImportRefusesTheWholeCreation() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let bad = try Self.rul([("Width", "ViaT", Self.width + "|USEVIATEMPLATES=TRUE")])
        let source = try rulesTemplate(in: root, [("Bad", bad, true)])
        let options = try ProjectTemplate.load(from: source).defaultOptions(named: "Demo")
        await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: options) } throws: {
            "\($0)".contains("Importing the template rules into B.PcbDoc failed")
        }
        #expect(try names(root) == ["Rules.PrjTpl"])
    }

    @Test func aBoardTheImportCannotReadRefusesTheWholeCreation() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try rulesTemplate(in: root, [("Base", try Self.rul([("Width", "Base_Width", Self.width)]), true)])
        try write(Data("not a board".utf8), "Boards/B.PcbDoc", in: source)
        let options = try ProjectTemplate.load(from: source).defaultOptions(named: "Demo")
        await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: options) } throws: {
            "\($0)".contains("Importing the template rules into B.PcbDoc failed")
        }
        #expect(try names(root) == ["Rules.PrjTpl"])  // no destination, no .swiftium-project-* stage
    }

    #if os(macOS)
    @Test func gitInitCreatesRepository() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: source)
        let options = ProjectTemplate.CreateOptions(name: "Demo", gitInit: true)
        #expect(try ProjectTemplate.starter().plan(options).last == ".git/")
        let url = try await ProjectTemplate.createProject(from: source, in: root, options: options).project
        #expect(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: ".git/HEAD").path))
        #expect(tree(url.deletingLastPathComponent()).contains(".git/"))
    }
    #endif

    @Test func sourceSwappedForAnEscapingLinkAfterTheCheckIsRefused() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let (source, template) = try await fullTemplate(in: root)
        let outside = root.appending(path: "Outside.RUL")
        try Data("secret".utf8).write(to: outside)
        // While an earlier file is staged, the rule file becomes a link leaving the template.
        try await SafeWrite.$checkpoint.withValue({ step, url in
            guard step == .write, url.lastPathComponent == "Parts.DbLib" else { return }
            let rule = source.appending(path: "Rules/Base.RUL")
            try FileManager.default.removeItem(at: rule)
            try FileManager.default.createSymbolicLink(at: rule, withDestinationURL: outside)
        }) {
            await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: template.defaultOptions(named: "Demo")) } throws: {
                "\($0)".contains("Resolves outside the template folder: Rules/Base.RUL")
            }
        }
        #expect(try names(root) == ["Full.PrjTpl", "Outside.RUL"])
    }

    @Test func readRegularFileRefusesLinksAndNonFiles() throws {
        // The swap race itself is not deterministic to test; this checks the helper refuses a link at read time.
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appending(path: "Real.RUL"), link = root.appending(path: "Link.RUL")
        try Data("ok".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(try ProjectTemplate.readRegularFile(real, as: "Real.RUL") == Data("ok".utf8))
        #expect { try ProjectTemplate.readRegularFile(link, as: "Link.RUL") } throws: { "\($0)".contains("Resolves outside the template folder: Link.RUL") }
        #expect { try ProjectTemplate.readRegularFile(root, as: "Dir") } throws: { "\($0)".contains("Resolves outside the template folder: Dir") }
    }

    @Test func refusesTemplatesWithoutExactlyOneFirstRootSheet() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Bad.PrjTpl")
        var template = ProjectTemplate.starter(named: "Bad")
        for sheets: [ProjectTemplate.Sheet] in [[], [.init(name: "Power", role: .power)], [.init(name: "Power", role: .power), .init(name: "Top", role: .root)],
                                                [.init(name: "Top", role: .root), .init(name: "Two", role: .root)]] {
            template.schematic.sheets = sheets
            try? FileManager.default.removeItem(at: source)
            try write(try template.encoded(), ProjectTemplate.manifestName, in: source)
            #expect { try template.plan(.init(name: "Demo")) } throws: { "\($0)".contains("root sheet must be exactly the first") }
            await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: .init(name: "Demo")) } throws: { "\($0)".contains("root sheet must be exactly the first") }
        }
        #expect(try names(root) == ["Bad.PrjTpl"])
    }

    @Test func gitEnvironmentDropsInheritedGitSettings() {
        let environment = ProjectTemplate.gitEnvironment(["GIT_DIR": "/elsewhere/.git", "GIT_WORK_TREE": "/elsewhere", "GIT_INDEX_FILE": "x",
                                                          "PATH": "/tmp/evil:/usr/bin", "HOME": "/Users/someone", "DYLD_INSERT_LIBRARIES": "x"])
        #expect(environment == ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "LANG": "C", "LC_ALL": "C"])
    }

    @Test func undeletableStageIsNamedInTheError() async throws {
        let root = try folder()
        let source = root.appending(path: "Starter.PrjTpl")
        try ProjectTemplate.writeStarter(to: source)
        func stage() throws -> URL? { try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".swiftium-project-") } }
        defer {
            if let stage = try? stage() { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stage.appending(path: "Libraries").path) }
            try? FileManager.default.removeItem(at: root)
        }
        // Publication fails after the stage's Libraries folder became read-only, so its files cannot be removed.
        try await SafeWrite.$checkpoint.withValue({ step, url in
            guard step == .replace, url.lastPathComponent == "Demo",
                  let stage = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil).first(where: { $0.lastPathComponent.hasPrefix(".swiftium-project-") }) else { return }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stage.appending(path: "Libraries").path)
            throw CocoaError(.fileWriteUnknown)
        }) {
            await #expect { try await ProjectTemplate.createProject(from: source, in: root, options: .init(name: "Demo")) } throws: {
                "\($0)".contains("could not be removed: ") && "\($0)".contains(".swiftium-project-")
            }
        }
        #expect(try stage() != nil && !FileManager.default.fileExists(atPath: root.appending(path: "Demo").path))
    }
}

/// Library link modes (S7): copy puts the file in `Libraries/`, link references it where it is.
extension ProjectCreationTests {
    @Test func linkModeReferencesTheLibraryInPlaceAndCopyModeCopiesIt() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Source.PrjTpl"), shared = root.appending(path: "Shared/Parts.SchLib"), other = root.appending(path: "Shared/Own.SchLib")
        try ProjectTemplate.writeStarter(to: source)
        try FileManager.default.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await LibraryFile.create(at: shared)
        try await LibraryFile.create(at: other)
        try ProjectTemplate.addLibraryLink(shared, mode: .link, in: source)
        try ProjectTemplate.addLibraryLink(other, mode: .copy, in: source)
        let template = try ProjectTemplate.load(from: source), options = template.defaultOptions(named: "Demo")
        let plan = try template.plan(options)
        #expect(plan == ["Demo.PrjPcb", "[0] Top.SchDoc", "Libraries/Own.SchLib", "Libraries/Demo.SchLib", "Libraries/Demo.PcbLib"])
        let out = root.appending(path: "Out"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let created = try await ProjectTemplate.createProject(from: source, in: out, options: options)
        #expect(created.paths == plan && tree(out.appending(path: "Demo")) == Set(plan))
        let references = try ProjectDocument(contentsOf: created.project).resolveDocuments(relativeTo: out.appending(path: "Demo"))
        let linked = try #require(references.first { $0.path.hasSuffix("Parts.SchLib") })
        #expect(linked.path == "..\\..\\Shared\\Parts.SchLib" && linked.status == .found && linked.candidates.map { URL(filePath: $0).resolvingSymlinksInPath().path } == [shared.resolvingSymlinksInPath().path])
        #expect(references.count == 5 && references.filter { $0.status == .found }.count == 5)
        // A linked file that is gone does not fail creation; the reference shows missing.
        try FileManager.default.removeItem(at: shared)
        let again = try await ProjectTemplate.createProject(from: source, in: out, options: .init(name: "Again"))
        let missing = try ProjectDocument(contentsOf: again.project).resolveDocuments(relativeTo: out.appending(path: "Again")).first { $0.path.hasSuffix("Parts.SchLib") }
        #expect(missing?.status == .missing)
    }
}
