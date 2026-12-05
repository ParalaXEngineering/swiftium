import Foundation

/// Why a compound file, or one of its streams, cannot be read.
public enum CFBError: Error, Equatable, Sendable {
    /// The first 8 bytes are not the CFB signature.
    case notCFB
    /// The file is shorter than its header, or than the FAT the header declares.
    case truncated
    /// Sector sizes other than 512 (version 3) or 4096 (version 4) with 64-byte mini sectors.
    case unsupportedSectorSize
    /// A header field or chain names a sector outside the FAT, the mini stream or the file.
    case badSectorIndex(UInt32)
    /// A chain reaches a sector a second time: a loop, or two chains sharing a sector.
    case cyclicChain(UInt32)
    /// A chain ends before it covers the stream size.
    case truncatedChain
    /// The directory tree reaches an entry a second time.
    case cyclicDirectory(UInt32)
    /// A sibling or child field names an entry past the directory; only `NOSTREAM`
    /// (`0xFFFFFFFF`) means none.
    case badDirectoryIndex(UInt32)
}

/// A Compound File Binary container (MS-CFB): header,
/// FAT, DIFAT, mini FAT and directory tree. Stream bytes are never copied at open:
/// each stream is a list of byte ranges in `data`.
///
/// Damage in the header, FAT, mini stream or directory throws. Damage in one stream's
/// chain is recorded in that stream's `problem`, and the other streams still load.
public struct CompoundFile: Sendable {
    /// The whole file, memory-mapped when opened from disk.
    public let data: Data
    /// Every stream, in directory entry order.
    public let streams: [Stream]
    /// The root, every storage and every stream reachable from the root, in directory entry order.
    public let entries: [Entry]
    /// `identity(path)` to index in `streams`; the first stream wins a duplicate, as the old linear scan did.
    private let streamIndex: [[[UInt16]]: Int]

    public struct Entry: Sendable, Equatable {
        /// `""` for the root, otherwise as `Stream.path`.
        public let path: String
        /// Directory entry type: 1 storage, 2 stream, 5 root.
        public let type: UInt8
        /// CLSID, state bits, creation and modification times: entry bytes 80..<116, verbatim.
        public let metadata: Data

        /// Paths compare by UTF-16 units: CFB keeps canonically equal names (`\u{E9}`, `e\u{301}`) apart.
        public static func == (a: Entry, b: Entry) -> Bool {
            a.path.utf16.elementsEqual(b.path.utf16) && a.type == b.type && a.metadata == b.metadata
        }
    }

    public struct Stream: Sendable, Equatable {
        /// Path from the root storage, `Storage/Stream`.
        public let path: String
        /// Size from the directory entry.
        public let size: Int
        /// Byte ranges of `data` holding the stream, in order, adjacent sectors merged.
        /// A damaged stream keeps the readable prefix.
        public let ranges: [Range<Int>]
        /// Why the chain does not cover `size`, if it does not.
        public let problem: CFBError?
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .alwaysMapped))
    }

    public init(data: Data) throws {
        guard ContainerKind(identifying: data.prefix(8)) == .cfb else { throw CFBError.notCFB }
        // Parser ranges and preserving patches use zero-relative file offsets.
        self.data = data.startIndex == 0 ? data : Data(data)
        (entries, streams) = try data.withUnsafeBytes { try Parser(file: $0).streams() }
        var index: [[[UInt16]]: Int] = [:]
        for (i, s) in streams.enumerated() { let key = identity(s.path); if index[key] == nil { index[key] = i } }
        streamIndex = index
    }

    /// The stream at `path`, compared as CFB compares names: same UTF-16 length, same
    /// upper-cased units (so `\u{E9}` and `e\u{301}` are different streams).
    public func stream(_ path: String) -> Stream? {
        // Kept from the former scan: per-name UTF-16 length plus upper-cased units, first duplicate wins.
        streamIndex[identity(path)].map { streams[$0] }
    }

    /// The stream's bytes: a slice of `data` (no copy) when the stream is one range,
    /// otherwise one assembled copy. Index from `startIndex`.
    public func bytes(of stream: Stream) -> Data {
        if stream.ranges.count == 1 { return data[stream.ranges[0]] }
        var bytes = Data(capacity: stream.ranges.reduce(0) { $0 + $1.count })
        for range in stream.ranges { bytes.append(data[range]) }
        return bytes
    }
}

private let endOfChain: UInt32 = 0xFFFF_FFFE
private let noStream: UInt32 = 0xFFFF_FFFF
private let maxRegularSector: UInt32 = 0xFFFF_FFF9
private let miniShift = 6

private struct Parser {
    let file: UnsafeRawBufferPointer
    let shift: Int

