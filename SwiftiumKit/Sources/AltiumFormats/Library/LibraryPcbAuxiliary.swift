import Foundation
import AltiumContainer

/// Documented property side tables may be inline-counted or have a sibling Header/Data pair.
struct LibraryPcbAuxiliary {
    let path: String
    let headerPath: String?
    let data: Data
    let records: [Range<Int>]
    let properties: [[String:String]]
    init(_ file: CompoundFile,path: String) throws {
        self.path = path; data = try libraryStream(file,path)
        let nested = path.lowercased().hasSuffix("/data")
        let expected: UInt32
        var cursor = LibraryCursor(data)
        if nested {
            let header = String(path.dropLast(4))+"Header",bytes = try libraryStream(file,header)
            guard bytes.count == 4 else { throw LibraryError.unsupported("Auxiliary Header size: \(path)") }
            expected = bytes.withUnsafeBytes { $0.loadUnaligned(as:UInt32.self).littleEndian }; headerPath = header
        } else { expected = try cursor.u32(); headerPath = nil }
        var ranges: [Range<Int>] = [], values: [[String:String]] = []
        while cursor.offset < data.count {
            let block = try cursor.propblock()
            guard block.flag == 0 else { throw LibraryError.unsupported("Auxiliary record flag: \(path)") }
            ranges.append(block.range); values.append(SchematicDocument.properties(block.payload))
        }
        guard UInt64(ranges.count) == UInt64(expected) else { throw LibraryError.unsupported("Auxiliary count mismatch: \(path)") }
        records = ranges; properties = values
    }
}
