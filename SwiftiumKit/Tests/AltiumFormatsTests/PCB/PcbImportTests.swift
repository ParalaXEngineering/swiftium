import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@testable import AltiumFormats

private func le(_ value: Int, _ bytes: Int = 4) -> [UInt8] {
    (0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}
private func f64(_ value: Double) -> [UInt8] { le(Int(truncatingIfNeeded: value.bitPattern), 8) }
private func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
private func binrec(_ type: UInt8, _ blocks: [UInt8]...) -> [UInt8] { [type] + blocks.flatMap { le($0.count) + $0 } }
/// Common header: layer, flags 0x000C, net, polygon, component, reserved.
private func header(layer: UInt8, net: Int = 0xFFFF, polygon: Int = 0xFFFF, component: Int = 0xFFFF) -> [UInt8] {
    [layer] + le(0x0C, 2) + le(net, 2) + le(polygon, 2) + le(component, 2) + le(-1)
}
private func utf16(_ text: String) -> [UInt8] { text.utf16.flatMap { le(Int($0), 2) } }

private func importing(_ streams: [(String, [UInt8])], document: DocumentID = DocumentID()) async throws -> PcbImport {
    await PcbImport(PcbRecordCut(try CompoundFile(data: Data(TestCFB(streams).bytes))), document: document)
}

@Test func embeddedFontsPcbImportDecodesBothFlagLayoutsAndRejectsDamagedData() async throws {
    // System-licensed font bytes are read at runtime, never stored in the repository.
    let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
    let raw = try (font as NSData).compressed(using: .zlib) as Data
    var a: UInt32 = 1, b: UInt32 = 0
    for byte in font { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
    let sum = b << 16 | a
    let compressed = [0x78, 0x9c] + Array(raw) + (0..<4).reversed().map { UInt8(truncatingIfNeeded: sum >> ($0 * 8)) }
    func record(_ style: String, flags: [UInt8], payload: [UInt8]) -> [UInt8] {
        func name(_ value: String) -> [UInt8] { let bytes = utf16(value) + [0, 0]; return le(bytes.count) + bytes }
        return name("Test face") + name("Test family") + name(style) + flags + le(payload.count) + payload
    }
    let regular = record("", flags: [1], payload: compressed)
    let bold = record("Bold", flags: [1, 0, 1], payload: compressed)
    let imported = try await importing([("EmbeddedFonts6/Header", le(2)), ("EmbeddedFonts6/Data", regular + bold)])
    #expect(imported.board.embeddedFontIssues.isEmpty)
    #expect(imported.board.embeddedFonts.count == 2)
    let faces = imported.board.embeddedFonts
    #expect(faces[0].data == font && faces[0].style.isEmpty && !faces[0].bold && !faces[0].italic)
    #expect(faces[1].bold && !faces[1].italic && faces[1].family == "Test family" && faces[1].face == "Test face")
    for bytes in [record("Regular", flags: [0, 0, 2], payload: compressed),
                  record("Regular", flags: [0, 0, 1], payload: Array(compressed.dropLast())),
                  Array(regular.dropLast())] {
        let bad = try await importing([("EmbeddedFonts6/Header", le(1)), ("EmbeddedFonts6/Data", bytes)])
        #expect(!bad.board.embeddedFontIssues.isEmpty)
        #expect(bad.board.embeddedFonts.isEmpty)
    }
    let count = try await importing([("EmbeddedFonts6/Header", le(2)), ("EmbeddedFonts6/Data", regular)])
    #expect(count.board.embeddedFontIssues.contains { $0.contains("count mismatch") })
}

@Test func coordTextIsExactTicks() {
    let cases: [(String, Int64?)] = [
        ("1594.6060mil", 15_946_060), ("10mil", 100_000), ("1.4mil", 14_000), ("-0.0001mil", -1), ("0mil", 0),
        ("0.00005mil", 1), ("-2.00004mil", -20_000), ("12.5", 125_000), (" 7MIL", 70_000), ("mil", nil), ("1x", nil),
        ("99999999999999999999mil", nil),
    ]
    for (text, ticks) in cases {
        let bytes = Array(text.utf8)
        #expect(bytes.withUnsafeBytes { $0.coord(0..<bytes.count) } == ticks, "\(text)")
    }
    let rotation = Array(" 9.00000000000000E+0001".utf8)
    #expect(rotation.withUnsafeBytes { $0.double(0..<rotation.count) } == 90)
}

@Test func layerIdsFollowTheV7Table() {
    let legacy: [(UInt8, UInt32)] = [
        (0, 0x0103_0000), (1, 0x0100_0001), (31, 0x0100_001F), (32, 0x0100_FFFF), (33, 0x0103_0006), (38, 0x0103_000B),
        (39, 0x0101_0001), (54, 0x0101_0010), (55, 0x0103_000C), (56, 0x0103_000D), (57, 0x0102_0001), (72, 0x0102_0010),
        (73, 0x0103_000E), (74, 0x0103_000F), (82, 0x0103_0017), (200, 200),
    ]
    for (id, v7) in legacy { #expect(PcbLayer(legacy: id).rawValue == v7, "legacy \(id)") }
    // The V7 field wins only where the byte cannot name the layer.
    #expect(PcbLayer(legacy: 72, v7: 0x0102_0011).rawValue == 0x0102_0011)
    #expect(PcbLayer(legacy: 1, v7: 0x0100_0020).rawValue == 0x0100_0020)
    #expect(PcbLayer(legacy: 72, v7: 0x0102_0010).rawValue == 0x0102_0010)
    #expect(PcbLayer(legacy: 32, v7: 0x0100_FFFF).rawValue == 0x0100_FFFF)
    #expect(PcbLayer(legacy: 33, v7: 0x0103_0006).rawValue == 0x0103_0006)
    #expect(PcbLayer(token: "bottom")?.rawValue == 0x0100_FFFF)
    #expect(PcbLayer(token: "MID14")?.rawValue == 0x0100_000F)
    #expect(PcbLayer(token: "PLANE2")?.rawValue == 0x0101_0002)
    #expect(PcbLayer(token: "MECHANICAL30")?.rawValue == 0x0102_001E)
    #expect(PcbLayer(token: "NOPE") == nil)
}

/// and 5.4: `%UTF8%` beats `UNICODE__` (only with `UNICODE` containing
/// `EXISTS`), which beats the plain key, whatever the key order; the first duplicate wins,
/// also for the `UNICODE` marker itself.
@Test(arguments: [
    ("|UNICODE=EXISTS|UNICODE__PATTERN=956,70|PATTERN=uF", "\u{3BC}F"),
    ("|UNICODE__PATTERN=956,70|PATTERN=uF|UNICODE=EXISTS", "\u{3BC}F"),
    ("|PATTERN=uF|UNICODE__PATTERN=956,70|UNICODE=exists", "\u{3BC}F"),
    ("|UNICODE__PATTERN=956,70|PATTERN=uF", "uF"),
    ("|PATTERN=uF|UNICODE__PATTERN=956,70|UNICODE=NONE", "uF"),
    ("|UNICODE__PATTERN=956,70|%UTF8%PATTERN=u8|UNICODE=EXISTS|PATTERN=uF", "u8"),
    ("|PATTERN=uF|UNICODE=EXISTS|%UTF8%PATTERN=u8|UNICODE__PATTERN=956,70", "u8"),
    ("|UNICODE=EXISTS|UNICODE__PATTERN=65|UNICODE__PATTERN=66|PATTERN=x", "A"),
    ("|PATTERN=a|PATTERN=b", "a"),
    ("|%UTF8%PATTERN=a|%UTF8%PATTERN=b|PATTERN=c", "a"),
    ("|UNICODE=NONE|UNICODE=EXISTS|UNICODE__PATTERN=65|PATTERN=x", "x"),
    ("|UNICODE__PATTERN=65|UNICODE=EXISTS|UNICODE=NONE|PATTERN=x", "A"),
])
func unicodeValuesWinRegardlessOfKeyOrder(_ text: String, _ expected: String) {
    let bytes = Array(text.utf8)
    let value = bytes.withUnsafeBytes { Values($0, ["PATTERN"]).string(0) }
    #expect(value == expected, "\(text)")
}

/// Hand-made records with every decoded field set, per 20 5.2-5.6, 21 5.1, 23 5.1-5.2, 22 5.3.
@Test func handMadeRecordsDecodeEveryField() async throws {
    let track = binrec(4, header(layer: 72, net: 1) + le(100) + le(-200) + le(300) + le(400) + le(50) + [UInt8](repeating: 0, count: 8) + le(0x0102_0011) + [0, 0, 0, 0])
    let arc = binrec(1, header(layer: 1, component: 0) + le(10) + le(20) + le(30) + f64(45) + f64(270) + le(5) + [UInt8](repeating: 0, count: 7))
    let via = binrec(3, header(layer: 74, net: 0) + le(7) + le(8) + le(500) + le(250) + [1, 32])
    let fill = binrec(6, header(layer: 56) + le(1) + le(2) + le(3) + le(4) + f64(30) + [0, 0, 0, 0, 0])
    var text = header(layer: 33, component: 0) + le(1000) + le(2000) + le(600) + le(1, 2) + f64(90) + [1] + le(80)
    text += [0, 1, 0, 1, 0, 0] + utf16("Arial") + [UInt8](repeating: 0, count: 64 - 10)  // @40-45, font @46
    text += [0] + le(0) + le(-1) + le(0) + le(0, 1)  // @110-114 inverted, @115 wide index -1, @119 union, @123
    text += [UInt8](repeating: 0, count: 160 - text.count) + [1]  // kind @160: TrueType
    let texts = binrec(5, text, [5] + Array("R1 ok".utf8))
    let wideText = binrec(5, header(layer: 33) + [UInt8](repeating: 0, count: 102) + le(1) + [UInt8](repeating: 0, count: 4), [1, 0x41])
    let wide = le(0) + le(2) + le(1) + le(10) + utf16("µΩ\r\n") + [0, 0]
    let components = props("|LAYER=BOTTOM|X=1594.6060mil|Y=-1mil|ROTATION= 9.00000000000000E+0001|PATTERN=SOIC8|SOURCEDESIGNATOR=U1|%UTF8%SOURCEDESIGNATOR=U\u{2081}|UNIQUEID=ABCDEFGH|SOURCEUNIQUEID=\\HEIGLWMX")
        + props("|LAYER=WHAT|X=12q|UNICODE=EXISTS|UNICODE__PATTERN=956,70|PATTERN=uF")
    let nets = props("|NAME=GND|LAYER=TOP") + props("|NAME=+3V3|NAME=other")
    let board = props("|SELECTION=FALSE|LAYER=UNKNOWN|LAYER1NAME=Top|LAYER1NEXT=39|LAYER2NAME=Mid|LAYER32NAME=Bottom\r|RECORD=Board|LAYER39NAME=GND|LAYER39NEXT=32|LAYER57NAME=Mech 1|LAYER57MECHENABLED=TRUE|LAYERV7_0LAYERID=16908305|LAYERV7_0NAME=Mech 17|LAYERV7_0MECHENABLED=TRUE|V9_CACHE_LAYER4_LAYERID=16777217|V9_CACHE_LAYER4_NAME=Top Copper")

    let document = DocumentID()
    let file = try await importing(
        [("Tracks6/Data", track + binrec(1, [0]) + track), ("Arcs6/Data", arc), ("Vias6/Data", via), ("Fills6/Data", fill),
         ("Texts6/Data", texts + wideText), ("WideStrings6/Data", wide), ("Components6/Data", components),
         ("Nets6/Data", nets), ("Board6/Data", board)],
        document: document)
    let b = file.board
    let net0 = ID<Net>(document, 0)!, net1 = ID<Net>(document, 1)!, component0 = ID<Component>(document, 0)!

    // The wrong-type record keeps its slot dead; the next track is slot 2.
    #expect(b.tracks.count == 2 && Array(b.tracks.ids).map(\.slot) == [0, 2])
    let t = try #require(b.tracks[ID(document, 0)!])
    #expect(t == Track(header: PrimitiveHeader(layer: PcbLayer(0x0102_0011), net: net1), startX: 100, startY: -200, endX: 300, endY: 400, width: 50))
    let tracksIndex = UInt32(try #require(file.cut.streams.firstIndex { $0.path == "Tracks6/Data" }))
    #expect(b.tracks.source(of: ID(document, 2)!) == SourceRecord(stream: tracksIndex, range: track.count + 6..<2 * track.count + 6))
    #expect(file.problems.map(\.reason) == [.unexpectedType(1), .badValue("LAYER"), .badValue("X")])

    #expect(b.arcs[ID(document, 0)!] == Arc(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001), component: component0), centerX: 10, centerY: 20, radius: 30, startAngle: 45, endAngle: 270, width: 5))
    #expect(b.vias[ID(document, 0)!] == Via(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F), net: net0), x: 7, y: 8, diameter: 500, holeSize: 250, startLayer: PcbLayer(0x0100_0001), endLayer: PcbLayer(0x0100_FFFF), removedLands: nil))
    #expect(b.fills[ID(document, 0)!] == Fill(header: PrimitiveHeader(layer: PcbLayer(0x0103_000D)), x1: 1, y1: 2, x2: 3, y2: 4, rotation: 30))
    #expect(b.texts[ID(document, 0)!] == PcbText(header: PrimitiveHeader(layer: PcbLayer(0x0103_0006), component: component0), x: 1000, y: 2000, height: 600, strokeWidth: 80, rotation: 90, mirrored: true, kind: 1, font: "Arial", text: "R1 ok", isDesignator: true, shortRecord: true, strokeFont: 1))
    let second = try #require(b.texts[ID(document, 1)!])
    #expect(second.text == "µΩ\r\n" && second.kind == 0 && second.font == "")

    #expect(b.components[component0] == Component(layer: PcbLayer(0x0100_FFFF), x: 15_946_060, y: -10_000, rotation: 90, designator: "R1 ok", pattern: "SOIC8", uniqueID: "ABCDEFGH", sourceUniqueID: "\\HEIGLWMX", sourceDesignator: "U\u{2081}"))
    #expect(b.components[ID(document, 1)!] == Component(layer: PcbLayer(0x0100_0001), x: 0, y: 0, rotation: 0, designator: "", pattern: "\u{3BC}F"))
    #expect(b.nets[net0]?.name == "GND" && b.nets[net1]?.name == "+3V3")

    let layers = Array(b.layers.ids).compactMap { b.layers[$0] }
    #expect(layers == [
        BoardLayer(layer: PcbLayer(0x0100_0001), name: "Top Copper", stackPosition: 0),
        BoardLayer(layer: PcbLayer(0x0100_0002), name: "Mid"),
        BoardLayer(layer: PcbLayer(0x0100_FFFF), name: "Bottom", stackPosition: 2),
        BoardLayer(layer: PcbLayer(0x0101_0001), name: "GND", stackPosition: 1),
        BoardLayer(layer: PcbLayer(0x0102_0001), name: "Mech 1", mechanicalEnabled: true),
        BoardLayer(layer: PcbLayer(0x0102_0011), name: "Mech 17", mechanicalEnabled: true),
    ])
}

/// 22 5.3.4-5.3.7: Board6 layer values that do not fit are `badValue` problems at their
/// `key=value` bytes (kept in the record), never silent defaults. Each case: the record text,
/// the problems as (located bytes, key), and the layers decoded as (V7 id, stack position).
@Test(arguments: [
    // Link values: not a number, past 82, naming a layer without a name.
    ("|LAYER1NAME=Top|LAYER1NEXT=x|LAYER32NAME=Bottom|LAYER32PREV=99|LAYER33NAME=O|LAYER33NEXT=5",
     [("LAYER1NEXT=x", "LAYER1NEXT"), ("LAYER32PREV=99", "LAYER32PREV"), ("LAYER33NEXT=5", "LAYER33NEXT")],
     [(0x0100_0001, 0), (0x0100_FFFF, nil), (0x0103_0006, nil)] as [(UInt32, Int?)]),
    // A PREV that disagrees with the chain, then a NEXT closing a cycle (Top, GND, Top).
    ("|LAYER1NAME=Top|LAYER1NEXT=39|LAYER39NAME=GND|LAYER39PREV=2|LAYER39NEXT=1|LAYER2NAME=Mid",
     [("LAYER39PREV=2", "LAYER39PREV"), ("LAYER39NEXT=1", "LAYER39NEXT")],
     [(0x0100_0001, 0), (0x0100_0002, nil), (0x0101_0001, 1)] as [(UInt32, Int?)]),
    // Malformed V7 ids (text, no layer family, past uint32), a bad V7 link, a cache id, a V7
    // row without an id (reported at its first key); the first of duplicate ids counts.
    ("|LAYERV7_0LAYERID=abc|LAYERV7_1LAYERID=99|LAYERV7_2LAYERID=4294967296|LAYERV7_3NAME=M|LAYERV7_3NEXT=-1|V9_CACHE_LAYER0_LAYERID=1x|LAYERV7_4LAYERID=16908305|LAYERV7_4LAYERID=7",
     [("LAYERV7_0LAYERID=abc", "LAYERV7_0LAYERID"), ("LAYERV7_1LAYERID=99", "LAYERV7_1LAYERID"),
      ("LAYERV7_2LAYERID=4294967296", "LAYERV7_2LAYERID"), ("LAYERV7_3NEXT=-1", "LAYERV7_3NEXT"),
      ("V9_CACHE_LAYER0_LAYERID=1x", "V9_CACHE_LAYER0_LAYERID"), ("LAYERV7_3NAME=M", "LAYERV7_3LAYERID")],
     [(0x0102_0011, nil)] as [(UInt32, Int?)]),
])
func badBoardLayerValuesAreLocatedProblems(
    _ text: String, _ expected: [(String, String)], _ layers: [(UInt32, Int?)]
) async throws {
    let file = try await importing([("Board6/Data", props(text))])
    let stream = try #require(file.cut.stream("Board6/Data"))
    #expect(file.problems.map(\.reason) == expected.map { .badValue($0.1) })
    let bytes = Array(stream.bytes)  // problem ranges index the stream from 0
    #expect(file.problems.map { String(decoding: bytes[$0.range], as: UTF8.self) } == expected.map(\.0))
    #expect(file.problems.allSatisfy { $0.path == "Board6/Data" })
    let rows = Array(file.board.layers.ids).compactMap { file.board.layers[$0] }
    #expect(rows.map(\.layer.rawValue) == layers.map(\.0) && rows.map(\.stackPosition) == layers.map(\.1))
}

/// Board6 layer names take `UNICODE__` values like `Values`: only with
/// the `UNICODE` marker, before or after the keys; then a layer named only by its
/// `UNICODE__` key is listed. Legacy, V7 and V9 cache names (cache 0 names Mid2).
@Test(arguments: [
    ("|UNICODE=EXISTS|", "", ["\u{3BC}", "\u{3BD}", "\u{3BF}", "\u{3BE}"]),
    ("|", "|UNICODE=EXISTS", ["\u{3BC}", "\u{3BD}", "\u{3BF}", "\u{3BE}"]),
    ("|", "", ["u", "o", ""]),
    ("|UNICODE=NONE|", "|UNICODE=EXISTS", ["u", "o", ""]),
])
func boardLayerNamesTakeUnicodeValues(_ before: String, _ after: String, _ names: [String]) async throws {
    let keys = "UNICODE__LAYER1NAME=956|LAYER1NAME=u|UNICODE__LAYER2NAME=957|LAYER3NAME=m|LAYERV7_0LAYERID=16908305"
        + "|UNICODE__LAYERV7_0NAME=958|V9_CACHE_LAYER0_LAYERID=16777219|UNICODE__V9_CACHE_LAYER0_NAME=959|V9_CACHE_LAYER1_LAYERID=16777219|V9_CACHE_LAYER1_NAME=o"
    let file = try await importing([("Board6/Data", props(before + keys + after))])
    let rows = Array(file.board.layers.ids).compactMap { file.board.layers[$0] }
    #expect(rows.map(\.name) == names)
    #expect(file.problems.isEmpty)
}

/// Pads with sub-block 6, regions, a body and a polygon.
@Test func handMadeShapesDecodeEveryField() async throws {
    var five = header(layer: 74, net: 0) + le(100) + le(200) + le(600) + le(500) + le(400) + le(300) + le(200) + le(100) + le(380)
    five += [2, 1, 3] + f64(90) + [1, 0, 2] + [UInt8](repeating: 0, count: 114 - 63) + le(0x0103_000F)
    var six = (0..<29).flatMap { le(1000 + $0) } + (0..<29).flatMap { le(2000 + $0) } + [UInt8](repeating: 1, count: 29)
    six += [0, 2] + le(900) + f64(45) + (0..<32).flatMap { le($0) } + (0..<32).flatMap { le(-$0) }
    six += [1] + [UInt8](repeating: 9, count: 32) + [UInt8](repeating: 25, count: 32) + [0, 1] + [UInt8](repeating: 0, count: 30)
    six += le(2) + le(15) + le(0x0180_0004) + [9] + le(600) + le(500) + [25, 0] + le(0x0100_FFFF) + [2] + le(700) + le(800) + [0, 0]
    func pad(_ name: String, _ six: [UInt8]) -> [UInt8] {
        binrec(2, [UInt8(name.utf8.count)] + Array(name.utf8), [0], Array("\u{3}|&|0".utf8), [0], five, six)
    }
    let pads = pad("A1", six) + pad("A2", []) + pad("A3", six) + pad("A4", [UInt8](repeating: 0, count: 100))

    // Region: two holes, a fractional outline point, the V7_LAYER token naming Mechanical 17.
    func plain(_ points: [(Double, Double)]) -> [UInt8] { le(points.count) + points.flatMap { f64($0.0) + f64($0.1) } }
    let outline: [(Double, Double)] = [(0, 0), (1000.25, -0.5), (1000, 1000)]
    let hole: [(Double, Double)] = [(10, 10), (20, 10.125), (20, 20)]
    func region(_ properties: String, _ outline: [UInt8], holes: [[(Double, Double)]], layer: UInt8 = 72) -> [UInt8] {
        binrec(11, header(layer: layer) + [0] + le(holes.count, 2) + [0, 0] + props(properties) + outline + holes.flatMap(plain))
    }
    let regions = region("V7_LAYER=MECHANICAL17|KIND=1", plain(outline), holes: [hole, hole])
        + region("KIND=0", plain([(1e-30, 0)]), holes: []) + region("KIND=0", le(5), holes: [])
    func vertex(_ arc: UInt8, _ x: Int, _ y: Int, _ c: Int = 0, _ sa: Double = 0, _ ea: Double = 0) -> [UInt8] {
        [arc] + le(x) + le(y) + le(c) + le(c) + le(c) + f64(sa) + f64(ea)
    }
    let shapeBased = region(
        "KIND=1|V7_LAYER=TOP", le(2) + vertex(0, 0, 0) + vertex(1, 10, 10, 5, 0, 90) + vertex(0, 0, 0), holes: [hole], layer: 1)
    let body = binrec(12, header(layer: 57, component: 0) + [0, 0, 0, 0, 0] + props("V7_LAYER=MECHANICAL1|STANDOFFHEIGHT=1mil|OVERALLHEIGHT=39.3701mil|MODELID={X}") + plain(outline))
    let polygon = props("|LAYER=MID5|NAME=86,67,67|POLYGONTYPE=Split Plane|TRACKWIDTH=8mil|SHELVED=TRUE|VX0=1mil|VY0=2mil|KIND0=0|VX1=3mil|VY1=4mil|KIND1=1|CX1=5mil|CY1=6mil|R1=7mil|SA1= 9.00000000000000E+0001|EA1= 1.80000000000000E+0002")
        + props("|LAYER=TOP|NET=3|NAME=97|HATCHSTYLE=None|VX0=1q|VY0=0")

    let document = DocumentID()
    let file = try await importing(
        [("Pads6/Data", pads), ("Regions6/Data", regions), ("ShapeBasedRegions6/Data", shapeBased),
         ("ComponentBodies6/Data", body), ("Polygons6/Data", polygon)],
        document: document)
    let b = file.board
    func id<Kind>(_ slot: UInt32) -> ID<Kind> { ID(document, slot)! }

    let header74 = PrimitiveHeader(layer: PcbLayer(0x0103_000F), net: id(0))
    #expect(b.pads[id(0)] == Pad(
        header: header74, designator: "A1", x: 100, y: 200, top: PadShape(shape: 2, sizeX: 600, sizeY: 500),
        middle: PadShape(shape: 1, sizeX: 400, sizeY: 300), bottom: PadShape(shape: 3, sizeX: 200, sizeY: 100),
        holeSize: 380, rotation: 90, plated: true, stackMode: 2, stack: 0, mask: .init(solderMode: 0, pasteMode: 0)))
    #expect(b.pads[id(1)]?.stack == nil && b.pads[id(2)]?.stack == 0 && b.pads[id(3)]?.stack == nil)
    #expect(b.padStacks == [PadStack(
        innerSizeX: (0..<29).map { 1000 + $0 }, innerSizeY: (0..<29).map { 2000 + $0 },
        innerShape: [UInt8](repeating: 1, count: 29), holeShape: 2, slotLength: 900, slotRotation: 45,
        offsetX: (0..<32).map { $0 }, offsetY: (0..<32).map { -$0 }, roundedRectangle: true,
        alternativeShape: [UInt8](repeating: 9, count: 32), cornerRadius: [UInt8](repeating: 25, count: 32),
        removed: [false, true] + [Bool](repeating: false, count: 30),
        entries: [
            PadStackEntry(layer: PcbLayer(0x0180_0004), shape: 9, sizeX: 600, sizeY: 500, cornerRadius: 25),
            PadStackEntry(layer: PcbLayer(0x0100_FFFF), shape: 2, sizeX: 700, sizeY: 800, cornerRadius: 0),
        ])])

    func points(_ list: [(Double, Double)]) -> [ContourPoint] {
        list.map { ContourPoint(x: FractionalCoord(exactly: $0.0)!, y: FractionalCoord(exactly: $0.1)!) }
    }
    let r = try #require(b.regions[id(0)])
    #expect(r.header == PrimitiveHeader(layer: PcbLayer(0x0102_0011)) && r.kind == 1 && r.contours.count == 3)
    #expect(Array(b.contours[r.contours.lowerBound]) == points(outline))
    #expect(Array(b.contours[r.contours.lowerBound + 2]) == points(hole))
    #expect(b.regions.count == 1, "the inexact and the short region skip their slots")

    let sbr = try #require(b.shapeBasedRegions[id(0)])
    #expect(sbr.header == PrimitiveHeader(layer: PcbLayer(0x0100_0001)) && sbr.kind == 1 && sbr.holes.count == 1)
    #expect(Array(b.shapeOutlines[sbr.outline]) == [
        ShapeVertex(x: 0, y: 0), ShapeVertex(x: 10, y: 10, isArc: true, centerX: 5, centerY: 5, radius: 5, startAngle: 0, endAngle: 90),
        ShapeVertex(x: 0, y: 0),
    ])
    #expect(Array(b.contours[sbr.holes.lowerBound]) == points(hole))

    let body0 = try #require(b.bodies[id(0)])
    #expect(body0.header == PrimitiveHeader(layer: PcbLayer(0x0102_0001), component: id(0)))
    #expect(body0.standoffHeight == 10_000 && body0.overallHeight == 393_701)
    #expect(Array(b.contours[body0.contours.lowerBound]) == points(outline) && body0.contours.count == 1)

    let p0 = try #require(b.polygons[id(0)])
    #expect(p0.layer == PcbLayer(0x0100_0006) && p0.net == nil && p0.name == "VCC" && p0.isSplitPlane && p0.shelved)
    #expect(p0.trackWidth == 80_000 && p0.hatchStyle == "")
    #expect(Array(b.shapeOutlines[p0.outline]) == [
        ShapeVertex(x: 10_000, y: 20_000),
        ShapeVertex(x: 30_000, y: 40_000, isArc: true, centerX: 50_000, centerY: 60_000, radius: 70_000, startAngle: 90, endAngle: 180),
    ])
    let p1 = try #require(b.polygons[id(1)])
    #expect(p1.net == id(3) && p1.name == "97" && p1.hatchStyle == "None" && !p1.isSplitPlane)

    #expect(file.problems.map(\.reason) == [.badValue("PADSTACK"), .badValue("vertex"), .shortRecord, .badValue("VX")])
}

