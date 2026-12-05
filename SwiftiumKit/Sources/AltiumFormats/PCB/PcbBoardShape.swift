import Foundation
import SwiftiumModel

// Design > Board Shape > Define Board Shape from Selected Objects (pcb-editing): the Board6 outline vertex block
// rewritten in the Board6 record, saved as a constraint stream. Behind `savesBoardShape`.
extension PcbDocument {
    /// The board-shape gate: whether the writer saves a Board6 outline other than the opened one. On (Altium reads the result);
    /// stays a TaskLocal so tests can turn it off. Read once per opened board (`savesBoardShapeAtOpen`).
    @TaskLocal public static var savesBoardShape = true
    public static let boardShapeRefusal = "A new board shape is not saved on this board. Undo the board shape to save, or define it outside Swiftium."

    /// Why the save refuses this version: a board outline other than the opened one (`boardOutlineEdit`) while `savesBoardShape`
    /// was off at open. Commits pass while it stands (`PcbConstraintArchive.checked`), as for `ecoPlacementBlocker`.
    public var boardShapeBlocker: String? { !savesBoardShapeAtOpen && boardOutlineEdit != nil ? Self.boardShapeRefusal : nil }

    /// The document with the Board6 outline replaced by `vertices` (`KIND`, `VX`, `VY`, `CX`, `CY`, `R`, `SA`, `EA` per vertex,
    /// as Altium and `PcbCreation` write them; pass the first point again last, as Altium saves it). The old vertex keys are
    /// removed and the new block takes the place of the first; every other key keeps its bytes. Three vertices pass when one
    /// is an arc (a round board of two half arcs). poly-mirror U2a: an unsaved component move beside it saves in the same save (a
    /// move reads no board outline and patches no Board6; an added component's Inside/Outside class reads the saved outline).
    public func settingBoardOutline(_ vertices: [ShapeVertex]) throws -> PcbDocument {
        guard vertices.count >= (vertices.contains(where: \.isArc) ? 3 : 4) else {
            throw PcbConstraintEditError.refused("A board shape needs at least three corners, or two arcs.")
        }
        guard let stream = source.stream("Board6/Data"), stream.problems.isEmpty, stream.records == [0..<stream.bytes.count] else {
            throw PcbConstraintEditError.refused("Board6/Data does not cut into one record.")
        }
        let record = [UInt8](constraintStreams[stream.path] ?? stream.bytes)
        guard record.count >= 5, record[3] == 0, Int(record[0]) | Int(record[1]) << 8 | Int(record[2]) << 16 == record.count - 4, record.last == 0 else {
            throw PcbConstraintEditError.refused("Board6/Data is not one NUL-terminated text propblock.")
        }
        func mil(_ ticks: Int64) -> String { "\(Decimal(ticks) / 10000)mil" }
        func number(_ v: Double) -> String { String(format: "%.3f", v.isNaN ? 0 : v) }
        var block = ""
        for (i, v) in vertices.enumerated() {
            block += "|KIND\(i)=\(v.isArc ? 1 : 0)|VX\(i)=\(mil(v.x))|VY\(i)=\(mil(v.y))"
            block += v.isArc ? "|CX\(i)=\(mil(v.centerX))|CY\(i)=\(mil(v.centerY))|R\(i)=\(mil(v.radius))|SA\(i)=\(number(v.startAngle))|EA\(i)=\(number(v.endAngle))"
                             : "|CX\(i)=0mil|CY\(i)=0mil|R\(i)=0mil|SA\(i)=0.000|EA\(i)=0.000"
        }
        let families: [[UInt8]] = ["KIND", "VX", "VY", "CX", "CY", "R", "SA", "EA"].map { Array($0.utf8) }
        func isVertexKey(_ field: ArraySlice<UInt8>) -> Bool {
            guard let eq = field.firstIndex(of: UInt8(ascii: "=")) else { return false }
            let key = field[field.startIndex..<eq]
            return families.contains { f in
                key.count > f.count && key.starts(with: f) && key.dropFirst(f.count).allSatisfy { (0x30...0x39).contains($0) }
            }
        }
        // Fields between `|`; a section break (`\r` ending the old block's last field) ends the new block (one contiguous block).
        var fields = record[4..<(record.count - 1)].split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).map(Array.init)
        var at: Int?, i = 0, sectionBreak = false
        while i < fields.count {
            guard isVertexKey(fields[i][...]) else { i += 1; continue }
            sectionBreak = sectionBreak || fields[i].last == 0x0D
            fields.remove(at: i); at = at ?? i
        }
        var added = block.dropFirst().split(separator: "|", omittingEmptySubsequences: false).map { Array($0.utf8) }
        if sectionBreak { added[added.count - 1].append(0x0D) }
        fields.insert(contentsOf: added, at: at ?? fields.count)
        let text = Array(fields.joined(separator: [UInt8(ascii: "|")]))
        let n = text.count + 1
        let data = Data([UInt8(n & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n >> 16 & 0xFF), 0] + text + [0])
        var result = self
        result.constraintStreams[stream.path] = data == stream.bytes ? nil : data
        result.board = result.stackDecoded(onto: result.board)
        // A missing SA/EA reads as NaN (`outline`) and stands for 0: compared as 0, as the new block writes it.
        func plain(_ outline: [ShapeVertex]) -> [ShapeVertex] {
            outline.map { var v = $0; if v.startAngle.isNaN { v.startAngle = 0 }; if v.endAngle.isNaN { v.endAngle = 0 }; return v }
        }
        let outline = plain(Self.outline(previewProperties(data, offset: 4)))
        result.boardOutlineEdit = outline == plain(Self.outline(previewProperties(stream.bytes, offset: 4))) ? nil : outline
        return result
    }
}
