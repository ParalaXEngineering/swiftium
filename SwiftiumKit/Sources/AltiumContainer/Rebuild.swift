import Foundation

extension CompoundFile {
    /// Generates an empty version 3 container, then uses the preserving writer for its streams.
    public static func creating(streams: [String: Data]) throws -> Data {
        let empty = write([Node(path: "", type: 5, metadata: Data(count: 36))])
        return try CompoundFile(data: empty).rebuilt(changing: streams.mapValues { Optional($0) })
    }

    /// Writes a new version 3 container (MS-CFB, 512-byte sectors) holding this one's entries
    /// with `changes` applied: a value replaces or adds a stream at `Storage/Name` (missing
    /// storages are created, with zero metadata), nil removes a stream or a whole storage.
    /// Everything else is kept: entry order, names, CLSIDs, state bits, times and every
    /// stream's bytes. Sectors, FAT, DIFAT, mini FAT and sibling trees are regenerated.
    /// The result is reread and checked against the expected entries and bytes before return.
    public func rebuilt(changing changes: [String: Data?] = [:]) throws -> Data { try rebuiltFile(changing: changes).data }

    /// The same, as the checked reread (its `data` is the new container), so a caller's own check of the output need not
    /// parse it again.
    public func rebuiltFile(changing changes: [String: Data?] = [:]) throws -> CompoundFile {
        guard data[26] == 3 else { throw CFBError.unsupportedSectorSize }  // ponytail: v4 has no corpus file
        if let damaged = streams.first(where: { $0.problem != nil }) {
            throw StreamPatchError.damagedStream(damaged.path)
        }
        var nodes = entries.map { Node(path: $0.path, type: $0.type, metadata: $0.metadata) }
        // Entries are identified as CFB compares names: same length, same upper-cased units.
        // Every key here is UTF-16, never String: String equality merges canonically equal
        // names (`\u{E9}`, `e\u{301}`) that CFB keeps apart.
        var index: [[[UInt16]]: Int] = [:]
        for (i, node) in nodes.enumerated() { index[identity(node.path)] = i }
        guard index.count == nodes.count else { throw StreamPatchError.invalidPath("duplicate entry name") }
        for stream in streams { nodes[index[identity(stream.path)]!].bytes = bytes(of: stream) }

        for (path, bytes) in changes.sorted(by: { $0.key < $1.key }) {
            guard names(path).allSatisfy({ $0.count <= 31 }) else { throw StreamPatchError.invalidPath(path) }
            let key = identity(path)
            if let i = index[key], i > 0 {
                if let bytes {
                    guard nodes[i].type == 2 else { throw StreamPatchError.invalidPath(path) }
                    nodes[i].bytes = bytes
                } else {
                    for (j, node) in nodes.enumerated() where identity(node.path).starts(with: key) {
                        nodes[j].removed = true
                        index[identity(node.path)] = nil
                    }
                }
                continue
            }
            guard let bytes else { throw StreamPatchError.missingStream(path) }
            let parts = names(path)
            var spelled = ""  // existing storages keep their stored spelling
            for depth in 1...parts.count {
                let part = parts[depth - 1]
                if let i = index[Array(key.prefix(depth))] {
                    guard nodes[i].type == 1, depth < parts.count else { throw StreamPatchError.invalidPath(path) }
                    spelled = nodes[i].path
                    continue
                }
                guard (1...31).contains(part.count), !part.contains(where: [0x5C, 0x3A, 0x21].contains) else {
                    throw StreamPatchError.invalidPath(path)
                }
                let name = String(decoding: part, as: UTF16.self)
                spelled = spelled.isEmpty ? name : spelled + "/" + name
                index[identity(spelled)] = nodes.count
                nodes.append(Node(path: spelled, type: depth == parts.count ? 2 : 1, metadata: Data(count: 36)))
            }
            nodes[nodes.count - 1].bytes = bytes
        }
        nodes.removeAll(where: \.removed)
        try checkVersion3Limits(streams: nodes.compactMap { node in node.bytes.map { (node.path, $0.count) } }, entries: nodes.count)

        let result = write(nodes)
        let expected = nodes.map { Entry(path: $0.path, type: $0.type, metadata: $0.metadata) }
        let bytes = Dictionary(uniqueKeysWithValues: nodes.compactMap { node in node.bytes.map { (Array(node.path.utf16), $0) } })
        let reread = try CompoundFile(data: result)
        guard reread.hasEntries(expected, bytes: bytes) else { throw StreamPatchError.verificationFailed }
        return reread
    }