@Test func shortRecordSkipsItsSlot() async throws {
    let file = try await importing([("Fills6/Data", binrec(6, header(layer: 1) + le(1)))])
    #expect(file.board.fills.count == 0)
    #expect(file.problems.map(\.reason) == [.shortRecord])
}

#if os(macOS)
/// Rows per kind per reference board (P2.4 verify). Equal to the Python record walk of
/// `Tracks6`/`Arcs6`/`Vias6`/`Fills6`/`Texts6`/`Components6`/`Nets6` and to the 82 legacy
/// plus `LAYERV7_` rows of Board6.
private let expectedCounts: [String: [String: Int]] = [
    "R1": ["tracks": 31762, "arcs": 1077, "vias": 2099, "fills": 3, "texts": 2924, "components": 858, "nets": 627, "layers": 98],
    "R2": ["tracks": 42929, "arcs": 2053, "vias": 2552, "fills": 504, "texts": 2329, "components": 1078, "nets": 609, "layers": 1090],
    "R3": ["tracks": 17075, "arcs": 848, "vias": 1770, "fills": 48, "texts": 1983, "components": 540, "nets": 427, "layers": 1090],
    "R4": ["tracks": 2298, "arcs": 93, "vias": 189, "fills": 4, "texts": 132, "components": 62, "nets": 94, "layers": 1090],
    "R5": ["tracks": 944, "arcs": 23, "vias": 65, "fills": 0, "texts": 130, "components": 51, "nets": 36, "layers": 1090],
    "R6": ["tracks": 8209, "arcs": 144, "vias": 925, "fills": 899, "texts": 945, "components": 417, "nets": 292, "layers": 157],
    "R7": ["tracks": 40, "arcs": 0, "vias": 0, "fills": 0, "texts": 32, "components": 10, "nets": 0, "layers": 98],
    "R8": ["tracks": 13, "arcs": 0, "vias": 0, "fills": 0, "texts": 8, "components": 0, "nets": 0, "layers": 98],
    "R9": ["tracks": 4, "arcs": 0, "vias": 0, "fills": 0, "texts": 0, "components": 0, "nets": 0, "layers": 98],
    "R10": ["tracks": 735, "arcs": 554, "vias": 0, "fills": 1, "texts": 9, "components": 0, "nets": 0, "layers": 98],
]

