import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@testable import AltiumFormats
@testable import SwiftiumDerived

/// DF-72: a region record that also saves its outline as text keys follows a move, quarter turn or mirror
/// (`PcbRecordCodec.textOutlineCarried`), in the PcbDoc writer (Regions6 and its twin) and the PcbLib writer alike.
@Suite struct RegionTextOutlineTests {
    private static let zero = " 0.00000000000000E+0000"
    private func le(_ v: Int, _ n: Int = 4) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private func f64(_ v: Int64) -> [UInt8] { le(Int(truncatingIfNeeded: Double(v).bitPattern), 8) }
    /// property block (5.3.4) for text vertices (x, y, arc (cx, cy, sa, ea)?) in ticks; R 100 mil.
    private func keys(_ v: [(Int64, Int64, (Int64, Int64, String, String)?)]) -> String {
        "V7_LAYER=MULTILAYER|NAME= |KIND=0|SUBPOLYINDEX=-1|UNIONINDEX=0|ARCRESOLUTION=0.5mil|ISSHAPEBASED=TRUE|CAVITYHEIGHT=0mil|MAINCONTOURVERTEXCOUNT=\(v.count)"
            + v.enumerated().map { i, v in
                let arc = v.2
                return "|KIND\(i)=\(arc == nil ? 0 : 1)|VX\(i)=\(coordinateText(v.0))|VY\(i)=\(coordinateText(v.1))|CX\(i)=\(coordinateText(arc?.0 ?? 0))|CY\(i)=\(coordinateText(arc?.1 ?? 0))"
                    + "|SA\(i)=\(arc?.2 ?? Self.zero)|EA\(i)=\(arc?.3 ?? Self.zero)|R\(i)=\(arc == nil ? "0mil" : "100mil")"
            }.joined()
    }
    /// A Multi-Layer footprint region record (5.3.4 header, no holes): `props`, then `ring` as plain doubles.
    private func record(_ props: String, _ ring: [ContourPoint]) -> Data {
        let p = [74] + le(0x0C, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(-1) + [0] + le(0, 2) + [0, 0]
            + le(props.utf8.count + 1) + Array(props.utf8) + [0] + le(ring.count) + ring.flatMap { f64($0.x.whole) + f64($0.y.whole) }
        return Data([11] + le(p.count) + p)
    }
    private func text(_ record: Data) -> String {
        let p = Int(record[23]) | Int(record[24]) << 8 | Int(record[25]) << 16 | Int(record[26]) << 24
        return String(decoding: record[27..<27 + p - 1], as: UTF8.self)
    }
    private func pt(_ x: Int64, _ y: Int64) -> ContourPoint { ContourPoint(x: x, y: y) }

    /// Specimen A (drawn) carried by Altium's composed transform (rotate +90 then mirror x, plus t: x' = y + tx, y' = x + ty) gives
    /// specimen B's text contour exactly, every other key and the binary as they were, the record length equal; the written binary
    /// (the exact transform of A's floored chain) is within a tick of the chain regenerated from B's text. A turn alone adds 90
    /// to SA and EA; a reshaped outline and a text outline differing from its binary are refused.
    @Test func nlx01TextContourFollowsTheTransform() throws {
        let (cx, cy, r): (Int64, Int64, Double) = (1_984_252, -1_952_756, 1_000_000)
        let corners = [pt(984_252, 984_252), pt(4_921_260, 984_252), pt(4_921_260, -2_952_756), pt(1_984_252, -2_952_756)]
        let reach = r / cos(5.625 * .pi / 180)
        let chain = (0..<8).map { j in
            let a = (270 - 5.625 - 11.25 * Double(j)) * .pi / 180
            return pt(Int64((Double(cx) + reach * cos(a)).rounded(.down)), Int64((Double(cy) + reach * sin(a)).rounded(.down)))
        }
        let end = pt(984_252, -1_952_756)
        let ringA = corners + chain + [end, end]
        let arc = (cx, cy, " 1.80000000000000E+0002", " 2.70000000000000E+0002")
        let a = record(keys([(984_252, 984_252, nil), (4_921_260, 984_252, nil), (4_921_260, -2_952_756, nil), (1_984_252, -2_952_756, arc), (984_252, -1_952_756, nil)]), ringA)
        let (tx, ty): (Int64, Int64) = (3_937_008, -2_952_756)
        let ringB = ringA.map { pt($0.y.whole + tx, $0.x.whole + ty) }
        let b = try PcbRecordCodec.textOutlineCarried(a, to: ringB)
        #expect(text(b) == keys([(4_921_260, -1_968_504, nil), (4_921_260, 1_968_504, nil), (984_252, 1_968_504, nil),
                                 (984_252, -968_504, (1_984_252, -968_504, " 1.80000000000000E+0002", " 2.70000000000000E+0002")), (1_984_252, -1_968_504, nil)]))
        #expect(b.count == a.count && Int(b[1]) | Int(b[2]) << 8 == b.count - 5)
        #expect(b.suffix(4 + 16 * 14) == a.suffix(4 + 16 * 14))
        // B's arc vertex (V3 at 180 degrees, CCW to V4 at 270) regenerates a chain within a tick of the carried binary.
        let v3 = ShapeVertex(x: 984_252, y: -968_504, isArc: true, centerX: 1_984_252, centerY: -968_504, radius: 1_000_000, startAngle: 180, endAngle: 270)
        let regenerated = Board.tangentChain(v3, to: ShapeVertex(x: 1_984_252, y: -1_968_504))
        #expect(regenerated.count == 9 && ringB[3] == regenerated[0] && ringB[12] == pt(1_984_252, -1_968_504) && ringB[13] == ringB[12])
        for (p, q) in zip(ringB[3...11], regenerated) { #expect(abs(p.x.whole - q.x.whole) <= 1 && abs(p.y.whole - q.y.whole) <= 1, "\(p) \(q)") }
        // A quarter turn alone: SA and EA plus 90, in [0, 360).
        let turned = try PcbRecordCodec.textOutlineCarried(a, to: ringA.map { pt(-$0.y.whole, $0.x.whole) })
        #expect(text(turned).contains("|SA3= 2.70000000000000E+0002|EA3= 0.00000000000000E+0000|R3=100mil"))
        var reshaped = ringB
        reshaped[1] = pt(reshaped[1].x.whole + 1, reshaped[1].y.whole)
        #expect(throws: PcbWriteError.unsupported(PcbRecordCodec.textOutlineEditRefusal)) { try PcbRecordCodec.textOutlineCarried(a, to: reshaped) }
        let differing = record(text(a).replacingOccurrences(of: "VX0=98.4252mil", with: "VX0=98.4253mil"), ringA)
        #expect(throws: PcbWriteError.unsupported(PcbRecordCodec.textOutlineRefusal)) { try PcbRecordCodec.textOutlineCarried(differing, to: ringB) }
        #expect(try PcbRecordCodec.textOutlineCarried(differing, to: ringA) == differing)
    }

    /// `PcbPrimitiveFixture.regions(textOutline:)` region 8 (a 100 mil square at y 16000 mil with its text contour, in Regions6 and
    /// ShapeBasedRegions6) turned a quarter and moved saves through the preserving writer with both records' text keys carried,
    /// every other key unchanged; reopened, turned and moved back, it saves both streams byte-equal to the opened ones. Without its
    /// vertices (the default fixture) the text differs from the outline and the move is refused.
    @Test func turnedTextOutlineRegionSavesAndTurnsBack() async throws {
        let data = PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(textOutline: true), headers: true)
        let opened = try await PcbDocument(data: data)
        #expect(opened.regionRecordRefusal(8, outlines: false) == nil)
        #expect(opened.regionRecordRefusal(8) == "It also saves its outline as text, kept as stored")
        let ref = PrimitiveRef(.regions, 8)
        func turned(_ d: PcbDocument, _ k: Int, by dx: Int64, _ dy: Int64) throws -> PcbDocument {
            var d = d
            let row = BoardDelta.moved(BoardDelta.turned(try #require(BoardDelta.row(ref, in: d.board)), k, about: SchematicPoint(x: 0, y: 0)), by: dx, dy)
            d.board = try BoardDelta(changed: [ref: row]).applied(to: d.board).board
            return d
        }
        func records(_ d: PcbDocument) throws -> [Data] {
            let b = d.board
            return try [b.regions.source(of: RegionID(b.document, 8)!), b.shapeBasedRegions.source(of: ShapeBasedRegionID(b.document, 8)!)].map { src in
                let src = try #require(src), s = d.source.streams[Int(src.stream)].bytes
                return Data(s[s.startIndex + src.range.lowerBound..<s.startIndex + src.range.upperBound])
            }
        }
        let once = try turned(opened, 1, by: 200_000_000, 0)
        let out = try once.verifiedPreservingData()
        try await once.verifySaved(out)
        let reopened = try await PcbDocument(data: out, document: opened.board.document)
        var expected = try text(records(opened)[0])
        for (key, from, to) in [("VX0", "0mil", "4000mil"), ("VY0", "16000mil", "0mil"), ("VX1", "100mil", "4000mil"), ("VY1", "16000mil", "100mil"),
                                ("VX2", "100mil", "3900mil"), ("VY2", "16100mil", "100mil"), ("VX3", "0mil", "3900mil"), ("VY3", "16100mil", "0mil")] {
            expected = expected.replacingOccurrences(of: "|\(key)=\(from)|", with: "|\(key)=\(to)|")
        }
        #expect(try records(reopened).map { text($0) } == [expected, expected])
        #expect(reopened.regionRecordRefusal(8, outlines: false) == nil)
        let back = try turned(reopened, 3, by: 0, 200_000_000)
        let restored = try back.verifiedPreservingData()
        for path in ["Regions6/Data", "ShapeBasedRegions6/Data"] {
            let a = try CompoundFile(data: data), b = try CompoundFile(data: restored)
            #expect(try b.bytes(of: #require(b.stream(path))) == a.bytes(of: #require(a.stream(path))), "\(path)")
        }
        // U5: mirrored left-right about x = 50 mil (X during a move): Regions6 and its twin save with x negated in both text keys.
        var mirrored = opened
        let row = BoardDelta.mirrored(try #require(BoardDelta.row(ref, in: opened.board)), about: SchematicPoint(x: 500_000, y: 0))
        mirrored.board = try BoardDelta(changed: [ref: row]).applied(to: opened.board).board
        let flipped = try mirrored.verifiedPreservingData()
        try await mirrored.verifySaved(flipped)
        let read = try await PcbDocument(data: flipped, document: opened.board.document)
        var swapped = try text(records(opened)[0])
        for (key, from, to) in [("VX0", "0mil", "100mil"), ("VX1", "100mil", "0mil"), ("VX2", "100mil", "0mil"), ("VX3", "0mil", "100mil")] {
            swapped = swapped.replacingOccurrences(of: "|\(key)=\(from)|", with: "|\(key)=\(to)|")
        }
        #expect(try records(read).map { text($0) } == [swapped, swapped])
        let differing = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(), headers: true))
        #expect(differing.regionRecordRefusal(8, outlines: false) == PcbRecordCodec.textOutlineRefusal)
        #expect(throws: PcbWriteError.self) { try turned(differing, 1, by: 200_000_000, 0).verifiedPreservingData() }
    }
}
