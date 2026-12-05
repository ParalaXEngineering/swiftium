import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

/// C5: the shared codec gives, per kind, the bytes the two writers gave before it (plan B1): the PcbLib minimal forms (raw nil),
/// clone-and-patch of a template (raw, original the template's row) and the PcbDoc patch of a row's own record (`.preserving`).
@Suite struct PcbRecordCodecTests {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
    static func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
    static func f64(_ v: Double) -> [UInt8] { le(v.bitPattern) }
    /// The minimal payload head: legacy layer byte, flags, ten `FF` bytes.
    static func head(_ legacy: UInt8, flags: UInt16 = 0x000C) -> [UInt8] { [legacy] + le(flags) + [UInt8](repeating: 255, count: 10) }
    static func record(_ type: UInt8, _ payload: [UInt8]) -> Data { Data([type] + le(UInt32(payload.count)) + payload) }

    @Test func minimalTrackArcAndFill() throws {
        let track = Track(header: .init(layer: Self.top), startX: 10, startY: 20, endX: 30, endY: 40, width: 5)
        var payload = Self.head(1) + [10, 20, 30, 40, 5].flatMap { Self.le(Int32($0)) } + [UInt8](repeating: 0, count: 12)
        #expect(try PcbRecordCodec.track(track, original: nil, raw: nil) == Self.record(4, payload))
        #expect(payload.count == 45)
        let arc = Arc(header: .init(layer: Self.bottom, flags: 0x0008), centerX: 1, centerY: 2, radius: 3, startAngle: 0, endAngle: 90, width: 4)
        payload = Self.head(32, flags: 0x0008) + [1, 2, 3].flatMap { Self.le(Int32($0)) } + Self.f64(0) + Self.f64(90) + Self.le(Int32(4)) + [UInt8](repeating: 0, count: 11)
        #expect(try PcbRecordCodec.arc(arc, original: nil, raw: nil) == Self.record(1, payload))
        #expect(payload.count == 56)
        let fill = Fill(header: .init(layer: Self.top), x1: 5, y1: 6, x2: 7, y2: 8, rotation: 45)
        payload = Self.head(1) + [5, 6, 7, 8].flatMap { Self.le(Int32($0)) } + Self.f64(45) + [UInt8](repeating: 0, count: 9)
        #expect(try PcbRecordCodec.fill(fill, original: nil, raw: nil) == Self.record(6, payload))
        #expect(payload.count == 46)
        // Mechanical 17+ has no legacy byte of its own: the minimal form stores Mechanical 16 and the V7 layer.
        var mechanical = track; mechanical.header.layer = PcbLayer(0x0102_0011)
        let grown = try PcbRecordCodec.track(mechanical, original: nil, raw: nil)
        #expect(grown[5] == 72 && Array(grown[46..<50]) == Self.le(UInt32(0x0102_0011)))
        #expect(throws: PcbWriteError.unsupported("Track width must be positive")) { try PcbRecordCodec.track(Track(header: .init(layer: Self.top), startX: 0, startY: 0, endX: 1, endY: 1, width: 0), original: nil, raw: nil) }
    }

