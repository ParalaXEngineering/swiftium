import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct ProjectTemplateRulesTests {
    static let base = "Rules/Base.RUL", other = "Rules/Other.RUL"
    static func manifest(boards: String = "[]") -> String {
        """
        {"format":"swiftium-project-template","version":1,"name":"T","revision":1,"description":"","x-owner":"keep",
         "schematic":{"sheetTemplate":null,"sheetSize":"A4","sheets":[{"name":"Top","role":"root"}]},
         "library":{"links":[],"createLocalLibrary":true},
         "stackups":[],"boards":\(boards),"vias":null,
         "rules":[{"path":"\(base)","include":true,"x-note":"keep"},{"path":"\(other)","include":true}],"outputs":[]}
        """
    }
    static let gap = RuleFileTests.gap, width = RuleFileTests.width
    static let baseFile = [RuleFileTests.line("Clearance", "Clearance", priority: 1, id: "AAAAAAAA", gap), RuleFileTests.line("Width", "Width", priority: 1, id: "AAAAAAAB", width)]
    static let otherFile = [RuleFileTests.line("Clearance", "clearance", priority: 1, id: "BBBBBBBA", gap),
                            RuleFileTests.line("Clearance", "HV", priority: 2, id: "BBBBBBBB", scope: "InNetClass('HV') or InNetClass('Power')", gap)]

    /// A template folder listing Base (2 rules) and Other (2 rules, one named like a Base rule), unknown keys kept.
    func template(boards: String = "[]") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/T.PrjTpl")
        try FileManager.default.createDirectory(at: url.appending(path: "Rules"), withIntermediateDirectories: true)
        try Data(Self.manifest(boards: boards).utf8).write(to: url.appending(path: ProjectTemplate.manifestName))
        try RuleFileTests.file(Self.baseFile).data.write(to: url.appending(path: Self.base))
        try RuleFileTests.file(Self.otherFile).data.write(to: url.appending(path: Self.other))
        return url
    }
    func remove(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func manifestBytes(_ url: URL) throws -> Data { try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) }
    func rules(_ url: URL) throws -> [ProjectTemplate.Resource] { try ProjectTemplate.load(from: url).rules }

    @Test func includeExcludeRoundTripKeepsUnknownKeys() throws {
        let url = try template(); defer { remove(url) }
        try ProjectTemplate.setRuleFileIncluded(Self.other, false, in: url)
        #expect(try rules(url).map(\.include) == [true, false])
        try ProjectTemplate.setRuleFileIncluded(Self.other, true, in: url)
        #expect(try rules(url).map(\.include) == [true, true])
        let object = try #require(JSONSerialization.jsonObject(with: manifestBytes(url)) as? [String: Any])
        #expect(object["x-owner"] as? String == "keep" && (object["rules"] as? [[String: Any]])?.first?["x-note"] as? String == "keep")
        let before = try manifestBytes(url)
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.setRuleFileIncluded("Rules/None.RUL", true, in: url) }
        #expect(try manifestBytes(url) == before)
    }

    @Test func moveToFirstAndLastAndRefusals() throws {
        let url = try template(); defer { remove(url) }
        try ProjectTemplate.moveRuleFile(Self.other, to: 0, in: url)
        #expect(try rules(url).map(\.path) == [Self.other, Self.base])
        try ProjectTemplate.moveRuleFile(Self.other, to: 1, in: url)
        #expect(try rules(url).map(\.path) == [Self.base, Self.other])
        let object = try #require(JSONSerialization.jsonObject(with: manifestBytes(url)) as? [String: Any])
        #expect((object["rules"] as? [[String: Any]])?.first?["x-note"] as? String == "keep")
        let before = try manifestBytes(url)
        for bad in [-1, 2] { #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.moveRuleFile(Self.base, to: bad, in: url) } }
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.moveRuleFile("Rules/None.RUL", to: 0, in: url) }
        #expect(try manifestBytes(url) == before)
    }

    @Test func addFromARulKeepsItsBytesAndLandsLast() async throws {
        let url = try template(); defer { remove(url) }
        let external = url.deletingLastPathComponent().appending(path: "External.rul")
        let file = try RuleFileTests.file([RuleFileTests.line("Width", "Ext", priority: 1, id: "CCCCCCCC", Self.width)])
        try file.data.write(to: external)
        let path = try await ProjectTemplate.addRuleFile(.file(external), named: "Ext", to: url)
        #expect(path == "Rules/Ext.RUL")
        #expect(try Data(contentsOf: url.appending(path: path)) == Data(contentsOf: external))
        #expect(try rules(url) == [.init(path: Self.base), .init(path: Self.other), .init(path: path)])
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)
    }

    @Test func addFromAGeneratedPcbDocCreatesTheRulesFolder() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appending(path: "S.PrjTpl"), board = parent.appending(path: "Board.PcbDoc")
        try ProjectTemplate.writeStarter(to: url)
        try Data(RuleEditorBoard.bytes).write(to: board)
        let path = try await ProjectTemplate.addRuleFile(.pcbDoc(board), named: "FromBoard", to: url)
        #expect(try RuleFile.read(url.appending(path: path)).records.count == 5)
        #expect(try rules(url) == [.init(path: path)])
    }

    @Test func addRefusalsLeaveTheTemplateUnchanged() async throws {
        let url = try template(); defer { remove(url) }
        let external = url.deletingLastPathComponent().appending(path: "External.RUL")
        try RuleFileTests.file(Self.baseFile).data.write(to: external)
        let before = try manifestBytes(url)
        func refused(_ name: String, _ fragment: String) async {
            await #expect { try await ProjectTemplate.addRuleFile(.file(external), named: name, to: url) } throws: { "\($0)".contains(fragment) }
        }
        await refused("base", "already lists")
        for bad in ["", " x", ".hidden", "a/b", "CON"] { await refused(bad, "Windows-compatible") }
        // A file on disk the manifest does not list is never replaced.
        let stray = url.appending(path: "Rules/Stray.RUL")
        try Data("stray".utf8).write(to: stray)
        await refused("Stray", "already exists")
        #expect(try Data(contentsOf: stray) == Data("stray".utf8))
        // Not a rule file / not a board.
        let junk = url.deletingLastPathComponent().appending(path: "Junk.txt")
        try Data("junk".utf8).write(to: junk)
        await #expect(throws: (any Error).self) { try await ProjectTemplate.addRuleFile(.pcbDoc(junk), named: "X", to: url) }
        await #expect(throws: (any Error).self) { try await ProjectTemplate.addRuleFile(.file(url.appending(path: "Rules/Missing.RUL")), named: "X", to: url) }
        #expect(try manifestBytes(url) == before)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Rules/X.RUL").path))
    }

    @Test func anUnlistedFileAtTheDestinationPickedAsTheSourceIsKeptEvenWhenTheManifestChanges() async throws {
        let url = try template(); defer { remove(url) }
        let stray = url.appending(path: "Rules/Stray.RUL")
        try RuleFileTests.file(Self.baseFile).data.write(to: stray)
        let bytes = try Data(contentsOf: stray)
        let concurrent = Data(Self.manifest().replacingOccurrences(of: "\"name\":\"T\"", with: "\"name\":\"Other\"").utf8)
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        await #expect {
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if step == .replace { try concurrent.write(to: manifest) }
            }) { try await ProjectTemplate.addRuleFile(.file(stray), named: "Stray", to: url) }
        } throws: { "\($0)".contains("already exists") }
        #expect(try Data(contentsOf: stray) == bytes)
    }

    @Test func aManifestChangedDuringTheAddIsRefusedAndTheNewFileRemoved() async throws {
        let url = try template(); defer { remove(url) }
        let external = url.deletingLastPathComponent().appending(path: "External.RUL")
        try RuleFileTests.file(Self.baseFile).data.write(to: external)
        let concurrent = Data(Self.manifest().replacingOccurrences(of: "\"name\":\"T\"", with: "\"name\":\"Other\"").utf8)
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        await #expect {
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if step == .replace, target.pathExtension == "RUL" { try concurrent.write(to: manifest) }
            }) { try await ProjectTemplate.addRuleFile(.file(external), named: "New", to: url) }
        } throws: { "\($0)".contains("changed on disk") }
        #expect(try manifestBytes(url) == concurrent)
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Rules/New.RUL").path))
    }

    @Test func reportShowsOverriddenDisabledUnreadableAndMissingClasses() async throws {
        let url = try template(boards: #"[{"path":"Boards/B.PcbDoc","include":true,"default":true}]"#); defer { remove(url) }
        try FileManager.default.createDirectory(at: url.appending(path: "Boards"), withIntermediateDirectories: true)
        try Data(RuleEditorBoard.bytes).write(to: url.appending(path: "Boards/B.PcbDoc"))
        let third = try await ProjectTemplate.addRuleFile(.file(url.appending(path: Self.base)), named: "Third", to: url)
        try ProjectTemplate.setRuleFileIncluded(third, false, in: url)
        func report() async throws -> ProjectTemplate.RuleReport {
            let template = try ProjectTemplate.load(from: url)
            return await ProjectTemplate.readRules(template, issues: await ProjectTemplate.check(folder: url), in: url)
        }
        var r = try await report()
        #expect(r.files.map(\.ruleCount) == [2, 2, 2] && r.files.map(\.include) == [true, true, false] && r.modified != nil)
        let merge = try #require(r.merge)
        #expect(merge.rows.map(\.status) == [.used(priority: 1), .used(priority: 1), .overridden(source: "Base.RUL", rule: "Clearance"), .used(priority: 2),
                                             .sourceDisabled, .sourceDisabled])
        // Power exists on the board, HV does not; the disabled source adds nothing.
        #expect(r.board == "Boards/B.PcbDoc" && r.boardError == nil && r.missingClasses == [.init(kind: .net, name: "HV")])
        // An unreadable file keeps its row with the error; a missing one shows the check's message.
        try Data("not rules".utf8).write(to: url.appending(path: Self.other))
        try FileManager.default.removeItem(at: url.appending(path: third))
        r = try await report()
        #expect(r.files.map(\.ruleCount) == [2, nil, nil] && r.files[1].error != nil && r.files[2].error?.hasPrefix("Missing: ") == true)
        #expect(r.merge?.rows.count == 2 && r.missingClasses == [])
    }

    @Test func aFailedMergeLeavesTheClassCheckNotChecked() async throws {
        let url = try template(boards: #"[{"path":"Boards/B.PcbDoc","include":true,"default":true}]"#); defer { remove(url) }
        try FileManager.default.createDirectory(at: url.appending(path: "Boards"), withIntermediateDirectories: true)
        try Data(RuleEditorBoard.bytes).write(to: url.appending(path: "Boards/B.PcbDoc"))
        // A repeated PRIORITY key: the merge refuses to renumber it.
        let repeated = RuleFileTests.line("Clearance", "Dup", priority: 1, id: "CCCCCCCA", RuleFileTests.gap + "|PRIORITY=2")
        try RuleFileTests.file([repeated]).data.write(to: url.appending(path: Self.base))
        let r = await ProjectTemplate.readRules(try ProjectTemplate.load(from: url), issues: [], in: url)
        #expect(r.mergeError != nil && r.merge == nil && r.board == "Boards/B.PcbDoc" && r.missingClasses == nil && r.boardError == nil)
    }

    @Test func noDefaultBoardMeansNotChecked() async throws {
        let url = try template(); defer { remove(url) }
        let r = await ProjectTemplate.readRules(try ProjectTemplate.load(from: url), issues: [], in: url)
        #expect(r.board == nil && r.missingClasses == nil && r.boardError == nil && r.merge?.requiredClasses.count == 2)
        // A default board that is not a binary PcbDoc is reported, not thrown.
        try FileManager.default.createDirectory(at: url.appending(path: "Boards"), withIntermediateDirectories: true)
        try Data("|RECORD=Board|\r\n".utf8).write(to: url.appending(path: "Boards/B.PcbDoc"))
        try Data(Self.manifest(boards: #"[{"path":"Boards/B.PcbDoc","include":true,"default":true}]"#).utf8).write(to: url.appending(path: ProjectTemplate.manifestName))
        let bad = await ProjectTemplate.readRules(try ProjectTemplate.load(from: url), issues: [], in: url)
        #expect(bad.board == "Boards/B.PcbDoc" && bad.boardError != nil && bad.missingClasses == nil)
    }
}
