import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-mask-silk A1: MinimumSolderMaskSliver on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
private let topSolder = PcbLayer(0x0103_000A), bottomSolder = PcbLayer(0x0103_000B)

private func rule(_ width: String, _ name: String = "Sliver", priority: Int = 1, scope1: String = "All", scope2: String = "All") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "MinimumSolderMaskSliver", category: .init(kind: "MinimumSolderMaskSliver"), name: name, enabled: true,
                          priority: priority, comment: "", scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = [.init(key: "MINSOLDERMASKWIDTH", value: width, type: .text)]
    return r
}

/// A two-layer board with nets GND and SIG (net class Power: GND), component U1 and one SolderMaskExpansion rule of `expansion`
/// ticks (All); `build` adds the objects.
private func board(expansion: Int64 = 0, _ build: (inout Board, NetID, NetID, ComponentID) -> Void) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    b.maskRules = [PCBMaskRule(paste: false, name: "SolderMaskExpansion", expansion: expansion)]
    build(&b, gnd, sig, u1)
    return b
}

/// A 20 x 20 mil square SMD pad centred at (`x`, `y`) ticks.
private func smd(_ x: Int64, _ y: Int64 = 0, layer: PcbLayer = top, net: NetID? = nil, component: ComponentID? = nil, mask: PCBMaskSettings? = nil) -> Pad {
    let square = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: layer, net: net, component: component), designator: "1", x: x, y: y, top: square, middle: square, bottom: square,
               holeSize: 0, rotation: 0, plated: false, stackMode: 0, mask: mask)
}

