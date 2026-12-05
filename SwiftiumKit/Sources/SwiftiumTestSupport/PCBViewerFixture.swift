import Foundation

/// Native PCB record framing for the shared viewer, CLI and app regressions.
public enum PCBViewerFixture {
    /// One rule-driven and one manually sized pad on a square board; optional native rule overrides Settings.
    public static func maskBoard(nativeRule: Bool = false) -> Data {
        let board = "|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil"
        func pad(_ index: Int, mode: UInt8) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 120); p[0] = 1
            p.replaceSubrange(3..<13, with: [UInt8](repeating: 255, count: 10))
            for (at, value) in [(13, index * 3_000_000), (17, 5_000_000), (21, 1_000_000), (25, 1_000_000),
                                (29, 1_000_000), (33, 1_000_000), (37, 1_000_000), (41, 1_000_000), (90, 10_000)] {
                p.replaceSubrange(at..<at + 4, with: le(value))
            }
            p[49] = 2; p[50] = 2; p[51] = 2; p[60] = 1; p[101] = 1; p[102] = mode
            p.replaceSubrange(114..<118, with: le(0x0100_0001))
            return [2] + le(2) + [1, UInt8(48 + index)] + le(1) + [0] + le(5) + [4, 124, 38, 124, 48] + le(1) + [0] + le(p.count) + p + le(0)
        }
        var streams = [("Board6/Data", props(board)), ("Pads6/Data", pad(1, mode: 1) + pad(2, mode: 2))]
        if nativeRule { streams.append(("Rules6/Data", [13, 0] + props("|RULEKIND=SolderMaskExpansion|NAME=Native mask|PRIORITY=1|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|ENABLED=TRUE|EXPANSION=7mil"))) }
        return Data(TestCFB(streams).bytes)
    }

    public static func board() -> Data {
        let outline = [(0.0, 0.0), (10_000_000, 0), (10_000_000, 10_000_000), (0, 10_000_000)]
        let cut = [(2_000_000.0, 2_000_000.0), (4_000_000, 2_000_000), (4_000_000, 4_000_000), (2_000_000, 4_000_000)]
        let slot = cut.map { ($0.0 + 4_000_000, $0.1) }
        let board = "|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|VX0=0mil|VY0=0mil|VX1=1000mil|VY1=0mil|VX2=1000mil|VY2=1000mil|VX3=0mil|VY3=1000mil"
        let component = "|LAYER=TOP|SOURCEDESIGNATOR=U1|UNIQUEID=ABCDEFGH|PATTERN=Test|NAMEON=T|COMMENTON=T"
        let parameters = props("|PRIMITIVEID=ABCDEFGH|VARIANTGUID=|COUNT=3")
            + props("|NAME=Comment|VALUE=Controller") + props("|UNICODE=EXISTS|NAME=Maker|VALUE=wrong|UNICODE__VALUE=77,252,108,108,101,114")
            + props("|NAME=ComponentLink1URL|VALUE=https://example.com/part.pdf")
            + props("|PRIMITIVEID=ABCDEFGH|VARIANTGUID={VARIANT}|COUNT=1") + props("|NAME=Maker|VALUE=Variant only")
        let texts = [".Designator", ".Comment", ".Layer_Name", ".Board_Name", ".Print_Date", ".Revision", ".Maker"].enumerated().flatMap { i, text in textRecord(text, y: i * 500_000) }
        return Data(TestCFB([("Board6/Data", props(board)), ("Components6/Data", props(component)),
            ("PrimitiveParameters/Data", parameters), ("Texts6/Data", texts),
            ("Regions6/Data", region("|KIND=0|ISBOARDCUTOUT=TRUE|LAYER=KEEPOUT|KEEPOUT=TRUE|V7_LAYER=MULTILAYER", outline: cut)),
            ("BoardRegions/Data", region("|KIND=0|LAYER=TOP|ISBOARDCUTOUT=TRUE|OBJECTKIND=BoardRegion", outline: outline, holes: [slot]))]).bytes)
    }
    private static func le(_ value: Int, _ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    private static func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    private static func textRecord(_ text: String, y: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 44); p[0] = 1
        p.replaceSubrange(3..<7, with: [255,255,255,255]); p.replaceSubrange(9..<13, with: [255,255,255,255])
        p.replaceSubrange(17..<21, with: le(y)); p.replaceSubrange(21..<25, with: le(100_000)); p.replaceSubrange(36..<40, with: le(10_000))
        return [5] + le(p.count) + p + le(text.utf8.count + 1) + [UInt8(text.utf8.count)] + Array(text.utf8)
    }
    private static func region(_ properties: String, outline: [(Double, Double)], holes: [[(Double, Double)]] = []) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 18); p[0] = 56
        p.replaceSubrange(3..<13, with: [UInt8](repeating: 255, count: 10)); p.replaceSubrange(14..<16, with: le(holes.count, 2))
        p += props(properties)
        for ring in [outline] + holes {
            p += le(ring.count)
            for (x, y) in ring { p += le(Int(truncatingIfNeeded: x.bitPattern), 8) + le(Int(truncatingIfNeeded: y.bitPattern), 8) }
        }
        return [11] + le(p.count) + p
    }
}