/// Part B rows and outline sizes, from the Python record walk: `Pads6`, `Regions6` (=
/// `ShapeBasedRegions6`), `Polygons6`, `ComponentBodies6` records; distinct sub-block 6 byte
/// strings; `Regions6` outline + hole points and their non-integer coordinates; `VX<i>` keys.
private let expectedShapes: [String: [String: Int]] = [
    "R1": ["pads": 4063, "regions": 1661, "polygons": 39, "bodies": 1103, "padStacks": 31, "regionPoints": 239_628, "fractionalCoords": 54_125, "polygonVertices": 484],
    "R2": ["pads": 3798, "regions": 4609, "polygons": 127, "bodies": 1040, "padStacks": 0, "regionPoints": 85_431, "fractionalCoords": 52_132, "polygonVertices": 2180],
    "R3": ["pads": 2136, "regions": 292, "polygons": 33, "bodies": 1302, "padStacks": 20, "regionPoints": 86_419, "fractionalCoords": 23_995, "polygonVertices": 694],
    "R4": ["pads": 390, "regions": 18, "polygons": 5, "bodies": 48, "padStacks": 15, "regionPoints": 9022, "fractionalCoords": 1760, "polygonVertices": 29],
    "R5": ["pads": 174, "regions": 13, "polygons": 2, "bodies": 40, "padStacks": 1, "regionPoints": 3227, "fractionalCoords": 1201, "polygonVertices": 10],
    "R6": ["pads": 1436, "regions": 731, "polygons": 86, "bodies": 555, "padStacks": 13, "regionPoints": 73_321, "fractionalCoords": 25_990, "polygonVertices": 1194],
    "R7": ["pads": 20, "regions": 0, "polygons": 0, "bodies": 30, "padStacks": 7, "regionPoints": 0, "fractionalCoords": 0, "polygonVertices": 0],
    "R8": ["pads": 0, "regions": 0, "polygons": 0, "bodies": 0, "padStacks": 0, "regionPoints": 0, "fractionalCoords": 0, "polygonVertices": 0],
    "R9": ["pads": 0, "regions": 2, "polygons": 0, "bodies": 0, "padStacks": 0, "regionPoints": 8, "fractionalCoords": 0, "polygonVertices": 0],
    "R10": ["pads": 21, "regions": 20, "polygons": 0, "bodies": 1, "padStacks": 1, "regionPoints": 350, "fractionalCoords": 0, "polygonVertices": 0],
]