    init(file: UnsafeRawBufferPointer) throws(CFBError) {
        self.file = file
        guard file.count >= 512 else { throw .truncated }
        let sectorShift = file.loadUnaligned(fromByteOffset: 30, as: UInt16.self).littleEndian
        let miniSectorShift = file.loadUnaligned(fromByteOffset: 32, as: UInt16.self).littleEndian
        guard sectorShift == 9 || sectorShift == 12, miniSectorShift == miniShift else {
            throw .unsupportedSectorSize
        }
        shift = Int(sectorShift)
    }

    func u32(_ offset: Int) -> UInt32 { file.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    func u16(_ offset: Int) -> UInt16 { file.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian }

    /// The first `length` bytes of sector `s`.
    func sector(_ s: UInt32, length: Int) throws(CFBError) -> Range<Int> {
        let start = (Int(s) + 1) << shift
        guard s <= maxRegularSector, start + length <= file.count else { throw .badSectorIndex(s) }
        return start..<start + length
    }

    /// Appends the 32-bit entries of sector `s` to `table`.
    func appendEntries(of s: UInt32, to table: inout [UInt32]) throws(CFBError) {
        let range = try sector(s, length: 1 << shift)
        var offset = range.lowerBound  // `while`, not `stride`: Debug runs the iterator unspecialized per entry
        while offset < range.upperBound { table.append(u32(offset)); offset += 4 }
    }

    /// Follows the chain from `start` through `table` for `count` sectors, or to the end
    /// of chain when `count` is nil. Every sector is marked in `used`, so a loop or a
    /// shared sector is an error and the walk is bounded by the table size.
    func follow(
        _ start: UInt32, in table: [UInt32], used: inout [Bool], count: Int?,
        visit: (UInt32) throws(CFBError) -> Void
    ) throws(CFBError) {
        var s = start
        var visited = 0
        while visited < count ?? .max {
            if s == endOfChain, count == nil { return }
            if s == endOfChain { throw .truncatedChain }
            guard Int(s) < table.count else { throw .badSectorIndex(s) }
            guard !used[Int(s)] else { throw .cyclicChain(s) }
            used[Int(s)] = true
            try visit(s)
            s = table[Int(s)]
            visited += 1
        }
        if count != nil, visited > 0, s != endOfChain { throw .truncatedChain }
    }

    func streams() throws(CFBError) -> ([CompoundFile.Entry], [CompoundFile.Stream]) {
        let sectorSize = 1 << shift

        // FAT sector list: 109 entries in the header, the rest in the DIFAT chain.
        let fatCount = Int(u32(44))
        guard fatCount <= file.count >> shift else { throw .truncated }
        var fatSectors = (0..<min(fatCount, 109)).map { u32(76 + 4 * $0) }
        var difatSectors: [UInt32] = []
        var next = u32(68)
        while fatSectors.count < fatCount {
            difatSectors.append(next)
            let range = try sector(next, length: sectorSize)
            for offset in stride(from: range.lowerBound, to: range.upperBound - 4, by: 4) {
                fatSectors.append(u32(offset))
            }
            next = u32(range.upperBound - 4)
        }
        var fat: [UInt32] = []
        fat.reserveCapacity(fatCount << (shift - 2))
        for s in fatSectors.prefix(fatCount) { try appendEntries(of: s, to: &fat) }
        var used = [Bool](repeating: false, count: fat.count)
        // Allocation metadata owns its sectors too; streams must never alias it.
        for s in Array(fatSectors.prefix(fatCount)) + difatSectors {
            guard Int(s) < used.count else { throw CFBError.badSectorIndex(s) }
            guard !used[Int(s)] else { throw CFBError.cyclicChain(s) }
            used[Int(s)] = true
        }

        // Directory: 128-byte entries in the chain from the header.
        var directory: [Int] = []
        try follow(u32(48), in: fat, used: &used, count: nil) { s throws(CFBError) in
            directory.append(try sector(s, length: sectorSize).lowerBound)
        }
        let perSector = sectorSize / 128
        let entryCount = directory.count * perSector
        guard entryCount > 0 else { throw .badSectorIndex(u32(48)) }
        func entry(_ i: Int) -> Int { directory[i / perSector] + i % perSector * 128 }
        func size(_ e: Int) -> Int {
            let raw = file.loadUnaligned(fromByteOffset: e + 120, as: UInt64.self).littleEndian
            return Int(clamping: shift == 9 ? raw & 0xFFFF_FFFF : raw)
        }
        func sectors(_ size: Int, shift: Int) -> Int { size >> shift + (size & (1 << shift - 1) == 0 ? 0 : 1) }

        // Mini stream (the root entry's chain) and mini FAT.
        let root = entry(0)
        let miniStreamSize = size(root)
        var miniStream: [Int] = []
        try follow(u32(root + 116), in: fat, used: &used, count: sectors(miniStreamSize, shift: shift)) {
            s throws(CFBError) in
            miniStream.append(try sector(s, length: min(sectorSize, miniStreamSize - miniStream.count * sectorSize)).lowerBound)
        }
        var miniFAT: [UInt32] = []
        if u32(64) > 0 {
            try follow(u32(60), in: fat, used: &used, count: nil) { s throws(CFBError) in
                try appendEntries(of: s, to: &miniFAT)
            }
        }
        var miniUsed = [Bool](repeating: false, count: miniFAT.count)
        let perMini = shift - miniShift
        func miniSector(_ m: UInt32, length: Int) throws(CFBError) -> Range<Int> {
            let i = Int(m) >> perMini
            let start = i < miniStream.count ? miniStream[i] + (Int(m) & (1 << perMini - 1)) << miniShift : 0
            guard i < miniStream.count, Int(m) << miniShift + length <= miniStreamSize, start + length <= file.count
            else { throw .badSectorIndex(m) }
            return start..<start + length
        }

        // Tree walk from the root's child; paths land at their entry index.
        var paths = [(path: String, type: UInt8)?](repeating: nil, count: entryCount)
        paths[0] = ("", 5)
        var seen = [Bool](repeating: false, count: entryCount)
        seen[0] = true
        var pending: [(index: UInt32, prefix: String)] = [(u32(root + 76), "")]
        while let (index, prefix) = pending.popLast() {
            guard index != noStream else { continue }  // no sibling or child
            guard Int(index) < entryCount else { throw .badDirectoryIndex(index) }
            guard !seen[Int(index)] else { throw .cyclicDirectory(index) }
            seen[Int(index)] = true
            let e = entry(Int(index))
            pending.append((u32(e + 68), prefix))
            pending.append((u32(e + 72), prefix))
            let units = min(max(Int(u16(e + 64)) - 2, 0), 64) / 2
            let path = prefix + String(decoding: (0..<units).map { u16(e + 2 * $0) }, as: UTF16.self)
            switch file[e + 66] {
            case 1: pending.append((u32(e + 76), path + "/")); paths[Int(index)] = (path, 1)
            case 2: paths[Int(index)] = (path, 2)
            default: break
            }
        }

        let cutoff = Int(u32(56))
        var streams: [CompoundFile.Stream] = []
        var entries: [CompoundFile.Entry] = []
        for (i, found) in paths.enumerated() {
            guard let (path, type) = found else { continue }
            let e = entry(i)
            entries.append(CompoundFile.Entry(path: path, type: type, metadata: Data(file[e + 80..<e + 116])))
            guard type == 2 else { continue }
            let size = size(e)
            var ranges: [Range<Int>] = []
            var remaining = size
            func add(_ range: Range<Int>) {
                remaining -= range.count
                if let last = ranges.last, last.upperBound == range.lowerBound {
                    ranges[ranges.count - 1] = last.lowerBound..<range.upperBound
                } else {
                    ranges.append(range)
                }
            }
            var problem: CFBError?
            do {
                if size < cutoff {
                    try follow(u32(e + 116), in: miniFAT, used: &miniUsed, count: sectors(size, shift: miniShift)) {
                        m throws(CFBError) in add(try miniSector(m, length: min(1 << miniShift, remaining)))
                    }
                } else {
                    // `follow` and `sector` inlined, same checks and errors: Debug ran two closures and a range merge per sector
                    // (28 ms of the 60 MB TI board's parse). `run` is the last range, merged as `add` merges.
                    let count = sectors(size, shift: shift)
                    var s = u32(e + 116), visited = 0, run = 0..<0
                    let failure: CFBError? = fat.withUnsafeBufferPointer { table in used.withUnsafeMutableBufferPointer { used in
                        while visited < count {
                            if s == endOfChain { return .truncatedChain }
                            guard Int(s) < table.count else { return .badSectorIndex(s) }
                            guard !used[Int(s)] else { return .cyclicChain(s) }
                            used[Int(s)] = true
                            let start = (Int(s) + 1) << shift, length = min(sectorSize, remaining)
                            guard s <= maxRegularSector, start + length <= file.count else { return .badSectorIndex(s) }
                            if run.isEmpty || run.upperBound == start {
                                run = (run.isEmpty ? start : run.lowerBound)..<start + length
                            } else {
                                ranges.append(run)
                                run = start..<start + length
                            }
                            remaining -= length
                            s = table[Int(s)]
                            visited += 1
                        }
                        return visited > 0 && s != endOfChain ? .truncatedChain : nil
                    } }
                    if !run.isEmpty { ranges.append(run) }
                    problem = failure
                }
            } catch {
                problem = error
            }
            streams.append(CompoundFile.Stream(path: path, size: size, ranges: ranges, problem: problem))
        }
        return (entries, streams)
    }
}
