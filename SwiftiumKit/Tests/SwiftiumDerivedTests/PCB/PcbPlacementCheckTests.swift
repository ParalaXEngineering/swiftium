import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-placement A1: Height on generated boards, rules from the real Rules6 keys (MINHEIGHT, PREFHEIGHT, MAXHEIGHT).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), mech = PcbLayer(0x0102_000D)

private func rule(_ name: String, kind: String = "Height", priority: Int = 1, scope1: String = "All", min: String = "0mil", pref: String = "50mil", max: String = "100mil") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = [("MAXHEIGHT", max), ("MINHEIGHT", min), ("PREFHEIGHT", pref)].filter { !$0.1.isEmpty }.map { .init(key: $0.0, value: $0.1, type: .text) }
    return r
}

/// A ComponentClearance rule from its Rules6 keys (an empty value: the key absent).
private func gapRule(_ name: String, priority: Int = 1, scope1: String = "All", scope2: String = "All", gap: String = "50mil", vertical: String = "10mil", mode: String = "3",
                     extra: [(String, String)] = []) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "ComponentClearance", category: .init(kind: "ComponentClearance"), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = ([("GAP", gap), ("VERTICALGAP", vertical), ("COLLISIONCHECKMODE", mode)] + extra).filter { !$0.1.isEmpty }.map { .init(key: $0.0, value: $0.1, type: .text) }
    return r
}

/// A component (`height` HEIGHT in mil, 0: absent) on `layer` at x mil with one SMD pad and a body per `bodies` overall height (mil),
/// each from `standoff` mil.
private struct Part { var designator: String; var height: Int64 = 0; var bodies: [Int64] = []; var standoff: Int64 = 0; var layer = top; var x: Int64 = 0 }

private func pad(_ x: Int64, _ layer: PcbLayer, _ c: ComponentID?) -> Pad {
    let land = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: layer, component: c), designator: "1", x: x * mil, y: 0, top: land, middle: land, bottom: land, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
}

/// A 20 mil square body outline around x mil, appended to `b`'s contours.
private func body(_ b: inout Board, _ height: Int64, _ c: ComponentID?, x: Int64, standoff: Int64 = 0) -> ComponentBody {
    let outline = b.contours.append(outline: [(-10, -10), (10, -10), (10, 10), (-10, 10)].map { ContourPoint(x: (x + $0.0) * mil, y: $0.1 * mil) })
    return ComponentBody(header: .init(layer: mech, component: c), contours: outline, standoffHeight: standoff * mil, overallHeight: height * mil)
}

private func board(_ parts: [Part]) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0)); b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    for p in parts {
        let c = b.components.append(Component(layer: p.layer, x: p.x * mil, y: 0, rotation: 0, designator: p.designator, pattern: "P", height: p.height * mil))
        b.pads.append(pad(p.x, p.layer, c))
        for h in p.bodies { b.bodies.append(body(&b, h, c, x: p.x, standoff: p.standoff)) }
    }
    return b
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] { PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results }

private func component(_ v: PcbRuleCheck.Violation) -> UInt32? { if case .component(let id) = v.objects.first { id.slot } else { nil } }

/// The components a violation names.
private func components(_ v: PcbRuleCheck.Violation) -> [UInt32] { v.objects.compactMap { if case .component(let id) = $0 { id.slot } else { nil } } }

@Suite struct PcbPlacementCheckTests {
    /// MAXHEIGHT 100 mil: 120 mil is one violation, 100 mil (the limit) none; MINHEIGHT 50 mil: 40 mil one, 50 mil none. The
    /// violation names the component, is keyed by its pad (no body), lies at its origin on its side.
    @Test func limits() throws {
        let tall = board([Part(designator: "U1", height: 120), Part(designator: "U2", height: 100, x: 200)])
        let r = check(tall, rule("Max"))[0]
        #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(component(v) == 0 && v.key.a == PrimitiveRef(.pads, 0) && v.layer == top && v.measured == Double(120 * mil) && v.required == Double(100 * mil), "\(v)")
        #expect(v.location == ScenePoint(x: 0, y: 0) && v.bounds.maxX >= Double(10 * mil), "\(v.bounds)")
        #expect(PcbRuleCheck.sentence(v, kind: "Height") == "Component U1 height 120 mil is above the 100 mil maximum")
        #expect(check(tall, rule("Old", kind: "MaxMinHeight"))[0].violationCount == 1, "the legacy RULEKIND")
        let low = board([Part(designator: "U1", height: 40), Part(designator: "U2", height: 50, x: 200)])
        let m = check(low, rule("Min", min: "50mil", pref: "60mil"))[0]
        #expect(m.objectsTested == 2 && m.violationCount == 1 && m.violations.first.map { component($0) == 0 && $0.required == Double(50 * mil) } == true, "\(m)")
        #expect(m.violations.first.map { PcbRuleCheck.sentence($0, kind: "Height") } == "Component U1 height 40 mil is below the 50 mil minimum")
    }

