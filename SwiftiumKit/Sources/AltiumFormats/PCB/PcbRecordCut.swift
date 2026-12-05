import AltiumContainer
import Foundation

/// How a binary PcbDoc stream is cut into records: its framing codes.
public enum PcbFraming: String, Sendable, CaseIterable {
    /// The whole stream is one record: `FileHeader`, `FileHeaderSix`, every `Header`, `Models/<n>`.
    case single
    /// P: `propblock`s: `uint24le` length N, flag byte, N bytes.
    case props
    /// PP: `uint16le` prefix + `propblock` (`Rules6`, `Dimensions6`).
    case prefixedProps
    /// T: head `propblock` (the library record), then a tag byte (2 pad, 3 via) + `propblock` per template
    /// (`PadViaLibrary`, `PadViaLibraryCache`).
    case taggedProps
    /// B: `binrec`: type byte, then `uint32le` length + payload sub-blocks,
    /// six for pads, two for texts, one for every other type.
    case binary
    /// C and U: `uint32le` length + payload (`Connections6`, `ConstraintManager`).
    case lengthPrefixed
    /// W: `uint32le` index, `uint32le` length L, L string bytes, none when L <= 2.
    case wideStrings
    /// N: head `uint32le` count; entries `uint32le` union index, `uint32le` length L, L bytes.
    case unionNames
    /// G: 24-byte records (`PrimitiveGuids`).
    case guids
    /// K: head `uint32le` L, L bytes of version text, two `uint32le`; 8-byte entries.
    case layerKinds
    /// F: three `uint32le`-length UTF-16 strings, flags (3 bytes, or 1 when the third string
    /// is empty), `uint32le` Z, Z bytes of zlib.
    case fonts
    /// X, D (`DrillManager`: binary lists follow each counted `propblock`) and
    /// every stream the spec does not list: not cut, kept as bytes.
    case opaque

    /// The framing of the stream at `path`; names compare case-insensitively.
    public init(path: String) {
        let parts = path.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        switch (parts.count, parts.first ?? "", parts.last ?? "") {
        case (1, "fileheader", _), (1, "fileheadersix", _), (2, _, "header"): self = .single
        case (2, "models", let leaf) where leaf.allSatisfy(\.isNumber): self = .single
        case (2, let storage, "data"):
            if let framing = Self.byStorage[String(storage)] {
                self = framing
            } else {
                // T<RuleKind>Violation storages, names cut to 31 units.
                self = storage.hasPrefix("t") && storage.contains("viola") ? .props : .opaque
            }
        default: self = .opaque
        }
    }

    private static let byStorage: [String: PcbFraming] = {
        let names: [PcbFraming: String] = [
            .binary: """
                Arcs6 Pads6 Vias6 Tracks6 Texts6 Fills6 Regions6 ShapeBasedRegions6 ComponentBodies6
                ShapeBasedComponentBodies6 BoardRegions Texts
                """,
            .props: """
                Board6 FileVersionInfo Components6 Nets6 Classes6 SignalClasses Polygons6 DifferentialPairs6
                Rooms6 UniqueIDPrimitiveInformation PrimitiveParameters ExtendedPrimitiveInformation
                CustomMaskShapes CustomShapes CornerRadiusChamfer SmartUnions SharedUnion FromTos6
                EmbeddedBoards6 Models PadViaLibraryLinks ViaStructureManager
                ViaStructures SimbeorCacheSection WaivedViolations
                """,
            .prefixedProps: "Rules6 Dimensions6",
            .taggedProps: "PadViaLibrary PadViaLibraryCache",
            .lengthPrefixed: "Connections6 ConstraintManager",
            .wideStrings: "WideStrings6",
            .unionNames: "UnionNames",
            .guids: "PrimitiveGuids",
            .layerKinds: "LayerKindMapping",
            .fonts: "EmbeddedFonts6",
        ]
        var table: [String: PcbFraming] = [:]
        for (framing, list) in names {
            for name in list.split(whereSeparator: \.isWhitespace) { table[name.lowercased()] = framing }
        }
        for name in ["advanced placer options6", "design rule checker options6", "pin swap options6"] {
            table[name] = .props
        }
        return table
    }()
}

/// Bytes of a stream that do not fit its framing, with their exact location.
public struct RecordProblem: Sendable, Equatable, CustomStringConvertible {
    /// Stream path.
    public let path: String
    /// Offsets in the stream; for `damagedStream`, the bytes the CFB chain could not supply.
    public let range: Range<Int>
    public let reason: Reason

