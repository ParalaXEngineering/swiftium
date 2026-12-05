#if os(macOS)
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class ConstraintCLIMarker {}
@Suite struct ConstraintCLITests {
    @Test func constraintsJSONByRuleFilterAndTextAreReadOnly() throws {
        let folder = Corpus.package.appending(path: ".build/q7c-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let file = folder.appending(path: "B.PcbDoc")
        let bytes = Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top")),
            ("Nets6/Data", props("|NAME=P") + props("|NAME=N")),
            ("Classes6/Data", props("|NAME=Fast|KIND=0|M0=P|M1=N")),
            ("DifferentialPairs6/Data", props("|NAME=CLK|POSITIVENETNAME=P|NEGATIVENETNAME=N")),
            ("Rules6/Data", [2, 0] + props("|NAME=Default width|RULEKIND=Width|PRIORITY=2|PREFEREDWIDTH=10mil")
                + [2, 0] + props("|NAME=Fast width|RULEKIND=Width|PRIORITY=1|SCOPE1EXPRESSION=InNetClass('Fast')|PREFEREDWIDTH=12mil")),
        ]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: ConstraintCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["constraints", file.path, "--json"])
        #expect(json.status == 0)
        let report = try JSONDecoder().decode(PcbConstraintView.self, from: Data(json.out.utf8))
        #expect(report.rows[0].children[0].name == "Fast" && report.rows[0].children[0].children[0].name == "CLK")
        #expect(report.rows[0].cells["Physique:Width"]?.value("Preferred").hasPrefix("10 mil") == true)
        #expect(report.rows[0].children[0].cells["Physique:Width"]?.source == .overrides)
        #expect(report.rows[0].cells["Physique:ImpedanceProfile"] == nil)
        #expect(report.rows[0].children[0].cells["Physique:ImpedanceProfile"] == nil)
        let byRule = try TestProcess.run(executable, ["constraints", file.path, "--by-rule", "--filter", "fAsT", "--json"])
        #expect(byRule.status == 0)
        let groups = try JSONDecoder().decode([PcbConstraintView.RuleGroup].self, from: Data(byRule.out.utf8))
        #expect(groups.flatMap(\.rules).map { $0.rule.name } == ["Fast width"])
        let filtered = try TestProcess.run(executable, ["constraints", file.path, "--filter", "absent", "--json"])
        #expect(filtered.status == 0)
        #expect(try JSONDecoder().decode(PcbConstraintView.self, from: Data(filtered.out.utf8)).rows.isEmpty)
        let overridden = try TestProcess.run(executable, ["constraints", file.path, "--overridden-only", "--json"])
        #expect(overridden.status == 0)
        let overrides = try JSONDecoder().decode(PcbConstraintView.self, from: Data(overridden.out.utf8))
        #expect(overrides.rows[0].children.map(\.name) == ["Fast"] && overrides.rows[0].children[0].children.isEmpty)
        let text = try TestProcess.run(executable, ["constraints", file.path])
        #expect(text.status == 0 && text.out.contains("defined here") && text.out.contains("overrides") && text.out.contains("inherited from Fast"))
        #expect(text.out.contains("12 mil") && text.out.contains("Min: —"))
        let byRuleText = try TestProcess.run(executable, ["constraints", file.path, "--by-rule"])
        #expect(byRuleText.status == 0 && byRuleText.out.contains("masked for: Fast") && byRuleText.out.contains("Net class: Fast"))
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func emptyProfileNameUsesDisplayNameInJSONAndText() throws {
        let folder = Corpus.package.appending(path: ".build/q7d-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let file = folder.appending(path: "B.PcbDoc")
        let bytes = Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top|V9_IMPEDANCEPROFILE0_ID=ABC|V9_IMPEDANCEPROFILE0_NAME=|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50")),
            ("Rules6/Data", [2, 0] + props("|NAME=Profile width|RULEKIND=Width|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=ABC")),
        ]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: ConstraintCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["constraints", file.path, "--json"])
        #expect(json.status == 0)
        let report = try JSONDecoder().decode(PcbConstraintView.self, from: Data(json.out.utf8))
        #expect(report.rows[0].cells["Physique:ImpedanceProfile"]?.value("Name") == "S50")
        #expect(report.byRule.flatMap(\.rules).first?.definedIn == "Impedance profile S50")
        let text = try TestProcess.run(executable, ["constraints", file.path, "--by-rule"])
        #expect(text.status == 0 && text.out.contains("Impedance profile S50"))
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func clearanceJSONKeepsDefaultClassIdentityAndSymmetricMasking() throws {
        let folder = Corpus.package.appending(path: ".build/q7c-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let file = folder.appending(path: "B.PcbDoc")
        let bytes = Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top")),
            ("Classes6/Data", props("|NAME=Fast|KIND=0|M0=P") + props("|NAME=Default|KIND=0|M0=N")),
            ("Rules6/Data", [0, 0] + props("|NAME=Fast gap|RULEKIND=Clearance|PRIORITY=1|SCOPE1EXPRESSION=InNetClass('Fast')|GAP=10mil")
                + [0, 0] + props("|NAME=Named gap|RULEKIND=Clearance|PRIORITY=2|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=InNetClass('Default')|GAP=8mil")),
        ]).bytes)
        try bytes.write(to: file)
        let executable = Bundle(for: ConstraintCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["constraints", file.path, "--json"])
        #expect(json.status == 0)
        let report = try JSONDecoder().decode(PcbConstraintView.self, from: Data(json.out.utf8))
        let root = report.rows[0].reference, named = try #require(report.rows[0].children.first { $0.name == "Default" }).reference
        #expect(report.clearanceMatrix.first { $0.classA == root && $0.classB == root }?.ruleName == nil)
        #expect(report.clearanceMatrix.first { $0.classA == named && $0.classB == root }?.ruleName == "Named gap")
        let byRule = try TestProcess.run(executable, ["constraints", file.path, "--by-rule", "--json"])
        #expect(byRule.status == 0)
        let groups = try JSONDecoder().decode([PcbConstraintView.RuleGroup].self, from: Data(byRule.out.utf8))
        #expect(groups.flatMap(\.rules).first { $0.rule.name == "Named gap" }?.maskedFor.map(\.id) == ["class:0", "class:1"])
        #expect(try Data(contentsOf: file) == bytes)
    }
}
#endif
