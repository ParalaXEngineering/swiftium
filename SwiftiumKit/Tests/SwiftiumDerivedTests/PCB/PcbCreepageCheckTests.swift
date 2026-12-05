import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// Lane creepage: the Creepage rule on generated boards (no corpus board has one).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), mid = PcbLayer(0x0100_0002), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

/// The 1000 x 1000 mil Board6 outline of the generated boards.
private let square = [ShapeVertex(x: 0, y: 0), ShapeVertex(x: 1000 * mil, y: 0), ShapeVertex(x: 1000 * mil, y: 1000 * mil), ShapeVertex(x: 0, y: 1000 * mil)]

/// A Creepage rule (`DISTANCE=50mil` unless `fields` says otherwise).
private func creepage(_ fields: [String: String] = ["DISTANCE": "50mil"], name: String = "CR", index: Int = 30, priority: Int = 1,
                      scope1: String = "All", scope2: String = "All") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: index, kind: "Creepage", category: .init(kind: "Creepage"), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A board with Top, Mid-Layer 1 and Bottom and nets A, B, C; `build` adds the copper.
private func board(_ build: (inout Board, NetID?, NetID?, NetID?) -> Void) -> Board {
    var b = Board()
    for (i, layer) in [top, mid, bottom].enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
    let a = b.nets.append(Net(name: "A")), n = b.nets.append(Net(name: "B")), c = b.nets.append(Net(name: "C"))
    build(&b, a, n, c)
    return b
}

/// An SMD pad, 20 mil round, on Top.
private func smd(_ x: Int64, _ y: Int64, net: NetID?) -> Pad { pad(x, y, net: net, layer: top, hole: 0) }

/// An unplated hole without copper (`hole` mil across).
private func npth(_ x: Int64, _ y: Int64, hole: Int64) -> Pad {
    let none = PadShape(shape: 1, sizeX: 0, sizeY: 0)
    return Pad(header: .init(layer: multi), designator: "", x: x * mil, y: y * mil, top: none, middle: none, bottom: none, holeSize: hole * mil, rotation: 0, plated: false, stackMode: 0)
}

/// A rectangular board cutout from (x0, y0) to (x1, y1) mil.
private func cutout(_ b: inout Board, _ x0: Int64, _ y0: Int64, _ x1: Int64, _ y1: Int64) {
    let ring = [ContourPoint(x: x0 * mil, y: y0 * mil), ContourPoint(x: x1 * mil, y: y0 * mil), ContourPoint(x: x1 * mil, y: y1 * mil), ContourPoint(x: x0 * mil, y: y1 * mil)]
    let slot = b.regions.append(Region(header: .init(layer: top), kind: 0, contours: b.contours.append(outline: ring)))
    b.boardCutoutRegions.insert(slot.slot)
}

private func run(_ b: Board, _ rules: [PcbRules.Rule], outline: [ShapeVertex] = square) -> PcbRuleCheck.Report {
    PcbRuleCheck.run(b, scene: PCBScene(b), rules: rules, boardOutline: outline)
}

private func state(_ b: Board, _ rules: [PcbRules.Rule], outline: [ShapeVertex] = square) -> PcbDrc {
    PcbDrc(b, scene: PCBScene(b), rules: rules, index: SpatialIndex(b), boardOutline: outline)
}

private func ticks(_ mils: Double) -> Double { mils * Double(mil) }