    @Test func minimalViaIsAltiumsCurrentBlock() throws {
        let via = Via.altiumDefault(x: 100, y: 200)
        let bytes = try PcbRecordCodec.via(via, original: nil, raw: nil)
        #expect(bytes.count == 5 + 321 && bytes[0] == 3)
        let p = Array(bytes[5...])
        #expect(Array(p[0..<13]) == Self.head(74))
        #expect(Array(p[13..<29]) == [100, 200, 500_000, 280_000].flatMap { Self.le(Int32($0)) })
        #expect(p[29] == 1 && p[30] == 32, "Top to Bottom")
        #expect(Array(p[32..<36]) == Self.le(Int32(100_000)) && p[36] == 4 && Array(p[38..<50]) == [100_000, 200_000, 200_000].flatMap { Self.le(Int32($0)) })
        #expect(Array(p[54..<58]) == Self.le(Int32(40_000)), "solder expansion from the row's mask")
        // Every per-layer land repeats the diameter; no stack entries; Multi-Layer V7 id; unset tolerances; a through drill pair.
        #expect((0..<32).allSatisfy { Array(p[75 + 4 * $0..<79 + 4 * $0]) == Self.le(Int32(500_000)) })
        #expect(Array(p[203..<207]) == Self.le(UInt32(0x0103_000F)) && Array(p[246..<250]) == Self.le(UInt32(0)) && Array(p[254..<258]) == Self.le(UInt32(42)))
        #expect(Array(p[291..<295]) == Self.le(Int32.max) && Array(p[304..<308]) == Self.le(UInt32(30)) && Array(p[308..<312]) == Self.le(UInt32(9)) && p[320] == 1)
        var noMask = via; noMask.mask = nil
        #expect(throws: PcbWriteError.unsupported("New via needs complete solder mask settings")) { try PcbRecordCodec.via(noMask, original: nil, raw: nil) }
    }

    /// A clone (raw a sibling's record, original its row) writes every typed field over the template and keeps its opaque bytes;
    /// the PcbDoc patch of a row's own record is the same patch (`.preserving`).
    @Test func clonePatchesTheTemplate() throws {
        var template = Self.head(1) + [10, 20, 30, 40, 50].flatMap { Self.le(Int32($0)) } + [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22] + Self.le(UInt32(0x0100_0001))
        template.replaceSubrange(3..<5, with: Self.le(UInt16(7)))  // net 7
        let raw = Self.record(4, template)
        let document = DocumentID()
        let original = Track(header: .init(layer: Self.top, net: NetID(document, 7)), startX: 10, startY: 20, endX: 30, endY: 40, width: 50)
        var stub = original; stub.startX = 30; stub.startY = 40; stub.endX = 130; stub.endY = 40; stub.header.net = NetID(document, 9)
        var expected = template
        expected.replaceSubrange(13..<33, with: [30, 40, 130, 40, 50].flatMap { Self.le(Int32($0)) }); expected.replaceSubrange(3..<5, with: Self.le(UInt16(9)))
        #expect(try PcbRecordCodec.track(stub, original: original, raw: raw) == Self.record(4, expected))
        #expect(try PcbRecordCodec.track(stub, original: original, raw: raw, mode: .preserving) == Self.record(4, expected))
        // A clone on another layer rewrites the layer byte and the V7 field; the opaque bytes stay.
        var moved = stub; moved.header.layer = Self.bottom
        expected[0] = 32; expected.replaceSubrange(41..<45, with: Self.le(UInt32(0x0100_FFFF)))
        #expect(try PcbRecordCodec.track(moved, original: original, raw: raw) == Self.record(4, expected))
    }

