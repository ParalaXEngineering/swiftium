import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

// drc-run U3: Short-Circuit on generated boards, rules from the real Rules6 keys (`ALLOWED`), scopes and priorities (B1443).
// Decoupled mode: none of this is compared with Altium. Uses the fixtures of PcbDrcTests (`track`, `pad`, `via`).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func sc(_ name: String, priority: Int = 1, scope1: String = "All", scope2: String = "All", _ fields: [String: String] = [:], enabled: Bool = true) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "ShortCircuit", category: .init(kind: "ShortCircuit"), name: name, enabled: enabled, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private let allow = ["ALLOWED": "TRUE"]

/// Nets A (net class Power), B, C, D and component U1 on a two-layer board.
private func base() -> (Board, [NetID], ComponentID) {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let nets = ["A", "B", "C", "D"].map { b.nets.append(Net(name: $0)) }
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["A"])]
    b.classes = classes
    return (b, nets, u1)
}

private func results(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

/// Violation counts of `rules`, in order.
private func counts(_ board: Board, _ rules: PcbRules.Rule...) -> [Int] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results.map(\.violationCount)
}

@Suite struct PcbShortCircuitTests {
    /// `ALLOWED=FALSE` and a missing key (the default FALSE): two nets' crossing tracks are one violation, the same net's none,
    /// two tracks one tick apart are not touching.
    @Test func forbiddenShortsAreReported() {
        for fields in [["ALLOWED": "FALSE"], [:]] as [[String: String]] {
            let (b0, n, _) = base()
            var b = b0
            b.tracks.append(track(0, 0, 200, 0, net: n[0])); b.tracks.append(track(100, -50, 100, 50, net: n[1]))
            #expect(counts(b, sc("SC", fields)) == [1], "\(fields)")
            var same = b0
            same.tracks.append(track(0, 0, 200, 0, net: n[0])); same.tracks.append(track(100, -50, 100, 50, net: n[0]))
            #expect(counts(same, sc("SC", fields)) == [0])
            // Edges 10 mil + 1 tick apart centre to centre of 10 mil wide tracks: 1 tick between the copper.
            var apart = b0, t = track(0, 10, 200, 10, net: n[1])
            t.startY += 1; t.endY += 1
            apart.tracks.append(track(0, 0, 200, 0, net: n[0])); apart.tracks.append(t)
            #expect(counts(apart, sc("SC", fields)) == [0])
            // Exactly touching copper is a short.
            var touching = b0
            touching.tracks.append(track(0, 0, 200, 0, net: n[0])); touching.tracks.append(track(0, 10, 200, 10, net: n[1]))
            #expect(counts(touching, sc("SC", fields)) == [1])
        }
    }

    /// `ALLOWED=TRUE`: the rule governs the pair, reports none, and is `.checked`.
    @Test func allowedShortsAreNotReported() {
        let (b0, n, _) = base()
        var b = b0
        b.tracks.append(track(0, 0, 200, 0, net: n[0])); b.tracks.append(track(100, -50, 100, 50, net: n[1]))
        let r = results(b, sc("SC", allow))
        #expect(r[0].violationCount == 0)
        if case .checked = r[0].status {} else { Issue.record("\(r[0].status)") }
    }

    /// Copper pairs: pad-pad (A at 0, B at 10 mil), via-track (via B on a track A) and a no-net pad against a netted track (no short).
    @Test func padViaAndNoNetPairs() {
        let (b0, n, _) = base()
        var pads = b0
        pads.pads.append(pad(0, 0, net: n[0], designator: "1")); pads.pads.append(pad(10, 0, net: n[1], designator: "2"))
        #expect(counts(pads, sc("SC")) == [2])  // through-hole pads: one short per copper layer, top and bottom
        var padsApart = b0
        padsApart.pads.append(pad(0, 0, net: n[0], designator: "1")); padsApart.pads.append(pad(10, 0, net: n[0], designator: "2"))
        #expect(counts(padsApart, sc("SC")) == [0])
        var vias = b0
        vias.tracks.append(track(0, 0, 200, 0, net: n[0])); vias.vias.append(via(100, 0, net: n[1]))
        #expect(counts(vias, sc("SC")) == [1])
        var sameVia = b0
        sameVia.tracks.append(track(0, 0, 200, 0, net: n[0])); sameVia.vias.append(via(100, 0, net: n[0]))
        #expect(counts(sameVia, sc("SC")) == [0])
        var noNet = b0
        noNet.pads.append(pad(0, 0, net: nil, layer: top, hole: 0)); noNet.tracks.append(track(0, 0, 100, 0, net: n[0]))
        #expect(counts(noNet, sc("SC")) == [0])
    }

