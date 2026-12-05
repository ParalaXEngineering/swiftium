// drc-final W2: the `WaivedViolations` records Waive and Unwaive write, through `PcbDocument.applying(_:)`:
// the stream's bytes as edited (`constraintStreams`, after a rule delete's renumbering) with one record appended or removed,
// every other record byte-identical, the Header count following. A board without the stream gets the storage created
// (`PcbPreservingWriter` rebuilds the container for a new stream).
import AltiumContainer
import Foundation
import SwiftiumModel

extension PcbDocument {
    static let waiverData = "WaivedViolations/Data"

    /// `edits` (each `waive` or `unwaive`) applied in order to the `WaivedViolations` records; the waivers decoded again.
    func applyingWaivers(_ edits: [PcbConstraintEdit]) throws -> PcbDocument {
        let opened = source.stream(Self.waiverData), path = opened?.path ?? Self.waiverData
        let header = String(path.dropLast(4)) + "Header"
        if let opened {
            guard opened.problems.isEmpty, opened.head.isEmpty, source.container.stream(header) == nil || opened.headerCount == opened.records.count else {
                throw PcbConstraintEditError.refused("\(opened.path) does not cut cleanly or its Header count differs from its records; waivers cannot be edited.")
            }
        }
        let bytes = Data(constraintStreams[path] ?? opened?.bytes ?? Data())
        var records = bytes.withUnsafeBytes { CutStream.walk($0, framing: .props, expected: nil) }.records.map { Data(bytes[$0]) }
        for edit in edits {
            switch edit {
            case .waive(let w):
                guard board.rules.rules.contains(where: { $0.index == w.rule }) else { throw PcbConstraintEditError.refused("The board has no rule at Rules6 position \(w.rule.map(String.init) ?? "(none)").") }
                records.append(try Self.waiverRecord(w))
            case .unwaive(let w):
                guard let rule = w.rule, let objects = w.objects else { throw PcbConstraintEditError.refused("An unwaive names no rule or objects.") }
                func same(_ o: [PCBWaivedViolation.Object]?) -> Bool { o.map { $0.count == objects.count && Set($0) == Set(objects) } ?? false }
                guard let i = records.firstIndex(where: { r in Self.decodedWaivers(r, path: path).first.map { $0.rule == rule && same($0.objects) } ?? false }) else {
                    throw PcbConstraintEditError.refused("No saved waiver of rule \(rule) names these objects.")
                }
                records.remove(at: i)
            default: throw PcbConstraintEditError.refused("Only waiver edits are written to WaivedViolations.")
            }
        }
        let data = records.reduce(into: Data()) { $0 += $1 }, count = records.count
        var result = self
        result.constraintStreams[path] = data == (opened?.bytes ?? Data()) ? nil : data
        // The Header is the record count: written where the board stores one, or with a created stream.
        if opened == nil || source.container.stream(header) != nil {
            result.constraintStreams[header] = count == (opened?.records.count ?? 0) ? nil : Data((0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) })
        }
        result.board.waivedViolations = result.decodedWaivers()
        return result
    }

    /// The document the save writes (`preservingOutput`, `verifyPreservedStreams`) when a waiver names a row drawn since the open
    /// and deleted again: those waivers dropped (whole records), since the slot has no saved record and the saved ordinal it would
    /// take may be another drawn row's. Nil when no waiver does. A waiver of a deleted opened row drops at the renumbering
    /// (`structuralSideStreams`).
    func withoutDeadWaivers() throws -> PcbDocument? {
        let dead = board.waivedViolations.filter { w in w.rule != nil && w.objects?.contains { drawnAndDeleted($0.kind, Int($0.index)) } == true }
        return dead.isEmpty ? nil : try applyingWaivers(dead.map { .unwaive($0) })
    }

    /// Whether `slot` of the kind waiver word `word` names is past the opened table, allocated since and dead now.
    func drawnAndDeleted(_ word: String, _ slot: Int) -> Bool {
        func dead<S: RowStorage>(_ t: Table<S>, _ o: Table<S>) -> Bool { slot >= o.slotCount && slot < t.slotCount && !t.isLive(slot) }
        let (b, o) = (board, originalBoard)
        switch word {
        case "Track": return dead(b.tracks, o.tracks)
        case "Arc": return dead(b.arcs, o.arcs)
        case "Via": return dead(b.vias, o.vias)
        case "Fill": return dead(b.fills, o.fills)
        case "Pad": return dead(b.pads, o.pads)
        case "Text": return dead(b.texts, o.texts)
        case "Region": return dead(b.regions, o.regions)
        case "PolyRegion": return dead(b.shapeBasedRegions, o.shapeBasedRegions)
        case "Polygon", "Poly": return dead(b.polygons, o.polygons)
        case "Component": return dead(b.components, o.components)
        case "ComponentBody": return dead(b.bodies, o.bodies)
        default: return false
        }
    }

    /// The waivers `bytes` (whole `WaivedViolations` records) hold.
    static func decodedWaivers(_ bytes: Data, path: String) -> [PCBWaivedViolation] {
        let walked = bytes.withUnsafeBytes { CutStream.walk($0, framing: .props, expected: nil) }
        return PcbImport.waivedViolations(Source(index: 0, stream: CutStream(path: path, framing: .props, bytes: bytes, head: 0..<0,
                                                                            records: walked.records, problems: [], headerCount: walked.records.count)))
    }

    /// One record as Altium 26 saves it (DM3370, Urukul): the 4-byte length, `|KEY=VALUE` fields in its order, NUL. `AUTHORID`
    /// and `SOURCE` name Altium's sign-in (a Vault or Portal user's GUID); Swiftium has none: the nil GUID and `Portal`
    /// (Guess: what Altium writes for a user not signed in is not seen). The author's name loses `|` and characters
    /// Windows-1252 lacks.
    static func waiverRecord(_ w: PCBWaivedViolation) throws -> Data {
        guard let rule = w.rule, rule >= 0, let objects = w.objects, !objects.isEmpty else {
            throw PcbConstraintEditError.refused("A waiver needs its rule and at least one object.")
        }
        func clean(_ s: String) -> String { String(s.unicodeScalars.filter { !"|\0\r\n".unicodeScalars.contains($0) }) }
        var text = "|RULEINDEX=\(rule)"
        for (i, o) in objects.enumerated() {
            guard !o.kind.isEmpty, clean(o.kind) == o.kind else { throw PcbConstraintEditError.refused("“\(o.kind)” is no waiver kind word.") }
            text += "|PRIM\(i + 1)KIND=\(o.kind)|PRIM\(i + 1)INDEX=\(o.index)"
        }
        text += "|CREATEDAT=\(clean(w.createdAt ?? PCBWaivedViolation.createdAt(Date())))|AUTHORID=00000000-0000-0000-0000-000000000000"
        text += "|AUTHORTITLE=\(clean(w.author ?? ""))|SOURCE=Portal"
        if let comment = w.comment.map(clean), !comment.isEmpty { text += "|COMMENT=\(comment)" }
        let body = (text.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data(text.utf8)) + Data([0])
        return Data((0..<4).map { UInt8(truncatingIfNeeded: body.count >> (8 * $0)) }) + body
    }
}