/// A 20 mil through via (8 mil hole) at `x` ticks; `tented`: both sides (flags 0x20, 0x40).
private func via(_ x: Int64, tented: Bool = false) -> Via {
    Via(header: .init(layer: multi, flags: tented ? 0x006C : 0x000C), x: x, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

@Suite struct PcbMaskSilkCheckTests {
    /// 4 mil rule, openings of two 20 mil pads (expansion 0): 3 mil apart one violation on Top Solder with the sentence and the
    /// midpoint of the closest points; 4 mil apart none (counted); 30 ticks under it none (tolerance), 50 ticks under it one;
    /// touching (or 30 ticks apart, within the tolerance) and overlapping openings are one opening: none; 50 ticks apart one.
    @Test func sliverLimit() throws {
        for (gap, count) in [(3 * mil, 1), (4 * mil, 0), (4 * mil - 30, 0), (4 * mil - 50, 1), (0, 0), (30, 0), (50, 1), (-5 * mil, 0)] {
            let b = board { b, _, _, _ in b.pads.append(smd(0)); b.pads.append(smd(20 * mil + gap)) }
            let r = check(b, rule("4mil"))[0]
            #expect(r.status == .checked && r.pairsTested == 1 && r.violationCount == count, "\(gap): \(r)")
            guard gap == 3 * mil else { continue }
            let v = try #require(r.violations.first)
            #expect(v.layer == topSolder && abs(v.measured - Double(3 * mil)) < 1 && v.required == Double(4 * mil) && v.objects.count == 2, "\(v)")
            #expect(PcbRuleCheck.sentence(v, kind: "MinimumSolderMaskSliver") == "Solder mask sliver 3 mil on Top Solder is below the 4 mil minimum")
            #expect(abs(v.location.x - Double(10 * mil) - Double(3 * mil) / 2) <= 1 && abs(v.location.y) <= 10 * Double(mil), "the midpoint: \(v.location)")
            // drc-view U3: the two opening edges, x 10 and 13 mil, on one horizontal line.
            let c = try #require(v.closest)
            #expect(closestHolds(v) && abs(min(c.a.x, c.b.x) - Double(10 * mil)) <= 1 && abs(max(c.a.x, c.b.x) - Double(13 * mil)) <= 1 && abs(c.a.y - c.b.y) <= 1, "\(c)")
        }
    }

    /// The expansion counts: pads 6 mil apart with a 1.5 mil SolderMaskExpansion each (openings 3 mil apart) break a 4 mil rule; a
    /// pad's own Manual expansion (0) puts its opening back at 4.5 mil: none.
    @Test func expansionCounts() {
        let grown = board(expansion: 15_000) { b, _, _, _ in b.pads.append(smd(0)); b.pads.append(smd(26 * mil)) }
        #expect(check(grown, rule("4mil"))[0].violations.map { Int($0.measured.rounded()) } == [3 * Int(mil)])
        let manual = board(expansion: 15_000) { b, _, _, _ in b.pads.append(smd(0)); b.pads.append(smd(26 * mil, mask: PCBMaskSettings(solder: 0, solderMode: 2))) }
        #expect(check(manual, rule("4mil"))[0].violationCount == 0)
    }

    /// Bottom pads break the rule on Bottom Solder; a tented via 3 mil from a pad has no opening (not paired), an untented one is
    /// checked on the pad's side only (the bottom opening has no neighbour).
    @Test func layersAndVias() {
        let low = board { b, _, _, _ in b.pads.append(smd(0, layer: bottom)); b.pads.append(smd(23 * mil, layer: bottom)) }
        #expect(check(low, rule("4mil"))[0].violations.map(\.layer) == [bottomSolder])
        for tented in [true, false] {
            let b = board { b, _, _, _ in b.pads.append(smd(0)); b.vias.append(via(23 * mil, tented: tented)) }
            let r = check(b, rule("4mil"))[0]
            #expect(r.pairsTested == (tented ? 0 : 1) && r.violations.map(\.layer) == (tented ? [] : [topSolder]), "tented \(tented): \(r)")
        }
    }

    /// The pair rule (`maskPair`, DM3370): two pads of one component on one net 3 mil apart are not paired (J11's shield pads);
    /// one component on two nets, one net on two components (R195-1 and U8-26), a component pad and a free one, and one
    /// component's pads without a net are.
    @Test func sameComponentAndNet() {
        let cases: [(String, Bool, Bool, Bool)] = [ // label, second pad on U1 (else U2 or free), same net, nets given
            ("one component, one net", true, true, true), ("one component, two nets", true, false, true), ("one component, no net", true, true, false),
        ]
        for (label, sameComponent, sameNet, nets) in cases {
            let b = board { b, gnd, sig, u1 in
                b.pads.append(smd(0, net: nets ? gnd : nil, component: u1))
                b.pads.append(smd(23 * mil, net: nets ? (sameNet ? gnd : sig) : nil, component: sameComponent ? u1 : nil))
            }
            let r = check(b, rule("4mil"))[0], paired = !(sameComponent && sameNet && nets)
            #expect(r.pairsTested == (paired ? 1 : 0) && r.violationCount == (paired ? 1 : 0), "\(label): \(r)")
        }
        for free in [true, false] {
            let b = board { b, gnd, _, u1 in
                let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
                b.pads.append(smd(0, net: gnd, component: u1)); b.pads.append(smd(23 * mil, net: gnd, component: free ? nil : u2))
            }
            #expect(check(b, rule("4mil"))[0].violationCount == 1, "free \(free)")
        }
    }

    /// An opening drawn on Top Solder (a free region) 3 mil from a pad's opening is checked, naming the region and the pad.
    @Test func freeOpening() throws {
        let b = board { b, _, _, _ in
            b.pads.append(smd(0))
            let square = b.contours.append(outline: [.init(x: 13 * mil, y: -10 * mil), .init(x: 33 * mil, y: -10 * mil), .init(x: 33 * mil, y: 10 * mil), .init(x: 13 * mil, y: 10 * mil)])
            b.regions.append(Region(header: .init(layer: topSolder), kind: 0, contours: square))
        }
        let r = check(b, rule("4mil"))[0]
        let v = try #require(r.violations.first, "\(r)")
        #expect(r.violationCount == 1 && abs(v.measured - Double(3 * mil)) < 1 && v.layer == topSolder, "\(v)")
        #expect(v.objects.contains(.primitive(b.document, PrimitiveRef(.pads, 0))) && v.objects.contains { if case .primitive(_, let ref) = $0 { ref.kind == .regions || ref.kind == .shapeBasedRegions } else { false } }, "\(v.objects)")
    }

    /// The first rule by priority whose scopes match the pair either way round governs it: a GND (or Power, or U1) pad 10 mil from
    /// another breaks the priority-1 20 mil rule; two other pads 10 mil apart fall to the 10 mil rule (counted) and pass.
    @Test func scopes() {
        for (scope, label) in [("InNet('GND')", "net"), ("InNetClass('Power')", "class"), ("InComponent('U1')", "component")] {
            for governed in [true, false] {
                let b = board { b, gnd, sig, u1 in
                    if label == "component" {
                        b.pads.append(smd(0, component: governed ? u1 : nil)); b.pads.append(smd(30 * mil))
                    } else {
                        b.pads.append(smd(0, net: sig)); b.pads.append(smd(30 * mil, net: governed ? gnd : sig))
                    }
                }
                let r = check(b, rule("20mil", "Strict", priority: 1, scope1: scope), rule("10mil", "Loose", priority: 2))
                let expected = governed ? (1, 1, 0) : (0, 0, 1)
                #expect((r[0].pairsTested, r[0].violationCount, r[1].pairsTested) == expected && r[1].violationCount == 0, "\(label) \(governed): \(r)")
            }
        }
    }

    /// An unreadable or negative MINSOLDERMASKWIDTH refuses the rule; a saved waiver naming the two pads waives their pair.
    @Test func refusalsAndWaivers() {
        var b = board { b, _, _, _ in b.pads.append(smd(0)); b.pads.append(smd(23 * mil)) }
        for width in ["wide", "-1mil"] {
            #expect(check(b, rule(width))[0].status == .notChecked(reason: "no readable MINSOLDERMASKWIDTH"), "\(width)")
        }
        #expect(check(b, rule("4mil"))[0].violationCount == 1)
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Pad", index: 1), .init(kind: "Pad", index: 0)])]
        let waived = check(b, rule("4mil"))[0]
        #expect(waived.status == .checked && waived.pairsTested == 1 && waived.violationCount == 0, "\(waived)")
    }

    /// Live: moving a pad into and out of a neighbour's sliver range, growing its expansion, appending and removing keeps the advanced
    /// state equal to a fresh run (violations and pairs tested), and `preview` equals the entries `advanced` adds.
    @Test func advancedAndPreview() throws {
        let rules = [rule("10mil")]
        let start = board { b, _, _, _ in
            b.pads.append(smd(0)); b.pads.append(smd(25 * mil)); b.pads.append(smd(200 * mil)); b.vias.append(via(300 * mil))
        }
        var state = fresh(start, rules)
        #expect(state.report().results[0].violationCount == 1, "\(state.report().results[0])")
        let steps: [(String, BoardDelta)] = [
            ("move a pad away", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(smd(100 * mil))])),
            ("move a pad near another", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(smd(225 * mil))])),
            ("grow its expansion", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(smd(225 * mil, mask: PCBMaskSettings(solder: 20_000, solderMode: 2)))])),
            ("tent the via", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(300 * mil, tented: true))])),
            ("append a pad and a via", BoardDelta(added: [.init(.pad(smd(26 * mil))), .init(.via(via(250 * mil)))])),
            ("remove a pad", BoardDelta(removed: [PrimitiveRef(.pads, 2)])),
            ("remove two near pads", BoardDelta(removed: [PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 3)])),
        ]
        var current = start
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
    }
}

// B3 drc-mask-silk A2: SilkToSolderMaskClearance.
private let topOverlay = PcbLayer(0x0103_0006), bottomOverlay = PcbLayer(0x0103_0007)

/// A SilkToSolderMaskClearance rule (Altium's default scopes IsPad, All); `exposed` nil leaves CLEARANCETOEXPOSEDCOPPER out.
private func silkRule(_ gap: String, exposed: String? = "FALSE", kind: String = "SilkToSolderMaskClearance", _ name: String = "SilkMask", priority: Int = 1,
                      scope1: String = "IsPad", scope2: String = "All") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true,
                          priority: priority, comment: "", scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = [.init(key: "MINSILKSCREENTOMASKGAP", value: gap, type: .text)] + (exposed.map { [.init(key: "CLEARANCETOEXPOSEDCOPPER", value: $0, type: .text)] } ?? [])
    return r
}

