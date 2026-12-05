import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

// B3 drc-holes A1: HoleSize and MinimumAnnularRing on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
private let mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003)

private func rule(_ kind: String, _ name: String, priority: Int = 1, scope1: String = "All", scope2: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A board on `layers` with nets GND and SIG (net class Power: GND) and component U1; `build` adds the holes.
private func board(_ layers: [PcbLayer] = [top, bottom], _ build: (inout Board, NetID, NetID, ComponentID) -> Void) -> Board {
    var b = Board()
    for (i, layer) in layers.enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    build(&b, gnd, sig, u1)
    return b
}

/// `extra`: ticks added to the hole (the tolerance band).
private func holeVia(_ b: inout Board, x: Int64, hole: Int64, extra: Int64 = 0, diameter: Int64 = 30, net: NetID? = nil, removed: UInt32? = 0,
                     layerDiameters: [Int64]? = nil, start: PcbLayer = top, end: PcbLayer = bottom) {
    b.vias.append(Via(header: .init(layer: multi, net: net), x: x * mil, y: 0, diameter: diameter * mil, holeSize: hole * mil + extra, startLayer: start, endLayer: end,
                      nativeStackMode: layerDiameters == nil ? nil : 2, removedLands: removed, layerDiameters: layerDiameters))
}

/// A pad stack with a hole shape, slot length, per-slot centre offset (x) and removed copper slots.
private func stack(holeShape: UInt8 = 0, slotLength: Int64 = 0, slotRotation: Double = 0, offsetX: Int64 = 0, removed: Set<Int> = []) -> PadStack {
    PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: holeShape, slotLength: slotLength * mil, slotRotation: slotRotation,
             offsetX: [Int64](repeating: offsetX * mil, count: 32), offsetY: [Int64](repeating: 0, count: 32), roundedRectangle: false,
             alternativeShape: [], cornerRadius: [], removed: removed.isEmpty ? [] : (0..<32).map(removed.contains), entries: [])
}

private func waive(_ rule: Int, _ objects: [(String, UInt32)]) -> PCBWaivedViolation {
    PCBWaivedViolation(rule: rule, objects: objects.map { .init(kind: $0.0, index: $0.1) })
}

/// A 4 mil track on Mid-Layer 1 from (x1, y1) to (x2, y2) mil.
private func midTrack(_ b: inout Board, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, net: NetID) {
    func t(_ v: Double) -> Int64 { Int64((v * Double(mil)).rounded()) }
    b.tracks.append(Track(header: .init(layer: mid1, net: net), startX: t(x1), startY: t(y1), endX: t(x2), endY: t(y2), width: 4 * mil))
}

/// DF-34: a GND via at the origin (12 mil hole, 24 mil land) whose Mid-Layer 1 land is removed unless `kept`, and a 4 mil track on
/// Mid-Layer 1 at `y` mil, of SIG or (`sameNet`) GND.
private func barrelBoard(y: Double, kept: Bool = false, sameNet: Bool = false) -> Board {
    board([top, mid1, mid2, bottom]) { b, gnd, sig, _ in
        holeVia(&b, x: 0, hole: 12, diameter: 24, net: gnd, removed: kept ? 0 : 1 << 1)
        midTrack(&b, -50, y, 50, y, net: sameNet ? gnd : sig)
    }
}

