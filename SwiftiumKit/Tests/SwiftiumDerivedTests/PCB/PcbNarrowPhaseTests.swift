import AltiumFormats
import Foundation
import Synchronization
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func rule(_ kind: String, _ name: String, _ fields: [String: String] = [:]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: 1, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: 1, comment: "",
                          scope1: "All", scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private let rules = [
    rule("Clearance", "Clr", ["GAP": "10mil"]),
    rule("Width", "W", ["MINLIMIT": "5mil", "MAXLIMIT": "20mil", "CHECKCONNECTEDCOPPER": "FALSE"]),
    rule("ShortCircuit", "SC"), rule("UnRoutedNet", "UR"),
]

/// SplitMix64: failures reproduce from the seed.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The soft phase, counting what it was sent, certified clear and certified touching.
private final class Recorder: PcbNarrowPhase {
    let seen = Mutex((sent: 0, certified: 0, touches: 0))
    func certify(_ batch: PcbNarrowBatch) -> [UInt8]? {
        let answers = SoftNarrowPhase().certify(batch)
        seen.withLock { $0.sent += batch.pairCount; $0.certified += answers?.count(where: { $0 == 0 }) ?? 0; $0.touches += answers?.count(where: { $0 == 2 }) ?? 0 }
        return answers
    }
}

/// The graph edges of a pass with a narrow phase against the CPU pass's: the same keys and kinds, every touch point equal except
/// a not-computed one (Q2), whose two nodes must be one net or have a land with no net. Returns the not-computed count.
@discardableResult
private func expectSameGraphEdges(_ cpu: PcbConnectivity, _ phase: PcbConnectivity, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
    #expect(Set(cpu.edges.keys) == Set(phase.edges.keys) && cpu.adjacency == phase.adjacency, "\(label): graph edge keys", sourceLocation: sourceLocation)
    var notComputed = 0, wrong: [String] = []
    for (key, edge) in cpu.edges {
        guard let other = phase.edges[key] else { continue }
        if case let .touch(layer, at) = edge, case .touch(layer, nil) = other, at != nil {
            let x = phase.infos[key.a].net, y = phase.infos[key.b].net
            if x != nil && y != nil && x != y { wrong.append("\(phase.infos[key.a].node)-\(phase.infos[key.b].node): two nets") }
            notComputed += 1
        } else if edge != other {
            wrong.append("\(cpu.infos[key.a].node)-\(cpu.infos[key.b].node): \(edge) vs \(other)")
        }
    }
    #expect(wrong.isEmpty, "\(label): graph edges \(wrong.prefix(10))", sourceLocation: sourceLocation)
    return notComputed
}

/// Cancels the task it runs in and certifies nothing: every pair goes back to the CPU finish loop.
private final class Canceller: PcbNarrowPhase {
    func certify(_ batch: PcbNarrowBatch) -> [UInt8]? { withUnsafeCurrentTask { $0?.cancel() }; return nil }
}

/// A random two-layer board: tracks, arcs, round, rectangular, rotated oval and rounded pads, vias, stroke and TrueType text, a
/// poured polygon over 64 edges with copper inside it, keep-outs, track pairs at the 10 mil rule exactly and one tick either
/// side (straight and diagonal), and a 2.5 m track with neighbours at the rule.
private func generatedBoard(seed: UInt64) -> Board {
    var g = Seeded(state: seed)
    var board = Board()
    board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    board.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B")), c = board.nets.append(Net(name: "C"))
    let nets: [NetID?] = [a, b, c, nil]
    func r(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &g) }
    func net() -> NetID? { nets.randomElement(using: &g)! }
    func layer() -> PcbLayer { Bool.random(using: &g) ? top : bottom }
    for _ in 0..<160 {
        let x = r(0...3000 * mil), y = r(0...3000 * mil)
        board.tracks.append(Track(header: .init(layer: layer(), net: net()), startX: x, startY: y, endX: x + r(-300 * mil...300 * mil), endY: y + r(-300 * mil...300 * mil), width: r(4 * mil...20 * mil)))
    }
    for _ in 0..<30 {
        board.arcs.append(Arc(header: .init(layer: layer(), net: net()), centerX: r(0...3000 * mil), centerY: r(0...3000 * mil), radius: r(10 * mil...200 * mil),
                              startAngle: Double(r(0...359)), endAngle: Double(r(0...359)), width: r(4 * mil...12 * mil)))
    }
    for i in 0..<60 {
        let shape = PadShape(shape: [1, 2, 3, 9][i % 4], sizeX: r(10 * mil...60 * mil), sizeY: r(10 * mil...60 * mil))
        let hole = Bool.random(using: &g) ? 8 * mil : 0
        board.pads.append(Pad(header: .init(layer: hole > 0 ? multi : layer(), net: net()), designator: "\(i)", x: r(0...3000 * mil), y: r(0...3000 * mil),
                              top: shape, middle: shape, bottom: shape, holeSize: hole, rotation: [0, 30, 45, 90, 17.5][i % 5], plated: hole > 0, stackMode: 0))
    }
    for _ in 0..<40 {
        board.vias.append(Via(header: .init(layer: multi, net: net()), x: r(0...3000 * mil), y: r(0...3000 * mil), diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom))
    }
    // At the rule: 10 mil wide tracks, centrelines 20 mil apart give a 10 mil gap; one tick less, exact, one tick more.
    for (i, d) in [Int64(-1), 0, 1].enumerated() {
        let x = 4000 * mil + Int64(i) * 500 * mil
        board.tracks.append(Track(header: .init(layer: top, net: a), startX: x, startY: 0, endX: x + 300 * mil, endY: 0, width: 10 * mil))
        board.tracks.append(Track(header: .init(layer: top, net: b), startX: x, startY: 20 * mil + d, endX: x + 300 * mil, endY: 20 * mil + d, width: 10 * mil))
        // Diagonal: the perpendicular offset (3, 4) * k is 5k ticks.
        let k = (20 * mil + d) / 5
        board.tracks.append(Track(header: .init(layer: top, net: a), startX: x, startY: 1000 * mil, endX: x + 400 * mil, endY: 1300 * mil, width: 10 * mil))
        board.tracks.append(Track(header: .init(layer: top, net: b), startX: x + 3 * k, startY: 1000 * mil - 4 * k, endX: x + 400 * mil + 3 * k, endY: 1300 * mil - 4 * k, width: 10 * mil))
    }
    // A 2.5 m track (M near 2^30: delta about 1,000 ticks) with neighbours at the rule and well clear.
    board.tracks.append(Track(header: .init(layer: bottom, net: a), startX: -48_000 * mil, startY: -5000 * mil, endX: 48_000 * mil, endY: -5000 * mil, width: 10 * mil))
    for (x, gap) in [(Int64(0), 20 * mil + 1), (1000 * mil, 20 * mil), (2000 * mil, 200 * mil)] {
        board.tracks.append(Track(header: .init(layer: bottom, net: b), startX: x, startY: -5000 * mil + gap, endX: x + 100 * mil, endY: -5000 * mil + gap, width: 10 * mil))
    }
    // Text: stroke and TrueType, one across a track.
    for (k, (kind, font, stroke)) in [(UInt8(0), "", UInt16?(1)), (1, "Arial", nil)].enumerated() {
        _ = board.texts.append(.init(header: .init(layer: top), x: 3500 * mil, y: Int64(k) * 400 * mil, height: 100 * mil, strokeWidth: 10 * mil, rotation: 15, mirrored: false,
                                     kind: kind, font: font, text: "AB8", strokeFont: stroke))
        board.tracks.append(Track(header: .init(layer: top, net: c), startX: 3450 * mil, startY: Int64(k) * 400 * mil + 50 * mil, endX: 3800 * mil, endY: Int64(k) * 400 * mil + 50 * mil, width: 5 * mil))
    }
    // A poured polygon on net A: a 100-edge ring (an edge tree), a via of A and one of B inside, a B track crossing it, one near.
    let ring = (0..<100).map { i in
        let t = Double(i) * .pi / 50
        return (x: 6000 * mil + Int64((300 * cos(t) * Double(mil)).rounded()), y: 6000 * mil + Int64((300 * sin(t) * Double(mil)).rounded()))
    }
    let outline = board.shapeOutlines.append(ring.map { ShapeVertex(x: $0.x, y: $0.y) })
    let pour = board.polygons.append(Polygon(layer: top, net: a, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
    let contour = board.contours.append(outline: ring.map { .init(x: $0.x, y: $0.y) })
    board.regions.append(Region(header: .init(layer: top, net: a, polygon: pour), kind: 0, contours: contour))
    for (x, n) in [(Int64(5900), a), (6100, b)] {
        board.vias.append(Via(header: .init(layer: multi, net: n), x: x * mil, y: 6000 * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom))
    }
    board.tracks.append(Track(header: .init(layer: top, net: b), startX: 5500 * mil, startY: 6200 * mil, endX: 6500 * mil, endY: 6200 * mil, width: 10 * mil))
    board.tracks.append(Track(header: .init(layer: top, net: b), startX: 6000 * mil, startY: 6315 * mil, endX: 6200 * mil, endY: 6315 * mil, width: 10 * mil))
    // Keep-outs (flags 0x0200) over the random copper.
    for _ in 0..<6 {
        let x = r(0...3000 * mil), y = r(0...3000 * mil)
        board.tracks.append(Track(header: .init(layer: top, flags: 0x020C, net: a), startX: x, startY: y, endX: x + 500 * mil, endY: y, width: 10 * mil))
    }
    return board
}

/// The two states agree on everything a full pass stores: report, violations in order, counts, graph edges with their touch
/// points (not computed only for certified same-net or no-net touches), islands and member order, shorts with their points,
/// broken nets and the ratsnest. Returns the not-computed touch count.
@discardableResult
private func expectEqual(_ cpu: PcbDrc, _ soft: PcbDrc, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
    #expect(cpu.report(cap: .max) == soft.report(cap: .max), "\(label): report", sourceLocation: sourceLocation)
    #expect(cpu.violations == soft.violations && cpu.order == soft.order, "\(label): violations", sourceLocation: sourceLocation)
    let notComputed = expectSameGraphEdges(cpu.connectivity, soft.connectivity, label, sourceLocation: sourceLocation)
    #expect(islands(cpu.connectivity) == islands(soft.connectivity) && cpu.connectivity.members == soft.connectivity.members, "\(label): islands", sourceLocation: sourceLocation)
    #expect(cpu.connectivity.shorts() == soft.connectivity.shorts() && cpu.connectivity.brokenNets() == soft.connectivity.brokenNets()
                && cpu.connectivity.brokenRatsnest() == soft.connectivity.brokenRatsnest(), "\(label): shorts, broken nets, ratsnest", sourceLocation: sourceLocation)
    return notComputed
}

@Suite struct PcbNarrowPhaseTests {
    /// The soft narrow phase leaves every result of the CPU pass as it was, on generated boards (threshold 0, so every pass
    /// batches), and certifies a real share of the pairs.
    @Test func narrowPhaseEqualsTheCpuPass() throws {
        for seed: UInt64 in [1, 2, 3] {
            let board = generatedBoard(seed: seed), scene = PCBScene(board), recorder = Recorder()
            let cpu = PcbDrc(board, scene: scene, rules: rules, narrowPhase: nil, narrowMinimum: 0)
            let soft = PcbDrc(board, scene: scene, rules: rules, narrowPhase: recorder, narrowMinimum: 0)
            let notComputed = expectEqual(cpu, soft, "seed \(seed)")
            let seen = recorder.seen.withLock { $0 }
            print("narrow phase seed \(seed): \(seen.sent) pairs sent, \(seen.certified) certified clear, \(seen.touches) certified touches, \(cpu.violations.count) violations, \(cpu.connectivity.shorts().count) shorts")
            #expect(seen.certified > seen.sent / 4 && seen.certified + seen.touches < seen.sent, "seed \(seed): \(seen)")
            #expect(seen.touches > 0 && notComputed == seen.touches, "seed \(seed): \(seen.touches) certified touches, \(notComputed) points not computed")
            #expect(!cpu.violations.isEmpty && cpu.violations.values.contains { $0.measured == 0 } && cpu.violations.values.contains { $0.measured > 0 }, "seed \(seed): the board breaks the rule")
        }
        // Below the threshold the narrow phase is not asked.
        let board = generatedBoard(seed: 1), recorder = Recorder()
        _ = PcbDrc(board, scene: PCBScene(board), rules: rules, narrowPhase: recorder)
        #expect(recorder.seen.withLock { $0.sent } == 0)
    }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// A cancel between enumeration and certify stops the finish loop within 1,024 pending pairs, and the pass says Cancelled.
    @Test func cancelStopsTheFinishLoop() async {
        // 3,000 parallel tracks 16 mil apart (a 6 mil gap), nets alternating: about 3,000 pending pairs.
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
        for i in 0..<3000 {
            let y = Int64(i) * 16 * mil
            board.tracks.append(Track(header: .init(layer: top, net: i % 2 == 0 ? a : b), startX: 0, startY: y, endX: 100 * mil, endY: y, width: 10 * mil))
        }
        WorkCount.track(board.document)
        defer { WorkCount.untrack(board.document) }
        let (cancelled, sent, fallback) = await Task { [board] in
            let drc = PcbDrc(board, scene: PCBScene(board), rules: [rules[0]], narrowPhase: Canceller(), narrowMinimum: 0)
            return (drc.counts.cancelled, WorkCount.count(.gpuPairs, board.document), WorkCount.count(.gpuFallback, board.document))
        }.value
        #expect(cancelled && sent > 2048 && fallback < 1024, "cancelled \(cancelled), \(sent) sent, \(fallback) on the CPU")
    }
    #endif

    #if DEBUG
    /// Corpus: DM3370 with the soft phase at the default threshold equals the CPU pass.
    @Test(.timeLimit(.minutes(10))) func narrowPhaseEqualsTheCpuPassOnCorpus() async throws {
        guard let url = Corpus.files(keys: []).first(where: { $0.lastPathComponent.lowercased() == "dm3370.pcbdoc" }) else { try Test.cancel("DM3370.PcbDoc missing under \(Corpus.root.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let enabled = board.rules.rules.filter { $0.enabled && ["Clearance", "Width", "ShortCircuit", "UnRoutedNet"].contains($0.kind) }
        let scene = PCBScene(board), recorder = Recorder(), clock = ContinuousClock()
        var cpu: PcbDrc!, soft: PcbDrc!
        let cpuTime = clock.measure { cpu = PcbDrc(board, scene: scene, rules: enabled, narrowPhase: nil) }
        WorkCount.track(board.document)
        let softTime = clock.measure { soft = PcbDrc(board, scene: scene, rules: enabled, narrowPhase: recorder) }
        let notComputed = expectEqual(cpu, soft, url.lastPathComponent)
        let seen = recorder.seen.withLock { $0 }, fallback = WorkCount.count(.gpuFallback, board.document)
        print("narrow phase \(url.lastPathComponent): \(seen.sent) pairs sent, \(seen.certified) certified clear, \(seen.touches) certified touches, \(fallback) on the CPU; CPU pass \(cpuTime), soft pass \(softTime); \(cpu.violations.count) violations")
        #expect(seen.certified > seen.sent / 2 && WorkCount.count(.gpuPairs, board.document) == seen.sent, "\(seen)")
        #expect(seen.touches > 0 && notComputed == seen.touches && fallback >= seen.sent - seen.certified - seen.touches, "\(seen), \(notComputed) not computed, \(fallback) on the CPU")
        WorkCount.untrack(board.document)
    }
    #endif

    /// Q2 live advance: a full pass with the soft phase (threshold 0) certifies the same-net crossings (points not computed); an
    /// edit giving one track of such a cross another net, then one giving the no-net track of a cross a net, advances to what a
    /// fresh CPU pass finds: violations, islands, and the shorts with their contact points (computed by the advance's re-test).
    @Test func advancedAfterASoftFullPassEqualsAFreshCpuRun() throws {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
        // 40 crosses 200 mil apart: an A track over an A track (k even) or over a no-net track (k odd).
        for k in 0..<40 {
            let x = Int64(k) * 200 * mil
            board.tracks.append(Track(header: .init(layer: top, net: a), startX: x, startY: 0, endX: x + 100 * mil, endY: 100 * mil, width: 10 * mil))
            board.tracks.append(Track(header: .init(layer: top, net: k % 2 == 0 ? a : nil), startX: x, startY: 100 * mil, endX: x + 100 * mil, endY: 0, width: 10 * mil))
        }
        let scene = PCBScene(board), recorder = Recorder()
        let cpu = PcbDrc(board, scene: scene, rules: rules, index: SpatialIndex(board), narrowPhase: nil, narrowMinimum: 0)
        var state = PcbDrc(board, scene: scene, rules: rules, index: SpatialIndex(board), narrowPhase: recorder, narrowMinimum: 0)
        let notComputed = expectEqual(cpu, state, "crosses"), seen = recorder.seen.withLock { $0 }
        #expect(seen.touches >= 20 && notComputed == seen.touches, "\(seen), \(notComputed) not computed")
        var current = board
        for (label, slot): (String, UInt32) in [("an A cross: one track to B", 1), ("a no-net cross: the track gets B", 3)] {
            var t = try #require(current.tracks[TrackID(current.document, slot)!])
            t.header.net = b
            let next = try BoardDelta(changed: [PrimitiveRef(.tracks, slot): .track(t)]).applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(islands(advanced.connectivity) == islands(reference.connectivity), "\(label): islands")
            let got = advanced.connectivity.shorts(), want = reference.connectivity.shorts()
            #expect(got.count == want.count && got.count == (slot == 1 ? 1 : 2), "\(label): \(got.count) shorts, \(want.count) fresh")
            for s in got {
                let match = want.first { (w: PcbConnectivity.Short) in Set([w.a, w.b]) == Set([s.a, s.b]) }
                #expect(match.map { (m: PcbConnectivity.Short) -> Bool in
                    guard let p = s.at, let q = m.at else { return false }
                    return m.nets == s.nets && m.layer == s.layer && abs(p.x - q.x) <= 1 && abs(p.y - q.y) <= 1
                } == true, "\(label): \(s) vs \(want)")
            }
            state = advanced; current = next
        }
    }

    /// The touch rule against the kernel (Q2): random and adversarial segment pairs (coordinates to 2^30 - 1, radii and errors
    /// in every band, distances from 64 ticks inside to 2 outside o = rA + rB - eA - eB, crossings, point segments, collinear
    /// overlaps): every pair `SoftNarrowPhase.overlap` certifies is `.overlap` in `SwiftiumGeometry.relation`.
    @Test func certifiedTouchEdgePairsOverlapInTheKernel() {
        var g = Seeded(state: 0x70C4)
        func r(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &g) }
        var certified = 0, wrong: [String] = []
        let total = 60_000, limit: Int64 = (1 << 30) - 1
        for i in 0..<total {
            let scale = [Int64(1) << 12, 1 << 20, 1 << 24, 1 << 27, 1 << 29][i % 5]
            let ra = r(0...[0, 40, 1 << 16][i % 3]), rb = r(0...[0, 5, 1 << 18][(i / 3) % 3])
            let ea = r(0...5), eb = r(0...[0, 2, 100][(i / 9) % 3])
            let o = ra + rb - ea - eb
            let p = P64(r(-scale...scale), r(-scale...scale))
            var q = p &+ P64(r(-scale...scale), r(-scale...scale))
            var s: P64, t: P64
            switch i % 6 {
            case 0:  // random
                s = P64(r(-scale...scale), r(-scale...scale)); t = s &+ P64(r(-scale...scale), r(-scale...scale))
            case 1:  // parallel along x at o + k, k in -64...2
                let d = max(0, o + r(-64...2))
                q = P64(p.x + r(0...scale), p.y)
                s = P64(p.x + r(-scale...scale), p.y + d); t = P64(s.x + r(0...scale), p.y + d)
            case 2:  // end to end along (3, 4) at 5 m, m around o / 5
                let m = max(0, o + r(-64...2)) / 5
                s = q &+ P64(3 * m, 4 * m); t = s &+ P64(r(-scale...scale), r(-scale...scale))
            case 3:  // a crossing X through the midpoint of p q, or a collinear overlap
                let mid = P64((p.x + q.x) / 2, (p.y + q.y) / 2), v = i % 12 == 3 ? q &- p : P64(-(q.y - p.y), q.x - p.x)
                s = mid &- v; t = mid &+ v
            case 4:  // a point segment (a round pad or via) near the line p q
                let d = max(0, o + r(-64...2))
                s = P64(p.x, p.y + d); t = s
            default:  // diagonal parallel at a perpendicular offset (3, -4) k
                let k = max(0, o + r(-64...2)) / 5
                s = p &+ P64(3 * k + 1, -4 * k); t = q &+ P64(3 * k, -4 * k)
            }
            guard o >= 0, [p, q, s, t].allSatisfy({ abs($0.x) <= limit && abs($0.y) <= limit }) else { continue }
            let e = SIMD4<Int32>(Int32(p.x), Int32(p.y), Int32(q.x), Int32(q.y)), f = SIMD4<Int32>(Int32(s.x), Int32(s.y), Int32(t.x), Int32(t.y))
            guard SoftNarrowPhase.overlap(e, f, o: Int32(o)) else { continue }
            certified += 1
            // The touch test's need: `gap(..., below: tolerance + 1)`.
            let kernel = relation(Shape(.segment(p, q), radius: ra, error: ea), Shape(.segment(s, t), radius: rb, error: eb), need: 1)
            if kernel != .overlap, wrong.count < 10 { wrong.append("\(i): \(e) \(f) o \(o): \(kernel)") }
        }
        #expect(wrong.isEmpty, "\(wrong)")
        #expect(certified > total / 4, "\(certified) of \(total) certified")
        print("narrow phase touch rule: \(certified) of \(total) pairs certified")
    }

    /// The edge rule against the kernel: random and adversarial segment pairs (coordinates to 2^30 - 1, need 0, 1 or large,
    /// radii and errors in every band, gaps from 2 ticks inside to 64 ticks outside C, crossings, point segments): every pair
    /// the rule certifies is `.clear` in `SwiftiumGeometry.relation`.
    @Test func certifiedEdgePairsAreClearInTheKernel() {
        var g = Seeded(state: 0x5EED)
        func r(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &g) }
        var certified = 0, wrong: [String] = []
        let total = 60_000, limit: Int64 = (1 << 30) - 1
        for i in 0..<total {
            let scale = [Int64(1) << 12, 1 << 20, 1 << 24, 1 << 27, 1 << 29][i % 5]
            let need = [0, 1, r(0...1 << 20)][i % 3], ra = r(0...[0, 40, 1 << 16][i % 3]), rb = r(0...[0, 5, 1 << 18][(i / 3) % 3])
            let ea = r(0...5), eb = r(0...[0, 2, 100][(i / 9) % 3])
            let c = need + ra + rb + ea + eb
            let p = P64(r(-scale...scale), r(-scale...scale))
            var q = p &+ P64(r(-scale...scale), r(-scale...scale))
            var s: P64, t: P64
            switch i % 6 {
            case 0:  // random
                s = P64(r(-scale...scale), r(-scale...scale)); t = s &+ P64(r(-scale...scale), r(-scale...scale))
            case 1:  // parallel along x at C + k, k in -2...64
                let d = c + r(-2...64)
                q = P64(p.x + r(0...scale), p.y)
                s = P64(p.x + r(-scale...scale), p.y + d); t = P64(s.x + r(0...scale), p.y + d)
            case 2:  // end to end along (3, 4) at 5 m, m around C / 5
                let m = (c + r(-2...64)) / 5
                s = q &+ P64(3 * m, 4 * m); t = s &+ P64(r(-scale...scale), r(-scale...scale))
            case 3:  // a crossing X through the midpoint of p q
                let mid = P64((p.x + q.x) / 2, (p.y + q.y) / 2), v = P64(-(q.y - p.y), q.x - p.x)
                s = mid &- v; t = mid &+ v
            case 4:  // a point segment (a round pad or via) near the line p q
                let d = c + r(-2...64)
                s = P64(p.x, p.y + d); t = s
            default:  // diagonal parallel at a perpendicular offset (3, -4) k
                let k = (c + r(-2...64)) / 5
                s = p &+ P64(3 * k + 1, -4 * k); t = q &+ P64(3 * k, -4 * k)
            }
            let points = [p, q, s, t]
            guard points.allSatisfy({ abs($0.x) <= limit && abs($0.y) <= limit }), c <= Int64(Int32.max) else { continue }
            let e = SIMD4<Int32>(Int32(p.x), Int32(p.y), Int32(q.x), Int32(q.y)), f = SIMD4<Int32>(Int32(s.x), Int32(s.y), Int32(t.x), Int32(t.y))
            guard SoftNarrowPhase.clear(e, f, c: Int32(c)) else { continue }
            certified += 1
            let kernel = relation(Shape(.segment(p, q), radius: ra, error: ea), Shape(.segment(s, t), radius: rb, error: eb), need: need)
            if kernel != .clear, wrong.count < 10 { wrong.append("\(i): \(e) \(f) C \(c): \(kernel)") }
        }
        #expect(wrong.isEmpty, "\(wrong)")
        #expect(certified > total / 4, "\(certified) of \(total) certified")
        print("narrow phase edge rule: \(certified) of \(total) pairs certified")
    }
}