/// A vertical 2 mil silk track whose left edge stands `gap` ticks right of x = `edge` ticks, 40 mil long, centred on y = 0.
private func silkTrack(_ edge: Int64, _ gap: Int64, layer: PcbLayer = topOverlay, component: ComponentID? = nil) -> Track {
    let x = edge + gap + mil
    return Track(header: .init(layer: layer, component: component), startX: x, startY: -20 * mil, endX: x, endY: 20 * mil, width: 2 * mil)
}

extension PcbMaskSilkCheckTests {
    /// 4 mil rule to the openings (pad opening edge at 10 mil): silk 2 mil away one violation with the sentence and the midpoint, 3 mil
    /// one, 4 mil none (counted), 30 ticks under it none (tolerance), 50 ticks under it one; silk crossing the opening one, measured 0.
    @Test func silkMaskLimit() throws {
        for (gap, count) in [(2 * mil, 1), (3 * mil, 1), (4 * mil, 0), (4 * mil - 30, 0), (4 * mil - 50, 1), (-11 * mil, 1)] {
            let b = board { b, _, _, _ in b.pads.append(smd(0)); b.tracks.append(silkTrack(10 * mil, gap)) }
            let r = check(b, silkRule("4mil"))[0]
            #expect(r.status == .checked && r.pairsTested == 1 && r.violationCount == count, "\(gap): \(r)")
            if gap < 0 { #expect(r.violations.first?.measured == 0, "crossing: \(r.violations)") }
            guard gap == 2 * mil else { continue }
            let v = try #require(r.violations.first)
            #expect(v.layer == topOverlay && abs(v.measured - Double(2 * mil)) < 1 && v.required == Double(4 * mil), "\(v)")
            #expect(Set(v.objects) == [.primitive(b.document, PrimitiveRef(.pads, 0)), .primitive(b.document, PrimitiveRef(.tracks, 0))], "\(v.objects)")
            #expect(PcbRuleCheck.sentence(v, kind: "SilkToSolderMaskClearance") == "Silk to solder mask clearance 2 mil on Top Overlay is below the 4 mil minimum")
            // The midpoint of the closest core points: the opening's edge (10 mil) and the track's centre line (13 mil).
            #expect(abs(v.location.x - Double(23 * mil) / 2) <= 1 && abs(v.location.y) <= 10 * Double(mil), "the midpoint: \(v.location)")
            // drc-view U3: one point on the opening's edge (x 10 mil), the other 2 mil further on the track.
            let c = try #require(v.closest)
            #expect(closestHolds(v) && abs(min(c.a.x, c.b.x) - Double(10 * mil)) <= 1, "\(c)")
        }
    }

    /// A 2 mil expansion (opening edge 12 mil, copper 10 mil): silk 3 mil from the opening is 5 mil from the copper, clean under TRUE
    /// and absent, one violation under FALSE; a -2 mil expansion (opening inside the copper) is measured to the opening under TRUE.
    @Test func silkMaskExposedCopper() {
        let grown = board(expansion: 20_000) { b, _, _, _ in b.pads.append(smd(0)); b.tracks.append(silkTrack(12 * mil, 3 * mil)) }
        for (exposed, count) in [("TRUE", 0), (nil, 0), ("FALSE", 1)] as [(String?, Int)] {
            let r = check(grown, silkRule("4mil", exposed: exposed))[0]
            #expect(r.pairsTested == 1 && r.violationCount == count, "\(exposed ?? "absent"): \(r)")
        }
        let shrunk = board(expansion: -20_000) { b, _, _, _ in b.pads.append(smd(0)); b.tracks.append(silkTrack(8 * mil, 3 * mil)) }
        #expect(check(shrunk, silkRule("4mil", exposed: "TRUE"))[0].violations.map { Int($0.measured.rounded()) } == [3 * Int(mil)])
    }

    /// Bottom Overlay meets Bottom Solder only: a bottom pad's opening breaks the rule on Bottom Overlay; top silk over it is not paired.
    @Test func silkMaskSides() {
        let low = board { b, _, _, _ in b.pads.append(smd(0, layer: bottom)); b.tracks.append(silkTrack(10 * mil, 2 * mil, layer: bottomOverlay)) }
        #expect(check(low, silkRule("4mil"))[0].violations.map(\.layer) == [bottomOverlay])
        let crossed = board { b, _, _, _ in b.pads.append(smd(0, layer: bottom)); b.tracks.append(silkTrack(10 * mil, -11 * mil)) }
        let r = check(crossed, silkRule("4mil"))[0]
        #expect(r.pairsTested == 0 && r.violationCount == 0, "\(r)")
    }

    /// A component's silk against its own pad is checked; a stroke text 3 mil from a pad is measured on the ink the scene draws (its
    /// right edge, not its anchor): one violation at 3 mil, none at 5 mil.
    @Test func silkMaskComponentAndText() throws {
        let own = board { b, _, _, u1 in b.pads.append(smd(0, component: u1)); b.tracks.append(silkTrack(10 * mil, 2 * mil, component: u1)) }
        #expect(check(own, silkRule("4mil"))[0].violationCount == 1)
        for (gap, count) in [(3 * mil, 1), (5 * mil, 0)] {
            var b = board { b, _, _, u1 in
                b.texts.append(PcbText(header: .init(layer: topOverlay, component: u1), x: 0, y: 0, height: 10 * mil, strokeWidth: mil, rotation: 0, mirrored: false,
                                       kind: 0, font: "", text: "U1", isDesignator: true, strokeFont: 1))
            }
            var ink = SceneBounds.empty
            for o in PCBScene(b).objects where o.identity.pcb == PrimitiveRef(.texts, 0) {
                guard case let .track(p, q, w) = o.geometry else { continue }
                ink.include(SceneBounds(minX: min(p.x, q.x) - w / 2, minY: min(p.y, q.y) - w / 2, maxX: max(p.x, q.x) + w / 2, maxY: max(p.y, q.y) + w / 2))
            }
            #expect(ink.maxX > 5 * Double(mil), "drawn: \(ink)")
            b.pads.append(smd(Int64((ink.maxX).rounded()) + gap + 10 * mil, Int64(((ink.minY + ink.maxY) / 2).rounded())))
            let r = check(b, silkRule("4mil"))[0]
            #expect(r.violationCount == count, "\(gap): \(r)")
            if count == 1 {
                let v = try #require(r.violations.first)
                #expect(abs(v.measured - Double(gap)) < 5 && v.objects.contains(.primitive(b.document, PrimitiveRef(.texts, 0))), "\(v)")
            }
        }
    }

    /// Legacy RULEKIND SilkscreenOverComponentPads with only MINSILKSCREENTOMASKGAP is read and measured to the exposed copper.
    @Test func silkMaskLegacyKind() throws {
        for (gap, count) in [(3 * mil, 0), (mil, 1)] {
            let b = board(expansion: 20_000) { b, _, _, _ in b.pads.append(smd(0)); b.tracks.append(silkTrack(12 * mil, gap)) }
            let r = check(b, silkRule("4mil", exposed: nil, kind: "SilkscreenOverComponentPads"))[0]
            #expect(r.kind == "SilkscreenOverComponentPads" && r.status == .checked && r.violationCount == count, "\(gap): \(r)")
            if count == 1 {
                let v = try #require(r.violations.first)
                #expect(abs(v.measured - Double(3 * mil)) < 1 && PcbRuleCheck.sentence(v, kind: r.kind) == "Silk to solder mask clearance 3 mil on Top Overlay is below the 4 mil minimum")
                // drc-view U3 (the legacy kind carries the points too): the pad's copper edge (x 10 mil) and the silk, 3 mil apart.
                let c = try #require(v.closest)
                #expect(closestHolds(v) && abs(min(c.a.x, c.b.x) - Double(10 * mil)) <= 1, "\(c)")
            }
        }
    }

    /// The default IsPad scope leaves a free opening on Top Solder ungoverned (All, All governs it); the first rule by priority whose
    /// scopes match the pair either way round governs it: a GND (or Power, or U1) pad 10 mil from silk breaks the priority-1 20 mil
    /// rule; other pads fall to the 10 mil rule (counted) and pass.
    @Test func silkMaskScopes() {
        let free = board { b, _, _, _ in
            let square = b.contours.append(outline: [.init(x: -10 * mil, y: -10 * mil), .init(x: 10 * mil, y: -10 * mil), .init(x: 10 * mil, y: 10 * mil), .init(x: -10 * mil, y: 10 * mil)])
            b.regions.append(Region(header: .init(layer: topSolder), kind: 0, contours: square))
            b.tracks.append(silkTrack(10 * mil, 2 * mil))
        }
        #expect(check(free, silkRule("4mil"))[0].pairsTested == 0)
        #expect(check(free, silkRule("4mil", scope1: "All"))[0].violationCount == 1)
        for (scope, label) in [("InNet('GND')", "net"), ("InNetClass('Power')", "class"), ("InComponent('U1')", "component")] {
            for governed in [true, false] {
                let b = board { b, gnd, sig, u1 in
                    let net = label != "component" && governed ? gnd : sig
                    b.pads.append(smd(0, net: net, component: label == "component" && governed ? u1 : nil)); b.tracks.append(silkTrack(10 * mil, 10 * mil))
                }
                let r = check(b, silkRule("20mil", "Strict", priority: 1, scope1: scope), silkRule("10mil", "Loose", priority: 2))
                let expected = governed ? (1, 1, 0) : (0, 0, 1)
                #expect((r[0].pairsTested, r[0].violationCount, r[1].pairsTested) == expected && r[1].violationCount == 0, "\(label) \(governed): \(r)")
            }
        }
    }

    /// An unreadable or negative MINSILKSCREENTOMASKGAP refuses the rule; a saved waiver naming the track and the pad waives their pair.
    @Test func silkMaskRefusalsAndWaivers() {
        var b = board { b, _, _, _ in b.pads.append(smd(0)); b.tracks.append(silkTrack(10 * mil, 2 * mil)) }
        for gap in ["wide", "-1mil"] {
            #expect(check(b, silkRule(gap))[0].status == .notChecked(reason: "no readable MINSILKSCREENTOMASKGAP"), "\(gap)")
        }
        #expect(check(b, silkRule("4mil"))[0].violationCount == 1)
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Track", index: 0), .init(kind: "Pad", index: 0)])]
        let waived = check(b, silkRule("4mil"))[0]
        #expect(waived.status == .checked && waived.pairsTested == 1 && waived.violationCount == 0, "\(waived)")
        // A silk text over a pad: reported, then waived by a `Text` waiver (Likely kind word).
        var t = board { b, _, _, _ in
            b.pads.append(smd(0))
            b.texts.append(PcbText(header: .init(layer: topOverlay), x: 0, y: 0, height: 10 * mil, strokeWidth: mil, rotation: 0, mirrored: false,
                                   kind: 0, font: "", text: "U1", isDesignator: false, strokeFont: 1))
        }
        #expect(check(t, silkRule("4mil"))[0].violationCount == 1)
        t.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Text", index: 0), .init(kind: "Pad", index: 0)])]
        let textWaived = check(t, silkRule("4mil"))[0]
        #expect(textWaived.status == .checked && textWaived.violationCount == 0, "\(textWaived)")
    }

    /// Live, to the openings and to the exposed copper: silk moved into and out of range, a pad moved, its expansion grown, a via
    /// tented, silk and a pad appended, removals (silk and a pad in one step): advanced equals a fresh run (violations and pairs
    /// tested), `preview` equals the entries `advanced` adds.
    @Test func silkMaskAdvancedAndPreview() throws {
        for exposed in ["TRUE", "FALSE"] {
            let rules = [silkRule("10mil", exposed: exposed, scope1: "All")]
            let start = board { b, _, _, _ in
                b.pads.append(smd(0)); b.pads.append(smd(200 * mil)); b.vias.append(via(300 * mil))
                b.tracks.append(silkTrack(10 * mil, 3 * mil)); b.tracks.append(silkTrack(100 * mil, 0)); b.tracks.append(silkTrack(310 * mil, 4 * mil))
            }
            var state = fresh(start, rules)
            #expect(state.report().results[0].violationCount == 2, "\(exposed): \(state.report().results[0])")
            let steps: [(String, BoardDelta)] = [
                ("move silk away", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkTrack(50 * mil, 0))])),
                ("move silk near a pad", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkTrack(210 * mil, 2 * mil))])),
                ("move a pad near silk", BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(smd(85 * mil))])),
                ("grow its expansion", BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(smd(85 * mil, mask: PCBMaskSettings(solder: 30_000, solderMode: 2)))])),
                ("tent the via", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(300 * mil, tented: true))])),
                ("append silk and a pad", BoardDelta(added: [.init(.track(silkTrack(400 * mil, mil))), .init(.pad(smd(390 * mil)))])),
                ("remove a pad", BoardDelta(removed: [PrimitiveRef(.pads, 1)])),
                ("remove silk and a pad", BoardDelta(removed: [PrimitiveRef(.tracks, 3), PrimitiveRef(.pads, 0)])),
            ]
            var current = start
            for (label, delta) in steps {
                let before = state.violations, preview = state.preview(delta)
                let next = try delta.applied(to: current).board
                let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
                expectSameViolations(advanced.violations, reference.violations, "\(exposed) \(label)")
                expectSameCounts(advanced, reference, "\(exposed) \(label)")
                let added = advanced.violations.filter { before[$0.key] != $0.value }
                expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(exposed) \(label)")
                state = advanced; current = next
            }
        }
    }
}

