import AltiumFormats
import Foundation
import Metal
import SwiftiumGeometry
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import Testing
@testable import SwiftiumDerived
@testable import SwiftiumRender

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

private func metal() throws -> MetalNarrowPhase {
    guard let phase = MetalNarrowPhase.make() else { try Test.cancel("no Metal device") }
    return phase
}

/// Pairs where the GPU answered otherwise than the soft rule with a certificate (0 clear or 2 touching; never allowed), and
/// where it answered 1 (the CPU) against a soft certificate (allowed, more conservative).
private func differences(_ gpu: [UInt8], _ soft: [UInt8]) -> (looser: [Int], stricter: Int) {
    var looser: [Int] = [], stricter = 0
    for (i, (g, s)) in zip(gpu, soft).enumerated() where g != s { if g != 1 { looser.append(i) } else { stricter += 1 } }
    return (looser, stricter)
}

/// The graph edges of a pass with a narrow phase against the CPU pass's: the same keys and kinds, every touch point equal except
/// a not-computed one (Q2), whose two nodes must be one net or have a land with no net. Returns the not-computed count.
private func expectSameGraphEdges(_ cpu: PcbConnectivity, _ phase: PcbConnectivity, _ label: String) -> Int {
    #expect(Set(cpu.edges.keys) == Set(phase.edges.keys) && cpu.adjacency == phase.adjacency, "\(label): graph edge keys")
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
    #expect(wrong.isEmpty, "\(label): graph edges \(wrong.prefix(10))")
    return notComputed
}

/// The Metal phase, timing its `certify` calls (batch upload, kernel, read back) and counting the touches it certified.
private final class Timed: PcbNarrowPhase {
    let phase: MetalNarrowPhase, spent = Mutex(Duration.zero), touches = Mutex(0), clear = Mutex(0)
    init(_ phase: MetalNarrowPhase) { self.phase = phase }
    func certify(_ batch: PcbNarrowBatch) -> [UInt8]? {
        var answers: [UInt8]?
        let time = ContinuousClock().measure { answers = phase.certify(batch) }
        spent.withLock { $0 += time }
        touches.withLock { $0 += answers?.count { $0 == 2 } ?? 0 }
        clear.withLock { $0 += answers?.count { $0 == 0 } ?? 0 }
        return answers
    }
}

/// The islands as sets of nodes.
private func islands(_ c: PcbConnectivity) -> Set<Set<PcbConnectivity.Node>> {
    Set(c.members.values.map { Set($0.filter { c.infos[$0].live }.map { c.infos[$0].node }) })
}