@Suite struct PcbCreepageCheckTests {
    /// DISTANCE 50 mil, two 20 mil pads of nets A and B: 40 mil apart one violation (measured 40, required 50, at the gap, the
    /// sentence); exactly 50 and 60 apart none, and only the 40 mil pair is a pair tested (its straight gap below the distance).
    @Test func straightGapAtTheLimit() throws {
        for (gap, count) in [(40, 1), (50, 0), (60, 0)] as [(Int64, Int)] {
            let b = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 320 + gap, net: n)) }
            let r = run(b, [creepage()]).results[0]
            #expect(r.status == .checked && r.violationCount == count && r.pairsTested == count, "gap \(gap): \(r)")
            guard count == 1 else { continue }
            let v = try #require(r.violations.first)
            #expect(abs(v.measured - ticks(40)) <= 1 && v.required == ticks(50) && v.layer == top, "\(v)")
            #expect(v.key == PcbRuleCheck.Violation.Key(rule: 0, layer: top, PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1)) && v.objects.map(\.description) == ["Pad(0)", "Pad(1)"], "\(v)")
            #expect(abs(v.location.x - ticks(500)) <= 1 && v.location.y > ticks(310) && v.location.y < ticks(350), "\(v.location)")
            #expect(PcbRuleCheck.sentence(v, kind: "Creepage") == "Creepage 40 mil on Top Layer, required 50 mil")
            #expect(!PcbRuleCheck.unary("Creepage"))
            // drc-view U3: the straight path, pad 0's edge to pad 1's.
            let c = try #require(v.closest)
            #expect(closestHolds(v) && abs(c.a.x - ticks(500)) <= 1 && abs(c.b.x - ticks(500)) <= 1 && abs(c.a.y - ticks(310)) <= 1 && abs(c.b.y - ticks(350)) <= 1, "\(c)")
        }
    }

    /// A rectangular board cutout (a slot 4 mil wide) across the 40 mil straight gap: the path goes round its end, two legs from
    /// the pads to its corners and its 4 mil side. A 20 mil slot leaves a violation measured 2 x (hypot(10, 28) - 10) + 4 mil;
    /// a 100 mil slot clears it (2 x (hypot(50, 28) - 10) + 4 = 98.6 mil).
    @Test func cutoutSlotLengthensThePath() throws {
        func slotted(_ half: Int64) -> Board {
            board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 360, net: n)); cutout(&b, 500 - half, 328, 500 + half, 332) }
        }
        let short = run(slotted(10), [creepage()]).results[0]
        #expect(short.violationCount == 1 && short.pairsTested == 1, "\(short)")
        let v = try #require(short.violations.first)
        let leg = (10.0 * 10 + 28 * 28).squareRoot() - 10
        #expect(abs(v.measured - ticks(2 * leg + 4)) <= 1, "\(v.measured) vs \(ticks(2 * leg + 4))")
        // The path starts on Pad(0) towards a corner of the slot.
        #expect(abs(abs(v.location.x - ticks(500)) - ticks(100 / (leg + 10))) <= 1 && abs(v.location.y - ticks(300 + 280 / (leg + 10))) <= 1, "\(v.location)")
        let long = run(slotted(50), [creepage()]).results[0]
        #expect(long.violationCount == 0 && long.pairsTested == 1, "\(long)")
        #expect(run(slotted(50), [creepage(["DISTANCE": "100mil"])]).results[0].violations.first.map { abs($0.measured - ticks(2 * ((50.0 * 50 + 28 * 28).squareRoot() - 10) + 4)) <= 1 } == true)
    }

    /// An L-shaped net A region (arm (400, 430)-(600, 440), arm (600, 430)-(610, 520)) under a long slot (100, 460)-(590, 464)
    /// that hides the first arm, whose copper is the closest to everything above it. A pad at (500, 500): the straight segment
    /// from the second arm, 90 mil, not the 96.93 mil round the slot's end (DISTANCE 93: a violation). A pad at (470, 560) behind
    /// a cutout (496, 500)-(500, 700): the leg to the cutout's corner (496, 500) starts on the second arm, 104 + hypot(26, 60) -
    /// 10 mil, not round the slot's end 10 + hypot(94, 36) + hypot(26, 60) - 10 = 166.05 (DISTANCE 163: a violation).
    @Test func legFromTheWholeLand() throws {
        func shadowed(_ x: Int64, _ y: Int64, wall: Bool) -> Board {
            board { b, a, n, _ in
                let l = [(400, 430), (610, 430), (610, 520), (600, 520), (600, 440), (400, 440)].map { ContourPoint(x: Int64($0.0) * mil, y: Int64($0.1) * mil) }
                b.regions.append(Region(header: .init(layer: top, net: a), kind: 0, contours: b.contours.append(outline: l)))
                b.pads.append(smd(x, y, net: n))
                cutout(&b, 100, 460, 590, 464)
                if wall { cutout(&b, 496, 500, 500, 700) }
            }
        }
        let straight = run(shadowed(500, 500, wall: false), [creepage(["DISTANCE": "93mil"])]).results[0]
        #expect(straight.violationCount == 1 && straight.violations.first.map { abs($0.measured - ticks(90)) <= 1 } == true, "\(straight)")
        let leg = run(shadowed(470, 560, wall: true), [creepage(["DISTANCE": "163mil"])]).results[0]
        let expected = 104 + (26.0 * 26 + 60 * 60).squareRoot() - 10
        #expect(leg.violationCount == 1 && leg.violations.first.map { abs($0.measured - ticks(expected)) <= 1 } == true, "\(leg) vs \(ticks(expected))")
    }

    /// An unplated 20 mil hole midway between the pads: the path wraps it, 2 x (sqrt(30² - 10²) - 10) + 10 x 2 x (90° - acos(1/3))
    /// = 43.3653 mil (the hole flattened within `chordError`); the same pads with no hole stay at 40.
    @Test func unplatedHoleIsAnObstacle() throws {
        let b = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 360, net: n)); b.pads.append(npth(500, 330, hole: 20)) }
        let r = run(b, [creepage()]).results[0]
        #expect(r.violationCount == 1, "\(r)")
        let expected = 2 * ((800.0).squareRoot() - 10) + 10 * 2 * (Double.pi / 2 - acos(1.0 / 3))
        #expect(abs((r.violations.first?.measured ?? 0) - ticks(expected)) < 50, "\(String(describing: r.violations.first)) vs \(ticks(expected))")
    }

    /// A plated via of a third net midway between the pads is copper, not an obstacle: the pad pair stays measured 40 mil (the via
    /// pairs are violations of their own).
    @Test func platedHoleIsNot() throws {
        let b = board { b, a, n, c in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 360, net: n)); b.vias.append(via(500, 330, net: c)) }
        let r = run(b, [creepage()]).results[0]
        let pads = try #require(r.violations.first { $0.key.a == PrimitiveRef(.pads, 0) && $0.key.b == PrimitiveRef(.pads, 1) })
        #expect(abs(pads.measured - ticks(40)) <= 1 && r.violationCount == 3, "\(r)")
    }

    /// A notch of the outline between two pads 80 mil apart (DISTANCE 100 mil): the path stays on the board, under the notch. A
    /// notch down to 10 mil below the pads' centres leaves 2 x (hypot(45, 10) - 10) + 10 mil; one down to 50 mil below clears it.
    @Test func boardEdgeNotch() throws {
        func notched(_ bottom: Int64) -> [ShapeVertex] {
            [ShapeVertex(x: 0, y: 0), ShapeVertex(x: 1000 * mil, y: 0), ShapeVertex(x: 1000 * mil, y: 1000 * mil), ShapeVertex(x: 505 * mil, y: 1000 * mil),
             ShapeVertex(x: 505 * mil, y: bottom * mil), ShapeVertex(x: 495 * mil, y: bottom * mil), ShapeVertex(x: 495 * mil, y: 1000 * mil), ShapeVertex(x: 0, y: 1000 * mil)]
        }
        let b = board { b, a, n, _ in b.pads.append(smd(450, 950, net: a)); b.pads.append(smd(550, 950, net: n)) }
        let rule = creepage(["DISTANCE": "100mil"])
        #expect(run(b, [rule]).results[0].violations.first.map { abs($0.measured - ticks(80)) <= 1 } == true, "straight without a notch")
        let shallow = run(b, [rule], outline: notched(940)).results[0]
        let expected = 2 * ((45.0 * 45 + 10 * 10).squareRoot() - 10) + 10
        #expect(shallow.violationCount == 1 && shallow.violations.first.map { abs($0.measured - ticks(expected)) <= 1 } == true, "\(shallow) vs \(ticks(expected))")
        #expect(run(b, [rule], outline: notched(900)).results[0].violationCount == 0)
    }

    /// Binary scopes `InNet('A')`/`All`: the A-B pair is tested, the B-C pair is not; two pads of one net are never a pair; GAP is
    /// read without DISTANCE, a bare number as 1/10000 mil; no distance refuses the rule with a reason; pour pieces and a Mid-Layer 1
    /// pair are checked only under APPLYTOPOLYGONPOUR=TRUE and IGNOREINTERNALLAYERS=FALSE: absent, Altium's dialog defaults leave both out.
    @Test func scopesAndNets() throws {
        let b = board { b, a, n, c in
            b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 360, net: n))
            b.pads.append(smd(700, 300, net: c)); b.pads.append(smd(700, 360, net: n))
            b.pads.append(smd(300, 300, net: n)); b.pads.append(smd(300, 360, net: n))
        }
        let scoped = run(b, [creepage(scope1: "InNet('A')")]).results[0]
        #expect(scoped.violationCount == 1 && scoped.pairsTested == 1 && scoped.violations.first?.key.a == PrimitiveRef(.pads, 0), "\(scoped)")
        let all = run(b, [creepage()]).results[0]
        #expect(all.violationCount == 2 && all.pairsTested == 2, "same net never: \(all)")
        let gap = run(b, [creepage(["GAP": "50mil"], scope1: "InNet('A')")]).results[0]
        #expect(gap.violationCount == 1 && gap.violations.first?.required == ticks(50), "\(gap)")
        let bare = run(b, [creepage(["DISTANCE": "500000"], scope1: "InNet('A')")]).results[0]
        #expect(bare.violationCount == 1 && bare.violations.first?.required == ticks(50), "\(bare)")
        let missing = run(b, [creepage(["VOLTAGE": "100"])]).results[0]
        guard case .notChecked(let why) = missing.status else { Issue.record("\(missing.status)"); return }
        #expect(why.contains("no readable creepage distance"), "\(why)")
        let malformed = run(b, [creepage(["DISTANCE": "far", "GAP": "50mil"])]).results[0]
        #expect(malformed.status != .checked && malformed.violationCount == 0, "DISTANCE is not masked by GAP: \(malformed)")
        // A pour piece of polygon A (a track) 40 mil from a net B track.
        let poured = board { b, a, n, _ in
            let outline = b.shapeOutlines.append([ShapeVertex(x: 100 * mil, y: 100 * mil), ShapeVertex(x: 900 * mil, y: 100 * mil), ShapeVertex(x: 900 * mil, y: 200 * mil), ShapeVertex(x: 100 * mil, y: 200 * mil)])
            let pour = b.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
            b.tracks.append(Track(header: .init(layer: top, polygon: pour), startX: 300 * mil, startY: 150 * mil, endX: 600 * mil, endY: 150 * mil, width: 10 * mil))
            b.tracks.append(track(300, 200, 600, 200, net: n))
        }
        #expect(run(poured, [creepage(["DISTANCE": "50mil", "APPLYTOPOLYGONPOUR": "TRUE"])]).results[0].violationCount == 1, "a pour piece takes its polygon's net")
        #expect(run(poured, [creepage()]).results[0].violationCount == 0, "absent APPLYTOPOLYGONPOUR leaves pour pieces out")
        #expect(run(poured, [creepage(["DISTANCE": "50mil", "APPLYTOPOLYGONPOUR": "FALSE"])]).results[0].violationCount == 0)
        let inner = board { b, a, n, _ in b.tracks.append(track(300, 500, 600, 500, net: a, layer: mid)); b.tracks.append(track(300, 550, 600, 550, net: n, layer: mid)) }
        #expect(run(inner, [creepage(["DISTANCE": "50mil", "IGNOREINTERNALLAYERS": "FALSE"])]).results[0].violations.first?.layer == mid)
        #expect(run(inner, [creepage()]).results[0].violationCount == 0, "absent IGNOREINTERNALLAYERS checks Top and Bottom only")
        #expect(run(inner, [creepage(["DISTANCE": "50mil", "IGNOREINTERNALLAYERS": "TRUE"])]).results[0].violationCount == 0)
    }

    /// DF-1775: the record Altium 26.1.1 saved (scopes set to All), whose only distance key is `CHECKDISTANCE=10mil`,
    /// is checked at 10 mil, not refused: a 5 mil gap is one violation, a 15 mil gap none. CHECKDISTANCE wins over an older DISTANCE.
    @Test func altiumCheckDistanceIsRead() throws {
        let text = "SELECTION=FALSE|LAYER=TOP|LOCKED=FALSE|POLYGONOUTLINE=FALSE|USERROUTED=TRUE|KEEPOUT=FALSE|UNIONINDEX=0|RULEKIND=Creepage|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=AMQ_Creepage|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=IVZOLKAA|DEFINEDBYLOGICALDOCUMENT=FALSE|CHECKDISTANCE=10mil"
        let rule = try #require(try PcbRuleFile(data: Data(text.utf8)).rules.rules.first)
        for (gap, count) in [(5, 1), (15, 0)] as [(Int64, Int)] {
            let b = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 320 + gap, net: n)) }
            let r = run(b, [rule]).results[0]
            #expect(r.status == .checked && r.violationCount == count, "gap \(gap): \(r)")
            if count == 1 { #expect(r.violations.first?.required == ticks(10), "\(r)") }
        }
        let both = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 335, net: n)) }
        #expect(run(both, [creepage(["CHECKDISTANCE": "10mil", "DISTANCE": "50mil"])]).results[0].violationCount == 0)
    }

    /// Two overlapping rules on one pair 50 mil apart: `InNet('A')` priority 1 at 30 mil governs, no violation; with the priorities
    /// swapped `All` at 100 mil governs, one violation under its name.
    @Test func higherPriorityDecides() throws {
        let b = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 370, net: n)) }
        let narrow = creepage(["DISTANCE": "30mil"], name: "A30", index: 30, priority: 1, scope1: "InNet('A')"), wide = creepage(["DISTANCE": "100mil"], name: "All100", index: 31, priority: 2)
        let first = run(b, [narrow, wide])
        #expect(first.results.allSatisfy { $0.violationCount == 0 } && first.results[1].pairsTested == 0, "\(first)")
        var (n2, w2) = (narrow, wide)
        n2.priority = 2; w2.priority = 1
        let swapped = run(b, [n2, w2])
        #expect(swapped.results[0].violationCount == 0 && swapped.results[1].violationCount == 1 && swapped.results[1].rule == "All100", "\(swapped)")
        #expect(swapped.results[1].violations.first.map { $0.rule == "All100" && $0.required == ticks(100) && abs($0.measured - ticks(50)) <= 1 } == true)
    }

    /// Live: moving a net B track into and out of violation, adding a net C track and removing it through `advanced` equals a full
    /// pass (violations, counts, statuses); `preview` lists a dragged violation; another outline and a moved unplated-hole pad
    /// rebuild (`advanced` nil).
    @Test func advancedAndPreview() throws {
        let rules = [creepage()]
        let start = board { b, a, n, _ in
            b.tracks.append(track(400, 300, 600, 300, net: a)); b.tracks.append(track(400, 370, 600, 370, net: n))
            b.pads.append(npth(800, 800, hole: 40)); cutout(&b, 700, 100, 720, 200)
        }
        var live = state(start, rules), current = start
        let doc = start.document, added = UInt32(start.tracks.slotCount)
        let steps: [(String, BoardDelta, Int)] = [
            ("move B into violation", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(track(400, 350, 600, 350, net: NetID(doc, 1)))]), 1),
            ("add a C track near A", BoardDelta(added: [.init(.track(track(400, 250, 600, 250, net: NetID(doc, 2))))]), 2),
            ("move B out", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(track(400, 380, 600, 380, net: NetID(doc, 1)))]), 1),
            ("remove C", BoardDelta(removed: [PrimitiveRef(.tracks, added)]), 0),
        ]
        for (label, delta, count) in steps {
            let next = try delta.applied(to: current).board
            let advanced = try #require(live.advanced(to: next, index: SpatialIndex(next), boardOutline: square), "\(label)"), reference = state(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.report() == reference.report() && advanced.report().results[0].violationCount == count, "\(label): \(advanced.report().results[0])")
            live = advanced; current = next
        }
        let drag = BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(track(400, 340, 600, 340, net: NetID(doc, 1)))])
        let previewed = live.preview(drag)
        #expect(previewed.count == 1 && previewed.first.map { $0.key.a == PrimitiveRef(.tracks, 0) && $0.key.b == PrimitiveRef(.tracks, 1) && abs($0.measured - ticks(30)) <= 1 } == true, "\(previewed)")
        let smaller = square.map { ShapeVertex(x: $0.x * 9 / 10, y: $0.y * 9 / 10) }
        #expect(live.advanced(to: current, index: SpatialIndex(current), boardOutline: smaller) == nil)
        let moved = try BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(npth(820, 800, hole: 40))]).applied(to: current).board
        #expect(live.advanced(to: moved, index: SpatialIndex(moved), boardOutline: square) == nil)
    }

    /// No board outline: straight gaps only (an unplated hole between the pads does not lengthen it), status partial with the
    /// reason; a full pass counts the straight gaps it computed (`WorkCount.drcCreepage`).
    @Test func noOutlineIsPartial() throws {
        let b = board { b, a, n, _ in b.pads.append(smd(500, 300, net: a)); b.pads.append(smd(500, 360, net: n)); b.pads.append(npth(500, 330, hole: 20)) }
        #if DEBUG
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        #endif
        let r = run(b, [creepage()], outline: []).results[0]
        #expect(r.status == .partial(reason: "no board outline: creepage measured as straight distance"), "\(r.status)")
        #expect(r.violationCount == 1 && r.violations.first.map { abs($0.measured - ticks(40)) <= 1 } == true, "\(r)")
        #if DEBUG
        #expect(WorkCount.count(.drcCreepage, b.document) == 1)
        #endif
    }
}
