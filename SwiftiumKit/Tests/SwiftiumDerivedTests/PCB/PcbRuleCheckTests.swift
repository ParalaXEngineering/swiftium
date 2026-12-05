import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import SwiftiumGeometry
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

/// A two-layer board with nets A and B; `build` adds the copper.
private func board(_ build: (inout Board, NetID, NetID) -> Void) -> Board {
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
    build(&board, a, b)
    return board
}

/// A horizontal track from x 0 to `length` mil at `y` mil.
private func track(_ board: inout Board, y: Int64, net: NetID?, layer: PcbLayer = top, width: Int64 = 10, length: Int64 = 100) {
    board.tracks.append(Track(header: .init(layer: layer, net: net), startX: 0, startY: y * mil, endX: length * mil, endY: y * mil, width: width * mil))
}

private func via(_ board: inout Board, x: Int64, y: Int64, net: NetID?, diameter: Int64 = 10) {
    board.vias.append(Via(header: .init(layer: multi, net: net), x: x * mil, y: y * mil, diameter: diameter * mil, holeSize: 4 * mil, startLayer: top, endLayer: bottom))
}

/// Two tracks on nets A and B, centrelines 20 mil apart, 10 mil wide: a 10 mil gap.
private let pair = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 20, net: netB) }

private func rule(_ kind: String, _ name: String, priority: Int = 1, scope1: String = "All", scope2: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

/// drc-view U3's invariant: a violation's closest points are `measured` apart, within the tolerance and the arc chord error.
func closestHolds(_ v: PcbRuleCheck.Violation) -> Bool {
    guard let c = v.closest else { return false }
    return abs(hypot(c.b.x - c.a.x, c.b.y - c.a.y) - v.measured) <= PcbRuleCheck.tolerance + PcbRuleCheck.chordError
}

@Suite struct PcbRuleCheckTests {
    /// A 10 mil gap breaks a 12 mil rule and meets a 10 mil one; a round via is measured exactly.
    @Test func clearanceAtAKnownSpacing() throws {
        let board = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 20, net: netB); via(&b, x: 50, y: -20, net: netB) }
        let tight = try #require(check(board, rule("Clearance", "Tight", ["GAP": "12mil"])).first)
        #expect(tight.status == .checked && tight.pairsTested == 2 && tight.violationCount == 2)
        for v in tight.violations {
            #expect(abs(v.measured - Double(10 * mil)) < 1 && v.required == Double(12 * mil) && v.layer == top && v.objects.count == 2)
        }
        let trackPair = try #require(tight.violations.first { $0.objects.allSatisfy { if case .primitive(_, let r) = $0 { r.kind == .tracks } else { false } } })
        #expect(abs(trackPair.location.y - Double(10 * mil)) < 1 && trackPair.bounds.maxY == Double(25 * mil))
        let exact = try #require(check(board, rule("Clearance", "Exact", ["GENERICCLEARANCE": "10mil", "GAP": "4mil"])).first)
        #expect(exact.status == .checked && exact.pairsTested == 2 && exact.violationCount == 0)
    }

    /// A saved matrix cell replaces the scalar for its object pair, in either order; a 0 cell is not checked and says so.
    @Test func matrixCells() throws {
        let board = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 20, net: netB); via(&b, x: 50, y: -20, net: netB) }
        let cell = try #require(check(board, rule("Clearance", "Cell", ["GENERICCLEARANCE": "8mil", "OBJECTCLEARANCES": "ClearanceObj_Via-ClearanceObj_Track:120000"])).first)
        #expect(cell.violationCount == 1 && cell.violations.first?.required == 120_000 && cell.pairsTested == 1)
        let zero = try #require(check(board, rule("Clearance", "Zero", ["GAP": "12mil", "OBJECTCLEARANCES": "ClearanceObj_Track-ClearanceObj_Track:0;junk"])).first)
        guard case .partial(let reason) = zero.status else { Issue.record("\(zero.status)"); return }
        #expect(reason.contains("1 pairs are not checked: their matrix cell is 0") && reason.contains("Track-Track") && reason.contains("1 matrix entries are unreadable"))
        #expect(zero.pairsTested == 1 && zero.violationCount == 1)
    }

    /// Per-layer rules scoped by `ExistsOnLayer` (an imported board's Clearance_1/_2 shape): a through via exists on every layer
    /// of its span, so the inner and outer 8 mil rules govern its pairs (6 mil gaps, one violation each) and the 12 mil All rule
    /// below them gets none. ExistsOnLayer was unknown, so both pairs fell to the All rule.
    @Test func existsOnLayerScopesGovernTheirPairs() throws {
        let mid = PcbLayer(0x0100_0002)
        var b = Board()
        for (i, (layer, name)) in [(top, "Top Layer"), (mid, "Layer 1"), (bottom, "Bottom Layer")].enumerated() {
            b.layers.append(BoardLayer(layer: layer, name: name, stackPosition: i))
        }
        let netA = b.nets.append(Net(name: "A")), netB = b.nets.append(Net(name: "B"))
        track(&b, y: 0, net: netA); track(&b, y: 0, net: netA, layer: mid); via(&b, x: 50, y: 16, net: netB)
        let e = PcbQueryEvaluator(b)
        let exists = e.match("ExistsOnLayer('Layer 1')"), on = e.match("OnLayer('Layer 1')")
        #expect(exists.status == .exact && exists.primitiveCount == 2 && on.primitiveCount == 1, "\(exists.status) \(exists.primitiveCount) \(on.primitiveCount)")
        let inner = "ExistsOnLayer('Layer 1')", outer = "ExistsOnLayer('Top Layer') Or ExistsOnLayer('Bottom Layer')"
        let results = check(b, rule("Clearance", "Inner", priority: 1, scope1: inner, scope2: inner, ["GAP": "8mil"]),
                            rule("Clearance", "Outer", priority: 2, scope1: outer, scope2: outer, ["GAP": "8mil"]),
                            rule("Clearance", "All", priority: 3, ["GAP": "12mil"]))
        #expect(results.map(\.status) == [.checked, .checked, .checked] && results.map(\.violationCount) == [1, 1, 0], "\(results.map(\.status)) \(results.map(\.violationCount))")
        #expect(results[0].violations.first?.layer == mid && results[1].violations.first?.layer == top, "\(results.map(\.violations))")
    }

    /// Copper text is checked as the scene draws it, against other copper under the `Text` matrix word: stroke text (round-pen
    /// segments, one violation per text pair) and TrueType glyphs; a 0 `Text` cell is governed but unchecked.
    @Test func copperTextIsChecked() throws {
        for (kind, font, stroke) in [(UInt8(0), "", UInt16?(1)), (1, "Arial", nil)] {
            func result(trackY: Int64, matrix: String = "") -> PcbRuleCheck.Result {
                let board = board { b, netA, _ in
                    _ = b.texts.append(.init(header: .init(layer: top), x: 0, y: 0, height: 100 * mil, strokeWidth: 10 * mil, rotation: 0, mirrored: false,
                                             kind: kind, font: font, text: "I", strokeFont: stroke))
                    track(&b, y: trackY, net: netA, width: 2, length: 50)
                }
                return check(board, rule("Clearance", "C", ["GAP": "10mil", "OBJECTCLEARANCES": matrix]))[0]
            }
            let touching = result(trackY: 30)
            #expect(touching.status == .checked && touching.violationCount == 1 && touching.violations[0].measured == 0 && touching.violations[0].required == Double(10 * mil))
            #expect(result(trackY: 1000).violationCount == 0)
            // A nonzero Text-Track cell replaces the scalar; 0 leaves the pair governed but unchecked.
            #expect(result(trackY: 130, matrix: "ClearanceObj_Text-ClearanceObj_Track:1000000").violations.first?.required == 1_000_000)
            let zero = result(trackY: 30, matrix: "ClearanceObj_Text-ClearanceObj_Track:0")
            guard case .partial(let reason) = zero.status else { Issue.record("\(zero.status)"); return }
            #expect(zero.violationCount == 0 && reason.contains("1 pairs are not checked: their matrix cell is 0") && reason.contains("Text"))
        }
    }

    /// A pad that wholly contains a later glyph of a text (no edges cross, the first glyph lies outside) is still a violation:
    /// containment is tested for every disconnected part of the merged text outline.
    @Test func padContainingLaterGlyphOfText() throws {
        let board = board { b, netA, _ in
            _ = b.texts.append(.init(header: .init(layer: top), x: 0, y: 0, height: 100 * mil, strokeWidth: 10 * mil, rotation: 0, mirrored: false,
                                     kind: 1, font: "Arial", text: "II", strokeFont: nil))
            let shape = PadShape(shape: 2, sizeX: 30 * mil, sizeY: 400 * mil)
            b.pads.append(Pad(header: .init(layer: top, net: netA), designator: "1", x: 45 * mil, y: 50 * mil, top: shape, middle: shape,
                              bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        }
        let r = check(board, rule("Clearance", "C", ["GAP": "1mil"]))[0]
        #expect(r.violationCount == 1 && r.violations[0].measured == 0)
    }

    /// Different Nets Only skips a same-net pair, Any Net tests it; Ignore Pad to Pad exempts one footprint's pads.
    @Test func connectiveCheckingAndFootprintPads() throws {
        let same = board { b, netA, _ in track(&b, y: 0, net: netA); track(&b, y: 20, net: netA) }
        let different = try #require(check(same, rule("Clearance", "Default", ["GAP": "12mil"])).first)
        #expect(different.status == .checked && different.pairsTested == 0 && different.violationCount == 0)
        #expect(check(same, rule("Clearance", "Any", ["GAP": "12mil", "NETSCOPE": "AnyNet"]))[0].violationCount == 1)
        #expect(check(pair, rule("Clearance", "Same", ["GAP": "12mil", "NETSCOPE": "SameNetOnly"]))[0].pairsTested == 0)
        let pads = board { b, netA, netB in
            let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SO8"))
            let shape = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
            for (x, net) in [(Int64(0), netA), (30, netB)] {
                b.pads.append(Pad(header: .init(layer: top, net: net, component: u1), designator: "\(x)", x: x * mil, y: 0, top: shape, middle: shape,
                                  bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
            }
        }
        let ignored = check(pads, rule("Clearance", "Ignore", ["GAP": "12mil", "IGNOREPADTOPADCLEARANCEINFOOTPRINT": "TRUE"]))[0]
        #expect(ignored.status == .checked && ignored.pairsTested == 0)
        let tested = check(pads, rule("Clearance", "Pads", ["GAP": "12mil", "IGNOREPADTOPADCLEARANCEINFOOTPRINT": "FALSE"]))[0]
        #expect(tested.violationCount == 1 && abs((tested.violations.first?.measured ?? 0) - Double(10 * mil)) < 1)
    }

    /// A net tie (pads on A and B, no-net copper bridging them) is exempt against its own copper and nets A and B; net C
    /// beside it is still reported. Without the net-tie kind every pair is ordinary copper.
    @Test func netTieExemption() throws {
        func tie(_ netTie: Bool) -> Board {
            board { b, netA, netB in
                let netC = b.nets.append(Net(name: "C"))
                let nt = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "NT1", pattern: "Net Tie", kind: netTie ? .netTieNoBOM : .standard))
                let shape = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
                for (x, net) in [(Int64(0), netA), (60, netB)] {
                    b.pads.append(Pad(header: .init(layer: top, net: net, component: nt), designator: "\(x)", x: x * mil, y: 0, top: shape, middle: shape,
                                      bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
                }
                b.tracks.append(Track(header: .init(layer: top, net: nil, component: nt), startX: 0, startY: 0, endX: 60 * mil, endY: 0, width: 10 * mil))
                track(&b, y: 20, net: netA)
                track(&b, y: -20, net: netC)
            }
        }
        let gap = rule("Clearance", "Gap", ["GAP": "12mil"])
        let plain = check(tie(false), gap)[0]
        #expect(plain.status == .checked && plain.violationCount == 7)
        let tied = tie(true), exempt = check(tied, gap)[0]
        // Net C against the tie track and both tie pads stays; tie track-pads, A track-tie track and A track-pad B are exempt.
        #expect(exempt.violationCount == 3 && exempt.violations.allSatisfy { $0.objects.contains(.primitive(tied.document, PrimitiveRef(.tracks, 2))) })
        // The exemption is a rule, not a caveat: the result stays exact.
        #expect(exempt.status == .checked)
    }

    /// The exemption never covers a keep-out: one of the tie's own footprint, or carrying a tied net, still meets the tie's pad.
    @Test func netTieDoesNotExemptKeepouts() throws {
        func violations(component: Bool) -> Int {
            let board = board { b, netA, netB in
                let nt = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "NT1", pattern: "Net Tie", kind: .netTieNoBOM))
                let shape = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
                for (x, net) in [(Int64(0), netA), (60, netB)] {
                    b.pads.append(Pad(header: .init(layer: top, net: net, component: nt), designator: "\(x)", x: x * mil, y: 0, top: shape, middle: shape,
                                      bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
                }
                b.tracks.append(Track(header: .init(layer: top, flags: 0x020C, net: component ? nil : netA, component: component ? nt : nil),
                                      startX: 0, startY: 20 * mil, endX: 60 * mil, endY: 20 * mil, width: 10 * mil))
            }
            return check(board, rule("Clearance", "Gap", ["GAP": "12mil"]))[0].violationCount
        }
        #expect(violations(component: true) == 2 && violations(component: false) == 2)
    }

    /// A tie pad the scene cannot draw still ties its net: net-B copper beside the tie's track and pad A is exempt.
    @Test func netTieUndrawnPadStillTies() throws {
        let board = board { b, netA, netB in
            let nt = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "NT1", pattern: "Net Tie", kind: .netTieNoBOM))
            let good = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil), bad = PadShape(shape: 7, sizeX: 20 * mil, sizeY: 20 * mil)
            for (x, net, shape) in [(Int64(0), netA, good), (500, netB, bad)] {
                b.pads.append(Pad(header: .init(layer: top, net: net, component: nt), designator: "\(x)", x: x * mil, y: 0, top: shape, middle: shape,
                                  bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
            }
            b.tracks.append(Track(header: .init(layer: top, net: nil, component: nt), startX: 0, startY: 0, endX: 60 * mil, endY: 0, width: 10 * mil))
            b.tracks.append(Track(header: .init(layer: top, net: netB), startX: 0, startY: 20 * mil, endX: 60 * mil, endY: 20 * mil, width: 10 * mil))
        }
        let result = check(board, rule("Clearance", "Gap", ["GAP": "12mil"]))[0]
        guard case .partial(let reason) = result.status else { Issue.record("\(result.status)"); return }
        #expect(result.violationCount == 0 && reason.contains("1 copper objects the scene cannot draw") && !reason.contains("net-tie"))
    }

    /// The first rule by priority whose scopes match a pair governs it, whatever the input order.
    @Test func priorityWinner() {
        let narrow = rule("Clearance", "Net A", priority: 1, scope1: "InNet('A')", ["GAP": "10mil"])
        let wide = rule("Clearance", "All", priority: 2, ["GAP": "12mil"])
        let first = check(pair, wide, narrow)
        #expect(first.map(\.pairsTested) == [0, 1] && first.map(\.violationCount) == [0, 0])
        var promoted = wide, demoted = narrow
        promoted.priority = 1; demoted.priority = 2
        let second = check(pair, promoted, demoted)
        #expect(second.map(\.pairsTested) == [1, 0] && second.map(\.violationCount) == [1, 0])
    }

    /// Width limits per layer when saved, else the global ones; a higher-priority rule takes the objects it matches.
    @Test func widthPerLayer() throws {
        let board = board { b, netA, _ in
            track(&b, y: 0, net: netA, width: 10); track(&b, y: 40, net: netA, width: 15); track(&b, y: 0, net: netA, layer: bottom, width: 10)
            b.arcs.append(Arc(header: .init(layer: top, net: netA), centerX: 0, centerY: 100 * mil, radius: 20 * mil, startAngle: 0, endAngle: 90, width: 9 * mil))
        }
        let limits = ["MINLIMIT": "8mil", "MAXLIMIT": "12mil", "PREFEREDWIDTH": "10mil", "BOTTOMLAYER_MINWIDTH": "11mil", "TOPLAYER_MINWIDTH": "8mil",
                      "CHECKCONNECTEDCOPPER": "FALSE"]
        let width = try #require(check(board, rule("Width", "Width", priority: 2, limits)).first)
        #expect(width.status == .checked && width.objectsTested == 4 && width.violationCount == 2)
        #expect(Set(width.violations.map { [$0.layer.rawValue, UInt32($0.measured / 10_000), UInt32($0.required / 10_000)] }) == [[top.rawValue, 15, 12], [bottom.rawValue, 10, 11]])
        let both = check(board, rule("Width", "Width", priority: 2, limits), rule("Width", "Arcs", priority: 1, scope1: "IsArc", ["MINLIMIT": "10mil", "MAXLIMIT": "20mil", "CHECKCONNECTEDCOPPER": "FALSE"]))
        #expect(both.map(\.objectsTested) == [3, 1] && both.map(\.violationCount) == [2, 1])
        #expect(abs((both[1].violations.first?.location.x ?? 0) - 20 * cos(.pi / 4) * 10_000) < 1)
        // An unsaved checking mode is the individual check (Altium writes none for a new rule); a malformed layer limit
        // falls back to the global one and says so, as does an unreadable mode.
        var unsaved = limits
        unsaved["CHECKCONNECTEDCOPPER"] = nil
        #expect(check(board, rule("Width", "Width", priority: 2, unsaved)).first?.status == .checked)
        var garbled = limits
        garbled["TOPLAYER_MINWIDTH"] = "garbage"; garbled["CHECKCONNECTEDCOPPER"] = "MAYBE"
        guard case .partial(let reason) = check(board, rule("Width", "Garbled", garbled))[0].status else { Issue.record("not partial"); return }
        #expect(reason.contains("1 per-layer width limits are unreadable") && reason.contains("CHECKCONNECTEDCOPPER) is unreadable"))
    }

    /// B324: a scope on a top component's layer governs the primitives it matches itself, not the component's other-layer tracks.
    @Test func widthScopeIsNotGroupExpanded() throws {
        let board = board { b, netA, _ in
            let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
            b.tracks.append(Track(header: .init(layer: top, net: netA, component: u1), startX: 0, startY: 0, endX: 100 * mil, endY: 0, width: 5 * mil))
            b.tracks.append(Track(header: .init(layer: bottom, net: netA, component: u1), startX: 0, startY: 50 * mil, endX: 100 * mil, endY: 50 * mil, width: 5 * mil))
        }
        let width = try #require(check(board, rule("Width", "Top", scope1: "OnLayer('Top Layer') Or OnLayer('Multi Layer')",
                                                   ["MINLIMIT": "8mil", "MAXLIMIT": "12mil", "CHECKCONNECTEDCOPPER": "FALSE"])).first)
        #expect(width.objectsTested == 1 && width.violationCount == 1 && width.violations.first?.layer == top)
    }

    /// (Altium 34, 2026-11-17): a scope unknown only for objects Width never checks (a component's Width) leaves the check
    /// exact; one unknown for a track does not.
    @Test func widthIgnoresUnknownScopeOfUncheckedKinds() throws {
        let board = board { b, netA, _ in
            b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
            track(&b, y: 0, net: netA, width: 5)
        }
        let limits = ["MINLIMIT": "8mil", "MAXLIMIT": "12mil"]
        let width = try #require(check(board, rule("Width", "Top", scope1: "OnLayer('Top Layer') And (AsMils(Width) < 6)", limits)).first)
        #expect(width.status == .checked && width.violationCount == 1)
        let track = try #require(check(board, rule("Width", "Top", scope1: "OnLayer('Top Layer') And (TraceLength < 6)", limits)).first)
        #expect(track.status != .checked)
    }

    /// B324 (Likely, Altium 2026-11-17): a track on a saved differential pair's net is never Width-checked, whatever the
    /// DiffPairsRouting rules (enabled, disabled, other scope or none); without a saved pair it is.
    @Test func diffPairTracksAreNeverWidthChecked() throws {
        var paired = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 40, net: netB) }
        var classes = PcbClasses()
        classes.differentialPairs = [.init(name: "P", positiveNet: "A", negativeNet: "X")]
        paired.classes = classes
        let width = rule("Width", "W", ["MINLIMIT": "20mil", "MAXLIMIT": "30mil", "CHECKCONNECTEDCOPPER": "FALSE"])
        func run(_ board: Board, _ pairRule: PcbRules.Rule?) throws -> PcbRuleCheck.Result {
            var board = board
            board.rules = PcbRules(rules: pairRule.map { [$0] } ?? [], issues: [])
            return try #require(check(board, width).first)
        }
        var dp = rule("DiffPairsRouting", "DP", scope1: "InAnyDifferentialPair", [:])
        let exempt = try run(paired, dp)
        #expect(exempt.status == .checked && exempt.objectsTested == 1 && exempt.violationCount == 1)
        #expect(try run(paired, nil).violationCount == 1)
        #expect(try run(paired, rule("DiffPairsRouting", "DP", scope1: "InNet('B')", [:])).violationCount == 1)
        #expect(try run(pair, dp).violationCount == 2)
        dp.enabled = false
        #expect(try run(paired, dp).violationCount == 1)
    }

    /// Internal planes are not Clearance-checked (Altium: no violation in a split-plane region) and no longer make the result
    /// partial; a scope unknown only by `InPolygon` for a split plane on a plane layer is exact, one on a signal layer stays partial.
    @Test func planesAndSplitPlaneScopes() throws {
        let plane = PcbLayer(0x0101_0001)
        func split(on layer: PcbLayer) -> Board {
            board { b, netA, netB in
                track(&b, y: 0, net: netA); track(&b, y: 20, net: netB)
                b.layers.append(BoardLayer(layer: plane, name: "GND", stackPosition: 2))
                let outline = b.shapeOutlines.append([ShapeVertex(x: 0, y: 500 * mil), ShapeVertex(x: 100 * mil, y: 500 * mil), ShapeVertex(x: 100 * mil, y: 600 * mil)])
                _ = b.polygons.append(Polygon(layer: layer, net: netB, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
            }
        }
        let clearance = rule("Clearance", "C", scope1: "Not InPolygon", ["GAP": "12mil"])
        let width = rule("Width", "W", scope1: "Not InPolygon", ["MINLIMIT": "8mil", "MAXLIMIT": "12mil", "CHECKCONNECTEDCOPPER": "FALSE"])
        let planar = check(split(on: plane), clearance, width)
        #expect(planar.map(\.status) == [.checked, .checked] && planar.map(\.violationCount) == [1, 0])
        let onSignal = try #require(check(split(on: top), clearance).first)
        guard case .partial(let reason) = onSignal.status else { Issue.record("\(onSignal.status)"); return }
        #expect(reason.contains("scope 1 is unknown for 1 objects (InPolygon)"))
    }

    /// Lengths beyond the scene's coordinate range and negative matrix cells are refused, never treated as limits.
    @Test func outOfRangeValues() {
        for gap in ["1e308mil", "1e12mil", "infmil", "12"] {
            if case .notChecked = check(pair, rule("Clearance", "Huge", ["GAP": gap]))[0].status {} else { Issue.record("GAP=\(gap) was checked") }
        }
        if case .notChecked = check(pair, rule("Width", "Huge", ["MINLIMIT": "1e308mil", "MAXLIMIT": "12mil"]))[0].status {} else { Issue.record("huge width checked") }
        let negative = check(pair, rule("Clearance", "Negative", ["GAP": "12mil", "OBJECTCLEARANCES": "ClearanceObj_Track-ClearanceObj_Track:-1"]))[0]
        guard case .partial(let reason) = negative.status else { Issue.record("\(negative.status)"); return }
        #expect(reason.contains("1 pairs are not checked: their matrix cell is negative or out of range (Track-Track)") && negative.pairsTested == 0)
    }

    /// Copper the scene draws approximately or on only some layers makes the check partial.
    @Test func approximateSceneCopper() {
        let pad = board { b, netA, _ in
            let good = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil), bad = PadShape(shape: 7, sizeX: 20 * mil, sizeY: 20 * mil)
            b.pads.append(Pad(header: .init(layer: multi, net: netA), designator: "1", x: 0, y: 0, top: good, middle: good, bottom: bad,
                              holeSize: 10 * mil, rotation: 0, plated: true, stackMode: 1))
        }
        let region = board { b, netA, _ in
            let outline = b.shapeOutlines.append([ShapeVertex(x: 50 * mil, y: 0),
                                                  ShapeVertex(x: -50 * mil, y: 0, isArc: true, centerX: 0, centerY: 0, radius: 50 * mil, startAngle: 0, endAngle: 180)])
            b.shapeBasedRegions.append(ShapeBasedRegion(header: .init(layer: top, net: netA), kind: 0, outline: outline, holes: 0..<0))
        }
        let result = check(pad, rule("Clearance", "Any", ["GAP": "12mil"]))[0]
        guard case .partial(let reason) = result.status else { Issue.record("\(result.status)"); return }
        #expect(reason.contains("1 copper objects are drawn approximately or on only some of their layers"))
        // A shape-region arc drawn by the documented end-vertex convention is the checked copper, not an approximation.
        if case .partial(let reason) = check(region, rule("Clearance", "Any", ["GAP": "12mil"]))[0].status { #expect(!reason.contains("drawn approximately")) }
    }

    /// (Altium 26.1.1): under an 8 mil rule gaps of 7.98 and 7.995 mil are violations, 8.000 and 8.005 are not; for a
    /// track pair and for an arc and a track.
    @Test(arguments: [false, true]) func clearanceToleranceMatchesAltium(arc: Bool) {
        for (gap, violates) in [(79_800, true), (79_950, true), (80_000, false), (80_050, false)] as [(Int64, Bool)] {
            let board = board { b, netA, netB in
                if arc {
                    b.arcs.append(Arc(header: .init(layer: top, net: netA), centerX: 0, centerY: 0, radius: 50 * mil, startAngle: 0, endAngle: 180, width: 10 * mil))
                    b.tracks.append(Track(header: .init(layer: top, net: netB), startX: -20 * mil, startY: 60 * mil + gap, endX: 20 * mil, endY: 60 * mil + gap, width: 10 * mil))
                } else {
                    b.tracks.append(Track(header: .init(layer: top, net: netA), startX: 0, startY: 0, endX: 100 * mil, endY: 0, width: 10 * mil))
                    b.tracks.append(Track(header: .init(layer: top, net: netB), startX: 0, startY: 10 * mil + gap, endX: 100 * mil, endY: 10 * mil + gap, width: 10 * mil))
                }
            }
            #expect(check(board, rule("Clearance", "Eight", ["GAP": "8mil"]))[0].violationCount == (violates ? 1 : 0), "arc \(arc) gap \(gap)")
        }
    }

    /// Arcs keep the chord error up to the 4096-chord ceiling; beyond it the error is reported.
    @Test func arcChordCeiling() throws {
        let full = { (r: Double) in PcbRuleCheck.Outline(.arc(center: .init(x: 0, y: 0), radius: r, startAngle: 0, endAngle: 360, width: 1e5)) }
        #expect(try #require(full(1.3e7)).error <= PcbRuleCheck.chordError)
        let capped = try #require(full(1e9))
        #expect(capped.edges.count == 4096 && capped.error > 290 && capped.error < 300)
        let huge = board { b, netA, _ in
            b.arcs.append(Arc(header: .init(layer: top, net: netA), centerX: 0, centerY: 0, radius: 100_000 * mil, startAngle: 0, endAngle: 360, width: 10 * mil))
        }
        guard case .partial(let reason) = check(huge, rule("Clearance", "Any", ["GAP": "12mil"]))[0].status else { Issue.record("not partial"); return }
        #expect(reason.contains("arc chords up to 29"))
    }

    /// Dense copper: every violation is counted, only the worst `violationCap` are kept, largest shortfall first.
    @Test func denseViolationsAreCapped() throws {
        let dense = board { b, netA, netB in
            for i in 0..<1200 { track(&b, y: Int64(i) * 20, net: i % 2 == 0 ? netA : netB, length: 10) }
            track(&b, y: 1199 * 20 + 15, net: netA, length: 10)
        }
        let result = check(dense, rule("Clearance", "Tight", ["GAP": "12mil"]))[0]
        #expect(result.violationCount == 1200 && result.violations.count == PcbRuleCheck.violationCap)
        let shortfalls = result.violations.map { $0.required - $0.measured }
        #expect(abs(shortfalls[0] - Double(7 * mil)) < 1 && zip(shortfalls, shortfalls.dropFirst()).allSatisfy { $0 >= $1 })
        let all = PcbRuleCheck.run(dense, scene: PCBScene(dense), rules: [rule("Clearance", "Tight", ["GAP": "12mil"])], cap: .max).results[0]
        #expect(all.violationCount == 1200 && all.violations.count == 1200)
        let key = { (v: PcbRuleCheck.Violation) in abs(v.required - v.measured) }
        #expect(zip(all.violations, all.violations.dropFirst()).allSatisfy { key($0) >= key($1) })
        #expect(all.violations.prefix(PcbRuleCheck.violationCap).map(\.location) == result.violations.map(\.location))
        let none = PcbRuleCheck.run(dense, scene: PCBScene(dense), rules: [rule("Clearance", "Tight", ["GAP": "12mil"])], cap: 0).results[0]
        #expect(none.violationCount == 1200 && none.violations.isEmpty)
    }

    /// Unknown scope matches make the check partial, also for lower-priority rules; what cannot be read is not checked.
    @Test func partialAndNotChecked() async {
        let results = check(pair, rule("Clearance", "BGA", priority: 1, scope1: "IsBGA", ["GAP": "12mil"]), rule("Clearance", "Rest", priority: 2, ["GAP": "12mil"]),
                            rule("Clearance", "Broken", priority: 3, scope1: "InNet(", ["GAP": "12mil"]), rule("Clearance", "Pairs", priority: 4, ["GAP": "12mil", "NETSCOPE": "SameDiffPairs"]),
                            rule("Width", "No max", ["MINLIMIT": "8mil"]), rule("HoleSize", "Holes", [:]))
        guard case .partial(let bga) = results[0].status, case .partial(let rest) = results[1].status else { Issue.record("\(results.map(\.status))"); return }
        #expect(bga.contains("scope 1 is unknown") && bga.contains("IsBGA") && rest.contains("higher-priority rule BGA has unknown scope matches"))
        #expect(results[1].violationCount == 1)
        for r in results[2...] { if case .notChecked = r.status {} else { Issue.record("\(r.rule): \(r.status)") } }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return PcbRuleCheck.run(pair, scene: PCBScene(pair), rules: [rule("Clearance", "Tight", ["GAP": "12mil"])])
        }.value
        #expect(cancelled.results.map(\.status) == [.notChecked(reason: "Cancelled")])
    }

    /// Touching copper is connected: two no-net tracks meeting end to end are not a clearance pair (Altium round 2), and
    /// 4 mil apart (limit 8) neither (B319, Altium: no-net tracks are never checked against each other); a no-net track
    /// touching a netted one differs, a same-net touch is exempt, and a no-net track inside a keep-out that bars tracks is still reported.
    @Test func touchingNoNetCopperIsConnected() throws {
        func run(_ build: @escaping (inout Board, NetID, NetID) -> Void, restrictions: Bool = false) -> Int {
            var board = board(build)
            if restrictions { board.keepoutRestrictions["Track"] = [0: 0x02] }
            return check(board, rule("Clearance", "C", ["GAP": "8mil"]))[0].violationCount
        }
        func seg(_ b: inout Board, _ x0: Int64, _ x1: Int64, net: NetID?, flags: UInt16 = 0) {
            b.tracks.append(Track(header: .init(layer: top, flags: flags, net: net), startX: x0 * mil, startY: 0, endX: x1 * mil, endY: 0, width: 10 * mil))
        }
        #expect(run { b, _, _ in seg(&b, 0, 100, net: nil); seg(&b, 100, 200, net: nil) } == 0)
        #expect(run { b, _, _ in seg(&b, 0, 100, net: nil); seg(&b, 114, 200, net: nil) } == 0)
        #expect(run { b, a, _ in seg(&b, 0, 100, net: nil); seg(&b, 114, 200, net: a) } == 1)
        #expect(run { b, a, _ in seg(&b, 0, 100, net: nil); seg(&b, 100, 200, net: a) } == 1)
        #expect(run { b, a, _ in seg(&b, 0, 100, net: a); seg(&b, 100, 200, net: a) } == 0)
        #expect(run({ b, _, _ in seg(&b, 0, 100, net: nil, flags: 0x020C); seg(&b, 20, 80, net: nil) }, restrictions: true) == 1)
        func pad(_ b: inout Board, _ x: Int64, net: NetID?) {
            let shape = PadShape(shape: 2, sizeX: 30 * mil, sizeY: 30 * mil)
            b.pads.append(Pad(header: .init(layer: top, net: net), designator: "1", x: x * mil, y: 0, top: shape, middle: shape,
                              bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0))
        }
        // (e) overlapping no-net pads are reported; (f) a no-net pad on a no-net track is not (B1443).
        #expect(run { b, _, _ in pad(&b, 0, net: nil); pad(&b, 10, net: nil) } == 1)
        #expect(run { b, _, _ in pad(&b, 0, net: nil); seg(&b, 0, 100, net: nil) } == 0)
        // (g) crossing no-net tracks are exempt.
        #expect(run { b, _, _ in
            seg(&b, 0, 100, net: nil)
            b.tracks.append(Track(header: .init(layer: top, net: nil), startX: 50 * mil, startY: -50 * mil, endX: 50 * mil, endY: 50 * mil, width: 10 * mil))
        } == 0)
    }

    /// A keep-out (flags 0x0200) clears copper of its own saved net too, and is not tested against another keep-out (Altium
    /// 26.1.1 LimeSDR/Urukul reports); keep-outs saving no restrictions bar all kinds and leave the result partial.
    @Test func keepoutsClearEveryNetButNotEachOther() throws {
        let board = board { b, netA, _ in
            for y: Int64 in [0, -15] {
                b.tracks.append(Track(header: .init(layer: top, flags: 0x020C, net: netA), startX: 0, startY: y * mil, endX: 100 * mil, endY: y * mil, width: 10 * mil))
            }
            track(&b, y: 20, net: netA)
        }
        let result = check(board, rule("Clearance", "Default", ["GAP": "12mil"]))[0]
        #expect(result.pairsTested == 1 && result.violationCount == 1 && abs((result.violations.first?.measured ?? 0) - Double(10 * mil)) < 1)
        guard case .partial(let reason) = result.status else { Issue.record("\(result.status)"); return }
        #expect(reason == "2 keep-out objects on signal layers save no restrictions and are checked against all copper")
    }

    /// A keep-out meets only the kinds its saved restriction bars: tracks only (0x02) flags the track and
    /// ignores the via, vias only (0x01) the reverse, a saved 0 bars nothing (Altium 26.1.1: a keep-out fill saving 0
    /// gave no Clearance violation). Known restrictions leave the result checked.
    @Test func keepoutRestrictionsPickTheObjectKinds() throws {
        var board = board { b, netA, netB in
            b.tracks.append(Track(header: .init(layer: top, flags: 0x020C, net: netA), startX: 0, startY: 0, endX: 100 * mil, endY: 0, width: 10 * mil))
            track(&b, y: 20, net: netB)
            via(&b, x: 50, y: -20, net: netB)
        }
        func flagged(_ bits: UInt8) -> [PrimitiveKind] {
            board.keepoutRestrictions["Track"] = [0: bits]
            let result = check(board, rule("Clearance", "Default", ["GAP": "12mil"]))[0]
            #expect(result.status == .checked && result.pairsTested == result.violationCount)
            return result.violations.flatMap(\.objects).compactMap { if case .primitive(_, let r) = $0, r.slot != 0 || r.kind != .tracks { r.kind } else { nil } }.sorted()
        }
        #expect(flagged(0x02) == [.tracks])
        #expect(flagged(0x01) == [.vias])
        #expect(flagged(0x04 | 0x08 | 0x10) == [])
        #expect(flagged(0) == [])
    }

    /// A keep-out's saved net does not pick its rule either: `InNet('A')` (higher priority, 5 mil) does not match a keep-out
    /// saved on A, so the `All` rule (12 mil) governs it against the net-B track 10 mil away.
    @Test func keepoutScopesSeeNoNet() throws {
        var board = board { b, netA, netB in
            b.tracks.append(Track(header: .init(layer: top, flags: 0x020C, net: netA), startX: 0, startY: 0, endX: 100 * mil, endY: 0, width: 10 * mil))
            track(&b, y: 20, net: netB)
        }
        board.keepoutRestrictions["Track"] = [0: 0x02]
        let results = check(board, rule("Clearance", "Net A", priority: 1, scope1: "InNet('A')", ["GAP": "5mil"]), rule("Clearance", "All", priority: 2, ["GAP": "12mil"]))
        #expect(results.map(\.pairsTested) == [0, 1] && results.map(\.violationCount) == [0, 1] && results.map(\.status) == [.checked, .checked])
    }

    /// Saved waivers of the governing rule mark their pair in either order and their width object waived (kept
    /// in `waived`, out of the open count); the same pair waived under another rule and other pairs stay open. Unreadable
    /// waivers and unknown kind words leave the result partial; a `Net`-`Net` waiver is read (it names no Clearance pair).
    @Test func waivedViolationsAreNotReported() throws {
        var board = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 20, net: netB); via(&b, x: 50, y: -20, net: netB) }
        let gap = rule("Clearance", "Gap", ["GAP": "12mil"]), width = rule("Width", "Width", priority: 2, ["MINLIMIT": "12mil", "MAXLIMIT": "20mil", "CHECKCONNECTEDCOPPER": "FALSE"])
        #expect(check(board, gap, width).map(\.violationCount) == [2, 2])
        func waive(_ rule: Int?, _ objects: [(String, UInt32)]?) -> PCBWaivedViolation {
            PCBWaivedViolation(rule: rule, objects: objects?.map { .init(kind: $0.0, index: $0.1) })
        }
        board.waivedViolations = [waive(1, [("Track", 1), ("Track", 0)]), waive(2, [("Track", 1)]), waive(3, [("Via", 0), ("Track", 0)])]
        let waived = check(board, gap, width)
        #expect(waived.map(\.violationCount) == [1, 1] && waived.map(\.status) == [.checked, .checked])
        let kept = try #require(waived[0].violations.first)
        #expect(Set(kept.objects) == [.primitive(board.document, PrimitiveRef(.tracks, 0)), .primitive(board.document, PrimitiveRef(.vias, 0))])
        #expect(waived[1].violations.first?.objects == [.primitive(board.document, PrimitiveRef(.tracks, 0))])
        #expect(waived.map(\.waivedCount) == [1, 1] && waived.allSatisfy { $0.waived.allSatisfy(\.waived) && !$0.violations.contains(where: \.waived) })
        #expect(Set(waived[0].waived[0].objects) == [.primitive(board.document, PrimitiveRef(.tracks, 0)), .primitive(board.document, PrimitiveRef(.tracks, 1))])
        board.waivedViolations += [waive(nil, [("Pad", 0)]), waive(1, nil), waive(1, [("Net", 0), ("Net", 1)]), waive(1, [("Dimension", 0)])]
        let partial = check(board, gap)[0]
        guard case .partial(let reason) = partial.status else { Issue.record("\(partial.status)"); return }
        #expect(partial.violationCount == 1 && partial.waivedCount == 1 && reason == "2 saved waivers are unreadable: violations they may waive are reported; "
            + "1 saved waivers name objects not checked as such and are not applied (Dimension)")
    }

    /// Arcs within the chord tolerance, ovals exactly; a rounded rectangle is its core swept by the corner radius.
    @Test func curvedCopper() throws {
        let board = board { b, netA, netB in
            b.arcs.append(Arc(header: .init(layer: top, net: netA), centerX: 0, centerY: 0, radius: 50 * mil, startAngle: 0, endAngle: 180, width: 10 * mil))
            via(&b, x: 0, y: 0, net: netB)
            let oval = PadShape(shape: 1, sizeX: 40 * mil, sizeY: 20 * mil)
            b.pads.append(Pad(header: .init(layer: top, net: netA), designator: "1", x: 300 * mil, y: 0, top: oval, middle: oval, bottom: oval,
                              holeSize: 0, rotation: 0, plated: false, stackMode: 0))
            via(&b, x: 300, y: 30, net: netB)
        }
        let result = check(board, rule("Clearance", "Wide", ["GAP": "50mil"]))[0]
        let gaps = result.violations.map(\.measured).sorted()
        #expect(result.violationCount == 2 && gaps.count == 2)
        #expect(abs(gaps[0] - Double(15 * mil)) < 1 && gaps[1] <= Double(40 * mil) && gaps[1] > Double(40 * mil) - PcbRuleCheck.tolerance)
        let rounded = try #require(PcbRuleCheck.Outline(.pad(center: .init(x: 0, y: 0), size: .init(x: 40e4, y: 40e4), rotation: 0, shape: 9, cornerRadius: 10e4)))
        let corner = rounded.edges.map { PcbRuleCheck.closest($0.0, $0.1, .init(x: 30e4, y: 30e4), .init(x: 30e4, y: 30e4)).0 }.min()!
        #expect(rounded.radius == 10e4 && rounded.rings.first?.count == 4 && abs(corner - 20e4 * 2.0.squareRoot()) < 1)
    }

    /// Rounded coordinates (a rotated pad) and a rounded-up radius (odd oval width) both widen the kernel band: two such ovals
    /// that do not touch are never an `.overlap`, which `gap` would turn into a 0 gap and drop for one net.
    @Test func roundedCoordinatesAndRadiusStayInTheBand() throws {
        func oval(_ x: Double, _ y: Double, _ rotation: Double) throws -> PcbRuleCheck.Outline {
            try #require(PcbRuleCheck.Outline(.pad(center: .init(x: x, y: y), size: .init(x: 40000, y: 19685), rotation: rotation, shape: 1, cornerRadius: 0)))
        }
        var checked = 0
        var seed: UInt64 = 1
        func random() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
        for k in 0..<20000 {
            let rotation = random() * 180, x = random() * 100, y = random() * 100
            let a = try oval(x, y, rotation), s = 19685 + random() * 0.5, t = rotation * .pi / 180
            let b = try oval(x - s * sin(t), y + s * cos(t), rotation)
            let gap = a.edges.flatMap { e in b.edges.map { PcbRuleCheck.closest(e.0, e.1, $0.0, $0.1).0 } }.min()! - a.radius - b.radius
            guard gap > 0 else { continue }
            checked += 1
            for (i, e) in a.ticks.enumerated() {
                for (j, f) in b.ticks.enumerated() {
                    let r = SwiftiumGeometry.relation(.init(.segment(e.0, e.1), radius: a.tickRadius, error: a.tickError),
                                                      .init(.segment(f.0, f.1), radius: b.tickRadius, error: b.tickError), need: 0)
                    #expect(r != .overlap, "k \(k) edges \(i) \(j) gap \(gap)")
                }
            }
        }
        #expect(checked > 0)
    }

    /// Text containment is the union of the glyphs (nonzero winding): a point where two filled glyphs overlap is covered, a counter is not.
    @Test func overlappingGlyphsCoverTheirOverlap() {
        func square(_ x: Double, _ y: Double, _ s: Double, ccw: Bool = true) -> [ScenePoint] {
            let p = [ScenePoint(x: x, y: y), ScenePoint(x: x + s, y: y), ScenePoint(x: x + s, y: y + s), ScenePoint(x: x, y: y + s)]
            return ccw ? p : p.reversed()
        }
        var glyphs = PcbRuleCheck.Outline(area: [square(0, 0, 100), square(50, 0, 100), square(300, 0, 100), square(325, 25, 50, ccw: false)], radius: 0)
        glyphs.nonzero = true
        #expect(glyphs.covers(ScenePoint(x: 75, y: 50)) && glyphs.covers(ScenePoint(x: 20, y: 50)) && glyphs.covers(ScenePoint(x: 310, y: 50)))
        #expect(!glyphs.covers(ScenePoint(x: 350, y: 50)) && !glyphs.covers(ScenePoint(x: 200, y: 50)))
        glyphs.nonzero = false
        #expect(!glyphs.covers(ScenePoint(x: 75, y: 50)))
    }

    /// B35: a via land removed on an inner layer (Vias6 @209) is not in the scene, so only its barrel is checked there (DF-34: the
    /// 8 mil hole is 3 mil from the track, clear under 2 mil); a kept land is checked full size; a via without a saved map keeps
    /// full lands and says so.
    @Test func removedInnerViaLands() throws {
        let mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003)
        func stack(_ removed: UInt32?) -> Board {
            var b = Board()
            for (i, layer) in [top, mid1, mid2, bottom].enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
            let netA = b.nets.append(Net(name: "A")), netB = b.nets.append(Net(name: "B"))
            // A 20 mil land with an 8 mil hole at the origin; 4 mil tracks 9 mil away overlap the land.
            b.vias.append(Via(header: .init(layer: multi, net: netA), x: 0, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom, removedLands: removed))
            for layer in [mid1, mid2] { b.tracks.append(Track(header: .init(layer: layer, net: netB), startX: -50 * mil, startY: 9 * mil, endX: 50 * mil, endY: 9 * mil, width: 4 * mil)) }
            return b
        }
        let removed = stack(1 << 1)
        #expect(removed.copperLayers == [top, mid1, mid2, bottom])
        let result = check(removed, rule("Clearance", "Two", ["GAP": "2mil"]))[0]
        #expect(result.violationCount == 1 && result.violations.first?.layer == mid2 && result.violations.first?.measured == 0)
        #expect(result.status == .checked, "\(result)")
        let unknown = check(stack(nil), rule("Clearance", "Two", ["GAP": "2mil"]))[0]
        #expect(unknown.violationCount == 2)
        guard case .partial(let why) = unknown.status else { Issue.record("\(unknown.status)"); return }
        #expect(why.contains("1 vias save no removed-land map and are checked with full lands on inner layers"))
    }

    /// A plated pad whose stack removes an inner land has its barrel checked there (DF-34), so the result is exact; a via
    /// removing its Top or Bottom land (never seen natively) has the land drawn and checked exactly: no issue, exact result.
    @Test func removedPadLandsAndOuterViaBitAreExact() {
        let mid1 = PcbLayer(0x0100_0002)
        func stack(via removed: UInt32 = 0, _ build: (inout Board, NetID) -> Void = { _, _ in }) -> Board {
            var b = Board()
            for (i, layer) in [top, mid1, bottom].enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
            let net = b.nets.append(Net(name: "A"))
            b.vias.append(Via(header: .init(layer: multi, net: net), x: 500 * mil, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom, removedLands: removed))
            build(&b, net)
            return b
        }
        let pad = stack { b, net in
            let land = PadShape(shape: 1, sizeX: 40 * mil, sizeY: 40 * mil)
            b.padStacks.append(PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                                        roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: (0..<32).map { $0 == 1 }, entries: []))
            b.pads.append(Pad(header: .init(layer: multi, net: net), designator: "1", x: 0, y: 0, top: land, middle: land, bottom: land,
                              holeSize: 20 * mil, rotation: 0, plated: true, stackMode: 0, stack: 0))
        }
        #expect(check(pad, rule("Clearance", "Two", ["GAP": "2mil"]))[0].status == .checked)
        let outer = stack(via: 1)
        #expect(!PCBScene(outer).issues.contains { $0.message.contains("Via land removal") })
        #expect(check(outer, rule("Clearance", "Two", ["GAP": "2mil"]))[0].status == .checked)
    }

    /// Containment in an outline over 64 edges (DF-760, the kernel on the tree's ray edges): a via inside a 100-edge region of its
    /// own net is connected (gap 0, not reported under Any Net), one of another net inside is a 0 gap; one outside is clear.
    @Test func containmentInLargeOutlines() throws {
        let board = board { b, netA, netB in
            let ring = (0..<100).map { i in
                let a = Double(i) * .pi / 50
                return (x: Int64((100 * cos(a) * Double(mil)).rounded()), y: Int64((100 * sin(a) * Double(mil)).rounded()))
            }
            let contour = b.contours.append(outline: ring.map { .init(x: $0.x, y: $0.y) })
            b.regions.append(Region(header: .init(layer: top, net: netA), kind: 0, contours: contour))
            via(&b, x: 80, y: 0, net: netA); via(&b, x: -80, y: 0, net: netB); via(&b, x: 0, y: 150, net: netB)
        }
        let result = try #require(check(board, rule("Clearance", "Any", ["GAP": "20mil", "NETSCOPE": "AnyNet"])).first)
        #expect(result.violationCount == 1 && result.violations.first?.measured == 0)
        #expect(result.violations.first.map { abs($0.location.x + Double(80 * mil)) <= Double(5 * mil) } == true)
    }

    /// drc-view U3: a Clearance violation carries its gap's copper edge points (not the centrelines), `a` on the first object; a
    /// Width one the two sides across the track or arc; a Short-Circuit one none (measured 0).
    @Test func closestPoints() throws {
        let m = Double(mil)
        let copper = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 20, net: netB); via(&b, x: 50, y: -20, net: netB) }
        let clearance = try #require(check(copper, rule("Clearance", "Tight", ["GAP": "12mil"])).first)
        #expect(clearance.violations.count == 2 && clearance.violations.allSatisfy(closestHolds))
        func ends(_ c: PcbRuleCheck.Violation.Closest?) -> Set<[Double]> { c.map { [[$0.a.x, $0.a.y], [$0.b.x, $0.b.y]] } ?? [] }
        #expect(Set(clearance.violations.map { ends($0.closest) }) == [[[0, 5 * m], [0, 15 * m]], [[50 * m, -5 * m], [50 * m, -15 * m]]])
        for v in clearance.violations {
            guard case .primitive(_, let first) = v.objects[0], let c = v.closest else { continue }
            if v.objects.contains(where: { if case .primitive(_, let r) = $0 { r.kind == .vias } else { false } }) {
                #expect(c.a.y == (first.kind == .tracks ? -5 * m : -15 * m))
            }
        }
        let widths = board { b, netA, _ in
            track(&b, y: 40, net: netA, width: 15)
            b.arcs.append(Arc(header: .init(layer: top, net: netA), centerX: 0, centerY: 100 * mil, radius: 20 * mil, startAngle: 0, endAngle: 90, width: 9 * mil))
        }
        let width = check(widths, rule("Width", "Width", ["MINLIMIT": "10mil", "MAXLIMIT": "12mil", "CHECKCONNECTEDCOPPER": "FALSE"]))[0]
        #expect(width.violations.count == 2 && width.violations.allSatisfy(closestHolds))
        let wide: Double = 15 * m, thin: Double = 9 * m
        let across = try #require(width.violations.first(where: { $0.measured == wide })?.closest)
        let expected = PcbRuleCheck.Violation.Closest(ScenePoint(x: 50 * m, y: 32.5 * m), ScenePoint(x: 50 * m, y: 47.5 * m))
        #expect(across == expected)
        let radial = try #require(width.violations.first(where: { $0.measured == thin })?.closest)
        #expect(abs(hypot(radial.a.x, radial.a.y - 100 * m) - 15.5 * m) < 1e-6 && abs(hypot(radial.b.x, radial.b.y - 100 * m) - 24.5 * m) < 1e-6)
        let short = board { b, netA, netB in track(&b, y: 0, net: netA); track(&b, y: 5, net: netB) }
        let sc = check(short, rule("ShortCircuit", "SC", [:]))[0]
        #expect(sc.violationCount == 1 && sc.violations.first?.closest == nil)
    }

    /// Corpus boards: every enabled rule checked without crashing; counts per status and the largest board's timing printed.
    @Test func corpusBoards() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var boards = 0, tally: [String: Int] = [:]
        let clock = ContinuousClock()
        for url in [files.count - 1, files.count / 2, files.count / 4, 0].filter(files.indices.contains).map({ files[$0] }) {
            let document = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)), board = document.board, outline = document.boardOutline()
            // B3 drc-holes and drc-mask-silk: the hole and mask kinds run too (counts printed, never asserted).
            let rules = board.rules.rules.filter { $0.enabled && ["Clearance", "Width", "HoleSize", "MaxMinHoleSize", "MinimumAnnularRing", "HoleToHoleClearance", "MinimumSolderMaskSliver", "SilkToSolderMaskClearance", "SilkscreenOverComponentPads", "SilkToSilkClearance", "SilkToBoardRegionClearance"].contains($0.kind) }
            guard !rules.isEmpty else { continue }
            boards += 1
            var report: PcbRuleCheck.Report!, scene: PCBScene!
            let build = clock.measure { scene = PCBScene(board) }
            #if DEBUG  // WorkCount counts only in Debug
            WorkCount.track(board.document)
            #endif
            let run = clock.measure { report = PcbRuleCheck.run(board, scene: scene, rules: rules, boardOutline: outline) }
            #if DEBUG
            let work = "drcHoles \(WorkCount.count(.drcHoles, board.document)), drcHolePairs \(WorkCount.count(.drcHolePairs, board.document)), drcMaskSlivers \(WorkCount.count(.drcMaskSlivers, board.document)), drcSilkMask \(WorkCount.count(.drcSilkMask, board.document)), drcSilkPairs \(WorkCount.count(.drcSilkPairs, board.document)), drcSilkBoard \(WorkCount.count(.drcSilkBoard, board.document))"
            WorkCount.untrack(board.document)
            #else
            let work = "work counts in Debug only"
            #endif
            for r in report.results {
                #expect(r.violations.allSatisfy { $0.closest == nil || closestHolds($0) }, "\(url.lastPathComponent) \(r.kind) closest points")
                let status = switch r.status { case .checked: "checked"; case .partial: "partial"; case .notChecked: "not checked" }
                tally[r.kind + " " + status, default: 0] += 1
            }
            let line = report.results.map { "\($0.kind) \($0.rule): \(PcbRuleCheck.unary($0.kind) ? $0.objectsTested : $0.pairsTested) tested, \($0.violationCount) violations" }
            // The HoleToHoleClearance rules alone (no copper built): the pass's own time.
            let holes = rules.filter { $0.kind == "HoleToHoleClearance" }
            let pairs = holes.isEmpty ? .zero : clock.measure { _ = PcbRuleCheck.run(board, scene: scene, rules: holes) }
            let slivers = rules.filter { $0.kind == "MinimumSolderMaskSliver" }
            let mask = slivers.isEmpty ? .zero : clock.measure { _ = PcbRuleCheck.run(board, scene: scene, rules: slivers) }
            let silks = rules.filter { PcbRuleOracle.silkMaskKinds.contains($0.kind) }
            let silk = silks.isEmpty ? .zero : clock.measure { _ = PcbRuleCheck.run(board, scene: scene, rules: silks) }
            let gaps = rules.filter { $0.kind == "SilkToSilkClearance" }
            let silkGap = gaps.isEmpty ? .zero : clock.measure { _ = PcbRuleCheck.run(board, scene: scene, rules: gaps) }
            let regions = rules.filter { $0.kind == "SilkToBoardRegionClearance" }
            let silkBoard = regions.isEmpty ? .zero : clock.measure { _ = PcbRuleCheck.run(board, scene: scene, rules: regions, boardOutline: outline) }
            print("drc \(url.lastPathComponent): scene \(build), check \(run), hole pairs alone \(pairs), mask slivers alone \(mask), silk to mask alone \(silk), silk to silk alone \(silkGap), silk to board region alone \(silkBoard), \(work); " + line.joined(separator: "; "))
        }
        guard boards > 0 else { try Test.cancel("no binary PcbDoc with Clearance or Width rules under \(Corpus.root.path)") }
        print("drc corpus: \(boards) boards, \(tally.sorted { $0.key < $1.key })")
        #expect(tally.keys.contains { $0.hasPrefix("Clearance") })
    }
}
