import Foundation

/// A generated 3-layer PcbDoc (Top, Mid-Layer 1, Bottom; drill pairs Top-Bottom and Top-Mid-Layer 1) with one Clearance rule,
/// nets GND (0) and VCC (1), polygon 0 and component U1 for primitive property edits (pcb-properties P1). Tracks: 0 free on
/// GND, 1 polygon-owned, 2 component-owned, 3 locked, 4 with a solder mask side-table entry, 5 with a polygon index naming no
/// record, 6 in union 3, 7 with a net index naming no record. Arc 0, via 0 (Top-Bottom), via 1 (per-layer diameter stack mode) and fill 0 are free. Record layouts:
///. `board` varies the net names, the Board6 drill pair tokens, the rule's first scope and extra streams; `clean`
/// leaves out tracks 5 and 7 (references naming no record refuse component moves), so track 6 is Track(5) there.
///
/// Components (pcb-properties P3): U1 (LAYER=TOP, X 1000 mil, Y 2000 mil, ROTATION 0 in Altium's exponent form, NAMEON=T, COMMENTON=F) owns
/// Track(2), Pad(0) and Texts 0, 1, 3; U2 is LOCKED (PRIMITIVELOCK=FALSE; U1 stores neither key, U2 no ROTATION) and owns nothing.
/// `owned` adds U1-owned Arc(1) (centre (200, 100) mil, radius 50 mil, 300° to 30°), Via(2) at (300, 200) mil, Fill(1) from
/// (400, 100) to (460, 130) mil, and a Mechanical 1 body (ComponentBodies6 and its ShapeBasedComponentBodies6 twin, `body`
/// properties: a generic model at (1100, 2000) mil, ROTZ 0) with outline (1100, 1900), (1200, 1900), (1200, 2100) mil, the
/// twin's first vertex an arc about (1150, 1900) mil from 180° to 360° (`twins` false: no twin stream). Pads (120-byte main block): 0 "1" Multi-Layer on GND, 60 mil, 30 mil hole, its own
/// 596-byte stack; 1 "2" free Top Layer SMD, 40 mil, no stack; 2 "3" free in union 3; 3 "4" and 4 "5" free Multi-Layer pads
/// sharing one stack (equal bytes). Texts (230-byte block, Top Layer): 0 "U1" designator and 1 "SOIC" comment of U1,
/// 2 "HELLO" free with WideStrings6 entry 0, 3 "REF" owned by U1, 4 "UNION" free in union 2. `wideTail` gives "REF" (entry 1, plus
/// two bytes after its 8-bit string in block 1) and "UNION" (entry 2) wide entries too. `masks` (pcb-editing `#mask-tenting`) gives
/// Pads 0 and 1 a 126-byte main block (solder Manual 4 mil with its @121 cache, paste Rule) and Via 0 and the owned Via 2 259 bytes
/// (solder Manual, @241 set, top 3 mil, bottom 1 mil); Pad 0 is tented and a fabrication test point on top (flags 0xAC), Via 2 on the
/// bottom (0x14C). `longStack` gives the stack pads a 651-byte sub-block 6 (one whole-stack entry). `plainHole` makes Pad(1) a Multi-Layer pad with a 20 mil round hole and no sub-block 6 (pcb-editing `#pad-hole-stack`).
/// `polygons`: the Polygons6 records' properties (`polygonRecords`: the pcb-editing `#polygon-fields` set). `textLength`: every text's
/// sub-block 1 length (240 and more with the two `INT32_MIN` sentinels @232); `hello`: bytes put into HELLO's (`helloFrame`).
/// `maskEntry` false leaves out the ExtendedPrimitiveInformation mask entry naming Track(4), so tracks below it can be removed.
/// `boardProps`: extra Board6 properties (|SNAPGRIDSIZE=100000).
/// `rules`: more Rules6 records (property text) after the Clearance rule.
/// `u1`: U1's Components6 properties after its NAMEON and COMMENTON (DF-1231: auto positions).
/// `u2`: U2's Components6 properties (pcb-editing Rotate Selection tests give an unlocked U2 elsewhere).
/// `runs`: more free Top Layer tracks without a net, 10 mil wide, each [x1, y1, x2, y2] in ticks, after the eight above; an optional 5th and 6th entry give the layer byte (32 Bottom) and header flags (0x020C a keep-out).
public enum PcbPrimitiveFixture {
    public static var data: Data { board() }