/// The `float64` vertices of a `Regions6` record, read straight from its bytes.
private func storedDoubles(_ raw: UnsafeRawBufferPointer) -> [Double] {
    do {
        func u32(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
        func f64(_ o: Int) -> Double { raw.loadUnaligned(fromByteOffset: o, as: Double.self) }
        let p = 5  // type byte + sub-block length
        var o = p + 22 + u32(p + 18)
        var values: [Double] = []
        let holes = Int(raw.loadUnaligned(fromByteOffset: p + 14, as: UInt16.self))
        for _ in 0...holes {
            let n = u32(o)
            values += (0..<2 * n).map { f64(o + 4 + 8 * $0) }
            o += 4 + 16 * n
        }
        return values
    }
}

private func rows<S>(_ table: Table<S>) -> [S.Row] where S.Row: Hashable { table.ids.compactMap { table[$0] } }
private func sources<S>(_ table: Table<S>) -> [SourceRecord] { table.ids.compactMap { table.source(of: $0) } }

/// Counts per kind, no decode problems, and two imports of the file give identical tables.
@Test(arguments: Reference.all)
func referenceBoardImports(_ reference: Reference) async throws {
    let url = try Corpus.file(reference)
    let document = DocumentID()
    let a = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: url)), document: document)
    let b = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: url)), document: document)
    let (x, y) = (a.board, b.board)
    let counts = [
        "tracks": x.tracks.count, "arcs": x.arcs.count, "vias": x.vias.count, "fills": x.fills.count,
        "texts": x.texts.count, "components": x.components.count, "nets": x.nets.count, "layers": x.layers.count,
    ]
    #expect(counts == expectedCounts[reference.id])
    #expect(a.problems == a.cut.problems, "decode problems: \(a.problems.dropFirst(a.cut.problems.count))")

    // Every stored region double comes back bit for bit from the model's fixed-point value.
    var regionPoints = 0, fractional = 0, mismatches = 0
    for id in x.regions.ids {
        let region = x.regions[id]!, source = x.regions.source(of: id)!
        let model = region.contours.flatMap { x.contours[$0] }.flatMap { [$0.x, $0.y] }
        let stored = a.cut.streams[Int(source.stream)].bytes.withUnsafeBytes {
            storedDoubles(UnsafeRawBufferPointer(rebasing: $0[source.range]))
        }
        regionPoints += model.count / 2
        fractional += model.count(where: { $0.fraction != 0 })
        if model.map(\.doubleValue.bitPattern) != stored.map(\.bitPattern) { mismatches += 1 }
    }
    #expect(mismatches == 0)
    let shapes = [
        "pads": x.pads.count, "regions": x.regions.count, "polygons": x.polygons.count, "bodies": x.bodies.count,
        "padStacks": x.padStacks.count, "regionPoints": regionPoints, "fractionalCoords": fractional,
        "polygonVertices": rows(x.polygons).reduce(0) { $0 + x.shapeOutlines[$1.outline].count },
    ]
    #expect(shapes == expectedShapes[reference.id])
    #expect(x.shapeBasedRegions.count == x.regions.count)
    // The same regions in the same order (21 section 2): equal headers, kinds and holes.
    for (plain, shaped) in zip(rows(x.regions), rows(x.shapeBasedRegions)) where plain.header != shaped.header
        || plain.kind != shaped.kind || !plain.contours.dropFirst().map({ Array(x.contours[$0]) }).elementsEqual(shaped.holes.map { Array(x.contours[$0]) }) {
        Issue.record("\(reference.id): Regions6 and ShapeBasedRegions6 differ")
        break
    }

    #expect(rows(x.tracks) == rows(y.tracks) && sources(x.tracks) == sources(y.tracks))
    #expect(rows(x.arcs) == rows(y.arcs) && sources(x.arcs) == sources(y.arcs))
    #expect(rows(x.vias) == rows(y.vias) && sources(x.vias) == sources(y.vias))
    #expect(rows(x.fills) == rows(y.fills) && sources(x.fills) == sources(y.fills))
    #expect(rows(x.texts) == rows(y.texts) && sources(x.texts) == sources(y.texts))
    #expect(rows(x.components) == rows(y.components) && sources(x.components) == sources(y.components))
    #expect(rows(x.nets) == rows(y.nets) && sources(x.nets) == sources(y.nets))
    #expect(rows(x.layers) == rows(y.layers) && sources(x.layers) == sources(y.layers))
    #expect(rows(x.pads) == rows(y.pads) && sources(x.pads) == sources(y.pads) && x.padStacks == y.padStacks)
    #expect(rows(x.regions) == rows(y.regions) && sources(x.regions) == sources(y.regions))
    #expect(rows(x.shapeBasedRegions) == rows(y.shapeBasedRegions) && sources(x.shapeBasedRegions) == sources(y.shapeBasedRegions))
    #expect(rows(x.polygons) == rows(y.polygons) && sources(x.polygons) == sources(y.polygons))
    #expect(rows(x.bodies) == rows(y.bodies) && sources(x.bodies) == sources(y.bodies))
    #expect((0..<UInt32(x.contours.count)).allSatisfy { x.contours[$0] == y.contours[$0] } && x.contours.count == y.contours.count)
    #expect((0..<UInt32(x.shapeOutlines.count)).allSatisfy { x.shapeOutlines[$0] == y.shapeOutlines[$0] } && x.shapeOutlines.count == y.shapeOutlines.count)
    // File order: slot n is record n of its stream.
    #expect(x.tracks.ids.map(\.slot) == Array(0..<UInt32(x.tracks.count)))
}