@Suite struct MetalNarrowPhaseTests {
    /// The kernel's options and pragmas leave a * b + c two roundings, as Swift computes it: a fused multiply-add would round
    /// once and could certify an edge pair the soft rule does not.
    @Test func kernelDoesNotContract() throws {
        let phase = try metal()
        let library = try phase.device.makeLibrary(source: MetalNarrowPhase.prelude + """
            kernel void probe(device float *x [[buffer(0)]]) { x[3] = x[0] * x[1] + x[2]; }
            """, options: MetalNarrowPhase.options())
        let pipeline = try phase.device.makeComputePipelineState(function: try #require(library.makeFunction(name: "probe")))
        // (1 + 2^-12)^2 = 1 + 2^-11 + 2^-24 rounds to 1 + 2^-11 (a tie to even): two roundings give 0, a fused one 2^-24.
        let a: Float = 1 + 0x1p-12, values: [Float] = [a, a, -(1 + 0x1p-11), 7]
        let buffer = try #require(phase.device.makeBuffer(bytes: values, length: 16, options: .storageModeShared))
        let commands = try #require(phase.queue.makeCommandBuffer()), encoder = try #require(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline); encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding(); commands.commit(); commands.waitUntilCompleted()
        #expect(buffer.contents().assumingMemoryBound(to: Float.self)[3] == a * a + values[2])
        #expect(a * a + values[2] == 0)
    }

    /// The edge rule (the G2a generator: random and adversarial segment pairs, coordinates to 2^30 - 1, need 0, 1 or large,
    /// radii and errors in every band, gaps from 2 ticks inside to 64 outside C, crossings, point segments), each pair two
    /// one-edge lands: the GPU answers what `SoftNarrowPhase` answers, and every pair it certifies is `.clear` in `relation`.
    @Test func edgePairsEqualTheSoftRule() throws {
        let phase = try metal()
        var g = Seeded(state: 0x5EED)
        func r(_ range: ClosedRange<Int64>) -> Int64 { Int64.random(in: range, using: &g) }
        var batch = PcbNarrowBatch(count: 0, outline: { _ in fatalError() }, pairs: [])
        var shapes: [(Shape, Shape, Int64)] = []
        let total = 200_000, limit: Int64 = (1 << 30) - 1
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
            guard [p, q, s, t].allSatisfy({ abs($0.x) <= limit && abs($0.y) <= limit }), c <= Int64(Int32.max) else { continue }
            let land = Int32(batch.lands.count / PcbNarrowBatch.landStride)
            for (k, (u, v)) in [(p, q), (s, t)].enumerated() {
                batch.edges += [Int32(u.x), Int32(u.y), Int32(v.x), Int32(v.y)]
                batch.lands += [land + Int32(k), 1, Int32(k == 0 ? ra : rb), Int32(k == 0 ? ea : eb), 0, 0, -1, 0]
            }
            // Every other pair a certifiable touch test (Q2): answer 2 must be the kernel's overlap at the touch test's need 1.
            batch.pairs += [land, land + 1, Int32(c), i % 2 == 0 ? PcbNarrowBatch.touchTest | PcbNarrowBatch.touchCertifiable : 0]
            shapes.append((Shape(.segment(p, q), radius: ra, error: ea), Shape(.segment(s, t), radius: rb, error: eb), need))
        }
        batch.filled = [UInt32](repeating: 0, count: batch.edges.count / 128 + 1)
        let soft = try #require(SoftNarrowPhase().certify(batch)), gpu = try #require(phase.certify(batch))
        let (looser, stricter) = differences(gpu, soft)
        var wrong: [String] = []
        for i in gpu.indices where gpu[i] != 1 {
            let (a, b, need) = shapes[i]
            if gpu[i] == 0, relation(a, b, need: need) != .clear, wrong.count < 10 { wrong.append("\(i): C \(batch.pairs[4 * i + 2])") }
            if gpu[i] == 2, batch.pairs[4 * i + 3] & PcbNarrowBatch.touchCertifiable == 0 || relation(a, b, need: 1) != .overlap, wrong.count < 10 { wrong.append("\(i): touch") }
        }
        let certified = gpu.count { $0 == 0 }, touches = gpu.count { $0 == 2 }
        print("metal narrow phase edge rule: \(gpu.count) pairs, \(certified) certified clear, \(touches) certified touches, \(looser.count) looser and \(stricter) stricter than soft")
        #expect(looser.isEmpty && stricter == 0, "looser \(looser.prefix(10)), stricter \(stricter)")
        #expect(wrong.isEmpty, "\(wrong)")
        #expect(certified > gpu.count / 4 && touches > 0)
    }

