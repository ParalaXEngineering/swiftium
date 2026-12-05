import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// drc-planes U2: the PolygonConnect kind on generated boards with saved pour copper (a region with the voids, track pieces as the
// spokes), rules from the real Rules6 keys (Polygon Connect Style).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func rule(_ name: String, priority: Int = 1, scope1: String = "All", scope2: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "PolygonConnect", category: .init(kind: "PolygonConnect"), name: name, enabled: true, priority: priority,
                          comment: "", scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.merging(["RULEKIND": "PolygonConnect"]) { a, _ in a }.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// The plain keys as Altium saves a basic-mode rule.
private func keys(_ style: String = "Relief", entries: Int = 4, width: Int64 = 10, gap: Int64 = 10, angle: String = "90 Angle", prefix: String = "") -> [String: String] {
    [prefix + "CONNECTSTYLE": style, prefix + "RELIEFENTRIES": "\(entries)", prefix + "RELIEFCONDUCTORWIDTH": "\(width)mil", prefix + "AIRGAPWIDTH": "\(gap)mil",
     prefix + "POLYGONRELIEFANGLE": angle]
}

private struct Ctx { let gnd: NetID, sig: NetID, u1: ComponentID, pour: PolygonID }

/// Top and Bottom, nets GND and SIG (net class Power: GND), component U1, a GND pour named "GND pour" on Top over -200..200 mil
/// (polygon 0). `build` adds the lands and spokes and returns the voids of the pour's saved region (-190..190 mil, region 0;
/// none when `poured` is false).
private func board(hatch: String = "Solid", shelved: Bool = false, poured: Bool = true, _ build: (inout Board, Ctx) -> [[ContourPoint]]) -> Board {
    var b = Board()
    for (i, layer) in [top, bottom].enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    let outline = b.shapeOutlines.append([ShapeVertex(x: -200 * mil, y: -200 * mil), .init(x: 200 * mil, y: -200 * mil), .init(x: 200 * mil, y: 200 * mil), .init(x: -200 * mil, y: 200 * mil)])
    let pour = b.polygons.append(Polygon(layer: top, net: gnd, name: "GND pour", isSplitPlane: false, hatchStyle: hatch, trackWidth: hatch == "Solid" ? 0 : 8 * mil,
                                         shelved: shelved, outline: outline))
    let voids = build(&b, Ctx(gnd: gnd, sig: sig, u1: u1, pour: pour))
    if poured {
        let square = [ContourPoint(x: -190 * mil, y: -190 * mil), .init(x: 190 * mil, y: -190 * mil), .init(x: 190 * mil, y: 190 * mil), .init(x: -190 * mil, y: 190 * mil)]
        b.regions.append(Region(header: .init(layer: top, net: gnd, polygon: pour), kind: 0, contours: b.contours.append(outline: square, holes: voids)))
    }
    return b
}

/// The void around a land: a rectangle of half sizes `hx`, `hy` mil centred at (`x`, `y`) mil, turned `rotation` degrees, grown by
/// `grow` mil (round corners, 16 chords per quarter; a circle when both half sizes are 0), clockwise.
private func void(_ x: Double, _ y: Double, _ hx: Double, _ hy: Double, rotation: Double = 0, grow: Double = 10) -> [ContourPoint] {
    let (c, s) = (cos(rotation * .pi / 180), sin(rotation * .pi / 180))
    var ring: [ContourPoint] = []
    for (cx, cy, a0) in [(hx, hy, 0.0), (-hx, hy, 90.0), (-hx, -hy, 180.0), (hx, -hy, 270.0)] {
        for k in 0..<16 {
            let a = (a0 + Double(k) * 90 / 16) * .pi / 180, px = cx + grow * cos(a), py = cy + grow * sin(a)
            ring.append(ContourPoint(x: Int64(((x + px * c - py * s) * 10_000).rounded()), y: Int64(((y + px * s + py * c) * 10_000).rounded())))
        }
    }
    return ring.reversed()
}

/// A spoke piece of the pour: a `width` mil track from (`x`, `y`) mil out 50 mil at `angle` degrees.
private func spoke(_ c: Ctx, _ x: Double, _ y: Double, _ angle: Double, width: Double = 10) -> Track {
    let a = angle * .pi / 180
    func t(_ v: Double) -> Int64 { Int64((v * 10_000).rounded()) }
    return Track(header: .init(layer: top, net: c.gnd, polygon: c.pour), startX: t(x), startY: t(y), endX: t(x + 50 * cos(a)), endY: t(y + 50 * sin(a)), width: t(width))
}

