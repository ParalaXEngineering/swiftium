import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F), plane = PcbLayer(0x0101_0001)

private func rule(_ kind: String, _ name: String, _ fields: [String: String] = [:]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: 1, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: 1, comment: "", scope1: "All", scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private let rules = [rule("Clearance", "Clr", ["GAP": "10mil"]), rule("ShortCircuit", "SC"), rule("UnRoutedNet", "UR")]

/// Nets GND and VCC on a Top, plane, Bottom stack; `planeNet` is the plane's saved net name.
private func board(planeNet: String? = nil) -> (Board, NetID, NetID) {
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: plane, name: "Plane", stackPosition: 1, planeNetName: planeNet))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 2))
    let gnd = board.nets.append(Net(name: "GND")), vcc = board.nets.append(Net(name: "VCC"))
    return (board, gnd, vcc)
}

/// `board(planeNet:)` with split-plane regions on the plane (GND on x 0..1000 mil unless `vccOnly`, VCC on x 1000..2000 mil,
/// y -500..500) and through-hole pads GND 1 (100, 0), GND 2 (600, 0), VCC 3 (1300, 0), VCC 4 (1700, 0), GND 5 (1500, 300).
/// `nested`: a VCC region on x 200..450, y -200..200 mil inside the GND region, saved first (region 0).
private func splitBoard(_ planeNet: String, vccOnly: Bool = false, nested: Bool = false) -> (Board, NetID, NetID) {
    var (board, gnd, vcc) = board(planeNet: planeNet)
    if nested {
        let outline = board.shapeOutlines.append([ShapeVertex(x: 200 * mil, y: -200 * mil), .init(x: 450 * mil, y: -200 * mil), .init(x: 450 * mil, y: 200 * mil), .init(x: 200 * mil, y: 200 * mil)])
        _ = board.polygons.append(.init(layer: plane, net: vcc, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
    }
    for (i, net) in [gnd, vcc].enumerated() where !vccOnly || net == vcc {
        let x0 = Int64(i) * 1000 * mil, x1 = x0 + 1000 * mil
        let outline = board.shapeOutlines.append([ShapeVertex(x: x0, y: -500 * mil), .init(x: x1, y: -500 * mil), .init(x: x1, y: 500 * mil), .init(x: x0, y: 500 * mil)])
        _ = board.polygons.append(.init(layer: plane, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
    }
    for (x, y, net, d) in [(100, 0, gnd, "1"), (600, 0, gnd, "2"), (1300, 0, vcc, "3"), (1700, 0, vcc, "4"), (1500, 300, gnd, "5")] as [(Int64, Int64, NetID, String)] {
        board.pads.append(pad(x, y, net: net, designator: d))
    }
    return (board, gnd, vcc)
}

@Suite struct PcbConnectivityTests {
    /// Pads joined by a track are one island; the track cut, the net is broken with one ratsnest line between its two pads,
    /// and the Un-Routed Net rule reports that line; the track back (an undo), it is whole again.
    @Test func aCutTrackGivesOneBrokenNetAndOneRatsnestLine() throws {
        var (board, gnd, _) = board()
        board.pads.append(pad(0, 0, net: gnd, designator: "1")); board.pads.append(pad(200, 0, net: gnd, designator: "2"))
        board.tracks.append(track(0, 0, 200, 0, net: gnd))
        let whole = fresh(board, rules)
        #expect(whole.connectivity.islandCount == 1 && whole.connectivity.brokenNets().isEmpty && whole.connectivity.ratsnest(gnd) == [])
        let cut = try BoardDelta(removed: [PrimitiveRef(.tracks, 0)]).applied(to: board).board
        let broken = try #require(whole.advanced(to: cut, index: SpatialIndex(cut)))
        #expect(broken.connectivity.islandCount == 2 && broken.connectivity.brokenNets() == [gnd])
        let lines = try #require(broken.connectivity.ratsnest(gnd))
        #expect(lines.count == 1 && Set([lines[0].a, lines[0].b]) == [PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1)] && lines[0].distance == 200 * Double(mil))
        let report = broken.report()
        #expect(report.results[2].violationCount == 1 && report.results[2].status == .checked && report.results[2].violations[0].measured == 200 * Double(mil), "\(report.results[2])")
        #expect(islands(broken.connectivity) == islands(fresh(cut, rules).connectivity))
        let back = try #require(broken.advanced(to: board, index: SpatialIndex(board)))
        #expect(back.connectivity.islandCount == 1 && back.connectivity.brokenNets().isEmpty && back.report().results[2].violationCount == 0)
    }

    /// Two tracks of different nets crossing: one short, named by their touch, and one Short-Circuit violation (plus the
    /// Clearance 0 gap); a net tie's copper joins its nets as a graph fact but is no violation.
    @Test func aDifferentNetOverlapGivesOneShort() throws {
        var (board, gnd, vcc) = board()
        board.tracks.append(track(0, 0, 200, 0, net: gnd)); board.tracks.append(track(100, -50, 100, 50, net: vcc))
        board.tracks.append(track(0, 500, 200, 500, net: vcc))
        let drc = fresh(board, rules), shorts = drc.connectivity.shorts()
        #expect(shorts.count == 1 && shorts[0].nets == [gnd, vcc] && shorts[0].layer == top && Set([shorts[0].a, shorts[0].b]) == [.land(PrimitiveRef(.tracks, 0), top), .land(PrimitiveRef(.tracks, 1), top)])
        let report = drc.report()
        #expect(report.results[1].violationCount == 1 && report.results[1].violations[0].key == .init(rule: 1, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1)))
        #expect(report.results[0].violationCount == 1 && report.results[0].violations[0].measured == 0)
        // Allow Short Circuit: the rule governs the pair and reports none.
        let allowed = PcbRuleCheck.run(board, scene: PCBScene(board), rules: [rules[0], rule("ShortCircuit", "SC", ["ALLOWED": "TRUE"])])
        #expect(allowed.results[1].violationCount == 0 && allowed.results[1].status == .checked)
        // Rules govern pairs by priority and scopes (B1443): the first matching rule takes the pair, a lower one gets none.
        func scoped(_ name: String, _ priority: Int, _ scope1: String, _ fields: [String: String] = [:]) -> PcbRules.Rule {
            var r = rule("ShortCircuit", name, fields); r.scope1 = scope1; r.priority = priority; r.index = priority; return r
        }
        let both = PcbRuleCheck.run(board, scene: PCBScene(board), rules: [scoped("SC", 1, "All"), scoped("SC2", 2, "InNet('GND')")])
        #expect(both.results[0].violationCount == 1 && both.results[0].status == .checked && both.results[1].violationCount == 0 && both.results[1].status == .checked)
        let only = PcbRuleCheck.run(board, scene: PCBScene(board), rules: [scoped("SC2", 1, "InNet('GND')")])
        #expect(only.results[0].violationCount == 1 && only.results[0].status == .checked, "\(only.results[0].status)")
        // Einsy's shape: a priority-1 Allowed rule whose scopes miss the pair leaves it to the next rule; matching, it allows it.
        let missed = PcbRuleCheck.run(board, scene: PCBScene(board), rules: [scoped("Allow", 1, "InNet('NONE')", ["ALLOWED": "TRUE"]), scoped("SC", 2, "All")])
        #expect(missed.results[0].violationCount == 0 && missed.results[1].violationCount == 1)
        let taken = PcbRuleCheck.run(board, scene: PCBScene(board), rules: [scoped("Allow", 1, "InNet('VCC')", ["ALLOWED": "TRUE"]), scoped("SC", 2, "All")])
        #expect(taken.results[0].violationCount == 0 && taken.results[1].violationCount == 0)
    }

    /// B1808: a net's islands join through its own copper only. Two GND pads joined by a VCC track only are two
    /// GND islands, and a free GND track is a third (Altium lists its line too): two lines; the lone VCC track is not broken.
    @Test func otherNetCopperJoinsNoNetAndAFreeTrackIsAnIsland() throws {
        var (board, gnd, vcc) = board()
        board.pads.append(pad(0, 0, net: gnd, designator: "1")); board.pads.append(pad(200, 0, net: gnd, designator: "2"))
        board.tracks.append(track(0, 0, 200, 0, net: vcc)); board.tracks.append(track(0, 500, 200, 500, net: gnd))
        let drc = fresh(board, rules), c = drc.connectivity, lines = try #require(c.ratsnest(gnd))
        #expect(c.brokenNets() == [gnd] && c.ratsnest(vcc) == [] && c.shorts().count == 1, "\(c.brokenNets())")
        #expect(lines.count == 2 && lines.contains { $0.a == PrimitiveRef(.tracks, 1) || $0.b == PrimitiveRef(.tracks, 1) }, "\(lines)")
        #expect(drc.report().results[2].violationCount == 2)
    }

    /// A via joins a top and a bottom track of one net into one island; without it they are two islands, and a non-plated
    /// through-hole pad still joins its own lands as one pin.
    @Test func aViaJoinsLayers() throws {
        var (board, gnd, _) = board()
        board.tracks.append(track(0, 0, 100, 0, net: gnd)); board.tracks.append(track(100, 0, 200, 0, net: gnd, layer: bottom))
        let apart = fresh(board, rules)
        #expect(apart.connectivity.islandCount == 2)
        board.vias.append(via(100, 0, net: gnd))
        let joined = fresh(board, rules)
        #expect(joined.connectivity.islandCount == 1 && joined.connectivity.island(of: .barrel(PrimitiveRef(.vias, 0))) == joined.connectivity.island(of: .land(PrimitiveRef(.tracks, 1), bottom)))
        var unplated = pad(300, 0, net: gnd, designator: "9"); unplated.plated = false
        board.pads.append(unplated)
        let pin = fresh(board, rules).connectivity
        #expect(pin.island(of: .land(PrimitiveRef(.pads, 0), top)) == pin.island(of: .land(PrimitiveRef(.pads, 0), bottom)) && pin.islandCount == 2)
    }

    /// Two GND through-hole pads with no copper between them: joined through a plane saving their net; apart through a split
    /// plane (`(Multiple Nets)`), with the graph and the Un-Routed Net result partial; apart through a plane of another net.
    @Test func aPlaneEdgeJoinsSameNetBarrels() throws {
        func pads(_ planeNet: String?) -> PcbDrc {
            var (board, gnd, vcc) = board(planeNet: planeNet)
            board.pads.append(pad(0, 0, net: gnd, designator: "1")); board.pads.append(pad(500, 0, net: gnd, designator: "2"))
            board.vias.append(via(1000, 0, net: vcc))
            return fresh(board, rules)
        }
        let joined = pads("GND").connectivity
        #expect(joined.brokenNets().isEmpty && joined.island(of: .barrel(PrimitiveRef(.pads, 0))) == joined.island(of: .plane(plane)) && joined.island(of: .barrel(PrimitiveRef(.vias, 0))) != joined.island(of: .plane(plane)))
        let split = pads("(Multiple Nets)")
        #expect(split.connectivity.brokenNets().count == 1 && split.connectivity.island(of: .plane(plane)) == nil && split.connectivity.reasons == ["1 split planes: connections through them are not followed (Likely)"])
        if case .partial(let reason) = split.report().results[2].status { #expect(reason.contains("split planes") && split.report().results[2].violationCount == 1) } else { Issue.record("\(split.report().results[2].status)") }
        #expect(pads("VCC").connectivity.brokenNets().count == 1 && pads("(No Net)").connectivity.brokenNets().count == 1 && pads(nil).connectivity.reasons.isEmpty)
    }

    /// A split plane (`(Multiple Nets)`) of two regions, GND on x 0..1000 mil and VCC on x 1000..2000 mil (DF-846): GND pads 1
    /// and 2 in the GND region are joined, VCC pads 3 and 4 in the VCC region are joined, GND pad 5 in the VCC region is not (no
    /// short, GND broken by one line). A single-net GND plane carrying the VCC region joins the VCC pads only, as the plane
    /// artwork clears the rest (`PCBPlaneArtwork`): GND pad 5 inside the VCC region and GND pads 1 and 2 outside every split.
    @Test func aSplitPlaneRegionJoinsItsNetsBarrelsInside() throws {
        let (board, gnd, vcc) = splitBoard("(Multiple Nets)")
        let drc = fresh(board, rules), c = drc.connectivity
        #expect(c.brokenNets() == [gnd] && c.shorts().isEmpty, "\(c.brokenNets())")
        #expect(c.island(of: .barrel(PrimitiveRef(.pads, 0))) == c.island(of: .splitPlane(plane, 0)) && c.island(of: .barrel(PrimitiveRef(.pads, 2))) == c.island(of: .splitPlane(plane, 1)))
        let lines = try #require(c.ratsnest(gnd))
        #expect(lines.count == 1 && lines.contains { $0.a == PrimitiveRef(.pads, 4) || $0.b == PrimitiveRef(.pads, 4) } && c.ratsnest(vcc) == [])
        let report = drc.report()
        #expect(report.results[1].violationCount == 0 && report.results[2].violationCount == 1, "\(report.results[1]) \(report.results[2])")
        if case .partial(let reason) = report.results[2].status { #expect(reason.contains("2 split-plane regions") && !reason.contains("not followed")) } else { Issue.record("\(report.results[2].status)") }
        let (other, g, v) = splitBoard("GND", vccOnly: true), single = fresh(other, rules).connectivity
        #expect(single.brokenNets() == [g] && single.ratsnest(g)?.count == 2 && single.island(of: .plane(plane)) == nil, "\(single.brokenNets())")
        #expect(single.island(of: .barrel(PrimitiveRef(.pads, 2))) == single.island(of: .splitPlane(plane, 0)) && single.ratsnest(v) == [])
    }

    /// DF-1150: a barrel whose PlaneConnect rule (`PCBPlaneArtwork.rule`) is NoConnect joins neither the plane nor its split
    /// region, as the artwork clears it; Relief and Direct join. The rule is per object: NoConnect on `IsVia` above a Relief
    /// `All` rule leaves the GND via apart and the pads joined.
    @Test func aNoConnectBarrelDoesNotJoinItsPlane() throws {
        func drc(_ planeRules: [PCBPlaneRule]) -> PcbDrc {
            var (board, gnd, _) = board(planeNet: "GND")
            board.pads.append(pad(0, 0, net: gnd, designator: "1")); board.pads.append(pad(500, 0, net: gnd, designator: "2"))
            board.vias.append(via(1000, 0, net: gnd))
            board.planeRules = planeRules
            return fresh(board, rules)
        }
        let apart = drc([.init(style: "NoConnect")])
        // The lone via is a third GND island (B1808): two lines.
        #expect(apart.connectivity.brokenNets().count == 1 && apart.connectivity.island(of: .plane(plane)) == nil && apart.report().results[2].violationCount == 2)
        for style in ["Relief", "Direct"] { #expect(drc([.init(style: style)]).connectivity.brokenNets().isEmpty, "\(style)") }
        let perObject = drc([.init(scope: "IsVia", priority: 1, style: "noconnect"), .init(priority: 2, style: "Relief")]).connectivity
        // The via kept off the plane is its own GND island (B1808).
        #expect(perObject.brokenNets().count == 1 && perObject.island(of: .barrel(PrimitiveRef(.pads, 0))) == perObject.island(of: .plane(plane)) && perObject.island(of: .barrel(PrimitiveRef(.vias, 0))) != perObject.island(of: .plane(plane)))
        var (split, gnd, vcc) = splitBoard("(Multiple Nets)")
        split.planeRules = [.init(style: "NoConnect")]
        let regions = fresh(split, rules).connectivity
        #expect(regions.brokenNets() == [gnd, vcc] && regions.island(of: .barrel(PrimitiveRef(.pads, 0))) != regions.island(of: .splitPlane(plane, 0)), "\(regions.brokenNets())")
    }

    /// Nested splits (FEDP): the innermost split owns its area. GND pad 6 inside the VCC region nested in
    /// the GND region stays broken; VCC pad 7 there joins the inner region, not the outer VCC one.
    @Test func theInnermostNestedSplitOwnsItsArea() throws {
        var (board, gnd, vcc) = splitBoard("(Multiple Nets)", nested: true)
        board.pads.append(pad(300, 0, net: gnd, designator: "6")); board.pads.append(pad(350, 100, net: vcc, designator: "7"))
        let c = fresh(board, rules).connectivity
        #expect(c.brokenNets() == [gnd, vcc] && c.shorts().isEmpty, "\(c.brokenNets())")
        #expect(c.ratsnest(gnd)?.count == 2 && c.island(of: .barrel(PrimitiveRef(.pads, 5))) != c.island(of: .splitPlane(plane, 1)))
        #expect(c.island(of: .barrel(PrimitiveRef(.pads, 6))) == c.island(of: .splitPlane(plane, 0)) && c.island(of: .barrel(PrimitiveRef(.pads, 6))) != c.island(of: .splitPlane(plane, 2)))
    }

    /// The live advance follows a via moved out of its split-plane region and back in: the islands equal a full pass's each time.
    @Test func advancingAViaAcrossARegionEdgeEqualsAFreshRun() throws {
        var (board, gnd, _) = splitBoard("(Multiple Nets)")
        // SMD GND pad 6 at (300, 800) on Top, a track down to (300, 400), a GND via at (300, 450): joined to the GND region.
        board.pads.append(pad(300, 800, net: gnd, layer: top, hole: 0, designator: "6"))
        board.tracks.append(track(300, 800, 300, 400, net: gnd))
        board.vias.append(via(300, 450, net: gnd))
        var state = fresh(board, rules), current = board
        #expect(state.connectivity.ratsnest(gnd)?.count == 1)
        for (label, y, lines) in [("move the via out of the region", Int64(700), 2), ("move the via back in", Int64(450), 1)] {
            let next = try BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(300, y, net: gnd))]).applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            #expect(islands(advanced.connectivity) == islands(reference.connectivity), "\(label)")
            #expect(advanced.connectivity.ratsnest(gnd)?.count == lines && advanced.report().results[2].violationCount == reference.report().results[2].violationCount, "\(label)")
            state = advanced; current = next
        }
    }

    /// DF-1185: the ratsnest preview's fork answers as a whole copy (`previewByWholeCopy`) for a via moved across a split-plane
    /// region edge, a GND pad moved into the GND region, and two GND vias dropped on SMD pads that join a plane island holding
    /// no pad (only a via): the fork must carry that island.
    @Test func previewForkEqualsAWholeCopyThroughPlanes() throws {
        var (regions, gnd, _) = splitBoard("(Multiple Nets)")
        regions.pads.append(pad(300, 800, net: gnd, layer: top, hole: 0, designator: "6"))
        regions.tracks.append(track(300, 800, 300, 400, net: gnd))
        regions.vias.append(via(300, 450, net: gnd))
        let split = fresh(regions, rules)
        try expectForkEqualsCopy(split, BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(300, 700, net: gnd))]), "via out of its region")
        try expectForkEqualsCopy(split, BoardDelta(changed: [PrimitiveRef(.pads, 4): .pad(pad(900, 300, net: gnd, designator: "5"))]), "pad 5 into the GND region")
        var (planeBoard, g, _) = board(planeNet: "GND")
        planeBoard.pads.append(pad(0, 0, net: g, layer: top, hole: 0, designator: "1")); planeBoard.pads.append(pad(500, 0, net: g, layer: top, hole: 0, designator: "2"))
        planeBoard.vias.append(via(1000, 0, net: g))
        let planed = fresh(planeBoard, rules)
        #expect(planed.connectivity.brokenNets() == [g])
        let forked = try expectForkEqualsCopy(planed, BoardDelta(added: [.init(.via(via(0, 0, net: g))), .init(.via(via(500, 0, net: g)))]), "vias join the plane")
        #expect(planed.preview(BoardDelta(added: [.init(.via(via(0, 0, net: g))), .init(.via(via(500, 0, net: g)))]), ratsnest: true).ratsnest?.broken == [] && forked == planed.connectivity.nodeCount)
    }

    /// Islands above `staleAbove` are marked stale on a removal instead of being re-flooded: their nets answer stale.
    @Test func anIslandAboveStaleAboveGoesStale() {
        var c = PcbConnectivity(document: DocumentID())
        let n = PcbConnectivity.staleAbove + 2, gnd = NetID(DocumentID(), 0)!
        for i in 0..<n { c.add(.land(PrimitiveRef(.tracks, UInt32(i)), top), net: gnd, bounds: .empty, pad: i == 0 || i == n - 1 ? (PrimitiveRef(.tracks, UInt32(i)), ScenePoint(x: Double(i), y: 0)) : nil) }
        for i in 1..<n { c.connect(i - 1, i, .touch(layer: top, at: ScenePoint(x: 0, y: 0))) }
        #expect(c.islandCount == 1 && !c.isStale && c.brokenNets().isEmpty)
        c.remove([PrimitiveRef(.tracks, UInt32(n / 2))])
        #expect(c.isStale && c.islandCount == 1 && c.brokenNets().isEmpty && c.staleNets() == [gnd] && c.ratsnest(gnd) == nil, "stale, not re-flooded")
        var small = PcbConnectivity(document: DocumentID())
        for i in 0..<10 { small.add(.land(PrimitiveRef(.tracks, UInt32(i)), top), net: gnd, bounds: .empty) }
        for i in 1..<10 { small.connect(i - 1, i, .touch(layer: top, at: ScenePoint(x: 0, y: 0))) }
        small.remove([PrimitiveRef(.tracks, 5)])
        #expect(!small.isStale && small.islandCount == 2 && small.island(of: .land(PrimitiveRef(.tracks, 0), top)) != small.island(of: .land(PrimitiveRef(.tracks, 9), top)))
    }

    /// Thousands of touching segments in a chain: one island by union-find, two after the middle one is removed (a re-flood
    /// with an explicit stack); recursion per land would overflow the Debug task stack here (SIGBUS pitfall).
    @Test func aLongChainDoesNotRecurse() throws {
        var (board, gnd, _) = board()
        let n: Int64 = 4000
        // 30 mil segments 10 mil wide: each touches its two neighbours only (their round ends), not the next ones.
        for i in 0..<n { board.tracks.append(track(i * 30, 0, (i + 1) * 30, 0, net: gnd)) }
        board.pads.append(pad(0, 0, net: gnd, designator: "1")); board.pads.append(pad(n * 30, 0, net: gnd, designator: "2"))
        let chain = fresh(board, rules)
        #expect(chain.connectivity.islandCount == 1 && chain.connectivity.nodeCount == Int(n) + 6)
        let cut = try BoardDelta(removed: [PrimitiveRef(.tracks, UInt32(n / 2))]).applied(to: board).board
        let split = try #require(chain.advanced(to: cut, index: SpatialIndex(cut)))
        #expect(split.connectivity.islandCount == 2 && split.connectivity.brokenNets() == [gnd] && split.connectivity.ratsnest(gnd)?.count == 1)
        #expect(islands(split.connectivity) == islands(fresh(cut, rules).connectivity))
    }
}