    /// Lands through `PcbNarrowBatch`'s own builder: random filled rings from 3 to 400 edges (edge trees above 64), rings inside
    /// rings (probes inside), strokes with radii, clustered so pairs overlap, touch, nest and clear by little: the GPU answers
    /// what `SoftNarrowPhase` answers, pair for pair.
    @Test func landPairsEqualTheSoftRule() throws {
        let phase = try metal()
        var g = Seeded(state: 0xD12C)
        func r(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &g).rounded() }
        var outlines: [PcbRuleCheck.Outline] = []
        for i in 0..<400 {
            let cx = r(0...4_000_000), cy = r(0...4_000_000)
            if i % 4 == 3 {
                let points = (0...Int(r(1...4))).map { _ in ScenePoint(x: cx + r(-300_000...300_000), y: cy + r(-300_000...300_000)) }
                outlines.append(.init(stroke: points, radius: r(0...20_000)))
                continue
            }
            let n = [3, 8, 40, 65, 120, 400][i % 6], size = r(20_000...600_000)
            func ring(_ scale: Double) -> [ScenePoint] {
                (0..<n).map { k in
                    let t = Double(k) * 2 * .pi / Double(n), rho = scale * (0.6 + 0.4 * Double.random(in: 0...1, using: &g))
                    return ScenePoint(x: (cx + rho * cos(t)).rounded(), y: (cy + rho * sin(t)).rounded())
                }
            }
            outlines.append(.init(area: [ring(size)], radius: 0))
            if i % 5 == 0 { outlines.append(.init(area: [ring(size / 8)], radius: 0)) }  // nested: its probe lies inside
        }
        var pending: [(a: Int, b: Int, limit: Double, flags: Int32)] = []
        for a in outlines.indices {
            for b in (a + 1)..<outlines.count {
                let x = outlines[a].bounds, y = outlines[b].bounds
                let gap = max(y.minX - x.maxX, x.minX - y.maxX, y.minY - x.maxY, x.minY - y.maxY)
                guard gap < 200_000 else { continue }
                // A third are touch tests (need 1, as `touch` sends them), two thirds of those certifiable (Q2).
                let touch = (a + b) % 3 == 0, flags = touch ? PcbNarrowBatch.touchTest | ((a + b) % 2 == 0 ? PcbNarrowBatch.touchCertifiable : 0) : 0
                pending.append((a, b, PcbRuleCheck.tolerance + (touch ? 1 : [0, 1, 5_000, 100_000][(a + b) % 4]), flags))
            }
        }
        let batch = PcbNarrowBatch(count: outlines.count, outline: { outlines[$0] }, pairs: pending)
        let soft = try #require(SoftNarrowPhase().certify(batch)), gpu = try #require(phase.certify(batch))
        let (looser, stricter) = differences(gpu, soft)
        // Every certified touch is a contact on the CPU's own terms: a Double probe in the other's Double filled area, or a tick
        // edge pair the kernel calls `.overlap` (both make `gap` answer 0).
        var wrong: [Int] = []
        for i in gpu.indices where gpu[i] == 2 {
            let (a, b) = (pending[i].a, pending[i].b), A = outlines[a], B = outlines[b]
            func shape(_ o: PcbRuleCheck.Outline, _ k: Int) -> Shape { Shape(.segment(o.ticks[k].0, o.ticks[k].1), radius: o.tickRadius, error: o.tickError) }
            func near(_ k: Int, _ m: Int) -> Bool {
                let (p, q) = A.ticks[k], (s, t) = B.ticks[m]
                return max(min(s.x, t.x) - max(p.x, q.x), min(p.x, q.x) - max(s.x, t.x), min(s.y, t.y) - max(p.y, q.y), min(p.y, q.y) - max(s.y, t.y)) <= A.tickRadius + B.tickRadius
            }
            let contact = B.probes.contains(where: A.covers) || A.probes.contains(where: B.covers)
                || A.ticks.indices.contains { k in B.ticks.indices.contains { m in near(k, m) && relation(shape(A, k), shape(B, m), need: 1) == .overlap } }
            if pending[i].flags & PcbNarrowBatch.touchCertifiable == 0 || !contact { wrong.append(i) }
        }
        let certified = gpu.count { $0 == 0 }, touches = gpu.count { $0 == 2 }, trees = batch.trees.count / 4
        print("metal narrow phase lands: \(gpu.count) pairs, \(trees) edge trees, \(certified) certified clear, \(touches) certified touches, \(looser.count) looser and \(stricter) stricter than soft")
        #expect(looser.isEmpty && stricter == 0, "looser \(looser.prefix(10)), stricter \(stricter)")
        #expect(wrong.isEmpty, "certified touches without contact: \(wrong.prefix(10))")
        #expect(certified > gpu.count / 10 && certified + touches < gpu.count && touches > 0 && trees > 0)
    }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// Corpus boards: `PcbDrc` with the Metal phase equals the CPU pass (report, violations and order, graph edges with touch
    /// points, islands, shorts, broken nets). Prints pairs sent, certified, back on the CPU and both times. Corpus-gated.
    @Test(.timeLimit(.minutes(20))) func corpusEqualsTheCpuPass() async throws {
        let phase = try metal()
        try await HeavyTestGate.run { try await corpus(phase) }
    }

    private func corpus(_ phase: MetalNarrowPhase) async throws {
        let boards = ["limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc", "oak-dm3370-rae/design/PCB/DM3370.PcbDoc", "urukul/design/PCB/Urukul.PcbDoc",
                      "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc"].map { Corpus.root.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !boards.isEmpty else { try Test.cancel("no DRC corpus board under \(Corpus.root.path)") }
        let clock = ContinuousClock()
        for url in boards {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && ["Clearance", "Width", "ShortCircuit", "UnRoutedNet"].contains($0.kind) }
            let scene = PCBScene(board), name = url.lastPathComponent
            var cpu: PcbDrc!, gpu: PcbDrc!
            let cpuTime = clock.measure { cpu = PcbDrc(board, scene: scene, rules: rules, narrowPhase: nil) }
            WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }
            let timed = Timed(phase)
            let gpuTime = clock.measure { gpu = PcbDrc(board, scene: scene, rules: rules, narrowPhase: timed) }
            let sent = WorkCount.count(.gpuPairs, board.document), fallback = WorkCount.count(.gpuFallback, board.document)
            #expect(cpu.report(cap: .max) == gpu.report(cap: .max), "\(name): report")
            #expect(cpu.violations == gpu.violations && cpu.order == gpu.order, "\(name): violations")
            let notComputed = expectSameGraphEdges(cpu.connectivity, gpu.connectivity, name), touches = timed.touches.withLock { $0 }
            #expect(islands(cpu.connectivity) == islands(gpu.connectivity) && cpu.connectivity.members == gpu.connectivity.members, "\(name): islands")
            #expect(cpu.connectivity.shorts() == gpu.connectivity.shorts() && cpu.connectivity.brokenNets() == gpu.connectivity.brokenNets()
                        && cpu.connectivity.brokenRatsnest() == gpu.connectivity.brokenRatsnest(), "\(name): shorts, broken nets, ratsnest")
            let clearance = cpu.report(cap: .max).results.filter { $0.kind == "Clearance" }.reduce(0) { $0 + $1.violationCount }
            print("metal narrow phase \(name): \(sent) pairs sent, \(timed.clear.withLock { $0 }) certified clear, \(touches) certified touches, \(fallback) on the CPU; CPU pass \(cpuTime), GPU pass \(gpuTime) (certify \(timed.spent.withLock { $0 })); Clearance \(clearance)")
            #expect(sent > fallback, "\(name): nothing certified")
            #expect(notComputed == touches && (touches > 0 || !["LimeSDR-USB_1v4.PcbDoc", "DM3370.PcbDoc"].contains(name)), "\(name): \(touches) certified touches, \(notComputed) points not computed")
        }
    }
    #endif
}

