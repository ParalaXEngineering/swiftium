import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

/// drc-final W2: the record a Waive saves reads back as the violation's waiver, and Unwaive finds the saved records.
@Suite struct PcbWaiverTests {
    private let mil: Int64 = 10_000, top = PcbLayer(0x0100_0001)

    private func rule(_ kind: String, _ index: Int, _ fields: [String: String]) -> PcbRules.Rule {
        var r = PcbRules.Rule(index: index, kind: kind, category: .init(kind: kind), name: kind, enabled: true, priority: 1, comment: "",
                              scope1: "All", scope2: "All", constraints: [], raw: [])
        r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
        return r
    }

    @Test func waiveRecordWaivesTheViolationAndUnwaiveFindsIt() throws {
        var board = Board()
        board.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
        let a = board.nets.append(Net(name: "A")), b = board.nets.append(Net(name: "B"))
        for (y, net) in [(Int64(0), a), (20, b)] {
            board.tracks.append(Track(header: .init(layer: top, net: net), startX: 0, startY: y * mil, endX: 100 * mil, endY: y * mil, width: 10 * mil))
        }
        // Rules6 positions 4 and 7: the record names the rule's position, not its place in the rules checked.
        let rules = [rule("Clearance", 4, ["GAP": "12mil"]), rule("Width", 7, ["MINLIMIT": "12mil", "MAXLIMIT": "20mil", "CHECKCONNECTEDCOPPER": "FALSE"])]
        func drc(_ board: Board) -> PcbDrc { PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board)) }
        let state = drc(board), open = state.reportedViolations
        #expect(open.count == 3)
        for v in open {
            let w = try #require(state.waiver(for: v, author: "Jane Doe", at: Date(timeIntervalSince1970: 0)))
            #expect(w.rule == rules[v.key.rule].index && w.author == "Jane Doe" && w.createdAt == "1970-01-01T00:00:00.000Z")
            #expect(w.objects?.allSatisfy { $0.kind == "Track" } == true && w.objects?.count == (v.key.b == nil ? 1 : 2))
            var waivedBoard = board
            waivedBoard.waivedViolations = [w]
            let waived = drc(waivedBoard)
            #expect(waived.isWaived(v) && waived.reportedViolations.count == 2 && waived.reportedWaived.count == 1)
            #expect(waived.waivers(of: v) == [w] && waived.waiver(for: v, author: "x") == nil)
            // Another violation is not waived by it.
            #expect(open.filter { $0.key != v.key }.allSatisfy { waived.waivers(of: $0).isEmpty })
        }
    }

    /// Corpus (oak-dm3370-rae, a copy in memory): an unchanged save keeps Altium's waiver stream byte-identical; Unwaive of a
    /// saved Hole Size waiver opens the violation again, Waive saves a record with Altium's rule, objects and field order (the
    /// time, author and comment are Swiftium's) and the other records keep their bytes.
    @Test func corpusDm3370UnwaiveAndWaiveAgain() async throws {
        guard let url = Corpus.files().first(where: { $0.lastPathComponent.lowercased() == "dm3370.pcbdoc" }) else { return }
        let opened = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped))
        let source = try #require(opened.source.stream("WaivedViolations/Data"))
        let unchanged = try await PcbDocument(data: try opened.preservingData())
        #expect(unchanged.source.stream("WaivedViolations/Data")?.bytes == source.bytes)
        let rule = try #require(opened.board.rules.rules.first { $0.index == 34 })
        // Hole Size reads pads and vias only: no triangulated scene, no copper graph.
        func drc(_ d: PcbDocument) -> PcbDrc { PcbDrc(d.board, scene: PCBScene(d.board, triangulates: false), rules: [rule], connectivity: false) }
        let state = drc(opened)
        let v = try #require(state.reportedWaived.first { state.waivers(of: $0).contains { $0.objects == [.init(kind: "Pad", index: 1149)] } })
        let unwaived = try opened.applying(state.waivers(of: v).map(PcbConstraintEdit.unwaive))
        #expect(unwaived.board.waivedViolations.count == opened.board.waivedViolations.count - 1)
        let reopenedState = drc(unwaived)
        let open = try #require(reopenedState.reportedViolations.first { $0.key == v.key })
        let w = try #require(reopenedState.waiver(for: open, author: "Jane Doe"))
        #expect(w.rule == 34 && w.objects == [.init(kind: "Pad", index: 1149)])
        let waived = try unwaived.applying([.waive(w)])
        #expect(drc(waived).isWaived(open))
        let saved = try await PcbDocument(data: try waived.verifiedPreservingData())
        let bytes = try #require(saved.source.stream("WaivedViolations/Data"))
        // Every Altium record but the unwaived one keeps its bytes, in order; the new one comes last.
        let old = source.records.map { Data(source.bytes[source.bytes.startIndex + $0.lowerBound..<source.bytes.startIndex + $0.upperBound]) }
        let new = bytes.records.map { Data(bytes.bytes[bytes.bytes.startIndex + $0.lowerBound..<bytes.bytes.startIndex + $0.upperBound]) }
        let gone = try #require(old.firstIndex { String(decoding: $0, as: UTF8.self).contains("PRIM1INDEX=1149|") })
        #expect(Array(new.dropLast()) == old.enumerated().filter { $0.offset != gone }.map(\.element))
        func keys(_ r: Data) -> [String] { String(decoding: r.dropFirst(4).dropLast(), as: UTF8.self).split(separator: "|").map { String($0.prefix { $0 != "=" }) } }
        #expect(keys(new.last!) == keys(old[gone]).filter { $0 != "COMMENT" })
        #expect(saved.source.stream("WaivedViolations/Data")?.headerCount == old.count)
    }
}