/// Spec examples on R10 (Urukul panel): track X range = Board6 outline range, 1337.1023 to
/// 6392.2204 mil; WideStrings6 entry 0 is "v1.5.6"; the
/// legacy `Texts` stream holds the three version-6 warning texts. Text 0 fields
/// hand-checked with an independent reader.
@Test func urukulPanelMatchesSpecExamples() async throws {
    let url = try Corpus.file(.r10)
    let file = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: url)))
    let tracks = rows(file.board.tracks)
    let xs = tracks.flatMap { [$0.startX, $0.endX] }
    #expect(xs.min() == 13_371_023 && xs.max() == 63_922_204)
    #expect(rows(file.board.texts).first == PcbText(
        header: PrimitiveHeader(layer: PcbLayer(0x0103_0006), flags: 0x0D), x: 63_410_000, y: 24_990_000,
        height: 600_000, strokeWidth: 100_000, rotation: 90, mirrored: false, kind: 0, font: "Arial",
        text: "v1.5.6", strokeFont: 1))

    let index = try #require(file.cut.streams.firstIndex { $0.path == "Texts/Data" })
    let (legacy, problems) = PcbImport.texts(Source(index: UInt32(index), stream: file.cut.streams[index]), wideStrings: nil, DocumentID())
    #expect(problems.isEmpty)
    #expect(rows(legacy).map { [$0.x, $0.y] } == [[10_000_000, 10_000_000], [10_000_000, 9_400_000], [10_000_000, 8_800_000]])
    #expect(rows(legacy).map(\.text) == [
        "This is a version 6.0 file and cannot be read correctly into this version of the software.",
        "Close this file immediately without saving.", "Saving this file will result in loss of data.",
    ])
    #expect(rows(legacy).allSatisfy { $0.header.layer == PcbLayer(0x0100_0001) })
}

/// R1 spot values, hand-checked with an independent reader: pad 0 and its stack, the first
/// fractional `Regions6` point, the first arc vertex of `ShapeBasedRegions6`, body 0, and
/// polygon 0 (charlist name) plus the first arc vertex of polygon 6.
@Test func limeSdrShapesMatchSpotValues() async throws {
    let file = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: try Corpus.file(.r1))))
    let b = file.board, d = b.document
    func id<Kind>(_ slot: UInt32) -> ID<Kind> { ID(d, slot)! }

    let size = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
    #expect(b.pads[id(0)] == Pad(
        header: PrimitiveHeader(layer: PcbLayer(0x0103_000F), net: id(134), component: id(47)), designator: "1",
        x: 61_202_756, y: 61_850_393, top: size, middle: size, bottom: size, holeSize: 380_000, rotation: 90,
        plated: true, stackMode: 0, stack: 0, mask:.init(solder:19_685,fromHole:false)))
    let stack = try #require(b.padStacks.first)
    #expect(stack.holeShape == 0 && stack.roundedRectangle && stack.alternativeShape.allSatisfy { $0 == 9 })
    #expect(stack.cornerRadius.allSatisfy { $0 == 25 } && stack.removed.count == 32)
    #expect(stack.entries == [PadStackEntry(layer: PcbLayer(0x0180_0004), shape: 9, sizeX: 600_000, sizeY: 600_000, cornerRadius: 25)])

    let region = try #require(b.regions[id(0)])
    #expect(region.header == PrimitiveHeader(layer: PcbLayer(0x0100_0001), polygon: id(28)) && region.kind == 0)
    let outline = Array(b.contours[region.contours.lowerBound])
    #expect(outline.count == 68 && outline[0] == ContourPoint(x: 59_934_532, y: 54_462_093))
    #expect(outline[8].x.doubleValue == 0x1.caac6c3183facp+25 && outline[8].y.doubleValue == 0x1.a0a5c1c431545p+25)
    #expect(outline[8].x.whole == 60_119_256 && outline[8].y.whole == 54_610_819)

    let shaped = try #require(b.shapeBasedRegions[id(368)])
    #expect(shaped.header == PrimitiveHeader(layer: PcbLayer(0x0100_0001), net: id(300)) && shaped.holes.isEmpty)
    let vertices = b.shapeOutlines[shaped.outline]
    #expect(vertices.count == 6 && vertices.first == vertices.last)
    #expect(vertices.first { $0.isArc } == ShapeVertex(
        x: 78_228_346, y: 62_903_543, isArc: true, centerX: 78_228_346, centerY: 62_500_000, radius: 403_543,
        startAngle: 0, endAngle: 90))

    let body = try #require(b.bodies[id(0)])
    #expect(body.header == PrimitiveHeader(layer: PcbLayer(0x0102_000D), component: id(287)))
    #expect(body.standoffHeight == 0 && body.overallHeight == 393_701)
    #expect(b.contours[body.contours.lowerBound].first == ContourPoint(x: 71_787_799, y: 53_656_831))

    let polygon = try #require(b.polygons[id(0)])
    #expect(polygon.layer == PcbLayer(0x0100_0006) && polygon.net == id(404) && polygon.name == "VCC3P3_L6")
    #expect(!polygon.isSplitPlane && polygon.hatchStyle == "Solid" && polygon.trackWidth == 80_000 && !polygon.shelved)
    let corners = b.shapeOutlines[polygon.outline]
    #expect(corners.count == 16 && corners.first == ShapeVertex(x: 48_051_175, y: 48_179_131) && corners.first == corners.last)
    #expect(b.shapeOutlines[try #require(b.polygons[id(6)]).outline].dropFirst().first == ShapeVertex(
        x: 39_370_079, y: 62_492_126, isArc: true, centerX: 39_870_079, centerY: 62_492_126, radius: 500_000,
        startAngle: 90, endAngle: 180))
}

/// 21 5.3.1: the `V7_LAYER` token names the layer, not the byte. R3's region at Regions6
/// offset 199269 has byte 56 (Keep-Out) and `V7_LAYER=MULTILAYER`; its ShapeBasedRegions6
/// twin (same slot) too. A hand-made region without the token keeps the byte's layer.
@Test func regionLayerTokenWinsOverTheByte() async throws {
    let file = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: try Corpus.file(.r3))))
    let b = file.board
    let stream = UInt32(try #require(file.cut.streams.firstIndex { $0.path == "Regions6/Data" }))
    let id = try #require(b.regions.ids.first {
        let source = b.regions.source(of: $0)
        return source?.stream == stream && source?.range.lowerBound == 199_269
    })
    let multiLayer = PcbLayer(0x0103_000F)
    let region = try #require(b.regions[id])
    #expect(region.header.layer == multiLayer && region.layerByte == 56)
    let shaped = try #require(b.shapeBasedRegions[ID(b.document, id.slot)!])
    #expect(shaped.header.layer == multiLayer && shaped.layerByte == 56)

    func plainRegion(_ properties: String) -> [UInt8] {
        binrec(11, header(layer: 56) + [0, 0, 0, 0, 0] + props(properties) + le(1) + f64(0) + f64(0))
    }
    let made = try await importing([("Regions6/Data", plainRegion("KIND=0") + plainRegion("V7_LAYER=MULTILAYER") + plainRegion("V7_LAYER=NOPE"))])
    let rows = Array(made.board.regions.ids).compactMap { made.board.regions[$0] }
    #expect(rows.map(\.header.layer) == [PcbLayer(0x0103_000D), multiLayer, PcbLayer(0x0103_000D)])
    #expect(rows.map(\.layerByte) == [56, 56, 56])
    #expect(made.problems.map(\.reason) == [.badValue("V7_LAYER")])
}

/// keep-out records (flags 0x0200) keep their restriction bits by slot: a track's byte 45 (0x1F when the record
/// is too short for it), a region's `KEEPOUTRESTRICTIONS` (31 when absent). Other records and unreadable values keep none.
@Test func keepoutRestrictionsAreReadPerKeepoutRecord() async throws {
    var keepout = header(layer: 1)
    keepout[2] = 0x02
    func track(_ h: [UInt8], length: Int, bits: UInt8) -> [UInt8] {
        var p = h + [UInt8](repeating: 0, count: length - h.count)
        if length > 45 { p[45] = bits }
        return binrec(4, p)
    }
    func region(_ properties: String) -> [UInt8] { binrec(11, keepout + [0, 0, 0, 0, 0] + props(properties) + le(1) + f64(0) + f64(0)) }
    let made = try await importing([
        ("Tracks6/Data", track(keepout, length: 49, bits: 0x02) + track(header(layer: 1), length: 49, bits: 0x1F) + track(keepout, length: 41, bits: 0) +
                         track(keepout, length: 49, bits: 0)),
        ("Regions6/Data", region("|KIND=0|KEEPOUTRESTRICTIONS=17") + region("|KIND=0") + region("|KIND=0|KEEPOUTRESTRICTIONS=x"))])
    // A byte the record is too short for is the spec default 0x1F (all); a present 0 is kept as 0 (bars nothing).
    #expect(made.board.keepoutRestrictions == ["Track": [0: 0x02, 2: 0x1F, 3: 0], "Region": [0: 17, 1: 31]])
    #expect(made.board.tracks.count == 4 && made.board.regions.count == 3 && made.problems.isEmpty)
}