    /// The tallest body (120 of 120 and 80) breaks 100 mil, keyed by the first body; a body wins over a saved HEIGHT (U2: HEIGHT 433,
    /// body 59, as LimeSDR IC25: no violation in Altium), HEIGHT counts only without a body (U3: 150, one violation).
    @Test func bodyFallback() throws {
        let b = board([Part(designator: "U1", bodies: [80, 120]), Part(designator: "U2", height: 433, bodies: [59], x: 200), Part(designator: "U3", height: 150, x: 400)])
        let r = check(b, rule("Max"))[0]
        #expect(r.objectsTested == 3 && r.violationCount == 2, "\(r)")
        let v = try #require(r.violations.first { component($0) == 0 })
        #expect(v.measured == Double(120 * mil) && v.key.a == PrimitiveRef(.bodies, 0), "\(v)")
        #expect(r.violations.contains { component($0) == 2 && $0.measured == Double(150 * mil) } && !r.violations.contains { component($0) == 1 }, "\(r.violations)")
    }

    /// The first rule by priority whose scope matches the component itself governs it: InComponent('U2') before All, OnBottomLayer
    /// before All.
    @Test func scopes() {
        let b = board([Part(designator: "U1", height: 80), Part(designator: "U2", height: 80, x: 200), Part(designator: "U3", height: 80, layer: bottom, x: 400)])
        for (scope, slot) in [("InComponent('U2')", UInt32(1)), ("OnBottomLayer", 2)] {
            let r = check(b, rule("Strict", scope1: scope, max: "50mil"), rule("All", priority: 2))
            #expect(r[0].status == .checked && r[0].objectsTested == 1 && r[0].violationCount == 1 && r[1].objectsTested == 2 && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(r[0].violations.first.flatMap(component) == slot, "\(scope)")
        }
        let bottomOnly = check(b, rule("Bottom", scope1: "OnBottomLayer", max: "50mil"))[0]
        #expect(bottomOnly.violations.first?.layer == bottom, "\(bottomOnly)")
    }

    /// A refused rule is not checked with its reason and shadows the rules below it.
    @Test func refusals() {
        let b = board([Part(designator: "U1", height: 120)])
        let r = check(b, rule("Bad", min: "200mil", pref: "200mil"), rule("All", priority: 2))
        #expect(r[0].status == .notChecked(reason: "MINHEIGHT is above MAXHEIGHT"), "\(r[0].status)")
        #expect(r[1].status == .partial(reason: "the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1].status)")
        #expect(check(b, rule("Pref", pref: "150mil"))[0].status == .notChecked(reason: "PREFHEIGHT is outside MINHEIGHT to MAXHEIGHT"))
        #expect(check(b, rule("Missing", pref: ""))[0].status == .notChecked(reason: "no readable MINHEIGHT, PREFHEIGHT and MAXHEIGHT"))
        #expect(check(b, rule("Negative", min: "-10mil", pref: "-10mil", max: "-5mil"))[0].status == .notChecked(reason: "MAXHEIGHT is negative"))
    }

