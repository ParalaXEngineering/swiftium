import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// DF-1232: Delete of one component (the one owning the most rows) on the TI board (`ti-tmds62levm`) through
/// `BoardDelta.componentsRemoved` and `applied`: one scan of the tables' component columns, one removal per owned row
/// (`pcb-component-delete` in `tools/perf-baseline.json`). Corpus-gated: cancels when the board is absent.
@Suite struct PcbComponentRemovalWorkTests {
    @Test func componentDeleteWork() async throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: source, options: .alwaysMapped)).board
        // The component with the most rows (deterministic: the first of equals), found outside the timed part.
        var owned: [UInt32: Int] = [:]
        for kind in PrimitiveKind.allCases {
            let table = board.table(kind), component = table.header.component
            for s in 0..<table.slotCount where table.isLive(s) { owned[component[s], default: 0] += 1 }
        }
        let target = try #require(board.components.ids.max { owned[$0.slot, default: 0] < owned[$1.slot, default: 0] })
        let clock = ContinuousClock(), start = clock.now
        let delta = try BoardDelta.componentsRemoved([target], in: board)
        let removed = try delta.applied(to: board).board
        let elapsed = clock.now - start
        #expect(!removed.components.isLive(Int(target.slot)) && removed.components.count == board.components.count - 1)
        #expect(BoardDelta.rows(ofComponents: [target.slot], in: removed).isEmpty)
        PerfBaseline.check("pcb-component-delete", .interactive, elapsed, ["delete.rows": delta.removed.count, "delete.components": delta.removedComponents.count])
    }
}
