import Foundation
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor

/// The Rules page of a template tab (start-page S5): file rows, the selected file's Design Rules content, the summary, and
/// include, move, add and export through `ProjectTemplate` and `RuleFile`.
@MainActor @Suite struct ProjectTemplateRulesPageTests {
    static func line(_ kind: String, _ name: String, priority: Int, id: String, scope: String = "All", _ extra: String = "") -> String {
        "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION="
            + "|NAME=\(name)|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(id)|DEFINEDBYLOGICALDOCUMENT=FALSE" + extra
    }
    static let gap = "|GAP=12mil|GENERICCLEARANCE=12mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="
    static let width = "|MINLIMIT=6mil|MAXLIMIT=30mil|PREFEREDWIDTH=12mil"
    static func bytes(_ lines: [String]) -> Data { Data(lines.map { $0 + "\r\n" }.joined().utf8) }

    /// Base (Width priority 2 first, then Clearance), Other (a "clearance" Base overrides, HV, a room) and Off (excluded); the
    /// default board has the class Power, not HV or DP.
    private func fixture(board: Bool = true, extra: [ProjectTemplate.Resource] = []) async throws -> (root: URL, model: ProjectTemplateViewModel) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = root.appending(path: "T.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        try FileManager.default.createDirectory(at: url.appending(path: "Rules"), withIntermediateDirectories: true)
        try Self.bytes([Self.line("Width", "Width", priority: 2, id: "AAAAAAAA", scope: "InDifferentialPairClass('DP')", Self.width),
                        Self.line("Clearance", "Clearance", priority: 1, id: "AAAAAAAB", Self.gap)]).write(to: url.appending(path: "Rules/Base.RUL"))
        try Self.bytes([Self.line("Clearance", "clearance", priority: 1, id: "BBBBBBBA", Self.gap),
                        Self.line("Clearance", "HV", priority: 2, id: "BBBBBBBB", scope: "InNetClass('HV') or InNetClass('Power')", Self.gap),
                        Self.line("RoomDefinition", "Room1", priority: 1, id: "BBBBBBBC")]).write(to: url.appending(path: "Rules/Other.RUL"))
        try Self.bytes([Self.line("Width", "W2", priority: 1, id: "CCCCCCCA", Self.width)]).write(to: url.appending(path: "Rules/Off.RUL"))
        var manifest = try ProjectTemplate.load(from: url)
        manifest.rules = [.init(path: "Rules/Base.RUL"), .init(path: "Rules/Other.RUL"), .init(path: "Rules/Off.RUL", include: false)] + extra
        if board {
            try FileManager.default.createDirectory(at: url.appending(path: "Boards"), withIntermediateDirectories: true)
            try Data(RuleEditorBoard.bytes).write(to: url.appending(path: "Boards/B.PcbDoc"))
            manifest.boards = [.init(path: "Boards/B.PcbDoc", isDefault: true)]
        }
        try manifest.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        return (root, model)
    }

    private func value(_ model: ProjectTemplateViewModel, _ name: String) -> String? { model.ruleSummary.first { $0.name == name }?.value }