    /// Same entries (paths, types, metadata, order) and the same bytes in every stream, all readable.
    public func hasSameContent(as other: CompoundFile) -> Bool {
        hasEntries(other.entries, bytes: Dictionary(other.streams.map { (Array($0.path.utf16), other.bytes(of: $0)) }) { first, _ in first })
    }

    /// Paths compare by UTF-16 units (`Entry` equality is lossless), bytes by stream.
    func hasEntries(_ expected: [Entry], bytes: [[UInt16]: Data]) -> Bool {
        entries == expected && streams.count == bytes.count
            && streams.allSatisfy { $0.problem == nil && self.bytes(of: $0) == bytes[Array($0.path.utf16)] }
    }
}

/// Version 3 limits (MS-CFB 2.6.3; Windows keeps 512-byte-sector files under 2 GiB): every
/// stream and the whole file below 2 GiB. Checked before anything is written.
func checkVersion3Limits(streams: [(path: String, size: Int)], entries: Int) throws {
    let limit = 1 << 31
    if let big = streams.first(where: { $0.size >= limit }) { throw StreamPatchError.tooLarge(big.path) }
    let mini = streams.reduce(0) { $1.size < cutoff ? $0 + ($1.size + 63) / 64 : $0 }
    let body = streams.reduce((entries + 3) / 4 + (mini + 127) / 128 + (mini + 7) / 8) {
        $1.size >= cutoff ? $0 + ($1.size + 511) / 512 : $0
    }
    let (fat, difat) = allocationSectors(body: body)
    guard (1 + fat + difat + body) * 512 < limit else { throw StreamPatchError.tooLarge("container") }
}

/// FAT sectors hold 128 entries each and must also cover themselves and the DIFAT sectors
/// (109 FAT sectors are listed in the header, 127 more per DIFAT sector).
private func allocationSectors(body: Int) -> (fat: Int, difat: Int) {
    var fat = 1
    while true {
        let difat = fat > 109 ? (fat - 109 + 126) / 127 : 0
        if body + fat + difat <= fat * 128 { return (fat, difat) }
        fat += 1
    }
}

/// The names of a path, split on `/` code units (not on Characters, which may join `/` to a
/// following combining mark).
private func names(_ path: String) -> [[UInt16]] {
    Array(path.utf16).split(separator: 0x2F, omittingEmptySubsequences: false).map(Array.init)
}

/// The CFB identity of a path: per name, its UTF-16 length and its upper-cased units.
func identity(_ path: String) -> [[UInt16]] {
    names(path).map { [UInt16(clamping: $0.count)] + upper(String(decoding: $0, as: UTF16.self)).utf16 }
}

private func upper(_ name: String) -> String { name.uppercased() }

private struct Node {
    var path: String
    var type: UInt8
    var metadata: Data
    var bytes: Data?
    var removed = false
    var name: [UInt16] { path.isEmpty ? Array("Root Entry".utf16) : names(path).last! }
}

private let endOfChain: UInt32 = 0xFFFF_FFFE
private let noStream: UInt32 = 0xFFFF_FFFF
private let cutoff = 4096

