import Foundation
import SwiftiumModel
import Testing
@testable import AltiumFormats

@Test func rulesDecodeCommonKeysPrimaryValuesAndKeepRawKeys() {
    let rules = PcbRules(records: [
        ["RULEKIND": "Clearance", "NAME": "Pads", "ENABLED": "TRUE", "PRIORITY": "2", "SCOPE1EXPRESSION": "IsPad",
         "SCOPE2EXPRESSION": "All", "GAP": "10mil", "NETSCOPE": "DifferentNets", "UNIQUEID": "ABCDEFGH"],
        ["RULEKIND": "Width", "NAME": "W", "ENABLED": "FALSE", "MINLIMIT": "5mil", "MAXLIMIT": "bad", "TOP_MINWIDTH": "4mil"],
        ["RULEKIND": "SMDToCorner", "NAME": "S", "DISTANCE": "78740"],
        ["RULEKIND": "Mystery", "NAME": "M", "X": "1"],
    ])
    #expect(rules.rules.map(\.category) == [.electrical, .routing, .smt, .other])
    let clearance = rules.rules[0]
    #expect(clearance.priority == 2 && clearance.enabled && clearance.scope1 == "IsPad")
    #expect(clearance.constraints.map(\.key) == ["Gap", "Net scope"])
    #expect(clearance.constraints[0].value.hasPrefix("10 mil"))
    #expect(clearance.raw.map(\.key) == ["UNIQUEID"])
    // An unreadable documented value stays raw; per-layer keys stay raw.
    #expect(!rules.rules[1].enabled && rules.rules[1].constraints.map(\.key) == ["Min"])
    #expect(rules.rules[1].raw.map(\.key) == ["MAXLIMIT", "TOP_MINWIDTH"])
    #expect(rules.rules[2].constraints.first?.value.hasPrefix("7") == true)
    #expect(rules.rules[3].raw.map(\.key) == ["X"] && rules.count(.other) == 1)
}

/// Creepage: CHECKDISTANCE (Altium's key, Confirmed) is the Distance; the older Swiftium guesses DISTANCE and GAP
/// and the two flags still decode to labels; VOLTAGE stays raw.
@Test func creepageDecodesItsDistanceAndFlags() {
    let rules = PcbRules(records: [["RULEKIND": "Creepage", "NAME": "C", "CHECKDISTANCE": "10mil", "DISTANCE": "50mil", "GAP": "40mil",
                                    "APPLYTOPOLYGONPOUR": "FALSE", "IGNOREINTERNALLAYERS": "TRUE", "VOLTAGE": "100"]])
    let rule = rules.rules[0]
    #expect(rule.constraints.map(\.key) == ["Distance", "Distance (old key)", "Gap (old key)", "Apply to polygon pour", "Ignore internal layers"], "\(rule.constraints)")
    #expect(rule.constraints[0].value.hasPrefix("10 mil") && rule.constraints[1].value.hasPrefix("50 mil") && rule.constraints[3].value == "No"
            && rule.constraints[4].value == "Yes", "\(rule.constraints)")
    #expect(Set(rule.raw.map(\.key)) == ["VOLTAGE"], "\(rule.raw)")
}

/// DF-1775: the Creepage record Altium 26.1.1 saved in (`CHECKDISTANCE=10mil` its only constraint key) reads its
/// Distance and writes back byte for byte, also when rebuilt from its records (the `rules import` path).
@Test func altiumCreepageRecordRoundTripsWithCheckDistance() throws {
    let line = "RULEKIND=Creepage|SCOPE1EXPRESSION=InNet('GND')|SCOPE2EXPRESSION=InNet('GND_ISO')|NAME=AMQ_Creepage|ENABLED=TRUE|PRIORITY=1|CHECKDISTANCE=10mil"
    let file = try PcbRuleFile(data: Data((line + "\r\n").utf8))
    #expect(file.rules.rules[0].constraints.map(\.key) == ["Distance"] && file.rules.rules[0].constraints[0].value.hasPrefix("10 mil"), "\(file.rules.rules[0].constraints)")
    #expect(file.rules.rules[0].native.map(\.key).last == "CHECKDISTANCE")
    let rebuilt = try PcbRuleFile(records: file.records)
    #expect(rebuilt.data == file.data && String(decoding: rebuilt.data, as: UTF8.self).contains("|CHECKDISTANCE=10mil"))
}