    /// HELLO's text box (pcb-editing `#text-frame`): frame @230, 200 x 100 mil @124/@128, `justification` @132, 5 mil margin @111,
    /// `valid` @240 when given (records of 252 bytes), `offset` mode @231, `inverted` @110 (with the fixed box @123).
    public static func helloFrame(justification: UInt8 = 5, valid: UInt8? = nil, offset: Bool = false, inverted: Bool = false) -> [Int: [UInt8]] {
        var bytes: [Int: [UInt8]] = [230: [1], 124: le(2_000_000), 128: le(1_000_000), 132: [justification], 111: le(50_000), 231: [offset ? 1 : 0]]
        if let valid { bytes[240] = [valid] }
        if inverted { bytes[110] = [1]; bytes[123] = [1] }
        return bytes
    }

    public static func board(nets: [String] = ["GND", "VCC"], pairs: String = "|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM|LAYERPAIR1LOW=TOP|LAYERPAIR1HIGH=MID1",
                             streams extra: [(path: String, bytes: [UInt8])] = [], clean: Bool = false, stack: Bool = false, wideTail: Bool = false, scope: String = "All",
                             owned: Bool = false, body: String = "|MODEL.2D.X=1100.0000mil|MODEL.2D.Y=2000.0000mil|MODEL.2D.ROTATION=0.000|MODEL.3D.ROTX=0.000|MODEL.3D.ROTY=0.000|MODEL.3D.ROTZ=0.000|MODEL.SNAPCOUNT=0|MODEL.MODELTYPE=1", masks: Bool = false, plainHole: Bool = false, longStack: Bool = false, polygons: [String] = ["|LAYER=TOP|NAME=P|NET=0"],
                             textLength: Int = 230, hello: [Int: [UInt8]] = [:], runs: [[Int]] = [], headers: Bool = false, viaUnion: Int = 0, rules: [String] = [], maskEntry: Bool = true,
                             u1: String = "", u2: String = "|X=1000mil|Y=2000mil|SOURCEDESIGNATOR=U2|LOCKED=TRUE|PRIMITIVELOCK=FALSE|NAMEON=T|COMMENTON=F",
                             fillRotation: Double = 0, twins: Bool = true, boardProps: String = "") -> Data {
        // Layer byte, flags (0x0C unlocked, 0x08 locked), net, polygon, component, four opaque bytes.
        func header(_ layer: UInt8, flags: Int = 0x0C, net: Int = 0xFFFF, polygon: Int = 0xFFFF, component: Int = 0xFFFF) -> [UInt8] {
            [layer] + le(flags, 2) + le(net, 2) + le(polygon, 2) + le(component, 2) + le(-1)
        }
        func record(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] { [type] + le(payload.count) + payload }
        func v7(_ payload: [UInt8], at offset: Int, _ layer: Int) -> [UInt8] { payload + [UInt8](repeating: 0, count: offset - payload.count) + le(layer) }
        // Keep-out restrictions @45 (all five for Track(0)), then three reserved bytes.
        func track(_ h: [UInt8], y: Int, union: UInt8 = 0, restrictions: UInt8 = 0, ends: [Int]? = nil, layer: Int = 0x0100_0001) -> [UInt8] {
            record(4, v7(h + (ends ?? [0, y, 1_000_000, y]).flatMap { le($0) } + le(100_000) + [0, 0, 0, union], at: 41, layer) + [restrictions, 0, 0, 0])
        }
        let tracks = track(header(1, net: 0), y: 0, restrictions: 31) + track(header(1, net: 0, polygon: 0), y: 500_000) + track(header(1, component: 0), y: 1_000_000)
            + track(header(1, flags: 0x08), y: 1_500_000) + track(header(1), y: 2_000_000) + (clean ? [] : track(header(1, polygon: 5), y: 2_500_000))
            + track(header(1), y: 3_000_000, union: 3) + (clean ? [] : track(header(1, net: 9), y: 3_500_000))
            + runs.flatMap { r in track(header(r.count > 4 ? UInt8(r[4]) : 1, flags: r.count > 5 ? r[5] : 0x0C), y: 0, ends: Array(r.prefix(4)), layer: 0x0100_0000 + (r.count > 4 ? r[4] : 1)) }
        // Designator block, three opaque blocks, the main block (sizes on every layer, shape 2) and sub-block 6.
        func pad(_ name: String, layer: UInt8, flags: Int = 0x0C, net: Int = 0xFFFF, component: Int = 0xFFFF, x: Int, size: Int, hole: Int, union: Int = 0, stack: Bool, mask: Bool = false) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: mask ? 126 : 120)
            p.replaceSubrange(0..<13, with: header(layer, flags: flags, net: net, component: component))
            // `masks`: solder Manual 4 mil (@90, its cache @121), paste Rule, not from the hole edge (@125).
            if mask { for at in [90, 121] { p.replaceSubrange(at..<at + 4, with: le(40_000)) }; p[101] = 1; p[102] = 2 }
            for (at, value) in [(13, x), (17, 4_000_000), (21, size), (25, size), (29, size), (33, size), (37, size), (41, size), (45, hole), (106, union),
                                (114, layer == 74 ? 0x0103_000F : 0x0100_0001)] { p.replaceSubrange(at..<at + 4, with: le(value)) }
            p[49] = 2; p[50] = 2; p[51] = 2; p[60] = hole > 0 ? 1 : 0
            // Inner sizes and shapes as the middle layer's, per-layer shapes 2, no rounded rectangle, zero offsets.
            var six: [UInt8] = []
            if stack {
                six = [UInt8](repeating: 0, count: longStack ? 651 : 596)
                if longStack {
                    six.replaceSubrange(628..<636, with: le(1) + le(15)); six.replaceSubrange(636..<640, with: le(0x0180_0004)); six[640] = 2
                    six.replaceSubrange(641..<649, with: le(size) + le(size))
                }
                for i in 0..<29 { six.replaceSubrange(4 * i..<4 * i + 4, with: le(size)); six.replaceSubrange(116 + 4 * i..<120 + 4 * i, with: le(size)); six[232 + i] = 2 }
                for i in 0..<32 { six[532 + i] = 2 }
            }
            return [2] + le(name.utf8.count + 1) + [UInt8(name.utf8.count)] + Array(name.utf8) + le(1) + [0] + le(5) + [4, 124, 38, 124, 48] + le(1) + [0]
                + le(p.count) + p + le(six.count) + six
        }
        let pads = pad("1", layer: 74, flags: masks ? 0xAC : 0x0C, net: 0, component: 0, x: 1_000_000, size: 600_000, hole: 300_000, stack: true, mask: masks)
            + pad("2", layer: plainHole ? 74 : 1, x: 2_000_000, size: 400_000, hole: plainHole ? 200_000 : 0, stack: false, mask: masks) + pad("3", layer: 1, x: 3_000_000, size: 400_000, hole: 0, union: 3, stack: false)
            + pad("4", layer: 74, x: 4_000_000, size: 500_000, hole: 250_000, stack: true) + pad("5", layer: 74, x: 5_000_000, size: 500_000, hole: 250_000, stack: true)
        // Stroke text, 60 mil high, 10 mil stroke, V7 Top Layer; wide-string index @115, union @119.
        func text(_ value: String, component: Int = 0xFFFF, designator: Bool = false, comment: Bool = false, wide: Int = -1, union: Int = 0, suffix: [UInt8] = [], y: Int) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: textLength)
            p.replaceSubrange(0..<13, with: header(1, component: component))
            for (at, value) in [(13, 5_000_000), (17, y), (21, 600_000), (36, 100_000), (115, wide), (119, union), (226, 0x0100_0001)] { p.replaceSubrange(at..<at + 4, with: le(value)) }
            if textLength >= 240 { for at in [232, 236] { p.replaceSubrange(at..<at + 4, with: [0, 0, 0, 0x80]) } }
            p[25] = 1; p[40] = comment ? 1 : 0; p[41] = designator ? 1 : 0
            if value == "HELLO" { for (at, bytes) in hello { p.replaceSubrange(at..<at + bytes.count, with: bytes) } }
            return [5] + le(p.count) + p + le(value.utf8.count + 1 + suffix.count) + [UInt8(value.utf8.count)] + Array(value.utf8) + suffix
        }
        let texts = text("U1", component: 0, designator: true, y: 0) + text("SOIC", component: 0, comment: true, y: 1_000_000) + text("HELLO", wide: 0, y: 2_000_000)
            + text("REF", component: 0, wide: wideTail ? 1 : -1, suffix: wideTail ? [0xAB, 0xCD] : [], y: 3_000_000)
            + text("UNION", wide: wideTail ? 2 : -1, union: 2, y: 4_000_000)
        func wideEntry(_ value: String) -> [UInt8] { Array(value.utf16).flatMap { le(Int($0), 2) } + [0, 0] }
        let wide = wideEntry("HELLO")
        let arc = record(1, v7(header(1, net: 1) + [2_000_000, 0, 500_000].flatMap { le($0) } + f64(0) + f64(90) + le(80_000), at: 52, 0x0100_0001))
            + (owned ? record(1, v7(header(1, component: 0) + [2_000_000, 1_000_000, 500_000].flatMap { le($0) } + f64(300) + f64(30) + le(80_000), at: 52, 0x0100_0001)) : [])
        var via1 = header(74) + [3_000_000, 1_000_000, 500_000, 250_000].flatMap { le($0) } + [1, 32]
        via1 += [UInt8](repeating: 0, count: 203 - via1.count); via1[74] = 2
        via1.replaceSubrange(70..<72, with: le(viaUnion, 2))  // `viaUnion`: Via(1)'s uint16 union index @70.
        // @75: diameter per copper slot, Top 50 mil, Mid-Layer 1 70 mil, Bottom (slot 31) 40 mil, the others unused (0).
        for (slot, size) in [(0, 500_000), (1, 700_000), (31, 400_000)] { via1.replaceSubrange(75 + 4 * slot..<79 + 4 * slot, with: le(size)) }
        // `masks`: a 259-byte via: solder Manual, @241 set, top 3 mil (@54), bottom 1 mil (@242), no stack entries, not
        // from the hole edge (@258).
        func masked(_ v: [UInt8]) -> [UInt8] {
            guard masks else { return v }
            var p = v + [UInt8](repeating: 0, count: 259 - v.count)
            for (at, value) in [(54, 30_000), (203, 0x0103_000F), (242, 10_000)] + (0..<32).map({ (75 + 4 * $0, 500_000) }) { p.replaceSubrange(at..<at + 4, with: le(value)) }
            p[66] = 2; p[241] = 1
            return p
        }
        let vias = record(3, masked(header(74, net: 0) + [3_000_000, 0, 500_000, 250_000].flatMap { le($0) } + [1, 32])) + record(3, via1)
            + (owned ? record(3, masked(header(74, flags: masks ? 0x14C : 0x0C, component: 0) + [3_000_000, 2_000_000, 500_000, 250_000].flatMap { le($0) } + [1, 32])) : [])
        // `fillRotation`: the free fill's stored rotation (NaN: a row the record encoder refuses).
        let fill = record(6, v7(header(1, net: 1) + [4_000_000, 0, 4_600_000, 300_000].flatMap { le($0) } + f64(fillRotation), at: 42, 0x0100_0001))
            + (owned ? record(6, v7(header(1, component: 0) + [4_000_000, 1_000_000, 4_600_000, 1_300_000].flatMap { le($0) } + f64(0), at: 42, 0x0100_0001)) : [])
        // Body: header, five reserved bytes, properties, then N plain vertices or N + 1 shape vertices (37 bytes).
        let outline = [(11_000_000, 19_000_000), (12_000_000, 19_000_000), (12_000_000, 21_000_000)]
        let bodyPrefix = header(57, component: 0) + [UInt8](repeating: 0, count: 5) + props(body)
        let plainBody = bodyPrefix + le(outline.count) + outline.flatMap { f64(Double($0.0)) + f64(Double($0.1)) }
        let shapeBody = bodyPrefix + le(outline.count) + (outline + [outline[0]]).enumerated().flatMap { i, p in
            let arc = i == 0 || i == outline.count
            return [arc ? 1 : 0] + [p.0, p.1, arc ? 11_500_000 : 0, arc ? 19_000_000 : 0, arc ? 500_000 : 0].flatMap { le($0) } + f64(arc ? 180 : 0) + f64(arc ? 360 : 0)
        }
        let bodies: [(path: String, bytes: [UInt8])] = owned ? [("ComponentBodies6/Data", record(12, plainBody))] + (twins ? [("ShapeBasedComponentBodies6/Data", record(12, shapeBody))] : []) : []
        // `stack`: saved stack rows Top 1.4 mil, prepreg 10 mil, Mid-Layer 1 1.4 mil, core 20 mil, Bottom 1.4 mil (`PcbViaSection`).
        let stackRows = [("Top Layer", 16_777_217, "COPTHICK=1.4mil"), ("Prepreg", 17_039_361, "DIELTYPE=2|DIELHEIGHT=10mil"), ("Mid-Layer 1", 16_777_218, "COPTHICK=1.4mil"),
                         ("Core", 17_039_362, "DIELTYPE=1|DIELHEIGHT=20mil"), ("Bottom Layer", 16_842_751, "COPTHICK=1.4mil")].enumerated()
            .map { "|V9_STACK_LAYER\($0.offset)_NAME=\($0.element.0)|V9_STACK_LAYER\($0.offset)_LAYERID=\($0.element.1)|V9_STACK_LAYER\($0.offset)_\($0.element.2.replacingOccurrences(of: "|", with: "|V9_STACK_LAYER\($0.offset)_"))" }.joined()
        let board = Array(("|LAYER1NAME=Top Layer|LAYER1NEXT=2|LAYER2NAME=Mid-Layer 1|LAYER2NEXT=32|LAYER32NAME=Bottom Layer" + pairs + (stack ? stackRows : "") + boardProps).utf8) + [0]
        let rule = Array("|SELECTION=FALSE|RULEKIND=Clearance|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION=All|NAME=Clearance|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=CLEARANC|GAP=10mil".utf8) + [0]
        let components: [UInt8] = props("|LAYER=TOP|X=1000mil|Y=2000mil|ROTATION= 0.00000000000000E+0000|SOURCEDESIGNATOR=U1|PATTERN=SOIC|NAMEON=T|COMMENTON=F" + u1)
            + props(u2)
        let strings: [UInt8] = le(0) + le(wide.count) + wide + (wideTail ? le(1) + le(wideEntry("REF").count) + wideEntry("REF") + le(2) + le(wideEntry("UNION").count) + wideEntry("UNION") : [])
        return Data(TestCFB([
            ("Board6/Header", [1, 0, 0, 0]), ("Board6/Data", le(board.count) + board),
            ("Rules6/Header", le(1 + rules.count)), ("Rules6/Data", [1, 0] + le(rule.count) + rule + rules.flatMap { [1, 0] + props($0) }),
            ("Nets6/Data", nets.flatMap { props("|NAME=\($0)") }), ("Polygons6/Data", polygons.flatMap(props)),
            ("Components6/Data", components),
            ("Tracks6/Data", tracks), ("Arcs6/Data", arc), ("Vias6/Data", vias), ("Fills6/Data", fill),
            ("Pads6/Data", pads), ("Texts6/Data", texts), ("WideStrings6/Data", strings),
        ] + (maskEntry ? [("ExtendedPrimitiveInformation/Data", props("|PRIMITIVEINDEX=4|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Rule|PASTEMASKEXPANSIONMODE=None"))] : []) + bodies + extra + (headers ? recordHeaders(clean: clean, owned: owned, twins: twins, runs: runs.count) : [])).bytes)
    }

    /// The record-count `Header` streams of the six primitive tables above, Components6 and (`owned`) the two body tables
    /// (`headers`): the preserving writer's structural edits (`CutStream.editingRecords`) need them, as every Altium file has them.
    /// Streams of `extra` (regions) bring their own.
    static func recordHeaders(clean: Bool, owned: Bool, twins: Bool, runs: Int) -> [(path: String, bytes: [UInt8])] {
        let own = owned ? 1 : 0
        return [("Tracks6/Header", le(8 - (clean ? 2 : 0) + runs)), ("Arcs6/Header", le(1 + own)), ("Vias6/Header", le(2 + own)), ("Fills6/Header", le(1 + own)),
                ("Pads6/Header", le(5)), ("Texts6/Header", le(5)), ("Components6/Header", le(2))]
            + (owned ? [("ComponentBodies6/Header", le(1))] + (twins ? [("ShapeBasedComponentBodies6/Header", le(1))] : []) : [])
    }

    /// One `Connections6/Data` record as Altium stores it: `uint32le` 43, the primitive header on the Connections
    /// layer (75, flags 0x0C, the three indices, `FF` x4), the two points, Top to Bottom (legacy and V7 layer ids).
    public static func connection(net: Int, polygon: Int = 0xFFFF, component: Int = 0xFFFF, from a: (Int, Int), to b: (Int, Int)) -> [UInt8] {
        let payload = [75] + le(0x0C, 2) + le(net, 2) + le(polygon, 2) + le(component, 2) + le(-1) + [a.0, a.1, b.0, b.1].flatMap { le($0) }
            + [1, 32] + le(0x0103_0010) + le(0x0100_0001) + le(0x0100_FFFF)
        return le(payload.count) + payload
    }

    /// Polygons as the corpus stores them (2026-11-06): 0 "P1" (charlist NAME, AUTONAME) on GND, pour order 9;
    /// 1 "GND" (plain NAME) on Bottom, 11; 2 LOCKED, "P2", 10; 3 a Mid-Layer 1 split plane on VCC storing no NAME, POURINDEX or
    /// IGNOREVIOLATIONS. Every IGNOREVIOLATIONS is FALSE; PRIMITIVELOCK=TRUE as on most corpus polygons. Pour-fields P1: 1 also stores
    /// the pour settings as most corpus polygons do (`pourSettings`); 0 stores none of them.
    public static let polygonRecords = [
        "|SELECTION=FALSE|LAYER=TOP|LOCKED=FALSE|PRIMITIVELOCK=TRUE|POLYGONTYPE=Polygon|NAME=80,49|NET=0|POURINDEX=9|IGNOREVIOLATIONS=FALSE|AUTONAME=TRUE",
        "|SELECTION=FALSE|LAYER=BOTTOM|LOCKED=FALSE|PRIMITIVELOCK=TRUE|POLYGONTYPE=Polygon|NAME=GND|NET=0|POURINDEX=11|IGNOREVIOLATIONS=FALSE" + pourSettings,
        "|SELECTION=FALSE|LAYER=TOP|LOCKED=TRUE|PRIMITIVELOCK=TRUE|POLYGONTYPE=Polygon|NAME=80,50|POURINDEX=10|IGNOREVIOLATIONS=FALSE",
        "|SELECTION=FALSE|LAYER=MID1|LOCKED=FALSE|PRIMITIVELOCK=TRUE|POLYGONTYPE=Split Plane|NET=1",
    ]
    /// The pour settings of most corpus polygons (2026-11-21 census), in their stored spellings.
    public static let pourSettings = "|HATCHSTYLE=Solid|TRACKWIDTH=8mil|GRIDSIZE=20mil|POUROVER=TRUE|POUROVERSTYLE=1|REMOVEDEAD=TRUE"
        + "|REMOVEISLANDSBYAREA=TRUE|AREATHRESHOLD=250000000000.000000|REMOVENECKS=TRUE|NECKWIDTHTHRESHOLD=5mil"

    /// One free, unlocked Top Layer track record without a net (Tracks6 framing, as Track(0) above), for other fixtures' boards.
    public static var freeTrack: [UInt8] {
        let payload = [UInt8(1)] + le(0x0C, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(-1) + [0, 0, 1_000_000, 0, 100_000].flatMap { le($0) }
            + [UInt8](repeating: 0, count: 8) + le(0x0100_0001) + [31, 0, 0, 0]
        return [4] + le(payload.count) + payload
    }

    /// One free Top-Bottom via record without a net (Vias6 framing, as Via(0) above).
    public static var freeVia: [UInt8] {
        let payload = [UInt8(74)] + le(0x0C, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(-1) + [3_000_000, 0, 500_000, 250_000].flatMap { le($0) } + [1, 32]
        return [3] + le(payload.count) + payload
    }

    /// Regions6 and (with `shape`) ShapeBasedRegions6 streams for `board(streams:)` (pcb-properties P4), Top Layer,
    /// region n at y = 2000 n mil: 0 a free 100 mil square from (0, 0) with a 20 mil square hole, its ring closed (first point
    /// repeated), its straight shape vertices storing centre (1, 2) and radius 3 ticks; 1 a free quarter disc: from (200, y) a
    /// clockwise quarter circle around (300, y), radius 100 mil, to (300, y + 100), then (300, y), its ring holding three chain points
    /// at 157.5°, 135° and 112.5° on the circle; 2 polygon 0's; 3 U1's; 4 locked; 5 a board cutout; 6 a custom pad shape (PADINDEX);
    /// 7 a teardrop (flags1 0x10); 8 with a text contour; 9 its shape twin's third vertex 10 ticks off the ring; 10 a ring point
    /// half a tick off; 11 in union 2. Regions 2-11 are 100 mil squares from (0, y). `textOutline` (DF-72): region 8's text contour
    /// is its four corners in full (line vertices), else its MAINCONTOURVERTEXCOUNT alone (a text outline that differs).
    public static func regions(shape: Bool = true, textOutline: Bool = false) -> [(path: String, bytes: [UInt8])] {
        typealias P = (x: Double, y: Double)
        func square(_ x: Double, _ y: Double, _ s: Double = 1_000_000) -> [P] { [(x, y), (x + s, y), (x + s, y + s), (x, y + s)] }
        func vertex(_ p: P, arc: (cx: Int, cy: Int, r: Int, sa: Double, ea: Double)? = nil, junk: Bool = false) -> [UInt8] {
            [arc == nil ? 0 : 1] + [Int(p.x), Int(p.y), arc?.cx ?? (junk ? 1 : 0), arc?.cy ?? (junk ? 2 : 0), arc?.r ?? (junk ? 3 : 0)].flatMap { le($0) }
                + f64(arc?.sa ?? 0) + f64(arc?.ea ?? 0)
        }
        func record(_ extra: String, flags: Int, polygon: Int, component: Int, holes: [[P]], body: [UInt8]) -> [UInt8] {
            let h = [UInt8(1)] + le(flags, 2) + le(0xFFFF, 2) + le(polygon, 2) + le(component, 2) + le(-1)
            let p = h + [0] + le(holes.count, 2) + [0, 0] + props("V7_LAYER=TOP|NAME= |KIND=0|SUBPOLYINDEX=-1|UNIONINDEX=0|ARCRESOLUTION=0.5mil|ISSHAPEBASED=FALSE" + extra)
                + body + holes.flatMap { ring in le(ring.count) + ring.flatMap { f64($0.x) + f64($0.y) } }
            return [11] + le(p.count) + p
        }
        var plain: [UInt8] = [], shaped: [UInt8] = []
        for n in 0..<12 {
            let y = Double(n) * 20_000_000
            var ring = square(0, y), holes: [[P]] = [], vertices = square(0, y).map { vertex($0, junk: n == 0) }
            var extra = "", flags = 0x0C, polygon = 0xFFFF, component = 0xFFFF
            switch n {
            case 0: ring.append(ring[0]); holes = [square(400_000, y + 400_000, 200_000)]
            case 1:
                let chain = [157.5, 135, 112.5].map { a in P(x: (3_000_000 + 1_000_000 * cos(a * .pi / 180)).rounded(), y: (y + 1_000_000 * sin(a * .pi / 180)).rounded()) }
                ring = [(2_000_000, y)] + chain + [(3_000_000, y + 1_000_000), (3_000_000, y)]
                vertices = [vertex((2_000_000, y), arc: (3_000_000, Int(y), 1_000_000, 90, 180)), vertex((3_000_000, y + 1_000_000)), vertex((3_000_000, y))]
            case 2: polygon = 0
            case 3: component = 0
            case 4: flags = 0x08
            case 5: extra = "|ISBOARDCUTOUT=TRUE"
            case 6: extra = "|PADINDEX=1"
            case 7: flags = 0x1C
            case 8:
                extra = "|MAINCONTOURVERTEXCOUNT=4"
                guard textOutline else { break }
                let zero = " 0.00000000000000E+0000"
                for (i, (x, ys)) in [(0, 16000), (100, 16000), (100, 16100), (0, 16100)].enumerated() {
                    extra += "|KIND\(i)=0|VX\(i)=\(x)mil|VY\(i)=\(ys)mil|CX\(i)=0mil|CY\(i)=0mil|SA\(i)=\(zero)|EA\(i)=\(zero)|R\(i)=0mil"
                }
            case 9: vertices[2] = vertex((1_000_010, y + 1_000_000))
            case 10: ring[1].x += 0.5
            default: extra = "|UNIONINDEX=2"
            }
            let outline = le(ring.count) + ring.flatMap { f64($0.x) + f64($0.y) }
            plain += record(extra, flags: flags, polygon: polygon, component: component, holes: holes, body: outline)
            shaped += record(extra, flags: flags, polygon: polygon, component: component, holes: holes, body: le(vertices.count) + vertices.joined() + vertices[0])
        }
        return [("Regions6/Data", plain)] + (shape ? [("ShapeBasedRegions6/Data", shaped)] : [])
    }

    public static func write(in folder: URL, data: Data = data) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Primitives.PcbDoc")
        try data.write(to: file)
        return file
    }

    private static func le(_ value: Int, _ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    private static func f64(_ value: Double) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt64($0))) } }
    private static func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
}
