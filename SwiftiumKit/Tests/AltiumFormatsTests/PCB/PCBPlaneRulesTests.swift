import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

@Test func planeRulesImportOnlyEvidencedUnaryNetScopes() async throws {
    func record(_ text:String) -> [UInt8] {
        let count = text.utf8.count+1
        return [6,0] + (0..<4).map { UInt8(truncatingIfNeeded:count >> ($0*8)) } + Array(text.utf8) + [0]
    }
    var records: [UInt8] = []
    for kind in ["PlaneClearance","PlaneConnect"] {
        for scope in ["AnyNet","DifferentNets","SameNetOnly"] {
            records += record("|RULEKIND=\(kind)|NETSCOPE=\(scope)|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|CLEARANCE=9.8425mil|PLANECONNECTSTYLE=Direct")
        }
    }
    records += record("|RULEKIND=PlaneConnect|NETSCOPE=DifferentNets|LAYERKIND=AdjacentLayers")
    records += record("|RULEKIND=PlaneConnect|NETSCOPE=DifferentNets|PAD.PLANECONNECTSTYLE=Direct")
    let document = try await PcbDocument(data:Data(TestCFB([("Board6/Data",[1,0,0,0,0]),("Rules6/Data",records)]).bytes))
    #expect(document.board.planeRules.map(\.supported) == [true,true,false,true,true,false,false,true])
    #expect(document.board.planeRules[1].clearance == 98_425)
    #expect(document.board.planeRules[7].scope == "(All) and IsPad" && document.board.planeRules[7].style == "Direct")
}

/// an advanced PlaneConnect rule (FOAK `DM3370`: pads Relief, vias Direct) saves `PAD.`/`VIA.` sets and no
/// plain set; each set becomes a row scoped to its object type. Writes still refuse plane-rule edits.
@Test func advancedPlaneConnectRuleDecodesOneRowPerObjectSet() async throws {
    let text = "|RULEKIND=PlaneConnect|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=InNet('GND')|SCOPE2EXPRESSION=All|NAME=PlaneConnect|ENABLED=TRUE|PRIORITY=1"
        + "|PAD.PLANECONNECTSTYLE=Relief|PAD.RELIEFEXPANSION=20mil|PAD.RELIEFENTRIES=2|PAD.RELIEFCONDUCTORWIDTH=10mil|PAD.RELIEFAIRGAP=12mil"
        + "|VIA.PLANECONNECTSTYLE=Direct|VIA.RELIEFEXPANSION=20mil|VIA.RELIEFENTRIES=4|VIA.RELIEFCONDUCTORWIDTH=10mil|VIA.RELIEFAIRGAP=10mil"
    let count = text.utf8.count+1
    let record = [UInt8(6),0] + (0..<4).map { UInt8(truncatingIfNeeded:count >> ($0*8)) } + Array(text.utf8) + [0]
    let bytes = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Rules6/Data",record)]).bytes)
    var document = try await PcbDocument(data:bytes)
    #expect(document.board.planeRules == [
        .init(name:"PlaneConnect",scope:"(InNet('GND')) and IsPad",style:"Relief",expansion:200_000,airGap:120_000,conductorWidth:100_000,entries:2),
        .init(name:"PlaneConnect",scope:"(InNet('GND')) and IsVia",style:"Direct",expansion:200_000,airGap:100_000,conductorWidth:100_000,entries:4)])
    #expect(try document.preservingData() == bytes)
    document.board.planeRules[1].style = "Relief"
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
}

@Test func planeRuleImportIsTypedAndPreservingWritesRefuseEdits() async throws {
    let text = "|RULEKIND=PlaneConnect|NAME=GND pads|PRIORITY=2|SCOPE1EXPRESSION=InNet('GND') and IsPad|SCOPE2EXPRESSION=All|ENABLED=TRUE|PLANECONNECTSTYLE=Relief|RELIEFEXPANSION=3mil|RELIEFAIRGAP=2mil|RELIEFCONDUCTORWIDTH=4mil|RELIEFENTRIES=4"
    let count = text.utf8.count+1
    let record = [UInt8(6),0] + (0..<4).map { UInt8(truncatingIfNeeded:count >> ($0*8)) } + Array(text.utf8) + [0]
    let bytes = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Rules6/Data",record)]).bytes)
    var document = try await PcbDocument(data:bytes)
    #expect(document.board.planeRules == [.init(name:"GND pads",scope:"InNet('GND') and IsPad",priority:2,style:"Relief",expansion:30000,airGap:20000,conductorWidth:40000,entries:4)])
    #expect(try document.preservingData() == bytes)
    document.board.planeRules[0].expansion = 10000
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
}

/// B224: Swiftium's new library pads have a 63-byte geometry block (pad 1, `AMQFoot`); the plane-cache
/// fields past it read as 0 (rule-driven, as Altium's re-save writes them), while a stored 2 (manual) still refuses.
@Test func shortPadBlockHasDefaultPlaneCacheState() async throws {
    let short: [UInt8] = [
        0x01, 0x0c, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0xc0, 0x27, 0x09, 0x00, 0x80, 0x1a, 0x06, 0x00, 0xc0, 0x27, 0x09, 0x00, 0x80, 0x1a, 0x06, 0x00, 0xc0,
        0x27, 0x09, 0x00, 0x80, 0x1a, 0x06, 0x00, 0x90, 0xd0, 0x03, 0x00, 0x02, 0x02, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
    ]
    func pad(_ main: [UInt8]) -> [UInt8] {
        func block(_ bytes: [UInt8]) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> ($0 * 8)) } + bytes }
        return [2] + block([1, 0x31]) + block([0]) + block([4, 124, 38, 124, 48]) + block([0]) + block(main) + block([])
    }
    func issues(_ main: [UInt8]) async throws -> [String] {
        try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Pads6/Data", pad(main))]).bytes)).board.planeIssues
    }
    #expect(short.count == 63)
    #expect(try await issues(short).isEmpty)
    var manual = short + [UInt8](repeating: 0, count: 51)
    manual[96] = 2
    #expect(try await issues(manual) == ["Plane connection settings saved per object in Pads6/Data are not applied; plane rules decide"])
}
