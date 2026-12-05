import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// drc-planes U1: the PlaneClearance kind on generated boards, rules from the real Rules6 keys (Power Plane
// Clearance: CLEARANCE, coord text).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), mid1 = PcbLayer(0x0100_0002), plane = PcbLayer(0x0101_0001), bottom = PcbLayer(0x0100_FFFF)
private let multi = PcbLayer(0x0103_000F)

private func rule(_ name: String, kind: String = "PlaneClearance", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private func clearance(_ value: String) -> [String: String] { ["CLEARANCE": value, "NETSCOPE": "DifferentNets", "LAYERKIND": "SameLayer"] }

/// Top, Mid-Layer 1, Internal Plane 1 (`planeNet`), Bottom; nets GND and VCC (net class Power: VCC), component U1.
/// `split`: split regions GND on x 0..990 mil and VCC on x 995..2000 mil (y -500..500; the saved regions are inset from the split
/// line); `nested`: a VCC region on x 200..450, y -200..200 inside the GND region, saved first. `build` adds the holes.
private func board(planeNet: String = "(Multiple Nets)", split: Bool = true, nested: Bool = false, _ build: (inout Board, NetID, NetID, ComponentID) -> Void) -> Board {
    var b = Board()
    for (i, layer) in [top, mid1, plane, bottom].enumerated() {
        b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i, planeNetName: layer == plane ? planeNet : nil))
    }
    let gnd = b.nets.append(Net(name: "GND")), vcc = b.nets.append(Net(name: "VCC"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["VCC"])]
    b.classes = classes
    func region(_ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64, _ net: NetID?) {
        let outline = b.shapeOutlines.append([ShapeVertex(x: x0 * mil, y: y0 * mil), .init(x: x1 * mil, y: y0 * mil), .init(x: x1 * mil, y: y1 * mil), .init(x: x0 * mil, y: y1 * mil)])
        _ = b.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
    }
    if nested { region(200, -200, 450, 200, vcc) }
    if split { region(0, -500, 990, 500, gnd); region(995, -500, 2000, 500, vcc) }
    build(&b, gnd, vcc, u1)
    return b
}

/// An 8 mil hole through via at (`x`, `y`) mil (x in tenths of a mil: 10_040 is 1004 mil).
private func via(tenths x: Int64, y: Int64 = 0, net: NetID?, end: PcbLayer = bottom) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil / 10, y: y * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: end)
}

/// An 8 mil hole through-hole pad.
private func thPad(_ x: Int64, _ y: Int64, net: NetID?, plated: Bool = true, component: ComponentID? = nil) -> Pad {
    let round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: multi, net: net, component: component), designator: "1", x: x * mil, y: y * mil, top: round, middle: round, bottom: round,
               holeSize: 8 * mil, rotation: 0, plated: plated, stackMode: 0)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func ref(_ v: PcbRuleCheck.Violation) -> PrimitiveRef? { if case .primitive(_, let r) = v.objects.first { r } else { nil } }