private func holePad(_ b: inout Board, x: Int64, hole: Int64, size: (Int64, Int64) = (60, 60), bottomSize: (Int64, Int64)? = nil, layer: PcbLayer = multi,
                     plated: Bool = true, net: NetID? = nil, component: ComponentID? = nil, stack padStack: PadStack? = nil, rotation: Double = 0) {
    let land = PadShape(shape: 1, sizeX: size.0 * mil, sizeY: size.1 * mil)
    let low = bottomSize.map { PadShape(shape: 1, sizeX: $0.0 * mil, sizeY: $0.1 * mil) } ?? land
    var index: UInt32?
    if let padStack { index = UInt32(b.padStacks.count); b.padStacks.append(padStack) }
    b.pads.append(Pad(header: .init(layer: layer, net: net, component: component), designator: "\(b.pads.slotCount + 1)", x: x * mil, y: 0,
                      top: land, middle: land, bottom: low, holeSize: hole * mil, rotation: rotation, plated: plated, stackMode: bottomSize == nil ? 0 : 1, stack: index))
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func ref(_ v: PcbRuleCheck.Violation) -> PrimitiveRef? { if case .primitive(_, let r) = v.objects.first { r } else { nil } }

@Suite struct PcbHoleCheckTests {
    /// Absolute limits: the minimum against the hole width, the maximum against the largest dimension (a slot's length); plated
    /// or not alike; an SMD pad is not tested.
    @Test func holeSizeAbsolute() throws {
        let b = board { b, _, _, _ in
            holeVia(&b, x: 0, hole: 8); holeVia(&b, x: 100, hole: 10)
            holePad(&b, x: 200, hole: 41); holePad(&b, x: 300, hole: 20, stack: stack(holeShape: 2, slotLength: 50))
            holePad(&b, x: 400, hole: 8, plated: false); holePad(&b, x: 500, hole: 0, layer: top)
        }
        let r = check(b, rule("HoleSize", "Holes", ["MINLIMIT": "10mil", "MAXLIMIT": "40mil"]))[0]
        #expect(r.status == .checked && r.objectsTested == 5 && r.violationCount == 4, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(found[PrimitiveRef(.vias, 0)].map { $0.measured == Double(8 * mil) && $0.required == Double(10 * mil) && $0.layer == multi } == true)
        #expect(found[PrimitiveRef(.vias, 1)] == nil)
        #expect(found[PrimitiveRef(.pads, 0)].map { $0.measured == Double(41 * mil) && $0.required == Double(40 * mil) } == true)
        #expect(found[PrimitiveRef(.pads, 1)].map { $0.measured == Double(50 * mil) && $0.required == Double(40 * mil) } == true, "the slot's length")
        #expect(found[PrimitiveRef(.pads, 2)]?.measured == Double(8 * mil), "unplated")
        #expect(found[PrimitiveRef(.vias, 0)].map { PcbRuleCheck.sentence($0, kind: "HoleSize") } == "Hole 8 mil is below the 10 mil minimum")
        #expect(found[PrimitiveRef(.pads, 1)].map { PcbRuleCheck.sentence($0, kind: "HoleSize") } == "Slot 50 mil is above the 40 mil maximum")
        // The legacy RULEKIND reads the same; min above max is refused.
        #expect(check(b, rule("MaxMinHoleSize", "Old", ["MINLIMIT": "10mil", "MAXLIMIT": "40mil"]))[0].violationCount == 4)
        #expect(check(b, rule("HoleSize", "Bad", ["MINLIMIT": "50mil", "MAXLIMIT": "40mil"]))[0].status == .notChecked(reason: "MINLIMIT is above MAXLIMIT"))
    }

    /// Percent: the hole width against the via diameter (85 % breaks an 80 % maximum, 80 % does not).
    @Test func holeSizePercent() {
        let b = board { b, _, _, _ in holeVia(&b, x: 0, hole: 17, diameter: 20); holeVia(&b, x: 100, hole: 16, diameter: 20) }
        let r = check(b, rule("HoleSize", "Pct", ["ABSOLUTEVALUES": "FALSE", "MINPERCENT": "20.000", "MAXPERCENT": "80.000", "MINLIMIT": "1mil", "MAXLIMIT": "2mil"]))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 1, "\(r)")
        #expect(r.violations.first.map { ref($0) == PrimitiveRef(.vias, 0) && $0.measured == Double(17 * mil) && $0.required == Double(16 * mil) } == true)
        #expect(check(b, rule("HoleSize", "NoPct", ["ABSOLUTEVALUES": "FALSE"]))[0].status == .notChecked(reason: "no readable MINPERCENT and MAXPERCENT"))
    }

    /// Ring per land: a via's (diameter - hole) / 2, an oval pad's narrow axis on the layer of its smallest land, a hole offset
    /// shrinking it; a removed inner land is not measured.
    @Test func minimumAnnularRing() throws {
        let ring = rule("MinimumAnnularRing", "Ring", ["MINIMUMRING": "5mil"])
        let b = board { b, _, _, _ in
            holeVia(&b, x: 0, hole: 12, diameter: 20); holeVia(&b, x: 100, hole: 10, diameter: 20)
            holePad(&b, x: 200, hole: 22, size: (60, 30), bottomSize: (60, 40))
            holePad(&b, x: 300, hole: 46, stack: stack(offsetX: 3)); holePad(&b, x: 400, hole: 46)
        }
        let r = check(b, ring)[0]
        #expect(r.status == .checked && r.objectsTested == 5 && r.violationCount == 3, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(found[PrimitiveRef(.vias, 0)].map { $0.measured == Double(4 * mil) && $0.required == Double(5 * mil) && $0.layer == multi } == true)
        #expect(found[PrimitiveRef(.vias, 1)] == nil && found[PrimitiveRef(.pads, 2)] == nil)
        #expect(found[PrimitiveRef(.pads, 0)].map { $0.measured == Double(4 * mil) && $0.layer == top } == true, "\(found[PrimitiveRef(.pads, 0)].map { "\($0)" } ?? "none")")
        #expect(found[PrimitiveRef(.pads, 1)].map { abs($0.measured - Double(4 * mil)) < 1 } == true, "the 3 mil offset")
        #expect(found[PrimitiveRef(.pads, 0)].map { PcbRuleCheck.sentence($0, kind: "MinimumAnnularRing") } == "Annular ring 4 mil on Top Layer is below the 5 mil minimum")
        // A 12 mil land on Mid-Layer 1 (ring 1 mil): measured there, not once removed.
        let diameters = (0..<32).map { $0 == 1 ? 12 * mil : 20 * mil }
        for (removed, count) in [(UInt32(0), 1), (UInt32(1 << 1), 0)] {
            let inner = board([top, mid1, mid2, bottom]) { b, _, _, _ in holeVia(&b, x: 0, hole: 10, diameter: 20, removed: removed, layerDiameters: diameters) }
            let result = check(inner, ring)[0]
            #expect(result.violationCount == count && (count == 0 || result.violations.first?.layer == mid1 && result.violations.first?.measured == Double(mil)), "\(result)")
        }
    }

    /// drc-view U4 (C2, a real board's NPTH mounting holes): an unplated pad whose land equals its hole has no ring, so it is not
    /// measured; an unplated pad with a real 2 mil ring and a plated pad whose land equals its hole stay reported.
    @Test func unplatedLandNoBiggerThanItsHoleIsNoRing() throws {
        let b = board { b, _, _, _ in
            holePad(&b, x: 0, hole: 120, size: (120, 120), plated: false)
            holePad(&b, x: 300, hole: 40, size: (44, 44), plated: false)
            holePad(&b, x: 600, hole: 40, size: (40, 40))
        }
        let r = check(b, rule("MinimumAnnularRing", "Ring", ["MINIMUMRING": "5mil"]))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && Set(r.violations.compactMap(ref)) == [PrimitiveRef(.pads, 1), PrimitiveRef(.pads, 2)], "\(r)")
    }

    /// The first rule by priority whose scope matches a hole governs it: InNet, InNetClass and InComponent before All.
    @Test func scopes() {
        for (scope, label) in [("InNet('GND')", "net"), ("InNetClass('Power')", "class"), ("InComponent('U1')", "component")] {
            let b = board { b, gnd, sig, u1 in
                if label == "component" {
                    holePad(&b, x: 0, hole: 15, component: u1); holePad(&b, x: 100, hole: 15)
                } else {
                    holeVia(&b, x: 0, hole: 15, net: gnd); holeVia(&b, x: 100, hole: 15, net: sig)
                }
            }
            let r = check(b, rule("HoleSize", "Strict", priority: 1, scope1: scope, ["MINLIMIT": "20mil", "MAXLIMIT": "100mil"]),
                          rule("HoleSize", "Loose", priority: 2, ["MINLIMIT": "10mil", "MAXLIMIT": "100mil"]))
            #expect(r[0].objectsTested == 1 && r[0].violationCount == 1 && r[1].objectsTested == 1 && r[1].violationCount == 0, "\(label): \(r)")
            #expect(r[0].violations.first.flatMap(ref)?.slot == 0, "\(label)")
        }
    }

    /// Live: moving, resizing the hole of, removing and appending vias and pads keeps the advanced state equal to a fresh run
    /// (violations and objects tested), and `preview` equals the entries `advanced` adds.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Clearance", "Clr", ["GAP": "10mil"]), rule("HoleSize", "Holes", ["MINLIMIT": "6mil", "MAXLIMIT": "10mil"]),
                     rule("MinimumAnnularRing", "Ring", ["MINIMUMRING": "5mil"])]
        let (board, a, b) = connectedBoard()
        var state = fresh(board, rules)
        #expect(state.report().results[1].objectsTested == 5 && state.report().results[2].objectsTested == 5)
        var wide = via(100, 0, net: a); wide.holeSize = 12 * mil
        var drilled = pad(0, 100, net: b, designator: "3"); drilled.holeSize = 4 * mil
        let steps: [(String, BoardDelta)] = [
            ("move the via", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(500, 500, net: a))])),
            ("resize the via's hole", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(wide)])),
            ("resize a pad's hole", BoardDelta(changed: [PrimitiveRef(.pads, 2): .pad(drilled)])),
            ("append a via and a pad", BoardDelta(added: [.init(.via(wide)), .init(.pad(pad(700, 700, net: b, hole: 30, designator: "5")))])),
            ("remove the via and a pad", BoardDelta(removed: [PrimitiveRef(.vias, 0), PrimitiveRef(.pads, 1)])),
        ]
        var current = board
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let added = advanced.violations.filter { before[$0.key] != $0.value && $0.key.rule != 0 }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.filter { $0.key.rule != 0 }.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
        #expect(state.violations.keys.contains { $0.rule == 2 } && state.violations.keys.contains { $0.rule == 1 }, "\(state.violations.keys)")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKinds() {
        #expect(["Width", "HoleSize", "MaxMinHoleSize", "MinimumAnnularRing", "Height", "MaxMinHeight"].allSatisfy(PcbRuleCheck.unary) && !PcbRuleCheck.unary("Clearance"))
        #expect(!PcbRuleCheck.unary("HoleToHoleClearance"))
    }

    /// The limits themselves are clean (a 40 mil hole under a 40 mil maximum); the 40-tick tolerance: 30 ticks under the minimum is
    /// clean, 50 ticks is a violation.
    @Test func holeSizeLimitAndTolerance() {
        let b = board { b, _, _, _ in
            holeVia(&b, x: 0, hole: 40); holeVia(&b, x: 100, hole: 10, extra: -30); holeVia(&b, x: 200, hole: 10, extra: -50)
        }
        let r = check(b, rule("HoleSize", "Holes", ["MINLIMIT": "10mil", "MAXLIMIT": "40mil"]))[0]
        #expect(r.objectsTested == 3 && r.violationCount == 1 && r.violations.first.flatMap(ref) == PrimitiveRef(.vias, 2), "\(r)")
    }

    /// A square hole's ring (60 mil land, 40 mil square: 10), a slot turned across its land by the stack's slot rotation on a
    /// rotated pad (60 x 40 land, 10 x 40 slot: the slot's ends reach the land's narrow edges, ring 0), and percent mode on a pad
    /// (the smallest land dimension: a 25 mil hole in a 60 x 40 land breaks a 50 % maximum, 20 mil).
    @Test func ringShapesAndPercentPad() {
        let b = board { b, _, _, _ in
            holePad(&b, x: 0, hole: 40, stack: stack(holeShape: 1))
            holePad(&b, x: 200, hole: 10, size: (60, 40), stack: stack(holeShape: 2, slotLength: 40, slotRotation: 90), rotation: 90)
        }
        let r = check(b, rule("MinimumAnnularRing", "Ring", ["MINIMUMRING": "12mil"]))[0]
        let found = Dictionary(uniqueKeysWithValues: r.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(r.violationCount == 2, "\(r)")
        #expect(found[PrimitiveRef(.pads, 0)].map { abs($0.measured - Double(10 * mil)) < 1 } == true, "square: \(found)")
        #expect(found[PrimitiveRef(.pads, 1)].map { abs($0.measured) < 1 } == true, "turned slot: \(found)")
        let pct = board { b, _, _, _ in holePad(&b, x: 0, hole: 25, size: (60, 40)); holePad(&b, x: 200, hole: 20, size: (60, 40)) }
        let p = check(pct, rule("HoleSize", "Pct", ["ABSOLUTEVALUES": "FALSE", "MINPERCENT": "10", "MAXPERCENT": "50"]))[0]
        #expect(p.objectsTested == 2 && p.violationCount == 1 && p.violations.first.map { ref($0) == PrimitiveRef(.pads, 0) && $0.required == Double(20 * mil) } == true, "\(p)")
    }

    /// drc-view U3: a hole size's two ends across the hole (a slot's length along it), a ring's from the hole to the land edge on
    /// the thinner side, a hole-to-hole gap's on the two hole edges; `measured` apart, overlapping holes none.
    @Test func closestPoints() throws {
        let m = Double(mil)
        func p(_ x: Double, _ y: Double) -> ScenePoint { ScenePoint(x: x * m, y: y * m) }
        func holds(_ v: PcbRuleCheck.Violation) -> Bool { v.closest.map { abs(hypot($0.b.x - $0.a.x, $0.b.y - $0.a.y) - v.measured) <= 1 } == true }
        let sizes = board { b, _, _, _ in holeVia(&b, x: 0, hole: 8); holePad(&b, x: 300, hole: 20, stack: stack(holeShape: 2, slotLength: 50)) }
        let size = check(sizes, rule("HoleSize", "Holes", ["MINLIMIT": "10mil", "MAXLIMIT": "40mil"]))[0]
        let bySize = Dictionary(uniqueKeysWithValues: size.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(size.violations.count == 2 && size.violations.allSatisfy(holds))
        #expect(bySize[PrimitiveRef(.vias, 0)]?.closest == .init(p(0, -4), p(0, 4)) && bySize[PrimitiveRef(.pads, 0)]?.closest == .init(p(275, 0), p(325, 0)))
        // A 46 mil hole offset 3 mil in a 60 mil land: the 4 mil ring along x, on the offset side.
        let rings = board { b, _, _, _ in holeVia(&b, x: 0, hole: 12, diameter: 20); holePad(&b, x: 300, hole: 46, stack: stack(offsetX: 3)) }
        let ring = check(rings, rule("MinimumAnnularRing", "Ring", ["MINIMUMRING": "5mil"]))[0]
        let byRing = Dictionary(uniqueKeysWithValues: ring.violations.compactMap { v in ref(v).map { ($0, v) } })
        #expect(ring.violations.count == 2 && ring.violations.allSatisfy(holds))
        #expect(byRing[PrimitiveRef(.vias, 0)]?.closest == .init(p(6, 0), p(10, 0)))
        let offset = try #require(byRing[PrimitiveRef(.pads, 0)]?.closest)
        #expect(abs(abs(offset.b.x - offset.a.x) - 4 * m) < 1 && abs(offset.a.y) < 1e-6 && abs(offset.b.y) < 1e-6, "\(offset)")
        for (x, ends) in [(Int64(19), Optional(PcbRuleCheck.Violation.Closest(p(5, 0), p(14, 0)))), (5, nil)] {
            let pair = board { b, _, _, _ in holeVia(&b, x: 0, hole: 10); holeVia(&b, x: x, hole: 10) }
            let v = try #require(check(pair, rule("HoleToHoleClearance", "H2H", ["GAP": "10mil"]))[0].violations.first)
            #expect(v.closest == ends && (ends == nil || holds(v)), "\(x): \(v)")
        }
    }

    // MARK: HoleToHoleClearance (A2)

    /// Edge to edge between the hole outlines: 9 mil under a 10 mil GAP is one violation, 10 mil none, overlapping holes measure 0.
    @Test func holeToHoleGap() {
        for (x, count, measured) in [(Int64(19), 1, 9.0), (20, 0, 0), (5, 1, 0)] {
            let b = board { b, _, _, _ in holeVia(&b, x: 0, hole: 10); holeVia(&b, x: x, hole: 10) }
            let r = check(b, rule("HoleToHoleClearance", "H2H", ["GAP": "10mil"]))[0]
            #expect(r.status == .checked && r.pairsTested == 1 && r.violationCount == count, "\(x): \(r)")
            guard let v = r.violations.first else { continue }
            #expect(abs(v.measured - measured * Double(mil)) < 1 && v.required == Double(10 * mil) && v.layer == multi && v.objects.count == 2, "\(x): \(v)")
            if x == 19 {
                #expect(PcbRuleCheck.sentence(v, kind: "HoleToHoleClearance") == "Holes 9 mil apart, 10 mil required")
                #expect(abs(v.location.x - Double(19 * mil) / 2) <= 1, "the midpoint of the closest points: \(v.location)")
            }
        }
    }

    /// Plated against unplated pad holes, a slot against a round hole (measured from the slot's end), a square hole, a square
    /// turned 45 degrees with its pad (its corner): each 10 mil (the turned square 25 - 10 * sqrt 2) under a 15 mil GAP.
    @Test func holeToHoleShapes() {
        let cases: [(String, Double, (inout Board) -> Void)] = [
            ("plated and unplated", 10, { holePad(&$0, x: 0, hole: 20); holePad(&$0, x: 30, hole: 20, plated: false) }),
            ("slot and round", 10, { holePad(&$0, x: 0, hole: 10, stack: stack(holeShape: 2, slotLength: 50)); holeVia(&$0, x: 40, hole: 10) }),
            ("square and round", 10, { holePad(&$0, x: 0, hole: 20, stack: stack(holeShape: 1)); holeVia(&$0, x: 25, hole: 10) }),
            ("turned square and round", 25 - 10 * 2.0.squareRoot(), { holePad(&$0, x: 0, hole: 20, stack: stack(holeShape: 1), rotation: 45); holeVia(&$0, x: 30, hole: 10) }),
        ]
        for (label, measured, build) in cases {
            let b = board { b, _, _, _ in build(&b) }
            let r = check(b, rule("HoleToHoleClearance", "H2H", ["GAP": "15mil"]))[0]
            #expect(r.pairsTested == 1 && r.violationCount == 1 && r.violations.first.map { abs($0.measured - measured * Double(mil)) < 2 } == true, "\(label): \(r)")
        }
    }

    /// Holes are mechanical: one net, two nets and no net alike.
    @Test func holeToHoleNets() {
        for label in ["same net", "different nets", "no net"] {
            let b = board { b, gnd, sig, _ in
                holeVia(&b, x: 0, hole: 10, net: label == "no net" ? nil : gnd)
                holeVia(&b, x: 19, hole: 10, net: label == "same net" ? gnd : label == "no net" ? nil : sig)
            }
            #expect(check(b, rule("HoleToHoleClearance", "H2H", ["GAP": "10mil"]))[0].violationCount == 1, "\(label)")
        }
    }

    /// Spans: stacked microvias (sharing exactly one copper layer) are not checked unless ALLOWSTACKEDMICROVIAS is FALSE; spans
    /// sharing no layer never are; a through via and a blind via sharing two layers always are.
    @Test func holeToHoleSpans() {
        let cases: [([String: String], [PcbLayer], Int)] = [
            ([:], [top, mid1, mid1, mid2], 0), (["ALLOWSTACKEDMICROVIAS": "TRUE"], [top, mid1, mid1, mid2], 0),
            (["ALLOWSTACKEDMICROVIAS": "FALSE"], [top, mid1, mid1, mid2], 1), (["ALLOWSTACKEDMICROVIAS": "FALSE"], [top, mid1, mid2, bottom], 0),
            ([:], [top, bottom, top, mid1], 1),
        ]
        for (fields, spans, count) in cases {
            let b = board([top, mid1, mid2, bottom]) { b, _, _, _ in
                holeVia(&b, x: 0, hole: 4, start: spans[0], end: spans[1]); holeVia(&b, x: 0, hole: 4, start: spans[2], end: spans[3])
            }
            let r = check(b, rule("HoleToHoleClearance", "H2H", fields.merging(["GAP": "10mil"]) { $1 }))[0]
            #expect(r.pairsTested == count && r.violationCount == count && r.violations.allSatisfy { $0.measured == 0 }, "\(fields) \(spans): \(r)")
        }
    }

    /// The first rule by priority whose scopes match the pair either way round governs it: a GND (or Power, or U1) hole 10 mil from
    /// another breaks the priority-1 20 mil rule; two other holes 10 mil apart fall to the 10 mil rule (counted: within its GAP) and pass.
    @Test func holeToHoleScopes() {
        for (scope, label) in [("InNet('GND')", "net"), ("InNetClass('Power')", "class"), ("InComponent('U1')", "component")] {
            for governed in [true, false] {
                let b = board { b, gnd, sig, u1 in
                    if label == "component" {
                        holePad(&b, x: 0, hole: 10, component: governed ? u1 : nil); holePad(&b, x: 20, hole: 10)
                    } else {
                        holeVia(&b, x: 0, hole: 10, net: sig); holeVia(&b, x: 20, hole: 10, net: governed ? gnd : sig)
                    }
                }
                let r = check(b, rule("HoleToHoleClearance", "Strict", priority: 1, scope1: scope, ["GAP": "20mil"]),
                              rule("HoleToHoleClearance", "Loose", priority: 2, ["GAP": "10mil"]))
                let expected = governed ? (1, 1, 0) : (0, 0, 1)
                #expect((r[0].pairsTested, r[0].violationCount, r[1].pairsTested) == expected && r[1].violationCount == 0, "\(label) \(governed): \(r)")
            }
        }
    }

    /// Live: moving a via out of and into a neighbour's gap, resizing holes, appending and removing keeps the advanced state equal to
    /// a fresh run (violations and pairs tested), and `preview` equals the entries `advanced` adds.
    @Test func holeToHoleAdvancedAndPreview() throws {
        let rules = [rule("Clearance", "Clr", ["GAP": "10mil"]), rule("HoleToHoleClearance", "H2H", ["GAP": "100mil"])]
        let (board, a, b) = connectedBoard()
        var state = fresh(board, rules)
        #expect(state.report().results[1].violationCount == 4, "\(state.report().results[1])")
        var wide = via(100, 0, net: a); wide.holeSize = 12 * mil
        var drilled = pad(0, 100, net: b, designator: "3"); drilled.holeSize = 4 * mil
        let steps: [(String, BoardDelta)] = [
            ("move the via away", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(500, 500, net: a))])),
            ("move the via near a pad", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(250, 0, net: a))])),
            ("move back with a wider hole", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(wide)])),
            ("resize a pad's hole", BoardDelta(changed: [PrimitiveRef(.pads, 2): .pad(drilled)])),
            ("append a via and a pad", BoardDelta(added: [.init(.via(via(150, 50, net: b))), .init(.pad(pad(700, 700, net: b, hole: 30, designator: "5")))])),
            ("remove the via and a pad", BoardDelta(removed: [PrimitiveRef(.vias, 0), PrimitiveRef(.pads, 1)])),
            // Two holes 100 mil apart (within the GAP) removed in one step: their pair is counted once, from either side.
            ("remove two near pads", BoardDelta(removed: [PrimitiveRef(.pads, 2), PrimitiveRef(.pads, 3)])),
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
        #expect(!state.violations.keys.contains { $0.rule == 1 }, "the last near holes are gone: \(state.violations.keys)")
    }

    /// An unreadable or negative GAP refuses the rule; a saved waiver naming the two holes of a rule waives their pair.
    @Test func holeToHoleRefusalsAndWaivers() {
        var b = board { b, _, _, _ in holeVia(&b, x: 0, hole: 10); holeVia(&b, x: 19, hole: 10) }
        for gap in ["wide", "-1mil"] {
            let r = check(b, rule("HoleToHoleClearance", "H2H", ["GAP": gap]))[0]
            #expect(r.status == .notChecked(reason: "no readable GAP"), "\(gap): \(r.status)")
        }
        #expect(check(b, rule("HoleToHoleClearance", "H2H", ["GAP": "10mil"]))[0].violationCount == 1)
        b.waivedViolations = [waive(1, [("Via", 1), ("Via", 0)])]
        let waived = check(b, rule("HoleToHoleClearance", "H2H", ["GAP": "10mil"]))[0]
        #expect(waived.status == .checked && waived.pairsTested == 1 && waived.violationCount == 0, "\(waived)")
    }

    // MARK: Clearance to plated barrels at removed inner lands (A3, DF-34)

    /// Where the via's Mid-Layer 1 land is removed its barrel (the 12 mil hole) is copper: a SIG track 8 mil from it under a 10 mil
    /// rule is one violation on Mid-Layer 1 naming the track and the via, 10 mil is clean; with the land kept the land governs (2
    /// mil). No removed-land reason is left; a waiver of the pair waives it.
    @Test func barrelClearance() throws {
        let clr = rule("Clearance", "Clr", ["GAP": "10mil"])
        var near = barrelBoard(y: 16)
        let r = check(near, clr)[0]
        #expect(r.status == .checked && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(v.layer == mid1 && abs(v.measured - Double(8 * mil)) < 2 && v.required == Double(10 * mil), "\(v)")
        #expect(v.objects == [.primitive(near.document, PrimitiveRef(.tracks, 0)), .primitive(near.document, PrimitiveRef(.vias, 0))], "\(v.objects)")
        #expect(v.key.layer == mid1 && Set([v.key.a, v.key.b]) == [PrimitiveRef(.tracks, 0), PrimitiveRef(.vias, 0)])
        #expect(check(barrelBoard(y: 18), clr)[0].violationCount == 0)
        let kept = check(barrelBoard(y: 16, kept: true), clr)[0]
        #expect(kept.violationCount == 1 && kept.violations.first.map { abs($0.measured - Double(2 * mil)) < 2 } == true, "\(kept)")
        near.waivedViolations = [waive(1, [("Track", 0), ("Via", 0)])]
        #expect(check(near, clr)[0].violationCount == 0)
        // A via whose drill span cannot be read (its end layer is not in the stack) keeps a reason.
        let unread = board([top, mid1, mid2, bottom]) { b, gnd, _, _ in holeVia(&b, x: 0, hole: 12, net: gnd, removed: 1 << 1, end: PcbLayer(0x0100_0006)) }
        guard case .partial(let why) = check(unread, clr)[0].status else { Issue.record("not partial"); return }
        #expect(why.contains("1 plated holes at removed inner lands have no readable hole or drill span"), "\(why)")
    }

    /// Touching the barrel: a GND track is connected (no violation), a SIG track is one violation at gap 0, and never a short: the
    /// barrel is no graph node.
    @Test func barrelTouch() {
        let clr = rule("Clearance", "Clr", ["GAP": "10mil"])
        #expect(check(barrelBoard(y: 8, sameNet: true), clr)[0].violationCount == 0)
        let other = barrelBoard(y: 8), r = check(other, clr)[0]
        #expect(r.violationCount == 1 && r.violations.first?.measured == 0 && r.violations.first?.layer == mid1, "\(r)")
        #expect(fresh(other, [clr]).connectivity.shorts().isEmpty)
    }

    /// A pour is built around a barrel by its own clearance: pour copper (a SIG polygon's track) 5 mil from the barrel under a 10 mil
    /// rule is no violation, a free SIG track there is one.
    @Test func barrelPourExcluded() {
        let clr = rule("Clearance", "Clr", ["GAP": "10mil"])
        for poured in [true, false] {
            let b = board([top, mid1, mid2, bottom]) { b, gnd, sig, _ in
                holeVia(&b, x: 0, hole: 12, diameter: 24, net: gnd, removed: 1 << 1)
                let pour = b.polygons.append(Polygon(layer: mid1, net: sig, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0))
                b.tracks.append(Track(header: .init(layer: mid1, net: sig, polygon: poured ? pour : nil), startX: -50 * mil, startY: 13 * mil,
                                      endX: 50 * mil, endY: 13 * mil, width: 4 * mil))
            }
            let r = check(b, clr)[0]
            #expect(r.violationCount == (poured ? 0 : 1), "poured \(poured): \(r)")
            if !poured { #expect(r.violations.first.map { abs($0.measured - Double(5 * mil)) < 2 && $0.layer == mid1 } == true, "\(r)") }
        }
    }

    /// A barrel is a hole edge: the matrix's `Hole` cell governs it (Track-Hole 8 mil), the via's present land its Via cell
    /// (Track-Via 12 mil). Track 10 mil from the barrel is clean, 7 mil is one violation (required 8); 10 mil from the land on
    /// the top layer is one violation (required 12).
    @Test func barrelHoleCell() throws {
        let clr = rule("Clearance", "Clr", ["GAP": "10mil", "OBJECTCLEARANCES": "ClearanceObj_Track-ClearanceObj_Hole:80000;ClearanceObj_Track-ClearanceObj_Via:120000"])
        #expect(check(barrelBoard(y: 18), clr)[0].violationCount == 0)
        let r = check(barrelBoard(y: 15), clr)[0]
        #expect(r.violationCount == 1 && r.violations.first.map { $0.required == Double(8 * mil) && $0.layer == mid1 } == true, "\(r)")
        let land = board([top, mid1, mid2, bottom]) { b, gnd, sig, _ in
            holeVia(&b, x: 0, hole: 12, diameter: 24, net: gnd, removed: 1 << 1)
            b.tracks.append(Track(header: .init(layer: top, net: sig), startX: -50 * mil, startY: 24 * mil, endX: 50 * mil, endY: 24 * mil, width: 4 * mil))
        }
        let l = check(land, clr)[0]
        #expect(l.violationCount == 1 && l.violations.first.map { $0.required == Double(12 * mil) && $0.layer == top } == true, "\(l)")
    }

    /// A plated through-hole pad whose stack removes its Mid-Layer 1 land has a barrel there as a via does; an unplated one has
    /// none; a plated slot is measured to the slot (a track 8 mil past its end, 22 mil from a round hole of its width).
    @Test func barrelPads() {
        let clr = rule("Clearance", "Clr", ["GAP": "10mil"])
        for plated in [true, false] {
            let b = board([top, mid1, mid2, bottom]) { b, gnd, sig, _ in
                holePad(&b, x: 0, hole: 12, size: (24, 24), plated: plated, net: gnd, stack: stack(removed: [1]))
                midTrack(&b, -50, 16, 50, 16, net: sig)
            }
            let r = check(b, clr)[0]
            // Plated: the barrel; unplated: the hole is a cut (B1806), measured the same.
            #expect(r.violationCount == 1 && r.status == .checked, "plated \(plated): \(r)")
            #expect(r.violations.first.map { abs($0.measured - Double(8 * mil)) < 2 && $0.layer == mid1 } == true, "\(r)")
        }
        let slot = board([top, mid1, mid2, bottom]) { b, gnd, sig, _ in
            holePad(&b, x: 0, hole: 12, size: (60, 24), net: gnd, stack: stack(holeShape: 2, slotLength: 40, removed: [1]))
            midTrack(&b, 30, -50, 30, 50, net: sig)
        }
        let s = check(slot, clr)[0]
        #expect(s.violationCount == 1 && s.violations.first.map { abs($0.measured - Double(8 * mil)) < 2 } == true, "\(s)")
    }

    /// Live: moving the via towards the track and away, moving the track, appending a via and removing one keep the advanced
    /// state equal to a fresh run (pairs tested too), and `preview` equals the entries `advanced` adds.
    @Test func barrelAdvancedAndPreview() throws {
        let rules = [rule("Clearance", "Clr", ["GAP": "10mil"])]
        let board = barrelBoard(y: 30)
        var state = fresh(board, rules)
        #expect(state.violations.isEmpty)
        func moved(_ y: Int64) -> Via { var v = board.vias.columns.row(at: 0, document: board.document); v.y = y * mil; return v }
        var track = board.tracks.columns.row(at: 0, document: board.document)
        track.startY = -4 * mil; track.endY = -4 * mil
        var second = moved(10); second.x = 5 * mil
        let steps: [(String, BoardDelta, Int)] = [
            ("move the via towards the track", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(moved(14))]), 1),
            ("move the via away", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(moved(-20))]), 0),
            ("move the track near the barrel", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(track)]), 1),
            ("append a via near the track", BoardDelta(added: [.init(.via(second))]), 2),
            ("remove the first via", BoardDelta(removed: [PrimitiveRef(.vias, 0)]), 1),
        ]
        var current = board
        for (label, delta, count) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(reference.violations.values.filter { $0.layer == mid1 }.count == count, "\(label): \(reference.violations.values)")
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
    }
}