    /// Both modes let the lands follow the diameter; authoring (a new or footprint record) writes the
    /// span only when it changes, the PcbDoc patch always writes it.
    @Test func viaModesLandsFollowTheDiameter() throws {
        var payload = [UInt8](repeating: 0, count: 321)
        payload.replaceSubrange(0..<13, with: Self.head(74))
        payload.replaceSubrange(13..<29, with: [100, 200, 500_000, 280_000].flatMap { Self.le(Int32($0)) })
        payload[29] = 1; payload[30] = 32
        for i in 0..<32 { payload.replaceSubrange(75 + 4 * i..<79 + 4 * i, with: Self.le(Int32(500_000))) }
        payload.replaceSubrange(203..<207, with: Self.le(UInt32(0x0103_000F)))
        let raw = Self.record(3, payload)
        var original = Via.altiumDefault(x: 100, y: 200); original.mask = nil
        var wider = original; wider.diameter = 600_000
        let authored = try PcbRecordCodec.via(wider, original: original, raw: raw), patched = try PcbRecordCodec.via(wider, original: original, raw: raw, mode: .preserving)
        #expect(Array(authored[5 + 21..<5 + 25]) == Self.le(Int32(600_000)) && Array(patched[5 + 21..<5 + 25]) == Self.le(Int32(600_000)))
        #expect((0..<32).allSatisfy { Array(authored[5 + 75 + 4 * $0..<5 + 79 + 4 * $0]) == Self.le(Int32(600_000)) }, "lands follow in authoring")
        #expect(authored == patched, "lands follow in preserving too, nothing else differs")
        var blind = original; blind.endLayer = PcbLayer(legacy: 2)
        #expect(try PcbRecordCodec.via(blind, original: original, raw: raw)[5 + 30] == 2 && (try PcbRecordCodec.via(blind, original: original, raw: raw, mode: .preserving))[5 + 30] == 2)
        var inverted = original; inverted.startLayer = Self.bottom; inverted.endLayer = Self.top
        #expect(throws: PcbWriteError.unsupported("A via spans copper layers from its start down to its end")) { try PcbRecordCodec.via(inverted, original: original, raw: raw) }
        #expect(try PcbRecordCodec.via(inverted, original: original, raw: raw, mode: .preserving)[5 + 29] == 32, "the PcbDoc patch stores what the row says")
        // An opened row without mask fields edited to have them refuses on both paths (its record's presence, not the new row's).
        var masked = original; masked.mask = Via.altiumDefault(x: 100, y: 200).mask
        #expect(throws: PcbWriteError.unsupported("mask field presence")) { try PcbRecordCodec.via(masked, original: original, raw: raw) }
        #expect(throws: PcbWriteError.unsupported("mask field presence")) { try PcbRecordCodec.via(masked, original: original, raw: raw, mode: .preserving) }
    }

    @Test func minimalTextAndWideIndex() throws {
        var text = PcbText(header: .init(layer: Self.top), x: 1, y: 2, height: 600_000, strokeWidth: 100_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "HELLO")
        text.isDesignator = false; text.isComment = false
        let minimal = try PcbRecordCodec.minimalText(text.header)
        #expect(minimal.count == 5 + 230 + 4 + 1 && Array(minimal[5 + 115..<5 + 119]) == Self.le(Int32(-1)))
        let bytes = try PcbRecordCodec.text(text, original: nil, raw: minimal, string: "HELLO", lossy: true, wideIndex: 3)
        #expect(Array(bytes[5 + 115..<5 + 119]) == Self.le(Int32(3)) && Array(bytes[5 + 13..<5 + 25]) == [1, 2, 600_000].flatMap { Self.le(Int32($0)) })
        #expect(Array(bytes.suffix(10)) == Self.le(UInt32(6)) + [5] + Array("HELLO".utf8), "the 8-bit copy in block 1")
        let lossy = try PcbRecordCodec.text(text, original: nil, raw: minimal, string: "H\u{1F600}", lossy: true, wideIndex: 4)
        #expect(Array(lossy.suffix(7)) == Self.le(UInt32(3)) + [2] + Array("H?".utf8))
        #expect(throws: PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal)) { try PcbRecordCodec.text(text, original: text, raw: minimal, string: "H\u{1F600}", mode: .preserving) }
        var tall = text; tall.height = 0
        // B1929: Altium stores height 0 (DM3370 J1): it encodes; a negative height still refuses.
        #expect(Array(try PcbRecordCodec.text(tall, original: nil, raw: minimal, string: nil)[5 + 21..<5 + 25]) == Self.le(Int32(0)))
        tall.height = -1
        #expect(throws: PcbWriteError.unsupported("Text kind/font/size unsupported")) { try PcbRecordCodec.text(tall, original: nil, raw: minimal, string: nil) }
    }

