import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct PcbClassesTests {
    private func props(_ text: String) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
    }

    @Test(arguments: ["utf8", "unicode", "unmarked"])
    func encodedNamesMembersAndPairNets(encoding: String) async throws {
        func field(_ key: String, _ value: String) -> String {
            let units = value.utf16.map(String.init).joined(separator: ",")
            if encoding == "utf8" {
                return "|%uTf8%\(key)=\(value)|||\(key)=??|UNICODE__\(key)=65|%UTF8%\(key)=ignored"
            }
            return "|\(key)=??|unicode__\(key)=\(units)|UNICODE__\(key)=65"
        }
        let marker = encoding == "unmarked" ? "" : "|Unicode=ExIsTs"
        let row = field("NaMe", "高速") + field("m0", "正") + field("M1", "負") + "|UniqueId=CLASS000" + marker
        let pair = field("name", "差動") + field("PositiveNetName", "正") + field("NegativeNetName", "負") + "|UniqueId=PAIR0000" + marker
        let bytes = Data(TestCFB([
            ("Board6/Data", props("|LAYER1NAME=Top")),
            ("Classes6/Data", ["0", "1", "6"].flatMap { props("|kind=\($0)" + row) }),
            ("DifferentialPairs6/Data", props(pair)),
        ]).bytes)
        let document = try await PcbDocument(data: bytes), classes = document.board.classes
        let name = encoding == "unmarked" ? "??" : "高速"
        let members = encoding == "unmarked" ? ["??", "??"] : ["正", "負"]
        let expected = PcbClasses.Class(name: name, members: members, uniqueID: "CLASS000")
        #expect(classes.netClasses == [expected])
        #expect(classes.componentClasses == [expected] && classes.differentialPairClasses == [expected])
        #expect(classes.differentialPairs == [.init(name: encoding == "unmarked" ? "??" : "差動", positiveNet: members[0], negativeNet: members[1], uniqueID: "PAIR0000")])
        #expect(document.source.netClasses == [name: members] && classes.issues.isEmpty)
        let saved = try document.preservingData()
        #expect(saved == bytes)
        let reopened = try await PcbDocument(data: saved)
        #expect(reopened.board.classes == classes)
    }

    @Test(arguments: ["T", "t", "TRUE", "True", "F", "false", ""])
    func builtInAcceptsCommonBooleanSpellings(flag: String) throws {
        let bytes = Data(TestCFB([("Classes6/Data", props("|NAME=All Nets|KIND=0" + (flag.isEmpty ? "" : "|Superclass=\(flag)")))]).bytes)
        let classes = PcbClasses(cut: PcbRecordCut(try CompoundFile(data: bytes)))
        #expect(classes.netClasses.first?.builtIn == ["T", "TRUE"].contains(flag.uppercased()))
        #expect(classes.userNetClasses.isEmpty == ["T", "TRUE"].contains(flag.uppercased()))
    }

    @Test func decodesClassesPairsAndCountsUninterpretedKindsWithoutWriting() async throws {
        let rows = ["|Name=All Nets|Kind=0|Superclass=True|UniqueId=ALLNETS0|M0=P|M1=N",
                    "|NAME=Fast|KIND=0|UNIQUEID=FAST0000|M0=P|M1=N|M3=after gap",
                    "|NAME=ICs|KIND=1|M0=U1|M1=U2", "|NAME=DDR|KIND=6|M0=CLK",
                    "|NAME=unknown|KIND=99|M0=not a net", "|NAME=unknown2|KIND=99", "|NAME=layers|KIND=4"]
        let streams = [("Board6/Data", props("|LAYER1NAME=Top")),
                       ("cLaSsEs6/dAtA", rows.flatMap(props)),
                       ("dIfFeReNtIaLpAiRs6/dAtA", props("|Name=CLK|PositiveNetName=P|NegativeNetName=N|UniqueId=PAIR0000|GatherControl=TRUE"))]
        let bytes = Data(TestCFB(streams).bytes)
        var document = try await PcbDocument.$savesEcoChanges.withValue(false) { try await PcbDocument(data: bytes) }
        let classes = document.board.classes
        #expect(classes.netClasses == [.init(name: "All Nets", members: ["P", "N"], uniqueID: "ALLNETS0", builtIn: true),
                                       .init(name: "Fast", members: ["P", "N"], uniqueID: "FAST0000")])
        #expect(classes.componentClasses == [.init(name: "ICs", members: ["U1", "U2"])])
        #expect(classes.differentialPairClasses == [.init(name: "DDR", members: ["CLK"])])
        #expect(classes.differentialPairs == [.init(name: "CLK", positiveNet: "P", negativeNet: "N", uniqueID: "PAIR0000")])
        #expect(classes.issues == ["Uninterpreted Classes6 KIND records: 4: 1, 99: 2."])
        #expect(!classes.classesIncomplete && !classes.pairsIncomplete)
        #expect(document.source.netClasses == ["Fast": ["P", "N"]])
        #expect(try JSONDecoder().decode(PcbClasses.self, from: JSONEncoder().encode(classes)) == classes)
        let saved = try document.preservingData()
        #expect(saved == bytes)
        let reopened = try await PcbDocument(data: saved)
        #expect(reopened.board.classes == classes)
        #expect(document.board.hasSameContent(as: document.originalBoard))
        // ECO E2: class and pair edits save only behind `savesEcoChanges` (off here).
        document.board.classes.netClasses[1].members.append("other")
        #expect(!document.board.hasSameContent(as: document.originalBoard))
        #expect(throws: PcbWriteError.unsupported(PcbDocument.ecoChangeRefusal)) { try document.preservingData() }
        document.board = document.originalBoard
        document.board.classes.differentialPairs[0].positiveNet = "other"
        #expect(throws: PcbWriteError.unsupported(PcbDocument.ecoChangeRefusal)) { try document.preservingData() }
    }

    @Test func missingFieldsAndDamagedStreamsReportIssues() throws {
        let streams = [("Classes6/Data", props("|KIND=0") + props("|NAME=missing kind") + [255]),
                       ("DifferentialPairs6/Data", props("|NAME=incomplete|POSITIVENETNAME=P") + [255])]
        let classes = PcbClasses(cut: PcbRecordCut(try CompoundFile(data: Data(TestCFB(streams).bytes))))
        #expect(classes.netClasses.isEmpty && classes.differentialPairs.isEmpty)
        #expect(classes.issues.count == 5 && classes.classesIncomplete && classes.pairsIncomplete)
        #expect(classes.issues.contains("Class record 0 has no NAME."))
        #expect(classes.issues.contains("Uninterpreted Classes6 KIND records: <missing>: 1."))
        #expect(classes.issues.contains { $0.contains("Differential pair record 0 is missing") })
        #expect(PcbClasses().userNetClasses.isEmpty && Board().classes == PcbClasses())
    }

    @Test(arguments: [Reference.r2.path, "openrex-v1i1/design/OpenRex_V1I1_PCB.PcbDoc"])
    func corpusClassesAndPairNets(path: String) async throws {
        let file = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Missing PCB classes corpus: \(file.path)") }
        let cut = PcbRecordCut(try CompoundFile(contentsOf: file)), classes = PcbClasses(cut: cut)
        let urukul = path == Reference.r2.path
        #expect(classes.netClasses.count == (urukul ? 19 : 51))
        #expect(classes.componentClasses.count == (urukul ? 19 : 5))
        #expect(classes.differentialPairClasses.count == (urukul ? 1 : 3))
        #expect(classes.differentialPairs.count == (urukul ? 44 : 58))
        if urukul {
            #expect(classes.differentialPairs.first == .init(name: "CPCIS_CLK", positiveNet: "CPCIS_CLK_P", negativeNet: "CPCIS_CLK_N", uniqueID: "NGIQMSKD"))
        } else {
            #expect(classes.differentialPairs.first { $0.name == "DRAM_CLK0" } == .init(name: "DRAM_CLK0", positiveNet: "DRAM_CLK0_P", negativeNet: "DRAM_CLK0_N", uniqueID: "KARJBOSY"))
            #expect(classes.differentialPairClasses.first { $0.name == "DIFF100" }?.members.contains("DRAM_CLK0") == true)
        }
        #expect(classes.netClasses.contains { $0.name == "All Nets" && $0.builtIn })
        #expect(classes.componentClasses.contains { $0.name == "All Components" && $0.builtIn })
        #expect(classes.differentialPairClasses.contains { $0.name == "All Differential Pairs" && $0.builtIn })
        let pairs = try #require(cut.stream("DifferentialPairs6/Data"))
        #expect(classes.differentialPairs.count == pairs.records.count)
        for (pair, range) in zip(classes.differentialPairs, pairs.records) {
            let p = pairs.bytes.withUnsafeBytes { previewProperties(Data($0[range]), offset: 4) }
            #expect(pair.name == p["NAME"] && pair.positiveNet == p["POSITIVENETNAME"] && pair.negativeNet == p["NEGATIVENETNAME"] && pair.uniqueID == p["UNIQUEID"])
        }
        let document = try await PcbDocument(contentsOf: file)
        #expect(document.board.classes == classes)
        #expect(try document.preservingData() == Data(contentsOf: file))
    }

    @Test func urukulPairStemMismatchesAreSavedInTheSource() async throws {
        let file = try Corpus.file(.r2), document = try await PcbDocument(contentsOf: file)
        let stream = try #require(document.source.stream("DifferentialPairs6/Data"))
        let pairs = document.board.classes.differentialPairs
        #expect(stream.problems.isEmpty && stream.headerCount == 44 && pairs.count == 44)
        var mismatches = 0
        for (pair, range) in zip(pairs, stream.records) {
            let raw = stream.bytes.withUnsafeBytes { previewProperties(Data($0[range]), offset: 4) }
            #expect(pair.name == raw["NAME"] && pair.positiveNet == raw["POSITIVENETNAME"] && pair.negativeNet == raw["NEGATIVENETNAME"])
            #expect(pair.positiveNet.hasSuffix("_P") && pair.negativeNet.hasSuffix("_N"))
            let stem = String(pair.positiveNet.dropLast(2))
            #expect(stem == String(pair.negativeNet.dropLast(2)))
            if pair.name != stem {
                #expect(raw["NAME"] != stem && stem.hasPrefix("LVDS"))
                mismatches += 1
            }
        }
        // The file saves sixteen mismatched LVDS names; inspection must retain names used by rules/classes.
        #expect(mismatches == 16)
        let saved = try document.preservingData()
        #expect(saved == (try Data(contentsOf: file)))
        let reopened = try await PcbDocument(data: saved)
        #expect(reopened.board.classes.differentialPairs == pairs)
    }
}
