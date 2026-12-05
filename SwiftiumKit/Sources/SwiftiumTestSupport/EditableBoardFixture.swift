import Foundation

/// A generated 4-layer PcbDoc the writers edit (the package's `PcbEditFixture`): V9 stack rows with GUIDs and their legacy
/// twins, one substack, the S50 and D100 profiles (no stack XML) and three rules.
public enum EditableBoard {
    public static let top: UInt32 = 0x0100_0001, gnd: UInt32 = 0x0100_0002, pwr: UInt32 = 0x0100_0003, bottom: UInt32 = 0x0100_FFFF
    static let rows: [(String, UInt32, Int?, [(String, String)])] = [
        ("Top Solder", 0x0103_000A, 37, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")]),
        ("Top Layer", top, 1, [("COPTHICK", "1.4mil")]),
        ("Dielectric 1", 0x0104_0001, nil, [("DIELTYPE", "2"), ("DIELCONST", "4.200"), ("DIELHEIGHT", "5mil"), ("DIELMATERIAL", "PP")]),
        ("GND", gnd, 2, [("COPTHICK", "1.4mil")]),
        ("Core", 0x0104_0002, nil, [("DIELTYPE", "1"), ("DIELCONST", "4.500"), ("DIELHEIGHT", "40mil"), ("DIELMATERIAL", "FR-4")]),
        ("PWR", pwr, 3, [("COPTHICK", "1.4mil")]),
        ("Dielectric 3", 0x0104_0003, nil, [("DIELTYPE", "2"), ("DIELCONST", "4.200"), ("DIELHEIGHT", "5mil"), ("DIELMATERIAL", "PP")]),
        ("Bottom Layer", bottom, 32, [("COPTHICK", "1.4mil")]),
        ("Bottom Solder", 0x0103_000B, 38, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")]),
    ]
    static func guid(_ i: Int) -> String { String(format: "{%08X-0000-4000-8000-%012X}", i, i) }

    static var boardText: String {
        var t = "|SELECTION=FALSE|KIND=Protel_Advanced_PCB|VERSION=5.01"
        for (i, row) in rows.enumerated() {
            guard let n = row.2 else { continue }
            t += "|LAYER\(n)NAME=\(row.0)"
            if n == 37 || n == 38 {
                let side = n == 37 ? "TOP" : "BOTTOM", f = Dictionary(uniqueKeysWithValues: row.3)
                t += "|\(side)TYPE=3|\(side)CONST=\(f["DIELCONST"]!)|\(side)HEIGHT=\(f["DIELHEIGHT"]!)|\(side)MATERIAL=\(f["DIELMATERIAL"]!)"
                continue
            }
            t += "|LAYER\(n)COPTHICK=1.4mil"
            if i + 2 < rows.count, rows[i + 1].2 == nil {
                let f = Dictionary(uniqueKeysWithValues: rows[i + 1].3)
                t += "|LAYER\(n)DIELTYPE=\(f["DIELTYPE"]!)|LAYER\(n)DIELCONST=\(f["DIELCONST"]!)|LAYER\(n)DIELHEIGHT=\(f["DIELHEIGHT"]!)|LAYER\(n)DIELMATERIAL=\(f["DIELMATERIAL"]!)"
            }
        }
        t += "|V9_SUBSTACK0_ID=\(guid(99))|V9_SUBSTACK0_NAME=Board Layer Stack|V9_SUBSTACK0_TYPE=1"
        for (i, row) in rows.enumerated() {
            t += "|V9_STACK_LAYER\(i)_ID=\(guid(i))|V9_STACK_LAYER\(i)_NAME=\(row.0)|V9_STACK_LAYER\(i)_LAYERID=\(row.1)"
                + row.3.map { "|V9_STACK_LAYER\(i)_\($0.0)=\($0.1)" }.joined()
        }
        t += "|V9_IMPEDANCEPROFILE0_ID=\(guid(100))|V9_IMPEDANCEPROFILE0_NAME=|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50.000000"
            + "|V9_IMPEDANCEPROFILE0_ISDIFFPAIR=FALSE|V9_IMPEDANCEPROFILE0_IMPEDANCE_TOLERANCE=10.000000"
            + "|V9_IMPEDANCEPROFILE1_ID=\(guid(101))|V9_IMPEDANCEPROFILE1_NAME=|V9_IMPEDANCEPROFILE1_DISPLAY_NAME=D100|V9_IMPEDANCEPROFILE1_IMPEDANCE=100.000000"
            + "|V9_IMPEDANCEPROFILE1_ISDIFFPAIR=TRUE|V9_IMPEDANCEPROFILE1_IMPEDANCE_TOLERANCE=10.000000"
        func trace(_ i: Int, _ profile: Int, _ layer: UInt32, width: String, gap: String, ohm: String) -> String {
            let p = "|V9_TRACEIMPEDANCE\(i)_"
            return "\(p)PROFILE_ID=\(guid(profile))\(p)SUBSTACK_ID=\(guid(99))\(p)LAYER_V7ID=\(layer)\(p)ENABLED=TRUE\(p)CALC_IMPEDANCE=\(ohm)"
                + "\(p)TRACE_WIDTH=\(width)\(p)TRACE_MINWIDTH=1mil\(p)TRACE_MAXWIDTH=100mil\(p)DIFF_PAIR_GAP=\(gap)\(p)DIFF_PAIR_MINGAP=1mil\(p)DIFF_PAIR_MAXGAP=100mil"
        }
        return t + trace(0, 100, top, width: "9mil", gap: "5mil", ohm: "50.100000") + trace(1, 100, pwr, width: "10mil", gap: "5mil", ohm: "49.800000")
            + trace(2, 101, top, width: "5mil", gap: "6mil", ohm: "99.500000")
    }

    static func rule(_ kind: String, _ name: String, priority: Int, _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=\(name)"
            + "|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))" + extra
        let n = text.utf8.count + 1
        return [1, 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
    }

    public static var bytes: [UInt8] { board(drills: false) }

    /// PE8's drills: drill pairs Top–Bottom, Top–GND and PWR–Bottom; 6 through vias (Top–Bottom: 3 GND, 2 VCC, 1 without a net),
    /// 3 blind (Top–GND: 2 USB_P, 1 USB_N) and 2 buried (GND–PWR, no saved pair: GND), and a BackDrilling rule.
    public static var drillBytes: [UInt8] { board(drills: true) }

    static func board(drills: Bool) -> [UInt8] {
        func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
        // Drills: the legacy layer chain Top, Mid1 (GND), Mid2 (PWR), Bottom gives the renderer's copper stack (`Board.copperLayers`).
        let text = Array((boardText + (drills ? "|LAYER1NEXT=2|LAYER2PREV=1|LAYER2NEXT=3|LAYER3PREV=2|LAYER3NEXT=32|LAYER32PREV=3|LAYER32NEXT=0"
            + "|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM|LAYERPAIR1LOW=TOP|LAYERPAIR1HIGH=MID1|LAYERPAIR2LOW=MID2|LAYERPAIR2HIGH=BOTTOM" : "")).utf8) + [0]
        var rules = [rule("Clearance", "Clearance", priority: 1, "|GAP=10mil"),
                     rule("Width", "Width", priority: 1, "|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"),
                     rule("Width", "Width_1", priority: 2, "|MINLIMIT=6mil|MAXLIMIT=6mil|PREFEREDWIDTH=6mil")]
        if drills { rules.append(rule("BackDrilling", "BackDrill_HS", priority: 1, "|MAXSTUBLENGTH=8mil")) }
        var streams: [(String, [UInt8])] = [
            ("Board6/Header", [1, 0, 0, 0]),
            ("Board6/Data", le(text.count) + text),
            ("Rules6/Header", [UInt8(rules.count), 0, 0, 0]),
            ("Rules6/Data", rules.flatMap { $0 }),
        ]
        guard drills else { return TestCFB(streams).bytes }
        // Nets 0 GND, 1 VCC, 2 USB_P, 3 USB_N; via records (20 5.x): header, x, y, diameter, hole, start and end legacy layers.
        let nets = ["GND", "VCC", "USB_P", "USB_N"].flatMap { props("|NAME=\($0)") }
        func via(_ i: Int, net: Int?, start: UInt8, end: UInt8, hole: Int, pad: Int) -> [UInt8] {
            var record: [UInt8] = [74] + le(0x0C, 2) + le(net ?? 0xFFFF, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(-1)
            record += le(i * 1_000_000) + le(500_000) + le(pad) + le(hole) + [start, end]
            record += Array(repeating: 0, count: 75 - record.count)
            return [3] + le(record.count) + record
        }
        var vias: [UInt8] = []
        for (i, net) in [0, 0, 0, 1, 1, nil].enumerated() { vias += via(i, net: net, start: 1, end: 32, hole: 120_000, pad: 240_000) }
        for (i, net) in [2, 2, 3].enumerated() { vias += via(10 + i, net: net, start: 1, end: 2, hole: 50_000, pad: 100_000) }
        for i in 0..<2 { vias += via(20 + i, net: 0, start: 2, end: 3, hole: 80_000, pad: 160_000) }
        streams += [("Nets6/Data", nets), ("Vias6/Data", vias)]
        return TestCFB(streams).bytes
    }
}
