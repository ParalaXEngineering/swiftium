import Foundation
import SwiftiumModel

/// A generated 4-layer PcbDoc for the rule editor: nets with classes Power and Analog, pair USB, three components, tracks on L1
/// and L4, three Clearance rules (the second scoped USB on L1 against Power or VBUS, with a 7-type clearance matrix) and a
/// Width rule on Power.
public enum RuleEditorBoard {
    static let nets = ["VBUS", "VBAT", "VBAT_SENSE", "GND", "+3V3", "USB_P", "USB_N", "SDA", "SCL"]
    static let words = ["Track", "SMDPad", "THPad", "Via", "Poly", "Text", "Hole"]

    private static func le(_ value: Int, _ size: Int = 4) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    private static func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    private static func track(layer: UInt8, net: Int, _ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int, width: Int = 100_000) -> [UInt8] {
        let payload = [layer] + le(0x0C, 2) + le(net, 2) + le(0xFFFF, 2) + le(0xFFFF, 2) + le(-1) + le(x1) + le(y1) + le(x2) + le(y2) + le(width)
        return [4] + le(payload.count) + payload
    }
    private static func rule(_ kind: String, _ name: String, priority: Int, scope1: String, scope2: String = "All", _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=DifferentNets|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope1)|SCOPE2EXPRESSION=\(scope2)"
            + "|NAME=\(name)|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(String(name.uppercased().filter(\.isLetter).prefix(8)))" + extra
        return le(PcbRuleSchema.kind(kind)?.ordinal ?? 0, 2) + props(text)
    }
    /// Lower-triangular overrides in saved order (`first` the row word): 6 mil copper, 12 mil polygons, 0 (unchecked) text.
    static var matrix: String {
        words.indices.flatMap { i in (0...i).map { j in
            let ticks = words[i] == "Text" || words[j] == "Text" ? 0 : words[i] == "Poly" || words[j] == "Poly" ? 120_000 : words[i] == "Via" ? 70_000 : 60_000
            return "ClearanceObj_\(words[i])-ClearanceObj_\(words[j]):\(ticks)"
        } }.joined(separator: ";")
    }

    public static var bytes: [UInt8] {
        let board = "|LAYER1NAME=L1|LAYER2NAME=L2|LAYER3NAME=L3|LAYER32NAME=L4|VX0=0mil|VY0=0mil|VX1=2000mil|VY1=0mil|VX2=2000mil|VY2=1200mil|VX3=0mil|VY3=1200mil"
        var tracks: [UInt8] = []
        for (n, _) in nets.enumerated() {
            let y = 1_000_000 + n * 1_100_000
            for k in 0..<(n % 3 + 2) {
                let x = 1_000_000 + k * 5_000_000
                tracks += track(layer: k.isMultiple(of: 2) ? 1 : 32, net: n, x, y, x + 4_500_000, y + (k % 2) * 400_000)
            }
        }
        let classes = props("|NAME=Power|KIND=0|M0=VBUS|M1=VBAT|M2=GND|M3=+3V3|UNIQUEID=POWERCLS") + props("|NAME=Analog|KIND=0|M0=VBAT_SENSE|UNIQUEID=ANALOGCL")
            + props("|NAME=All Nets|KIND=0|SUPERCLASS=TRUE|UNIQUEID=ALLNETSC")
        let components = props("|LAYER=TOP|SOURCEDESIGNATOR=J1|PATTERN=USB-C|X=200mil|Y=600mil") + props("|LAYER=TOP|SOURCEDESIGNATOR=U1|PATTERN=QFN32|X=1000mil|Y=600mil")
            + props("|LAYER=BOTTOM|SOURCEDESIGNATOR=R1|PATTERN=R0402|X=1600mil|Y=300mil")
        let gap = "|GAP=8mil|GENERICCLEARANCE=8mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE"
        let rules = [
            rule("Clearance", "Clearance_HV", priority: 1, scope1: "InNetClass('Power')", "|GAP=20mil|GENERICCLEARANCE=20mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
            rule("Clearance", "USB_Power_Clearance", priority: 2, scope1: "InDifferentialPair('USB') and OnLayer('L1')",
                 scope2: "InNetClass('Power') or InNet('VBUS')", gap + "|OBJECTCLEARANCES=" + matrix),
            rule("Clearance", "Clearance", priority: 3, scope1: "All", "|GAP=6mil|GENERICCLEARANCE=6mil|IGNOREPADTOPADCLEARANCEINFOOTPRINT=FALSE|OBJECTCLEARANCES="),
            rule("Width", "Width_Power", priority: 1, scope1: "InNetClass('Power')", "|MINLIMIT=10mil|MAXLIMIT=40mil|PREFEREDWIDTH=20mil"),
            rule("Width", "Width", priority: 2, scope1: "All", "|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=8mil"),
        ]
        return TestCFB([
            ("Board6/Data", props(board)),
            ("Nets6/Data", nets.flatMap { props("|NAME=\($0)") }),
            ("Classes6/Data", classes),
            ("DifferentialPairs6/Data", props("|NAME=USB|POSITIVENETNAME=USB_P|NEGATIVENETNAME=USB_N|UNIQUEID=USBPAIR0")),
            ("Components6/Data", components),
            ("Tracks6/Data", tracks),
            ("Rules6/Header", le(rules.count)),
            ("Rules6/Data", rules.flatMap { $0 }),
        ]).bytes
    }
}
