import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// eco-place E3 P2 (eco-sync-plan Writer table): an appended component's Components6 record, cloned from a board sibling.
@Suite struct PcbPreservingWriterTests {
    static func record(_ document: PcbDocument, _ ordinal: Int) throws -> String {
        let stream = try #require(document.source.stream("Components6/Data"))
        return stream.bytes.withUnsafeBytes { String(decoding: $0[stream.records[ordinal]].dropFirst(4), as: UTF8.self) }
    }

    @Test func appendedComponentRecordRewritesAndBlanksTheTemplateKeys() async throws {
        let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("bunny-brain unavailable (SWIFTIUM_CORPUS)") }
        let data = try Data(contentsOf: url)
        let source = try await PcbDocument(data: data)
        let count = source.board.components.count
        let template = try Self.record(source, try #require(source.componentTemplateSlotForTest()))
        var next = source
        let id = next.board.components.append(Component(layer: PcbLayer(0x0100_FFFF), x: 12_345_678, y: -20_000, rotation: 90, designator: "Q99", pattern: "SOT23_NEW",
                                                        uniqueID: "ABCDEFGH", primitivesLocked: true))
        let reopened = try await PcbDocument(data: try next.verifiedPreservingData())
        #expect(reopened.board.components.count == count + 1)
        let last = try #require(Array(reopened.board.components.ids).last)
        let c = try #require(reopened.board.components[last])
        #expect(c == next.board.components[id]!, "\(c)")
        let record = try Self.record(reopened, count)
        #expect(record.contains("|LAYER=BOTTOM|") && record.contains("|X=1234.5678mil|") && record.contains("|Y=-2mil|") && record.contains("|PATTERN=SOT23_NEW|")
                && record.contains("|UNIQUEID=ABCDEFGH|") && record.contains("|SOURCEDESIGNATOR=Q99|"), "\(record)")
        // The template part's library and identity keys are kept as keys, blanked.
        for key in ["SOURCEFOOTPRINTLIBRARY", "FOOTPRINTDESCRIPTION", "SOURCELIBREFERENCE", "SOURCECOMPONENTLIBRARY", "VAULTGUID", "ITEMGUID", "HEIGHT"]
        where template.contains("|\(key)=") {
            #expect(record.contains("|\(key)=|") || record.hasSuffix("|\(key)=") || record.contains("|\(key)=\0"), "\(key): \(record)")
        }
        // Every opened record keeps its bytes.
        for i in 0..<count { #expect(try Self.record(reopened, i) == Self.record(source, i)) }
        // Gate off: the save refuses with the sentence.
        var closed = try await PcbDocument.$savesEcoPlacements.withValue(false) { try await PcbDocument(data: data) }
        _ = closed.board.components.append(Component(layer: PcbLayer(0x0100_0001), x: 0, y: 0, rotation: 0, designator: "Q99", pattern: "X", uniqueID: "ABCDEFGH"))
        #expect(throws: PcbWriteError.unsupported(PcbDocument.ecoPlacementRefusal)) { _ = try closed.preservingData() }
    }

