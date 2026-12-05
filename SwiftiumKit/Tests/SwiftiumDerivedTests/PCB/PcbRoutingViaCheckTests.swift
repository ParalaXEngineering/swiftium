import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-run U1: the RoutingVias kind on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
private let mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003)

private func rule(_ name: String, kind: String = "RoutingVias", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// Via limits in mil: the real keys Altium writes (the preferred WIDTH and HOLEWIDTH are written too and never checked).
private func limits(_ minDiameter: String? = nil, _ maxDiameter: String? = nil, minHole: String? = nil, maxHole: String? = nil) -> [String: String] {
    var f = ["WIDTH": "40mil", "HOLEWIDTH": "20mil", "VIASTYLE": "Through Hole", "USEVIATEMPLATES": "FALSE"]
    f["MINWIDTH"] = minDiameter; f["MAXWIDTH"] = maxDiameter; f["MINHOLEWIDTH"] = minHole; f["MAXHOLEWIDTH"] = maxHole
    return f
}

/// A board on `layers` with nets GND and SIG (net class Power: GND) and component U1; `build` adds the vias.
private func board(_ layers: [PcbLayer] = [top, bottom], _ build: (inout Board, NetID, NetID) -> Void) -> Board {
    var b = Board()
    for (i, layer) in layers.enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    _ = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    build(&b, gnd, sig)
    return b
}

/// A through via at `x` mil: `diameter` and `hole` in ticks (a tolerance band is a few ticks off a mil limit).
private func addVia(_ b: inout Board, x: Int64, diameter: Int64, hole: Int64, net: NetID? = nil, removed: UInt32? = 0, layerDiameters: [Int64]? = nil) {
    b.vias.append(Via(header: .init(layer: multi, net: net), x: x * mil, y: 0, diameter: diameter, holeSize: hole, startLayer: top, endLayer: bottom,
                      nativeStackMode: layerDiameters == nil ? nil : 2, removedLands: removed, layerDiameters: layerDiameters))
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func ref(_ v: PcbRuleCheck.Violation) -> PrimitiveRef? { if case .primitive(_, let r) = v.objects.first { r } else { nil } }

@Suite struct PcbRoutingViaCheckTests {
    /// Diameter 25 to 50 mil: 20 is below, 25 and 50 are at the limits (clean), 60 is above. One violation each, in words.
    @Test func diameterLimits() throws {
        let b = board { b, _, _ in for (i, d) in [20, 25, 50, 60].enumerated() { addVia(&b, x: Int64(i) * 100, diameter: Int64(d) * mil, hole: 10 * mil) } }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        #endif
        let r = check(b, rule("Vias", limits("25mil", "50mil", minHole: "10mil", maxHole: "40mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 4 && r.violationCount == 2, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(found[PrimitiveRef(.vias, 1)] == nil && found[PrimitiveRef(.vias, 2)] == nil)
        let low = try #require(found[PrimitiveRef(.vias, 0)]), high = try #require(found[PrimitiveRef(.vias, 3)])
        #expect(low.measured == Double(20 * mil) && low.required == Double(25 * mil) && low.layer == multi && low.location.x == 0)
        #expect(PcbRuleCheck.sentence(low, kind: "RoutingVias") == "Via diameter 20 mil is below the 25 mil minimum")
        // drc-view U3: the broken diameter, across the via's centre along x.
        let c = try #require(low.closest)
        #expect(closestHolds(low) && c.a == ScenePoint(x: Double(-10 * mil), y: 0) && c.b == ScenePoint(x: Double(10 * mil), y: 0), "\(c)")
        #expect(PcbRuleCheck.sentence(high, kind: "RoutingVias") == "Via diameter 60 mil is above the 50 mil maximum")
        #if DEBUG
        #expect(WorkCount.count(.drcVias, b.document) == 4)
        #endif
        // The legacy RULEKIND reads the same.
        #expect(check(b, rule("Old", kind: "RoutingViaStyle", limits("25mil", "50mil")))[0].violationCount == 2)
    }

    /// Hole 10 to 30 mil: 8 is below, 10 and 30 are at the limits, 40 is above; the preferred sizes are not checked.
    @Test func holeLimits() throws {
        let b = board { b, _, _ in for (i, h) in [8, 10, 30, 40].enumerated() { addVia(&b, x: Int64(i) * 100, diameter: 60 * mil, hole: Int64(h) * mil) } }
        let r = check(b, rule("Vias", limits(minHole: "10mil", maxHole: "30mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 4 && r.violationCount == 2, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(found[PrimitiveRef(.vias, 1)] == nil && found[PrimitiveRef(.vias, 2)] == nil)
        #expect(found[PrimitiveRef(.vias, 0)].map { PcbRuleCheck.sentence($0, kind: "RoutingVias") } == "Via hole 8 mil is below the 10 mil minimum")
        #expect(found[PrimitiveRef(.vias, 3)].map { PcbRuleCheck.sentence($0, kind: "RoutingVias") } == "Via hole 40 mil is above the 30 mil maximum")
    }

    /// The 40-tick tolerance: 30 ticks under the minimum is clean, 50 ticks is a violation (diameter and hole alike).
    @Test func tolerance() {
        let b = board { b, _, _ in
            addVia(&b, x: 0, diameter: 25 * mil - 30, hole: 10 * mil); addVia(&b, x: 100, diameter: 25 * mil - 50, hole: 10 * mil)
            addVia(&b, x: 200, diameter: 60 * mil, hole: 30 * mil + 30); addVia(&b, x: 300, diameter: 60 * mil, hole: 30 * mil + 50)
        }
        let r = check(b, rule("Vias", limits("25mil", maxHole: "30mil")))[0]
        #expect(r.objectsTested == 4 && Set(r.violations.compactMap(ref)) == [PrimitiveRef(.vias, 1), PrimitiveRef(.vias, 3)], "\(r)")
    }

    /// One violation per via: the largest deviation of the four comparisons (a 20 mil via, 5 under, with a 40 mil hole, 10 over).
    @Test func worstOfFour() throws {
        let b = board { b, _, _ in addVia(&b, x: 0, diameter: 20 * mil, hole: 40 * mil) }
        let r = check(b, rule("Vias", limits("25mil", "50mil", minHole: "10mil", maxHole: "30mil")))[0]
        #expect(r.violationCount == 1 && r.objectsTested == 1, "\(r)")
        #expect(r.violations.first.map { PcbRuleCheck.sentence($0, kind: "RoutingVias") } == "Via hole 40 mil is above the 30 mil maximum")
    }

    /// A via's land on each layer: the smallest against the minimum (here Mid-Layer 1, 12 mil), a removed inner land is left out.
    @Test func perLayerLands() {
        let diameters = (0..<32).map { $0 == 1 ? 12 * mil : 30 * mil }
        for (removed, count) in [(UInt32(0), 1), (UInt32(1 << 1), 0)] {
            let b = board([top, mid1, mid2, bottom]) { b, _, _ in addVia(&b, x: 0, diameter: 30 * mil, hole: 8 * mil, removed: removed, layerDiameters: diameters) }
            let r = check(b, rule("Vias", limits("20mil")))[0]
            #expect(r.violationCount == count && (count == 0 || r.violations.first?.measured == Double(12 * mil)), "\(r)")
        }
    }

    /// The first rule by priority whose scope matches a via governs it: InNet, InNetClass and InComponent before All.
    @Test func scopes() {
        let b = board { b, gnd, sig in addVia(&b, x: 0, diameter: 20 * mil, hole: 8 * mil, net: gnd); addVia(&b, x: 100, diameter: 20 * mil, hole: 8 * mil, net: sig) }
        for scope in ["InNet('GND')", "InNetClass('Power')", "InComponent('U1')", "InNet('SIG')"] {
            let r = check(b, rule("Strict", priority: 1, scope1: scope, limits("25mil")), rule("Loose", priority: 2, limits("10mil")))
            // InComponent matches no via (no via belongs to U1): Strict tests none, Loose both.
            let strict = scope.hasPrefix("InComponent") ? 0 : 1
            #expect(r[0].objectsTested == strict && r[0].violationCount == strict && r[1].objectsTested == 2 - strict && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(strict == 0 || r[0].violations.first.flatMap(ref)?.slot == (scope == "InNet('SIG')" ? 1 : 0), "\(scope)")
        }
    }

    /// A refused rule (unreadable or negative limit, minimum above maximum, no limit at all) is not checked and shadows the rules
    /// below it; a preferred size above the maximum is no refusal; template mode still checks the limits, partly.
    @Test func refusalsAndTemplates() {
        let b = board { b, _, _ in addVia(&b, x: 0, diameter: 20 * mil, hole: 8 * mil) }
        let cases: [(String, [String: String], String)] = [
            ("MINWIDTH above MAXWIDTH", limits("50mil", "25mil"), "MINWIDTH is above MAXWIDTH"),
            ("MINHOLEWIDTH above MAXHOLEWIDTH", limits(minHole: "30mil", maxHole: "10mil"), "MINHOLEWIDTH is above MAXHOLEWIDTH"),
            ("negative", limits("-5mil"), "MINWIDTH is unreadable or negative"),
            ("unreadable", limits(maxHole: "wide"), "MAXHOLEWIDTH is unreadable or negative"),
            ("no limit", limits(), "no readable MINWIDTH, MAXWIDTH, MINHOLEWIDTH or MAXHOLEWIDTH"),
        ]
        for (label, fields, reason) in cases {
            let r = check(b, rule("Bad", priority: 1, fields), rule("Next", priority: 2, limits("25mil")))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].violationCount == 0, "\(label): \(r[0])")
            guard case .partial(let why) = r[1].status else { Issue.record("\(label): shadowed rule is \(r[1].status)"); continue }
            #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(label): \(r[1])")
        }
        // Preferred diameter 40 mil above a 30 mil maximum: still checked.
        #expect(check(b, rule("Vias", limits("25mil", "30mil")))[0].status == .checked)
        var templates = limits("25mil")
        templates["USEVIATEMPLATES"] = "TRUE"
        let t = check(b, rule("Tpl", templates))[0]
        #expect(t.status == .partial(reason: "via templates are not compared") && t.violationCount == 1 && t.objectsTested == 1, "\(t)")
    }

    /// A saved waiver naming the via waives it; keep-out vias and vias without a hole are not tested.
    @Test func waiversAndSkipped() {
        var b = board { b, _, _ in
            addVia(&b, x: 0, diameter: 20 * mil, hole: 8 * mil); addVia(&b, x: 100, diameter: 20 * mil, hole: 8 * mil); addVia(&b, x: 200, diameter: 20 * mil, hole: 0)
        }
        let v = rule("Vias", limits("25mil"))
        #expect(check(b, v)[0].violationCount == 2 && check(b, v)[0].objectsTested == 2)
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Via", index: 1)])]
        let r = check(b, v)[0]
        #expect(r.status == .checked && r.violationCount == 1 && r.violations.first.flatMap(ref) == PrimitiveRef(.vias, 0), "\(r)")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKinds() {
        #expect(PcbRuleCheck.unary("RoutingVias") && PcbRuleCheck.unary("RoutingViaStyle") && PcbRuleCheck.unary("routingvias"))
    }

    /// Live: moving, resizing, removing and appending vias keeps the advanced state equal to a fresh run (violations and objects
    /// tested), and `preview` equals the entries `advanced` adds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Clr", kind: "Clearance", ["GAP": "10mil"]), rule("Vias", limits("25mil", "50mil", minHole: "6mil", maxHole: "10mil"))]
        let (board, a, b) = connectedBoard()
        var state = fresh(board, rules)
        #expect(state.report().results[1].objectsTested == 1 && state.report().results[1].violationCount == 1, "\(state.report().results[1])")
        var big = via(100, 0, net: a); big.diameter = 30 * mil
        var wide = via(100, 0, net: a); wide.diameter = 60 * mil; wide.holeSize = 12 * mil
        let steps: [(String, BoardDelta)] = [
            ("move the via", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(500, 500, net: a))])),
            ("widen the via", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(big)])),
            ("too wide and holed", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(wide)])),
            ("append two vias", BoardDelta(added: [.init(.via(via(600, 600, net: b))), .init(.via(big))])),
            ("remove the first via", BoardDelta(removed: [PrimitiveRef(.vias, 0)])),
        ]
        var current = board
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let added = advanced.violations.filter { before[$0.key] != $0.value && $0.key.rule == 1 }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.filter { $0.key.rule == 1 }.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
        #expect(state.violations.keys.contains { $0.rule == 1 }, "\(state.violations.keys)")
    }

    /// Corpus smoke: the largest binary PcbDoc with a RoutingVias rule runs without a crash; the counts are printed, never asserted.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        for url in files.prefix(3) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && ["RoutingVias", "RoutingViaStyle"].contains($0.kind) }
            guard !rules.isEmpty else { continue }
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("routing vias \(url.lastPathComponent): " + report.results.map { "\($0.rule) \($0.status): \($0.objectsTested) tested, \($0.violationCount) violations" }.joined(separator: "; "))
            for (r, result) in zip(rules, report.results) {
                print("  \(r.name): \(r.native.filter { $0.key.contains("WIDTH") }.map { "\($0.key)=\($0.value)" }); first: \(result.violations.first.map { PcbRuleCheck.sentence($0, kind: result.kind) } ?? "none")")
            }
            return
        }
        try Test.cancel("no binary PcbDoc with a RoutingVias rule under \(Corpus.root.path)")
    }

    /// TI PROC181E1: its one RoutingVias rule is Altium's untouched new-board default (MINWIDTH = MAXWIDTH 50 mil,
    /// MINHOLEWIDTH = MAXHOLEWIDTH 28 mil), off in its Rules To Check. Forced, every via (18 mil lands) breaks it.
    @Test func tiDefaultRuleFlagsEveryVia() async throws {
        guard let url = Corpus.files(keys: []).first(where: { $0.lastPathComponent == "PROC181E1-1_BRD_11_3.pcbdoc" }) else {
            try Test.cancel("PROC181E1-1_BRD_11_3.pcbdoc not under \(Corpus.root.path)")
        }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && $0.kind == "RoutingVias" }
        try #require(rules.count == 1)
        #expect(["MINWIDTH", "MAXWIDTH", "MINHOLEWIDTH", "MAXHOLEWIDTH"].map { PcbRuleCheck.value(rules[0], $0) } == ["50mil", "50mil", "28mil", "28mil"])
        let r = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results[0]
        #expect(r.objectsTested == 3267 && r.violationCount == 3267, "\(r.objectsTested) tested, \(r.violationCount) violations")
        #expect(r.violations.first.map { PcbRuleCheck.sentence($0, kind: r.kind) } == "Via diameter 18 mil is below the 50 mil minimum")
    }
}