    /// Board with the A/U1 pad against the B track (pair AB) and the C and D tracks crossing far away (pair CD).
    private func scoped() -> Board {
        var (b, n, u1) = base()
        let round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
        b.pads.append(Pad(header: .init(layer: multi, net: n[0], component: u1), designator: "1", x: 0, y: 0, top: round, middle: round, bottom: round,
                          holeSize: 8 * mil, rotation: 0, plated: true, stackMode: 0))
        b.tracks.append(track(0, 0, 100, 0, net: n[1]))
        b.tracks.append(track(0, 500, 200, 500, net: n[2])); b.tracks.append(track(100, 450, 100, 550, net: n[3]))
        return b
    }

    /// A priority 1 allowing rule scoped to the pair beats a forbidding `All` rule at priority 2: the pair is clean, the other
    /// pair stays a violation (Einsy, B1443); both scope orders agree; a forbidding rule scoped to one pair leaves the other
    /// pair unreported; `All` allows or forbids both.
    @Test func scopesAndPriorities() {
        let board = scoped()
        for s in ["InNet('A')", "InNetClass('Power')", "InComponent('U1')"] {
            #expect(counts(board, sc("Allow", priority: 1, scope1: s, allow), sc("SC", priority: 2)) == [0, 1], "\(s) as scope 1")
            #expect(counts(board, sc("Allow", priority: 1, scope2: s, allow), sc("SC", priority: 2)) == [0, 1], "\(s) as scope 2")
            #expect(counts(board, sc("Only", scope1: s)) == [1], "\(s) forbids its pair only")
            #expect(counts(board, sc("Only", scope2: s)) == [1], "\(s) as scope 2 forbids its pair only")
            // A lower forbidding rule is not reached by the pair the allowing rule took; one that misses the pair leaves it to the next.
            #expect(counts(board, sc("Miss", priority: 1, scope1: "InNet('C')", scope2: "InNet('D')", allow), sc("SC", priority: 2, scope1: s)) == [0, 1], "\(s) after a missing rule")
        }
        // Both scopes: the pair of nets A and B, in either order.
        #expect(counts(board, sc("Allow", priority: 1, scope1: "InNet('A')", scope2: "InNet('B')", allow), sc("SC", priority: 2)) == [0, 1])
        #expect(counts(board, sc("Allow", priority: 1, scope1: "InNet('B')", scope2: "InNet('A')", allow), sc("SC", priority: 2)) == [0, 1])
        // A pair rule whose nets do not meet leaves both pairs to the All rule.
        #expect(counts(board, sc("Allow", priority: 1, scope1: "InNet('A')", scope2: "InNet('C')", allow), sc("SC", priority: 2)) == [0, 2])
        #expect(counts(board, sc("All")) == [2])
        #expect(counts(board, sc("All", allow)) == [0])
    }

    /// A disabled rule reports nothing; the status is `.checked` with the copper graph and `.notChecked` without it.
    @Test func disabledRuleAndStatus() {
        let board = scoped()
        // The callers hand over `rules.filter(\.enabled)`: a disabled rule governs nothing, so the enabled one below it takes the pair.
        let live = [sc("Off", priority: 1, allow, enabled: false), sc("SC", priority: 2)].filter(\.enabled)
        #expect(live.count == 1 && PcbRuleCheck.run(board, scene: PCBScene(board), rules: live).results.map(\.violationCount) == [2])
        let rules = [sc("SC")]
        if case .checked = PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board)).report().results[0].status {} else { Issue.record("not checked with the graph") }
        let bare = PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board), connectivity: false).report().results[0]
        if case .notChecked(let reason) = bare.status { #expect(reason.contains("needs the copper graph")) } else { Issue.record("\(bare.status)") }
        #expect(bare.violationCount == 0)
    }
}