    public enum Reason: Sendable, Equatable {
        /// A length field (or the fixed size) of the record starting here runs past the end.
        case overrun
        /// A `binrec` type byte that names no known record kind.
        case unknownRecordType(UInt8)
        /// The stream's CFB chain is damaged; the cut covers the readable prefix only.
        case damagedStream(CFBError)
        /// A record whose type byte (binary) or flag byte (`propblock`) is not the stream's kind.
        case unexpectedType(UInt8)
        /// A binary record whose sub-blocks are shorter than its kind's fields need.
        case shortRecord
        /// A text record whose value for this key cannot be read; the row has the default.
        case badValue(String)
        /// A reference field (`net`, `polygon`, `component`, `WideStrings6`) whose stored index
        /// names no record; the model holds no reference there (pipeline step 5).
        case unresolved(String, UInt32)
        /// A layer id (V7) that the board's layer list does not have.
        case unknownLayer(UInt32)
        /// Source geometry retained verbatim but displayed with an explicit approximation.
        case approximation(String)

        /// The reason without its record-specific values, for summaries.
        public var kind: String {
            switch self {
            case .overrun: "overrun"
            case .unknownRecordType: "unknownRecordType"
            case .damagedStream: "damagedStream"
            case .unexpectedType: "unexpectedType"
            case .shortRecord: "shortRecord"
            case .badValue(let key): "badValue \(key)"
            case .unresolved(let field, _): "unresolved \(field)"
            case .unknownLayer: "unknownLayer"
            case .approximation: "approximation"
            }
        }
    }

    public var description: String { "\(path) bytes \(range.lowerBound)..<\(range.upperBound): \(reason)" }
}

/// One stream cut into records. `head`, `records` and the non-damage problems cover the
/// readable bytes exactly once, in order. Records before a problem follow the length rules
/// but are not proven: a misfit means the rule may not describe this stream.
public struct CutStream: Sendable {
    public let path: String
    public let framing: PcbFraming
    /// The stream bytes: a slice of the file when contiguous. Ranges below index from 0.
    public let bytes: Data
    /// Leading bytes before the first record (count prefixes of N, K); empty otherwise.
    public let head: Range<Int>
    /// Byte ranges per record, in file order. Empty for `opaque`.
    public let records: [Range<Int>]
    public let problems: [RecordProblem]
    /// The `uint32le` of the sibling `Header` stream, for a `Data` stream that has one.
    /// A hint only: in some streams it differs from the record count.
    public let headerCount: Int?
}

/// Pipeline step 3 (Architecture 6.1) for binary PcbDoc: every stream of the container cut
/// into record byte ranges, streams in parallel, records in file order.
public struct PcbRecordCut: Sendable {
    /// The original container (Architecture 2): the complete file bytes, header, directory
    /// and padding included, and every stream's byte ranges in them, for a byte-identical
    /// unchanged save. Memory-mapped when opened from disk; the cut streams slice it.
    public let container: CompoundFile
    /// Every stream, in `CompoundFile.streams` order.
    public let streams: [CutStream]

    public var problems: [RecordProblem] { streams.flatMap(\.problems) }

    public func stream(_ path: String) -> CutStream? {
        streams.first { $0.path.caseInsensitiveCompare(path) == .orderedSame }
    }

    /// A cut of only `streams` of `container`, for timing the decode of some streams alone
    /// (`swiftium bench --profile`).
    public init(streams: [CutStream], of container: CompoundFile) {
        self.container = container
        self.streams = streams
    }

    public init(_ file: CompoundFile) {
        var byPath: [String: CompoundFile.Stream] = [:]
        for stream in file.streams { byPath[stream.path.lowercased()] = stream }
        func headerCount(_ path: String) -> Int? {
            guard path.lowercased().hasSuffix("/data"),
                let header = byPath[path.lowercased().dropLast(4) + "header"], header.problem == nil
            else { return nil }
            let bytes = file.bytes(of: header)
            guard bytes.count == 4 else { return nil }
            return Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
        }

        let sources = file.streams
        let headerCounts = sources.map { headerCount($0.path) }
        var cut = [CutStream?](repeating: nil, count: sources.count)
        cut.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: sources.count) { i in
                let source = sources[i]
                out[i] = CutStream(
                    source, bytes: file.bytes(of: source), framing: PcbFraming(path: source.path),
                    headerCount: headerCounts[i])
            }
        }
        streams = cut.map { $0! }
        container = file
    }
}

