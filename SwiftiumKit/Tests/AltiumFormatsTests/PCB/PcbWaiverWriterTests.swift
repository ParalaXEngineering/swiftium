import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

/// drc-final W2: Waive and Unwaive write `WaivedViolations` records as Altium 26 saves them.
@Suite struct PcbWaiverWriterTests {
    private func props(_ text: String) -> [UInt8] { [UInt8(text.utf8.count + 1), 0, 0, 0] + Array(text.utf8) + [0] }
    private func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(uniqueKeysWithValues: file.streams.map { ($0.path, Data(file.bytes(of: $0))) })
    }
    private func keys(_ record: Data) -> [String] {
        String(decoding: record.dropFirst(4).dropLast(), as: UTF8.self).split(separator: "|").map { String($0.prefix { $0 != "=" }) }
    }
    /// DM3370's Pad-Via waiver (rule 21) and Mask Sliver waiver (rule 34), as Altium 26 saved them.
    private static let altiumPair = "|RULEINDEX=21|PRIM1KIND=Pad|PRIM1INDEX=966|PRIM2KIND=Via|PRIM2INDEX=968|CREATEDAT=2022-12-01T15:17:43.000Z|AUTHORID=6B5AC357-7B4F-4483-98FE-646448A27734|AUTHORTITLE=David Malovrh|SOURCE=Vault"
    private static let altiumOne = "|RULEINDEX=34|PRIM1KIND=Pad|PRIM1INDEX=1149|CREATEDAT=2022-11-29T19:19:20.000Z|AUTHORID=6B5AC357-7B4F-4483-98FE-646448A27734|AUTHORTITLE=David Malovrh|SOURCE=Vault|COMMENT=Under control"
    private func board(waivers: [String]?) async throws -> PcbDocument {
        let extra: [(path: String, bytes: [UInt8])] = waivers.map { w in [("WaivedViolations/Header", [UInt8(w.count), 0, 0, 0]), ("WaivedViolations/Data", w.flatMap(props))] } ?? []
        let width = "|RULEKIND=Width|ENABLED=TRUE|SCOPE1EXPRESSION=All|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil"
        return try await PcbDocument(data: PcbPrimitiveFixture.board(streams: extra, clean: true, headers: true,
                                                                     rules: [width + "|NAME=Width|PRIORITY=1|UNIQUEID=WWWWWWWW", width + "|NAME=Width_2|PRIORITY=2|UNIQUEID=XXXXXXXX"],
                                                                     maskEntry: false))
    }
    private func waiver(_ rule: Int, _ objects: [(String, UInt32)], comment: String? = nil) -> PCBWaivedViolation {
        PCBWaivedViolation(rule: rule, objects: objects.map { .init(kind: $0.0, index: $0.1) }, createdAt: "2026-11-27T10:20:26.853Z", author: "Jane Doe", comment: comment)
    }

    @Test func waiveAppendsAltiumRecordAndUnwaiveRestoresTheBytes() async throws {
        let d = try await board(waivers: [Self.altiumPair, Self.altiumOne])
        let original = try d.preservingData()
        let w = waiver(0, [("Pad", 1), ("Track", 4)])
        let waived = try d.applying([.waive(w)])
        let data = try #require(waived.constraintStreams["WaivedViolations/Data"])
        let opened = Data(props(Self.altiumPair) + props(Self.altiumOne))
        // The saved records keep their bytes; the new one is appended in Altium's field order (DM3370's Pad-Via record, time and author aside).
        #expect(data.prefix(opened.count) == opened)
        let record = Data(data.dropFirst(opened.count))
        #expect(record == Data(props("|RULEINDEX=0|PRIM1KIND=Pad|PRIM1INDEX=1|PRIM2KIND=Track|PRIM2INDEX=4|CREATEDAT=2026-11-27T10:20:26.853Z|AUTHORID=00000000-0000-0000-0000-000000000000|AUTHORTITLE=Jane Doe|SOURCE=Portal")))
        #expect(keys(record) == keys(Data(props(Self.altiumPair))))
        #expect(waived.constraintStreams["WaivedViolations/Header"] == Data([3, 0, 0, 0]))
        // A comment goes last, as DM3370's.
        let commented = try Self.record(waiver(1, [("Pad", 2)], comment: "Under control"))
        #expect(keys(commented) == keys(Data(props(Self.altiumOne))))
        // Saved and reopened: the waiver reads back with its time and author; only the waiver streams changed.
        let saved = try waived.verifiedPreservingData()
        let reopened = try await PcbDocument(data: saved)
        #expect(reopened.board.waivedViolations == waived.board.waivedViolations && reopened.board.waivedViolations.last == w)
        let old = try streams(original), new = try streams(saved)
        #expect(Set(new.keys.filter { old[$0] != new[$0] }) == ["WaivedViolations/Data", "WaivedViolations/Header"])
        // Unwaive (objects in either order) removes it: every stream is the source's again.
        let back = try waived.applying([.unwaive(waiver(0, [("Track", 4), ("Pad", 1)]))])
        #expect(back.constraintStreams.isEmpty && back.board.waivedViolations == d.board.waivedViolations)
        #expect(try back.preservingData() == original)
        // Unwaive of a saved record: it goes, the Header follows, the other record keeps its bytes.
        let first = try d.applying([.unwaive(PCBWaivedViolation(rule: 21, objects: [.init(kind: "Via", index: 968), .init(kind: "Pad", index: 966)]))])
        #expect(first.constraintStreams["WaivedViolations/Data"] == Data(props(Self.altiumOne)))
        #expect(first.constraintStreams["WaivedViolations/Header"] == Data([1, 0, 0, 0]))
        // Refused: no such waiver, a rule the board does not have, mixed with a rule edit.
        #expect(throws: PcbConstraintEditError.self) { try d.applying([.unwaive(waiver(0, [("Pad", 9)]))]) }
        #expect(throws: PcbConstraintEditError.self) { try d.applying([.waive(waiver(7, [("Pad", 1)]))]) }
        let rule = PcbConstraintEdit.RuleRef(try #require(d.board.rules.rules.first))
        #expect(throws: PcbConstraintEditError.self) { try d.applying([.waive(w), .ruleEnabled(rule, false)]) }
    }

    private static func record(_ w: PCBWaivedViolation) throws -> Data { try PcbDocument.waiverRecord(w) }

    @Test func waiveCreatesTheStreamOnABoardWithoutOne() async throws {
        let d = try await board(waivers: nil)
        #expect(d.source.stream("WaivedViolations/Data") == nil)
        let w = waiver(0, [("Track", 2), ("Track", 3)])
        let waived = try d.applying([.waive(w)])
        #expect(waived.board.waivedViolations == [w])
        #expect(waived.constraintStreams["WaivedViolations/Header"] == Data([1, 0, 0, 0]))
        let reopened = try await PcbDocument(data: try waived.verifiedPreservingData())
        #expect(reopened.board.waivedViolations == [w] && reopened.source.stream("WaivedViolations/Data")?.headerCount == 1)
        // Unwaived before a save: nothing to write.
        #expect(try waived.applying([.unwaive(w)]).constraintStreams.isEmpty)
    }

    /// A rule delete after a new waiver renumbers its RULEINDEX (B285), on a created stream too.
    @Test func ruleDeleteRenumbersANewWaiver() async throws {
        for saved in [nil, [Self.altiumOne.replacingOccurrences(of: "RULEINDEX=34", with: "RULEINDEX=2")]] as [[String]?] {
            let d = try await board(waivers: saved)
            let waived = try d.applying([.waive(waiver(2, [("Track", 4)]))])
            let width = try #require(waived.board.rules.rules.first { $0.index == 1 })
            let deleted = try waived.applying([.ruleDelete(.init(width))])
            #expect(deleted.board.waivedViolations.map(\.rule) == Array(repeating: 1, count: (saved?.count ?? 0) + 1))
            let reopened = try await PcbDocument(data: try deleted.verifiedPreservingData())
            #expect(reopened.board.waivedViolations == deleted.board.waivedViolations)
        }
    }

    /// Waiver edits save with an unsaved component move, either order (they write only `WaivedViolations`).
    @Test func waiveSavesWithAComponentMove() async throws {
        let d = try await board(waivers: [Self.altiumOne])
        let id = try #require(d.board.components.ids.first { d.board.components[$0]?.locked == false })
        let w = waiver(0, [("Track", 2)])
        for document in [try MoveComponent(component: id, deltaX: 10_000, deltaY: 0).apply(to: d.applying([.waive(w)])),
                         try MoveComponent(component: id, deltaX: 10_000, deltaY: 0).apply(to: d).applying([.waive(w)])] {
            let reopened = try await PcbDocument(data: try document.preservingData())
            #expect(reopened.board.waivedViolations.last == w && reopened.board.components[reopened.board.components.ids.first { reopened.board.components[$0]?.locked == false }!]?.x == d.board.components[id]!.x + 10_000)
        }
    }

    /// A waiver of a track saved with a structural removal names the track's saved ordinal (`structuralSideStreams`).
    @Test func structuralRemovalRenumbersANewWaiver() async throws {
        for saved in [nil, [String]()] as [[String]?] {
            var d = try await board(waivers: saved).applying([.waive(waiver(0, [("Track", 3), ("Track", 5)]))])
            try d.board.tracks.remove(TrackID(d.board.document, 4)!)
            let reopened = try await PcbDocument(data: try d.verifiedPreservingData())
            #expect(reopened.board.waivedViolations.map { $0.objects?.map(\.index) } == [[3, 4]])
            #expect(reopened.source.stream("WaivedViolations/Data")?.headerCount == 1)
        }
    }

    /// A waiver of a drawn track names the track's saved ordinal: after an opened track's removal, and after a burned slot
    /// (a drawn track removed before the save, `OrdinalChanges.movedAppends`).
    @Test func waiverOfADrawnTrackNamesItsSavedOrdinal() async throws {
        for burned in [false, true] {
            var d = try await board(waivers: nil)
            // Track 4 is no pour piece (a pour owns its pieces' adds and removes).
            let opened = d.board.tracks.slotCount, row = try #require(d.board.tracks[TrackID(d.board.document, 4)!])
            let gone = burned ? d.board.tracks.append(row) : TrackID(d.board.document, 4)!
            try d.board.tracks.remove(gone)
            let drawn = d.board.tracks.append(row)
            d = try d.applying([.waive(waiver(0, [("Track", drawn.slot), ("Track", 0)]))])
            let reopened = try await PcbDocument(data: try d.verifiedPreservingData())
            let saved = UInt32(burned ? opened : opened - 1)
            #expect(reopened.board.waivedViolations.map { $0.objects?.map(\.index) } == [[saved, 0]])
            #expect(reopened.board.tracks.slotCount == Int(saved) + 1)
        }
    }

    /// A waiver of a drawn track deleted before the save is not saved (`withoutDeadWaivers`): with another drawn track at the
    /// saved ordinal it would name (that track stays unwaived), with an opened track removed (the save is not refused), and
    /// alone (no dangling waiver). The opened waivers keep their bytes.
    @Test func waiverOfADrawnTrackDeletedBeforeTheSaveIsDropped() async throws {
        for saved in [nil, [Self.altiumOne]] as [[String]?] {
            for scenario in ["another drawn", "opened removed", "alone"] {
                var d = try await board(waivers: saved)
                let opened = d.board.tracks.slotCount, waivers = d.board.waivedViolations
                let row = try #require(d.board.tracks[TrackID(d.board.document, 4)!])
                let t1 = d.board.tracks.append(row)
                d = try d.applying([.waive(waiver(0, [("Track", t1.slot)]))])
                if scenario == "another drawn" { _ = d.board.tracks.append(row) }
                if scenario == "opened removed" { try d.board.tracks.remove(TrackID(d.board.document, 4)!) }
                try d.board.tracks.remove(t1)
                _ = try d.checkWritable(reusing: false)
                let reopened = try await PcbDocument(data: try d.verifiedPreservingData())
                #expect(reopened.board.waivedViolations == waivers, "\(scenario)")
                #expect(reopened.board.tracks.slotCount == opened + (scenario == "another drawn" ? 1 : scenario == "opened removed" ? -1 : 0))
                #expect(reopened.source.stream("WaivedViolations/Data")?.records.count == saved?.count, "\(scenario)")
            }
        }
    }
}
