#if os(macOS)
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class QueryCLIMarker {}
@Suite struct QueryCLITests {
    @Test func parseAndKeywordsReachTheCatalogue() throws {
        let executable = Bundle(for: QueryCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let parsed = try TestProcess.run(executable, ["rules", "query", "parse", "InNet(GND) or IsPad", "--json"])
        #expect(parsed.status == 0 && parsed.out.contains(#""tree":"(or InNet(GND) IsPad)""#) && parsed.out.contains("Unknown keyword GND"))
        let keywords = try TestProcess.run(executable, ["rules", "query", "keywords", "--group", "pair", "--json"])
        let rows = try JSONDecoder().decode([PcbQuery.Keyword].self, from: Data(keywords.out.utf8))
        #expect(keywords.status == 0 && rows.count == PcbQuery.keywords.filter { $0.editorGroup == .pair }.count && !rows.isEmpty)
        #expect(try TestProcess.run(executable, ["rules", "query", "keywords", "--group", "nope"]).status != 0)
    }

    /// `rules query eval` reaches the session evaluator: an expression and both scopes of a saved rule.
    @Test func evalCountsMatchesOnAPcbDoc() throws {
        let folder = Corpus.package.appending(path: ".build/per-p2-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Mask.PcbDoc")
        try PCBViewerFixture.maskBoard(nativeRule: true).write(to: file)
        let executable = Bundle(for: QueryCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct Row: Decodable { var scope: String; var status: String; var primitives: Int; var objects: [String]; var unsupported: [String]? }
        let pads = try TestProcess.run(executable, ["rules", "query", "eval", file.path, "IsPad and OnLayer('Top Layer')", "--json"])
        let row = try JSONDecoder().decode([Row].self, from: Data(pads.out.utf8))
        #expect(pads.status == 0 && row.count == 1 && row[0].status == "exact" && row[0].primitives == 2 && row[0].objects == ["Pad(0)", "Pad(1)"])
        let rule = try JSONDecoder().decode([Row].self, from: Data(try TestProcess.run(executable, ["rules", "query", "eval", file.path, "--rule", "native MASK", "--json"]).out.utf8))
        #expect(rule.map(\.scope) == ["scope1", "scope2"] && rule.allSatisfy { $0.status == "exact" && $0.primitives == 2 })
        let text = try TestProcess.run(executable, ["rules", "query", "eval", file.path, "Width > 1"])
        #expect(text.status == 0 && text.out.contains("partial (unknown: Width)") && text.out.contains("0 primitives"))
        #expect(try TestProcess.run(executable, ["rules", "query", "eval", file.path, "--rule", "Missing"]).status != 0)
    }
}
#endif
