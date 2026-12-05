import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct PcbRuleFileTests {
    static let clearance = "|SELECTION=FALSE|LAYER=UNKNOWN|RULEKIND=Clearance|NETSCOPE=DifferentNets|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All"
        + "|NAME=Clearance|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=ABCDEFGH|GAP=10mil|GENERICCLEARANCE=10mil|FUTUREKEY=x"
    static let width = "|RULEKIND=Width|SCOPE1EXPRESSION=InNetClass('Power')|NAME=Width \u{B5}|ENABLED=FALSE|PRIORITY=2|UNIQUEID=BCDEFGHI|MINLIMIT=5mil|PREFEREDWIDTH=8mil|MAXLIMIT=20mil"

    /// Altium's export form: no leading `|`.
    static func exported(_ lines: [String]) -> Data { bytes(lines.map { String($0.dropFirst()) }) }

    static func bytes(_ lines: [String], _ end: String = "\r\n") -> Data {
        lines.reduce(into: Data()) { $0 += $1.data(using: .windowsCP1252)!; $0 += Data(end.utf8) }
    }

    @Test func crlfRoundTripIsByteIdenticalAndKeepsUnknownKeysAndWindows1252() throws {
        let data = Self.bytes([Self.clearance, Self.width])
        #expect(data.contains(0xB5))
        let file = try PcbRuleFile(data: data)
        #expect(file.data == data)
        #expect(file.rules.rules.map(\.name) == ["Clearance", "Width \u{B5}"])
        #expect(file.rules.rules.map(\.kind) == ["Clearance", "Width"] && file.rules.rules.map(\.index) == [0, 1])
        #expect(file.rules.rules[1].enabled == false && file.rules.rules[1].priority == 2 && file.rules.rules[1].scope1 == "InNetClass('Power')")
        #expect(file.rules.rules[0].native.map(\.key).last == "FUTUREKEY")
        // The same decoder as Rules6: a record's rules equal the line's.
        #expect(try PcbRuleFile(records: file.records).data == Self.exported([Self.clearance, Self.width]))
    }

    @Test func altiumExportFormReadsAndIsWritten() throws {
        let data = Self.exported([Self.clearance, Self.width])
        #expect(data.first == UInt8(ascii: "S"))
        let file = try PcbRuleFile(data: data)
        #expect(file.data == data)
        #expect(file.records[0] == Data(Self.clearance.utf8))  // the Rules6 form, leading `|` restored
        #expect(file.rules.rules.map(\.name) == ["Clearance", "Width \u{B5}"])
        #expect(try PcbRuleFile(records: file.records).data == data)
    }

    /// B1700: Altium ends every exported line with 0xB6 and writes an empty value as one space.
    @Test func nativeTerminatorByteAndOneSpaceEmptyRead() throws {
        let native = [Self.clearance.replacingOccurrences(of: "COMMENT=", with: "COMMENT= "), Self.width + "|COMMENT= "]
        let data = Self.bytes(native.map { String($0.dropFirst()) + "\u{B6}" })
        let file = try PcbRuleFile(data: data)
        #expect(file.data == data)
        #expect(file.records[0] == Data(Self.clearance.utf8))
        #expect(file.records[1] == (Self.width + "|COMMENT=").data(using: .windowsCP1252)!)
        #expect(file.rules.rules[0].native.map(\.key).last == "FUTUREKEY" && file.rules.rules[0].native.last?.value == "x")
        #expect(file.rules.rules[1].native.map(\.key).last == "COMMENT" && file.rules.rules[1].native.last?.value == "")
    }

    @Test func lfAndEmptyLinesRead() throws {
        let file = try PcbRuleFile(data: Self.bytes(["", Self.clearance, "", Self.width], "\n"))
        #expect(file.records.count == 2)
        #expect(file.data == Self.bytes(["", Self.clearance, "", Self.width], "\n"))  // the bytes read, not normalized
        #expect(try PcbRuleFile(records: file.records).data == Self.exported([Self.clearance, Self.width]))
        let bare = Data(Self.clearance.utf8)
        #expect(try PcbRuleFile(data: bare).records.count == 1 && PcbRuleFile(data: bare).data == bare)  // no final line break
    }

    @Test func exportRefusesAStreamThatDoesNotCutCleanlyOrCountsWrong() async throws {
        func text(_ t: String) -> [UInt8] { [UInt8(t.utf8.count + 1), 0, 0, 0] + Array(t.utf8) + [0] }
        let good = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]),
            ("Rules6/Header", [1, 0, 0, 0]), ("Rules6/Data", [2, 0] + text(Self.clearance))]).bytes))
        #expect(try PcbRuleFile(document: good).records.count == 1)
        let wrongCount = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]),
            ("Rules6/Header", [2, 0, 0, 0]), ("Rules6/Data", [2, 0] + text(Self.clearance))]).bytes))
        #expect(throws: (any Error).self) { try PcbRuleFile(document: wrongCount) }
        let torn = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]),
            ("Rules6/Header", [1, 0, 0, 0]), ("Rules6/Data", [2, 0] + text(Self.clearance) + [9, 9])]).bytes))
        #expect(throws: (any Error).self) { try PcbRuleFile(document: torn) }
    }

    @Test func prioritiesAreSetInPlace() throws {
        let file = try PcbRuleFile(data: Self.bytes([Self.clearance, Self.width]))
        let set = try file.settingPriorities([1, 5])
        #expect(set.rules.rules.map(\.priority) == [1, 5])
        #expect(set.records[0] == file.records[0])
        #expect(String(decoding: set.records[1], as: UTF8.self).contains("|PRIORITY=5|"))
        #expect(throws: (any Error).self) { try PcbRuleFile(records: [Data("|RULEKIND=Width|NAME=W".utf8)]).settingPriorities([1]) }
        // A repeated or twin PRIORITY is refused even when the first value already matches.
        for extra in ["|PRIORITY=9", "|%UTF8%PRIORITY=9"] {
            #expect(throws: (any Error).self) { try PcbRuleFile(records: [Data(("|RULEKIND=Width|NAME=W|PRIORITY=1" + extra).utf8)]).settingPriorities([1]) }
        }
    }

    static let refused: [Data] = {
        let line = Array((clearance + "\r\n").utf8)
        let texts: [[UInt8]] = [
            Array("DRC Rules Export File for PCB: x.PcbDoc\r\nRuleKind=Width|RuleName=Width|Scope=All|Minimum=5mil\r\n".utf8),
            [0xEF, 0xBB, 0xBF] + line,
            [0xFF, 0xFE] + line,
            line + Array("|NAME=".utf8) + [0],
            Array("=x|RULEKIND=Clearance|NAME=x\r\n".utf8),
            Array("|RULEKIND=Clearance|NAME=x|garbage\r\n".utf8),
            Array("|NAME=x|PRIORITY=1\r\n".utf8),
            Array("|RULEKIND=Clearance|PRIORITY=1\r\n".utf8),
            Array("|RECORD=Board|RULEKIND=Clearance|NAME=x\r\n".utf8),
            Array("|RULEKIND=Clearance|NAME=x\ry\r\n".utf8),
        ]
        return texts.map { Data($0) }
    }()

    @Test(arguments: refused)
    func refusesWhatIsNotAnExportRulesFile(_ data: Data) {
        #expect(throws: LibraryError.self) { try PcbRuleFile(data: data) }
    }

    @Test func recordsWithLineBreaksAreRefused() {
        #expect(throws: LibraryError.self) { try PcbRuleFile(records: [Data((Self.clearance + "\r\n").utf8)]) }
        #expect(throws: LibraryError.self) { try PcbRuleFile(records: [Data((Self.clearance + "\n" + Self.width).utf8)]) }
    }
}
