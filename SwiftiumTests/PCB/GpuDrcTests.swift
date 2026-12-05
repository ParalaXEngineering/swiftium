import Foundation
import Synchronization
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import Testing

/// GPU DRC through the app host (pcb-drc.md, GPU DRC item 6): on the iPad simulator Metal runs on the host GPU. The phase is
/// passed to `PcbDrc` explicitly; the process-wide `PcbDrc.narrowPhase` is never set here.
@Suite struct GpuDrcTests {
    private static let mil: Int64 = 10_000
    private static let top = PcbLayer(0x0100_0001)

    /// The Metal phase, counting the pairs it was sent and certified.
    private final class Counter: PcbNarrowPhase {
        let metal: MetalNarrowPhase
        let seen = Mutex((sent: 0, certified: 0))
        init(_ metal: MetalNarrowPhase) { self.metal = metal }
        func certify(_ batch: PcbNarrowBatch) -> [UInt8]? {
            let answers = metal.certify(batch)
            seen.withLock { $0.sent += batch.pairCount; $0.certified += answers?.count(where: { $0 == 0 }) ?? 0 }
            return answers
        }
    }

    /// 60 rows of 100 diagonal 10 mil tracks, nets alternating: neighbours' boxes overlap (5,940 pending pairs of next
    /// neighbours alone, above `PcbDrc.narrowPhaseMinimum`) while the copper is 11.2 mil apart, clear of the 10 mil rule;
    /// every 7th gap is at the rule (20 mil between centre lines), every 11th 2.3 mil below it (violations).
    private static func board() -> Board {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
        for row in 0..<60 {
            var x: Int64 = 0
            for i in 0..<100 {
                x += i % 11 == 0 ? 25 * mil : i % 7 == 0 ? 282_843 : 30 * mil
                let y = Int64(row) * 200 * mil
                board.tracks.append(Track(header: .init(layer: top, net: i % 2 == 0 ? a : b), startX: x, startY: y, endX: x + 100 * mil, endY: y + 100 * mil, width: 10 * mil))
            }
        }
        return board
    }

    private static func rule() -> PcbRules.Rule {
        var r = PcbRules.Rule(index: 1, kind: "Clearance", category: .init(kind: "Clearance"), name: "Clr", enabled: true, priority: 1, comment: "",
                              scope1: "All", scope2: "All", constraints: [], raw: [])
        r.native = [.init(key: "GAP", value: "10mil", type: .text)]
        return r
    }

    @Test func metalPhaseEqualsTheCpuPass() throws {
        guard let metal = MetalNarrowPhase.make() else { try Test.cancel("No Metal device") }
        let board = Self.board(), scene = PCBScene(board), counter = Counter(metal)
        let cpu = PcbDrc(board, scene: scene, rules: [Self.rule()], narrowPhase: nil)
        let gpu = PcbDrc(board, scene: scene, rules: [Self.rule()], narrowPhase: counter)
        let seen = counter.seen.withLock { $0 }
        #expect(gpu.report(cap: .max) == cpu.report(cap: .max))
        #expect(gpu.violations == cpu.violations && !cpu.violations.isEmpty)
        #expect(seen.sent > 0 && seen.certified > 0, "\(seen.sent) sent, \(seen.certified) certified")
    }
}