// B3 drc-mask-silk A3: SilkToSilkClearance.
private func silkGapRule(_ gap: String, _ name: String = "SilkSilk", priority: Int = 1, scope1: String = "All", scope2: String = "All") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "SilkToSilkClearance", category: .init(kind: "SilkToSilkClearance"), name: name, enabled: true,
                          priority: priority, comment: "", scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = [.init(key: "SILKTOSILKCLEARANCE", value: gap, type: .text)]
    return r
}

/// A vertical 2 mil silk track centred on x = `x` ticks, 40 mil long, centred on y = 0 (edges at `x` -/+ 1 mil).
private func silkLine(_ x: Int64, layer: PcbLayer = topOverlay, net: NetID? = nil, component: ComponentID? = nil) -> Track {
    Track(header: .init(layer: layer, net: net, component: component), startX: x, startY: -20 * mil, endX: x, endY: 20 * mil, width: 2 * mil)
}

/// A 10 mil stroke text "U1" (1 mil pen) anchored at (`x`, `y`).
private func silkText(_ x: Int64, y: Int64 = 0, layer: PcbLayer = topOverlay, component: ComponentID? = nil, designator: Bool = false) -> PcbText {
    PcbText(header: .init(layer: layer, component: component), x: x, y: y, height: 10 * mil, strokeWidth: mil, rotation: 0, mirrored: false,
            kind: 0, font: "", text: "U1", isDesignator: designator, strokeFont: 1)
}

