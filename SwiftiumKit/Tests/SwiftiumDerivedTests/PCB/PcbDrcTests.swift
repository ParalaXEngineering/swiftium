import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func rule(_ kind: String, _ name: String, priority: Int, scope1: String = "All", scope2: String = "All", _ fields: [String: String] = [:]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// Clearance 10 mil, Width 5 to 20 mil, Short-Circuit and Un-Routed Net: positions 0 to 3.
private let rules = [
    rule("Clearance", "Clr", priority: 1, ["GAP": "10mil"]),
    rule("Width", "W", priority: 1, ["MINLIMIT": "5mil", "MAXLIMIT": "20mil", "CHECKCONNECTEDCOPPER": "FALSE"]),
    rule("ShortCircuit", "SC", priority: 1), rule("UnRoutedNet", "UR", priority: 1),
]

func track(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, net: NetID?, layer: PcbLayer = top, width: Int64 = 10) -> Track {
    Track(header: .init(layer: layer, net: net), startX: x1 * mil, startY: y1 * mil, endX: x2 * mil, endY: y2 * mil, width: width * mil)
}

func pad(_ x: Int64, _ y: Int64, net: NetID?, layer: PcbLayer = multi, hole: Int64 = 8, designator: String = "1") -> Pad {
    let round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: layer, net: net), designator: designator, x: x * mil, y: y * mil, top: round, middle: round, bottom: round,
               holeSize: hole * mil, rotation: 0, plated: hole > 0, stackMode: 0)
}

func via(_ x: Int64, _ y: Int64, net: NetID?) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil, y: y * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom)
}

/// A two-layer board with nets A and B, both connected and 100 mil apart: A by Track(0) on top at y 0, Via(0) at x 100 and
/// Track(2) on bottom between the through-hole Pad(0) at x 0 and Pad(1) at x 300; B by Track(1) on top at y 100 between the
/// through-hole Pad(2) at x 0 and Pad(3) at x 100. No violation, no broken net.
func connectedBoard() -> (Board, NetID, NetID) {
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
    board.tracks.append(track(0, 0, 100, 0, net: a))
    board.tracks.append(track(0, 100, 100, 100, net: b))
    board.tracks.append(track(100, 0, 300, 0, net: a, layer: bottom))
    board.pads.append(pad(0, 0, net: a, designator: "1")); board.pads.append(pad(300, 0, net: a, designator: "2"))
    board.pads.append(pad(0, 100, net: b, designator: "3")); board.pads.append(pad(100, 100, net: b, designator: "4"))
    board.vias.append(via(100, 0, net: a))
    return (board, a, b)
}

func fresh(_ board: Board, _ rules: [PcbRules.Rule]) -> PcbDrc { PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board)) }

/// The islands as sets of nodes.
func islands(_ c: PcbConnectivity) -> Set<Set<PcbConnectivity.Node>> {
    Set(c.members.values.map { Set($0.filter { c.infos[$0].live }.map { c.infos[$0].node }) })
}

/// Same keys, and per key the same layer, measured, required (1e-6), location and closest points (one tick) and objects in the same order (DF-844).
func expectSameViolations(_ a: [PcbRuleCheck.Violation.Key: PcbRuleCheck.Violation], _ b: [PcbRuleCheck.Violation.Key: PcbRuleCheck.Violation], _ label: String,
                          sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(Set(a.keys) == Set(b.keys), "\(label): keys \(Set(a.keys).symmetricDifference(b.keys))", sourceLocation: sourceLocation)
    for (key, x) in a {
        guard let y = b[key] else { continue }
        #expect(x.layer == y.layer && abs(x.measured - y.measured) < 1e-6 && abs(x.required - y.required) < 1e-6
                    && abs(x.location.x - y.location.x) <= 1 && abs(x.location.y - y.location.y) <= 1 && x.objects == y.objects
                    && (x.closest == nil) == (y.closest == nil) && zip(x.closest?.ends ?? [], y.closest?.ends ?? []).allSatisfy { abs($0 - $1) <= 1 },
                "\(label) \(key): \(x) vs \(y)", sourceLocation: sourceLocation)
    }
}

private extension PcbRuleCheck.Violation.Closest { var ends: [Double] { [a.x, a.y, b.x, b.y] } }

/// Per rule the same status, pairs and objects tested and violation count (DF-840: a live report equals a full pass's).
func expectSameCounts(_ a: PcbDrc, _ b: PcbDrc, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) {
    for (x, y) in zip(a.report().results, b.report().results) {
        #expect(x.status == y.status && x.pairsTested == y.pairsTested && x.objectsTested == y.objectsTested && x.violationCount == y.violationCount,
                "\(label) \(x.rule): \(x.status) \(x.pairsTested)/\(x.objectsTested)/\(x.violationCount) vs \(y.status) \(y.pairsTested)/\(y.objectsTested)/\(y.violationCount)",
                sourceLocation: sourceLocation)
    }
}