private func spokes(_ b: inout Board, _ c: Ctx, _ x: Double, _ y: Double = 0, angles: [Double] = [0, 90, 180, 270], width: Double = 10) {
    for a in angles { b.tracks.append(spoke(c, x, y, a, width: width)) }
}

/// A 60 mil square SMD pad on Top.
private func smd(_ x: Int64, _ y: Int64 = 0, rotation: Double = 0, net: NetID?, component: ComponentID? = nil) -> Pad {
    let rect = PadShape(shape: 2, sizeX: 60 * mil, sizeY: 60 * mil)
    return Pad(header: .init(layer: top, net: net, component: component), designator: "1", x: x * mil, y: y * mil, top: rect, middle: rect, bottom: rect,
               holeSize: 0, rotation: rotation, plated: false, stackMode: 0)
}

/// A 60 mil round through-hole pad with a 30 mil hole.
private func thPad(_ x: Int64, net: NetID?) -> Pad {
    let round = PadShape(shape: 1, sizeX: 60 * mil, sizeY: 60 * mil)
    return Pad(header: .init(layer: multi, net: net), designator: "2", x: x * mil, y: 0, top: round, middle: round, bottom: round, holeSize: 30 * mil, rotation: 0, plated: true, stackMode: 0)
}

/// A 30 mil via with a 12 mil hole.
private func connectVia(_ x: Int64, _ y: Int64 = 0, net: NetID?) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil, y: y * mil, diameter: 30 * mil, holeSize: 12 * mil, startLayer: top, endLayer: bottom)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func ref(_ v: PcbRuleCheck.Violation) -> PrimitiveRef? { if case .primitive(_, let r) = v.objects.first { r } else { nil } }
private func sentence(_ v: PcbRuleCheck.Violation) -> String { PcbRuleCheck.sentence(v, kind: "PolygonConnect") }
/// Each violation's sentence by its object.
private func sentences(_ r: PcbRuleCheck.Result) -> [PrimitiveRef: String] {
    Dictionary(r.violations.map { (ref($0)!, sentence($0)) }) { a, _ in a }
}