/// example (m2_emmc component C8) and 22 section 6 (m2_emmc copper order Top,
/// IN1, IN2, Bottom); R2's stack runs through internal plane 2 (hand-checked with an independent reader).
@Test func componentAndStackExamples() async throws {
    func stack(_ board: Board) -> [String] {
        rows(board.layers).filter { $0.stackPosition != nil }.sorted { $0.stackPosition! < $1.stackPosition! }.map(\.name)
    }
    let urukul = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: try Corpus.file(.r2))))
    #expect(stack(urukul.board) == ["L1", "L2", "L3", "L4", "P5", "L6"])
    #expect(rows(urukul.board.layers).first { $0.name == "P5" }?.layer == PcbLayer(0x0101_0002))

    let m2 = try Corpus.removed("wavenumber-eng_altium_monkey/examples/assets/projects/m2_emmc/m2_emmc.PcbDoc")
    let file = await PcbImport(PcbRecordCut(try CompoundFile(contentsOf: m2)))
    let c8 = try #require(rows(file.board.components).first { $0.designator == "C8" })
    #expect(c8 == Component(
        layer: PcbLayer(0x0100_FFFF), x: 319_510_259, y: 197_167_935, rotation: 90, designator: "C8",
        pattern: "C0603_0.90MM_HD", uniqueID: c8.uniqueID, sourceUniqueID: "\\CWAHLBSL",
        sourceDescription: "CAP CER 0.1UF 16V X7R 0603"))
    #expect(stack(file.board) == ["Top Layer", "IN1", "IN2", "Bottom Layer"])
}
#endif

/// WaivedViolations records keep their rule index and object pairs (Urukul's record shape); an unreadable
/// index or pair is nil, never dropped.
@Test func waivedViolationsAreRead() async throws {
    let made = try await importing([("WaivedViolations/Data",
        props("|RULEINDEX=23|PRIM1KIND=Pad|PRIM1INDEX=3254|PRIM2KIND=PolyRegion|PRIM2INDEX=2224|CREATEDAT=2019-09-01T21:19:58.000Z|SOURCE=Portal")
        + props("|RULEINDEX=36|PRIM1KIND=Poly|PRIM1INDEX=32|COMMENT=x")
        + props("|RULEINDEX=x|PRIM1KIND=Pad|PRIM1INDEX=1") + props("|RULEINDEX=2|PRIM1KIND=Pad|PRIM1INDEX=-1") + props("|RULEINDEX=2"))])
    #expect(made.board.waivedViolations == [
        PCBWaivedViolation(rule: 23, objects: [.init(kind: "Pad", index: 3254), .init(kind: "PolyRegion", index: 2224)], createdAt: "2019-09-01T21:19:58.000Z"),
        PCBWaivedViolation(rule: 36, objects: [.init(kind: "Poly", index: 32)], comment: "x"),
        PCBWaivedViolation(rule: nil, objects: [.init(kind: "Pad", index: 1)]),
        PCBWaivedViolation(rule: 2, objects: nil), PCBWaivedViolation(rule: 2, objects: nil)])
}

/// drc-view U4: `Design Rule Checker Options6`'s RULESETTOCHECK and ONLINERULESETTOCHECK as rule-kind ordinals (a token that is
/// no integer dropped, an empty list empty, an absent key or stream nil), and an edited board's save keeps the stream's bytes.
@Test func rulesToCheckAreReadAndSavedUnchanged() async throws {
    let options = ("Design Rule Checker Options6/Data",
                   props("|RECORD=DesignRuleCheckerOptions|DOMAKEDRCFILE=TRUE|RULESETTOCHECK=0,19, 63,x,999|ONLINERULESETTOCHECK=|MAXVIOLATIONCOUNT=500"))
    let source = try await PcbDocument(data: PcbPrimitiveFixture.board(streams: [options], headers: true))
    #expect(source.board.rulesToCheck == PcbRulesToCheck(batch: [0, 19, 63, 999], online: []))
    var edited = source
    let id = try #require(TrackID(source.board.document, 0))
    var row = try #require(edited.board.tracks[id]); row.width += 10_000
    try edited.board.tracks.update(id, to: row)
    let reopened = try await PcbDocument(data: try edited.verifiedPreservingData())
    #expect(reopened.board.tracks[TrackID(reopened.board.document, 0)!]?.width == row.width)
    #expect(reopened.source.stream("Design Rule Checker Options6/Data")?.bytes == source.source.stream("Design Rule Checker Options6/Data")?.bytes)
    #expect(reopened.board.rulesToCheck == source.board.rulesToCheck)
    #expect(try await PcbDocument(data: PcbPrimitiveFixture.data).board.rulesToCheck == PcbRulesToCheck())
    let online = try await importing([("Design Rule Checker Options6/Data", props("|RECORD=DesignRuleCheckerOptions|ONLINERULESETTOCHECK=0,2"))])
    #expect(online.board.rulesToCheck == PcbRulesToCheck(batch: nil, online: [0, 2]))
}

/// Step 5 on hand-made records: dangling net, polygon and component indices are listed and
/// cleared, `0xFFFE` is the board outline, unknown layers are listed and kept, dead slots are
/// not checked.
@Test func linkerListsAndClearsUnresolvedReferences() async throws {
    let coords = le(1) + le(2) + le(3) + le(4) + le(5)
    let tracks = binrec(4, header(layer: 1, net: 0) + coords) + binrec(1, [0])
        + binrec(4, header(layer: 57, net: 3, polygon: 0xFFFE, component: 7) + coords)
    let vias = binrec(3, header(layer: 74) + le(0) + le(0) + le(10) + le(5) + [1, 32])
        + binrec(3, header(layer: 74, component: 0) + le(0) + le(0) + le(10) + le(5) + [1, 2])
    let board = props("|LAYER1NAME=Top|LAYER32NAME=Bottom|LAYER74NAME=Multi-Layer")
    let streams: [(String, [UInt8])] = [
        ("Board6/Data", board), ("Nets6/Data", props("|NAME=GND")), ("Components6/Data", props("|LAYER=BOTTOM")),
        ("Polygons6/Data", props("|LAYER=TOP|NET=5|NAME=P")), ("Tracks6/Data", tracks), ("Vias6/Data", vias),
        // A text naming WideStrings6 entry 9, which does not exist: listed, the 8-bit copy is used.
        ("Texts6/Data", binrec(5, header(layer: 1) + [UInt8](repeating: 0, count: 102) + le(9) + le(0), [1, 0x41])),
    ]
    let d = DocumentID()
    let document = try await PcbDocument(data: Data(TestCFB(streams).bytes), document: d)
    let b = document.board
    #expect(document.problems.map(\.reason) == [
        .unexpectedType(1), .unresolved("WideStrings6", 9), .unresolved("net", 3), .unresolved("component", 7), .unknownLayer(0x0102_0001),
        .unknownLayer(0x0100_0002), .unresolved("net", 5),
    ])
    #expect(b.texts[ID(d, 0)!]?.text == "A")
    #expect(document.problems[2].path == "Tracks6/Data" && document.problems[2].range == b.tracks.source(of: ID(d, 2)!)!.range)
    #expect(b.tracks[ID(d, 0)!]!.header.net == ID(d, 0))
    let cleared = try #require(b.tracks[ID(d, 2)!]).header
    #expect(cleared.net == nil && cleared.component == nil && cleared.polygon?.isBoardOutline == true)
    #expect(cleared.layer == PcbLayer(0x0102_0001))
    #expect(b.vias[ID(d, 1)!]!.header.component == ID(d, 0))
    #expect(b.polygons[ID(d, 0)!]!.net == nil)

    await #expect(throws: CFBError.notCFB) { try await PcbDocument(data: Data("|RECORD=Board|".utf8)) }
}

/// Problems the linker must report for `b`, found by brute force over the row API: each
/// net, polygon (but the `0xFFFE` board outline) and component reference that names no live
/// row, and each layer missing from the layer list.
private func unresolvedReferences(_ b: Board, _ cut: PcbRecordCut) -> [RecordProblem] {
    let layers = Set(rows(b.layers).map(\.layer))
    var found: [RecordProblem] = []
    func add(_ source: SourceRecord?, _ reason: RecordProblem.Reason) {
        found.append(RecordProblem(path: cut.streams[Int(source!.stream)].path, range: source!.range, reason: reason))
    }
    func check<S: PrimitiveStorage>(_ table: Table<S>) {
        for id in table.ids {
            let h = table[id]!.header, source = table.source(of: id)
            if let net = h.net, b.nets[net] == nil { add(source, .unresolved("net", net.slot)) }
            if let p = h.polygon, !p.isBoardOutline, b.polygons[p] == nil { add(source, .unresolved("polygon", p.slot)) }
            if let c = h.component, b.components[c] == nil { add(source, .unresolved("component", c.slot)) }
            if !layers.contains(h.layer) { add(source, .unknownLayer(h.layer.rawValue)) }
        }
    }
    check(b.tracks); check(b.arcs); check(b.pads); check(b.vias); check(b.fills)
    check(b.regions); check(b.shapeBasedRegions); check(b.texts); check(b.bodies)
    for id in b.vias.ids {
        for l in [b.vias[id]!.startLayer, b.vias[id]!.endLayer] where !layers.contains(l) {
            add(b.vias.source(of: id), .unknownLayer(l.rawValue))
        }
    }
    for id in b.polygons.ids {
        let p = b.polygons[id]!
        if !layers.contains(p.layer) { add(b.polygons.source(of: id), .unknownLayer(p.layer.rawValue)) }
        if let net = p.net, b.nets[net] == nil { add(b.polygons.source(of: id), .unresolved("net", net.slot)) }
    }
    for id in b.components.ids where !layers.contains(b.components[id]!.layer) {
        add(b.components.source(of: id), .unknownLayer(b.components[id]!.layer.rawValue))
    }
    return found
}

