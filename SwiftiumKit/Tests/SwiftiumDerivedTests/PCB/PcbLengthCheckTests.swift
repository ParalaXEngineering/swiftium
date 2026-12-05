import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-lengths A1: the Length kind on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), mid1 = PcbLayer(0x0100_0002), multi = PcbLayer(0x0103_000F)

private func rule(_ name: String, kind: String = "Length", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// Length limits as Altium writes them (the delay keys are written too and never checked in length units).
private func lengthFields(_ min: String? = nil, _ max: String? = nil, delay: String = "FALSE") -> [String: String] {
    var f = ["USEDELAYUNITS": delay, "MINDELAY": "0", "MAXDELAY": "100000"]
    f["MINLIMIT"] = min; f["MAXLIMIT"] = max
    return f
}

/// Top, a 60 mil core and Bottom, 1.4 mil copper each: a Top-Bottom via spans 62.8 mil (628,000 ticks).
private let stack = PcbLayerStack(source: nil, layers: [
    .init(row: 0, name: "Top Layer", layerID: top.rawValue, kind: .signal, material: nil, thicknessTicks: 14_000, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: []),
    .init(row: 1, name: "Core", layerID: nil, kind: .core, material: nil, thicknessTicks: 600_000, dielectricConstant: 4.2, componentPlacement: nil, copperOrientation: nil, raw: []),
    .init(row: 2, name: "Bottom Layer", layerID: bottom.rawValue, kind: .signal, material: nil, thicknessTicks: 14_000, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: []),
], drillPairs: [], raw: [], issues: [])
private let span = 628_000.0

/// A two-layer board with nets CLK, DATA and GND (net class Fast: DATA), the stack above when `stacked`; `build` adds the routing.
private func board(stacked: Bool = true, _ build: (inout Board, [NetID]) -> Void) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let nets = ["CLK", "DATA", "GND"].map { b.nets.append(Net(name: $0)) }
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Fast", members: ["DATA"])]
    b.classes = classes
    if stacked { b.layerStack = stack }
    build(&b, nets)
    return b
}

/// A 10 mil track in mil.
private func wire(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, net: NetID?, layer: PcbLayer = top, flags: UInt16 = 0x000C, polygon: PolygonID? = nil) -> Track {
    Track(header: .init(layer: layer, flags: flags, net: net, polygon: polygon), startX: x1 * mil, startY: y1 * mil, endX: x2 * mil, endY: y2 * mil, width: 10 * mil)
}

private func hop(_ x: Int64, _ y: Int64, net: NetID?, end: PcbLayer = bottom) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil, y: y * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: end)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func routes(_ board: Board, _ rules: PcbRules.Rule...) -> [UInt32: PcbDrc.NetRoute] { PcbDrc(board, scene: PCBScene(board), rules: rules).netRoutes }

