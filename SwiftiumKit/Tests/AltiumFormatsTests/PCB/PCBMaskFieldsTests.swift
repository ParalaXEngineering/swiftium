import AltiumContainer
import Foundation
import Testing
import SwiftiumModel
@testable import AltiumFormats

@Test func maskFieldsDecodeAndEncodeIndependentOffsets() throws {
    for via in [false,true] {
        var bytes = Data(repeating:0,count:via ? 330 : 150)
        func write(_ n:Int32,_ at:Int) { var n = n.littleEndian; withUnsafeBytes(of:&n) { bytes.replaceSubrange(at..<at+4,with:$0) } }
        write(1234,via ? 54 : 90); bytes[via ? 66 : 102] = 2
        if via { write(1,246); write(9,250); bytes[267] = 1; write(5678,242) }
        else { write(-200,86); bytes[101] = 2; bytes[125] = 1; write(1234,121) }
        let decoded = try #require(bytes.withUnsafeBytes { PcbImport.maskSettings($0,via:via) })
        #expect(decoded.solder == 1234 && decoded.solderMode == 2 && decoded.fromHole == true)
        #expect(decoded.bottomSolder == (via ? 5678 : nil))
        var encoder = RecordEncoder(bytes:bytes,payload:0)
        try encoder.mask(decoded,original:decoded,via:via)
        #expect(encoder.bytes == bytes)
        var changed = decoded; changed.solder = -400; changed.fromHole = false
        try encoder.mask(changed,original:decoded,via:via)
        // A pad's @121 cache held the stored value: it follows (pcb-editing `#mask-tenting`).
        write(-400,via ? 54 : 90); bytes[via ? 267 : 125] = 0
        if !via { write(-400,121) }
        #expect(encoder.bytes == bytes)
        if !via {
            // A cache that differed stays as saved.
            var other = bytes; other.replaceSubrange(121..<125,with:[9,0,0,0])
            var e = RecordEncoder(bytes:other,payload:0)
            var moved = changed; moved.solder = 77
            try e.mask(moved,original:changed,via:false)
            #expect(e.bytes[121..<125] == Data([9,0,0,0]) && e.bytes.withUnsafeBytes { $0.le(90,Int32.self) } == 77)
        }
        let originalBytes = encoder.bytes
        var next = changed
        next.solderMode = 1
        if via { next.bottomSolder = -800; next.linked = true }
        else { next.paste = -600; next.pasteMode = 1 }
        encoder = RecordEncoder(bytes:originalBytes,payload:0)
        try encoder.mask(next,original:changed,via:via)
        bytes[via ? 66 : 102] = 1
        if via { write(-800,242); bytes[241] = 1 }
        else { write(-600,86); bytes[101] = 1 }
        #expect(encoder.bytes == bytes)
        #expect(throws:PcbWriteError.self) { try encoder.mask(nil,original:next,via:via) }
    }
}

import SwiftiumTestSupport

@Test func maskRuleImportPreservesSourceAndRefusesRuleEdits() async throws {
    let text = "|RULEKIND=SolderMaskExpansion|NAME=GND pads|PRIORITY=2|SCOPE1EXPRESSION=InNet('GND') and IsPad|SCOPE2EXPRESSION=All|ENABLED=TRUE|EXPANSION=4mil|ISTENTINGTOP=TRUE"
    let count = text.utf8.count+1
    let record = [UInt8(13),0] + (0..<4).map { UInt8(truncatingIfNeeded:count >> ($0*8)) } + Array(text.utf8) + [0]
    let bytes = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Rules6/Data",record)]).bytes)
    var document = try await PcbDocument(data:bytes)
    #expect(document.board.maskRules == [.init(paste:false,name:"GND pads",scope:"InNet('GND') and IsPad",priority:2,expansion:40_000,tentTop:true)])
    #expect(try document.preservingData() == bytes)
    document.board.maskRules[0].expansion = 50_000
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
}

/// Tenting, fabrication test points and masks (pcb-editing `#mask-tenting`): a pad's and a via's flag word, solder
/// and paste values and modes, the pad's @121 cache and the from-hole-edge bytes save, and only those bytes change; it reopens.
@Test func tentTestPointAndMaskEditsWriteOnlyTheirBytes() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(masks: true)), d = document.board.document
    var edited = document
    var pad = try #require(edited.board.pads[PadID(d, 1)!])
    pad.header.flags |= 0x20 | 0x100
    pad.mask?.solder = 50_000; pad.mask?.pasteMode = 2; pad.mask?.paste = -20_000; pad.mask?.fromHole = true
    try edited.board.pads.update(PadID(d, 1)!, to: pad)
    var via = try #require(edited.board.vias[ViaID(d, 0)!])
    via.header.flags |= 0x40 | 0x80
    via.mask?.solder = 25_000; via.mask?.bottomSolder = 5_000; via.mask?.fromHole = true
    try edited.board.vias.update(ViaID(d, 0)!, to: via)
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let reopened = try await PcbDocument(data: bytes, document: d).board
    #expect(reopened.pads[PadID(d, 1)!] == pad && reopened.vias[ViaID(d, 0)!] == via)
    let saved = try CompoundFile(data: bytes), source = document.source.container
    func stream(_ file: CompoundFile, _ path: String) throws -> Data { file.bytes(of: try #require(file.stream(path))).withUnsafeBytes { Data($0) } }
    func put(_ data: inout Data, _ value: Int, _ at: Int, _ size: Int = 4) { data.replaceSubrange(at..<at + size, with: (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    // Pad(1): the main block (sub-block 5) of the second record.
    var pads = try stream(source, "Pads6/Data")
    let record = Int(try #require(document.board.pads.source(of: PadID(d, 1)!)).start)
    var at = record + 1
    for _ in 0..<4 { at += 4 + pads.withUnsafeBytes { Int($0.le(at, UInt32.self)) } }
    at += 4
    put(&pads, 0x12C, at + 1, 2); put(&pads, 50_000, at + 90); put(&pads, 50_000, at + 121); put(&pads, -20_000, at + 86); pads[at + 101] = 2; pads[at + 125] = 1
    #expect(try stream(saved, "Pads6/Data") == pads)
    var vias = try stream(source, "Vias6/Data")
    at = Int(try #require(document.board.vias.source(of: ViaID(d, 0)!)).start) + 5
    put(&vias, 0xCC, at + 1, 2); put(&vias, 25_000, at + 54); put(&vias, 5_000, at + 242); vias[at + 258] = 1
    #expect(try stream(saved, "Vias6/Data") == vias)
}