@Suite struct PcbPlaneCheckTests {
    /// A VCC via joined to the VCC region: its hole edge 6 mil from the GND region is one violation under a 10 mil rule; exactly
    /// 10 mil and 14 mil are clean.
    @Test func splitGap() throws {
        // Hole edge at x - 4 mil; the GND region ends at 990 mil.
        let near = board { b, _, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc)) }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(near.document)
        defer { WorkCount.untrack(near.document) }
        #endif
        let r = check(near, rule("Plane", clearance("10mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(ref(v) == PrimitiveRef(.vias, 0) && v.layer == plane && v.key.layer == plane, "\(v)")
        #expect(abs(v.measured - Double(6 * mil)) < 1 && v.required == Double(10 * mil), "\(v)")
        #expect(abs(v.location.x - Double(996 * mil)) <= 1 && abs(v.location.y) <= 1, "\(v.location)")
        // drc-view U3: the hole's edge (x 996 mil) to the GND region's (990 mil), on y 0.
        let c = try #require(v.closest)
        #expect(closestHolds(v) && abs(c.a.x - Double(996 * mil)) <= 1 && abs(c.b.x - Double(990 * mil)) <= 1 && abs(c.a.y) <= 1 && abs(c.b.y) <= 1, "\(c)")
        #expect(v.bounds == SceneBounds(minX: Double(996 * mil), minY: Double(-4 * mil), maxX: Double(1004 * mil), maxY: Double(4 * mil)), "\(v.bounds)")
        #expect(PcbRuleCheck.sentence(v, kind: "PlaneClearance") == "Hole is 6 mil from GND plane copper on Internal Plane 1, below the 10 mil plane clearance")
        #if DEBUG
        #expect(WorkCount.count(.drcPlaneHoles, near.document) == 1)
        #endif
        for x: Int64 in [10_040, 10_080] {
            let clean = check(board { b, _, vcc, _ in b.vias.append(via(tenths: x, net: vcc)) }, rule("Plane", clearance("10mil")))[0]
            #expect(clean.status == .checked && clean.objectsTested == 1 && clean.violationCount == 0, "\(x): \(clean)")
        }
        // The legacy RULEKIND reads the same.
        #expect(check(near, rule("Old", kind: "PowerPlaneClearance", clearance("10mil")))[0].violationCount == 1)
    }

    /// A no-net region is copper too: "no-net plane copper".
    @Test func noNetRegion() throws {
        var b = board(split: false) { _, _, _, _ in }
        let outline = b.shapeOutlines.append([ShapeVertex(x: 0, y: -500 * mil), .init(x: 990 * mil, y: -500 * mil), .init(x: 990 * mil, y: 500 * mil), .init(x: 0, y: 500 * mil)])
        _ = b.polygons.append(.init(layer: plane, net: nil, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
        let vccOutline = b.shapeOutlines.append([ShapeVertex(x: 995 * mil, y: -500 * mil), .init(x: 2000 * mil, y: -500 * mil), .init(x: 2000 * mil, y: 500 * mil), .init(x: 995 * mil, y: 500 * mil)])
        _ = b.polygons.append(.init(layer: plane, net: NetID(b.document, 1), name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: vccOutline))
        b.vias.append(via(tenths: 10_000, net: NetID(b.document, 1)))
        let v = try #require(check(b, rule("Plane", clearance("10mil")))[0].violations.first)
        #expect(PcbRuleCheck.sentence(v, kind: "PlaneClearance") == "Hole is 6 mil from no-net plane copper on Internal Plane 1, below the 10 mil plane clearance")
    }

    /// Holes the artwork flashes (another net than the region, unplated) are tested and never fail.
    @Test func floatingHoleIsTested() {
        let b = board { b, gnd, vcc, _ in
            b.vias.append(via(tenths: 9_840, net: vcc))  // a VCC via in the GND region, 2 mil from its edge
            b.pads.append(thPad(985, 200, net: gnd, plated: false))  // an unplated GND pad in the GND region, 1 mil from the VCC region's split line
            b.pads.append(thPad(998, -200, net: gnd, plated: false))  // an unplated pad in the VCC region
        }
        let r = check(b, rule("Plane", clearance("10mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 3 && r.violationCount == 0, "\(r)")
    }

    /// A VCC region nested in the GND region: a VCC via inside it, 6 mil from its outline, is too close to the GND copper around
    /// it (the ancestor case); 12 mil is clean.
    @Test func nestedOwner() throws {
        let near = board(nested: true) { b, _, vcc, _ in b.vias.append(via(tenths: 4_400, net: vcc)) }
        let r = check(near, rule("Plane", clearance("10mil")))[0]
        #expect(r.objectsTested == 1 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(abs(v.measured - Double(6 * mil)) < 1 && abs(v.location.x - Double(444 * mil)) <= 1, "\(v)")
        #expect(PcbRuleCheck.sentence(v, kind: "PlaneClearance") == "Hole is 6 mil from GND plane copper on Internal Plane 1, below the 10 mil plane clearance")
        let clean = check(board(nested: true) { b, _, vcc, _ in b.vias.append(via(tenths: 4_340, net: vcc)) }, rule("Plane", clearance("10mil")))[0]
        #expect(clean.objectsTested == 1 && clean.violationCount == 0, "\(clean)")
    }

    /// A blind via whose span misses the plane is not tested; a single-net plane without splits never fails.
    @Test func spanAndPlanes() {
        let blind = board { b, _, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc, end: mid1)) }
        let r = check(blind, rule("Plane", clearance("10mil")))[0]
        #expect(r.objectsTested == 0 && r.violationCount == 0, "\(r)")
        let single = board(planeNet: "GND", split: false) { b, gnd, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc)); b.vias.append(via(tenths: 10_100, net: gnd)) }
        let s = check(single, rule("Plane", clearance("10mil")))[0]
        #expect(s.status == .checked && s.objectsTested == 2 && s.violationCount == 0, "\(s)")
    }

    /// A NoConnect PlaneConnect barrel is not joined: no violation, still tested.
    @Test func noConnect() {
        var b = board { b, _, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc)) }
        b.planeRules = [.init(style: "NoConnect")]
        let r = check(b, rule("Plane", clearance("10mil")))[0]
        #expect(r.objectsTested == 1 && r.violationCount == 0, "\(r)")
    }

    /// The first rule by priority whose scope matches the hole governs it: a 20 mil InNet, InNetClass or InComponent rule before
    /// a 10 mil All; the holes at 14 mil fail only under the 20 mil rule; a scope matching nothing leaves All.
    @Test func scopes() {
        let b = board { b, _, vcc, u1 in b.vias.append(via(tenths: 10_080, net: vcc)); b.pads.append(thPad(1008, 200, net: vcc, component: u1)) }
        for (scope, strict) in [("InNet('VCC')", 2), ("InNetClass('Power')", 2), ("InComponent('U1')", 1), ("InNet('GND')", 0)] {
            let r = check(b, rule("Strict", priority: 1, scope1: scope, clearance("20mil")), rule("Loose", priority: 2, clearance("10mil")))
            #expect(r[0].objectsTested == strict && r[0].violationCount == strict && r[1].objectsTested == 2 - strict && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(strict != 1 || r[0].violations.first.flatMap(ref) == PrimitiveRef(.pads, 0), "\(scope)")
        }
    }

    /// CLEARANCE missing, negative or unreadable: not checked, and the rules below are partial (shadowed).
    @Test func refusals() {
        let b = board { b, _, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc)) }
        let cases: [(String, [String: String], String)] = [
            ("missing", ["NETSCOPE": "DifferentNets"], "no saved CLEARANCE"),
            ("negative", clearance("-5mil"), "CLEARANCE is unreadable or negative"),
            ("unreadable", clearance("wide"), "CLEARANCE is unreadable or negative"),
        ]
        for (label, fields, reason) in cases {
            let r = check(b, rule("Bad", priority: 1, fields), rule("Next", priority: 2, clearance("10mil")))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].violationCount == 0, "\(label): \(r[0])")
            guard case .partial(let why) = r[1].status else { Issue.record("\(label): shadowed rule is \(r[1].status)"); continue }
            #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(label): \(r[1])")
        }
    }

    /// A saved waiver naming the via waives it.
    @Test func waiver() {
        var b = board { b, _, vcc, _ in b.vias.append(via(tenths: 10_000, net: vcc)); b.vias.append(via(tenths: 10_000, y: 100, net: vcc)) }
        #expect(check(b, rule("Plane", clearance("10mil")))[0].violationCount == 2)
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Via", index: 1)])]
        let r = check(b, rule("Plane", clearance("10mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 1 && r.violations.first.flatMap(ref) == PrimitiveRef(.vias, 0), "\(r)")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("PlaneClearance") && PcbRuleCheck.unary("PowerPlaneClearance") && PcbRuleCheck.unary("planeclearance"))
    }

    /// Live: moving the via toward and away from the GND region, adding and removing vias keeps the advanced state equal to a
    /// fresh run (keys, measured, objects tested), and `preview` equals the entries `advanced` adds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Plane", clearance("10mil"))]
        var vcc: NetID!, gnd: NetID!
        let board = board { b, g, v, _ in gnd = g; vcc = v; b.vias.append(via(tenths: 10_080, net: v)) }
        var state = fresh(board, rules)
        #expect(state.report().results[0].objectsTested == 1 && state.violations.isEmpty)
        let steps: [(String, BoardDelta, Int)] = [
            ("toward the edge", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(tenths: 10_020, net: vcc))]), 1),
            ("away from it", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(tenths: 10_200, net: vcc))]), 0),
            ("add a near VCC via and a GND via", BoardDelta(added: [.init(.via(via(tenths: 10_000, y: 100, net: vcc))), .init(.via(via(tenths: 9_860, y: 100, net: gnd)))]), 2),
            ("back toward the edge", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(tenths: 10_000, net: vcc))]), 3),
            ("remove the first via", BoardDelta(removed: [PrimitiveRef(.vias, 0)]), 2),
        ]
        var current = board
        for (label, delta, count) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.violations.count == count, "\(label): \(advanced.violations.keys)")
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
    }

    /// Corpus smoke: binary PcbDocs with split planes and a PlaneClearance rule run without a crash; counts printed, never asserted.
    @Test func corpusSmoke() async throws {
        let wanted = ["edp_adapter_dvt1", "einsy_rambo", "utca_mch_pcb3"]
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" && wanted.contains(where: $0.lastPathComponent.lowercased().contains) }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
        var ran = 0
        for url in files {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.planeClearanceKinds.contains($0.kind) }
            guard !rules.isEmpty else { continue }
            ran += 1
            let start = Date()
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("plane clearance \(url.lastPathComponent) (\(Int(Date().timeIntervalSince(start) * 1000)) ms): " + report.results.map { "\($0.rule) \($0.status): \($0.objectsTested) tested, \($0.violationCount) violations" }.joined(separator: "; "))
            print("  first: \(report.results.lazy.compactMap { r in r.violations.first.map { PcbRuleCheck.sentence($0, kind: r.kind) } }.first ?? "none")")
        }
        if ran == 0 { try Test.cancel("no split-plane PcbDoc with a PlaneClearance rule under \(Corpus.root.path)") }
    }
}