/// The drawn ink of text slot 0 of `b` and the right-most x of its pen strokes' centre lines.
private func ink(_ b: Board) -> (bounds: SceneBounds, core: Double) {
    var ink = SceneBounds.empty, core = -Double.infinity
    for o in PCBScene(b).objects where o.identity.pcb == PrimitiveRef(.texts, 0) {
        guard case let .track(p, q, w) = o.geometry else { continue }
        ink.include(SceneBounds(minX: min(p.x, q.x) - w / 2, minY: min(p.y, q.y) - w / 2, maxX: max(p.x, q.x) + w / 2, maxY: max(p.y, q.y) + w / 2))
        core = max(core, p.x, q.x)
    }
    return (ink, core)
}

extension PcbMaskSilkCheckTests {
    /// 4 mil rule, a free text and a free silk track to its right: 3 mil one violation with the sentence and the midpoint of the closest
    /// core points, 4 mil none (counted), 30 ticks under it none (tolerance), 50 ticks under it one; a track across the text one, measured 0.
    @Test func silkGapLimit() throws {
        let (drawn, core) = ink(board { b, _, _, _ in b.texts.append(silkText(0)) })
        #expect(drawn.maxX > 5 * Double(mil), "drawn: \(drawn)")
        let right = Int64(drawn.maxX.rounded())
        for (gap, count) in [(3 * mil, 1), (4 * mil, 0), (4 * mil - 30, 0), (4 * mil - 50, 1)] {
            let b = board { b, _, _, _ in b.texts.append(silkText(0)); b.tracks.append(silkLine(right + gap + mil)) }
            let r = check(b, silkGapRule("4mil"))[0]
            #expect(r.status == .checked && r.pairsTested == 1 && r.violationCount == count, "\(gap): \(r)")
            guard gap == 3 * mil else { continue }
            let v = try #require(r.violations.first)
            #expect(v.layer == topOverlay && abs(v.measured - Double(3 * mil)) < 5 && v.required == Double(4 * mil), "\(v)")
            #expect(Set(v.objects) == [.primitive(b.document, PrimitiveRef(.texts, 0)), .primitive(b.document, PrimitiveRef(.tracks, 0))], "\(v.objects)")
            #expect(PcbRuleCheck.sentence(v, kind: r.kind) == "Silk to silk clearance 3 mil on Top Overlay is below the 4 mil minimum")
            #expect(abs(v.location.x - (core + Double(right + 4 * mil)) / 2) <= 5 && v.location.y >= drawn.minY && v.location.y <= drawn.maxY, "the midpoint: \(v.location)")
            // drc-view U3: the points are `measured` apart (within a few ticks of the stroke curves) and on the gap's two sides.
            let c = try #require(v.closest)
            #expect(abs(hypot(c.b.x - c.a.x, c.b.y - c.a.y) - v.measured) <= 5 && c.a.x != c.b.x, "\(c)")
        }
        let mid = Int64(((drawn.minY + drawn.maxY) / 2).rounded())
        let crossed = board { b, _, _, _ in
            b.texts.append(silkText(0))
            b.tracks.append(Track(header: .init(layer: topOverlay), startX: -5 * mil, startY: mid, endX: right + 5 * mil, endY: mid, width: 2 * mil))
        }
        #expect(check(crossed, silkGapRule("4mil"))[0].violations.map(\.measured) == [0])
    }

