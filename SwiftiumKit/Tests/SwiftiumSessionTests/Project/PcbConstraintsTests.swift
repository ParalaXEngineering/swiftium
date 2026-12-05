import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct PcbConstraintsTests {
    private let stack = PcbLayerStack(source: nil, layers: [], drillPairs: [], raw: [], issues: [])
    private func rule(_ name: String, _ scope: String, priority: Int, kind: String = "Width", value: String = "10mil", enabled: Bool = true, second: String = "All") -> [String: String] {
        ["NAME": name, "RULEKIND": kind, "PRIORITY": String(priority), "ENABLED": enabled ? "TRUE" : "FALSE",
         "SCOPE1EXPRESSION": scope, "SCOPE2EXPRESSION": second, kind == "Clearance" ? "GAP" : "PREFEREDWIDTH": value]
    }
    private var classes: PcbClasses {
        var c = PcbClasses()
        c.netClasses = [.init(name: "All Nets", members: ["P", "N", "A", "B", "FREE", "IDLE"], builtIn: true),
                        .init(name: "Fast", members: ["P", "N", "A", "B"]), .init(name: "Power", members: ["a"])]
        c.differentialPairs = [.init(name: "CLK", positiveNet: "p", negativeNet: "n"), .init(name: "Loose", positiveNet: "L+", negativeNet: "L-")]
        c.differentialPairClasses = [.init(name: "Clocks", members: ["clk"])]
        return c
    }
    private func view(_ records: [[String: String]]) -> PcbConstraintView {
        .init(rules: .init(records: records), classes: classes, stack: stack, nets: ["P", "N", "A", "B", "FREE", "IDLE"])
    }
    private func flat(_ rows: [PcbConstraintView.Row]) -> [PcbConstraintView.Row] { rows.flatMap { [$0] + flat($0.children) } }
    private func cell(_ row: PcbConstraintView.Row, _ kind: String = "Width") -> PcbConstraintView.Cell? { row.cells["Physique:" + kind] }
    private var records: [[String: String]] {
        [rule("Default width", " All ", priority: 9), rule("Fast width", "innetclass(\"FAST\")", priority: 5, value: "12mil"),
         rule("Old fast width", "InNetClass('Fast')", priority: 8, value: "13mil"),
         rule("Net width", "InNet('a')", priority: 1, value: "20mil"),
         rule("Disabled width", "InNetClass('Fast')", priority: 0, value: "99mil", enabled: false),
         rule("Free width", "InNet('free')", priority: 2), rule("Component width", "InComponent('U1')", priority: 3)]
    }

    @Test func classCellShowsItsMembersMostCommonValueAndHowManyDiffer() throws {
        var c = PcbClasses()
        c.netClasses = [.init(name: "USB", members: ["D+", "D-", "ID"])]
        c.differentialPairs = [.init(name: "USB", positiveNet: "D+", negativeNet: "D-")]
        let v = PcbConstraintView(rules: .init(records: [rule("Default width", "All", priority: 2),
            rule("Pair width", "InDifferentialPair('USB')", priority: 1, value: "8mil")]), classes: c, stack: stack, nets: ["D+", "D-", "ID"])
        let usb = try #require(v.rows.first?.children.first { $0.kind == .netClass })
        let shown = usb.members?["Physique:Width"]
        #expect(cell(usb)?.ruleName == "Default width" && shown?.ruleName == "Pair width" && shown?.mixed == 2 && shown?.source == .overrides)
        let uniform = view([rule("Default width", "All", priority: 2)])
        #expect(uniform.rows.first?.children.first { $0.name == "Fast" }?.members == nil)
    }

    @Test func directRulesInheritancePriorityDisabledAndMasking() throws {
        let v = view(records), root = try #require(v.rows.first)
        let fast = try #require(root.children.first { $0.name == "Fast" }), power = try #require(root.children.first { $0.name == "Power" })
        #expect(cell(root)?.source == .definedHere)
        #expect(cell(fast)?.ruleName == "Fast width" && cell(fast)?.source == .overrides)
        #expect(cell(fast)?.value("Preferred").hasPrefix("12 mil") == true)
        #expect(cell(power)?.source == .inherited(from: root.reference))
        let a = try #require(fast.children.first { $0.name == "A" }), b = try #require(fast.children.first { $0.name == "B" })
        #expect(cell(a)?.ruleName == "Net width" && cell(a)?.source == .overrides)
        #expect(cell(b)?.source == .inherited(from: fast.reference))
        #expect(cell(a)?.value("Min") == "—")
        #expect(flat(v.rows).allSatisfy { cell($0)?.ruleName != "Disabled width" })
        let entries = v.byRule.flatMap(\.rules)
        #expect(entries.first { $0.rule.name == "Old fast width" }?.maskedFor.contains(fast.reference) == true)
        #expect(entries.first { $0.rule.name == "Fast width" }?.maskedFor.contains(a.reference) == true)
        #expect(entries.first { $0.rule.name == "Default width" }?.maskedFor.contains(fast.reference) == true)
        #expect(entries.first { $0.rule.name == "Fast width" }?.objectCount == 4)
        #expect(v.byRule.first { $0.kind == "Width" }?.rules.map { $0.rule.priority } == [0, 1, 2, 3, 5, 8, 9])
        #expect(v.coverage.first { $0.row.id == power.id && $0.kind == "Width" }?.value == .inheritedDefault)
        #expect(v.coverage.first { $0.row.id == fast.id && $0.kind == "Width" }?.value == .rule("Fast width"))
    }

    @Test func pairPlacementOverlappingClassesAndSmallDefaultTree() throws {
        let v = view(records), root = try #require(v.rows.first), fast = try #require(root.children.first { $0.name == "Fast" })
        let pair = try #require(fast.children.first { $0.name == "CLK" })
        #expect(pair.kind == .differentialPair && pair.children.map(\.name) == ["P", "N"])
        #expect(cell(pair)?.source == .inherited(from: fast.reference))
        #expect(cell(pair.children[0])?.source == .inherited(from: pair.reference))
        #expect(root.children.contains { $0.name == "Loose" && $0.kind == .differentialPair })
        let asInClasses = flat(v.rows).filter { $0.kind == .net && $0.name == "A" }
        #expect(asInClasses.count == 2 && asInClasses.map(\.alsoIn) == [["Power"], ["Fast"]])
        #expect(root.children.contains { $0.name == "FREE" && $0.kind == .net })
        #expect(!flat(v.rows).contains { $0.name == "IDLE" })
        #expect(v.otherScopes.map { $0.rule.name } == ["Component width"])
        #expect(v.otherScopes[0].appliesTo[0].kind == .other && v.otherScopes[0].rule.scope1 == "InComponent('U1')")
    }

    @Test func pairAndPairClassScopesKeepValuesAndOrigin() throws {
        var pairClass = rule("Class length", "InDifferentialPairClass('CLOCKS')", priority: 3, kind: "Length")
        pairClass["MINLIMIT"] = "100mil"; pairClass["DEFINEDBYLOGICALDOCUMENT"] = "TRUE"
        let v = view([pairClass, rule("Pair length", "InDifferentialPair('clk')", priority: 1, kind: "Length")])
        let pair = try #require(flat(v.rows).first { $0.name == "CLK" })
        #expect(pair.cells["Haute vitesse:Length"]?.ruleName == "Pair length")
        let group = try #require(v.byRule.first { $0.kind == "Length" })
        #expect(group.rules.map(\.objectCount) == [2, 2])
        #expect(group.rules[1].definedIn == "Schematic directive" && group.rules[1].maskedFor == [pair.reference])
        #expect(v.otherScopes.isEmpty)
    }

    @Test func clearanceMatrixIsSymmetricUsesPrioritiesAndFallsBack() throws {
        let v = view([
            rule("Default gap", "All", priority: 9, kind: "Clearance", value: "5mil"),
            rule("Power gap", "All", priority: 4, kind: "Clearance", value: "8mil", second: "InNetClass('power')"),
            rule("Cross gap", "InNetClass('FAST')", priority: 2, kind: "Clearance", value: "10mil", second: "InNetClass(\"Power\")"),
            rule("Disabled gap", "InNetClass('Fast')", priority: 1, kind: "Clearance", value: "99mil", enabled: false, second: "InNetClass('Power')"),
            rule("Geometric gap", "IsPad", priority: 1, kind: "Clearance", second: "All"),
            rule("Net pair gap", "InNet('A')", priority: 1, kind: "Clearance", second: "InNet('B')")])
        func gap(_ a: String, _ b: String) throws -> PcbConstraintView.Clearance { try #require(v.clearanceMatrix.first { $0.classA.name == a && $0.classB.name == b }) }
        #expect(try gap("Fast", "Power").ruleName == "Cross gap")
        #expect(try gap("Power", "Fast").gap == gap("Fast", "Power").gap)
        #expect(try !gap("Fast", "Power").inherited)
        #expect(try gap("Power", "Default").ruleName == "Power gap")
        #expect(try gap("Fast", "Fast").ruleName == "Default gap" && gap("Fast", "Fast").inherited)
        #expect(Set(v.otherScopes.map { $0.rule.name }) == ["Geometric gap", "Net pair gap"])
        #expect(!v.otherScopes.contains { $0.rule.name == "Cross gap" })
        #expect(v.otherScopes.first { $0.rule.name == "Net pair gap" }?.appliesTo.first?.kind == .other)
        let fast = try #require(v.rows[0].children.first { $0.name == "Fast" })
        #expect(cell(fast, "Clearance")?.ruleName == "Default gap")
    }

    @Test func scopesAreExactAndUnsupportedTextNeverAttaches() {
        for text in ["All AND IsTrack", "(All)", "InNet('A') OR All", "InNet( 'A')", "InNet('A' )", "InNet(\"A')", "InComponent('U1')", "InNet('A')\nAll"] {
            #expect(PcbConstraintView.Scope(text).kind == .other)
        }
        #expect(PcbConstraintView.Scope(" \nInNeT(\"A\")\t").name == "A")
        #expect(PcbConstraintView.Scope(" aLL ").kind == .all)
        let v = view([rule("Boolean", "InNet('A') OR All", priority: 1)])
        #expect(flat(v.rows).allSatisfy { $0.cells.isEmpty })
        #expect(v.otherScopes.map { $0.rule.name } == ["Boolean"])
        #expect(v.coverage.allSatisfy { $0.value == nil })
    }

    @Test func clearanceObjectCountsIgnoreClassAllScopeOrder() throws {
        let entries = view([
            rule("Class first", "InNetClass('POWER')", priority: 1, kind: "Clearance"),
            rule("Class second", "All", priority: 2, kind: "Clearance", second: "InNetClass('power')")
        ]).byRule.flatMap(\.rules)
        #expect(try #require(entries.first { $0.rule.name == "Class first" }).objectCount == 1)
        #expect(try #require(entries.first { $0.rule.name == "Class second" }).objectCount == 1)
    }

    @Test(arguments: [false, true]) func clearanceMaskingUsesSymmetricMatrixWinners(swapFirst: Bool) throws {
        let first = rule("Fast gap", swapFirst ? "All" : "InNetClass('Fast')", priority: 1, kind: "Clearance", second: swapFirst ? "InNetClass('Fast')" : "All")
        let forward = view([first, rule("Power gap", "All", priority: 2, kind: "Clearance", second: "InNetClass('Power')")])
        let reverse = view([first, rule("Power gap", "InNetClass('Power')", priority: 2, kind: "Clearance")])
        let masked = try #require(forward.byRule.flatMap(\.rules).first { $0.rule.name == "Power gap" }).maskedFor
        #expect(masked.map(\.name) == ["Fast", "Power"])
        #expect(masked == reverse.byRule.flatMap(\.rules).first { $0.rule.name == "Power gap" }?.maskedFor)
        #expect(forward.clearanceMatrix == reverse.clearanceMatrix)
        #expect(forward.clearanceMatrix.first { $0.classA.name == "Fast" && $0.classB.name == "Power" }?.ruleName == "Fast gap")
    }

    @Test func classNamedDefaultKeepsDistinctMatrixIdentity() throws {
        var classes = classes
        classes.netClasses.append(.init(name: "Default", members: ["FREE"]))
        let v = PcbConstraintView(rules: .init(records: [
            rule("All gap", "All", priority: 9, kind: "Clearance", value: "5mil"),
            rule("Named gap", "InNetClass('Default')", priority: 1, kind: "Clearance", value: "8mil")
        ]), classes: classes, stack: stack, nets: [])
        let root = v.rows[0].reference, named = try #require(v.rows[0].children.first { $0.name == "Default" }).reference
        #expect(root.name == named.name && root.id != named.id && named.kind == .netClass)
        #expect(v.clearanceMatrix.count == 16)
        #expect(Set(v.clearanceMatrix.map { $0.classA.id + "/" + $0.classB.id }).count == 16)
        for cell in v.clearanceMatrix {
            let isNamed = cell.classA == named || cell.classB == named
            #expect(cell.ruleName == (isNamed ? "Named gap" : "All gap"))
            #expect(cell.inherited == !isNamed)
            #expect(cell.gap?.hasPrefix(isNamed ? "8 mil" : "5 mil") == true)
        }
        #expect(try JSONDecoder().decode(PcbConstraintView.self, from: JSONEncoder().encode(v)) == v)
    }

    @Test func filtersKeepAncestorsAndOnlyOverrideBranches() throws {
        let v = view(records)
        let result = v.rows(matching: "cLk")
        #expect(result.count == 1 && result[0].children.map(\.name) == ["Fast"])
        #expect(result[0].children[0].children.map(\.name) == ["CLK"])
        #expect(result[0].children[0].children[0].children.count == 2)
        let overrides = flat(v.overriddenOnly)
        #expect(overrides.contains { $0.name == "A" })
        #expect(!overrides.contains { $0.name == "B" || $0.name == "CLK" || $0.name == "Loose" })
        #expect(v.rows(matching: "absent").isEmpty)
        #expect(v.rows(matching: "Fast")[0].children[0].children.count == 3)
    }

    @Test func columnsUseDecodedValuesProfilesAndRawLayerText() throws {
        var s = stack, profile = PcbLayerStack.ImpedanceProfile(id: "{ABC}")
        profile.name = "50 ohm"
        var differential = PcbLayerStack.ImpedanceProfile(id: "DIFF"); differential.name = "100 ohm"
        s.impedanceProfiles = [profile, differential]
        var width = rule("Profile width", "All", priority: 1)
        width["IMPEDANCEPROFILEDRIVEN"] = "TRUE"; width["IMPEDANCEPROFILEID"] = "abc"; width["MINLIMIT"] = "bad"
        let rules = PcbRules(records: [width,
            ["NAME": "Differential profile", "RULEKIND": "DiffPairsRouting", "PRIORITY": "1", "IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "DIFF"],
            ["NAME": "Layers", "RULEKIND": "RoutingLayers", "TOP LAYER_V5": "TRUE", "BOTTOM LAYER_V5": "FALSE"],
            ["NAME": "Vias", "RULEKIND": "RoutingVias", "WIDTH": "50mil", "HOLEWIDTH": "28mil"],
            ["NAME": "Mask", "RULEKIND": "SolderMaskExpansion", "EXPANSION": "4mil"],
            ["NAME": "Ring", "RULEKIND": "MinimumAnnularRing", "MINIMUMRING": "5mil"]])
        let v = PcbConstraintView(rules: rules, classes: .init(), stack: s, nets: [])
        let root = try #require(v.rows.first)
        #expect(cell(root)?.value("Min") == "—")
        #expect(cell(root, "ImpedanceProfile")?.value("Name") == "50 ohm")
        #expect(root.cells["Haute vitesse:ImpedanceProfile"]?.value("Name") == "100 ohm")
        #expect(cell(root, "RoutingLayers")?.value("Layers") == "BOTTOM LAYER_V5=FALSE, TOP LAYER_V5=TRUE")
        #expect(cell(root, "RoutingVias")?.value("Hole").hasPrefix("28 mil") == true)
        #expect(root.cells["Fabrication:SolderMaskExpansion"]?.value("Expansion").hasPrefix("4 mil") == true)
        #expect(root.cells["Fabrication:MinimumAnnularRing"]?.value("Minimum ring").hasPrefix("5 mil") == true)
        #expect(v.byRule.flatMap(\.rules).first { $0.rule.name == "Profile width" }?.definedIn == "Impedance profile 50 ohm")
        #expect(Set(v.columns.map(\.domain)) == Set(PcbConstraintView.Domain.allCases))
        #expect(try JSONDecoder().decode(PcbConstraintView.self, from: JSONEncoder().encode(v)) == v)
    }

    @Test func coverageIncludesKindsOutsideTheDisplayedColumnsAndMissingValuesStayAbsent() throws {
        let v = view([
            ["NAME": "Topology", "RULEKIND": "RoutingTopology", "PRIORITY": "2", "TOPOLOGY": "Shortest"],
            ["NAME": "Class topology", "RULEKIND": "RoutingTopology", "PRIORITY": "1", "SCOPE1EXPRESSION": "InNetClass('Fast')", "TOPOLOGY": "Starburst"],
            ["NAME": "Unknown layers", "RULEKIND": "RoutingLayers", "PRIORITY": "1", "BOGUS_V5": "TRUE"],
            ["NAME": "Other second scope", "RULEKIND": "Width", "SCOPE1EXPRESSION": "InNet('FREE')", "SCOPE2EXPRESSION": "InComponent('U1')", "PREFEREDWIDTH": "50mil"]])
        #expect(v.coverage.first { $0.row.name == "Fast" && $0.kind == "RoutingTopology" }?.value == .rule("Class topology"))
        #expect(v.coverage.first { $0.row.name == "Power" && $0.kind == "RoutingTopology" }?.value == .inheritedDefault)
        #expect(v.rows[0].cells["Physique:RoutingLayers"]?.value("Layers") == "—")
        #expect(v.rows[0].cells["Physique:Width"] == nil)
        #expect(v.otherScopes.map { $0.rule.name } == ["Other second scope"])
        #expect(!flat(v.rows).contains { $0.name == "FREE" })
    }

    @Test(arguments: ["Width", "DiffPairsRouting"])
    func emptyProfileNameFallsBackToDisplayName(kind: String) throws {
        var s = stack, profile = PcbLayerStack.ImpedanceProfile(id: "ABC")
        profile.name = ""; profile.displayName = "S50"; s.impedanceProfiles = [profile]
        var record = rule("Profile", "All", priority: 1, kind: kind)
        record["IMPEDANCEPROFILEDRIVEN"] = "TRUE"; record["IMPEDANCEPROFILEID"] = "ABC"
        let v = PcbConstraintView(rules: .init(records: [record]), classes: classes, stack: s, nets: [])
        let domain = kind == "Width" ? "Physique:" : "Haute vitesse:"
        #expect(v.rows[0].cells[domain + "ImpedanceProfile"]?.value("Name") == "S50")
        #expect(v.byRule.flatMap(\.rules).first?.definedIn == "Impedance profile S50")
    }

    @Test(arguments: ["Width", "DiffPairsRouting"], ["manual", "false", "missing", "empty"])
    func impedanceCellRequiresProfileDrivenReference(kind: String, state: String) {
        var record = rule("Width", "All", priority: 1, kind: kind)
        if state != "manual" { record["IMPEDANCEPROFILEDRIVEN"] = state == "false" ? "FALSE" : "TRUE" }
        if state != "missing" { record["IMPEDANCEPROFILEID"] = state == "empty" ? "" : "ABC" }
        let v = view([record]), domain = kind == "Width" ? "Physique:" : "Haute vitesse:"
        #expect(v.rows[0].cells[domain + kind] != nil)
        #expect(flat(v.rows).allSatisfy { $0.cells[domain + "ImpedanceProfile"] == nil })
    }

    @Test(arguments: ["Width", "DiffPairsRouting"])
    func impedanceProfileUsesWinningRuleEvenWhenManual(kind: String) throws {
        var s = stack, saved = PcbLayerStack.ImpedanceProfile(id: "ABC")
        saved.name = "50 ohm"; s.impedanceProfiles = [saved]
        var profile = rule("Losing profile", "All", priority: 2, kind: kind)
        profile["IMPEDANCEPROFILEDRIVEN"] = "TRUE"; profile["IMPEDANCEPROFILEID"] = "ABC"
        let v = PcbConstraintView(rules: .init(records: [rule("Manual winner", "All", priority: 1, kind: kind), profile]), classes: classes, stack: s, nets: [])
        let root = try #require(v.rows.first)
        let domain = kind == "Width" ? "Physique:" : "Haute vitesse:"
        #expect(root.cells[domain + kind]?.ruleName == "Manual winner")
        #expect(root.cells[domain + "ImpedanceProfile"] == nil)
    }

    @Test(arguments: ["Width", "DiffPairsRouting"])
    func manualClassOverrideClearsInheritedImpedanceProfile(kind: String) throws {
        var s = stack, saved = PcbLayerStack.ImpedanceProfile(id: "ABC")
        saved.name = "50 ohm"; s.impedanceProfiles = [saved]
        var profile = rule("Default profile", "All", priority: 2, kind: kind)
        profile["IMPEDANCEPROFILEDRIVEN"] = "TRUE"; profile["IMPEDANCEPROFILEID"] = "ABC"
        let v = PcbConstraintView(rules: .init(records: [profile, rule("Manual class", "InNetClass('Fast')", priority: 1, kind: kind)]), classes: classes, stack: s, nets: [])
        let root = try #require(v.rows.first)
        let domain = kind == "Width" ? "Physique:" : "Haute vitesse:"
        #expect(root.cells[domain + "ImpedanceProfile"]?.value("Name") == "50 ohm")
        let fast = try #require(root.children.first { $0.name == "Fast" })
        #expect(fast.cells[domain + kind]?.ruleName == "Manual class")
        #expect(fast.cells[domain + "ImpedanceProfile"] == nil)
        let pair = try #require(fast.children.first { $0.name == "CLK" })
        #expect(pair.cells[domain + "ImpedanceProfile"] == nil)
        let power = try #require(root.children.first { $0.name == "Power" })
        #expect(power.cells[domain + "ImpedanceProfile"]?.value("Name") == "50 ohm")
        #expect(power.cells[domain + "ImpedanceProfile"]?.source == .inherited(from: root.reference))
    }

    @Test func sessionLoadsGeneratedRulesClassesAndPairsWithoutWriting() async throws {
        let folder = Corpus.package.appending(path: ".build/q7c-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0] }
        let file = folder.appending(path: "B.PcbDoc")
        let bytes = Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")),
            ("Nets6/Data", props("|NAME=P") + props("|NAME=N")),
            ("Rules6/Data", [2, 0] + props("|NAME=Width|RULEKIND=Width|PRIORITY=1|SCOPE1EXPRESSION=InNetClass('Fast')|PREFEREDWIDTH=10mil")),
            ("Classes6/Data", props("|NAME=Fast|KIND=0|M0=P|M1=N")),
            ("DifferentialPairs6/Data", props("|NAME=CLK|POSITIVENETNAME=P|NEGATIVENETNAME=N"))]).bytes)
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let result = try await project.constraints(at: file.path)
        #expect(result.rows[0].children[0].name == "Fast" && result.rows[0].children[0].children[0].name == "CLK")
        #expect(cell(result.rows[0].children[0])?.source == .definedHere)
        await project.close()
        let doc = try await PcbDocument(contentsOf: file)
        #expect(try doc.preservingData() == bytes)
        let reopened = try await PcbDocument(data: doc.preservingData())
        let session = DocumentSession(reopened)
        #expect(try await session.constraints() == result)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test(arguments: [Reference.r2.path, "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc"])
    func corpusSmoke(path: String) async throws {
        let file = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Missing constraints corpus: \(file.path)") }
        let doc = try await PcbDocument(contentsOf: file), board = doc.board
        let v = try await DocumentSession(doc).constraints()
        #expect(v.byRule.flatMap(\.rules).count == board.rules.rules.count)
        #expect(v.rows[0].children.filter { $0.kind == .netClass }.count == board.classes.netClasses.filter { !$0.builtIn }.count)
        let size = board.classes.netClasses.filter { !$0.builtIn }.count + 1
        #expect(v.clearanceMatrix.count == size * size)
        for row in flat(v.rows) {
            for cell in row.cells.values {
                #expect(board.rules.rules.contains { $0.index == cell.ruleIndex && $0.name == cell.ruleName && $0.enabled })
            }
        }
        let bytes = try doc.preservingData()
        #expect(bytes == (try Data(contentsOf: file)))
        let reopened = try await PcbDocument(data: bytes)
        #expect(try await DocumentSession(reopened).constraints() == v)
    }
}
