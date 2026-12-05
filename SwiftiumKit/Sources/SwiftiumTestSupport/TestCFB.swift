import Foundation
import AltiumFormats
import SwiftiumModel

/// Builds small version 3 compound files for tests, laid out in this order:
/// FAT (sector 0, more when needed, listed in the header), regular streams, mini stream, mini FAT, directory (last).
/// Streams under 4096 bytes go to the mini stream.
public struct TestCFB: Sendable {
    /// `Name` at the root or a slash-separated storage path.
    public var streams: [(path: String, bytes: [UInt8])]

    public init(_ streams: [(path: String, bytes: [UInt8])]) { self.streams = streams }

    public static let endOfChain: UInt32 = 0xFFFF_FFFE
    static let freeSector: UInt32 = 0xFFFF_FFFF

    /// File offset of directory entry `i` (the directory is contiguous).
    public static func entryOffset(_ i: Int, in file: [UInt8]) -> Int {
        (Int(u32(file, 48)) + 1) * 512 + i * 128
    }

    public static func u32(_ file: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(file[offset + $1]) << (8 * $1) }
    }

    public static func put(_ value: UInt32, at offset: Int, in file: inout [UInt8]) {
        for i in 0..<4 { file[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    public var bytes: [UInt8] { (1...109).lazy.compactMap { self.bytes(fatSectors: $0) }.first! }

    /// The file with `k` FAT sectors first; nil when they cannot index every sector.
    private func bytes(fatSectors k: Int) -> [UInt8]? {
        var sectors: [[UInt8]] = Array(repeating: [], count: k)  // the FAT, filled last
        var fat = [UInt32](repeating: 0xFFFF_FFFD, count: k)
        func chain(_ bytes: [UInt8]) -> UInt32 {
            guard !bytes.isEmpty else { return Self.endOfChain }
            let start = sectors.count
            for offset in stride(from: 0, to: bytes.count, by: 512) {
                sectors.append(Array(bytes[offset..<min(offset + 512, bytes.count)]))
                fat.append(UInt32(sectors.count))
            }
            fat[fat.count - 1] = Self.endOfChain
            return UInt32(start)
        }

        // Directory entries: root, then storages and streams in first-use order.
        struct Entry { var name: String, type: UInt8, child = TestCFB.freeSector, right = TestCFB.freeSector, start = TestCFB.endOfChain, size = 0 }
        var entries = [Entry(name: "Root Entry", type: 5)]
        var miniStream: [UInt8] = []
        var miniFAT: [UInt32] = []
        func link(_ index: Int, under parent: Int) {
            var sibling = Int(entries[parent].child)
            if sibling == Int(Self.freeSector) { return entries[parent].child = UInt32(index) }
            while entries[sibling].right != Self.freeSector { sibling = Int(entries[sibling].right) }
            entries[sibling].right = UInt32(index)
        }
        var storagePaths: [String:Int] = [:]
        for (path, bytes) in streams {
            let parts = path.split(separator: "/").map(String.init)
            var parent = 0, storagePath = ""
            for part in parts.dropLast() {
                storagePath += "/"+part
                if let found = storagePaths[storagePath] { parent = found }
                else {
                    entries.append(Entry(name:part,type:1))
                    let created = entries.count-1
                    link(created,under:parent); storagePaths[storagePath] = created; parent = created
                }
            }
            var entry = Entry(name: parts.last!, type: 2, size: bytes.count)
            if bytes.count >= 4096 {
                entry.start = chain(bytes)
            } else if !bytes.isEmpty {
                entry.start = UInt32(miniFAT.count)
                for offset in stride(from: 0, to: bytes.count, by: 64) {
                    miniStream += bytes[offset..<min(offset + 64, bytes.count)]
                    miniStream += [UInt8](repeating: 0, count: (64 - miniStream.count % 64) % 64)
                    miniFAT.append(UInt32(miniFAT.count + 1))
                }
                miniFAT[miniFAT.count - 1] = Self.endOfChain
            }
            entries.append(entry)
            link(entries.count - 1, under: parent)
        }
        entries[0].start = chain(miniStream)
        entries[0].size = miniStream.count
        let miniFATStart = chain(miniFAT.flatMap(Self.le))
        var directory: [UInt8] = []
        for entry in entries {
            var raw = [UInt8](repeating: 0, count: 128)
            let name = Array(entry.name.utf16)
            for (i, unit) in name.enumerated() { raw[2 * i] = UInt8(unit & 0xFF); raw[2 * i + 1] = UInt8(unit >> 8) }
            raw[64] = UInt8(name.count * 2 + 2)
            raw[66] = entry.type
            raw[68..<80] = ArraySlice(Self.le(Self.freeSector) + Self.le(entry.right) + Self.le(entry.child))
            raw[116..<128] = ArraySlice(Self.le(entry.start) + Self.le(UInt32(entry.size)) + [0, 0, 0, 0])
            directory += raw
        }
        let directoryStart = chain(directory)
        guard fat.count <= 128 * k else { return nil }
        let table = (fat + [UInt32](repeating: Self.freeSector, count: 128 * k - fat.count)).flatMap(Self.le)
        for i in 0..<k { sectors[i] = Array(table[512 * i..<512 * (i + 1)]) }

        var header = [UInt8](repeating: 0, count: 512)
        header[0..<8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        header[24..<34] = [0x3E, 0, 3, 0, 0xFE, 0xFF, 9, 0, 6, 0]
        let fields: [UInt32] = [
            UInt32(k), directoryStart, 0, 4096, miniFATStart, miniFAT.isEmpty ? 0 : UInt32((miniFAT.count * 4 + 511) / 512),
            Self.endOfChain, 0, 0,
        ]
        header[44..<80] = ArraySlice(fields.flatMap(Self.le))
        for i in 1..<109 { header[76 + 4 * i..<80 + 4 * i] = ArraySlice(Self.le(i < k ? UInt32(i) : Self.freeSector)) }
        return header + sectors.flatMap { $0 + [UInt8](repeating: 0, count: 512 - $0.count) }
    }

    static func le(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
}

/// One schematic record block: its little-endian length (text plus the terminating zero) and the text.
public func schBlock(_ text: String) -> [UInt8] {
    let bytes = Array(text.utf8) + [0], n = UInt32(bytes.count)
    return (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + bytes
}
/// A binary SchDoc: `FileHeader` with `records` (the sheet record first), an optional `Additional` list, `Storage` and an
/// unknown `Mystery` stream.
public func schematicFixture(_ records: [String], additional: [String]? = nil) -> Data {
    let header = "|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0"
    let extra = additional.map { [("Additional", ([header + "|Weight=\($0.count)"] + $0).flatMap(schBlock))] } ?? []
    return Data(TestCFB([("FileHeader", ([header + "|WEIGHT=\(records.count)"] + records).flatMap(schBlock))] + extra + [("Storage", schBlock("|HEADER=Icon storage")), ("Mystery", [1, 4, 9, 16])]).bytes)
}
/// `text`, an ASCII SchDoc (its header line, then one record per line, no Additional section), as a binary one: sheets that
/// tests edit (ASCII sheets are read only).
public func binarySchematic(_ text: String) -> Data { schematicFixture(text.split(separator: "\n").dropFirst().map(String.init)) }
/// `document` edited to show the records of `text` (an ASCII SchDoc) the way the writer can store it: the i-th record in
/// drawing order replaces the document's i-th (same kind), extra ones are added and missing ones removed. Tests replacing a
/// whole sheet go through it, so the session's writer checks still hold.
public func schematicEdit(_ document: SchematicDocument, showing text: String) throws -> SchematicDocument {
    let shown = try SchematicDocument(data: Data(text.utf8)).schematic
    var result = document
    let ids = document.schematic.drawingOrder
    let targets = shown.drawingOrder.enumerated().map { i, id in i < ids.count ? ids[i] : result.schematic.nodes.append(shown.nodes[id]!) }
    let map = Dictionary(uniqueKeysWithValues: zip(shown.drawingOrder, targets))
    for (id, target) in zip(shown.drawingOrder, targets) {
        var node = shown.nodes[id]!; node.parent = node.parent.flatMap { map[$0] }
        try result.schematic.nodes.update(target, to: node)
    }
    for id in ids.dropFirst(targets.count) { try result.schematic.nodes.remove(id) }
    result.schematic.drawingOrder = targets
    return result
}