    /// The pair rule ("Silk Text to Any Silk Object", DM3370): a designator over its own component's outline, a free text 3 mil from
    /// another component's silk and two overlapping texts are pairs; two non-text objects never are (one component's touching
    /// outline, two components' silk 3 mil apart, free silk 3 mil from component silk, two touching free tracks).
    @Test func silkGapPairs() {
        func run(_ build: @escaping (inout Board, ComponentID, ComponentID) -> Void) -> PcbRuleCheck.Result {
            check(board { b, _, _, u1 in
                let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
                build(&b, u1, u2)
            }, silkGapRule("4mil"))[0]
        }
        let cases: [(String, (inout Board, ComponentID, ComponentID) -> Void, Int, Int)] = [
            ("designator over its own outline", { b, u1, _ in b.texts.append(silkText(0, component: u1, designator: true)); b.tracks.append(silkLine(3 * mil, component: u1)) }, 1, 1),
            ("one component's touching outline", { b, u1, _ in b.tracks.append(silkLine(0, component: u1)); b.tracks.append(silkLine(2 * mil, component: u1)) }, 0, 0),
            ("two components 3 mil apart", { b, u1, u2 in b.tracks.append(silkLine(0, component: u1)); b.tracks.append(silkLine(5 * mil, component: u2)) }, 0, 0),
            ("free track 3 mil from component silk", { b, u1, _ in b.tracks.append(silkLine(0, component: u1)); b.tracks.append(silkLine(5 * mil)) }, 0, 0),
            ("free text next to component silk", { b, _, u2 in b.tracks.append(silkLine(-2 * mil, component: u2)); b.texts.append(silkText(0)) }, 1, 1),
            ("two free tracks touching", { b, _, _ in b.tracks.append(silkLine(0)); b.tracks.append(silkLine(2 * mil)) }, 0, 0),
            ("two designators overlapping", { b, u1, u2 in b.texts.append(silkText(0, component: u1, designator: true)); b.texts.append(silkText(mil, component: u2, designator: true)) }, 1, 1),
        ]
        for (label, build, pairs, count) in cases {
            let r = run(build)
            #expect(r.pairsTested == pairs && r.violationCount == count, "\(label): \(r)")
        }
    }

    /// Bottom Overlay silk pairs on Bottom Overlay; a top text over bottom silk is not paired.
    @Test func silkGapSides() {
        let low = board { b, _, _, u1 in b.tracks.append(silkLine(0, layer: bottomOverlay, component: u1)); b.texts.append(silkText(3 * mil, layer: bottomOverlay)) }
        #expect(check(low, silkGapRule("4mil"))[0].violations.map(\.layer) == [bottomOverlay])
        let crossed = board { b, _, _, _ in b.texts.append(silkText(0)); b.tracks.append(silkLine(3 * mil, layer: bottomOverlay)) }
        let r = check(crossed, silkGapRule("4mil"))[0]
        #expect(r.pairsTested == 0 && r.violationCount == 0, "\(r)")
    }

    /// The first rule by priority whose scopes match the pair either way round governs it: U1 silk (or silk saved on net GND: the
    /// evaluator reads a silk row's net as any row's) 10 mil from a free text's ink breaks the priority-1 20 mil rule; other silk falls to
    /// the 10 mil rule (counted) and passes.
    @Test func silkGapScopes() {
        let left = Int64(ink(board { b, _, _, _ in b.texts.append(silkText(0)) }).bounds.minX.rounded())
        for (scope, label) in [("InNet('GND')", "net"), ("InComponent('U1')", "component")] {
            for governed in [true, false] {
                let b = board { b, gnd, sig, u1 in
                    let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
                    let net = label == "net" ? (governed ? gnd : sig) : nil, owner = label == "component" && !governed ? u2 : u1
                    b.tracks.append(silkLine(0, net: net, component: owner)); b.texts.append(silkText(11 * mil - left))
                }
                let r = check(b, silkGapRule("20mil", "Strict", priority: 1, scope1: scope), silkGapRule("10mil", "Loose", priority: 2))
                let expected = governed ? (1, 1, 0) : (0, 0, 1)
                #expect((r[0].pairsTested, r[0].violationCount, r[1].pairsTested) == expected && r[1].violationCount == 0, "\(label) \(governed): \(r)")
            }
        }
    }

    /// An unreadable or negative SILKTOSILKCLEARANCE refuses the rule; a saved Text-Track waiver waives the pair.
    @Test func silkGapRefusalsAndWaivers() {
        var b = board { b, _, _, _ in b.texts.append(silkText(0)); b.tracks.append(silkLine(3 * mil)) }
        for gap in ["wide", "-1mil"] {
            #expect(check(b, silkGapRule(gap))[0].status == .notChecked(reason: "no readable SILKTOSILKCLEARANCE"), "\(gap)")
        }
        #expect(check(b, silkGapRule("4mil"))[0].violationCount == 1)
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Text", index: 0), .init(kind: "Track", index: 0)])]
        let waived = check(b, silkGapRule("4mil"))[0]
        #expect(waived.status == .checked && waived.pairsTested == 1 && waived.violationCount == 0, "\(waived)")
    }

    /// Live: a component's silk moved out of range of a free text and into range of its designator, a text edited and moved over
    /// another, silk appended, a free track removed: advanced equals a fresh run (violations and pairs tested), `preview` equals the
    /// entries `advanced` adds.
    @Test func silkGapAdvancedAndPreview() throws {
        let rules = [silkGapRule("10mil")]
        var u1: ComponentID!
        let start = board { b, _, _, c in
            u1 = c
            b.tracks.append(silkLine(0, component: c)); b.tracks.append(silkLine(300 * mil))
            b.texts.append(silkText(200 * mil, component: c, designator: true)); b.texts.append(silkText(3 * mil))
        }
        var state = fresh(start, rules)
        #expect(state.report().results[0].violationCount == 1, "\(state.report().results[0])")
        var edited = silkText(0, component: u1, designator: true)
        edited.text = "U10"
        let steps: [(String, BoardDelta)] = [
            ("move component silk away", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkLine(100 * mil, component: u1))])),
            ("move component silk near its designator", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkLine(197 * mil, component: u1))])),
            ("edit and move a text over another", BoardDelta(changed: [PrimitiveRef(.texts, 0): .text(edited)])),
            ("append silk", BoardDelta(added: [.init(.track(silkLine(400 * mil))), .init(.track(silkLine(404 * mil, component: u1))), .init(.text(silkText(303 * mil)))])),
            ("remove a free track", BoardDelta(removed: [PrimitiveRef(.tracks, 1)])),
            ("remove a free track and a text", BoardDelta(removed: [PrimitiveRef(.tracks, 2), PrimitiveRef(.texts, 0)])),
        ]
        var current = start
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            #expect(!reference.violations.isEmpty || label.hasPrefix("move component silk away") || label.hasPrefix("remove"), "\(label): a violation expected")
            state = advanced; current = next
        }
    }
}