/// DF-1185 oracle: the ratsnest change of `delta` the way `preview(_:ratsnest:)` read it before the fork (a whole copy of the graph,
/// the same operations, the full pad scan in `change`), and the node count of the fork the preview now replays on.
func previewByWholeCopy(_ state: PcbDrc, _ delta: BoardDelta) throws -> (change: PcbConnectivity.Change, forked: Int) {
    let applied = try delta.applied(to: state.board.forked())
    let fork = applied.board, stale = delta.removed.union(delta.changed.keys), fresh = Set(delta.changed.keys).union(applied.refs)
    let view = state.view(adding: PcbCopper(fork, refs: fresh, text: .init()).lands) { BoardDelta.row($0.kind, Int($0.slot), in: fork) }
    var pass = PcbDrc.Pass(rules: state.rules.count)
    pass.sorts = true
    state.neighbourPairs(view, stale: stale, index: state.index ?? SpatialIndex(state.board), &pass)
    let clock = ContinuousClock(), start = clock.now
    let forked = state.previewGraph(stale: stale, fresh: fresh, view: view, touches: pass.touches).nodeCount
    let copyStart = clock.now, forkTime = copyStart - start
    defer { if state.connectivity.nodeCount > 1_000 { print("PERF-NOTE pcb-drag-preview-fork graph: fork \(forkTime) (\(forked) nodes), whole copy and replay \(clock.now - copyStart)") } }
    var copy = state.connectivity, nets = copy.islandNets(stale)
    copy.remove(stale)
    for land in view.extra where land.bars == nil { PcbDrc.node(land, board: fork, planes: state.planes, into: &copy) }
    for (a, b, at) in pass.touches {
        let A = view[a], B = view[b]
        guard let x = copy.ids[.land(A.ref, A.layer)], let y = copy.ids[.land(B.ref, B.layer)] else { continue }
        copy.connect(x, y, .touch(layer: A.layer, at: at))
    }
    nets.formUnion(copy.islandNets(fresh))
    let islands = copy.netIslands()
    var change = PcbConnectivity.Change()
    for net in nets.sorted(by: { $0.slot < $1.slot }) {
        guard let lines = copy.ratsnest(net, islands: islands) else { continue }
        change.nets.insert(net)
        if !lines.isEmpty { change.broken.append(net); change.lines += lines }
    }
    return (change, forked)
}

/// The preview's ratsnest change of `delta` equals the whole copy's (DF-1185), the fork forced whatever its share of the graph;
/// returns the forked node count.
@discardableResult func expectForkEqualsCopy(_ state: PcbDrc, _ delta: BoardDelta, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
    var state = state
    state.connectivity.forkShare = 1
    let (expected, forked) = try previewByWholeCopy(state, delta)
    let change = state.preview(delta, ratsnest: true).ratsnest
    #expect(change == expected && forked <= state.connectivity.nodeCount, "\(label): \(String(describing: change)) vs \(expected)", sourceLocation: sourceLocation)
    return forked
}

@Suite struct PcbDrcTests {
    /// A `PcbDrc` stays a few words wide (drc-stack 2026-11-25): Debug frames keep a stack slot per copy and temporary, and the
    /// Swift Testing task stack is 512 KB. Inline it was 3,240 bytes (oracle 984) and `advanced` took a 243 KB frame: this test
    /// overflowed. Now 64 and 8. New kinds put their state in `PcbDrc.State` (or `let`s of the oracle class), not inline.
    @Test func stateStaysAFewWords() {
        #expect(MemoryLayout<PcbDrc>.size <= 128, "\(MemoryLayout<PcbDrc>.size) bytes: move the new state into PcbDrc.State")
        #expect(MemoryLayout<PcbRuleOracle>.size == MemoryLayout<AnyObject>.size, "PcbRuleOracle is a final class")
    }

    /// A key names the rule position, the layer and the pair unordered; Width has one ref; the batch's violations carry them.
    @Test func keysAreStableAndUnordered() throws {
        let (x, y) = (PrimitiveRef(.tracks, 3), PrimitiveRef(.pads, 1))
        let k = PcbRuleCheck.Violation.Key(rule: 2, layer: top, x, y)
        #expect(k == PcbRuleCheck.Violation.Key(rule: 2, layer: top, y, x) && k.a == x && k.b == y, "sorted: tracks before pads")
        #expect(k != PcbRuleCheck.Violation.Key(rule: 2, layer: bottom, x, y) && k != PcbRuleCheck.Violation.Key(rule: 1, layer: top, x, y))
        #expect(PcbRuleCheck.Violation.Key(rule: 0, layer: top, x).b == nil)
        var (board, _, _) = connectedBoard()
        var thin = board.tracks[TrackID(board.document, 0)!]!; thin.width = 2 * mil
        try board.tracks.update(TrackID(board.document, 0)!, to: thin)
        var crossing = track(50, -30, 50, 30, net: nil); crossing.header.net = board.nets.ids.first { board.nets[$0]?.name == "B" }
        board.tracks.append(crossing)
        let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
        let width = try #require(report.results[1].violations.first), clearance = try #require(report.results[0].violations.first)
        #expect(width.key == .init(rule: 1, layer: top, PrimitiveRef(.tracks, 0)) && clearance.key.rule == 0 && clearance.key.b != nil)
        // The B track touching only A copper is its own B island (B1808): one Un-Routed line.
        #expect(report.results[2].violationCount == 1 && report.results[3].violationCount == 1, "\(report.results[2]) \(report.results[3])")
    }