extension CutStream {
    init(_ source: CompoundFile.Stream, bytes: Data, framing: PcbFraming, headerCount: Int?) {
        path = source.path
        self.framing = framing
        self.bytes = bytes
        self.headerCount = headerCount
        var problems: [RecordProblem] = []
        (head, records) = bytes.withUnsafeBytes { raw in
            let (head, records, misfit) = Self.walk(raw, framing: framing, expected: headerCount)
            if let (offset, reason) = misfit {
                problems.append(RecordProblem(path: source.path, range: offset..<raw.count, reason: reason))
            }
            return (head, records)
        }
        if let damage = source.problem {
            problems.append(RecordProblem(path: path, range: bytes.count..<source.size, reason: .damagedStream(damage)))
        }
        self.problems = problems
    }

    /// DF-1495: this stream's record ranges in `bytes`, the stream as a component move left it (`PcbDocument.dependentStreams`):
    /// the opened ranges while `bytes` has the opened length, else `bytes` cut again (record i is still opened record i). A body
    /// move only grows a record (a shorter value is padded, `RecordEncoder.paddedValue`), so the opened length means no record
    /// moved; a stream whose records may shrink (SharedUnion, Classes6) walks its bytes itself. Nil when `bytes` does not cut
    /// into as many records.
    func records(in bytes: Data) -> [Range<Int>]? {
        guard bytes.count != self.bytes.count else { return records }
        let walked = bytes.withUnsafeBytes { Self.walk($0, framing: framing, expected: records.count) }
        return walked.misfit == nil && walked.head == head && walked.records.count == records.count ? walked.records : nil
    }

    /// The range in `bytes` (`records(in:)`) of the opened record at `range`.
    func record(_ range: Range<Int>, in bytes: Data) -> Range<Int>? {
        guard bytes.count != self.bytes.count else { return range }
        guard let i = records.firstIndex(of: range) else { return nil }
        return records(in: bytes)?[i]
    }

    /// Cuts `raw` with the framing's length rule until the end or the first misfit.
    static func walk(
        _ raw: UnsafeRawBufferPointer, framing: PcbFraming, expected: Int?
    ) -> (head: Range<Int>, records: [Range<Int>], misfit: (Int, RecordProblem.Reason)?) {
        let end = raw.count
        func u32(_ offset: Int) -> Int? {
            offset + 4 <= end ? Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) : nil
        }
        /// `offset + length` when it fits in the stream.
        func fit(_ offset: Int?, _ length: Int?) -> Int? {
            guard let offset, let length, length <= end - offset else { return nil }
            return offset + length
        }
        func props(_ o: Int) -> Int? { fit(o + 4, u32(o).map { $0 & 0xFF_FFFF }) }
        func block(_ o: Int) -> Int? { fit(o + 4, u32(o)) }

        var headEnd = 0
        switch framing {
        case .opaque: return (0..<0, [], nil)
        case .single: return (0..<0, end > 0 ? [0..<end] : [], nil)
        case .unionNames: headEnd = 4
        case .layerKinds: headEnd = fit(12, u32(0)) ?? end + 1
        case .taggedProps: headEnd = props(0) ?? end + 1
        default: break
        }
        guard headEnd <= end else { return (0..<0, [], end > 0 ? (0, .overrun) : nil) }

        var records: [Range<Int>] = []
        records.reserveCapacity(min(expected ?? 0, end / 4))
        var o = headEnd
        while o < end {
            var next: Int?
            switch framing {
            case .props: next = props(o)
            case .prefixedProps: next = props(o + 2)
            case .taggedProps: next = props(o + 1)
            case .lengthPrefixed: next = block(o)
            case .wideStrings: next = u32(o + 4).flatMap { fit(o + 8, $0 > 2 ? $0 : 0) }
            case .unionNames: next = fit(o + 8, u32(o + 4))
            case .guids: next = fit(o, 24)
            case .layerKinds: next = fit(o, 8)
            case .fonts:
                var p: Int? = o
                var last = 0
                for _ in 0..<3 {
                    last = p.flatMap(u32) ?? 0
                    p = p.flatMap(block)
                }
                next = p.flatMap { block($0 + (last > 2 ? 3 : 1)) }
            case .binary:
                let type = raw[o]
                let blocks: Int
                switch type {
                case 2: blocks = 6
                case 5: blocks = 2
                case 1, 3, 4, 6, 11, 12: blocks = 1
                default: return (0..<headEnd, records, (o, .unknownRecordType(type)))
                }
                // `while`/`if let`: Debug runs a range and `flatMap` per record unspecialized (the save check walks every record).
                var p: Int? = o + 1, n = 0
                while n < blocks, let q = p { p = block(q); n += 1 }
                next = p
            case .opaque, .single: preconditionFailure("handled above")
            }
            guard let next else { return (0..<headEnd, records, (o, .overrun)) }
            records.append(o..<next)
            o = next
        }
        return (0..<headEnd, records, nil)
    }
}

