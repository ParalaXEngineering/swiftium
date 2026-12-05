#if os(macOS)
import Foundation
import Metal
import SwiftiumTestSupport
import Testing

private final class DrcCLIMarker {}
@Suite struct DrcCLITests {
    /// `drc` reaches the session check: a kind it does not check is reported not checked, never zero violations.
    @Test func reportsUncheckedKinds() throws {
        let folder = Corpus.package.appending(path: ".build/per-p5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Mask.PcbDoc")
        try PCBViewerFixture.maskBoard(nativeRule: true).write(to: file)
        let executable = Bundle(for: DrcCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct Row: Decodable { var rule: String; var kind: String; var status: String; var reason: String?; var violationCount: Int }
        let json = try TestProcess.run(executable, ["drc", file.path, "--json"])
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.out.utf8))
        #expect(json.status == 0 && rows.count == 1 && rows[0].kind == "SolderMaskExpansion" && rows[0].status == "not checked")
        let text = try TestProcess.run(executable, ["drc", file.path, "--rule", "native mask"])
        #expect(text.status == 0 && text.out.contains("not checked: SolderMaskExpansion rules are not checked yet"))
        #expect(try TestProcess.run(executable, ["drc", file.path, "--rule", "Missing"]).status != 0)
        #expect(try TestProcess.run(executable, ["drc"]).status != 0)
    }

    /// AcuteAngle measures degrees: its JSON violation has measuredDegrees/requiredDegrees and no measuredMil/requiredMil.
    @Test func acuteAngleWritesDegrees() throws {
        let folder = Corpus.package.appending(path: ".build/per-p5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Acute.PcbDoc")
        let rule = "|SELECTION=FALSE|RULEKIND=AcuteAngle|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Acute|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=ACUTERUL|MINIMUM= 5.00000000000000E+0001|CHECKTRACKSONLY=FALSE"
        // Two free Top Layer tracks sharing (20 000 000, 9 000 000) ticks, 30 degrees apart.
        try PcbPrimitiveFixture.board(runs: [[20_000_000, 9_000_000, 21_000_000, 9_000_000], [20_000_000, 9_000_000, 20_866_025, 9_500_000]], headers: true, rules: [rule]).write(to: file)
        let executable = Bundle(for: DrcCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["drc", file.path, "--rule", "Acute", "--json"])
        struct Row: Decodable { var violations: [Violation] }
        struct Violation: Decodable { var measuredMil, requiredMil, measuredDegrees, requiredDegrees: Double?; var closestMil: [[Double]]? }
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.out.utf8))
        let v = try #require(rows.first?.violations.first)
        #expect(json.status == 0 && v.measuredMil == nil && v.requiredMil == nil && abs((v.measuredDegrees ?? 0) - 30) < 0.01 && v.requiredDegrees == 50 && v.closestMil == nil)
    }

    /// A gap kind's JSON violation carries `closestMil`, the two points of drc-view U3 (mil), `measuredMil` apart.
    @Test func gapKindWritesClosestMil() throws {
        let folder = Corpus.package.appending(path: ".build/per-p5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Gap.PcbDoc")
        let rule = "|SELECTION=FALSE|LAYER=UNKNOWN|RULEKIND=Clearance|NETSCOPE=AnyNet|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Gap|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=GAPRULES|GAP=10000mil|GENERICCLEARANCE=10000mil"
        // Two free parallel Top Layer tracks 5000 mil apart.
        try PcbPrimitiveFixture.board(runs: [[20_000_000, 9_000_000, 21_000_000, 9_000_000], [20_000_000, 59_000_000, 21_000_000, 59_000_000]], headers: true, rules: [rule]).write(to: file)
        let executable = Bundle(for: DrcCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let json = try TestProcess.run(executable, ["drc", file.path, "--rule", "Gap", "--json"])
        struct Row: Decodable { var violations: [Violation] }
        struct Violation: Decodable { var measuredMil: Double?; var closestMil: [[Double]]? }
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.out.utf8))
        // The fixture's own primitives may touch (measured 0, no points): take the first violation that has them.
        let v = try #require(rows.first?.violations.first { $0.closestMil != nil }), c = try #require(v.closestMil)
        #expect(json.status == 0 && c.count == 2 && abs(hypot(c[1][0] - c[0][0], c[1][1] - c[0][1]) - (v.measuredMil ?? -1)) < 0.01, "\(c) \(String(describing: v.measuredMil))")
    }

    /// `drc waive` saves a record that the reopened board's `drc --json` reads as the violation's waiver (author and comment
    /// as given); `drc unwaive` opens it again; unknown objects and a second waive are refused.
    @Test func waiveAndUnwaiveOneViolation() throws {
        let folder = Corpus.package.appending(path: ".build/per-p5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Gap.PcbDoc"), waived = folder.appending(path: "Waived.PcbDoc")
        let rule = "|SELECTION=FALSE|LAYER=UNKNOWN|RULEKIND=Clearance|NETSCOPE=AnyNet|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Gap|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=GAPRULES|GAP=10000mil|GENERICCLEARANCE=10000mil"
        try PcbPrimitiveFixture.board(runs: [[20_000_000, 9_000_000, 21_000_000, 9_000_000], [20_000_000, 59_000_000, 21_000_000, 59_000_000]], headers: true, rules: [rule]).write(to: file)
        let executable = Bundle(for: DrcCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        struct Row: Decodable { var rule: String; var violationCount: Int; var waivedCount: Int; var violations: [Violation]; var waived: [Violation] }
        struct Violation: Decodable { var objects: [String] }
        // The fixture's own Clearance rule reports its pad and text; the first rule with a violation is the one waived.
        func rows(_ url: URL) throws -> [Row] { try JSONDecoder().decode([Row].self, from: Data(TestProcess.run(executable, ["drc", url.path, "--json"]).out.utf8)) }
        let before = try #require(try rows(file).first { !$0.violations.isEmpty }), name = before.rule
        func check(_ url: URL) throws -> Row { try #require(try rows(url).first { $0.rule == name }) }
        let objects = try #require(before.violations.first?.objects).joined(separator: ",")
        let waive = try TestProcess.run(executable, ["drc", "waive", file.path, "--rule", name, "--objects", objects, "--author", "Jane Doe",
                                                     "--comment", "ok", "--output", waived.path, "--json"])
        #expect(waive.status == 0 && waive.out.contains("\"waiverRecords\":1"), "\(waive.out) \(waive.err)")
        let after = try check(waived)
        #expect(after.waivedCount == 1 && after.violationCount == before.violationCount - 1 && after.waived.first?.objects.joined(separator: ",") == objects)
        #expect(try TestProcess.run(executable, ["drc", "waive", waived.path, "--rule", name, "--objects", objects]).status != 0)
        #expect(try TestProcess.run(executable, ["drc", "waive", file.path, "--rule", name, "--objects", "Pad(999)"]).status != 0)
        #expect(try TestProcess.run(executable, ["drc", "unwaive", waived.path, "--rule", name, "--objects", objects]).status == 0)
        let reopened = try check(waived)
        #expect(reopened.waivedCount == 0 && reopened.violationCount == before.violationCount)
    }

    /// `--gpu` gives the JSON of the CPU check; the text names the GPU when the Mac has a Metal device.
    @Test func gpuFlagKeepsTheJson() throws {
        let folder = Corpus.package.appending(path: ".build/per-p5-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc")
        try PCBViewerFixture.board().write(to: file)
        let executable = Bundle(for: DrcCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let cpu = try TestProcess.run(executable, ["drc", file.path, "--json"]), gpu = try TestProcess.run(executable, ["drc", file.path, "--json", "--gpu"])
        #expect(cpu.status == 0 && gpu.status == 0 && !cpu.out.isEmpty && gpu.out == cpu.out)
        let text = try TestProcess.run(executable, ["drc", file.path, "--gpu"])
        #expect(text.status == 0 && text.out.contains("checked in") && text.out.contains("(GPU)") == (MTLCreateSystemDefaultDevice() != nil))
    }
}
#endif