// B3 drc-mask-silk A4: SilkToBoardRegionClearance (no kind keys, the gap is 0).
private func silkBoardRule(_ name: String = "SilkBoard", priority: Int = 1, scope1: String = "All") -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "SilkToBoardRegionClearance", category: .init(kind: "SilkToBoardRegionClearance"), name: name, enabled: true,
                          priority: priority, comment: "", scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = [.init(key: "RULEKIND", value: "SilkToBoardRegionClearance", type: .text), .init(key: "NAME", value: name, type: .text)]
    return r
}

/// The 200 mil square board outline from the origin.
private let square: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 200 * mil, y: 0), .init(x: 200 * mil, y: 200 * mil), .init(x: 0, y: 200 * mil)]

/// A horizontal 10 mil silk track on y = 100 mil from x = `from` to `to` ticks.
private func silkBar(_ from: Int64, _ to: Int64, y: Int64 = 100 * mil, layer: PcbLayer = topOverlay, component: ComponentID? = nil) -> Track {
    Track(header: .init(layer: layer, component: component), startX: from, startY: y, endX: to, endY: y, width: 10 * mil)
}

/// A 40 mil square board cutout region centred at (100 mil, 100 mil); `hole`: with a 30 mil square hole contour (board again),
/// unclosed and starting at its far corner, so one joined ring would bridge across it.
private func cutout(_ b: inout Board, hole: Bool = false) {
    func points(_ p: [(Int64, Int64)]) -> [ContourPoint] { p.map { ContourPoint(x: FractionalCoord($0.0 * mil), y: FractionalCoord($0.1 * mil)) } }
    let holes = hole ? [points([(115, 115), (85, 115), (85, 85), (115, 85)])] : []
    b.boardCutoutRegions = [UInt32(b.regions.slotCount)]
    _ = b.regions.append(.init(header: .init(layer: multi), kind: 0, contours: b.contours.append(outline: points([(80, 80), (120, 80), (120, 120), (80, 120), (80, 80)]), holes: holes)))
}

private func checkShape(_ board: Board, outline: [ShapeVertex] = square, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules, boardOutline: outline).results
}