/// Every binary PcbDoc of the corpus imports without decode problems, and the totals equal
/// the reduced corpus (2026-10-28, 29 binary boards with a real board): 1,072 polygons, 34 of them
/// split planes; 12,046 `Regions6` = `ShapeBasedRegions6` records whose shape-based outlines
/// hold 547 arc vertices among 312,909; 7,758 `ComponentBodies6` records. The spec's counts
/// describe the earlier corpus.
/// Linking (step 5): every reference resolves or is listed as a problem, and the linked
/// board holds no unresolved reference.
@Test func corpusPcbDocsImportWithoutProblems() async throws {
    let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" }
    var totals: [String: Int] = [:]
    var linkProblems: [String: Int] = [:], references: [String: Int] = [:]
    var imported = 0
    for url in files {
        guard let file = try? CompoundFile(contentsOf: url) else { continue }  // ASCII PcbDoc: P4.11
        let result = await PcbImport(PcbRecordCut(file))
        let b = result.board
        #expect(result.problems == result.cut.problems, "\(url.lastPathComponent): \(result.problems.dropFirst(result.cut.problems.count))")
        let shaped = b.shapeBasedRegions.ids.lazy.map { b.shapeOutlines[b.shapeBasedRegions[$0]!.outline] }
        totals["polygons", default: 0] += b.polygons.count
        totals["splitPlanes", default: 0] += b.polygons.ids.count { b.polygons[$0]!.isSplitPlane }
        totals["regions", default: 0] += b.regions.count
        totals["shapeBasedRegions", default: 0] += b.shapeBasedRegions.count
        totals["shapeVertices", default: 0] += shaped.reduce(0) { $0 + $1.count }
        totals["arcVertices", default: 0] += shaped.reduce(0) { $0 + $1.count(where: \.isArc) }
        totals["bodies", default: 0] += b.bodies.count
        imported += 1

        let expected = unresolvedReferences(b, result.cut)
        let document = PcbDocument(result)
        let linked = Array(document.problems.dropFirst(result.problems.count))
        #expect(
            Set(linked.map(\.description)) == Set(expected.map(\.description)) && linked.count == expected.count,
            "\(url.lastPathComponent)")
        #expect(
            unresolvedReferences(document.board, document.source).allSatisfy { if case .unknownLayer = $0.reason { true } else { false } },
            "\(url.lastPathComponent)")
        for problem in linked { linkProblems[problem.reason.kind, default: 0] += 1 }
        for (_, table) in document.board.primitiveTables {
            let h = table.header
            for s in 0..<table.slotCount where table.isLive(s) {
                if h.net[s] != .max { references["net", default: 0] += 1 }
                if h.component[s] != .max { references["component", default: 0] += 1 }
                if h.polygon[s] == 0xFFFE {
                    references["boardOutline", default: 0] += 1
                } else if h.polygon[s] != .max {
                    references["polygon", default: 0] += 1
                }
            }
        }
    }
    guard imported > 0 else { try Test.cancel("no binary PcbDoc under \(Corpus.root.path)") }
    #expect(totals == [
        "polygons": 1_072, "splitPlanes": 34, "regions": 12_046, "shapeBasedRegions": 12_046, "shapeVertices": 312_909,
        "arcVertices": 547, "bodies": 7_758,
    ])
    print("corpus: \(imported) binary PcbDocs, \(totals), references \(references), link problems \(linkProblems)")
}

@Test func polygonIndicesRequireContiguousCoordinatePairs() async throws {
    for outline in [
        "|VX999999=1mil|VY999999=1mil",
        "|VX0=0|VY0=0|VX2=1mil|VY2=1mil",
        "|VX0=0", "|VY0=0", "|VX-1=0|VY-1=0",
        "|VX9999999999999999999=0|VY9999999999999999999=0",
        "|VX0=0|VY0=0|KIND999999=1"
    ] {
        let file = try await importing([("Polygons6/Data",props(outline))])
        let polygon = try #require(file.board.polygons[ID(file.board.document,0)!])
        #expect(file.board.shapeOutlines[polygon.outline].isEmpty)
        #expect(file.problems.map(\.reason) == [.badValue("vertices")])
    }
    let file = try await importing([("Polygons6/Data",props("|VY1=4mil|VX0=1mil|VX1=3mil|VY0=2mil"))])
    let polygon = try #require(file.board.polygons[ID(file.board.document,0)!])
    #expect(Array(file.board.shapeOutlines[polygon.outline]) == [ShapeVertex(x:10000,y:20000),ShapeVertex(x:30000,y:40000)])
    #expect(file.problems.isEmpty)
}

/// The view configuration's current layer: a PcbDoc's backtick-separated `2DCONFIGURATION`, a PcbLib's plain keys.
@Test func theFilesCurrentLayerIsRead() async throws {
    let doc = try await importing([("Board6/Data", props("|RECORD=Board|2DCONFIGURATION=CFG2D.PRIMDRAWMODE=0`CFG2D.CURRENTLAYER=MID3`CFG2D.SHOWPADNETS=TRUE|LAYER1NAME=Top"))])
    #expect(doc.board.currentLayer == PcbLayer(0x0100_0004))
    #expect(try await importing([("Board6/Data", props("|RECORD=Board|LAYER1NAME=Top"))]).board.currentLayer == nil)
    let library = Data("|CFG2D.TOGGLELAYERS=1|CFG2D.CURRENTLAYER=TOPOVERLAY|CFG2D.SHOWPADNETS=TRUE".utf8)
    #expect(PcbLayer(current: library, record: 0..<library.count) == PcbLayer(0x0103_0006))
    #expect(PcbLayer(current: library, record: 0..<20) == nil && PcbLayer(current: Data("CFG2D.CURRENTLAYER=NOPE".utf8), record: 0..<23) == nil)
}

/// The file's last 2D view: `VP.*` in ticks and the top-level `TOGGLELAYERS` (character k = legacy layer k, `0` hidden),
/// not the nested `CFG2D.TOGGLELAYERS`; a partial viewport is none.
@Test func theFilesLastViewIsRead() async throws {
    let toggles = "1" + String(repeating: "0", count: 31) + "1" + String(repeating: "1", count: 49)
    let doc = try await importing([("Board6/Data", props("|RECORD=Board|2DCONFIGURATION=CFG2D.TOGGLELAYERS=" + String(repeating: "1", count: 82)
        + "|TOGGLELAYERS=\(toggles)|VP.LX=100|VP.HX=5000|VP.LY=-200|VP.HY=3000|LAYER1NAME=Top"))])
    #expect(doc.board.viewport == .init(minX: 100, minY: -200, maxX: 5000, maxY: 3000))
    #expect(doc.board.hiddenLayers == Set((2...31).map { PcbLayer(0x0100_0000 + UInt32($0)) } + [PcbLayer(0x0100_FFFF)]))
    let none = try await importing([("Board6/Data", props("|RECORD=Board|VP.LX=100|VP.HX=5000|LAYER1NAME=Top"))]).board
    #expect(none.viewport == nil && none.hiddenLayers == nil)
}

@Suite struct PcbImportMaskTests {
    private func fixture(_ mask: String, custom: String? = nil, stack: Bool = false) -> Data {
        let track = binrec(4, header(layer: 1) + le(0) + le(0) + le(1000) + le(0) + le(150))
        var five = header(layer: 1) + le(100) + le(200) + le(600) + le(500) + le(600) + le(500) + le(600) + le(500) + le(0) + [2, 2, 2] + f64(30) + [1, 0, 0]
        five += [UInt8](repeating: 0, count: 126-five.count)
        var six: [UInt8] = []
        if stack {
            six = [UInt8](repeating: 0, count: 636)
            six.replaceSubrange(628..<632, with: le(1)); six.replaceSubrange(632..<636, with: le(15))
            six += le(0x01030008) + [9] + le(236220) + le(787402) + [50, 0]
        }
        let pad = binrec(2, [1, 49], [0], [0], [0], five, six)
        var streams: [(String, [UInt8])] = [("Board6/Data", props("|")), ("Tracks6/Data", track), ("Pads6/Data", pad), ("ExtendedPrimitiveInformation/Data", props(mask))]
        if let custom { streams.append(("CustomMaskShapes/Data", props(custom))) }
        return Data(TestCFB(streams).bytes)
    }
    private let mask = "|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Manual|SOLDERMASKEXPANSION_MANUAL=1.1811mil|PASTEMASKEXPANSIONMODE=None"
    private let custom = "|PRIMITIVEINDEX=0|SPM0.LAYER=TOPPASTE|SPM0.SHAPE=ROUNDEDRECTANGLE|SPM0.XSIZE=236220|SPM0.YSIZE=787402|SPM0.CRPCT=50"