#if DEBUG
/// The `pcb-drc-run-gpu` scenario of `tools/perf-baseline.json`: `pcb-drc-run` (one full `checkRules()` of the open LimeSDR-USB
/// 1v4 board) with the Metal narrow phase as the process-wide `PcbDrc.narrowPhase`, restored after. Corpus-gated; cancels
/// without a Metal device.
@Suite struct PcbDrcRunGpuWorkTests {
    @Test(.timeLimit(.minutes(8))) func drcRunGpu() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: "limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("LimeSDR board missing: \(source.path)") }
        guard let phase = MetalNarrowPhase.make() else { try Test.cancel("no Metal device") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-drc-run-gpu-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let document = await editor.current.document.board.document
        _ = try await project.pcbInfo(at: file.path)
        _ = try await project.pcbPicker(at: file.path)
        // ponytail: the process-wide provider (G2a's only Session path); the heavy gate keeps `pcb-drc-run` from running meanwhile,
        // and any other check in this window gets equal results.
        PcbDrc.narrowPhase.withLock { $0 = phase }
        defer { PcbDrc.narrowPhase.withLock { $0 = nil } }
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        let clock = ContinuousClock(), start = clock.now
        let report = await editor.checkRules()
        let elapsed = clock.now - start
        print("PERF-NOTE pcb-drc-run-gpu violations=\(report.results.reduce(0) { $0 + $1.violationCount })")
        PerfBaseline.check("pcb-drc-run-gpu", .loading, elapsed, PerfBaseline.work(document, prefix: "check."))
        await project.close()
    }
}
#endif
