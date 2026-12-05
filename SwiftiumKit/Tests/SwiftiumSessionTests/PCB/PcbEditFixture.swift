import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// A generated 4-layer PcbDoc: V9 stack rows with their legacy twins, two V9 impedance profiles (no stack XML) and three rules.
enum PcbEditFixture {
    static let top: UInt32 = 0x0100_0001, gnd: UInt32 = 0x0100_0002, pwr: UInt32 = 0x0100_0003, bottom: UInt32 = 0x0100_FFFF
    /// Name, V7 id, legacy n (nil for dielectrics), fields.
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
            // The dielectric below a copper row, as the legacy table keeps it.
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
            + trace(2, 101, top, width: "5mil", gap: "6mil", ohm: "99.500000") + trace(3, 100, 0x0100_0004, width: "5mil", gap: "5mil", ohm: "50.000000")
    }

    static func rule(_ kind: String, _ name: String, priority: Int, _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=\(name)"
            + "|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))" + extra
        let n = text.utf8.count + 1
        return [1, 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
    }

    static var data: Data {
        let text = Array(boardText.utf8) + [0]
        let rules = [rule("Clearance", "Clearance", priority: 1, "|GAP=10mil"),
                     rule("Width", "Width", priority: 1, "|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"),
                     rule("Width", "Width_1", priority: 2, "|MINLIMIT=6mil|MAXLIMIT=20mil|PREFEREDWIDTH=8mil")]
        return Data(TestCFB([
            ("Board6/Header", [1, 0, 0, 0]),
            ("Board6/Data", (0..<4).map { UInt8(truncatingIfNeeded: text.count >> (8 * $0)) } + text),
            ("Rules6/Header", [UInt8(rules.count), 0, 0, 0]),
            ("Rules6/Data", rules.flatMap { $0 }),
        ]).bytes)
    }

    static func write(in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try data.write(to: file)
        return file
    }
}