    /// Live: a body's height changed, a body appended (the stand-in moves from the pad to it), a pad moved and removed keep the
    /// advanced state equal to a fresh run (violations and objects tested); `preview` of a pad move, and of a component flipped to the
    /// bottom side where a stricter side-scoped rule governs it, equals a fresh run's entries for that component.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Bottom", scope1: "OnBottomLayer", max: "50mil"), rule("All", priority: 2)]
        let start = board([Part(designator: "U1", bodies: [80]), Part(designator: "U2", height: 120, x: 200), Part(designator: "U3", height: 80, layer: bottom, x: 400)])
        var state = fresh(start, rules), current = start
        #expect(state.report().results[0].violationCount == 1 && state.report().results[1].violationCount == 1)
        let u2 = ComponentID(start.document, 1)
        let steps: [(String, (Board) throws -> Board)] = [
            ("raise U1's body", { b in
                var b = b, row = b.bodies.columns.row(at: 0, document: b.document)
                row.overallHeight = 150 * mil
                try b.bodies.update(ComponentBodyID(b.document, 0)!, to: row)
                return b
            }),
            ("give U2 a body", { b in var b = b; let row = body(&b, 130, u2, x: 200); b.bodies.append(row); return b }),
            ("move U2's pad", { b in try BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(pad(250, top, u2))]).applied(to: b).board }),
            ("remove U3's pad", { b in try BoardDelta(removed: [PrimitiveRef(.pads, 2)]).applied(to: b).board }),
        ]
        for (label, step) in steps {
            let next = try step(current)
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            state = advanced; current = next
        }
        #expect(state.violations.count == 2, "U1 by its raised body, U2 by its body: \(state.violations)")
        // Preview: U2's pad moved (U2 still breaks the All rule); U1 flipped to the bottom with its rows (150 mil over 50 mil).
        var flipped = current.components.columns.row(at: 0, document: current.document)
        flipped.layer = bottom
        let u1 = ComponentID(current.document, 0)
        for (label, delta, slot) in [("move U2's pad", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(pad(300, top, u2))]), UInt32(1)),
                                     ("flip U1", BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(pad(0, bottom, u1))], changedComponents: [0: flipped]), 0)] {
            let preview = state.preview(delta).filter { component($0) == slot }
            let next = try delta.applied(to: current).board
            let expected = fresh(next, rules).violations.filter { component($0.value) == slot }
            #expect(!preview.isEmpty, "\(label)")
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), expected, "preview: \(label)")
        }
    }

    // MARK: ComponentClearance (A2)

    /// GAP 50 mil between 20 mil square bodies: 40 mil apart one violation (keyed by both bodies, at the closest points' midpoint,
    /// worded with or without the distance), exactly 50 none, 60 none (not even a pair), overlapping one at 0.
    @Test func componentGap() throws {
        func pair(_ x: Int64, _ rule: PcbRules.Rule = gapRule("Gap")) -> PcbRuleCheck.Result {
            check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], x: x)]), rule)[0]
        }
        let near = pair(60)
        #expect(near.status == .checked && near.pairsTested == 1 && near.violationCount == 1, "\(near)")
        let v = try #require(near.violations.first)
        #expect(v.key.a == PrimitiveRef(.bodies, 0) && v.key.b == PrimitiveRef(.bodies, 1) && v.layer == top && components(v) == [0, 1], "\(v)")
        #expect(v.measured == Double(40 * mil) && v.required == Double(50 * mil) && v.location.x == Double(30 * mil), "\(v)")
        #expect(PcbRuleCheck.sentence(v, kind: "ComponentClearance") == "Components U1 and U2 are closer than the 50 mil clearance")
        // drc-view U3: the two body edges facing each other (x 10 and 50 mil), U1's first.
        let c = try #require(v.closest)
        #expect(closestHolds(v) && c.a.x == Double(10 * mil) && c.b.x == Double(50 * mil) && c.a.y == c.b.y, "\(c)")
        let shown = try #require(pair(60, gapRule("Gap", extra: [("SHOWDISTANCES", "TRUE")])).violations.first)
        #expect(PcbRuleCheck.sentence(shown, kind: "ComponentClearance") == "Components U1 and U2 are 40 mil apart, below the 50 mil clearance")
        let limit = pair(70), far = pair(80), overlap = pair(10)
        #expect(limit.pairsTested == 1 && limit.violationCount == 0, "at the limit: \(limit)")
        #expect(far.pairsTested == 0 && far.violationCount == 0, "\(far)")
        #expect(overlap.violationCount == 1 && overlap.violations.first?.measured == 0, "\(overlap)")
    }

    /// GAP 0 and VERTICALGAP 0 (OpenRex's named pairs, Urukul's All rule): a collision breaks the rule. 20 mil square bodies 10 mil
    /// apart in x overlap (one, measured 0); touching edges or 10 mil apart do not; stacked 5 mil above none, stacked touching (B's
    /// standoff at A's top) one. Two bodiless parts without HEIGHT (0-height boxes on the board) whose pads overlap collide.
    @Test func componentGapZeroIsACollision() {
        func pair(_ x: Int64, standoff: Int64 = 0) -> PcbRuleCheck.Result {
            check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [standoff + 100], standoff: standoff, x: x)]), gapRule("Zero", gap: "0mil", vertical: "0mil"))[0]
        }
        let overlap = pair(10)
        #expect(overlap.status == .checked && overlap.violationCount == 1 && overlap.violations.first?.measured == 0, "\(overlap)")
        #expect(pair(20).violationCount == 0 && pair(30).violationCount == 0, "touching or apart")
        #expect(pair(5, standoff: 105).violationCount == 0 && pair(5, standoff: 100).violationCount == 1, "stacked")
        let bare = check(board([Part(designator: "FID1"), Part(designator: "J1", x: 10)]), gapRule("Zero", gap: "0mil", vertical: "0mil"))[0]
        #expect(bare.violationCount == 1, "\(bare)")
    }

    /// drc-final W1: a `Component`-`Component` waiver (Components6 slots, either order; Likely, by analogy) waives the pair; a
    /// waiver of one component alone, or of another rule, does not.
    @Test func componentGapWaiver() {
        var b = board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], x: 60)])
        for (rule, objects, waived) in [(1, [1, 0], 1), (1, [0, 1], 1), (1, [0], 0), (2, [0, 1], 0)] as [(Int, [UInt32], Int)] {
            b.waivedViolations = [PCBWaivedViolation(rule: rule, objects: objects.map { .init(kind: "Component", index: $0) })]
            let r = check(b, gapRule("Gap"))[0]
            #expect(r.status == .checked && r.waivedCount == waived && r.violationCount == 1 - waived, "\(rule) \(objects): \(r)")
        }
    }

    /// Overlapping in XY, B stacked above A (A 0-100 mil): 20 mil above under VERTICALGAP 10 none, 5 mil above one, 20 mil above
    /// under the 100000 mil "infinite" sentinel one. Opposite sides never pair.
    @Test func componentGapVerticalAndSides() {
        func stacked(_ standoff: Int64, _ vertical: String = "10mil") -> PcbRuleCheck.Result {
            check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [standoff + 80], standoff: standoff, x: 5)]), gapRule("Gap", vertical: vertical))[0]
        }
        #expect(stacked(120).pairsTested == 1 && stacked(120).violationCount == 0)
        #expect(stacked(105).violationCount == 1)
        #expect(stacked(120, "100000mil").violationCount == 1)
        let sides = check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], layer: bottom, x: 5)]), gapRule("Gap"))[0]
        #expect(sides.pairsTested == 0 && sides.violationCount == 0, "\(sides)")
    }

    /// Without bodies the footprint box (its pad) from 0 to HEIGHT is the shape: 40 mil apart one violation; DONOTCHECKWITHOUT3DBODY
    /// TRUE skips the pair (not counted), also when one of the two has a body. GAP below 0: every pair passes, counted.
    @Test func componentGapFootprintAndNegativeGap() {
        let bare = board([Part(designator: "U1"), Part(designator: "U2", x: 60)])
        let r = check(bare, gapRule("Gap"))[0]
        #expect(r.pairsTested == 1 && r.violationCount == 1 && r.violations.first?.measured == Double(40 * mil), "\(r)")
        let skip = gapRule("Skip", extra: [("DONOTCHECKWITHOUT3DBODY", "TRUE")])
        let skipped = check(bare, skip)[0], mixed = check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", x: 60)]), skip)[0]
        #expect(skipped.pairsTested == 0 && skipped.violationCount == 0 && mixed.pairsTested == 0 && mixed.violationCount == 0, "\(skipped) \(mixed)")
        let negative = check(board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], x: 5)]), gapRule("Overlap", gap: "-10mil"))[0]
        #expect(negative.status == .checked && negative.pairsTested == 1 && negative.violationCount == 0, "\(negative)")
        // An overlay outline is no part of the footprint box (LimeSDR LEDS2 over LED2): a bodiless U1 whose overlay line reaches over
        // U2's body 200 mil away is not paired; the same line on copper is (overlapping, one violation).
        // With a saved HEIGHT the overlay line counts (Urukul WASHER4-9, TP0-TP10); a keep-out on copper never does (Urukul FTG4's
        // keep-out region over R143).
        for (layer, height, flags, pairs) in [(PcbLayer(0x0103_0006), Int64(0), UInt16(0x000C), 0), (top, 0, 0x000C, 1), (PcbLayer(0x0103_0006), 100, 0x000C, 1),
                                              (top, 100, 0x020C, 0)] {
            var b = board([Part(designator: "U1", height: height), Part(designator: "U2", bodies: [100], x: 200)])
            let u1 = ComponentID(b.document, 0)
            b.tracks.append(Track(header: .init(layer: layer, flags: flags, component: u1), startX: 0, startY: 0, endX: 220 * mil, endY: 0, width: 5 * mil))
            let r = check(b, gapRule("Gap"))[0]
            #expect(r.pairsTested == pairs && r.violationCount == pairs, "\(layer) HEIGHT \(height) flags \(flags): \(r)")
        }
    }

    /// A free body (no owner, Urukul's Panel and 7579 STEP bodies) collides with a top-side component under GAP 0: keyed by the
    /// component's body then the free body, objects the component and the body row, "U1 and a free 3D body". `InComponent` does
    /// not match it (no pair); a bottom component never pairs with it, nor does another free body.
    @Test func componentGapFreeBody() throws {
        var b = board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], layer: bottom, x: 5)])
        b.bodies.append(body(&b, 100, nil, x: 10)); b.bodies.append(body(&b, 100, nil, x: 15))
        let zero = gapRule("Zero", gap: "0mil", vertical: "0mil")
        let r = check(b, zero)[0]
        #expect(r.status == .checked && r.pairsTested == 2 && r.violationCount == 2, "\(r)")
        let v = try #require(r.violations.first { $0.key.b == PrimitiveRef(.bodies, 2) })
        #expect(v.key.a == PrimitiveRef(.bodies, 0) && v.layer == top && v.measured == 0, "\(v)")
        #expect(v.objects == [.component(ComponentID(b.document, 0)!), .primitive(b.document, PrimitiveRef(.bodies, 2))], "\(v.objects)")
        #expect(PcbRuleCheck.sentence(v, kind: "ComponentClearance") == "Components U1 and a free 3D body are closer than the 0 mil clearance")
        let named = check(b, gapRule("U1", scope1: "InComponent('U1')", scope2: "InComponent('U1')", gap: "0mil", vertical: "0mil"))[0]
        #expect(named.pairsTested == 0 && named.violationCount == 0, "\(named)")
    }

    /// Binary scopes: U1-U2 is governed by the priority-1 rule naming U1 in either scope (50 mil: a violation at 40), U2-U3 by the
    /// All rule (30 mil: none). A refused rule (no VERTICALGAP, an unreadable COLLISIONCHECKMODE) is not checked and shadows.
    @Test func componentGapScopesAndRefusals() {
        let b = board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", bodies: [100], x: 60), Part(designator: "U3", bodies: [100], x: 120)])
        for (one, two) in [("InComponent('U1')", "All"), ("All", "InComponent('U1')")] {
            let r = check(b, gapRule("U1", scope1: one, scope2: two), gapRule("All", priority: 2, gap: "30mil"))
            #expect(r[0].pairsTested == 1 && r[0].violationCount == 1 && r[1].pairsTested == 1 && r[1].violationCount == 0, "\(one), \(two): \(r)")
            #expect(r[0].violations.first.map(components) == [0, 1])
        }
        let r = check(b, gapRule("Bad", vertical: ""), gapRule("All", priority: 2))
        #expect(r[0].status == .notChecked(reason: "no readable GAP and VERTICALGAP"), "\(r[0].status)")
        #expect(r[1].status == .partial(reason: "the higher-priority rule Bad is not checked") && r[1].violationCount == 2, "\(r[1])")
        #expect(check(b, gapRule("Mode", mode: "x"))[0].status == .notChecked(reason: "COLLISIONCHECKMODE x is unreadable"))
    }

    /// Live: a body moved in creates the violation, moved out clears it; a bodiless component's pad moved in creates one, removed
    /// clears it: advanced equals a fresh run (violations and pairs tested). The preview of a pad moved next to a body equals a
    /// fresh run's entries for that component.
    @Test func componentGapAdvancedAndPreview() throws {
        let rules = [gapRule("Gap"), rule("Height", priority: 2)]
        let start = board([Part(designator: "U1", bodies: [80]), Part(designator: "U2", bodies: [80], x: 300), Part(designator: "U3", x: 600), Part(designator: "U4", x: 900)])
        var state = fresh(start, rules), current = start
        let u2 = ComponentID(start.document, 1), u3 = ComponentID(start.document, 2), u4 = ComponentID(start.document, 3)
        func moveBody(_ x: Int64) -> (Board) throws -> Board {
            { b in var b = b; let row = body(&b, 80, u2, x: x); try b.bodies.update(ComponentBodyID(b.document, 1)!, to: row); return b }
        }
        let steps: [(String, (Board) throws -> Board, Int)] = [
            ("U2's body in", moveBody(60), 1), ("U2's body out", moveBody(300), 0),
            ("U3's pad in", { b in try BoardDelta(changed: [PrimitiveRef(.pads, 2): .pad(pad(860, top, u3))]).applied(to: b).board }, 1),
            ("U3's pad removed", { b in try BoardDelta(removed: [PrimitiveRef(.pads, 2)]).applied(to: b).board }, 0),
        ]
        for (label, step, expected) in steps {
            let next = try step(current)
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.report().results[0].violationCount == expected, "\(label)")
            state = advanced; current = next
        }
        let delta = BoardDelta(changed: [PrimitiveRef(.pads, 3): .pad(pad(340, top, u4))])
        let preview = state.preview(delta).filter { components($0).contains(3) }
        let expected = fresh(try delta.applied(to: current).board, rules).violations.filter { components($0.value).contains(3) }
        #expect(preview.count == 1, "\(preview)")
        expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), expected, "preview")
    }

    /// Live under GAP 0 and VERTICALGAP 0: a free body moved onto U1's body, onto bodiless U2's overlay line (HEIGHT 100 mil), out,
    /// then U2's overlay line drawn over U1, then the free body removed: advanced equals a fresh run (violations and pairs tested).
    /// The preview of U2's line moved onto the free body equals a fresh run's entries for that body.
    @Test func componentGapFreeBodyAndHeightShapeLive() throws {
        let rules = [gapRule("Zero", gap: "0mil", vertical: "0mil")]
        var start = board([Part(designator: "U1", bodies: [100]), Part(designator: "U2", height: 100, x: 600)])
        let u2 = ComponentID(start.document, 1), overlay = PcbLayer(0x0103_0006)
        func line(_ end: Int64) -> Track { Track(header: .init(layer: overlay, component: u2), startX: 600 * mil, startY: 0, endX: end * mil, endY: 0, width: 5 * mil) }
        start.tracks.append(line(700)); start.bodies.append(body(&start, 100, nil, x: 300))
        var state = fresh(start, rules), current = start
        func moveFree(_ x: Int64) -> (Board) throws -> Board {
            { b in var b = b; let row = body(&b, 100, nil, x: x); try b.bodies.update(ComponentBodyID(b.document, 1)!, to: row); return b }
        }
        let steps: [(String, (Board) throws -> Board, Int)] = [
            ("free body onto U1", moveFree(10), 1), ("free body onto U2's line", moveFree(680), 1), ("free body out", moveFree(1500), 0),
            ("U2's line over U1", { b in try BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(line(5))]).applied(to: b).board }, 1),
            ("free body back onto U1", moveFree(10), 3),
            ("free body removed", { b in try BoardDelta(removed: [PrimitiveRef(.bodies, 1)]).applied(to: b).board }, 1),
        ]
        for (label, step, expected) in steps {
            let next = try step(current)
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.report().results[0].violationCount == expected, "\(label)")
            state = advanced; current = next
        }
        let added = current.bodies.append(body(&current, 100, nil, x: 1500))
        state = fresh(current, rules)
        let free = ObjectRef.primitive(current.document, PrimitiveRef(.bodies, added.slot))
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(line(1500))])
        let preview = state.preview(delta).filter { $0.objects.contains(free) }
        let expected = fresh(try delta.applied(to: current).board, rules).violations.filter { $0.value.objects.contains(free) }
        #expect(preview.count == 1, "\(preview)")
        expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), expected, "preview")
    }

    /// WorkCount `drcPlacement`: the components a full pass reads, only with a Height rule.
    @Test func workCount() {
        #if DEBUG
        let b = board([Part(designator: "U1", height: 120), Part(designator: "U2", x: 200), Part(designator: "U3", x: 400)])
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        _ = check(b, rule("Max"))
        #expect(WorkCount.count(.drcPlacement, b.document) == 3)
        WorkCount.reset(b.document)
        _ = check(b, PcbRules.Rule(index: 1, kind: "Clearance", category: .init(kind: "Clearance"), name: "C", enabled: true, priority: 1, comment: "",
                                   scope1: "All", scope2: "All", constraints: [], raw: []))
        #expect(WorkCount.count(.drcPlacement, b.document) == 0)
        #endif
    }

    /// Altium 26.1.1 ComponentClearance counts (OpenRex, the corpus board's rules; Urukul, the corpus file).
    /// OpenRex: every named GAP 0 rule equals Altium but the STEP-connector ones (FID1/FID3/FID4 against J9/J4/J6, CR1 against
    /// J16) and the All rule (0.2 mm: 24, Altium 0): Swiftium extrudes a STEP body's saved box outline, Altium tests the mesh.
    /// Urukul (All, GAP 0): Altium's 44 pairs (17 with a free body) plus 13 against STEP box outlines (Panel's, the inductors' and
    /// SW1's), pair by pair.
    @Test func componentGapCorpusMatchesAltium() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
        func run(_ name: String) async throws -> [PcbRuleCheck.Result]? {
            guard let url = files.first(where: { $0.lastPathComponent == name }) else { return nil }
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && $0.kind == "ComponentClearance" }
            return PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
        }
        var boards = 0
        if let results = try await run("OpenRex_V1I1_PCB.PcbDoc") {
            boards += 1
            let altium = ["PCIe card model": 1, "SIM Card model": 1, "SD Card model to SD slot": 1, "FID1 to J9": 0, "FID2 to J14": 1, "FID3 to J4": 0, "FID4 to J6": 0,
                          "USB0_N": 1, "USB0_P": 1, "USB1_N": 1, "USB1_P": 1, "USB1_N R0805": 2, "USB1_P R0805": 2, "USB1_N R0402": 0, "USB1_P R0402": 0,
                          "CSI_D0_N": 1, "CSI_D0_R": 1, "CSI_D1_N": 1, "CSI_D1_R": 1, "CSI_D2_N": 1, "CSI_D2_R": 1, "LVDS0_CLK_N": 1, "LVDS0_CLK_P": 1, "CAN": 2,
                          "Reset circuit": 1, "UART4_TXD PWM selection_1": 2, "UART4_TXD PWM selection_2": 2, "1V2_ETH source selection": 1,
                          "1V2_ETH output selection": 0, "Beads MCU power": 0, "Beads 5V MPCIe": 1, "Beads 5V USB Bottom": 1, "Beads Audio VDDD": 1,
                          "Beads Audio VDDA": 1, "Beads CAN poer": 1, "Header J1 5V selection": 1, "Header J1 3V3 selection": 1, "Header J2 5V selection": 1,
                          "Header J2 3V3 selection": 1, "Diodes Serial console power": 1, "MH2 and LED transistor": 1, "ComponentClearance": 0]
            let mesh = ["FID1 to J9": 1, "FID3 to J4": 1, "FID4 to J6": 1, "PCIe card model": 2, "ComponentClearance": 24]
            #expect(results.count == altium.count, "\(results.map(\.rule))")
            for r in results { #expect(r.status == .checked && r.violationCount == (mesh[r.rule] ?? altium[r.rule]), "OpenRex \(r.rule): \(r.violationCount), Altium \(altium[r.rule] ?? -1)") }
        }
        if let results = try await run("Urukul.PcbDoc"), let all = results.first {
            boards += 1
            // Each pair as its designators sorted; "free" a free body (J2-J6 each meet Panel and a 7579 body).
            func key(_ text: String) -> String { text.replacingOccurrences(of: "a free 3D body", with: "free").components(separatedBy: " and ").sorted().joined(separator: " ") }
            let pairs = all.violations.reduce(into: [String: Int]()) { $0[key($1.designator ?? ""), default: 0] += 1 }
            let altium = ["IC5A R178A", "IC5B R178B", "IC5C R178C", "IC5D R178D", "OSC1 OSC2", "R179 TR4", "R180 TR5", "R181 TR6", "R182 TR7", "TR1A TR8A", "TR1B TR8B",
                          "TR1C TR8C", "TR1D TR8D", "C50A R192A", "C50B R192B", "C50C R192C", "C50D R192D", "R46 TR2", "R73 TR3", "J2 WASHER8", "J3 WASHER4", "J4 WASHER7",
                          "J5 WASHER6", "J6 WASHER9", "TP0 TP10", "TP5 TP6", "TP7 TP8", "J2 free", "J2 free", "J3 free", "J3 free", "J4 free", "J4 free", "J5 free", "J5 free",
                          "J6 free", "J6 free", "B1 free", "B2 free", "WASHER4 free", "WASHER6 free", "WASHER7 free", "WASHER8 free", "WASHER9 free"]
            // Swiftium only: Panel's and the inductors' and SW1's STEP box outlines (Altium tests the meshes).
            let mesh = ["IC5A L1A", "IC5B L1B", "IC5C L1C", "IC5D L1D", "J8 SW1", "LD2 free", "LD5 free", "LD6 free", "LD7 free", "LD8 free", "R25 free", "R27 free", "R29 free"]
            let expected = (altium + mesh).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            #expect(altium.count == 44 && all.violationCount == 57 && pairs == expected, "Urukul: \(all.violationCount), \(pairs)")
        }
        guard boards > 0 else { try Test.cancel("no OpenRex or Urukul PcbDoc under \(Corpus.root.path)") }
    }

    /// Height and ComponentClearance counts on corpus boards (smoke: no crash, counts printed; LimeSDR's asserted against Altium).
    @Test func corpusBoards() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let named = ["LimeSDR-USB_1v4.PcbDoc", "PROC181E1-1_BRD_11_3.pcbdoc"]
        var boards = 0
        for url in ([files.count - 1, files.count / 2, files.count / 4, 0].filter(files.indices.contains).map { files[$0] } + files.filter { named.contains($0.lastPathComponent) }) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && (PcbRuleOracle.heightKinds + PcbRuleOracle.componentClearanceKinds).contains($0.kind) }
            guard !rules.isEmpty else { print("placement \(url.lastPathComponent): no enabled Height or ComponentClearance rule"); continue }
            boards += 1
            #if DEBUG
            WorkCount.track(board.document)
            #endif
            let state = PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board), connectivity: false), report = state.report()
            #if DEBUG
            var work = "drcPlacement \(WorkCount.count(.drcPlacement, board.document))"
            WorkCount.untrack(board.document)
            #else
            var work = "work counts in Debug only"
            #endif
            // A drag sample: the preview of a component's first pad moved 10 mil (its component re-read and re-paired).
            if let s = (0..<board.pads.slotCount).first(where: { board.pads.isLive($0) && board.components.isLive(Int(board.pads.header.component[$0])) }) {
                var row = board.pads.columns.row(at: s, document: board.document)
                row.x += 10 * mil
                let clock = ContinuousClock.now
                _ = state.preview(BoardDelta(changed: [PrimitiveRef(.pads, UInt32(s)): .pad(row)]))
                work += ", pad-move preview \(ContinuousClock.now - clock)"
            }
            let line = report.results.map { "\($0.rule) (\($0.kind)): \($0.status), \($0.objectsTested) objects / \($0.pairsTested) pairs tested, \($0.violationCount) violations" }
            print("placement \(url.lastPathComponent): \(board.components.count) components, \(work); " + line.joined(separator: "; "))
            if url.lastPathComponent == "LimeSDR-USB_1v4.PcbDoc" {
                // Altium 26.1.1 (complete run): 0 Height (IC25 measured by its body) and 0 ComponentClearance (LEDS1
                // and LEDS2 by their copper, not their overlay outline).
                for kind in ["Height", "ComponentClearance"] {
                    let open = report.results.filter { $0.kind == kind }.reduce(0) { $0 + $1.violationCount }
                    #expect(open == 0, "LimeSDR \(kind): \(open) violations, Altium 0")
                }
            }
        }
        guard boards > 0 else { try Test.cancel("no binary PcbDoc with a Height or ComponentClearance rule under \(Corpus.root.path)") }
    }
}
