import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 rules U3: LayerPairs (`ENFORCE`) and RoutingLayers
// (`TOP LAYER_V5`, `MID LAYER <n>_V5`, `BOTTOM LAYER_V5`) on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003), bottom = PcbLayer(0x0100_FFFF)
private let multi = PcbLayer(0x0103_000F)

private func rule(_ name: String, kind: String, priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A LayerPairs rule as Altium saves it (`ENFORCE=TRUE`); nil leaves the key out.
private func pairs(_ name: String = "LayerPairs", priority: Int = 1, scope1: String = "All", enforce: String? = "TRUE") -> PcbRules.Rule {
    var fields = ["NAME": name]
    fields["ENFORCE"] = enforce
    return rule(name, kind: "LayerPairs", priority: priority, scope1: scope1, fields)
}

/// A RoutingLayers rule: every V5 key TRUE (as Altium writes a new rule) except the layers in `off` (FALSE); `extra` keys after.
private func routing(_ name: String = "RoutingLayers", priority: Int = 1, scope1: String = "All", off: [String] = [], _ extra: [String: String] = [:]) -> PcbRules.Rule {
    var fields: [String: String] = ["NAME": name]
    for layer in ["TOP LAYER"] + (1...30).map({ "MID LAYER \($0)" }) + ["BOTTOM LAYER"] { fields[layer + "_V5"] = off.contains(layer) ? "FALSE" : "TRUE" }
    fields.merge(extra) { $1 }
    return rule(name, kind: "RoutingLayers", priority: priority, scope1: scope1, fields)
}

/// A four-copper board (Top, Mid-Layer 1, Mid-Layer 2, Bottom; saved drill pairs Top-Bottom and Top-Mid-Layer 1) with nets GND and
/// SIG (net class Power: GND) and component U1; `build` adds the objects.
private func board(pairs saved: [String] = ["TOP - BOTTOM", "TOP - MID1"], _ build: (inout Board, NetID, NetID) -> Void) -> Board {
    var b = Board()
    let copper = [(top, "Top Layer"), (mid1, "Mid-Layer 1"), (mid2, "Mid-Layer 2"), (bottom, "Bottom Layer")]
    for (i, (layer, name)) in copper.enumerated() { b.layers.append(BoardLayer(layer: layer, name: name, stackPosition: i)) }
    b.layerStack = PcbLayerStack(source: "V9_STACK_LAYER", layers: copper.enumerated().map { i, c in
        .init(row: i, name: c.1, layerID: c.0.rawValue, kind: .signal, material: nil, thicknessTicks: nil, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: [])
    }, drillPairs: saved, raw: [], issues: [])
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    _ = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    build(&b, gnd, sig)
    return b
}

/// A via at `x` mil from `start` to `end`.
private func via(_ x: Int64, _ start: PcbLayer, _ end: PcbLayer, net: NetID? = nil) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: start, endLayer: end)
}