@Suite struct PcbPolygonConnectCheckTests {
    /// A 60 mil SMD pad in a 10 mil void with four 10 mil spokes is clean under Relief 4 / 10 / 10; two spokes are one violation
    /// "Relief has 2 of 4 entries" (measured 2, required 4, at the pad centre, its box grown by the gap); RELIEFENTRIES 2 is clean.
    @Test func reliefEntries() throws {
        let four = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0); return [void(0, 0, 30, 30)] }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(four.document)
        defer { WorkCount.untrack(four.document) }
        #endif
        let r = check(four, rule("Relief", keys()))[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 0, "\(r)")
        #if DEBUG
        #expect(WorkCount.count(.drcPolygonConnect, four.document) == 1)
        #endif
        let two = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0, angles: [0, 180]); return [void(0, 0, 30, 30)] }
        let bad = check(two, rule("Relief", keys()))[0]
        #expect(bad.status == .checked && bad.objectsTested == 1 && bad.violationCount == 1, "\(bad)")
        let v = try #require(bad.violations.first)
        #expect(sentence(v) == "Relief has 2 of 4 entries" && v.measured == 2 && v.required == 4, "\(v)")
        #expect(ref(v) == PrimitiveRef(.pads, 0) && v.layer == top && v.key.polygon == 0 && v.objects.last == .polygon(PolygonID(two.document, 0)!), "\(v)")
        #expect(v.location == ScenePoint(x: 0, y: 0) && v.bounds == SceneBounds(minX: Double(-40 * mil), minY: Double(-40 * mil), maxX: Double(40 * mil), maxY: Double(40 * mil)), "\(v)")
        #expect(check(two, rule("Relief", keys(entries: 2)))[0].violationCount == 0)
    }

    /// Spokes of 10 mil under a 10 mil conductor width are clean (the limit), 8 mil one violation measured 8 mil, 12 mil clean.
    @Test func reliefWidth() throws {
        for (width, count) in [(10.0, 0), (8, 1), (12, 0)] {
            let b = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0, width: width); return [void(0, 0, 30, 30)] }
            let r = check(b, rule("Relief", keys()))[0]
            #expect(r.objectsTested == 1 && r.violationCount == count, "\(width): \(r)")
            if let v = r.violations.first {
                #expect(abs(v.measured - Double(8 * mil)) < 20 && v.required == Double(10 * mil), "\(v)")
                #expect(sentence(v) == "Relief entry 8 mil is below the 10 mil conductor width", "\(sentence(v))")
            }
        }
    }

    /// A 10 mil void under AIRGAPWIDTH 10 is clean; a 6 mil void is one violation, measured 6 mil (the distance at which the
    /// contour is fully covered), required 10 mil.
    @Test func airGap() throws {
        let clean = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0); return [void(0, 0, 30, 30, grow: 10)] }
        #expect(check(clean, rule("Relief", keys()))[0].violationCount == 0)
        let small = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0); return [void(0, 0, 30, 30, grow: 6)] }
        let r = check(small, rule("Relief", keys()))[0]
        #expect(r.objectsTested == 1 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(abs(v.measured - Double(6 * mil)) < 100 && v.required == Double(10 * mil), "\(v)")
        #expect(sentence(v).hasPrefix("Relief air gap 6") && sentence(v).hasSuffix("mil is below the 10 mil rule"), "\(sentence(v))")
    }

    /// Via 0 in solid copper (Direct), via 1 in a void with four spokes (Relief), via 2 in a bare void (not connected: clean under
    /// every style and not tested), under each style.
    @Test func directAndNoConnect() {
        let b = board { b, c in
            b.vias.append(connectVia(-120, net: c.gnd)); b.vias.append(connectVia(0, net: c.gnd)); b.vias.append(connectVia(120, net: c.gnd))
            spokes(&b, c, 0)
            return [void(0, 0, 0, 0, grow: 25), void(120, 0, 0, 0, grow: 25)]
        }
        let (v0, v1) = (PrimitiveRef(.vias, 0), PrimitiveRef(.vias, 1))
        let direct = check(b, rule("Direct", keys("Direct")))[0]
        #expect(direct.objectsTested == 2 && sentences(direct) == [v1: "Relief connection to the polygon; the rule asks Direct"], "\(direct)")
        let relief = check(b, rule("Relief", keys()))[0]
        #expect(relief.objectsTested == 2 && sentences(relief) == [v0: "Direct connection to the polygon; the rule asks Relief"], "\(relief)")
        let none = check(b, rule("None", keys("NoConnect")))[0]
        #expect(none.objectsTested == 2 && sentences(none) == [v0: "Connected to the polygon; the rule asks No Connect", v1: "Connected to the polygon; the rule asks No Connect"], "\(none)")
    }

    /// Direct (10 mil gap, 10 mil conductor): a violation only when relief-shaped, two or more entries on the 5 mil contour each at
    /// most 20 mil. A via in a 25 mil void with one spoke (reached on one side) is clean; two 10 mil spokes are one violation; four
    /// 18 mil spokes (about 18.7 mil runs) one violation; four 22 mil spokes (about 23.3 mil runs) clean.
    @Test func directReliefShaped() {
        for (angles, width, count) in [([0.0], 10.0, 0), ([0.0, 180], 10, 1), ([0.0, 90, 180, 270], 18, 1), ([0.0, 90, 180, 270], 22, 0)] {
            let b = board { b, c in b.vias.append(connectVia(0, net: c.gnd)); spokes(&b, c, 0, angles: angles, width: width); return [void(0, 0, 0, 0, grow: 25)] }
            let r = check(b, rule("Direct", keys("Direct")))[0]
            #expect(r.objectsTested == 1 && r.violationCount == count, "\(angles) \(width): \(r)")
        }
    }

    /// An advanced-mode rule decides per land kind (VIA. Direct, THPAD. Relief, SMDPAD. NoConnect); a plain key beside the prefixed
    /// ones is not read; a plain-only rule applies Relief to all three. The SMD pad is in a bare void: touched by no copper, not tested.
    @Test func advancedKeys() {
        let b = board { b, c in
            b.vias.append(connectVia(-120, net: c.gnd)); b.pads.append(thPad(0, net: c.gnd)); b.pads.append(smd(120, net: c.gnd))
            spokes(&b, c, 0)
            return [void(0, 0, 0, 0, grow: 40), void(120, 0, 30, 30)]
        }
        let advanced = keys("Direct", prefix: "VIA.").merging(keys(prefix: "THPAD.")) { a, _ in a }.merging(keys("NoConnect", prefix: "SMDPAD.")) { a, _ in a }
        let r = check(b, rule("Advanced", advanced.merging(["CONNECTSTYLE": "Relief"]) { a, _ in a }))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 0, "\(r)")
        let plain = check(b, rule("Plain", keys()))[0]
        #expect(plain.objectsTested == 2 && sentences(plain) == [PrimitiveRef(.vias, 0): "Direct connection to the polygon; the rule asks Relief"], "\(plain)")
    }

    /// A priority-1 NoConnect rule whose scopes take some lands (every land has four spokes) before a Relief `All` at priority 2:
    /// InNet, InNetClass, InComponent (the U1 pad), IsVia, and the pour named on either side.
    @Test func scopes() {
        let b = board { b, c in
            b.vias.append(connectVia(-120, net: c.gnd)); b.pads.append(smd(0, net: c.gnd, component: c.u1)); b.vias.append(connectVia(120, net: c.gnd))
            for x in [-120.0, 0, 120] { spokes(&b, c, x) }
            return [void(-120, 0, 0, 0, grow: 25), void(0, 0, 30, 30), void(120, 0, 0, 0, grow: 25)]
        }
        for (scope1, scope2, governed) in [("InNet('GND')", "All", 3), ("InNetClass('Power')", "All", 3), ("InComponent('U1')", "All", 1), ("IsVia", "All", 2),
                                           ("IsNamedPolygon('GND pour')", "IsVia", 2), ("IsVia", "IsNamedPolygon('GND pour')", 2), ("IsVia", "IsNamedPolygon('Other')", 0),
                                           ("InNet('SIG')", "All", 0)] {
            let r = check(b, rule("Scoped", priority: 1, scope1: scope1, scope2: scope2, keys("NoConnect")), rule("All", priority: 2, keys()))
            #expect(r[0].objectsTested == governed && r[0].violationCount == governed && r[1].objectsTested == 3 - governed && r[1].violationCount == 0,
                    "\(scope1) / \(scope2): \(r)")
        }
    }

    /// A square pad turned 30 degrees with spokes at 45 degrees to its sides (through its corners) counts 4 entries; three are one
    /// violation.
    @Test func rotatedPadAnd45() {
        for (angles, count) in [([75.0, 165, 255, 345], 0), ([75.0, 165, 255], 1)] {
            let b = board { b, c in b.pads.append(smd(0, rotation: 30, net: c.gnd)); spokes(&b, c, 0, angles: angles); return [void(0, 0, 30, 30, rotation: 30)] }
            let r = check(b, rule("Relief", keys(angle: "45 Angle")))[0]
            #expect(r.objectsTested == 1 && r.violationCount == count, "\(angles): \(r)")
            if count == 1 { #expect(r.violations.first.map(sentence) == "Relief has 3 of 4 entries") }
        }
    }

    /// A hatched pour is not checked (one partial reason); a shelved or unpoured pour governs nothing.
    @Test func hatchedAndShelved() {
        func relief(_ b: inout Board, _ c: Ctx) -> [[ContourPoint]] { b.pads.append(smd(0, net: c.gnd, component: nil)); spokes(&b, c, 0, angles: [0]); return [void(0, 0, 30, 30)] }
        let hatched = check(board(hatch: "45Degree", relief), rule("Relief", keys()))[0]
        #expect(hatched.objectsTested == 0 && hatched.status == .partial(reason: "1 hatched polygons are not checked for Polygon Connect"), "\(hatched)")
        for b in [board(shelved: true, relief), board(poured: false) { b, c in b.pads.append(smd(0, net: c.gnd)); return [] }] {
            let r = check(b, rule("Relief", keys()))[0]
            #expect(r.status == .checked && r.objectsTested == 0, "\(r)")
        }
    }

    /// Refused rules are not checked with the reason and shadow the rule below (partial); ASCII rules have no saved fields.
    @Test func refusals() {
        let b = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0); return [void(0, 0, 30, 30)] }
        for (fields, reason) in [(keys("Weird"), "CONNECTSTYLE Weird is not modelled"), (keys(entries: 0), "RELIEFENTRIES 0 is not a whole number of at least 1"),
                                 (keys().merging(["AIRGAPWIDTH": "-1mil"]) { $1 }, "AIRGAPWIDTH is unreadable or negative"),
                                 (keys().merging(["RELIEFCONDUCTORWIDTH": "wide"]) { $1 }, "RELIEFCONDUCTORWIDTH is unreadable or negative"),
                                 (keys(gap: 0), "AIRGAPWIDTH is too small to measure a relief"),
                                 (keys(prefix: "VIA.").merging(keys(prefix: "SMDPAD.")) { a, _ in a }.merging(["THPAD.CONNECTSTYLE": "Spokes"]) { $1 }, "CONNECTSTYLE Spokes is not modelled")] {
            let r = check(b, rule("Bad", priority: 1, fields), rule("Next", priority: 2, keys()))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].objectsTested == 0, "\(reason): \(r[0])")
            #expect(r[1].status == .partial(reason: "the higher-priority rule Bad is not checked") && r[1].objectsTested == 1, "\(reason): \(r[1])")
        }
        var ascii = rule("Ascii", keys())
        ascii.native = []
        #expect(check(b, ascii)[0].status == .notChecked(reason: "the rule's saved fields are not available (ASCII PcbDoc)"))
    }

    /// Altium's waiver names the land and the pour (`Pad`-`Poly`, the violation's two objects, Likely): the violation is waived;
    /// one naming the land alone names neither the key (land and pour) nor the objects: it stays open.
    @Test func waiverMarksWaived() {
        var b = board { b, c in b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0, angles: [0, 180]); return [void(0, 0, 30, 30)] }
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Pad", index: 0), .init(kind: "Poly", index: 0)])]
        let r = check(b, rule("Relief", keys()))[0]
        #expect(r.status == .checked && r.violationCount == 0 && r.waivedCount == 1, "\(r)")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Pad", index: 0)])]
        #expect(check(b, rule("Relief", keys()))[0].waivedCount == 0)
    }

    /// Unary: "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("PolygonConnect") && PcbRuleCheck.unary("polygonconnect"))
    }

    /// For every land in the pour, the DRC governs it by the rule (and style) the pour engine's `connectRule` picks.
    @Test func samePourAsEngine() throws {
        var b = board { b, c in
            b.vias.append(connectVia(-120, net: c.gnd)); b.pads.append(smd(0, net: c.gnd, component: c.u1)); b.pads.append(thPad(120, net: c.gnd))
            return []
        }
        let advanced = keys("Direct", prefix: "VIA.").merging(keys(prefix: "THPAD.")) { a, _ in a }.merging(keys("NoConnect", prefix: "SMDPAD.")) { a, _ in a }
        let rules = [rule("Comp", priority: 1, scope1: "IsNamedPolygon('GND pour')", scope2: "InComponent('U1')", keys("Direct")), rule("Adv", priority: 2, advanced),
                     rule("All", priority: 3, keys())]
        b.rules = PcbRules(rules: rules, issues: [])
        let engine = PcbPour(b, copper: PcbCopper(b, scene: PCBScene(b)), oracle: PcbRuleOracle(b, rules: rules), boardOutline: [])
        let drc = PcbDrc(b, scene: PCBScene(b), rules: rules)
        var compared = 0
        for land in engine.lands where [.smdPad, .thPad, .via].contains(land.kind) && land.layer == top {
            let mine = try #require(drc.oracle.polygonConnects.first { $0.connect.takes(drc.evaluator.object(land.ref), pour: 0) })
            let theirs = try #require(engine.connectRule(for: land, pour: 0))
            #expect(mine.name == theirs.name && mine.connect.styles[land.kind]?.style == theirs.styles[land.kind]?.style, "\(land.ref)")
            compared += 1
        }
        #expect(compared == 3)
        #expect(drc.report().results.map(\.objectsTested) == [1, 2, 0])
    }

    /// Live: a via moved out of its relief, a spoke piece removed, a piece added, a via added: the advanced state equals a fresh run
    /// and `preview` equals the entries `advanced` adds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Relief", keys())]
        var ctx: Ctx!
        let board = board { b, c in
            ctx = c
            b.vias.append(connectVia(-120, net: c.gnd)); b.pads.append(smd(0, net: c.gnd))
            spokes(&b, c, -120); spokes(&b, c, 0)
            return [void(-120, 0, 0, 0, grow: 25), void(0, 0, 30, 30), void(120, 0, 0, 0, grow: 25)]
        }
        var state = fresh(board, rules)
        #expect(state.violations.isEmpty, "\(state.violations)")
        let steps: [(String, BoardDelta, Int)] = [
            ("the via moved out of its relief", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(connectVia(-120, 80, net: ctx.gnd))]), 1),
            ("a spoke of the pad removed", BoardDelta(removed: [PrimitiveRef(.tracks, 4)]), 2),
            ("the spoke added back", BoardDelta(added: [.init(.track(spoke(ctx, 0, 0, 0)))]), 1),
            ("a spoke changed (1 mil wider)", BoardDelta(changed: [PrimitiveRef(.tracks, 5): .track(spoke(ctx, 0, 0, 90, width: 11))]), 1),
            ("a via added in the bare void (not tested)", BoardDelta(added: [.init(.via(connectVia(120, net: ctx.gnd)))]), 1),
            ("a via added in solid copper", BoardDelta(added: [.init(.via(connectVia(60, 120, net: ctx.gnd)))]), 2),
        ]
        var current = board
        for (label, delta, expected) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.violations.count == expected, "\(label): \(advanced.violations.values.map(sentence))")
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
    }

    /// drag-perf: a preview whose delta reshapes the governed pour (`polygonReshaped`, its pieces removed) leaves that pour out: none
    /// of its lands decided again (`WorkCount.drcConnectPours` 0), no violation; the commit equals a full pass on the new board. A
    /// spoke removed alone (the polygon not edited) still decides its pour's lands (1).
    @Test func reshapedPourPreviewIsBounded() throws {
        let rules = [rule("Relief", keys())]
        var ctx: Ctx!
        let board = board { b, c in
            ctx = c
            b.pads.append(smd(0, net: c.gnd)); spokes(&b, c, 0, angles: [0, 90, 180])
            return [void(0, 0, 30, 30)]
        }
        let state = fresh(board, rules)
        #expect(state.violations.count == 1, "\(state.violations)")
        #if DEBUG
        WorkCount.track(board.document)
        defer { WorkCount.untrack(board.document) }
        #endif
        let outline = [ShapeVertex(x: -210 * mil, y: -200 * mil), .init(x: 200 * mil, y: -200 * mil), .init(x: 200 * mil, y: 210 * mil), .init(x: -200 * mil, y: 200 * mil)]
        // The spokes go with the edit; the region stays (this generated board has no shape-based region twins to remove it with).
        let reshape = try BoardDelta.polygonReshaped(ctx.pour, outline: outline, in: board, pieces: [PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1), PrimitiveRef(.tracks, 2)])
        let next = try reshape.applied(to: board).board, reference = fresh(next, rules)  // a refused delta would preview nothing for that alone
        #expect(state.preview(reshape).isEmpty)
        #if DEBUG
        #expect(WorkCount.count(.drcConnectPours, board.document) == 0)
        #endif
        let committed = state.advanced(to: next, index: SpatialIndex(next)) ?? reference  // a polygon row change rebuilds the state
        expectSameViolations(committed.violations, reference.violations, "reshaped")
        let spoke = BoardDelta(removed: [PrimitiveRef(.tracks, 0)])
        #expect(state.preview(spoke).map(sentence) == ["Relief has 2 of 4 entries"])
        #if DEBUG
        #expect(WorkCount.count(.drcConnectPours, board.document) == 1)
        #endif
    }

    /// Corpus smoke: binary PcbDocs with pours and a PolygonConnect rule run without a crash; counts and time printed, never asserted.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var ran = 0
        for url in files where ran < 3 {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && $0.kind == "PolygonConnect" }
            guard !rules.isEmpty, !PcbDrc.connectPours(board).isEmpty else { continue }
            ran += 1
            let clock = ContinuousClock(), scene = PCBScene(board)
            var drc: PcbDrc!
            let run = clock.measure { drc = PcbDrc(board, scene: scene, rules: rules) }
            var again = drc!
            let stage = clock.measure { again.fullPolygonConnect() }  // the PolygonConnect stage alone, on the built state
            let report = drc.report()
            print("polygon connect \(url.lastPathComponent) (state \(run), stage alone \(stage)): "
                  + report.results.map { "\($0.rule) \($0.status): \($0.objectsTested) tested, \($0.violationCount) violations" }.joined(separator: "; "))
            let all = report.results.flatMap(\.violations)
            let top = Dictionary(grouping: all.map(sentence)) { $0 }.mapValues(\.count).sorted { $0.value > $1.value }.prefix(3)
            print("  top: " + top.map { "\($0.value) x \($0.key)" }.joined(separator: "; "))
            for v in all.prefix(3) {
                print("  e.g. \(v.rule) \(v.objects.first.map { "\($0)" } ?? "") at (\(Int(v.location.x / 10_000)), \(Int(v.location.y / 10_000))) mil: \(sentence(v)) measured \(v.measured) required \(v.required)")
            }
        }
        if ran == 0 { try Test.cancel("no binary PcbDoc with a solid pour and a PolygonConnect rule under \(Corpus.root.path)") }
    }
}
