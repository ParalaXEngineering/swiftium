import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumModel
import SwiftiumSession
import Testing

@Suite(.serialized) struct PcbConstraintPerformanceTests {
    private struct Fixture {
        var rules: PcbRules
        var classes: PcbClasses
        var stack: PcbLayerStack
        var nets: [String]
        func view() -> PcbConstraintView { .init(rules: rules, classes: classes, stack: stack, nets: nets) }
    }
    private func fixture(classCount: Int, netsPerClass: Int) -> Fixture {
        var classes = PcbClasses(), records: [[String: String]] = [], nets: [String] = []
        func rule(_ name: String, _ kind: String, _ scope: String, _ priority: Int, _ values: [String: String] = [:], second: String = "All", enabled: Bool = true) {
            records.append(["NAME": name, "RULEKIND": kind, "SCOPE1EXPRESSION": scope, "SCOPE2EXPRESSION": second,
                "PRIORITY": String(priority), "ENABLED": enabled ? "TRUE" : "FALSE"].merging(values) { $1 })
        }
        rule("Default width", "Width", "All", 100, ["MINLIMIT": "5mil", "PREFEREDWIDTH": "10mil", "MAXLIMIT": "20mil"])
        rule("Default gap", "Clearance", "All", 100, ["GAP": "5mil"])
        rule("Default via", "RoutingVias", "All", 100, ["HOLEWIDTH": "12mil", "WIDTH": "24mil"])
        rule("Default length", "Length", "All", 100, ["MAXLIMIT": "1000mil"])
        rule("Unknown", "FutureRule", "All", 9, ["OPAQUE": "retained"])
        rule("Complex", "Width", "IsPad And InComponent('U1')", 2, ["PREFEREDWIDTH": "4mil"])
        for c in 0..<classCount {
            let members = (0..<netsPerClass).map { "N\(c)_\($0)" }
            nets += members
            classes.netClasses.append(.init(name: "C\(c)", members: members + [members[0].lowercased()]))
            if c > 0 { classes.netClasses[c].members.append("N0_0") }
            classes.differentialPairs.append(.init(name: "Pair\(c)", positiveNet: members[0].lowercased(), negativeNet: members[1]))
            classes.differentialPairClasses.append(.init(name: "PairClass\(c)", members: ["Pair\(c)"]))
            rule("Class width \(c)", "Width", "InNetClass('C\(c)')", 10, ["PREFEREDWIDTH": "12mil"])
            rule("Masked width \(c)", "Width", "InNetClass('c\(c)')", 20, ["PREFEREDWIDTH": "13mil"])
            rule("Pair length \(c)", "MatchedLengths", "InDifferentialPairClass('PairClass\(c)')", 1, ["TOLERANCE": "5mil"])
            rule("Net width \(c)", "Width", "InNet('\(members.last!)')", 1, ["PREFEREDWIDTH": "18mil"])
            rule("Class gap \(c)", "Clearance", "InNetClass('C\(c)')", 10, ["GAP": "8mil"], second: "InNetClass('C0')")
        }
        classes.netClasses.insert(.init(name: "All Nets", members: nets, builtIn: true), at: 0)
        classes.differentialPairs.append(.init(name: "Loose", positiveNet: "FREE+", negativeNet: "FREE-"))
        rule("Disabled", "Width", "InNetClass('C0')", 0, ["PREFEREDWIDTH": "99mil"], enabled: false)
        rule("Profile", "DiffPairsRouting", "InDifferentialPair('Pair0')", 1,
            ["MINLIMIT": "5mil", "MOSTFREQGAP": "6mil", "MAXLIMIT": "7mil", "IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "{PROFILE}"])
        var stack = PcbLayerStack(source: nil, layers: [], drillPairs: [], raw: [], issues: ["saved stack issue"])
        var profile = PcbLayerStack.ImpedanceProfile(id: "PROFILE"); profile.name = "90 ohm"
        stack.impedanceProfiles = [profile]
        return .init(rules: .init(records: records), classes: classes, stack: stack, nets: nets)
    }
    @Test func comprehensiveSmallJSONBaseline() throws {
        let fixture = fixture(classCount: 3, netsPerClass: 4)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let view = fixture.view()
        #expect(view.rows(matching: "") == view.rows)
        let data = try encoder.encode(view)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        print("Constraint small JSON SHA256: \(digest), bytes: \(data.count)")
        // Class rows carry `members` (their member nets' most common value) where members differ.
        // The decoder text is locale-free (en_US_POSIX) since 2026-11-02, so this digest is the same in every locale.
        #expect(digest == "09660b6ab62b6f0c2c90f514fd6dc2e8bcfecacd11eaac2ef65115ef80e7a980")
    }
    @Test func constructorScalingKeepsFiveAndTenThousandNetCoverage() {
        for netsPerClass in [200, 400] {
            let fixture = fixture(classCount: 25, netsPerClass: netsPerClass)
            let start = ContinuousClock.now, result = fixture.view()
            let elapsed = start.duration(to: .now)
            #expect(fixture.nets.count == 25 * netsPerClass)
            #expect(result.rows.first?.children.filter { $0.kind == .netClass }.count == 25)
            #expect(result.byRule.flatMap(\.rules).count == fixture.rules.rules.count)
            #expect(result.clearanceMatrix.count == 26 * 26)
            print("Constraint scaling: nets=\(fixture.nets.count), duration=\(elapsed)")
        }
    }
    @Test func constructorOnlyGeneratedTiming() {
        let fixture = fixture(classCount: 24, netsPerClass: 12)
        var seconds: [Double] = []
        for _ in 0..<3 {
            let start = ContinuousClock.now
            let result = fixture.view()
            let elapsed = start.duration(to: .now)
            seconds.append(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            #expect(result.byRule.flatMap(\.rules).count == fixture.rules.rules.count)
            #expect(result.clearanceMatrix.count == 25 * 25)
        }
        print("Constraint constructor only: nets=\(fixture.nets.count), classes=24, pairs=25, rules=\(fixture.rules.rules.count), seconds=\(seconds)")
    }
}
