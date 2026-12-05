import Foundation
import SwiftiumModel

extension PcbImport {
    static func embeddedFonts(_ source: Source?, board: inout Board) {
        guard let stream = source?.stream else { return }
        if !stream.problems.isEmpty || stream.headerCount != stream.records.count {
            board.embeddedFontIssues.append("EmbeddedFonts6: damaged framing or font count mismatch")
        }
        // Bound total retained font bytes as well as each zlib expansion.
        var remaining = 64 * 1024 * 1024
        for (slot, range) in stream.records.enumerated() {
            do {
                // Cut ranges are buffer-relative; a mapped CFB stream can have a nonzero Data.startIndex.
                var cursor = LibraryCursor(stream.bytes.withUnsafeBytes { Data($0[range]) })
                func name() throws -> String {
                    let count = Int(try cursor.u32())
                    guard count >= 2, count <= 4096, count.isMultiple(of: 2) else {
                        throw LibraryError.malformed("invalid UTF-16 name length")
                    }
                    let bytes = try cursor.take(count)
                    guard bytes.suffix(2) == Data([0, 0]),
                          let value = String(data: bytes.dropLast(2), encoding: .utf16LittleEndian), !value.contains("\0") else {
                        throw LibraryError.malformed("invalid terminated UTF-16 name")
                    }
                    return value
                }
                let face = try name(), family = try name(), style = try name()
                guard !face.isEmpty, !family.isEmpty else { throw LibraryError.malformed("empty face or family name") }
                let flags = try cursor.take(style.isEmpty ? 1 : 3)
                guard flags.last == 1, style.isEmpty || (flags[0] <= 1 && flags[1] <= 1) else {
                    throw LibraryError.unsupported("unobserved font flags \(flags.map(String.init).joined(separator: ","))")
                }
                let size = Int(try cursor.u32())
                let compressed = try cursor.take(size)
                try cursor.end()
                let data = try LibraryCompression.inflate(compressed, maximumBytes: min(16 * 1024 * 1024, remaining))
                guard data.starts(with: [0, 1, 0, 0]) || data.starts(with: Array("OTTO".utf8)) else {
                    throw LibraryError.unsupported("font payload is neither TrueType nor OpenType/CFF")
                }
                remaining -= data.count
                board.embeddedFonts.append(.init(face: face, family: family, style: style,
                    bold: !style.isEmpty && flags[0] == 1, italic: !style.isEmpty && flags[1] == 1, data: data))
            } catch {
                board.embeddedFontIssues.append("EmbeddedFonts6 font \(slot): \(error)")
            }
        }
    }
}