/// MS-CFB sibling order: shorter names first, then code units compared upper-cased.
/// ponytail: Swift's upper-casing, not the Windows table; it orders every Altium-written tree
/// in the corpus. Use the MS-CFB table if a non-Latin name ever misorders.
private func precedes(_ a: [UInt16], _ b: [UInt16]) -> Bool {
    if a.count != b.count { return a.count < b.count }
    func units(_ name: [UInt16]) -> [UInt16] { Array(upper(String(decoding: name, as: UTF16.self)).utf16) }
    return units(a).lexicographicallyPrecedes(units(b))
}

private func write(_ nodes: [Node]) -> Data {
    // Directory links: each storage's children become a balanced tree whose deepest,
    // incomplete level is red (a valid red-black tree); everything else is black.
    var left = [UInt32](repeating: noStream, count: nodes.count)
    var right = left, child = left
    var black = [Bool](repeating: true, count: nodes.count)
    var children: [[[UInt16]]: [Int]] = [:]
    for (i, node) in nodes.enumerated().dropFirst() { children[names(node.path).dropLast(), default: []].append(i) }
    let parents = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.path.isEmpty ? [] : names($1.path), $0) })
    for (parent, members) in children {
        let sorted = members.sorted { precedes(nodes[$0].name, nodes[$1].name) }
        let full = Int.bitWidth - (sorted.count + 1).leadingZeroBitCount - 1  // complete levels
        let red = sorted.count + 1 == 1 << full ? -1 : full
        func tree(_ slice: ArraySlice<Int>, depth: Int) -> UInt32 {
            guard !slice.isEmpty else { return noStream }
            let mid = slice.startIndex + slice.count / 2, n = slice[mid]
            left[n] = tree(slice[..<mid], depth: depth + 1)
            right[n] = tree(slice[(mid + 1)...], depth: depth + 1)
            black[n] = depth != red
            return UInt32(n)
        }
        child[parents[parent]!] = tree(sorted[...], depth: 0)
    }

    // Small streams go to the mini stream (64-byte sectors), the rest to regular sectors.
    var start = [UInt32](repeating: 0, count: nodes.count)
    var miniStream = Data(), miniFAT: [UInt32] = []
    for (i, node) in nodes.enumerated() where node.type == 2 {
        guard let bytes = node.bytes, bytes.count < cutoff else { continue }
        guard !bytes.isEmpty else { start[i] = endOfChain; continue }
        start[i] = UInt32(miniFAT.count)
        let count = (bytes.count + 63) / 64
        miniFAT += (1..<count).map { UInt32(miniFAT.count + $0) } + [endOfChain]
        miniStream.append(bytes)
        miniStream.append(Data(count: count * 64 - bytes.count))
    }
    // `withUnsafe…` and `while` (Debug runs flatMap, ranges and closures unspecialized per FAT entry).
    func le(_ values: [UInt32]) -> Data {
        var data = Data(count: 4 * values.count)
        data.withUnsafeMutableBytes { out in values.withUnsafeBufferPointer { v in
            var i = 0
            while i < v.count { out.storeBytes(of: v[i].littleEndian, toByteOffset: 4 * i, as: UInt32.self); i += 1 }
        } }
        return data
    }

    // Regular sectors after FAT and DIFAT: directory, mini FAT, mini stream, large streams: the directory, then `body`'s
    // whole chains, each padded to a sector boundary when written.
    var directory = Data()
    for i in stride(from: 0, to: nodes.count, by: 4) {
        var sector = Data()
        for j in i..<i + 4 {
            var entry = Data(count: 128)
            if j < nodes.count {
                let node = nodes[j], name = node.name
                entry.replaceSubrange(0..<2 * name.count, with: name.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
                entry[64] = UInt8(2 * name.count + 2)
                entry[66] = node.type
                entry[67] = black[j] ? 1 : 0
                let size = node.type == 5 ? miniStream.count : node.bytes?.count ?? 0
                let first = node.type == 5 ? (miniStream.isEmpty ? endOfChain : 0) : start[j]  // start fixed below
                entry.replaceSubrange(68..<80, with: le([left[j], right[j], child[j]]))
                entry.replaceSubrange(80..<116, with: node.metadata)
                entry.replaceSubrange(116..<124, with: le([first, UInt32(size)]))
            } else {
                entry.replaceSubrange(68..<80, with: le([noStream, noStream, noStream]))
            }
            sector.append(entry)
        }
        directory.append(sector)
    }
    var body: [Data] = [], sectors = directory.count / 512
    var chains: [(first: Int, count: Int)] = [(0, sectors)]  // directory
    func append(_ bytes: Data) -> UInt32 {
        guard !bytes.isEmpty else { return endOfChain }
        let first = sectors
        body.append(bytes)
        sectors += (bytes.count + 511) / 512
        chains.append((first, sectors - first))
        return UInt32(first)
    }
    // Unused mini FAT entries are free (FREESECT), as are unused FAT and DIFAT entries below.
    let miniFATStart = append(le(miniFAT + [UInt32](repeating: noStream, count: (128 - miniFAT.count % 128) % 128)))
    let miniStart = append(miniStream)
    var large: [(entry: Int, sector: UInt32)] = []
    for (i, node) in nodes.enumerated() where node.type == 2 && (node.bytes?.count ?? 0) >= cutoff {
        large.append((i, append(node.bytes!)))
    }

    let (fatCount, difatCount) = allocationSectors(body: sectors)
    let shift = UInt32(fatCount + difatCount)
    var fat = [UInt32](repeating: noStream, count: fatCount * 128)
    for s in 0..<fatCount { fat[s] = 0xFFFF_FFFD }
    for s in fatCount..<fatCount + difatCount { fat[s] = 0xFFFF_FFFC }
    fat.withUnsafeMutableBufferPointer { fat in
        for (first, count) in chains {
            var s = Int(shift) + first
            while s < Int(shift) + first + count { fat[s] = UInt32(s + 1); s += 1 }
            fat[Int(shift) + first + count - 1] = endOfChain
        }
    }
    // Rebase the start fields of the directory now that the body offset is known.
    func patchStart(_ entry: Int, _ sector: UInt32) {
        directory.replaceSubrange(entry * 128 + 116..<entry * 128 + 120, with: le([sector]))
    }
    if miniStart != endOfChain { patchStart(0, miniStart + shift) }
    for (entry, sector) in large { patchStart(entry, sector + shift) }

    var difat = (0..<fatCount).map(UInt32.init)
    var header = Data(count: 76)
    header.replaceSubrange(0..<8, with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    header.replaceSubrange(24..<34, with: [0x3E, 0, 3, 0, 0xFE, 0xFF, 9, 0, 6, 0])
    header.replaceSubrange(44..<76, with: le([
        UInt32(fatCount), shift, 0, UInt32(cutoff), miniFATStart == endOfChain ? endOfChain : miniFATStart + shift,
        UInt32((miniFAT.count + 127) / 128),
        difatCount == 0 ? endOfChain : UInt32(fatCount), UInt32(difatCount),
    ]))
    header.append(le(Array(difat.prefix(109)) + [UInt32](repeating: noStream, count: max(0, 109 - fatCount))))
    difat.removeFirst(min(109, difat.count))

    var out = header
    out.reserveCapacity(512 * (1 + Int(shift) + sectors))
    out.append(le(fat))
    for d in 0..<difatCount {
        let entries = Array(difat.dropFirst(127 * d).prefix(127))
        let next = d + 1 < difatCount ? UInt32(fatCount + d + 1) : endOfChain
        out.append(le(entries + [UInt32](repeating: noStream, count: 127 - entries.count) + [next]))
    }
    for chain in [directory] + body {
        out.append(chain)
        out.append(Data(count: (512 - chain.count % 512) % 512))
    }
    return out
}