    /// pcb-paste C2: an appended component carrying its source's record (`Board.placedComponentRecords`, a canvas paste) clones
    /// it: X, UNIQUEID, SOURCEDESIGNATOR and SOURCEUNIQUEID rewritten, the library keys and HEIGHT kept (nothing blanked), every
    /// opened record byte for byte; with the gate off the save refuses with the paste sentence.
    @Test func pastedComponentRecordClonesItsSource() async throws {
        let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("bunny-brain unavailable (SWIFTIUM_CORPUS)") }
        let data = try Data(contentsOf: url)
        let source = try await PcbDocument(data: data)
        let count = source.board.components.count, slot = try #require(source.componentTemplateSlotForTest())
        let stream = try #require(source.source.stream("Components6/Data")), raw = try Self.record(source, slot)
        let bytes = stream.bytes.withUnsafeBytes { Data($0[stream.records[slot]]) }
        var row = try #require(source.board.components[ComponentID(source.board.document, UInt32(slot))!])
        row.x += 5_000_000; row.designator = "ZZ1"; row.sourceDesignator = "ZZ1"; row.uniqueID = "PASTEDID"; row.sourceUniqueID = ""
        var next = source
        next.board.placedComponentRecords[next.board.components.append(row).slot] = bytes
        let reopened = try await PcbDocument(data: try next.verifiedPreservingData())
        let last = try #require(Array(reopened.board.components.ids).last)
        #expect(reopened.board.components.count == count + 1 && reopened.board.components[last] == row, "\(String(describing: reopened.board.components[last]))")
        let record = try Self.record(reopened, count)
        func value(_ text: String, _ key: String) -> String? { text.split(separator: "|").first { $0.hasPrefix(key + "=") }.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\0")) } }
        #expect(value(record, "UNIQUEID") == "UNIQUEID=PASTEDID" && value(record, "SOURCEDESIGNATOR") == "SOURCEDESIGNATOR=ZZ1", "\(record)")
        if value(raw, "SOURCEUNIQUEID") != nil { #expect(value(record, "SOURCEUNIQUEID") == "SOURCEUNIQUEID=") }
        let kept = ["SOURCEFOOTPRINTLIBRARY", "FOOTPRINTDESCRIPTION", "SOURCELIBREFERENCE", "SOURCECOMPONENTLIBRARY", "HEIGHT", "SOURCEDESCRIPTION"].filter { value(raw, $0) != nil }
        #expect(!kept.isEmpty && kept.allSatisfy { value(record, $0) == value(raw, $0) }, "\(kept) \(record)")
        for i in 0..<count { #expect(try Self.record(reopened, i) == Self.record(source, i)) }
        var closed = try await PcbDocument.$savesEcoPlacements.withValue(false) { try await PcbDocument(data: data) }
        closed.board.placedComponentRecords[closed.board.components.append(row).slot] = bytes
        #expect(throws: PcbWriteError.unsupported(PcbDocument.pastedComponentRefusal)) { _ = try closed.preservingData() }
    }

    /// B1768: a Mechanical or Jumper U1 is not a template; the placed component clones the Standard U2 (no kind key) and reopens
    /// in the Pick Place. With U2 Graphical (still in the BOM) no component qualifies and the save refuses with the template sentence.
    @Test(arguments: ["|COMPONENTKIND=1", "|COMPONENTKIND=0|COMPONENTKINDVERSION3=6"])
    func placedComponentTemplateIsAStandardComponent(kind: String) async throws {
        let u2 = "|X=1000mil|Y=2000mil|SOURCEDESIGNATOR=U2|LOCKED=TRUE|PRIMITIVELOCK=FALSE|NAMEON=T|COMMENTON=F"
        let source = try await PcbDocument(data: PcbPrimitiveFixture.board(headers: true, u1: kind, u2: u2))
        #expect(source.componentTemplateSlotForTest() == 1)
        var next = source
        _ = next.board.components.append(Component(layer: PcbLayer(0x0100_0001), x: 0, y: 0, rotation: 0, designator: "Q9", pattern: ""))
        let reopened = try await PcbDocument(data: try next.verifiedPreservingData())
        let record = try Self.record(reopened, 2)
        #expect(record.contains("|SOURCEDESIGNATOR=Q9|") && !record.contains("COMPONENTKIND"), "\(record)")
        #expect(reopened.board.components[ComponentID(reopened.board.document, 2)!]?.pickPlaceExcluded == false)
    }
}

extension PcbDocument {
    /// `componentTemplate` with a component appended (it answers only while one is).
    func componentTemplateSlotForTest() -> Int? {
        var probe = self
        _ = probe.board.components.append(Component(layer: PcbLayer(0x0100_0001), x: 0, y: 0, rotation: 0, designator: "", pattern: ""))
        return probe.componentTemplate()
    }
}
