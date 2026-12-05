import Foundation
import SwiftiumModel

/// Storage is bounded independently of bitmap decoding; names are identifiers, never paths to open.
enum SchematicEmbeddedImages {
    static func load(_ data: Data, into sheet: inout Schematic) {
        do {
            var cursor = LibraryCursor(data); _ = try cursor.propblock()
            var remaining = 64 * 1024 * 1024
            while cursor.offset < data.count {
                let block = try cursor.propblock()
                guard block.flag == 1 else { throw LibraryError.malformed("Nonbinary image storage entry") }
                var entry = LibraryCursor(block.payload)
                guard try entry.u8() == 0xD0 else { throw LibraryError.malformed("Invalid image storage tag") }
                let name = try entry.pstring(), size = Int(try entry.u32())
                let compressed = try entry.take(size); try entry.end()
                let bytes = try LibraryCompression.inflate(compressed, maximumBytes: min(16 * 1024 * 1024, remaining))
                remaining -= bytes.count
                // Altium matches case-insensitively; retain each record's spelling in the asset cache.
                for id in sheet.drawingOrder {
                    guard let node = sheet.nodes[id], node.record == .image, ["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let key = node.properties["FILENAME"], key.caseInsensitiveCompare(name) == .orderedSame else { continue }
                    sheet.imageAssets[key] = bytes
                    sheet.copiedImageBlocks[key] = Data(cursor.data[block.range])
                }
            }
        } catch {
            for id in sheet.drawingOrder {
                guard let node = sheet.nodes[id], node.record == .image, ["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), let key = node.properties["FILENAME"], sheet.imageAssets[key] == nil else { continue }
                sheet.imageProblems[key] = "Embedded image storage: \(error)"
            }
        }
    }
}

func schematicImageBlock(name: String, bytes: Data) throws -> Data {
    guard let nameBytes = name.data(using: .windowsCP1252), nameBytes.count <= 255 else { throw LibraryError.unsupported("Embedded image name exceeds Windows-1252 Pascal string") }
    let compressed = try libraryDeflate(bytes)
    let payload = Data([0xD0, UInt8(nameBytes.count)]) + nameBytes + libraryLE(UInt32(compressed.count)) + compressed
    guard payload.count <= 0xFFFFFF else { throw LibraryError.inflatedSizeLimit }
    return libraryLE(UInt32(payload.count) | 0x01000000) + payload
}