@Suite struct PcbLengthCheckTests {
    /// MAXLIMIT 1000 mil: CLK routed 1100 mil is one violation, DATA at exactly 1000 none, GND (a via, no track) is not tested.
    /// MINLIMIT 500 mil: 400 is one violation, 500 none.
    @Test func limits() throws {
        let b = board { b, n in
            b.tracks.append(wire(0, 0, 600, 0, net: n[0])); b.tracks.append(wire(600, 0, 600, 500, net: n[0]))
            b.tracks.append(wire(0, 1000, 1000, 1000, net: n[1]))
            b.vias.append(hop(2000, 0, net: n[2]))
        }
        let r = check(b, rule("Max", lengthFields("0mil", "1000mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(v.key == PcbRuleCheck.Violation.Key(rule: 0, layer: multi, net: 0) && v.key.net == 0 && v.layer == multi)
        #expect(v.measured == Double(1100 * mil) && v.required == Double(1000 * mil))
        #expect(PcbRuleCheck.sentence(v, kind: "Length") == "Net CLK length 1100 mil is above the 1000 mil maximum")
        #expect(v.location == ScenePoint(x: Double(300 * mil), y: 0) && v.objects == [.primitive(b.document, PrimitiveRef(.tracks, 0)), .primitive(b.document, PrimitiveRef(.tracks, 1))])
        #expect(v.bounds.minX <= -Double(4 * mil) && v.bounds.minY <= -Double(4 * mil) && v.bounds.maxX >= Double(604 * mil) && v.bounds.maxY >= Double(504 * mil)
                    && v.bounds.maxX < Double(700 * mil) && v.bounds.maxY < Double(600 * mil), "\(v.bounds)")
        let short = board { b, n in b.tracks.append(wire(0, 0, 400, 0, net: n[0])); b.tracks.append(wire(0, 100, 500, 100, net: n[1])) }
        let m = check(short, rule("Min", lengthFields("500mil", "100000mil")))[0]
        #expect(m.objectsTested == 2 && m.violationCount == 1 && m.violations.first?.key.net == 0, "\(m)")
        #expect(m.violations.first.map { PcbRuleCheck.sentence($0, kind: "Length") } == "Net CLK length 400 mil is below the 500 mil minimum")
        // The legacy RULEKIND reads the same; an absent MINLIMIT is 0, an absent MAXLIMIT no maximum.
        #expect(check(b, rule("Old", kind: "MaxMinLength", lengthFields(nil, "1000mil")))[0].violationCount == 1)
        #expect(check(short, rule("Open", lengthFields("500mil")))[0].violationCount == 1)
    }

    /// A 90 degree arc counts radius x sweep; a Top-Bottom via adds the stack span (62.8 mil here); pour pieces, keep-out tracks
    /// and Mechanical tracks do not count; a via whose end is not in the stack adds 0 and makes the rule partial.
    @Test func arcsAndVias() throws {
        let b = board { b, n in
            let outline = b.shapeOutlines.append([ShapeVertex(x: 0, y: 2000 * mil), .init(x: 100 * mil, y: 2000 * mil), .init(x: 100 * mil, y: 2100 * mil)])
            let pour = b.polygons.append(Polygon(layer: top, net: n[0], name: "P0", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
            b.arcs.append(Arc(header: .init(layer: top, net: n[0]), centerX: 0, centerY: 0, radius: 100 * mil, startAngle: 0, endAngle: 90, width: 10 * mil))
            b.vias.append(hop(0, 100, net: n[0]))
            b.tracks.append(wire(0, 2050, 90, 2050, net: n[0], polygon: pour))
            b.tracks.append(wire(0, 3000, 500, 3000, net: n[0], flags: 0x020C))
            b.tracks.append(wire(0, 4000, 500, 4000, net: n[0], layer: PcbLayer(0x0102_0001)))
            b.tracks.append(wire(0, 500, 300, 500, net: n[1])); b.vias.append(hop(300, 500, net: n[1], end: mid1))
        }
        let arc = (Double(100 * mil) * .pi / 2).rounded()
        let found = routes(b, rule("Len", lengthFields("0mil", "100000mil")))
        #expect(found[0]?.length == arc + span && found[0]?.rows == [PrimitiveRef(.arcs, 0), PrimitiveRef(.vias, 0)] && found[0]?.wires == 1, "\(String(describing: found[0]))")
        #expect(found[1]?.length == Double(300 * mil) && found[1]?.spanless == 1)
        let r = check(b, rule("Len", lengthFields("0mil", "100000mil")))[0]
        #expect(r.status == .partial(reason: "1 vias of governed nets have no readable drill span: their length is not counted") && r.objectsTested == 2, "\(r)")
        // CLK at 220 mil (157.08 + 62.8) is above a 200 mil maximum; without a stack every via is spanless: 157.08 alone is clean.
        #expect(check(b, rule("Len", lengthFields("0mil", "200mil")))[0].violations.first { $0.key.net == 0 }?.measured == arc + span)
        let flat = board(stacked: false) { b, n in
            b.arcs.append(Arc(header: .init(layer: top, net: n[0]), centerX: 0, centerY: 0, radius: 100 * mil, startAngle: 0, endAngle: 90, width: 10 * mil))
            b.vias.append(hop(0, 100, net: n[0]))
        }
        let f = check(flat, rule("Len", lengthFields("0mil", "200mil")))[0]
        #expect(f.violationCount == 0 && f.status == .partial(reason: "1 vias of governed nets have no readable drill span: their length is not counted"), "\(f)")
    }

    /// The first rule by priority whose scope matches the net governs it: InNet and InNetClass before All; an xSignal scope is partial.
    @Test func scopes() {
        let b = board { b, n in b.tracks.append(wire(0, 0, 1100, 0, net: n[0])); b.tracks.append(wire(0, 100, 1100, 100, net: n[1])) }
        for (scope, governed) in [("InNet('CLK')", UInt32(0)), ("InNetClass('Fast')", 1)] {
            let r = check(b, rule("Strict", priority: 1, scope1: scope, lengthFields("0mil", "1000mil")), rule("Loose", priority: 2, lengthFields("0mil", "2000mil")))
            #expect(r[0].status == .checked && r[0].objectsTested == 1 && r[0].violations.map(\.key.net) == [governed], "\(scope): \(r[0])")
            #expect(r[1].objectsTested == 1 && r[1].violationCount == 0, "\(scope): \(r[1])")
        }
        let x = check(b, rule("Signals", priority: 1, scope1: "InxSignal('CLK')", lengthFields("0mil", "1000mil")), rule("Loose", priority: 2, lengthFields("0mil", "2000mil")))
        guard case .partial(let why) = x[0].status else { Issue.record("xSignal scope: \(x[0].status)"); return }
        #expect(why.contains("InxSignal") && x[0].objectsTested == 0 && x[1].objectsTested == 2, "\(x)")
    }

    /// A refused rule (MINLIMIT above MAXLIMIT, an unreadable limit, delay units, no saved fields) is not checked and shadows the rules below.
    @Test func refusals() {
        let b = board { b, n in b.tracks.append(wire(0, 0, 1100, 0, net: n[0])) }
        let cases: [(String, [String: String], String)] = [
            ("MIN above MAX", lengthFields("2000mil", "1000mil"), "MINLIMIT is above MAXLIMIT"),
            ("unreadable", lengthFields("0mil", "long"), "MAXLIMIT is unreadable or negative"),
            ("negative", lengthFields("-5mil", "1000mil"), "MINLIMIT is unreadable or negative"),
            ("delay units", ["USEDELAYUNITS": "TRUE", "MINDELAY": "0", "MAXDELAY": "fast"], "MAXDELAY is unreadable or negative"),
            ("delay MIN above MAX", ["USEDELAYUNITS": "TRUE", "MINDELAY": "50", "MAXDELAY": "10"], "MINDELAY is above MAXDELAY"),
            ("no saved fields", [:], "the rule's saved fields are not available (ASCII PcbDoc)"),
        ]
        for (label, fields, reason) in cases {
            let r = check(b, rule("Bad", priority: 1, fields), rule("Next", priority: 2, lengthFields("0mil", "1000mil")))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].violationCount == 0, "\(label): \(r[0])")
            guard case .partial(let why) = r[1].status else { Issue.record("\(label): shadowed rule is \(r[1].status)"); continue }
            #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(label): \(r[1])")
        }
    }

    /// A saved waiver names a net (kind `Net`, Nets6 slot): its violation is waived (kept, out of the open count); another
    /// net's waiver leaves it open.
    @Test func waivers() {
        var b = board { b, n in b.tracks.append(wire(0, 0, 1100, 0, net: n[0])) }
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Net", index: 0)])]
        let r = check(b, rule("Max", lengthFields("0mil", "1000mil")))[0]
        #expect(r.violationCount == 0 && r.waivedCount == 1 && r.status == .checked, "\(r)")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Net", index: 1)])]
        let other = check(b, rule("Max", lengthFields("0mil", "1000mil")))[0]
        #expect(other.violationCount == 1 && other.waivedCount == 0, "\(other)")
    }

    /// The stack's delays: a stripline row has the thickness-weighted Er of its two sides, an outer row the Hammerstad-Jensen
    /// microstrip Er_eff of its inner side (width = height), a via span / c; a saved enabled trace solution's PROPAGATION_SPEED
    /// (ns per inch) wins for its layer, the first profile's first.
    @Test func layerDelays() {
        func row(_ i: Int, _ id: PcbLayer?, _ kind: PcbLayerStack.Kind, _ t: Int64, _ er: Double? = nil) -> PcbLayerStack.Layer {
            .init(row: i, name: "R\(i)", layerID: id?.rawValue, kind: kind, material: nil, thicknessTicks: t, dielectricConstant: er, componentPlacement: nil, copperOrientation: nil, raw: [])
        }
        var four = PcbLayerStack(source: nil, layers: [row(0, top, .signal, 14_000), row(1, nil, .prepreg, 50_000, 4), row(2, mid1, .signal, 7_000),
                                                       row(3, nil, .core, 400_000, 4.5), row(4, bottom, .signal, 14_000)], drillPairs: [], raw: [], issues: [])
        let vacuum = 2.54e-6 / 0.299_792_458, d = PcbDrc.layerDelays(four)
        #expect(abs(d[0]! - vacuum) < 1e-15 && abs(d[mid1.rawValue]! - (200.0 / 45).squareRoot() * vacuum) < 1e-12, "\(d)")
        #expect(abs(d[top.rawValue]! - (2.5 + 3 / (2 * 13.0.squareRoot())).squareRoot() * vacuum) < 1e-12, "\(d)")
        // Per mm: Top microstrip 5.696 ps, Mid1 stripline 7.032 ps.
        #expect(abs(d[top.rawValue]! / 2.54e-6 - 5.696) < 0.001 && abs(d[mid1.rawValue]! / 2.54e-6 - 7.032) < 0.001, "\(d)")
        var profile = PcbLayerStack.ImpedanceProfile(id: "P"), off = PcbLayerStack.ImpedanceProfile(id: "Q")
        var s = PcbLayerStack.TraceSolution(id: 0); s.layer = top; s.enabled = true; s.propagationSpeed = "0.145562"
        var disabled = s; disabled.enabled = false; disabled.propagationSpeed = "0.2"
        var later = s; later.propagationSpeed = "0.3"
        profile.solutions = [disabled, s]; off.solutions = [later]
        four.impedanceProfiles = [profile, off]
        #expect(PcbDrc.layerDelays(four)[top.rawValue] == 0.145562e-4 && PcbDrc.layerDelays(four)[mid1.rawValue] == d[mid1.rawValue])
    }

    /// USEDELAYUNITS: Length checks the net's delay against MINDELAY/MAXDELAY (ps); MatchedLengths compares delays against
    /// DELAYTOLERANCE (ps). On the two-layer stack a 1000 mil Top track is 147.815 ps (Er 4.2 microstrip), the via 5.321 ps.
    @Test func delayUnits() throws {
        let b = board { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.vias.append(hop(1000, 0, net: n[0]))
            b.tracks.append(wire(0, 100, 990, 100, net: n[1]))
        }
        let route = try #require(routes(b, rule("D", ["USEDELAYUNITS": "TRUE", "MAXDELAY": "140"]))[0])
        #expect(abs(route.delay - 153.136) < 0.001 && route.delayless == 0, "\(route.delay)")
        let r = check(b, rule("D", ["USEDELAYUNITS": "TRUE", "MINDELAY": "0", "MAXDELAY": "150"]))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violations.map(\.key.net) == [0], "\(r)")
        let v = try #require(r.violations.first)
        #expect(v.delay && v.required == 150 && PcbRuleCheck.sentence(v, kind: "Length") == "Net CLK delay 153.136 ps is above the 150 ps maximum")
        // MatchedLengths: CLK (153.136 ps) is the target; DATA (990 mil, 146.337 ps) is 6.799 ps short.
        let matched = ["USEDELAYUNITS": "TRUE", "DELAYTOLERANCE": "5.000000", "TOLERANCE": "1000mil", "CHECKOTHERS": "TRUE"]
        let m = check(b, rule("M", kind: "MatchedLengths", matched))[0]
        let w = try #require(m.violations.first)
        #expect(m.status == .checked && m.violations.map(\.key.net) == [1] && w.delay && abs(w.measured - 146.337) < 0.001 && abs(w.referenceLength - 153.136) < 0.001, "\(m)")
        #expect(PcbRuleCheck.sentence(w, kind: "MatchedLengths").hasPrefix("Net DATA delay 146.337 ps is 6.799 ps shorter than CLK (153.136 ps), beyond the 5 ps tolerance"), "\(PcbRuleCheck.sentence(w, kind: "MatchedLengths"))")
        var loose = matched; loose["DELAYTOLERANCE"] = "7"
        #expect(check(b, rule("M", kind: "MatchedLengths", loose))[0].violationCount == 0)
        // Without a stack nothing has a delay: the rule is partial.
        let flat = board(stacked: false) { b, n in b.tracks.append(wire(0, 0, 1000, 0, net: n[0])) }
        guard case .partial(let why) = check(flat, rule("D", ["USEDELAYUNITS": "TRUE", "MAXDELAY": "140"]))[0].status else { Issue.record("no stack"); return }
        #expect(why.contains("1 routed rows of governed nets have no delay"), "\(why)")
    }

    /// Corpus (oak-dm3370-rae): the DIFF_PAIR_INTRA MatchedLengths rule (within-pair, 0.5 ps, nets) finds Altium's five USB
    /// pairs, all waived on the board (D_USB 6.028, HUB_USB 1.346, P_USB 4.718, USB 2.339, USB_M.2 3.285 ps).
    @Test func corpusDm3370WithinPairDelays() async throws {
        guard let url = Corpus.files().first(where: { $0.lastPathComponent.lowercased().contains("dm3370") && $0.pathExtension.lowercased() == "pcbdoc" }) else { return }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.kind == "MatchedLengths" && $0.enabled }
        let results = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
        for x in results { print("dm3370 \(x.rule): \(x.status), \(x.objectsTested) tested, \(x.violationCount) open, \(x.waivedCount) waived: " + x.violations.map { PcbRuleCheck.sentence($0, kind: x.kind) }.joined(separator: "; ")) }
        let r = try #require(results.first { $0.rule == "DIFF_PAIR_INTRA" })
        let found = (r.violations + r.waived).map { ($0.designator ?? "", $0.reference ?? "", abs($0.referenceLength - $0.measured)) }.sorted { $0.0 < $1.0 }
        print("dm3370 DIFF_PAIR_INTRA: \(r.status), \(r.violationCount) open, \(r.waivedCount) waived: \(found)")
        // RXC and TXB keep redundant copper beside their pad-to-pad paths (2.502, 0.883 ps whole-net): measured on the paths, clean as in Altium.
        #expect(r.waivedCount == 5 && r.violationCount == 0, "\(r.status) \(found)")
        for (net, altium) in [("D_USB_D_N", 6.028), ("HUB_USB_D_N", 1.346), ("P_USB_D_N", 4.718), ("USB_D_N", 2.339), ("USB_M.2_D_N", 3.285)] {
            let mine = found.first { $0.0 == net || $0.1 == net }
            #expect(mine.map { abs($0.2 - altium) < 0.1 } == true, "\(net): \(String(describing: mine)) vs Altium \(altium)")
        }
    }