    @Test func loadShowsFilesStatusesDuplicatesAndMissingClasses() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = model.ruleFiles
        #expect(files.map(\.name) == ["Base.RUL", "Other.RUL", "Off.RUL"] && files.map(\.include) == [true, true, false])
        #expect(files.map(\.subtitle) == ["2 rules", "3 rules", "1 rule"] && files.allSatisfy { $0.error == nil })
        // The first file is selected; the Design Rules view reads it (By Rule first) with its own rules only.
        #expect(model.ruleSelection == "Rules/Base.RUL" && model.ruleContent == nil && model.ruleConstraints.page == .byRule)
        await model.readRules()
        let content = try #require(model.ruleContent.flatMap { try? $0.state.get() })
        #expect(model.ruleContent?.path == "Rules/Base.RUL" && content.view.byRule.flatMap(\.rules).map(\.rule.name).sorted() == ["Clearance", "Width"])
        model.ruleSelection = "Rules/Other.RUL"
        await model.readRules()
        #expect(model.ruleContent?.path == "Rules/Other.RUL")
        #expect(model.mergedRuleCount == 3 && model.duplicateCount == 1 && model.ruleActiveFiles == "2 active files of 3")
        #expect(value(model, "Merged rules") == "3" && value(model, "Duplicates") == "1 · resolved by order")
        #expect(value(model, "Priority file") == "Base.RUL" && value(model, "Disabled") == "Off.RUL")
        #expect(value(model, "Required classes") == "DP (differential pair), HV, Power")
        #expect(value(model, "Missing classes") == "DP (differential pair), HV" && model.ruleSummary.first { $0.name == "Missing classes" }?.tone == .warning)
        #expect(value(model, "Modified") != "—")
    }

    @Test func withoutADefaultBoardTheClassesAreNotChecked() async throws {
        let (root, model) = try await fixture(board: false)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(value(model, "Missing classes") == "Not checked: no default board")
    }

    @Test func noRequiredClassIsNoBoardRead() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // Only Off.RUL (scope All) is listed and the default board is damaged: nothing needs the board, so no board error.
        try Data("damaged".utf8).write(to: model.url.appending(path: "Boards/B.PcbDoc"))
        var manifest = try ProjectTemplate.load(from: model.url)
        manifest.rules = [.init(path: "Rules/Off.RUL")]
        try manifest.encoded().write(to: model.url.appending(path: ProjectTemplate.manifestName))
        #expect(await model.load())
        #expect(model.ruleReport?.boardError == nil && model.ruleReport?.missingClasses == [])
    }

    @Test(.isolatedSettings) func homeRulesSummaryIsIncompleteWhenAnIncludedFileIsUnreadable() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.ruleIncomplete == nil && model.homeSummary[2].value.hasSuffix("from 2 files"))
        try FileManager.default.removeItem(at: model.url.appending(path: "Rules/Other.RUL"))
        #expect(await model.load())
        #expect(model.ruleIncomplete == "incomplete: Other.RUL unreadable" && model.homeSummary[2].value == "incomplete: Other.RUL unreadable")
    }

    @Test func aSecondEditWhileOneRunsIsIgnored() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        async let first: Void = model.setRuleIncluded(2, true)
        async let second: Void = model.setRuleIncluded(1, false)
        _ = await (first, second)
        let list = try ProjectTemplate.load(from: model.url).rules.map(\.include)
        #expect(list == [true, true, true] || list == [true, false, false])
        #expect(!model.ruleBusy)
    }

    @Test func includeAndMoveWriteTheManifestAndReload() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setRuleIncluded(2, true)
        #expect(model.ruleError == nil && model.ruleFiles[2].include && model.mergedRuleCount == 4 && value(model, "Disabled") == "None")
        #expect(try ProjectTemplate.load(from: model.url).rules[2].include)
        // Other first: its "clearance" now overrides Base's.
        await model.moveRule(1, to: 0)
        #expect(try ProjectTemplate.load(from: model.url).rules.map(\.path) == ["Rules/Other.RUL", "Rules/Base.RUL", "Rules/Off.RUL"])
        #expect(model.ruleFiles.map(\.name) == ["Other.RUL", "Base.RUL", "Off.RUL"] && value(model, "Priority file") == "Other.RUL")
        #expect(model.duplicateCount == 1 && model.ruleSelection == "Rules/Base.RUL")
        // A refused move shows on the page.
        await model.moveRule(0, to: 5)
        #expect(model.ruleError?.contains("outside") == true && !model.ruleBusy)
    }

    @Test func addFromARulLandsLastUnderAUniqueName() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appending(path: "Base.rul")
        try Self.bytes([Self.line("Width", "Ext", priority: 1, id: "DDDDDDDA", Self.width)]).write(to: external)
        #expect(model.uniqueRuleName("Base") == "Base 2" && model.uniqueRuleName("New") == "New")
        await model.addRule(.file(external), named: model.uniqueRuleName("Base"))
        #expect(model.ruleError == nil && model.ruleFiles.map(\.name) == ["Base.RUL", "Other.RUL", "Off.RUL", "Base 2.RUL"])
        #expect(model.ruleFiles.last?.include == true && model.ruleFiles.last?.subtitle == "1 rule" && model.count(.rules) == 4)
        // A taken name is refused on the page.
        await model.addRule(.file(external), named: "Other")
        #expect(model.ruleError?.contains("already lists") == true && model.ruleFiles.count == 4)
    }

    @Test func exportWritesTheMergedFileOnceAndRefusesASecond() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appending(path: "Out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        await model.exportRules(into: out)
        let file = out.appending(path: "\(model.name) Rules.RUL")
        #expect(model.ruleError == nil)
        #expect(try RuleFile.read(file).rules.rules.map(\.name) == ["Clearance", "Width", "HV"])
        let written = try Data(contentsOf: file)
        await model.exportRules(into: out)
        let after = try Data(contentsOf: file)
        #expect(model.ruleError?.contains("already exists") == true && after == written)
    }

    @Test func exportIsRefusedWhileAnIncludedFileCannotBeRead() async throws {
        let (root, model) = try await fixture(extra: [.init(path: "Rules/Bad.RUL")])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not rules".utf8).write(to: model.url.appending(path: "Rules/Bad.RUL"))
        #expect(await model.load())
        let out = root.appending(path: "Out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        await model.exportRules(into: out)
        #expect(model.ruleError == "Cannot export: Bad.RUL could not be read" && model.ruleExportBlocker != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func anUnreadableOrMissingFileShowsItsErrorOnItsRow() async throws {
        let (root, model) = try await fixture(extra: [.init(path: "Rules/Bad.RUL"), .init(path: "Rules/Gone.RUL")])
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not rules".utf8).write(to: model.url.appending(path: "Rules/Bad.RUL"))
        #expect(await model.load())
        let files = model.ruleFiles
        #expect(files.count == 5 && files[3].ruleCount == nil && files[3].error != nil && files[3].subtitle == files[3].error)
        #expect(files[4].error?.hasPrefix("Missing: ") == true)
        // The readable files still merge; the unreadable one is not read again for the Design Rules view.
        #expect(model.mergedRuleCount == 3 && value(model, "Disabled") == "Off.RUL")
        model.ruleSelection = files[3].path
        await model.readRules()
        #expect(model.ruleContent == nil)
    }
}