extension CutStream {
    /// Replacement `Data` and sibling `Header` streams for `CompoundFile.patching(streams:)`
    /// (which rebuilds the container on a size change): the records at `removing` dropped, the kept record at each ordinal of
    /// `replacing` written as its new bytes (an edit in place, of any size: the pass is over the opened records) and
    /// `appending`, each one complete record in this stream's framing, added at the end.
    /// Refused unless the stream is one whose `Header` counts records (`countedStorages`), it
    /// cut cleanly, has no head and its `Header` equals its record count.
    /// DF-1641: `base`, the stream as a component move left it (`PcbDocument.dependentStreams`), is the one spliced, cut by
    /// `records(in:)` (record i is opened record i).
    public func editingRecords(removing: IndexSet = [], appending: [Data] = [], replacing: [Int: Data] = [:], in base: Data? = nil) throws -> [String: Data] {
        let ranges = try checkEditingRecords(removing: removing, appending: appending, replacing: replacing, in: base)
        let bytes = base ?? bytes
        var data = Data()
        for (i, range) in ranges.enumerated() where !removing.contains(i) {
            if let record = replacing[i] { data.append(record) } else { data.append(bytes[bytes.startIndex + range.lowerBound..<bytes.startIndex + range.upperBound]) }
        }
        appending.forEach { data.append($0) }
        let count = records.count - removing.count + appending.count
        let cut = data.withUnsafeBytes { Self.walk($0, framing: framing, expected: count) }
        guard cut.misfit == nil, cut.records.count == count else { throw PcbWriteError.unsupported("appended record framing on \(path)") }
        return [path: data, String(path.dropLast(4)) + "Header": Data((0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) })]
    }

    /// `editingRecords`' refusals without its bytes (the commit check): the stream rule above and the framing of `appending` and
    /// `replacing` alone (the kept records cut already), and `base` cut into the opened records; returns the ranges spliced.
    @discardableResult
    public func checkEditingRecords(removing: IndexSet = [], appending: [Data] = [], replacing: [Int: Data] = [:], in base: Data? = nil) throws -> [Range<Int>] {
        let storage = path.lowercased().split(separator: "/")
        guard storage.count == 2, storage[1] == "data", Self.countedStorages.contains(String(storage[0])),
              problems.isEmpty, head.isEmpty, headerCount == records.count,
              removing.allSatisfy(records.indices.contains), replacing.keys.allSatisfy(records.indices.contains),
              let ranges = base == nil ? records : base.flatMap(records(in:)) else {
            throw PcbWriteError.unsupported("record edit on \(path)")
        }
        let framed = appending + replacing.values
        let data = framed.reduce(into: Data()) { $0 += $1 }
        let cut = data.withUnsafeBytes { Self.walk($0, framing: framing, expected: framed.count) }
        guard cut.misfit == nil, cut.records.count == framed.count else { throw PcbWriteError.unsupported("appended record framing on \(path)") }
        return ranges
    }

    /// Storages whose `Header` equals the record count of `Data` with no other count to keep.
    /// Left out until their own writers exist: `PrimitiveParameters`
    /// (counts groups), `*Options6` and `PadViaLibrary*` (stale or partial counts),
    /// `FileVersionInfo` (inner `COUNT`), `Models` (paired
    /// `Models/<n>` streams), `Board6` (one record).
    static let countedStorages: Set<String> = [
        "arcs6", "pads6", "vias6", "tracks6", "texts6", "fills6", "regions6", "shapebasedregions6", "componentbodies6",
        "shapebasedcomponentbodies6", "components6", "nets6", "classes6", "polygons6", "differentialpairs6", "rules6",
        "dimensions6", "connections6", "fromtos6", "signalclasses", "smartunions", "embeddedboards6",
        "uniqueidprimitiveinformation", "extendedprimitiveinformation", "waivedviolations",
    ]
}