    @Test func decodeExactTicksSlotsAndPreserveOpaqueBytes() async throws {
        let bytes = fixture(mask, custom: custom)
        var document = try await PcbDocument(data: bytes)
        #expect(document.board.maskIssues.isEmpty)
        #expect(document.board.primitiveMasks == ["Track": [0: .init(solder: .manual(11811))]])
        #expect(document.board.customMaskShapes[0] == [.init(layer: PcbLayer(0x01030008), shape: 9, sizeX: 236220, sizeY: 787402, cornerRadius: 50)])
        #expect(try document.preservingData() == bytes)
        document.board.customMaskShapes[0]![0].sizeX += 1
        #expect(throws: PcbWriteError.self) { try document.preservingData() }
        document = try await PcbDocument(data: bytes)
        document.board.primitiveMasks["Track"]![0]!.solder = .manual(0)
        #expect(throws: PcbWriteError.self) { try document.preservingData() }
    }

    @Test func allFourCustomLayersAndZeroSizesArePreservedAsData() async throws {
        let entries = ["TOPPASTE", "BOTTOMPASTE", "TOPSOLDER", "BOTTOMSOLDER"].enumerated().map { i, layer in
            "|SPM\(i).LAYER=\(layer)|SPM\(i).SHAPE=ROUND|SPM\(i).XSIZE=0|SPM\(i).YSIZE=0"
        }.joined()
        let bytes = fixture(mask, custom: "|PRIMITIVEINDEX=0" + entries)
        let document = try await PcbDocument(data: bytes)
        #expect(document.board.maskIssues.isEmpty)
        #expect(document.board.customMaskShapes[0]?.map(\.layer.rawValue) == [0x01030008, 0x01030009, 0x0103000A, 0x0103000B])
        #expect(document.board.customMaskShapes[0]?.allSatisfy { $0.sizeX == 0 && $0.sizeY == 0 } == true)
        #expect(try document.preservingData() == bytes)
    }

    @Test func retainedMaskTablesGuardSourceEditsAndStackBytes() async throws {
        let bytes = fixture(mask, custom: custom, stack: true)
        let original = try await PcbDocument(data: bytes)
        #expect(try original.preservingData() == bytes)
        for field in ["track", "size", "layer", "mask", "stackSize", "stackCorner"] {
            var document = original
            let id = try #require(document.board.pads.ids.first(where: { _ in true }))
            var pad = document.board.pads[id]!
            switch field {
            case "track":
                let trackID = try #require(document.board.tracks.ids.first(where: { _ in true }))
                // DF-1493 (move-flip A1): a track's ends are its placement fields now; its width is not.
                var track = document.board.tracks[trackID]!; track.width += 10; try document.board.tracks.update(trackID, to: track)
            case "size": pad.top.sizeX += 10
            case "layer": pad.header.layer = PcbLayer(0x0100FFFF)
            case "mask": pad.mask?.paste += 10
            case "stackSize": document.board.padStacks[0].entries[0].sizeX += 10
            default: document.board.padStacks[0].cornerRadius[0] += 1
            }
            try document.board.pads.update(id, to: pad)
            #expect(throws: PcbWriteError.self) { try document.preservingData() }
        }
        // DF-1493 (pcb-move-deps-2 D2): a placement-only edit of a mask pad keeps its entries.
        var placed = original
        let placedID = try #require(placed.board.pads.ids.first(where: { _ in true }))
        var placedPad = placed.board.pads[placedID]!
        placedPad.rotation += 10; placedPad.x += 10; placedPad.y += 10
        try placed.board.pads.update(placedID, to: placedPad)
        let saved = try placed.preservingData()
        let reopened = try await PcbDocument(data: saved)
        #expect(reopened.board.customMaskShapes == original.board.customMaskShapes)
        #expect(reopened.board.primitiveMasks == original.board.primitiveMasks)
        // A fully decoded table does not freeze unrelated primitives.
        var unrelated = try await PcbDocument(data: fixture(mask))
        let id = try #require(unrelated.board.pads.ids.first(where: { _ in true }))
        var pad = unrelated.board.pads[id]!; pad.rotation += 10; try unrelated.board.pads.update(id, to: pad)
        _ = try unrelated.preservingData()
    }

    @Test func malformedMaskReferencesFreezeOtherwiseUnreferencedPrimitives() async throws {
        for (primitive, customShape) in [(mask + "|FUTURE=1", Optional<String>.none), (mask, custom + "|FUTURE=1")] {
            let bytes = fixture(primitive, custom: customShape, stack: true)
            var document = try await PcbDocument(data: bytes)
            #expect(!document.board.maskIssues.isEmpty)
            #expect(try document.preservingData() == bytes)
            let id = try #require(document.board.pads.ids.first(where: { _ in true }))
            var pad = document.board.pads[id]!; pad.rotation += 10; try document.board.pads.update(id, to: pad)
            #expect(throws: PcbWriteError.self) { try document.preservingData() }
            document = try await PcbDocument(data: bytes)
            document.board.padStacks[0].entries[0].sizeY += 10
            #expect(throws: PcbWriteError.self) { try document.preservingData() }
        }
    }

    @Test func unknownMalformedOrUnevidencedTablesRefusePrecisely() async throws {
        for (text, reason) in [
            (mask + "|FUTURE=1", "unknown primitive mask keys"),
            (mask + "|FUTUREFLAG", "malformed property segment"),
            (mask + "\0|FUTURE=1", "embedded NUL"),
            (mask + "|TYPE=Mask", "duplicate property"),
            (mask.replacingOccurrences(of: "INDEX=0", with: "INDEX=1"), "missing source record"),
            (mask.replacingOccurrences(of: "1.1811mil", with: "garbage"), "manual mask expansion missing or invalid"),
            (mask.replacingOccurrences(of: "MODE=None", with: "MODE=Unknown"), "unknown or missing PASTE"),
            (mask.replacingOccurrences(of: "TYPE=Mask", with: "TYPE=Other"), "invalid Mask type")
        ] {
            let document = try await PcbDocument(data: fixture(text))
            #expect(document.board.maskIssues.contains { $0.contains(reason) }, "\(reason)")
        }
        // Pad records are kept (the pad's own fields draw it); a Fill record names a missing fill here.
        let pad = try await PcbDocument(data: fixture(mask.replacingOccurrences(of: "ID=Track", with: "ID=Pad")))
        #expect(pad.board.maskIssues.isEmpty && pad.board.primitiveMasks["Pad"]?[0] != nil)
        for (kind, reason) in [("Fill", "missing source record"), ("Via", "missing source record"), ("Text", "unknown primitive kind")] {
            let document = try await PcbDocument(data: fixture(mask.replacingOccurrences(of: "ID=Track", with: "ID="+kind)))
            #expect(document.board.maskIssues.contains { $0.contains(reason) && $0.contains(kind+"(0)") }, "\(kind)")
        }
        let rectangle = try await PcbDocument(data: fixture(mask, custom: custom.replacingOccurrences(of: "CRPCT=50", with: "CRPCT=25")))
        #expect(rectangle.board.maskIssues.isEmpty && rectangle.board.customMaskShapes[0]?.first?.cornerRadius == 25)
        for (text, reason) in [
            (custom.replacingOccurrences(of: "TOPPASTE", with: "UNKNOWN"), "unknown custom mask layer"),
            (custom.replacingOccurrences(of: "XSIZE=236220", with: "XSIZE=-1"), "negative or invalid"),
            (custom.replacingOccurrences(of: "CRPCT=50", with: "CRPCT=101"), "unknown shape or corner percent"),
            (custom.replacingOccurrences(of: "ROUNDEDRECTANGLE", with: "STAR"), "unknown shape or corner percent"),
            (custom + "|SPM1.LAYER=TOPPASTE|SPM1.SHAPE=ROUND|SPM1.XSIZE=10|SPM1.YSIZE=20", "duplicate layer"),
            (custom + "|SPM0.OFFSET=1", "unknown key"),
            (custom + "|SPM00.XSIZE=42", "unknown key"),
            (custom + "|SPM0..XSIZE=42", "unknown key"),
            (custom + "|.SPM0.XSIZE=42", "unknown key")
        ] {
            let document = try await PcbDocument(data: fixture(mask, custom: text))
            #expect(document.board.maskIssues.contains { $0.contains(reason) }, "\(reason)")
        }
    }
}

/// FLIME's 232-byte framed texts have @132 justification and no @240 flag; the native film honors @132.
@Test func framedTextPcbImportJustificationAndStrokeFont() async throws {
    var records: [UInt8] = []
    for (length, flag) in [(232, UInt8(0)), (252, UInt8(0)), (252, UInt8(1))] {
        var p = header(layer: 33) + [UInt8](repeating: 0, count: length - 13)
        p.replaceSubrange(115..<119, with: le(-1))
        p.replaceSubrange(124..<128, with: le(1_000_000))
        p.replaceSubrange(128..<132, with: le(400_000))
        p[132] = 5; p[230] = 1
        p[25] = UInt8(records.isEmpty ? 1 : flag == 0 ? 2 : 3)
        p[26] = 1
        if length > 240 { p[240] = flag }
        records += binrec(5, p, [1, 65])
    }
    let file = try await importing([("Texts6/Data", records)])
    #expect((0..<file.board.texts.slotCount).map { file.board.texts.columns.frame[$0]?.justification } == [5, 3, 5])
    for (slot, font) in [UInt16(257), 258, 259].enumerated() {
        let row = file.board.texts.columns.row(at: slot, document: file.board.document)
        #expect(row.strokeFont == font)
        let encoded = try JSONEncoder().encode(row)
        #expect(try JSONDecoder().decode(PcbText.self, from: encoded).strokeFont == font)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "strokeFont")
        #expect(try JSONDecoder().decode(PcbText.self, from: JSONSerialization.data(withJSONObject: legacy)).strokeFont == nil)
    }
}
