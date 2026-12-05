import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// DF-1444: the readers of a board with a deleted component rely on `Table.ids` skipping dead slots; the scene builder draws no
/// object of it and the components list omits it.
@Suite struct PcbComponentRemovedReaderTests {
    /// The fixture's U1 owns Track(2), Pad(0) and Texts 0, 1, 3; U2 owns nothing.
    @Test func aDeletedComponentIsNotDrawnNorListed() async throws {
        let opened = try await PcbDocument(data: PcbPrimitiveFixture.board(headers: true, maskEntry: false)).board
        let u1 = try #require(opened.components.ids.first { opened.components[$0]?.designator == "U1" })
        let owned = BoardDelta.rows(ofComponents: [u1.slot], in: opened)
        #expect(owned.count == 5)
        let before = Set(PCBScene(opened).objects.compactMap(\.identity.pcb))
        #expect(!owned.isDisjoint(with: before), "the opened scene draws U1's rows")

        let removed = try BoardDelta.componentsRemoved([u1], in: opened).applied(to: opened.forked()).board
        let after = Set(PCBScene(removed).objects.compactMap(\.identity.pcb))
        #expect(after.isDisjoint(with: owned) && !after.isEmpty)
        #expect(removed.components.ids.compactMap { removed.components[$0]?.designator } == ["U2"])
    }
}
