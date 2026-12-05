#if os(macOS)
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class RuleFileCLIMarker {}

@Suite struct RuleFileCLITests {
    private let executable = Bundle(for: RuleFileCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
    private func folder() -> URL { Corpus.package.appending(path: ".build/rule-file-cli/" + UUID().uuidString) }
    private func run(_ arguments: [String]) throws -> (status: Int32, out: String, err: String) {
        let result = try TestProcess.run(executable, arguments)
        return (result.status, result.out, result.err)
    }
    private func names(_ text: String) throws -> [String] { try JSONDecoder().decode(PcbRules.self, from: Data(text.utf8)).rules.map(\.name) }
    private func line(_ kind: String, _ name: String, priority: Int, scope: String = "All", _ extra: String) -> String {
        "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION=All"
            + "|NAME=\(name)|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))|DEFINEDBYLOGICALDOCUMENT=FALSE" + extra
    }
    private let width = "|MINLIMIT=6mil|MAXLIMIT=30mil|PREFEREDWIDTH=12mil"
    private func rul(_ lines: [String], at url: URL) throws -> String {
        try Data(lines.map { $0 + "\r\n" }.joined().utf8).write(to: url)
        return url.path
    }

    @Test func exportReadsBackAndMergeReportsRowsAndClasses() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let board = try PcbEditFixture.write(in: dir), exported = dir.appending(path: "Out.RUL").path
        #expect(try run(["rules", "export", board.path, "--output", exported]).status == 0)
        #expect(try run(["rules", "export", board.path, "--output", exported]).status == 1)
        #expect(try names(try run(["rules", exported, "--json"]).out) == ["Clearance", "Width", "Width_1"])
        #expect(try run(["rules", exported]).out.hasPrefix("3 rules:"))
        let a = try rul([line("Width", "Width", priority: 1, scope: "InNetClass('Power')", width)], at: dir.appending(path: "A.RUL"))
        let b = try rul([line("Width", "width", priority: 1, width), line("Width", "Other", priority: 2, scope: "InNetClass('Gone')", width)], at: dir.appending(path: "B.RUL"))
        let plain = try run(["rules", "merge", a, b, "--board", board.path])
        #expect(plain.status == 0 && plain.out.contains("B.RUL\tWidth\twidth\toverridden by Width (A.RUL)") && plain.out.contains("missing class net Power"), "\(plain)")
        let merged = dir.appending(path: "Merged.RUL")
        let json = try run(["rules", "merge", a, b, "--board", board.path, "--output", merged.path, "--json"])
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [String: Any])
        let rows = try #require(object["rows"] as? [[String: Any]])
        #expect(rows.map { $0["status"] as? String } == ["used, priority 1", "overridden by Width (A.RUL)", "used, priority 2"] && rows[0]["priority"] as? Int == 1)
        #expect((object["requiredClasses"] as? [[String: String]])?.map { $0["name"] } == ["Power", "Gone"])
        #expect((object["missingClasses"] as? [Any])?.count == 2 && object["saved"] as? String == merged.path)
        #expect(try names(try run(["rules", merged.path, "--json"]).out) == ["Width", "Other"])
    }

    @Test func importInPlaceCopyAndReplaceAndRefusal() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let board = try PcbEditFixture.write(in: dir), original = try Data(contentsOf: board)
        let file = try rul([line("Width", "Width", priority: 1, scope: "InNetClass('Power')", width), line("Width", "Added", priority: 2, width)], at: dir.appending(path: "A.RUL"))
        let copy = dir.appending(path: "Copy.PcbDoc")
        let copied = try run(["rules", "import", board.path, "--rules", file, "--output", copy.path])
        #expect(copied.status == 0 && copied.out.contains("warning: missing class net Power"), "\(copied)")
        #expect(try Data(contentsOf: board) == original)
        let imported = try names(try run(["rules", copy.path, "--json"]).out)
        #expect(imported.contains("Added") && imported.contains("Clearance") && imported.contains("Width_1") && imported.count == 4)
        #expect(try run(["rules", "import", board.path, "--rules", file, "--replace"]).status == 0)
        #expect(try Set(names(try run(["rules", board.path, "--json"]).out)) == ["Width", "Added"])
        // A scope the parser rejects: refused, the board's bytes stay.
        let fresh = try PcbEditFixture.write(in: dir.appending(path: "Fresh")), before = try Data(contentsOf: fresh)
        let bad = try rul([line("Width", "Bad", priority: 1, scope: "InNet(", width)], at: dir.appending(path: "Bad.RUL"))
        let refused = try run(["rules", "import", fresh.path, "--rules", bad])
        #expect(refused.status == 1 && !refused.err.isEmpty, "\(refused)")
        #expect(try Data(contentsOf: fresh) == before)
    }

    @Test func gerberSummaryIsRefusedAndBoardGenerateTakesRules() throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let gerber = dir.appending(path: "Summary.RUL")
        try Data("DRC Rules Export File for PCB: X\r\nRuleKind=Width|RuleName=W|Scope=Board|Minimum=5.00\r\n".utf8).write(to: gerber)
        let refused = try run(["rules", gerber.path])
        #expect(refused.status == 1 && refused.err.contains("Gerber DRC rules summary"), "\(refused)")
        let file = try rul([line("Width", "Mine", priority: 1, width)], at: dir.appending(path: "A.RUL"))
        let out = dir.appending(path: "New.PcbDoc").path
        let made = try run(["board", "generate", out, "--width", "40", "--height", "30", "--rules", file])
        #expect(made.status == 0, "\(made)")
        #expect(try names(try run(["rules", out, "--json"]).out).contains("Mine"))
    }
}
#endif
