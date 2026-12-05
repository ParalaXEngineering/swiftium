import Foundation

/// The Contraintes board's design as saved rules: Default, three classes (Power, HighSpeed, I2C), the USB pair in HighSpeed,
/// a VBUS net rule, a profile-driven pair width, a class clearance, I2C and USB length limits, and one rule with another scope.
public let constraintFixtureRules: [[String: String]] = {
    func rule(_ name: String, _ kind: String, _ priority: Int, _ scope: String, _ second: String = "All", _ values: [String: String] = [:]) -> [String: String] {
        ["NAME": name, "RULEKIND": kind, "PRIORITY": String(priority), "ENABLED": "TRUE", "SCOPE1EXPRESSION": scope, "SCOPE2EXPRESSION": second]
            .merging(values) { $1 }
    }
    func width(_ a: String, _ b: String, _ c: String) -> [String: String] { ["MINLIMIT": a, "PREFEREDWIDTH": b, "MAXLIMIT": c] }
    return [
        rule("W_USB", "Width", 1, "InDifferentialPair('USB')", "All", width("7.874mil", "7.874mil", "7.874mil")
            .merging(["IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "{P1}"]) { $1 }),
        rule("W_VBUS", "Width", 2, "InNet('VBUS')", "All", width("19.685mil", "31.496mil", "59.055mil")),
        rule("W_Power", "Width", 3, "InNetClass('Power')", "All", width("11.811mil", "19.685mil", "39.37mil").merging(["UNIQUEID": "WPOWER01"]) { $1 }),
        rule("W_I2C", "Width", 4, "InNetClass('I2C')", "All", width("5.906mil", "7.874mil", "11.811mil")),
        rule("W_Default", "Width", 5, "All", "All", width("5.906mil", "7.874mil", "19.685mil")),
        rule("W_U1", "Width", 6, "InComponent('U1')", "All", width("10mil", "10mil", "10mil")),
        rule("C_Power", "Clearance", 1, "InNetClass('Power')", "InNetClass('HighSpeed')", ["GAP": "11.811mil"]),
        rule("C_Default", "Clearance", 2, "All", "All", ["GAP": "5.906mil"]),
        rule("L_I2C", "Length", 1, "InNetClass('I2C')", "All", ["MINLIMIT": "0mil", "MAXLIMIT": "4724.4094mil"]),
        rule("M_USB", "MatchedLengths", 1, "InDifferentialPair('USB')", "All", ["TOLERANCE": "5.906mil"]),
        rule("M_SCL", "MatchedLengths", 2, "InNet('SCL')", "All", ["TOLERANCE": "3.937mil"]),
        rule("V_Default", "RoutingVias", 1, "All", "All", ["MINHOLEWIDTH": "7.874mil", "HOLEWIDTH": "11.811mil", "MAXHOLEWIDTH": "19.685mil",
                                                           "MINWIDTH": "15.748mil", "WIDTH": "23.622mil", "MAXWIDTH": "31.496mil", "VIASTYLE": "Through Hole"]),
        rule("D_USB", "DiffPairsRouting", 1, "InDifferentialPair('USB')", "All", ["MINLIMIT": "5mil", "MOSTFREQGAP": "6mil", "MAXLIMIT": "7mil",
                                                                               "MAXUNCOUPLEDLENGTH": "500mil"]),
        rule("SMD_Corner", "SMDToCorner", 1, "All", "All", ["DISTANCE": "50000"]),
    ]
}()

/// The fixture's rules, classes, pair and USB_90 profile as a generated PcbDoc.
public func constraintFixtureBoard() -> [UInt8] {
    func props(_ text: String) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0] }
    let board = "|LAYER1NAME=Top|V9_IMPEDANCEPROFILE0_ID={P1}|V9_IMPEDANCEPROFILE0_NAME=USB_90|V9_IMPEDANCEPROFILE0_IMPEDANCE=90"
    let rules = constraintFixtureRules.flatMap { [0, 0] + props($0.map { "|\($0.key)=\($0.value)" }.sorted().joined()) }
    let classes = ["|NAME=Power|KIND=0|M0=+3V3|M1=VBUS|M2=GND", "|NAME=HighSpeed|KIND=0|M0=D+|M1=D-", "|NAME=I2C|KIND=0|M0=SCL|M1=SDA"].flatMap(props)
    return TestCFB([("Board6/Data", props(board)), ("Rules6/Data", rules), ("Classes6/Data", classes),
                    ("DifferentialPairs6/Data", props("|NAME=USB|POSITIVENETNAME=D+|NEGATIVENETNAME=D-"))]).bytes
}