    /// Corpus (uTCA_MCH_PCB3): its DDR MatchedLengths rule (42 two-pad nets, 100 mil) is clean once its 6,860 teardrop arcs add
    /// nothing and tracks ending off-centre in a via land join (24 violations before, 10 of them on summed nets); QDR2 too (36
    /// before). No Altium report exists for this kind on this board.
    @Test func corpusUtcaMatchedLengths() async throws {
        guard let url = Corpus.files().first(where: { $0.lastPathComponent == "uTCA_MCH_PCB3.pcbdoc" }) else { return }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        #expect((0..<board.arcs.slotCount).filter { board.arcs.isLive($0) && PcbDrc.isTeardrop(PrimitiveRef(.arcs, UInt32($0)), in: board) }.count == 6_860)
        let rules = board.rules.rules.filter { $0.kind == "MatchedLengths" && $0.enabled }
        let results = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
        for name in ["MatchedLengths_DDR", "MatchedLengths_QDR2"] {
            let r = try #require(results.first { $0.rule == name })
            print("utca \(name): \(r.objectsTested) tested, \(r.violationCount) violations")
            #expect(r.violationCount == 0 && r.objectsTested == (name == "MatchedLengths_DDR" ? 42 : 95), "\(name): \(r.violations.map { PcbRuleCheck.sentence($0, kind: r.kind) })")
        }
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("Length") && PcbRuleCheck.unary("MaxMinLength") && PcbRuleCheck.unary("length"))
    }

    /// Live: lengthening a track past the maximum, removing a track, moving a track to another net, adding a via and the first
    /// track of a new net keep the advanced state equal to a fresh run (violations, objects tested, routes), and `preview`
    /// equals the entries `advanced` adds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Len", lengthFields("200mil", "1000mil"))]
        let board = board { b, n in
            b.tracks.append(wire(0, 0, 500, 0, net: n[0])); b.tracks.append(wire(500, 0, 500, 300, net: n[0]))
            b.tracks.append(wire(0, 1000, 300, 1000, net: n[1])); b.vias.append(hop(500, 300, net: n[0]))
        }
        let (clk, data, gnd) = (NetID(board.document, 0), NetID(board.document, 1), NetID(board.document, 2))
        var state = fresh(board, rules)
        #expect(state.report().results[0].objectsTested == 2 && state.violations.isEmpty, "\(state.report().results[0])")
        let steps: [(String, BoardDelta)] = [
            ("lengthen past the max", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire(500, 0, 500, 700, net: clk))])),
            ("remove a track", BoardDelta(removed: [PrimitiveRef(.tracks, 1)])),
            ("move a track to another net", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, 0, 500, 0, net: data))])),
            ("add a via", BoardDelta(added: [.init(.via(hop(300, 1000, net: data)))])),
            ("first track of a new net", BoardDelta(added: [.init(.track(wire(0, 2000, 100, 2000, net: gnd)))])),
        ]
        var current = board
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.netRoutes == reference.netRoutes, "\(label): \(advanced.netRoutes) vs \(reference.netRoutes)")
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
        // Lengthened CLK broke the maximum, then the removal cleared it; GND's 100 mil track is below the minimum at the end.
        #expect(state.violations.keys.map(\.net) == [2] && state.report().results[0].objectsTested == 2, "\(state.violations.keys)")
    }

    /// A two-pad net is measured along its shortest pad-to-pad path: CLK's 1000 mil path (a via hop included) beside a 300 mil
    /// stub and an 1800 mil detour is clean under a 1100 mil maximum; a third pad, or a pad moved off the path, measures the
    /// sum (3100 mil plus the via span), and `advanced` and `preview` follow the pad as a fresh run does.
    @Test func twoPadNetsMeasureThePadToPadPath() throws {
        let land = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
        func pad(_ x: Int64, _ y: Int64, _ net: NetID?, layer: PcbLayer = top) -> Pad {
            Pad(header: .init(layer: layer, net: net), designator: "1", x: x * mil, y: y * mil, top: land, middle: land, bottom: land, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        }
        let rules = [rule("Len", lengthFields("0mil", "1100mil"))]
        let board = board { b, n in
            b.pads.append(pad(0, 0, n[0])); b.pads.append(pad(1000, 0, n[0], layer: bottom))
            b.tracks.append(wire(0, 0, 500, 0, net: n[0])); b.vias.append(hop(500, 0, net: n[0])); b.tracks.append(wire(500, 0, 1000, 0, net: n[0], layer: bottom))
            b.tracks.append(wire(500, 0, 500, 300, net: n[0]))
            b.tracks.append(wire(0, 0, 0, 400, net: n[0])); b.tracks.append(wire(0, 400, 1000, 400, net: n[0])); b.tracks.append(wire(1000, 400, 1000, 0, net: n[0]))
        }
        let clk = NetID(board.document, 0)
        #expect(check(board, rules[0])[0].violationCount == 0)
        let path = try #require(check(board, rule("Max", lengthFields("0mil", "900mil")))[0].violations.first)
        #expect(path.measured == Double(1000 * mil) + span, "\(path.measured)")
        var state = fresh(board, rules), current = board
        // Ending the top track 3 mil off the via's centre, inside its 10 mil land, keeps the path (0.5 mil alone would sum).
        let joined = ["move it back", "end the top track inside the via land"]
        for (label, delta) in [("move a pad off the path", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(pad(1000, 200, clk, layer: bottom))])),
                               ("move it back", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(pad(1000, 0, clk, layer: bottom))])),
                               ("end the top track inside the via land", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, 0, 497, 0, net: clk))])),
                               ("add a third pad", BoardDelta(added: [.init(.pad(pad(500, 300, clk)))]))] {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), advanced.violations.filter { before[$0.key] != $0.value }, "preview: \(label)")
            let measured = advanced.violations.values.map { $0.measured }
            let sum = Double((label == "add a third pad" ? 3097 : 3100) * mil) + span
            #expect(measured == (joined.contains(label) ? [] : [sum]), "\(label): \(measured)")
            state = advanced; current = next
        }
    }

    /// Teardrops add no length: a two-pad net through a via whose top track ends 3 mil off the via's centre (inside its 10 mil
    /// land), a 100 mil stub off the via and two teardrop arcs (flags1 0x10) from the tracks into the via land is measured
    /// along its path through the land join, 992 mil plus the via span (the bottom chain's 5 mil first track, inside the land,
    /// skipped; 0.5 mil joins alone would sum it); the teardrops stay rows of the net. Ending the top track at the centre
    /// measures the centre path first, 1000 mil plus the span, that 5 mil track kept. A third pad sums the routing, 1097 mil
    /// plus the span, the teardrops still adding nothing.
    @Test func teardropsAndViaLandJoins() throws {
        let land = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
        func pad(_ x: Int64, _ y: Int64, _ net: NetID?, layer: PcbLayer) -> Pad {
            Pad(header: .init(layer: layer, net: net), designator: "1", x: x * mil, y: y * mil, top: land, middle: land, bottom: land, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        }
        func tear(_ cx: Int64, _ cy: Int64, _ start: Double, layer: PcbLayer, net: NetID) -> Arc {
            Arc(header: .init(layer: layer, flags: 0x001C, net: net), centerX: cx * mil, centerY: cy * mil, radius: 20 * mil, startAngle: start, endAngle: start + 45, width: 10 * mil)
        }
        let board = board { b, n in
            b.pads.append(pad(0, 0, n[0], layer: top)); b.pads.append(pad(1000, 0, n[0], layer: bottom))
            b.tracks.append(wire(0, 0, 497, 0, net: n[0])); b.vias.append(hop(500, 0, net: n[0]))
            b.tracks.append(wire(500, 0, 505, 0, net: n[0], layer: bottom)); b.tracks.append(wire(505, 0, 1000, 0, net: n[0], layer: bottom))
            b.tracks.append(wire(500, 0, 500, 100, net: n[0]))
            b.arcs.append(tear(480, 20, 270, layer: top, net: n[0])); b.arcs.append(tear(520, -20, 90, layer: bottom, net: n[0]))
        }
        let clk = NetID(board.document, 0)
        let path = try #require(check(board, rule("Max", lengthFields("0mil", "900mil")))[0].violations.first)
        #expect(path.measured == Double(992 * mil) + span, "\(path.measured)")
        #expect(path.objects.count == 7, "\(path.objects)")
        let route = try #require(routes(board, rule("Max", lengthFields("0mil", "900mil")))[0])
        #expect(route.rows.count == 7 && route.wires == 6 && route.length == Double(1097 * mil) + span, "\(route)")
        let centred = try BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, 0, 500, 0, net: clk))]).applied(to: board).board
        let centre = try #require(check(centred, rule("Max", lengthFields("0mil", "900mil")))[0].violations.first)
        #expect(centre.measured == Double(1000 * mil) + span, "\(centre.measured)")
        let three = try BoardDelta(added: [.init(.pad(pad(500, 300, clk, layer: top)))]).applied(to: board).board
        let sum = try #require(check(three, rule("Max", lengthFields("0mil", "900mil")))[0].violations.first)
        #expect(sum.measured == Double(1097 * mil) + span, "\(sum.measured)")
    }

    /// `drcNetLengths` counts the routed rows bucketed (tracks, arcs and vias of nets; pour pieces, keep-outs and netless rows
    /// left out), and nothing without a Length rule.
    @Test func workCount() {
        #if DEBUG  // WorkCount counts only in Debug
        let b = board { b, n in
            b.tracks.append(wire(0, 0, 500, 0, net: n[0])); b.tracks.append(wire(0, 100, 500, 100, net: n[1]))
            b.arcs.append(Arc(header: .init(layer: top, net: n[0]), centerX: 0, centerY: 0, radius: 100 * mil, startAngle: 0, endAngle: 90, width: 10 * mil))
            b.vias.append(hop(500, 0, net: n[0])); b.vias.append(hop(800, 0, net: nil))
            b.tracks.append(wire(0, 300, 500, 300, net: n[0], flags: 0x020C)); b.tracks.append(wire(0, 400, 500, 400, net: nil))
        }
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        _ = check(b, rule("Len", lengthFields("0mil", "1000mil")))
        #expect(WorkCount.count(.drcNetLengths, b.document) == 4)
        WorkCount.reset(b.document)
        _ = check(b, PcbRules.Rule(index: 1, kind: "Width", category: .init(kind: "Width"), name: "W", enabled: true, priority: 1, comment: "", scope1: "All", scope2: "All", constraints: [], raw: []))
        #expect(WorkCount.count(.drcNetLengths, b.document) == 0)
        #endif
    }

    /// Corpus smoke: every corpus board with an enabled Length rule runs without a crash; LimeSDR's and TI's routed nets and rows
    /// (what the matched-length and pair kinds will read) are printed under an All rule. Counts printed, never asserted.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" && !$0.path.contains("PXB00") }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
        var ran = 0
        for url in files {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            let probe = ["LimeSDR-USB_1v4.PcbDoc", "PROC181E1-1_BRD_11_3.pcbdoc"].contains(url.lastPathComponent)
            guard probe || data.range(of: Data("RULEKIND=Length".utf8)) != nil || data.range(of: Data("RULEKIND=MaxMinLength".utf8)) != nil else { continue }
            let board = try await PcbDocument(data: data).board
            // Disabled ones too (the corpus saves one, Urukul's, disabled): the caller picks the set, as the rule editor's Test does.
            let rules = board.rules.rules.filter { PcbRuleOracle.lengthKinds.contains($0.kind) }
            if !rules.isEmpty {
                ran += rules.contains(where: \.enabled) ? 1 : 0
                print("length rules \(url.lastPathComponent): " + rules.map { "\($0.name) enabled=\($0.enabled)" }.joined(separator: ", "))
                let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
                print("length \(url.lastPathComponent): " + report.results.map { r in "\(r.rule) \(r.status): \(r.objectsTested) tested, \(r.violationCount) violations, first: \(r.violations.first.map { PcbRuleCheck.sentence($0, kind: r.kind) } ?? "none")" }.joined(separator: "; "))
            }
            if probe {
                let all = PcbDrc(board, scene: PCBScene(board), rules: [rule("Probe", lengthFields("0mil", "100000000mil"))], connectivity: false).netRoutes
                print("length routes \(url.lastPathComponent): \(all.count) routed nets, \(all.values.reduce(0) { $0 + $1.rows.count }) rows, \(all.values.filter { $0.wires > 0 }.count) with tracks or arcs, \(all.values.reduce(0) { $0 + $1.spanless }) spanless vias")
            }
        }
        print("length corpus: \(ran) boards with an enabled Length rule")
    }
}
