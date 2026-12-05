#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class ProjectTemplateCLIMarker {}
@Suite struct ProjectTemplateCLITests {
    @Test func starterListCheckAndDuplicate() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let starter = folder.appending(path: "Starter.PrjTpl").path, copy = folder.appending(path: "Copy.PrjTpl").path
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        #expect(try run(["template", "starter", starter]).status == 0)
        #expect(try run(["template", "starter", starter]).status != 0)
        let list = try run(["template", "list", starter, "--json"])
        try #require(list.status == 0, "\(list.out)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(list.out.utf8)) as? [String: Any])
        #expect(json["name"] as? String == "Starter" && (json["counts"] as? [String: Int])?["sheets"] == 1)
        #expect(try run(["template", "check", starter, "--json"]) == (0, "[]\n"))
        #expect(try run(["template", "duplicate", starter, copy]).status == 0)
        #expect(try run(["template", "list", copy]).out.hasPrefix("Copy\t"))
        try Data("{\"format\":\"swiftium-project-template\",\"version\":1}".utf8).write(to: URL(filePath: copy).appending(path: "template.json"))
        #expect(try run(["template", "check", copy]).status == 1)
        // A built-in written where asked; an unknown name refuses.
        let builtIn = folder.appending(path: "Default.PrjTpl").path
        #expect(try run(["template", "builtin", "Swiftium Default", builtIn]).status == 0)
        #expect(FileManager.default.fileExists(atPath: builtIn + "/Outputs/Default.OutJob"))
        #expect(try run(["template", "builtin", "Swiftium Default", builtIn]).status != 0)
        #expect(try run(["template", "builtin", "Nope", folder.appending(path: "Nope.PrjTpl").path]).status != 0)
    }

    @Test func createDryRunAndJSON() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let starter = folder.appending(path: "Starter.PrjTpl").path
        #expect(try run(["template", "starter", starter]).status == 0)
        let created = "Demo.PrjPcb\n[0] Top.SchDoc\nLibraries/Demo.SchLib\nLibraries/Demo.PcbLib\n"
        #expect(try run(["template", "create", starter, folder.path, "--name", "Demo", "--dry-run"]) == (0, created))
        let dry = try run(["template", "create", starter, folder.path, "--name", "Demo", "--board", "none", "--dry-run", "--json"])
        #expect(dry == (0, "{\"created\":[\"Demo.PrjPcb\",\"[0] Top.SchDoc\",\"Libraries/Demo.SchLib\",\"Libraries/Demo.PcbLib\"],\"project\":null}\n"))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Demo").path))
        let made = try run(["template", "create", starter, folder.path, "--name", "Demo", "--json"])
        try #require(made.status == 0, "\(made.out)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(made.out.utf8)) as? [String: Any])
        let project = try #require(json["project"] as? String)
        #expect(project.hasSuffix("/Demo/Demo.PrjPcb") && project.hasPrefix("/") && FileManager.default.fileExists(atPath: project))
        #expect((json["created"] as? [String])?.count == 4)
        #expect(try run(["template", "create", starter, folder.path, "--name", "Demo"]).status == 1)
        #expect(try run(["template", "create", starter, folder.path, "--name", "Bad", "--board", "Boards/X.PcbDoc"]).status == 1)
        #expect(try run(["template", "create", starter, folder.path]).status == 64)
        // An option value is required: a following flag or the end of the arguments is malformed (64), not a name.
        #expect(try run(["template", "create", starter, folder.path, "--name", "--git"]).status == 64)
        #expect(try run(["template", "create", starter, folder.path, "--name"]).status == 64)
        #expect(try run(["template", "create", starter, folder.path, "--name", "Other", "--board", "--dry-run"]).status == 64)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "--git").path))
    }

    @Test func stackupAddIncludeExcludeAndDefault() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let t = folder.appending(path: "Starter.PrjTpl").path, four = "Stackups/Four.stackup"
        func stackups() throws -> [[String: Any]] {
            let json = try JSONSerialization.jsonObject(with: Data(run(["template", "list", t, "--json"]).out.utf8)) as? [String: Any]
            return ((json?["resources"] as? [[String: Any]]) ?? []).filter { $0["category"] as? String == "stackups" }
        }
        #expect(try run(["template", "starter", t]).status == 0)
        #expect(try run(["template", "stackup", t, "add", "--starter", "4-layer", "--name", "Four", "--json"]) == (0, "{\"path\":\"\(four)\"}\n"))
        #expect(try run(["template", "stackup", t, "add", "--copy", four, "--name", "Copy"]) == (0, "Stackups/Copy.stackup\n"))
        #expect(try run(["template", "stackup", t, "default", four]).status == 0)
        #expect(try stackups().map { $0["isDefault"] as? Bool } == [true, false])
        #expect(try run(["template", "stackup", t, "exclude", four]).status == 0)
        #expect(try stackups().map { [$0["include"] as? Bool, $0["isDefault"] as? Bool] } == [[false, false], [true, false]])
        #expect(try run(["template", "stackup", t, "default", four]).status == 1)
        #expect(try run(["template", "stackup", t, "include", four]).status == 0)
        #expect(try run(["template", "stackup", t, "default", four]).status == 0)
        #expect(try run(["template", "stackup", t, "default", "none"]).status == 0)
        #expect(try stackups().map { $0["isDefault"] as? Bool } == [false, false])
        #expect(try run(["template", "check", t]).status == 0)
        // Refusals exit 1; malformed arguments 64.
        #expect(try run(["template", "stackup", t, "add", "--starter", "4-layer", "--name", "four"]).status == 1)
        #expect(try run(["template", "stackup", t, "include", "Stackups/None.stackup"]).status == 1)
        for malformed in [["add", "--starter", "2-layer"], ["add", "--name", "X"], ["add", "--starter", "2-layer", "--copy", four, "--name", "X"],
                          ["add", "--starter", "--name", "X"], ["add", "--starter", "2-layer", "--name"], ["include"], ["include", four, "extra"], ["rename", four], []] {
            #expect(try run(["template", "stackup", t] + malformed).status == 64, "\(malformed)")
        }
        #expect(try stackups().count == 2)
    }

    @Test func rulesListIncludeMoveAndAdd() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let t = folder.appending(path: "Starter.PrjTpl").path
        let rul = folder.appending(path: "A.RUL"), board = folder.appending(path: "Board.PcbDoc")
        let line = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=InNetClass('Power')|SCOPE2EXPRESSION=All"
            + "|NAME=W|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=AAAAAAAA|DEFINEDBYLOGICALDOCUMENT=FALSE|MINLIMIT=6mil|MAXLIMIT=30mil|PREFEREDWIDTH=12mil\r\n"
        try Data(line.utf8).write(to: rul)
        try Data(RuleEditorBoard.bytes).write(to: board)
        func listing() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(run(["template", "rules", t, "list", "--json"]).out.utf8)) as? [String: Any])
        }
        #expect(try run(["template", "starter", t]).status == 0)
        #expect(try run(["template", "rules", t, "add", "--rul", rul.path, "--name", "A", "--json"]) == (0, "{\"path\":\"Rules/A.RUL\"}\n"))
        #expect(try run(["template", "rules", t, "add", "--pcbdoc", board.path, "--name", "B"]) == (0, "Rules/B.RUL\n"))
        #expect(try run(["template", "rules", t, "move", "Rules/B.RUL", "0"]).status == 0)
        #expect(try run(["template", "rules", t, "exclude", "Rules/A.RUL"]).status == 0)
        let json = try listing(), files = try #require(json["files"] as? [[String: Any]])
        #expect(files.map { $0["path"] as? String } == ["Rules/B.RUL", "Rules/A.RUL"] && files.map { $0["include"] as? Bool } == [true, false])
        #expect(files.map { $0["priority"] as? Int } == [1, 2] && files[1]["ruleCount"] as? Int == 1)
        #expect(json["board"] == nil && (json["rows"] as? [[String: Any]])?.last?["status"] as? String == "source disabled")
        let plain = try run(["template", "rules", t, "list"])
        #expect(plain.status == 0 && plain.out.contains("1\ton\tRules/B.RUL\t5 rules\n") && plain.out.contains("2\toff\tRules/A.RUL\t1 rule\n"))
        #expect(plain.out.contains("class check: no default board"))
        #expect(try run(["template", "rules", t, "include", "Rules/A.RUL"]).status == 0)
        // Refusals exit 1; malformed arguments 64.
        #expect(try run(["template", "rules", t, "add", "--rul", rul.path, "--name", "a"]).status == 1)
        #expect(try run(["template", "rules", t, "move", "Rules/A.RUL", "2"]).status == 1)
        for malformed in [["add", "--rul", rul.path], ["add", "--name", "X"], ["add", "--rul", rul.path, "--pcbdoc", board.path, "--name", "X"],
                          ["move", "Rules/A.RUL"], ["move", "Rules/A.RUL", "first"], ["include"], ["exclude", "Rules/A.RUL", "extra"], ["list", "extra"], ["rename"], []] {
            #expect(try run(["template", "rules", t] + malformed).status == 64, "\(malformed)")
        }
    }

    @Test func boardGenerate() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let out = folder.appending(path: "Hat.PcbDoc").path
        let made = try run(["board", "generate", out, "--standard", "rpi-hat", "--starter", "6-layer", "--margin", "0.3", "--json"])
        try #require(made.status == 0, "\(made.out)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(made.out.utf8)) as? [String: Any])
        #expect(json["holes"] as? Int == 4 && json["copperLayers"] as? Int == 6)
        #expect(try run(["stackup", out]).out.hasPrefix("6 copper layers"))
        #expect(try run(["board", "generate", out, "--standard", "rpi-hat"]).status != 0)
        #expect(try run(["board", "generate", folder.appending(path: "Bad.PcbDoc").path, "--width", "10", "--height", "10", "--radius", "6"]).status != 0)
    }

    @Test func fabListAddAndBoardGenerate() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let list = try run(["template", "fab", "list", "--json"])
        try #require(list.status == 0, "\(list.out)")
        let profiles = try #require(JSONSerialization.jsonObject(with: Data(list.out.utf8)) as? [[String: Any]])
        #expect(profiles.map { $0["profile"] as? String } == ["eurocircuits-6C", "eurocircuits-6D", "eurocircuits-8D", "eurocircuits-8E", "jlcpcb-standard", "jlcpcb-standard-2L"])
        let assumed = (profiles.last?["values"] as? [[String: Any]])?.filter { $0["provenance"] as? String == "assumed" }.compactMap { $0["key"] as? String }
        #expect(assumed == [])
        #expect(try run(["template", "fab", "list"]).out.contains("eurocircuits-6C\tEurocircuits 6C\tv60h25m0mx0"))

        let t = folder.appending(path: "T.PrjTpl").path
        #expect(try run(["template", "starter", t]).status == 0)
        let dry = try run(["template", "fab", "add", t, "jlcpcb-standard", "--layers", "2", "--dry-run"])
        #expect(dry.out == "stackup\tStackups/jlcpcb-2L-1.6.stackup\tnew\nrules\tRules/jlcpcb-standard-2L.RUL\tnew\nvia\tv60h30m0mx0\tnew\n", "\(dry.out)")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "T.PrjTpl/Rules").path))
        #expect(try run(["template", "fab", "add", t, "jlcpcb-standard", "--layers", "2"]).status == 0)
        let again = try run(["template", "fab", "add", t, "jlcpcb-standard", "--layers", "2", "--json"])
        let items = try #require(JSONSerialization.jsonObject(with: Data(again.out.utf8)) as? [[String: Any]])
        #expect(items.map { $0["state"] as? String } == ["exists", "exists", "exists"])
        for bad in [["add", t, "jlcpcb-standard", "--layers", "4", "--thickness", "1.5"], ["add", t, "nofab-1", "--layers", "4"],
                    ["add", t, "jlcpcb-standard", "--layers", "4", "--build-up", "nope"]] {
            #expect(try run(["template", "fab"] + bad).status != 0, "\(bad)")
        }
        // More thicknesses and build-ups: EC 1.0 / 2.4, JLCPCB named build-ups (the default keeps its file name).
        #expect(try run(["template", "fab", "list"]).out.contains("stackup\tEurocircuits 4L 2.4\t4L 2.4 mm"))
        #expect(try run(["template", "fab", "list"]).out.contains("stackup\tJLC04161H-2116\t4L 1.6 mm"))
        #expect(try run(["template", "fab", "add", t, "eurocircuits-6C", "--layers", "4", "--thickness", "1.0", "--dry-run"]).out.hasPrefix("stackup\tStackups/eurocircuits-4L-1.stackup\tnew\n"))
        let build = try run(["template", "fab", "add", t, "jlcpcb-standard", "--layers", "4", "--build-up", "JLC04161H-2116", "--dry-run"])
        #expect(build.out.hasPrefix("stackup\tStackups/jlcpcb-4L-1.6-1h-2116.stackup\tnew\n"), "\(build.out)")
        #expect(try run(["template", "fab", "add", t, "eurocircuits-6C"]).status == 64)

        let board = folder.appending(path: "B.PcbDoc").path
        #expect(try run(["board", "generate", board, "--width", "80", "--height", "60", "--fab", "eurocircuits-8E", "--layers", "6"]).status == 0)
        #expect(try run(["stackup", board]).out.hasPrefix("6 copper layers"))
        #expect(try run(["rules", board]).out.contains("(0.1 mm)"))
        #expect(try run(["board", "generate", folder.appending(path: "C.PcbDoc").path, "--width", "80", "--height", "60", "--fab", "eurocircuits-8E",
                         "--layers", "4", "--margin", "1"]).status != 0)
        #expect(try run(["board", "generate", folder.appending(path: "D.PcbDoc").path, "--width", "80", "--height", "60", "--no-templates-layer"]).status == 0)
    }

    /// `board generate --fab` with a named JLCPCB build-up: 8 layers at 1.2 mm, 1/1 oz, JLCPCB's inner layer names.
    @Test func boardGenerateTakesABuildUp() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let board = folder.appending(path: "J.PcbDoc").path, fab = ["--width", "80", "--height", "60", "--fab", "jlcpcb-standard", "--layers", "8", "--thickness", "1.2"]
        let made = try run(["board", "generate", board] + fab + ["--build-up", "JLC081211-2116"])
        #expect(made.status == 0 && made.out.contains("8 copper layers"), "\(made.out)")
        let stack = try run(["stackup", board])
        #expect(stack.out.hasPrefix("8 copper layers") && stack.out.contains("Inner Layer L7"), "\(stack.out)")
        // 1 oz inner copper (0.03 mm), not the default build-up's 0.5 oz; two prepregs in a gap give 9 dielectric rows.
        #expect(stack.out.contains("Inner Layer L2\tSignal\t-\t1.1811 mil (0.0300 mm)") && stack.out.contains("Dielectric 9\tPrepreg"), "\(stack.out)")
        #expect(try run(["board", "generate", folder.appending(path: "K.PcbDoc").path] + fab + ["--build-up", "nope"]).status != 0)
        #expect(try run(["board", "generate", folder.appending(path: "L.PcbDoc").path, "--width", "80", "--height", "60", "--build-up", "JLC081211-2116"]).status != 0)
    }

    @Test func sheetsAddListMoveAndKind() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let starter = folder.appending(path: "Starter.PrjTpl").path
        #expect(try run(["template", "starter", starter]).status == 0)
        #expect(try run(["template", "sheets", starter, "add", "Power", "--kind", "block", "--size", "A3"]).status == 0)
        #expect(try run(["template", "sheets", starter, "add", "Cover", "--kind", "cover", "--at", "1"]).status == 0)
        #expect(try run(["template", "sheets", starter, "move", "Power", "1"]).status == 0)
        #expect(try run(["template", "sheets", starter, "kind", "Cover", "none"]).status == 0)
        let list = try run(["template", "sheets", starter, "list", "--json"])
        try #require(list.status == 0, "\(list.out)")
        let sheets = try #require(JSONSerialization.jsonObject(with: Data(list.out.utf8)) as? [[String: Any]])
        #expect(sheets.map { $0["name"] as? String } == ["Top", "Power", "Cover"])
        #expect(sheets[1]["kind"] as? String == "block" && sheets[1]["size"] as? String == "A3" && sheets[2]["kind"] == nil)
        #expect(try run(["template", "sheets", starter, "add", "--kind", "block"]).status == 64)
        #expect(try run(["template", "sheets", starter, "move", "Power", "x"]).status == 64)
    }

    @Test func libraryAddListModeRemoveAndLocal() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let t = folder.appending(path: "Starter.PrjTpl").path, lib = folder.appending(path: "Parts.PcbLib")
        try Data("x".utf8).write(to: lib)
        #expect(try run(["template", "starter", t]).status == 0)
        #expect(try run(["template", "library", t, "add", lib.path]) == (0, "Library/Parts.PcbLib\n"))
        #expect(try run(["template", "library", t, "mode", "Library/Parts.PcbLib", "link"]) == (0, lib.standardizedFileURL.path + "\n"))
        #expect(try run(["template", "library", t, "list"]) == (0, lib.standardizedFileURL.path + "\tlink\tfound\t-\n"))
        let json = try run(["template", "library", t, "list", "--json"])
        let rows = try #require(JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [[String: Any]])
        #expect(rows.count == 1 && rows[0]["mode"] as? String == "link" && rows[0]["found"] as? Bool == true)
        #expect(try run(["template", "check", t]).status == 0)
        #expect(try run(["template", "library", t, "add", lib.path, "--mode", "link"]).status == 1)
        #expect(try run(["template", "library", t, "local", "off"]).status == 0)
        #expect(try run(["template", "list", t, "--json"]).out.contains("\"createLocalLibrary\":false"))
        #expect(try run(["template", "library", t, "remove", lib.standardizedFileURL.path]).status == 0)
        #expect(try run(["template", "library", t, "list"]) == (0, ""))
        for malformed in [["add"], ["add", lib.path, "--mode", "move"], ["mode", "x"], ["local", "maybe"], ["remove"], []] {
            #expect(try run(["template", "library", t] + malformed).status == (malformed.first == "add" && malformed.count == 4 ? 1 : 64), "\(malformed)")
        }
    }

    @Test func importProjectDryRunAndImport() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        let project = folder.appending(path: "Proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        var document = try ProjectDocument.newProject()
        for (path, size) in [("[0] TOP.SchDoc", SchematicSheetSize.a4), ("[A] COVER.SchDoc", .a3)] {
            let sheet = try SchematicDocument.newSheet(size: size)
            try sheet.preservingData(sheet.schematic).write(to: project.appending(path: path))
            document = try document.addingDocument(path: path)
        }
        let rul = folder.appending(path: "A.RUL")
        try Data(("|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=InNetClass('Power')|SCOPE2EXPRESSION=All"
                  + "|NAME=W|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=AAAAAAAA|DEFINEDBYLOGICALDOCUMENT=FALSE|MINLIMIT=6mil|MAXLIMIT=30mil|PREFEREDWIDTH=12mil\r\n").utf8).write(to: rul)
        #expect(try run(["board", "generate", project.appending(path: "Board.PcbDoc").path, "--standard", "feather", "--starter", "4-layer", "--rules", rul.path]).status == 0)
        document = try document.addingDocument(path: "Board.PcbDoc")
        let prj = project.appending(path: "Proj.PrjPcb")
        try document.preservingData().write(to: prj)
        let dry = try run(["template", "import-project", prj.path, "Imp", "--to", folder.path, "--dry-run"])
        #expect(dry.status == 0 && dry.out.hasPrefix("sheet\t[0] TOP\ttop\tA4\tempty\nsheet\t[A] COVER\tcover\tA3\tcontent\n") && dry.out.contains("board\tBoard.PcbDoc\n"))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Imp.PrjTpl").path))
        let made = try run(["template", "import-project", prj.path, "Imp", "--to", folder.path, "--json"])
        try #require(made.status == 0, "\(made.out)")
        let t = folder.appending(path: "Imp.PrjTpl").path
        #expect(made.out == "{\"template\":\"\(t)\"}\n" && FileManager.default.fileExists(atPath: t + "/Sheets/[A] COVER.SchDoc"))
        #expect(try run(["template", "check", t]).status == 0)
        #expect(try run(["template", "import-project", prj.path, "Imp", "--to", folder.path]).status == 1)
        let none = try run(["template", "import-project", prj.path, "NoContent", "--content", "none", "--to", folder.path])
        #expect(none.status == 0 && !FileManager.default.fileExists(atPath: folder.appending(path: "NoContent.PrjTpl/Sheets").path))
        #expect(try run(["template", "import-project", prj.path, "Bad", "--content", "Nope", "--to", folder.path]).status == 1)
        #expect(try run(["template", "import-project", prj.path, "Bad"]).status == 64)
        #expect(try run(["template", "import-project", prj.path]).status == 64)
    }

    @Test func sheetTemplateGenerateImportAndRemove() throws {
        let folder = Corpus.package.appending(path: ".build/template-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = Bundle(for: ProjectTemplateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        func run(_ args: [String]) throws -> (status: Int32, out: String) {
            let result = try TestProcess.run(executable, args, mergeStandardError: true); return (result.status, result.out)
        }
        let t = folder.appending(path: "Starter.PrjTpl").path
        func manifest() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: t + "/template.json"))) as? [String: Any])
        }
        #expect(try run(["template", "starter", t]).status == 0)
        #expect(try run(["template", "sheet-template", t, "generate", "--company", "ACME", "--size", "A3", "--fields", "title,revision", "--font", "system", "--name", "ACME.SchDot"]) == (0, "Templates/ACME.SchDot\n"))
        var schematic = try #require(try manifest()["schematic"] as? [String: Any])
        #expect(schematic["sheetTemplate"] as? String == "Templates/ACME.SchDot" && (schematic["titleBlock"] as? [String: Any])?["company"] as? String == "ACME")
        #expect(try run(["template", "check", t]).status == 0)
        let sheet = folder.appending(path: "Mine.SchDot")
        #expect(try run(["sheet-template", "generate", sheet.path, "--company", "Mine"]).status == 0)
        #expect(try run(["template", "sheet-template", t, "import", sheet.path]) == (0, "Templates/Mine.SchDot\n"))
        schematic = try #require(try manifest()["schematic"] as? [String: Any])
        #expect(schematic["sheetTemplate"] as? String == "Templates/Mine.SchDot" && schematic["titleBlock"] == nil)
        #expect(try run(["template", "sheet-template", t, "remove"]) == (0, ""))
        schematic = try #require(try manifest()["schematic"] as? [String: Any])
        #expect(schematic["sheetTemplate"] == nil)
        // Further sheet templates.
        #expect(try run(["template", "sheet-template", t, "add", sheet.path]) == (0, "Templates/Mine.SchDot\n"))
        #expect(try run(["template", "sheet-template", t, "duplicate", "Templates/Mine.SchDot"]) == (0, "Templates/Mine copy.SchDot\n"))
        #expect(try run(["template", "sheet-template", t, "use", "Templates/Mine copy.SchDot", "mechanical,cover", "--exclude"]).status == 0)
        let uses = try #require((try manifest()["schematic"] as? [String: Any])?["sheetTemplates"] as? [[String: Any]])
        #expect(uses.count == 2 && uses[1]["usedBy"] as? [String] == ["mechanical", "cover"] && uses[1]["include"] as? Bool == false)
        #expect(try run(["template", "sheet-template", t, "remove", "Templates/Mine.SchDot"]).status == 0)
        #expect(try run(["template", "sheet-template", t, "locate", "Templates/Mine copy.SchDot", "logo.png", sheet.path]).status == 1)
        #expect(try run(["template", "sheet-template", t, "generate", "--size", "Z9"]).status == 1)
        for malformed in [["import"], ["generate", "extra"], ["remove", "x", "y"], ["use", "x"], ["locate", "a", "b"], ["frob"], []] {
            #expect(try run(["template", "sheet-template", t] + malformed).status == 64, "\(malformed)")
        }
    }
}
#endif
