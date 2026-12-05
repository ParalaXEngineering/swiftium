import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import Testing

/// Define Board Shape from Selected Objects: loop detection over selected tracks and arcs, the Board6 vertex block rewrite,
/// its save gate and the reopened outline.
@Suite struct PcbBoardShapeTests {
    /// A generated 100 x 80 mm board with 2 mm corners: its outline drawn on Mechanical 4 as 4 tracks and 4 arcs.
    func generated(saving: Bool) async throws -> PcbDocument {
        let data = try await BoardGenerator.data(.init(width: 100, height: 80, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4))
        return try await PcbDocument.$savesBoardShape.withValue(saving) { try await PcbDocument(data: data) }
    }
    func outlineRows(_ board: Board) -> [PrimitiveRef] {
        let mech4 = PcbLayer(0x0102_0004)
        return board.tracks.ids.filter { board.tracks[$0]?.header.layer == mech4 }.map { PrimitiveRef(.tracks, $0.slot) }
            + board.arcs.ids.filter { board.arcs[$0]?.header.layer == mech4 }.map { PrimitiveRef(.arcs, $0.slot) }
    }

    @Test func aClosedLoopOfTracksAndArcsBecomesTheOutline() async throws {
        let document = try await generated(saving: true), rows = outlineRows(document.board)
        #expect(rows.count == 8)
        guard case let .boardShape(vertices) = try PcbEdit.boardShape(from: rows.reversed(), in: document.board) else { Issue.record("not a board shape"); return }
        #expect(vertices.count == 9 && vertices.first?.x == vertices.last?.x && vertices.first?.y == vertices.last?.y)
        #expect(vertices.filter(\.isArc).count == 4)
        let saved = document.boardOutline()
        #expect(Set(vertices.map { [$0.x, $0.y] }) == Set(saved.map { [$0.x, $0.y] }))
    }

    @Test func anOpenLoopOrNoRowsIsRefused() async throws {
        let document = try await generated(saving: true), rows = outlineRows(document.board)
        #expect(throws: CommandError.self) { try PcbEdit.boardShape(from: Array(rows.dropFirst()), in: document.board) }
        #expect(throws: CommandError.self) { try PcbEdit.boardShape(from: [], in: document.board) }
    }

    /// A lone full circle becomes two half arcs; two selected half arcs give the same three vertices; both save as a round board.
    @Test func aRoundBoardFromOneCircleOrTwoHalfArcs() async throws {
        var board = Board()
        let r: Int64 = 100_000_000, header = PrimitiveHeader(layer: PcbLayer(0x0102_0004))
        func arc(_ start: Double, _ end: Double) -> PrimitiveRef {
            PrimitiveRef(.arcs, board.arcs.append(Arc(header: header, centerX: 0, centerY: 0, radius: r, startAngle: start, endAngle: end, width: 10_000)).slot)
        }
        let circle = arc(0, 360), halves = [arc(0, 180), arc(180, 360)]
        guard case let .boardShape(one) = try PcbEdit.boardShape(from: [circle], in: board),
              case let .boardShape(two) = try PcbEdit.boardShape(from: halves, in: board) else { Issue.record("not a board shape"); return }
        #expect(one.count == 3 && one.filter(\.isArc).count == 2 && one[0].x == r && one[1].x == -r && one[1].y == 0)
        #expect(two.map { [$0.x, $0.y] } == one.map { [$0.x, $0.y] })
        let document = try await generated(saving: true)
        let saved = try await PcbDocument(data: try PcbEdit.boardShape(one).apply(to: document).verifiedPreservingData())
        #expect(saved.boardOutline().count == 3 && saved.boardOutline().filter(\.isArc).count == 2)
    }

    @Test func theNewOutlineSavesAndReadsBack() async throws {
        let document = try await generated(saving: true), mil: Int64 = 10_000
        let corners: [(Int64, Int64)] = [(1000, 1000), (3000, 1000), (3000, 2000), (2000, 2500), (1000, 2000), (1000, 1000)]
        var shape = corners.map { ShapeVertex(x: $0.0 * mil, y: $0.1 * mil) }
        shape[2] = .init(x: 3000 * mil, y: 2000 * mil, isArc: true, centerX: 2500 * mil, centerY: 2000 * mil, radius: 500 * mil, startAngle: 0, endAngle: 90)
        let next = try PcbEdit.boardShape(shape).apply(to: document)
        #expect(next.boardOutline() == shape.map { var v = $0; if !v.isArc { v.startAngle = 0; v.endAngle = 0 }; return v })
        #expect(next.preview3DParameters().outline == next.boardOutline())
        #expect(next.boardShapeBlocker == nil)
        let reopened = try await PcbDocument(data: try next.verifiedPreservingData())
        #expect(reopened.boardOutline() == next.boardOutline())
        #expect(reopened.board.layerStack == document.board.layerStack)
        let board6 = String(decoding: try #require(reopened.source.stream("Board6/Data")).bytes, as: UTF8.self)
        #expect(board6.contains("|ORIGINX=1000mil|ORIGINY=1000mil|") && !board6.contains("|KIND6="))
        // The same outline again leaves Board6 as opened.
        let back = try PcbEdit.boardShape(document.boardOutline()).apply(to: next)
        #expect(back.constraintStreams.isEmpty)
    }

    /// DF-1254: a board opened with the default gates has its recovery snapshot (the save's bytes reopen with the new outline).
    @Test func defaultGatesGiveABoardShapeItsRecoverySnapshot() async throws {
        let data = try await BoardGenerator.data(.init(width: 100, height: 80, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4))
        let document = try await PcbDocument(data: data)
        let triangle = [(0, 0), (40_000_000, 0), (0, 30_000_000), (0, 0)].map { ShapeVertex(x: Int64($0.0), y: Int64($0.1)) }
        let next = try PcbEdit.boardShape(triangle).apply(to: document)
        let archive = PcbConstraintArchive(document: next.board.document)
        #expect(!archive.recoveryUnavailable(next))
        let reopened = try await PcbDocument(data: try await archive.savedData(next))
        #expect(reopened.boardOutline() == next.boardOutline())
    }

    @Test func theSaveWaitsForItsGate() async throws {
        let document = try await generated(saving: false)
        let triangle = [(0, 0), (40_000_000, 0), (0, 30_000_000), (0, 0)].map { ShapeVertex(x: Int64($0.0), y: Int64($0.1)) }
        let next = try PcbEdit.boardShape(triangle).apply(to: document)
        #expect(next.boardShapeBlocker == PcbDocument.boardShapeRefusal)
        #expect(throws: (any Error).self) { try next.verifiedPreservingData() }
        // Back to the opened shape: the save passes.
        let same = try PcbEdit.boardShape(document.boardOutline()).apply(to: next)
        #expect(same.boardShapeBlocker == nil)
    }
}
