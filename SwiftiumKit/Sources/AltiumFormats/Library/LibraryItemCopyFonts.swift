import Foundation
import AltiumContainer
import SwiftiumModel

private struct LibraryEmbeddedFont {
    let face, family: String
    let flags, bytes: Data
}

private func libraryEmbeddedFonts(_ data: Data) throws -> [LibraryEmbeddedFont] {
    var cursor = LibraryCursor(data)
    let count = Int(try cursor.u32())
    guard count <= data.count / 17 else { throw LibraryError.malformed("Embedded font count exceeds stream") }
    var result: [LibraryEmbeddedFont] = []
    for _ in 0..<count {
        let start = cursor.offset
        func string(_ cursor: inout LibraryCursor) throws -> String {
            let bytes = try cursor.take(Int(cursor.u32()))
            guard bytes.count >= 2, bytes.count % 2 == 0, bytes.suffix(2) == Data([0,0]),
                  let text = String(data:bytes.dropLast(2),encoding:.utf16LittleEndian) else { throw LibraryError.malformed("Embedded font name encoding") }
            return text
        }
        let face = try string(&cursor), family = try string(&cursor), style = try string(&cursor)
        let flags = try cursor.take(style.isEmpty ? 1 : 3)
        _ = try cursor.take(Int(cursor.u32()))
        result.append(.init(face:face.uppercased(),family:family.uppercased(),flags:flags,bytes:Data(data[start..<cursor.offset])))
    }
    try cursor.end()
    return result
}

func libraryCopiedFonts(_ data: Data, names: Set<String>) throws -> Data {
    let fonts = try libraryEmbeddedFonts(data).filter { names.contains($0.face) || names.contains($0.family) }
    return libraryLE(UInt32(fonts.count)) + fonts.reduce(into: Data()) { $0 += $1.bytes }
}

extension EditableLibraryArchive {
    /// Keep native font records byte-for-byte; matching faces cannot silently change an existing item's glyphs.
    func copiedPCBFonts(_ model: EditableLibrary) throws -> Data? {
        guard model.kind == .pcb else { return nil }
        let copies = model.order.compactMap { id -> (EditableLibraryItem,LibraryItemCopy)? in
            guard let item = model.items[id],let copy = copySources.source(for:item) else { return nil }
            return (item,copy)
        }
        let primitives = model.order.flatMap { id -> [Data] in
            let item = model.items[id]!
            return item.board?.texts.ids.compactMap { item.copiedPCBFonts[.text($0)] } ?? []
        }
        guard !copies.isEmpty || !primitives.isEmpty else { return nil }
        let original = try container.stream("Library/EmbeddedFonts").map { _ in try libraryStream(container,"Library/EmbeddedFonts") } ?? libraryLE(UInt32(0))
        var fonts = try libraryEmbeddedFonts(original)
        func merge(_ data: Data) throws {
            for font in try libraryEmbeddedFonts(data) {
                let matches = fonts.filter { $0.face == font.face || $0.family == font.family && $0.flags == font.flags }
                guard matches.allSatisfy({ $0.bytes == font.bytes }) else { throw LibraryError.unsupported("Conflicting embedded font face: \(font.face)") }
                if matches.isEmpty { fonts.append(font) }
            }
        }
        for data in primitives { try merge(data) }
        for (item,copy) in copies {
            guard let board = item.board else { continue }
            let names = Set(board.texts.ids.compactMap { id in board.texts[id].flatMap { $0.kind == 1 ? $0.font.uppercased() : nil } })
            let file = copy.archive.container
            guard file.stream("Library/EmbeddedFonts") != nil else { continue }
            try merge(libraryCopiedFonts(libraryStream(file,"Library/EmbeddedFonts"), names: names))
        }
        return libraryLE(UInt32(fonts.count))+fonts.reduce(into:Data()) { $0 += $1.bytes }
    }
}
