import Foundation

/// One Top layer, the S50 profile and its driven Width rule W50, beside a plain rule, as a generated PcbDoc.
public func profileBoard(secondRule: Bool = false) -> [UInt8] {
    func props(_ text: String) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0] }
    let board = "|V9_STACK_LAYER0_NAME=Top|V9_STACK_LAYER0_LAYERID=16777217|V9_STACK_LAYER0_COPTHICK=1.4mil"
        + "|V9_IMPEDANCEPROFILE0_ID={P1}|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50"
        + "|V9_TRACEIMPEDANCE0_PROFILE_ID={P1}|V9_TRACEIMPEDANCE0_LAYER_V7ID=16777217|V9_TRACEIMPEDANCE0_CALC_IMPEDANCE=49.5"
    let rules = [0, 0] + props("|RULEKIND=Width|NAME=W50|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=p1|IMPEDANCEPROFILEVALUE=50")
        + [0, 0] + props("|RULEKIND=Clearance|NAME=Plain")
        + (secondRule ? [0, 0] + props("|RULEKIND=Width|NAME=W50_Inner|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=p1|IMPEDANCEPROFILEVALUE=50") : [])
    return TestCFB([("Board6/Data", props(board)), ("Rules6/Data", rules)]).bytes
}
