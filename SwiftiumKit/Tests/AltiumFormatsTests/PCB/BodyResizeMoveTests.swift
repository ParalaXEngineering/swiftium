import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// DF-1495 (pcb-editing `#movement-dependencies`): a component move whose body's `MODEL.2D.X/Y` or `MODEL.3D.ROTZ` token gets
/// longer resizes the body record (its property block and record lengths following) instead of refusing.
private let shortBody = "|MODEL.2D.X=0mil|MODEL.2D.Y=0mil|MODEL.2D.ROTATION=0.000|MODEL.3D.ROTX=0.000|MODEL.3D.ROTY=0.000|MODEL.3D.ROTZ=0|MODEL.SNAPCOUNT=0|MODEL.MODELTYPE=1"

/// The fixture with U1's body storing short tokens; `second`: a copy of that body (and of its shape twin) owned by U2, after it.
private func shortBodyBoard(second: Bool = false) async throws -> PcbDocument {
    let data = PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true, body: shortBody, headers: true)
    guard second else { return try await PcbDocument(data: data) }
    let file = try CompoundFile(data: data)
    var changes: [String: Data?] = ["ComponentBodies6/Header": Data([2, 0, 0, 0]), "ShapeBasedComponentBodies6/Header": Data([2, 0, 0, 0])]
    for path in ["ComponentBodies6/Data", "ShapeBasedComponentBodies6/Data"] {
        let bytes = Data(file.bytes(of: try #require(file.stream(path))))
        var copy = bytes
        copy[12] = 1; copy[13] = 0  // header component index (payload @7)
        changes[path] = bytes + copy
    }
    return try await PcbDocument(data: try file.rebuiltFile(changing: changes).data)
}

/// The records of body stream `path` of `data`, each checked: its block length is the record's, its property length fits.
private func bodyRecords(_ data: Data, _ path: String) throws -> [Data] {
    let file = try CompoundFile(data: data), bytes = Data(file.bytes(of: try #require(file.stream(path))))
    let walked = bytes.withUnsafeBytes { CutStream.walk($0, framing: .binary, expected: nil) }
    #expect(walked.misfit == nil && walked.records.last?.upperBound == bytes.count)
    return walked.records.map { r in
        let record = Data(bytes[r])
        let (block, props) = record.withUnsafeBytes { (Int($0.le(1, UInt32.self)), Int($0.le(23, UInt32.self))) }
        #expect(block == record.count - 5 && 27 + props <= record.count && record[27 + props - 1] == 0)
        return record
    }
}

/// The property text of a body record, without its terminator.
private func properties(_ record: Data) -> String {
    let length = record.withUnsafeBytes { Int($0.le(23, UInt32.self)) }
    return String(decoding: record[27..<27 + length - 1], as: UTF8.self)
}

/// A move with a quarter turn takes U1's model origin (0, 0) to (3012.5, 1000) mil and its ROTZ to 90: the three tokens grow, the
/// record grows with them, the save reopens as moved with the body's placement there; the record keeps every byte before its
/// properties and its other properties.
@Test func aMoveGrowsTheBodyRecordWhenItsTokensGetLonger() async throws {
    let document = try await shortBodyBoard(), u1 = ComponentID(document.board.document, 0)!
    let moved = try MoveComponent(component: u1, deltaX: 125_000, deltaY: 0, degrees: 90).apply(to: document)
    #expect(try moved.checkWritable())
    #expect(moved.preview3DParameters().bodies[0]?.placement.map { [$0.xTicks, $0.yTicks] } == [30_125_000, 10_000_000])
    let saved = try moved.preservingData()
    let reopened = try await PcbDocument(data: saved, document: document.board.document)
    #expect(PcbDocument.samePrimitives(reopened.board, moved.board) && reopened.board.components[u1] == moved.board.components[u1])
    #expect(reopened.preview3DParameters().bodies[0]?.placement.map { [$0.xTicks, $0.yTicks] } == [30_125_000, 10_000_000])
    let expected = shortBody.replacingOccurrences(of: "X=0mil|MODEL.2D.Y=0mil", with: "X=3012.5mil|MODEL.2D.Y=1000mil").replacingOccurrences(of: "ROTZ=0|", with: "ROTZ=90|")
    let opened = try bodyRecords(PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), clean: true, owned: true, body: shortBody, headers: true), "ComponentBodies6/Data")
    for path in ["ComponentBodies6/Data", "ShapeBasedComponentBodies6/Data"] {
        let record = try #require(try bodyRecords(saved, path).first)
        #expect(properties(record) == expected, "\(path)")
        if path == "ComponentBodies6/Data" { #expect(record[0..<1] == opened[0][0..<1] && record[5..<23] == opened[0][5..<23] && record.count == opened[0].count + 9) }
    }
}

/// Two moves of U1 in one version, the second growing the already grown token again, then U2's move of the body after U1's
/// (its record shifted by U1's growth): one save writes both bodies where they were moved, every other body byte as opened.
@Test func movesAfterAGrownBodyRecordFindTheShiftedRecords() async throws {
    let document = try await shortBodyBoard(second: true), d = document.board.document
    let u1 = ComponentID(d, 0)!, u2 = ComponentID(d, 1)!
    var moved = try MoveComponent(component: u1, deltaX: 125_000, deltaY: 0).apply(to: document)
    moved = try MoveComponent(component: u1, deltaX: 10_000_000, deltaY: 0).apply(to: moved)
    var row = try #require(moved.board.components[u2])
    row.locked = false
    try moved.board.components.update(u2, to: row)
    moved = try MoveComponent(component: u2, deltaX: -2_000_000, deltaY: 0).apply(to: moved)
    let bodies = moved.preview3DParameters().bodies
    #expect(bodies[0]?.placement.map { [$0.xTicks, $0.yTicks] } == [10_125_000, 0] && bodies[1]?.placement.map { [$0.xTicks, $0.yTicks] } == [-2_000_000, 0])
    let saved = try moved.preservingData()
    let reopened = try await PcbDocument(data: saved, document: d)
    #expect(PcbDocument.samePrimitives(reopened.board, moved.board))
    let again = reopened.preview3DParameters().bodies
    #expect(again[0]?.placement?.xTicks == 10_125_000 && again[1]?.placement?.xTicks == -2_000_000)
    for path in ["ComponentBodies6/Data", "ShapeBasedComponentBodies6/Data"] {
        let records = try bodyRecords(saved, path)
        #expect(records.count == 2)
        #expect(properties(records[0]) == shortBody.replacingOccurrences(of: "X=0mil", with: "X=1012.5mil"), "\(path)")
        #expect(properties(records[1]) == shortBody.replacingOccurrences(of: "X=0mil", with: "X=-200mil"), "\(path)")
    }
}

/// The corpus case (DF-1495 probe 2026-11-20): azure MT3620's C1 (X=9998.8307mil, its body's MODEL.2D.X the same) moved 10 mil
/// right saves (both tokens grow to 10008.8307mil), reopens as moved, its bodies' model origins 10 mil further right.
@Test func azureC1MovesWithItsGrowingBodyTokens() async throws {
    guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
    let url = Corpus.root.appending(path: "azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/P-MT3620EXMSTLP-2-0.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("P-MT3620EXMSTLP-2-0.PcbDoc is not in the corpus") }
    let document = try await PcbDocument(data: try Data(contentsOf: url)), b = document.board
    let c1 = try #require(b.components.ids.first { [b.components[$0]!.designator, b.components[$0]!.sourceDesignator].contains("C1") })
    let owned = b.bodies.ids.filter { b.bodies[$0]!.header.component == c1 }.map { Int($0.slot) }
    #expect(!owned.isEmpty)
    let moved = try MoveComponent(component: c1, deltaX: 100_000, deltaY: 0).apply(to: document)
    let saved = try moved.preservingData()
    let reopened = try await PcbDocument(data: saved, document: b.document)
    #expect(PcbDocument.samePrimitives(reopened.board, moved.board) && reopened.board.components[c1] == moved.board.components[c1])
    let before = document.preview3DParameters().bodies, after = reopened.preview3DParameters().bodies
    #expect(after.count == before.count)
    for slot in owned {
        let was = try #require(before[UInt32(slot)]?.placement), now = try #require(after[UInt32(slot)]?.placement)
        #expect(now.xTicks == was.xTicks + 100_000 && now.yTicks == was.yTicks, "body \(slot)")
    }
    for (slot, body) in before where !owned.contains(Int(slot)) { #expect(after[slot]?.placement?.xTicks == body.placement?.xTicks, "body \(slot)") }
}