/// A 100 mil track at `x` mil on `layer`.
private func wire(_ x: Int64, _ layer: PcbLayer, net: NetID? = nil, header: PrimitiveHeader? = nil) -> Track {
    Track(header: header ?? .init(layer: layer, net: net), startX: x * mil, startY: 500 * mil, endX: (x + 100) * mil, endY: 500 * mil, width: 5 * mil)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func ref(_ v: PcbRuleCheck.Violation) -> PrimitiveRef? { if case .primitive(_, let r) = v.objects.first { r } else { nil } }

@Suite struct PcbLayerRuleCheckTests {
    /// ENFORCE TRUE: a blind (Mid-Layer 2 to Bottom) and a buried (Mid-Layer 1 to Mid-Layer 2) via on no saved pair are one violation
    /// each; a blind via on a saved pair and a through via are clean.
    @Test func drillPairs() throws {
        let b = board { b, _, _ in
            b.vias.append(via(0, top, mid1)); b.vias.append(via(100, mid1, mid2)); b.vias.append(via(200, top, bottom)); b.vias.append(via(300, mid2, bottom))
        }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        #endif
        let r = check(b, pairs())[0]
        #expect(r.status == .checked && r.objectsTested == 4 && r.violationCount == 2, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(Set(found.keys) == [PrimitiveRef(.vias, 1), PrimitiveRef(.vias, 3)])
        let buried = try #require(found[PrimitiveRef(.vias, 1)])
        #expect(buried.key == .init(rule: 0, layer: multi, PrimitiveRef(.vias, 1)) && buried.layer == multi && buried.measured == 0 && buried.required == 0)
        #expect(buried.location.x == Double(100 * mil) && buried.location.y == 0)
        #expect(PcbRuleCheck.sentence(buried, kind: "LayerPairs") == "Via from Mid-Layer 1 to Mid-Layer 2 uses no defined drill pair")
        #expect(found[PrimitiveRef(.vias, 3)].map { PcbRuleCheck.sentence($0, kind: "LayerPairs") } == "Via from Mid-Layer 2 to Bottom Layer uses no defined drill pair")
        #if DEBUG
        #expect(WorkCount.count(.drcLayers, b.document) == 4)
        #endif
        // A pair saved bottom-up covers the span either way round.
        #expect(check(board(pairs: ["MID2 - MID1"]) { b, _, _ in b.vias.append(via(0, mid1, mid2)) }, pairs())[0].violationCount == 0)
    }

    /// ENFORCE: FALSE (any case) clean and still tested, absent = TRUE, anything else refused and shadowing.
    @Test func enforceKey() {
        let b = board { b, _, _ in b.vias.append(via(0, mid1, mid2)); b.vias.append(via(100, top, bottom)) }
        for value in ["FALSE", "false"] {
            let r = check(b, pairs(enforce: value))[0]
            #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 0, "\(value): \(r)")
        }
        #expect(check(b, pairs(enforce: nil))[0].violationCount == 1)
        #expect(check(b, pairs(enforce: "true"))[0].violationCount == 1)
        let r = check(b, pairs("Bad", enforce: "MAYBE"), pairs("Next", priority: 2))
        #expect(r[0].status == .notChecked(reason: "ENFORCE MAYBE is unreadable") && r[0].violationCount == 0, "\(r[0])")
        guard case .partial(let why) = r[1].status else { Issue.record("shadowed rule is \(r[1].status)"); return }
        #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1])")
    }

    /// A via whose span end is not a copper row of the stack is not tested: the rule is partial with the count, never a clean zero;
    /// ENFORCE FALSE reads no span.
    @Test func unreadableSpan() {
        let b = board { b, _, _ in b.vias.append(via(0, top, PcbLayer(0x0100_0006))); b.vias.append(via(100, mid1, mid2)) }
        let r = check(b, pairs())[0]
        #expect(r.status == .partial(reason: "1 vias are not checked: a span end is not a copper layer of the layer stack") && r.objectsTested == 1 && r.violationCount == 1, "\(r)")
        #expect(check(b, pairs(enforce: "FALSE"))[0].status == .checked)
    }

    /// A track or arc on a layer whose key is FALSE is one violation; on a TRUE layer, an absent key's layer and an old unsuffixed
    /// `Automatic` key's layer it is clean; a layer's V5 key wins over its old key.
    @Test func routingLayers() throws {
        let b = board { b, _, _ in
            b.tracks.append(wire(0, top)); b.tracks.append(wire(200, mid1)); b.tracks.append(wire(400, mid2)); b.tracks.append(wire(600, bottom))
            b.arcs.append(Arc(header: .init(layer: mid1), centerX: 0, centerY: 0, radius: 50 * mil, startAngle: 0, endAngle: 90, width: 5 * mil))
        }
        #if DEBUG
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        #endif
        var r = check(b, routing(off: ["MID LAYER 1", "BOTTOM LAYER"]))[0]
        #expect(r.status == .checked && r.objectsTested == 5 && r.violationCount == 3, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(Set(found.keys) == [PrimitiveRef(.tracks, 1), PrimitiveRef(.tracks, 3), PrimitiveRef(.arcs, 0)])
        let track = try #require(found[PrimitiveRef(.tracks, 1)]), arc = try #require(found[PrimitiveRef(.arcs, 0)])
        #expect(track.key == .init(rule: 0, layer: mid1, PrimitiveRef(.tracks, 1)) && track.layer == mid1 && track.measured == 0 && track.required == 0)
        #expect(track.location.x == Double(250 * mil) && track.location.y == Double(500 * mil))
        #expect(PcbRuleCheck.sentence(track, kind: "RoutingLayers") == "Track on Mid-Layer 1 is on a layer this rule does not allow for routing")
        #expect(PcbRuleCheck.sentence(arc, kind: "RoutingLayers") == "Arc on Mid-Layer 1 is on a layer this rule does not allow for routing")
        #expect(abs(arc.location.x - 50 * Double(mil) * cos(.pi / 4)) < 1 && abs(arc.location.y - 50 * Double(mil) * sin(.pi / 4)) < 1)
        #if DEBUG
        #expect(WorkCount.count(.drcLayers, b.document) == 5)
        #endif
        // An absent key allows routing: only BOTTOM LAYER_V5=FALSE saved.
        r = check(b, rule("Sparse", kind: "RoutingLayers", ["BOTTOM LAYER_V5": "FALSE"]))[0]
        #expect(r.objectsTested == 5 && r.violations.compactMap(ref) == [PrimitiveRef(.tracks, 3)], "\(r)")
        // The old keys: `Automatic` allows; a layer's V5 key wins over its old key.
        r = check(b, rule("Old", kind: "RoutingLayers", ["MID LAYER 1": "Automatic", "BOTTOM LAYER": "Automatic", "BOTTOM LAYER_V5": "FALSE"]))[0]
        #expect(r.status == .checked && r.violations.compactMap(ref) == [PrimitiveRef(.tracks, 3)], "\(r)")
    }

    /// Not routing: a pour piece, a component's track, a keep-out track; vias are not governed by RoutingLayers.
    @Test func routingNotGoverned() {
        let b = board { b, gnd, _ in
            let pour = b.polygons.append(Polygon(layer: mid1, net: gnd, name: "", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
            let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
            b.tracks.append(wire(0, mid1, header: .init(layer: mid1, net: gnd, polygon: pour)))
            b.tracks.append(wire(200, mid1, header: .init(layer: mid1, component: u2)))
            b.tracks.append(wire(400, mid1, header: .init(layer: mid1, flags: 0x020C)))
            b.tracks.append(wire(600, mid1))
            b.vias.append(via(0, mid1, mid2))
        }
        let r = check(b, routing(off: ["MID LAYER 1"]))[0]
        #expect(r.objectsTested == 1 && r.violations.compactMap(ref) == [PrimitiveRef(.tracks, 3)], "\(r)")
    }

    /// Unreadable per-layer values refuse the rule and shadow the lower ones.
    @Test func routingRefusals() {
        let b = board { b, _, _ in b.tracks.append(wire(0, mid1)) }
        let r = check(b, routing("Bad", ["MID LAYER 1_V5": "MAYBE"]), routing("Next", priority: 2, off: ["MID LAYER 1"]))
        #expect(r[0].status == .notChecked(reason: "MID LAYER 1_V5 MAYBE is unreadable") && r[0].violationCount == 0, "\(r[0])")
        guard case .partial(let why) = r[1].status else { Issue.record("shadowed rule is \(r[1].status)"); return }
        #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1])")
    }

    /// The first rule by priority whose scope matches the object governs it: InNet and InNetClass at priority 1 before All decide
    /// both ways (the scoped rule strict and All lenient, then the reverse), for both kinds.
    @Test func scopes() {
        let b = board { b, gnd, sig in
            b.vias.append(via(0, mid1, mid2, net: gnd)); b.vias.append(via(100, mid1, mid2, net: sig))
            b.tracks.append(wire(0, mid1, net: gnd)); b.tracks.append(wire(200, mid1, net: sig))
        }
        for scope in ["InNet('GND')", "InNetClass('Power')"] {
            for strict in [true, false] {
                let p = check(b, pairs("P1", priority: 1, scope1: scope, enforce: strict ? "TRUE" : "FALSE"), pairs("P2", priority: 2, enforce: strict ? "FALSE" : "TRUE"))
                #expect(p[0].objectsTested == 1 && p[1].objectsTested == 1, "\(scope) \(strict): \(p)")
                #expect((strict ? p[0] : p[1]).violations.compactMap(ref) == [PrimitiveRef(.vias, strict ? 0 : 1)] && (strict ? p[1] : p[0]).violationCount == 0, "\(scope) \(strict): \(p)")
                let off = ["MID LAYER 1"]
                let t = check(b, routing("R1", priority: 1, scope1: scope, off: strict ? off : []), routing("R2", priority: 2, off: strict ? [] : off))
                #expect(t[0].objectsTested == 1 && t[1].objectsTested == 1, "\(scope) \(strict): \(t)")
                #expect((strict ? t[0] : t[1]).violations.compactMap(ref) == [PrimitiveRef(.tracks, strict ? 0 : 1)] && (strict ? t[1] : t[0]).violationCount == 0, "\(scope) \(strict): \(t)")
            }
        }
    }

    /// A saved waiver naming the object waives it (both kinds).
    @Test func waivers() {
        var b = board { b, _, _ in b.vias.append(via(0, mid1, mid2)); b.vias.append(via(100, mid1, mid2)); b.tracks.append(wire(0, mid1)); b.tracks.append(wire(200, mid1)) }
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Via", index: 1)]), PCBWaivedViolation(rule: 2, objects: [.init(kind: "Track", index: 0)])]
        let r = check(b, pairs(), routing(priority: 2, off: ["MID LAYER 1"]))
        #expect(r[0].status == .checked && r[0].objectsTested == 2 && r[0].violations.compactMap(ref) == [PrimitiveRef(.vias, 0)], "\(r[0])")
        #expect(r[1].status == .checked && r[1].objectsTested == 2 && r[1].violations.compactMap(ref) == [PrimitiveRef(.tracks, 1)], "\(r[1])")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKinds() {
        #expect(PcbRuleCheck.unary("LayerPairs") && PcbRuleCheck.unary("layerpairs") && PcbRuleCheck.unary("RoutingLayers") && PcbRuleCheck.unary("routinglayers"))
    }

    /// Live: a track moved to a forbidden layer and back, a via span changed to an uncovered pair, a violating track and via removed
    /// keep the advanced state equal to a fresh run (violations, objects tested); every preview entry is the fresh run's and every
    /// entry the advance adds is previewed. A drill-pair change rebuilds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Clr", kind: "Clearance", ["GAP": "1mil"]), pairs(), routing(off: ["MID LAYER 1"])]
        var current = board { b, _, _ in b.tracks.append(wire(0, top)); b.tracks.append(wire(300, mid1)); b.vias.append(via(1000, top, mid1)) }
        var state = fresh(current, rules)
        #expect(state.report().results[2].violationCount == 1 && state.report().results[1].violationCount == 0)
        let steps: [(String, BoardDelta)] = [
            ("track to a forbidden layer", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, mid1))])),
            ("and back", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, top))])),
            ("via span to an uncovered pair", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(1000, mid1, mid2))])),
            ("a second via on a saved pair", BoardDelta(added: [.init(.via(via(1200, top, bottom)))])),
            ("remove the violating via", BoardDelta(removed: [PrimitiveRef(.vias, 0)])),
            ("remove the violating track", BoardDelta(removed: [PrimitiveRef(.tracks, 1)])),
        ]
        var seen = 0
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let previewed = Dictionary(preview.filter { $0.key.rule > 0 }.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            expectSameViolations(previewed, reference.violations.filter { previewed[$0.key] != nil }, "preview: \(label)")
            let added = advanced.violations.filter { before[$0.key] != $0.value && $0.key.rule > 0 }
            expectSameViolations(previewed.filter { added[$0.key] != nil }, added, "preview covers the advance: \(label)")
            seen = max(seen, advanced.violations.keys.count { $0.rule > 0 })
            state = advanced; current = next
        }
        #expect(seen >= 2, "a step had a violation of each kind")
        #expect(state.advanced(to: current, index: SpatialIndex(current)) != nil)
        var restacked = current
        restacked.layerStack.drillPairs = ["TOP - BOTTOM"]
        #expect(state.advanced(to: restacked, index: SpatialIndex(restacked)) == nil)
    }

    /// Corpus smoke: the first binary PcbDocs saving either rule run without a crash; counts printed, never asserted.
    @Test func corpusSmoke() async throws {
        let marks = [Data("RULEKIND=LayerPairs".utf8), Data("RULEKIND=RoutingLayers".utf8)]
        var ran = 0
        for url in Corpus.files().filter({ $0.pathExtension.lowercased() == "pcbdoc" }) where ran < 3 {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]), marks.contains(where: { data.range(of: $0) != nil }) else { continue }
            let board = try await PcbDocument(data: data).board
            let rules = board.rules.rules.filter { $0.enabled && (PcbRuleOracle.layerPairKinds + PcbRuleOracle.routingLayerKinds).contains($0.kind) }
            guard !rules.isEmpty else { continue }
            let start = Date()
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("layers \(url.lastPathComponent) (\(Int(Date().timeIntervalSince(start) * 1000)) ms, drill pairs \(board.layerStack.drillPairs)): " + report.results.map { x in
                "\(x.rule) \(x.status): \(x.objectsTested) tested, \(x.violationCount) violations; first: \(x.violations.first.map { PcbRuleCheck.sentence($0, kind: x.kind) } ?? "none")"
            }.joined(separator: "; "))
            ran += 1
        }
        if ran == 0 { try Test.cancel("no binary PcbDoc with a LayerPairs or RoutingLayers rule under \(Corpus.root.path)") }
    }
}