extension PcbMaskSilkCheckTests {
    /// Gap 0 against the 200 mil square: a 10 mil track wholly inside none (counted), touching the edge from inside none, 3 mil
    /// across it one violation with the sentence and the point outside, 30 ticks across none (tolerance), 50 ticks one, wholly
    /// outside one.
    @Test func silkBoardLimit() throws {
        for (label, from, to, count) in [("inside", 50 * mil, 150 * mil, 0), ("touching", 50 * mil, 195 * mil, 0), ("3 mil across", 50 * mil, 198 * mil, 1),
                                         ("30 ticks across", 50 * mil, 195 * mil + 30, 0), ("50 ticks across", 50 * mil, 195 * mil + 50, 1),
                                         ("outside", 250 * mil, 300 * mil, 1)] {
            let b = board { b, _, _, _ in b.tracks.append(silkBar(from, to)) }
            let r = checkShape(b, silkBoardRule())[0]
            #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == count, "\(label): \(r)")
            if label == "outside" { #expect(r.violations.first.map { $0.measured > Double(50 * mil) } == true, "\(r.violations)") }
            guard label == "3 mil across" else { continue }
            let v = try #require(r.violations.first)
            #expect(v.layer == topOverlay && abs(v.measured - Double(3 * mil)) < 5 && v.required == 0, "\(v)")
            #expect(v.objects == [.primitive(b.document, PrimitiveRef(.tracks, 0))], "\(v.objects)")
            #expect(PcbRuleCheck.sentence(v, kind: r.kind) == "Silk on Top Overlay extends 3 mil outside the board region")
            #expect(abs(v.location.x - Double(203 * mil)) < 5 && abs(v.location.y - Double(100 * mil)) < 5, "the point outside: \(v.location)")
            // drc-view U3: the reach is measured from the point outside back to the region edge (x 200 mil).
            let c = try #require(v.closest)
            #expect(abs(hypot(c.b.x - c.a.x, c.b.y - c.a.y) - v.measured) <= 5 && abs(c.a.x - Double(203 * mil)) < 5 && abs(c.b.x - Double(200 * mil)) < 5, "\(c)")
        }
    }

    /// A board cutout: a track ending in it one, a track across it one (measured at least its half width), a track passing beside it
    /// none. A cutout with a hole contour: silk inside the hole is on the board (none), silk across the cutout's ring one.
    @Test func silkBoardCutout() {
        for (label, track, count, hole) in [("into", silkBar(40 * mil, 100 * mil), 1, false), ("across", silkBar(60 * mil, 140 * mil), 1, false),
                                            ("beside", silkBar(60 * mil, 140 * mil, y: 70 * mil), 0, false), ("in the hole", silkBar(102 * mil, 108 * mil, y: 95 * mil), 0, true),
                                            ("across the ring", silkBar(90 * mil, 110 * mil, y: 82 * mil), 1, true)] {
            let r = checkShape(board { b, _, _, _ in cutout(&b, hole: hole); b.tracks.append(track) }, silkBoardRule())[0]
            #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == count, "\(label): \(r)")
            if label == "across" { #expect(r.violations.first.map { $0.measured >= Double(5 * mil) - 5 } == true, "\(r.violations)") }
        }
    }

    /// A stroke text crossing the edge is measured on its drawn ink: one; one well inside: none. Bottom Overlay silk alike.
    @Test func silkBoardTextAndBottom() {
        for (x, count) in [(197 * mil, 1), (100 * mil, 0)] {
            let r = checkShape(board { b, _, _, _ in b.texts.append(silkText(x, y: 100 * mil)) }, silkBoardRule())[0]
            #expect(r.objectsTested == 1 && r.violationCount == count, "text at \(x): \(r)")
        }
        let r = checkShape(board { b, _, _, _ in b.tracks.append(silkBar(50 * mil, 198 * mil, layer: bottomOverlay)) }, silkBoardRule())[0]
        #expect(r.violations.map(\.layer) == [bottomOverlay], "\(r)")
    }

    /// Without a board outline the rule is not checked, with the reason.
    @Test func silkBoardNoShape() {
        let r = checkShape(board { b, _, _, _ in b.tracks.append(silkBar(250 * mil, 300 * mil)) }, outline: [], silkBoardRule())[0]
        #expect(r.status == .notChecked(reason: "the board has no board shape") && r.violationCount == 0, "\(r)")
    }

    /// The first rule by priority whose scope matches the silk object governs it (InComponent at priority 1 before All); an invalid
    /// scope refuses the rule; a saved waiver of the track (arity 1) waives it.
    @Test func silkBoardScopesAndWaivers() {
        var b = board { b, _, _, u1 in b.tracks.append(silkBar(50 * mil, 198 * mil, component: u1)); b.tracks.append(silkBar(50 * mil, 198 * mil, y: 50 * mil)) }
        let r = checkShape(b, silkBoardRule("Component", priority: 1, scope1: "InComponent('U1')"), silkBoardRule("All", priority: 2))
        #expect((r[0].objectsTested, r[0].violationCount, r[1].objectsTested, r[1].violationCount) == (1, 1, 1, 1), "\(r)")
        #expect(r[0].violations.first?.objects == [.primitive(b.document, PrimitiveRef(.tracks, 0))], "\(r[0].violations)")
        if case .notChecked = checkShape(b, silkBoardRule(scope1: "InComponent("))[0].status {} else { Issue.record("an invalid scope refuses the rule") }
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Track", index: 0)])]
        let waived = checkShape(b, silkBoardRule())[0]
        #expect(waived.objectsTested == 2 && waived.violationCount == 1 && waived.violations.first?.objects == [.primitive(b.document, PrimitiveRef(.tracks, 1))], "\(waived)")
    }

    /// Live: a silk track moved out of the board and back in, silk appended across the edge, removals: advanced equals a fresh run
    /// (violations and objects tested), `preview` equals the entries `advanced` adds; another outline (or none given) rebuilds.
    @Test func silkBoardAdvancedAndPreview() throws {
        let rules = [silkBoardRule()]
        func fresh(_ b: Board) -> PcbDrc { PcbDrc(b, scene: PCBScene(b), rules: rules, index: SpatialIndex(b), boardOutline: square) }
        let start = board { b, _, _, _ in cutout(&b); b.tracks.append(silkBar(20 * mil, 60 * mil)); b.tracks.append(silkBar(150 * mil, 198 * mil, y: 30 * mil)) }
        var state = fresh(start)
        #expect(state.report().results[0].violationCount == 1, "\(state.report().results[0])")
        #expect(state.advanced(to: start, index: SpatialIndex(start)) == nil && state.advanced(to: start, index: SpatialIndex(start), boardOutline: Array(square.dropLast())) == nil)
        let steps: [(String, BoardDelta)] = [
            ("move a track out of the board", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkBar(180 * mil, 260 * mil))])),
            ("move it back in", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkBar(20 * mil, 60 * mil))])),
            ("move it into the cutout", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(silkBar(20 * mil, 90 * mil))])),
            ("append silk across the edge", BoardDelta(added: [.init(.track(silkBar(150 * mil, 210 * mil, y: 170 * mil))), .init(.text(silkText(197 * mil, y: 100 * mil)))])),
            ("remove a track", BoardDelta(removed: [PrimitiveRef(.tracks, 1)])),
            ("remove a track and a text", BoardDelta(removed: [PrimitiveRef(.tracks, 0), PrimitiveRef(.texts, 0)])),
        ]
        var current = start
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next), boardOutline: square), "\(label)"), reference = fresh(next)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview: \(label)")
            state = advanced; current = next
        }
    }

    /// Corpus: DM3370 (oak-dm3370-rae, Altium 26.1.1) gives Altium's objects: Minimum Solder Mask Sliver 1 open (R195-1
    /// and U8-26, 0.024 mm) and 1 waived (C141-2 and a via), Silk To Silk 2 open (the two text pairs), Silk To Solder Mask 0.
    /// Skipped without the corpus board.
    @Test func corpusDM3370MatchesAltium() async throws {
        let url = Corpus.root.appending(path: "oak-dm3370-rae/design/PCB/DM3370.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("no \(url.path)") }
        let document = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped))
        let board = document.board
        let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.maskSilkKinds.contains($0.kind) }
        let report = PcbDrc(board, scene: PCBScene(board), rules: rules, connectivity: false, boardOutline: document.boardOutline()).report(cap: .max)
        func result(_ kind: String) throws -> PcbRuleCheck.Result { try #require(report.results.first { $0.kind == kind }, "\(kind)") }
        let sliver = try result("MinimumSolderMaskSliver"), silk = try result("SilkToSilkClearance"), mask = try result("SilkToSolderMaskClearance")
        #expect(sliver.violationCount == 1 && sliver.waivedCount == 1, "\(sliver)")
        let v = try #require(sliver.violations.first)
        #expect(Set(v.objects) == [.primitive(board.document, PrimitiveRef(.pads, 6)), .primitive(board.document, PrimitiveRef(.pads, 1103))]
                && abs(v.measured / 393_700.787 - 0.024) < 0.001, "\(v)")
        #expect(silk.violationCount == 2 && silk.violations.allSatisfy { $0.objects.allSatisfy { if case .primitive(_, let r) = $0 { r.kind == .texts } else { false } } }, "\(silk)")
        #expect(mask.violationCount == 0, "\(mask)")
    }
}
