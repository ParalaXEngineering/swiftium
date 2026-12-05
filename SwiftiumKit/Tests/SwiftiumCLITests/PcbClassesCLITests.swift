#if os(macOS)
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class PcbClassesCLIMarker {}
@Suite struct PcbClassesCLITests {
    @Test func rulesReportsClassesAndDifferentialPairsReadOnly() throws {
        let folder = Corpus.package.appending(path: ".build/q7b-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Classes.PcbDoc")
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let bytes = Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top")),
            ("Classes6/Data", props("|NAME=All Nets|KIND=0|SUPERCLASS=T") + props("|%UTF8%NAME=高速|||NAME=??|KIND=0|M0=P|M1=N")
                + props("|NAME=ICs|KIND=1|M0=U1") + props("|NAME=DDR|KIND=6|M0=CLK") + props("|NAME=Future|KIND=88")),
            ("DifferentialPairs6/Data", props("|NAME=CLK|POSITIVENETNAME=P|NEGATIVENETNAME=N|UNIQUEID=PAIR0000")),
            ("Rules6/Data", [0, 0] + props("|NAME=Width|RULEKIND=Width|PREFEREDWIDTH=10mil")),
        ]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: PcbClassesCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let result = try TestProcess.run(executable, ["rules", file.path, "--json"])
        #expect(result.status == 0)
        struct Classes: Decodable { var netClasses: [PcbClasses.Class]; var componentClasses: [PcbClasses.Class]; var differentialPairClasses: [PcbClasses.Class] }
        struct Report: Decodable { var rules: [PcbRules.Rule]; var issues: [String]; var classes: Classes; var differentialPairs: [PcbClasses.Pair] }
        let report = try JSONDecoder().decode(Report.self, from: Data(result.out.utf8))
        #expect(report.rules.map(\.name) == ["Width"])
        #expect(report.classes.netClasses.map(\.name) == ["All Nets", "高速"] && report.classes.netClasses[0].builtIn)
        #expect(report.classes.netClasses[1].members == ["P", "N"])
        #expect(report.classes.componentClasses.map(\.members) == [["U1"]] && report.classes.differentialPairClasses.map(\.members) == [["CLK"]])
        #expect(report.differentialPairs == [.init(name: "CLK", positiveNet: "P", negativeNet: "N", uniqueID: "PAIR0000")])
        #expect(report.issues == ["Uninterpreted Classes6 KIND records: 88: 1."])
        let text = try TestProcess.run(executable, ["rules", file.path])
        #expect(text.status == 0 && text.out.contains("net class\tAll Nets\tbuilt-in") && text.out.contains("differential pair\tCLK\tP\tN"))
        #expect(text.out.contains("component class\tICs\tuser\tU1") && text.out.contains("differential pair class\tDDR\tuser\tCLK"))
        #expect(text.out.contains(report.issues[0]))
        #expect(try Data(contentsOf: file) == bytes)
    }
}
#endif