    /// Moves, removes and appends of tracks, vias and pads, version after version: the advanced state's violations and islands
    /// equal a fresh pass on each version, back to the first one too (an undo).
    @Test func advancedEqualsAFreshRun() throws {
        let (board, a, b) = connectedBoard()
        var state = fresh(board, rules)
        #expect(state.violations.isEmpty && state.connectivity.brokenNets().isEmpty && state.connectivity.shorts().isEmpty)
        var moved = board.tracks[TrackID(board.document, 1)!]!; moved.startY = 18 * mil; moved.endY = 18 * mil
        // What each step is built for: an 8 mil gap (Track(1) also leaves its pads: B breaks), a broken A, a short across A.
        let steps: [(String, BoardDelta, PcbRuleCheck.Violation.Key)] = [
            ("move Track(1) to 8 mil from Track(0)", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(moved)]), .init(rule: 0, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1))),
            ("remove the bottom track: A breaks", BoardDelta(removed: [PrimitiveRef(.tracks, 2)]), .init(rule: 3, layer: multi, PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1))),
            ("append a B track across A", BoardDelta(added: [.init(.track(track(50, -30, 50, 30, net: b)))]), .init(rule: 2, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 3))),
            ("move the via away, add a pad on B", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(500, 500, net: a))], added: [.init(.pad(pad(700, 700, net: b, designator: "5")))]), .init(rule: 3, layer: multi, PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1))),
            ("remove a pad and the crossing track", BoardDelta(removed: [PrimitiveRef(.pads, 1), PrimitiveRef(.tracks, 3)]), .init(rule: 0, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1))),
        ]
        var current = board
        for (label, delta, key) in steps {
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            #expect(islands(advanced.connectivity) == islands(reference.connectivity), "\(label)")
            expectSameCounts(advanced, reference, label)
            #expect(advanced.violations[key] != nil, "\(label): \(advanced.violations.keys)")
            state = advanced; current = next
        }
        #expect(state.violations[.init(rule: 2, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 3))] == nil, "the short went with its track")
        // Back to the first version (undo publishes the older snapshot: rows come back at their slots).
        let undone = try #require(state.advanced(to: board, index: SpatialIndex(board)))
        expectSameViolations(undone.violations, fresh(board, rules).violations, "undo to the first version")
        expectSameCounts(undone, fresh(board, rules), "undo to the first version")
        #expect(islands(undone.connectivity) != islands(state.connectivity) && undone.violations.isEmpty)
        // 0 matrix cells (Via-Track, THPad-Track; Any Net, so the touching pairs of net A are governed): moving the via away from its tracks and back keeps the unchecked kind pairs of a
        // full pass, keyed in scene order whichever land the advance meets first.
        var zeroRules = rules
        zeroRules[0] = rule("Clearance", "Clr", priority: 1, ["GAP": "10mil", "NETSCOPE": "AnyNet", "OBJECTCLEARANCES": "ClearanceObj_Via-ClearanceObj_Track:0;ClearanceObj_THPad-ClearanceObj_Track:0"])
        var zeroState = fresh(board, zeroRules), zeroCurrent = board
        for (label, v) in [("0 cells: move the via away", via(500, 500, net: a)), ("0 cells: move the via back onto its tracks", via(100, 0, net: a))] {
            let next = try BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(v)]).applied(to: zeroCurrent).board
            let advanced = try #require(zeroState.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, zeroRules)
            expectSameCounts(advanced, reference, label)
            guard case .partial(let reason) = advanced.report().results[0].status else { Issue.record("\(label): \(advanced.report().results[0].status)"); return }
            #expect(reason.contains("Track-THPad") && reason.contains("Via") == (v.x == 100 * mil) && !reason.contains("Via-Track"), "\(label): \(reason)")
            zeroState = advanced; zeroCurrent = next
        }
        // Another document, a rule edit and a reparse need a full pass.
        #expect(state.advanced(to: Board(), index: SpatialIndex(Board())) == nil)
        var otherRules = current; otherRules.rules = PcbRules(rules: [rules[0]], issues: [])
        #expect(state.advanced(to: otherRules, index: SpatialIndex(otherRules)) == nil)
    }

    /// drc-view U3: on offset parallel tracks (A 0..100 at y 0, B 50..150 at y 18) the closest points are the same whichever land
    /// the pass meets first: a full pass and the advance that moves B there agree, and the ends are in scene order (A first).
    @Test func closestPointsOfOffsetParallelTracksDoNotDependOnTheOrder() throws {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
        let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
        board.tracks.append(track(0, 0, 100, 0, net: a)); board.tracks.append(track(50, 100, 150, 100, net: b))
        let state = fresh(board, rules)
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(track(50, 18, 150, 18, net: b))])
        let next = try delta.applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next))), reference = fresh(next, rules)
        // The marker `location` of the tie is out of scope (it differs the same way before U3); the points must not.
        let v = try #require(reference.violations.values.first { $0.key.rule == 0 })
        let c = try #require(v.closest)
        #expect(advanced.violations[v.key]?.closest == c, "advanced \(String(describing: advanced.violations[v.key]?.closest)) vs fresh \(c)")
        #expect(closestHolds(v) && c.a.y == Double(5 * mil) && c.b.y == Double(13 * mil) && c.b.x == c.a.x, "\(c)")
        // Two offset rect pads (X [118,218]x[0,50], Y [0,100]x[20,70], gap 18 mil): their edge pairs tie, and a sweep that began
        // with Y would end at y 20 where one that began with X ends at y 50. Moving the later pad Y in agrees with a fresh run.
        func rect(_ x0: Int64, _ y0: Int64, net: NetID) -> Pad {
            let shape = PadShape(shape: 2, sizeX: 100 * mil, sizeY: 50 * mil)
            return Pad(header: .init(layer: top, net: net), designator: "1", x: (x0 + 50) * mil, y: (y0 + 25) * mil, top: shape, middle: shape, bottom: shape,
                       holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        }
        var pads = Board()
        pads.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        let pa = pads.nets.append(Net(name: "A")), pb = pads.nets.append(Net(name: "B"))
        pads.pads.append(rect(118, 0, net: pa)); pads.pads.append(rect(0, 500, net: pb))
        let wide = [rule("Clearance", "Clr30", priority: 1, ["GAP": "30mil"])]
        let moved = try BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(rect(0, 20, net: pb))]).applied(to: pads).board
        let padsAdvanced = try #require(fresh(pads, wide).advanced(to: moved, index: SpatialIndex(moved)))
        let padsFresh = try #require(fresh(moved, wide).violations.values.first)
        let padsEnds = try #require(padsFresh.closest)
        #expect(closestHolds(padsFresh) && abs(padsEnds.a.y - padsEnds.b.y) <= 1, "\(padsEnds)")
        let advancedEnds = try #require(padsAdvanced.violations[padsFresh.key]?.closest)
        #expect(abs(advancedEnds.a.x - padsEnds.a.x) <= 1 && abs(advancedEnds.a.y - padsEnds.a.y) <= 1
                && abs(advancedEnds.b.x - padsEnds.b.x) <= 1 && abs(advancedEnds.b.y - padsEnds.b.y) <= 1, "advanced \(advancedEnds) vs fresh \(padsEnds)")
    }

    /// drc-view U3: an Un-Routed Net violation carries the ratsnest line's ends (`hypot` of them is its length): with the bottom
    /// track gone, A's Pad(1) at x 300 mil is the island apart, joined to Pad(0) at x 0.
    @Test func unRoutedNetCarriesTheRatsnestLine() throws {
        let (board, _, _) = connectedBoard()
        let next = try BoardDelta(removed: [PrimitiveRef(.tracks, 2)]).applied(to: board).board
        let v = try #require(fresh(next, rules).violations.values.first { $0.key.rule == 3 })
        let c = try #require(v.closest)
        #expect(closestHolds(v), "\(v)")
        // The ends are the two pad centres, Pad(0) at (0, 0) and Pad(1) at (300, 0) mil, in either order.
        let ends = [c.a, c.b].sorted { $0.x < $1.x }
        #expect(abs(ends[0].x) <= 1 && abs(ends[1].x - Double(300 * mil)) <= 1 && abs(ends[0].y) <= 1 && abs(ends[1].y) <= 1, "\(c)")
    }

    /// `preview` of a delta equals the entries `advanced` adds for it (Clearance, Width and Short-Circuit; Un-Routed Net is a
    /// whole-board read, not previewed), and leaves the state as it was.
    @Test func previewEqualsTheNewEntriesOfAdvanced() throws {
        let (board, _, b) = connectedBoard()
        let state = fresh(board, rules), before = state.violations
        var moved = board.tracks[TrackID(board.document, 1)!]!; moved.startY = 18 * mil; moved.endY = 18 * mil
        var wide = board.tracks[TrackID(board.document, 2)!]!; wide.width = 30 * mil
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(moved), PrimitiveRef(.tracks, 2): .track(wide)],
                               added: [.init(.track(track(50, -30, 50, 30, net: b)))], removed: [PrimitiveRef(.pads, 3)])
        let preview = state.preview(delta)
        let next = try delta.applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        let added = advanced.violations.filter { before[$0.key] == nil && $0.key.rule != 3 }
        expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), added, "preview")
        // Track(1) at 8 mil from Track(0), 3 mil from Pad(0) and Via(0); Track(2) too wide; Track(3) across Track(0): 0 gap and a short.
        #expect(preview.count == 6 && Set(preview.map { $0.key.rule }) == [0, 1, 2], "\(preview.map { $0.key })")
        #expect(state.violations == before && state.connectivity.nodeCount == fresh(board, rules).connectivity.nodeCount, "pure")
        #expect(state.preview(BoardDelta()).isEmpty && state.preview(BoardDelta(removed: [PrimitiveRef(.tracks, 99)])).isEmpty)
    }

    /// DF-1107: `preview(_:ratsnest:)` of deleting Track(1), which joins B's two pads, names B broken with the one line the
    /// advanced state draws, on a copy (the live graph keeps its islands); the shown ratsnest gets B's line, and on the advanced
    /// state adding the track back closes it (B changed, no line left).
    @Test func previewRatsnestOfADeletedTrack() throws {
        let (board, _, b) = connectedBoard()
        let state = fresh(board, rules), before = islands(state.connectivity)
        let delta = BoardDelta(removed: [PrimitiveRef(.tracks, 1)])
        let change = try #require(state.preview(delta, ratsnest: true).ratsnest)
        let next = try delta.applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        #expect(change.nets == [b] && change.broken == [b] && change.lines.count == 1 && change.lines == advanced.connectivity.ratsnest(b), "\(change)")
        #expect(Set([change.lines[0].a, change.lines[0].b]) == [PrimitiveRef(.pads, 2), PrimitiveRef(.pads, 3)])
        #expect(islands(state.connectivity) == before && state.connectivity.brokenNets().isEmpty, "the live graph is unchanged")
        #expect(change.applied(to: [], graph: state.connectivity) == change.lines)
        let reopened = try #require(advanced.preview(BoardDelta(added: [.init(.track(track(0, 100, 100, 100, net: b)))]), ratsnest: true).ratsnest)
        #expect(reopened.nets == [b] && reopened.broken.isEmpty && reopened.applied(to: change.lines, graph: advanced.connectivity).isEmpty, "\(reopened)")
        #expect(state.preview(delta, ratsnest: false).ratsnest == nil)
    }

    /// DF-1185: the preview's fork answers as a whole copy for Track(1) moved off B's pads and back, a removal splitting A's
    /// island, and a no-net track joining B's pads in place of Track(1).
    @Test func previewForkEqualsAWholeCopy() throws {
        let (board, _, b) = connectedBoard()
        let state = fresh(board, rules)
        var off = board.tracks[TrackID(board.document, 1)!]!; off.startY = 18 * mil; off.endY = 18 * mil
        let moved = BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(off)])
        try expectForkEqualsCopy(state, moved, "Track(1) off B's pads")
        try expectForkEqualsCopy(state, BoardDelta(removed: [PrimitiveRef(.tracks, 2)]), "remove the bottom track: A splits")
        try expectForkEqualsCopy(state, BoardDelta(added: [.init(.track(track(0, 100, 100, 100, net: nil)))], removed: [PrimitiveRef(.tracks, 1)]), "no-net track joins B")
        let next = try moved.applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        try expectForkEqualsCopy(advanced, BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(track(0, 100, 100, 100, net: b))]), "Track(1) back")
    }

    /// DF-802: a would-be row behind a row-reading scope (`TrackWidth`, `Width`) is decided on the row, so `width` is exact and a
    /// Clearance scope admits a changed land by its new width.
    @Test func wouldBeRowBehindATrackWidthScopeIsExact() throws {
        let (board, a, _) = connectedBoard()
        let widths = [rule("Width", "Thin", priority: 1, scope1: "TrackWidth > 0", ["MINLIMIT": "1mil", "MAXLIMIT": "2mil"]),
                      rule("Width", "All", priority: 2, ["MINLIMIT": "5mil", "MAXLIMIT": "20mil"])]
        let oracle = PcbRuleOracle(board, rules: widths)
        #expect(oracle.width(net: nil, layer: top)?.exact == false, "a hypothetical track without a row is not exact")
        let thin = oracle.width(.track(track(0, 0, 100, 0, net: nil)))
        #expect(thin?.rule == 0 && thin?.exact == true && thin?.high == 2 * Double(mil))
        let zero = oracle.width(.track(track(0, 0, 100, 0, net: nil, width: 0)))
        #expect(zero?.rule == 1 && zero?.exact == true, "TrackWidth > 0 is false for a 0 width row: the next rule, still exact")
        #expect(oracle.width(.track(track(0, 0, 100, 0, net: nil, layer: multi))) == nil && oracle.width(.via(via(0, 0, net: nil))) == nil)
        // Admission: a Clearance scope on the width reads the would-be row, not the committed one (Track(0) is 10 mil wide).
        let clearance = [rule("Clearance", "Wide", priority: 1, scope1: "AsMils(Width) > 15", ["GAP": "20mil"]), rule("Clearance", "Rest", priority: 2, ["GAP": "10mil"])]
        let wideOracle = PcbRuleOracle(board, rules: clearance)
        let land = try #require(PcbCopper(board, refs: [PrimitiveRef(.tracks, 0)]).lands.first)
        #expect(wideOracle.admission(land) == [2, 3] && wideOracle.admission(land, row: .track(track(0, 0, 100, 0, net: a, width: 20))) == [3, 3])
        let changed = PcbQueryEvaluator(board).scope("AsMils(Width) > 15")
        #expect(changed.matches(PcbQueryEvaluator(board).object(.track(track(0, 0, 100, 0, net: a, width: 20)), as: PrimitiveRef(.tracks, 0))) == true)
        #expect(changed.matches(PcbQueryEvaluator(board).object(.track(track(0, 0, 100, 0, net: a, width: 20)))) == true, "a new row has no slot")
        #expect(changed.matches(PrimitiveRef(.tracks, 0)) == false)
    }

    /// Corpus: on DM3370, a moved track, a moved pad, a removed via and an appended track: the advanced state equals a fresh
    /// pass. DM3370 is clean in Altium (-06); its keep-out fills saving 0 (bar nothing) are made to bar all, so the
    /// state carries Clearance violations.
    @Test(.timeLimit(.minutes(8))) func advancedEqualsAFreshRunOnCorpus() async throws {
        guard let url = Corpus.files(keys: []).first(where: { $0.lastPathComponent.lowercased() == "dm3370.pcbdoc" }) else { try Test.cancel("DM3370.PcbDoc missing under \(Corpus.root.path)") }
        var board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        board.keepoutRestrictions["Fill"] = board.keepoutRestrictions["Fill"]?.mapValues { $0 == 0 ? 0x1F : $0 }
        let enabled = board.rules.rules.filter { $0.enabled && ["Clearance", "Width", "ShortCircuit", "UnRoutedNet"].contains($0.kind) }
        let state = fresh(board, enabled)
        let free = try #require(board.tracks.ids.first { board.tracks[$0]?.header.component == nil && board.tracks[$0]?.header.polygon == nil } ?? board.tracks.ids.first { _ in true })
        var moved = try #require(board.tracks[free]); moved.startY += 5 * mil; moved.endY += 5 * mil
        let via = try #require(board.vias.ids.first { _ in true })
        let padID = try #require(board.pads.ids.first { board.pads[$0]?.header.net != nil })
        var movedPad = try #require(board.pads[padID]); movedPad.x += 5 * mil
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, free.slot): .track(moved), PrimitiveRef(.pads, padID.slot): .pad(movedPad)], added: [.init(.track(Track(header: moved.header, startX: moved.endX, startY: moved.endY, endX: moved.endX + 50 * mil, endY: moved.endY, width: moved.width)))],
                               removed: [PrimitiveRef(.vias, via.slot)])
        let next = try delta.applied(to: board).board
        let clock = ContinuousClock(), start = clock.now
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        let advance = clock.now - start, reference = fresh(next, enabled)
        #expect(!state.violations.isEmpty, "the board has violations to carry")
        expectSameViolations(advanced.violations, reference.violations, url.lastPathComponent)
        expectSameCounts(advanced, reference, url.lastPathComponent)
        #expect(islands(advanced.connectivity) == islands(reference.connectivity), "\(url.lastPathComponent)")
        print("drc advance \(url.lastPathComponent): \(advance), \(advanced.violations.count) violations, \(advanced.connectivity.islandCount) islands, lands \(advanced.lands.count)")
    }

    /// DF-1185 corpus (TI, the `pcb-large-drag-preview` move): five free tracks of the smallest net moved 5 mil fork far fewer
    /// nodes than the graph, and the change equals a whole copy's; so do their removal, a track of the largest net moved and a via
    /// dropped on a plane net's pad (when the board saves a plane net).
    @Test(.timeLimit(.minutes(8))) func previewForkOnCorpus() async throws {
        let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("TI board missing: \(url.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let state = fresh(board, [rule("ShortCircuit", "SC", priority: 1), rule("UnRoutedNet", "UR", priority: 1)])
        let h = board.tracks.header
        var byNet: [UInt32: [Int]] = [:]
        for s in 0..<board.tracks.slotCount where board.tracks.isLive(s) && h.component[s] == .max && h.polygon[s] == .max && h.net[s] != .max { byNet[h.net[s], default: []].append(s) }
        let slots = try #require(byNet.values.filter { $0.count >= 5 }.min { $0.count < $1.count || $0.count == $1.count && $0[0] < $1[0] }).prefix(5)
        var changed: [PrimitiveRef: LibraryPrimitive] = [:]
        for s in slots {
            var t = board.tracks.columns.row(at: s, document: board.document); t.startY += 5 * mil; t.endY += 5 * mil
            changed[PrimitiveRef(.tracks, UInt32(s))] = .track(t)
        }
        var deltas = [("move", BoardDelta(changed: changed)), ("remove", BoardDelta(removed: Set(changed.keys)))]
        // A free track of the net with the most tracks (a large fork: every pad island of that net).
        if let s = byNet.values.max(by: { $0.count < $1.count || $0.count == $1.count && $0[0] > $1[0] })?.first {
            var t = board.tracks.columns.row(at: s, document: board.document); t.startY += 5 * mil; t.endY += 5 * mil
            deltas.append(("largest net move", BoardDelta(changed: [PrimitiveRef(.tracks, UInt32(s)): .track(t)])))
        }
        if let net = state.planes.nets.values.sorted(by: { $0.slot < $1.slot }).first,
           let s = (0..<board.pads.slotCount).first(where: { board.pads.isLive($0) && board.pads.header.net[$0] == net.slot }) {
            let c = board.pads.columns
            deltas.append(("plane via", BoardDelta(added: [.init(.via(Via(header: .init(layer: multi, net: net), x: c.x[s], y: c.y[s], diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom)))])))
        }
        let clock = ContinuousClock()
        var total = Duration.zero, counts: [String: Int] = ["nodes": state.connectivity.nodeCount]
        for (label, delta) in deltas {
            let start = clock.now
            _ = state.preview(delta, ratsnest: true)
            let sampled = clock.now - start
            total += sampled
            let forked = try expectForkEqualsCopy(state, delta, label)
            counts[label.replacingOccurrences(of: " ", with: "-") + ".forked"] = forked
            print("PERF-NOTE pcb-drag-preview-fork \(label): forked=\(forked) nodes=\(state.connectivity.nodeCount) sample=\(sampled)")
            if label == "move" { #expect(forked * 10 < state.connectivity.nodeCount, "\(forked) of \(state.connectivity.nodeCount)") }
        }
        PerfBaseline.check("pcb-drag-preview-fork", .interactive, total, counts)
    }

    /// Q3 corpus check: Urukul and LimeSDR report 0 Short-Circuit and 0 missing connections, as Altium does (S1 note). Dead copper
    /// (DF-1551, one-object Un-Routed Net entries) is printed, not asserted: LimeSDR's two free no-net Bottom tracks are listed.
    @Test(.timeLimit(.minutes(8))) func connectivityKindsOnUrukulAndLimeSDR() async throws {
        let paths = ["urukul/design/PCB/Urukul.PcbDoc", "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc"]
        var checked = 0
        for path in paths {
            let url = Corpus.root.appending(path: path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            checked += 1
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            var enabled = board.rules.rules.filter { $0.enabled && ["ShortCircuit", "UnRoutedNet"].contains($0.kind) }  // the graph is built from these two alone
            for kind in ["ShortCircuit", "UnRoutedNet"] where !enabled.contains(where: { $0.kind == kind }) { enabled.append(rule(kind, kind, priority: 1)) }
            let clock = ContinuousClock()
            var report: PcbRuleCheck.Report!
            let run = clock.measure { report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: enabled) }
            for r in report.results where ["ShortCircuit", "UnRoutedNet"].contains(r.kind) {
                print("drc \(url.lastPathComponent) \(r.kind) \(r.rule): \(r.violationCount) violations, \(r.status)")
                let dead = r.violations.count { $0.key.b == nil }
                #expect(r.violationCount - dead == 0, "\(url.lastPathComponent) \(r.kind) \(r.rule): \(r.violations.prefix(5))")
            }
            print("drc \(url.lastPathComponent): check with graph \(run)")
        }
        guard checked > 0 else { try Test.cancel("Urukul and LimeSDR missing under \(Corpus.root.path)") }
    }

    /// A broken net above the ratsnest cap lists no lines: the Un-Routed Net result is partial and names the nets, not a clean 0.
    @Test func brokenNetAboveTheRatsnestCapIsPartial() throws {
        var (board, _, _) = connectedBoard()
        try board.tracks.remove(TrackID(board.document, 2)!)
        var state = fresh(board, rules)
        let before = state.report().results[3]
        #expect(before.violationCount == 1 && before.status == .checked, "\(before)")
        state.connectivity.ratsnestCap = 1
        state.unrouted()
        let after = state.report().results[3]
        guard case let .partial(reason) = after.status else { Issue.record("expected partial, got \(after.status)"); return }
        #expect(after.violationCount == 0 && reason.contains("1 broken nets are above the ratsnest cap"), "\(reason)")
    }

    /// DF-841: an advance recomputes the Un-Routed Net entries of the nets it touched only. With the cap lowered behind the
    /// state's back, a move on B's copper puts B above the cap while A keeps its line.
    @Test func unroutedIsRecomputedForTheTouchedNetsOnly() throws {
        var (board, _, b) = connectedBoard()
        try board.tracks.remove(TrackID(board.document, 2)!)  // A breaks: Pad(0) and Pad(1)
        try board.tracks.remove(TrackID(board.document, 1)!)  // B breaks: Pad(2) and Pad(3)
        var state = fresh(board, rules)
        #expect(state.report().results[3].violationCount == 2)
        state.connectivity.ratsnestCap = 1
        let next = try BoardDelta(added: [.init(.track(track(0, 200, 50, 200, net: b)))]).applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        let result = advanced.report().results[3]
        #expect(advanced.violations[.init(rule: 3, layer: multi, PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1))] != nil, "A untouched: its line stays")
        #expect(result.violationCount == 1 && advanced.overCap == [b], "B recomputed above the cap: \(result)")
    }

    /// DF-845: tombstones are dropped once they pass half the lands; the state still equals a fresh pass.
    @Test func tombstonesAreCompacted() throws {
        let (board, _, _) = connectedBoard()
        var state = fresh(board, rules), current = board
        let live = state.landCount
        for step in 1...(2 * live) {
            var moved = current.tracks[TrackID(current.document, 1)!]!; moved.startX += mil; moved.endX += mil
            let next = try BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(moved)]).applied(to: current).board
            state = try #require(state.advanced(to: next, index: SpatialIndex(next)))
            current = next
            #expect(state.landCount <= 2 * live + 1, "step \(step): \(state.landCount) lands")
        }
        let reference = fresh(current, rules)
        expectSameViolations(state.violations, reference.violations, "after compaction")
        expectSameCounts(state, reference, "after compaction")
        #expect(islands(state.connectivity) == islands(reference.connectivity))
    }

    /// Unpoured copper (a stale pour without pieces) makes Short-Circuit and Un-Routed Net partial without a Clearance rule in the
    /// set; an empty pour (no piece, not stale: TI's 4, Altium 26.1.1) has no copper and leaves them checked.
    @Test func unpouredCopperMakesTheConnectivityKindsPartialAlone() throws {
        for stale in [true, false] {
            var (board, a, _) = connectedBoard()
            board.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0, pourStale: stale))
            for kind in [2, 3] {
                let status = fresh(board, [rules[kind]]).report().results[0].status
                if case let .partial(reason) = status { #expect(stale && reason.contains("no saved poured copper"), "\(stale) \(reason)") }
                else { #expect(!stale, "\(rules[kind].kind): \(status)") }
            }
        }
    }

    /// An advance that adds or removes copper with a partial reason (an undrawable pad, a polygon's only piece, a via without a
    /// removed-land map on an inner layer) moves the live report's copper reasons: every status equals a fresh pass's (DF-840 closed).
    @Test func copperReasonsFollowTheAdvance() throws {
        let mid = PcbLayer(0x0100_0002)
        var board = Board()
        for (i, layer) in [top, mid, bottom].enumerated() { board.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
        let a = board.nets.append(Net(name: "A"))
        let p = board.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: 0, pourStale: true))
        let piece = Track(header: .init(layer: top, net: a, polygon: p), startX: 0, startY: 0, endX: 100 * mil, endY: 0, width: 10 * mil)
        board.tracks.append(piece)
        let bad = PadShape(shape: 7, sizeX: 20 * mil, sizeY: 20 * mil)
        let undrawable = Pad(header: .init(layer: top, net: a), designator: "X", x: 500 * mil, y: 0, top: bad, middle: bad, bottom: bad,
                             holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        var state = fresh(board, rules), current = board
        func reason(_ s: PcbDrc) -> String { if case let .partial(r) = s.report().results[0].status { r } else { "" } }
        #expect(reason(state) == "")
        func step(_ label: String, _ delta: BoardDelta, _ words: String, present: Bool) throws {
            let next = try delta.applied(to: current).board
            state = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)")
            current = next
            expectSameCounts(state, fresh(next, rules), label)
            #expect(reason(state).contains(words) == present, "\(label): \(reason(state))")
        }
        try step("add an undrawable pad", BoardDelta(added: [.init(.pad(undrawable))]), "1 copper objects the scene cannot draw", present: true)
        try step("remove it", BoardDelta(removed: [PrimitiveRef(.pads, 0)]), "cannot draw", present: false)
        try step("remove the polygon's only piece", BoardDelta(removed: [PrimitiveRef(.tracks, 0)]), "1 polygons on signal layers have no saved poured copper", present: true)
        try step("pour it again", BoardDelta(added: [.init(.track(piece))]), "no saved poured copper", present: false)
        let unmapped = Via(header: .init(layer: multi, net: a), x: 300 * mil, y: 300 * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom, removedLands: nil)
        try step("add a via without a removed-land map", BoardDelta(added: [.init(.via(unmapped))]), "1 vias save no removed-land map", present: true)
        try step("remove it", BoardDelta(removed: [PrimitiveRef(.vias, 0)]), "removed-land map", present: false)
    }

    /// B1442 (Altium 26.1.1 2026-11-21: Pad L3-1 on Bottom against a Keep-Out Layer track, Collision): a Keep-Out Layer
    /// track bars copper on every signal layer; an advance adding a Bottom pad under it equals a fresh run.
    @Test func keepOutLayerTrackBarsEverySignalLayer() throws {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
        let a = board.nets.append(Net(name: "A"))
        board.tracks.append(track(0, -100, 0, 100, net: nil, layer: PcbLayer(0x0103_000D)))
        board.tracks.append(track(-50, 0, 50, 0, net: a))
        let state = fresh(board, rules)
        #expect(Set(state.violations.keys) == [.init(rule: 0, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1))])
        let next = try BoardDelta(added: [.init(.pad(pad(0, 50, net: a, layer: bottom, hole: 0)))]).applied(to: board).board
        let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)))
        expectSameViolations(advanced.violations, fresh(next, rules).violations, "a Bottom pad under the Keep-Out Layer track")
        #expect(advanced.violations.keys.contains(.init(rule: 0, layer: bottom, PrimitiveRef(.tracks, 0), PrimitiveRef(.pads, 0))))
    }

    /// B1443: a no-net SMD pad and no-net tracks are never Clearance-checked, touching or 5 mil
    /// apart; the touching pad and track are a Short-Circuit, the tracks touching each other are not.
    @Test func noNetPadAndTracksAreAShortNotClearance() throws {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        board.pads.append(pad(0, 0, net: nil, layer: top, hole: 0))
        board.tracks.append(track(0, 0, 100, 0, net: nil)); board.tracks.append(track(100, 0, 100, 20, net: nil)); board.tracks.append(track(100, 20, 0, 20, net: nil))
        let state = fresh(board, rules)
        // The three tracks are also dead copper (DF-1551).
        let dead = (0..<3).map { PcbRuleCheck.Violation.Key(rule: 3, layer: top, PrimitiveRef(.tracks, UInt32($0))) }
        #expect(Set(state.violations.keys) == Set([.init(rule: 2, layer: top, PrimitiveRef(.tracks, 0), PrimitiveRef(.pads, 0))] + dead), "\(state.violations.keys)")
    }

    /// drc-view U4 (C3, a real board's D2PAK tab pads and their footprint region): a no-net SMD pad touching a no-net fill of the same
    /// component is connected, no Clearance violation; the same fill in another component stays reported (measured 0, no closest).
    @Test func touchingNoNetCopperOfOneComponentIsConnected() throws {
        for same in [true, false] {
            var board = Board()
            board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
            let u1 = board.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
            let u2 = board.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
            var p = pad(0, 0, net: nil, layer: top, hole: 0); p.header.component = u1
            board.pads.append(p)
            board.fills.append(Fill(header: .init(layer: top, component: same ? u1 : u2), x1: 10 * mil, y1: -5 * mil, x2: 50 * mil, y2: 5 * mil, rotation: 0))
            let found = fresh(board, [rules[0]]).violations.values
            #expect(found.count == (same ? 0 : 1) && found.allSatisfy { $0.measured == 0 && $0.closest == nil }, "same \(same): \(Array(found))")
        }
    }
}