    @Test func minimalRegionAndItsPatch() throws {
        var board = Board()
        let outline = board.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 100, y: 0), ContourPoint(x: 100, y: 100)])
        let region = Region(header: .init(layer: Self.top), kind: 1, contours: outline)
        let points = [board.contours[outline.lowerBound]]
        let bytes = try PcbRecordCodec.region(region, original: nil, raw: nil, outline: points[0], holes: [])
        #expect(bytes[0] == 11 && Array(bytes[5..<18]) == Self.head(1) && Array(bytes[5 + 14..<5 + 16]) == Self.le(UInt16(0)))
        let properties = Int(UInt32(bytes[5 + 18]) | UInt32(bytes[5 + 19]) << 8 | UInt32(bytes[5 + 20]) << 16 | UInt32(bytes[5 + 21]) << 24)
        let text = String(decoding: bytes[5 + 22..<5 + 22 + properties], as: UTF8.self)
        #expect(text.contains("|KIND=1") && text.contains("|V7_LAYER=TOP"), "\(text)")
        let vertices = 5 + 22 + properties
        #expect(Array(bytes[vertices..<vertices + 4]) == Self.le(UInt32(3)) && Array(bytes[vertices + 4..<vertices + 20]) == Self.f64(0) + Self.f64(0))
        #expect(bytes.count == vertices + 4 + 3 * 16)
        // The PcbDoc patch of that record: a moved outline rewrites the points in place.
        let moved = board.contours.append(outline: [ContourPoint(x: 0, y: 5), ContourPoint(x: 100, y: 5), ContourPoint(x: 100, y: 105)])
        var row = region; row.contours = moved; row.layerByte = 1
        var stored = region; stored.layerByte = 1
        let patched = try PcbRecordCodec.region(row, original: stored, raw: bytes, outline: board.contours[moved.lowerBound], holes: [], mode: .preserving)
        #expect(patched.count == bytes.count && Array(patched[vertices + 12..<vertices + 20]) == Self.f64(5) && Array(patched[..<vertices]) == Array(bytes[..<vertices]))
    }

    /// The shape twin of a new region (batch C): the 22-byte minimal form with `KIND` and `V7_LAYER`, N then the N + 1 stored
    /// 37-byte vertices; a clone of it keeps the template's prefix and writes its own vertices and holes (hole count @14).
    @Test func shapeRegionMinimalAndClone() throws {
        let vertices = [ShapeVertex(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 0)]
        let row = ShapeBasedRegion(header: .init(layer: Self.top), kind: 0, outline: 0, holes: 0..<0)
        let bytes = try PcbRecordCodec.shapeRegion(row, original: nil, raw: nil, outline: vertices[...], holes: [])
        let properties = Int(UInt32(bytes[5 + 18]) | UInt32(bytes[5 + 19]) << 8 | UInt32(bytes[5 + 20]) << 16 | UInt32(bytes[5 + 21]) << 24)
        let at = 5 + 22 + properties
        #expect(bytes[0] == 11 && Array(bytes[5..<18]) == Self.head(1) && String(decoding: bytes[5 + 22..<at], as: UTF8.self).contains("|V7_LAYER=TOP"))
        #expect(Array(bytes[at..<at + 4]) == Self.le(UInt32(3)) && bytes.count == at + 4 + 4 * 37 && Array(bytes[at + 4 + 37 + 1..<at + 4 + 37 + 5]) == Self.le(Int32(100)))
        var template = row; template.layerByte = 1
        let hole = [ContourPoint(x: 10, y: 10), ContourPoint(x: 20, y: 10), ContourPoint(x: 20, y: 20)]
        var moved = vertices; moved[1].x = 200
        let clone = try PcbRecordCodec.shapeRegion(template, original: template, raw: bytes, outline: moved[...], holes: [hole[...]])
        let kept: [UInt8] = Array(bytes[5..<(5 + 14)]), length: [UInt8] = Self.le(UInt32(clone.count - 5))
        #expect(clone[0] == 11 && Array(clone[1..<5]) == length && Array(clone[5..<(5 + 14)]) == kept)
        let holes: [UInt8] = Array(clone[(5 + 14)..<(5 + 16)]), x: [UInt8] = Array(clone[(at + 42)..<(at + 46)])
        #expect(holes == Self.le(UInt16(1)) && clone.count == bytes.count + 52 && x == Self.le(Int32(200)))
        #expect(throws: PcbWriteError.unsupported("Region contour requires three vertices")) { try PcbRecordCodec.shapeRegion(row, original: nil, raw: nil, outline: vertices.prefix(3), holes: []) }
    }
}
